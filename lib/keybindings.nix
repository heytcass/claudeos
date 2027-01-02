# lib/keybindings.nix — THE action registry: every Claude desktop action, and
# the few that keep a key of their own. Three consumers generate from this
# list, so everything stays in sync by construction:
#   home/hyprland.nix       → the Hyprland binds (only entries with `binding`)
#   home/claudeos-help.nix  → the `claudeos` help screen's desktop rows
#   home/hyprland.nix       → Keybinds.qml: the cheat sheet's Claude rows
#                             (CheatSheet.qml, Super+H) AND the summon's action
#                             list (Summon.qml, Super+Space)
#
# One key, Super+Space, opens the summon: it launches apps and runs the
# actions listed here. The 2027-01 prune cut the list to what is used: the
# summon itself, Claude quick launch and Point at it (the keyboard half of the
# pick_target plugin tool). Most former actions are now done in the Claude app
# or by the claudeos plugin's tools.
#
# Fields:
#   name      — the summon row's title
#   help      — one-line description (help screen, summon subtitle)
#   short     — compact text (cheat sheet)
#   command   — exec'd via `sh -c` (Hyprland bind or the summon), OR
#   global    — a quickshell GlobalShortcut name; the summon calls that
#               surface's code path directly (Summon.qml `runGlobal`)
#   binding   — optional GTK accelerator ("<Super><Shift>c") → a Hyprland bind
#   display   — human-readable key; required with `binding`
#   keywords  — words the summon matches besides the name; the FIRST is what
#               the help screen and cheat sheet tell you to type
#   icon      — a glyph name from home/quickshell/Icons.qml
#   capture   — true: the action grabs the screen, so the summon closes and
#               waits out its fade before running it (never in the capture)
#   summon    — false: not listed in the summon (the summon itself). Point at
#               it is listed but shown only while an agent has armed a pick.
#
# List order is the summon's empty-state order: most useful first.
[
  {
    name = "Summon";
    binding = "<Super>space";
    global = "quickshell:summon";
    display = "Super+Space";
    help = "Summon — launch an app or run a Claude action";
    short = "Summon — apps and Claude actions";
    summon = false;
  }
  {
    name = "Claude quick launch";
    binding = "<Super>c";
    command = "claude-quick";
    display = "Super+C";
    help = "Claude Desktop — coding, config, multi-step tasks";
    short = "Claude Desktop — coding & tasks";
    keywords = [
      "claude"
      "desktop"
      "chat"
    ];
    icon = "comment";
  }
  {
    name = "Point at it";
    binding = "<Super><Shift>p";
    global = "quickshell:pick";
    display = "Super+Shift+P";
    help = "When Claude has asked you to point at something: freeze this monitor and click the window or drag a box (nothing is captured)";
    short = "Point at it — pick what Claude asked about";
    keywords = [
      "point"
      "pick"
    ];
    icon = "eye";
    capture = true;
  }
]
