// Pointing, both ways: `spotlight` lets Claude point at something on screen
// for the user, and `pick_target` lets the user point at something for Claude.
// Both drive the bar (home/quickshell/Spotlight.qml, RegionShot.qml) through
// the claudeos-spotlight and claudeos-pick commands that Nix installs.
import { has, isHyprAvailable, sh, text } from './lib'
import type { Args, Sys, Tool } from './lib'

type Monitor = {
  name: string
  focused: boolean
  x: number
  y: number
  width: number
  height: number
  scale: number
  transform: number
  activeWorkspace: { id: number }
  specialWorkspace?: { id: number }
}

type Client = {
  class: string
  title: string
  mapped: boolean
  hidden: boolean
  workspace: { id: number }
}

async function hyprJson<T>(sys: Sys, what: string): Promise<T[]> {
  try {
    return JSON.parse((await sh(sys, ['hyprctl', '-j', what])).stdout) as T[]
  } catch {
    return []
  }
}

// "Claude points": the tool face of the bar's Spotlight overlay. Two things
// the raw command leaves to the caller are done here, because both were got
// wrong by hand on day one (2026-11-05):
//   - rectangle coordinates are MONITOR-relative (what a screenshot of that
//     monitor shows), then offset into Hyprland's global layout. The laptop
//     panel is not at 0,0 once a second monitor has ever been arranged, so a
//     "global" 600,300 can be entirely off screen.
//   - a window miss answers with the windows that ARE visible, so the next
//     call can name one and need not guess a class again.
async function spotlight(sys: Sys, args: Args): Promise<string> {
  if (!(await isHyprAvailable(sys))) {
    return 'Not in a Hyprland session (hyprctl unreachable) — nothing to point at from here.'
  }
  if (!(await has(sys, 'claudeos-spotlight'))) {
    return 'claudeos-spotlight is not on PATH (needs a rebuild that includes modules/apps/spotlight.nix).'
  }
  const window = text(args.window)
  const callout = text(args.text)
  const seconds = typeof args.seconds === 'number' && args.seconds > 0 ? args.seconds : 0
  const duration = seconds === 0 ? [] : ['--for', String(seconds)]

  if (window !== '') {
    const ran = await sh(sys, ['claudeos-spotlight', 'window', window, callout, ...duration])
    if (ran.code === 0) return `Spotlight on window '${window}' (layout rect: ${ran.out}).`

    const monitors = await hyprJson<Monitor>(sys, 'monitors')
    const shown = new Set(
      monitors.flatMap(one => [one.activeWorkspace.id, ...(one.specialWorkspace ? [one.specialWorkspace.id] : [])]),
    )
    const visible = (await hyprJson<Client>(sys, 'clients'))
      .filter(one => one.mapped && !one.hidden && shown.has(one.workspace.id))
      .map(one => `  ${one.class} — ${one.title}`)

    return [
      `No visible window matches '${window}'. Windows on the visible workspaces (class — title):`,
      ...visible,
    ].join('\n')
  }

  const { x, y, width, height } = args
  if (![x, y, width, height].every(Number.isInteger)) {
    return "Provide either 'window', or integer 'x', 'y', 'width' and 'height' (px relative to the monitor's top-left)."
  }
  const [left, top, wide, tall] = [x, y, width, height] as [number, number, number, number]

  // Monitor origin and logical size (px / scale; a 90 or 270 degree transform
  // swaps the axes).
  const named = text(args.monitor)
  const monitors = await hyprJson<Monitor>(sys, 'monitors')
  const monitor = monitors.find(one => (named === '' ? one.focused : one.name === named))
  if (monitor === undefined) {
    return `No monitor named '${named}'. Connected: ${monitors.map(one => one.name).join(', ')}`
  }
  const [pxWide, pxTall] =
    monitor.transform % 2 === 1 ? [monitor.height, monitor.width] : [monitor.width, monitor.height]
  const logicalWide = Math.floor(pxWide / monitor.scale)
  const logicalTall = Math.floor(pxTall / monitor.scale)
  if (
    wide <= 0 || tall <= 0 ||
    left >= logicalWide || top >= logicalTall ||
    left + wide <= 0 || top + tall <= 0
  ) {
    return `That rectangle is not on ${monitor.name} (${logicalWide}x${logicalTall} logical px, origin at its top-left) — nothing shown.`
  }
  const ran = await sh(sys, [
    'claudeos-spotlight', 'rect',
    String(monitor.x + left), String(monitor.y + top), String(wide), String(tall),
    callout, ...duration,
  ])

  return ran.code === 0
    ? `Spotlight on ${monitor.name} at ${left},${top} ${wide}x${tall}.`
    : `claudeos-spotlight failed: ${ran.out}`
}

type Picked = {
  monitor: string
  x: number
  y: number
  width: number
  height: number
  global: { x: number; y: number }
  window: null | {
    address: string
    class: string
    initialClass: string
    title: string
    pid: number
    workspace: unknown
    floating: boolean
  }
}

// A tool call may run for ten minutes at most, so the wait stops short of it.
const PICK_MAX_SECONDS = 580

// "Point at it": the inverse of spotlight. Arms the selector (RegionShot.qml,
// pick mode): a pill with the prompt on every monitor, then Super+Shift+P or
// a click on it freezes that monitor; the user clicks a window or drags a
// box, and the window's identity and geometry come back. claudeos-pick blocks
// on a file the bar writes, so this call takes as long as the user does.
async function pickTarget(sys: Sys, args: Args): Promise<string> {
  if (!(await isHyprAvailable(sys))) {
    return 'Not in a Hyprland session (hyprctl unreachable) — nobody can point at anything from here.'
  }
  if (!(await has(sys, 'claudeos-pick'))) {
    return 'claudeos-pick is not on PATH (needs a rebuild that includes modules/apps/pick.nix).'
  }
  const asked = Number.isInteger(args.seconds) && (args.seconds as number) > 0 ? (args.seconds as number) : 300
  const seconds = Math.min(asked, PICK_MAX_SECONDS)
  const ran = await sh(
    sys,
    ['claudeos-pick', '--prompt', text(args.prompt), '--timeout', String(seconds)],
    { timeoutMs: (seconds + 15) * 1000 },
  )

  if (ran.hasNotRun) return `claudeos-pick did not finish: ${ran.out}`
  if (ran.code === 1) {
    return 'The user cancelled the pick (Esc, or Cancel on the pill) — ask, do not retry on your own.'
  }
  if (ran.code === 2) return `No pick within ${seconds}s: ${ran.out}`
  if (ran.code !== 0) return `claudeos-pick failed (exit ${ran.code}): ${ran.out}`

  let picked: Picked
  try {
    picked = JSON.parse(ran.stdout) as Picked
  } catch {
    return ran.out
  }
  const at = `${picked.x},${picked.y} ${picked.width}x${picked.height}`
  const layout = `layout: ${picked.global.x},${picked.global.y}`
  const { window } = picked
  if (window === null) {
    return `The user dragged a box on ${picked.monitor}: ${at} (monitor-relative px; ${layout}). No single window matches it.`
  }

  return [
    `The user picked a window on ${picked.monitor}:`,
    `  address: ${window.address}`,
    `  class: ${window.class} (initialClass ${window.initialClass})`,
    `  title: ${window.title}`,
    `  pid: ${window.pid}  workspace: ${typeof window.workspace === 'object' ? JSON.stringify(window.workspace) : String(window.workspace)}  floating: ${window.floating}`,
    `  geometry: ${at} monitor-relative px (${layout})`,
  ].join('\n')
}

async function spotlightClear(sys: Sys): Promise<string> {
  if (!(await isHyprAvailable(sys)) || !(await has(sys, 'claudeos-spotlight'))) {
    return 'No live Spotlight to clear here.'
  }

  return (await sh(sys, ['claudeos-spotlight', 'clear'])).code === 0
    ? 'Spotlight cleared.'
    : 'Could not reach the bar.'
}

export const pointing: readonly Tool[] = [
  // The description is the whole of what tells an agent WHEN to point. It is
  // deliberately conservative (PHILOSOPHY.md: "interruptions must earn their
  // moment"): dimming the user's screen is an interruption, so it is for when
  // they are looking for something, not for every mention of a window.
  {
    name: 'spotlight',
    description:
      'Point at something on the screen for the user: dims everything except one window or rectangle, rings it, and shows a short callout beside it. ' +
      'Use it when the user asks where something is, or cannot find a thing you told them to look at or click — showing beats describing. ' +
      'Do not use it for routine mentions of a window; dimming the screen is an interruption. ' +
      'Harmless by design: takes no keyboard focus, clicks pass through to the apps underneath, and it always times out. A new call replaces the previous spotlight. ' +
      'Target EITHER a window (preferred — its position is looked up for you) OR a rectangle. Only works inside the live Hyprland session.',
    inputSchema: {
      type: 'object',
      properties: {
        window: {
          type: 'string',
          description:
            'Window to point at: a class (e.g. firefox, com.mitchellh.ghostty; a substring is enough) or a Hyprland address (0x…). Must be on a visible workspace. On a miss the reply lists the visible windows.',
        },
        x: {
          type: 'integer',
          description:
            'Rectangle left edge, px from the left edge of the monitor (the coordinates a screenshot of that monitor shows)',
        },
        y: { type: 'integer', description: 'Rectangle top edge, px from the top edge of the monitor' },
        width: { type: 'integer', description: 'Rectangle width in px' },
        height: { type: 'integer', description: 'Rectangle height in px' },
        monitor: {
          type: 'string',
          description:
            'Monitor the rectangle is on, e.g. eDP-1 (default: the focused monitor). Ignored for window targets.',
        },
        text: {
          type: 'string',
          description:
            'Short callout shown beside the target — one line, a few words (e.g. "The save button is here")',
        },
        seconds: { type: 'number', description: 'How long it stays (default 8, max 60)' },
      },
    },
    run: spotlight,
  },
  {
    name: 'spotlight_clear',
    description: 'Dismiss the current spotlight immediately (it also times out by itself).',
    inputSchema: { type: 'object', properties: {} },
    run: spotlightClear,
  },
  // Point at it: the one tool here that WAITS on the user. Its description
  // says so, and says when a click beats a guess.
  {
    name: 'pick_target',
    description:
      'Ask the user to point at something on their screen. A pill with your prompt appears at the bottom of every monitor (nothing is frozen yet, so they can switch to the right window first); when they press Super+Shift+P or click the pill, that monitor freezes and they click a window or drag a box. ' +
      'Returns the picked window (Hyprland address, class, title, pid, workspace, floating) and its geometry, or just the geometry for a box that is not one window. ' +
      'Use it when the user says this window / that one / over here, when several windows share a class and you cannot tell which they mean, or when you need an exact region (a window rule, a spotlight target, a crop). ' +
      'It BLOCKS until they act or the timeout, so say what you need in the prompt and call it once; a cancel (Esc, or the Cancel button on the pill) means stop and ask, not retry. Only works inside the live Hyprland session.',
    inputSchema: {
      type: 'object',
      properties: {
        prompt: {
          type: 'string',
          description:
            'What to point at, shown on screen beside the selector — short, e.g. "the terminal you want pinned"',
        },
        seconds: {
          type: 'integer',
          description: `How long to wait for the user to pick (default 300, max ${PICK_MAX_SECONDS}); the user may first have to walk to the right window`,
        },
      },
      required: ['prompt'],
    },
    run: pickTarget,
  },
]
