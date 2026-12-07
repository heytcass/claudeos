# modules/desktop/cosmic-trial.nix — COSMIC as a boot-menu specialisation.
#
# An EXPERIMENT under the blast-radius rule (docs/PHILOSOPHY.md), shaped the way
# "Desktop environment is a replaceable organ" asks: a specialisation, not a
# rewrite. With `claude-os.cosmicTrial.enable` the host grows one extra boot
# entry, "NixOS (cosmic) …", whose system is this host with the desktop organ
# swapped. The default entry is untouched: everything below lives inside
# `specialisation.cosmic.configuration`, so the only thing the default system
# gains is the `specialisation/cosmic` link in its toplevel (and "cosmic" in
# `nixos-version --json`).
#
# Owner's guide, what works and what is knowingly missing: docs/COSMIC-TRIAL.md.
# Signature, window and exit: docs/known-issues.md (2026-12-06).
# Exit: delete the `claude-os.cosmicTrial.enable` line from the host.
#
# ── Why Hyprland is switched OFF here instead of left installed ─────────────
# The greeter could offer both sessions from one system, but the Hyprland
# module is not just a compositor. It sets XDG_CURRENT_DESKTOP=Hyprland in
# environment.sessionVariables (pam_env hands that to EVERY session, and
# start-cosmic only defaults the variable when it is unset, so COSMIC would
# come up calling itself Hyprland and pick the wrong portal config). And it
# attaches home/hyprland.nix, whose hypridle, hyprpaper and gammastep units
# bind to graphical-session.target, which cosmic-session activates as well:
# they would start under COSMIC and fail against a compositor that speaks
# neither Hyprland IPC nor wlr-gamma-control. So this specialisation is
# COSMIC-only, and the default boot entry is the way back to Hyprland. "A
# generation's home matches its system desktop by construction"
# (home/default.nix) keeps holding.
#
# ── What switching it off takes away, and what replaces each piece ──────────
#   compositor, binds, Lua hooks/layouts   cosmic-comp, COSMIC's own shortcuts
#   Quickshell bar (workspaces, toasts,    cosmic-panel + cosmic-applets,
#     polkit dialog, OSD, summon)            cosmic-notifications, cosmic-osd
#                                            (polkit agent + OSD), cosmic-launcher
#   portals (hyprland + gtk)               xdg-desktop-portal-cosmic, then gtk
#   hypridle + hyprlock                    cosmic-idle + cosmic-greeter's locker
#   hyprpaper                              cosmic-bg (same Stylix image)
#   gammastep night light                  nothing (see docs/COSMIC-TRIAL.md)
#   gnome-keyring, greeter, Colemak at     restated below: they were declared
#     the password prompt, lid/power keys    by the Hyprland module
#   Claude Desktop supervisor unit         re-imported below
#
# ── The bar is NOT started here ─────────────────────────────────────────────
# cosmic-comp does implement wlr-layer-shell (WlrLayerShellState in its
# src/state.rs), so the bar's surfaces could map. It still must not run:
#   - 18 of its QML files import Quickshell.Hyprland; workspaces, the overview,
#     active-window, pins and WorkspaceOrder read Hyprland IPC, which is absent.
#   - Every entry point (summon, cheat sheet, region shot, needs-you…) is a
#     GlobalShortcut on Hyprland's own global-shortcuts protocol, which
#     cosmic-comp does not implement. The bar would draw and could not be
#     opened.
#   - It registers org.freedesktop.Notifications and a polkit agent, both of
#     which COSMIC's own session components also claim.
# With home/hyprland.nix out of the home config, ~/.config/quickshell does not
# exist in this specialisation, so nothing can start it by accident either.
{
  lib,
  pkgs,
  config,
  user,
  ...
}:
let
  cfg = config.claude-os.cosmicTrial;

  # Keyboard, same values home/hyprland.nix gives Hyprland (input.kb_*,
  # repeat_delay/repeat_rate). Used twice below: XKB_DEFAULT_* for the greeter,
  # and COSMIC's own xkb_config default.
  kb = {
    layout = "us";
    variant = "colemak";
    repeatDelay = 250;
    repeatRate = 40;
  };

  # The one registry (lib/keybindings.nix) again: every action that has both a
  # key and a plain command becomes a COSMIC custom shortcut, so the key cannot
  # drift from the Hyprland session's. Actions that are Quickshell globals
  # (circle to ask, point at it, go to what needs me) have no surface to call
  # here and are left out. Today this yields exactly Super+C → claude-quick.
  claudeActions = import ../../lib/keybindings.nix;
  spawnable = lib.filter (b: b ? binding && b ? command) claudeActions;
  modMap = {
    "Super" = "Super";
    "Shift" = "Shift";
    "Ctrl" = "Ctrl";
    "Control" = "Ctrl";
    "Alt" = "Alt";
  };
  toRonBinding =
    b:
    let
      tokens = lib.filter (s: s != "") (
        lib.splitString ">" (lib.replaceStrings [ "<" ] [ "" ] b.binding)
      );
      mods = map (m: modMap.${m}) (lib.init tokens);
    in
    # toJSON gives a double-quoted, backslash-escaped literal, which is also a
    # valid RON string.
    "    (modifiers: [${lib.concatStringsSep ", " mods}], key: ${builtins.toJSON (lib.last tokens)}): Spawn(${builtins.toJSON b.command}),";

  # COSMIC settings as SYSTEM DEFAULTS, not user config.
  #
  # cosmic-config reads a key from ~/.config/cosmic/<id>/v<N>/<key> and, when
  # that file does not exist, from share/cosmic/<id>/v<N>/<key> on
  # XDG_DATA_DIRS (cosmic-config src/lib.rs, `get` → `get_system_default`).
  # Shipping the files in the system profile is therefore declarative AND
  # leaves ring 2 alone: the moment the owner changes one of these in COSMIC
  # Settings, the user file wins and Nix stops having an opinion. Writing them
  # through home-manager instead would make them read-only store symlinks that
  # Settings cannot save over — the March failure mode (PHILOSOPHY.md,
  # two-ring rule).
  #
  # A file that fails to parse is logged by its reader and the built-in default
  # is used, so a mistake here costs one setting, not the session.
  cosmicDefault =
    id: key: text:
    pkgs.writeTextDir "share/cosmic/${id}/v1/${key}" text;

  cosmicDefaults = pkgs.symlinkJoin {
    name = "claudeos-cosmic-defaults";
    paths = [
      # Colemak in the session. cosmic-comp's built-in default is all-empty
      # strings, which libxkbcommon resolves from XKB_DEFAULT_* (also set
      # below), so this states it twice on purpose: the session must not come
      # up QWERTY whichever of the two a future cosmic-comp prefers.
      (cosmicDefault "com.system76.CosmicComp" "xkb_config" ''
        (
            rules: "",
            model: "",
            layout: ${builtins.toJSON kb.layout},
            variant: ${builtins.toJSON kb.variant},
            options: None,
            repeat_delay: ${toString kb.repeatDelay},
            repeat_rate: ${toString kb.repeatRate},
        )
      '')

      # cosmic-settings ships this key with tap-to-click ON. It is OFF on
      # purpose in the Hyprland session (home/hyprland.nix, 2026-08-09: taps
      # fire on contact and land stray clicks), and a trial judged with stray
      # clicks would be judging the wrong thing. Otherwise identical to the
      # shipped default, clickfinger included (two fingers = right click).
      (cosmicDefault "com.system76.CosmicComp" "input_touchpad" ''
        (state:Enabled,click_method:Some(Clickfinger),scroll_config:Some((method:Some(TwoFinger),natural_scroll:None,scroll_button:None,scroll_factor:None)),tap_config:Some((enabled:false,button_map:Some(LeftRightMiddle),drag:true,drag_lock:false)))
      '')

      # Idle. cosmic-idle's built-in defaults are screen off at 15 min and
      # suspend after 15 min on battery and 30 min ON AC. The last one would
      # put a docked machine to sleep under the overnight lanes and the Claude
      # Desktop session that serves remote sessions — the thing
      # HandleLidSwitchExternalPower and hypridle's suspendOnBattery exist to
      # prevent. So: never suspend on AC, 20 min on battery (hypridle parity).
      # cosmic-idle locks a moment after it blanks the screen, so the blank
      # time is the lock time: 5 min, matching hypridle's lock listener.
      (cosmicDefault "com.system76.CosmicIdle" "screen_off_time" "Some(300000)\n")
      (cosmicDefault "com.system76.CosmicIdle" "suspend_on_battery_time" "Some(1200000)\n")
      (cosmicDefault "com.system76.CosmicIdle" "suspend_on_ac_time" "None\n")

      # Keys. `custom` is merged over cosmic-comp's shipped `defaults`, so only
      # the differences are listed:
      #   Super+Space   the summon's key. The summon cannot run here (see the
      #                 header), so the key opens COSMIC's launcher, the nearest
      #                 thing: apps, windows, a calculator, a command line. It
      #                 replaces COSMIC's default for that key, the input-source
      #                 switch, which has nothing to switch between here.
      #   Super+Return  the terminal, as in the Hyprland session (COSMIC's own
      #                 Super+T opens cosmic-term and still works).
      #   the rest      generated from lib/keybindings.nix (see `spawnable`).
      (cosmicDefault "com.system76.CosmicSettings.Shortcuts" "custom" ''
        {
            (modifiers: [Super], key: "space"): System(Launcher),
            (modifiers: [Super], key: "Return"): Spawn("ghostty"),
        ${lib.concatMapStringsSep "\n" toRonBinding spawnable}
        }
      '')

      # The Stylix wallpaper, the same generated image the greeter, the lock
      # screen and the Hyprland session show. This is the one piece of the
      # palette COSMIC can be handed without a Stylix target (there is none for
      # COSMIC; its panel and apps wear COSMIC's own dark theme).
      (cosmicDefault "com.system76.CosmicBackground" "all" ''
        (
            output: "all",
            source: Path(${builtins.toJSON "${config.stylix.image}"}),
            filter_by_theme: false,
            rotation_frequency: 3600,
            filter_method: Lanczos,
            scaling_mode: Zoom,
            sampling_method: Alphanumeric,
        )
      '')
    ];
  };
in
{
  options.claude-os.cosmicTrial.enable = lib.mkEnableOption "the COSMIC desktop trial: an extra boot-menu entry (specialisation `cosmic`) that swaps Hyprland for COSMIC and leaves the default system as it is";

  config = lib.mkIf cfg.enable {
    specialisation.cosmic.configuration = {
      # ── The swap ──────────────────────────────────────────────────────────
      claude-os.hyprland.enable = lib.mkForce false;
      services.desktopManager.cosmic = {
        enable = true;
        xwayland.enable = true;
      };
      # cosmic-reader (COSMIC's PDF reader, not a core package) depends on
      # tesseract with every language's training data: 1.0 GiB of the 2.4 GiB
      # this specialisation would otherwise add (measured with
      # `nix why-depends`, 2026-12-06). PDFs open in zathura here anyway
      # (home/default.nix mimeApps).
      environment.cosmic.excludePackages = [ pkgs.cosmic-reader ];

      # ── Greeter: unchanged login screen, lands in COSMIC ──────────────────
      # greetd → cage → the Quickshell greeter stays (it needs no compositor
      # IPC, and it is the login path that is already proven). cosmic-greeter
      # as a display manager is NOT enabled: one experiment at a time, and the
      # login screen is the part where a failure means no way in. The single
      # offered session is COSMIC, so it is preselected and it is also what the
      # agreety fallback would start. `start-cosmic` is the Exec line of the
      # cosmic.desktop session file; it imports the environment into the user
      # manager and starts cosmic-session.target, which binds
      # graphical-session.target.
      claude-os.greeter.enable = lib.mkDefault true;
      claude-os.greeter.sessions = [
        {
          name = "COSMIC";
          # greetd opens the session as type "tty" and exports that, and
          # start-cosmic only defaults XDG_SESSION_TYPE when it is unset, then
          # imports it into the user manager. Without the override every user
          # unit (Claude Desktop among them) is told it runs on a TTY (seen in
          # a VM boot, 2026-12-06). cosmic-greeter passes the same variable
          # when it starts a session.
          command = [
            "${pkgs.coreutils}/bin/env"
            "XDG_SESSION_TYPE=wayland"
            "${pkgs.cosmic-session}/bin/start-cosmic"
          ];
        }
      ];

      # Colemak at the password prompt (cage reads XKB_DEFAULT_*, pam_env
      # exports them; reasoning in modules/desktop/hyprland.nix). Declared by
      # the Hyprland module, so it has to be said again here.
      environment.sessionVariables = {
        XKB_DEFAULT_LAYOUT = kb.layout;
        XKB_DEFAULT_VARIANT = kb.variant;
      };

      # ── Secret Service: gnome-keyring, exactly as in the default system ───
      # The COSMIC module only mkDefaults it; state it, plus the PAM half that
      # unlocks the login keyring with the greeter password. start-cosmic then
      # starts the daemon's components when it finds $XDG_RUNTIME_DIR/keyring.
      # No second provider is introduced.
      services.gnome.gnome-keyring.enable = true;
      security.pam.services.greetd.enableGnomeKeyring = true;
      # COSMIC's lock screen authenticates through this stack (the COSMIC
      # module declares it, empty); same keyring treatment hyprlock gets.
      security.pam.services.cosmic-greeter.enableGnomeKeyring = true;

      # ── Power keys: keep the default system's behavior ────────────────────
      # (reasoning in modules/desktop/hyprland.nix)
      services.logind.settings.Login.HandlePowerKey = "suspend";
      services.logind.settings.Login.HandleLidSwitchExternalPower = "ignore";

      # ── Keep the experiment to the desktop ────────────────────────────────
      # The COSMIC module mkDefaults several services on that are off in the
      # default system. None is needed to judge the desktop, and each would be
      # a second variable in a trial that is supposed to have one:
      #   system76-scheduler  a process-priority daemon, alongside the sched_ext
      #                       scheduler this host already runs. Wide and
      #                       illegible if they disagree (the scx_lavd incident
      #                       is why the blast-radius rule exists).
      #   avahi               mDNS on every network the laptop joins.
      #   acpid               logind already owns lid and power events.
      #   orca                screen reader.
      #   switcherooControl   GPU switching; these hosts have one GPU.
      services.system76-scheduler.enable = false;
      services.avahi.enable = false;
      services.acpid.enable = false;
      services.orca.enable = false;
      services.switcherooControl.enable = false;

      environment.systemPackages = [
        # hiPrio: two of its files (input_touchpad, the wallpaper) replace
        # defaults that cosmic-settings and cosmic-bg ship at the same path.
        (lib.hiPrio cosmicDefaults)

        # The handlers home/default.nix's mimeApps point at (directories,
        # images, archives) and the client the Claude scripts notify through.
        # The Hyprland module / home config installed these.
        pkgs.nautilus
        pkgs.loupe
        pkgs.file-roller
        pkgs.libnotify
      ];

      # Claude Desktop stays supervised: it hosts remote sessions, and its unit
      # only needs graphical-session.target. modules/desktop/hyprland.nix
      # imports it next to home/hyprland.nix; with that module off it has to be
      # attached here. home/hyprland.nix is deliberately NOT imported.
      home-manager.users.${user}.imports = [ ../../home/claude-desktop.nix ];
    };
  };
}
