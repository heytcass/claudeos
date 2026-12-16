# VM test for the Rust foundation: an installed machine must keep its login
# and its secrets across (a) the move to userborn + ntpd-rs
# (modules/common/users.nix, locale.nix) and (b) the move to nixos-init with
# an overlay /etc (modules/common/rust-init.nix).
#
# Why this needs a test of its own. The hosts declare no password anywhere:
# users.mutableUsers is left at its default and the hash exists only in
# /etc/shadow, put there with `passwd`. So the risky moment is not a fresh
# boot, it is an EXISTING /etc, written by the Perl activation scripts, being
# handed to userborn, and then being hidden behind an overlay. The
# auto-update VM gate cannot show either (it boots from an empty /etc every
# time), and it cannot decrypt secrets. This test can:
#
#   accounts  the real modules/common/users.nix, on a machine that first
#             boots the Perl generation and gets its password imperatively.
#   secrets   the real sops-nix module with sops-nix's own published test
#             key and test secrets file, decrypted through the SSH host key
#             exactly as modules/common/secrets.nix does. Nothing secret is
#             added to this repo.
#   boots     a real boot loader (systemd-boot) on a persistent disk, so
#             "reboot into the other entry" is an actual cold boot with that
#             entry's own initrd, not a restart of the same system.
#
# Three boot entries stand for three points in a host's life:
#
#   default     long ago: Perl user activation, Perl /etc.
#   adopted     userborn and ntpd-rs, classic /etc (the hosts from 2026-12-06,
#               and what an older generation in the boot menu still is).
#   rust-init   the repo as written: the real rust-init.nix on top of that.
#
# The sequence: Perl generation, live switch to `adopted` (what claudeos-land
# does), cold boot of `adopted`, the fence refusing a live switch to the
# overlay, the initrd refusing to seed over a directory it did not make, a
# cold boot of the Perl generation (the rollback), the first overlay boot
# seeding itself in the initrd, the fence from the overlay side, `adopted`
# again to show the classic /etc was left alone, and a second overlay boot
# that keeps its state and does not seed again.
#
# What it cannot cover: the greeter (greetd and the Quickshell client are not
# in this VM; authentication is exercised through PAM by sudo-rs instead),
# the real secrets file, NetworkManager reading the connection profile the
# seed carries over, and real hardware.
#
# Run: nix build .#rust-foundation-test -L      (needs /dev/kvm)
{ sops-nix, ... }:
let
  user = "tom";
  password = "not-a-real-password";
  assets = "${sops-nix}/pkgs/sops-install-secrets/test-assets";
  connectionRel = "NetworkManager/system-connections/home.nmconnection";
  connection = "/etc/${connectionRel}";
in
{
  name = "rust-foundation";

  nodes.machine =
    { lib, ... }:
    let
      asWritten = {
        services.userborn.enable = lib.mkOverride 40 true;
        services.ntpd-rs.enable = lib.mkOverride 40 true;
      };
    in
    {
      imports = [
        sops-nix.nixosModules.sops
        ../modules/common/users.nix
        ../modules/common/locale.nix
        ../modules/common/rust-init.nix
      ];
      _module.args.user = user;

      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
        memorySize = 1536;
        cores = 2;
      };
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      boot.loader.timeout = 0;
      system.switch.enable = true;

      # The default entry is the machine as it was before the change: Perl
      # activation for users, no ntpd-rs (qemu-vm turns timesyncd off in every
      # VM, so the daemon being replaced cannot be shown here). `adopted` is
      # the repo's modules exactly as written.
      services.userborn.enable = lib.mkForce false;
      services.ntpd-rs.enable = lib.mkForce false;
      specialisation.adopted.configuration = asWritten;

      # The two classic entries carry the module switched off (just its
      # fence); `rust-init` is the module as the hosts run it, on top of
      # `adopted`.
      claude-os.rustInit.enable = lib.mkForce false;
      specialisation.rust-init.configuration = asWritten // {
        claude-os.rustInit.enable = lib.mkOverride 40 true;
      };

      # Secrets the way the hosts get them: age identity derived from the SSH
      # host key, user-owned, mode 0400.
      services.openssh.enable = true;
      sops = {
        defaultSopsFile = "${assets}/secrets.yaml";
        secrets.test_key = {
          owner = user;
          mode = "0400";
        };
      };
    };

  testScript = ''
    USER = "${user}"
    PASSWORD = "${password}"
    PROFILE = "/nix/var/nix/profiles/system"
    SPECIAL = "grep -E ' (/proc|/dev|/dev/shm|/dev/pts|/run|/run/keys|/run/wrappers) ' /proc/mounts"


    def booted() -> str:
        return machine.succeed("readlink -f /run/booted-system").strip()


    def toplevel(spec: str | None) -> str:
        path = PROFILE
        if spec:
            path += f"/specialisation/{spec}"
        return machine.succeed(f"readlink -f {path}").strip()


    def power_cycle(spec: str | None) -> str:
        """Power off and on again, into the default entry or one specialisation's."""
        expected = toplevel(spec)
        if spec:
            entry = machine.succeed(
                f"basename $(grep -lF init={expected}/init /boot/loader/entries/*.conf)"
            ).strip()
            machine.succeed(f"bootctl set-oneshot {entry}")
        machine.shutdown()
        machine.start()
        return expected


    def cold_boot(spec: str | None) -> None:
        expected = power_cycle(spec)
        machine.wait_for_unit("multi-user.target")
        t.assertEqual(booted(), expected, "booted the wrong entry")


    def account() -> dict[str, str]:
        """Everything about the machine's identity that must not move."""
        return {
            "passwd": machine.succeed(f"getent passwd {USER}").strip(),
            "shadow": machine.succeed(f"getent shadow {USER}").strip(),
            "groups": " ".join(sorted(machine.succeed(f"id -Gn {USER}").split())),
            "host key": machine.succeed(
                "sha256sum < /etc/ssh/ssh_host_ed25519_key"
            ).strip(),
            "machine-id": machine.succeed("cat /etc/machine-id").strip(),
        }


    def check_login() -> None:
        """PAM accepts the password set before the migration, and only that."""
        machine.succeed(
            f"su {USER} -s /bin/sh -c 'echo {PASSWORD} | sudo -S -k true'"
        )
        machine.fail(f"su {USER} -s /bin/sh -c 'echo wrong | sudo -S -k true'")
        machine.wait_for_unit(f"user@{machine.succeed(f'id -u {USER}').strip()}.service")
        machine.succeed(f"test \"$(stat -c %U /home/{USER})\" = {USER}")


    def check_secret() -> None:
        machine.succeed("grep -q test_value /run/secrets/test_key")
        t.assertEqual(
            machine.succeed("stat -c '%U %a' /run/secrets/test_key").strip(),
            f"{USER} 400",
        )


    def etc_fstype() -> str:
        return machine.succeed("findmnt -n -o FSTYPE /etc || true").strip()


    def no_failed_units() -> None:
        t.assertEqual(machine.succeed("systemctl --failed --no-legend").strip(), "")


    machine.wait_for_unit("multi-user.target")

    with subtest("Perl generation: imperative password, host-key secrets"):
        machine.fail("test -e /var/lib/userborn")
        machine.succeed("test -e /var/lib/nixos/uid-map")
        machine.succeed(f"echo '{USER}:{PASSWORD}' | chpasswd")
        # The host key sops-nix's test secrets are encrypted to, installed
        # the way a real host key exists: a plain file in /etc/ssh.
        machine.succeed(
            "install -m 600 ${assets}/ssh-ed25519-key /etc/ssh/ssh_host_ed25519_key"
        )
        machine.succeed("/run/current-system/activate")
        check_secret()
        check_login()
        before = account()
        t.assertIn("wheel", before["groups"].split())
        t.assertIn("kvm", before["groups"].split())
        t.assertTrue(
            before["shadow"].split(":")[1].startswith("$y$"),
            "the test password did not land in /etc/shadow",
        )

    with subtest("live switch to userborn + ntpd-rs keeps the account"):
        machine.succeed(
            "/run/booted-system/specialisation/adopted/bin/switch-to-configuration test 2>&1 | tee /dev/stderr"
        )
        machine.succeed("systemctl is-active userborn.service")
        machine.succeed("test -d /var/lib/userborn")
        machine.succeed(
            "journalctl -u userborn-import-legacy.service --grep 'previous-userborn.json'"
        )
        t.assertEqual(account(), before)
        check_login()
        machine.succeed("systemctl is-active sops-install-secrets.service")
        check_secret()

    with subtest("live switch starts ntpd-rs"):
        machine.wait_for_unit("ntpd-rs.service")
        machine.succeed("ntp-ctl status")

    with subtest("cold boot of the new generation"):
        cold_boot("adopted")
        machine.succeed("systemctl is-active userborn.service")
        t.assertEqual(account(), before)
        check_login()
        # /run is fresh: this is sops-install-secrets.service doing the work
        # at boot, ordered after userborn so the owner already exists.
        machine.succeed("systemctl is-active sops-install-secrets.service")
        check_secret()
        # This VM has no DNS, which to ntpd-rs is an offline laptop: it has to
        # stay up, and stay quiet about every retry (locale.nix, log-level).
        machine.wait_for_unit("ntpd-rs.service")
        machine.sleep(5)
        machine.succeed("systemctl is-active ntpd-rs.service")
        machine.fail(
            "journalctl -b -u ntpd-rs.service --grep 'error while resolving source address'"
        )
        no_failed_units()
        special_default = machine.succeed(SPECIAL)

    with subtest("overlay system: a running classic /etc cannot be switched to it"):
        # A saved network, the way NetworkManager keeps one, for the seed to
        # carry across.
        machine.succeed(
            "install -d -m 700 /etc/NetworkManager/system-connections",
            "echo psk=not-a-real-key > ${connection}",
            "chmod 600 ${connection}",
        )
        machine.fail("test -e /.rw-etc")
        out = machine.fail(
            f"{PROFILE}/specialisation/rust-init/bin/switch-to-configuration test 2>&1"
        )
        t.assertIn("cannot be activated live", out)
        t.assertEqual(etc_fstype(), "")

    with subtest("overlay system: the initrd refuses to seed over an unexplained upper"):
        machine.succeed("mkdir -p /.rw-etc/upper && touch /.rw-etc/upper/stray")
        power_cycle("rust-init")
        machine.wait_for_console_text("refusing to seed over it", timeout=180)
        machine.wait_for_console_text("emergency|Emergency", timeout=60)
        machine.crash()

    with subtest("rollback: the Perl generation still accepts the password"):
        machine.start()
        machine.wait_for_unit("multi-user.target")
        t.assertEqual(booted(), toplevel(None), "the one-shot entry was not consumed")
        machine.fail("systemctl is-active userborn.service")
        t.assertEqual(account(), before)
        check_login()
        check_secret()
        machine.succeed("rm -rf /.rw-etc")

    with subtest("overlay system: first boot seeds /etc in the initrd"):
        cold_boot("rust-init")
        t.assertEqual(etc_fstype(), "overlay")
        marker = machine.succeed("cat /.rw-etc/.claudeos-seeded").strip()
        print(marker)
        t.assertIn("in the initrd for " + toplevel("rust-init"), marker)
        # nixos-init, not the bash prepare-root.
        machine.fail("test -e /run/booted-system/prepare-root")
        machine.succeed(f"test -e {PROFILE}/prepare-root")
        # The seeded state, with its modes, came from the on-disk /etc.
        machine.succeed("test -s /.rw-etc/upper/shadow")
        machine.succeed("test -s /.rw-etc/upper/ssh/ssh_host_ed25519_key")
        t.assertEqual(
            machine.succeed(
                "cd /.rw-etc/upper && stat -c '%a %U' NetworkManager/system-connections ${connectionRel}"
            ).split("\n")[:2],
            ["700 root", "600 root"],
        )
        machine.succeed("grep -q psk=not-a-real-key ${connection}")
        # Generated files stay out: they belong to the erofs layer, and a
        # copy up here would shadow every later generation's version.
        machine.succeed("test -e /etc/sudoers")
        machine.fail("test -e /.rw-etc/upper/sudoers")
        machine.fail("test -e /etc/static")
        machine.succeed("systemctl is-active userborn.service")
        t.assertEqual(account(), before)
        check_login()
        machine.succeed("systemctl is-active sops-install-secrets.service")
        check_secret()
        machine.wait_for_unit("ntpd-rs.service")
        no_failed_units()
        special_overlay = machine.succeed(SPECIAL)
        print("special filesystems, classic /etc:\n" + special_default)
        print("special filesystems, nixos-init:\n" + special_overlay)
        print(machine.succeed("cat /proc/sys/kernel/modprobe /sys/module/firmware_class/parameters/path; readlink /bin/sh /usr/bin/env"))

    with subtest("overlay system: fence, overlay side"):
        for target in [f"{PROFILE}/specialisation/adopted", PROFILE]:
            out = machine.fail(f"{target}/bin/switch-to-configuration test 2>&1")
            t.assertIn("This boot runs with an overlay /etc", out)
        t.assertEqual(etc_fstype(), "overlay")
        # Staging a classic generation for the next boot is not a crossing
        # (it is how the option is turned off).
        machine.succeed(f"{PROFILE}/bin/switch-to-configuration boot 2>&1 | tee /dev/stderr")
        t.assertEqual(etc_fstype(), "overlay")
        # A switch that stays on the overlay is the everyday path.
        machine.succeed(
            "/run/booted-system/bin/switch-to-configuration test 2>&1 | tee /dev/stderr"
        )
        t.assertEqual(etc_fstype(), "overlay")
        t.assertEqual(account(), before)
        machine.succeed("touch /etc/written-on-the-overlay")

    with subtest("rollback: the classic /etc was never touched"):
        cold_boot("adopted")
        t.assertEqual(etc_fstype(), "")
        machine.fail("test -e /etc/written-on-the-overlay")
        machine.succeed("test -e /.rw-etc/upper/written-on-the-overlay")
        t.assertEqual(account(), before)
        check_login()
        check_secret()
        no_failed_units()

    with subtest("overlay system: a later boot keeps its /etc and does not seed again"):
        cold_boot("rust-init")
        t.assertEqual(machine.succeed("cat /.rw-etc/.claudeos-seeded").strip(), marker)
        machine.succeed("test -e /etc/written-on-the-overlay")
        t.assertEqual(account(), before)
        check_login()
        check_secret()
        no_failed_units()
  '';
}
