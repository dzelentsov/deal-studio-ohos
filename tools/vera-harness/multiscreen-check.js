'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const {loadVera, loadSource, sourceRoot} = require('./source-loader')
const {createPreview} = require('./preview-fixture')
const C = loadVera('VeraCompiler'), V = loadVera('VeraInterpreter')
global.ObservedV2 = c => c; global.Trace = () => {}
const L = loadSource(path.join(sourceRoot, 'components/VeraLiveTree.ets'))
const {InProcessHost, HostOperationFailure} = loadSource(path.join(sourceRoot, 'runtime/InProcessHost.ets'))
const {HostEffectsBridge} = loadSource(path.join(sourceRoot, 'runtime/HostEffectsBridge.ets'))
const src = `@jsonable class AppState { screen: string; count: number; text: string; }
function init(): AppState { return {screen: "a", count: 0, text: "same"}; }
function go(state: AppState, value: number): AppState { return {screen: "b", count: state.count, text: state.text}; }
function back(state: AppState, value: number): AppState { return {screen: "a", count: state.count, text: state.text}; }
function increment(state: AppState, value: number): AppState { return {screen: state.screen, count: state.count + 1, text: state.text}; }
function edit(state: AppState, value: string): AppState { return {screen: "b", count: state.count, text: value}; }
function tick(state: AppState, value: number): AppState { return {screen: state.screen, count: state.count + 1, text: state.text}; }
function screenA(state: AppState): ui.View { return ui.Screen("a", [ui.TextField("default", "Name", state.text, "edit"), ui.Button("primary", "Next", "go", 0, true),ui.Ticker("default","clock",33,true,"tick"),ui.Ticker("default","slow-clock",1000,true,"tick")]); }
function screenB(state: AppState): ui.View { return ui.Screen("b", [ui.TextField("default", "Name", state.text, "edit"),ui.Button("primary", "Next", "go", 0, true),ui.Ticker("default","clock",33,true,"tick"),ui.Ticker("default","slow-clock",1000,true,"tick"),ui.BackHandler("back")]); }
function view(state: AppState): ui.View {
  if (state.screen === "a") { return ui.AppTheme("clean","",[screenA(state),ui.Ticker("default","global-clock",33,true,"tick"),ui.Ticker("default","global-slow-clock",1000,true,"tick")]); }
  return ui.AppTheme("clean","",[screenB(state),ui.Ticker("default","global-clock",33,true,"tick"),ui.Ticker("default","global-slow-clock",1000,true,"tick")]);
}`
const compiled = C.compileVeraSource(src)
const renderer = fs.readFileSync(path.join(sourceRoot, 'components/VeraPreview.ets'), 'utf8')
const number = num => ({kind:'NUMBER', num, str:'', bool:false, phase:'', id:0, x:0, y:0})
const stopped = [], started = [], cancelled = [], backSignals = []
const {AppActor} = loadSource(path.join(sourceRoot, 'runtime/AppActor.ets'))
const timers = new Map()
let now = 0
const tickerKey = id => 'ticker:' + id
const actorEnv = {
  now: () => now, random: () => 0.5,
  startTimer(id, interval, callback) {
    if (id.startsWith('ticker:')) started.push(id.slice('ticker:'.length))
    timers.set(id, {interval, callback})
  },
  stopTimer(id) {
    if (timers.delete(id) && id.startsWith('ticker:')) stopped.push(id.slice('ticker:'.length))
  }
}
const runtime = new InProcessHost(undefined, (ports, hooks, traceOwner) =>
  new AppActor(ports, hooks, traceOwner, runtime.stateServices, actorEnv))
const {probe:p} = createPreview({runtime, HostOperationFailure, HostEffectsBridge})
p.vbc2 = compiled.vbc2
p.previewOnly = false
p.appForeground = true
p.onBackHandlerChanged = value => backSignals.push(value)
const cancel = p.cancelField.bind(p)
p.cancelField = node => { cancelled.push(node); cancel(node) }
function fire(id) {
  const timer = timers.get(tickerKey(id))
  assert(timer, `AppActor did not schedule ${id}`)
  now += timer.interval
  timer.callback()
}
async function settle() {
  for (let i = 0; i < 40; i++) {
    const operations = p.operations
    await operations; await runtime.whenIdle(); await new Promise(resolve => setImmediate(resolve))
    if (operations === p.operations && p.inFlight === null && !p.postDrain && p.posts.length === 0 && p.fieldActions.length === 0) {
      assert.equal(p.error, ''); return
    }
  }
  assert.fail('preview work did not settle')
}
async function state() { return V.decodeRuntimeValue(JSON.parse(await runtime.requestSnapshot(p.handle))) }
async function apply(name, value = 0) { p.dispatchFieldAction(name, number(value)); await settle() }
function pendingNavigationEdit() {
  const node = p.liveRoot.children[0].children[0]
  p.changeField(node, node.fieldGeneration, node.value + '!', false)
}
;(async () => {
  try {
    p.aboutToAppear(); await settle(); assert(p.handle)
    const boundary = p.liveRoot.children[0], field = boundary.children[0], button = boundary.children[1]
    assert.equal(boundary.screenId, 'a'); field.touched = true; field.typed = 'unsaved'
    p.fieldController(field, field.fieldGeneration)
    const detached = L.cloneLiveTree(p.liveRoot)
    assert.equal(detached.children[0].screenId, 'a')
    const detachedField = detached.children[0].children[0]
    const cloneVm = new V.VirtualMachine(V.deserializeVbc2(compiled.vbc2), new (loadVera('VeraUi').UiHostEnvironment)())
    const cloneNext = loadVera('VeraUi').decodeVeraUi(cloneVm.execute('view', [cloneVm.execute('init')]))[0]
    L.reconcile(detached, cloneNext)
    assert.equal(detached.children[0].children[0], detachedField, 'clone/reconcile does not spuriously replace same-screen controls')
    const queued = p.captureFieldAction(button.action, number(0), true, button)
    assert(p.fieldActionCurrent(queued))
    await apply('increment')
    assert.equal(p.liveRoot.children[0].children[0], field, 'same-screen update keeps native field identity')
    assert.equal(field.touched, true); assert.equal(p.fieldInputs.size, 1)
    // Keep a composition draft pending so navigation tears it down rather than flushing it.
    p.changeField(field, field.fieldGeneration, 'unsaved', true)
    const surface = new L.LiveNode(); surface.kind = 'surface'; boundary.children.push(surface)
    p.surfaces.set(surface, {}); p.surfaceInputs.set(surface, new Map([[0, {}]]))
    const admission = runtime.postInput(p.handle, p.inputEvent(p.captureFieldAction('go', number(0))))
    assert.equal(admission.status, 'ACCEPTED'); await settle()
    assert.equal(p.surfaces.has(surface), false); assert.equal(p.surfaceInputs.has(surface), false)
    assert.equal(p.liveRoot.children[0], boundary, 'boundary itself stays observed')
    assert.notEqual(boundary.children[0], field, 'same-position same-value same-handler fields are replaced across screens')
    assert.equal(boundary.children[0].touched, false); assert.equal(p.fieldInputs.size, 0)
    assert.equal(p.fieldEdits.size, 0); assert(cancelled.includes(field))
    assert.equal(p.isLiveNode(field), false); assert.equal(p.fieldActionCurrent(queued), false)
    assert.equal((await state()).fields.get('count').value, 1, 'switch preserves shared state')
    assert.deepEqual(backSignals, [true]); assert.equal(p.backHandlerAction, 'back')
    assert.deepEqual(stopped, ['["a","clock"]', '["a","slow-clock"]'])
    assert.deepEqual(started, ['["a","clock"]', '["a","slow-clock"]', 'global-clock', 'global-slow-clock',
      '["b","clock"]', '["b","slow-clock"]'])
    await apply('back')
    assert.equal(p.backHandlerAction, ''); assert.deepEqual(backSignals, [true, false])
    assert.equal(p.fieldActionCurrent(queued), false, 'returning never resurrects stale controls')
    const record = runtime.registry.get(p.handle.appId), tickers = record.actor.tickers.running
    const slowId = '["a","slow-clock"]', slowTicker = tickers.get(slowId).ticker
    await apply('increment')
    assert.equal(tickers.get(slowId).ticker, slowTicker, 'ordinary redraw retains timer lifetime')
    assert(slowTicker.isCurrent())
    const before = (await state()).fields.get('count').value
    pendingNavigationEdit(); fire(slowId)
    assert(record.mailbox.snapshot().some(entry => entry.kind === 'TICK_FIRING' && entry.tickerFiring?.ticker === slowTicker && entry.key === slowId),
      'actor timer enqueues a firing for the preview subscriber')
    await settle()
    assert.equal((await state()).fields.get('screen').value, 'b')
    assert.equal((await state()).fields.get('count').value, before, 'outgoing tick cannot dispatch after a field navigates')
    assert.equal(p.fieldActions.length, 0)
    await apply('back')
    assert.equal(slowTicker.isCurrent(), false, 'same ticker ID starts a new lifetime')
    assert(tickers.get(slowId).ticker.isCurrent())
    pendingNavigationEdit(); p.dispatchFieldAction('tick', number(0)); await settle()
    assert.equal((await state()).fields.get('screen').value, 'b')
    assert.equal((await state()).fields.get('count').value, before + 1, 'application callback survives screen navigation')
    await apply('back')
    const globalSlowId = 'global-slow-clock', globalSlowTicker = tickers.get(globalSlowId).ticker
    pendingNavigationEdit(); fire(globalSlowId); await settle()
    assert.equal((await state()).fields.get('screen').value, 'b')
    assert.equal(tickers.get(globalSlowId).ticker, globalSlowTicker)
    assert.equal((await state()).fields.get('count').value, before + 2, 'application ticker survives screen navigation')
    await apply('back')
    const fastId = '["a","clock"]', fastTicker = tickers.get(fastId).ticker, oldCallback = timers.get(tickerKey(fastId)).callback
    const beforeFast = (await state()).fields.get('count').value
    async function queueFastTick(id, ticker) {
      const navigation = runtime.postInput(p.handle, p.inputEvent(p.captureFieldAction('go', number(0))))
      assert.equal(navigation.status, 'ACCEPTED')
      fire(id)
      const firings = record.mailbox.snapshot().filter(entry => entry.kind === 'HOT_TICK')
      assert.equal(firings.length, 1, 'host queues the hot tick behind navigation')
      assert.equal(firings[0].tickerFiring?.ticker, ticker)
      assert.equal(firings[0].key, id)
      await settle()
      assert.equal((await state()).fields.get('screen').value, 'b')
      assert.equal(p.posts.length, 0, 'hot ticks do not enter the preview post queue')
    }
    await queueFastTick(fastId, fastTicker)
    assert.equal((await state()).fields.get('count').value, beforeFast, 'queued fast tick is dropped after screen exit')
    await apply('back')
    assert.equal(fastTicker.isCurrent(), false, 'return starts a new ticker lifetime')
    assert(tickers.get(fastId).ticker.isCurrent())
    now += fastTicker.interval; oldCallback()
    assert.equal(record.mailbox.length, 0, 'an old callback does not enqueue a firing for a new lifetime')
    await settle()
    assert.equal((await state()).fields.get('count').value, beforeFast, 'old interval callback cannot revive on return')
    const globalFastId = 'global-clock', globalFastTicker = tickers.get(globalFastId).ticker
    await queueFastTick(globalFastId, globalFastTicker)
    assert.equal(tickers.get(globalFastId).ticker, globalFastTicker)
    assert.equal((await state()).fields.get('count').value, beforeFast + 1, 'global fast tick survives navigation')
    assert.match(renderer, /ForEach\(\[node.screenId\]/)
    assert.match(renderer, /rootScroller.scrollTo\(\{ xOffset: 0, yOffset: 0 \}\)/)
    assert.equal(loadVera('VeraSmoke').smokeRun(compiled), '')
    console.log('multiscreen-check: actor-backed shared state, native identity, stale controls/tickers, surface teardown and callbacks: ok')
  } finally {
    try { p.aboutToDisappear(); await settle() }
    finally { await runtime.dispose() }
  }
})().catch(error => { console.error(error); process.exitCode = 1 })
