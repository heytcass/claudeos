# modules/common/rust-init.nix — the nixos-init experiment, as a boot entry.
#
# `claude-os.rustInit.enable` adds ONE extra boot-menu entry,
# "rust-init", that boots this same system with:
#
#   system.nixos-init.enable    Rust replaces the bash prepare-root/activate
#                               pair that runs between the initrd and systemd.
#                               Activation scripts no longer run AT BOOT (they
#                               still run on a switch).
#   system.etc.overlay.enable   /etc is an overlayfs: an erofs image built
#                               with the generation underneath, a writable
#                               directory (/.rw-etc/upper) on top. nixos-init
#                               requires it; upstream marks it experimental.
#
# The default entry is the same system it was without the option. This is the
# "run the experiment" half of PHILOSOPHY.md's blast-radius rule: the failure
# is wide (it is the boot path) and upstream says so, so it gets its own boot
# entry instead of the default, plus the paperwork in docs/RUST-INIT.md and
# docs/known-issues.md. Exit: delete the option line from the host.
#
# Why mutable = true. NetworkManager writes connection profiles and
# resolv.conf into /etc, `passwd` rewrites /etc/shadow (the only place the
# login password lives; no password is declared in this repo), systemd
# commits /etc/machine-id, sshd keeps its host keys there and sops-nix reads
# one of them as its age identity. A read-only /etc would need a persistence
# story for each of those first; that is a different experiment.
#
# THE PROBLEM THIS MODULE EXISTS TO SOLVE. The overlay is mounted over /etc,
# so everything already on disk in /etc is hidden behind it, and the upper
# directory starts empty. On a machine installed the ordinary way that means
# the experiment would boot with no /etc/shadow (userborn then creates the
# account locked: nobody can log in), no SSH host key (sops-nix cannot decrypt:
# every secret is missing), a new machine-id and no saved networks. None of
# that is reported as an error. So:
#
#   seed    claudeos-rust-init-seed.service runs in the DEFAULT system, where
#           a failure is a failed unit on a machine that still works. Once, it
#           copies the real state out of /etc (every regular file that is not
#           one of NixOS's own generated copies) into /.rw-etc/upper and
#           leaves a marker.
#   guard   the experiment's initrd refuses to continue without that marker.
#           It stops at a named unit instead of booting a machine with no
#           accounts.
#   fence   the two kinds of /etc cannot be switched between on a running
#           system: the default generation's Perl /etc setup would write into
#           the overlay, and the experiment's would mount an overlay over a
#           live /etc. A pre-switch check on each side refuses the crossing.
#           `nixos-rebuild boot` is unaffected.
#
# After the seed the two /etc trees are separate on purpose: nothing the
# experiment does can reach the default entry's /etc, which is what makes
# "reboot and pick the default entry" a complete rollback. The price is that
# a password change or a newly joined network made on one side is not seen by
# the other. To re-seed, from the default entry:
#   sudo rm -rf /.rw-etc && sudo systemctl start claudeos-rust-init-seed
#
# tests/rust-foundation.nix boots all of this for real (seed, guard, fence,
# and the experiment itself with the password and a secret intact).
{
  lib,
  config,
  pkgs,
  ...
}:

let
  cfg = config.claude-os.rustInit;

  stateDir = "/.rw-etc";
  marker = "${stateDir}/.claudeos-seeded";
  findmnt = "${pkgs.util-linux}/bin/findmnt";

  # Which side of the fence is the RUNNING system on?
  etcIsOverlay = ''[ "$(${findmnt} -n -o FSTYPE /etc 2>/dev/null || true)" = overlay ]'';

  # `boot` and `dry-activate` do not touch the running /etc.
  fencePreamble = ''
    case "''${2-}" in
      boot | dry-activate) exit 0 ;;
    esac
  '';
in
{
  options.claude-os.rustInit = {
    enable = lib.mkEnableOption ''
      the "rust-init" boot entry: this system booted by nixos-init with an
      overlay /etc. The default entry is unchanged. See docs/RUST-INIT.md
    '';

    active = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      description = "Set only inside the rust-init specialisation itself.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        specialisation.rust-init.configuration.claude-os.rustInit.active = true;
      }

      # ---- The default system: seed the experiment, hold the fence ---------
      (lib.mkIf (!cfg.active) {
        systemd.services.claudeos-rust-init-seed = {
          description = "Seed the rust-init boot entry's /etc from this system's /etc";
          wantedBy = [ "multi-user.target" ];
          unitConfig.ConditionPathExists = "!${marker}";
          serviceConfig.Type = "oneshot";
          path = [
            pkgs.coreutils
            pkgs.findutils
            pkgs.gnugrep
          ];
          script = ''
            set -euo pipefail

            # Only ever seed from a real on-disk /etc.
            if ${etcIsOverlay}; then
              echo "/etc is an overlay: this is not the default system, refusing to seed" >&2
              exit 1
            fi
            # An empty upper directory is the initrd's own mkdir from a boot the
            # guard stopped; anything else with no marker is not ours to
            # overwrite.
            rmdir ${stateDir}/upper 2>/dev/null || true
            if [ -e ${stateDir}/upper ]; then
              echo "${stateDir}/upper exists without ${marker}; remove ${stateDir} to re-seed" >&2
              exit 1
            fi

            staging=${stateDir}/upper.seeding
            rm -rf "$staging"
            mkdir -p -m 0755 ${stateDir} "$staging"

            # State is every regular file under /etc that NixOS did not put
            # there: generated entries are symlinks into /etc/static, and the
            # few that have to be real copies are listed in /etc/.clean.
            # --parents with -a carries each directory's owner and mode too
            # (NetworkManager/system-connections is 0700).
            cd /etc
            copied=0
            while IFS= read -r -d "" file; do
              rel=''${file#./}
              if [ -e /etc/.clean ] && grep -Fxq -- "$rel" /etc/.clean; then
                continue
              fi
              cp -a --parents -- "$rel" "$staging/"
              copied=$((copied + 1))
            done < <(find . -xdev -type f \
              ! -path ./.clean ! -path ./.updated ! -path ./.pwd.lock \
              -print0)

            # The three the experiment cannot boot usefully without.
            for must in shadow passwd machine-id; do
              if [ ! -s "$staging/$must" ]; then
                echo "seed is missing /etc/$must, not publishing it" >&2
                exit 1
              fi
            done

            mv -T "$staging" ${stateDir}/upper
            printf 'seeded %s from %s (%s files)\n' \
              "$(date -Iseconds)" "$(readlink -f /run/current-system)" "$copied" > ${marker}
            echo "seeded ${stateDir}/upper with $copied files"
          '';
        };

        system.preSwitchChecks.rustInitFence = ''
          ${fencePreamble}
          if ${etcIsOverlay}; then
            echo "This boot is the rust-init entry (overlay /etc). Activating the default"
            echo "system from here would run its /etc setup on top of the overlay."
            echo "Either: nixos-rebuild switch --specialisation rust-init"
            echo "    or: nixos-rebuild boot, then reboot into the default entry."
            exit 1
          fi
        '';
      })

      # ---- The experiment itself -------------------------------------------
      (lib.mkIf cfg.active {
        system.nixos-init.enable = true;
        system.etc.overlay = {
          enable = true;
          mutable = true;
        };

        # Name the running entry so a rebuild from inside it switches the
        # rust-init specialisation instead of tripping the fence. nh reads
        # /etc/specialisation on its own (its documented convention), so
        # `rebuild` needs no flag; claudeos-land reads the same file.
        environment.etc.specialisation.text = "rust-init";

        # Fail closed, by name, when the seed is not there. A failed assert on
        # a unit initrd-fs.target requires stops the initrd before switch-root;
        # the console shows this description. Recovery is the default entry.
        boot.initrd.systemd.services.claudeos-rust-init-seed-check = {
          description = "rust-init: /etc seed present (if this fails, boot the default entry once and try again)";
          requiredBy = [ "initrd-fs.target" ];
          before = [
            "rw-etc.service"
            "initrd-fs.target"
          ];
          unitConfig = {
            DefaultDependencies = false;
            RequiresMountsFor = "/sysroot";
            AssertPathExists = "/sysroot${marker}";
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "/bin/mkdir -p /sysroot${stateDir}";
          };
        };

        system.preSwitchChecks.rustInitFence = ''
          ${fencePreamble}
          if ! ${etcIsOverlay}; then
            echo "rust-init can only be entered from the boot menu: activating it on a"
            echo "running system would mount an overlay over the live /etc."
            echo "Reboot and pick the rust-init entry instead."
            exit 1
          fi
        '';

        # The smoke-test VM starts from an empty tmpfs: there is no installed
        # /etc to seed from and nothing to protect, so the guard would only
        # stop it.
        virtualisation.vmVariant.boot.initrd.systemd.services.claudeos-rust-init-seed-check.enable =
          lib.mkVMOverride false;
      })
    ]
  );
}
