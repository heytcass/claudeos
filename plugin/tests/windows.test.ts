// The window tools against a simulated Hyprland (./fake.ts). What these hold
// to: a window is never acted on by a guess, nothing a caller passes reaches
// the Lua expression unchecked, and the things found wrong on the live
// desktop (2026-12-23) stay fixed.
import { expect, test } from 'claude-code/testing'

import { windows } from '../tools/windows'
import { fakeDesktop, fakeSys, runner, win } from './fake'
import type { FakeWindow } from './fake'

const two = (): FakeWindow[] => [
  win('0xa', 'com.anthropic.Claude', 'Chat', { focusHistoryID: 0 }),
  win('0xb', 'firefox', 'Invoice 42 — Mozilla Firefox', { at: [1906, 542] }),
]

test('windows_list reports each window relative to its monitor', async () => {
  const desk = fakeDesktop(two())
  const out = await runner(windows, desk.sys)('windows_list')

  expect(out).toContain('DP-1: 1920x1080, showing workspace 1 (focused)')
  expect(out).toContain('0xa  com.anthropic.Claude — Chat  [workspace 1 on DP-1, tiled, focused, 900x1000 at 6,42]')
  expect(desk.dispatched).toEqual([])
})

test('a window is found by part of its class, then by its title', async () => {
  const desk = fakeDesktop(two())
  const run = runner(windows, desk.sys)
  await run('window_focus', { window: 'FIRE' })
  await run('window_focus', { window: 'invoice' })

  expect(desk.dispatched).toEqual([
    'hl.dsp.focus({ window = "address:0xb" })',
    'hl.dsp.focus({ window = "address:0xb" })',
  ])
})

test('a name that matches two windows changes nothing and lists them', async () => {
  const desk = fakeDesktop([...two(), win('0xc', 'firefox', 'Other tab')])
  const out = await runner(windows, desk.sys)('window_close', { window: 'firefox' })

  expect(out).toContain("'firefox' matches 2 windows. Nothing was changed.")
  expect(out).toContain('0xb')
  expect(out).toContain('0xc')
  expect(desk.dispatched).toEqual([])
})

test('a name that matches nothing changes nothing', async () => {
  const desk = fakeDesktop(two())
  const out = await runner(windows, desk.sys)('window_move', { window: 'gimp', workspace: 2 })

  expect(out).toContain("No open window matches 'gimp'. Nothing was changed.")
  expect(desk.dispatched).toEqual([])
})

test('window_move to a workspace does not follow unless asked', async () => {
  const desk = fakeDesktop(two())
  const run = runner(windows, desk.sys)
  await run('window_move', { window: '0xb', workspace: 3 })
  await run('window_move', { window: '0xb', workspace: 'special:notes', follow: true })

  expect(desk.dispatched).toEqual([
    'hl.dsp.window.move({ workspace = 3, follow = false, window = "address:0xb" })',
    'hl.dsp.window.move({ workspace = "special:notes", follow = true, window = "address:0xb" })',
  ])
})

test('text that is not a plain workspace or monitor name never reaches Hyprland', async () => {
  const desk = fakeDesktop(two())
  const run = runner(windows, desk.sys)
  const sneaky = '3 }) os.execute("touch /tmp/x") --'

  expect(await run('window_move', { window: '0xb', workspace: sneaky })).toContain('Nothing was changed.')
  expect(await run('workspace_focus', { workspace: sneaky })).toContain('Nothing was changed.')
  expect(await run('window_move', { window: '0xb', monitor: 'DP-1" }) --' })).toContain("No monitor named")
  expect(await run('workspace_move', { workspace: 2, monitor: 'HDMI-9' })).toContain('Connected: DP-1')
  expect(desk.dispatched).toEqual([])
})

test('window_move wants exactly one destination', async () => {
  const desk = fakeDesktop(two())
  const run = runner(windows, desk.sys)

  expect(await run('window_move', { window: '0xb' })).toContain('exactly one destination')
  expect(await run('window_move', { window: '0xb', workspace: 2, direction: 'left' })).toContain('exactly one destination')
  expect(desk.dispatched).toEqual([])
})

test('a position is for floating windows, measured from the monitor corner', async () => {
  const desk = fakeDesktop([...two(), win('0xc', 'pavucontrol', 'Volume', { floating: true })])
  const run = runner(windows, desk.sys)

  expect(await run('window_move', { window: '0xb', x: 100, y: 100 })).toContain('That window is tiled')
  await run('window_move', { window: '0xc', x: 100, y: 50 })
  expect(desk.dispatched).toEqual(['hl.dsp.window.move({ x = 1100, y = 550, window = "address:0xc" })'])
})

// On the live desktop a tiled window on the right of a split got WIDER when
// asked to shrink: a positive step moves the split, and which window that
// grows depends on the side it is on.
const resizing = (isInverted: boolean) =>
  fakeDesktop(two(), (lua, all) => {
    const step = /resize\(\{ x = (-?\d+), y = (-?\d+), relative = true, window = "address:(0x[0-9a-f]+)"/.exec(lua)
    const target = all.find(one => one.address === step?.[3])
    if (step === null || target === undefined) return
    target.size = [
      target.size[0] + (isInverted ? -1 : 1) * Number(step[1]),
      target.size[1] + (isInverted ? -1 : 1) * Number(step[2]),
    ]
  })

test('a tiled resize that went the wrong way is corrected', async () => {
  const desk = resizing(true)
  const out = await runner(windows, desk.sys)('window_resize', { window: '0xb', width: 700, height: 1000 })

  expect(desk.dispatched).toEqual([
    'hl.dsp.window.resize({ x = -200, y = 0, relative = true, window = "address:0xb" })',
    'hl.dsp.window.resize({ x = 400, y = 0, relative = true, window = "address:0xb" })',
  ])
  expect(out).toContain('700x1000')
})

test('a tiled resize that went the right way is left alone', async () => {
  const desk = resizing(false)
  const out = await runner(windows, desk.sys)('window_resize', { window: '0xb', width: 700, height: 1000 })

  expect(desk.dispatched).toEqual(['hl.dsp.window.resize({ x = -200, y = 0, relative = true, window = "address:0xb" })'])
  expect(out).toContain('700x1000')
})

test('a floating window is resized to the exact size in one step', async () => {
  const desk = fakeDesktop([win('0xc', 'pavucontrol', 'Volume', { floating: true })])
  await runner(windows, desk.sys)('window_resize', { window: '0xc', width: 800, height: 600 })

  expect(desk.dispatched).toEqual(['hl.dsp.window.resize({ x = 800, y = 600, window = "address:0xc" })'])
})

test('floating a window also centers it, so it cannot land off screen', async () => {
  const desk = fakeDesktop(two())
  await runner(windows, desk.sys)('window_set', { window: '0xb', floating: true })

  expect(desk.dispatched).toEqual([
    'hl.dsp.window.float({ action = "on", window = "address:0xb" })',
    'hl.dsp.window.center({ window = "address:0xb" })',
  ])
})

test('changing fullscreen mode leaves the old mode first', async () => {
  const desk = fakeDesktop([win('0xb', 'firefox', 'Page', { fullscreen: 1 })])
  await runner(windows, desk.sys)('window_set', { window: '0xb', fullscreen: 'fullscreen' })

  expect(desk.dispatched).toEqual([
    'hl.dsp.window.fullscreen({ action = "unset", mode = "maximized", window = "address:0xb" })',
    'hl.dsp.window.fullscreen({ action = "set", mode = "fullscreen", window = "address:0xb" })',
  ])
})

test('window_set does nothing when the window is already so', async () => {
  const desk = fakeDesktop(two())
  const out = await runner(windows, desk.sys)('window_set', { window: '0xb', floating: false, fullscreen: 'off' })

  expect(out).toContain('Already so, nothing to change')
  expect(desk.dispatched).toEqual([])
})

test('a tiled window cannot be pinned', async () => {
  const desk = fakeDesktop(two())
  const out = await runner(windows, desk.sys)('window_set', { window: '0xb', pinned: true })

  expect(out).toContain('Only a floating window can be pinned')
  expect(desk.dispatched).toEqual([])
})

// Found by the owner on the live desktop: a swap left the keyboard on the
// swapped window, so typing went to the wrong app.
test('a swap gives the keyboard back to the window that had it', async () => {
  const desk = fakeDesktop(two(), (lua, all) => {
    if (!lua.includes('window.swap')) return
    for (const one of all) one.focusHistoryID = one.address === '0xb' ? 0 : 1
  })
  await runner(windows, desk.sys)('window_swap', { window: '0xb', with: '0xa' })

  expect(desk.dispatched).toEqual([
    'hl.dsp.window.swap({ target = "address:0xa", window = "address:0xb" })',
    'hl.dsp.focus({ window = "address:0xa" })',
  ])
})

test('an action that leaves focus alone does not touch it', async () => {
  const desk = fakeDesktop(two())
  await runner(windows, desk.sys)('window_swap', { window: '0xb', with: '0xa' })

  expect(desk.dispatched).toEqual(['hl.dsp.window.swap({ target = "address:0xa", window = "address:0xb" })'])
})

test('window_close says so when the app keeps the window open', async () => {
  const held = fakeDesktop(two())
  expect(await runner(windows, held.sys)('window_close', { window: '0xb' })).toContain('it is still open')

  const gone = fakeDesktop(two(), (lua, all) => {
    if (lua.includes('window.close')) all.splice(1, 1)
  })
  expect(await runner(windows, gone.sys)('window_close', { window: '0xb' })).toContain('Closed firefox')
  expect(gone.dispatched).toEqual(['hl.dsp.window.close({ window = "address:0xb" })'])
})

test("Hyprland's refusal is passed on in its own words", async () => {
  const desk = fakeDesktop(two(), () => 'error: Window not found')
  const out = await runner(windows, desk.sys)('window_focus', { window: '0xb' })

  expect(out).toEqual('Hyprland refused it (error: Window not found).')
})

test('outside a Hyprland session every tool says so and does nothing', async () => {
  const { sys, calls } = fakeSys(() => undefined)
  const run = runner(windows, sys)

  for (const tool of windows) {
    expect(await run(tool.name, { window: 'x', workspace: 1, monitor: 'DP-1', with: 'y', width: 500, height: 500 })).toContain(
      'Not in a Hyprland session',
    )
  }
  expect(calls.every(call => call.argv.join(' ') === 'hyprctl version')).toEqual(true)
})
