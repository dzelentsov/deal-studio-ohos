import { FRAME_GATE_TIMEOUT_MS, GRACEFUL_TERMINATE_TIMEOUT_MS, MAILBOX_CRITICAL_SLOTS, MAILBOX_INPUT_SLOTS,
  MAX_ACTORS_PER_WORKER, MAX_HELD_FRAME_MESSAGES, WORKER_IDLE_GRACE_MS } from './HostPolicy'
import { RealActorEnv } from './shared/ActorEnv'
import type { ActorEnv } from './shared/ActorEnv'
import type { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest, EditsState, InputEvent,
  InputPayload, PauseReason, ProgramRef, RejectedAdmission, RuntimeMode, SceneEventPayload, SurfaceFrameEvent, UiFrame,
  WorkerDestroyMessage, WorkerFrameAck, WorkerInput, WorkerQuiesce, WorkerRuntimeFlags, WorkerSpawn } from './shared/Messages'
import { decodeWorkerFrame } from './shared/FrameCodec'
import { safe } from './shared/HostTurnResult'
import type { ExecutionHost, ReleaseOptions } from './ExecutionHost'
import type { HostWidgetActionDependencies } from './host/WidgetChains'
import type { StateSnapshot } from './shared/StatePort'
import type { WidgetAction } from '../widget/WidgetAction'
import type { WidgetActionTarget } from '../vera/FormUpdater'

export type WorkerRecordState = 'STARTING' | 'READY' | 'IDLE' | 'STOPPING' | 'GONE' | 'FAULTED' |
  'ACTOR_FAULTED' | 'TRANSITIONING'

export type WorkerLeaseState = 'ACTIVE' | 'CLOSING'

let nextWorkerLease: number = 0
// Unique across hosts: a replacement host on the same slot must not reuse an old actor identity.
let nextWorkerSpawn: number = 0

/** The transport a ready WorkerSlot provides; an adapter keeps the nominal boundary explicit. */
export interface WorkerHostTransport {
  whenReady(): Promise<void>
  post(message: Object): boolean
  /** §5.1: keeps the slot's idle-worker TTL from retiring a slot that still owns actors. */
  setActorCount?(count: number): void
  terminate?(): void
  fault?(reason: string): void
}

export class WorkerHostError extends Error {
  readonly code: string

  constructor(code: string, message: string = code) {
    super(message)
    this.name = 'WorkerHostError'
    this.code = code
  }
}

export class WorkerLease {
  readonly handle: ActorHandle
  readonly record: WorkerActorRecord
  state: WorkerLeaseState = 'ACTIVE'
  release: WorkerRelease | null = null

  constructor(handle: ActorHandle, record: WorkerActorRecord) {
    this.handle = handle
    this.record = record
  }
}

/** §7.1. `HostRouter` owns `appId -> record`; this class holds what admission and delivery read and mutate. */
export class WorkerActorRecord {
  readonly appId: string
  vmGeneration: number
  readonly mode: RuntimeMode
  readonly stamp: string
  readonly programHash: string
  readonly seedState: string
  readonly subscriber: AppSubscriber
  state: WorkerRecordState = 'STARTING'
  readonly leases: Map<string, WorkerLease> = new Map<string, WorkerLease>()
  spawnId: string = ''
  spawnPosted: boolean = false
  nextInputSeq: number = 0
  orderingSegment: number = 0
  inputSent: number = 0
  inputConsumed: number = 0
  inputCompleted: number = 0
  criticalSent: number = 0
  criticalConsumed: number = 0
  inputAtLimit: boolean = false
  criticalAtLimit: boolean = false
  deliveredFrameSeq: number = 0
  settledFrameSeq: number = 0
  receivedFrameSeq: number = 0
  generationPinned: boolean = false
  /** §12.1: the latest accepted view, for a subscriber that attaches later. */
  lastFrame: UiFrame | null = null
  readyQueued: boolean = false
  readonly held: HeldFrameMessage[] = []
  stopEpoch: number = 0

  constructor(appId: string, vmGeneration: number, options: AcquireOptions, program: ProgramRef, subscriber: AppSubscriber) {
    this.appId = appId
    this.vmGeneration = vmGeneration
    this.mode = options.mode
    this.stamp = program.stamp
    this.programHash = program.programHash
    this.seedState = options.seedState
    this.subscriber = subscriber
  }

  inFlightInput(): number {
    return Math.max(0, this.inputSent - this.inputConsumed)
  }

  inFlightCritical(): number {
    return Math.max(0, this.criticalSent - this.criticalConsumed)
  }
}

class HeldFrameMessage {
  readonly message: Object
  readonly sequence: number
  readonly deadline: number

  constructor(message: Object, sequence: number, deadline: number) {
    this.message = message
    this.sequence = sequence
    this.deadline = deadline
  }
}

class WorkerCompletion {
  readonly promise: Promise<void>
  resolve: (() => void) | null = null
  reject: ((error: WorkerHostError) => void) | null = null

  constructor() {
    this.promise = new Promise<void>((resolve, reject): void => {
      this.resolve = (): void => { resolve() }
      this.reject = (error: WorkerHostError): void => { reject(error) }
    })
    this.promise.catch((): void => {})
  }
}

class WorkerRelease {
  readonly promise: Promise<void>
  readonly input: number
  readonly critical: number
  resolve: (() => void) | null = null
  reject: ((error: WorkerHostError) => void) | null = null

  constructor(record: WorkerActorRecord) {
    this.input = record.inputSent
    this.critical = record.criticalSent
    this.promise = new Promise<void>((resolve, reject): void => {
      this.resolve = (): void => { resolve() }
      this.reject = (error: WorkerHostError): void => { reject(error) }
    })
  }
}

function messageType(message: Object): string {
  if (message === null || typeof message !== 'object') { return '' }
  let value = (message as Record<string, Object>)['type']
  return typeof value === 'string' ? value as string : ''
}

function field(message: Object, key: string): Object | undefined {
  return (message as Record<string, Object>)[key]
}

function numberField(message: Object, key: string): number {
  let value = field(message, key)
  return typeof value === 'number' ? value as number : Number.NaN
}

function stringField(message: Object, key: string): string {
  let value = field(message, key)
  return typeof value === 'string' ? value as string : ''
}

/**
 * UI-side proxy of §7.2/§7.3. Admission is synchronous; SPAWN/INPUT/FRAME/READY/CONSUMED and the
 * IDLE → QUIESCE → STOPPED → DESTROY path run over the slot transport. Step 4 uses one actor per slot;
 * ephemeral release uses cumulative credits instead of the full barrier protocol.
 */
export class WorkerHost implements ExecutionHost {
  private readonly records: Map<string, WorkerActorRecord> = new Map<string, WorkerActorRecord>()
  private readonly transport: WorkerHostTransport | null
  private readonly flags: WorkerRuntimeFlags
  private readonly idleGraceMs: number
  private readonly gateEnv: ActorEnv
  private readonly activations: Map<string, WorkerCompletion> = new Map<string, WorkerCompletion>()
  private readonly idleTimers: Map<string, number> = new Map<string, number>()
  private readonly releases: WeakMap<Object, Promise<void>> = new WeakMap<Object, Promise<void>>()
  private readonly faultedHandles: WeakSet<Object> = new WeakSet<Object>()
  private idleWaiters: (() => void)[] = []
  private disposal: WorkerCompletion | null = null
  private faultError: WorkerHostError | null = null
  private receiving: number = 0
  private readonly stopTimers: Map<string, number> = new Map<string, number>()

  constructor(transport: WorkerHostTransport | null = null,
      flags: WorkerRuntimeFlags = { vmJournal: true, journalMode: 'JOURNAL' },
      idleGraceMs: number = WORKER_IDLE_GRACE_MS, gateEnv: ActorEnv = new RealActorEnv()) {
    this.transport = transport
    this.flags = flags
    this.idleGraceMs = idleGraceMs
    this.gateEnv = gateEnv
  }

  /** True once dispose() has finished: the pool then creates a new host. */
  retired(): boolean {
    return this.disposal !== null && this.disposal.resolve === null && this.records.size === 0
  }

  whenIdle(): Promise<void> {
    if (this.isIdle() && (this.disposal === null || this.records.size === 0)) { return Promise.resolve() }
    return new Promise<void>((resolve) => { this.idleWaiters.push(resolve) })
  }

  private isIdle(): boolean {
    if (this.receiving !== 0) { return false }
    for (let record of this.records.values()) {
      if (record.state === 'STARTING' || record.state === 'STOPPING' || record.held.length > 0 ||
          record.inputCompleted < record.inputSent || record.criticalConsumed < record.criticalSent) {
        return false
      }
    }
    return true
  }

  private settleIdle(): void {
    if (!this.isIdle()) { return }
    if (this.disposal !== null && this.records.size > 0) {
      this.records.forEach((record: WorkerActorRecord): void => { this.beginStop(record) })
      return
    }
    let waiters = this.idleWaiters
    this.idleWaiters = []
    for (let resolve of waiters) { resolve() }
    this.finishDispose()
  }

  dispose(): Promise<void> {
    if (this.disposal !== null) { return this.disposal.promise }
    let disposal = new WorkerCompletion()
    this.disposal = disposal
    this.records.forEach((record: WorkerActorRecord): void => {
      this.clearIdle(record.appId)
      if (record.state === 'STARTING' && !record.spawnPosted) {
        this.failActivation(record, this.activations.get(record.appId), new WorkerHostError('ACTOR_NOT_READY'))
      } else if (record.state !== 'STOPPING') {
        this.armStopTimer(record)
      }
    })
    this.settleIdle()
    return disposal.promise
  }

  private finishDispose(error?: WorkerHostError): void {
    let disposal = this.disposal
    if (disposal === null || disposal.resolve === null) { return }
    let resolve = disposal.resolve
    let reject = disposal.reject
    disposal.resolve = null
    disposal.reject = null
    if (error !== undefined) { reject?.(error); return }
    try {
      if (this.faultError === null) { this.transport?.terminate?.() }
      resolve()
    } catch (failure) {
      reject?.(new WorkerHostError('HOST_WORKER_TERMINATE_FAILED',
        failure instanceof Error ? failure.message : 'HOST_WORKER_TERMINATE_FAILED'))
    }
  }

  async acquire(appId: string, program: ProgramRef, options: AcquireOptions,
      subscriber: AppSubscriber): Promise<ActorHandle> {
    if (this.disposal !== null || appId.length === 0 || program.vbc2.length === 0) {
      throw new WorkerHostError('ACTOR_NOT_READY')
    }
    if (options.mode === 'LIVE_PERSISTENT') {
      throw new WorkerHostError('HOST_MODE_NOT_ALLOWED')
    }
    this.checkSlotFault()
    let existing = this.records.get(appId)
    if (existing !== undefined) {
      if (existing.subscriber !== subscriber) { throw new WorkerHostError('SUBSCRIBER_CONFLICT') }
      if (existing.state !== 'STARTING' && existing.state !== 'READY' && existing.state !== 'IDLE') {
        throw new WorkerHostError('ACTOR_NOT_READY')
      }
      if (existing.stamp !== program.stamp || existing.programHash !== program.programHash ||
          existing.mode !== options.mode || existing.seedState !== options.seedState) {
        throw new WorkerHostError('APP_ID_CONFLICT')
      }
      this.clearIdle(existing.appId)
      existing.orderingSegment++
      let handle = this.openLease(existing)
      if (existing.state === 'IDLE') {
        existing.state = 'READY'
        this.replayFrame(existing, handle)
      }
      if (existing.state === 'STARTING') {
        let activation = this.activations.get(appId)
        if (activation === undefined) {
          existing.leases.delete(handle.leaseId)
          throw new WorkerHostError('ACTOR_NOT_READY')
        }
        try {
          await activation.promise
        } catch (error) {
          existing.leases.delete(handle.leaseId)
          throw error as Error
        }
      }
      this.checkSlotFault()
      if (this.disposal !== null) { throw new WorkerHostError('ACTOR_NOT_READY') }
      return handle
    }
    if (this.records.size >= MAX_ACTORS_PER_WORKER) { throw new WorkerHostError('HOST_WORKER_BUSY') }
    let transport = this.transport
    if (transport === null) { throw new WorkerHostError('HOST_WORKER_UNAVAILABLE') }
    let spawnId = 'spawn:' + (++nextWorkerSpawn).toString()
    let record = new WorkerActorRecord(appId, 1, options, program, subscriber)
    this.records.set(appId, record)
    record.spawnId = spawnId
    let activation = new WorkerCompletion()
    this.activations.set(appId, activation)
    let failureCode = 'HOST_WORKER_UNAVAILABLE'
    let handle: ActorHandle
    try {
      handle = this.openLease(record)
      this.syncActors()
      let spawn: WorkerSpawn = {
        type: 'SPAWN', appId, spawnId, vmGenerationHint: 1, mode: options.mode,
        program: { vbc2: program.vbc2, stamp: program.stamp, programHash: program.programHash },
        persistKey: '',
        seedState: options.seedState, flags: this.flags
      }
      await Promise.race([transport.whenReady(), activation.promise])
      this.checkSlotFault()
      if (this.records.get(appId) !== record) { await activation.promise }
      failureCode = 'HOST_WORKER_POST_FAILED'
      record.spawnPosted = true
      if (!transport.post(spawn)) { throw new WorkerHostError(failureCode) }
      await activation.promise
      this.checkSlotFault()
    } catch (error) {
      let failure = this.faultError ?? (error instanceof WorkerHostError ? error :
        new WorkerHostError(failureCode, error instanceof Error ? error.message : failureCode))
      this.failActivation(record, activation, failure)
      throw failure
    }
    if (this.disposal !== null) { throw new WorkerHostError('ACTOR_NOT_READY') }
    return handle
  }

  private failActivation(record: WorkerActorRecord, activation: WorkerCompletion | undefined,
      error: WorkerHostError): void {
    activation?.reject?.(error)
    if (this.records.get(record.appId) !== record) { return }
    this.activations.delete(record.appId)
    this.records.delete(record.appId)
    this.clearStopTimer(record.appId)
    record.leases.clear()
    safe(() => this.clearFrameGate(record))
    safe(() => this.syncActors())
    this.settleIdle()
  }

  promote(handle: ActorHandle, _mode: RuntimeMode, _persistKey: string): Promise<ActorHandle> {
    return Promise.reject(new WorkerHostError(this.unsupportedOperation(handle).reason))
  }

  replaceProgram(handle: ActorHandle, _program: ProgramRef, _options: AcquireOptions): Promise<ActorHandle> {
    return Promise.reject(new WorkerHostError(this.unsupportedOperation(handle).reason))
  }

  release(handle: ActorHandle, _options?: ReleaseOptions): Promise<void> {
    let previous = this.releases.get(handle)
    if (previous !== undefined) { return previous }
    let record = this.records.get(handle.appId)
    if (record === undefined || record.vmGeneration !== handle.vmGeneration) {
      if (this.faultError !== null && this.faultedHandles.has(handle)) {
        let failed = Promise.reject<void>(this.faultError)
        this.releases.set(handle, failed)
        return failed
      }
      return Promise.reject(new WorkerHostError('INVALID_HANDLE'))
    }
    let lease = record.leases.get(handle.leaseId)
    if (lease === undefined) { return Promise.reject(new WorkerHostError('INVALID_HANDLE')) }
    let release = lease.release
    if (release === null) {
      lease.state = 'CLOSING'
      record.orderingSegment++
      release = new WorkerRelease(record)
      lease.release = release
    }
    this.releases.set(lease.handle, release.promise)
    this.releases.set(handle, release.promise)
    this.settleReleases(record)
    return release.promise
  }

  private settleReleases(record: WorkerActorRecord): void {
    let removed = false
    record.leases.forEach((lease: WorkerLease, leaseId: string): void => {
      let release = lease.release
      if (release === null || record.inputCompleted < release.input || record.criticalConsumed < release.critical) {
        return
      }
      record.leases.delete(leaseId)
      release.resolve?.()
      release.resolve = null
      removed = true
    })
    if (removed && record.leases.size === 0) {
      if (record.state === 'READY') { record.state = 'IDLE' }
      if (this.disposal === null && (record.state === 'IDLE' || record.state === 'ACTOR_FAULTED')) {
        this.armIdle(record)
      }
    }
  }

  /** Every non-handshake message of the current epoch, as delivered by WorkerSlot.onMessage. */
  receive(message: Object): void {
    this.receiving++
    try {
      let type = messageType(message)
      if (type === 'FRAME') { this.receiveFrame(message); return }
      if (type === 'READY') { this.receiveReady(message); return }
      if (type === 'SPAWN_FAILED') { this.receiveSpawnFailed(message); return }
      if (type === 'CONSUMED') { this.receiveConsumed(message); return }
      if (type === 'ERROR') { this.receiveError(message); return }
      if (type === 'STOPPED') { this.receiveStopped(message); return }
    } finally {
      this.receiving--
      this.settleIdle()
    }
  }

  record(appId: string): WorkerActorRecord | undefined {
    return this.records.get(appId)
  }

  private openLease(record: WorkerActorRecord): ActorHandle {
    let handle: ActorHandle = { appId: record.appId, vmGeneration: record.vmGeneration,
      leaseId: 'worker-lease:' + (++nextWorkerLease).toString() }
    record.leases.set(handle.leaseId, new WorkerLease(handle, record))
    return handle
  }

  postInput(handle: ActorHandle, input: InputEvent): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    if (input.appId !== handle.appId || input.vmGeneration !== handle.vmGeneration) {
      return { status: 'REJECTED', reason: 'STALE_EVENT' }
    }
    if (input.kind !== 'HANDLER' && input.kind !== 'FIELD' && input.kind !== 'BACK' && input.kind !== 'SCENE' &&
        input.kind !== 'SURFACE_DOWN' && input.kind !== 'SURFACE_MOVE' &&
        input.kind !== 'SURFACE_UP' && input.kind !== 'SURFACE_CANCEL') {
      return { status: 'REJECTED', reason: 'INVALID_INPUT' }
    }
    if (!this.validPayload(input.payload) || typeof input.action !== 'string' || input.action.length === 0 ||
         typeof input.persist !== 'boolean' || !Array.isArray(input.draws) ||
         (input.kind === 'SCENE' && input.payload.kind !== 'SCENE') ||
        (input.skipIfSame !== undefined && typeof input.skipIfSame !== 'boolean')) {
      return { status: 'REJECTED', reason: 'INVALID_INPUT' }
    }
    return this.admitInput(this.records.get(handle.appId)!, handle.leaseId, input)
  }

  postSurfaceFrame(handle: ActorHandle, _frame: SurfaceFrameEvent): AdmissionResult {
    return this.unsupportedOperation(handle)
  }

  requestView(handle: ActorHandle): AdmissionResult {
    return this.unsupportedOperation(handle)
  }

  requestDraw(handle: ActorHandle, draws: DrawRequest[]): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    if (draws.length === 0) { return { status: 'ACCEPTED' } }
    return { status: 'REJECTED', reason: 'HOST_OPERATION_UNSUPPORTED' }
  }

  completeTickerFlush(handle: ActorHandle, _tickRequestId: string): AdmissionResult {
    return this.unsupportedOperation(handle)
  }

  postRefresh(handle: ActorHandle, source: 'APP'): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    if (source !== 'APP') { return { status: 'REJECTED', reason: 'INVALID_SOURCE' } }
    return { status: 'REJECTED', reason: 'HOST_OPERATION_UNSUPPORTED' }
  }

  postEffectResult(handle: ActorHandle, _effectId: number, _text: string): AdmissionResult {
    return this.unsupportedOperation(handle)
  }

  stopTickers(handle: ActorHandle, _hold?: boolean): void {
    throw new WorkerHostError(this.unsupportedOperation(handle).reason)
  }

  acquireWidgetAction(_program: ProgramRef, _options: AcquireOptions, _action: WidgetAction,
      _dependencies: HostWidgetActionDependencies,
      _protection?: 'REQUIRED' | 'CALL_BEST_EFFORT'): Promise<AdmissionResult> {
    return Promise.resolve<AdmissionResult>({ status: 'REJECTED', reason: 'HOST_OPERATION_UNSUPPORTED' })
  }

  postWidgetAction(handle: ActorHandle, _action: WidgetAction,
      _dependencies: HostWidgetActionDependencies): AdmissionResult {
    return this.unsupportedOperation(handle)
  }

  configureAppRefreshCoverage(_coverage: (appId: string) => Promise<boolean>): void {}

  postAppRefresh(_projectId: string, _resolveTarget: () => Promise<WidgetActionTarget | null>,
      _isCurrent: () => boolean): void {}

  whenAppRefreshSettled(_projectId: string): Promise<void> { return Promise.resolve() }

  committedState(_appId: string): StateSnapshot | null | undefined { return undefined }

  requestSnapshot(handle: ActorHandle): Promise<string> {
    return Promise.reject(new WorkerHostError(this.unsupportedOperation(handle).reason))
  }

  checkpointBackground(): Promise<void> { return Promise.resolve() }

  pause(handle: ActorHandle, _reason: PauseReason): void {
    throw new WorkerHostError(this.unsupportedOperation(handle).reason)
  }

  resume(handle: ActorHandle): void {
    throw new WorkerHostError(this.unsupportedOperation(handle).reason)
  }

  notifyComposition(handle: ActorHandle, _composing: boolean): void {
    throw new WorkerHostError(this.unsupportedOperation(handle).reason)
  }

  notifyEdits(handle: ActorHandle, _state: EditsState): void {
    throw new WorkerHostError(this.unsupportedOperation(handle).reason)
  }

  private unsupportedOperation(handle: ActorHandle): RejectedAdmission {
    return this.rejection(handle) ?? { status: 'REJECTED', reason: 'HOST_OPERATION_UNSUPPORTED' }
  }

  /**
   * §6.3: cumulative per actor, sent minus consumed. Releasing a limit calls `onMailboxWritable` once;
   * it never admits work by itself.
   */
  consumed(appId: string, inputConsumed: number, criticalConsumed: number, inputCompleted: number): void {
    let record = this.records.get(appId)
    if (record === undefined) { return }
    if (!Number.isSafeInteger(inputConsumed) || inputConsumed < 0 || inputConsumed > record.inputSent ||
        !Number.isSafeInteger(criticalConsumed) || criticalConsumed < 0 || criticalConsumed > record.criticalSent ||
        !Number.isSafeInteger(inputCompleted) || inputCompleted < 0 || inputCompleted > inputConsumed) {
      return
    }
    record.inputConsumed = Math.max(record.inputConsumed, inputConsumed)
    record.criticalConsumed = Math.max(record.criticalConsumed, criticalConsumed)
    record.inputCompleted = Math.max(record.inputCompleted, inputCompleted)
    this.settleReleases(record)
    let inputWasAtLimit = record.inputAtLimit
    let criticalWasAtLimit = record.criticalAtLimit
    record.inputAtLimit = record.inFlightInput() >= MAILBOX_INPUT_SLOTS
    record.criticalAtLimit = record.inFlightCritical() >= MAILBOX_CRITICAL_SLOTS
    let released = (inputWasAtLimit && !record.inputAtLimit) ||
      (criticalWasAtLimit && !record.criticalAtLimit)
    if (released && this.disposal === null && this.activeLeases(record) > 0) {
      const subscriber = record.subscriber
      safe(() => subscriber.onMailboxWritable())
    }
    this.settleIdle()
  }

  private receiveFrame(message: Object): void {
    let appId = stringField(message, 'appId')
    const record = this.records.get(appId)
    const sequence = numberField(message, 'frameSeq')
    if (record === undefined || !Number.isSafeInteger(sequence) || sequence < 1 ||
        !this.acceptFrameIdentity(record, message, true) || sequence <= record.receivedFrameSeq) { return }
    record.receivedFrameSeq = sequence
    const ack: WorkerFrameAck = { type: 'FRAME_ACK', appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration, frameSeq: sequence }
    // A released subscriber gets no callbacks, but the frame is still decoded for the cache.
    const attached = record.leases.size > 0
    const frame = decodeWorkerFrame(message)
    const subscriber = record.subscriber
    if (frame === null || frame.runtimeMode !== record.mode) {
      const applied = numberField(message, 'appliedSeq')
      if (attached && Number.isSafeInteger(applied) && applied > 0 && applied <= record.nextInputSeq) {
        safe(() => subscriber.onError('host', 'HOST_FRAME_DECODE', applied))
      } else if (attached) {
        safe(() => subscriber.onError('host', 'HOST_FRAME_DECODE'))
      }
    } else {
      record.deliveredFrameSeq = sequence
      this.cacheFrame(record, frame)
      if (attached) { safe(() => subscriber.onViewFrame(frame)) }
    }
    if (this.records.get(appId) !== record) { return }
    if (!this.send(ack)) { this.faultSlot(record, 'HOST_WORKER_POST_FAILED'); return }
    record.settledFrameSeq = Math.max(record.settledFrameSeq, sequence)
    if (record.state === 'STARTING' && record.deliveredFrameSeq === 0) {
      this.failStartupFrame(record)
      return
    }
    this.drainFrameGate(record)
  }

  /** §12.1: a draw-only frame is merged into the cached view, not stored in its place. */
  private cacheFrame(record: WorkerActorRecord, frame: UiFrame): void {
    let previous = record.lastFrame
    let view = frame.view
    let gfx = frame.gfx
    let scenes = frame.scenes
    if (view === null && previous !== null) {
      view = previous.view
      scenes = previous.scenes
      gfx = previous.gfx.filter((old: Object): boolean =>
        !frame.gfx.some((next: Object): boolean => numberField(next, 'nodeId') === numberField(old, 'nodeId')))
        .concat(frame.gfx)
    }
    record.lastFrame = { appId: frame.appId, vmGeneration: frame.vmGeneration, frameSeq: frame.frameSeq,
      appliedSeq: frame.appliedSeq, reveal: false, view: view, gfx: gfx, timing: [],
      runtimeMode: frame.runtimeMode, stateRevision: frame.stateRevision, scenes: scenes }
  }

  /** After acquire has returned the handle; a component that already saw this frameSeq ignores it. */
  private replayFrame(record: WorkerActorRecord, handle: ActorHandle): void {
    setTimeout((): void => {
      let frame = record.lastFrame
      let lease = record.leases.get(handle.leaseId)
      if (frame === null || this.disposal !== null || this.records.get(record.appId) !== record ||
          lease === undefined || lease.state !== 'ACTIVE') { return }
      safe(() => record.subscriber.onViewFrame(frame!))
    }, 0)
  }

  private failStartupFrame(record: WorkerActorRecord): void {
    let destroy: WorkerDestroyMessage = { type: 'DESTROY', appId: record.appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration }
    if (!this.send(destroy)) { this.faultSlot(record, 'HOST_WORKER_POST_FAILED'); return }
    this.failActivation(record, this.activations.get(record.appId), new WorkerHostError('HOST_FRAME_DECODE'))
  }

  private acceptFrameIdentity(record: WorkerActorRecord, message: Object, mayPin: boolean): boolean {
    if (record.state === 'FAULTED' || record.state === 'GONE' ||
        record.spawnId !== stringField(message, 'spawnId')) { return false }
    let generation = numberField(message, 'vmGeneration')
    if (!Number.isSafeInteger(generation) || generation < record.vmGeneration) { return false }
    if (mayPin && record.state === 'STARTING' && !record.generationPinned) {
      this.adoptGeneration(record, generation)
      record.generationPinned = true
    }
    return generation === record.vmGeneration
  }

  private receiveReady(message: Object): void {
    let record = this.records.get(stringField(message, 'appId'))
    let first = numberField(message, 'firstFrameSeq')
    if (record === undefined || record.state !== 'STARTING' || record.readyQueued ||
        !Number.isSafeInteger(first) || first < 1 || !this.acceptFrameIdentity(record, message, true)) { return }
    record.readyQueued = true
    this.queueFrameMessage(record, message, first)
  }

  private queueFrameMessage(record: WorkerActorRecord, message: Object, sequence: number): void {
    if (record.held.length === 0 && sequence <= record.settledFrameSeq) {
      this.deliverControl(record, message)
      return
    }
    if (record.held.length >= MAX_HELD_FRAME_MESSAGES) {
      this.faultSlot(record, 'HOST_FRAME_GATE_OVERFLOW')
      return
    }
    record.held.push(new HeldFrameMessage(message, sequence, this.gateEnv.now() + FRAME_GATE_TIMEOUT_MS))
    if (record.held.length === 1) { this.armFrameGate(record) }
  }

  private drainFrameGate(record: WorkerActorRecord): void {
    if (record.held.length === 0) { return }
    while (record.held.length > 0 && record.held[0].sequence <= record.settledFrameSeq) {
      this.deliverControl(record, record.held.shift()!.message)
    }
    this.armFrameGate(record)
  }

  private armFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.spawnId)
    if (record.held.length === 0) { return }
    let remaining = record.held[0].deadline - this.gateEnv.now()
    if (remaining <= 0) { this.faultSlot(record, 'HOST_FRAME_GATE_TIMEOUT'); return }
    this.gateEnv.startTimer(record.spawnId, remaining, (): void => {
      this.faultSlot(record, 'HOST_FRAME_GATE_TIMEOUT')
    })
  }

  private clearFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.spawnId)
    record.held.length = 0
  }

  private deliverControl(record: WorkerActorRecord, message: Object): void {
    if (messageType(message) === 'ERROR') { this.deliverError(record, message); return }
    if (record.state !== 'STARTING') { return }
    if (record.deliveredFrameSeq < numberField(message, 'firstFrameSeq')) {
      this.failStartupFrame(record)
      return
    }
    record.state = 'READY'
    let activation = this.activations.get(record.appId)
    this.activations.delete(record.appId)
    activation?.resolve?.()
  }

  private receiveSpawnFailed(message: Object): void {
    let appId = stringField(message, 'appId')
    let record = this.records.get(appId)
    if (record === undefined || record.state !== 'STARTING' ||
        record.spawnId !== stringField(message, 'spawnId')) { return }
    let code = stringField(message, 'message')
    this.failActivation(record, this.activations.get(appId),
      new WorkerHostError(code, stringField(message, 'kind') + ': ' + code))
  }

  private receiveConsumed(message: Object): void {
    this.consumed(stringField(message, 'appId'), numberField(message, 'input'),
      numberField(message, 'critical'), numberField(message, 'inputCompleted'))
  }

  private receiveError(message: Object): void {
    let record = this.records.get(stringField(message, 'appId'))
    let after = numberField(message, 'afterFrameSeq')
    if (record === undefined || !Number.isSafeInteger(after) || after < 0 ||
        !this.acceptFrameIdentity(record, message, false)) { return }
    this.queueFrameMessage(record, message, after)
  }

  private deliverError(record: WorkerActorRecord, message: Object): void {
    if (field(message, 'fatal') === true && record.state === 'READY') { record.state = 'ACTOR_FAULTED' }
    let inputSeq = numberField(message, 'inputSeq')
    let subscriber = record.subscriber
    let kind = stringField(message, 'kind')
    let text = stringField(message, 'message')
    if (Number.isSafeInteger(inputSeq)) {
      safe(() => subscriber.onError(kind, text, inputSeq))
    } else {
      safe(() => subscriber.onError(kind, text))
    }
  }

  private receiveStopped(message: Object): void {
    let record = this.records.get(stringField(message, 'appId'))
    if (record === undefined || record.state !== 'STOPPING' || stringField(message, 'spawnId') !== record.spawnId ||
        numberField(message, 'vmGeneration') !== record.vmGeneration) { return }
    this.clearStopTimer(record.appId)
    let destroy: WorkerDestroyMessage = { type: 'DESTROY', appId: record.appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration }
    if (!this.send(destroy)) {
      this.faultSlot(record, 'HOST_WORKER_POST_FAILED')
      return
    }
    record.state = 'GONE'
    record.leases.clear()
    this.clearFrameGate(record)
    this.records.delete(record.appId)
    safe(() => this.syncActors())
  }

  private adoptGeneration(record: WorkerActorRecord, generation: number): void {
    if (!Number.isSafeInteger(generation) || generation < 1 || generation === record.vmGeneration) { return }
    record.vmGeneration = generation
    // frameSeq restarts with a generation, and the cached view belongs to the old one.
    record.receivedFrameSeq = 0
    record.settledFrameSeq = 0
    record.deliveredFrameSeq = 0
    record.lastFrame = null
    record.leases.forEach((lease: WorkerLease): void => { lease.handle.vmGeneration = generation })
  }

  private armIdle(record: WorkerActorRecord): void {
    this.clearIdle(record.appId)
    let timer = setTimeout((): void => {
      if (this.records.get(record.appId) !== record) { return }
      this.idleTimers.delete(record.appId)
      if ((record.state !== 'IDLE' && record.state !== 'ACTOR_FAULTED') || record.leases.size !== 0) { return }
      this.beginStop(record)
    }, this.idleGraceMs)
    this.idleTimers.set(record.appId, timer)
  }

  private beginStop(record: WorkerActorRecord): void {
    record.state = 'STOPPING'
    let quiesce: WorkerQuiesce = { type: 'QUIESCE', appId: record.appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration }
    this.armStopTimer(record)
    if (!this.send(quiesce)) { this.faultSlot(record, 'HOST_WORKER_POST_FAILED') }
  }

  private armStopTimer(record: WorkerActorRecord): void {
    this.clearStopTimer(record.appId)
    this.stopTimers.set(record.appId, setTimeout((): void => {
      this.stopTimers.delete(record.appId)
      this.faultSlot(record, 'HOST_WORKER_TERMINATE_TIMEOUT')
    }, GRACEFUL_TERMINATE_TIMEOUT_MS))
  }

  private clearStopTimer(appId: string): void {
    let timer = this.stopTimers.get(appId)
    if (timer !== undefined) {
      clearTimeout(timer)
      this.stopTimers.delete(appId)
    }
  }

  private checkSlotFault(): void {
    const error = this.faultError
    if (error !== null) { throw new WorkerHostError(error.code) }
  }

  private faultSlot(record: WorkerActorRecord, code: string): void {
    if (this.records.get(record.appId) !== record || this.faultError !== null) { return }
    let transport = this.transport
    if (transport?.fault !== undefined) { safe(() => transport?.fault!(code)) }
    else { safe(() => transport?.terminate?.()) }
    this.workerFault(code)
  }

  workerFault(code: string): void {
    if (this.faultError !== null) { return }
    let error = new WorkerHostError(code)
    this.faultError = error
    let records = Array.from(this.records.values())
    this.records.clear()
    for (let record of records) {
      record.state = 'FAULTED'
      this.clearStopTimer(record.appId)
      this.clearIdle(record.appId)
      this.clearFrameGate(record)
      this.activations.get(record.appId)?.reject?.(error)
      record.leases.forEach((lease: WorkerLease): void => {
        this.faultedHandles.add(lease.handle)
        lease.release?.reject?.(error)
      })
      record.leases.clear()
    }
    this.activations.clear()
    this.finishDispose(error)
    safe(() => this.syncActors())
    for (let record of records) {
      safe(() => record.subscriber.onError('host', code))
    }
    this.settleIdle()
  }

  private activeLeases(record: WorkerActorRecord): number {
    let active = 0
    record.leases.forEach((lease: WorkerLease): void => {
      if (lease.state === 'ACTIVE') { active++ }
    })
    return active
  }

  private clearIdle(appId: string): void {
    let timer = this.idleTimers.get(appId)
    if (timer !== undefined) {
      clearTimeout(timer)
      this.idleTimers.delete(appId)
    }
  }

  private send(message: Object): boolean {
    try { return this.transport !== null && this.transport.post(message) }
    catch (_) { return false }
  }

  private syncActors(): void {
    if (this.transport !== null && this.transport.setActorCount !== undefined) {
      this.transport.setActorCount(this.records.size)
    }
  }

  private rejection(handle: ActorHandle): RejectedAdmission | null {
    if (this.faultedHandles.has(handle)) { return { status: 'REJECTED', reason: 'FAULTED' } }
    let record = this.records.get(handle.appId)
    if (record === undefined) { return { status: 'REJECTED', reason: 'STALE_HANDLE' } }
    let lease = record.leases.get(handle.leaseId)
    if (lease === undefined || lease.record !== record ||
        lease.handle.appId !== handle.appId ||
        lease.handle.vmGeneration !== handle.vmGeneration ||
        record.vmGeneration !== handle.vmGeneration) {
      return { status: 'REJECTED', reason: 'STALE_HANDLE' }
    }
    if (this.disposal !== null || lease.state === 'CLOSING') {
      return { status: 'REJECTED', reason: 'LEASE_CLOSING' }
    }
    if (record.state === 'FAULTED' || record.state === 'ACTOR_FAULTED') {
      return { status: 'REJECTED', reason: 'FAULTED' }
    }
    if (record.state === 'GONE') { return { status: 'REJECTED', reason: 'NO_ACTOR' } }
    if (record.mode === 'PREVIEW') { return { status: 'REJECTED', reason: 'PREVIEW_INERT' } }
    return null
  }

  private admitInput(record: WorkerActorRecord, leaseId: string, input: InputEvent): AdmissionResult {
    if (record.inFlightInput() >= MAILBOX_INPUT_SLOTS) {
      record.inputAtLimit = true
      return { status: 'BACKPRESSURE' }
    }
    let ordered = input.kind !== 'SURFACE_MOVE'
    let inputSeq = ordered ? record.nextInputSeq + 1 : 0
    let copy = this.copyInput(input)
    let message: WorkerInput = {
      type: 'INPUT', appId: record.appId, vmGeneration: record.vmGeneration, leaseId: leaseId,
      orderingSegment: record.orderingSegment, inputSeq: inputSeq,
      kind: copy.kind, action: copy.action, payload: copy.payload,
      persist: copy.persist, draws: copy.draws
    }
    if (copy.skipIfSame !== undefined) { message.skipIfSame = copy.skipIfSame }
    if (!this.send(message)) { return { status: 'REJECTED', reason: 'HOST_WORKER_POST_FAILED' } }
    record.inputSent++
    record.inputAtLimit = record.inFlightInput() >= MAILBOX_INPUT_SLOTS
    if (ordered) {
      record.orderingSegment++
      record.nextInputSeq = inputSeq
      return { status: 'ACCEPTED', inputSeq: inputSeq }
    }
    return { status: 'ACCEPTED' }
  }

  private copyDraws(draws: DrawRequest[]): DrawRequest[] {
    return draws.map((draw: DrawRequest): DrawRequest => ({ nodeId: draw.nodeId, entry: draw.entry,
      surfaceRevision: draw.surfaceRevision }))
  }

  private copyInput(input: InputEvent): InputEvent {
    let payload: InputPayload = {
      kind: input.payload.kind, num: input.payload.num, str: input.payload.str,
      bool: input.payload.bool, phase: input.payload.phase, id: input.payload.id,
      x: input.payload.x, y: input.payload.y
    }
    if (input.payload.scene !== undefined) {
      let scene = input.payload.scene
      payload.scene = { kind: scene.kind, body: scene.body, other: scene.other,
        x: scene.x, y: scene.y, z: scene.z, speed: scene.speed,
        bodies: scene.bodies.slice(), values: scene.values.slice(),
        dir: scene.dir === undefined ? undefined : scene.dir.slice() }
    }
    return {
      appId: input.appId, vmGeneration: input.vmGeneration, kind: input.kind,
      action: input.action, payload: payload, persist: input.persist,
      draws: this.copyDraws(input.draws), skipIfSame: input.skipIfSame
    }
  }

  private validScene(scene: SceneEventPayload | undefined): boolean {
    if (scene === undefined || scene === null || typeof scene !== 'object' ||
        typeof scene.kind !== 'string' || typeof scene.body !== 'string' || typeof scene.other !== 'string' ||
        typeof scene.x !== 'number' || !Number.isFinite(scene.x) ||
        typeof scene.y !== 'number' || !Number.isFinite(scene.y) ||
        typeof scene.z !== 'number' || !Number.isFinite(scene.z) ||
        typeof scene.speed !== 'number' || !Number.isFinite(scene.speed) ||
        !Array.isArray(scene.bodies) || !Array.isArray(scene.values)) { return false }
    for (let body of scene.bodies) { if (typeof body !== 'string') { return false } }
    for (let value of scene.values) {
      if (typeof value !== 'number' || !Number.isFinite(value)) { return false }
    }
    if (scene.dir !== undefined) {
      if (!Array.isArray(scene.dir)) { return false }
      for (let value of scene.dir) {
        if (typeof value !== 'number' || !Number.isFinite(value)) { return false }
      }
    }
    return true
  }

  private validPayload(payload: InputPayload): boolean {
    if (payload === null || payload === undefined ||
        (payload.scene !== undefined && !this.validScene(payload.scene))) { return false }
    if (payload.kind === 'SCENE') { return this.validScene(payload.scene) }
    return payload.kind === 'NONE' || payload.kind === 'NUMBER' || payload.kind === 'STRING' ||
      payload.kind === 'BOOLEAN' || payload.kind === 'POINTER'
  }
}
