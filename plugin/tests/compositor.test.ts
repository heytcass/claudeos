// hypr_config_check's verdicts. The one rule these protect (CLAUDE.md,
// "Compositor config isn't validated by the build"): a verifier that could
// not run is never read as a verdict on the config, in either direction.
import { expect, test } from 'claude-code/testing'

import { compositor } from '../tools/compositor'
import { fakeSys, runner } from './fake'
import type { Reply } from './fake'

/** A machine with a deployed Lua config, whose verifier answers `verifier`. */
const machine = (verifier: Reply | undefined) =>
  fakeSys(argv => {
    const [command, ...rest] = argv
    if (command === 'test') return { exitCode: rest[1]?.endsWith('hyprland.lua') === true ? 0 : 1 }
    if (command === 'mktemp') return { stdout: '/tmp/trial\n' }
    if (command === 'Hyprland') return verifier

    return {}
  })

test('a trial the verifier accepts is OK', async () => {
  const { sys, calls } = machine({ stdout: 'config ok\n' })
  const out = await runner(compositor, sys)('hypr_config_check', { snippet: 'hl.config{ general = { gaps_in = 2 } }' })

  expect(out).toContain('verdict: OK')
  const appended = calls.find(call => call.argv[0] === 'tee')
  expect(appended?.argv).toEqual(['tee', '-a', '/tmp/trial/hyprland.lua'])
  expect(appended?.stdin).toEqual('\nhl.config{ general = { gaps_in = 2 } }\n')
  const verify = calls.find(call => call.argv[0] === 'Hyprland')
  expect(verify?.env).toEqual({ XDG_RUNTIME_DIR: '/run/user/1000' })
  expect(calls.at(-1)?.argv).toEqual(['rm', '-rf', '/tmp/trial'])
})

// The Lua parser's complaints carry no "error" word; before 2026-12-23 every
// rejected Lua trial was reported as UNVERIFIABLE.
test('a Lua trial the verifier rejects is REJECTED, not unverifiable', async () => {
  const { sys } = machine({
    exitCode: 1,
    stdout: 'Config parsing result:\n\nunknown config key general:gaps_inn\n',
  })
  const out = await runner(compositor, sys)('hypr_config_check', { snippet: 'hl.config{ general = { gaps_inn = 2 } }' })

  expect(out).toContain('verdict: REJECTED')
  expect(out).toContain('unknown config key general:gaps_inn')
})

test('a verifier that aborted is UNVERIFIABLE, never a verdict', async () => {
  const { sys } = machine({ exitCode: 134, stderr: 'XDG_RUNTIME_DIR is not set!\n' })
  const out = await runner(compositor, sys)('hypr_config_check', { snippet: 'hl.config{}' })

  expect(out).toContain('verdict: UNVERIFIABLE (rc=134)')
  expect(out).toContain('this is NOT a config verdict')
})

test('a missing Hyprland binary is UNVERIFIABLE', async () => {
  const { sys } = machine(undefined)
  const out = await runner(compositor, sys)('hypr_config_check', { snippet: 'hl.config{}' })

  expect(out).toContain('verdict: UNVERIFIABLE')
})

// Under Lua, --verify-config executes the config: a top-level exec_cmd would
// really start the program.
test('a top-level exec_cmd is refused before anything runs', async () => {
  const { sys, calls } = machine({ stdout: 'config ok\n' })
  const run = runner(compositor, sys)

  expect(await run('hypr_config_check', { snippet: 'hl.exec_cmd("firefox")' })).toContain('Refusing')
  expect(calls.some(call => call.argv[0] === 'Hyprland' || call.argv[0] === 'tee')).toEqual(false)

  const hooked = 'hl.on("hyprland.start", function() hl.exec_cmd("firefox") end)'
  expect(await run('hypr_config_check', { snippet: hooked })).toContain('verdict: OK')
})

test('field and value are refused under a Lua config', async () => {
  const { sys, calls } = machine({ stdout: 'config ok\n' })
  const out = await runner(compositor, sys)('hypr_config_check', { field: 'windowrule', value: 'float' })

  expect(out).toContain("Pass 'snippet' instead")
  expect(calls.some(call => call.argv[0] === 'Hyprland')).toEqual(false)
})
