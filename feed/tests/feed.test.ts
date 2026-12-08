import type { SessionMeasureInput } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

const MEASURE: Pick<SessionMeasureInput, 'context' | 'changed'> = {
  context: { window: 200000 } as SessionMeasureInput['context'],
  changed: ['rateLimits'],
}

test('a reading is written in the names the app reads', async ($, on) => {
  // Nothing sits beneath the plugin: each hook here stands for the engine.
  const written: { path: string; text: string }[] = []
  mock.env(on, { HOME: '/home/me' })
  on('clock.now', () => ({ value: Date.parse('2026-12-08T01:00:00.000Z') }))
  on('fs.write', (_, e) => {
    written.push({ path: e.path, text: e.text })

    return { value: undefined }
  })
  on('session.measure', (_, e) => ({ changed: e.changed }))

  await $.session.measure({
    ...MEASURE,
    rateLimits: [
      { kind: 'five_hour', percentUsed: 23.5, resetsAt: '2026-12-08T04:00:00.000Z' },
      { kind: 'seven_day', percentUsed: 61 },
    ],
  })

  expect(written).toHaveLength(1)
  expect(written[0]?.path).toBe('/home/me/.claude/notch-pet/usage.json')
  expect(JSON.parse(written[0]?.text ?? '')).toEqual({
    fetched_at: '2026-12-08T01:00:00.000Z',
    five_hour_pct: 23.5,
    five_hour_resets_at: Date.parse('2026-12-08T04:00:00.000Z') / 1000,
    seven_day_pct: 61,
    limits: [
      {
        kind: 'five_hour',
        pct: 23.5,
        resets_at: Date.parse('2026-12-08T04:00:00.000Z') / 1000,
      },
      { kind: 'seven_day', pct: 61 },
    ],
  })
})

test('with no reading, the last one written stands', async ($, on) => {
  const written: string[] = []
  mock.env(on, { HOME: '/home/me' })
  on('fs.write', (_, e) => {
    written.push(e.path)

    return { value: undefined }
  })
  on('session.measure', (_, e) => ({ changed: e.changed }))

  await $.session.measure({ ...MEASURE, rateLimits: [] })

  expect(written).toHaveLength(0)
})
