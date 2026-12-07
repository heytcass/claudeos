{ config, lib, ... }:

let
  imp = config.claude-os.impermanence;
  sv = imp.subvolumes;
  btrfsMountOpts = [
    "noatime"
    "compress=zstd:3"
    "ssd"
    "discard=async"
    "space_cache=v2"
  ];
in
{
  # Disko configuration for ClaudeOS btrfs layout
  #
  # Layout:
  # - 1GB EFI boot partition (vfat)
  # - Remainder as btrfs with subvolumes:
  #   - @ (root)
  #   - @home (user data)
  #   - @nix (nix store)
  #   - @log (logs)
  #   - @persist and @blank (modules/common/impermanence.nix): created on
  #     every fresh install, mounted only when impermanence is enabled
  #
  # Mount options are optimized for SSD with compression
  #
  # Disko generates fileSystems and swapDevices entries declaratively.
  # hardware-configuration.nix only needs kernel modules and CPU config.

  disko.enableConfig = lib.mkDefault true;

  disko.devices = {
    disk = {
      main = {
        type = "disk";
        # No default device — each host must pin its own disk (hosts/<name>/default.nix)
        # so a new host fails evaluation instead of silently targeting the wrong drive.
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                # Root-only: systemd-boot keeps its random-seed file here and
                # bootctl (rightly) flags a world-readable ESP as a security
                # hole. Nothing non-root needs to read /boot.
                mountOptions = [
                  "fmask=0077"
                  "dmask=0077"
                ];
              };
            };
            # Swap is handled by zram (modules/common/system.nix)
            # No disk-based swap partition — keeps layout simple
            root = {
              size = "100%";
              content = {
                type = "btrfs";
                extraArgs = [ "-f" ]; # Force overwrite if needed
                subvolumes = {
                  "@home" = {
                    mountpoint = "/home";
                    mountOptions = btrfsMountOpts;
                  };
                  "@nix" = {
                    mountpoint = "/nix";
                    mountOptions = btrfsMountOpts;
                  };
                  "@log" = {
                    mountpoint = "/var/log";
                    mountOptions = btrfsMountOpts;
                  };
                }
                # Impermanence (off by default). Off: / is @, and the two extra
                # subvolumes exist unmounted, so they add no fileSystems entry
                # and nothing about the existing mounts changes. On: / is the
                # ephemeral subvolume the initrd rebuilds from the blank one
                # every boot, the persist subvolume is mounted, and @ is left
                # alone as the root that older generations still boot. A disk
                # installed before these were declared gets them from
                # claudeos-impermanence-migrate.
                // (
                  if imp.enable then
                    {
                      ${sv.persistentRoot} = { };
                      ${sv.root} = {
                        mountpoint = "/";
                        mountOptions = btrfsMountOpts;
                      };
                      ${sv.persist} = {
                        mountpoint = imp.persistRoot;
                        mountOptions = btrfsMountOpts;
                      };
                      ${sv.blank} = { };
                    }
                  else
                    {
                      ${sv.persistentRoot} = {
                        mountpoint = "/";
                        mountOptions = btrfsMountOpts;
                      };
                      ${sv.persist} = { };
                      ${sv.blank} = { };
                    }
                );
              };
            };
          };
        };
      };
    };
  };
}
