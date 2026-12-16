# VM test for claude-os.impermanence (modules/common/impermanence.nix): a root
# that is reset every boot, on the real disk layout.
#
# A mistake in that module costs the owner their login, their Wi-Fi keys or
# the key that decrypts every secret, so the option ships off and this is the
# proof it has to pass first. It runs the real modules, unmodified:
#
#   disk    modules/common/disko.nix formats a second disk exactly as
#           install-with-disko.sh would, and the two subvolumes an older
#           install lacks are then deleted so the migration has work to do.
#           The mounts in both btrfs-root boots are the ones disko and the
#           impermanence module generate, not copies written for the test.
#   boot    systemd-boot, three entries. The VM's own image is the "installer";
#           `persistent` boots the disk with the option off (today's hosts);
#           `impermanent` boots it with the option on.
#   users   modules/common/users.nix, so the account, sudo-rs and
#           `users.mutableUsers` are what the hosts have. The password is set
#           with chpasswd, the way the owner's was.
#
# What it cannot cover: sops-nix (no key to decrypt with, though the host key
# it derives from is checked), Bluetooth/Wi-Fi/fwupd state on real hardware,
# Plymouth and the greeter, and the size and age of a root that has been lived
# on for months.
#
# Run: nix build .#impermanence-test -L      (needs /dev/kvm)
{ lib, ... }:
let
  user = "alice";
  password = "first-password";
  newPassword = "second-password";
in
{
  name = "impermanence";

  # The modules take `user` the way lib/mkSystem.nix passes it.
  node.specialArgs = { inherit user; };

  nodes.machine =
    { config, pkgs, ... }:
    let
      # A boot from the formatted disk: drop the test VM's own filesystem
      # table so the real one (disko's, plus the module's) applies, and add
      # back only what the harness needs.
      onDisk = {
        virtualisation.fileSystems = lib.mkForce { };
        fileSystems."/nix/store" = {
          device = "nix-store";
          fsType = "virtiofs";
          neededForBoot = true;
          options = [ "ro" ];
        };
        # The boot loader lives on the VM image's ESP, not the one disko made.
        fileSystems."/boot".device = lib.mkForce config.virtualisation.bootPartition;
      };
    in
    {
      imports = [
        ../modules/common/boot.nix
        ../modules/common/disko.nix
        ../modules/common/users.nix
        ../modules/common/networking.nix
        ../modules/common/snapshots.nix
        ../modules/common/impermanence.nix
      ];

      disko.devices.disk.main.device = "/dev/vdb";

      virtualisation = {
        emptyDiskImages = [ 4096 ];
        useBootLoader = true;
        useEFIBoot = true;
        mountHostNixStore = true;
        writableStore = false;
        # Other builds share this machine.
        memorySize = 1536;
        cores = 2;
      };

      # One directory and one file beyond the module's own list.
      claude-os.impermanence.persistDirectories = [ "/var/lib/kept" ];
      claude-os.impermanence.persistFiles = [ "/etc/kept-file" ];

      specialisation.persistent.configuration = onDisk;
      specialisation.impermanent.configuration = {
        imports = [ onDisk ];
        claude-os.impermanence.enable = true;
        # Low, so the age-based pruning is reachable in three boots.
        claude-os.impermanence.oldRoots.keepAtLeast = 1;
      };

      environment.systemPackages = [ pkgs.btrfs-progs ];
      # Nothing to associate with, and the test driver's NIC is not a dock.
      networking.networkmanager.unmanaged = [ "interface-name:eth*" ];
    };

  testScript =
    { nodes, ... }:
    let
      format = nodes.machine.system.build.formatScript;
      disk = "/dev/disk/by-partlabel/disk-main-root";
    in
    ''
      import re

      toplevels = {
          "persistent": "${nodes.machine.specialisation.persistent.configuration.system.build.toplevel}",
          "impermanent": "${nodes.machine.specialisation.impermanent.configuration.system.build.toplevel}",
      }

      def boot_entry(name):
          # Entry files have hashed names; find the one that boots this
          # specialisation by what it points at.
          match = machine.succeed(
              f"cd /boot/loader/entries && grep -lE 'specialisation[-/]{name}|{toplevels[name]}' *.conf || (head -n 20 *.conf >&2; false)"
          ).split()
          assert len(match) == 1, f"no single boot entry for {name}: {match}"
          return match[0]

      def reboot_into(name=None, oneshot=False):
          if name is not None:
              verb = "set-oneshot" if oneshot else "set-default"
              machine.succeed(f"bootctl {verb} {boot_entry(name)}")
          machine.succeed("sync")
          machine.shutdown()
          machine.start()

      def up():
          machine.wait_for_unit("multi-user.target")
          machine.wait_for_unit("sshd.service")

      def root_subvolume():
          return machine.succeed("findmnt -no SOURCE /").strip()

      def top(cmd):
          # Run a command with the btrfs top level mounted at /mnt.
          return machine.succeed(
              f"mkdir -p /mnt && mount -o subvolid=5 ${disk} /mnt && ( {cmd} ); rc=$?; umount /mnt; exit $rc"
          )

      def password_works(pw):
          machine.succeed("sudo -u ${user} sudo -K")
          return machine.execute(f"echo '{pw}' | sudo -u ${user} sudo -S true")[0] == 0

      def no_failed_units():
          machine.wait_until_succeeds("! systemctl is-system-running | grep -qx starting", timeout=120)
          failed = machine.succeed("systemctl --failed --no-legend --plain").strip()
          assert failed == "", f"failed units:\n{failed}"

      def identity():
          return (
              machine.succeed("cat /etc/machine-id").strip(),
              machine.succeed("cat /etc/ssh/ssh_host_ed25519_key.pub").strip(),
              machine.succeed("sha256sum < /etc/ssh/ssh_host_ed25519_key").strip(),
          )

      machine.start()
      machine.wait_for_unit("multi-user.target")

      with subtest("a fresh install gets @persist and @blank, unmounted"):
          machine.succeed("${format} >&2")
          subvols = top("btrfs subvolume list /mnt")
          print(subvols)
          for name in ["@", "@home", "@nix", "@log", "@persist", "@blank"]:
              assert re.search(rf" path {name}$", subvols, re.M), f"{name} missing after disko format"
          # The hosts were installed before those two existed.
          top("btrfs subvolume delete /mnt/@persist /mnt/@blank")

      with subtest("an unmigrated disk refuses the impermanent boot and is left alone"):
          reboot_into("impermanent", oneshot=True)
          machine.wait_for_console_text("this disk has not been migrated")
          machine.crash()
          machine.start()
          machine.wait_for_unit("multi-user.target")
          subvols = top("btrfs subvolume list /mnt")
          assert "@ephemeral" not in subvols and "@old-roots" not in subvols, subvols

      with subtest("persistent root: the machine as it is today"):
          reboot_into("persistent")
          up()
          assert root_subvolume().endswith("[/@]"), root_subvolume()
          machine.succeed("echo '${user}:${password}' | chpasswd")
          assert password_works("${password}")
          # An installed machine has a home directory on @home; a disk
          # formatted a minute ago does not.
          machine.succeed("install -d -m 0700 -o ${user} -g users /home/${user}")
          machine.succeed(
              "mkdir -p /var/lib/kept /var/lib/unlisted",
              "echo kept > /var/lib/kept/data",
              "echo unlisted > /var/lib/unlisted/data",
              "echo kept-file > /etc/kept-file",
              "echo scratch > /root/scratch",
          )
          before = identity()
          shadow_before = machine.succeed("sha256sum < /etc/shadow")
          no_failed_units()

      with subtest("audit: lists what a reset would lose, and only that"):
          machine.succeed("systemctl start claudeos-impermanence-audit.service")
          report = machine.succeed("cat /var/lib/claudeos-impermanence-audit/report.txt")
          print(report)
          assert "Root reset is OFF" in report
          assert re.search(r" /var/lib/unlisted$", report, re.M), "unlisted state not reported"
          assert re.search(r" /root$", report, re.M), "/root not reported"
          for kept in ["/var/lib/kept", "/etc/kept-file", "/etc/machine-id", "/etc/ssh", "/var/lib/systemd", "/var/lib/nixos", "/etc/passwd", "/etc/shadow"]:
              assert not re.search(rf" {kept}(/|$)", report, re.M), f"{kept} is persisted or generated but was reported"
          assert machine.succeed("stat -c %a /var/lib/claudeos-impermanence-audit/report.txt").strip() == "644"
          notice = machine.succeed("cat /var/lib/claudeos-impermanence-audit/notice")
          assert "unpersisted paths" in notice and len(notice.splitlines()) == 2, notice
          # Same paths again: no new notice. A new path: one.
          machine.succeed("echo more >> /var/lib/unlisted/data; systemctl start claudeos-impermanence-audit.service")
          assert machine.succeed("cat /var/lib/claudeos-impermanence-audit/notice") == notice, "notice rewritten with no new path"
          machine.succeed("mkdir /var/lib/another && echo x > /var/lib/another/x && sleep 1 && systemctl start claudeos-impermanence-audit.service")
          second = machine.succeed("cat /var/lib/claudeos-impermanence-audit/notice")
          assert second != notice and "1 new" in second and "/var/lib/another" in second, second
          # Unprivileged, it still runs and says what it could not read.
          as_user = machine.succeed("sudo -u ${user} claudeos-impermanence-audit")
          assert "Could not read" in as_user, as_user

      with subtest("migrate: the dry run changes nothing"):
          plan = machine.succeed("claudeos-impermanence-migrate")
          print(plan)
          assert "Dry run" in plan and "would  create @persist" in plan and "would  save the password hash of ${user}" in plan
          subvols = top("btrfs subvolume list /mnt")
          assert "@persist" not in subvols and "@blank" not in subvols, subvols
          unprivileged = machine.succeed("sudo -u ${user} claudeos-impermanence-migrate")
          assert "Not root" in unprivileged
          machine.fail("sudo -u ${user} claudeos-impermanence-migrate --apply")

      with subtest("migrate --apply: copies, verifies, marks ready, leaves the root alone"):
          applied = machine.succeed("claudeos-impermanence-migrate --apply")
          print(applied)
          assert "did    wrote the ready marker" in applied
          top(
              "set -e; "
              "grep -qx kept /mnt/@persist/var/lib/kept/data; "
              "grep -qx kept-file /mnt/@persist/etc/kept-file; "
              "cmp /etc/machine-id /mnt/@persist/etc/machine-id; "
              "cmp /etc/ssh/ssh_host_ed25519_key /mnt/@persist/etc/ssh/ssh_host_ed25519_key; "
              "test \"$(stat -c %a /mnt/@persist/etc/ssh/ssh_host_ed25519_key)\" = 600; "
              "test \"$(stat -c %a /mnt/@persist/passwords/${user})\" = 600; "
              "test \"$(cat /mnt/@persist/passwords/${user})\" = \"$(getent shadow ${user} | cut -d: -f2)\"; "
              "test -e /mnt/@persist/.impermanence-ready; "
              "test -z \"$(ls -A /mnt/@blank)\"; "
              "test \"$(btrfs property get -ts /mnt/@blank ro)\" = ro=true; "
              "test ! -e /mnt/@persist/var/lib/unlisted; "
              "test ! -e /mnt/@ephemeral"
          )
          # The running root was not touched.
          machine.succeed("grep -q unlisted /var/lib/unlisted/data && grep -qx scratch /root/scratch")
          assert machine.succeed("sha256sum < /etc/shadow") == shadow_before
          again = machine.succeed("claudeos-impermanence-migrate --apply")
          print(again)
          assert "FAIL" not in again and "ready marker present" in again
          assert "did    created" not in again and "did    saved" not in again, "second run redid work"
          # An ancient set-aside root with a nested subvolume, for the pruning check.
          top("btrfs subvolume create /mnt/@old-roots/2020-01-01T00-00-00Z && btrfs subvolume create /mnt/@old-roots/2020-01-01T00-00-00Z/.snapshots")

      with subtest("first impermanent boot: declared state is there, the rest is not"):
          reboot_into("impermanent")
          up()
          assert root_subvolume().endswith("[/@ephemeral]"), root_subvolume()
          machine.fail("test -e /var/lib/unlisted")
          machine.fail("test -e /root/scratch")
          machine.succeed("grep -qx kept /var/lib/kept/data", "grep -qx kept-file /etc/kept-file")
          assert identity() == before, "machine-id or SSH host key changed"
          assert password_works("${password}"), "password login broke"
          assert not password_works("wrong-password")
          no_failed_units()
          print(machine.succeed("findmnt -t btrfs,none -o TARGET,SOURCE | cat; systemd-analyze"))
          # snapper's root config now snapshots the persisted state.
          machine.succeed("snapper -c root create -d test && snapper -c root list >&2 && test -d /persist/.snapshots/1")
          machine.succeed(
              "echo second > /var/lib/kept/second",
              "echo lost > /var/lib/lost-next-boot",
              "echo wiped > /root/wiped",
          )
          # A password changed here must survive the reset too.
          machine.succeed("echo '${user}:${newPassword}' | chpasswd")
          machine.wait_until_succeeds(
              "test \"$(cat /persist/passwords/${user})\" = \"$(getent shadow ${user} | cut -d: -f2)\"", timeout=30
          )
          # While it is on, the audit reports what the next boot will drop.
          machine.succeed("systemctl start claudeos-impermanence-audit.service")
          report = machine.succeed("cat /var/lib/claudeos-impermanence-audit/report.txt")
          assert "Root reset is ON" in report and re.search(r" /var/lib/lost-next-boot$", report, re.M), report

      with subtest("second impermanent boot"):
          reboot_into()
          up()
          assert root_subvolume().endswith("[/@ephemeral]")
          machine.fail("test -e /var/lib/lost-next-boot")
          machine.fail("test -e /root/wiped")
          machine.succeed("grep -qx kept /var/lib/kept/data", "grep -qx second /var/lib/kept/second", "grep -qx kept-file /etc/kept-file")
          assert identity() == before, "machine-id or SSH host key changed"
          assert password_works("${newPassword}"), "changed password did not survive"
          assert not password_works("${password}")
          no_failed_units()
          # The root just left behind is kept, with what was on it.
          olds = top("ls -1 /mnt/@old-roots").split()
          print(olds)
          real = [o for o in olds if re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d-\d\d-\d\dZ", o) and not o.startswith("2020")]
          assert len(real) == 1, olds
          top(f"grep -qx wiped /mnt/@old-roots/{real[0]}/root/wiped && grep -qx lost /mnt/@old-roots/{real[0]}/var/lib/lost-next-boot")
          # ...and the ancient one, nested subvolume and all, is gone.
          assert "2020-01-01T00-00-00Z" not in olds, olds

      with subtest("third impermanent boot: young old roots outlive keepAtLeast"):
          reboot_into()
          up()
          assert identity() == before
          no_failed_units()
          olds = top("ls -1 /mnt/@old-roots").split()
          assert len(olds) == 2 and real[0] in olds, olds
          # A real login on the console, through PAM and /etc/shadow.
          machine.wait_until_tty_matches("1", "login: ")
          machine.send_chars("${user}\n")
          machine.wait_until_tty_matches("1", "Password: ")
          machine.send_chars("${newPassword}\n")
          machine.wait_until_succeeds("pgrep -u ${user} fish", timeout=60)

      with subtest("the way back: a generation with the option off boots the untouched @"):
          reboot_into("persistent")
          up()
          assert root_subvolume().endswith("[/@]"), root_subvolume()
          machine.succeed("grep -q unlisted /var/lib/unlisted/data && grep -qx scratch /root/scratch")
          assert identity() == before
          assert password_works("${password}"), "the persistent root lost its own password"
          # Migrating again from here must not put this root's older password
          # over the newer saved one.
          machine.succeed("claudeos-impermanence-migrate --apply >&2")
          saved = top("cat /mnt/@persist/passwords/${user}").strip()
          assert saved != machine.succeed("getent shadow ${user} | cut -d: -f2").strip(), "newer saved password was overwritten"
    '';
}
