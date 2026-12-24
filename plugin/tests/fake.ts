// A stand-in machine for the tests: a `Sys` (tools/lib.ts) whose commands are
// answered by the test, so a tool's logic runs with no compositor, no systemd
// and nothing changed on the real machine. `fakeDesktop` builds on it: a tiny
// simulated Hyprland that answers the `hyprctl` calls the window tools make
// and records every dispatch.
import type { Sys, Tool } from '../tools/lib'

export type Call = { argv: readonly string[]; stdin?: string; env?: Record<string, string> }
export type Reply = { exitCode?: number; stdout?: string; stderr?: string }

/** Answers one command; `undefined` means "no such command" (the run rejects). */
export type Answer = (argv: readonly string[], call: Call) => Reply | undefined

export function fakeSys(answer: Answer, files: Record<string, string> = {}): { sys: Sys; calls: Call[] } {
  const calls: Call[] = []
  const sys: Sys = {
    run: async (argv, init) => {
      const call: Call = { argv, stdin: init?.stdin, env: init?.env as Record<string, string> | undefined }
      calls.push(call)
      const reply = answer(argv, call)
      if (reply === undefined) throw new Error(`${argv[0] ?? ''}: command not found`)

      return { exitCode: 0, stdout: '', stderr: '', ...reply } as Awaited<ReturnType<Sys['run']>>
    },
    sleep: async () => {},
    list: async () => [],
    read: async path => {
      const found = files[path]
      if (found === undefined) throw new Error(`${path}: no such file`)

      return found
    },
    env: { HOME: '/home/test', XDG_RUNTIME_DIR: '/run/user/1000', CLAUDEOS_DIR: undefined },
  }

  return { sys, calls }
}

export type FakeWindow = {
  address: string
  class: string
  title: string
  mapped: boolean
  monitor: number
  workspace: { name: string }
  floating: boolean
  fullscreen: number
  pinned: boolean
  at: [number, number]
  size: [number, number]
  focusHistoryID: number
}

export type FakeMonitor = {
  id: number
  name: string
  focused: boolean
  x: number
  y: number
  width: number
  height: number
  scale: number
  transform: number
  activeWorkspace: { name: string }
}

export const win = (address: string, cls: string, title: string, more: Partial<FakeWindow> = {}): FakeWindow => ({
  address,
  class: cls,
  title,
  mapped: true,
  monitor: 0,
  workspace: { name: '1' },
  floating: false,
  fullscreen: 0,
  pinned: false,
  at: [1006, 542],
  size: [900, 1000],
  focusHistoryID: 1,
  ...more,
})

// Not at 0,0 on purpose: positions are reported relative to the monitor.
export const MONITOR: FakeMonitor = {
  id: 0,
  name: 'DP-1',
  focused: true,
  x: 1000,
  y: 500,
  width: 1920,
  height: 1080,
  scale: 1,
  transform: 0,
  activeWorkspace: { name: '1' },
}

export type Desktop = {
  sys: Sys
  windows: FakeWindow[]
  /** Every Lua expression handed to `hyprctl dispatch`, in order. */
  dispatched: string[]
}

/**
 * A simulated Hyprland. `onDispatch` may change `windows` the way the real
 * compositor would, and may return text for Hyprland to answer in place of
 * "ok" (a refusal).
 */
export function fakeDesktop(
  windows: FakeWindow[],
  onDispatch: (lua: string, windows: FakeWindow[]) => string | void = () => {},
  monitors: FakeMonitor[] = [MONITOR],
): Desktop {
  const dispatched: string[] = []
  const { sys } = fakeSys(argv => {
    if (argv[0] !== 'hyprctl') return undefined
    if (argv[1] === 'version') return { stdout: 'Hyprland 0.57.2' }
    if (argv[1] === '-j' && argv[2] === 'clients') return { stdout: JSON.stringify(windows) }
    if (argv[1] === '-j' && argv[2] === 'monitors') return { stdout: JSON.stringify(monitors) }
    if (argv[1] === 'dispatch') {
      const lua = argv[2] ?? ''
      dispatched.push(lua)

      return { stdout: `${onDispatch(lua, windows) ?? 'ok'}\n` }
    }

    return { exitCode: 1, stderr: 'unknown request' }
  })

  return { sys, windows, dispatched }
}

/** Runs one tool of a set by name, as the engine would. */
export function runner(tools: readonly Tool[], sys: Sys) {
  return (name: string, args: Record<string, unknown> = {}): Promise<string> => {
    const tool = tools.find(one => one.name === name)
    if (tool === undefined) throw new Error(`no tool named ${name}`)

    return tool.run(sys, args)
  }
}
