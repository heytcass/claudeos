# The Rust foundation: userborn, ntpd-rs, and the rust-init experiment

Three pieces of the base system moved to Rust on 2026-12-06. They were split
by how each one fails (PHILOSOPHY.md, "The blast-radius rule"), not by how new
each one is.

| Piece | Replaces | Where | Kind of bet |
|-------|----------|-------|-------------|
| ntpd-rs | systemd-timesyncd | default system, both hosts (`modules/common/locale.nix`) | adopt the successor: fails loudly, in its own lane |
| userborn | the Perl `update-users-groups.pl` activation script | default system, both hosts (`modules/common/users.nix`) | adopt the successor, with a test, because a mistake costs the login |
| nixos-init + overlay `/etc` | the bash `prepare-root`/`activate` boot path and the Perl `/etc` setup | one extra boot entry on gti (`modules/common/rust-init.nix`) | run the experiment: it is the boot path, and upstream marks the overlay experimental |

## What changed in the default system

**ntpd-rs.** `services.ntpd-rs.enable = true`, on the stock
`networking.timeServers` pools. The module turns timesyncd off and points
timedated at the new unit, so `timedatectl` still works. Nothing in this
config waits on `time-sync.target` (every system unit's `After`/`Wants`/
`Requires` was evaluated). `log-level` is `error`, because at the default it
wrote four journal lines a second for as long as it had no DNS. Check it with
`ntp-ctl status`.

**userborn.** `services.userborn.enable = true`. Accounts are now made by
`userborn.service` before `sysinit.target`, not by an activation script. Two
things follow from that:

- sops-nix moves with it on its own (`sops.useSystemdActivation` defaults to
  true under userborn): secrets install from `sops-install-secrets.service`,
  after userborn, instead of from the `setupSecrets` activation script.
- On a fresh install the account does not exist until userborn has run, and
  `nixos-install` does not run units. `install-with-disko.sh` runs the
  installed unit's command in the chroot before the `passwd` step.

No password is declared in this repo: `users.mutableUsers` is at its default
and the hash lives only in `/etc/shadow`. userborn does not rewrite an
existing shadow entry unless the config declares a password, and
`userborn-import-legacy.service` carries the Perl script's uid, gid and
subuid allocations across once.

## The rust-init boot entry

`claude-os.rustInit.enable = true` (gti only, one line in
`hosts/gti/default.nix`) adds a `rust-init` specialisation: the same system
with `system.nixos-init.enable` and `system.etc.overlay.enable`
(`mutable = true`). The default entry is not changed by it, apart from the
seed unit and the fence described below.

`mutable = true` because NetworkManager, `passwd`, systemd's machine-id
commit, sshd's host keys and sops-nix (which reads one of those keys) all
write to or keep state in `/etc`. A read-only `/etc` needs a persistence plan
for each of them first.

### How to boot it

1. Land the change and switch, in the default system as usual.
   `claudeos-rust-init-seed.service` runs once and copies the real state out
   of `/etc` into `/.rw-etc/upper`. Check it:
   `systemctl status claudeos-rust-init-seed; cat /.rw-etc/.claudeos-seeded`.
2. Reboot and pick the entry whose title carries `(rust-init)`.
3. To leave, reboot and pick the default entry. Nothing the experiment did
   to `/etc` is visible there.

To apply a config change while booted into the experiment, use `rebuild` or
`claudeos-land` as usual. The entry names itself in `/etc/specialisation`;
nh reads that file on its own and `claudeos-land` passes it on, so both switch
the `rust-init` specialisation. By hand:
`sudo nixos-rebuild switch --flake ~/.config/claudeos#gti --specialisation rust-init`.
A plain `nixos-rebuild switch` is refused there, on purpose; see the fence.
`nixos-rebuild boot` works from either side.

### Why it needs a seed, a guard and a fence

The overlay is mounted over `/etc`, so everything on disk in `/etc` is hidden
behind it and the writable layer starts empty. Without help the experiment
would boot with no `/etc/shadow` (userborn then creates the account locked),
no SSH host key (every sops secret missing), a new machine-id and no saved
networks, and none of that is an error anywhere.

- **Seed** (default system). Copies every regular file under `/etc` that
  NixOS did not generate: generated entries are symlinks into `/etc/static`,
  and the few real copies are listed in `/etc/.clean`. On gti today that is
  `passwd`, `group`, `shadow`, `subuid`, `subgid`, `machine-id`, the SSH host
  keys, `NetworkManager/system-connections`, `wpa_supplicant/imperative.conf`,
  the UniFi CA under `pki/`, `kernel/entry-token` and `nixos/*.nix`. It runs
  once; a failure is a failed unit in a system that still works.
- **Guard** (the experiment's initrd). Refuses to continue without the seed
  marker and stops in the initrd's emergency mode with
  `Assertion failed for rust-init: /etc seed present`.
- **Fence** (`system.preSwitchChecks`, both sides). The default generation's
  Perl `/etc` setup must not run on top of the overlay, and the experiment's
  activation must not mount an overlay over a live `/etc`. Each side refuses
  to be switched to from the other. `boot` and `dry-activate` pass.

After the seed the two `/etc` trees are separate. That is what makes "pick
the default entry" a complete rollback, and it has a price: **a password
change or a newly joined network on one side is not seen by the other.**
`/var` and `/home` are shared. To re-seed, from the default entry:

```
sudo rm -rf /.rw-etc && sudo systemctl start claudeos-rust-init-seed
```

### Exit

Delete `claude-os.rustInit.enable = true;` from `hosts/gti/default.nix`, land
it, then `sudo rm -rf /.rw-etc`. The window and the signatures to watch are
in `docs/known-issues.md`.

## The audit: what relied on activation scripts or a mutable /etc

nixos-init does not run `system.activationScripts` **at boot**. They still
run on a switch. Names are from
`nix eval .#nixosConfigurations.gti.config.system.activationScripts --apply builtins.attrNames`
before the change; "empty" means the entry exists but has no text on gti.

| Script | Source | What it does | Under rust-init | Verdict |
|--------|--------|--------------|-----------------|---------|
| `users` | nixpkgs | Perl user/group creation | empty: `userborn.service` | converted for the default system too (Part A) |
| `groups` | nixpkgs | ordering anchor | empty | nothing to lose |
| `setupSecrets` | sops-nix input | decrypts secrets to `/run/secrets` | gone: `sops-install-secrets.service` (sops-nix does this itself under userborn) | converted for the default system too (Part A) |
| `snapperSubvolumes` | this repo, `modules/common/snapshots.nix` | creates the `/.snapshots` and `/home/.snapshots` btrfs subvolumes | gone: `claudeos-snapper-subvolumes.service` | converted for the default system too; the repo now defines no activation script |
| `etc` | nixpkgs | Perl `setup-etc.pl` builds `/etc` | the initrd mounts the overlay; on a switch the script remounts it | replaced. The hidden on-disk state was the blocker; resolved by the seed, guard and fence |
| `modprobe` | nixpkgs | writes `/proc/sys/kernel/modprobe` | nixos-init does it | covered (value checked in the test) |
| `udevd` | nixpkgs | firmware search path; clears the legacy hotplug helper if the kernel has one | nixos-init sets the firmware path (value checked in the test) and does not touch the hotplug helper, which this kernel does not have (`/proc/sys/kernel/hotplug` is absent on gti) | covered |
| `binsh`, `usrbinenv` | nixpkgs | `/bin/sh`, `/usr/bin/env` | empty on gti (envfs serves both); nixos-init creates them where envfs is off | covered |
| `specialfs` | nixpkgs | mounts `/proc`, `/dev`, `/dev/shm`, `/dev/pts`, `/run`, `/run/keys`, `/run/wrappers` with NixOS's options | systemd mounts the API filesystems with its own defaults; `/run/wrappers` comes from `suid-sgid-wrappers.service` | harmless here; see the note below |
| `stdio`, `var`, `hashes` | nixpkgs | nothing (empty) | empty | nothing to lose |
| user `tmpfiles` (`system.userActivationScripts`) | nixpkgs | `systemd-tmpfiles --user` | unchanged: it runs from the user unit `nixos-activation.service`, not from boot activation | unaffected |

Inputs that turned out to have no activation script on this config:
home-manager (it is `home-manager-<user>.service`, a system unit, so its
activation is untouched), stylix, disko, nix-index-database, nixos-hardware,
claude-desktop-linux.

`boot.postBootCommands` is empty on gti (nixos-init refuses it otherwise).

**`specialfs`.** Without the script, NixOS's own mount options for these are
not applied at boot. Measured in the test, default entry against rust-init:
`/run` is 20% of RAM instead of 25%, `/dev/shm` has no explicit size,
`/dev/pts` is mode 600 instead of 620, and `/run/keys` is not a separate
ramfs. Those are
systemd's defaults. Nothing in this config uses `/run/keys` (sops-nix keeps
its own ramfs at `/run/secrets.d`), and the experiment booted with no failed
unit. The mounts on both sides are printed by the test for comparison.

**Mutable `/etc` at runtime.** With `mutable = true` writes land in
`/.rw-etc/upper`: NetworkManager profiles and `resolv.conf`, `passwd`,
userborn's `passwd`/`group`/`shadow` (it writes straight to `/etc` on a
mutable overlay), `machine-id`, the SSH host keys, fwupd's copied config.

## What is proven, and how

`tests/rust-foundation.nix` (`nix build .#rust-foundation-test -L`) boots one
machine, with a real boot loader and a persistent disk, through: the Perl
generation with a password set by hand; a live switch to userborn + ntpd-rs;
a cold boot of that; the seed; both directions of the fence; the guard
stopping a boot whose marker was removed; a cold boot of the Perl generation
again; the experiment itself; and the default system afterwards. At every
step the passwd line, the shadow line, the groups, the SSH host key and the
machine-id must be identical to the first boot, PAM must accept the old
password and reject a wrong one, and a sops secret (sops-nix's published test
key and file) must decrypt through the host key into a user-owned 0400 file.

The auto-update VM gate (`CLAUDEOS-SMOKE-PASS`) boots the real gti
configuration, default entry and `rust-init` entry both, from an empty
`/etc`.

Not proven by any VM:

- The real password, at the real greeter. The test authenticates through
  PAM with sudo-rs; greetd and the Quickshell greeter are not in it.
- Decryption of the real `secrets/secrets.yaml`. What is shown is that the
  host key the experiment sees is byte-identical to the one on disk, and
  that the unit ordering works with a test key.
- NetworkManager actually using the seeded profiles, Wi-Fi, suspend, the
  GPU, and everything else the gate strips (thermald, scx, fwupd, throttled,
  snapper on real btrfs).
- A fresh install with the new `install-with-disko.sh` step. userborn was run
  by hand against an empty directory and produced the expected account; the
  script itself has not installed a machine.
