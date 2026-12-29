import { UIAbility, Want, AbilityConstant, contextConstant } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { AppNavigationSession, AppRouteParams } from '../vera/AppNavigation'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { refreshForms, reconcileProject, removeWidgetState, configureCardRefreshCommittedReader, flushCardRefreshes,
  BACKGROUND_FLUSH_MS, sweepWidgetSnapshots, resolveAppRefreshTarget, configureCardRefreshAppBarrier,
  appRefreshCovers } from '../vera/FormUpdater'
import type { WidgetActionTarget } from '../vera/FormUpdater'
import { store } from '../vera/ProjectStore'
import { formBindings } from '../vera/FormBindings'
import { settings } from '../vera/SettingsStore'
import { localJev } from '../vera/harness/model/decision/LocalJev'
import { AbilityContext, requestCalendarPermissions, requestMicrophonePermission } from '../vera/VeraPermissions'
import { runProbe } from '../vera/IntentProbe'
import { runSdkProbe, requestSdkSearch } from '../vera/VeraSdkProbe'
import { requestBenchmark, runVmSafetyBenchmark } from '../vera/VeraSearchBenchmark'
import { requestSdkEval } from '../vera/VeraSdkEval'
import { setComposeEnabled, setComposePlanEnabled, setCustomSectionsEnabled } from '../vera/VeraCompose'
import { setWholeScreenEnabled } from '../vera/agent/VeraBuildRoute'
import { setSurfaceRouteEnabled } from '../vera/agent/AgentSurface'
import { setRefineEditEnabled } from '../vera/agent/AgentSectionEdit'
import { setAlignEnabled, setAlignWide } from '../vera/agent/AgentAlign'
import { loadCatalogFile } from '../vera/VeraCatalogFile'
import { startPowerKeyProbe } from '../vera/PowerKeyProbe'
import { compileVeraSource } from '../vera/VeraCompiler'
import { util } from '@kit.ArkTS'
import { enableTemplateSelect, disableTemplateSelect } from '../vera/VeraTemplateSelectFlag'
import { setFloorGainOverride } from '../vera/VeraLook3D'
import { startedByApp, presentDevParameters, describeCaller } from '../components/LaunchTrust'
import { StageTrace, StateLifecycleDiag } from '../runtime/trace/StageTrace'
import { InProcessHost } from '../runtime/InProcessHost'
import { WorkerSlot } from '../runtime/WorkerSlot'
import { WorkerHost } from '../runtime/WorkerHost'
import type { WorkerHostTransport } from '../runtime/WorkerHost'
import { MAILBOX_INPUT_SLOTS, WORKER_IDLE_GRACE_MS } from '../runtime/HostPolicy'
import type { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest, InputEvent, ProgramRef,
  RevisionedEffectRequest, StateSnapshotEnvelope, UiFrame, WorkerRuntimeFlags } from '../runtime/shared/Messages'
import type { FrameEnvelope as WorkerFrameEnvelope } from '../runtime/shared/FrameCodec'
import type { GfxOp } from '../vera/VeraGfx'
import type { VeraUiNode } from '../vera/VeraUi'
import { veraFrameLayoutProbe } from '../components/VeraPreview'
import { programHashOf } from '../runtime/WidgetFrameDigest'
import { widgetBackground, WidgetBackgroundGrant, BackgroundEvent, BackgroundOutcome } from '../runtime/WidgetBackground'
import { localModelRuntime } from '../vera/harness/model/local/LocalModel'
import { localModelConfig } from '../vera/harness/model/local/LocalModelConfig'
import { runCodewriterBenchmarksDevice } from '../vera/benchmarks/DeviceBenchmarkAdapter'
import { registerWidgetActionCall } from '../vera/WidgetActionCall'

const DOMAIN = 0x0000

class WorkerProbeTransport implements WorkerHostTransport {
  private readonly slot: WorkerSlot
  private holdFirstAck: boolean
  private heldAck: Object | null = null

  constructor(slot: WorkerSlot, holdFirstAck: boolean = false) {
    this.slot = slot
    this.holdFirstAck = holdFirstAck
  }

  whenReady(): Promise<void> { return this.slot.whenReady() }
  post(message: Object): boolean {
    if (this.holdFirstAck && (message as Record<string, Object>)['type'] === 'FRAME_ACK') {
      if (this.heldAck !== null) { return false }
      this.heldAck = message
      return true
    }
    return this.slot.post(message)
  }

  releaseFirstAck(): boolean {
    const ack = this.heldAck
    this.heldAck = null
    this.holdFirstAck = false
    return ack !== null && this.slot.post(ack)
  }
  setActorCount(count: number): void { this.slot.setActorCount(count) }
  terminate(): void { this.slot.terminate() }
  fault(reason: string): void { this.slot.faultCurrent(reason) }
}

class WorkerProbeSubscriber implements AppSubscriber {
  private readonly frame: (frame: UiFrame) => void
  private readonly fail: (reason: string) => void
  private readonly writable: () => void
  private readonly acceptError: (kind: string, message: string, inputSeq?: number) => boolean

  constructor(frame: (frame: UiFrame) => void, fail: (reason: string) => void, writable: () => void,
      acceptError: (kind: string, message: string, inputSeq?: number) => boolean = (): boolean => false) {
    this.frame = frame
    this.fail = fail
    this.writable = writable
    this.acceptError = acceptError
  }

  onViewFrame(frame: UiFrame): void { this.frame(frame) }
  onError(kind: string, message: string, inputSeq?: number): void {
    if (!this.acceptError(kind, message, inputSeq)) { this.fail(kind + ': ' + message) }
  }
  onStateSnapshot(_encoded: string, _snapshot?: StateSnapshotEnvelope): void {}
  onStateSaved(_projectId: string): void { this.fail('unexpected durable save') }
  onEffectRequest(_effect: RevisionedEffectRequest): void { this.fail('unexpected effect') }
  flushPendingInputFor(_appId: string): void {}
  onMailboxWritable(): void { this.writable() }
}

const WORKER_PERF_COUNT = 120
const WORKER_PERF_TARGET_HZ = 60
const WORKER_GFX_FALLBACK_HZ = 30
const WORKER_PERF_TAG = 'VERA-WORKER-PERF'
let workerProbeStarts = 0

interface WorkerPerfGfx {
  nodeId: number
  surfaceRevision: number
  ops: GfxOp[]
}

class WorkerPerfFrame {
  readonly frame: UiFrame
  readonly subscriberAt: number = Date.now()
  readonly subscriberUptime: number = StateLifecycleDiag.now()
  readonly raw: WorkerFrameEnvelope | null
  readonly wireAt: number

  constructor(frame: UiFrame, raw: WorkerFrameEnvelope | null, wireAt: number) {
    this.frame = frame
    this.raw = raw
    this.wireAt = wireAt
  }
}

function workerPerfProgram(gfx: boolean, layout: boolean = false): ProgramRef {
  const stamp = (gfx ? 'worker-perf-gfx' : 'worker-perf-plain') + (layout ? '-layout' : '')
  const spacerInit = layout ? 'let spacerStyle: string = "small"; if (state.n % 2 === 1) { spacerStyle = "large"; }' : ''
  const spacer = layout ? ', ui.Spacer(spacerStyle)' : ''
  const drawing = gfx ? `
function draw(state: AppState): gfx.Shape[] {
  let shapes: gfx.Shape[] = [gfx.rect(0, 0, 360, 640, "#121832")];
  let i: number = 0;
  while (i < 24) {
    let x: number = (i * 47 + state.n) % 360;
    let y: number = (i * 83 + state.n * 2) % 640;
    shapes.push(gfx.circle(x, y, 2 + i % 3, "#ffffff55"));
    i = i + 1;
  }
  let marker: gfx.Shape[] = [gfx.polygon([0, -16, 8, 0, 0, 16, -8, 0], "#ffd54a"),
    gfx.arc(0, 0, 24, 0, 270, 3, "#ffe082")];
  shapes.push(gfx.group(180, 320, state.n * 3, 1, 1, marker));
  shapes.push(gfx.roundRect(24 + state.n, 572, 100, 28, 12, "accent"));
  shapes.push(gfx.text(20, 34, 22, "left", "white", "Étoiles " + ui.numberToString(state.n), true));
  return shapes;
}` : ''
  const vbc2 = compileVeraSource(`
import * as ui from "std/ui"
${gfx ? 'import * as gfx from "std/gfx"' : ''}
@jsonable class AppState { n: number; }
function init(): AppState { return {n: 0}; }
function tap(state: AppState, value: number): AppState {
  state.n = state.n + value;
  return state;
}
function view(state: AppState): ui.View {
  ${spacerInit}
  return ui.Column("default", [ui.Text("body", "Étoiles " + ui.numberToString(state.n))${
    gfx ? ', ui.Surface("default", 360, 640, "draw", "", "")' : ''}${spacer}]);
}
${drawing}`, stamp).vbc2
  return { vbc2, stamp, programHash: programHashOf(vbc2) }
}

class WorkerPerfBatch {
  readonly subscriber: AppSubscriber
  readonly appId: string
  private readonly worker: boolean
  private readonly gfx: boolean
  private readonly fail: (reason: string) => void
  private readonly encoder: util.TextEncoder = new util.TextEncoder()
  private readonly layout: boolean
  private readonly targetHz: number
  private lastLayoutAt: number = 0
  private localDraw: ((handle: ActorHandle, draws: DrawRequest[]) => AdmissionResult) | null = null
  private localDraws: DrawRequest[] = []
  private localHandle: ActorHandle | null = null
  private localGfx: UiFrame | null = null
  private localDrawRequested: boolean = false
  private surfaceRevision: number = 0
  private postedUptime: number = 0
  private layoutSeq: number = -1
  private layoutDone: (() => void) | null = null
  private readonly samples: Map<string, number[]> = new Map<string, number[]>()
  private raw: WorkerFrameEnvelope | null = null
  private wireAt: number = 0
  private initial: WorkerPerfFrame | null = null
  private delivered: WorkerPerfFrame | null = null
  private inputSeq: number = 0
  private postedAt: number = 0
  private lastPostAt: number = 0
  private matched: number = 0
  private timer: number = -1
  private stopped: boolean = false
  private resolveBatch: (() => void) | null = null
  private rejectBatch: ((error: Error) => void) | null = null

  constructor(appId: string, worker: boolean, gfx: boolean, fail: (reason: string) => void, layout: boolean = false,
      targetHz: number = WORKER_PERF_TARGET_HZ) {
    this.layout = layout
    this.targetHz = targetHz
    this.appId = appId
    this.worker = worker
    this.gfx = gfx
    this.fail = fail
    this.subscriber = new WorkerProbeSubscriber((frame: UiFrame): void => this.receive(frame), fail, (): void => {})
  }

  capture(message: Object, wireAt: number): void {
    if (message === null || typeof message !== 'object') { return }
    const raw = message as WorkerFrameEnvelope
    if (raw.type !== 'FRAME' || raw.appId !== this.appId) { return }
    this.raw = raw
    this.wireAt = wireAt
  }

  private receive(frame: UiFrame): void {
    if (this.stopped) { return }
    const received = new WorkerPerfFrame(frame, this.raw, this.wireAt)
    this.raw = null
    const expectedApp = this.initial?.frame.appId ?? (this.worker ? this.appId : frame.appId)
    if (frame.appId !== expectedApp || frame.runtimeMode !== 'LIVE_EPHEMERAL') {
      this.fail('unexpected subscriber frame identity')
    } else if (this.initial === null && frame.appliedSeq === 0) {
      this.initial = received
    } else if (this.postedAt === 0) {
      this.fail('unexpected frame for appliedSeq=' + frame.appliedSeq.toString())
    } else if (this.localDraw !== null && frame.view === null && frame.gfx.length > 0) {
      if (this.localGfx !== null) { this.fail('duplicate baseline draw'); return }
      this.localGfx = frame
      this.match()
    } else if (this.delivered !== null) {
      this.fail('duplicate view frame for appliedSeq=' + frame.appliedSeq.toString())
    } else {
      this.delivered = received
      if (!this.worker) { this.match() }
    }
  }

  afterReceive(): void {
    this.raw = null
    this.match()
  }

  firstFrameAt(handle: ActorHandle): number {
    const initial = this.initial
    if (initial === null || initial.frame.appId !== handle.appId || initial.frame.vmGeneration !== handle.vmGeneration ||
        initial.frame.frameSeq !== 1 || !this.validView(initial.frame, 0)) {
      throw new Error('missing or invalid initial frame: ' + this.appId)
    }
    return initial.subscriberAt
  }

  async prepareLayout(): Promise<number> {
    if (!this.layout) { return 0 }
    const initial = this.initial!.frame
    const started = StateLifecycleDiag.now()
    await new Promise<void>((resolve, reject): void => {
      this.rejectBatch = (error: Error): void => { reject(error) }
      this.waitLayout(0, (): void => { resolve() })
      veraFrameLayoutProbe.apply!(initial, true)
    })
    this.rejectBatch = null
    const elapsed = StateLifecycleDiag.elapsed(started)
    if (this.gfx) {
      for (let attempt = 0; attempt < 120 && !this.stopped && !veraFrameLayoutProbe.activeSurface?.(); attempt++) {
        await new Promise<void>((resolve): void => { setTimeout((): void => { resolve() }, 16) })
      }
      if (!veraFrameLayoutProbe.activeSurface?.()) { throw new Error('Probe canvas not ready') }
    }
    return elapsed
  }

  private waitLayout(seq: number, done: () => void): void {
    this.layoutSeq = seq
    this.layoutDone = done
    veraFrameLayoutProbe.onLayout = (observed: number): void => {
      if (this.stopped || observed !== this.layoutSeq) { return }
      const finish = this.layoutDone
      this.layoutSeq = -1
      this.layoutDone = null
      veraFrameLayoutProbe.onLayout = null
      finish?.()
    }
  }

  run(handle: ActorHandle, post: (handle: ActorHandle, input: InputEvent) => AdmissionResult,
      draw: ((handle: ActorHandle, draws: DrawRequest[]) => AdmissionResult) | null = null): Promise<void> {
    const draws: DrawRequest[] = []
    if (this.gfx) {
      const root = this.initial?.frame.view as VeraUiNode | null
      const surface = root?.children[1]
      if (surface === undefined || surface.kind !== 'surface' || surface.id <= 0 || surface.label !== 'draw') {
        throw new Error('missing benchmark Surface')
      }
      const surfaceRevision = this.layout ? (veraFrameLayoutProbe.activeSurface?.() ?? 0) : 1
      if (surfaceRevision === 0) { throw new Error('Probe canvas not ready') }
      this.surfaceRevision = surfaceRevision
      draws.push({ nodeId: surface.id, entry: surface.label, surfaceRevision })
    }
    this.localHandle = handle
    this.localDraw = draw
    this.localDraws = draws
    const input: InputEvent = { appId: handle.appId, vmGeneration: handle.vmGeneration, kind: 'HANDLER', action: 'tap',
      payload: { kind: 'NUMBER', num: 1, str: '', bool: false, phase: '', id: 0, x: 0, y: 0 },
      persist: false, draws: draw === null ? draws : [] }
    return new Promise<void>((resolve, reject): void => {
      this.resolveBatch = (): void => { resolve() }
      this.rejectBatch = (error: Error): void => { reject(error) }
      const send = (): void => {
        this.timer = -1
        if (this.stopped) { return }
        try {
          const now = Date.now()
          const uptime = StateLifecycleDiag.now()
          if (this.lastPostAt !== 0) {
            this.add('inputIntervalMs', this.targetHz === WORKER_GFX_FALLBACK_HZ ?
              uptime - this.postedUptime : now - this.lastPostAt)
          }
          this.postedUptime = uptime
          this.postedAt = now
          this.lastPostAt = now
          const admission = post(handle, input)
          if (this.stopped) { return }
          if (admission.status !== 'ACCEPTED' || admission.inputSeq === undefined ||
              admission.inputSeq !== this.matched + 1) {
            this.fail('unexpected input admission: ' + JSON.stringify(admission))
            return
          }
          this.inputSeq = admission.inputSeq
          this.match()
        } catch (error) { this.fail((error as Error).message) }
      }
      this.sendNext = send
      this.timer = setTimeout(send, 0)
    })
  }

  private sendNext: (() => void) | null = null

  private validView(frame: UiFrame, value: number): boolean {
    const view = frame.view as VeraUiNode | null
    return view !== null && view.kind === 'column' && view.children[0]?.text === 'Étoiles ' + value.toString()
  }

  private match(): void {
    const received = this.delivered
    if (received === null || this.inputSeq === 0 || this.stopped) { return }
    const frame = received.frame
    const seq = this.inputSeq
    if (frame.appliedSeq !== seq || frame.vmGeneration !== this.initial?.frame.vmGeneration ||
        !this.validView(frame, this.matched + 1)) {
      this.fail('FRAME does not match HANDLER inputSeq=' + seq.toString())
      return
    }
    if (this.localDraw !== null && !this.localDrawRequested) {
      this.localDrawRequested = true
      const admission = this.localDraw!(this.localHandle!, this.localDraws)
      if (admission.status !== 'ACCEPTED') { this.fail('baseline draw was not admitted') }
      return
    }
    if (this.localDraw !== null && this.localGfx === null) { return }
    const localGfx = this.localGfx
    if (localGfx !== null && (localGfx.appliedSeq !== seq || localGfx.vmGeneration !== frame.vmGeneration ||
        localGfx.frameSeq <= frame.frameSeq)) { this.fail('mismatched baseline draw frame'); return }
    const gfx = localGfx?.gfx ?? frame.gfx
    if (this.gfx) {
      const section = gfx[0] as WorkerPerfGfx | undefined
      const root = frame.view as VeraUiNode
      const text = section?.ops[27]
      if (gfx.length !== 1 || section === undefined || section.nodeId !== root.children[1]?.id ||
          section.surfaceRevision !== this.surfaceRevision || section.ops.length !== 28 || text?.kind !== 'text' ||
          text.text !== 'Étoiles ' + (this.matched + 1).toString()) {
        this.fail('no matching draw ops for inputSeq=' + seq.toString())
        return
      }
      this.add('gfxOps', section.ops.length)
    } else if (frame.gfx.length !== 0) {
      this.fail('unexpected gfx in plain workload')
      return
    }
    if (this.worker && !this.measureWire(received)) { return }
    this.add('inputToSubscriberMs', received.subscriberAt - this.postedAt)
    this.delivered = null
    this.localGfx = null
    this.localDrawRequested = false
    this.inputSeq = 0
    if (!this.layout) { this.advance(); return }
    const renderFrame: UiFrame = { appId: frame.appId, vmGeneration: frame.vmGeneration,
      runtimeMode: frame.runtimeMode, stateRevision: frame.stateRevision, frameSeq: localGfx?.frameSeq ?? frame.frameSeq,
      appliedSeq: frame.appliedSeq, reveal: frame.reveal, view: frame.view, gfx, timing: frame.timing, scenes: frame.scenes }
    const applyAt = StateLifecycleDiag.now()
    this.waitLayout(seq, (): void => {
      const end = StateLifecycleDiag.now()
      this.add('inputToLayoutMs', end - this.postedUptime)
      if (this.targetHz === WORKER_GFX_FALLBACK_HZ) {
        if (this.lastLayoutAt > 0) { this.add('layoutIntervalMs', end - this.lastLayoutAt) }
        this.lastLayoutAt = end
      }
      this.add('subscriberToLayoutMs', end - received.subscriberUptime)
      this.add('applyToLayoutMs', end - applyAt)
      if (this.worker && frame.timing.length === 6) {
        this.add('inputToLayoutLessVmPhasesMs', Math.max(0, end - this.postedUptime -
          frame.timing[0] - frame.timing[1] - frame.timing[2]))
      }
      this.advance()
    })
    veraFrameLayoutProbe.apply!(renderFrame, false)
    this.add('applyMs', StateLifecycleDiag.elapsed(applyAt))
  }

  private advance(): void {
    this.postedAt = 0
    if (++this.matched === WORKER_PERF_COUNT) {
      this.resolveBatch?.()
      this.resolveBatch = null
      this.rejectBatch = null
      this.sendNext = null
    } else if (this.sendNext !== null) {
      const periodMs = 1000 / this.targetHz
      const delay = this.targetHz === WORKER_GFX_FALLBACK_HZ ?
        Math.round(this.matched * periodMs) - Math.round((this.matched - 1) * periodMs) -
          (StateLifecycleDiag.now() - this.postedUptime) : periodMs - (Date.now() - this.lastPostAt)
      this.timer = setTimeout(this.sendNext!, Math.max(0, Math.round(delay)))
    }
  }

  private measureWire(received: WorkerPerfFrame): boolean {
    const raw = received.raw
    const frame = received.frame
    if (raw === null || raw.frameSeq !== frame.frameSeq || raw.appliedSeq !== frame.appliedSeq ||
        raw.vmGeneration !== frame.vmGeneration) {
      this.fail('missing matching raw Worker FRAME')
      return false
    }
    const viewBytes = this.encoder.encodeInto(raw.payload).byteLength
    const gfxBytes = raw.gfx === '' ? 0 : this.encoder.encodeInto(raw.gfx).byteLength
    this.add('viewBytes', viewBytes)
    this.add('gfxBytes', gfxBytes)
    this.add('viewPlusGfxBytes', viewBytes + gfxBytes)
    this.add('wireArrivalToSubscriberMs', received.subscriberAt - received.wireAt)
    const timing = frame.timing
    if (timing.length === 6 && timing.every((value: number): boolean => Number.isFinite(value) && value >= 0)) {
      this.add('handlerMs', timing[0])
      this.add('drawMs', timing[1])
      this.add('viewMs', timing[2])
      this.add('encodeMs', timing[5])
      if (this.postedAt <= timing[3] && timing[3] <= timing[4] && timing[4] <= received.wireAt) {
        this.add('inputToWorkerTurnMs', timing[3] - this.postedAt)
        this.add('workerTurnToSendMs', timing[4] - timing[3])
        this.add('workerSendToWireArrivalMs', received.wireAt - timing[4])
      }
    }
    return true
  }

  private add(name: string, value: number): void {
    if (!Number.isFinite(value) || value < 0) { return }
    let values = this.samples.get(name)
    if (values === undefined) { values = []; this.samples.set(name, values) }
    values.push(value)
  }

  report(runId: string, label: string): void {
    const names = ['inputIntervalMs', 'inputToSubscriberMs']
    if (this.layout) {
      names.push('inputToLayoutMs', 'subscriberToLayoutMs', 'applyToLayoutMs', 'applyMs')
      if (this.targetHz === WORKER_GFX_FALLBACK_HZ) { names.push('layoutIntervalMs') }
      if (this.worker) { names.push('inputToLayoutLessVmPhasesMs') }
    }
    if (this.worker) {
      names.push('viewBytes', 'gfxBytes', 'viewPlusGfxBytes', 'wireArrivalToSubscriberMs',
        'handlerMs', 'drawMs', 'viewMs', 'encodeMs', 'inputToWorkerTurnMs', 'workerTurnToSendMs',
        'workerSendToWireArrivalMs')
    }
    if (this.gfx) { names.push('gfxOps') }
    for (const name of names) {
      const values = this.samples.get(name) ?? []
      values.sort((a: number, b: number): number => a - b)
      const n = values.length
      hilog.info(DOMAIN, WORKER_PERF_TAG, '%{public}s', JSON.stringify({ runId, event: 'sample', batch: label,
        metric: name, matched: this.matched, n, p50: n === 0 ? null : values[Math.ceil(n * 0.5) - 1],
        p95: n === 0 ? null : values[Math.ceil(n * 0.95) - 1] }))
    }
    if (this.layout && this.targetHz === WORKER_GFX_FALLBACK_HZ) {
      const budgetMs = 1000 / this.targetHz
      const layout = this.samples.get('inputToLayoutMs') ?? []
      const residual = this.samples.get('inputToLayoutLessVmPhasesMs') ?? []
      const intervals = this.samples.get('layoutIntervalMs') ?? []
      const elapsedMs = intervals.reduce((sum: number, interval: number): number => sum + interval, 0)
      hilog.info(DOMAIN, WORKER_PERF_TAG, '%{public}s', JSON.stringify({ runId, event: 'cadence', batch: label,
        targetHz: this.targetHz, budgetMs, matched: this.matched, layoutSamples: layout.length,
        layoutOverBudget: layout.filter((ms: number): boolean => ms > budgetMs).length,
        residualSamples: residual.length, residualOverBudget: residual.filter((ms: number): boolean => ms > budgetMs).length,
        matchedLayoutHz: elapsedMs > 0 ? 1000 * intervals.length / elapsedMs : null }))
    }
  }

  cancel(reason: string): void {
    this.stopped = true
    this.layoutDone = null
    if (this.layout) { veraFrameLayoutProbe.onLayout = null }
    if (this.timer !== -1) { clearTimeout(this.timer); this.timer = -1 }
    this.sendNext = null
    this.rejectBatch?.(new Error(reason))
    this.rejectBatch = null
    this.resolveBatch = null
  }
}

class LaunchRoute {
  kind: string = 'home'
  projectId: string = ''
  revision: number = 0
  /** kind 'proof': the compiled program to show. */
  vbc2: string = ''
}

export default class EntryAbility extends UIAbility {
  private pendingRoute: LaunchRoute | null = null
  private lastDestination: LaunchRoute | null = null
  private launchRevision: number = 0
  private contentReady: boolean = false
  private windowStageGeneration: number = 0
  private activeWindowStage: window.WindowStage | null = null
  private routeDrainGeneration: number = -1
  private navigationSession: AppNavigationSession | null = null
  private normalLayoutFullScreen: boolean = false
  private diagnosticForegroundCount: number = 0
  private foreground: boolean = false
  private vmSafetyLaunchMode: string = 'normal'
  private vmSafetyBenchmarkActive: boolean = false
  private vmSafetyBenchmarkTimer: number = -1
  private vmSafetyBenchmarkGeneration: number = 0
  private widgetActionCleanup: (() => void) | null = null
  private uiInitialized: boolean = false
  private initialCallBackgroundPending: boolean = false
  private runtimeMaintenanceInitialized: boolean = false
  private workerProbe: WorkerSlot | null = null
  private workerProbeEpoch: number = 0
  private workerProbeTimer: number = -1
  private cancelWorkerPerf: ((reason: string) => void) | null = null

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onCreate')
    const callLaunch = launchParam.launchReason === AbilityConstant.LaunchReason.CALL
    if (!callLaunch && this.vmSafetyLaunchRequested(want)) {
      const runId = this.vmSafetyRunId(want)
      this.vmSafetyLaunchMode = runId.length > 0 ? 'benchmark' : 'ignored'
      if (runId.length > 0) { this.scheduleVmSafetyBenchmark(runId) }
      return
    }
    this.initialCallBackgroundPending = callLaunch
    this.initializeRuntime(!callLaunch)
    if (!callLaunch) {
      this.initializeUi(want)
      this.navigateToProject()
    }
  }

  private initializeRuntime(runMaintenance: boolean): void {
    StateLifecycleDiag.emit('MAIN', 'CREATE')
    try {
      this.context.setOnNewWantSkipScenarios(
        contextConstant.Scenarios.SCENARIO_MOVE_MISSION_TO_FRONT |
        contextConstant.Scenarios.SCENARIO_SHOW_ABILITY |
        contextConstant.Scenarios.SCENARIO_BACK_TO_CALLER_ABILITY_WITH_RESULT
      ).catch((e: Error): void => {
        hilog.error(DOMAIN, 'VERA', 'Configure resume launch handling failed: ' + e.message)
      })
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'Configure resume launch handling failed: ' + (e as Error).message)
    }
    // Widget launches can reach ProjectPage and refreshForms (onForeground) before Index
    // initialises storage. Both must read the real project directory.
    settings.init(this.context.filesDir)
    store.init(this.context.filesDir)
    formBindings.init(this.context.filesDir)
    AbilityContext.value = this.context
    const host = InProcessHost.get()
    configureCardRefreshCommittedReader((appId: string) => host.committedState(appId))
    configureCardRefreshAppBarrier((projectId: string): Promise<void> => host.whenAppRefreshSettled(projectId))
    host.configureAppRefreshCoverage((appId: string): Promise<boolean> => appRefreshCovers(appId))
    this.widgetActionCleanup = registerWidgetActionCall(this.callee, this.context, host)
    store.setWidgetStateRemovedListener(removeWidgetState)
    store.setLiveVersionChanged((projectId: string): void => {
      reconcileProject(projectId).catch((e: Error): void => {
        hilog.error(DOMAIN, 'VERA', 'Live-version widget reconciliation failed: ' + e.message)
      })
    })
    if (runMaintenance) { this.initializeRuntimeMaintenance() }
  }

  /**
   * Card-wide cache sweeping and reconciliation are not prerequisites for a
   * CALL-launched widget action. Defer them until the process receives UI intent.
   */
  private initializeRuntimeMaintenance(): void {
    if (this.runtimeMaintenanceInitialized) { return }
    this.runtimeMaintenanceInitialized = true
    sweepWidgetSnapshots()
  }

  private initializeUi(want?: Want): void {
    if (this.uiInitialized) { return }
    this.uiInitialized = true
    this.initialCallBackgroundPending = false
    loadCatalogFile(this.context.filesDir)
    localModelConfig.load(this.context)
    localModelRuntime.init(this.context.filesDir)
    startPowerKeyProbe()
    if (want !== undefined) {
      this.extractProjectId(want)
      this.extractDevParameters(want)
    }
    if (settings.useLocalSelector()) { localJev.prepare() }
    this.fetchLocalModel()
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onNewWant')
    if (launchParam.launchReason === AbilityConstant.LaunchReason.CALL) { return }
    this.initializeRuntimeMaintenance()
    if (this.vmSafetyLaunchMode !== 'normal' || this.vmSafetyLaunchRequested(want)) {
      const runId = this.vmSafetyRunId(want)
      if (runId.length > 0) {
        if (this.vmSafetyLaunchMode === 'benchmark' && !this.vmSafetyBenchmarkActive) {
          this.scheduleVmSafetyBenchmark(runId)
        } else {
          hilog.info(DOMAIN, 'VERA', 'VERA-P2 %{public}s', JSON.stringify({
            protocol: 2, runId: runId, event: 'end', outcome: 'busy', restartRequired: this.vmSafetyLaunchMode !== 'benchmark'
          }))
        }
      }
      return
    }
    if (!this.uiInitialized) {
      this.initializeUi(want)
    } else {
      this.extractProjectId(want)
      this.extractDevParameters(want)
    }
    this.navigateToProject()
  }

  private vmSafetyLaunchRequested(want: Want): boolean {
    if (startedByApp(want) || want.parameters === null || want.parameters === undefined) { return false }
    return Object.keys(want.parameters).indexOf('veraVmSafetyBenchmark') >= 0
  }

  private vmSafetyRunId(want: Want): string {
    if (!this.vmSafetyLaunchRequested(want)) { return '' }
    const runId = (want.parameters as Record<string, Object>)['veraVmSafetyBenchmark']
    return typeof runId === 'string' && /^[A-Za-z0-9_-]{1,48}$/.test(runId) && runId.trim() === runId ? runId : ''
  }

  private scheduleVmSafetyBenchmark(runId: string): void {
    const generation = ++this.vmSafetyBenchmarkGeneration
    this.vmSafetyBenchmarkActive = true
    this.vmSafetyBenchmarkTimer = setTimeout(async (): Promise<void> => {
      this.vmSafetyBenchmarkTimer = -1
      if (this.vmSafetyLaunchMode !== 'benchmark' || this.vmSafetyBenchmarkGeneration !== generation) { return }
      try {
        store.init(this.context.filesDir)
        await runVmSafetyBenchmark(runId, (): boolean =>
          this.vmSafetyLaunchMode === 'benchmark' && this.vmSafetyBenchmarkGeneration === generation)
      } catch {
        hilog.error(DOMAIN, 'VERA', 'VERA-P2 %{public}s', JSON.stringify({
          protocol: 2, runId: runId, event: 'end', outcome: 'failed'
        }))
      } finally {
        if (this.vmSafetyBenchmarkGeneration === generation) { this.vmSafetyBenchmarkActive = false }
      }
    }, 1500)
  }

  /**
   * The development launch parameters (keys, server address, probes, benchmarks and
   * behaviour flags, all given as `hdc shell aa start ... --ps name value`) are applied
   * only when no app started this ability. The ability is exported, so any app could
   * otherwise set the server the generated bytecode is fetched from, replace the keys,
   * or run a system-API probe with this app's permissions. The ability manager writes
   * the caller's identity into want.parameters and replaces whatever a caller puts
   * there (see LaunchTrust.ets); a native caller such as the shell has none.
   *
   * The navigation parameters (projectId, launchMode, veraRun) are not affected: the
   * launcher, the widget and shortcuts send those.
   */
  private extractDevParameters(want: Want): void {
    const present: string[] = presentDevParameters(want)
    if (startedByApp(want)) {
      if (present.length > 0) {
        hilog.warn(DOMAIN, 'VERA', 'Ignored development launch parameters (' + present.join(', ') +
          ') from an app caller: ' + describeCaller(want))
      }
      return
    }
    if (present.length > 0) {
      hilog.info(DOMAIN, 'VERA', 'Development launch parameters from a native caller: ' + describeCaller(want))
    }

    if (want.parameters === null || want.parameters === undefined) { return }

    if (present.indexOf('veraVmSafetyBenchmark') >= 0) { return }

    this.extractApiKey(want)
    this.extractApiBase(want)
    this.extractApiModel(want)
    this.extractSelectorKey(want)
    this.extractJevProxy(want)
    let localSelector = want.parameters === undefined || want.parameters === null ? undefined :
      (want.parameters as Record<string, Object>)['localJev']
    if (localSelector === '1' || localSelector === '0') {
      settings.setLocalSelector(localSelector === '1')
      if (settings.useLocalSelector()) { localJev.prepare() }
      hilog.info(DOMAIN, 'VERA', 'Local Jev experimental mode: ' + String(settings.useLocalSelector()))
    }
    this.extractLocalModel(want)
    this.extractExaKey(want)
    this.extractReasoningEffort(want)
    this.extractProbe(want)
    this.extractSdkProbe(want)
    this.extractSdkSearchProbe(want)
    this.extractBenchmark(want)
    this.extractSdkEval(want)
    this.extractCompose(want)
    this.extractTemplateSelect(want)
    this.extractProof(want)
    this.extractWorldFloorGain(want)
    this.extractTrace(want)
    this.extractWorkerProbe(want)
    let codewriterRelay = (want.parameters as Record<string, Object>)['codewriterBenchmarks']
    if (typeof codewriterRelay === 'string') {
      runCodewriterBenchmarksDevice(codewriterRelay, this.context.resourceManager).catch((e: Error): void => {
        hilog.error(DOMAIN, 'VERA', 'Codewriter benchmarks launch failed: ' + e.message)
      })
    }
  }

  /**
   * Development only: used to set tracing mode need for data flow debugging
   */
  private extractTrace(want: Want): void {
    const trace = (want.parameters as Record<string, Object>)['stageTrace']
    if (typeof trace !== 'string' || trace.trim().length === 0) { return }
    if (trace === '1' || trace === '0') { StageTrace.configure(trace === '1') }
  }

  private extractWorkerProbe(want: Want): void {
    const requested = (want.parameters as Record<string, Object>)['veraWorkerProbe']
    if (this.workerProbe !== null || this.cancelWorkerPerf !== null) { return }
    if (requested === '3' || requested === '4' || requested === '6') {
      this.runWorkerPerformanceProbe(requested !== '3', requested === '6')
      return
    }
    if (requested === '2') {
      this.runWorkerActorProbe()
      return
    }
    if (requested === '5') {
      this.runWorkerPointerBurstProbe()
      return
    }
    if (requested !== '1') { return }
    const epoch = ++this.workerProbeEpoch
    let ready = false
    let faulted = false
    workerProbeStarts++
    const slot = new WorkerSlot(epoch, epoch, { baseDir: this.context.cacheDir }, {
      onReady: (): void => {
        ready = true
        this.workerProbe?.terminate()
      },
      onTerminated: (code: number): void => {
        this.workerProbe = null
        if (faulted) { return }
        if (ready && code === 0) {
          hilog.info(DOMAIN, 'VERA', 'VERA-WORKER-PROBE PASS: default URL, READY_WORKER, clean onexit')
        } else {
          hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-PROBE FAIL: onexit code=%{public}d', code)
        }
      },
      onFault: (reason: string): void => {
        faulted = true
        hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-PROBE FAIL: %{public}s', reason)
        if (this.workerProbe?.state() === 'TERMINATED') { this.workerProbe = null }
      },
      onStuck: (): void => {
        faulted = true
        hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-PROBE FAIL: no onexit')
      }
    })
    this.workerProbe = slot
  }

  private clearWorkerProbeTimer(): void {
    if (this.workerProbeTimer !== -1) {
      clearTimeout(this.workerProbeTimer)
      this.workerProbeTimer = -1
    }
  }

  private runWorkerActorProbe(): void {
    const epoch = ++this.workerProbeEpoch
    const appId = 'probe:worker-actor'
    const total = MAILBOX_INPUT_SLOTS + 1
    const oversizedInput = total - 1
    let expected = 1
    for (let seq = 1; seq <= total; seq++) { expected = (expected * 31 + seq) % 65521 }
    let vbc2: string
    try {
      vbc2 = compileVeraSource(`
import * as ui from "std/ui"
@jsonable class AppState { n: number; large: boolean; }
function init(): AppState { return {n: 1, large: false}; }
function tap(state: AppState, value: number): AppState {
  state.large = value < 0;
  let increment: number = value;
  if (state.large) { increment = -value; }
  state.n = (state.n * 31 + increment) % 65521;
  return state;
}
function view(state: AppState): ui.View {
  let label: string = "n=" + ui.numberToString(state.n);
  if (state.large) {
    let chunk: string = "0123456789";
    let i: number = 0;
    while (i < 15) {
      chunk = chunk + chunk;
      i = i + 1;
    }
    label = label + chunk;
  }
  return ui.Text("body", label);
}`, appId).vbc2
    } catch (error) {
      hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-ACTOR-PROBE FAIL: compile: %{public}s', (error as Error).message)
      return
    }

    let host: WorkerHost
    let faulted = false
    let stopped = false
    let frames = 0
    let consumed = 0
    let lastCreditAt = 0
    let oversizeSeen = false
    let oversizeDelivered = false
    let unavailableDelivered = false
    let released = false
    let retry: (() => void) | null = null
    const fail = (reason: string): void => {
      if (this.workerProbe !== slot || faulted) { return }
      faulted = true
      retry = null
      this.clearWorkerProbeTimer()
      hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-ACTOR-PROBE FAIL: %{public}s', reason)
      if (slot.state() === 'TERMINATED') { this.workerProbe = null }
      else { slot.terminate() }
    }
    workerProbeStarts++
    const slot = new WorkerSlot(epoch, epoch, { baseDir: this.context.cacheDir, idleWorkerTtlMs: 1000 }, {
      onMessage: (message: Object): void => {
        if (this.workerProbe !== slot || faulted) { return }
        const raw = message as Record<string, Object>
        const type = raw['type']
        const finalCredit = type === 'CONSUMED' && raw['appId'] === appId && raw['input'] === total
        if (type === 'CONSUMED' && raw['appId'] === appId) {
          const count = raw['input'] as number
          if (!Number.isSafeInteger(count) || count <= consumed || count > total) {
            fail('invalid cumulative input credit: ' + count.toString())
            return
          }
          consumed = count
          if (finalCredit) { lastCreditAt = StateLifecycleDiag.now() }
        }
        if (type === 'ERROR' && (raw['message'] === 'HOST_FRAME_TOO_LARGE' ||
            raw['message'] === 'HOST_FRAME_UNAVAILABLE')) {
          const expectedSeq = raw['message'] === 'HOST_FRAME_UNAVAILABLE' ? oversizedInput : undefined
          if (raw['appId'] !== appId || raw['afterFrameSeq'] !== oversizedInput ||
              raw['appliedSeq'] !== oversizedInput || raw['fatal'] !== false || raw['inputSeq'] !== expectedSeq) {
            fail('oversize rejected with the wrong frame dependency or input sequence')
            return
          }
          oversizeSeen = true
        }
        host.receive(message)
        if (finalCredit && !faulted) {
          if (frames !== 1 || !oversizeSeen || oversizeDelivered || unavailableDelivered ||
              !transport.releaseFirstAck()) {
            fail('expected one frame in flight, a held oversize error and a successful ACK post')
            return
          }
        }
        if (type === 'STOPPED' && !faulted) {
          if (!released || frames !== 2 || (!oversizeDelivered && !unavailableDelivered) ||
              StateLifecycleDiag.now() - lastCreditAt < WORKER_IDLE_GRACE_MS || host.record(appId) !== undefined) {
            fail('expected idle grace, STOPPED and successful DESTROY post')
            return
          }
          stopped = true
        }
      },
      onFault: (reason: string): void => { host.workerFault(reason); fail(reason) },
      onStuck: (): void => { fail('no onexit') },
      onTerminated: (code: number): void => {
        if (this.workerProbe !== slot) { return }
        if (!stopped) { host.workerFault('HOST_WORKER_EXIT') }
        this.clearWorkerProbeTimer()
        this.workerProbe = null
        if (faulted) { return }
        if (stopped && code === 0) {
          hilog.info(DOMAIN, 'VERA', 'VERA-WORKER-ACTOR-PROBE PASS: initial frame, %{public}d ordered inputs, ' +
            'latest-wins, oversize rejection and ordering gate, BACKPRESSURE/writable retry, CONSUMED before release, ' +
            '5 s idle grace, STOPPED/DESTROY post, clean onexit', total)
        } else {
          hilog.error(DOMAIN, 'VERA', 'VERA-WORKER-ACTOR-PROBE FAIL: unexpected onexit code=%{public}d', code)
        }
      }
    })
    this.workerProbe = slot
    const transport = new WorkerProbeTransport(slot, true)
    host = new WorkerHost(transport)
    this.workerProbeTimer = setTimeout((): void => {
      fail('timeout: frames=' + frames.toString() + ', consumed=' + consumed.toString())
    }, 30000)
    const subscriber = new WorkerProbeSubscriber(
      (frame: UiFrame): void => {
        const view = frame.view as VeraUiNode | null
        const initial = frames === 0
        if (frames >= 2 || frame.appId !== appId || frame.runtimeMode !== 'LIVE_EPHEMERAL' ||
            frame.appliedSeq !== (initial ? 0 : total) || frame.frameSeq !== (initial ? 1 : total) ||
            (!initial && (consumed !== total || !frame.reveal)) ||
            view === null || view.text !== 'n=' + (initial ? 1 : expected).toString()) {
          fail('unexpected frame: seq=' + frame.frameSeq.toString() + ', applied=' + frame.appliedSeq.toString())
          return
        }
        frames++
      },
      (reason: string): void => {
        fail(reason + ' [frames=' + frames.toString() + ' oversizeSeen=' + oversizeSeen.toString() +
          ' oversizeDelivered=' + oversizeDelivered.toString() +
          ' unavailableDelivered=' + unavailableDelivered.toString() + ']')
      },
      (): void => {
        const resume = retry
        retry = null
        if (resume === null) { fail('unexpected writable notification') }
        else { resume() }
      },
      (kind: string, message: string, inputSeq?: number): boolean => {
        if (kind !== 'host' || frames !== 2 || !oversizeSeen) { return false }
        if (message === 'HOST_FRAME_TOO_LARGE' && inputSeq === undefined && !oversizeDelivered) {
          oversizeDelivered = true
          return true
        }
        if (message === 'HOST_FRAME_UNAVAILABLE' && inputSeq === oversizedInput && !unavailableDelivered) {
          unavailableDelivered = true
          return true
        }
        return false
      }
    )
    host.acquire(appId, { vbc2, stamp: 'worker-actor-probe', programHash: programHashOf(vbc2) },
      { mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: '' }, subscriber).then((handle: ActorHandle): void => {
      if (this.workerProbe !== slot || faulted) { return }
      if (frames !== 1) { fail('READY without an initial frame'); return }
      const input: InputEvent = { appId, vmGeneration: handle.vmGeneration, kind: 'HANDLER', action: 'tap',
        payload: { kind: 'NUMBER', num: 1, str: '', bool: false, phase: '', id: 0, x: 0, y: 0 },
        persist: false, draws: [] }
      for (let seq = 1; seq < total; seq++) {
        input.payload.num = seq === oversizedInput ? -seq : seq
        const admission = host.postInput(handle, input)
        if (admission.status !== 'ACCEPTED' || admission.inputSeq !== seq) {
          fail('input was not synchronously admitted at seq=' + seq.toString())
          return
        }
      }
      if (host.postInput(handle, input).status !== 'BACKPRESSURE') { fail('expected BACKPRESSURE'); return }
      retry = (): void => {
        input.payload.num = total
        const admission = host.postInput(handle, input)
        if (consumed < 1 || admission.status !== 'ACCEPTED' || admission.inputSeq !== total) {
          fail('writable retry did not get the next sequence')
          return
        }
        const release = host.release(handle)
        release.then((): void => {
          if (this.workerProbe !== slot || faulted) { return }
          if (consumed !== total) { fail('released before accepted inputs returned credit'); return }
          released = true
        }).catch((error: Error): void => { fail(error.message) })
        const closing = host.postInput(handle, input)
        if (host.release(handle) !== release || closing.status !== 'REJECTED' || closing.reason !== 'LEASE_CLOSING') {
          fail('expected closing lease and the same release promise')
        }
      }
    }).catch((error: Error): void => { fail(error.message) })
  }

  private runWorkerPointerBurstProbe(): void {
    const epoch = ++this.workerProbeEpoch
    const runId = Date.now().toString() + '-' + epoch.toString()
    const tag = 'VERA-WORKER-MOVE'
    const appId = 'probe:worker-pointer-burst'
    const movesPosted = MAILBOX_INPUT_SLOTS
    const total = movesPosted + 1
    let vbc2: string
    try {
      vbc2 = compileVeraSource(`
import * as ui from "std/ui"
import * as gfx from "std/gfx"
@jsonable class AppState { moves: number; x: number; y: number; up: number; }
function init(): AppState { return {moves: 0, x: 0, y: 0, up: 0}; }
function pointer(state: AppState, p: gfx.Pointer): AppState {
  if (p.phase === "move") {
    state.moves = state.moves + 1;
    state.x = p.x;
    state.y = p.y;
  }
  if (p.phase === "up") { state.up = p.x; }
  return state;
}
function view(state: AppState): ui.View {
  return ui.Text("body", ui.numberToString(state.moves) + ":" + ui.numberToString(state.x) + ":" +
    ui.numberToString(state.y) + ":" + ui.numberToString(state.up));
}`, appId).vbc2
    } catch (error) {
      hilog.error(DOMAIN, tag, '%{public}s', JSON.stringify({ runId, outcome: 'failed', reason: (error as Error).message }))
      return
    }

    let host: WorkerHost
    let handle: ActorHandle | null = null
    let faulted = false
    let stopped = false
    let released = false
    let initialSeen = false
    let upSeen = false
    let consumed = 0
    let completed = 0
    let burstAt = 0
    let latestPostAt = 0
    let movesExecuted = 0
    let latestToSubscriberMs = -1
    let burstToWritableMs = -1
    let burstToMovesDrainedMs = -1
    let burstToReleasedMs = -1
    const fail = (reason: string): void => {
      if (this.workerProbe !== slot || faulted) { return }
      faulted = true
      this.clearWorkerProbeTimer()
      hilog.error(DOMAIN, tag, '%{public}s', JSON.stringify({ runId, outcome: 'failed', reason }))
      if (slot.state() === 'TERMINATED') { this.workerProbe = null }
      else { slot.terminate() }
    }
    const post = (target: ActorHandle, x: number, move: boolean): AdmissionResult => {
      return host.postInput(target, {
        appId, vmGeneration: target.vmGeneration, kind: move ? 'SURFACE_MOVE' : 'SURFACE_UP', action: 'pointer',
        payload: { kind: 'POINTER', num: 0, str: '', bool: false, phase: move ? 'move' : 'up', id: 1, x, y: x * 2 },
        persist: false, draws: []
      })
    }
    workerProbeStarts++
    const slot = new WorkerSlot(epoch, epoch, { baseDir: this.context.cacheDir, idleWorkerTtlMs: 1000 }, {
      onMessage: (message: Object): void => {
        if (this.workerProbe !== slot || faulted) { return }
        const raw = message as Record<string, Object>
        const type = raw['type']
        if (type === 'CONSUMED' && raw['appId'] === appId) {
          const count = raw['input'] as number
          const prefix = raw['inputCompleted'] as number
          if (!Number.isSafeInteger(count) || count <= consumed || count > total ||
              !Number.isSafeInteger(prefix) || prefix < completed || prefix > count) {
            fail('invalid credit or completion counters')
            return
          }
          consumed = count
          completed = prefix
          if (completed >= movesPosted && burstToMovesDrainedMs < 0) {
            burstToMovesDrainedMs = StateLifecycleDiag.elapsed(burstAt)
          }
        }
        host.receive(message)
        if (type !== 'STOPPED' || faulted) { return }
        if (!released || !upSeen || movesExecuted < 1 || latestToSubscriberMs < 0 ||
            burstToWritableMs < 0 || burstToMovesDrainedMs < 0 || host.record(appId) !== undefined) {
          fail('missing final frame, credit recovery, release, or DESTROY' +
            ' [released=' + released.toString() + ' upSeen=' + upSeen.toString() +
            ' movesExecuted=' + movesExecuted.toString() + ' latestToSubscriberMs=' + latestToSubscriberMs.toString() +
            ' burstToWritableMs=' + burstToWritableMs.toString() +
            ' burstToMovesDrainedMs=' + burstToMovesDrainedMs.toString() +
            ' consumed=' + consumed.toString() + ' completed=' + completed.toString() + ']')
          return
        }
        stopped = true
      },
      onFault: (reason: string): void => { host.workerFault(reason); fail(reason) },
      onStuck: (): void => { fail('no onexit') },
      onTerminated: (code: number): void => {
        if (this.workerProbe !== slot) { return }
        if (!stopped) { host.workerFault('HOST_WORKER_EXIT') }
        this.clearWorkerProbeTimer()
        if (!faulted) {
          if (stopped && code === 0) {
            hilog.info(DOMAIN, tag, '%{public}s', JSON.stringify({ runId, outcome: 'complete',
              movesPosted, movesExecuted, movesMerged: movesPosted - movesExecuted, burstPostMs: latestPostAt - burstAt,
              latestToSubscriberMs, burstToWritableMs, burstToMovesDrainedMs, burstToReleasedMs,
              creditsReturned: consumed, inputCompleted: completed, orderedRetrySeq: 1, cleanExit: true }))
          } else {
            fail('unexpected onexit code=' + code.toString())
          }
        }
        this.workerProbe = null
      }
    })
    this.workerProbe = slot
    host = new WorkerHost(new WorkerProbeTransport(slot))
    this.workerProbeTimer = setTimeout((): void => {
      fail('timeout: credits=' + consumed.toString() + ', completed=' + completed.toString())
    }, 30000)
    const subscriber = new WorkerProbeSubscriber((frame: UiFrame): void => {
      if (this.workerProbe !== slot || faulted) { return }
      const view = frame.view as VeraUiNode | null
      const text = view?.text ?? ''
      if (!initialSeen) {
        if (frame.appliedSeq !== 0 || text !== '0:0:0:0') { fail('invalid initial frame'); return }
        initialSeen = true
        return
      }
      const values = text.split(':')
      const count = Number(values[0])
      const x = Number(values[1])
      const y = Number(values[2])
      const up = Number(values[3])
      if (values.length !== 4 || !Number.isSafeInteger(count) || count < 1 || count > movesPosted ||
          !Number.isSafeInteger(x) || x < count || x > movesPosted || y !== x * 2 ||
          (frame.appliedSeq === 0 ? up !== 0 : frame.appliedSeq !== 1 || up !== total)) {
        fail('invalid pointer frame: ' + text)
        return
      }
      if (x === movesPosted && latestToSubscriberMs < 0) {
        latestToSubscriberMs = StateLifecycleDiag.elapsed(latestPostAt)
      }
      if (frame.appliedSeq === 1) {
        if (x !== movesPosted || upSeen) { fail('ordered retry did not see the final move'); return }
        movesExecuted = count
        upSeen = true
      }
    }, fail, (): void => {
      if (this.workerProbe !== slot || faulted) { return }
      const target = handle
      if (target === null || consumed < 1 || burstToWritableMs >= 0) { fail('unexpected writable'); return }
      burstToWritableMs = StateLifecycleDiag.elapsed(burstAt)
      const result = post(target, total, false)
      if (result.status !== 'ACCEPTED' || result.inputSeq !== 1) { fail('ordered retry lacked sequence 1'); return }
      host.release(target).then((): void => {
        if (this.workerProbe !== slot || faulted) { return }
        if (completed !== total || consumed !== total) { fail('release preceded completion'); return }
        burstToReleasedMs = StateLifecycleDiag.elapsed(burstAt)
        released = true
      }).catch((error: Error): void => { fail(error.message) })
    })
    host.acquire(appId, { vbc2, stamp: appId, programHash: programHashOf(vbc2) },
      { mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: '' }, subscriber).then((target: ActorHandle): void => {
      if (this.workerProbe !== slot || faulted) { return }
      if (!initialSeen) { fail('READY without an initial frame'); return }
      handle = target
      burstAt = StateLifecycleDiag.now()
      for (let x = 1; x <= movesPosted; x++) {
        if (x === movesPosted) { latestPostAt = StateLifecycleDiag.now() }
        const result = post(target, x, true)
        if (result.status !== 'ACCEPTED' || result.inputSeq !== undefined) { fail('move admission failed'); return }
      }
      if (post(target, total, false).status !== 'BACKPRESSURE') { fail('expected BACKPRESSURE') }
    }).catch((error: Error): void => { fail(error.message) })
  }

  private runWorkerPerformanceProbe(layout: boolean, fallback: boolean): void {
    const targetHz = fallback ? WORKER_GFX_FALLBACK_HZ : WORKER_PERF_TARGET_HZ
    const runId = Date.now().toString() + '-' + (this.workerProbeEpoch + 1).toString()
    if (layout) { AppStorage.setOrCreate('workerLayoutActive', true) }
    let batch: WorkerPerfBatch | null = null
    let baseline: InProcessHost | null = null
    let host: WorkerHost | null = null
    let actorStopped: (() => void) | null = null
    let slotExited: (() => void) | null = null
    let rejectLifecycle: ((error: Error) => void) | null = null
    let rejectRun: ((error: Error) => void) | null = null
    let cancelled = false
    const interrupted = new Promise<void>((_resolve, reject): void => {
      rejectRun = (error: Error): void => { reject(error) }
    })
    const fail = (reason: string): void => {
      if (cancelled) { return }
      cancelled = true
      const error = new Error(reason)
      batch?.cancel(reason)
      rejectLifecycle?.(error)
      rejectRun?.(error)
    }
    const check = (): void => {
      if (cancelled) { throw new Error('probe cancelled') }
    }
    this.cancelWorkerPerf = fail
    this.workerProbeTimer = setTimeout((): void => fail('probe timed out'), 45000)
    const options: AcquireOptions = { mode: 'LIVE_EPHEMERAL', persistKey: '', seedState: '' }
    const log = (line: string): void => hilog.info(DOMAIN, WORKER_PERF_TAG, '%{public}s', line)
    const reportLayoutStartup = async (next: WorkerPerfBatch, label: string, acquireAt: number): Promise<void> => {
      if (!layout) { return }
      for (let attempt = 0; attempt < 120 && !cancelled && veraFrameLayoutProbe.apply === null; attempt++) {
        await new Promise<void>((resolve): void => { setTimeout((): void => { resolve() }, 16) })
      }
      check()
      if (veraFrameLayoutProbe.apply === null) { throw new Error('Probe renderer not mounted') }
      const applyToFirstLayoutMs = await next.prepareLayout()
      check()
      log(JSON.stringify({ runId, event: 'layoutStartup', batch: label, applyToFirstLayoutMs,
        acquireToFirstLayoutMs: Date.now() - acquireAt }))
    }
    const startSlot = async (label: string, flags: WorkerRuntimeFlags): Promise<WorkerHost> => {
      check()
      const epoch = ++this.workerProbeEpoch
      const startNumber = ++workerProbeStarts
      const startAt = StateLifecycleDiag.now()
      const slot = new WorkerSlot(epoch, epoch, { baseDir: this.context.cacheDir, testMode: true }, {
        onMessage: (message: Object): void => {
          if (cancelled || this.workerProbe !== slot) { return }
          const wireAt = Date.now()
          try {
            const currentBatch = batch
            currentBatch?.capture(message, wireAt)
            host?.receive(message)
            currentBatch?.afterReceive()
            if (!cancelled && message !== null && typeof message === 'object' &&
                (message as Record<string, Object>)['type'] === 'STOPPED' &&
                currentBatch !== null && host?.record(currentBatch.appId) === undefined) {
              actorStopped?.()
            }
          } catch (error) { fail((error as Error).message) }
        },
        onFault: (reason: string): void => {
          if (this.workerProbe !== slot) { return }
          host?.workerFault(reason)
          fail(reason)
        },
        onStuck: (): void => { if (this.workerProbe === slot) { fail('no onexit') } },
        onTerminated: (code: number): void => {
          if (this.workerProbe !== slot) { return }
          this.workerProbe = null
          if (!cancelled && code === 0 && slotExited !== null) { slotExited!() }
          else if (!cancelled) { fail('unexpected Worker exit: ' + code.toString()) }
        }
      })
      this.workerProbe = slot
      const target = new WorkerHost(new WorkerProbeTransport(slot), flags, 0)
      host = target
      await slot.whenReady()
      check()
      log(JSON.stringify({ runId, event: 'slotStartup', slot: label, startNumber,
        constructorToReadyMs: StateLifecycleDiag.elapsed(startAt), vmJournal: flags.vmJournal }))
      return target
    }
    const stopSlot = async (): Promise<void> => {
      const slot = this.workerProbe
      if (slot === null) { throw new Error('missing Worker slot') }
      await new Promise<void>((resolve, reject): void => {
        slotExited = (): void => { resolve() }
        rejectLifecycle = (error: Error): void => { reject(error) }
        slot.terminate()
      })
      slotExited = null
      rejectLifecycle = null
      host = null
      check()
    }
    const runWorker = async (target: WorkerHost, label: string, program: ProgramRef, gfx: boolean,
        measure: boolean): Promise<void> => {
      check()
      const next = new WorkerPerfBatch('probe:' + label, true, gfx, fail, layout && measure, targetHz)
      batch = next
      const acquireAt = Date.now()
      const handle = await target.acquire(next.appId, program, options, next.subscriber)
      const readyAt = Date.now()
      check()
      log(JSON.stringify({ runId, event: 'actorStartup', batch: label,
        acquireToFirstSubscriberMs: next.firstFrameAt(handle) - acquireAt, acquireToReadyMs: readyAt - acquireAt }))
      if (measure) {
        await reportLayoutStartup(next, label, acquireAt)
        await next.run(handle, (h: ActorHandle, input: InputEvent): AdmissionResult => target.postInput(h, input))
        check()
        next.report(runId, label)
      }
      await new Promise<void>((resolve, reject): void => {
        actorStopped = (): void => { resolve() }
        rejectLifecycle = (error: Error): void => { reject(error) }
        target.release(handle).catch((error: Error): void => { reject(error) })
      })
      check()
      actorStopped = null
      rejectLifecycle = null
      batch = null
    }
    const runBaseline = async (program: ProgramRef, flags: WorkerRuntimeFlags, gfx: boolean = false): Promise<void> => {
      check()
      const current = store.runtimeFlags()
      if (current.vmJournal !== flags.vmJournal || current.journalMode !== flags.journalMode) {
        throw new Error('runtime flags changed before in-process baseline')
      }
      const local = new InProcessHost()
      baseline = local
      const label = fallback ? 'in-process-gfx-30hz' : (gfx ? 'in-process-gfx' : 'in-process-plain')
      const next = new WorkerPerfBatch('probe:' + label, false, gfx, fail, layout, targetHz)
      batch = next
      const acquireAt = Date.now()
      const handle = await local.acquire(next.appId, program, options, next.subscriber)
      const readyAt = Date.now()
      check()
      log(JSON.stringify({ runId, event: 'actorStartup', batch: label,
        acquireToFirstSubscriberMs: next.firstFrameAt(handle) - acquireAt, acquireToReadyMs: readyAt - acquireAt }))
      await reportLayoutStartup(next, label, acquireAt)
      await next.run(handle, (h: ActorHandle, input: InputEvent): AdmissionResult => local.postInput(h, input),
        gfx ? (h: ActorHandle, draws: DrawRequest[]): AdmissionResult => local.requestDraw(h, draws) : null)
      check()
      next.report(runId, label)
      await local.release(handle)
      await local.dispose()
      baseline = null
      batch = null
      check()
    }
    const run = async (): Promise<void> => {
      const current = store.runtimeFlags()
      const flags: WorkerRuntimeFlags = { vmJournal: current.vmJournal, journalMode: current.journalMode }
      log(JSON.stringify({ runId, event: 'begin', inputsPerBatch: WORKER_PERF_COUNT, targetHz,
        maxOutstanding: 1, endpoint: layout ? 'arkui-layout' : 'subscriber',
        moduleCache: 'not observed', frameBytes: 'UTF-8 view and gfx strings only', vmJournal: flags.vmJournal }))
      const plain = workerPerfProgram(false, layout)
      const gfx = workerPerfProgram(true, layout)
      if (fallback) {
        await runBaseline(gfx, flags, true)
        const slot = await startSlot('fallback-slot', flags)
        await runWorker(slot, 'fallback-slot-plain', plain, false, false)
        await runWorker(slot, 'loaded-worker-gfx-30hz', gfx, true, true)
        await stopSlot()
        return
      }
      const firstLabel = workerProbeStarts === 0 ? 'first-probe-slot' : 'later-probe-slot'
      const first = await startSlot(firstLabel, flags)
      await runWorker(first, 'new-slot-plain', plain, false, true)
      await runWorker(first, 'loaded-worker-plain', plain, false, layout)
      await stopSlot()
      await runBaseline(plain, flags)
      if (layout) { await runBaseline(gfx, flags, true) }
      const fresh = await startSlot('fresh-slot-after-exit', flags)
      await runWorker(fresh, 'fresh-slot-after-exit-plain', plain, false, false)
      await runWorker(fresh, 'loaded-worker-gfx', gfx, true, true)
      await stopSlot()
    }
    Promise.race([interrupted, run()]).then((): void => {
      if (!cancelled) { log(JSON.stringify({ runId, event: 'end', outcome: 'complete' })) }
    }, (error: Error): void => {
      fail(error.message)
      hilog.error(DOMAIN, WORKER_PERF_TAG, '%{public}s', JSON.stringify({ runId, event: 'end',
        outcome: 'failed', reason: error.message }))
    }).finally((): void => {
      this.clearWorkerProbeTimer()
      this.cancelWorkerPerf = null
      if (layout) { AppStorage.setOrCreate('workerLayoutActive', false) }
      rejectRun = null
      batch?.cancel('probe finished')
      host?.workerFault('probe finished')
      if (this.workerProbe?.state() === 'TERMINATED') { this.workerProbe = null }
      else { this.workerProbe?.terminate() }
      baseline?.dispose().catch((): void => {})
    })
  }

  /**
   * Development only: runs a hand-written program, so a change to the renderer can be looked at on the phone
   * without waiting for a generation to happen to contain it:
   *
   *   hdc shell aa start -a EntryAbility -b com.vera.probe.dyn --ps proofSource $(base64 -w0 proof.vera)
   *
   * The source is compiled here and opened in the runner on top of whatever is on screen, with no saved state.
   * A source that does not compile is logged (VERA-PROOF) and nothing opens.
   */
  private extractProof(want: Want): void {
    let encoded = (want.parameters as Record<string, Object>)['proofSource']
    if (typeof encoded !== 'string' || encoded.trim().length === 0) { return }
    try {
      let bytes = new util.Base64Helper().decodeSync(encoded.trim())
      let source = util.TextDecoder.create('utf-8').decodeToString(bytes)
      let vbc2 = compileVeraSource(source, 'proof').vbc2
      this.queueRoute('proof', '')
      this.pendingRoute!.vbc2 = vbc2
      hilog.info(DOMAIN, 'VERA', 'VERA-PROOF compiled ' + source.length.toString() + ' chars')
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'VERA-PROOF failed: ' + (e as Error).message)
    }
  }

  /**
   * Accepts the cloud API key as a launch parameter, so it never has to be typed
   * on the phone. `deepseekKey` is the historical name (DeepSeek is the default
   * provider); `cloudKey` is the provider-neutral alias for when it is not:
   *
   *   hdc shell aa start -a EntryAbility -b com.vera.probe.dyn \
   *     --ps deepseekKey sk-...
   *   hdc shell aa start -a EntryAbility -b com.vera.probe.dyn \
   *     --ps cloudKey sk-... --ps apiBase https://api.openai.com/v1 --ps apiModel gpt-4o
   *
   * The key itself is never logged -- only the fact that one arrived.
   */
  private extractApiKey(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let key = params['deepseekKey']
    if (key === null || key === undefined || typeof key !== 'string') {
      // Provider-neutral alias; whichever arrives is the same stored key.
      let alt = params['cloudKey']
      if (alt !== null && alt !== undefined && typeof alt === 'string') { key = alt }
    }
    if (key === null || key === undefined || typeof key !== 'string') { return }
    let text = (key as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setApiKey(text)
    hilog.info(DOMAIN, 'VERA', 'Cloud API key updated from launch parameter')
  }

  /**
   * The cloud provider's chat-completions base URL, given the same way as the
   * key. The engine appends /chat/completions itself, so this is the prefix up
   * to that:
   *
   *     --ps apiBase https://api.openai.com/v1
   *
   * Omitted, the default is DeepSeek's. Persisted, so a provider switch survives
   * a restart. The request dialect follows the endpoint/model
   * (SettingsStore.cloudDialect): DeepSeek fields for DeepSeek, `enable_thinking`
   * for DashScope/Alibaba/GLM, and standard OpenAI fields otherwise.
   */
  private extractApiBase(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let url = params['apiBase']
    if (url === null || url === undefined || typeof url !== 'string') { return }
    let text = (url as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setBaseUrl(text)
    hilog.info(DOMAIN, 'VERA', 'API base URL updated from launch parameter')
  }

  /**
   * The model name sent in the chat-completions `model` field, given the same
   * way:
   *
   *     --ps apiModel gpt-4o
   *
   * Omitted, the default is the DeepSeek model. Persisted alongside the base URL
   * so a provider switch carries its model with it.
   */
  private extractApiModel(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let model = params['apiModel']
    if (model === null || model === undefined || typeof model !== 'string') { return }
    let text = (model as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setModel(text)
    hilog.info(DOMAIN, 'VERA', 'API model updated from launch parameter')
  }

  /**
   * The TypeSafe key for the intent selection step, given the same way:
   *     --ps typesafeKey ...
   *
   * Optional: without it every intent in the catalogue goes into the prompt.
   */
  /**
   * The Exa key for the chat's web search, given the same way:
   *     --ps exaKey ...
   *
   * Optional: without it the chat assistant has no search tool. Never logged.
   */
  private extractExaKey(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let key = params['exaKey']
    if (key === null || key === undefined || typeof key !== 'string') { return }
    let text = (key as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setExaKey(text)
    hilog.info(DOMAIN, 'VERA', 'Exa key updated from launch parameter')
  }

  /**
   * How hard the model reasons before a generation, given the same way:
   *     --ps reasoningEffort low
   *
   * DeepSeek has three levels, low, high and max; it accepts other names as
   * aliases (minimal = low; medium, xhigh = high; ultra = max), and its own
   * default is high. `default` goes back to the app's own,
   * DEFAULT_REASONING_EFFORT. Kept across restarts, like the keys, so a
   * benchmark can switch it without a rebuild.
   */
  private extractReasoningEffort(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let value = params['reasoningEffort']
    if (value === null || value === undefined || typeof value !== 'string') { return }
    let text = (value as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setReasoningEffort(text === 'default' ? '' : text)
    hilog.info(DOMAIN, 'VERA', 'reasoning effort set to ' + settings.getReasoningEffort())
  }

  private extractSelectorKey(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let key = params['typesafeKey']
    if (key === null || key === undefined || typeof key !== 'string') { return }
    let text = (key as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setSelectorKey(text)
    hilog.info(DOMAIN, 'VERA', 'TypeSafe key updated from launch parameter')
  }

  /**
   * Development only: the lit floor's gain in ui.World scenes (VeraLook3D.FLOOR_LIGHT_GAIN) for calibrating on the phone:
   *     --ps worldFloorGain 1.55
   * Not stored: it lasts until the process ends.
   */
  private extractWorldFloorGain(want: Want): void {
    if (want.parameters === null || want.parameters === undefined) { return }
    let params = want.parameters as Record<string, Object>
    let v = params['worldFloorGain']
    if (v === null || v === undefined) { return }
    let g = typeof v === 'number' ? (v as number) : Number((v as string).trim())
    setFloorGainOverride(g)
    hilog.info(DOMAIN, 'VERA', 'World floor gain override ' + g.toString())
  }

  /**
   * Whether the composer's selector calls route through the on-device cloud
   * proxy (JevProxy.ets) instead of TypeSafe, given the same way as the key:
   *     --ps jevProxy 1
   * A flag, not a URL: the translation runs in-process, so the cloud
   * base/model/key come from the existing apiBase/apiModel/cloudKey settings.
   * Optional: without it the selector calls go to TypeSafe directly.
   */
  private extractJevProxy(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let url = params['jevProxy']
    if (url === null || url === undefined || typeof url !== 'string') { return }
    let text = (url as string).trim()
    if (text.length === 0) { return }
    settings.init(this.context.filesDir)
    settings.setJevProxy(text)
    hilog.info(DOMAIN, 'VERA', 'Jev proxy flag updated from launch parameter')
  }

  /**
   * Whether every model request is answered on the phone (LocalModel.ets) instead of by the cloud:
   *     --ps localModel 1      (and --ps localModel 0 to go back)
   * Kept like the others. The first time it is on, the model file is downloaded (fetchLocalModel).
   */
  private extractLocalModel(want: Want): void {
    let v = (want.parameters as Record<string, Object>)['localModel']
    if (typeof v !== 'string' || (v as string).trim().length === 0) { return }
    let on = (v as string).trim() === '1'
    settings.init(this.context.filesDir)
    settings.setLocalModel(on)
    hilog.info(DOMAIN, 'VERA', 'On-device model ' + (on ? 'on' : 'off') + ' from launch parameter')
    if (!on) { localModelRuntime.release((): boolean => settings.useLocalModel()) }
    this.fetchLocalModel()
  }

  /** While the on-device model is on and its file is not here yet, it is downloaded once in the background. */
  private fetchLocalModel(): void {
    settings.init(this.context.filesDir)
    if (!settings.useLocalModel() || localModelRuntime.present()) { return }
    localModelRuntime.download(this.context, (status: string): void => { hilog.info(DOMAIN, 'VERA', status) })
  }

  /**
   * Development only: calls one intent named on the command line, so a
   * candidate row can be tried before it is written into the catalogue. See
   * IntentProbe.ets for what it takes and why it lives here.
   *
   * Applied only for a native caller such as `hdc shell aa start` (extractDevParameters).
   */
  private extractProbe(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let target = params['probeTarget']
    if (target === null || target === undefined || typeof target !== 'string') { return }
    let payload = params['probeParams']
    let mode = params['probeMode']
    runProbe((target as string).trim(),
      payload !== null && payload !== undefined && typeof payload === 'string' ? (payload as string) : '',
      mode !== null && mode !== undefined && typeof mode === 'string' ? (mode as string) : 'background')
  }

  /**
   * Development only, same shape as extractProbe: calls one sdk.call target
   * directly against VeraSdkBackend.ets's ADAPTERS, so a new adapter can be
   * tried without going through a real generation. See VeraSdkProbe.ets.
   *
   * Applied only for a native caller such as `hdc shell aa start` (extractDevParameters).
   */
  private extractSdkProbe(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let target = params['probeSdkTarget']
    if (target === null || target === undefined || typeof target !== 'string') { return }
    let payload = params['probeSdkParams']
    runSdkProbe((target as string).trim(),
      payload !== null && payload !== undefined && typeof payload === 'string' ? (payload as string) : '')
  }

  /**
   * Development only: runs find_sdk_function's own embedding search for one
   * `need` string, so a ranking change can be checked without a real
   * generation. Only sets a flag here, same reasoning as extractBenchmark --
   * the search is ready only after GeneratePage.ets's own resource loading
   * started it. See VeraSdkProbe.ets.
   */
  private extractSdkSearchProbe(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let need = params['probeSdkSearch']
    if (need === null || need === undefined || typeof need !== 'string') { return }
    requestSdkSearch((need as string).trim())
  }

  /**
   * Development only, same shape as extractProbe: requests the search
   * timing benchmark (VeraSearchBenchmark.ets) on this launch --
   *
   *   hdc shell aa start -a EntryAbility -b com.vera.probe.dyn \
   *     --ps veraBenchmark 1
   *
   * Only sets a flag here, not run directly: the benchmark needs the search
   * ready, which only happens after GeneratePage.ets's own resource loading,
   * not at this point.
   * GeneratePage.ensureEmbeddingsReady() is what actually calls
   * runSearchBenchmark(), once ready.
   */
  private extractBenchmark(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let flag = params['veraBenchmark']
    if (flag === null || flag === undefined) { return }
    requestBenchmark()
    hilog.info(DOMAIN, 'VERA', 'VERA-BENCH requested from launch parameter')
  }

  /**
   * Development only: dumps find_sdk_function's embedding rankings for the
   * gold `need` strings (VeraSdkEval.ets). Sets a flag here, same as
   * extractBenchmark; GeneratePage.ets runs it once the search is ready.
   *
   *   hdc shell aa start -a EntryAbility -b com.vera.probe.dyn --ps veraSdkEval 1
   */
  private extractSdkEval(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let flag = params['veraSdkEval']
    if (flag === null || flag === undefined) { return }
    requestSdkEval()
    hilog.info(DOMAIN, 'VERA', 'VERA-SDKEVAL requested from launch parameter')
  }

  private extractCompose(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let flag = params['veraCompose']
    if (flag !== null && flag !== undefined) {
      let text = String(flag).trim()
      setComposeEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-COMPOSE ' + text + ' from launch parameter')
    }
    let plan = params['veraComposePlan']
    if (plan !== null && plan !== undefined) {
      let text = String(plan).trim()
      setComposePlanEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-COMPOSE plan ' + text + ' from launch parameter')
    }
    let custom = params['veraCustom']
    if (custom !== null && custom !== undefined) {
      let text = String(custom).trim()
      setCustomSectionsEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-COMPOSE custom sections ' + text + ' from launch parameter')
    }
    let align = params['veraAlign']
    if (align !== null && align !== undefined) {
      let text = String(align).trim()
      setAlignEnabled(!(text === '0' || text === 'false' || text === 'off'))
      setAlignWide(text === 'wide')
      hilog.info(DOMAIN, 'VERA', 'VERA-ROUTE align ' + text + ' from launch parameter')
    }
    let whole = params['veraWhole']
    if (whole !== null && whole !== undefined) {
      let text = String(whole).trim()
      setWholeScreenEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-ROUTE whole screen ' + text + ' from launch parameter')
    }
    let surface = params['veraSurface']
    if (surface !== null && surface !== undefined) {
      let text = String(surface).trim()
      setSurfaceRouteEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-ROUTE surface ' + text + ' from launch parameter')
    }
    let refineEdit = params['veraRefineEdit']
    if (refineEdit !== null && refineEdit !== undefined) {
      let text = String(refineEdit).trim()
      setRefineEditEnabled(!(text === '0' || text === 'false' || text === 'off'))
      hilog.info(DOMAIN, 'VERA', 'VERA-ROUTE refine by edits ' + text + ' from launch parameter')
    }
  }

  /**
   * Jev's structural edits of a composed screen are on by default (VeraTemplateSelectFlag.ets); `--ps veraTemplateSelect 0`
   * switches them off for this session so a refine can be compared with the plain model refine. They also
   * need the TypeSafe key (extractSelectorKey).
   */
  private extractTemplateSelect(want: Want): void {
    let params = want.parameters as Record<string, Object>
    let flag = params['veraTemplateSelect']
    if (flag === null || flag === undefined) { return }
    let text = String(flag).trim()
    if (text === '0' || text === 'false' || text === 'off') {
      disableTemplateSelect()
      hilog.info(DOMAIN, 'VERA', 'VERA-TEMPLATE-SELECT disabled from launch parameter')
    } else {
      enableTemplateSelect()
      hilog.info(DOMAIN, 'VERA', 'VERA-TEMPLATE-SELECT enabled from launch parameter')
    }
  }

  private extractProjectId(want: Want): void {
    if (want.parameters !== null && want.parameters !== undefined) {
      let params = want.parameters as Record<string, Object>
      let formId = params['veraFormId']
      if (typeof formId === 'string' && formId.length > 0) {
        // An unbound live widget's tap: choose the project it shows.
        this.queueRoute('form', formId)
        return
      }
      let id = params['projectId']
      if (typeof id === 'string' && id.trim().length > 0) {
        // A home-screen shortcut runs the project on its own; a widget row (veraRun=1) opens the project and runs its latest
        // version on top of it, or leaves the project open when no version can run.
        let kind = params['launchMode'] === 'runLatest' ? 'shortcut' : (params['veraRun'] === '1' ? 'run' : 'project')
        this.queueRoute(kind, id.trim())
        hilog.info(DOMAIN, 'VERA', 'Launch with projectId: ' + id.trim())
        return
      }
    }
    let homeAction = want.action === 'ohos.want.action.home' || want.action === 'action.system.home'
    let homeEntity = want.entities !== null && want.entities !== undefined &&
      want.entities.indexOf('entity.system.home') >= 0
    let emptyAction = want.action === null || want.action === undefined || want.action.length === 0
    let emptyEntities = want.entities === null || want.entities === undefined || want.entities.length === 0
    let emptyParameters = want.parameters === null || want.parameters === undefined ||
      Object.keys(want.parameters).length === 0
    if (homeAction || homeEntity || (emptyAction && emptyEntities && emptyParameters)) {
      this.queueRoute('home', '')
    }
  }

  private queueRoute(kind: string, projectId: string): void {
    let request = new LaunchRoute()
    request.kind = kind
    request.projectId = projectId
    request.revision = ++this.launchRevision
    this.pendingRoute = request
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    if (this.vmSafetyLaunchMode !== 'normal') { return }
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onWindowStageCreate')
    this.initializeRuntimeMaintenance()
    this.initializeUi()
    this.contentReady = false
    let generation = ++this.windowStageGeneration
    this.activeWindowStage = windowStage
    this.routeDrainGeneration = -1
    this.navigationSession?.invalidate()
    let session = new AppNavigationSession()
    session.onReady = (): void => {
      if (generation !== this.windowStageGeneration) { return }
      this.navigateToProject()
    }
    session.onProjectRefresh = (projectId: string, isCurrent: () => boolean): void => {
      InProcessHost.get().postAppRefresh(projectId,
        (): Promise<WidgetActionTarget | null> => resolveAppRefreshTarget(projectId, isCurrent), isCurrent)
    }
    this.navigationSession = session
    session.setForeground(this.foreground)
    let storage = new LocalStorage()
    storage.setOrCreate('navigationSession', session)
    this.normalLayoutFullScreen = false
    if (this.pendingRoute === null && this.lastDestination !== null) {
      this.queueRoute(this.lastDestination.kind, this.lastDestination.projectId)
      this.pendingRoute!.vbc2 = this.lastDestination.vbc2
    }
    try {
      this.normalLayoutFullScreen = windowStage.getMainWindowSync().getWindowProperties().isLayoutFullScreen
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'Read normal window layout failed: ' + (e as Error).message)
    }
    try {
      requestCalendarPermissions(this.context).then((): void => {
        if (generation !== this.windowStageGeneration) { return }
        requestMicrophonePermission(this.context).catch((e: Error): void => {
          hilog.error(DOMAIN, 'VERA', 'Microphone permission request failed: ' + e.message)
        })
      }).catch((e: Error): void => {
        hilog.error(DOMAIN, 'VERA', 'Calendar permission request failed: ' + e.message)
      })
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'Permission request failed: ' + (e as Error).message)
    }
    try {
      windowStage.loadContent('pages/AppShell', storage, (err): void => {
        if (generation !== this.windowStageGeneration) { return }
        if (err?.code) {
          hilog.error(DOMAIN, 'VERA', 'loadContent failed')
          return
        }
        hilog.info(DOMAIN, 'VERA', 'loadContent ok')
        this.contentReady = true
        if (this.pendingRoute === null) { this.queueRoute('home', '') }
        this.navigateToProject()
      })
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'loadContent failed: ' + (e as Error).message)
    }
  }

  private routeIsCurrent(generation: number, revision: number): boolean {
    return this.contentReady && this.activeWindowStage !== null && this.navigationSession?.pathStack !== null &&
      this.navigationSession?.pathStack !== undefined &&
      generation === this.windowStageGeneration && revision === this.launchRevision
  }

  private async applyWindowMode(mainWindow: window.Window, isolated: boolean,
    generation: number, revision: number): Promise<void> {
    if (!this.routeIsCurrent(generation, revision)) { return }
    try {
      await mainWindow.setWindowLayoutFullScreen(isolated ? true : this.normalLayoutFullScreen)
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'Set window layout failed: ' + (e as Error).message)
    }
    if (!this.routeIsCurrent(generation, revision)) { return }
    try {
      if (isolated) {
        await mainWindow.setWindowSystemBarEnable([])
      } else {
        await mainWindow.setWindowSystemBarEnable(['status', 'navigation'])
      }
    } catch (e) {
      hilog.error(DOMAIN, 'VERA', 'Set window system bars failed: ' + (e as Error).message)
    }
    if (!this.routeIsCurrent(generation, revision)) { return }
  }

  private navigateToProject(): void {
    if (this.vmSafetyLaunchMode !== 'normal') { return }
    let generation = this.windowStageGeneration
    if (!this.contentReady || this.activeWindowStage === null || this.pendingRoute === null ||
      this.navigationSession === null || this.navigationSession.pathStack === null ||
      this.routeDrainGeneration === generation) { return }
    this.routeDrainGeneration = generation
    this.drainRoutes(this.activeWindowStage, generation).catch((e: Error): void => {
      hilog.error(DOMAIN, 'VERA', 'Route drain failed: ' + e.message)
    }).finally((): void => {
      if (generation !== this.windowStageGeneration) { return }
      this.routeDrainGeneration = -1
      if (this.pendingRoute !== null) { this.navigateToProject() }
    })
  }

  private async drainRoutes(windowStage: window.WindowStage, generation: number): Promise<void> {
    while (this.contentReady && generation === this.windowStageGeneration && this.pendingRoute !== null) {
      let request = this.pendingRoute
      try {
        let mainWindow = windowStage.getMainWindowSync()
        let ui = mainWindow.getUIContext()
        let session = this.navigationSession
        if (session === null || session.pathStack === null) { return }
        let pathStack = session.pathStack
        let paths: NavPathInfo[] = []
        let isolated = request.kind === 'shortcut'
        let missingProject = false
        if (request.kind === 'proof') {
          let p = new AppRouteParams()
          p.vbc2 = request.vbc2
          paths.push({ name: 'runner', param: p })
        } else if (request.kind === 'form') {
          // A card with no app yet: the page that binds one to it.
          let p = new AppRouteParams()
          p.formId = request.projectId
          paths.push({ name: 'widgetBind', param: p })
        } else if (request.kind !== 'home') {
          store.init(this.context.filesDir)
          let project = store.getProject(request.projectId)
          missingProject = project === null
          if (isolated) {
            let p = new AppRouteParams()
            p.shortcutMode = 'true'
            if (project === null) {
              p.launchError = 'Mini-app no longer exists.'
            } else {
              p.projectId = request.projectId
              let version = store.getLatestRunnableVersion(request.projectId)
              if (version === null) {
                p.launchError = 'Run is unavailable: no version has compiled code.'
              } else {
                p.versionId = version.id
                p.vbc2 = version.vbc2
              }
            }
            paths = [{ name: 'isolatedRunner', param: p }]
          } else if (project !== null) {
            let p = new AppRouteParams()
            p.projectId = request.projectId
            paths.push({ name: 'project', param: p })
            if (request.kind === 'run') {
              let version = store.getLatestRunnableVersion(request.projectId)
              if (version !== null) {
                let run = new AppRouteParams()
                run.projectId = request.projectId
                run.versionId = version.id
                run.vbc2 = version.vbc2
                paths.push({ name: 'runner', param: run })
              }
            }
          }
        }
        if (!this.routeIsCurrent(generation, request.revision)) { continue }
        if (missingProject && !isolated && pathStack.size() > 0) {
          this.pendingRoute = null
          ui.getPromptAction().showToast({ message: 'Mini-app no longer exists.' })
          continue
        }
        await this.applyWindowMode(mainWindow, isolated, generation, request.revision)
        if (!this.routeIsCurrent(generation, request.revision)) { continue }
        if (this.navigationSession !== session || session.pathStack !== pathStack) { return }

        let replaceRoot = request.kind === 'home' || isolated ||
          pathStack.getAllPathName().indexOf('isolatedRunner') >= 0
        let previousSize = pathStack.size()

        if (replaceRoot) {
          pathStack.clear(false)
        }
        try {
          if (!isolated && pathStack.size() === 0) {
            pathStack.pushPath({ name: 'library', param: new AppRouteParams() }, false)
          }
          for (let path of paths) {
            pathStack.pushPath(path, false)
          }
        } catch (e) {
          if (!replaceRoot) {
            if (previousSize > 0) {
              pathStack.popToIndex(previousSize - 1, false)
            } else {
              pathStack.clear(false)
            }
          }
          throw (e as Error)
        }

        if (missingProject && !isolated) {
          let fallback = new LaunchRoute()
          fallback.revision = request.revision
          this.lastDestination = fallback
        } else {
          this.lastDestination = request
        }
        this.pendingRoute = null
        if (missingProject && !isolated) {
          ui.getPromptAction().showToast({ message: 'Mini-app no longer exists.' })
        }
      } catch (e) {
        hilog.error(DOMAIN, 'VERA', 'Navigate launch route failed: ' + (e as Error).message)
        if (!this.routeIsCurrent(generation, request.revision)) { continue }
        this.pendingRoute = null
        let pathStack = this.navigationSession?.pathStack
        if (pathStack !== null && pathStack !== undefined && pathStack.size() === 0) {
          pathStack.pushPath({ name: 'library', param: new AppRouteParams() }, false)
          let fallback = new LaunchRoute()
          fallback.revision = request.revision
          this.lastDestination = fallback
        }
      }
    }
  }

  private invalidateWindowStage(): void {
    this.windowStageGeneration++
    this.contentReady = false
    this.navigationSession?.invalidate()
    this.navigationSession = null
    this.activeWindowStage = null
    this.routeDrainGeneration = -1
    if (this.pendingRoute === null && this.lastDestination !== null) {
      this.queueRoute(this.lastDestination.kind, this.lastDestination.projectId)
      this.pendingRoute!.vbc2 = this.lastDestination.vbc2
    }
  }

  onDestroy(): void {
    this.cancelWorkerPerf?.('ability destroyed')
    this.clearWorkerProbeTimer()
    this.workerProbe?.terminate()
    this.workerProbe = null
    this.widgetActionCleanup?.()
    this.widgetActionCleanup = null
    if (this.vmSafetyLaunchMode !== 'normal') {
      this.vmSafetyLaunchMode = 'destroyed'
      this.vmSafetyBenchmarkGeneration++
      this.vmSafetyBenchmarkActive = false
      if (this.vmSafetyBenchmarkTimer !== -1) {
        clearTimeout(this.vmSafetyBenchmarkTimer)
        this.vmSafetyBenchmarkTimer = -1
      }
      return
    }
    this.invalidateWindowStage()
    this.launchRevision++
    this.pendingRoute = null
    this.lastDestination = null
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onDestroy')
  }

  onWindowStageDestroy(): void {
    if (this.vmSafetyLaunchMode !== 'normal') { return }
    this.invalidateWindowStage()
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onWindowStageDestroy')
  }

  onForeground(): void {
    if (this.vmSafetyLaunchMode !== 'normal') { return }
    this.initializeRuntimeMaintenance()
    this.initialCallBackgroundPending = false
    this.diagnosticForegroundCount++
    StateLifecycleDiag.emit('MAIN', 'FOREGROUND')
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onForeground')
    AppStorage.setOrCreate('veraForeground', true)
    AppStorage.setOrCreate('veraResume', Date.now())
    this.foreground = true
    this.navigationSession?.setForeground(true)
    refreshForms()
  }

  private async checkpointBackground(): Promise<void> {
    const operation = StateLifecycleDiag.operation()
    const started = StateLifecycleDiag.now()
    const foregroundCount = this.diagnosticForegroundCount
    try {
      await widgetBackground.checkpoint(async (grant: WidgetBackgroundGrant | null): Promise<void> => {
        try {
          await InProcessHost.get().checkpointBackground()
        } finally {
          const budget = grant === null ? BACKGROUND_FLUSH_MS : Math.min(BACKGROUND_FLUSH_MS, grant.remainingMs())
          try { await flushCardRefreshes(budget) }
          catch {
            try { hilog.error(DOMAIN, 'VERA', 'Background widget flush failed') } catch {}
          }
        }
      }, (event: BackgroundEvent, outcome: BackgroundOutcome, expired?: boolean): void => {
        if (event === 'BG_BEGIN') {
          StateLifecycleDiag.emit('MAIN', event, operation)
        } else {
          StateLifecycleDiag.emit('MAIN', event, operation, outcome, StateLifecycleDiag.elapsed(started),
            this.diagnosticForegroundCount !== foregroundCount, undefined, expired)
        }
      })
    } catch {
      try { hilog.error(DOMAIN, 'VERA', 'Background state checkpoint failed') } catch {}
    }
  }

  onBackground(): void {
    if (this.vmSafetyLaunchMode !== 'normal') { return }
    hilog.info(DOMAIN, 'VERA', 'EntryAbility onBackground')
    AppStorage.setOrCreate('veraForeground', false)
    this.foreground = false
    this.navigationSession?.setForeground(false)
    if (this.initialCallBackgroundPending) {
      this.initialCallBackgroundPending = false
      return
    }
    this.checkpointBackground()
  }
}
