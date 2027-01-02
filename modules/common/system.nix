{ lib, pkgs, ... }:

let
  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };
in
{
  # Essential system packages available to all users
  environment.systemPackages = with pkgs; [
    # Basic utilities
    vim
    wget
    curl
    htop
    tree
    file
    unzip
    zip
    pciutils
    usbutils

    # Network tools
    # dnsutils, NOT `dig`: both provide the dig binary, but as of the
    # 2026-08-19 nixpkgs `dig` is a standalone reduced bind build while the
    # base system-path.nix ships `host` from the full-bind family — two
    # different bind derivations whose man outputs collide on ~35 pages (the
    # "colliding subpath (ignored)" wall first seen 2026-08-21). dnsutils is
    # the full-bind family's client-tools output (dig/delv/nslookup/nsupdate)
    # and shares the base entry's exact man store path, so buildEnv dedupes
    # instead of colliding. The one remaining collision (su.1.gz, shadow vs
    # sudo-rs) is inherent to running sudo-rs and predates the lock bump.
    dnsutils
    traceroute

    # Claude quick-launch (bound to Super+C — lib/keybindings.nix drives the
    # Hyprland binds and the help screen). claude-desktop is installed via
    # modules/apps/claude.nix (claude-desktop-linux flake); its claude://code/new
    # URL scheme opens a Claude Code session inside the Desktop app itself,
    # replacing the old ghostty-terminal-running-the-CLI handoff.
    (pkgs.writeShellScriptBin "claude-quick" ''
      exec claude-desktop claude://code/new
    '')

    # Ask about a region (the Print region tool's "Ask Claude", RegionShot.qml)
    # — $1 is the cropped PNG, $2 the typed question (empty: just describe
    # it). Opens a one-shot terminal; the image goes in
    # as data via Read, and the file is removed once the terminal closes.
    (claudeLib.mkClaudeScriptBin {
      name = "claude-ask-region";
      runtimeInputs = [ pkgs.ghostty ];
      text = ''
        SHOT="/tmp/claudeos-ask-region-$$.png"
        mv -- "$1" "$SHOT" || exit 1
        question="''${2:-}"
        [[ -z "$question" ]] && question="Describe what you see. Focus on any errors, issues, or things that need attention. Be brief and actionable."
        claude_interactive "Read the image at $SHOT — a region of my screen I just selected. $question" "Read" --model sonnet
        rm -f "$SHOT"
      '';
    })

    # Grab Text (the Print region tool's T key) — whatever text is
    # inside it lands in the clipboard: screenshots in tweets, error dialogs
    # that won't select, code in videos. Live Text, but it's the OS reading
    # with its own eyes. The image goes to haiku as data; only the
    # transcription comes back, and nothing executes it.
    # Given a PNG path instead (the Print region tool, RegionShot.qml), it
    # reads that file and deletes it, skipping the slurp.
    (claudeLib.mkClaudeScriptBin {
      name = "claude-grab-text";
      runtimeInputs = [
        pkgs.grim
        pkgs.slurp
        pkgs.wl-clipboard
      ];
      text = ''
        SHOT="/tmp/claudeos-grab-$$.png"
        if [[ -n "''${1:-}" ]]; then
          mv -- "$1" "$SHOT" || exit 0
        else
          region=$(slurp 2>/dev/null) || exit 0
          [[ -z "$region" ]] && exit 0
          grim -g "$region" "$SHOT" || exit 0
        fi
        claudeos_agent_begin "reading the screen"
        out=$(claude_text haiku "Read the image at $SHOT and transcribe ALL text in it, exactly as written, preserving line breaks. Output ONLY the transcribed text — no commentary, no code fences. If there is no legible text, output exactly NO-TEXT." --allowedTools "Read")
        rm -f "$SHOT"
        if [[ -z "$out" || "$out" == "NO-TEXT" ]]; then
          claudeos_notify "Grab Text" "No legible text found in that region."
          exit 0
        fi
        printf '%s' "$out" | wl-copy
        claudeos_notify "Text grabbed 📋" "$(head -c 200 <<<"$out")"
      '';
    })

    # Supabase CLI for Open Brain deployments
    supabase-cli

    # Nix development tools
    nixfmt
    statix
    deadnix
    nixd # Nix LSP — flake-aware (completes real NixOS/HM options); nil went unmaintained
    nix-output-monitor # Live build-graph visualization (nom)
  ];

  # envfs: FUSE filesystem on /bin and /usr/bin that resolves any interpreter
  # from the calling process's PATH (with sh/env static fallbacks). Replaces the
  # old hand-rolled /bin/bash activation symlink and fixes the whole class of
  # "works on Ubuntu, breaks on NixOS" third-party scripts (Claude plugin hooks).
  services.envfs.enable = true;

  # Enable redistributable firmware (includes CPU microcode)
  hardware.enableRedistributableFirmware = true;

  # Hardware video acceleration (Intel VA-API)
  # Reduces CPU load during video playback and extends battery life on laptops
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [ intel-media-driver ];
  };

  # Enable firmware updates
  services.fwupd.enable = true;

  # Enable thermald for Intel CPU thermal management
  services.thermald.enable = lib.mkDefault true;

  # Dynamic power profiles for laptops (balanced/power-saver/performance)
  # Works alongside thermald — thermald manages thermal limits, this manages power policy
  services.power-profiles-daemon.enable = lib.mkDefault true;

  # UPower: D-Bus service for battery/power source reporting
  # Required for GNOME's battery indicator (and any other desktop battery indicators)
  services.upower.enable = true;

  # Zram swap for compressed in-memory swap
  zramSwap.enable = true;

  # sched_ext: scx_bpfland BPF scheduler — vruntime-based, prioritizes
  # interactive workloads. The Rust userspace part handles flags and metrics
  # only; every scheduling decision is made in BPF. Kernel falls back to
  # EEVDF instantly if it dies.
  #
  # Replaced scx_lavd on 2026-08-26. lavd 1.1.3 (arrived with the nixpkgs
  # bump in generation 47) regressed badly on kernel 7.2.0: RCU stalls that
  # froze all 8 CPUs for ~21s, ~35 crashes/hour, versus ~1/day on 1.1.2.
  # Presented to the user as "every app and the cursor hang at once" — the
  # blast-radius rule in docs/PHILOSOPHY.md was written from this incident.
  # No 1.1.4 exists to upgrade into; upstream fixes matching the signature
  # are in main but unreleased.
  #
  # No extraArgs, on purpose: lavd's --autopower is lavd-only and bpfland
  # rejects it outright ("unexpected argument '--autopower' found"), which
  # would leave the unit dead and the system silently on EEVDF. bpfland's
  # analog is --primary-domain=auto ("automatically detect the CPUs based
  # on the active power profile") — already its default.
  #
  # Migrated 2026-11-10: nixpkgs removed `services.scx` (a single
  # scheduler as scx.service) for `services.scx-loader`, the scx_loader
  # D-Bus daemon (unit scx_loader.service, switch live with `scxctl`).
  # default_sched is what it starts at boot; the module asserts the name
  # exists in schedsPackages (default pkgs.scx.rustscheds).
  services.scx-loader = {
    enable = true;
    config.default_sched = "scx_bpfland";
  };

  # dbus-broker: the Fedora/Arch default bus implementation — faster under
  # chatty desktop IPC (GNOME Shell, portals, gsd daemons)
  services.dbus.implementation = "broker";

  # dbus-broker logs "Ignoring duplicate name" at err priority for every
  # multi-provider service file at session start (~1000 lines/boot here) —
  # burying real errors and feeding the journal diary pure noise. Drop them
  # at journald ingest. Note this only covers the SYSTEM bus: journald does
  # not enforce LogFilterPatterns for user units (verified 2026-07-07), so
  # the session bus's copies are instead grepped out where they hurt — the
  # journal diary's error collection (modules/apps/claude-monitor).
  systemd.services.dbus-broker.serviceConfig.LogFilterPatterns = [ "~Ignoring duplicate name" ];

  # systemd-oomd: proactive OOM handling using PSI (Pressure Stall Information)
  # Kills memory-hogging processes before the kernel OOM killer freezes the system
  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableUserSlices = true;
    enableSystemSlice = true;
  };

  # Mount /tmp as tmpfs (RAM-backed, auto-cleaned on reboot)
  boot.tmp.useTmpfs = true;

  # Kernel security hardening
  boot.kernel.sysctl = {
    "kernel.sysrq" = 1; # Magic SysRq keys for emergency recovery (REISUB)
    "kernel.kptr_restrict" = 2; # Hide kernel pointers in /proc
    "kernel.dmesg_restrict" = 1; # Restrict dmesg to root
    "net.core.bpf_jit_harden" = 2; # Harden BPF JIT compiler
    "kernel.unprivileged_bpf_disabled" = 1; # Restrict BPF to root
    "net.ipv4.conf.all.rp_filter" = 1; # Reverse path filtering (anti-spoofing)
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.send_redirects" = 0; # Don't send ICMP redirects
    "net.ipv4.conf.default.send_redirects" = 0;
  };

  # Polkit — allow wheel group to start/stop/restart systemd units without
  # repeated password prompts. Deliberately excludes manage-unit-files:
  # creating/enabling NEW root units stays behind authentication, so a
  # compromised user process can't silently install a root service.
  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (
          action.id == "org.freedesktop.systemd1.manage-units" &&
          subject.isInGroup("wheel")
        ) {
          return polkit.Result.YES;
        }
      });
    '';
  };

  # Audit logging — forensic trail for security-relevant system events
  security.auditd.enable = true;
  security.audit = {
    enable = true;
    # The default 1024 buffers overflowed at boot (`kauditd hold queue
    # overflow`, records dropped; known-issues 2026-12-08) in the seconds
    # before auditd is up to drain it. 8192 buffers is a few MB of kernel
    # memory, held only while auditd lags.
    backlogLimit = 8192;
    rules = [
      # Log time changes (potential indicator of log tampering)
      "-a always,exit -F arch=b64 -S adjtimex -S settimeofday -k time-change"

      # Log modifications to user/group databases
      "-w /etc/passwd -p wa -k identity"
      "-w /etc/group -p wa -k identity"
      "-w /etc/shadow -p wa -k identity"
    ];
  };

  # Periodic btrfs scrub to detect and repair data corruption
  services.btrfs.autoScrub = {
    enable = true;
    fileSystems = [ "/" ];
  };

  # Weekly TRIM for any non-btrfs filesystems (e.g. the vfat ESP);
  # btrfs already trims continuously via discard=async in disko mount options
  services.fstrim.enable = true;
}
