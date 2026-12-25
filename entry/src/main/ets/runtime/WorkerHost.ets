import { FRAME_GATE_TIMEOUT_MS, GRACEFUL_TERMINATE_TIMEOUT_MS, MAILBOX_CRITICAL_SLOTS, MAILBOX_INPUT_SLOTS,
  MAX_HELD_FRAME_MESSAGES, WORKER_IDLE_GRACE_MS } from './HostPolicy'
import { RealActorEnv } from './shared/ActorEnv'
import type { ActorEnv } from './shared/ActorEnv'
import type { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest, InputEvent,
  InputPayload, ProgramRef, RejectedAdmission, RuntimeMode, SceneEventPayload, SurfaceFrameEvent,
  WorkerDestroyMessage, WorkerFrameAck, WorkerInput, WorkerQuiesce, WorkerRuntimeFlags, WorkerSpawn } from './shared/Messages'
import { decodeWorkerFrame } from './shared/FrameCodec'
import { safe } from './shared/HostTurnResult'

export type WorkerRecordState = 'STARTING' | 'READY' | 'IDLE' | 'STOPPING' | 'GONE' | 'FAULTED' |
  'ACTOR_FAULTED' | 'TRANSITIONING'

export type WorkerLeaseState = 'ACTIVE' | 'CLOSING'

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
  receivedFrameSeq: number = 0
  generationPinned: boolean = false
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

class WorkerActivation {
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
export class WorkerHost {
  private readonly records: Map<string, WorkerActorRecord> = new Map<string, WorkerActorRecord>()
  private readonly transport: WorkerHostTransport | null
  private readonly flags: WorkerRuntimeFlags
  private readonly idleGraceMs: number
  private readonly gateEnv: ActorEnv
  private readonly activations: Map<string, WorkerActivation> = new Map<string, WorkerActivation>()
  private readonly idleTimers: Map<string, number> = new Map<string, number>()
  private readonly releases: WeakMap<Object, Promise<void>> = new WeakMap<Object, Promise<void>>()
  private stopTimer: number = -1
  private nextLease: number = 0
  private nextSpawn: number = 0

  constructor(transport: WorkerHostTransport | null = null,
      flags: WorkerRuntimeFlags = { vmJournal: true, journalMode: 'JOURNAL' },
      idleGraceMs: number = WORKER_IDLE_GRACE_MS, gateEnv: ActorEnv = new RealActorEnv()) {
    this.transport = transport
    this.flags = flags
    this.idleGraceMs = idleGraceMs
    this.gateEnv = gateEnv
  }

  async acquire(appId: string, program: ProgramRef, options: AcquireOptions,
      subscriber: AppSubscriber): Promise<ActorHandle> {
    if (appId.length === 0 || program.vbc2.length === 0) {
      throw new WorkerHostError('ACTOR_NOT_READY')
    }
    if (options.mode === 'LIVE_PERSISTENT') {
      throw new WorkerHostError('HOST_MODE_NOT_ALLOWED')
    }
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
      if (existing.state === 'IDLE') { existing.state = 'READY' }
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
      return handle
    }
    if (this.records.size > 0) { throw new WorkerHostError('HOST_WORKER_BUSY') }
    let transport = this.transport
    if (transport === null) { throw new WorkerHostError('HOST_WORKER_UNAVAILABLE') }
    let spawnId = 'spawn:' + (++this.nextSpawn).toString()
    let record = new WorkerActorRecord(appId, 1, options, program, subscriber)
    this.records.set(appId, record)
    record.spawnId = spawnId
    let activation = new WorkerActivation()
    this.activations.set(appId, activation)
    this.syncActors()
    let handle = this.openLease(record)
    let spawn: WorkerSpawn = {
      type: 'SPAWN', appId, spawnId, vmGenerationHint: 1, mode: options.mode,
      program: { vbc2: program.vbc2, stamp: program.stamp, programHash: program.programHash },
      persistKey: '',
      seedState: options.seedState, flags: this.flags
    }
    try {
      await transport.whenReady()
      if (record.state !== 'STARTING') { await activation.promise }
      if (!transport.post(spawn)) { throw new WorkerHostError('HOST_WORKER_POST_FAILED') }
      await activation.promise
    } catch (error) {
      if (this.records.get(appId) === record) {
        this.activations.delete(appId)
        this.records.delete(appId)
        record.leases.clear()
        this.syncActors()
      }
      throw error as Error
    }
    return handle
  }

  release(handle: ActorHandle, _options?: Object): Promise<void> {
    let previous = this.releases.get(handle)
    if (previous !== undefined) { return previous }
    let record = this.records.get(handle.appId)
    if (record === undefined || record.vmGeneration !== handle.vmGeneration) {
      return Promise.reject(new WorkerHostError('INVALID_HANDLE'))
    }
    let lease = record.leases.get(handle.leaseId)
    if (lease === undefined) { return Promise.reject(new WorkerHostError('INVALID_HANDLE')) }
    if (record.state === 'FAULTED') { return Promise.reject(new WorkerHostError('ACTOR_NOT_READY')) }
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
      if (record.state === 'IDLE' || record.state === 'ACTOR_FAULTED') { this.armIdle(record) }
    }
  }

  /** Every non-handshake message of the current epoch, as delivered by WorkerSlot.onMessage. */
  receive(message: Object): void {
    let type = messageType(message)
    if (type === 'FRAME') { this.receiveFrame(message); return }
    if (type === 'READY') { this.receiveReady(message); return }
    if (type === 'SPAWN_FAILED') { this.receiveSpawnFailed(message); return }
    if (type === 'CONSUMED') { this.receiveConsumed(message); return }
    if (type === 'ERROR') { this.receiveError(message); return }
    if (type === 'STOPPED') { this.receiveStopped(); return }
  }

  record(appId: string): WorkerActorRecord | undefined {
    return this.records.get(appId)
  }

  private openLease(record: WorkerActorRecord): ActorHandle {
    let handle: ActorHandle = { appId: record.appId, vmGeneration: record.vmGeneration,
      leaseId: 'lease:' + (++this.nextLease).toString() }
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
    if (released && this.activeLeases(record) > 0) {
      const subscriber = record.subscriber
      safe(() => subscriber.onMailboxWritable())
    }
  }

  private receiveFrame(message: Object): void {
    let appId = stringField(message, 'appId')
    const record = this.records.get(appId)
    const sequence = numberField(message, 'frameSeq')
    if (record === undefined || !Number.isSafeInteger(sequence) || sequence < 1 ||
        !this.acceptFrameIdentity(record, message, true) || sequence <= record.receivedFrameSeq) { return }
    record.receivedFrameSeq = sequence
    const frame = decodeWorkerFrame(message)
    const subscriber = record.subscriber
    const ack: WorkerFrameAck = { type: 'FRAME_ACK', appId, spawnId: record.spawnId,
      vmGeneration: record.vmGeneration, frameSeq: sequence }
    if (frame === null || frame.runtimeMode !== record.mode) {
      const applied = numberField(message, 'appliedSeq')
      if (Number.isSafeInteger(applied) && applied > 0 && applied <= record.nextInputSeq) {
        safe(() => subscriber.onError('host', 'HOST_FRAME_DECODE', applied))
      } else {
        safe(() => subscriber.onError('host', 'HOST_FRAME_DECODE'))
      }
    } else {
      record.deliveredFrameSeq = sequence
      safe(() => subscriber.onViewFrame(frame))
    }
    if (!this.send(ack)) { this.faultFramePath(record, 'HOST_WORKER_POST_FAILED'); return }
    this.drainFrameGate(record)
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
    if (record.held.length === 0 && sequence <= record.deliveredFrameSeq) {
      this.deliverControl(record, message)
      return
    }
    if (record.held.length >= MAX_HELD_FRAME_MESSAGES) {
      this.faultFramePath(record, 'HOST_FRAME_GATE_OVERFLOW')
      return
    }
    record.held.push(new HeldFrameMessage(message, sequence, this.gateEnv.now() + FRAME_GATE_TIMEOUT_MS))
    if (record.held.length === 1) { this.armFrameGate(record) }
  }

  private drainFrameGate(record: WorkerActorRecord): void {
    if (record.held.length === 0) { return }
    while (record.held.length > 0 && record.held[0].sequence <= record.deliveredFrameSeq) {
      this.deliverControl(record, record.held.shift()!.message)
    }
    this.armFrameGate(record)
  }

  private armFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.spawnId)
    if (record.held.length === 0) { return }
    let remaining = record.held[0].deadline - this.gateEnv.now()
    if (remaining <= 0) { this.faultFramePath(record, 'HOST_FRAME_GATE_TIMEOUT'); return }
    this.gateEnv.startTimer(record.spawnId, remaining, (): void => {
      this.faultFramePath(record, 'HOST_FRAME_GATE_TIMEOUT')
    })
  }

  private clearFrameGate(record: WorkerActorRecord): void {
    this.gateEnv.stopTimer(record.spawnId)
    record.held.length = 0
  }

  private deliverControl(record: WorkerActorRecord, message: Object): void {
    if (messageType(message) === 'ERROR') { this.deliverError(record, message); return }
    if (record.state !== 'STARTING') { return }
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
    let activation = this.activations.get(appId)
    this.clearFrameGate(record)
    this.activations.delete(appId)
    this.records.delete(appId)
    this.syncActors()
    record.leases.clear()
    if (activation !== undefined && activation.reject !== null) {
      activation.reject(new WorkerHostError(stringField(message, 'message'),
        stringField(message, 'kind') + ': ' + stringField(message, 'message')))
    }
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

  private receiveStopped(): void {
    this.records.forEach((record: WorkerActorRecord): void => {
      if (record.state !== 'STOPPING') { return }
      this.clearStopTimer()
      let destroy: WorkerDestroyMessage = { type: 'DESTROY' }
      if (!this.send(destroy)) {
        this.failStop(record, 'HOST_WORKER_POST_FAILED')
        return
      }
      record.state = 'GONE'
      this.clearFrameGate(record)
      this.records.delete(record.appId)
      this.syncActors()
    })
  }

  private adoptGeneration(record: WorkerActorRecord, generation: number): void {
    if (!Number.isSafeInteger(generation) || generation < 1 || generation === record.vmGeneration) { return }
    record.vmGeneration = generation
    record.leases.forEach((lease: WorkerLease): void => { lease.handle.vmGeneration = generation })
  }

  private armIdle(record: WorkerActorRecord): void {
    this.clearIdle(record.appId)
    let timer = setTimeout((): void => {
      this.idleTimers.delete(record.appId)
      if ((record.state !== 'IDLE' && record.state !== 'ACTOR_FAULTED') || record.leases.size !== 0) { return }
      record.state = 'STOPPING'
      let quiesce: WorkerQuiesce = { type: 'QUIESCE' }
      if (!this.send(quiesce)) {
        this.failStop(record, 'HOST_WORKER_POST_FAILED')
        return
      }
      this.stopTimer = setTimeout((): void => {
        this.stopTimer = -1
        if (record.state === 'STOPPING') { this.failStop(record, 'HOST_WORKER_TERMINATE_TIMEOUT') }
      }, GRACEFUL_TERMINATE_TIMEOUT_MS)
    }, this.idleGraceMs)
    this.idleTimers.set(record.appId, timer)
  }

  private clearStopTimer(): void {
    if (this.stopTimer !== -1) {
      clearTimeout(this.stopTimer)
      this.stopTimer = -1
    }
  }

  private failStop(record: WorkerActorRecord, code: string): void {
    this.clearStopTimer()
    record.state = 'FAULTED'
    safe(() => this.transport?.terminate?.())
    safe(() => record.subscriber.onError('host', code))
  }

  private faultFramePath(record: WorkerActorRecord, code: string): void {
    if (this.records.get(record.appId) !== record || record.state === 'FAULTED') { return }
    this.workerFault(code)
    let transport = this.transport
    if (transport?.fault !== undefined) { safe(() => transport?.fault!(code)) }
    else { safe(() => transport?.terminate?.()) }
  }

  workerFault(code: string): void {
    this.clearStopTimer()
    this.records.forEach((record: WorkerActorRecord): void => {
      if (record.state === 'FAULTED') { return }
      record.state = 'FAULTED'
      this.clearIdle(record.appId)
      this.clearFrameGate(record)
      let error = new WorkerHostError(code)
      let activation = this.activations.get(record.appId)
      this.activations.delete(record.appId)
      activation?.reject?.(error)
      record.leases.forEach((lease: WorkerLease): void => { lease.release?.reject?.(error) })
      safe(() => record.subscriber.onError('host', code))
    })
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
    return this.transport !== null && this.transport.post(message)
  }

  private syncActors(): void {
    if (this.transport !== null && this.transport.setActorCount !== undefined) {
      this.transport.setActorCount(this.records.size)
    }
  }

  private rejection(handle: ActorHandle): RejectedAdmission | null {
    let record = this.records.get(handle.appId)
    if (record === undefined) { return { status: 'REJECTED', reason: 'STALE_HANDLE' } }
    let lease = record.leases.get(handle.leaseId)
    if (lease === undefined || lease.record !== record ||
        lease.handle.appId !== handle.appId ||
        lease.handle.vmGeneration !== handle.vmGeneration ||
        record.vmGeneration !== handle.vmGeneration) {
      return { status: 'REJECTED', reason: 'STALE_HANDLE' }
    }
    if (lease.state === 'CLOSING') { return { status: 'REJECTED', reason: 'LEASE_CLOSING' } }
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
