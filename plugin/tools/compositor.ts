// Runtime config checks: the ones `nix build` cannot do, because a build only
// evaluates Nix and never parses the generated Hyprland config or the bar's
// QML (CLAUDE.md, "Compositor config isn't validated by the build").
import { grep, has, isDir, isFile, isHyprAvailable, sh, text } from './lib'
import type { Args, Sys, Tool } from './lib'

const NO_SESSION =
  'Not in a Hyprland session (hyprctl unreachable) — this tool only works from the live session.'

// Validates config against the Hyprland BINARY via `--verify-config`.
//
// This once trialed the value live with `hyprctl keyword` + `hyprctl reload`.
// It was rebuilt 2026-08-15 because `keyword` is gated on CONFIG_LEGACY and
// `eval` on CONFIG_LUA in src/debug/HyprCtl.cpp, exact mirror images, so a
// tool built on `keyword` stops working the moment the config migrates to
// Lua. `--verify-config` is format-agnostic, mutates nothing, needs no reload
// and does not require a running session.
async function hyprConfigCheck(sys: Sys, args: Args): Promise<string> {
  const field = text(args.field)
  const value = text(args.value)
  const snippet = text(args.snippet)
  const dir = `${sys.env.HOME ?? "/"}/.config/hypr`

  // Which config is deployed. Hyprland picks by extension and .lua WINS
  // whenever it exists (src/config/ConfigManager.cpp), so check it first.
  let config: string
  let format: 'lua' | 'hyprlang'
  if (await isFile(sys, `${dir}/hyprland.lua`)) {
    config = `${dir}/hyprland.lua`
    format = 'lua'
  } else if (await isFile(sys, `${dir}/hyprland.conf`)) {
    config = `${dir}/hyprland.conf`
    format = 'hyprlang'
  } else {
    return 'No deployed Hyprland config found under ~/.config/hypr/.'
  }

  let trial: string
  if (snippet !== '') {
    trial = snippet
  } else if (field !== '' && value !== '') {
    if (format === 'lua') {
      return [
        `Deployed config is Lua (${config}); field/value is hyprlang shape.`,
        "Pass 'snippet' instead, e.g. snippet='hl.config{ general = { gaps_in = 2 } }'",
      ].join('\n')
    }
    trial = `${field} = ${value}`
  } else {
    return [
      "Provide either 'snippet', or both 'field' and 'value' (hyprlang only).",
      `Deployed format: ${format} (${config})`,
    ].join('\n')
  }

  // Under Lua, --verify-config EXECUTES the config. A top-level hl.exec_cmd
  // runs for real; the same call inside hl.on("hyprland.start") does not.
  // Refuse the dangerous shape so a validation tool never spawns processes.
  if (format === 'lua' && trial.includes('exec_cmd') && !trial.includes('hyprland.start')) {
    return [
      'Refusing: a top-level hl.exec_cmd EXECUTES during --verify-config.',
      'Wrap it in hl.on("hyprland.start", function() ... end) and retry.',
    ].join('\n')
  }

  const made = await sh(sys, ['mktemp', '-d'])
  const tmp = made.stdout.trim()
  if (made.code !== 0 || tmp === '') return `Could not make a temp folder: ${made.out}`
  // Keep the original extension: Hyprland selects its parser from it.
  const trialConfig = `${tmp}/hyprland.${format === 'lua' ? 'lua' : 'conf'}`
  await sh(sys, ['cp', config, trialConfig])
  await sh(sys, ['chmod', 'u+w', trialConfig])
  await sh(sys, ['tee', '-a', trialConfig], { stdin: `\n${trial}\n` })

  // XDG_RUNTIME_DIR is mandatory: without it Hyprland aborts with
  // "XDG_RUNTIME_DIR is not set!" and exit 134, identically for a good and a
  // bad config, so that abort must never be read as a verdict.
  const runtimeDir =
    sys.env.XDG_RUNTIME_DIR ?? `/run/user/${(await sh(sys, ['id', '-u'])).stdout.trim()}`
  const ran = await sh(sys, ['Hyprland', '--verify-config', '-c', trialConfig], {
    env: { XDG_RUNTIME_DIR: runtimeDir },
  })
  await sh(sys, ['rm', '-rf', tmp])

  const lines = [`format: ${format}   base: ${config}`, `trial:  ${trial}`]
  if (ran.code === 0 && ran.out.includes('config ok')) {
    lines.push('verdict: OK — config parses with the trial applied')
  } else if (!ran.hasNotRun && /Config parsing result|Config error|error/.test(ran.out)) {
    // "Config parsing result" is the verifier's own heading: once it prints
    // that, it ran and judged the config. The Lua parser's complaints
    // ("unknown config key ...") carry no "error" word, and without this
    // heading every rejected Lua trial was reported as UNVERIFIABLE.
    lines.push('verdict: REJECTED')
    lines.push(...grep(ran.out, /config error|error|unknown|invalid|expected/i, 10))
  } else {
    lines.push(
      `verdict: UNVERIFIABLE (rc=${ran.code}) — the verifier could not run; this is NOT a config verdict`,
    )
    lines.push(...ran.out.split('\n').slice(-5))
  }

  return lines.join('\n')
}

async function hyprConfigErrors(sys: Sys, args: Args): Promise<string> {
  if (!(await isHyprAvailable(sys))) return NO_SESSION
  const lines: string[] = []
  if (args.reload === true) lines.push(`hyprctl reload: ${(await sh(sys, ['hyprctl', 'reload'])).out}`)
  const errors = (await sh(sys, ['hyprctl', 'configerrors'])).out
  lines.push(`configerrors: ${errors === '' ? '(none — green)' : errors}`)

  return lines.join('\n')
}

// Stops every process whose command line matches `pattern` and makes sure it
// is gone. SIGTERM alone is not enough: a bar that crashed can hang in its own
// crash handler (blocked writing to a pipe, 2026-11-11), ignore TERM, and keep
// the layer and D-Bus names it held. Answers a note only when it escalated.
async function stopBar(sys: Sys, pattern: string): Promise<string> {
  const isRunning = async () => (await sh(sys, ['pgrep', '-f', pattern])).code === 0
  if ((await sh(sys, ['pkill', '-f', pattern])).code !== 0) return ''
  for (let i = 0; i < 10; i++) {
    if (!(await isRunning())) return ''
    await sys.sleep(200)
  }
  await sh(sys, ['pkill', '-KILL', '-f', pattern])
  await sys.sleep(200)
  const left = (await sh(sys, ['pgrep', '-f', pattern])).stdout.trim().split('\n').join(' ')

  return left === ''
    ? 'note: a hung bar process ignored SIGTERM and was killed with SIGKILL.'
    : `note: a bar process survived SIGKILL (pids: ${left}) — D-Bus registration warnings below may be its doing.`
}

// Turns a `qs -p` log into a verdict for the QML in `qmlDir`. The loader
// states its own outcome ("Configuration Loaded" / "Failed to load
// configuration"), so that decides load success, not a search for "error":
// Quickshell's service warnings carry that word whenever another process
// already holds a D-Bus name (polkit agent, notification server, tray host),
// which says nothing about the QML and once failed a clean bar (2026-11-11).
function loadVerdict(rawLog: string, qmlDir: string): string {
  // Quickshell colors its log even into a file; strip that so the category
  // filter below sees "quickshell.service.polkit:" and not escape codes.
  const log = rawLog.replace(/\x1b\[[0-9;]*m/g, '')
  if (!log.includes('Configuration Loaded')) {
    if (log.includes('Failed to load configuration')) {
      return [
        'FAIL — QML load error (the bar would be blank). Offending chain:',
        ...grep(log, /ERROR/, 20),
      ].join('\n')
    }

    return [
      'FAIL — the bar neither loaded nor reported a load error within the wait (crashed or hung at startup?). Log:',
      ...log.trimEnd().split('\n').slice(-20),
    ].join('\n')
  }
  const problems = log
    .split('\n')
    .filter(line => !/quickshell\.(service|dbus)[a-z.]*:|QDBusError/.test(line))
    .filter(line =>
      /error|caused|unavailable|is not defined|is not a function|unable to assign/i.test(line),
    )
    .slice(0, 20)

  return problems.length > 0
    ? [
        'FAIL — the config loads, but logs QML errors at startup (the affected bindings are dead):',
        ...problems,
      ].join('\n')
    : `PASS — ${qmlDir} loads clean against the deployed Theme.qml.`
}

// Load-checks the bespoke Quickshell bar QML without a NixOS rebuild: the
// deployed ~/.config/quickshell (for the generated Theme.qml and cava.conf)
// with the repo's *.qml laid over it. Briefly stops and restarts the live bar,
// because two instances fight over the layer and the
// org.freedesktop.Notifications name.
async function quickshellCheck(sys: Sys, args: Args): Promise<string> {
  if (!(await isHyprAvailable(sys))) return NO_SESSION
  if (!(await has(sys, 'qs'))) return 'quickshell (qs) not on PATH'

  const homeDir = sys.env.HOME ?? "/"
  const repo = sys.env.CLAUDEOS_DIR ?? `${homeDir}/.config/claudeos`
  const qmlDir = text(args.qml_dir) === '' ? `${repo}/home/quickshell` : text(args.qml_dir)
  const deployed = `${homeDir}/.config/quickshell`
  if (!(await isDir(sys, deployed))) return `No deployed config at ${deployed}`
  if (!(await isDir(sys, qmlDir))) {
    return `QML source dir not found: ${qmlDir} (pass qml_dir for worktrees)`
  }

  const made = await sh(sys, ['mktemp', '-d', '/tmp/qs-check.XXXXXX'])
  const dest = made.stdout.trim()
  if (made.code !== 0 || dest === '') return `Could not make a temp folder: ${made.out}`
  const log = `${dest}/load.log`
  await sh(sys, ['cp', '-rL', `${deployed}/.`, `${dest}/`])
  await sh(sys, ['chmod', '-R', 'u+w', dest])
  await sh(sys, ['find', qmlDir, '-maxdepth', '1', '-name', '*.qml', '-exec', 'cp', '-t', dest, '{}', '+'])

  // Anchored command-line match: the bar runs with no arguments, so this hits
  // every bar instance (strays included) but not the -p preview or unrelated
  // processes that merely mention quickshell. Both argv[0] forms: the wrapper
  // starts the bar as `bin/quickshell`, but after a crash Quickshell relaunches
  // itself in place as `bin/.quickshell-wrapped`. Matching only the first left
  // a relaunched bar alive beside the restarted one: two bars, every earcon
  // twice (2026-11-11).
  const stray = await stopBar(sys, 'bin/(\\.quickshell-wrapped|quickshell)$')

  // Detached, with every stream off this call's pipes: `$.process.run` waits
  // for the pipes to close, and the bar must outlive it.
  await sh(sys, ['sh', '-c', 'setsid qs -p "$1" >"$2" 2>&1 </dev/null &', 'sh', `${dest}/shell.qml`, log])
  // Poll for the loader's own verdict line, then give startup bindings a
  // moment to log their errors.
  for (let i = 0; i < 16; i++) {
    const soFar = (await sh(sys, ['cat', log])).stdout
    if (/Configuration Loaded|Failed to load configuration/.test(soFar)) break
    await sys.sleep(500)
  }
  await sys.sleep(1000)
  const verdict = loadVerdict((await sh(sys, ['cat', log])).stdout, qmlDir)

  await stopBar(sys, `${dest}/shell.qml`)
  await sh(sys, ['sh', '-c', 'setsid qs >/dev/null 2>&1 </dev/null &'])
  await sh(sys, ['rm', '-rf', dest])

  return [verdict, ...(stray === '' ? [] : [stray]), '(live bar restarted)'].join('\n')
}

export const compositor: readonly Tool[] = [
  {
    name: 'hypr_config_check',
    description:
      'Validate Hyprland config against the Hyprland binary with --verify-config (nix build cannot check generated config contents). Appends a trial line to the deployed config in a temp copy and parses it — nothing is mutated, no reload, no live session needed. Works for both hyprlang (.conf) and Lua (.lua); the deployed format is auto-detected. Verdicts are OK / REJECTED / UNVERIFIABLE — UNVERIFIABLE means the verifier itself could not run and is NOT a statement about the config.',
    inputSchema: {
      type: 'object',
      properties: {
        field: {
          type: 'string',
          description:
            'hyprlang keyword, e.g. windowrule, general:gaps_in (hyprlang configs only; use snippet for Lua)',
        },
        value: { type: 'string', description: 'Value to trial, e.g. "float on, match:class ^(foo)$"' },
        snippet: {
          type: 'string',
          description:
            'Raw config text to append verbatim — required for Lua, e.g. hl.config{ general = { gaps_in = 2 } }. Takes precedence over field/value.',
        },
      },
      required: [],
    },
    isReadOnly: true,
    run: hyprConfigCheck,
  },
  {
    name: 'hypr_config_errors',
    description:
      'Report hyprctl configerrors for the running Hyprland session (empty = green). Optionally hyprctl reload first to re-parse the deployed config. Only works inside the Hyprland session.',
    inputSchema: {
      type: 'object',
      properties: {
        reload: {
          type: 'boolean',
          description: 'Run hyprctl reload before checking (default false)',
          default: false,
        },
      },
    },
    run: hyprConfigErrors,
  },
  {
    name: 'quickshell_check',
    description:
      'Load-check the bespoke Quickshell bar QML from repo source without a NixOS rebuild: overlays repo *.qml onto a copy of the deployed config (generated Theme.qml/cava.conf) and runs qs -p. One broken QML file blanks the whole bar, so run this before rebuilding. Briefly restarts the live bar. Only works inside the Hyprland session.',
    inputSchema: {
      type: 'object',
      properties: {
        qml_dir: {
          type: 'string',
          description:
            'QML source dir to check (default $CLAUDEOS_DIR/home/quickshell — pass explicitly from worktrees)',
        },
      },
    },
    run: quickshellCheck,
  },
]
