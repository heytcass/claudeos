// What every session is told about the machine as it opens: which host this
// is, which system generation is running, and any failed services. It is the
// one thing the plugin pushes into a session unasked, so it is facts about
// the machine only.
//
// Nothing about what the user is doing belongs here (owner decision,
// 2026-12-23, docs/PHILOSOPHY.md): window titles, files and commands are
// personal, and reach a session only when it calls the `context` tool. The
// last line below tells the session that tool exists; it sends nothing.
import { sh } from '../tools/lib'
import type { Sys } from '../tools/lib'

const UNIT_LIMIT = 8

async function firstLine(sys: Sys, path: string): Promise<string> {
  try {
    return ((await sys.read(path)).split('\n')[0] ?? '').trim()
  } catch {
    return ''
  }
}

/** Names of failed units; empty where there are none or systemd did not answer. */
async function failedUnits(sys: Sys, scope: readonly string[]): Promise<string> {
  const ran = await sh(sys, ['systemctl', ...scope, '--failed', '--no-legend', '--plain'], {
    timeoutMs: 5000,
  })
  if (ran.code !== 0) return ''

  const names = ran.stdout
    .split('\n')
    .map(line => line.trim().split(/\s+/)[0] ?? '')
    .filter(name => name !== '')
  const shown = names.slice(0, UNIT_LIMIT).join(', ')

  return names.length > UNIT_LIMIT ? `${shown} and ${names.length - UNIT_LIMIT} more` : shown
}

/** The section's text; empty where this is not a ClaudeOS machine. */
export async function machineFacts(sys: Sys): Promise<string> {
  const generation = await firstLine(sys, '/run/current-system/nixos-version')
  if (generation === '') return ''

  const host = await firstLine(sys, '/proc/sys/kernel/hostname')
  const system = await failedUnits(sys, [])
  const user = await failedUnits(sys, ['--user'])

  const lines = [
    '# This machine',
    `This session runs on a ClaudeOS machine (NixOS, Hyprland).${host === '' ? '' : ` Host: ${host}.`} Running generation: ${generation}.`,
  ]
  if (system !== '') lines.push(`Failed system services as this session opened: ${system}.`)
  if (user !== '') lines.push(`Failed user services as this session opened: ${user}.`)
  lines.push(
    'The mcp__claudeos__* tools inspect and act on this machine. When the user refers to something on their screen or in their recent work without naming it, mcp__claudeos__context returns it on request; nothing about their activity is sent otherwise.',
  )

  return lines.join('\n')
}
