'use strict'
const assert = require('node:assert/strict')
const path = require('node:path')

const {loadSource, sourceRoot} = require('./source-loader')
const {HOST_POLICY, FRAME_GATE_TIMEOUT_MS} = loadSource(path.join(sourceRoot, 'runtime/HostPolicy.ets'))
const {VirtualActorEnv} = loadSource(path.join(sourceRoot, 'runtime/shared/ActorEnv.ets'))
const {FrameEnvelope, FRAME_TREE_FIELDS, encodeFrameTree, decodeFrameTree, encodeWorkerFrame, decodeWorkerFrame} =
  loadSource(path.join(sourceRoot, 'runtime/shared/FrameCodec.ets'))
const {VeraUiNode} = loadSource(path.join(sourceRoot, 'vera/VeraUi.ets'))
const {GfxOp, decodeGfxOps} = loadSource(path.join(sourceRoot, 'vera/GfxPaint.ets'))
const {MAX_GFX_DEPTH} = loadSource(path.join(sourceRoot, 'vera/VeraGfx.ets'))
const {WorkerHost} = loadSource(path.join(sourceRoot, 'runtime/WorkerHost.ets'))
const {FrameOutbox, WorkerRuntime} = loadSource(path.join(sourceRoot, 'runtime/worker/WorkerRuntime.ets'))
const {compileVeraSource} = loadSource(path.join(sourceRoot, 'vera/VeraCompiler.ets'))
const {veraStateStamp} = loadSource(path.join(sourceRoot, 'vera/VeraStateStamp.ets'))
const {programHashOf} = loadSource(path.join(sourceRoot, 'runtime/WidgetFrameDigest.ets'))

const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
const flush = () => new Promise(resolve => setImmediate(resolve))
const FLAGS = {vmJournal: true, journalMode: 'JOURNAL'}
function programRef(vbc2, stamp = veraStateStamp(vbc2)) {
  return {vbc2, stamp, programHash: programHashOf(vbc2)}
}
const PROGRAM = programRef('vbc', 'stamp')
const OPTIONS = {mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: ''}

async function waitFor(condition, message) {
  const deadline = Date.now() + 2000
  while (!condition() && Date.now() < deadline) await wait(1)
  assert.ok(condition(), message)
}

async function acquireResult(pending) {
  let timeout
  try {
    return await Promise.race([pending, new Promise((_, reject) => {
      timeout = setTimeout(() => reject(new Error('acquire did not settle')), 2000)
    })])
  } finally {
    clearTimeout(timeout)
  }
}

function hostFixture() {
  const env = new VirtualActorEnv()
  const transport = new FakeTransport()
  return {env, transport, host: new WorkerHost(transport, FLAGS, 20, env), view: subscriber()}
}

class FakeTransport {
  constructor() {
    this.sent = []
    this.actorCount = 0
    this.rejectInput = false
    this.rejectDestroy = false
    this.rejectAck = false
    this.terminations = 0
    this.faults = []
  }
  whenReady() { return Promise.resolve() }
  terminate() { this.terminations++ }
  fault(reason) { this.faults.push(reason) }
  post(message) {
    if (this.rejectInput && message.type === 'INPUT') return false
    if (this.rejectDestroy && message.type === 'DESTROY') return false
    if (this.rejectAck && message.type === 'FRAME_ACK') return false
    this.sent.push(message)
    return true
  }
  setActorCount(count) { this.actorCount = count }
  messages(type) { return this.sent.filter(message => message.type === type) }
}

function subscriber() {
  return {
    frames: [], writable: 0, errors: [], events: [],
    onViewFrame(frame) {
      this.frames.push(frame)
      this.events.push(['FRAME', frame.frameSeq])
    },
    onError(kind, message, inputSeq) {
      this.errors.push({kind, message, inputSeq})
      this.events.push(['ERROR', inputSeq ?? message])
    },
    onStateSnapshot() {},
    onStateSaved() {},
    onEffectRequest() {},
    flushPendingInputFor() {},
    onMailboxWritable() { this.writable++ }
  }
}

function input(appId, kind = 'HANDLER') {
  return {appId, vmGeneration: 1, kind, action: 'tap',
    payload: {kind: 'NUMBER', num: 1, str: '', bool: false, phase: '', id: 0, x: 0, y: 0},
    persist: true, draws: []}
}

function startAcquire(host, view, appId = 'app:one', program = PROGRAM) {
  const pending = host.acquire(appId, program, OPTIONS, view)
  pending.catch(() => {})
  return pending
}

function ready(spawn, firstFrameSeq = 1, vmGeneration = spawn.vmGenerationHint) {
  return {type: 'READY', appId: spawn.appId, spawnId: spawn.spawnId, vmGeneration, firstFrameSeq}
}

function frameAck(wire) {
  const {appId, spawnId, vmGeneration, frameSeq} = wire
  return {type: 'FRAME_ACK', appId, spawnId, vmGeneration, frameSeq}
}

function lifecycleMessage(type, {appId, spawnId, vmGeneration}) {
  return {type, appId, spawnId, vmGeneration}
}

function destroyWorkerActor(runtime, messages) {
  const ready = messages.filter(message => message.type === 'READY').at(-1)
  if (ready) runtime.receive(lifecycleMessage('DESTROY', ready))
}

function workerError(spawn, afterFrameSeq, message, fields = {}) {
  return {type: 'ERROR', appId: spawn.appId, spawnId: spawn.spawnId, vmGeneration: spawn.vmGenerationHint,
    afterFrameSeq, kind: 'handler', message, appliedSeq: 0, stopEpoch: 0, fatal: false, ...fields}
}

async function postedSpawn(transport) {
  await flush()
  const spawn = transport.messages('SPAWN').at(-1)
  assert.ok(spawn, 'SPAWN is posted before READY')
  return spawn
}

async function acquire(host, transport, view) {
  const result = startAcquire(host, view)
  const spawn = await postedSpawn(transport)
  const firstFrame = encodeWorkerFrame(frame(spawn.appId), spawn.spawnId)
  host.receive(ready(spawn))
  host.receive(firstFrame)
  assert.deepEqual(transport.messages('FRAME_ACK').at(-1), frameAck(firstFrame))
  return {handle: await acquireResult(result), spawn}
}

function frame(appId, fields = {}) {
  return {appId, vmGeneration: 1, frameSeq: 1, appliedSeq: 0, reveal: true, view: null,
    gfx: [], timing: [], runtimeMode: 'LIVE_EPHEMERAL', stateRevision: 0, ...fields}
}

const tests = []
function test(name, run) { tests.push({name, run}) }

test('presence-mask codec preserves every field on the golden VM trees', () => {
  const fields = Object.keys(new VeraUiNode()).filter(key => !['id', 'kind', 'children'].includes(key))
  assert.deepEqual([...FRAME_TREE_FIELDS].sort(), fields.sort())
  assert.equal(new Set(FRAME_TREE_FIELDS).size, 43)
  const golden = require('./baselines/golden-vm.json')
  let trees = 0
  const visit = value => {
    if (!value || typeof value !== 'object') return
    if (Array.isArray(value.nodes)) {
      for (const root of value.nodes) {
        if (!root || typeof root.kind !== 'string') continue
        assert.deepEqual(decodeFrameTree(encodeFrameTree(root, root.id), root.id), root)
        trees++
      }
    }
    for (const nested of Object.values(value)) visit(nested)
  }
  visit(golden)
  assert.ok(trees >= golden.cases.length)
})

test('presence-mask codec preserves explicit defaults, string value and numeric eventValue', () => {
  const tree = {id: 1, kind: 'stack', children: [
    {id: 2, kind: 'textField', value: '', eventValue: 0, required: false, options: [], children: []},
    {id: 3, kind: 'button', text: 'repeat', style: 'repeat', eventValue: -0, emailMessage: ''},
    {id: 4, kind: 'empty'}
  ]}
  const wire = encodeFrameTree(tree)
  assert.equal(JSON.parse(wire)[1].filter(text => text === 'repeat').length, 1)
  assert.deepEqual(decodeFrameTree(wire), tree)
  const full = {...frame('app:one'), view: tree}
  const envelope = encodeWorkerFrame(full, 'spawn:1')
  assert.deepEqual(decodeWorkerFrame(envelope).view, tree)
  assert.equal(decodeWorkerFrame(encodeWorkerFrame(frame('app:one'), 'spawn:1')).view, null)
  for (const invalid of [[1, ['text'], [[0, 0, 0]]], [2, ['text'], [[0, 0, 0]]],
    [2, ['text'], [[1, 0, 0, 0]]], [2, ['text'], [[0, 2 ** 43, 0, 0]]],
    [2, ['text'], [[0, 0, 2 ** 43, 0]]], [2, ['text'], [[0, 4, 0, 9, 0]]],
    [2, ['text'], [[0, 4, 4, 0, 0]]], [2, ['text'], [[0, 0, 0, 1]]],
    [2, ['text'], [[0, 0, 0, 0], [0, 0, 0, 0]]]]) {
    const payload = JSON.stringify(invalid)
    assert.throws(() => decodeFrameTree(payload), /Invalid Worker frame tree/)
    assert.equal(decodeWorkerFrame({...envelope, payload}), null)
  }
})

test('tree codec omits dense defaults and restores independent arrays and signed zero', () => {
  const defaults = id => Object.assign(new VeraUiNode(), {id, kind: 'textField'})
  const root = defaults(1)
  root.children = Array.from({length: 199}, (_, i) => defaults(i + 2))
  const wire = encodeFrameTree(root)
  const [, strings, rows] = JSON.parse(wire)
  assert.deepEqual(strings, ['textField'])
  assert.deepEqual(rows[0], [0, 0, 0, 199])
  assert.deepEqual(rows[1], [0, 0, 0, 0])
  assert.ok(Buffer.byteLength(wire) < 2200)

  Object.assign(root.children[0], {enabled: false, columns: 0, maximum: 0, minimumDigits: 0,
    decimals: 0, step: 0, maxLength: 0, value: '0', eventValue: -0, series: [-0, 0]})
  const decoded = decodeFrameTree(encodeFrameTree(root))
  assert.deepEqual(decoded, structuredClone(root))
  assert.notEqual(decoded.options, decoded.children[1].options)
  assert.notEqual(decoded.series, decoded.series2)
  decoded.options.push('local')
  assert.deepEqual(decodeFrameTree(wire).options, [])
  assert.deepEqual(decoded.children[1].options, [])
})

const gfxSection = text => `2:7:${text.length}:${text}`

test('draw-only frames retain independent gfx sections, revisions and explicit scene clears', () => {
  const op = new GfxOp()
  op.kind = 'text'
  op.text = 'UTF-16: 🌿: 99'
  op.x = 12
  const full = {...frame('app:one'), gfx: [
    {nodeId: 2, surfaceRevision: 7, ops: [op]},
    {nodeId: 4, surfaceRevision: 9, ops: []}
  ], timing: [1.5, 0, 0.0000001], scenes: []}
  const wire = encodeWorkerFrame(full, 'spawn:1')
  assert.ok(wire instanceof FrameEnvelope)
  assert.notEqual(wire, encodeWorkerFrame(full, 'spawn:1'))
  assert.ok(Object.values(wire).every(value => ['string', 'number', 'boolean'].includes(typeof value)))
  assert.deepEqual(decodeWorkerFrame(structuredClone(wire)), full)
  assert.equal(decodeWorkerFrame(encodeWorkerFrame(frame('app:one'), 'spawn:1')).scenes, undefined)
  for (const gfx of [wire.gfx.slice(0, -1), '2:7:2:{}', '2:7:4:[{}]', '0:7:2:[]', '2:7:02:[]']) {
    assert.equal(decodeWorkerFrame({...wire, gfx}), null)
  }
  assert.equal(decodeWorkerFrame({...wire, timing: '1,,3'}), null)
})

test('Worker graphics decodes nested packed ops strictly without changing the card decoder', () => {
  const op = (kind, fields) => Object.assign(new GfxOp(), {kind}, fields)
  const ops = [op('group', {x: 2, y: -3, r: 1.5, start: 5, size: 0.8, children: [
    op('repeat', {w: 3, h: 2, children: [op('polyline', {points: [0, -2, 1e-8, 3.75],
      lineWidth: 0.25, color: '#ffffff'})]}),
    op('moving', {fx: 'pulse', sweep: 15, children: [op('text', {text: '🌿: "ok"', align: 'right', bold: true})]})
  ]})]
  const full = frame('app:one', {gfx: [{nodeId: 2, surfaceRevision: 7, ops}], scenes: []})
  const wire = encodeWorkerFrame(full, 'spawn:1')
  const decoded = decodeWorkerFrame(wire)
  assert.deepEqual(decoded, full)
  decoded.gfx[0].ops[0].children[0].children[0].points.push(6)
  assert.deepEqual(decodeWorkerFrame(wire), full)

  const nested = level => level === 0 ? {k: 'rect'} : {k: 'group', o: [nested(level - 1)]}
  assert.ok(decodeWorkerFrame({...wire, gfx: gfxSection(JSON.stringify([nested(MAX_GFX_DEPTH)]))}))
  assert.equal(decodeWorkerFrame({...wire, gfx: gfxSection(JSON.stringify([nested(MAX_GFX_DEPTH + 1)]))}), null)
  for (const text of ['null', '[null]', '[3]', '[[]]', '[{"x":2}]', '[{"k":""}]', '[{"k":"unknown"}]',
    '[{"k":"rect","x":"2"}]', '[{"k":"rect","x":null}]', '[{"k":"rect","x":1e400}]',
    '[{"k":"rect","x":0}]', '[{"k":"rect","c":false}]', '[{"k":"rect","f":""}]',
    '[{"k":"rect","typo":1}]', '[{"k":"text","b":false}]', '[{"k":"text","n":"left"}]',
    '[{"k":"polyline","p":[]}]', '[{"k":"polyline","p":[0,null]}]', '[{"k":"polyline","p":[-0,1]}]',
    '[{"k":"group","o":{}}]', '[{"k":"group","o":[]}]', '[{"k":"group","o":[{"k":"rect","w":[]}]}]',
    '[{"k":"rect"}', '[]trailing']) {
    assert.equal(decodeWorkerFrame({...wire, gfx: wire.gfx + gfxSection(text)}), null, text)
  }
  assert.deepEqual(decodeGfxOps('[{"k":"polyline","p":[0,null],"x":"2"}]'),
    [op('polyline', {points: [0, 0]})])
})

for (const first of ['READY', 'FRAME']) {
  test(`${first} first: acquire waits for READY and the first decoded FRAME`, async () => {
    const {host, transport, view, env} = hostFixture()
    const result = startAcquire(host, view)
    const spawn = await postedSpawn(transport)
    assert.equal(spawn.mode, 'LIVE_EPHEMERAL')
    assert.deepEqual(spawn.program, PROGRAM)
    assert.equal(host.record(spawn.appId).programHash, PROGRAM.programHash)
    assert.equal(spawn.flags.vmJournal, true)
    assert.equal(transport.actorCount, 1)

    const vmGeneration = 3
    const control = ready(spawn, 1, vmGeneration)
    const wire = encodeWorkerFrame(frame(spawn.appId, {vmGeneration}), spawn.spawnId)
    let settled = false
    const observed = result.then(handle => {
      settled = true
      assert.deepEqual(view.events, [['FRAME', 1]], 'the subscriber sees the frame before acquire resolves')
      assert.deepEqual(transport.messages('FRAME_ACK'), [frameAck(wire)])
      return handle
    })
    observed.catch(() => {})
    host.receive(first === 'READY' ? control : wire)
    await flush()
    assert.equal(settled, false)
    assert.deepEqual(view.events, first === 'READY' ? [] : [['FRAME', 1]])
    assert.deepEqual(transport.messages('FRAME_ACK'), first === 'READY' ? [] : [frameAck(wire)])

    host.receive(first === 'READY' ? wire : control)
    const handle = await acquireResult(observed)
    assert.equal(handle.appId, spawn.appId)
    assert.equal(handle.vmGeneration, vmGeneration)
    env.advance(FRAME_GATE_TIMEOUT_MS)
    assert.deepEqual(transport.faults, [], 'the completed gate has no live timeout')

    const event = {...input(handle.appId), vmGeneration}
    assert.deepEqual(host.postInput(handle, event), {status: 'ACCEPTED', inputSeq: 1})
    assert.equal(transport.sent.at(-1).type, 'INPUT')
    assert.equal(transport.sent.at(-1).inputSeq, 1)
    assert.deepEqual(host.postInput(handle, {...event, kind: 'SURFACE_MOVE'}), {status: 'ACCEPTED'})
    assert.equal(transport.sent.at(-1).kind, 'SURFACE_MOVE')
    assert.equal(transport.sent.at(-1).inputSeq, 0)
  })
}

test('corrupt current first frame is ACKed and rejects only that spawn', async () => {
  for (const readyFirst of [true, false]) {
    const {host, transport, view, env} = hostFixture()
    const result = startAcquire(host, view)
    const attached = startAcquire(host, view)
    const spawn = await postedSpawn(transport)
    const vmGeneration = 3
    const control = ready(spawn, 1, vmGeneration)
    const wire = encodeWorkerFrame(frame(spawn.appId, {vmGeneration}), spawn.spawnId)
    if (readyFirst) host.receive(control)
    env.advance(FRAME_GATE_TIMEOUT_MS - 1)
    host.receive({...wire, payload: '[broken'})
    const destroy = lifecycleMessage('DESTROY', control)
    assert.deepEqual(transport.sent.slice(-2), [frameAck(wire), destroy])
    assert.deepEqual(view.events, [['ERROR', 'HOST_FRAME_DECODE']])
    await assert.rejects(acquireResult(result), {code: 'HOST_FRAME_DECODE'})
    await assert.rejects(acquireResult(attached), {code: 'HOST_FRAME_DECODE'})
    await host.whenIdle()
    assert.equal(transport.actorCount, 0)

    const retry = startAcquire(host, view)
    const replacement = await postedSpawn(transport)
    assert.notEqual(replacement.spawnId, spawn.spawnId)
    host.receive(control)
    host.receive({...wire, frameSeq: 2})
    env.advance(FRAME_GATE_TIMEOUT_MS)
    assert.deepEqual(view.frames, [], 'late frames cannot revive the failed spawn')
    assert.deepEqual(transport.messages('FRAME_ACK'), [frameAck(wire)])
    assert.deepEqual(transport.faults, [], 'the failed spawn leaves no gate timer behind')
    host.receive(ready(replacement))
    host.receive(encodeWorkerFrame(frame(replacement.appId), replacement.spawnId))
    assert.equal((await acquireResult(retry)).appId, spawn.appId)
  }
})

test('the frame gate permits 256 waiting controls and faults on the next', async () => {
  const {host, transport, view, env} = hostFixture()
  const {handle, spawn} = await acquire(host, transport, view)
  for (let index = 0; index < 256; index++) {
    host.receive(workerError(spawn, 2, `held:${index}`))
  }
  assert.equal(view.errors.length, 0, 'all 256 controls are held')
  assert.deepEqual(transport.faults, [])
  host.receive(workerError(spawn, 2, 'overflow'))
  assert.deepEqual(transport.faults, ['HOST_FRAME_GATE_OVERFLOW'])
  assert.equal(host.postInput(handle, input(handle.appId)).status, 'REJECTED')
  host.receive(encodeWorkerFrame(frame(spawn.appId, {frameSeq: 2}), spawn.spawnId))
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(view.frames.map(frame => frame.frameSeq), [1])
  assert.ok(view.errors.every(error => error.message === 'HOST_FRAME_GATE_OVERFLOW'))
  assert.deepEqual(transport.faults, ['HOST_FRAME_GATE_OVERFLOW'])
})

test('stale and duplicate envelopes do not ACK; dropping a current corrupt frame advances the control gate', async () => {
  const {host, transport, view, env} = hostFixture()
  const result = startAcquire(host, view)
  const spawn = await postedSpawn(transport)
  const vmGeneration = 2
  const first = encodeWorkerFrame(frame(spawn.appId, {vmGeneration}), spawn.spawnId)
  host.receive(ready(spawn, 1, vmGeneration))
  host.receive(first)
  const handle = await acquireResult(result)
  assert.deepEqual(host.postInput(handle, {...input(handle.appId), vmGeneration}), {status: 'ACCEPTED', inputSeq: 1})
  const corrupt = {...first, frameSeq: 2, appliedSeq: 1, gfx: gfxSection('[{"k":"rect","x":"bad"}]')}
  const current = {...first, frameSeq: 3, appliedSeq: 1}
  const heldError = workerError(spawn, 2, 'waiting for frame 2', {vmGeneration})
  host.receive({...heldError, spawnId: 'stale-spawn', afterFrameSeq: 0})
  host.receive({...heldError, vmGeneration: 1, afterFrameSeq: 0})
  host.receive(heldError)
  for (const stale of [{appId: 'app:other'}, {spawnId: 'stale-spawn'}, {vmGeneration: 1}, {vmGeneration: 3}]) {
    host.receive({...corrupt, ...stale, frameSeq: 99})
  }
  assert.deepEqual(view.events, [['FRAME', 1]])
  assert.deepEqual(transport.messages('FRAME_ACK'), [frameAck(first)])
  host.receive(corrupt)
  host.receive({...corrupt, gfx: ''})
  assert.deepEqual(view.errors, [{kind: 'host', message: 'HOST_FRAME_DECODE', inputSeq: 1},
    {kind: 'handler', message: heldError.message, inputSeq: undefined}])
  assert.deepEqual(transport.messages('FRAME_ACK'), [frameAck(first), frameAck(corrupt)])
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(transport.faults, [])
  const lateError = workerError(spawn, 2, 'frame 2 was already dropped', {vmGeneration})
  host.receive(lateError)
  host.receive(current)
  host.receive(current)
  host.receive(first)
  assert.deepEqual(view.events, [['FRAME', 1], ['ERROR', 1], ['ERROR', heldError.message],
    ['ERROR', lateError.message], ['FRAME', 3]])
  assert.deepEqual(transport.messages('FRAME_ACK'), [frameAck(first), frameAck(corrupt), frameAck(current)])
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(transport.faults, [])
})

test('a later control cannot bypass a held control whose frame has not arrived', async () => {
  const {host, transport, view, env} = hostFixture()
  const {spawn} = await acquire(host, transport, view)
  const sendFrame = frameSeq => host.receive(encodeWorkerFrame(frame(spawn.appId, {frameSeq}), spawn.spawnId))
  host.receive(workerError(spawn, 3, 'waiting for frame 3'))
  host.receive(workerError(spawn, 1, 'frame 1 already delivered'))
  env.advance(FRAME_GATE_TIMEOUT_MS - 1)
  sendFrame(2)
  assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2]])
  sendFrame(3)
  assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2], ['FRAME', 3],
    ['ERROR', 'waiting for frame 3'], ['ERROR', 'frame 1 already delivered']])
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(transport.faults, [])
  host.receive(workerError(spawn, 4, 'frame 4 never arrives'))
  env.advance(FRAME_GATE_TIMEOUT_MS - 1)
  assert.deepEqual(transport.faults, [])
  env.advance(1)
  assert.deepEqual(transport.faults, ['HOST_FRAME_GATE_TIMEOUT'])
})

test('a rejected first FRAME_ACK faults rather than resolving acquire', async () => {
  const {host, transport, view, env} = hostFixture()
  const result = startAcquire(host, view)
  const spawn = await postedSpawn(transport)
  host.receive(ready(spawn))
  transport.rejectAck = true
  host.receive(encodeWorkerFrame(frame(spawn.appId), spawn.spawnId))
  await assert.rejects(acquireResult(result), {code: 'HOST_WORKER_POST_FAILED'})
  assert.deepEqual(transport.messages('FRAME_ACK'), [])
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(transport.faults, ['HOST_WORKER_POST_FAILED'])
})

test('real actor: A in flight, B pending, C supersedes B and releases errors in FIFO order', async () => {
  const messages = []
  const acks = []
  let heldAck
  const transport = {
    whenReady: () => Promise.resolve(),
    post(message) {
      const copy = structuredClone(message)
      if (copy.type === 'FRAME_ACK') {
        acks.push(copy)
        if (copy.frameSeq === 2) {
          heldAck = copy
          return true
        }
      }
      queueMicrotask(() => runtime.receive(copy))
      return true
    }
  }
  const host = new WorkerHost(transport, FLAGS, 20, new VirtualActorEnv())
  function deliver(message) {
    const copy = structuredClone(message)
    messages.push(copy)
    queueMicrotask(() => host.receive(copy))
  }
  const runtime = new WorkerRuntime({
    postMessage(message) {
      assert.notEqual(message.type, 'FRAME')
      deliver(message)
    },
    postFrame(message) {
      assert.ok(message instanceof FrameEnvelope)
      deliver(message)
    }
  })
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: false})
  const {vbc2} = compileVeraSource(`
import * as ui from "std/ui"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 1}; }
function tap(state: AppState, value: number): AppState {
  state.n = state.n + value;
  return state;
}
function fail(state: AppState, value: number): AppState {
  state.n = state.n + value;
  let empty: number[] = [];
  state.n = empty[2];
  return state;
}
function view(state: AppState): ui.View {
  return ui.Text("body", "n=" + ui.numberToString(state.n));
}`)
  const view = subscriber()
  try {
    const acquiring = startAcquire(host, view, 'app:real', programRef(vbc2, 'real'))
    const startupIdle = host.whenIdle().then(() => view.frames.length)
    const handle = await acquireResult(acquiring)
    assert.equal(await acquireResult(startupIdle), 1)
    const frames = () => view.frames.map(frame => [frame.frameSeq, frame.view.text, frame.appliedSeq])
    assert.deepEqual(frames(), [[1, 'n=1', 0]])
    const post = (num, action = 'tap', skipIfSame = false) => {
      const event = input(handle.appId)
      event.vmGeneration = handle.vmGeneration
      event.action = action
      event.payload.num = num
      event.skipIfSame = skipIfSame
      return host.postInput(handle, event)
    }
    assert.deepEqual(post(2), {status: 'ACCEPTED', inputSeq: 1})
    await waitFor(() => heldAck, 'A is delivered but its ACK has not reached the worker')
    assert.deepEqual(post(4), {status: 'ACCEPTED', inputSeq: 2})
    assert.deepEqual(post(0, 'tap', true), {status: 'ACCEPTED', inputSeq: 3})
    assert.deepEqual(post(100, 'fail'), {status: 'ACCEPTED', inputSeq: 4})
    assert.deepEqual(post(100, 'fail'), {status: 'ACCEPTED', inputSeq: 5})
    assert.deepEqual(post(8), {status: 'ACCEPTED', inputSeq: 6})
    let idle = false
    const pendingIdle = host.whenIdle().then(() => { idle = true })
    await waitFor(() => host.record(handle.appId).inFlightInput() === 0, 'all ordered inputs returned credit')
    assert.equal(idle, false, 'frame-gated errors still count as work after credit returns')
    assert.deepEqual(frames(), [[1, 'n=1', 0], [2, 'n=3', 1]])
    assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2]], 'B and its dependent errors are still held')
    const errors = messages.filter(message => message.type === 'ERROR')
    const traps = errors.filter(message => message.inputSeq === 4 || message.inputSeq === 5)
    assert.deepEqual([...new Set(traps.map(message => message.inputSeq))], [4, 5])
    assert.ok(traps.every(message => message.afterFrameSeq === 3 && message.appliedSeq === 3),
      'both traps depend on B and neither advances appliedSeq')
    assert.ok(errors.every(message => message.afterFrameSeq === 3), 'all error reports are fenced on B')

    for (const wrong of [{appId: 'stale-app'}, {spawnId: 'stale-spawn'},
      {vmGeneration: heldAck.vmGeneration + 1}, {frameSeq: 1}, {frameSeq: 3}]) {
      runtime.receive({...heldAck, ...wrong})
      assert.deepEqual(messages.filter(message => message.type === 'FRAME').map(message => message.frameSeq), [1, 2])
    }
    runtime.receive(heldAck)
    runtime.receive(heldAck)
    await acquireResult(pendingIdle)
    assert.deepEqual(frames(), [[1, 'n=1', 0], [2, 'n=3', 1], [4, 'n=15', 6]])
    assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2], ['FRAME', 4],
      ...errors.map(error => ['ERROR', error.inputSeq ?? error.message])])
    assert.deepEqual(acks, messages.filter(message => message.type === 'FRAME').map(frameAck))

    const first = messages.find(message => message.type === 'READY')
    const stopped = () => messages.filter(message => message.type === 'STOPPED')
    const stop = async target => {
      await acquireResult(host.release(target))
      await waitFor(() => host.record(target.appId) === undefined, 'the scoped STOPPED completes shutdown')
    }
    await stop(handle)
    assert.deepEqual(stopped(), [lifecycleMessage('STOPPED', first)])

    const fresh = await acquireResult(startAcquire(host, view, handle.appId, programRef(vbc2, 'real')))
    const second = messages.filter(message => message.type === 'READY').at(-1)
    assert.equal(second.appId, first.appId)
    assert.equal(second.vmGeneration, first.vmGeneration)
    assert.notEqual(second.spawnId, first.spawnId)
    for (const type of ['QUIESCE', 'DESTROY']) {
      runtime.receive({type})
      runtime.receive(lifecycleMessage(type, first))
      runtime.receive({...lifecycleMessage(type, second), appId: 'stale-app'})
      runtime.receive({...lifecycleMessage(type, second), vmGeneration: second.vmGeneration + 1})
      runtime.receive({...lifecycleMessage(type, second), vmGeneration: String(second.vmGeneration)})
    }
    const freshInput = {...input(fresh.appId), vmGeneration: fresh.vmGeneration}
    assert.deepEqual(host.postInput(fresh, freshInput), {status: 'ACCEPTED', inputSeq: 1})
    const disposing = host.dispose()
    assert.strictEqual(host.dispose(), disposing)
    assert.deepEqual(host.postInput(fresh, freshInput), {status: 'REJECTED', reason: 'LEASE_CLOSING'})
    assert.deepEqual(stopped(), [lifecycleMessage('STOPPED', first)])
    await acquireResult(Promise.all([disposing, host.whenIdle()]))
    const lastAccepted = messages.filter(message => message.type === 'FRAME').at(-1)
    assert.equal(decodeWorkerFrame(lastAccepted).view.text, 'n=2',
    'dispose drains the respawned actorΓÇÖs accepted input')
    assert.equal(host.record(fresh.appId), undefined)
    assert.deepEqual(stopped(), [lifecycleMessage('STOPPED', first), lifecycleMessage('STOPPED', second)])
    await assert.rejects(startAcquire(host, view, fresh.appId, programRef(vbc2, 'real')), {code: 'ACTOR_NOT_READY'})
  } finally {
    destroyWorkerActor(runtime, messages)
  }
})

test('real actor: effects follow acceptance and return through the result handler', async () => {
  const messages = []
  const effects = []
  const view = subscriber()
  view.onEffectRequest = effect => effects.push(effect)
  const deliver = message => {
    const copy = structuredClone(message)
    messages.push(copy)
    queueMicrotask(() => host.receive(copy))
  }
  const runtime = new WorkerRuntime({postMessage: deliver, postFrame: deliver})
  const host = new WorkerHost({
    whenReady: () => Promise.resolve(),
    post(message) {
      const copy = structuredClone(message)
      queueMicrotask(() => runtime.receive(copy))
      return true
    }
  }, FLAGS, 20, new VirtualActorEnv())
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: false})
  const {vbc2} = compileVeraSource(`
import * as ui from "std/ui"
import * as sdk from "std/sdk"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 0}; }
function go(state: AppState, ignored: number): AppState {
  sdk.call("BasicServicesKit.screenLock.isDeviceLocked", ["userId", "100"], "onDone");
  state.n = 1;
  return state;
}
function onDone(state: AppState, value: string): AppState { state.n = 2; return state; }
function view(state: AppState): ui.View { return ui.Text("body", "n=" + ui.numberToString(state.n)); }`)
  try {
    const handle = await acquireResult(startAcquire(host, view, 'app:fx', programRef(vbc2, 'fx')))
    const event = {...input(handle.appId), vmGeneration: handle.vmGeneration, action: 'go'}
    assert.equal(host.postInput(handle, event).status, 'ACCEPTED')
    await waitFor(() => effects.length === 1, 'effect request follows the accepted turn')
    assert.equal(view.frames.at(-1).view.text, 'n=1')
    assert.equal(host.postEffectResult(handle, effects[0].effectId, 'yes').status, 'ACCEPTED')
    await waitFor(() => view.frames.at(-1).view.text === 'n=2', 'the result handler runs')
    assert.deepEqual(view.errors, [])
  } finally {
    destroyWorkerActor(runtime, messages)
  }
})

function moveFixture() {
  const messages = []
  const view = subscriber()
  const deliver = message => {
    const copy = structuredClone(message)
    messages.push(copy)
    queueMicrotask(() => host.receive(copy))
  }
  const runtime = new WorkerRuntime({postMessage: deliver, postFrame: deliver})
  const host = new WorkerHost({
    whenReady: () => Promise.resolve(),
    post(message) {
      const copy = structuredClone(message)
      queueMicrotask(() => runtime.receive(copy))
      return true
    }
  }, FLAGS, 20, new VirtualActorEnv())
  const program = programRef(compileVeraSource(`
import * as ui from "std/ui"
import * as gfx from "std/gfx"
@jsonable class AppState { marks: string; }
function init(): AppState { return { marks: "" }; }
function pointer(state: AppState, p: gfx.Pointer): AppState {
  state.marks = state.marks + p.phase + ":" + ui.numberToString(p.x) + ";";
  return state;
}
function alternate(state: AppState, p: gfx.Pointer): AppState {
  state.marks = state.marks + "alt:" + ui.numberToString(p.x) + ";";
  return state;
}
function view(state: AppState): ui.View { return ui.Text("body", state.marks); }`).vbc2)
  const attach = () => acquireResult(startAcquire(host, view, 'app:move', program))
  const post = (handle, x, {id = 1, action = 'pointer', phase = 'move'} = {}) => {
    const event = input(handle.appId, 'SURFACE_' + phase.toUpperCase())
    Object.assign(event, {vmGeneration: handle.vmGeneration, action, persist: false})
    Object.assign(event.payload, {kind: 'POINTER', phase, id, x})
    return host.postInput(handle, event)
  }
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: false})
  return {runtime, host, view, messages, attach, post}
}

test('real actor: pointer burst coalesces before executing and frees input credit', async () => {
  const {runtime, host, view, messages, attach, post} = moveFixture()
  try {
    const handle = await attach()
    const record = host.record(handle.appId)
    for (let x = 1; x <= 224; x++) assert.deepEqual(post(handle, x), {status: 'ACCEPTED'})
    assert.deepEqual(post(handle, 225, {phase: 'up'}), {status: 'BACKPRESSURE'})
    await waitFor(() => record.inFlightInput() === 0, 'coalesced moves are consumed')
    assert.equal(view.writable, 1, 'credit returning calls onMailboxWritable once')
    assert.deepEqual(messages.filter(message => message.type === 'CONSUMED')
      .map(message => [message.input, message.inputCompleted]).at(-1), [224, 224])
    assert.equal(record.nextInputSeq, 0)
    assert.deepEqual(post(handle, 225, {phase: 'up'}), {status: 'ACCEPTED', inputSeq: 1})
    await waitFor(() => view.frames.at(-1).appliedSeq === 1, 'ordered retry publishes the move result')
    assert.equal(view.frames.at(-1).view.text, 'move:224;up:225;')
    assert.deepEqual(view.errors, [])
    assert.equal(view.writable, 1)
  } finally {
    destroyWorkerActor(runtime, messages)
  }
})

test('real actor: moves keep their FIFO position and cannot cross key, ordered or lease boundaries', async () => {
  const {runtime, host, view, messages, attach, post} = moveFixture()
  try {
    const a = await attach()
    const b = await attach()
    const record = host.record(a.appId)
    const move = (lease, x, options) => assert.deepEqual(post(lease, x, options), {status: 'ACCEPTED'})
    move(b, 1)
    move(b, 2, {id: 2})
    move(a, 3)
    move(b, 4, {action: 'alternate'})
    move(b, 5)
    assert.deepEqual(post(b, 6, {phase: 'down'}), {status: 'ACCEPTED', inputSeq: 1})
    move(b, 7)
    await attach()
    move(b, 8)
    move(b, 9)
    const releaseCutoff = record.inputSent
    const released = host.release(a).then(() => {
      assert.ok(record.inputCompleted >= releaseCutoff)
      assert.ok(record.inputCompleted < record.inputSent, 'release does not wait for later admissions')
    })
    assert.deepEqual(post(a, 10), {status: 'REJECTED', reason: 'LEASE_CLOSING'})
    for (let x = 10; x <= 30; x++) move(b, x)
    assert.deepEqual(post(b, 31, {phase: 'up'}), {status: 'ACCEPTED', inputSeq: 2})
    await acquireResult(released)
    await waitFor(() => record.inFlightInput() === 0 && view.frames.at(-1).appliedSeq === 2, 'mailbox drains')
    assert.ok(messages.some(message => message.type === 'CONSUMED' &&
      message.input >= releaseCutoff && message.inputCompleted < releaseCutoff),
    'credit count can pass the release cutoff before earlier inputs finish')
    assert.equal(view.frames.at(-1).view.text, 'move:5;move:2;move:3;alt:4;down:6;move:7;move:9;move:30;up:31;')
    assert.deepEqual(view.errors, [])
  } finally {
    destroyWorkerActor(runtime, messages)
  }
})

test('real actor: INPUT draws reach the subscriber and probe timing is stamped when credit returns', async () => {
  const messages = []
  const view = subscriber()
  let firstAck
  const transport = {
    whenReady: () => Promise.resolve(),
    post(message) {
      const copy = structuredClone(message)
      if (copy.type === 'FRAME_ACK' && copy.frameSeq === 1) firstAck = copy
      else queueMicrotask(() => runtime.receive(copy))
      return true
    }
  }
  const host = new WorkerHost(transport, FLAGS, 20, new VirtualActorEnv())
  const runtime = new WorkerRuntime({postMessage: deliver, postFrame: deliver})
  function deliver(message) {
    const copy = structuredClone(message)
    messages.push(copy)
    queueMicrotask(() => host.receive(copy))
  }
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: true})
  const {vbc2} = compileVeraSource(`
import * as ui from "std/ui"
import * as gfx from "std/gfx"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 1}; }
function tap(state: AppState, value: number): AppState {
  state.n = state.n + value;
  return state;
}
function view(state: AppState): ui.View {
  return ui.Surface("default", 360, 640, "draw", "", "");
}
function draw(state: AppState): gfx.Shape[] {
  return [gfx.text(20, 34, 22, "left", "white", "Étoiles " + ui.numberToString(state.n), true)];
}`)
  try {
    const handle = await acquireResult(startAcquire(host, view, 'app:gfx', programRef(vbc2, 'gfx')))
    assert.ok(firstAck)
    const initial = view.frames[0]
    assert.deepEqual(initial.timing, [])
    assert.deepEqual(initial.gfx, [])
    const nodeId = initial.view.id
    const event = {...input(handle.appId), vmGeneration: handle.vmGeneration,
      draws: [{entry: 'draw', nodeId, surfaceRevision: 7}]}
    const postedAt = Date.now()
    assert.deepEqual(host.postInput(handle, event), {status: 'ACCEPTED', inputSeq: 1})
    await waitFor(() => messages.some(message => message.type === 'CONSUMED'), 'the drawing input finished')
    assert.deepEqual(view.frames, [initial], 'the draw cannot bypass outstanding frame credit')
    const ackAt = Date.now()
    runtime.receive(firstAck)
    await flush()
    assert.equal(view.frames.length, 2)
    assert.deepEqual(view.errors, [])
    const next = view.frames[1]
    assert.equal(next.appliedSeq, 1)
    assert.deepEqual(next.gfx.map(section => [section.nodeId, section.surfaceRevision,
      section.ops.map(op => [op.kind, op.text])]), [[nodeId, 7, [['text', 'Étoiles 2']]]])
    assert.equal(next.timing.length, 6)
    assert.ok(next.timing.every(value => Number.isFinite(value) && value >= 0))
    assert.ok(next.timing[3] >= postedAt && next.timing[3] <= ackAt)
    assert.ok(next.timing[4] >= ackAt, 'the send timestamp is not taken when the pending draw is encoded')
  } finally {
    destroyWorkerActor(runtime, messages)
  }
})

test('FrameOutbox merges a pending view and GFX with newer draws without mutating the in-flight frame', () => {
  const sent = []
  const outbox = new FrameOutbox(HOST_POLICY.maxMessageBytes, wire => sent.push(structuredClone(wire)))
  const wire = fields => encodeWorkerFrame(frame('app:one', {frameSeq: 0, ...fields}), 'spawn:1')
  const draw = (nodeId, surfaceRevision, text) => {
    const op = new GfxOp()
    op.kind = 'text'
    op.text = text
    return {nodeId, surfaceRevision, ops: [op]}
  }
  const a = wire({gfx: [draw(2, 1, 'in flight')]})
  const view = {id: 1, kind: 'text', text: 'pending view'}
  assert.equal(outbox.emit(a), true)
  assert.equal(outbox.emit(wire({view, appliedSeq: 2, stateRevision: 7, scenes: [],
    gfx: [draw(2, 2, 'old draw'), draw(4, 3, 'untouched surface')]})), true)
  assert.equal(outbox.emit(wire({reveal: false, appliedSeq: 0, stateRevision: 6,
    gfx: [{nodeId: 2, surfaceRevision: 4, ops: []}, draw(5, 5, 'new surface')]})), true)
  assert.deepEqual(sent, [structuredClone(a)])

  outbox.acknowledge(a.frameSeq)
  assert.deepEqual(sent.map(wire => wire.frameSeq), [1, 3])
  const merged = decodeWorkerFrame(sent[1])
  assert.deepEqual(merged.view, view)
  assert.deepEqual(merged.scenes, [])
  assert.equal(merged.reveal, true)
  assert.equal(merged.appliedSeq, 2)
  assert.equal(merged.stateRevision, 7)
  assert.deepEqual(merged.gfx.map(({nodeId, surfaceRevision, ops}) =>
    [nodeId, surfaceRevision, ops.map(op => op.text)]), [[2, 4, []], [4, 3, ['untouched surface']], [5, 5, ['new surface']]])
})

test('FrameOutbox rejects oversized frames but keeps the newest frame when carrying sections would overflow', () => {
  const sent = []
  const wire = fields => encodeWorkerFrame(frame('app:one', {frameSeq: 0, ...fields}), 'spawn:1')
  const bytes = frame => Buffer.byteLength(frame.payload + frame.gfx + frame.scenes)
  const view = {id: 1, kind: 'text', text: '🌿'.repeat(32)}
  const carried = {view, scenes: [], gfx: [{nodeId: 4, surfaceRevision: 2, ops: []}],
    appliedSeq: 2, stateRevision: 7}
  const pending = wire(carried)
  const maxBytes = bytes(pending)
  const outbox = new FrameOutbox(maxBytes, frame => sent.push(structuredClone(frame)))
  const tooLarge = wire({...carried, view: {...view, text: view.text + '🌿'}})
  assert.ok((tooLarge.payload + tooLarge.gfx + tooLarge.scenes).length < maxBytes,
    'the oversize case needs UTF-8 accounting')
  assert.equal(outbox.emit(tooLarge), false)
  assert.equal(outbox.lastAccepted(), 0)
  assert.equal(outbox.emit(wire({})), true)
  assert.equal(outbox.emit(pending), true, 'the byte limit itself is allowed')
  const drawOnly = wire({reveal: false, timing: [7], gfx: [{nodeId: 2, surfaceRevision: 1, ops: []}]})
  const newest = structuredClone(drawOnly)
  assert.ok(bytes(newest) < maxBytes)
  assert.equal(outbox.emit(drawOnly), true)
  assert.equal(outbox.lastAccepted(), 3)
  assert.equal(outbox.emit(tooLarge), false, 'a genuinely oversized frame cannot displace the newest pending frame')
  assert.equal(outbox.lastAccepted(), 3)
  outbox.acknowledge(2)
  assert.deepEqual(sent.map(frame => frame.frameSeq), [1], 'only the in-flight frame can return credit')
  outbox.acknowledge(1)
  assert.deepEqual(sent[1], {...newest, frameSeq: 3, reveal: true, appliedSeq: 2, stateRevision: 7})
  assert.ok(bytes(sent[1]) <= maxBytes)
})

test('the input credit returns BACKPRESSURE and CONSUMED calls onMailboxWritable once', async () => {
  const transport = new FakeTransport()
  const host = new WorkerHost(transport, FLAGS, 20)
  const view = subscriber()
  const {handle, spawn} = await acquire(host, transport, view)
  for (let index = 0; index < 224; index++) {
    assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'ACCEPTED', inputSeq: index + 1})
  }
  assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'BACKPRESSURE'})
  host.receive({type: 'CONSUMED', appId: handle.appId, spawnId: spawn.spawnId, vmGeneration: handle.vmGeneration,
    input: 1, critical: 0, inputCompleted: 1})
  assert.equal(view.writable, 1)
  assert.deepEqual(host.postInput(handle, input('app:one')), {status: 'ACCEPTED', inputSeq: 225})
})

test('a failed post reserves neither credit nor inputSeq, even at the last available credit', async () => {
  const transport = new FakeTransport()
  const host = new WorkerHost(transport, FLAGS, 20)
  const view = subscriber()
  const {handle, spawn} = await acquire(host, transport, view)
  for (let seq = 1; seq <= 223; seq++) {
    assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'ACCEPTED', inputSeq: seq})
  }
  transport.rejectInput = true
  assert.deepEqual(host.postInput(handle, input(handle.appId)),
    {status: 'REJECTED', reason: 'HOST_WORKER_POST_FAILED'})
  assert.equal(transport.sent.filter(message => message.type === 'INPUT').length, 223)
  assert.equal(host.record(handle.appId).inFlightInput(), 223)
  transport.rejectInput = false
  assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'ACCEPTED', inputSeq: 224})
  assert.equal(transport.sent.at(-1).inputSeq, 224)
  assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'BACKPRESSURE'})
  host.receive({type: 'CONSUMED', appId: handle.appId, spawnId: spawn.spawnId, vmGeneration: handle.vmGeneration,
    input: 224, critical: 0, inputCompleted: 224})
  assert.equal(host.record(handle.appId).inFlightInput(), 0)
  assert.equal(view.writable, 1)
})

test('Step 6 controls, refresh, effects, tickers and surfaces have Worker wire paths', async () => {
  const transport = new FakeTransport()
  const host = new WorkerHost(transport, FLAGS, 20)
  const {handle, spawn} = await acquire(host, transport, subscriber())
  assert.deepEqual(host.postSurfaceFrame(handle, {elapsed: 16, actions: [], draws: []}), {status: 'ACCEPTED'})
  assert.deepEqual(host.requestView(handle), {status: 'ACCEPTED'})
  assert.deepEqual(host.completeTickerFlush(handle, 'tick:1'), {status: 'REJECTED', reason: 'STALE_TICK_REQUEST'})
  assert.deepEqual(host.postRefresh(handle, 'APP'), {status: 'ACCEPTED'})
  assert.deepEqual(host.postEffectResult(handle, 1, 'ok'), {status: 'REJECTED', reason: 'STALE_EFFECT'})
  assert.deepEqual(transport.sent.map(message => message.type),
    ['SPAWN', 'FRAME_ACK', 'ATTACH', 'SURFACE_FRAME', 'REQUEST_VIEW', 'REQUEST_DRAW', 'REFRESH'])
  const sent = message => transport.sent.filter(entry => entry.type === message).at(-1)
  assert.equal(sent('SURFACE_FRAME').stopEpoch, 0)
  assert.deepEqual(sent('REQUEST_VIEW').draws, [])
  assert.equal(sent('REFRESH').source, 'APP')
  host.pause(handle, 'BACKGROUND')
  await wait(0)
  assert.ok(sent('PAUSE'), 'PAUSE(BACKGROUND) is posted')
  host.receive({type: 'PAUSE_DONE', appId: handle.appId, spawnId: spawn.spawnId,
    vmGeneration: handle.vmGeneration, afterFrameSeq: 1, durable: true, leaseId: handle.leaseId})
  host.resume(handle)
  assert.ok(sent('RESUME'), 'RESUME follows PAUSE_DONE')
  assert.deepEqual(host.postRefresh(handle, 'APP'), {status: 'ACCEPTED'})
  assert.equal(host.record(handle.appId).inFlightInput(), 3)
  assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'ACCEPTED', inputSeq: 1})
})

test('Step 6: critical credits and stopEpoch tick rejection', async () => {
  const transport = new FakeTransport()
  const ticks = []
  const view = subscriber()
  view.onTickerDue = due => ticks.push(due)
  const host = new WorkerHost(transport, FLAGS, 20)
  const {handle, spawn} = await acquire(host, transport, view)
  const identity = {appId: handle.appId, spawnId: spawn.spawnId, vmGeneration: handle.vmGeneration,
    afterFrameSeq: 1}
  for (let index = 0; index < 16; index++) assert.equal(host.postRefresh(handle, 'APP').status, 'ACCEPTED')
  assert.deepEqual(host.postRefresh(handle, 'APP'), {status: 'BACKPRESSURE'})
  host.receive({...identity, type: 'CONSUMED', input: 0, critical: 1, inputCompleted: 0})
  assert.equal(view.writable, 1)
  assert.equal(host.postRefresh(handle, 'APP').status, 'ACCEPTED')
  const tick = (id, epoch = 0) => host.receive({...identity, type: 'TICK_DUE', tickRequestId: 't' + id,
    tickerId: 'k' + id, elapsed: 1, stopEpoch: epoch, leaseId: handle.leaseId})
  for (let index = 0; index < 17; index++) tick(index)
  assert.equal(ticks.length, 17)
  host.receive({...identity, type: 'ERROR', kind: 'handler', message: 'trap', appliedSeq: 0,
    stopEpoch: 1, fatal: false})
  tick(99)
  assert.equal(ticks.length, 17, 'an old stopEpoch tick is discarded')
  tick('ok', 1)
  assert.equal(ticks.length, 18, 'the next tick after the epoch advance is accepted')
})

test('same stamp cannot attach a different compiled program to an existing actor', async () => {
  const {host, transport, view} = hostFixture()
  const compile = text => programRef(compileVeraSource(`
import * as ui from "std/ui"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 1}; }
function view(state: AppState): ui.View { return ui.Text("body", "${text}"); }`).vbc2)
  const original = compile('first-A')
  const changed = compile('first-B')
  assert.notEqual(original.vbc2, changed.vbc2)
  assert.equal(original.stamp, changed.stamp)
  assert.notEqual(original.programHash, changed.programHash)
  const appId = 'app:stamp-reuse'
  const pending = startAcquire(host, view, appId, original)
  const spawn = await postedSpawn(transport)
  assert.deepEqual(spawn.program, original)
  const record = host.record(appId)
  await assert.rejects(acquireResult(host.acquire(appId, changed, OPTIONS, view)), {code: 'APP_ID_CONFLICT'})
  assert.equal(record.leases.size, 1)

  host.receive(ready(spawn))
  host.receive(encodeWorkerFrame(frame(appId), spawn.spawnId))
  const handle = await acquireResult(pending)
  await assert.rejects(host.acquire(appId, changed, OPTIONS, view), {code: 'APP_ID_CONFLICT'})
  assert.equal(record.leases.size, 1)
  const same = await host.acquire(appId, {...original}, OPTIONS, view)
  assert.notEqual(handle.leaseId, same.leaseId)
  assert.equal(handle.vmGeneration, same.vmGeneration)
  assert.equal(transport.messages('SPAWN').length, 1)
  assert.deepEqual(host.postInput(handle, input(appId)), {status: 'ACCEPTED', inputSeq: 1})
})

test('SPAWN requires a well-formed programHash', () => {
  const messages = []
  const runtime = new WorkerRuntime({postMessage: message => messages.push(message),
    postFrame: () => assert.fail('invalid SPAWN must not produce a frame')})
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: false})
  for (const [index, hash] of [undefined, 42, '', 'sha256:bad'].entries()) {
    const program = {vbc2: PROGRAM.vbc2, stamp: PROGRAM.stamp}
    if (hash !== undefined) program.programHash = hash
    const appId = 'app:bad-hash', spawnId = `spawn:${index}`
    runtime.receive({type: 'SPAWN', appId, spawnId, vmGenerationHint: 1,
      mode: OPTIONS.mode, program, persistKey: '', seedState: '', flags: FLAGS})
    assert.deepEqual(messages.at(-1), {type: 'SPAWN_FAILED', appId, spawnId,
      kind: 'host', message: 'HOST_SPAWN_INVALID'})
  }
})

test('slot fault removes actor ownership and rejects pending release exactly once', async () => {
  const {host, transport, view, env} = hostFixture()
  const {handle, spawn} = await acquire(host, transport, view)
  const other = await startAcquire(host, view)
  assert.equal(host.postInput(handle, input(handle.appId)).status, 'ACCEPTED')
  const release = host.release(handle)
  const rejected = assert.rejects(release, {code: 'HOST_WORKER_EXIT'})
  host.receive(workerError(spawn, 2, 'held'))
  host.workerFault('HOST_WORKER_EXIT')
  await rejected
  assert.equal(host.record(handle.appId), undefined)
  assert.equal(transport.actorCount, 0)
  assert.strictEqual(host.release(handle), release)
  const otherRelease = host.release(other)
  await assert.rejects(otherRelease, {code: 'HOST_WORKER_EXIT'})
  assert.strictEqual(host.release(other), otherRelease)
  assert.deepEqual(host.postInput(other, input(other.appId)), {status: 'REJECTED', reason: 'FAULTED'})
  await assert.rejects(startAcquire(host, view, 'app:two'), {code: 'HOST_WORKER_EXIT'})
  host.receive({type: 'CONSUMED', appId: spawn.appId, input: 1, critical: 0, inputCompleted: 1})
  host.receive(encodeWorkerFrame(frame(spawn.appId, {frameSeq: 2}), spawn.spawnId))
  host.workerFault('duplicate')
  env.advance(FRAME_GATE_TIMEOUT_MS)
  assert.deepEqual(view.events, [['FRAME', 1], ['ERROR', 'HOST_WORKER_EXIT']])
  assert.equal(transport.messages('SPAWN').length, 1)
})

test('fault before transport readiness rejects both acquires without waiting for the handshake', async () => {
  const {host, transport, view} = hostFixture()
  let signalReady
  transport.whenReady = () => new Promise(resolve => { signalReady = resolve })
  const first = startAcquire(host, view)
  const joined = startAcquire(host, view)
  host.workerFault('HOST_WORKER_ERROR')
  await Promise.all([first, joined].map(result =>
    assert.rejects(acquireResult(result), {code: 'HOST_WORKER_ERROR'})))
  assert.equal(host.record('app:one'), undefined)
  assert.equal(transport.actorCount, 0)
  signalReady()
  await flush()
  assert.deepEqual(transport.messages('SPAWN'), [])
  assert.deepEqual(view.events, [['ERROR', 'HOST_WORKER_ERROR']])
})

test('release waits for earlier inputs, allows idle reuse, then QUIESCE/STOPPED/DESTROY', async () => {
  const transport = new FakeTransport()
  const host = new WorkerHost(transport, FLAGS, 20)
  const view = subscriber()
  const {handle, spawn} = await acquire(host, transport, view)
  const program = PROGRAM
  const options = {mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: ''}
  const attach = () => host.acquire(handle.appId, program, options, view)
  const count = type => transport.sent.filter(message => message.type === type).length
  const firstIdentity = {appId: handle.appId, spawnId: spawn.spawnId, vmGeneration: handle.vmGeneration}
  const firstStopped = lifecycleMessage('STOPPED', firstIdentity)
  host.receive(firstStopped)
  assert.equal(count('DESTROY'), 0)
  const consume = input => host.receive({type: 'CONSUMED', appId: handle.appId, input, critical: 0, inputCompleted: input})
  const sendFrame = (frameSeq, fields = {}) => {
    const wire = encodeWorkerFrame(frame(handle.appId, {frameSeq, ...fields}), spawn.spawnId)
    host.receive(wire)
    assert.deepEqual(transport.messages('FRAME_ACK').at(-1), frameAck(wire))
  }
  const other = await attach()
  assert.deepEqual(host.postInput(handle, input(handle.appId, 'SURFACE_MOVE')), {status: 'ACCEPTED'})
  const first = host.release(handle)
  assert.strictEqual(host.release(handle), first)
  let firstDone = false
  first.then(() => { firstDone = true })
  assert.deepEqual(host.postInput(handle, input(handle.appId)), {status: 'REJECTED', reason: 'LEASE_CLOSING'})
  assert.deepEqual(host.postInput(other, input(handle.appId)), {status: 'ACCEPTED', inputSeq: 1})
  const last = host.release(other)
  let lastDone = false
  last.then(() => { lastDone = true })
  const barrierDone = (leaseId, appliedSeq) => {
    const record = host.record(handle.appId)
    const barriers = transport.messages('BARRIER').filter(message => message.leaseId === leaseId)
    const barrier = barriers.at(-1)
    host.receive({type: 'BARRIER_DONE', appId: handle.appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration, barrierId: barrier.barrierId, leaseId, ok: true, appliedSeq,
      afterFrameSeq: 1})
  }
  await wait(30)
  assert.equal(firstDone, false)
  assert.equal(count('QUIESCE'), 0)
  consume(1)
  barrierDone(handle.leaseId, 0)
  await wait(0)
  assert.equal(firstDone, true)
  assert.equal(lastDone, false)
  sendFrame(2)
  assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2]],
    'a CLOSING lease still receives the frame of an input accepted before release')
  assert.equal(host.record(handle.appId).deliveredFrameSeq, 2)
  consume(2)
  barrierDone(other.leaseId, 1)
  await wait(0)
  assert.equal(lastDone, true)
  assert.equal(host.record(handle.appId).leases.size, 0)
  sendFrame(3, {appliedSeq: 1})
  assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2]], 'a late frame is ACKed but not delivered without a lease')
  assert.equal(host.record(handle.appId).settledFrameSeq, 3)
  assert.equal(host.record(handle.appId).deliveredFrameSeq, 3)
  assert.equal(count('QUIESCE'), 0)
  await assert.rejects(host.acquire(handle.appId, {...program, stamp: 'other'}, options, view), {code: 'APP_ID_CONFLICT'})
  const reused = await attach()
  assert.notEqual(reused.leaseId, other.leaseId)
  await wait(0)
  sendFrame(4)
  assert.deepEqual(view.events, [['FRAME', 1], ['FRAME', 2], ['FRAME', 3], ['FRAME', 4]])
  await wait(30)
  assert.equal(count('SPAWN'), 1)
  assert.equal(count('QUIESCE'), 0)
  const reuseRelease = host.release(reused)
  barrierDone(reused.leaseId, 1)
  await acquireResult(reuseRelease)
  await wait(30)
  assert.deepEqual(transport.messages('QUIESCE'), [lifecycleMessage('QUIESCE', firstIdentity)])
  await assert.rejects(attach(), {code: 'ACTOR_NOT_READY'})
  host.receive({type: 'STOPPED'})
  host.receive({...firstStopped, appId: 'stale-app'})
  host.receive({...firstStopped, vmGeneration: handle.vmGeneration + 1})
  host.receive({...firstStopped, vmGeneration: String(handle.vmGeneration)})
  assert.equal(count('DESTROY'), 0)
  assert.equal(host.record(handle.appId).state, 'STOPPING')
  host.receive(firstStopped)
  host.receive(firstStopped)
  assert.deepEqual(transport.messages('DESTROY'), [lifecycleMessage('DESTROY', firstIdentity)])
  assert.equal(host.record(handle.appId), undefined)
  assert.strictEqual(host.release(handle), first)
  assert.equal(transport.actorCount, 0)

  const restarted = await acquire(host, transport, view)
  assert.equal(restarted.handle.vmGeneration, handle.vmGeneration)
  assert.notEqual(restarted.spawn.spawnId, spawn.spawnId)
  const secondIdentity = {...firstIdentity, spawnId: restarted.spawn.spawnId}
  const restartRelease = host.release(restarted.handle)
  barrierDone(restarted.handle.leaseId, 0)
  await acquireResult(restartRelease)
  await wait(30)
  assert.deepEqual(transport.messages('QUIESCE').at(-1), lifecycleMessage('QUIESCE', secondIdentity))
  assert.equal(host.record(handle.appId).state, 'STOPPING')
  transport.rejectDestroy = true
  host.receive(lifecycleMessage('STOPPED', secondIdentity))
  assert.equal(count('DESTROY'), 1, 'a failed DESTROY post is not counted as sent')
  assert.deepEqual(transport.faults, ['HOST_WORKER_POST_FAILED'])
  assert.equal(transport.actorCount, 0)
  assert.equal(host.record(handle.appId), undefined)
  await assert.rejects(attach(), {code: 'HOST_WORKER_POST_FAILED'})
})

test('real actor: replace and promote cut over with one HANDOFF before candidate-route work', async () => {
  const sent = []
  const view = subscriber()
  const deliver = message => {
    const copy = structuredClone(message)
    queueMicrotask(() => host.receive(copy))
  }
  const runtime = new WorkerRuntime({postMessage: deliver, postFrame: deliver})
  const host = new WorkerHost({
    whenReady: () => Promise.resolve(),
    post(message) {
      const copy = structuredClone(message)
      sent.push(copy)
      queueMicrotask(() => runtime.receive(copy))
      return true
    }
  }, FLAGS, 20, new VirtualActorEnv())
  runtime.start()
  runtime.receive({type: 'INIT', slotId: 1, workerEpoch: 1, baseDir: '/worker-fixture',
    policy: HOST_POLICY, sharedImmutable: false, testMode: false})
  const make = text => programRef(compileVeraSource(`
import * as ui from "std/ui"
@jsonable class AppState { n: number; }
function init(): AppState { return {n: ${text === 'first' ? 1 : 7}}; }
function tap(state: AppState, value: number): AppState { state.n = state.n + value; return state; }
function view(state: AppState): ui.View { return ui.Text("body", "${text}=" + ui.numberToString(state.n)); }`).vbc2)
  const options = {mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: ''}
  try {
    const handle = await acquireResult(startAcquire(host, view, 'app:swap', make('first')))
    assert.equal(view.frames.at(-1).view.text, 'first=1')
    const replacing = host.replaceProgram(handle, make('second'), options)
    await assert.rejects(host.replaceProgram(handle, make('third'), options), {code: 'ACTOR_NOT_READY'})
    const oldEvent = {...input(handle.appId), vmGeneration: handle.vmGeneration}
    assert.equal(host.postInput(handle, oldEvent).status, 'ACCEPTED')
    const next = await acquireResult(replacing)
    assert.equal(next.appId, handle.appId)
    assert.equal(next.vmGeneration, handle.vmGeneration + 1)
    assert.equal(view.frames.at(-1).view.text, 'second=7')
    assert.equal(sent.filter(message => message.type === 'HANDOFF').length, 1)
    const fresh = {...input(next.appId), vmGeneration: next.vmGeneration}
    assert.deepEqual(host.postInput(next, fresh), {status: 'ACCEPTED', inputSeq: 1})
    await waitFor(() => view.frames.at(-1).view.text === 'second=8', 'new generation applies its input')
    const handoff = sent.findIndex(message => message.type === 'HANDOFF')
    assert.ok(handoff < sent.map(message => message.type).lastIndexOf('INPUT'),
      'HANDOFF is posted before the first candidate-route input')
    assert.deepEqual(view.errors, [])

    const promoted = await acquireResult(host.promote(next, 'PREVIEW', ''))
    assert.notEqual(promoted.appId, next.appId)
    assert.equal(promoted.vmGeneration, next.vmGeneration)
    assert.equal(view.frames.at(-1).view.text, 'second=8')
    assert.equal(sent.filter(message => message.type === 'HANDOFF').length, 2)
    assert.deepEqual(host.requestView(promoted), {status: 'ACCEPTED'})
    assert.deepEqual(view.errors, [])
  } finally {
    runtime.receive({type: 'DESTROY'})
    await host.whenIdle().catch(() => {})
  }
})

async function main() {
  let failed = 0
  for (const item of tests) {
    try {
      await item.run()
      console.log('PASS ' + item.name)
    } catch (error) {
      failed++
      console.log('FAIL ' + item.name)
      console.log(error.stack)
    }
  }
  console.log(`worker-host-check: ${tests.length - failed}/${tests.length} scenarios passed`)
  console.log('Scope: real WorkerHost and WorkerRuntime over simulated transport; no device or ArkTS typecheck.')
  if (failed > 0) process.exitCode = 1
}

function measureGfxCorpus() {
  const {execFileSync} = require('node:child_process')
  const {loadVera} = require('./source-loader')
  const {frameFits} = loadSource(path.join(sourceRoot, 'runtime/shared/FrameCodec.ets'))
  const {CARD_DIMENSIONS} = loadSource(path.join(sourceRoot, 'widget/CardModel.ets'))
  const {VirtualMachine, deserializeVbc2, NULL_VALUE, VeraNumberValue} = loadVera('VeraInterpreter')
  const {UiHostEnvironment, decodeVeraUi} = loadVera('VeraUi')
  const {decodeGfx, pointerValue} = loadVera('VeraGfx')
  const root = path.resolve(__dirname, '../..')
  const git = (...args) => execFileSync('git', args, {cwd: root, encoding: 'utf8'})
  const revision = git('rev-parse', 'HEAD').trim()
  const candidates = git('ls-tree', '-r', '-z', '--name-only', revision).split('\0').filter(file =>
    /\.(vera|vbc2)$/.test(file) || /^tools\/vera-harness\/compatibility\/[^/]+\.json$/.test(file)).sort()
  const files = candidates.filter(file => !file.startsWith('vera-src/'))
  const capBytes = HOST_POLICY.maxMessageBytes
  const dt = 16
  const checkpoints = [1, 16, 40, 80, 120, 200, 240]
  const epoch = 1767268800000
  const seed = 0x13579bdf
  const exclusions = new Map(), projections = [], samples = [], failures = []
  const exclude = (reason, fixture) => {
    if (!exclusions.has(reason)) exclusions.set(reason, [])
    exclusions.get(reason).push(fixture)
  }
  const errorLabel = error => error.diagnostics ? [...new Set(error.diagnostics.map(d => d.code))].join(', ') :
    [error.trapCode, error.message].filter(Boolean).join(' ')
  const maxBy = (rows, key) => rows.reduce((best, row) => !best || row[key] > best[key] ? row : best, null)
  const maxima = rows => ({maxTotal: maxBy(rows, 'totalBytes'), maxGfx: maxBy(rows, 'gfxBytes')})
  let now = () => epoch
  for (const file of candidates) if (file.startsWith('vera-src/')) exclude('project export, not a harness fixture', file)
  const wireOp = ({count, drawn, depth, children, ...fields}) => ({...fields, children: children.map(wireOp)})
  const wireFields = ({gfx, ...fields}) => ({...structuredClone(fields),
    gfx: gfx.map(section => ({...section, ops: section.ops.map(wireOp)}))})
  const flatten = tree => [tree, ...tree.children.flatMap(flatten)]

  function measure(program, module, entry, arity, dimension) {
    const fixture = `${program}#${entry}${dimension === null ? '' : `(${dimension})`}`
    const env = new VirtualActorEnv(epoch, seed)
    now = () => env.now()
    Math.random = () => env.random()
    const host = new UiHostEnvironment()
    const vm = new VirtualMachine(module, host, 5000000, {now}, FLAGS)
    let state, tree, nodes
    const execute = (name, args, pure = false) => {
      const turn = vm.beginTurn({}, state ?? NULL_VALUE)
      host.effectsAllowed = !pure && name !== 'init'
      try {
        const result = pure ? vm.executePure(name, args) : vm.execute(name, args)
        turn.accept()
        return result
      } catch (error) {
        turn.rollback()
        throw error
      } finally {
        host.pendingEffects.length = 0
      }
    }
    const render = () => {
      const args = arity ? [state] : []
      if (dimension !== null) args.push(new VeraNumberValue(dimension))
      tree = decodeVeraUi(execute(entry, args, true))[0]
      if (!tree) throw Error('entry did not return a UI tree')
      nodes = flatten(tree)
      nodes.forEach((node, index) => { node.id = index + 1 })
    }
    const surfaces = () => nodes.filter(node => node.kind === 'surface')
    try {
      state = module.functions.some(fn => fn.name === 'init') ? execute('init', []) : NULL_VALUE
      render()
    } catch (error) {
      exclude(`init or ${entry}: ${errorLabel(error)}`, fixture)
      return
    }
    const initial = surfaces()
    if (!initial.length) {
      exclude('no ui.Surface at init', fixture)
      return
    }
    const rows = []
    let idleWire, attempts = 0
    function sample(label) {
      const name = `${fixture}/${label}`
      attempts++
      try {
        const gfx = surfaces().map(node => ({nodeId: node.id, surfaceRevision: 1,
          ops: decodeGfx(execute(node.label, [state], true))}))
        const full = frame(fixture, {view: tree, gfx, frameSeq: attempts, scenes: undefined})
        const wire = encodeWorkerFrame(full, 'corpus:1')
        const decoded = decodeWorkerFrame(structuredClone(wire))
        assert.ok(decoded, `${name}: frame decode`)
        assert.deepEqual(wireFields(decoded), wireFields(full), `${name}: frame round-trip`)
        assert.deepEqual(encodeWorkerFrame(decoded, wire.spawnId), wire, `${name}: stable re-encode`)
        const payloadBytes = Buffer.byteLength(wire.payload, 'utf8')
        const gfxBytes = Buffer.byteLength(wire.gfx, 'utf8')
        const totalBytes = payloadBytes + gfxBytes
        const gfxChanged = !!idleWire && wire.gfx !== idleWire.gfx
        const row = {fixture, sample: label, surfaces: gfx.length, payloadBytes, gfxBytes, totalBytes,
          gfxChanged, changed: gfxChanged || (!!idleWire && wire.payload !== idleWire.payload)}
        rows.push(row)
        samples.push(row)
        assert.equal(frameFits(wire, capBytes), totalBytes <= capBytes, `${name}: frameFits disagrees with UTF-8 count`)
        assert.ok(totalBytes <= capBytes, `${name}: ${totalBytes} UTF-8 bytes exceeds the ${capBytes}-byte frame cap`)
        if (label === 'idle') idleWire = wire
      } catch (error) {
        failures.push({sample: name, reason: errorLabel(error)})
      }
    }
    try {
      sample('idle')
      for (const [index, node] of initial.entries()) {
        if (!node.value) continue
        for (const phase of ['down', 'up']) {
          state = execute(node.value, [state, pointerValue(phase, 0, node.minimum / 2, node.maximum / 2)])
        }
        render()
        sample(`tap-${index + 1}`)
      }
      if (entry === 'view' && surfaces().some(node => node.action)) {
        const elapsed = new Map()
        for (let step = 1; step <= checkpoints.at(-1); step++) {
          env.advance(dt)
          for (const ticker of nodes.filter(node => node.kind === 'ticker')) {
            if (!ticker.checked || !ticker.action || ticker.minimum <= 0) {
              elapsed.delete(ticker.tickerId)
              continue
            }
            const ms = (elapsed.get(ticker.tickerId) ?? 0) + dt
            if (ms < ticker.minimum) elapsed.set(ticker.tickerId, ms)
            else {
              elapsed.set(ticker.tickerId, 0)
              state = execute(ticker.action, [state, new VeraNumberValue(ms)])
            }
          }
          for (const node of surfaces()) {
            if (node.action) state = execute(node.action, [state, new VeraNumberValue(dt)])
          }
          render()
          if (checkpoints.includes(step)) sample(`frame-${step}`)
        }
      }
    } catch (error) {
      failures.push({fixture, reason: `active sampling: ${errorLabel(error)}`})
    }
    if (attempts === 1 && rows.length === 1) exclude('idle only: no active sample under this policy', fixture)
    projections.push({fixture, initialSurfaces: initial.length, samples: rows.length,
      changed: rows.filter(row => row.changed).length, gfxChanged: rows.filter(row => row.gfxChanged).length,
      ...maxima(rows)})
  }

  const realDate = Date, realRandom = Math.random, timezone = process.env.TZ
  process.env.TZ = 'UTC'
  globalThis.Date = class extends realDate {
    constructor(...args) { super(...(args.length ? args : [now()])) }
    static now() { return now() }
  }
  let programs = 0
  try {
    for (const file of files) {
      const text = git('show', `${revision}:${file}`)
      const inputs = file.endsWith('.json') ? (() => {
        const fixture = JSON.parse(text)
        return [[`${file}:source`, fixture.source, true], [`${file}:bytecode`, fixture.bytecode, false]]
      })() : [[file, text, file.endsWith('.vera')]]
      for (const [program, text, compile] of inputs) {
        programs++
        let module
        try {
          module = deserializeVbc2(compile ? compileVeraSource(text).vbc2 : text)
        } catch (error) {
          exclude(`compile or load: ${errorLabel(error)}`, program)
          continue
        }
        for (const entry of ['view', 'widget']) {
          const fn = module.functions.find(fn => fn.name === entry)
          if (!fn) exclude(`no ${entry} entry`, program)
          else if (fn.parameterCount > (entry === 'view' ? 1 : 2)) exclude(`unsupported ${entry} arity`, program)
          else for (const dimension of fn.parameterCount === 2 ? CARD_DIMENSIONS : [null]) {
            measure(program, module, entry, fn.parameterCount, dimension)
          }
        }
      }
    }
  } finally {
    globalThis.Date = realDate
    Math.random = realRandom
    if (timezone === undefined) delete process.env.TZ
    else process.env.TZ = timezone
  }
  const idle = samples.filter(row => row.sample === 'idle')
  const active = samples.filter(row => row.sample !== 'idle')
  const widget = samples.filter(row => row.fixture.includes('#widget'))
  console.log(`Corpus: ${revision} .vera, .vbc2 and compatibility source/bytecode; vera-src project exports excluded. Runtime and codec come from the worktree.`)
  console.log(`Policy: fresh VM per view/widget/dimension, UTC start ${epoch}, random seed ${seed}, init then one center down/up tap per initial pointer surface.`)
  console.log(`After taps, views with a surface frame handler advance the clock in ${dt} ms steps with enabled tickers; sample steps ${checkpoints.join(', ')}. Widgets have no frame loop.`)
  console.log('Coverage: only projections with surfaces at init; each sample bundles its full decoded tree and all current draws. Widgets use the Worker codec for comparison, not Form transport.')
  console.log('No other inputs, saved state, effect delivery, downloads, native animation/painting or device IPC. Cap counts UTF-8 payload + gfx, not timing, scenes or envelope overhead.')
  for (const projection of projections) console.log('PROJECTION ' + JSON.stringify(projection))
  for (const [reason, fixtures] of exclusions) console.log('EXCLUDED ' + JSON.stringify({reason, count: fixtures.length, fixtures}))
  for (const failure of failures) console.error('FAIL ' + JSON.stringify(failure))
  console.log('SUMMARY ' + JSON.stringify({files: files.length, programs,
    fixtures: new Set(projections.map(row => row.fixture.split('#')[0])).size,
    viewProjections: projections.filter(row => row.fixture.endsWith('#view')).length,
    widgetProjections: projections.filter(row => row.fixture.includes('#widget')).length,
    initialSurfaces: projections.reduce((count, row) => count + row.initialSurfaces, 0),
    samples: samples.length, idleSamples: idle.length, activeSamples: active.length,
    changedSamples: active.filter(row => row.changed).length,
    gfxChangedSamples: active.filter(row => row.gfxChanged).length,
    drawSections: samples.reduce((count, row) => count + row.surfaces, 0), capBytes,
    ...maxima(samples), idleMaxima: maxima(idle), activeMaxima: maxima(active), widgetMaxima: maxima(widget),
    failures: failures.length}))
  assert.ok(idle.length > 0 && active.length > 0, 'expected idle and active GFX samples')
  if (failures.length) process.exitCode = 1
}

const run = process.argv.includes('--measure-gfx-corpus') ? measureGfxCorpus : main
Promise.resolve().then(run).catch(error => {
  console.error(error.stack)
  process.exitCode = 1
})
