#!/usr/bin/env node
// Ticker eligibility, two UI leases on one actor, and the pending-edits gate across a program replacement.
// Runs the real InProcessHost, AppActor and compiler with stubbed platform kits. Needs the `typescript` package.
'use strict'
const fs = require('fs'), path = require('path'), assert = require('assert'), crypto = require('crypto')
const ts = process.env.VERA_TYPESCRIPT_PATH ? require(process.env.VERA_TYPESCRIPT_PATH) : require('typescript')
const root = path.join(process.env.VERA_ROOT || path.resolve(__dirname, '../..'), 'entry/src/main/ets')

const anything = () => new Proxy(function () {}, {
  get: (target, key) => key === 'then' ? undefined : key === Symbol.toPrimitive ? () => 0 :
    key === 'getUptime' ? () => Date.now() : key === 'prototype' ? target.prototype : anything(),
  apply: () => anything(), construct: () => anything()
})
const decode = bytes => new TextDecoder().decode(bytes)
const util = {
  TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } },
  TextDecoder: { create: () => ({ decodeToString: decode, decodeWithStream: decode }) }
}
const cryptoFramework = { createMd: () => {
  const hash = crypto.createHash('sha256')
  return { updateSync: blob => hash.update(blob.data), digestSync: () => ({ data: new Uint8Array(hash.digest()) }) }
} }
const kit = name => new Proxy({}, { get: (_, key) =>
  key === 'util' || (key === 'default' && name.endsWith('.util')) ? util :
    key === 'cryptoFramework' ? cryptoFramework : anything() })

const modules = new Map()
globalThis.Sendable = target => target
function load(file) {
  if (modules.has(file)) { return modules.get(file).exports }
  const module = { exports: {} }
  modules.set(file, module)
  const source = fs.readFileSync(file, 'utf8').replace(/^@Concurrent\s*$/gm, '')
  const code = ts.transpileModule(source, { fileName: file + '.ts', compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, experimentalDecorators: true,
    useDefineForClassFields: false, esModuleInterop: true } }).outputText
  const require_ = spec => spec.startsWith('.') && !spec.endsWith('.so') ?
    load(path.resolve(path.dirname(file), spec) + '.ets') : kit(spec)
  new Function('require', 'module', 'exports', code)(require_, module, module.exports)
  return module.exports
}
const from = name => load(path.join(root, name + '.ets'))
const { InProcessHost } = from('runtime/InProcessHost')
const { AppActor } = from('runtime/AppActor')
const { ProjectStoreStateServices } = from('runtime/ProjectStoreStateServices')
const { VirtualActorEnv } = from('runtime/shared/ActorEnv')
const { StageTrace } = from('runtime/trace/StageTrace')
const { compileVeraSource } = from('vera/VeraCompiler')

const source = `import * as ui from "std/ui"
class AppState { n: number; }
function init(): AppState { return {n: 0}; }
function onFast(state: AppState, ms: number): AppState { return {n: state.n + 1}; }
function onSlow(state: AppState, ms: number): AppState { return {n: state.n + 1}; }
function view(state: AppState): ui.View {
  return ui.Screen("main", [ui.Ticker("default", "f", 100, true, "onFast"),
    ui.Ticker("default", "s", 1000, true, "onSlow")]);
}
`
function compileProgram(source, name, stamp) {
  const { vbc2 } = compileVeraSource(source, name)
  return { vbc2, stamp, programHash: 'sha256:' + require('node:crypto').createHash('sha256').update(vbc2).digest('hex') }
}
const program = compileProgram(source, 'a.vera', 'a')
const changed = compileProgram(source.replace('{n: 0}', '{n: 1}'), 'b.vera', 'b')
const options = { mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: '' }
const traces = []
StageTrace.emit = (_owner, event, fields) => {
  if (event.startsWith('TICK')) { traces.push({ event: event, fields: fields || {} }) }
}

function setup(withTickerDue = true) {
  const clock = { now: 1000 }, envs = [], services = new ProjectStoreStateServices()
  const host = new InProcessHost(() => clock.now, (ports, hooks, owner) => {
    const env = new VirtualActorEnv(clock.now)
    envs.push(env)
    return new AppActor(ports, hooks, owner, services, env)
  }, () => {})
  const t = { host, current: null }
  t.subscriber = { onViewFrame() {}, onError(kind, message) { throw new Error(kind + ': ' + message) },
    onStateSnapshot() {}, onStateSaved() {}, onEffectRequest() {}, onActorHandle(h) { t.current = h },
    flushPendingInputFor() {}, onMailboxWritable() {} }
  if (withTickerDue) {
    t.subscriber.onTickerDue = due => Promise.resolve().then(() =>
      host.completeTickerFlush(t.current, due.tickRequestId))
  }
  t.run = async ms => {
    for (let i = 0; i < ms; i += 50) {
      clock.now += 50
      envs.forEach(env => env.advance(50))
      await new Promise(resolve => setTimeout(resolve, 1))
      await new Promise(resolve => setTimeout(resolve, 1))
    }
  }
  // Delivered ticks of one class in the next ms.
  t.ticks = async (ms, kind) => {
    traces.length = 0
    await t.run(ms)
    return traces.filter(x => x.event === 'TICK_DELIVERED' && (!kind || x.fields.class === kind)).length
  }
  t.open = appId => host.acquire(appId, program, options, t.subscriber)
  t.record = () => Array.from(host.records.values()).find(r => r.appId === t.current.appId)
  return t
}
async function twoLeases() {
  const t = setup()
  const older = await t.open('preview:two')
  const newer = await t.open(older.appId)
  t.current = newer
  await t.run(100)
  return { t, older, newer }
}

const cases = {
  async 'a subscriber without onTickerDue gets no tickers'() {
    const t = setup(false)
    t.current = await t.open('preview:bare')
    traces.length = 0
    await t.run(2000)
    assert.strictEqual(traces.length, 0)
  },
  async 'slow ticks complete with the newer handle'() {
    const { t } = await twoLeases()
    assert(await t.ticks(2500, 'slow') > 0)
  },
  async 'pause, composition and stop count from the newer lease'() {
    const { t, newer } = await twoLeases()
    t.host.pause(newer, 'BACKGROUND')
    assert.strictEqual(await t.ticks(1000), 0, 'paused')
    t.host.resume(newer)
    assert(await t.ticks(1000) > 0, 'resumed')
    t.host.notifyComposition(newer, true)
    assert.strictEqual(await t.ticks(1000), 0, 'composing')
    t.host.notifyComposition(newer, false)
    t.host.stopTickers(newer)
    assert.strictEqual(await t.ticks(1000), 0, 'stopped')
    t.host.requestView(newer)
    assert(await t.ticks(1000) > 0, 'rebuilt by the view')
  },
  async 'a held stop waits for every lease'() {
    const { t, older, newer } = await twoLeases()
    t.host.stopTickers(newer, true)
    assert(await t.ticks(1000) > 0, 'the other lease still wants them')
    t.host.stopTickers(older, true)
    t.host.requestView(newer)
    assert.strictEqual(await t.ticks(1000), 0)
  },
  async 'a held lease stays held after the other is released'() {
    const { t, older, newer } = await twoLeases()
    t.host.stopTickers(newer, true)
    await t.host.release(older)
    t.host.requestView(newer)
    assert.strictEqual(await t.ticks(1000), 0)
  },
  async 'replacement keeps the pending-edits report until the next one'() {
    const t = setup()
    t.current = await t.open('preview:replace')
    t.host.notifyEdits(t.current, { uncommitted: true, pending: true })
    t.current = await t.host.replaceProgram(t.current, changed, options)
    assert.strictEqual(t.host.editsPending(t.record()), true, 'save gate')
    assert.strictEqual(await t.ticks(500, 'fast'), 0, 'tick gate')
    t.host.notifyEdits(t.current, { uncommitted: false, pending: false })
    assert.strictEqual(t.host.editsPending(t.record()), false)
    assert(await t.ticks(500, 'fast') > 0)
  }
}
;(async () => {
  let failed = 0
  for (const [name, run] of Object.entries(cases)) {
    try { await run(); console.log('ok   ' + name) }
    catch (e) { failed++; console.log('FAIL ' + name + ': ' + String(e.message).split('\n')[0].slice(0, 120)) }
  }
  console.log(failed === 0 ? 'ticker-lease-check: ok' : 'ticker-lease-check: ' + failed + ' failed')
  process.exit(failed === 0 ? 0 : 1)
})()
