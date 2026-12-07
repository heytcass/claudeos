# ClaudeOS Installation Guide

Quick installation guide for ClaudeOS using disko for automated disk partitioning.

## Two Installation Methods

### Method 1: Automated with Disko (Recommended)

**Best for:** New installations (reinstalls, future systems)

See full instructions below or in [docs/DISKO.md](docs/DISKO.md)

### Method 2: Manual Installation (Legacy)

**For reference only** - The original (now retired) transporter installation used manual partitioning.

See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for the manual process.

---

## Automated Installation with Disko

### Prerequisites

- NixOS installation USB
- Target machine with UEFI support
- Internet connection
- Git installed in installer environment

### Quick Install Steps

#### 1. Boot Installer

Boot from NixOS installation USB (UEFI mode).

#### 2. Get ClaudeOS

```bash
# Enter nix-shell with git
nix-shell -p git

# Clone repository
git clone https://github.com/heytcass/claudeos.git
cd claudeos
```

#### 3. Run Installation

```bash
# Make script executable
chmod +x install-with-disko.sh

# Install (DESTRUCTIVE! Wipes target disk)
sudo ./install-with-disko.sh <hostname>

# Example:
sudo ./install-with-disko.sh gti

# Note: the script takes the hostname only — the target disk is not an
# argument. Each host pins its own device in hosts/<hostname>/default.nix
# via disko.devices.disk.main.device (gti uses /dev/nvme0n1). Change the
# device there, not on the command line.
```

The script will:
- Prompt for confirmation (shows disk size and layout)
- Partition and format the disk with disko
- Install NixOS with your configuration
- Create the user accounts in the installed system (userborn creates them from a boot-time unit, so the script runs that unit's command in the chroot; without it the `passwd` step below has no user to act on)
- Generate hardware-configuration.nix
- Prepare the system for first boot

#### 4. Set Password

```bash
# Set user password
nixos-enter --root /mnt -c 'passwd tom'
```

#### 5. Reboot

```bash
reboot
```

Remove installation USB and boot into ClaudeOS!

The configuration repository is automatically installed at `~/.config/claudeos`.

### What Gets Installed

#### Disk Layout

```
/dev/nvme0n1 (or the device pinned in hosts/<hostname>/default.nix)
├── 1GB EFI Boot Partition (vfat)
└── Remainder: btrfs with subvolumes
    ├── @ → /
    ├── @home → /home
    ├── @nix → /nix
    └── @log → /var/log
```

#### Filesystem Features

- **btrfs compression:** zstd:3 (~30% space savings)
- **SSD optimized:** noatime, discard=async
- **Snapshot ready:** Subvolume layout supports snapshots
- **Fast:** space_cache=v2 for better performance

#### System Configuration

Based on hostname (`gti` or `transporter`):
- NixOS unstable
- Hyprland with bespoke Quickshell bar (greetd/regreet login)
- Pipewire audio
- Fish shell
- Home Manager
- Claude Code CLI + Claude Desktop

See [docs/MODULES.md](docs/MODULES.md) for complete feature list.

## Post-Installation

### First Boot

1. Log in with user `tom` (password set during installation) — at the greeter, pick the **"Hyprland (UWSM)"** session entry, not plain "Hyprland" (the plain entry strands the session services bound to `graphical-session.target`; regreet remembers the pick per user)
2. Connect to WiFi (NetworkManager)
3. System is ready to use!

### Configuration Location

The install script automatically places the configuration at `~/.config/claudeos`:

```bash
# Configuration is already installed at:
cd ~/.config/claudeos

# Pull latest changes from your development machine:
git pull

# Update system (fish function: generation label + snapshots + nh os switch)
rebuild

# Or the raw command:
sudo nixos-rebuild switch --flake .#$(hostname)
```

### Customize

Edit configuration in `~/.config/claudeos/`:
- User settings: `home/` directory
- System modules: `modules/` directory
- Host-specific: `hosts/<hostname>/`

See [docs/WORKFLOW.md](docs/WORKFLOW.md) for development workflow.

## Verification

After first boot, verify the installation:

```bash
# Check hostname
hostname  # Should match what you installed (gti, etc.)

# Check shell
echo $SHELL  # Should be /run/current-system/sw/bin/fish

# Check keyboard layout
# Try typing - should be US Colemak

# Check network
ping -c 2 google.com

# Check btrfs
sudo btrfs filesystem show
sudo btrfs subvolume list /

# Check configuration
cd ~/.config/claudeos
nix flake check
```

**All checks passing?** ✅ Installation complete!

## Troubleshooting

### Installation Fails

**Device busy:**
```bash
sudo umount -R /mnt
# Try installation again
```

**Wrong device:**
```bash
# List available disks
lsblk
# Use correct device in install command
```

**Partitioning fails:**
```bash
# Wipe existing signatures (use your target device)
sudo wipefs -a /dev/nvme0n1
# Try again
```

### Can't Boot

1. Boot from USB again
2. Mount and chroot (adjust partitions to your device):
```bash
sudo mount /dev/nvme0n1p2 /mnt -o subvol=@
sudo mount /dev/nvme0n1p1 /mnt/boot
nixos-enter --root /mnt
# Fix configuration if needed
nixos-rebuild switch
```

### Network Issues

```bash
# Check NetworkManager
systemctl status NetworkManager

# Use nmtui to configure
nmtui
```

## Advanced Installation

For manual installation, customization, or troubleshooting:
- [docs/DISKO.md](docs/DISKO.md) - Detailed disko documentation
- [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) - Manual deployment procedures
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) - Common issues

## Useful Commands

```bash
# Rebuild system (fish function: haiku generation label, snapper pre/post snapshots,
# nh os switch, Claude-generated auto-commit)
rebuild

# List generations (labels read like a changelog)
sudo nixos-rebuild list-generations

# Rollback to previous generation
sudo nixos-rebuild switch --rollback

# Update packages (the weekly auto-update timer also does this)
cd ~/.config/claudeos
nix flake update
rebuild

# Garbage collection is declarative (programs.nh.clean: keep 5 / 14d); manually:
nh clean all --keep 5 --keep-since 14d
```

## Getting Help

- Issues: https://github.com/heytcass/claudeos/issues
- Documentation: [docs/](docs/)
- CLAUDE.md: Project-specific instructions for Claude Code

---

**WARNING:** Installation is DESTRUCTIVE and will erase the target disk. Back up important data first!
