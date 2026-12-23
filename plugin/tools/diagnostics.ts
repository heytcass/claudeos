// Read-only system diagnostics: disks, services, journal, snapshots, network,
// the Nix store. Each tool runs the system's own command and returns its
// output with a short heading; none changes anything.
import { outOr, sh } from './lib'
import type { Sys, Tool } from './lib'

async function systemStatus(sys: Sys): Promise<string> {
  const lines = [
    `UPTIME: ${await outOr(sys, ['uptime'], '(unknown)')}`,
    '',
    'MEMORY:',
    await outOr(sys, ['free', '-h'], '(not available)'),
    '',
    'CPU TEMP:',
  ]

  const zones = await sys.list('/sys/class/thermal').catch(() => [])
  let hasZone = false
  for (const zone of zones.filter(one => one.name.startsWith('thermal_zone'))) {
    const raw = Number.parseInt(
      await sys.read(`/sys/class/thermal/${zone.name}/temp`).catch(() => ''),
      10,
    )
    if (Number.isNaN(raw)) continue
    lines.push(`  ${zone.name}: ${Math.trunc(raw / 1000)}.${Math.trunc((raw % 1000) / 100)}C`)
    hasZone = true
  }
  if (!hasZone) lines.push('  (not available)')
  lines.push('')

  const battery = '/sys/class/power_supply/BAT0'
  const capacity = (await sys.read(`${battery}/capacity`).catch(() => '')).trim()
  if (capacity === '') {
    lines.push('BATTERY: (not present)')
  } else {
    const status = (await sys.read(`${battery}/status`).catch(() => '')).trim()
    lines.push(`BATTERY: ${capacity}% (${status})`)
  }

  return lines.join('\n')
}

// Surface snapper's own stderr and never discard it. The tool runs as the
// desktop user, where `snapper -c root list` answers "No permissions."; an
// earlier version hid that and printed "root config not found", which reads
// as a missing rollback safety net during exactly the incident where you need
// to trust it. (Verified 2026-08-29: /etc/snapper/configs/root was fine.)
async function snapshotList(sys: Sys): Promise<string> {
  const lines: string[] = []
  for (const config of ['root', 'home']) {
    lines.push(`=== ${config.toUpperCase()} SNAPSHOTS ===`)
    const ran = await sh(sys, ['snapper', '-c', config, 'list'])
    if (ran.code === 0) {
      lines.push(ran.out)
    } else {
      lines.push(`(snapper -c ${config} failed: ${ran.out === '' ? 'unknown error' : ran.out})`)
      if (ran.out.includes('No permissions')) {
        lines.push('  note: the config exists; this tool runs unprivileged.')
        lines.push(`  run: sudo snapper -c ${config} list`)
      }
    }
    lines.push('')
  }

  return lines.join('\n')
}

// "Do I need a GC?" is answered by free space, generation count and the timer
// state, all instant. The store's exact byte count needs a du walk over
// millions of paths (over 10 s here), so it is opt-in.
async function nixStoreSize(sys: Sys, isExact: boolean): Promise<string> {
  const profiles = await sys.list('/nix/var/nix/profiles').catch(() => [])
  const generations = profiles.filter(one => /^system-.*-link$/.test(one.name)).length
  const lines = [
    '=== STORE FILESYSTEM ===',
    await outOr(sys, ['df', '-h', '/nix'], '(could not stat /nix)'),
    '',
    '=== GENERATIONS ===',
    `system profile: ${generations} generation(s)`,
    `current:        ${await outOr(sys, ['readlink', '/nix/var/nix/profiles/system'], '(unknown)')}`,
    '',
    '=== GC TIMER ===',
    // GC here is driven by programs.nh.clean (modules/common/nix.nix), not
    // nix.gc.automatic, so the unit is nh-clean.timer and not nix-gc.timer.
    await outOr(
      sys,
      ['systemctl', 'list-timers', '--all', 'nh-clean.timer', '--no-pager'],
      '(could not query nh-clean.timer)',
    ),
    '',
    '=== STORE SIZE ===',
  ]

  if (isExact) {
    // du counts hardlinked paths once, which is what we want on a store
    // deduplicated by nix.optimise; `nix path-info -S` would over-count
    // shared closures.
    const ran = await sh(sys, ['du', '-sh', '/nix/store'], { timeoutMs: 120_000 })
    const size = ran.stdout.trim().split(/\s/)[0] ?? ''
    if (ran.hasNotRun) lines.push('(du did not finish within 120s)')
    else if (size === '') lines.push(`(du failed, exit ${ran.code})`)
    else lines.push(`${size} (exact, hardlinks counted once)`)
  } else {
    lines.push('(not measured — pass exact=true for the du walk, ~10-30s)')
  }

  return lines.join('\n')
}

const nothing = { type: 'object', properties: {} }

export const diagnostics: readonly Tool[] = [
  {
    name: 'disk_usage',
    description: 'Show btrfs filesystem usage and disk space',
    inputSchema: nothing,
    isReadOnly: true,
    run: async sys =>
      [
        '=== BTRFS USAGE ===',
        await outOr(sys, ['btrfs', 'fi', 'usage', '/'], 'btrfs not available'),
        '',
        '=== DISK FREE ===',
        await outOr(sys, ['df', '-h', '--type=btrfs', '--type=vfat'], '(no btrfs/vfat mounts)'),
      ].join('\n'),
  },
  {
    name: 'failed_services',
    description: 'List any failed systemd services',
    inputSchema: nothing,
    isReadOnly: true,
    run: sys => outOr(sys, ['systemctl', '--failed', '--no-pager'], '(could not query services)'),
  },
  {
    name: 'recent_errors',
    description: 'Show recent error-level journal entries',
    inputSchema: {
      type: 'object',
      properties: {
        count: { type: 'integer', description: 'Number of entries (default 50)', default: 50 },
      },
    },
    isReadOnly: true,
    run: (sys, args) => {
      const count = Number.isInteger(args.count) && (args.count as number) > 0 ? (args.count as number) : 50

      return outOr(
        sys,
        ['journalctl', '-p', 'err', '-n', String(count), '--no-pager'],
        '(could not read journal)',
      )
    },
  },
  {
    name: 'system_status',
    description: 'System overview: uptime, load, memory, CPU temp, battery',
    inputSchema: nothing,
    isReadOnly: true,
    run: systemStatus,
  },
  {
    name: 'snapshot_list',
    description: 'List btrfs snapshots managed by snapper',
    inputSchema: nothing,
    isReadOnly: true,
    run: snapshotList,
  },
  {
    name: 'network_status',
    description: 'NetworkManager status and active connections',
    inputSchema: nothing,
    isReadOnly: true,
    run: async sys =>
      [
        '=== STATUS ===',
        await outOr(sys, ['nmcli', 'general', 'status'], 'nmcli not available'),
        '',
        '=== ACTIVE CONNECTIONS ===',
        await outOr(sys, ['nmcli', 'connection', 'show', '--active'], '(no active connections)'),
      ].join('\n'),
  },
  {
    name: 'nix_store_size',
    description:
      'Nix store free space, system generation count, and nh-clean GC timer status. Reports instantly the numbers that actually answer whether a GC is needed. Pass exact=true to additionally walk the store with du for a precise deduplicated size (slow, 10-30s).',
    inputSchema: {
      type: 'object',
      properties: {
        exact: {
          type: 'boolean',
          description: 'Also measure exact store size with du (slow: walks millions of store paths)',
          default: false,
        },
      },
    },
    isReadOnly: true,
    run: (sys, args) => nixStoreSize(sys, args.exact === true),
  },
  {
    name: 'scrub_status',
    description: 'Last btrfs scrub result',
    inputSchema: nothing,
    isReadOnly: true,
    run: sys => outOr(sys, ['btrfs', 'scrub', 'status', '/'], 'scrub status not available'),
  },
]
