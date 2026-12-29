import { FRAME_GATE_TIMEOUT_MS, GRACEFUL_TERMINATE_TIMEOUT_MS, MAILBOX_CRITICAL_SLOTS, MAILBOX_INPUT_SLOTS,
  MAX_ACTORS_PER_WORKER, MAX_HELD_FRAME_MESSAGES, SURFACE_FRAME_ELAPSED_CAP_MS, SURFACE_RESUME_ELAPSED_CAP_MS,
  MAX_PENDING_BARRIERS, MAX_PENDING_EFFECTS, MAX_PENDING_TICK_REQUESTS,
  TICK_FLUSH_TIMEOUT_MS, WORKER_IDLE_GRACE_MS } from './HostPolicy'
import { CommitPolicy } from './CommitPolicy'
import { statePayloadBytes, statePayloadHash } from './StateFileFormat'
import { widgetBackground } from './WidgetBackground'
import { STATE_MAX_BYTES } from './shared/Limits'
import { RealActorEnv } from './shared/ActorEnv'
import type { ActorEnv } from './shared/ActorEnv'
import { isStateFixtureAppId } from './worker/StateFixture'
import type { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest, EditsState, InputEvent,
  InputPayload, PauseReason, ProgramRef, RejectedAdmission, RevisionedEffectRequest, RuntimeMode, SceneEventPayload,
  StateSnapshotEnvelope, SurfaceFrameEvent, UiFrame, WorkerDestroyMessage, WorkerFrameAck, WorkerQuiesce,
  WorkerRuntimeFlags, WorkerSpawn,  WorkerAttach, WorkerBarrierMessage, WorkerComposition, WorkerEdits,
  WorkerEffectResultMessage, WorkerHandoff, WorkerInputMessage, WorkerPause, WorkerPromote, WorkerRefresh,
  WorkerReplaceProgram, WorkerRequestDraw, WorkerRequestView, WorkerResume, WorkerRoute, WorkerStopTickers,
  WorkerSurfaceFrame, WorkerTickMessage } from './shared/Messages'
import type { TickerDue } from './shared/ActorPorts'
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
let nextWorkerApp: number = 0
let nextWorkerGate: number = 0

/** The transport a ready WorkerSlot provides; an adapter keeps the nominal boundary explicit. */
export interface WorkerHostTransport {
  whenReady(): Promise<void>
  post(message: Object): boolean
  /** §5.1: keeps the slot's idle-worker TTL from retiring a slot that still owns actors. */
  setActorCount?(count: number): void
  terminate?(): void
  fault?(reason: string): void
  reserveWriter?(persistKey: string): boolean
  releaseWriter?(persistKey: string): void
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
  release: WorkerBarrier | null = null
  paused: boolean = false
  resumeFramePending: boolean = false
  pauseRequest: Object | null = null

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
  readonly persistKey: string
  readonly subscriber: AppSubscriber
  writerReserved: boolean = false
  transition: WorkerTransition | null = null
  candidateFor: WorkerTransition | null = null
  readonly transitionFrames: UiFrame[] = []
  replayingTransitionFrames: boolean = false
  readonly barriers: Map<number, WorkerBarrier> = new Map<number, WorkerBarrier>()
  ordinaryBarriers: number = 0
  nextBarrierId: number = 0
  readonly effects: Map<number, string> = new Map<number, string>()
  lastEffectId: number = 0
  readonly ticks: Map<string, WorkerTick> = new Map<string, WorkerTick>()
  readonly pauses: Map<string, WorkerCompletion> = new Map<string, WorkerCompletion>()
  snapshot: StateSnapshotEnvelope | null = null
  committed: StateSnapshot | null = null
  committedRevision: number = -1
  runtimeRetired: boolean = false
  stopped: boolean = false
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
  decodedFrameSeq: number = 0
  receivedFrameSeq: number = 0
  generationPinned: boolean = false
  /** §12.1: the latest accepted view, for a subscriber that attaches later. */
  lastFrame: UiFrame | null = null
  readyQueued: boolean = false
  startupFrameFailed: boolean = false
  readonly held: HeldFrameMessage[] = []
  drainingFrameGate: boolean = false
  readonly frameGateId: string = 'worker-frame-gate:' + (++nextWorkerGate).toString()
  stopEpoch: number = 0

  constructor(appId: string, vmGeneration: number, options: AcquireOptions, program: ProgramRef, subscriber: AppSubscriber) {
    this.appId = appId
    this.vmGeneration = vmGeneration
    this.mode = options.mode
    this.stamp = program.stamp
    this.programHash = program.programHash
    this.seedState = options.seedState
    this.persistKey = options.persistKey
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

class PauseRequest {}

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

class WorkerBarrier {
  readonly lease: WorkerLease
  readonly kind: 'SNAPSHOT' | 'RELEASE'
  readonly saveState: boolean
  readonly complete: (encoded?: string) => void
  readonly reject: (error: WorkerHostError) => void
  promise: Promise<void> | null = null
  inputSeqAtPost: number = 0

  constructor(lease: WorkerLease, kind: 'SNAPSHOT' | 'RELEASE', saveState: boolean,
      complete: (encoded?: string) => void, reject: (error: WorkerHostError) => void) {
    this.lease = lease
    this.kind = kind
    this.saveState = saveState
    this.complete = complete
    this.reject = reject
  }
}

class WorkerTick {
  readonly leaseId: string
  readonly stopEpoch: number
  readonly deadline: number

  constructor(leaseId: string, stopEpoch: number, deadline: number) {
    this.leaseId = leaseId
    this.stopEpoch = stopEpoch
    this.deadline = deadline
  }
}

class WorkerTransition {
  readonly source: WorkerActorRecord
  readonly candidate: WorkerActorRecord
  readonly lease: WorkerLease
  readonly kind: 'REPLACE' | 'PROMOTE'
  readonly promise: Promise<ActorHandle>
  credits: Object | null = null
  cutover: boolean = false
  readyAfter: number = 0
  replyDeadline: number = 0
  frameDeadline: number = 0
  resolve: ((handle: ActorHandle) => void) | null = null
  reject: ((error: WorkerHostError) => void) | null = null

  constructor(source: WorkerActorRecord, candidate: WorkerActorRecord, lease: WorkerLease,
      kind: 'REPLACE' | 'PROMOTE') {
    this.source = source
    this.candidate = candidate
    this.lease = lease
    this.kind = kind
    this.promise = new Promise<ActorHandle>((resolve, reject): void => {
      this.resolve = (handle: ActorHandle): void => { resolve(handle) }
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

/** UI-side actor proxy of §7.2–§7.4. */
export class WorkerHost implements ExecutionHost {
  private readonly records: Map<string, WorkerActorRecord> = new Map<string, WorkerActorRecord>()
  private readonly transport: WorkerHostTransport | null
  private readonly flags: WorkerRuntimeFlags
  private readonly idleGraceMs: number
  private readonly gateEnv: ActorEnv
  private readonly activations: Map<string, WorkerCompletion> = new Map<string, WorkerCompletion>()
  private readonly targets: Map<string, WorkerTransition> = new Map<string, WorkerTransition>()
  private backgroundCheckpoint: Promise<void> | null = null
  private readonly idleTimers: Map<string, number> = new Map<string, number>()
  private readonly releases: WeakMap<Object, Promise<void>> = new WeakMap<Object, Promise<void>>()
  private readonly faultedHandles: WeakSet<Object> = new WeakSet<Object>()
  private idleWaiters: (() => void)[] = []
  private disposal: WorkerCompletion | null = null
  private faultError: WorkerHostError | null = null
  private receiving: number = 0
  private readonly stopTimers: Map<string, number> = new Map<string, number>()
  private readonly onStateSaved: ((projectId: string) => void) | undefined

  constructor(transport: WorkerHostTransport | null = null,
      flags: WorkerRuntimeFlags = { vmJournal: true, journalMode: 'JOURNAL' },
      idleGraceMs: number = WORKER_IDLE_GRACE_MS, gateEnv: ActorEnv = new RealActorEnv(),
      onStateSaved?: (projectId: string) => void) {
    this.transport = transport
    this.flags = flags
    this.idleGraceMs = idleGraceMs
    this.gateEnv = gateEnv
    this.onStateSaved = onStateSaved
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
          record.state === 'TRANSITIONING' || record.barriers.size > 0 || record.pauses.size > 0 ||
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
      if (this.records.size > 0) { return }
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
      for (let id of Array.from(record.barriers.keys())) {
        let barrier = record.barriers.get(id)!
        if (barrier.kind === 'SNAPSHOT') { this.finishBarrier(record, id, new WorkerHostError('ACTOR_NOT_READY')) }
      }
      if (record.state === 'STARTING' && !record.spawnPosted) {
        this.failActivation(record, this.activations.get(record.appId), new WorkerHostError('ACTOR_NOT_READY'))
      } else if (record.state !== 'STOPPING' && !record.runtimeRetired) {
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
    options = this.copyOptions(options)
    if (options.mode === 'LIVE_PERSISTENT' &&
        (options.persistKey !== appId || !isStateFixtureAppId(appId) || this.transport?.reserveWriter === undefined)) {
      throw new WorkerHostError('HOST_MODE_NOT_ALLOWED')
    }
    this.checkSlotFault()
    if (this.targets.has(appId)) { throw new WorkerHostError('APP_ID_CONFLICT') }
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
      let handle = this.openLease(existing)
      if (existing.state === 'IDLE' || existing.state === 'READY') {
        if (!this.attach(existing, handle.leaseId)) {
          existing.leases.delete(handle.leaseId)
          throw new WorkerHostError('HOST_WORKER_POST_FAILED')
        }
        this.clearIdle(existing.appId)
        if (existing.state === 'IDLE') {
          existing.state = 'READY'
          this.replayFrame(existing, handle)
        }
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
        persistKey: options.persistKey,
        seedState: options.seedState, flags: this.flags
      }
      await Promise.race([transport.whenReady(), activation.promise])
      this.checkSlotFault()
      if (this.records.get(appId) !== record) { await activation.promise }
      if (options.mode === 'LIVE_PERSISTENT') {
        if (transport.reserveWriter?.(options.persistKey) !== true) { throw new WorkerHostError('HOST_MODE_NOT_ALLOWED') }
        record.writerReserved = true
      }
      failureCode = 'HOST_WORKER_POST_FAILED'
      record.spawnPosted = true
      if (!this.send(spawn)) { throw new WorkerHostError(failureCode) }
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
    this.releaseWriter(record)
    record.leases.clear()
    safe(() => this.clearFrameGate(record))
    safe(() => this.syncActors())
    this.settleIdle()
  }

  promote(handle: ActorHandle, mode: RuntimeMode, _persistKey: string): Promise<ActorHandle> {
    if (mode === 'LIVE_PERSISTENT') { return Promise.reject(new WorkerHostError('HOST_PROMOTE_UNSUPPORTED')) }
    return this.changeRuntime(handle, 'PROMOTE', null, { mode, persistKey: '', seedState: '' })
  }

  replaceProgram(handle: ActorHandle, program: ProgramRef, options: AcquireOptions): Promise<ActorHandle> {
    return this.changeRuntime(handle, 'REPLACE', program, this.copyOptions(options))
  }

  private changeRuntime(handle: ActorHandle, kind: 'PROMOTE' | 'REPLACE', program: ProgramRef | null,
      options: AcquireOptions): Promise<ActorHandle> {
    let rejected = this.rejection(handle, true)
    if (rejected !== null) { return Promise.reject(new WorkerHostError(rejected.reason)) }
    let source = this.records.get(handle.appId)!
    let lease = source.leases.get(handle.leaseId)!
    if (source.state !== 'READY' || source.replayingTransitionFrames) {
      return Promise.reject(new WorkerHostError('ACTOR_NOT_READY'))
    }
    if (source.leases.size !== 1) { return Promise.reject(new WorkerHostError('LEASE_CONFLICT')) }
    if (options.mode === 'PREVIEW' || options.mode === 'LIVE_EPHEMERAL') {
      if (kind === 'PROMOTE' && options.mode === source.mode) { return Promise.resolve(lease.handle) }
    } else if (options.mode !== 'LIVE_PERSISTENT' || !isStateFixtureAppId(options.persistKey) ||
        this.transport?.reserveWriter === undefined) {
      return Promise.reject(new WorkerHostError('HOST_MODE_NOT_ALLOWED'))
    }
    if (kind === 'PROMOTE' && source.mode === 'LIVE_PERSISTENT') {
      return Promise.reject(new WorkerHostError('HOST_PROMOTE_UNSUPPORTED'))
    }
    if (program !== null && program.vbc2.length === 0) {
      return Promise.reject(new WorkerHostError('ACTOR_NOT_READY'))
    }
    let targetAppId = source.appId
    if (options.mode === 'LIVE_PERSISTENT') {
      targetAppId = options.persistKey
    } else if (options.mode !== source.mode) {
      do {
        targetAppId = (options.mode === 'PREVIEW' ? 'worker-preview:' : 'worker-live:') + (++nextWorkerApp).toString()
      } while (this.records.has(targetAppId) || this.targets.has(targetAppId))
    }
    if ((targetAppId !== source.appId && this.records.has(targetAppId)) || this.targets.has(targetAppId)) {
      return Promise.reject(new WorkerHostError('APP_ID_CONFLICT'))
    }
    let candidate = new WorkerActorRecord(targetAppId, source.vmGeneration + (kind === 'REPLACE' ? 1 : 0), options,
      program ?? { vbc2: '', stamp: source.stamp, programHash: source.programHash }, source.subscriber)
    if (source.writerReserved && source.persistKey === candidate.persistKey) {
      return Promise.reject(new WorkerHostError('HOST_MODE_NOT_ALLOWED'))
    }
    if (candidate.persistKey.length !== 0) {
      if (this.transport?.reserveWriter?.(candidate.persistKey) !== true) {
        return Promise.reject(new WorkerHostError('HOST_MODE_NOT_ALLOWED'))
      }
      candidate.writerReserved = true
    }
    candidate.spawnId = kind === 'PROMOTE' ? source.spawnId : 'spawn:' + (++nextWorkerSpawn).toString()
    let pending = new WorkerTransition(source, candidate, lease, kind)
    candidate.candidateFor = pending
    source.transition = pending
    source.state = 'TRANSITIONING'
    this.targets.set(targetAppId, pending)
    let message: WorkerRoute
    if (program === null) {
      let promote: WorkerPromote = { type: 'PROMOTE', targetAppId, mode: options.mode,
        persistKey: options.persistKey }
      message = this.wire(source, handle.leaseId, promote)
    } else {
      let replace: WorkerReplaceProgram = { type: 'REPLACE_PROGRAM', targetAppId, mode: options.mode,
        persistKey: options.persistKey, oldSpawnId: source.spawnId, oldGeneration: source.vmGeneration,
        program: { vbc2: program.vbc2, stamp: program.stamp, programHash: program.programHash },
        vmGenerationHint: candidate.vmGeneration, seedState: options.seedState, flags: this.flags }
      message = this.wire(source, handle.leaseId, replace)
      message.spawnId = candidate.spawnId
    }
    let persistent = source.mode === 'LIVE_PERSISTENT' || candidate.mode === 'LIVE_PERSISTENT'
    let publishBudget = persistent ? new CommitPolicy().publishGenerationDeadlineMs : 0
    pending.replyDeadline = this.gateEnv.now() + publishBudget + FRAME_GATE_TIMEOUT_MS
    this.armFrameGate(candidate)
    source.orderingSegment++
    if (this.send(message)) {
      source.ticks.clear()
    } else if (source.transition === pending) {
      source.orderingSegment--
      this.failTransition(pending, new WorkerHostError('HOST_WORKER_POST_FAILED'), false)
    }
    return pending.promise
  }

  private finishTransition(transition: WorkerTransition): void {
    let source = transition.source
    let candidate = transition.candidate
    if (source.transition !== transition || this.targets.get(candidate.appId) !== transition) { return }
    let deadline = transition.readyAfter === 0 ? transition.replyDeadline : transition.frameDeadline
    if (deadline <= this.gateEnv.now()) {
      this.faultSlot(candidate, transition.readyAfter === 0 ? 'HOST_WORKER_TRANSITION_TIMEOUT' : 'HOST_FRAME_GATE_TIMEOUT')
      return
    }
    if (candidate.startupFrameFailed || transition.readyAfter === 0 ||
        candidate.decodedFrameSeq < transition.readyAfter || candidate.settledFrameSeq < transition.readyAfter ||
        source.drainingFrameGate || source.held.length !== 0) { return }
    let original = transition.lease
    let handle: ActorHandle = { appId: candidate.appId, vmGeneration: candidate.vmGeneration,
      leaseId: original.handle.leaseId }
    let lease = new WorkerLease(handle, candidate)
    lease.paused = original.paused
    lease.resumeFramePending = transition.kind === 'PROMOTE' && original.resumeFramePending
    lease.state = original.state
    if (original.release !== null) {
      let barrier = original.release
      lease.release = new WorkerBarrier(lease, 'RELEASE', barrier.saveState, barrier.complete, barrier.reject)
      lease.release.promise = barrier.promise
      this.releases.set(handle, barrier.promise!)
    }
    candidate.leases.set(handle.leaseId, lease)
    candidate.nextBarrierId = source.nextBarrierId
    candidate.orderingSegment = source.orderingSegment
    candidate.inputSent = source.inputSent
    candidate.inputConsumed = source.inputConsumed
    candidate.inputCompleted = source.inputCompleted
    candidate.criticalSent = source.criticalSent
    candidate.criticalConsumed = source.criticalConsumed
    candidate.inputAtLimit = source.inputAtLimit
    candidate.criticalAtLimit = source.criticalAtLimit
    if (transition.kind === 'PROMOTE') {
      candidate.nextInputSeq = source.nextInputSeq
      source.barriers.forEach((barrier: WorkerBarrier, id: number): void => { candidate.barriers.set(id, barrier) })
      candidate.ordinaryBarriers = source.ordinaryBarriers
      source.barriers.clear()
      source.ordinaryBarriers = 0
      candidate.lastEffectId = source.lastEffectId
      source.effects.forEach((leaseId: string, id: number): void => { candidate.effects.set(id, leaseId) })
      source.pauses.forEach((completion: WorkerCompletion, leaseId: string): void => {
        candidate.pauses.set(leaseId, completion)
      })
      source.pauses.clear()
      this.advanceStopEpoch(candidate, source.stopEpoch)
    }
    this.releaseWriter(source)
    this.retireTransition(transition)
    source.state = 'GONE'
    this.clearFrameGate(source)
    this.rejectActorWork(source, new WorkerHostError('INVALID_HANDLE'), true)
    source.leases.clear()
    this.records.delete(source.appId)
    this.records.set(candidate.appId, candidate)
    candidate.state = 'READY'
    candidate.spawnPosted = true
    candidate.replayingTransitionFrames = true
    let handoff: WorkerHandoff = { type: 'HANDOFF', appId: candidate.appId, spawnId: candidate.spawnId,
      vmGeneration: candidate.vmGeneration, oldAppId: source.appId, oldSpawnId: source.spawnId,
      oldGeneration: source.vmGeneration, paused: transition.lease.paused }
    if (!this.send(handoff)) {
      this.faultSlot(candidate, 'HOST_WORKER_POST_FAILED')
      return
    }
    if (this.disposal !== null) { this.armStopTimer(candidate) }
    if (lease.release === null && this.disposal === null) {
      safe(() => candidate.subscriber.onActorHandle?.(handle, transition.kind))
    }
    this.drainFrameGate(candidate)
    while (this.records.get(candidate.appId) === candidate && candidate.transitionFrames.length > 0) {
      this.deliverFrame(candidate, candidate.transitionFrames.shift()!)
      this.drainFrameGate(candidate)
    }
    candidate.replayingTransitionFrames = false
    if (this.records.get(candidate.appId) === candidate) {
      if (lease.release !== null) { this.postBarrier(candidate, lease.release) }
      if (transition.credits !== null) { this.receiveConsumed(transition.credits) }
    }
    if (this.faultError !== null) { transition.reject?.(this.faultError) }
    else if (this.disposal !== null) { transition.reject?.(new WorkerHostError('ACTOR_NOT_READY')) }
    else { transition.resolve?.(handle) }
  }

  private retireTransition(transition: WorkerTransition): void {
    transition.source.transition = null
    transition.candidate.candidateFor = null
    this.gateEnv.stopTimer(transition.candidate.frameGateId)
    this.targets.delete(transition.candidate.appId)
    this.clearStopTimer(transition.source.appId)
  }

  private failTransition(transition: WorkerTransition, error: WorkerHostError, fatal: boolean): void {
    let source = transition.source
    if (source.transition !== transition) { return }
    let candidate = transition.candidate
    if (transition.cutover && !this.destroyRuntime(candidate)) { return }
    this.retireTransition(transition)
    this.clearFrameGate(candidate)
    candidate.transitionFrames.length = 0
    candidate.state = 'GONE'
    this.releaseWriter(candidate)
    if (fatal || transition.cutover) {
      source.runtimeRetired = transition.cutover
      if (source.runtimeRetired) {
        this.clearFrameGate(source)
        this.releaseWriter(source)
      }
      this.faultActor(source, error)
    } else { source.state = 'READY' }
    if (this.disposal !== null && !source.runtimeRetired) { this.armStopTimer(source) }
    transition.reject?.(error)
    if (transition.lease.release !== null) { this.postBarrier(source, transition.lease.release) }
    this.settleIdle()
  }

  release(handle: ActorHandle, options?: ReleaseOptions): Promise<void> {
    let previous = this.releases.get(handle)
    if (previous !== undefined) { return previous }
    if (this.faultError !== null && this.faultedHandles.has(handle)) {
      let failed = Promise.reject<void>(this.faultError)
      this.releases.set(handle, failed)
      return failed
    }
    let record = this.records.get(handle.appId)
    let lease = record?.leases.get(handle.leaseId)
    if (record === undefined || lease === undefined || record.vmGeneration !== handle.vmGeneration ||
        record.state === 'STARTING' || record.state === 'STOPPING') {
      return Promise.reject(new WorkerHostError('INVALID_HANDLE'))
    }
    if (lease.release?.promise !== null && lease.release?.promise !== undefined) { return lease.release.promise }
    let complete: (() => void) | null = null
    let fail: ((error: WorkerHostError) => void) | null = null
    let promise = new Promise<void>((resolve, reject): void => { complete = resolve; fail = reject })
    let barrier = new WorkerBarrier(lease, 'RELEASE', options?.saveState === true,
      (): void => { complete?.() }, (error: WorkerHostError): void => { fail?.(error) })
    barrier.promise = promise
    lease.release = barrier
    lease.state = 'CLOSING'
    record.ticks.clear()
    this.releases.set(lease.handle, promise)
    this.releases.set(handle, promise)
    if (record.transition === null && !record.replayingTransitionFrames) { this.postBarrier(record, barrier) }
    return promise
  }

  private postBarrier(record: WorkerActorRecord, barrier: WorkerBarrier): void {
    let barrierId = ++record.nextBarrierId
    barrier.inputSeqAtPost = record.nextInputSeq
    record.barriers.set(barrierId, barrier)
    if (barrier.kind !== 'RELEASE') { record.ordinaryBarriers++ }
    if (record.runtimeRetired) {
      this.finishBarrier(record, barrierId)
      this.settleIdle()
      return
    }
    let saveState = barrier.saveState && record.state !== 'ACTOR_FAULTED'
    let body: WorkerBarrierMessage = { type: 'BARRIER', barrierId, kind: barrier.kind, saveState,
      last: barrier.kind === 'RELEASE' && this.activeLeases(record) === 0 }
    let sent = this.send(this.wire(record, barrier.lease.handle.leaseId, body))
    if (sent) { record.orderingSegment++; return }
    if (barrier.kind === 'RELEASE') { this.faultSlot(record, 'HOST_WORKER_POST_FAILED'); return }
    this.finishBarrier(record, barrierId, new WorkerHostError('HOST_WORKER_POST_FAILED'))
  }

  private finishBarrier(record: WorkerActorRecord, barrierId: number, error?: WorkerHostError, encoded?: string): void {
    let barrier = record.barriers.get(barrierId)
    if (barrier === undefined) { return }
    record.barriers.delete(barrierId)
    if (barrier.kind === 'RELEASE') {
      let leaseId = barrier.lease.handle.leaseId
      record.leases.delete(leaseId)
      this.finishPause(record, leaseId, error ?? new WorkerHostError('LEASE_CLOSING'))
      record.effects.forEach((id: string, key: number): void => { if (id === leaseId) { record.effects.delete(key) } })
      if (record.leases.size === 0) {
        record.ticks.clear()
        if (record.state === 'READY') { record.state = 'IDLE' }
        if (this.disposal === null && (record.state === 'IDLE' || record.state === 'ACTOR_FAULTED')) {
          this.armIdle(record)
        }
      }
    } else { record.ordinaryBarriers-- }
    if (error === undefined) { barrier.complete(encoded) }
    else { barrier.reject(error) }
  }

  /** Every non-handshake message of the current epoch, as delivered by WorkerSlot.onMessage. */
  receive(message: Object): void {
    this.receiving++
    try {
      let type = messageType(message)
      if (type === 'FRAME') { this.receiveFrame(message); return }
      if (type === 'READY' || type === 'PROMOTED') { this.receiveReady(message); return }
      if (type === 'SPAWN_FAILED') { this.receiveSpawnFailed(message); return }
      if (type === 'CONSUMED') { this.receiveConsumed(message); return }
      if (type === 'STOPPED') { this.receiveStopped(message); return }
      if (type === 'ERROR' || type === 'EFFECT_REQUEST' || type === 'TICK_DUE' || type === 'COMMITTED' ||
          type === 'STATE_SNAPSHOT' || type === 'BARRIER_DONE' || type === 'PAUSE_DONE') {
        this.receiveControl(message)
      }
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

  postSurfaceFrame(handle: ActorHandle, frame: SurfaceFrameEvent): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    if (!Number.isFinite(frame.elapsed) || !Array.isArray(frame.actions) ||
        !frame.actions.every((action: string): boolean => typeof action === 'string') || !Array.isArray(frame.draws) ||
        (frame.loopStartedAt !== undefined && !Number.isFinite(frame.loopStartedAt)) ||
        (frame.resumeFrame !== undefined && typeof frame.resumeFrame !== 'boolean') ||
        (frame.worldOnly !== undefined && typeof frame.worldOnly !== 'boolean') ||
        (frame.worldStopping !== undefined && typeof frame.worldStopping !== 'boolean')) {
      return { status: 'REJECTED', reason: 'INVALID_INPUT' }
    }
    let record = this.records.get(handle.appId)!
    let lease = record.leases.get(handle.leaseId)!
    let resumeFrame = !lease.paused && lease.resumeFramePending && frame.resumeFrame === true && frame.worldOnly !== true
    let cap = resumeFrame ? SURFACE_RESUME_ELAPSED_CAP_MS : SURFACE_FRAME_ELAPSED_CAP_MS
    let message: WorkerSurfaceFrame = { type: 'SURFACE_FRAME', elapsed: Math.min(cap, Math.max(0, frame.elapsed)),
      actions: frame.actions.slice(), draws: this.copyDraws(frame.draws), stopEpoch: record.stopEpoch }
    if (resumeFrame) { message.resumeFrame = true }
    if (frame.loopStartedAt !== undefined) { message.loopStartedAt = frame.loopStartedAt }
    if (frame.worldOnly !== undefined) { message.worldOnly = frame.worldOnly }
    if (frame.worldStopping !== undefined) { message.worldStopping = frame.worldStopping }
    let result = this.admit(record, handle.leaseId, message, false, false)
    if (result.status === 'ACCEPTED' && frame.worldOnly !== true) { lease.resumeFramePending = false }
    return result
  }

  requestView(handle: ActorHandle): AdmissionResult {
    let rejected = this.rejection(handle, true)
    if (rejected !== null) { return rejected }
    let message: WorkerRequestView = { type: 'REQUEST_VIEW', draws: [] }
    return this.admit(this.records.get(handle.appId)!, handle.leaseId, message, false, false)
  }

  requestDraw(handle: ActorHandle, draws: DrawRequest[]): AdmissionResult {
    let rejected = this.rejection(handle, true)
    if (rejected !== null) { return rejected }
    if (draws.length === 0) { return { status: 'ACCEPTED' } }
    let message: WorkerRequestDraw = { type: 'REQUEST_DRAW', draws: this.copyDraws(draws) }
    return this.admit(this.records.get(handle.appId)!, handle.leaseId, message, false, false)
  }

  completeTickerFlush(handle: ActorHandle, tickRequestId: string): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    let record = this.records.get(handle.appId)!
    let tick = record.ticks.get(tickRequestId)
    if (tick !== undefined && tick.leaseId !== handle.leaseId) {
      return { status: 'REJECTED', reason: 'STALE_TICK_REQUEST' }
    }
    if (tick === undefined || this.tickersPaused(record) || tick.stopEpoch !== record.stopEpoch ||
        tick.deadline <= this.gateEnv.now()) {
      record.ticks.delete(tickRequestId)
      return { status: 'REJECTED', reason: 'STALE_TICK_REQUEST' }
    }
    let message: WorkerTickMessage = { type: 'TICK', tickRequestId, stopEpoch: tick.stopEpoch }
    let result = this.admit(record, handle.leaseId, message, false, true)
    if (result.status === 'ACCEPTED') { record.ticks.delete(tickRequestId) }
    return result
  }

  postRefresh(handle: ActorHandle, source: 'APP'): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    if (source !== 'APP') { return { status: 'REJECTED', reason: 'INVALID_SOURCE' } }
    let message: WorkerRefresh = { type: 'REFRESH', source: source }
    return this.admit(this.records.get(handle.appId)!, handle.leaseId, message, true, false)
  }

  postEffectResult(handle: ActorHandle, effectId: number, text: string): AdmissionResult {
    let rejected = this.rejection(handle)
    if (rejected !== null) { return rejected }
    let record = this.records.get(handle.appId)!
    if (record.effects.get(effectId) !== handle.leaseId) { return { status: 'REJECTED', reason: 'STALE_EFFECT' } }
    if (typeof text !== 'string') { return { status: 'REJECTED', reason: 'INVALID_INPUT' } }
    let message: WorkerEffectResultMessage = { type: 'EFFECT_RESULT', effectId: effectId, text: text }
    let result = this.admit(record, handle.leaseId, message, true, true)
    if (result.status === 'ACCEPTED') { record.effects.delete(effectId) }
    return result
  }

  stopTickers(handle: ActorHandle, hold?: boolean): void {
    let message: WorkerStopTickers = { type: 'STOP_TICKERS', hold: hold === true }
    if (this.sendControl(handle, message)) { this.records.get(handle.appId)?.ticks.clear() }
  }

  acquireWidgetAction(_program: ProgramRef, _options: AcquireOptions, _action: WidgetAction,
      _dependencies: HostWidgetActionDependencies,
      _protection?: 'REQUIRED' | 'CALL_BEST_EFFORT'): Promise<AdmissionResult> {
    return Promise.resolve<AdmissionResult>({ status: 'REJECTED', reason: 'HOST_WIDGET_UNSUPPORTED' })
  }

  postWidgetAction(_handle: ActorHandle, _action: WidgetAction,
      _dependencies: HostWidgetActionDependencies): AdmissionResult {
    return { status: 'REJECTED', reason: 'HOST_WIDGET_UNSUPPORTED' }
  }

  configureAppRefreshCoverage(_coverage: (appId: string) => Promise<boolean>): void {}

  postAppRefresh(_projectId: string, _resolveTarget: () => Promise<WidgetActionTarget | null>,
      _isCurrent: () => boolean): void {}

  whenAppRefreshSettled(_projectId: string): Promise<void> { return Promise.resolve() }

  committedState(appId: string): StateSnapshot | null | undefined {
    let record = this.records.get(appId)
    if (record === undefined || record.mode !== 'LIVE_PERSISTENT') { return undefined }
    if (this.disposal !== null || (record.state !== 'READY' && record.state !== 'IDLE')) { return null }
    return record.committed
  }

  requestSnapshot(handle: ActorHandle): Promise<string> {
    let rejected = this.rejection(handle, true)
    if (rejected !== null) { return Promise.reject(new WorkerHostError(rejected.reason)) }
    let record = this.records.get(handle.appId)!
    if (record.mode === 'PREVIEW') { return Promise.reject(new WorkerHostError('STATE_PREVIEW_SUPPRESSED')) }
    if (record.ordinaryBarriers >= MAX_PENDING_BARRIERS) {
      return Promise.reject(new WorkerHostError('HOST_BACKPRESSURE'))
    }
    let lease = record.leases.get(handle.leaseId)!
    return new Promise<string>((resolve, reject): void => {
      this.postBarrier(record, new WorkerBarrier(lease, 'SNAPSHOT', false,
        (encoded?: string): void => { resolve(encoded!) }, reject))
    })
  }

  checkpointBackground(): Promise<void> {
    if (this.backgroundCheckpoint !== null) { return this.backgroundCheckpoint }
    if (this.disposal !== null) { return Promise.resolve() }
    let records = Array.from(this.records.values()).filter((record: WorkerActorRecord): boolean =>
      record.mode === 'LIVE_PERSISTENT' && (record.state === 'READY' || record.state === 'IDLE'))
    if (records.length === 0) { return Promise.resolve() }
    let checkpoint = this.withCheckpoint(async (): Promise<void> => {
      let pending: Promise<void>[] = []
      for (let record of records) {
        if (this.records.get(record.appId) !== record || this.disposal !== null ||
            (record.state !== 'READY' && record.state !== 'IDLE')) { continue }
        let lease = Array.from(record.leases.values()).find((current: WorkerLease): boolean => current.state === 'ACTIVE')
        pending.push(this.postPause(record, lease ?? null))
      }
      let failure: Error | null = null
      await Promise.all(pending.map((promise: Promise<void>): Promise<void> => promise.catch((error: Error): void => {
        if (failure === null) { failure = error }
      })))
      if (failure !== null) {
        let failed: Error = failure
        throw failed
      }
    })
    this.backgroundCheckpoint = checkpoint
    let clear = (): void => { if (this.backgroundCheckpoint === checkpoint) { this.backgroundCheckpoint = null } }
    checkpoint.then(clear, clear)
    return checkpoint
  }

  private async withCheckpoint(work: () => Promise<void>): Promise<void> {
    let ran = false
    while (!ran) {
      try {
        await widgetBackground.checkpoint((): Promise<void> => { ran = true; return work() })
      } catch (error) {
        if (ran) { throw error as Error }
      }
    }
  }

  pause(handle: ActorHandle, reason: PauseReason): void {
    if (reason !== 'BACKGROUND' || this.rejection(handle, true) !== null) { return }
    let record = this.records.get(handle.appId)!
    let lease = record.leases.get(handle.leaseId)!
    if (lease.paused || lease.pauseRequest !== null) { return }
    const request: PauseRequest = new PauseRequest()
    lease.pauseRequest = request
    let work = async (): Promise<void> => {
      let pending = record.pauses.get(handle.leaseId)
      if (pending !== undefined && !lease.paused) { await pending.promise.catch((): void => {}) }
      if (lease.pauseRequest === request && this.rejection(handle, true) === null && !lease.paused) {
        await this.postPause(record, lease)
      }
    }
    let pending = record.mode === 'LIVE_PERSISTENT' ? this.withCheckpoint(work) : work()
    let clear = (): void => { if (lease.pauseRequest === request) { lease.pauseRequest = null } }
    pending.then(clear, clear)
  }

  private postPause(record: WorkerActorRecord, lease: WorkerLease | null): Promise<void> {
    let id = lease === null ? '' : lease.handle.leaseId
    let pending = record.pauses.get(id)
    if (pending !== undefined) { return pending.promise }
    let completion = new WorkerCompletion()
    record.pauses.set(id, completion)
    let pause: WorkerPause = { type: 'PAUSE', reason: 'BACKGROUND' }
    if (this.send(this.wire(record, id, pause))) {
      if (lease !== null) {
        lease.paused = true
        lease.resumeFramePending = false
      }
      record.ticks.clear()
      record.orderingSegment++
    } else {
      record.pauses.delete(id)
      completion.reject?.(new WorkerHostError('HOST_WORKER_POST_FAILED'))
    }
    return completion.promise
  }

  resume(handle: ActorHandle): void {
    let record = this.records.get(handle.appId)
    let lease = record?.leases.get(handle.leaseId)
    if (this.rejection(handle, true) !== null || lease === undefined) { return }
    lease.pauseRequest = null
    let message: WorkerResume = { type: 'RESUME' }
    if (this.sendControl(handle, message)) {
      if (lease.paused) { lease.resumeFramePending = true }
      lease.paused = false
    }
  }

  notifyComposition(handle: ActorHandle, composing: boolean): void {
    let message: WorkerComposition = { type: 'COMPOSITION', composing: composing }
    this.sendControl(handle, message)
  }

  notifyEdits(handle: ActorHandle, state: EditsState): void {
    let message: WorkerEdits = { type: 'EDITS', uncommitted: state.uncommitted, pending: state.pending }
    this.sendControl(handle, message)
  }

  private sendControl(handle: ActorHandle, message: WorkerRoute): boolean {
    if (this.rejection(handle, true) !== null) { return false }
    let record = this.records.get(handle.appId)!
    if (!this.send(this.wire(record, handle.leaseId, message))) {
      this.faultSlot(record, 'HOST_WORKER_POST_FAILED')
      return false
    }
    record.orderingSegment++
    return true
  }

  /**
   * §6.3: cumulative per actor, sent minus consumed. Releasing a limit calls `onMailboxWritable` once;
   * it never admits work by itself.
   */
  private consumed(record: WorkerActorRecord, inputConsumed: number, criticalConsumed: number, inputCompleted: number): void {
    record.inputConsumed = Math.max(record.inputConsumed, inputConsumed)
    record.criticalConsumed = Math.max(record.criticalConsumed, criticalConsumed)
    record.inputCompleted = Math.max(record.inputCompleted, inputCompleted)
    let inputWasAtLimit = record.inputAtLimit
    let criticalWasAtLimit = record.criticalAtLimit
    record.inputAtLimit = record.inFlightInput() >= MAILBOX_INPUT_SLOTS
    record.criticalAtLimit = record.inFlightCritical() >= MAILBOX_CRITICAL_SLOTS
    let released = (inputWasAtLimit && !record.inputAtLimit) ||
      (criticalWasAtLimit && !record.criticalAtLimit)
    // Only an ACTIVE lease can post more input, so a CLOSING one is not told that credit returned.
    if (released && this.disposal === null && this.activeLeases(record) > 0 &&
        (record.state === 'READY' || record.state === 'TRANSITIONING')) {
      safe(() => record.subscriber.onMailboxWritable())
    }
    this.settleIdle()
  }

  private validCredits(record: WorkerActorRecord, input: number, critical: number, completed: number): boolean {
    return Number.isSafeInteger(input) && input >= 0 && input <= record.inputSent &&
      Number.isSafeInteger(critical) && critical >= 0 && critical <= record.criticalSent &&
      Number.isSafeInteger(completed) && completed >= 0 && completed <= input
  }

  private receiveFrame(message: Object): void {
    let appId = stringField(message, 'appId')
    const record = this.recordForMessage(message)
    const sequence = numberField(message, 'frameSeq')
    if (record === undefined || !Number.isSafeInteger(sequence) || sequence < 1 ||
        !this.acceptFrameIdentity(record, message, true) || sequence <= record.receivedFrameSeq) { return }
    record.receivedFrameSeq = sequence
    const ack: WorkerFrameAck = { type: 'FRAME_ACK', appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration, frameSeq: sequence }
    // A released subscriber gets no callbacks, but the frame is still decoded for the cache.
    let frame = decodeWorkerFrame(message)
    let transition = record.candidateFor
    if (transition !== null) { transition.cutover = true }
    let maxApplied = transition?.kind === 'PROMOTE' ? transition.source.nextInputSeq : record.nextInputSeq
    let first = record.state === 'STARTING' && record.decodedFrameSeq === 0
    if (frame !== null && (frame.runtimeMode !== record.mode || frame.appliedSeq > maxApplied ||
        !this.validRevision(record, message))) { frame = null }
    let rejectStartup = frame === null && first
    if (rejectStartup) { record.startupFrameFailed = true }
    if (frame !== null) {
      record.decodedFrameSeq = sequence
      if (transition === null && !record.replayingTransitionFrames) { this.deliverFrame(record, frame) }
      else if (record.held.length + record.transitionFrames.length < MAX_HELD_FRAME_MESSAGES) {
        record.transitionFrames.push(frame)
      } else { this.faultSlot(record, 'HOST_FRAME_GATE_OVERFLOW'); return }
    }
    if (this.recordForMessage(message) !== record) { return }
    if (!this.send(ack)) { this.faultSlot(record, 'HOST_WORKER_POST_FAILED'); return }
    if (this.recordForMessage(message) !== record) { return }
    record.settledFrameSeq = Math.max(record.settledFrameSeq, sequence)
    if (frame === null) {
      // A dropped current frame still settles the gate position; held controls that awaited it run next.
      record.deliveredFrameSeq = Math.max(record.deliveredFrameSeq, sequence)
      let owner = transition?.source ?? record
      let report = this.disposal === null && this.servingLeases(owner) > 0
      if (rejectStartup) { this.failStartupFrame(record) }
      if (report && this.faultError === null) {
        let applied = numberField(message, 'appliedSeq')
        let inputSeq = Number.isSafeInteger(applied) && applied > 0 && applied <= maxApplied ? applied : undefined
        safe(() => owner.subscriber.onError('host', 'HOST_FRAME_DECODE', inputSeq))
      }
      if (rejectStartup) { return }
    }
    if (transition !== null) {
      this.finishTransition(transition)
    } else if (!record.replayingTransitionFrames) { this.drainFrameGate(record) }
  }

  private deliverFrame(record: WorkerActorRecord, frame: UiFrame): void {
    record.deliveredFrameSeq = frame.frameSeq
    this.cacheFrame(record, frame)
    if (this.disposal === null && this.servingLeases(record) > 0 && record.state !== 'ACTOR_FAULTED') {
      safe(() => record.subscriber.onViewFrame(frame))
    }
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

  private failStartupFrame(record: WorkerActorRecord, error: WorkerHostError = new WorkerHostError('HOST_FRAME_DECODE')): void {
    record.startupFrameFailed = true
    let transition = record.candidateFor
    if (transition !== null) { this.failTransition(transition, error, true) }
    else if (this.destroyRuntime(record)) { this.failActivation(record, this.activations.get(record.appId), error) }
  }

  private destroyRuntime(record: WorkerActorRecord): boolean {
    let destroy: WorkerDestroyMessage = { type: 'DESTROY', appId: record.appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration }
    if (!this.send(destroy)) {
      this.faultSlot(record, 'HOST_WORKER_POST_FAILED')
      return false
    }
    return this.recordForMessage(destroy) === record
  }

  private acceptFrameIdentity(record: WorkerActorRecord, message: Object, mayPin: boolean): boolean {
    if (record.state === 'FAULTED' || record.state === 'GONE' || record.startupFrameFailed || record.runtimeRetired ||
        record.spawnId !== stringField(message, 'spawnId')) { return false }
    let generation = numberField(message, 'vmGeneration')
    if (!Number.isSafeInteger(generation) || generation < record.vmGeneration) { return false }
    if (mayPin && record.state === 'STARTING' && !record.generationPinned && record.candidateFor?.kind !== 'PROMOTE') {
      this.adoptGeneration(record, generation)
      record.generationPinned = true
    }
    return generation === record.vmGeneration
  }

  private receiveReady(message: Object): void {
    let promoted = messageType(message) === 'PROMOTED'
    let first = numberField(message, promoted ? 'afterFrameSeq' : 'firstFrameSeq')
    if (!Number.isSafeInteger(first) || first < 1) { return }
    let record = this.recordForMessage(message)
    if (promoted) {
      let transition = record?.transition
      if (record === undefined || transition === null || transition === undefined || transition.kind !== 'PROMOTE' ||
          stringField(message, 'targetAppId') !== transition.candidate.appId ||
          !this.acceptFrameIdentity(record, message, false)) { return }
      record = transition.candidate
    } else if (record === undefined || record.candidateFor?.kind === 'PROMOTE' ||
        !this.acceptFrameIdentity(record, message, true)) { return }
    if (record.state !== 'STARTING' || record.readyQueued) { return }
    record.readyQueued = true
    let transition = record.candidateFor
    if (transition === null) { this.queueFrameMessage(record, message, first); return }
    let now = this.gateEnv.now()
    if (now >= transition.replyDeadline) {
      this.faultSlot(record, 'HOST_WORKER_TRANSITION_TIMEOUT')
      return
    }
    transition.cutover = true
    transition.readyAfter = first
    transition.frameDeadline = now + FRAME_GATE_TIMEOUT_MS
    this.finishTransition(transition)
    if (record.candidateFor !== null) { this.armFrameGate(record) }
  }

  private recordForMessage(message: Object): WorkerActorRecord | undefined {
    let appId = stringField(message, 'appId')
    let spawnId = stringField(message, 'spawnId')
    let record = this.records.get(appId)
    if (record?.spawnId === spawnId) { return record }
    let transition = this.targets.get(appId)
    return transition?.candidate.spawnId === spawnId ? transition.candidate : undefined
  }

  private queueFrameMessage(record: WorkerActorRecord, message: Object, sequence: number): void {
    let receivedAt = this.gateEnv.now()
    if (record.candidateFor === null && !record.replayingTransitionFrames && !record.drainingFrameGate &&
        record.held.length === 0 && this.frameDependencyMet(record, sequence)) {
      record.drainingFrameGate = true
      try {
        this.deliverControl(record, message, receivedAt)
      } finally {
        record.drainingFrameGate = false
      }
      this.drainFrameGate(record)
      return
    }
    if (record.held.length + record.transitionFrames.length >= MAX_HELD_FRAME_MESSAGES) {
      this.faultSlot(record, 'HOST_FRAME_GATE_OVERFLOW')
      return
    }
    record.held.push(new HeldFrameMessage(message, sequence, receivedAt + FRAME_GATE_TIMEOUT_MS))
    this.armFrameGate(record)
  }

  private frameDependencyMet(record: WorkerActorRecord, sequence: number): boolean {
    return sequence <= record.settledFrameSeq && sequence <= record.deliveredFrameSeq
  }

  private drainFrameGate(record: WorkerActorRecord): void {
    if (record.drainingFrameGate || record.startupFrameFailed || this.records.get(record.appId) !== record) { return }
    record.drainingFrameGate = true
    try {
      while (this.records.get(record.appId) === record && record.held.length > 0) {
        let head = record.held[0]
        if (head.deadline <= this.gateEnv.now()) {
          this.faultSlot(record, 'HOST_FRAME_GATE_TIMEOUT')
          return
        }
        if (!this.frameDependencyMet(record, head.sequence)) { break }
        this.deliverControl(record, record.held.shift()!.message, head.deadline - FRAME_GATE_TIMEOUT_MS)
      }
    } finally {
      record.drainingFrameGate = false
    }
    if (record.startupFrameFailed || this.records.get(record.appId) !== record) { return }
    this.armFrameGate(record)
    if (record.held.length !== 0) { return }
    let transition = record.transition
    if (transition !== null) { this.finishTransition(transition) }
    if (record.stopped) { this.finishStop(record) }
  }

  private armFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.frameGateId)
    let deadline = record.held.length === 0 ? Infinity : record.held[0].deadline
    let code = 'HOST_FRAME_GATE_TIMEOUT'
    let transition = record.candidateFor
    if (transition !== null) {
      let awaitingReply = transition.readyAfter === 0
      let transitionDeadline = awaitingReply ? transition.replyDeadline : transition.frameDeadline
      if (transitionDeadline <= deadline) {
        deadline = transitionDeadline
        if (awaitingReply) { code = 'HOST_WORKER_TRANSITION_TIMEOUT' }
      }
    }
    if (deadline === Infinity) { return }
    let remaining = deadline - this.gateEnv.now()
    if (remaining <= 0) { this.faultSlot(record, code); return }
    this.gateEnv.startTimer(record.frameGateId, remaining, (): void => { this.faultSlot(record, code) })
  }

  private clearFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.frameGateId)
    record.held.length = 0
  }

  private deliverControl(record: WorkerActorRecord, message: Object, receivedAt: number): void {
    let type = messageType(message)
    if (type !== 'READY') {
      switch (type) {
        case 'ERROR': this.deliverError(record, message); break
        case 'STATE_SNAPSHOT': this.deliverSnapshot(record, message); break
        case 'COMMITTED': this.deliverCommitted(record, message); break
        case 'EFFECT_REQUEST': this.deliverEffect(record, message); break
        case 'TICK_DUE': this.deliverTicker(record, message, receivedAt); break
        case 'BARRIER_DONE': this.deliverBarrier(record, message); break
        case 'PAUSE_DONE': this.deliverPause(record, message); break
      }
      return
    }
    if (record.state !== 'STARTING' || record.startupFrameFailed) { return }
    for (let lease of record.leases.values()) {
      if (!this.attach(record, lease.handle.leaseId)) { this.faultSlot(record, 'HOST_WORKER_POST_FAILED'); return }
      if (record.startupFrameFailed || this.records.get(record.appId) !== record) { return }
    }
    record.state = 'READY'
    let activation = this.activations.get(record.appId)
    this.activations.delete(record.appId)
    activation?.resolve?.()
  }

  private receiveSpawnFailed(message: Object): void {
    let appId = stringField(message, 'appId')
    let record = this.recordForMessage(message)
    let transition = record?.candidateFor ?? this.records.get(appId)?.transition
    let kind = stringField(message, 'kind')
    let code = stringField(message, 'message') || 'HOST_SPAWN_FAILED'
    let error = new WorkerHostError(code, kind + ': ' + code)
    if (transition !== null && transition !== undefined) {
      let current: WorkerTransition = transition
      let targetAppId = stringField(message, 'targetAppId')
      if (current.candidate.spawnId !== stringField(message, 'spawnId') ||
          ((current.kind === 'PROMOTE' || targetAppId.length > 0) && targetAppId !== current.candidate.appId)) { return }
      if (current.readyAfter === 0 && this.gateEnv.now() >= current.replyDeadline) {
        this.faultSlot(current.candidate, 'HOST_WORKER_TRANSITION_TIMEOUT')
        return
      }
      let fatal = field(message, 'fatal') === true || kind === 'init'
      let report = this.disposal === null && this.servingLeases(current.source) > 0
      this.failTransition(current, error, fatal)
      if (report && this.faultError === null) { safe(() => current.source.subscriber.onError(kind, code)) }
    } else if (record !== undefined && record.state === 'STARTING') {
      this.failActivation(record, this.activations.get(appId), error)
    }
  }

  private receiveConsumed(message: Object): void {
    let record = this.recordForMessage(message)
    if (record === undefined || record.state === 'ACTOR_FAULTED' ||
        !this.acceptFrameIdentity(record, message, false)) { return }
    let transition = record.candidateFor
    let input = numberField(message, 'input')
    let critical = numberField(message, 'critical')
    let completed = numberField(message, 'inputCompleted')
    if (!this.validCredits(transition?.source ?? record, input, critical, completed)) { return }
    if (transition !== null) {
      let previous = transition.credits
      if (previous !== null && (input < numberField(previous, 'input') ||
          critical < numberField(previous, 'critical') ||
          completed < numberField(previous, 'inputCompleted'))) { return }
      transition.credits = message
      return
    }
    this.consumed(record, input, critical, completed)
  }

  private receiveControl(message: Object): void {
    let record = this.recordForMessage(message)
    let type = messageType(message)
    let after = field(message, 'afterFrameSeq') === undefined &&
      (type === 'STATE_SNAPSHOT' || type === 'PAUSE_DONE' || type === 'TICK_DUE') ? 0 :
      numberField(message, 'afterFrameSeq')
    if (record === undefined || !Number.isSafeInteger(after) || after < 0 ||
        !this.acceptFrameIdentity(record, message, type === 'STATE_SNAPSHOT')) { return }
    if (type === 'ERROR' || type === 'TICK_DUE') {
      this.advanceStopEpoch(record, numberField(message, 'stopEpoch'))
    }
    this.queueFrameMessage(record, message, after)
  }

  private advanceStopEpoch(record: WorkerActorRecord, epoch: number): void {
    if (Number.isSafeInteger(epoch) && epoch > record.stopEpoch) {
      record.stopEpoch = epoch
      record.ticks.clear()
    }
  }

  private deliverError(record: WorkerActorRecord, message: Object): void {
    let fatal = field(message, 'fatal') === true
    let kind = stringField(message, 'kind')
    let text = stringField(message, 'message')
    if (fatal && record.state !== 'STOPPING') {
      let error = new WorkerHostError(text || 'FAULTED')
      if (record.state === 'STARTING') { this.failStartupFrame(record, error); return }
      if (record.transition !== null) { this.failTransition(record.transition, error, true) }
      else { this.faultActor(record, error) }
    }
    if (this.faultError !== null || (record.leases.size === 0 && !fatal)) { return }
    let inputSeq = numberField(message, 'inputSeq')
    safe(() => record.subscriber.onError(kind, text,
      Number.isSafeInteger(inputSeq) && inputSeq > 0 ? inputSeq : undefined))
  }

  private deliverSnapshot(record: WorkerActorRecord, message: Object): void {
    let revision = numberField(message, 'stateRevision')
    let encoded = field(message, 'encoded')
    if (record.mode === 'PREVIEW' || record.state === 'ACTOR_FAULTED' || typeof encoded !== 'string' ||
        stringField(message, 'stamp') !== record.stamp || !this.validRevision(record, message) ||
        (record.snapshot !== null && revision < record.snapshot.stateRevision)) { return }
    let data = statePayloadBytes(encoded)
    if (data.byteLength > STATE_MAX_BYTES) {
      if (this.servingLeases(record) > 0) { safe(() => record.subscriber.onError('host', 'HOST_SNAPSHOT_TOO_LARGE')) }
      return
    }
    let snapshot: StateSnapshotEnvelope = { appId: record.appId, vmGeneration: record.vmGeneration,
      stateRevision: revision, runtimeMode: record.mode, encoded }
    record.snapshot = snapshot
    if (record.mode === 'LIVE_PERSISTENT') {
      record.committed = { format: field(message, 'format') === 'LEGACY' ? 'LEGACY' : 'FORMAT2',
        identity: { appId: record.persistKey, stamp: record.stamp },
        version: { vmGeneration: record.vmGeneration, revision }, digest: statePayloadHash(record.stamp, data), encoded }
    }
    if (this.servingLeases(record) > 0 && this.disposal === null) {
      safe(() => record.subscriber.onStateSnapshot(encoded as string, snapshot))
    }
  }

  private deliverCommitted(record: WorkerActorRecord, message: Object): void {
    let revision = numberField(message, 'stateRevision')
    let projectId = stringField(message, 'projectId')
    if (record.mode !== 'LIVE_PERSISTENT' || field(message, 'durable') !== true ||
        !this.validRevision(record, message) || revision <= record.committedRevision ||
        projectId.length === 0 || projectId !== record.persistKey.split('/')[0]) { return }
    record.committedRevision = revision
    safe(() => this.onStateSaved?.(projectId))
  }

  private validRevision(record: WorkerActorRecord, message: Object): boolean {
    let revision = numberField(message, 'stateRevision')
    let mode = field(message, 'runtimeMode')
    return (mode === undefined || mode === record.mode) && Number.isSafeInteger(revision) &&
      (record.mode === 'LIVE_PERSISTENT' ? revision >= 0 : revision === 0)
  }

  private deliverEffect(record: WorkerActorRecord, message: Object): void {
    let batch = field(message, 'effects')
    if (batch !== undefined) {
      if (!Array.isArray(batch)) { return }
      for (let effect of batch as Object[]) { this.deliverEffect(record, effect) }
      return
    }
    let effectId = numberField(message, 'effectId')
    let leaseId = stringField(message, 'leaseId')
    let params = field(message, 'params')
    let resultHandler = field(message, 'resultHandler')
    if (this.disposal !== null || record.mode === 'PREVIEW' ||
        (record.state !== 'READY' && record.state !== 'TRANSITIONING') ||
        !this.validRevision(record, message) || !Number.isSafeInteger(effectId) || effectId <= record.lastEffectId ||
        !Array.isArray(params) || params.length % 2 !== 0 || params.some((value: Object): boolean => typeof value !== 'string') ||
        typeof resultHandler !== 'string' || typeof field(message, 'rawTarget') !== 'string' ||
        typeof field(message, 'kind') !== 'string' || typeof field(message, 'mode') !== 'string') { return }
    if (leaseId.length === 0 && this.servingLeases(record) === 1) {
      leaseId = Array.from(record.leases.values()).find((lease: WorkerLease): boolean =>
        lease.state === 'ACTIVE' || lease.state === 'CLOSING')!.handle.leaseId
    }
    let effectLease = record.leases.get(leaseId)
    if (effectLease?.state !== 'ACTIVE' && effectLease?.state !== 'CLOSING') { return }
    record.lastEffectId = effectId
    if (resultHandler.length > 0) {
      if (record.effects.size >= MAX_PENDING_EFFECTS) {
        safe(() => record.subscriber.onError('host', 'HOST_EFFECT_OVERFLOW'))
        return
      }
      record.effects.set(effectId, leaseId)
    }
    let effect: RevisionedEffectRequest = { appId: record.appId, vmGeneration: record.vmGeneration,
      stateRevision: numberField(message, 'stateRevision'), runtimeMode: record.mode, effectId,
      kind: stringField(message, 'kind'), rawTarget: stringField(message, 'rawTarget'),
      params: (params as string[]).slice(), resultHandler, mode: stringField(message, 'mode') }
    safe(() => record.subscriber.onEffectRequest(effect))
  }

  private deliverTicker(record: WorkerActorRecord, message: Object, receivedAt: number): void {
    let tickRequestId = stringField(message, 'tickRequestId')
    let tickerId = stringField(message, 'tickerId')
    let elapsed = numberField(message, 'elapsed')
    let epoch = numberField(message, 'stopEpoch')
    let lease = field(message, 'leaseId') === undefined ?
      Array.from(record.leases.values()).find((current: WorkerLease): boolean => current.state === 'ACTIVE') :
      record.leases.get(stringField(message, 'leaseId'))
    let now = this.gateEnv.now()
    let deadline = receivedAt + TICK_FLUSH_TIMEOUT_MS
    if (this.disposal !== null || record.state !== 'READY' || record.mode === 'PREVIEW' ||
        lease === undefined || lease.state !== 'ACTIVE' || this.tickersPaused(record) || record.subscriber.onTickerDue === undefined ||
        tickRequestId.length === 0 || tickerId.length === 0 || !Number.isFinite(elapsed) || elapsed < 0 ||
        deadline <= now || !Number.isSafeInteger(epoch) || epoch !== record.stopEpoch) { return }
    record.ticks.forEach((tick: WorkerTick, id: string): void => { if (tick.deadline <= now) { record.ticks.delete(id) } })
    if (record.ticks.has(tickRequestId) || record.ticks.size >= MAX_PENDING_TICK_REQUESTS) { return }
    record.ticks.set(tickRequestId, new WorkerTick(lease.handle.leaseId, epoch, deadline))
    let due: TickerDue = { tickRequestId, tickerId, elapsed }
    safe(() => record.subscriber.onTickerDue?.(due))
  }

  private deliverBarrier(record: WorkerActorRecord, message: Object): void {
    let id = numberField(message, 'barrierId')
    let barrier = record.barriers.get(id)
    let leaseId = field(message, 'leaseId')
    let ok = field(message, 'ok')
    let applied = numberField(message, 'appliedSeq')
    if (barrier === undefined || (leaseId !== undefined && leaseId !== barrier.lease.handle.leaseId) ||
        typeof ok !== 'boolean' || !Number.isSafeInteger(applied) || applied < 0 || applied > barrier.inputSeqAtPost) { return }
    let code = stringField(message, 'error')
    let encoded = field(message, 'encoded')
    if (!ok) { this.finishBarrier(record, id, new WorkerHostError(code || 'HOST_BARRIER_FAILED')); return }
    if (barrier.kind === 'SNAPSHOT') {
      if (typeof encoded !== 'string') { this.finishBarrier(record, id, new WorkerHostError('HOST_SNAPSHOT_INVALID')); return }
      if (statePayloadBytes(encoded).byteLength > STATE_MAX_BYTES) {
        this.finishBarrier(record, id, new WorkerHostError('HOST_SNAPSHOT_TOO_LARGE'))
        return
      }
      this.finishBarrier(record, id, undefined, encoded)
    } else { this.finishBarrier(record, id) }
  }

  private deliverPause(record: WorkerActorRecord, message: Object): void {
    if (typeof field(message, 'durable') !== 'boolean') { return }
    let leaseId = stringField(message, 'leaseId')
    let error = stringField(message, 'error')
    this.finishPause(record, leaseId, error.length === 0 ? undefined : new WorkerHostError(error))
  }

  private finishPause(record: WorkerActorRecord, leaseId: string, error?: WorkerHostError): void {
    let completion = record.pauses.get(leaseId)
    if (completion === undefined) { return }
    record.pauses.delete(leaseId)
    if (error === undefined) { completion.resolve?.() }
    else { completion.reject?.(error) }
  }

  private receiveStopped(message: Object): void {
    let record = this.records.get(stringField(message, 'appId'))
    if (record === undefined || record.state !== 'STOPPING' || stringField(message, 'spawnId') !== record.spawnId ||
        numberField(message, 'vmGeneration') !== record.vmGeneration) { return }
    record.stopped = true
    this.clearStopTimer(record.appId)
    if (record.held.length === 0) { this.finishStop(record) }
  }

  private finishStop(record: WorkerActorRecord): void {
    if (this.records.get(record.appId) !== record || record.state !== 'STOPPING') { return }
    this.clearStopTimer(record.appId)
    if (!record.runtimeRetired && !this.destroyRuntime(record)) { return }
    record.state = 'GONE'
    this.rejectActorWork(record, new WorkerHostError('ACTOR_NOT_READY'), false)
    record.leases.clear()
    this.clearFrameGate(record)
    this.releaseWriter(record)
    this.records.delete(record.appId)
    safe(() => this.syncActors())
  }

  private adoptGeneration(record: WorkerActorRecord, generation: number): void {
    if (!Number.isSafeInteger(generation) || generation < 1 || generation === record.vmGeneration) { return }
    record.vmGeneration = generation
    // frameSeq restarts with a generation, and the cached view belongs to the old one.
    record.receivedFrameSeq = 0
    record.decodedFrameSeq = 0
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
    if (record.runtimeRetired) {
      this.finishStop(record)
      return
    }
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

  private faultActor(record: WorkerActorRecord, error: WorkerHostError): void {
    record.state = 'ACTOR_FAULTED'
    record.inputConsumed = record.inputSent
    record.inputCompleted = record.inputSent
    record.criticalConsumed = record.criticalSent
    this.rejectActorWork(record, error, true)
    record.committed = null
    if (record.leases.size === 0 && this.disposal === null) { this.armIdle(record) }
  }

  private rejectActorWork(record: WorkerActorRecord, error: WorkerHostError, keepRelease: boolean): void {
    for (let id of Array.from(record.barriers.keys())) {
      let barrier = record.barriers.get(id)!
      if (!keepRelease || barrier.kind !== 'RELEASE') { this.finishBarrier(record, id, error) }
    }
    for (let id of Array.from(record.pauses.keys())) { this.finishPause(record, id, error) }
    record.effects.clear()
    record.ticks.clear()
  }

  private faultSlot(record: WorkerActorRecord, code: string): void {
    if ((this.records.get(record.appId) !== record && this.targets.get(record.appId)?.candidate !== record) ||
        this.faultError !== null) { return }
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
    for (let transition of this.targets.values()) {
      let candidate = transition.candidate
      this.clearFrameGate(candidate)
      candidate.state = 'FAULTED'
      candidate.transitionFrames.length = 0
      candidate.candidateFor = null
      transition.source.transition = null
      transition.reject?.(error)
    }
    this.targets.clear()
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
      this.rejectActorWork(record, error, false)
      record.leases.clear()
    }
    this.activations.clear()
    this.finishDispose(error)
    safe(() => this.syncActors())
    let notified: Set<AppSubscriber> = new Set<AppSubscriber>()
    for (let record of records) {
      if (notified.has(record.subscriber)) { continue }
      notified.add(record.subscriber)
      safe(() => record.subscriber.onError('host', code))
    }
    this.settleIdle()
  }

  private tickersPaused(record: WorkerActorRecord): boolean {
    return Array.from(record.leases.values()).some((lease: WorkerLease): boolean => lease.paused)
  }

  private activeLeases(record: WorkerActorRecord): number {
    let active = 0
    record.leases.forEach((lease: WorkerLease): void => {
      if (lease.state === 'ACTIVE') { active++ }
    })
    return active
  }

  /** §12: a CLOSING lease still receives the frames, snapshots and effects of inputs accepted before release. */
  private servingLeases(record: WorkerActorRecord): number {
    let serving = 0
    record.leases.forEach((lease: WorkerLease): void => {
      if (lease.state === 'ACTIVE' || lease.state === 'CLOSING') { serving++ }
    })
    return serving
  }

private clearIdle(appId: string): void {
    let timer = this.idleTimers.get(appId)
    if (timer !== undefined) {
      clearTimeout(timer)
      this.idleTimers.delete(appId)
    }
  }

  private copyOptions(options: AcquireOptions): AcquireOptions {
    return { mode: options.mode, persistKey: options.mode === 'LIVE_PERSISTENT' ? options.persistKey : '',
      seedState: options.mode === 'PREVIEW' ? '' : options.seedState }
  }

  private attach(record: WorkerActorRecord, leaseId: string): boolean {
    let message: WorkerAttach = { type: 'ATTACH', tickerEnabled: record.subscriber.onTickerDue !== undefined }
    return this.send(this.wire(record, leaseId, message))
  }

  private releaseWriter(record: WorkerActorRecord): void {
    if (!record.writerReserved || this.faultError !== null) { return }
    record.writerReserved = false
    safe(() => this.transport?.releaseWriter?.(record.persistKey))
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

  private rejection(handle: ActorHandle, allowPreview: boolean = false): RejectedAdmission | null {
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
    if (record.state !== 'READY' && record.state !== 'TRANSITIONING') {
      return { status: 'REJECTED', reason: 'ACTOR_NOT_READY' }
    }
    if (!allowPreview && record.mode === 'PREVIEW') { return { status: 'REJECTED', reason: 'PREVIEW_INERT' } }
    return null
  }

  private wire(record: WorkerActorRecord, leaseId: string, message: WorkerRoute): WorkerRoute {
    message.appId = record.appId
    message.vmGeneration = record.vmGeneration
    message.spawnId = record.spawnId
    message.orderingSegment = record.orderingSegment
    if (leaseId.length > 0) { message.leaseId = leaseId }
    return message
  }

  private admitInput(record: WorkerActorRecord, leaseId: string, input: InputEvent): AdmissionResult {
    let copy = this.copyInput(input)
    let message: WorkerInputMessage = { type: 'INPUT', inputSeq: 0, kind: copy.kind, action: copy.action,
      payload: copy.payload, persist: copy.persist, draws: copy.draws }
    if (copy.skipIfSame !== undefined) { message.skipIfSame = copy.skipIfSame }
    return this.admit(record, leaseId, message, false, copy.kind !== 'SURFACE_MOVE')
  }

  private admit(record: WorkerActorRecord, leaseId: string, message: WorkerRoute,
      critical: boolean, ordered: boolean): AdmissionResult {
    let inFlight = critical ? record.inFlightCritical() : record.inFlightInput()
    let limit = critical ? MAILBOX_CRITICAL_SLOTS : MAILBOX_INPUT_SLOTS
    if (inFlight >= limit) {
      if (critical) { record.criticalAtLimit = true }
      else { record.inputAtLimit = true }
      return { status: 'BACKPRESSURE' }
    }
    let inputSeq = ordered ? record.nextInputSeq + 1 : 0
    if (ordered) { message.inputSeq = inputSeq }
    if (!this.send(this.wire(record, leaseId, message))) { return { status: 'REJECTED', reason: 'HOST_WORKER_POST_FAILED' } }
    if (critical) { record.criticalSent++; record.criticalAtLimit = inFlight + 1 === limit }
    else { record.inputSent++; record.inputAtLimit = inFlight + 1 === limit }
    if (ordered || critical) { record.orderingSegment++ }
    if (ordered) {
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
