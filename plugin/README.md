# The claudeos plugin

ClaudeOS's Claude-facing layer: what the operating system offers to Claude,
packaged as a Claude plugin so it reaches every session (the desktop app's
Code tab, the terminal, and the headless lanes), not only sessions opened in
this repo.

This folder is **ring 2** (`docs/PHILOSOPHY.md`, "The two-ring rule"). Nix
does not build it. `home/claude-plugin.nix` makes one link,
`~/.claude/skills/claudeos` to `~/.config/claudeos/plugin`, and Claude Code
reads the files in place. So:

- **An edit here needs no `nixos-rebuild`.** Once it is on main in the shared
  checkout, the next session runs it, and a running session reloads the
  module when the files change.
- **To land a plugin-only change:** `claudeos-land --no-deploy` (merge and
  fast-forward the shared checkout; nothing to switch).
- **To try an edit before landing it,** from a worktree:
  `claude --plugin-dir <worktree>/plugin` loads that copy for one session.
- **Check it** with `claude plugin validate plugin` (run from the repo root):
  it reads the module the way the engine will and type-checks it.
- **Test it** with `claude plugin test plugin`: see *Testing* below.

What Nix still owns for the plugin: the link, and the commands the tools call
(`hyprctl`, `qs`, `btrfs`, `snapper`, `nmcli`, `claudeos-spotlight`,
`claudeos-pick`, ...), each installed by the module that owns it. A tool
finds them on PATH and says so plainly when one is missing.

## Layout

| Path | What it holds |
|------|---------------|
| `.claude-plugin/plugin.json` | The manifest: name (`claudeos`), version, description |
| `hooks/hooks.json` | Names the hooks module the engine loads |
| `hooks/register.ts` | The hooks module. Wiring only: registers every tool, routes each call to its file, and adds the machine section |
| `tools/lib.ts` | The shape of a tool, and helpers for running system commands |
| `tools/diagnostics.ts` | `disk_usage`, `failed_services`, `recent_errors`, `system_status`, `snapshot_list`, `network_status`, `nix_store_size`, `scrub_status` |
| `tools/compositor.ts` | `hypr_config_check`, `hypr_config_errors`, `quickshell_check` |
| `tools/pointing.ts` | `spotlight`, `spotlight_clear`, `pick_target` |
| `tools/windows.ts` | Window and workspace control over Hyprland: `windows_list`, `window_focus`, `window_move`, `window_resize`, `window_set`, `window_swap`, `window_close`, `workspace_focus`, `workspace_move` |
| `tools/context.ts` | `context`: what the user was just doing (windows and titles, Claude sessions, recent files and shell commands), on request only |
| `session/machine.ts` | The machine section every session opens with (host, running generation, failed services, a pointer to `context`), added to the system prompt by the `prompt.compose` hook in `register.ts`. Machine facts only |
| `tests/` | `*.test.ts` unit tests and their simulated machine (`fake.ts`), plus `live-windows.sh`, the check on the real desktop |

The model sees each tool as `mcp__claudeos__<name>`, and permission rules use
the same names (`mcp__claudeos__*` for all of them).

## Adding a tool

1. Write it in the file under `tools/` it belongs to (or a new file): a
   `name`, the `description` the model reads, an `inputSchema`, and a `run`
   function that returns the text of the answer.
2. If it is a new file, import its list in `hooks/register.ts` and add it to
   `tools`.
3. Add a test for it under `tests/` (see *Testing*).
4. `claude plugin validate plugin` and `claude plugin test plugin`, then try
   it: `claude --plugin-dir plugin -p "call mcp__claudeos__<name> ..."`.

One rule of the mod API shapes the code: the engine's `$` may only be used
spelled out at a call site (`$.process.run(...)`) and cannot be passed to a
helper. `register.ts` therefore hands each tool a small `Sys` object (run a
command, sleep, read a file, a few environment variables). A tool that needs
something more from the engine gets it by adding a member to `Sys` in
`tools/lib.ts` and filling it in `register.ts`.

## Testing

Three checks, cheapest first. None of them needs a rebuild.

| Check | What it proves | Where it runs |
|-------|----------------|---------------|
| `claude plugin validate plugin` | The module loads and type-checks | Locally and in CI |
| `claude plugin test plugin` | The logic: every `tests/*.test.ts` runs a tool against a simulated machine and asserts on its answer and on the exact commands it would run | Locally and in CI (`plugin-test` in `validate.yml`, on any PR that touches `plugin/`) |
| `bash plugin/tests/live-windows.sh` | The real compositor takes those commands: a headless session calls each window tool on two throwaway terminals and every raw result is checked, then that focus and the visible workspaces are where they started | Locally only (needs the Hyprland session; uses a little model usage) |

The unit tests need no login and call no model. A tool never touches the
engine itself, only the `Sys` it is handed, so a test hands it a fake one:
`fakeSys` in `tests/fake.ts` answers commands with canned output and records
what was run, and `fakeDesktop` is a small simulated Hyprland on top of it.
`tests/engine.test.ts` goes through the engine instead, to prove the wiring in
`hooks/register.ts`.

When a tool misbehaves on the real machine, the fix comes with a test that
fails without it. The tests name where each such case was found. A test that
has never been seen to fail proves little: break the line it guards once and
watch it go red.

## What comes next, and where it goes

Planned, not built. Each has its place so the next change is an addition, not
a redesign.

| Planned | Where it goes |
|---------|---------------|
| **App panels** that replace bar surfaces (what needs me, cards, system health) | A `ui.render` hook on `Pane` in `register.ts` (renamed `register.tsx`), with each panel in its own file under a new `panels/` folder |
| **Snapshot at session start**, so every session is reversible | The `session.start` hook in `register.ts`, calling a snapshot command that Nix provides (the btrfs and snapper side stays in Nix; only the trigger lives here) |

Decided against (owner, 2026-12-23): giving every session the user's activity
as it opens. What `context` returns leaves the machine as part of the
conversation, so it is sent only when a session calls the tool. What every
session does open with is `session/machine.ts`: facts about the machine, none
about the user. Anything added there must pass that test.

Skills, agents and command hooks that should follow the user into every
session (not only this repo) can move here too: a plugin also loads `skills/`,
`agents/` and classic command hooks. The repo's own `.claude/` keeps what is
only about working on this repo (the edit-time checks, the shared-checkout
guard, the land nudge).
