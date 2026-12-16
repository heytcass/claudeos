# Impermanence

`claude-os.impermanence` resets the root filesystem on every boot. Only state
that the configuration declares survives. It is **off on every host**, and this
document is the path to turning it on.

Module: `modules/common/impermanence.nix`. Test: `tests/impermanence.nix`.

**Blocked on the overlay `/etc` (2026-12-16).** Both hosts now boot by
nixos-init with an overlay `/etc` whose state lives in `/.rw-etc` on the root
subvolume, and the `/etc` paths in the persist lists below assume a classic
`/etc`. An assertion in `modules/common/rust-init.nix` refuses the
combination until `/.rw-etc` has a persistence decision
(`docs/RUST-INIT.md`).

## What it is

PHILOSOPHY.md's founding insight is that the whole system is one git
repository. Today that is almost true: `/etc` and `/var/lib` also hold state
that nobody declared and nobody remembers, and it rides along from boot to
boot. With impermanence on, the root starts empty each boot, NixOS rebuilds it
from the configuration, and the only things that carry over are the paths in
the persist list. Anything else a program writes to `/` leaves no trace, which
is the "ephemerality is sacred" taste applied to the machine itself.

The mechanism, when enabled:

| Piece | What happens |
|-------|--------------|
| `/` | Mounted from the `@ephemeral` subvolume. In the initrd, `claudeos-impermanence-rollback` moves the previous `@ephemeral` to `@old-roots/<UTC timestamp>` and snapshots the empty, read-only `@blank` into a new one. |
| `/persist` | The `@persist` subvolume, mounted in the initrd. |
| `persistDirectories` | Each one is a bind mount from `/persist<path>`, also made in the initrd, so the state is there before stage 2 starts. |
| `persistFiles` | Each one is a symlink to `/persist<path>`, written into the fresh root by the initrd service. |
| Passwords | A fresh root has no `/etc/shadow`, so NixOS creates each account anew and reads its hash from `/persist/passwords/<name>` (`hashedPasswordFile`). A path unit writes the hash back when `/etc/shadow` changes, so `passwd` works as before. |
| snapper | The `root` config snapshots `/persist` instead of `/`. |
| Old roots | Deleted after `oldRoots.keepDays` (14). The newest `oldRoots.keepAtLeast` (3) are never deleted, so a wrong clock cannot empty the directory. |
| `@` | Never touched. It stays the root of every generation built with the option off. |

`/home` (`@home`), `/nix` (`@nix`) and `/var/log` (`@log`) are separate
subvolumes and stay persistent. Version 1 covers the root subvolume only. An
impermanent home is a later step; `persistUserDirectories` and
`persistUserFiles` exist so the audit can already report on it
(`claudeos-impermanence-audit --home`), and they mount nothing.

The persistence layer is hand-written: `fileSystems` bind mounts and symlinks
made in the initrd. The `impermanence` and `preservation` flakes do the same
job, but either one is a new input (a `flake.lock` change, the full lock-gate,
one more thing to keep current), and `impermanence` places files from
activation scripts, which a no-activation-script init removes. Nothing here
runs in an activation script.

## Why it is off

A wrong persist list loses data on the machine its owner lives on. The
failure is also quiet in the worst way: the thing that was not persisted works
perfectly until the next reboot. So the option is earned in steps, each with
its own evidence, the way PHILOSOPHY.md asks of any autonomous lane.

Two things work while it is off, and they are the learning phase:

- **`claudeos-impermanence-audit`** lists everything on `/` that a reset would
  lose: every file on the root filesystem that is not under a persisted path
  and that the configuration does not regenerate, grouped by directory, with
  sizes, how many files changed since boot, and the unit that owns the
  directory. A root timer runs it weekly and writes
  `/var/lib/claudeos-impermanence-audit/report.txt`. When the set of paths
  changes it raises one notification; when it does not, it says nothing. It
  makes no model call.
- **`claudeos-impermanence-migrate`** prepares a disk. It is a dry run unless
  given `--apply`.

Every path the audit lists needs a decision. Either it matters, and it goes in
`claude-os.impermanence.persistDirectories` or `persistFiles`, or it does not,
and it goes in `claude-os.impermanence.audit.ignore`. The audit is quiet when
there is nothing left to decide.

## The graduation path

1. **Audit quiet for four weeks.** The report lists nothing undecided, and no
   notification has fired in that time. Read the report itself at least once
   with a week of real use behind it (a firmware update, a new Wi-Fi network,
   a Bluetooth pairing).
2. **VM test green.** `nix build .#impermanence-test -L` on the commit that
   will be enabled. It needs `/dev/kvm` and takes a few minutes.
3. **Migrate, with a snapshot first.**
   ```
   sudo snapper -c root create -d "before impermanence migrate"
   claudeos-impermanence-migrate            # read the plan
   sudo claudeos-impermanence-migrate --apply
   ```
   This creates `@persist` and `@blank`, copies the persist list's current
   contents and the login password hashes across, checks that nothing is
   missing, and writes `@persist/.impermanence-ready`. It only adds. Run it
   again right before step 4, because state keeps changing on the live root;
   a second run copies only what is missing or newer.
4. **Enable where it is cheap to be wrong.** Either on transporter, or on gti
   as a specialisation, which leaves the default boot entry exactly as it is:
   ```nix
   specialisation.impermanent.configuration.claude-os.impermanence.enable = true;
   ```
   Boot the specialisation from the boot menu and live on it. The default
   entry still boots `@`.
5. **Enable.** Set `claude-os.impermanence.enable = true` on the host and
   drop the specialisation. Add the `docs/known-issues.md` entry below at the
   same time, with the date, as the blast-radius rule requires.

A fresh install does not shortcut this. `disko.nix` creates `@persist` and
`@blank` on a new disk, but the ready marker and the saved password come from
the migrate script, so the order is the same: install with the option off,
set a password, migrate, enable.

## If something needed was wiped

The symptom is one program that has forgotten something after a reboot. The
previous roots are still on disk.

```
sudo mkdir -p /mnt/top
sudo mount -o subvolid=5,ro /dev/disk/by-partlabel/disk-main-root /mnt/top
ls /mnt/top/@old-roots/                       # one directory per boot, UTC
sudo cp -a /mnt/top/@old-roots/<stamp>/var/lib/<thing> /persist/var/lib/
sudo umount /mnt/top
```

Then add the path to `persistDirectories` and land the change, or the next
boot loses it again. The copy in `/persist` is picked up by the bind mount at
the next boot; to use it now, copy it to its live path as well.

State from before the migration is in `/mnt/top/@`, the old persistent root,
which nothing deletes.

**The way all the way back** is the boot menu: any generation built with the
option off mounts `@` and boots the machine as it was on the day of the last
persistent boot. Its state is that old (Wi-Fi networks added since are in
`/persist`, not in `@`), but it logs in, and it is one reboot away. Setting
the option back to false and landing does the same thing permanently.

If the impermanent boot stops in the initrd with `this disk has not been
migrated`, nothing was changed: boot the previous generation and run the
migrate script.

`@` is dead weight once the option has been on for good. Deleting it is a
separate, deliberate act (`btrfs subvolume delete` on the top level) and it
removes the way back, so nothing here does it.

## What failure would feel like

For `docs/known-issues.md`, on the day the option is enabled:

> **Impermanence (enabled YYYY-MM-DD).** What you would feel: after a reboot,
> one thing has amnesia. A Wi-Fi network asks for its password again, a
> Bluetooth device needs pairing again, a firmware update that was staged
> never applies, a timer that should have caught up ran late or twice. It
> looks like that program's bug, not like this. Check first:
> `claudeos-impermanence-audit` (was its state listed?) and
> `ls /mnt/top/@old-roots/` (is it in last boot's root?). **Signature to
> watch:** the audit notification "N unpersisted paths on /" after the option
> is on, and `claudeos-impermanence-rollback` or `claudeos-impermanence-passwd`
> in `systemctl --failed` or the boot journal. **Rollback trigger:** any login
> failure, any sops secret failing to decrypt, or the same state lost twice.
> Roll back by booting a generation from before the change. **Observation
> window:** four weeks.

The worse failures are loud. A missing or unmigrated `@persist` stops the
boot in the initrd with a message and changes nothing. A missing password
file locks the account, which the greeter shows as a rejected password; SSH
keys still work, and so does the previous generation.

## Known limits

- **Files replaced by rename.** A persisted file is a symlink. A program that
  writes a new file and renames it over the old one replaces the link, and
  the change is lost at the next boot. Persist the directory instead. This is
  why `/etc/shadow` is handled through password files and not persisted.
- **`/var/lib/logrotate.status`** is such a file and is not persisted, so
  time-based rotation (wtmp and btmp, monthly) restarts its clock each boot.
  The journal rotates by size and is unaffected.
- **Accounts added with `useradd`** are gone at the next boot. Declare users
  in the configuration.
- **`/root`** is not persisted. Root's nix fetcher cache is rebuilt after each
  boot, which costs the first `nixos-rebuild` a few seconds.
- **Hibernation** is refused by an assertion: resetting `/` under a resume
  image would corrupt it. The hosts use zram and do not hibernate.
- **VM variants** (`nixos-rebuild build-vm`, the auto-update smoke test) turn
  the option off: they boot a throwaway ext4 image.

## What only a real disk can show

The VM test proves the mechanism on the real layout. It cannot prove the
persist list is complete for a root that has been lived on, that the copy of
months of `/var/lib/systemd` and NetworkManager state is what those services
expect, that sops-nix decrypts on the first impermanent boot (the host key it
derives from is tested; the decryption is not), or how Plymouth and the
greeter look when the initrd takes a moment longer. Steps 1, 3 and 4 above
exist to find those out where the cost is one reboot.
