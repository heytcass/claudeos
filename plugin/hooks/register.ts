// The claudeos plugin's hooks module: the one file the engine loads. It only
// wires things up. Each capability lives in its own file under ../tools and is
// listed here; see ../README.md for what goes where and what is planned.
//
// This folder is read in place from the repo (home/claude-plugin.nix links it
// into ~/.claude/skills), so an edit here needs no rebuild: a running session
// reloads the module, and a new session always starts from the current files.
import type { Register } from 'claude-code'

import { compositor } from '../tools/compositor'
import { contextTools } from '../tools/context'
import { diagnostics } from '../tools/diagnostics'
import type { Tool } from '../tools/lib'
import { machineFacts } from '../session/machine'
import { pointing } from '../tools/pointing'
import { windows } from '../tools/windows'

const PLUGIN = 'claudeos'

// Every tool the plugin offers. A new tool set (context, window control, ...)
// is one more import above and one more spread here.
const tools: readonly Tool[] = [...diagnostics, ...compositor, ...pointing, ...contextTools, ...windows]

// The machine section, read once per process (see the prompt.compose hook).
let machine: Promise<string> | undefined

const fullName = (tool: Tool): `mcp__${string}__${string}` => `mcp__${PLUGIN}__${tool.name}`

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)

    for (const { run: _run, ...spec } of tools) await $.tool.register(spec)

    return started
  })

  // One hook serves every tool: the engine allows each `on(...)` in this file
  // to run once, so the tools share this one and are told apart by name.
  on('tool.run', { tool: tools.map(fullName) }, async ($, e) => {
    const tool = tools.find(one => fullName(one) === e.tool)
    if (tool === undefined) return { result: `${e.tool} is not a claudeos tool.` }

    try {
      const result = await tool.run(
        {
          run: (argv, init) => $.process.run(argv, init),
          sleep: ms => $.clock.sleep(ms),
          list: path => $.fs.list(path),
          read: path => $.fs.read(path),
          env: {
            HOME: await $.env.get('HOME'),
            XDG_RUNTIME_DIR: await $.env.get('XDG_RUNTIME_DIR'),
            CLAUDEOS_DIR: await $.env.get('CLAUDEOS_DIR'),
          },
        },
        e as Record<string, unknown>,
      )

      return { result }
    } catch (err) {
      // A tool that throws still answers the model, with the reason, so it
      // can say what went wrong where a bare failure would say nothing.
      return { result: `${tool.name} failed: ${err instanceof Error ? err.message : String(err)}` }
    }
  })

  // Every session opens knowing which machine it is on (../session/machine.ts).
  // The facts are read once, at the first prompt this process composes, and
  // the same text is answered from then on: a section that changed between
  // turns would rewrite the prompt cache each time.
  on('prompt.compose', async ($, e, next) => {
    const composed = await next(e)

    machine ??= machineFacts({
      run: (argv, init) => $.process.run(argv, init),
      sleep: ms => $.clock.sleep(ms),
      list: path => $.fs.list(path),
      read: path => $.fs.read(path),
      env: {
        HOME: await $.env.get('HOME'),
        XDG_RUNTIME_DIR: await $.env.get('XDG_RUNTIME_DIR'),
        CLAUDEOS_DIR: await $.env.get('CLAUDEOS_DIR'),
      },
    }).catch(() => '')

    const text = await machine
    if (text === '') return composed

    return {
      sections: [...composed.sections, { id: `${PLUGIN}:machine`, text, scope: 'session' }],
    }
  })
}
