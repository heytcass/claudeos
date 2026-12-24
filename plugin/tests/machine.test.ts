// The section every session opens with. It may hold facts about the machine
// and nothing about the user (owner decision, 2026-12-23).
import { expect, test } from 'claude-code/testing'

import { machineFacts } from '../session/machine'
import { fakeSys } from './fake'

const FILES = {
  '/run/current-system/nixos-version': 'some-label-27.05.20261216.abc\n',
  '/proc/sys/kernel/hostname': 'testhost\n',
}

test('a healthy machine: host, generation and the pointer to context', async () => {
  const { sys, calls } = fakeSys(() => ({ stdout: '' }), FILES)
  const out = await machineFacts(sys)

  expect(out).toContain('Host: testhost. Running generation: some-label-27.05.20261216.abc.')
  expect(out).toContain('mcp__claudeos__context returns it on request')
  expect(out).not.toContain('Failed')
  // systemctl is all it runs: no window, file or shell-history lookup.
  expect(calls.map(call => call.argv[0])).toEqual(['systemctl', 'systemctl'])
})

test('failed services are named, system and user apart, and capped', async () => {
  const many = Array.from({ length: 11 }, (_, index) => `unit${index}.service loaded failed failed Thing`)
  const { sys } = fakeSys(
    argv => ({ stdout: argv.includes('--user') ? 'bar.service loaded failed failed Bar\n' : `${many.join('\n')}\n` }),
    FILES,
  )
  const out = await machineFacts(sys)

  expect(out).toContain('Failed system services as this session opened: unit0.service, ')
  expect(out).toContain('unit7.service and 3 more.')
  expect(out).toContain('Failed user services as this session opened: bar.service.')
})

test('systemd not answering adds nothing', async () => {
  const { sys } = fakeSys(() => undefined, FILES)

  expect(await machineFacts(sys)).not.toContain('Failed')
})

test('off a NixOS machine there is no section at all', async () => {
  const { sys, calls } = fakeSys(() => ({}))

  expect(await machineFacts(sys)).toEqual('')
  expect(calls).toEqual([])
})
