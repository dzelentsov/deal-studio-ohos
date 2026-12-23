import TestRunner from '@ohos.application.testRunner'
import registry from '@ohos.app.ability.abilityDelegatorRegistry'
import { WorkerSlotPool } from '../../../main/ets/runtime/WorkerSlotPool'
import type { WorkerSlot, WorkerSlotOptions } from '../../../main/ets/runtime/WorkerSlot'
import type { WorkerTestEcho, WorkerTestStuck } from '../../../main/ets/runtime/shared/Messages'

function check(ok: boolean, reason: string): void {
  if (!ok) { throw new Error(reason) }
}

async function waitFor(done: () => boolean, reason: string): Promise<void> {
  let deadline = Date.now() + 7000
  while (!done()) {
    check(Date.now() < deadline, reason)
    await new Promise<void>((resolve): void => { setTimeout((): void => { resolve() }, 20) })
  }
}

function requireSlot(pool: WorkerSlotPool, options: WorkerSlotOptions): WorkerSlot {
  let slot = pool.ensure(options)
  if (slot === null) { throw new Error('No Worker slot available') }
  return slot
}

async function probe(baseDir: string): Promise<void> {
  let echoEpoch = 0
  let spinningEpoch = 0
  let stuckEpoch = 0
  let echo: WorkerTestEcho = { type: 'TEST_ECHO', id: 1, payload: 'slot probe' }
  let spin: WorkerTestStuck = { type: 'TEST_STUCK' }
  let options: WorkerSlotOptions = { baseDir, scriptUrl: './worker/WorkerEntry.ets', testMode: true }
  let pool = new WorkerSlotPool({
    onMessage: (message: Object, _slotId: number, epoch: number): void => {
      let reply = message as Record<string, Object>
      if (reply['type'] === echo.type && reply['id'] === echo.id && reply['payload'] === echo.payload) {
        echoEpoch = epoch
      }
      if (reply['type'] === spin.type) { spinningEpoch = epoch }
    },
    onStuck: (_slotId: number, epoch: number): void => { stuckEpoch = epoch }
  })

  let clean = requireSlot(pool, options)
  try {
    await clean.whenReady()
    check(clean.post(echo), 'Echo post failed')
    await waitFor((): boolean => echoEpoch === clean.epoch(), 'No echo reply')
  } finally {
    clean.terminate()
  }
  await waitFor((): boolean => clean.state() === 'TERMINATED', 'No clean Worker exit')
  check(pool.quarantineCount() === 0, 'Clean Worker still quarantined')

  let stuck = requireSlot(pool, options)
  try {
    await stuck.whenReady()
    check(stuck.post(spin), 'Spin post failed')
    await waitFor((): boolean => spinningEpoch === stuck.epoch(), 'No spin acknowledgement')
  } finally {
    stuck.terminate()
  }
  check(stuck.state() === 'TERMINATING' && pool.quarantineCount() === 1, 'No quarantine after terminate')
  await waitFor((): boolean => stuckEpoch === stuck.epoch() || stuck.state() === 'TERMINATED', 'No stuck report')
  check(stuck.state() === 'TERMINATING' && stuck.isStuck(), 'Spinning Worker exited or was not reported stuck')

  let replacement = requireSlot(pool, options)
  try {
    await replacement.whenReady()
    check(replacement.epoch() === stuck.epoch() + 1, 'Wrong replacement epoch')
    check(replacement.post(echo), 'Replacement echo post failed')
    await waitFor((): boolean => echoEpoch === replacement.epoch(), 'No replacement echo reply')
    check(pool.quarantineCount() === 1 && stuck.state() === 'TERMINATING', 'Stuck Worker left quarantine')
  } finally {
    replacement.terminate()
  }
  await waitFor((): boolean => replacement.state() === 'TERMINATED', 'No replacement exit')
}

export default class WorkerSlotProbe implements TestRunner {
  onPrepare(): void {}

  async onRun(): Promise<void> {
    let delegator = registry.getAbilityDelegator()
    let result = 'PASS: Worker echo, clean exit, stuck report and replacement'
    let code = 0
    try {
      await probe(delegator.getAppContext().cacheDir)
    } catch (error) {
      result = 'FAIL: ' + (error as Error).message
      code = 1
    }
    try {
      await delegator.finishTest(result, code)
    } catch (error) {
      console.error(result + '; finishTest failed: ' + (error as Error).message)
    }
  }
}
