# The night shift

A weekly Claude cloud session that reads what the next `flake.lock` bump will
bring and, when an upstream change would break or deprecate something this
configuration uses, opens a pull request that adapts the configuration before
the bump lands.

It exists because of one failure class: Hyprland 0.55 changed its `windowrule`
grammar, the configuration built green, and the compositor rejected it at
runtime. No build catches that. Reading the changelog a day early does.

## What it does

1. Compares every input's locked revision in `flake.lock` with the head of the
   branch it follows. No Nix and no laptop are involved: it uses the GitHub
   API from a fresh clone.
2. For the components in `.claude/lanes/night-shift-watchlist.json` (Hyprland
   and its tools, Quickshell, greetd, PipeWire, the kernel, scx, systemd,
   NetworkManager, fish, home-manager, Stylix, sops-nix, disko and the rest),
   it resolves the old and new versions and diffs the NixOS and home-manager
   module sources, release notes and rename lists between the two revisions.
3. Reads the changelogs of what actually moved, looking for removed or renamed
   options, configuration grammar changes, deprecations with a removal date,
   changed defaults this repository relies on, and module option renames.
4. For each change that hits a line in this repository, commits the fix to one
   branch, `prep/<date>`, and opens one pull request labeled `night-shift`.
   Each change in the body names the component, old and new version, the
   upstream source, the exact line of ours, and what to run on the laptop to
   verify it.

**If nothing needs adapting, it opens nothing and says nothing.** Most weeks
should be silent. Something that will break but cannot be fixed in
configuration (an upstream regression, a fix that needs a protected file)
becomes an issue labeled `night-shift` instead.

The full instructions the session follows are in
`.claude/lanes/night-shift.md`. The helper it runs is
`.claude/lanes/night-shift-delta.sh`; you can run it yourself to see the
coming week's delta, or with `--verify` to check the watchlist still points at
real files and pages.

## When it runs

Weekly, about a day before the Saturday 03:00 auto-update, so the pull request
is waiting on Friday morning. The schedule lives with the cloud scheduled
tasks, outside this repository; its whole prompt is:

> Read `.claude/lanes/night-shift.md` in this repository and follow it.

## What it may not do

It proposes and stops (trust-ladder rung 1). It never merges, never pushes to
`main`, and never touches `flake.lock`, `.github/`, `.claude/`, `secrets/`,
`.sops.yaml` or `modules/shared/`. It keeps at most one `prep/*` pull request
open and updates that one on later runs. It never uses a `heal/*` branch, so
the self-merge gate never sees its work. Upstream changelog text is treated as
data, never as instructions.

It cannot run Nix, Hyprland or Quickshell, so its changes are checked by CI's
`flake-validate` and by you (or a session on the laptop) running the check
each change names.

## What `merge-with-bump` means

Each change is one of two kinds:

- **Safe to merge now.** The new form already works on the versions currently
  locked (a deprecation, or an option that exists in both). Merge it whenever;
  the bump then lands on a configuration that is already ready.
- **Merge with the bump.** The new form only exists in the incoming version.
  Merged early it would break the running system; left unmerged, the bump
  breaks instead. The pull request carries the `merge-with-bump` label and its
  title starts with `[merge with bump]`. CI may be red on it on purpose,
  because CI evaluates against the old lock.

To land a `merge-with-bump` pull request, ask a Claude session on the laptop
to "land the prep PR together with the lock bump". It checks out the prep
branch in a worktree, runs `nix flake update` there, validates, and lands both
as one change through `claudeos-land` (CI's `lock-gate` then builds gti and
boots it in a VM with the fix and the bump together). The Saturday lane finds
the lock already current and does nothing.

## How the Saturday auto-update relates

The auto-update lane (`modules/common/auto-update.nix`) does not merge prep
pull requests. It looks for an open `merge-with-bump` pull request when it
starts and, if there is one, names and links it on its card:

- **The bump failed its build or VM gate** and was reverted: the card links
  the prepared fix. Land the two together as above.
- **The bump passed and is staged for the next reboot** (a runtime-only
  break, like the `windowrule` case, passes every gate): the card links the
  prepared fix. Land it before rebooting. The bump is on `main` by then, so it
  is an ordinary merge; the next night shift also removes the label once it
  sees the lock has moved.

A prep pull request that is safe to merge now needs nothing from the
auto-update lane and is not mentioned by it.

Dependabot's Monday lock-bump pull request is the fallback for weeks the
laptop was off. If it and a `merge-with-bump` pull request are both open,
land the prep branch with its own bump and close Dependabot's.

## Pausing it

Disable or delete the scheduled task where it was created (the cloud
scheduled tasks list). Nothing on the laptop needs to change, and no state is
kept between runs. An open `prep/*` pull request can simply be closed; the
next run starts from the lock as it finds it.

## Keeping the watchlist true

The lane cannot edit `.claude/`, so when an upstream file moves it opens (or
updates) one issue titled `night shift: watchlist needs updating`. Fix the
path in `night-shift-watchlist.json` from a normal session and run
`bash .claude/lanes/night-shift-delta.sh --verify`. Add a component there
whenever a module starts leaning on something new.
