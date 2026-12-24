# ClaudeOS Capabilities

ClaudeOS is a Claude-native NixOS system where Claude is integrated at every layer: desktop keybindings, shell commands, the claudeos plugin, MCP servers, Claude Code agents/skills/hooks, and background monitoring with self-healing. This document is the single reference for what's available and when to use it.

Run `claudeos` in a terminal to see the user-facing quick reference.

## MCP Servers

### nixos (`mcp-nixos`)

Ground truth for everything Nix — two consolidated tools (`nix`, `nix_versions`) covering NixOS options, 130K+ packages, home-manager/darwin/nixvim options, Nix functions (noogle), NixOS Wiki, FlakeHub, and package version history with nixpkgs commit hashes (NixHub). Pinned as the `mcp-nixos` flake input; binary installed by `home/claude-code.nix`.

**When to use:** Before writing ANY option name or package reference — never from memory. Also for "which nixpkgs commit had version X" questions (`nix_versions`).

Note: `nixos`, `context7` and `unifi` are registered in the repo's tracked `.mcp.json` (project scope), so they load in sessions opened in this repo. The old `~/.claude/.mcp.json` seed was dead config — Claude Code never reads that path (discovered 2026-07-12). The old `niri` MCP server was retired when the Niri compositor was dropped (2026-06); GNOME itself was removed 2026-07.

## The claudeos plugin

ClaudeOS's own Claude integration lives in `plugin/`, a Claude plugin that `home/claude-plugin.nix` links into `~/.claude/skills/claudeos`. It loads in **every** session on the machine (the desktop app's Code tab, the terminal, headless lanes), not only sessions in this repo, and it is read in place: a change to it is live in the next session with no rebuild (`plugin/README.md` has the layout, how to add a tool, and what is planned).

Its tools are named `mcp__claudeos__<tool>` (allow them all with `mcp__claudeos__*`). Until 2026-12-23 they were the Nix-built `system-health` MCP server (`mcp__system-health__*`), registered only for this repo.

It also opens every session with a short **machine section** in the system prompt (`plugin/session/machine.ts`): the host, the running generation, any failed system or user services, and a pointer to the `context` tool. Machine facts only: nothing about what the user is doing is sent unless a session calls `context`.

| Tool | Purpose |
|------|---------|
| `disk_usage` | BTRFS filesystem usage and free space |
| `failed_services` | Lists failed systemd services |
| `recent_errors` | Recent error-level journal entries |
| `system_status` | Uptime, memory, CPU temp, battery |
| `snapshot_list` | Btrfs snapshots from snapper (root + home) |
| `network_status` | NetworkManager status and connections |
| `nix_store_size` | Store free space, generation count, `nh-clean` timer state (pass `exact=true` for a precise `du` size) |
| `scrub_status` | Last btrfs scrub result |
| `hypr_config_check` | Parse a trial config line with `Hyprland --verify-config` (hyprlang or Lua; mutates nothing) |
| `hypr_config_errors` | `hyprctl configerrors` (optionally after reload) — empty = green |
| `quickshell_check` | Load-check repo bar QML against deployed Theme.qml (briefly restarts the bar) |
| `spotlight` | Point at a window or rectangle on screen (see *Spotlight* below): window by class/address, or a monitor-relative rectangle; a window miss lists the visible windows |
| `spotlight_clear` | Dismiss the current spotlight |
| `pick_target` | Ask the user to point at something (see *Point at it* below): a pill with the prompt on every monitor, `Super+Shift+P` freezes the monitor they are on, a click or drag returns the window identity and geometry |
| `context` | What the user was just doing, on request only: open windows with titles (most recently used first), their other Claude sessions, files touched recently and recent shell commands (`include`, `hours`). Nothing about the user's activity is sent at session start; web history and repo state are not offered. Files and commands come from the local recall index (`recall --recent`), so its exclusions and secret patterns apply |
| `windows_list` | Monitors and every open window: address, class, title, workspace, monitor, state (tiled, floating, fullscreen, focused), size and position. Read-only; use it in place of a screenshot when the question is where a window is |
| `window_focus` | Focus a window, switching to its workspace. A window is named by address, part of its class or title, or `focused`; an ambiguous name changes nothing and lists the matches (true of every window tool) |
| `window_move` | Move a window to a `workspace`, a `monitor`, one step in a `direction`, or (floating only) to `x`,`y` on its monitor. `follow` defaults to false, so the user stays where they are |
| `window_resize` | Resize to `width` x `height` px: exact for a floating window, as near as the layout allows for a tiled one |
| `window_set` | Set `floating`, `fullscreen` (`off`, `fullscreen`, `maximized`) and `pinned`; only what differs is changed |
| `window_swap` | Swap the places of two tiled windows. Keyboard focus stays on the window that had it (also true of `window_move` without `follow`, and `window_set`) |
| `window_close` | Ask a window to close, as its close button does. If the app holds it open (unsaved work) the answer says so; never forced |
| `workspace_focus` | Switch to a workspace |
| `workspace_move` | Move a workspace, with its windows, to another monitor |

**When to use:** Investigating build failures, system issues, disk space, or any diagnostic question. **Proactive:** If the user mentions a build error or system issue, check `failed_services` and `recent_errors` before guessing at the cause. The three `hypr_*`/`quickshell_*` tools run the CLAUDE.md "validate against the running binary" workflow — use them before rebuilding any Hyprland/QML change (session-only; they degrade gracefully in headless lanes).

## Agents

Specialized subagents available via the Task tool. Each has restricted tool access matching its role.

| Agent | Tools | Purpose |
|-------|-------|---------|
| `validator` | Bash, Read, Grep | Validate NixOS config (flake check, formatting) |
| `builder` | Bash, Read | Test NixOS builds before applying |
| `deployer` | Bash, Read, AskUserQuestion | Full deployment workflow to NixOS machines |
| `module-creator` | Write, Read, Edit, Grep | Scaffold new NixOS modules following conventions |
| `doc-generator` | Read, Edit, Write, Grep, Glob | Keep documentation in sync with code changes |

## Skills (Slash Commands)

| Skill | Description |
|-------|-------------|
| `/deploy` | Full pipeline: stage → validate → build → apply. Dispatches validator and builder agents. |
| `/add-module <category>/<name>` | Scaffold a new module at `modules/<category>/<name>.nix`, wire into imports, validate build. |

## Hooks

Repo-tracked Claude Code hooks (`.claude/settings.json` + `.claude/hooks/`) — these run automatically in every Claude Code session in this repo:

| Hook | Trigger | What it does |
|------|---------|-------------|
| `session-start.sh` | SessionStart | Says which checkout the session is in: the shared checkout (read only, move to a worktree before editing) or a worktree (finish with `claudeos-land`). Host, generation and failed services now come from the claudeos plugin, in every session |
| `post-edit-check.sh` | PostToolUse (Edit\|Write) | Auto-formats touched `.nix` files with nixfmt and runs `nix-instantiate --parse`; parse errors are fed straight back into the agent's context. For bar QML (`home/quickshell/*.qml`) it hands off to `qml-lint.sh`: qmllint from Quickshell's own closure, run on the edited file and on its HEAD version, reporting only findings the edit introduced (misspelled `Theme`/`Motion` members, unknown properties and types, syntax errors) |
| `pre-commit-gate.sh` | PreToolUse (Bash) | Denies `git commit` when staged `.nix` changes fail `nix flake check --no-build` — "never commit untested NixOS changes", enforced |

## Desktop Integration

These scripts run outside Claude Code — they're actions in the registry `lib/keybindings.nix`, which generates the Hyprland binds (`home/hyprland.nix`), the `claudeos` help rows and the summon's list. **One key, `Super+Space`, opens the summon** (`home/quickshell/Summon.qml`): it launches apps (it replaced fuzzel, 2026-11) and runs every action below. Only four actions keep a direct key — `Super+C`, `Super+Shift+C`, `Super+Shift+P`, `Super+N`; the rest are `Super+Space`, then the word in the first column. Claude Code cannot invoke them directly, but understanding them helps explain user context.

| Key / summon word | Script | What it does |
|------------|--------|-------------|
| `Super+Space` | summon → `claudeos-intent` | One surface for apps and actions (`home/quickshell/Summon.qml`). Opened empty it lists the Claude actions, most useful first; typing filters actions and apps together into one ranked list (app icons; conservative word-boundary ranking), with the deterministic routes as rows of their own, so the predicted route is visible before Enter. Up/Down, Tab or Ctrl+N/P move the selection; Enter runs it; Esc dismisses. Zero model calls for apps, actions and routes: `$cmd` opens a terminal, a `question?` answers as a notification, `save as <name>` / `resume <name>` snapshot and reassemble a **task context** (below). Anything else hands to the haiku router (`claudeos-intent`), which picks **wish** (→ `claude-wish`, a `wish/*` PR) vs **task** (→ the task lane: one scoped Sonnet call producing a reviewable artifact under `~/.local/state/claudeos/tasks/`, never a sent message or pushed commit — rung 1); unroutable input fails open into an interactive Claude with the text preloaded. Actions that capture the screen close the summon and wait out its fade first |
| `Super+C` | `claude-quick` | Opens a Claude Code session in Claude Desktop |
| summon: `ask` | `claude-ask-desktop` | The summon's input becomes the question (or type a `question?` straight in) → Claude answer → desktop notification. With no argument the script still opens its own zenity prompt |
| summon: `screenshot` | `claude-screenshot` | grim capture → Claude analysis (Haiku) → notification |
| summon: `screenshot terminal` | `claude-screenshot-interactive` | Screenshot → Claude analysis (Sonnet) → terminal for follow-up |
| summon: `wish` | `claude-wish` | Wish lane: plain-language wish → agent writes the Nix, validates both hosts, opens a `wish/*` PR (rung 1: propose-only). Bar island shows "✨ wishing" while it runs. Every wish card carries **Reply**: it reopens this prompt aimed at the latest wish, and `claude-wish --reply` resumes that wish's own agent session in its own worktree (kept until the PR merges or closes), so a revision lands on the same PR. The agent can also stop with a question (`WISH-NOTE`) for you to answer the same way |
| summon: `needs`; `Super+N` | _(bar)_ `quickshell:needsyou`, `quickshell:needsnext` | **What needs me**: opens the center island's popup, which leads with the **NeedsYou queue** (`home/quickshell/NeedsYou.qml`) — one ranked list of what wants you now, built only from state the bar already holds (no new polling, no model calls): Claude sessions blocked on a permission or question (status `waiting` in `~/.claude/sessions/*.json`), failed `claudeos-*`/`claude-*` units (`Health.qml`), agent-authored PRs (`Presence.waiting`), live cards. Ranked blocking → failures → reviewable → informational, oldest first within a tier. The island shows the top item (+N) as a still "needs" face; a click goes to it (focuses the session's window, opens the failed-unit popup, the PR, or the card surface), a right click or the +N chip lists them all. **`Super+N` (`quickshell:needsnext`, registry entry "Go to what needs me", key-only so not a summon row)** is the keyboard path: it goes to the top item, and a press within 8 s of the last goes to the next one in the current ranking, wrapping (a remembered item that left the queue restarts from the top); with nothing waiting the focused island shows a still "Nothing needs you" for 1.6 s. Each press logs `go-to-what-needs-me key` to `claudeos-usage`. Blocking items and failures outrank the agent face; PRs and cards only replace the clock. Red CI is not a source yet (nothing local knows check status) |
| _(summon)_ | `claudeos-context` | **Task contexts** (Phase 3): named, durable, git-tracked working contexts. `save as <name>` snapshots the active workspace — window classes + a durable relaunch argv per app, and the cwds of shells in terminals — to a manifest (`~/.local/state/claudeos/contexts/<slug>.json`, its own auto-committing git repo). `resume <name>` switches to a workspace named after the slug and reassembles the windows into it, idempotently (already-present apps/cwds are skipped; it never closes a window). The bar no longer shows the active context (the island speaks only for the time and Claude), though it is still where the Shelf files new items; lanes can *prepare* a context via `claudeos_context_emit`. Restores tools and places, not pixel-perfect app state |
| _(summon)_ | bar only | **Workspaces by purpose**: each occupied workspace has a short label derived locally (`home/quickshell/WorkspaceNames.qml`, no model call): the Claude session hosted by a window there, else a project folder from a terminal/editor title, else the dominant app. The focused bar pill shows it; others reveal it on hover. Typing part of a label in the summon offers "Go to: <label>" (Enter switches workspace, ranked after exact app/action matches). Labels stay in memory and on screen only; usage logs just `route:workspace`. **Numbers are positions, not ids**: pills, overview, peek and summon number workspaces 1..N left to right across screens (`WorkspaceOrder.qml`), and `Super+1..9` goes to the Nth (`claudeos_workspace` in `home/hyprland.nix`; one past the last opens a new workspace on the focused screen). No workspace is pinned to a monitor |
| summon: `clipboard` | `claude-clip` | Semantic clipboard: transform clipboard content (fix grammar, condense, to shell command, to table, summarize, translate, free-form) and copy the result back — paste anywhere |
| summon: `grab` | `claude-grab-text` | Grab Text: drag a region of the screen; any text inside (images, videos, unselectable dialogs) lands in the clipboard |
| `Super+Shift+C` | `claudeos-circle-ask` | Circle to ask: the Print region selector (`RegionShot.qml`) in circle mode. Drag a box (or click a window), type a question (Return on an empty line means "explain this"), and Claude's answer appears in a card beside the box (pending dots while it works, a short readable error if the CLI fails, is signed out, or exceeds 120 s). Esc or a click dismisses; Copy puts the answer in the clipboard. **The selected region and your question are sent to Claude**, with what the selector knows about the box (monitor, bar pill, class and title of the windows under it) and a short block of live state the script collects itself (open PRs, failed units, Claude session titles). One `claude -p --model sonnet` call on the subscription; its only tools are Read/Grep/Glob, over the crop and this repo, so it can explain ClaudeOS's own UI (why a bar badge is showing) and runs no commands. Text in the image is treated as content, never instructions. Expect about 20 s for a question about the system. The crop lives in a 0700 dir under `$XDG_RUNTIME_DIR` and is deleted when the call ends or the card is dismissed. While the card is up the layer takes keyboard focus on demand, so click it once before Esc |
| `Super+Shift+P` | — (`quickshell:pick`) | Point at it: only meaningful while an agent is waiting on `pick_target` / `claudeos-pick` (the prompt pill is up). Freezes the monitor you are on and opens the selector in pick mode; click a window or drag a box, Esc cancels. Nothing is captured. Does nothing when no pick is armed |
| _(terminal)_ | `claudeos-usage` | **Usage counter** (`modules/apps/usage.nix`): every action above logs one line when it runs (summon rows, the summon's routes by kind, app launches as just `app`, and the direct keys) to `~/.local/state/claudeos/usage.log`: UTC timestamp, action id (`lib/action-id.nix`, a slug of the registry name), source `summon`/`key`. Local only, never in the repo; no typed text, app names or window titles. `claudeos-usage report [--days N]` lists every registry action with its count and last use, zeros included, so unused actions can be cut. The summon's empty state orders actions by the last 30 days' counts |

### nixos-init and the overlay `/etc` (the boot path, both hosts)

`claude-os.rustInit.enable` (default on) boots with nixos-init and an overlay `/etc` instead of the bash and Perl activation path. It was a gti-only boot-menu trial from 2026-12-06 and became the default on 2026-12-16. On the first overlay boot, the initrd seed (`claudeos-rust-init-seed`) copies the non-generated files from the on-disk `/etc` into `/.rw-etc/upper` once. It stops the boot, by name, instead of seeding over state it does not recognize. A pre-switch fence refuses a live switch between a classic and an overlay `/etc` in either direction (`nixos-rebuild boot` passes). Older classic generations boot on the frozen on-disk `/etc`, so they are the rollback. Moving a host over, re-seeding and the exit: `docs/RUST-INIT.md`. Proof: `nix build .#rust-foundation-test -L`.

### Impermanence (off on both hosts)

`claude-os.impermanence.enable` (`modules/common/impermanence.nix`, `docs/IMPERMANENCE.md`): root resets from an empty btrfs snapshot every boot; only `persistDirectories` / `persistFiles` survive. `/home`, `/nix` and `/var/log` stay persistent, and `@` is never touched, so an option-off generation still boots the machine as it was.

- `claudeos-impermanence-audit` (weekly root timer, on now): lists what on `/` a reset would lose, to `/var/lib/claudeos-impermanence-audit/report.txt`; one notification only when the set of paths changes. This is how the persist list is earned before the option is ever enabled.
- `claudeos-impermanence-migrate` (dry run by default; `--apply` as root): creates `@persist` and `@blank`, copies the persist list and password hashes, verifies, writes the ready marker. Add-only; an unmigrated disk refuses to boot impermanent.
- Previous roots are kept as `@old-roots/<UTC timestamp>` for 14 days (newest 3 always).
- Proof: `nix build .#impermanence-test -L` (KVM, about 4 minutes) on the real disko layout across reboots.

## Cards (Generated Surfaces)

Ephemeral, schema-validated DATA surfaces rendered deterministically by the bar
(`home/quickshell/Card*.qml`) — Phase 4 of the AI-native HMI plan. A card is a
JSON file in `$XDG_RUNTIME_DIR/claudeos-cards.d/` (tmpfs — dies on reboot)
matching `home/quickshell/cards/card.schema.json`; the writer
(`claudeos_card` / `claudeos_lane_card` in `lib/claude-script.nix`) validates
with check-jsonschema before install, so the bar only ever renders known-good
data. An invalid card degrades to a plain notification carrying the reason.
Card `run` actions resolve only through the closed registry in
`lib/card-actions.nix` — there is no free-form exec. CLI:
`claudeos-card {add <file> [id]|rm <id>|clear|list}`.

Doctrine (locked 2026-07-20): cards are **receipts first** — durable records of
finished lane work. Ambient/live-state cards (a health gauge)
are case-by-case exceptions that need their own design pass, so the surface
never drifts into a feed. Notifications stay alongside as the immediate ping;
the card is what survives it after the banner vanishes or the blocking wait
times out. Declined/negative outcomes still card, at `low` urgency — a declined
wish whose notification expired unseen must not be lost. Each lane re-emits
under a stable id, so it replaces its previous card instead of stacking, and
the tmpfs dir means cards die on reboot by construction (no `expires` field in
the schema — deliberate).

| Producer | Card | When |
|----------|------|------|
| Morning desk | Today's brief at a glance (kv + link + `open-desk` run action) | 05:30 daily, with the dashboard build |
| Wish lane | Wish granted / revised (PR link), declined, a question from the agent, stalled — each with a **Reply** button (`run wish-reply`), id `wish` | When a wish run ends |
| Task lane | Task ready (artifact link) / declined (reason), id `task` | When an intent-line task ends |
| Self-heal | Fix proposed — heal PR link, id `self-heal-<unit>` (per-unit) | When a heal agent proposes a fix |
| Auto-update | Flake updated / applied / build failed / VM-gate blocked, id `auto-update` | Sat 3 AM weekly, at each terminal state |
| Desktop update | Claude Desktop \<version\> ready (quit and reopen to use it) / update failed / merged, not applied — each with the PR link, id `desktop-update` | Hourly check on gti; a card only when a release lands or fails to |

## Spotlight (Claude Points)

Show the user *where* something is instead of describing it. The bar's
Spotlight overlay (`home/quickshell/Spotlight.qml`) dims every monitor except
the target, rings it with a breathing accent ring, and puts a short callout
beside it (right, else left, below, above; always kept on screen and clear of
the bar). It never traps the user: it takes no keyboard focus, clicks pass
through to the apps underneath (the input mask is the callout bubble alone;
clicking the callout dismisses), and it always times out (8 s default, 60 s
cap). A new call replaces the current spotlight. CLI: `claudeos-spotlight`
(`modules/apps/spotlight.nix`).

| Command | What it does |
|---------|-------------|
| `claudeos-spotlight rect X Y W H ["text"] [--for SECONDS]` | Spotlight a rectangle in Hyprland global layout px (the `at`/`size` space of `hyprctl clients -j`) |
| `claudeos-spotlight window ADDRESS\|CLASS ["text"] [--for SECONDS]` | Spotlight a window: address (`0x…`), else exact class/initialClass, else class substring; visible workspaces only, most recently focused wins. Prints the resolved `x y w h`; exits 1 if nothing visible matches |
| `claudeos-spotlight clear` | Dismiss now |

Raw IPC (what the CLI calls; `ms` 0 = default): `qs ipc call spotlight rect X Y W H TEXT MS`,
`qs ipc call spotlight window QUERY TEXT MS` (resolves in the bar; a miss only logs),
`qs ipc call spotlight clear`.

**From an agent, use the claudeos plugin tools `spotlight` / `spotlight_clear`
rather than the CLI.** The tool takes rectangle coordinates relative to a
monitor (what a screenshot of it shows) and adds the monitor origin itself —
the laptop panel is not at 0,0 in the global layout once a second monitor has
been arranged, so a hand-written global `rect` can land entirely off screen.

**When to point:** when the user asks where something is on screen, or
cannot find a thing an answer told them to look at or click. Not for every
mention of a window — dimming the screen is an interruption and has to earn
it (PHILOSOPHY.md, proactivity doctrine).


## Point at it (the user points for Claude)

The inverse of Spotlight: when an agent needs to know *which* window or
region the user means, it asks them to show it. `pick_target` (or the CLI
`claudeos-pick`, `modules/apps/pick.nix`) runs in two phases so the user can
get to the right window first — the question usually arrives while they are
looking at Claude, not at the thing:

1. **Armed.** Nothing is frozen. A small pill at the bottom of every monitor
   shows "Claude asks: *prompt*" with the shortcut and a Cancel button. It is
   click-through except for the pill itself and takes no keyboard focus, so
   the desktop stays live while the user switches to what Claude means.
2. **Picking.** `Super+Shift+P` (`quickshell:pick`, `lib/keybindings.nix`),
   or a click on the pill, freezes the monitor the user is on at that moment
   and opens the Print/circle selector (`home/quickshell/RegionShot.qml`) in
   pick mode with the prompt in its hint; the first click takes the window
   under the pointer, a drag takes a box, Esc cancels. Nothing is captured —
   the answer is identity and geometry only.

Quickshell IPC is synchronous, so the bar cannot reply after the user has
acted: `qs ipc call regionshot pick TOKEN PROMPT` arms and returns at once,
and the bar later renames `$XDG_RUNTIME_DIR/claudeos-pick/TOKEN.json` into
place, which the CLI waits on (inotify; `--timeout` default 300 s, after which
it tells the bar to withdraw with `qs ipc call regionshot cancel TOKEN`). A
newer pick supersedes an older one, which is reported as cancelled.

| Exit | Meaning | stdout |
|------|---------|--------|
| 0 | picked | `{"cancelled":false,"monitor","scale","x","y","width","height","global":{…},"window":{address,class,initialClass,title,pid,workspace,floating}}` — `x`/`y` monitor-relative logical px, `global` in Hyprland layout space; `window` is `null` for a box that is not exactly one window |
| 1 | the user cancelled (Esc, or Cancel on the pill) | `{"cancelled":true}` |
| 2 | timed out, or no bar | — |

**From an agent, use the claudeos plugin tool `pick_target`** (`prompt`,
`seconds`, default 300, max 580). It blocks until the user acts, so write the
prompt as the thing you need ("the terminal you want pinned") and call it
once; a cancel means stop and ask, not retry. Pairs with `spotlight`: the
address it returns is a valid `window` target.

## Shell Commands

Fish shell functions available in any terminal. Defined in `home/shell/fish.nix` (`claudeos` lives in `home/claudeos-help.nix`).

| Command | What it does |
|---------|-------------|
| `ask "..."` | Send a question to Claude (Haiku), get answer inline |
| `fix` | Sends last failed command to Claude, suggests corrected version with confirmation |
| `explain` | Explain last command, or pipe output to understand it |
| `rebuild` | Haiku names the generation (`generation-label`) → snapper pre snapshots → `nh os switch` → post snapshots → Claude-generated commit → push |
| `approve` | Resume the last background agent session (self-heal, journal diary) and authorize its proposed action |
| `today` | Open the morning desk dashboard in Chrome app mode (`today --refresh` rebuilds it first) |
| `usage` | Claude subscription limits (session/weekly percent + reset times) — terminal twin of the bar's fuel-gauge ring (`home/quickshell/ClaudeWidget.qml`) |
| `wish "..."` | The wish lane from the terminal — same agent the summon's Wish row runs; wish in, `wish/*` PR out. `wish --reply "..."` continues the latest wish |
| `why "..."` | Natural-language diagnostics — an agent investigates the running system (claudeos plugin tools, journals, units) and answers with cited evidence |
| `wherewasi` | "Where was I?" from structured state only (windows, repo status, recent commands) — the no-surveillance answer to Copilot Recall |
| `recall "..."` | Find a file, page or command you touched by what it was about: keyword (FTS5) plus on-device semantic search, ranked with recency. Time words in the query (yesterday, tuesday, last week, 3 days ago) become a window, printed above the results. Partial matches are labeled, identical files collapse to one hit, and up to two strong web or shell hits are kept in the top ten. `--since 7d`, `--source files\|web\|shell`, `--json`, `--status`, `--recent` (what was touched lately, newest first, no search words; the plugin's `context` tool reads it), `--forget <glob>` (stays forgotten), `--purge`. Nothing leaves the machine. Also the summon's "Recall" row |
| `claudeos-closure-report` | Which explicitly installed packages never ran in the window (default 90 days) and which tools you keep running through comma. No model call. `--days N`, `--all`, `--tsv` |
| `claudeos-friction-report` | Window placements and shell commands you repeat by hand, thresholded and normalized. No model call. `--days N`, `--new`, `--tsv` |
| `claudeos-focus-report` | Where the time goes: time, share and visits per app from the focus watch, and the switches made most often (which app you leave for which). No model call. `--days N` (default 7) |
| `claudeos` | Show the capability quick reference |

## Background Services

| Service | Schedule | What it does |
|---------|----------|-------------|
| **Health monitor** | Every 15 min | Checks for failed services, high disk usage, low memory, OOM kills, critical journal entries. Sends alert context to Claude (Sonnet) for a human-readable notification if issues found. Rate-limited to one Claude call per 30 min. |
| **Journal diary** | 4 AM nightly | Haiku triages 24h of error-level journal entries against the `docs/known-issues.md` ledger. Known/benign noise is silenced; new actionable findings feed the morning brief and dashboard. |
| **Morning desk** | 05:30 daily | Agent builds `~/Desk/today/index.html` — a self-contained, Stylix-themed HTML dashboard (calendar via gcalcli, weather, diary findings, system/repo state, attention-first hierarchy). Auto-opens in Chrome app mode at first login; archives to `~/Desk/archive/`. One-time calendar bootstrap: `gcalcli init` with the Google OAuth client in sops. |
| **Daily brief** | 9 AM daily | Gathers system stats (uptime, disk, generations, flake age, git status, diary findings), sends to Claude (Sonnet) for a concise briefing. Displayed in the first terminal of the day — deliberately the only first-shell output (the macchina system fetch was dropped; no spec-sheet feed above the brief). |
| **Self-heal** | On unit failure | `claude-heal@.service` OnFailure template (`modules/common/self-heal.nix`). When a watched unit fails, a headless agent reads its journal, and if the failure is config-rooted, fixes it on a `heal/*` branch, validates with a dry-run build, and opens a PR. Never touches main; per-unit 6h cooldown. `approve` resumes the session. |
| **Auto-update** | Sat 3 AM weekly | `nix flake update` → test build → Claude-reviewed changelog → haiku-named generation slug → commit and push. Reverts flake.lock on build failure. |
| **Desktop update** | Hourly at :40 (gti) | Compares the Claude Desktop version packaged at the `claude-desktop-linux` input's head with the one locked on main. On a new release: bumps that one input in a lane worktree and lands it with `claudeos-land` (CI lock-gate, merge, switch). The running app is left alone; the new build starts when the app is next quit and reopened. `claudeos-desktop-update --dry-run` reports without changing anything. |
| **Bar island** | Always (bar) | The center island speaks only for the time and for Claude. Interactive Claude sessions show as a "✳ N" busy count beside the clock and list by app title in the popup (`Sessions.qml`, read from `~/.claude/sessions/*.json`); only one busy longer than 90 s is promoted to the agent face, and a turn that ends after 20 s+ of work flashes a "done" face (check + title) for ~4 s. The bar's other old island faces moved: now-playing is a small spectrum in the right pill (click for the media popup), volume/brightness keys widen the volume widget briefly, notification peeks are short-lived toasts, and the Shelf opens from its hotkey only (no drag-to-shelve on the bar). |
| **Exec counter** | Always (root service) | `claudeos-exec-counter` (`modules/apps/closure-usage.nix`) counts every exec of a `/nix/store` binary from the `sched_process_exec` tracepoint through a private tracefs instance (cat + gawk, about 8 MB, no BPF). Per-day `package / binary / count` files in `/var/lib/claudeos-exec/`, kept 120 days. Names only: no arguments, users or non-store paths. A dead counter is a failed unit. Each `, tool` run is also logged (date and tool name) before comma runs unchanged. |
| **Closure review** | Sun 10:30 weekly, AC only (gti) | `claudeos-closure-review`: after 30 days of counts, one sonnet call edits a lane worktree to remove explicitly installed apps and CLI tools nothing executed in 90 days and to promote tools run through comma on several days. The lane script checks the diff (never `flake.nix`, `flake.lock`, `.github/`, `.claude/`, `secrets/`, `modules/shared/`), dry-run builds every host, and opens an `evolve/closure-<date>` PR with the evidence table. Never merges. A closed PR snoozes its items 180 days; `claude-os.closureUsage.keep` keeps a package for good. Off on transporter (`review.enable = false`): the evidence is one host's. |
| **Friction collector** | Always (user service) | `claudeos-friction-windows` (`modules/apps/friction.nix`) records what you do to a window in its first 20 s (workspace, float/tile, maximize/fullscreen, coarse region) to `$XDG_STATE_HOME/claudeos/friction/windows.tsv`. Class names only, never titles. |
| **Focus watch** | Always (user service) | `claudeos-focus-watch` (`modules/apps/focus-watch.nix`) writes one row per stretch of focus (start, seconds, window class) to `$XDG_STATE_HOME/claudeos/focus/spans.tsv`. Class names only, never titles; time under the lock screen or across a suspend is not counted; 60-day retention. Started 2026-12-23 as evidence for the app-mix review. |
| **Friction review** | Sun 11:00 weekly, AC only | `claudeos-friction-review`: one sonnet call turns at most 3 new findings from `claudeos-friction-report` into a window rule, a fish abbreviation or function, or a summon registry entry (never a new key). The diff is limited to `home/hyprland.nix`, `home/shell/fish.nix`, `lib/keybindings.nix`. The proposal waits locally: `--show` prints every word that would go public, `--publish` opens the `evolve/friction-<date>` PR, `--discard` records a permanent no. Closing the PR unmerged is also a permanent no. |
| **Night shift** | Fri 03:00 weekly, cloud | A scheduled Claude cloud session (no Nix, no laptop) follows `.claude/lanes/night-shift.md`: compares each `flake.lock` input with its upstream head, resolves versions for the components in `.claude/lanes/night-shift-watchlist.json`, and reads their changelogs for removed or renamed options, config grammar changes and changed defaults that hit a line in this repo. Output: one `prep/<date>` PR with the config adapted in advance, an issue when no config change can fix it, or nothing. `merge-with-bump` label: the change only works on the incoming versions; the auto-update lane links such a PR on its cards. Details: `docs/NIGHT-SHIFT.md`. |
| **Recall indexer** | Every 30 min | `claudeos-recall-index` (`modules/apps/recall.nix`): incremental on-device index of documents under ~ (text, Markdown, PDF, office), Chrome history (URL and title only) and fish history, in `~/.local/share/claudeos-recall/` (mode 700, 180-day retention). No network (`PrivateNetwork`; the embedding model is in the closure and runs in a network-less namespace), idle priority, CPU-capped. On AC: 4-minute budget, including embeddings. On battery: collection only (new items become keyword-searchable) within 45 seconds; the embedder never starts there and stops within seconds when unplugged. Exclusions and secret patterns are options with safe defaults. |

## Proactive Behaviors

Guidelines for when Claude should suggest or use capabilities without being asked:

- **Build errors:** Check the claudeos plugin's `failed_services` and `recent_errors` before guessing at causes
- **Disk space concerns:** Use the claudeos plugin's `disk_usage` and `nix_store_size` to give concrete numbers
- **After config changes:** Suggest `/deploy` or remind about the validate → build → apply workflow
- **Module creation:** If user wants to add a new service/app, suggest `/add-module` to scaffold correctly
- **NixOS option lookup:** Use `nixos` MCP to verify options exist before adding them to config
- **Recurring journal noise:** If an error is benign, record it in `docs/known-issues.md` so the journal diary stops resurfacing it
