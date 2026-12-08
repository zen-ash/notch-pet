import type { EngineInterface, Register, SessionRateLimit } from 'claude-code'

// The feed for the Notch Pet app: after each turn, the rate-limit windows
// Claude Code already holds are written to one small file the app reads.
// Nothing else is read, and nothing leaves this machine.

const FILE = '.claude/notch-pet/usage.json'

const seconds = (iso: string | undefined): number | undefined => {
  const at = iso === undefined ? Number.NaN : Date.parse(iso)

  return Number.isFinite(at) ? Math.round(at / 1000) : undefined
}

const write = async (
  $: EngineInterface,
  limits: readonly SessionRateLimit[],
): Promise<void> => {
  const fiveHour = limits.find(one => one.kind === 'five_hour')
  const week = limits.find(one => one.kind === 'seven_day')

  // Off a subscription, or before the first response, there is no reading:
  // the last one written stands.
  if (limits.length === 0) {
    return
  }

  const home = await $.env.get('HOME')

  if (home === undefined || home === '') {
    return
  }

  // The names the status line's own cache uses, so the app reads either file.
  const reading = {
    fetched_at: new Date(await $.clock.now()).toISOString(),
    five_hour_pct: fiveHour?.percentUsed,
    five_hour_resets_at: seconds(fiveHour?.resetsAt),
    seven_day_pct: week?.percentUsed,
    seven_day_resets_at: seconds(week?.resetsAt),
    // Every window as Claude names it, so a per-model weekly limit is kept too.
    limits: limits.map(one => ({
      kind: one.kind,
      pct: one.percentUsed,
      resets_at: seconds(one.resetsAt),
    })),
  }

  await $.fs.write(`${home}/${FILE}`, `${JSON.stringify(reading)}\n`)
}

export const register: Register = on => {
  // A resumed session, or one this add-on reloads in, holds a reading already.
  on('session.start', async ($, e, next) => {
    try {
      await write($, (await $.session.usage()).rateLimits)
    } catch {
      // No reading yet: the first turn's measure brings one.
    }

    return next(e)
  })

  on('session.measure', async ($, e, next) => {
    try {
      await write($, e.rateLimits)
    } catch {
      // A refused write costs the app one reading and the session nothing.
    }

    return next(e)
  })
}
