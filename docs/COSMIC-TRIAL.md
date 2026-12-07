# COSMIC trial

A two-week trial of the COSMIC desktop, as a boot-menu entry next to the
normal system. The default entry is still Hyprland with the bar and is not
changed by any of this. Module: `modules/desktop/cosmic-trial.nix`. Enabled on
gti by one line in `hosts/gti/default.nix`.

## Booting into it

1. Reboot.
2. In the systemd-boot menu, pick the entry whose title starts
   **`NixOS (cosmic)`**. It sits next to the newest generation's normal entry
   and carries the same generation number and label.
3. Log in at the usual login screen. The session picker shows only `COSMIC`.

To go back, reboot and pick the entry without `(cosmic)`. The default entry is
the default again on every boot: nothing remembers the choice.

No rebuild is needed to move between the two. The first rebuild after the
option is enabled creates the entry, and every later generation carries its
own.

Home files follow the boot entry. Booting `(cosmic)` removes
`~/.config/hypr` and `~/.config/quickshell` from the home profile, and booting
the default entry puts them back. Settings changed inside COSMIC live in
`~/.config/cosmic` and survive both.

## What is the same

- The login screen, and Colemak at the password prompt.
- The keyring: gnome-keyring, unlocked by the login password. Saved logins in
  Chrome, Claude and git signing keep working.
- Claude Desktop, supervised by the same user unit (it hosts remote sessions).
- Every background lane: health check, journal diary, morning desk, weekly
  update, self-heal. They are user units and timers, not part of the desktop.
- Terminal, shell, editor, browser, file handlers (Files, Loupe, File Roller).
- GTK apps keep the Stylix theme, and the wallpaper is the same image.
- Lid and suspend rules: on AC the machine never suspends by itself, and
  closing the lid on AC does nothing. On battery it suspends after 20 idle
  minutes.

## Keys

COSMIC's own defaults apply, with three additions:

| Key | Does |
|-----|------|
| Super+Space | COSMIC launcher (apps, windows, calculator, commands) |
| Super+Return | Ghostty |
| Super+C | Claude quick launch |

The COSMIC keys that differ most from the Hyprland session:

| Key | Hyprland session | COSMIC |
|-----|------------------|--------|
| Super | nothing | launcher |
| Super+L | lock | focus right |
| Super+Escape | nothing | lock |
| Super+Q | close window | close window |
| Super+F | fullscreen | Files (fullscreen is Super+F11) |
| Super+Tab | workspace overview | window switcher |
| Print | region tool | COSMIC screenshot |
| Super+M | nothing | maximize |
| Super+T | nothing | COSMIC terminal |
| Super+W | nothing | workspace overview |
| Super+Y | nothing | tiling on or off for the workspace |
| Super+G | nothing | float or tile the focused window |
| Super+1..9 | Nth workspace by screen position | workspace N on the focused screen |

These are defaults, not locks. Change any of them in Settings, Keyboard. The
first change copies the list to `~/.config/cosmic` and from then on Settings
owns it.

## What is knowingly missing

| In the Hyprland session | In the trial |
|-------------------------|--------------|
| The Quickshell bar: islands, cards, shelf, sessions, usage, health | Not started. COSMIC's panel and applets instead |
| The summon (Super+Space): apps and every Claude action in one list | COSMIC's launcher on the same key. Apps only, no Claude actions |
| Circle to ask, point at it, go to what needs me, wish, the region tool, the cheat sheet, the overview, window pins | Not available. They are surfaces of the bar |
| Claude actions typed into the summon (screenshot analysis, ask, grab text, transform clipboard, shelve) | The commands are installed and run from a terminal. grim captures the screen under COSMIC (checked in a VM); the region-select step (slurp) and each action end to end are not verified |
| Lua hooks and layouts, position-based workspace numbers, the motion language, glass blur | None. COSMIC's own tiling, workspaces and animations |
| Night light (gammastep, sunset schedule) | None. cosmic-comp has no gamma-control protocol, so gammastep cannot run, and the night-light page in COSMIC Settings 1.11 is still disabled upstream |
| Idle: lock at 5 min, screen off at 10 | Screen off and lock together at 5 min |
| Caffeine (Super+I) and the bar's inhibitor bridge | None. See the next section |
| Hyprland crash capture, `hypr_config_check`, `quickshell_check`, `spotlight` and `pick_target` in the system-health tools | Not applicable. They talk to Hyprland or the bar |
| Stylix palette on everything | COSMIC's panel, applets and its own apps wear COSMIC's dark theme. Stylix has no COSMIC target |

### Idle lock and Claude Desktop

Claude Desktop holds a Wayland idle inhibitor for as long as Remote Control is
connected, which is always. The Hyprland session ignores that inhibitor on
purpose (hypridle `ignore_wayland_inhibit`). cosmic-comp honors it and has no
setting to ignore it. Expect the trial session to **not blank or lock by
itself while Claude Desktop is running**. Lock by hand with Super+Escape when
walking away. If this turns out to be true in practice, it is a finding for
the checklist, not a bug to chase during the trial.

### Things to do by hand

- Accent color and light or dark mode: Settings, Appearance.
- Display layout at each desk: Settings, Displays. The Hyprland monitor table
  does not carry over.
- The first login opens COSMIC's setup tour. Its first page is accessibility,
  with a screen-reader toggle that showed as on in the VM check; switch it off
  there if it speaks. Leave
  the keyboard page alone: Colemak is already the default.

## What to judge in the two weeks

1. **Feel.** Is floating-first with optional tiling better for real work than
   always-tiled? Try a full day at each desk, docked and undocked.
2. **Speed.** Launching apps, switching workspaces, moving a window between
   screens. Faster, slower, or the same as Hyprland on this laptop?
3. **Stability.** Any compositor crash, frozen panel, or session that had to
   be restarted. One is a data point. Two is the rollback trigger.
4. **Dock and undock.** Do windows and workspaces land sensibly when the
   screens change? Does the laptop panel come back?
5. **The integration list that sank the March attempt.** File pickers, drag
   and drop, screen sharing in Chrome, the Claude Desktop window, VS Code.
6. **Battery.** A normal undocked session against the usual one.
7. **What you reached for and did not find.** The summon, Super+N, the cards,
   night light in the evening. Write each one down the moment it happens.
   This list decides how much of the bar would have to be rebuilt on COSMIC.
8. **Idle lock.** Does the screen ever lock by itself with Claude Desktop
   running?

## Ending the trial

Delete `claude-os.cosmicTrial.enable = true;` from `hosts/gti/default.nix` and
land it. The next generation has no `(cosmic)` entry. `~/.config/cosmic` is
left behind and can be deleted by hand.

If the answer is yes, the next step is a plan, not flipping the default: the
bar's Hyprland IPC and global shortcuts would need COSMIC equivalents first.
