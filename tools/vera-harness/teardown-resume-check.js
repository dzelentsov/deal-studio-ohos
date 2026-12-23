#!/usr/bin/env node
// Teardown ticker hold and the D-3 resume allowance across a state reload. Runs the real methods of VeraPreview
// and the real ActorTickers with stubbed platform calls; no ArkUI. Needs Node 22.13+ or the `typescript` package.
'use strict'
const fs = require('fs'), path = require('path'), assert = require('assert')
const root = process.env.VERA_ROOT || path.resolve(__dirname, '../..')
const read = p => fs.readFileSync(path.join(root, 'entry/src/main/ets', p), 'utf8').replace(/\r\n/g, '\n')

function strip(code) {
  const native = require('module').stripTypeScriptTypes
  if (native) { return native(code) }
  return require('typescript').transpileModule(code, { compilerOptions: { target: 99 } }).outputText
}
function load(code, env, result) {
  return new Function(...Object.keys(env), strip(code) + '\nreturn ' + result)(...Object.values(env))
}
const standalone = src => src.replace(/^import[\s\S]*?from '[^']*'\n/gm, '').replace(/^export /gm, '')

const policy = read('runtime/HostPolicy.ets')
const constant = name => Number(new RegExp(name + ': number = (\\d+)').exec(policy)[1])
const source = read('components/VeraPreview.ets')
function block(pattern) {
  const found = new RegExp(pattern, 'm').exec(source)
  assert(found, 'missing in VeraPreview.ets: ' + pattern)
  const indent = found[1]
  return source.slice(found.index, source.indexOf('\n' + indent + '}\n', found.index) + indent.length + 3)
}
const methods = ['onForegroundChanged', 'onResume', 'acceptActorHandle', 'stopAllTimers', 'startSurfaceLoop',
  'stopSurfaceLoop', 'surfaceFrame', 'queuePost', 'resumePosts', 'syncEditGate', 'invalidateEffects']
  .map(name => block('^(  )(?:private )?' + name + '\\(')).join('\n')

let now = 0
const env = {
  Date: { now: () => now }, console: { info() {}, warn() {}, error() {} }, StageTrace: { emit() {} },
  SURFACE_FRAME_ELAPSED_CAP_MS: constant('SURFACE_FRAME_ELAPSED_CAP_MS'),
  SURFACE_RESUME_ELAPSED_CAP_MS: constant('SURFACE_RESUME_ELAPSED_CAP_MS'),
  veraStateStamp: () => 'stamp', setInterval: () => 1, clearInterval() {}, clearTimeout() {},
  displaySync: { create: () => { throw new Error('no vsync') } }
}
const Preview = load(block('^()class PreviewPost \\{') + '\nclass Preview {\n' + methods + '\n}', env, 'Preview')

function preview(mode = 'LIVE_PERSISTENT') {
  now = 1000
  const sent = [], stops = [], barriers = []
  const runtime = {
    postSurfaceFrame: (_h, frame) => { sent.push({ ...frame }); return { status: 'ACCEPTED' } },
    postRefresh: () => ({ status: 'ACCEPTED' }),
    requestSnapshot: () => new Promise(resolve => barriers.push(resolve)),
    stopTickers: (_h, hold) => stops.push(hold), notifyComposition() {}, notifyEdits() {}
  }
  const view = Object.assign(new Preview(), {
    runtime, handle: { appId: 'a', leaseId: 'l', vmGeneration: 1 }, activeOptions: { mode },
    activeProgram: '', disposed: false, transitioning: false, previewOnly: false, appForeground: true,
    pageHidden: false, surfaceSync: null, surfaceTimer: -1, spinTimer: -1, motionTimer: -1,
    surfaceLoopGeneration: 0, surfaceResumeGeneration: 0, surfaceResumePending: false, surfaceBackgroundLoop: 0,
    postSegment: 0, nextOrder: 0, posts: [], posting: false, postDrain: false, postEdits: false,
    postingEffect: false, resumingFieldActions: false, renderingDepth: 0, admissionBlocked: false,
    inFlight: null, fieldActions: [], fieldEdits: new Map(), waiters: [], flushFailure: null, effectGeneration: 0,
    acquireGeneration: 1, tickerFlushGeneration: 0, numberEpoch: 0, effectsBridge: null,
    liveSurfaces: [{ action: 'onFrame' }], tickerFlushRetries: new Map(), tickerFlushing: new Map(),
    motionTriggers: new Map(), poseAnims: new Map(), numberDraft: new Map(), observedErrors: new Set(),
    stopPartsTimer() {}, tickWorlds() {}, worldsNeedFrames: () => false, pendingWorldStep: false,
    surfaceDraws: () => [], syncForegroundGate() {}, scheduleFieldActions() {}, cancelFields() {},
    bridge: () => ({ beginBinding: () => ({ bind() {} }) })
  })
  return { view, sent, stops, barriers }
}
const settle = () => new Promise(resolve => setImmediate(resolve))
async function running(mode) {
  const t = preview(mode)
  t.view.startSurfaceLoop()
  t.view.surfaceFrame()
  t.barriers.splice(0).forEach(done => done(''))
  await settle()
  t.sent.length = 0
  return t
}
function backgroundAndResume(t) {
  t.view.appForeground = false; t.view.onForegroundChanged()
  now += 1500
  t.view.appForeground = true; t.view.onForegroundChanged()
}
async function confirm(t) { t.barriers.splice(0).forEach(done => done('')); await settle() }
function reload(t) {
  t.view.acceptActorHandle({ appId: 'a', leaseId: 'l', vmGeneration: t.view.handle.vmGeneration + 1 })
  t.view.startSurfaceLoop() // reconcileSurfaces does this when the reloaded frame arrives
}
function vsync(t, ms = 16) { now += ms; t.view.surfaceFrame() }
const frames = t => t.sent.map(f => [f.elapsed, f.resumeFrame === true])

const cases = {
  async 'resume without reload grants the allowance once'() {
    const t = await running()
    backgroundAndResume(t); vsync(t, 0)
    assert.deepStrictEqual(frames(t), [[1000, true]])
    await confirm(t)
    t.view.stopSurfaceLoop(); t.view.startSurfaceLoop(); vsync(t)
    assert.deepStrictEqual(frames(t)[1], [16, false])
  },
  async 'reload before the first frame keeps the allowance'() {
    const t = await running()
    backgroundAndResume(t); reload(t); vsync(t)
    assert.deepStrictEqual(frames(t), [[1000, true]])
  },
  async 'frames held behind the reload are dropped, the allowance is not'() {
    const t = await running()
    backgroundAndResume(t); t.view.onResume()
    vsync(t); vsync(t)
    assert.deepStrictEqual(frames(t), [], 'frames wait in the UI while the refresh is pending')
    reload(t); vsync(t)
    assert.deepStrictEqual(frames(t), [[1000, true]])
  },
  async 'a sent frame that the reload discards is granted again'() {
    const t = await running()
    backgroundAndResume(t); vsync(t, 0)
    reload(t); vsync(t)
    assert.deepStrictEqual(frames(t), [[1000, true], [1000, true]])
    await confirm(t); vsync(t)
    assert.deepStrictEqual(frames(t)[2], [16, false])
  },
  async 'a new background starts a new allowance, not an old one'() {
    const t = await running()
    backgroundAndResume(t)
    t.view.appForeground = false; t.view.onForegroundChanged()
    assert.strictEqual(t.view.surfaceResumeSince, undefined)
  },
  async 'PREVIEW does not keep the allowance'() {
    const t = await running('PREVIEW')
    backgroundAndResume(t); vsync(t, 0)
    t.view.stopSurfaceLoop(); t.view.startSurfaceLoop(); vsync(t)
    assert.deepStrictEqual(frames(t), [[1000, true], [16, false]])
  },
  async 'only disappear asks for a held ticker stop'() {
    const t = preview()
    t.view.stopAllTimers('REPLACE'); t.view.stopAllTimers('DISAPPEAR'); t.view.stopAllTimers('TRAP')
    t.view.stopAllTimers('TRAP', false)
    assert.deepStrictEqual(t.stops, [false, true, false])
  },
  async 'a held lease stays stopped through the flush renders'() {
    const traceStub = { emit() {} }
    const VirtualEnv = load(standalone(read('runtime/shared/ActorEnv.ets')), {}, 'VirtualActorEnv')
    const Tickers = load(standalone(read('runtime/shared/ActorTickers.ets')), { StageTrace: traceStub,
      HOST_POLICY: { slowTickerThresholdMs: 500 }, TICK_FLUSH_TIMEOUT_MS: 2000 }, 'ActorTickers')
    const clock = new VirtualEnv(0), fired = []
    const tickers = new Tickers(clock, {}, { alive: () => true, enqueue: f => fired.push(f), emitDue() {}, run() {} })
    const tree = { kind: 'screen', screenId: 's', children: [
      { kind: 'ticker', checked: true, minimum: 100, tickerId: 't', action: 'on', children: [] }] }
    tickers.attachUi(['lease-1']); tickers.reconcile(tree); clock.advance(100)
    assert.strictEqual(fired.length, 1)
    tickers.stop(); tickers.reconcile(tree); clock.advance(100)
    assert.strictEqual(fired.length, 2, 'a plain stop lasts until the next view')
    tickers.hold('lease-1'); tickers.stop(); tickers.reconcile(tree); clock.advance(500)
    assert.strictEqual(fired.length, 2, 'a held stop survives a view')
    tickers.attachUi([]); tickers.forgetUi('lease-1'); tickers.attachUi(['lease-2']); tickers.reconcile(tree)
    clock.advance(100)
    assert.strictEqual(fired.length, 3, 'the next lease is not held')
  }
}
;(async () => {
  let failed = 0
  for (const [name, run] of Object.entries(cases)) {
    try { await run(); console.log('ok   ' + name) }
    catch (e) { failed++; console.log('FAIL ' + name + ': ' + e.message.split('\n')[0]) }
  }
  console.log(failed === 0 ? 'teardown-resume-check: ok' : 'teardown-resume-check: ' + failed + ' failed')
  process.exit(failed === 0 ? 0 : 1)
})()
