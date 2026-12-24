// The wiring in hooks/register.ts, through the engine itself: a tool the
// model calls by its full name reaches its file, and the machine section is
// in the system prompt. The other test files call the tools directly; this
// one proves the route to them.
import { expect, test } from 'claude-code/testing'

test('a claudeos tool called by its full name runs and answers', async ($, on) => {
  const ran: string[] = []
  on('env.get', () => ({ value: undefined }))
  on('clock.sleep', () => ({ value: undefined }))
  on('process.run', (_, e) => {
    ran.push(e.argv.join(' '))
    const stdout =
      e.argv[1] === 'version' ? 'Hyprland' : e.argv[2] === 'monitors' ? '[]' : e.argv[2] === 'clients' ? '[]' : ''

    return { value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })

  const answer = await $.tool.call({ tool: 'mcp__claudeos__windows_list' })

  expect(JSON.stringify(answer)).toContain('WINDOWS: none open.')
  expect(ran).toEqual(['hyprctl version', 'hyprctl -j monitors', 'hyprctl -j clients'])
})

test('a tool that throws still answers with the reason', async ($, on) => {
  on('env.get', () => {
    throw new Error('no environment here')
  })

  const answer = await $.tool.call({ tool: 'mcp__claudeos__windows_list' })

  expect(JSON.stringify(answer)).toContain('windows_list failed: ')
})

test('every session prompt carries the machine section, read once', async ($, on) => {
  let reads = 0
  on('env.get', () => ({ value: undefined }))
  on('fs.read', (_, e) => {
    reads += 1
    if (e.path === '/run/current-system/nixos-version') return { value: 'label-27.05\n' }
    if (e.path === '/proc/sys/kernel/hostname') return { value: 'testhost\n' }
    throw new Error('no such file')
  })
  on('process.run', () => ({ value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }))
  on('prompt.compose', () => ({ sections: [{ id: 'intro', text: 'You are Claude.', scope: 'shared' }] }))

  const asked = { model: 'test-model', promptModel: 'test-model', surfaces: [], tools: [], outputStyle: null, traits: [] }
  const first = await $.prompt.compose(asked)
  const second = await $.prompt.compose(asked)
  const section = first.sections.find(one => one.id === 'claudeos:machine')

  expect(section?.scope).toEqual('session')
  expect(section?.text).toContain('Host: testhost. Running generation: label-27.05.')
  expect(first.sections.at(-1)?.id).toEqual('claudeos:machine')
  expect(second.sections).toEqual(first.sections)
  expect(reads).toEqual(2)
})
