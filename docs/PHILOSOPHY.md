# The ClaudeOS Philosophy

*Last substantially revised 2026-06-12, capturing the session in which most of
these conclusions were reached. This document is the **why** of ClaudeOS. If
you are a future Claude session (or a future Tom) making a design decision,
read this first — the goal is that you reach the same conclusions we did, or
knowingly improve on them.*

---

## What ClaudeOS is

ClaudeOS is a NixOS configuration optimized for one person's life, with Claude
woven into the operating system — not as a chatbot in a window, but as the
system's maintainer, narrator, and (increasingly) its hands. It is also,
deliberately, a vehicle for experimentation: its owner runs it *because*
trying bleeding-edge plumbing is the fun part.

It is also, since 2026-10, **upstream of a small shared baseline**
(`modules/shared/`) that a private fleet flake of headless servers consumes as
a pinned input. The direction is one-way: settings both flakes would otherwise
duplicate flow from here to there; nothing host-specific or private ever flows
back. The desktop, the agents, and the lanes below stay claudeos's own.

## The daily-driver rule

*Added 2026-07-13, from an explicit owner correction mid-overnight-run.*

ClaudeOS is not only a showcase. It is the machine its owner actually lives
on — general surfing, AI workflow, productivity — and **usability outranks
demonstration**. "Don't make the system unusable just to show off." The
ambition, in the owner's words: a daily driver *augmented in a way never
thought of before — elevate over what Copilot PCs are trying to do*. The
Copilot-PC shape is an assistant summoned in front of the OS; the ClaudeOS
shape is the assistant behind it, holding the system's own knowledge and
levers.

In practice: judge every feature by daily utility first. Glanceable beats
animated; quiet beats noisy; battery-aware beats impressive (the panel is
12.5"). Proactive behaviors must earn their interruptions — this is the
proactivity doctrine's "one thing, never a feed," now with teeth against
showcase-driven regressions. When a showcase idea and usability conflict,
usability wins; the showcase value of ClaudeOS comes *from* it being a real,
lived-in system, so degrading the latter spends the former.

**One key in, not a shortcut per feature** (2026-11, owner decision). Thirteen
separate Claude shortcuts read as "disjointed ideas glued together." So
Super+Space opens one surface, the summon, that launches apps *and* runs every
Claude action from one ranked list (`lib/keybindings.nix` is the registry);
the summon itself, Claude quick launch and Point at it keep a direct key.
The summon took Super+Space from fuzzel because it had to be at least as
good a launcher (a ranked list with icons, no model call) before it could
earn the daily-driver key. A new action gets a registry entry, not a key —
unless it is only useful pressed repeatedly.

**The 2027-01 prune** (owner decision). A week of focus data put 97% of
screen time in the Claude app and Chrome, and 70 days of action counts
showed the launcher and quick launch in use and nearly everything else at
zero. So the registry was cut to three entries, and the summon stopped
being a router: the typed routes, the wish prompt, circle to ask, the shelf
and the needs-you key all went. None of these ideas was wrong. The Claude
app now does each of them better, with the plugin's tools for the parts
that need the machine. The rule this leaves: a capability that is a
conversation belongs in the app; the desktop keeps only what has to work
without one (launching, the Print tool, pointing).

## The founding insight

**NixOS is the only operating system where the entire system state is one git
repository. Therefore "the OS maintains itself" reduces to "an agent edits a
repo and opens a PR."**

On every other OS, a fix is imperative surgery on live state. Here, a fix is
always *text* — reviewable, revertible, attributable. This single property is
why an AI-maintained OS is tractable at all, and it is the root of almost
every design below: the self-heal agent that files fix PRs when units fail,
the hooks that make untested commits impossible, the boot menu that reads
like a changelog. When evaluating any new idea, ask: *does this exploit the
system-is-a-repo property, or fight it?*

## Why this exists (and why it failed once)

ClaudeOS was abandoned for Ubuntu in March 2026. The reasons are data, not
embarrassment:

1. **Integration pain** — file pickers, drag-and-drop, the Chrome extension,
   the VSCode extension all worked worse than on Ubuntu. Root causes: a niche
   compositor (Niri) and FHS assumptions in fast-moving proprietary tools.
2. **Declarative friction** — VSCode extensions and Claude/MCP configs were
   force-managed by Nix, so every experiment meant edit-nix-then-rebuild.
   The repo literally accumulated activation-script hacks fighting
   home-manager.
3. **The upgrade treadmill** — hand-bumping versions and hashes for
   fast-moving apps (the Claude desktop repack especially) was a sysadmin
   time sink.

What brought it back: a model capable enough to *be* the maintainer. The
economics of running an experimental OS change when the toil falls on Claude
instead of the owner. The first audit of this return found an idle-lock that
had silently never worked, a 12-weeks-dead auto-updater, and an unbounded
snapshot leak — the previous generation of tooling built things; this
generation can also *keep* them working.

## The two-ring rule

**The declarative model stops at the fast-moving Claude-ecosystem boundary.**

- **Ring 1 (declarative):** boot, hardware, services, shell, theming,
  security posture — Nix owns it, the repo is truth.
- **Ring 2 (mutable):** the claudeos plugin (our own Claude-facing code, see
  below), VSCode extensions (Marketplace-managed), Claude Code
  settings and MCP configs (seeded once by Nix, then owned by the live
  tools), the Claude binaries themselves (self-updating by design).

The failure mode this prevents: making Nix own a layer that hates being
owned. Experimentation in ring 2 is a file edit; reproducibility in ring 1 is
a rebuild. Never declare ring-2 state in Nix "for completeness" — that
instinct is how the March failure started. The same pattern applies at every
scale (e.g. coreutils: Rust uutils on the interactive PATH, GNU for system
scripts).

### The rule applies to our own code (2026-12-23)

For its first year ClaudeOS broke this rule with its own Claude integration:
every tool Claude could call on the OS was a Nix-built script, so changing one
tool description meant a Nix edit, a rebuild and a landing. That is ring-2
code held in ring 1, the same mistake as declaring someone else's fast-moving
config in Nix, made with our own.

The split, decided when sixty days of usage data showed the bespoke OS-level
Claude surfaces (keys, summon rows, scripts) nearly unused while the Claude
app itself dominated: **the app is the shell and the OS is its body.** OS
capabilities reach Claude as tools inside app sessions, not as separate keys
and scripts.

- **Nix keeps the body:** boot, hardware, compositor, snapshots, updaters,
  and the commands that touch them. Slow-changing, reproducible, rebuilt.
- **The claudeos plugin (`plugin/`) holds the integration:** the tools Claude
  calls, and next the session hooks, skills and panels. Fast-changing, read
  in place from the checkout, live in the next session with no rebuild.
- **The seam is one link and the PATH.** Nix links the plugin folder into
  the place Claude Code loads plugins from and installs the commands the
  tools call. Nothing else crosses.

The plugin is still in the repo and still lands through a PR, so the founding
insight holds: the system is one git repo and can maintain itself. What
changed is only that a change to the conversation between Claude and the OS
no longer has to pass through a system rebuild.

The test for where new code goes: *does Claude call it, or does the machine
boot with it?* If Claude calls it, it is plugin code. If the machine needs it
to boot, log in or stay healthy with no Claude running, it is Nix.

## The blast-radius rule

The two-ring rule draws the *ownership* boundary. This one draws the
**failure** boundary — the companion it was missing until 2026-08-26.

Bleeding-edge plumbing is a goal here (see Taste), but that commitment hides
two different bets under one phrase:

- **Adopt the successor early.** PipeWire, Wayland, nftables, systemd-boot.
  A consensus winner, replacing something everyone agrees is worse, already
  becoming the default elsewhere. The risk is being early, and time fixes it.
- **Run the experiment.** sched_ext schedulers, a freshly-rewritten config
  format, a Secret Service implementation at 0.6.0. No consensus winner,
  weekly churn, replacing something that already works fine. Time does not
  fix this one; only evidence does.

Both are "new system tech." They are not the same risk, and the taste bullet
alone does not distinguish them.

**The rule: a component's licence to be experimental is set by how it fails,
not by how new it is.** Two questions before adopting, and the second matters
more:

1. **How wide?** Does failure stay in its own lane (audio dies, a command
   errors, the network drops), or does it take the whole machine at once?
2. **How legible?** Will the failure *say what it is* — a dead unit, an error
   on screen, an obviously broken feature — or will it present as something
   else entirely?

Silent-and-wide is the dangerous quadrant, and it is rarer than it looks:
PipeWire, uutils, nftables, and sudo-rs all fail loudly and locally, and pass
without ceremony. What does not pass gets, at minimum:

- a named signature to watch for, written down *before* deploying, and
- a stated observation window with a rollback trigger — generations make
  reverting cheap, but only if someone decided in advance what would trigger
  it, and
- an entry in `docs/known-issues.md` that says what the user would *feel*,
  not just what the log line says.

Note what this rule does **not** ask for: a testbed soak on transporter. That
convention was real, and the scx adoption skipped it — but transporter has
gone unbooted since gti became the daily driver, so a rule that depends on it
is a rule that gets waived every time. Rollback plus a defined window is the
mitigation that actually exists on a one-machine setup. Prefer the honest
weaker control over the stronger one nobody performs.

The incident this was written from: `scx_lavd` 1.1.3 arrived in a routine
nixpkgs bump and began evicting itself from the kernel ~35 times an hour,
freezing all 8 CPUs for ~21 seconds each time. Maximally wide, and completely
illegible — it presented as "Chrome keeps hanging," so the hunt started in
the browser. The journal diary *did* catch it automatically and file it the
same morning, which is the system working; it filed it as two unlinked
entries ranked no higher than `i2c_designware: spurious STOP detected`, which
is the system failing. **A ledger that only grows is not narration.** If
`docs/known-issues.md` is mostly open entries, severity ranking is the thing
to fix before adding the next experiment.

## The proactivity doctrine

This is the philosophical core, reached after several wrong drafts. The wrong
drafts kept producing *widgets* — pipelines ending in a string on a status
bar. The realization:

**Jasper's question was "what should Tom know right now?" The operating-system
question is "what state should Tom's computer be in right now — and what work
should it have already done?"**

Information delivery is the *mouth*, and the mouth is the smallest organ. A
great assistant doesn't follow you around reading bullet points; it lays
things out before you ask, does the boring prelude while you're away, and
keeps half-finished things from dying. Hence:

1. **Prepare, don't just inform.** The output of proactivity is environments
   and artifacts (a prepared dashboard, a fetched attachment, a drafted
   reply), not notifications about things you could prepare yourself.
2. **Absence is the resource.** The laptop is idle ~20 hours a day.
   Proactivity mostly isn't real-time; it's overnight work product waiting at
   first login (Morning Desk, journal diary, weekly update — all run while
   nobody watches).
3. **One thing, never a feed.** Inherited from Jasper and kept as doctrine:
   surface the single most important thing, ranked hierarchy below it,
   system minutiae smallest. Interruptions must earn their moment.
4. **Autonomy is earned, not configured.** Every autonomous lane starts at
   the bottom rung: propose (a PR, a draft, a file) and let the human act.
   Graduation to just-do-it happens per-lane, with track record. Artifacts
   must be reversible — a branch, a draft, a discardable file; never a sent
   email, never a push to main. *First graduated lane (2026-06): the weekly
   flake update now applies itself (`autoApply = true`). It bought the rung
   with a mechanical gate rather than trust alone — the freshly built
   generation must boot green in a throwaway QEMU VM (multi-user reached,
   zero failed units, GDM up) before commit, push, or switch; a red run
   reverts flake.lock and hands the VM journal to the self-heal agent. The
   general rule this sets: a lane may also graduate by adding a machine
   check that catches the failure class a human review was catching —
   exploit the system-is-a-repo property (the entire next OS state is a
   derivation you can boot before betting the laptop on it). And the result
   stays reversible the NixOS way: the previous generation is one reboot
   away. Second graduated lane (2026-07): low-risk self-heal PRs now merge
   themselves — see "The rung-2 window" under the constitution. It bought its
   rung the same way, and the shape generalizes: **graduation is a narrow
   window plus a machine check, never a broad grant of trust.** Third
   graduated lane (2026-11): the desktop-update lane lands and switches a
   Claude Desktop release on its own. Its window is one input: the lock diff
   may touch only `claude-desktop-linux`, and only when the packaged version
   changed. Its machine check is the one every lock change already gets,
   CI's `lock-gate` (a full gti build and a VM boot), reached through
   `claudeos-land`. The app is the one package whose releases matter within
   the hour and whose upstream is our own build-gated packaging repo; the
   running app is never restarted, so a bad build costs one rollback and no
   sessions.*
5. **The computer's unique knowledge is attention and activity** — what's
   focused, what's half-done, whether you're even there. Web services know
   your calendar; only the OS knows your *state*. Future capabilities should
   mine this, structured state first: windows, tabs, cwd, git status.
   *Relaxed 2026-12 (owner decision):* content may be read too, on one
   condition: it is indexed and queried on this machine only, with no
   network and no model-API call in the path, behind mechanical exclusions
   for secrets, and the owner can inspect, forget or purge it at any time
   (local recall, `modules/apps/recall.nix`). Content that leaves the
   machine is still surveillance.
   *On request, 2026-12-23 (owner decision):* a session may ask for window
   titles, recently touched file paths and recent shell commands through
   the plugin's `context` tool, so "this" resolves without an explanation.
   Nothing about the owner's activity is sent as a session opens, web
   history is not offered, and the files and commands pass recall's
   exclusions first. The line that holds: the owner's own reference pulls
   context in; the system never pushes it. What the system does push, into
   every session, is about the machine alone: the host, the running
   generation and any failed services (the plugin's machine section).
6. **The system evolves from evidence, not from ideas** (2026-12). Beyond
   healing what breaks, the OS proposes changes to itself from what it
   measured: packages nothing executed in 90 days, tools run through comma
   again and again, a window dragged to the same place after every launch
   (the `evolve/*` lanes: closure review and friction mining). Both sit at
   the bottom rung: counts are mechanical, one model call writes the
   change, a script (never the model) checks the diff and opens the PR, and
   closing a PR unmerged means "never propose this again." Habit-derived
   proposals are shown locally before anything is pushed, because this repo
   is public. The night shift is the same idea aimed upstream: a cloud
   session reads the coming bump's changelogs while the laptop sleeps and
   leaves the adaptation PR waiting; silent when there is nothing to adapt.

### On Jasper specifically

Jasper (the Rust daemon) is the philosophy's reference implementation from
the pre-agentic era, and it got the doctrine right: significance-gated
thinking (only call the model when the world changed), single-insight
output, ownership awareness ("Alex has soccer," never "you have soccer").
**We deliberately did not revive the daemon.** It hand-rolls what Claude Code
now provides natively (tools, sessions, memory, rate limiting), and reviving
it would create a second brain with separate auth, memory, and voice. The
rule generalizes: **take the thinking, not the daemon.** Port doctrines into
prompts; let collectors be dumb scripts; let Claude Code be the only brain.

From 2026-07-11 the name lived on as a lane: dumb collectors (gcalcli,
weather) → one `claude -p` call carrying Jasper's persona → a sentence in the
bar's calendar popup. **That lane was retired on 2026-12-23 (owner decision):
it no longer did what its owner wanted.** The personal, household side now
belongs to the home agent, which runs off this laptop and is reached through
the Claude app and Telegram. A lane that lets the home agent reach into
ClaudeOS is a possible future, and it would start where every lane starts:
propose a change as a PR, never apply one. What stays is the doctrine Jasper
proved: significance-gated thinking, one insight and never a feed, ownership
awareness.

## The constitution

Autonomous agents editing the OS are made safe by *mechanical* rules, not
advisory ones:

- Repo-tracked Claude Code hooks enforce CLAUDE.md: every `.nix` edit is
  auto-formatted and parse-checked with errors fed back to the agent; a
  `git commit` with staged `.nix` changes is **denied** unless the flake
  evaluates. The constitution lives in git, so every change to what agents
  may do is a reviewable diff.
- Agents work on branches (`heal/*`) and open PRs. **A PR merges itself only
  inside the rung-2 window below; everything else waits for a human.**
  Interactive sessions are the human-present case of that rule (decided
  2026-10-29): Tom is in the conversation, so when a session's work is verified
  it lands itself with `claudeos-land`. That means validate, merge its PR, fast-forward
  `~/.config/claudeos`, switch this host, and sweep landed worktrees. Leaving
  verified work unmerged was the bigger failure. Worktrees that never got
  merged before a rebuild left the machine permanently half-built and the
  checkout confusing. A Stop hook makes the session land or say what's open.
  Unattended lanes (self-heal) never call it: they open PRs and stop.
  The one exception is the desktop-update lane, a graduated lane (proactivity
  rule 4) whose whole diff is one input in `flake.lock`.
- **One worktree per session.** The shared checkout (`~/.config/claudeos`) is
  what hosts deploy from, so nobody edits or commits there. A PreToolUse hook
  denies it. The 2026-10-29 incident: one session's commit swept up another's
  staged work and deployed it half-finished.
- Identity note: agents run as the user (a separate "agent user" fights
  Claude Code's per-user OAuth model — evaluated and rejected). Scoping comes
  from `--allowedTools` allowlists, systemd sandboxing where user units
  support it, cooldowns, and loop-prevention (never attach self-heal to
  itself).

### The rung-2 window (self-merging heal PRs)

*Second graduated lane, 2026-07-09. Implemented in
`.github/workflows/heal-automerge.yml`.* A `heal/*` PR squash-merges itself
when **all** of the following hold — and is held open with a comment
explaining why, the moment any one of them does not:

1. CI green on that exact commit: treefmt/statix/deadnix, a dry-run eval of
   every host, and one real `system.build.toplevel` build.
2. The diff touches **exactly one** `*.nix` file under `modules/` or `home/`.
3. It touches none of `flake.nix`, `flake.lock`, `.sops.yaml`, `secrets/`,
   `.github/`, `.claude/`, `modules/shared/`.
4. Forty changed lines or fewer.
5. A Claude machine-review returns exactly `VERDICT: APPROVE`.
6. No `heal-hold` label. *(Applying it is the human's stop button.)*
7. The PR head is still the commit CI tested.

The window is drawn so that everything inside it is **cheap to be wrong
about**. One module file cannot alter the boot path, the disk layout, the
secrets, the pinned inputs, or the rules governing agents — those are all
either protected paths or beyond a one-file diff. And the blast radius has a
floor NixOS gives us for free: a bad merge is one `git revert` or one reboot
into the previous generation.

`modules/shared/` is protected for the opposite reason: **a module with
downstream consumers is not cheap to be wrong about, whatever its size.** A
one-line change there can ride a pin bump onto machines this repo neither owns
nor tests, where a reboot into the previous generation is someone else's
recovery path.

Three properties make this a graduation rather than a surrender, and a future
change that breaks any of them un-earns the rung:

- **The gate is a machine check, not a vibe.** Rung 1's approval gate was a
  human reading a small diff. Rung 2 replaces it with the failure classes that
  human was actually catching — build breakage (a real toplevel build), style
  and dead-code drift (statix/deadnix), and "would a reviewer have commented?"
  (a Claude call with a strict `VERDICT:` contract, failing closed on silence,
  on garbled output, and on its own uncertainty). This is the rule item 4 of
  the proactivity doctrine sets: *a lane may graduate by adding a machine check
  that catches the failure class a human review was catching.*
- **The gate cannot be edited by what it gates.** `.github/` is a protected
  path, and `workflow_run` always executes the default branch's copy of the
  workflow. An agent cannot widen its own window — not even by merging a PR
  that widens it.
- **Machine gates never parse prose.** The human-readable review posted by
  `claude-code-review.yml` is written for Tom and is *not* consulted by the
  gate. The gate makes its own call with a one-line output contract. Prose
  written for a person is not a control signal; the day a review template gets
  reworded, merge behaviour must not change.

The honest residual risks, recorded rather than hidden: the diff is untrusted
text fed to the reviewing model, so prompt injection is possible in principle
(mitigated by the one-file/40-line window, the green build, and revertibility,
not eliminated); the branch prefix `heal/*` is the only thing marking a PR as
agent-authored, and a human can push that prefix too — which is acceptable
precisely because the gate judges content, never authorship; and `workflow_run`
hands a write token to a job that checks out PR-authored code, safe only while
that job refuses forks and never *executes* what it checks out.

## Security posture (decided, not pending)

The owner's explicit trade-offs — do not re-litigate these in future audits;
re-open them only if the threat model changes (e.g. the machine stops being
single-user):

- **No full-disk encryption.** Nothing confidential lives locally; boot
  friction isn't worth it.
- **Supply-chain looseness is deliberate — for Claude tooling.** `curl | bash`
  for Claude Code and unpinned MCP servers stay: freshness of Claude tooling
  outranks pinning. *Narrowed 2026-07-13 (go-public prep):* GitHub Actions are
  now SHA-pinned — the workflows carry the actor gates and the rung-2 merge
  gate, which makes them security-load-bearing rather than Claude tooling, and
  a public repo's workflows are the attack surface strangers can reach.
- **Claude autonomy over hardening** — passwordless `manage-units` for wheel,
  `@wheel` in nix trusted-users, `skipDangerousModePermissionPrompt` stay.
  The one carve-out: `manage-unit-files` is excluded (silently installing new
  root services crossed the line).
- What *is* enforced: sudo-rs, boot-editor off, LLMNR off, sops-nix for
  secrets, the constitution above.
- **Scope: these trade-offs are decided for the single-user laptop.** They do
  not travel with `modules/shared/`. A setting enters the shared layer only
  when the fleet flake chose it independently too (e.g. `@wheel` as a trusted
  user), never because the laptop's posture allows it.

## Cost doctrine

- Claude Max subscription ($200/mo) is the default lane for everything:
  headless `claude -p` and agent sessions ride it.
- Up to **$10–20/month API** is acceptable as headroom (reliability lane for
  background units, quality bumps) — the constraint is "no sticker shock,"
  enforced by spend caps, not abstinence.
- haiku for high-frequency paths (slugs, triage), sonnet-class for routine
  agentic work (the daily dashboard, the intent task lane), opus for rare
  high-stakes self-modification (the heal agent, the heal merge gate,
  update-failure triage — calls that edit or approve config changes and fire
  at most weekly). Everything event-driven or scheduled; nothing polls an
  LLM.
- **Nothing may require a frontier-of-frontier model to run.** Design with
  the best model available; run on the standard ones.

## Taste

These are aesthetic commitments that double as engineering bets:

- **Ephemerality is sacred.** The owner's deepest OS preference: software
  leaves no trace. Dev shells, `, foo` (comma), trace-free experimentation —
  protect this property; it is *why NixOS* in one word.
- **Bleeding-edge plumbing on purpose:** PipeWire, Wayland, systemd-boot,
  systemd-initrd, nftables, sched_ext schedulers, the oxidized userland
  (sudo-rs, uutils, fish 4, the Rust CLI ring, userborn, ntpd-rs, nixos-init
  with an overlay /etc: a boot-entry trial first, the default since
  2026-12-16). Trying new system tech is a
  goal, not a risk to minimize — but *which* risk is set by the blast-radius
  rule, not by this bullet. Adopting the successor early and running the
  experiment both live on this list and are not the same bet.
- **The system narrates itself.** Generations are named by what changed
  (boot menu as changelog), snapshots carry the same names, the journal
  diary keeps a ledger, every agent leaves an audit trail. A system you can
  read is a system you can trust with autonomy.
- **Desktop environment is a replaceable organ.** Hyprland + the bespoke
  Quickshell bar today (chosen 2026-07 after a specialisation trial answered
  GNOME's "heavy for what little it shows"; GNOME was chosen 2026-06 over
  Niri, then removed entirely once the trial stuck — the organ-swap thesis
  proven in practice). "Build what I want, adopt no one's desktop": the
  session is assembled from small freedesktop-interface implementations
  (greetd/regreet, gnome-keyring behind org.freedesktop.secrets, portals,
  hypridle/gammastep) rather than one bundled DE — commit to interfaces,
  stay loose on implementations. Core capabilities must stay DE-agnostic —
  artifacts are files, openers are URLs, notifications are libnotify.
  Compositor experiments return as specialisations, not rewrites (that
  mechanism is how this pivot shipped).
- **Testbed before primary.** transporter (the old Latitude) proves risky
  changes — DE pivots, integration claims, agent autonomy — before gti is
  touched.

## How to use this document

When proposing something new, check it against the failure that birthed each
rule: Does it make Nix own a fast-moving layer (March failure)? Does it end
in a widget when it could end in prepared work (the Jasper trap)? Does it
need a second brain (the daemon trap)? Does it grant silent autonomy instead
of earned autonomy? Does it cost per-poll instead of per-event? If it passes
those, it probably belongs here — and if it *changes* one of these
conclusions, update this file in the same PR, because this document is part
of ring 1: the philosophy is declarative too.
