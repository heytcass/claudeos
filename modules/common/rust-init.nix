# modules/common/rust-init.nix — nixos-init and an overlay /etc, as THE boot path.
#
# `claude-os.rustInit.enable` (on by default, both hosts) boots the system with:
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
# History. From 2026-12-06 this was one extra boot entry on gti, a
# specialisation beside the classic default (PHILOSOPHY.md's blast-radius
# rule: it is the boot path and upstream calls the overlay experimental). gti
# ran it daily from 2026-12-07 with no failed unit, and on 2026-12-16 it was
# promoted to the default on both hosts with no fallback entry: rollback is an
# older generation in the boot menu. docs/RUST-INIT.md has the record.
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
# the first overlay boot would come up with no /etc/shadow (userborn then
# creates the account locked: nobody can log in), no SSH host key (sops-nix
# cannot decrypt: every secret is missing), a new machine-id and no saved
# networks. None of that is reported as an error. So:
#
#   seed    claudeos-rust-init-seed runs in the INITRD, after /sysroot is
#           mounted and before the overlay hides the on-disk /etc. Once (it
#           is skipped when the marker exists), it copies every regular file
#           in the on-disk /etc that is not one of NixOS's own generated
#           copies into /.rw-etc/upper and leaves a marker. If it cannot (no
#           /etc/shadow, an unexplained upper directory) the boot stops at
#           that named unit instead of reaching a machine with no accounts.
#           Recovery is an older generation from the boot menu.
#   fence   a running system cannot be switched between the two kinds of
#           /etc: a classic generation's Perl /etc setup would write into the
#           overlay, and an overlay generation's activation would mount an
#           overlay over a live /etc. A pre-switch check refuses the crossing
#           in both directions; it stays in place with the option OFF so the
#           exit is fenced too. `nixos-rebuild boot` is unaffected.
#
# gti was seeded on 2026-12-07 by the seed unit's earlier home (the classic
# default system); its marker is what the initrd checks, so it never seeds
# again. transporter seeds itself at its first boot of this generation.
#
# After the seed the on-disk /etc is frozen: nothing writes it while the
# overlay is mounted. Booting an older, classic generation finds it exactly as
# it was at the seed, which is what makes that a complete rollback, and also
# what it costs: password changes and newly joined networks since then live
# only in the overlay. To re-seed (back to the on-disk state), see
# docs/RUST-INIT.md.
#
# tests/rust-foundation.nix boots all of this for real (seed, refusal, fence
# both ways, rollback, and the overlay system with the password and a secret
# intact).
{
  lib,
  config,
  pkgs,
  ...
}:

let
  cfg = config.claude-os.rustInit;

  stateDir = ".rw-etc";
  markerName = ".claudeos-seeded";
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
  options.claude-os.rustInit.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Boot by nixos-init with an overlay /etc (seeded once, in the initrd,
      from the on-disk /etc). Turning it off returns to the bash/Perl path;
      apply that with `nixos-rebuild boot` and reboot (the fence refuses a
      live switch). See docs/RUST-INIT.md.
    '';
  };

  config = lib.mkMerge [
    # ---- Classic /etc: only the fence, so leaving is a reboot, not a switch --
    (lib.mkIf (!cfg.enable) {
      system.preSwitchChecks.rustInitFence = ''
        ${fencePreamble}
        if ${etcIsOverlay}; then
          echo "This boot runs with an overlay /etc (nixos-init). Activating a classic"
          echo "generation from here would run its Perl /etc setup on top of the overlay."
          echo "Use: nixos-rebuild boot, then reboot."
          exit 1
        fi
      '';
    })

    # ---- The boot path ---------------------------------------------------
    (lib.mkIf cfg.enable {
      system.nixos-init.enable = true;
      system.etc.overlay = {
        enable = true;
        mutable = true;
      };

      # An ephemeral root would take /.rw-etc with it every boot, and its
      # fresh /etc is empty: the seed would stop every boot. The two need a
      # persistence decision for /.rw-etc first. `or false`: the rust-foundation
      # test imports this module without impermanence.nix.
      assertions = [
        {
          assertion = !(config.claude-os.impermanence.enable or false);
          message = "claude-os.rustInit and claude-os.impermanence are not combined yet: /.rw-etc (the overlay /etc's state) lives on the root that impermanence resets. See docs/RUST-INIT.md.";
        }
      ];

      # The seed needs find and grep; coreutils and bash are already there.
      boot.initrd.systemd.initrdBin = [
        pkgs.findutils
        pkgs.gnugrep
      ];

      boot.initrd.systemd.services.claudeos-rust-init-seed = {
        description = "rust-init: seed /etc state from the on-disk /etc (if this fails, boot an older generation)";
        requiredBy = [ "initrd-fs.target" ];
        before = [
          "rw-etc.service"
          "initrd-fs.target"
        ];
        unitConfig = {
          DefaultDependencies = false;
          RequiresMountsFor = "/sysroot";
          ConditionPathExists = "!/sysroot/${stateDir}/${markerName}";
        };
        serviceConfig.Type = "oneshot";
        script = ''
          set -euo pipefail
          export PATH=/bin

          state=/sysroot/${stateDir}
          marker=$state/${markerName}

          # Seeding is the first thing that ever creates $state/upper. One that
          # exists without the marker is not ours to overwrite (a re-seed half
          # done by hand, or something unexpected): stop and let a human look.
          if [ -e "$state/upper" ]; then
            echo "$state/upper exists without $marker; refusing to seed over it (docs/RUST-INIT.md, re-seed)" >&2
            exit 1
          fi

          staging=$state/upper.seeding
          rm -rf "$staging"
          mkdir -p -m 0755 "$state" "$staging"

          # State is every regular file under the on-disk /etc that NixOS did
          # not put there: generated entries are symlinks into /etc/static, and
          # the few that have to be real copies are listed in /etc/.clean.
          # --parents with -a carries each directory's owner and mode too
          # (NetworkManager/system-connections is 0700).
          cd /sysroot/etc
          copied=0
          while IFS= read -r -d "" file; do
            rel=''${file#./}
            if [ -e .clean ] && grep -Fxq -- "$rel" .clean; then
              continue
            fi
            cp -a --parents -- "$rel" "$staging/"
            copied=$((copied + 1))
          done < <(find . -xdev -type f \
            ! -path ./.clean ! -path ./.updated ! -path ./.pwd.lock \
            -print0)

          # The three the system cannot boot usefully without.
          for must in shadow passwd machine-id; do
            if [ ! -s "$staging/$must" ]; then
              echo "the on-disk /etc has no $must, not seeding from it" >&2
              exit 1
            fi
          done

          init=unknown
          for o in $(</proc/cmdline); do
            case $o in init=*) init=''${o#init=} ;; esac
          done

          mv -T "$staging" "$state/upper"
          printf 'seeded %s in the initrd for %s (%s files)\n' \
            "$(date -Iseconds)" "$init" "$copied" > "$marker"
          sync
          echo "seeded $state/upper with $copied files"
        '';
      };

      system.preSwitchChecks.rustInitFence = ''
        ${fencePreamble}
        if ! ${etcIsOverlay}; then
          echo "This boot runs with a classic /etc. An overlay-/etc generation (nixos-init)"
          echo "cannot be activated live: it would mount an overlay over the running /etc."
          echo "Use: nixos-rebuild boot, then reboot (the initrd seeds /etc once)."
          exit 1
        fi
      '';

      # The smoke-test VM starts from an empty disk: there is no installed
      # /etc to seed from and nothing to protect, so the seed would only stop
      # it (no /etc/shadow).
      virtualisation.vmVariant.boot.initrd.systemd.services.claudeos-rust-init-seed.enable =
        lib.mkVMOverride false;
    })
  ];
}
