{ lib, pkgs, ... }:

{
  imports = [
    ./terminals.nix
    ./claude.nix
    ./mcp-system-health
    ./claude-monitor
    ./morning-desk.nix
    ./cards.nix
    ./intent.nix
    ./spotlight.nix
    ./pick.nix
    ./usage.nix
    ./closure-usage.nix
    ./recall.nix
    ./contexts
    ./shelf
    ./unifi-endpoint.nix
    ./friction.nix
    ./focus-watch.nix
  ];

  # Enable Claude by default (override per-host with `false`)
  claude-os.claude.enable = lib.mkDefault true;
  claude-os.monitor.enable = lib.mkDefault true;
  claude-os.monitor.dailyBrief = lib.mkDefault true;
  claude-os.monitor.journalDiary = lib.mkDefault true;
  claude-os.morningDesk.enable = lib.mkDefault true;
  claude-os.friction.enable = lib.mkDefault true;
  claude-os.focusWatch.enable = lib.mkDefault true;
  claude-os.closureUsage.enable = lib.mkDefault true;
  claude-os.recall.enable = lib.mkDefault true;

  # Applications (direct installs — no extra configuration needed)
  # Communication apps (Slack, Discord, Teams) are deliberately NOT packaged:
  # they're fast-moving Electron wrappers around web apps — ring 2. Install
  # them as Chrome PWAs (chrome://apps) so they auto-update and add zero
  # closure weight. (Discord-in-nixpkgs famously refuses to launch until the
  # package catches its forced updates — the exact treadmill the two-ring
  # rule exists to avoid.)
  environment.systemPackages = with pkgs; [
    google-chrome # Browser (also hosts the comms PWAs)
    obsidian # Knowledge management (install Terminal + Web Clipper community plugins)
    music-assistant-desktop # Companion desktop app for Music Assistant
    telegram-desktop # Telegram client — native Qt6, not Electron
  ];
}
