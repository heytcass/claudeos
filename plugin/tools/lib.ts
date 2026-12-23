// Shared pieces for the tool files: the shape of a tool, and small helpers for
// running the system's own commands. Nothing here is specific to one tool.
//
// Commands resolve from the session's PATH, never from a pinned store path:
// the compositor tools (hyprctl, qs) then always match the running session,
// and a tool degrades with a clear message where a binary or the session is
// absent (headless lanes). Putting those binaries on PATH is Nix's part.
//
// A tool never holds the engine's `$` itself: the engine reads a mod's source
// to see what it calls, so `$` may only be spelled out at a call site
// (`$.process.run(...)`) and cannot be handed to a helper. hooks/register.ts
// therefore builds a `Sys` (the few system calls a tool needs) and passes
// that. A tool that needs something new from the engine gets it by adding a
// member here and filling it in register.ts.
import type { FsEntry, ProcessRunInit, ProcessRunResult, ToolSpec } from 'claude-code'

export type Sys = {
  /** Runs a command by its argument vector (no shell); rejects if it cannot start or times out. */
  run: (argv: readonly string[], init?: ProcessRunInit) => Promise<ProcessRunResult>
  sleep: (ms: number) => Promise<void>
  list: (path: string) => Promise<FsEntry[]>
  read: (path: string) => Promise<string>
  /** The environment variables the tools read, as the session has them. */
  env: {
    HOME: string | undefined
    XDG_RUNTIME_DIR: string | undefined
    CLAUDEOS_DIR: string | undefined
  }
}

export type Args = Record<string, unknown>

/** A tool the model can call: what it reads (the spec) and what runs. */
export type Tool = ToolSpec & {
  run: (sys: Sys, args: Args) => Promise<string>
}

export type Ran = {
  /** The exit code; 127 where the command could not start or timed out. */
  code: number
  stdout: string
  stderr: string
  /** stdout then stderr, trailing whitespace trimmed. */
  out: string
  /** True where the command never ran to an exit (missing binary, timeout). */
  hasNotRun: boolean
}

type RunInit = { env?: Record<string, string>; stdin?: string; timeoutMs?: number }

/** Runs a command by its argument vector; never throws. */
export async function sh(sys: Sys, argv: readonly string[], init?: RunInit): Promise<Ran> {
  try {
    const ran = await sys.run(argv, { cwd: "/", ...init })

    return {
      code: ran.exitCode,
      stdout: ran.stdout,
      stderr: ran.stderr,
      out: (ran.stdout + ran.stderr).trimEnd(),
      hasNotRun: false,
    }
  } catch (err) {
    const why = err instanceof Error ? err.message : String(err)

    return { code: 127, stdout: '', stderr: why, out: why, hasNotRun: true }
  }
}

/** A command's standard output, or `fallback` where it failed or is missing. */
export async function outOr(sys: Sys, argv: readonly string[], fallback: string): Promise<string> {
  const ran = await sh(sys, argv)

  return ran.code === 0 ? ran.stdout.trimEnd() : fallback
}

/** Whether a command of this name is on PATH. */
export async function has(sys: Sys, command: string): Promise<boolean> {
  return (await sh(sys, ['sh', '-c', 'command -v "$1"', 'sh', command])).code === 0
}

/**
 * Guard for tools that talk to the live compositor: headless lanes have no
 * HYPRLAND_INSTANCE_SIGNATURE and must get a clear "not applicable here"
 * in place of a confusing hyprctl error.
 */
export async function isHyprAvailable(sys: Sys): Promise<boolean> {
  return (await sh(sys, ['hyprctl', 'version'])).code === 0
}

export async function isDir(sys: Sys, path: string): Promise<boolean> {
  return (await sh(sys, ['test', '-d', path])).code === 0
}

export async function isFile(sys: Sys, path: string): Promise<boolean> {
  return (await sh(sys, ['test', '-f', path])).code === 0
}

export const text = (value: unknown): string => (typeof value === 'string' ? value : '')

/** The first `count` lines of `lines` that match `pattern`. */
export const grep = (lines: string, pattern: RegExp, count: number): string[] =>
  lines.split('\n').filter(line => pattern.test(line)).slice(0, count)
