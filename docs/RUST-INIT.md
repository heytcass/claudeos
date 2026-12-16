# The Rust foundation: userborn, ntpd-rs, nixos-init and the overlay `/etc`

Three pieces of the base system moved to Rust on 2026-12-06. They were split
by how each one fails (PHILOSOPHY.md, "The blast-radius rule"), not by how new
each one is.

| Piece | Replaces | Where | Kind of bet |
|-------|----------|-------|-------------|
| ntpd-rs | systemd-timesyncd | default system, both hosts (`modules/common/locale.nix`) | adopt the successor: fails loudly, in its own lane |
| userborn | the Perl `update-users-groups.pl` activation script | default system, both hosts (`modules/common/users.nix`) | adopt the successor, with a test, because a mistake costs the login |
| nixos-init + overlay `/etc` | the bash `prepare-root`/`activate` boot path and the Perl `/etc` setup | default system, both hosts since 2026-12-16 (`modules/common/rust-init.nix`); one extra boot entry on gti before that | run the experiment first, then promote: it is the boot path, and upstream marks the overlay experimental |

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

## nixos-init and the overlay `/etc`

`claude-os.rustInit.enable` (default `true`, both hosts) boots the system
with `system.nixos-init.enable` and `system.etc.overlay.enable`
(`mutable = true`).

**History.** From 2026-12-06 this was a trial: one extra `rust-init` boot
entry on gti, a specialisation beside the classic default, seeded from the
default system. gti booted it daily from 2026-12-07; on 2026-12-16, after 23
hours of continuous use with no failed unit, it was promoted to the default
system on both hosts, with no separate fallback entry. Rollback is an older
generation in the boot menu.

`mutable = true` because NetworkManager, `passwd`, systemd's machine-id
commit, sshd's host keys and sops-nix (which reads one of those keys) all
write to or keep state in `/etc`. A read-only `/etc` needs a persistence plan
for each of them first.

### Moving a host onto it

The first overlay generation has to be **booted**, not switched to: a running
classic `/etc` cannot become an overlay underneath its own processes, and the
fence refuses it.

- **gti** was already running the trial entry, so it switches as usual
  (overlay to overlay). It was seeded on 2026-12-07, and the initrd sees the
  marker and leaves that seed alone.
- **transporter**: `git pull --ff-only`, then
  `sudo nixos-rebuild boot --flake ~/.config/claudeos#transporter`, then
  reboot. On that first boot the initrd seeds `/.rw-etc/upper` from the
  on-disk `/etc` (`cat /.rw-etc/.claudeos-seeded` afterwards). Log in, check
  Wi-Fi and `ls /run/secrets`. After that, `rebuild` and `claudeos-land` work
  as normal.

The weekly auto-update lane already applies with `nixos-rebuild boot`, so it
is never refused.

### Why it needs a seed and a fence

The overlay is mounted over `/etc`, so everything on disk in `/etc` is hidden
behind it and the writable layer starts empty. Without help the first overlay
boot would come up with no `/etc/shadow` (userborn then creates the account
locked), no SSH host key (every sops secret missing), a new machine-id and no
saved networks. None of that shows up as an error anywhere.

- **Seed** (initrd, `claudeos-rust-init-seed`). After `/sysroot` is mounted
  and before the overlay is, if `/.rw-etc/.claudeos-seeded` is missing, it
  copies every regular file in the on-disk `/etc` that NixOS did not generate
  into `/.rw-etc/upper`. Generated entries are symlinks into `/etc/static`,
  and the few real copies are listed in `/etc/.clean`. On gti that was
  `passwd`, `group`, `shadow`, `subuid`, `subgid`, `machine-id`, the SSH host
  keys, `NetworkManager/system-connections`, `wpa_supplicant/imperative.conf`,
  the UniFi CA under `pki/`, `kernel/entry-token` and `nixos/*.nix`. It
  refuses, and the boot stops in the initrd's emergency mode, when the
  on-disk `/etc` has no `shadow`, `passwd` or `machine-id`, or when
  `/.rw-etc/upper` already exists without the marker. The console names the
  unit: `rust-init: seed /etc state from the on-disk /etc`. Recovery is an
  older generation from the boot menu.
- **Fence** (`system.preSwitchChecks.rustInitFence`). An overlay generation
  refuses to be switched to from a classic `/etc`; with the option off, a
  classic generation refuses to be switched to from an overlay (its Perl
  `/etc` setup would write into the overlay). `boot` and `dry-activate` pass.
  Generations from before 2026-12-16 on transporter have no fence, so roll
  back there through the boot menu, never `nixos-rebuild switch --rollback`.

Once seeded, the on-disk `/etc` is frozen: nothing writes it while the
overlay is mounted on top. An older, classic generation boots with exactly
that frozen copy, which makes it a clean rollback. It also means **a password
change or a newly joined network since the seed exists only in the overlay**
(gti: anything since 2026-12-07). `/var` and `/home` are shared.

### Re-seeding

This goes back to the on-disk state and drops everything written to `/etc`
since the seed. From the overlay system:

```
sudo mv /.rw-etc/upper /.rw-etc/upper.old && sudo rm /.rw-etc/.claudeos-seeded
```

then reboot. The initrd seeds again. Delete `/.rw-etc/upper.old` and
`/.rw-etc/work` once the new boot looks right.

### Exit

Set `claude-os.rustInit.enable = false;` (in `modules/common/rust-init.nix`'s
default, or in one host), land it with `claudeos-land --no-deploy`, then
`sudo nixos-rebuild boot --flake ~/.config/claudeos#$(hostname)` and reboot.
The classic system comes up on the frozen on-disk `/etc`. `sudo rm -rf
/.rw-etc` once you are sure.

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
| `etc` | nixpkgs | Perl `setup-etc.pl` builds `/etc` | the initrd mounts the overlay; on a switch the script remounts it | replaced. The hidden on-disk state was the blocker; resolved by the seed and the fence |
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
not applied at boot. Measured in the test, classic `/etc` against nixos-init:
`/run` is 20% of RAM instead of 25%, `/dev/shm` has no explicit size,
`/dev/pts` is mode 600 instead of 620, and `/run/keys` is not a separate
ramfs. Those are
systemd's defaults. Nothing in this config uses `/run/keys` (sops-nix keeps
its own ramfs at `/run/secrets.d`), and the overlay system boots with no failed
unit. The mounts on both sides are printed by the test for comparison.

**Mutable `/etc` at runtime.** With `mutable = true` writes land in
`/.rw-etc/upper`: NetworkManager profiles and `resolv.conf`, `passwd`,
userborn's `passwd`/`group`/`shadow` (it writes straight to `/etc` on a
mutable overlay), `machine-id`, the SSH host keys, fwupd's copied config.

## What is proven, and how

`tests/rust-foundation.nix` (`nix build .#rust-foundation-test -L`) boots one
machine, with a real boot loader and a persistent disk, through: the Perl
generation with a password set by hand; a live switch to userborn + ntpd-rs;
a cold boot of that; the fence refusing a live switch onto the overlay; the
initrd refusing to seed over an upper directory it did not make; a cold boot
of the Perl generation (the rollback); the first overlay boot seeding itself
in the initrd; the fence from the overlay side; the classic generation again,
its `/etc` untouched; and a second overlay boot that keeps its state and does
not seed again. At every
step the passwd line, the shadow line, the groups, the SSH host key and the
machine-id must be identical to the first boot, PAM must accept the old
password and reject a wrong one, and a sops secret (sops-nix's published test
key and file) must decrypt through the host key into a user-owned 0400 file.

The auto-update VM gate (`CLAUDEOS-SMOKE-PASS`) boots the real gti
configuration from an empty disk and prints
`CLAUDEOS-SMOKE-BOOTPATH nixos-init etc=overlay` (the seed is switched off in
the VM: there is no installed `/etc` to seed from).

On real hardware: gti ran the trial entry from 2026-12-07 to its promotion,
with the greeter, Wi-Fi and the real secrets in daily use.

Not proven by any VM:

- The real password, at the real greeter. The test authenticates through
  PAM with sudo-rs; greetd and the Quickshell greeter are not in it.
- Decryption of the real `secrets/secrets.yaml`. What is shown is that the
  host key the overlay system sees is byte-identical to the one on disk, and
  that the unit ordering works with a test key.
- NetworkManager actually using the seeded profiles, Wi-Fi, suspend, the
  GPU, and everything else the gate strips (thermald, scx, fwupd, throttled,
  snapper on real btrfs).
- A fresh install with the new `install-with-disko.sh` step. userborn was run
  by hand against an empty directory and produced the expected account; the
  script itself has not installed a machine. Nor has any machine been
  installed straight onto an overlay-`/etc` generation: the expectation is
  that the installer's `passwd` lands in the on-disk `/etc` and the first
  boot seeds it, but that is untested.
- The initrd seed on real hardware. gti was seeded by the earlier
  default-system unit; transporter's first boot of an overlay generation
  will be the first real initrd seed.
