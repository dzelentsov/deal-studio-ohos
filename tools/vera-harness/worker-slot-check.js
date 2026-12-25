'use strict'
// Step 3 slot checks (D-6, §5.2—§5.4, §13). The platform ThreadWorker is faked.
const assert = require('node:assert/strict')
const path = require('node:path')

class FakeThreadWorker {
  static instances = []
  static nextProtocol = 2
  static nextAutoReady = true
  static failCreate = false
  static loadEntry = false

  static reset() {
    FakeThreadWorker.instances = []
    FakeThreadWorker.nextProtocol = 2
    FakeThreadWorker.nextAutoReady = true
    FakeThreadWorker.failCreate = false
    FakeThreadWorker.loadEntry = false
  }

  constructor(scriptURL, options) {
    if (FakeThreadWorker.failCreate) throw Error('Worker creation failed')
    this.scriptURL = scriptURL
    this.options = options
    this.protocol = FakeThreadWorker.nextProtocol
    this.autoReady = FakeThreadWorker.nextAutoReady
    this.stuck = false
    this.terminated = false
    this.init = null
    this.posted = []
    this.onmessage = undefined
    this.onmessageerror = undefined
    this.onerror = undefined
    this.onAllErrors = undefined
    this.onexit = undefined
    FakeThreadWorker.instances.push(this)
    let evaluatingEntry = FakeThreadWorker.loadEntry
    this.port = {postMessage: message => {
      if (evaluatingEntry) return
      if (message.type === 'HELLO') message = {...message, protocol: this.protocol}
      if (message.type === 'READY_WORKER' && !this.autoReady) return
      setTimeout(() => this.deliver(message), 0)
    }, postMessageWithSharedSendable: message => setTimeout(() => this.deliver(message), 0),
    postFrame: message => setTimeout(() => this.deliver(message), 0)}
    if (FakeThreadWorker.loadEntry) {
      loadSource(path.join(sourceRoot, 'runtime/worker/WorkerEntry.ets'))
      evaluatingEntry = false
    } else {
      const runtime = new WorkerRuntime(this.port)
      this.port.onmessage = event => runtime.receive(event.data)
      runtime.start()
    }
  }

  deliver(message) {
    if (!this.terminated && typeof this.onmessage === 'function') this.onmessage({data: message})
  }

  postMessage(message) {
    this.posted.push(message)
    if (message.type === 'INIT') this.init = message
    this.port.onmessage({data: message})
  }

  terminate() {
    this.terminated = true
    if (!this.stuck) setTimeout(() => { if (typeof this.onexit === 'function') this.onexit(0) }, 0)
  }

  fireExit(code) {
    if (typeof this.onexit === 'function') this.onexit(code)
  }
}

// source-loader consults this registry before its built-in platform stubs.
globalThis.__veraModules = Object.assign({}, globalThis.__veraModules, {
  '@ohos.worker': {
    default: {ThreadWorker: FakeThreadWorker, get workerPort() { return FakeThreadWorker.instances.at(-1).port }},
    ThreadWorkerPriority: {HIGH: 0, MEDIUM: 1, LOW: 2}
  }
})

const {loadSource, sourceRoot} = require('./source-loader')
const {HOST_POLICY, PROTOCOL_VERSION} = loadSource(path.join(sourceRoot, 'runtime/HostPolicy.ets'))
const {WorkerRuntime} = loadSource(path.join(sourceRoot, 'runtime/worker/WorkerRuntime.ets'))
const {WorkerSlot} = loadSource(path.join(sourceRoot, 'runtime/WorkerSlot.ets'))
const {WorkerSlotPool} = loadSource(path.join(sourceRoot, 'runtime/WorkerSlotPool.ets'))
const {compileVeraSource} = loadSource(path.join(sourceRoot, 'vera/VeraCompiler.ets'))
const {programHashOf} = loadSource(path.join(sourceRoot, 'runtime/WidgetFrameDigest.ets'))

const tests = []
function test(name, run) { tests.push({name, run}) }
const wait = ms => new Promise(resolve => setTimeout(resolve, ms))

function initMessage(testMode) {
  return {type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture', policy: HOST_POLICY,
    sharedImmutable: false, testMode: testMode}
}

function options(extra = {}) {
  return Object.assign({baseDir: '/worker-fixture', slotStartTimeoutMs: 200, gracefulTerminateTimeoutMs: 40,
    forceTerminateTimeoutMs: 20, idleWorkerTtlMs: 10000}, extra)
}

class FakePort {
  constructor() { this.sent = [] }
  postMessage(message) { this.sent.push(message) }
}

test('WorkerRuntime answers HELLO, INIT, READY_WORKER and echoes in test mode', () => {
  const port = new FakePort()
  const runtime = new WorkerRuntime(port)
  runtime.start()
  assert.deepEqual(port.sent[0], {type: 'HELLO', protocol: PROTOCOL_VERSION})
  assert.equal(runtime.isReady(), false)
  runtime.receive(initMessage(true))
  assert.equal(runtime.isReady(), true)
  assert.deepEqual(port.sent.at(-1), {type: 'READY_WORKER', protocol: PROTOCOL_VERSION})
  assert.equal(runtime.slot(), 1)
  assert.equal(runtime.epoch(), 1)
  assert.equal(runtime.stateBaseDir(), '/worker-fixture')
  assert.equal(runtime.isTestMode(), true)
  assert(runtime.hostPolicy() !== null)
  assert(runtime.environment() !== null)
  runtime.receive({type: 'TEST_ECHO', id: 7, payload: 'round trip'})
  assert.deepEqual(port.sent.at(-1), {type: 'TEST_ECHO', id: 7, payload: 'round trip'})
})

test('WorkerRuntime closes test controls outside test mode and rejects a second INIT', () => {
  const port = new FakePort()
  const runtime = new WorkerRuntime(port)
  runtime.start()
  runtime.receive(initMessage(false))
  const count = port.sent.length
  runtime.receive({type: 'TEST_ECHO', id: 1, payload: 'ignored'})
  assert.equal(port.sent.length, count)
  assert.throws(() => runtime.receive(initMessage(false)), /WORKER_INIT_DUPLICATE/)
})

test('slot handshake, echo, receive decode fault, and TERMINATED only after onexit', async () => {
  FakeThreadWorker.reset()
  FakeThreadWorker.loadEntry = true
  let ready = null
  let terminated = null
  const faults = []
  const messages = []
  const slot = new WorkerSlot(1, 1, options({testMode: true}), {
    onReady: (slotId, epoch) => { ready = {slotId, epoch} },
    onMessage: message => { messages.push(message) },
    onFault: reason => { faults.push(reason) },
    onTerminated: (code, slotId, epoch) => { terminated = {code, slotId, epoch} }
  })
  assert.equal(slot.state(), 'CREATING')
  await slot.whenReady()
  assert.equal(slot.state(), 'READY')
  assert.deepEqual(ready, {slotId: 1, epoch: 1})
  const worker = FakeThreadWorker.instances[0]
  assert.equal(worker.scriptURL, 'entry/ets/runtime/worker/WorkerEntry.ets')
  assert.equal(worker.init.slotId, 1)
  assert.equal(worker.init.workerEpoch, 1)
  assert.equal(worker.init.baseDir, '/worker-fixture')
  assert.equal(worker.init.testMode, true)
  assert.equal(worker.init.sharedImmutable, false)
  assert.equal(slot.post({type: 'TEST_ECHO', id: 3, payload: 'slot echo'}), true)
  await wait(5)
  assert.deepEqual(messages[0], {type: 'TEST_ECHO', id: 3, payload: 'slot echo'})
  worker.port.onmessageerror()
  await wait(20)
  assert.deepEqual(faults, ['HOST_WORKER_MESSAGE_ERROR'])
  assert.equal(messages.length, 1)
  assert.equal(slot.state(), 'TERMINATED')
  assert.deepEqual(terminated, {code: 0, slotId: 1, epoch: 1})
})

test('a lifecycle fault is counted and logged once without raw error data', async () => {
  FakeThreadWorker.reset()
  const faults = [], logs = []
  const slot = new WorkerSlot(3, 5, options(), {onFault: reason => faults.push(reason)})
  await slot.whenReady()
  const worker = FakeThreadWorker.instances[0]
  const event = {lineno: 7, colno: 9, message: 'private error text',
    filename: 'C:\\private\\WorkerEntry.ets?token=private', error: {secret: 'secret'}}
  const original = console.error
  try {
    console.error = (...args) => logs.push(args)
    worker.onAllErrors(event)
    worker.onAllErrors(event)
  } finally { console.error = original }
  assert.deepEqual(logs, [
    ['VERA-WORKER HOST_WORKER_LIFECYCLE_ERROR slotId=3 workerEpoch=5 file=WorkerEntry.ets line=7 column=9']
  ])
  assert.equal(slot.allErrorCount(), 1)
  assert.deepEqual(faults, ['HOST_WORKER_LIFECYCLE_ERROR'])
  assert.equal(slot.state(), 'TERMINATING')
  await wait(20)
  assert.equal(slot.state(), 'TERMINATED')
})

test('a protocol mismatch faults and quarantines the slot', async () => {
  FakeThreadWorker.reset()
  FakeThreadWorker.nextProtocol = 1
  let fault = ''
  const pool = new WorkerSlotPool({onFault: reason => { fault = reason }})
  const slot = pool.ensure(options())
  await assert.rejects(slot.whenReady(), /PROTOCOL_MISMATCH/)
  assert.equal(fault, 'PROTOCOL_MISMATCH')
  assert.equal(slot.state(), 'TERMINATING')
  assert.deepEqual(pool.quarantinedEpochs(), [1])
  await wait(20)
  assert.equal(slot.state(), 'TERMINATED')
  assert.equal(pool.quarantineCount(), 0)
})

test('cancellation and creation failure do not emit native exit; start timeout faults the slot', async () => {
  FakeThreadWorker.reset()
  FakeThreadWorker.nextAutoReady = false
  let fault = ''
  const nativeExits = []
  const pool = new WorkerSlotPool({
    onFault: reason => { fault = reason },
    onNativeExit: (...args) => { nativeExits.push(args) }
  })
  const canceled = pool.ensure(options())
  canceled.terminate()
  await assert.rejects(canceled.whenReady(), /HOST_WORKER_TERMINATED/)
  assert.equal(FakeThreadWorker.instances.length, 0)
  assert.equal(pool.quarantineCount(), 0)
  FakeThreadWorker.failCreate = true
  const failed = pool.ensure(options())
  await assert.rejects(failed.whenReady(), /HOST_WORKER_CREATE_FAILED/)
  assert.deepEqual(nativeExits, [])
  assert.equal(pool.quarantineCount(), 0)
  FakeThreadWorker.failCreate = false
  const slot = pool.ensure(options({slotStartTimeoutMs: 20}))
  await assert.rejects(slot.whenReady(), /HOST_WORKER_START_TIMEOUT/)
  assert.equal(fault, 'HOST_WORKER_START_TIMEOUT')
  assert.equal(slot.state(), 'TERMINATING')
})

test('a stuck slot is reported stuck but never becomes TERMINATED without onexit', async () => {
  FakeThreadWorker.reset()
  let stuck = null
  const observed = []
  const pool = new WorkerSlotPool({
    onFault: reason => { observed.push(reason); throw Error('fault observer') },
    onTerminating: () => { observed.push('terminating'); throw Error('terminating observer') },
    onStuck: (slotId, epoch) => { stuck = {slotId, epoch} }
  })
  const slot = pool.ensure(options())
  await slot.whenReady()
  const worker = FakeThreadWorker.instances[0]
  worker.stuck = true
  const logs = []
  const original = console.error
  try {
    console.error = message => { if (message.startsWith('VERA-WORKER ')) logs.push(message) }
    worker.onerror({filename: '/private/unsafe\nname.ets', lineno: 7})
    assert.deepEqual(observed, ['terminating', 'HOST_WORKER_ERROR'])
    assert.equal(worker.terminated, true)
    assert.equal(slot.state(), 'TERMINATING')
    assert.equal(slot.isStuck(), false)
    assert.deepEqual(logs, ['VERA-WORKER HOST_WORKER_ERROR slotId=1 workerEpoch=1 line=7'])
    await wait(40)
  } finally { console.error = original }
  assert.deepEqual(logs, [
    'VERA-WORKER HOST_WORKER_ERROR slotId=1 workerEpoch=1 line=7',
    'VERA-WORKER HOST_WORKER_STUCK slotId=1 workerEpoch=1'
  ])
  assert.deepEqual(stuck, {slotId: 1, epoch: 1})
  assert.equal(slot.isStuck(), true)
  assert.equal(slot.state(), 'TERMINATING')
  assert.deepEqual(pool.quarantinedEpochs(), [1])
})

test('the pool replaces once, refuses a third Worker, and frees a late onexit entry', async () => {
  FakeThreadWorker.reset()
  const exits = []
  const nativeExits = []
  const messages = []
  const pool = new WorkerSlotPool({
    onTerminated: (_code, _slotId, epoch) => { exits.push(epoch) },
    onNativeExit: (code, slotId, epoch) => {
      nativeExits.push({code, slotId, epoch, current: pool.slot()?.epoch(), quarantined: pool.quarantinedEpochs()})
    },
    onMessage: message => {
      messages.push(message)
      if (message.type === 'STOPPED') pool.slot()?.drained()
    }
  })
  const first = pool.ensure(options())
  assert(first !== null)
  await first.whenReady()
  const firstWorker = FakeThreadWorker.instances[0]
  firstWorker.stuck = true
  first.terminate()
  await wait(40)
  assert.equal(pool.quarantineCount(), 1)
  assert.deepEqual(pool.quarantinedEpochs(), [1])

  const second = pool.ensure(options())
  assert(second !== null)
  assert.notEqual(second, first)
  await second.whenReady()
  assert.equal(second.epoch(), 2)
  firstWorker.onmessage({data: {type: 'TEST_ECHO'}})
  firstWorker.onAllErrors()
  assert.deepEqual(messages, [])
  assert.equal(first.allErrorCount(), 0)
  const secondWorker = FakeThreadWorker.instances[1]
  secondWorker.stuck = true
  second.terminate()
  await wait(40)
  assert.equal(pool.quarantineCount(), 2)
  assert.equal(pool.ensure(options()), null)
  assert.equal(pool.canPlace(), false)

  assert.deepEqual(nativeExits, [])
  firstWorker.fireExit(0)
  assert.equal(pool.quarantineCount(), 1)
  assert.deepEqual(pool.quarantinedEpochs(), [2])
  assert.deepEqual(nativeExits, [{code: 0, slotId: 1, epoch: 1, current: undefined, quarantined: [2]}])
  const third = pool.ensure(options())
  assert(third !== null)
  await third.whenReady()
  assert.equal(third.epoch(), 3)
  firstWorker.fireExit(0)
  await first.whenReady()
  assert.equal(first.start, undefined)
  assert.equal(first.state(), 'TERMINATED')
  assert.equal(FakeThreadWorker.instances.length, 3)
  assert.equal(pool.slot(), third)
  assert.deepEqual(nativeExits, [{code: 0, slotId: 1, epoch: 1, current: undefined, quarantined: [2]}])
  secondWorker.fireExit(7)
  secondWorker.fireExit(7)
  assert.equal(pool.slot(), third)
  assert.equal(third.state(), 'READY')
  assert.equal(pool.quarantineCount(), 0)
  assert.deepEqual(nativeExits, [
    {code: 0, slotId: 1, epoch: 1, current: undefined, quarantined: [2]},
    {code: 7, slotId: 2, epoch: 2, current: 3, quarantined: []}
  ])
  assert.deepEqual(exits, [])
  const thirdWorker = FakeThreadWorker.instances[2]
  third.shutdown()
  assert.equal(third.state(), 'DRAINING')
  assert.equal(pool.canPlace(), false)
  assert.equal(third.post({type: 'INPUT'}), false)
  const identity = {appId: 'app:drain', spawnId: 'spawn:1', vmGeneration: 1}
  const quiesce = {type: 'QUIESCE', ...identity}
  assert.equal(third.post(quiesce), true)
  assert.deepEqual(thirdWorker.posted.at(-1), quiesce)
  thirdWorker.deliver({type: 'FRAME'})
  assert.deepEqual(messages, [])
  const stopped = {type: 'STOPPED', ...identity}
  thirdWorker.deliver(stopped)
  assert.deepEqual(messages, [stopped])
  assert.equal(third.state(), 'TERMINATING')
  await wait(5)
  assert.equal(third.state(), 'TERMINATED')
})

test('pooled actor reacquires before old onexit, and stale callbacks cannot affect its replacement', async () => {
  FakeThreadWorker.reset()
  const {vbc2} = compileVeraSource(`
import * as ui from "std/ui"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 1}; }
function tap(state: AppState): AppState { state.n = state.n + 1; return state; }
function view(state: AppState): ui.View { return ui.Text("body", ui.numberToString(state.n)); }`)
  const program = {vbc2, stamp: 'fixture', programHash: programHashOf(vbc2)}
  const acquireOptions = {mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: ''}
  const slotOptions = options()
  const appId = 'app:recover'
  const frames = [], errors = []
  let replacement
  const pool = new WorkerSlotPool()
  const view = {
    onViewFrame: frame => frames.push(frame.view.text),
    onError: (kind, message) => {
      errors.push([kind, message])
      if (message === 'HOST_WORKER_MESSAGE_ERROR') replacement = pool.ensureHost(slotOptions)
    },
    onMailboxWritable() {}
  }
  const event = {appId, vmGeneration: 1, kind: 'HANDLER', action: 'tap', persist: false, draws: [],
    payload: {kind: 'NONE', num: 0, str: '', bool: false, phase: '', id: 0, x: 0, y: 0}}
  const first = pool.ensureHost(slotOptions)
  const firstSlot = pool.slot()
  const old = await first.acquire(appId, program, acquireOptions, view)
  const firstWorker = FakeThreadWorker.instances[0]
  try {
    firstWorker.stuck = true
    assert.equal(first.postInput(old, event).status, 'ACCEPTED')
    const pending = assert.rejects(first.release(old), {code: 'HOST_WORKER_MESSAGE_ERROR'})
    firstWorker.onmessageerror()
    await pending
    assert.equal(first.record(appId), undefined)
    assert.deepEqual(errors, [['host', 'HOST_WORKER_MESSAGE_ERROR']])
    assert.equal(firstSlot.state(), 'TERMINATING')
    assert.deepEqual(pool.quarantinedEpochs(), [firstSlot.epoch()])
    assert.ok(replacement && replacement !== first)
    assert.equal(pool.ensureHost(slotOptions), replacement)
    assert.equal(pool.slot().epoch(), firstSlot.epoch() + 1)
    const fresh = await replacement.acquire(appId, program, acquireOptions, view)
    assert.deepEqual(frames, ['1', '1'])
    assert.equal(firstSlot.state(), 'TERMINATING')
    assert.deepEqual(replacement.postInput(old, event), {status: 'REJECTED', reason: 'STALE_HANDLE'})
    await assert.rejects(replacement.release(old), {code: 'INVALID_HANDLE'})
    assert.equal(replacement.postInput(fresh, event).status, 'ACCEPTED')
    const release = replacement.release(fresh)
    firstWorker.onmessage({data: {type: 'CONSUMED', appId, input: 1, critical: 0, inputCompleted: 1}})
    assert.equal(replacement.record(appId).inputCompleted, 0)
    firstWorker.onmessageerror()
    firstWorker.fireExit(0)
    assert.equal(pool.ensureHost(slotOptions), replacement)
    assert.equal(pool.quarantineCount(), 0)
    await release
    assert.deepEqual(frames, ['1', '1', '2'])
    assert.deepEqual(errors, [['host', 'HOST_WORKER_MESSAGE_ERROR']])
  } finally {
    firstWorker.fireExit(0)
    pool.slot()?.terminate()
  }
})

test('current Worker exit reaches both observers once, even if the placement observer throws', async () => {
  FakeThreadWorker.reset()
  const exits = [], nativeExits = []
  const pool = new WorkerSlotPool({
    onTerminated: (...args) => { exits.push(args); throw Error('placement observer') },
    onNativeExit: (code, slotId, epoch) => {
      nativeExits.push({code, slotId, epoch, current: pool.slot(), quarantined: pool.quarantineCount()})
    }
  })
  const slot = pool.ensure(options())
  await slot.whenReady()
  const worker = FakeThreadWorker.instances[0]
  worker.fireExit(4)
  worker.fireExit(4)
  assert.equal(slot.state(), 'TERMINATED')
  assert.equal(pool.slot(), null)
  assert.deepEqual(exits, [[4, 1, 1]])
  assert.deepEqual(nativeExits, [{code: 4, slotId: 1, epoch: 1, current: null, quarantined: 0}])
})

async function main() {
  let failed = 0
  for (const {name, run} of tests) {
    try {
      await run()
      console.log('PASS ' + name)
    } catch (error) {
      failed++
      console.error('FAIL ' + name + '\n' + error.stack)
      process.exitCode = 1
    }
  }
  console.log(`worker-slot-check: ${tests.length - failed}/${tests.length} scenarios passed`)
  console.log('Scope: real WorkerSlot/WorkerSlotPool/WorkerRuntime sources; fake ThreadWorker and port; no device or ArkTS typecheck.')
}

main().catch(error => {
  console.error(error.stack)
  process.exitCode = 1
})
