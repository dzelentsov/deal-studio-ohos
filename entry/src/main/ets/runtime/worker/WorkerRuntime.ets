import { MAX_ACTORS_PER_WORKER, FRAME_OVERSIZE_WARNING_MS, PROTOCOL_VERSION, MAILBOX_CRITICAL_SLOTS,
  MAILBOX_INPUT_SLOTS, MAILBOX_WORKER_TICK_SLOTS, MAX_PENDING_EFFECTS, SURFACE_FRAME_ELAPSED_CAP_MS,
  SURFACE_RESUME_ELAPSED_CAP_MS } from '../HostPolicy'
import type { HostPolicy } from '../HostPolicy'
import { CommitPolicy } from '../CommitPolicy'
import type { AcquireOptions, DrawRequest, InputPayload, ProgramRef, RevisionedEffectRequest, RuntimeMode,
  SurfaceFrameEvent, UiFrame, WorkerActorError, WorkerActorReady, WorkerHello, WorkerMessageError, WorkerReady,
  WorkerSpawn, WorkerSpawnFailed, WorkerStopped, WorkerConsumed, WorkerTestEcho, WorkerTestStuck } from '../shared/Messages'
import type { HostEffect, VeraUiNode } from '../../vera/VeraUi'
import { ProjectStateLifecycles, ProjectStateMigration } from '../../vera/ProjectStateMigration'
import type { ProjectInitialStatePort, ProjectMigrationMetadata, ProjectStateRecoveryOwner, ProjectStateRecoveryScope,
  ProjectStateTaskPoolCleanupPort, ProjectStateTaskPoolPort } from '../../vera/ProjectStateMigration'
import { RealActorEnv } from '../shared/ActorEnv'
import type { ActorHooks, ActorPorts, ActorVersion, TickerDue, TickerFiring, WorkerTickerEntry } from '../shared/ActorPorts'
import type { ProjectRuntimeFlags } from '../shared/StateServices'
import type { StateStoragePort } from '../shared/StatePort'
import { STATE_MAX_BYTES } from '../shared/Limits'
import { statePayloadBytes } from '../StateFormat'
import { StateIoDirect } from './StateIoDirect'
import { checkStateFixtureDirectory, isWorkerStateFixtureAllowed } from './StateFixture'

import { AppActor, AppActorTurnError } from '../AppActor'
import type { RuntimeValue } from '../../vera/VeraInterpreter'
import { VeraBooleanValue, VeraNumberValue, VeraStringValue } from '../../vera/VeraInterpreter'
import { pointerValue } from '../../vera/VeraGfx'
import { sceneEventValue } from '../../vera/VeraScene'
import { FrameBuilder, FrameBuildHooks } from '../shared/FrameBuilder'
import { encodeWorkerFrame, frameFits, mergeFrameGfx } from '../shared/FrameCodec'
import type { FrameEnvelope } from '../shared/FrameCodec'
import { chain } from '../shared/HostTurnResult'
import { ActorMailbox } from '../shared/ActorMailbox'
import { WorkerStateServices } from './WorkerStateServices'

/** The part of ThreadWorkerGlobalScope this runtime needs; WorkerEntry passes the real port. */
export interface WorkerRuntimePort {
  postMessage(message: Object): void
  postFrame(frame: FrameEnvelope): void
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

function booleanField(message: Object, key: string): boolean {
  return field(message, key) === true
}

function stringField(message: Object, key: string): string {
  let value = field(message, key)
  return typeof value === 'string' ? value as string : ''
}

function validPolicy(policy: HostPolicy | null | undefined): boolean {
  return policy !== null && policy !== undefined &&
    Number.isSafeInteger(policy.maxMessageBytes) && policy.maxMessageBytes > 0 &&
    Number.isSafeInteger(policy.slowTickerThresholdMs) && policy.slowTickerThresholdMs > 0
}

function validMode(mode: string): boolean {
  return mode === 'PREVIEW' || mode === 'LIVE_EPHEMERAL' || mode === 'LIVE_PERSISTENT'
}

function validProgram(program: Object | undefined): boolean {
  if (program === null || program === undefined || typeof program !== 'object') { return false }
  let raw = program as Record<string, Object>
  return typeof raw['vbc2'] === 'string' && (raw['vbc2'] as string).length > 0 &&
    typeof raw['stamp'] === 'string' && typeof raw['programHash'] === 'string' &&
    /^sha256:[0-9a-f]{64}$/.test(raw['programHash'] as string)
}

function validFlags(flags: Object | undefined): boolean {
  if (flags === null || flags === undefined || typeof flags !== 'object') { return false }
  let raw = flags as Record<string, Object>
  return typeof raw['vmJournal'] === 'boolean' && raw['journalMode'] === 'JOURNAL'
}

export class FrameOutbox {
  private readonly maxBytes: number
  private readonly send: (frame: FrameEnvelope) => void
  private pending: FrameEnvelope | null = null
  private inFlight: number = 0
  private lastSequence: number = 0

  constructor(maxBytes: number, send: (frame: FrameEnvelope) => void) {
    this.maxBytes = maxBytes
    this.send = send
  }

  lastAccepted(): number { return this.lastSequence }

  private settleIdle: (() => void) | null = null
  private settlePending: (() => void) | null = null

  whenPendingSent(): Promise<void> {
    if (this.pending === null) { return Promise.resolve() }
    return new Promise<void>((resolve): void => { this.settlePending = resolve })
  }

  private resolvePending(): void {
    let settle = this.settlePending
    this.settlePending = null
    settle?.()
  }

  whenIdle(): Promise<void> {
    if (this.inFlight === 0) { return Promise.resolve() }
    return new Promise<void>((resolve): void => { this.settleIdle = resolve })
  }

  reset(keepSequence: boolean = false): void {
    this.pending = null
    this.inFlight = 0
    if (!keepSequence) { this.lastSequence = 0 }
    this.resolveIdle()
    this.resolvePending()
  }

  private resolveIdle(): void {
    let settle = this.settleIdle
    this.settleIdle = null
    settle?.()
  }

  completePending(appliedSeq: number, stateRevision: number): boolean {
    let pending = this.pending
    if (pending === null) { return false }
    pending.appliedSeq = Math.max(pending.appliedSeq, appliedSeq)
    pending.stateRevision = Math.max(pending.stateRevision, stateRevision)
    return true
  }

  emit(frame: FrameEnvelope): boolean {
    if (!frameFits(frame, this.maxBytes)) { return false }
    let previous = this.pending
    if (previous !== null) {
      let payload = frame.payload
      let scenes = frame.scenes
      let gfx = frame.gfx
      if (payload === '') { frame.payload = previous.payload }
      if (scenes === '') { frame.scenes = previous.scenes }
      frame.gfx = mergeFrameGfx(previous.gfx, gfx)
      if (!frameFits(frame, this.maxBytes)) {
        frame.payload = payload
        frame.scenes = scenes
        frame.gfx = gfx
      }
      frame.reveal = previous.reveal || frame.reveal
      frame.appliedSeq = Math.max(previous.appliedSeq, frame.appliedSeq)
      frame.stateRevision = Math.max(previous.stateRevision, frame.stateRevision)
    }
    frame.frameSeq = ++this.lastSequence
    if (this.inFlight !== 0) { this.pending = frame }
    else { this.sendNext(frame) }
    return true
  }

  acknowledge(sequence: number): void {
    if (this.inFlight === 0 || sequence !== this.inFlight) { return }
    this.inFlight = 0
    let pending = this.pending
    this.pending = null
    if (pending !== null) { this.sendNext(pending); this.resolvePending() }
    else { this.resolveIdle() }
  }

  private sendNext(frame: FrameEnvelope): void {
    this.inFlight = frame.frameSeq
    this.send(frame)
  }
}

class RuntimeStateServices extends WorkerStateServices {
  private currentFlags: ProjectRuntimeFlags

  constructor(flags: ProjectRuntimeFlags) {
    super(flags)
    this.currentFlags = flags
  }

  configure(flags: ProjectRuntimeFlags): void { this.currentFlags = flags }

  runtimeFlags(): ProjectRuntimeFlags {
    return { vmJournal: this.currentFlags.vmJournal, journalMode: 'JOURNAL' }
  }
}

class FixtureStateServices extends RuntimeStateServices {
  private readonly baseDir: string
  private readonly appId: string
  private readonly migration: ProjectStateMigration

  constructor(flags: ProjectRuntimeFlags, baseDir: string, appId: string) {
    super(flags)
    this.baseDir = baseDir
    this.appId = appId
    let unsupported = (): never => { throw new Error('WORKER_STATE_STORAGE_UNSUPPORTED') }
    let metadata: ProjectMigrationMetadata = { prepareVersion: unsupported, publishVersion: unsupported,
      listVersions: unsupported, removeVersionMetadata: unsupported, removeProjectMetadata: unsupported }
    let tasks: ProjectStateTaskPoolPort = { load: unsupported, readHeader: unsupported }
    let initial: ProjectInitialStatePort = { acceptInitialState: unsupported }
    let cleanup: ProjectStateTaskPoolCleanupPort = { removeStateFilesKeepingStableLocks: unsupported }
    this.migration = new ProjectStateMigration(metadata, tasks, initial, new ProjectStateLifecycles(), cleanup)
  }

  createStateStorage(): StateStoragePort {
    return new StateIoDirect(this.baseDir, true, this.appId, STATE_MAX_BYTES)
  }

  trackStateOperation<T>(appId: string, operation: () => Promise<T>): Promise<T> {
    return this.migration.trackStateOperation(appId, operation)
  }

  trackStateActivation<T>(appId: string, operation: (owner: ProjectStateRecoveryOwner) => Promise<T>): Promise<T> {
    return this.migration.trackStateActivation(appId, operation)
  }

  withExclusiveStateRecovery<T>(appId: string, owner: ProjectStateRecoveryOwner,
      operation: (scope: ProjectStateRecoveryScope) => Promise<T>): Promise<T> {
    return this.migration.withExclusiveStateRecovery(appId, owner, operation)
  }
}

class WorkerLeaseState {
  tickerEnabled: boolean
  editsPending: boolean = false

  constructor(tickerEnabled: boolean) { this.tickerEnabled = tickerEnabled }
}

class WorkerEffectResult {
  readonly leaseId: string
  readonly handler: string

  constructor(leaseId: string, handler: string) {
    this.leaseId = leaseId
    this.handler = handler
  }
}

class WorkerMailboxInput {
  readonly firstAdmission: number
  readonly critical: boolean
  readonly token: WorkerTickerEntry | null
  readonly generation: number
  leaseId: string
  readonly stage2: boolean
  input: Object | null
  flushAdmitted: boolean = false
  gateApplied: boolean = false
  periodicCheckpoint: boolean = false
  segment: number = 0

  constructor(input: Object | null, firstAdmission: number, critical: boolean, token: WorkerTickerEntry | null,
      generation: number, leaseId: string, stage2: boolean = false) {
    this.input = input
    this.firstAdmission = firstAdmission
    this.critical = critical
    this.token = token
    this.generation = generation
    this.leaseId = leaseId
    this.stage2 = stage2
  }
}

function validInput(message: Object): boolean {
  let seq = numberField(message, 'inputSeq')
  let segment = numberField(message, 'orderingSegment')
  let generation = numberField(message, 'vmGeneration')
  return stringField(message, 'appId').length > 0 && Number.isSafeInteger(generation) && generation >= 1 &&
    typeof field(message, 'leaseId') === 'string' && stringField(message, 'kind').length > 0 &&
    Number.isSafeInteger(segment) && segment >= 0 && Number.isSafeInteger(seq) && seq >= 0
}

function creditClass(kind: string): string {
  switch (kind) {
    case 'REFRESH':
    case 'EFFECT_RESULT': return 'CRITICAL'
    case 'STOP_TICKERS':
    case 'PAUSE':
    case 'RESUME':
    case 'EDITS':
    case 'COMPOSITION':
    case 'SNAPSHOT':
    case 'RELEASE':
    case 'ATTACH':
    case 'IDLE':
    case 'PROMOTE':
    case 'REPLACE_PROGRAM':
    case 'CHECKPOINT': return 'CONTROL'
    default: return 'INPUT'
  }
}

function isTickerControl(kind: string): boolean {
  return kind === 'STOP_TICKERS' || kind === 'EDITS' || kind === 'COMPOSITION' || kind === 'PAUSE' || kind === 'RESUME'
}

function canCoalesce(kind: string): boolean {
  return kind === 'SURFACE_MOVE' || kind === 'SURFACE_FRAME' || kind === 'REQUEST_VIEW' || kind === 'REQUEST_DRAW'
}

function surfaceField(input: Object): SurfaceFrameEvent | undefined {
  let frame = asObject(field(input, 'frame')) as SurfaceFrameEvent | undefined
  return frame !== undefined && Array.isArray(frame.actions) && Array.isArray(frame.draws) &&
    Number.isFinite(frame.elapsed) ? frame : undefined
}

function drawsField(message: Object): DrawRequest[] {
  let draws = field(message, 'draws')
  return Array.isArray(draws) ? draws as DrawRequest[] : []
}

function asObject(value: Object | undefined): Object | undefined {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value : undefined
}

function safeCounter(value: number, min: number = 0): boolean {
  return Number.isSafeInteger(value) && value >= min
}

function optionalFlag(message: Object, key: string): boolean {
  let value = field(message, key)
  return value === undefined || typeof value === 'boolean'
}

function stage2Input(message: Object, type: string, testMode: boolean): Record<string, Object> | undefined {
  let generation = numberField(message, 'vmGeneration')
  let segment = field(message, 'orderingSegment')
  let seq = numberField(message, 'inputSeq')
  let lease = field(message, 'leaseId')
  let kind = type
  if (type === 'BARRIER' || type === 'INPUT') { kind = stringField(message, 'kind') }
  if (!safeCounter(generation, 1) || (segment !== undefined && !safeCounter(numberField(message, 'orderingSegment'))) ||
      (lease !== undefined && (typeof lease !== 'string' || lease.length === 0)) ||
      (field(message, 'spawnId') !== undefined && stringField(message, 'spawnId').length === 0)) { return undefined }
  let out: Record<string, Object> = { ...(message as Record<string, Object>), kind, inputSeq: 0,
    orderingSegment: segment === undefined ? 0 : segment }
  switch (type) {
    case 'INPUT':
      if (typeof lease !== 'string' || kind.length === 0 || (kind !== 'SURFACE_MOVE' && !safeCounter(seq, 1))) {
        return undefined
      }
      if (kind !== 'SURFACE_MOVE') { out['inputSeq'] = seq }
      break
    case 'SURFACE_FRAME': {
      let elapsed = numberField(message, 'elapsed')
      let actions = field(message, 'actions')
      let draws = field(message, 'draws')
      let startedAt = field(message, 'loopStartedAt')
      if (typeof lease !== 'string' || !Number.isFinite(elapsed) || elapsed < 0 || !Array.isArray(actions) ||
          !(actions as Object[]).every((action: Object): boolean => typeof action === 'string') || !Array.isArray(draws) ||
          !safeCounter(numberField(message, 'stopEpoch')) || !optionalFlag(message, 'resumeFrame') ||
          !optionalFlag(message, 'worldOnly') || !optionalFlag(message, 'worldStopping') ||
          (startedAt !== undefined && !Number.isFinite(numberField(message, 'loopStartedAt')))) { return undefined }
      let frame: SurfaceFrameEvent = { elapsed, actions: actions as string[], draws: draws as DrawRequest[] }
      if (startedAt !== undefined) { frame.loopStartedAt = numberField(message, 'loopStartedAt') }
      if (field(message, 'resumeFrame') !== undefined) { frame.resumeFrame = booleanField(message, 'resumeFrame') }
      if (field(message, 'worldOnly') !== undefined) { frame.worldOnly = booleanField(message, 'worldOnly') }
      if (field(message, 'worldStopping') !== undefined) { frame.worldStopping = booleanField(message, 'worldStopping') }
      out['frame'] = frame
      break
    }
    case 'REQUEST_VIEW':
    case 'REQUEST_DRAW':
      if (typeof lease !== 'string' || !Array.isArray(field(message, 'draws'))) { return undefined }
      break
    case 'REFRESH':
      if (field(message, 'source') !== 'APP') { return undefined }
      break
    case 'EFFECT_RESULT':
      if (!safeCounter(seq, 1) || !safeCounter(numberField(message, 'effectId'), 1) ||
          typeof field(message, 'text') !== 'string') { return undefined }
      out['inputSeq'] = seq
      break
    case 'TICK':
      if (!safeCounter(seq, 1) || !safeCounter(numberField(message, 'stopEpoch')) ||
          stringField(message, 'tickRequestId').length === 0) { return undefined }
      out['kind'] = 'TICK_FLUSHED'
      out['inputSeq'] = seq
      break
    case 'ATTACH':
      if (typeof lease !== 'string' || typeof field(message, 'tickerEnabled') !== 'boolean') { return undefined }
      break
    case 'EDITS':
      if (typeof field(message, 'uncommitted') !== 'boolean' || typeof field(message, 'pending') !== 'boolean') {
        return undefined
      }
      break
    case 'COMPOSITION':
      if (typeof field(message, 'composing') !== 'boolean') { return undefined }
      break
    case 'PAUSE':
      if (field(message, 'reason') !== 'BACKGROUND') { return undefined }
      break
    case 'RESUME': break
    case 'STOP_TICKERS':
      if (!optionalFlag(message, 'hold')) { return undefined }
      break
    case 'BARRIER':
      if (!safeCounter(numberField(message, 'barrierId')) ||
          (kind !== 'RELEASE' && kind !== 'SNAPSHOT' && (kind !== 'IDLE' || !testMode)) ||
          !optionalFlag(message, 'saveState') || !optionalFlag(message, 'last') ||
          (kind === 'RELEASE' && (typeof field(message, 'saveState') !== 'boolean' ||
            typeof field(message, 'last') !== 'boolean'))) { return undefined }
      break
    case 'REPLACE_PROGRAM':
      if (!safeCounter(numberField(message, 'oldGeneration'), 1) || stringField(message, 'oldSpawnId').length === 0 ||
          !safeCounter(numberField(message, 'vmGenerationHint'), 1) || !validProgram(field(message, 'program')) ||
          !validFlags(field(message, 'flags')) || typeof field(message, 'seedState') !== 'string') { return undefined }
      if (stringField(message, 'targetAppId').length === 0 || stringField(message, 'spawnId').length === 0 ||
          !validMode(stringField(message, 'mode')) || typeof field(message, 'persistKey') !== 'string') { return undefined }
      break
    case 'PROMOTE':
      if (stringField(message, 'targetAppId').length === 0 || stringField(message, 'spawnId').length === 0 ||
          !validMode(stringField(message, 'mode')) || typeof field(message, 'persistKey') !== 'string') { return undefined }
      break
    default: return undefined
  }
  delete out['requestId']
  return out
}

class WorkerSourceRoute {
  constructor(readonly appId: string, readonly spawnId: string, readonly generation: number,
      readonly replace: boolean) {}

  matches(message: Object): boolean {
    return stringField(message, 'appId') === this.appId && stringField(message, 'spawnId') === this.spawnId &&
      numberField(message, 'vmGeneration') === this.generation
  }
}

class WorkerActivationOutput {
  constructor(readonly frame: UiFrame, readonly wire: FrameEnvelope, readonly snapshot: string,
      readonly effects: HostEffect[], readonly snapshotTooLarge: boolean) {}
}

class WorkerActorSession {
  private readonly port: WorkerRuntimePort
  private appId: string
  private spawnId: string
  private program: ProgramRef
  private options: AcquireOptions
  private readonly services: RuntimeStateServices
  private readonly fixture: boolean
  private readonly reserveTarget: (target: string) => boolean
  private readonly releaseTarget: (target: string) => void
  private readonly moveActor: (source: string, target: string) => void
  private readonly testMode: boolean
  private stage2Lifecycle: boolean = false
  private transitionAppId: string = ''
  private sourceRoute: WorkerSourceRoute | null = null
  private readonly slowTickerThresholdMs: number
  private readonly maxFrameBytes: number
  private readonly failed: (appId: string) => void
  private mode: RuntimeMode
  private vmGeneration: number
  private actor: AppActor | null = null
  private readonly mailbox: ActorMailbox<WorkerMailboxInput> = new ActorMailbox<WorkerMailboxInput>()
  private readonly idleBarriers: number[] = []
  private drainTimer: number = -1
  private ready: boolean = false
  private running: boolean = false
  private disposed: boolean = false
  private faulted: boolean = false
  private quiesceRequested: boolean = false
  private quiesceSent: boolean = false
  private appliedSeq: number = 0
  private readonly outbox: FrameOutbox
  private readonly measureFrames: boolean
  private currentDraws: DrawRequest[] = []
  private turnStartedAt: number = 0
  private firstFrameSeq: number = 0
  private inputReported: boolean = false
  private inputFramed: boolean = false
  private lastOversizeAt: number = -Infinity
  private startupFrameError: string = ''
  private readonly env: RealActorEnv = new RealActorEnv()
  private inputReceived: number = 0
  private inputConsumed: number = 0
  private criticalReceived: number = 0
  private criticalConsumed: number = 0
  private consumedDirty: boolean = false
  private current: WorkerMailboxInput | null = null
  private currentInputSeq: number = 0
  private segment: number = 0
  private workerTicks: number = 0
  private readonly checkpointMs: number = new CommitPolicy().checkpointMs
  private checkpointTimerArmed: boolean = false
  private checkpointDue: boolean = false
  private checkpointQueued: boolean = false
  private stateRevision: number = 0
  private actorGeneration: number = 0
  private transitionSnapshot: string = ''
  private transitionSavedProject: string = ''
  private transitionWarning: string = ''
  private readonly leases: Map<string, WorkerLeaseState> = new Map<string, WorkerLeaseState>()
  private readonly effects: Map<number, WorkerEffectResult> = new Map<number, WorkerEffectResult>()
  private effectSeq: number = 0
  private publications: Record<string, Object>[] = []
  private transitionGeneration: number = 0
  private transitionVersion: ActorVersion | undefined = undefined
  private transitionFrame: UiFrame | null = null
  private transitionEffects: HostEffect[] = []
  private transitionError: AppActorTurnError | null = null

  constructor(port: WorkerRuntimePort, spawn: WorkerSpawn, policy: HostPolicy, measureFrames: boolean,
      fixtureBase: string, failed: (appId: string) => void, reserveTarget: (target: string) => boolean,
      releaseTarget: (target: string) => void, moveActor: (source: string, target: string) => void) {
    this.port = port
    this.measureFrames = measureFrames
    this.outbox = new FrameOutbox(policy.maxMessageBytes, (frame: FrameEnvelope): void => {
      if (this.measureFrames && frame.timing !== '') {
        let split = frame.timing.lastIndexOf(',')
        frame.timing = frame.timing.slice(0, split) + ',' + Date.now().toString() + frame.timing.slice(split)
      }
      try { this.port.postFrame(frame) } catch (_) {
        let fault: WorkerMessageError = { type: 'WORKER_MESSAGE_ERROR' }
        this.port.postMessage(fault)
      }
    })
    this.failed = failed
    this.reserveTarget = reserveTarget
    this.releaseTarget = releaseTarget
    this.moveActor = moveActor
    this.testMode = measureFrames
    this.appId = spawn.appId
    this.spawnId = spawn.spawnId
    this.program = { vbc2: spawn.program.vbc2, stamp: spawn.program.stamp, programHash: spawn.program.programHash }
    this.mode = spawn.mode
    this.vmGeneration = spawn.vmGenerationHint
    let flags: ProjectRuntimeFlags = { vmJournal: spawn.flags.vmJournal, journalMode: 'JOURNAL' }
    this.fixture = fixtureBase.length > 0
    this.services = this.fixture ? new FixtureStateServices(flags, fixtureBase, spawn.appId) : new RuntimeStateServices(flags)
    this.slowTickerThresholdMs = policy.slowTickerThresholdMs
    this.maxFrameBytes = policy.maxMessageBytes
    this.options = { mode: spawn.mode, persistKey: spawn.persistKey, seedState: spawn.seedState }
  }

  start(): void {
    let hooks: ActorHooks = {
      identity: (): string => this.transitionAppId || this.appId,
      generation: (): number => this.transitionGeneration || this.vmGeneration,
      recoveryOwner: (_owner: ProjectStateRecoveryOwner | null): void => {}
    }
    let ports: ActorPorts = {
      requestFrame: (reveal: boolean, version?: ActorVersion): void | Promise<void> =>
        this.requestFrame(reveal, version),
      emitVersion: (version: ActorVersion): void => {
        if (this.transitionGeneration !== 0) { this.transitionVersion = version; return }
        if (!this.ready && version.vmGeneration > this.vmGeneration) {
          this.vmGeneration = version.vmGeneration
          this.outbox.reset()
          this.firstFrameSeq = 0
        }
        this.actorGeneration = version.vmGeneration
        this.mode = version.mode
        this.stateRevision = version.stateRevision
      },
      emitEffects: (effects: HostEffect[], version?: ActorVersion): void => this.emitEffects(effects, version),
      emitError: (kind: string, message: string, rejectsTurn?: boolean): void => {
        if (this.transitionGeneration !== 0) {
          if (message === 'STATE_RECOVERY' ||
              (this.transitionAppId.length > 0 && message === 'HOST_SNAPSHOT_TOO_LARGE')) {
            this.transitionWarning = message
          } else if (this.transitionAppId.length > 0) {
            this.transitionError = new AppActorTurnError(message, kind)
          }
        } else if (!this.running || rejectsTurn !== true) {
          this.report(kind, message, false)
        }
      },
      emitStateSnapshot: (encoded: string, version?: ActorVersion): void => {
        if (this.transitionGeneration !== 0) { this.transitionSnapshot = encoded; return }
        this.emitSnapshot(encoded, version?.stateRevision ?? this.stateRevision)
      },
      emitDurable: (): void => {},
      emitSaved: (projectId: string): void => {
        if (this.transitionGeneration !== 0) { this.transitionSavedProject = projectId }
        else { this.emitSaved(projectId) }
      },
      enqueueTickerFiring: (_firing: TickerFiring): void => {},
      emitTickerDue: (due: TickerDue): void => {
        if (!this.ready || this.disposed || this.faulted || this.quiesceRequested || this.transitionGeneration !== 0) { return }
        this.postControl({ type: 'TICK_DUE', tickRequestId: due.tickRequestId, tickerId: due.tickerId, elapsed: due.elapsed })
      },
      workerTickers: {
        slowTickerThresholdMs: this.slowTickerThresholdMs,
        segment: (): number => this.segment,
        enqueue: (token: WorkerTickerEntry): boolean => this.enqueueTicker(token),
        discard: (token: WorkerTickerEntry): void => {
          this.workerTicks -= this.mailbox.extract((entry: WorkerMailboxInput): boolean => entry.token === token).length
        }
      }
    }
    this.actor = new AppActor(ports, hooks, this, this.services, this.env)
    this.actor.initialize(this.program, this.options, false).then((): void => {
      if (this.disposed) { return }
      if (this.firstFrameSeq === 0) {
        this.failSpawn('host', this.startupFrameError || 'HOST_FRAME_UNAVAILABLE')
        return
      }
      this.ready = true
      let ready: WorkerActorReady = { type: 'READY', appId: this.appId, spawnId: this.spawnId,
        vmGeneration: this.vmGeneration, firstFrameSeq: this.firstFrameSeq }
      this.flushPublications()
      this.port.postMessage(ready)
      this.updateCheckpointTimer()
      this.scheduleDrain()
    }, (error: Error): void => {
      if (this.disposed) { return }
      this.failSpawn(error instanceof AppActorTurnError ? error.kind : 'init', error.message)
    })
  }

  private failSpawn(kind: string, message: string): void {
    this.destroy()
    this.failed(this.appId)
    let failed: WorkerSpawnFailed = { type: 'SPAWN_FAILED', appId: this.appId, spawnId: this.spawnId, kind, message }
    this.port.postMessage(failed)
  }

  acknowledge(message: Object): void {
    if (!this.disposed && stringField(message, 'spawnId') === this.spawnId &&
        numberField(message, 'vmGeneration') === this.vmGeneration) {
      this.outbox.acknowledge(numberField(message, 'frameSeq'))
    }
  }

  receiveStage2(input: Record<string, Object>): void {
    let kind = stringField(input, 'kind')
    let route = this.sourceRoute
    if (route !== null && route.matches(input)) {
      if (kind === 'PROMOTE' || kind === 'REPLACE_PROGRAM') { return }
      if (route.replace) {
        let credit = creditClass(kind)
        if (credit === 'INPUT') { this.inputReceived++; this.inputConsumed++ }
        else if (credit === 'CRITICAL') { this.criticalReceived++; this.criticalConsumed++ }
        else { return }
        this.consumedDirty = true
        this.scheduleDrain()
      } else {
        this.enqueue(input, true)
      }
      return
    }
    let generation = numberField(input, 'vmGeneration')
    let spawn = field(input, 'spawnId')
    if (route !== null || stringField(input, 'appId') !== this.appId || generation !== this.vmGeneration ||
        (kind !== 'REPLACE_PROGRAM' && spawn !== undefined && spawn !== this.spawnId)) { return }
    if (this.ready) { this.stage2Lifecycle = true }
    this.enqueue(input, true)
  }

  acceptsSource(message: Object): boolean { return this.sourceRoute?.matches(message) === true }

  holdsSource(appId: string): boolean { return this.sourceRoute?.appId === appId }

  handoff(message: Object): void {
    let route = this.sourceRoute
    if (this.disposed || route === null || stringField(message, 'appId') !== this.appId ||
        stringField(message, 'spawnId') !== this.spawnId || numberField(message, 'vmGeneration') !== this.vmGeneration ||
        stringField(message, 'oldAppId') !== route.appId || stringField(message, 'oldSpawnId') !== route.spawnId ||
        numberField(message, 'oldGeneration') !== route.generation || typeof field(message, 'paused') !== 'boolean') { return }
    if (route.replace) {
      for (let leaseId of this.leases.keys()) { this.actor?.tickers.setPaused(leaseId, booleanField(message, 'paused')) }
    }
    this.sourceRoute = null
    this.scheduleDrain()
  }

  private stage2Lease(input: Object, kind: string): string {
    if (field(input, 'leaseId') !== undefined) { return stringField(input, 'leaseId') }
    if (kind === 'EFFECT_RESULT') { return this.effects.get(numberField(input, 'effectId'))?.leaseId ?? '' }
    return this.leases.size === 1 ? Array.from(this.leases.keys())[0] : ''
  }

  rejectStage2(message: Object, code: string, fatal: boolean = false, sourceAppId: string = this.appId): void {
    let type = messageType(message)
    if (type === 'PROMOTE' || type === 'REPLACE_PROGRAM') {
      let failed: WorkerSpawnFailed = { type: 'SPAWN_FAILED', appId: sourceAppId, spawnId: stringField(message, 'spawnId'),
        targetAppId: stringField(message, 'targetAppId'), kind: 'host', message: code, fatal }
      this.port.postMessage(failed)
    } else if (type === 'BARRIER' && safeCounter(numberField(message, 'barrierId'))) {
      this.stage2Barrier(numberField(message, 'barrierId'), undefined, code)
    } else {
      this.report('host', code, false, false)
    }
  }

  enqueue(input: Object, stage2: boolean = false): void {
    let spawn = field(input, 'spawnId')
    let kind = stringField(input, 'kind')
    if (this.disposed || (spawn !== undefined && spawn !== this.spawnId && !(stage2 && kind === 'REPLACE_PROGRAM'))) {
      return
    }
    let credit = creditClass(kind)
    let critical = credit === 'CRITICAL'
    let generation = numberField(input, 'vmGeneration')
    let leaseId = stage2 ? this.stage2Lease(input, kind) : stringField(input, 'leaseId')
    let full = critical ? this.criticalReceived - this.criticalConsumed >= MAILBOX_CRITICAL_SLOTS :
      credit === 'INPUT' && this.inputReceived - this.inputConsumed >= MAILBOX_INPUT_SLOTS
    let admission = credit === 'INPUT' ? ++this.inputReceived : 0
    if (critical) { this.criticalReceived++ }
    let entry = new WorkerMailboxInput(input, admission, critical, null, generation, leaseId, stage2)
    let requestId = numberField(input, 'requestId')
    let barrierId = stage2 && messageType(input) === 'BARRIER' ? numberField(input, 'barrierId') : Number.NaN
    let flush = kind === 'TICK_FLUSHED'
    if (full || (this.quiesceRequested && (kind !== 'RELEASE' || this.quiesceSent)) ||
        (generation !== this.vmGeneration && !Number.isSafeInteger(requestId))) {
      let code = full ? 'HOST_BACKPRESSURE' : 'INVALID_HANDLE'
      if (safeCounter(barrierId)) { this.stage2Barrier(barrierId, undefined, code) }
      else if (Number.isSafeInteger(requestId)) { this.barrier(requestId, undefined, code) }
      this.finishInput(entry)
      this.scheduleDrain()
      return
    }
    if (flush && generation === this.vmGeneration && this.timerValid(entry)) {
      entry.flushAdmitted = this.actor?.tickers.admitFlush(stringField(input, 'tickRequestId')) === true
    }
    let actor = this.actor
    if (actor !== null && !this.faulted && generation === this.vmGeneration && this.leases.has(leaseId) &&
        isTickerControl(kind) && this.mailbox.find((queued: WorkerMailboxInput): boolean => queued.leaseId === leaseId &&
          queued.generation === generation && !queued.gateApplied && queued.input !== null &&
          isTickerControl(stringField(queued.input, 'kind'))) === undefined) {
      entry.gateApplied = this.applyTickerControl(actor, input, kind, leaseId)
      if (entry.gateApplied && kind !== 'PAUSE' && !Number.isSafeInteger(requestId)) {
        this.segment++
        this.updateCheckpointTimer()
        return
      }
    }
    entry.segment = this.segment
    if (canCoalesce(kind) && !Number.isSafeInteger(requestId) && numberField(input, 'inputSeq') === 0) {
      if (this.mergeInput(entry, kind)) {
        this.finishInput(entry)
        this.scheduleDrain()
        return
      }
    } else { this.segment++ }
    this.mailbox.push(entry)
    this.scheduleDrain()
  }

  private mergeInput(entry: WorkerMailboxInput, kind: string): boolean {
    let input = entry.input!
    let ordering = numberField(input, 'orderingSegment')
    let pending = this.mailbox.findInTail((queued: WorkerMailboxInput): boolean => queued.input !== null &&
      queued.segment === entry.segment && canCoalesce(stringField(queued.input, 'kind')) && numberField(queued.input, 'inputSeq') === 0 &&
      !Number.isSafeInteger(numberField(queued.input, 'requestId')) &&
      numberField(queued.input, 'orderingSegment') === ordering,
    (queued: WorkerMailboxInput): boolean => {
      let old = queued.input!
      if (queued.generation !== entry.generation || queued.leaseId !== entry.leaseId || stringField(old, 'kind') !== kind) {
        return false
      }
      if (kind === 'SURFACE_FRAME') {
        return numberField(old, 'stopEpoch') === numberField(input, 'stopEpoch') &&
          surfaceField(old)?.worldOnly === surfaceField(input)?.worldOnly &&
          surfaceField(old)?.worldStopping === surfaceField(input)?.worldStopping
      }
      if (kind !== 'SURFACE_MOVE') { return true }
      let previous = asObject(field(old, 'payload'))
      let payload = asObject(field(input, 'payload'))
      return stringField(old, 'action') === stringField(input, 'action') && previous !== undefined &&
        payload !== undefined && field(previous, 'id') === field(payload, 'id')
    })
    if (pending === undefined) { return false }
    if (kind === 'SURFACE_FRAME') {
      let prior = surfaceField(pending.input!)
      let next = surfaceField(input)
      if (prior === undefined || next === undefined) { return false }
      let resumeFrame = prior.resumeFrame === true || next.resumeFrame === true
      let cap = resumeFrame ? SURFACE_RESUME_ELAPSED_CAP_MS : SURFACE_FRAME_ELAPSED_CAP_MS
      let merged: SurfaceFrameEvent = { elapsed: Math.min(cap, Math.max(0, prior.elapsed) + Math.max(0, next.elapsed)),
        actions: next.actions, draws: next.draws, loopStartedAt: next.loopStartedAt ?? prior.loopStartedAt,
        resumeFrame, worldOnly: next.worldOnly, worldStopping: next.worldStopping }
      let fields = input as Record<string, Object>
      fields['frame'] = merged
    }
    pending.input = input
    return true
  }

  private enqueueTicker(token: WorkerTickerEntry): boolean {
    if (!this.ready || this.disposed || this.quiesceRequested || this.faulted ||
        this.transitionGeneration !== 0 || this.workerTicks >= MAILBOX_WORKER_TICK_SLOTS) { return false }
    let leaseId = Array.from(this.leases.keys()).find((id: string): boolean => this.actor?.tickers.isUi(id) === true)
    if (leaseId === undefined) { return false }
    this.workerTicks++
    this.mailbox.push(new WorkerMailboxInput(null, 0, false, token, this.vmGeneration, leaseId))
    this.scheduleDrain()
    return true
  }

  private timerValid(entry: WorkerMailboxInput): boolean {
    let actor = this.actor
    if (actor === null || !actor.ready() || this.quiesceRequested || this.faulted ||
        this.transitionGeneration !== 0 || entry.generation !== this.vmGeneration ||
        !actor.tickers.isUi(entry.leaseId)) { return false }
    if (entry.input === null) { return true }
    return numberField(entry.input, 'stopEpoch') === actor.stopEpoch()
  }

  private finishInput(entry: WorkerMailboxInput): void {
    if (entry.critical) { this.criticalConsumed++ }
    else if (entry.firstAdmission !== 0) { this.inputConsumed++ }
    else { return }
    this.consumedDirty = true
  }

  matchesLifecycle(message: Object): boolean {
    let generation = numberField(message, 'vmGeneration')
    let spawn = field(message, 'spawnId')
    return (spawn === this.spawnId || (spawn === undefined && this.ready && this.stage2Lifecycle)) &&
      Number.isSafeInteger(generation) && generation === this.vmGeneration
  }

  quiesce(): void {
    if (this.disposed || this.quiesceRequested) { return }
    this.quiesceRequested = true
    this.stopCheckpointTimer()
    let actor = this.actor
    if (actor !== null) { this.syncTickerUi(actor) }
    this.scheduleDrain()
  }

  destroy(): void {
    if (this.disposed) { return }
    this.disposed = true
    if (this.drainTimer !== -1) { clearTimeout(this.drainTimer); this.drainTimer = -1 }
    this.stopCheckpointTimer()
    this.mailbox.clear()
    this.idleBarriers.length = 0
    this.outbox.reset()
    let actor = this.actor
    this.actor = null
    if (actor !== null) { actor.dispose().catch((): void => {}) }
  }

  private scheduleDrain(): void {
    if (this.disposed || !this.ready || this.drainTimer !== -1) { return }
    this.drainTimer = setTimeout((): void => {
      this.drainTimer = -1
      this.drain()
    }, 0)
  }

  private drain(): void {
    if (this.disposed) { return }
    if (this.running) { this.sendConsumed(); return }
    if (this.mailbox.length === 0) {
      this.sendConsumed()
      for (let barrierId of this.idleBarriers.splice(0)) {
        this.stage2Barrier(barrierId, undefined, this.faulted ? 'ACTOR_NOT_READY' : undefined)
      }
      if (this.quiesceRequested) { this.finishQuiesce() }
      return
    }
    let entry = this.mailbox.shift()!
    let input = entry.input
    this.running = true
    this.current = entry
    if (entry.periodicCheckpoint) { this.checkpointQueued = false }
    if (entry.token !== null) { this.workerTicks-- }
    this.currentInputSeq = input === null ? 0 : numberField(input, 'inputSeq')
    this.currentDraws = input === null ? [] : drawsField(input)
    this.turnStartedAt = this.measureFrames ? Date.now() : 0
    this.inputReported = false
    this.inputFramed = false
    this.execute(entry).then((): void => { this.afterTurn(entry) }, (error: Error): void => {
      this.reportTurn(error)
      this.afterTurn(entry)
    })
  }

  private async execute(entry: WorkerMailboxInput): Promise<void> {
    let input = entry.input
    let actor = this.actor
    if (actor === null || this.disposed) { return }
    if (entry.token !== null) {
      await actor.tickers.runWorkerFiring(entry.token, this.timerValid(entry))
      return
    }
    if (entry.periodicCheckpoint) {
      if (entry.generation === this.vmGeneration && !this.faulted && !this.quiesceRequested &&
          this.mode === 'LIVE_PERSISTENT' && actor.worldDirty() && !this.editsPending()) {
        await this.checkpoint(actor)
      }
      return
    }
    if (input === null) { return }
    let kind = stringField(input, 'kind')
    let requestId = numberField(input, 'requestId')
    if (kind === 'PROMOTE' || kind === 'REPLACE_PROGRAM') {
      if (entry.stage2) { await this.changeStage2Runtime(actor, entry, kind) }
      else { await this.changeRuntime(actor, entry, kind, requestId) }
      return
    }
    let value: Object | undefined
    let barrierId = entry.stage2 && messageType(input) === 'BARRIER' ? numberField(input, 'barrierId') : Number.NaN
    if (entry.stage2 && entry.leaseId.length === 0) { entry.leaseId = this.stage2Lease(input, kind) }
    let leaseId = entry.leaseId
    let valid = entry.generation === this.vmGeneration && (!this.faulted || kind === 'RELEASE') &&
      (kind === 'ATTACH' || kind === 'CHECKPOINT' || (safeCounter(barrierId) && kind === 'IDLE') ||
        this.leases.has(leaseId) || (!entry.stage2 && field(input, 'spawnId') === undefined) ||
        (entry.stage2 && kind === 'REFRESH' && field(input, 'leaseId') === undefined))
    if (kind === 'SURFACE_FRAME' && numberField(input, 'stopEpoch') !== actor.stopEpoch()) { valid = false }
    if (kind === 'TICK_FLUSHED') {
      valid = valid && entry.flushAdmitted && this.timerValid(entry)
      if (entry.flushAdmitted) { await actor.tickers.runFlushed(stringField(input, 'tickRequestId'), valid) }
    } else if (valid) {
      if (safeCounter(barrierId) && kind === 'IDLE') {
        await actor.quiesce()
        if (!this.disposed) { this.idleBarriers.push(barrierId) }
        return
      }
      if (kind === 'EFFECT_RESULT' && this.effects.get(numberField(input, 'effectId'))?.leaseId !== leaseId) {
        valid = false
      } else {
        value = await this.runTurn(actor, input, kind, leaseId, entry.gateApplied)
      }
    }
    if (this.disposed) { return }
    if (!valid && (safeCounter(barrierId) || Number.isSafeInteger(requestId))) {
      throw new AppActorTurnError(this.faulted ? 'ACTOR_NOT_READY' : 'INVALID_HANDLE', 'host')
    }
    if (valid && this.currentInputSeq > 0 && !this.inputReported) {
      this.completeOrderedInput()
    }
    this.flushPublications()
    if (safeCounter(barrierId)) {
      this.stage2Barrier(barrierId, typeof value === 'string' ? value as string : undefined)
    } else if (Number.isSafeInteger(requestId)) { this.barrier(requestId, value) }
  }

  private async runTurn(actor: AppActor, input: Object, kind: string, leaseId: string,
      gateApplied: boolean): Promise<Object | undefined> {
    let lease = this.leases.get(leaseId)
    switch (kind) {
      case 'ATTACH':
        if (lease === undefined) { this.leases.set(leaseId, new WorkerLeaseState(booleanField(input, 'tickerEnabled'))) }
        else { lease.tickerEnabled = booleanField(input, 'tickerEnabled') }
        this.syncTickerUi(actor)
        await this.requestFrame(false)
        return
      case 'REFRESH': return await actor.resume()
      case 'EFFECT_RESULT': {
        let id = numberField(input, 'effectId')
        let effect = this.effects.get(id)
        if (effect === undefined || effect.leaseId !== leaseId) { return }
        this.effects.delete(id)
        await actor.dispatch(effect.handler, new VeraStringValue(stringField(input, 'text')), true, kind)
        return
      }
      case 'REQUEST_VIEW': await this.requestFrame(false); return
      case 'REQUEST_DRAW': await this.requestFrame(false, undefined, false); return
      case 'SURFACE_FRAME': await this.surfaceFrame(actor, input); return
      case 'PAUSE': {
        if (!gateApplied) { this.applyTickerControl(actor, input, kind, leaseId) }
        let durable = false
        try {
          if (stringField(input, 'reason') === 'BACKGROUND' && this.mode === 'LIVE_PERSISTENT' && actor.ready()) {
            await this.checkpoint(actor)
            durable = !actor.worldDirty()
          }
        } finally {
          this.queuePublication({ type: 'PAUSE_DONE', durable, leaseId })
        }
        return
      }
      case 'STOP_TICKERS':
      case 'RESUME':
      case 'EDITS':
      case 'COMPOSITION':
        if (!gateApplied) { this.applyTickerControl(actor, input, kind, leaseId) }
        return
      case 'SNAPSHOT': {
        if (!actor.ready() || this.mode === 'PREVIEW') {
          throw new AppActorTurnError(this.mode === 'PREVIEW' ? 'STATE_PREVIEW_SUPPRESSED' : 'ACTOR_NOT_READY', 'state')
        }
        let encoded = await actor.snapshot()
        this.checkSnapshotSize(encoded)
        return encoded
      }
      case 'RELEASE':
        try {
          if (messageType(input) === 'BARRIER' && booleanField(input, 'last')) { actor.tickers.stop() }
          await actor.quiesce()
          let saveState = field(input, 'saveState') === undefined ? booleanField(input, 'final') :
            booleanField(input, 'saveState')
          if (this.mode === 'LIVE_PERSISTENT' && saveState &&
              (this.faulted || !await actor.saveNow())) {
            throw new AppActorTurnError('ACTOR_NOT_READY', 'state')
          }
        } finally {
          this.leases.delete(leaseId)
          actor.tickers.forgetUi(leaseId)
          this.syncTickerUi(actor)
          this.effects.forEach((effect: WorkerEffectResult, id: number): void => {
            if (effect.leaseId === leaseId) { this.effects.delete(id) }
          })
        }
        return
      case 'CHECKPOINT': return await this.checkpoint(actor)
    }
    let payload = asObject(field(input, 'payload'))
    if (payload === undefined || typeof field(input, 'action') !== 'string' || typeof field(input, 'persist') !== 'boolean') {
      throw new AppActorTurnError('HOST_INPUT_INVALID', 'host')
    }
    let action = stringField(input, 'action')
    let value = this.payload(payload as InputPayload)
    if (kind === 'SURFACE_MOVE') {
      await actor.move(action, value)
    } else {
      await actor.dispatch(action, value, booleanField(input, 'persist'), kind, booleanField(input, 'skipIfSame'))
    }
  }

  private applyTickerControl(actor: AppActor, input: Object, kind: string, leaseId: string): boolean {
    switch (kind) {
      case 'STOP_TICKERS':
        if (!actor.tickers.isUi(leaseId)) { return true }
        if (booleanField(input, 'hold')) {
          actor.tickers.hold(leaseId)
          if (!actor.tickers.allHeld()) { return true }
        }
        actor.tickers.stop()
        return true
      case 'PAUSE':
        if (stringField(input, 'reason') === 'BACKGROUND') { actor.tickers.setPaused(leaseId, true) }
        return true
      case 'RESUME': actor.tickers.setPaused(leaseId, false); return true
      case 'EDITS': {
        let lease = this.leases.get(leaseId)
        if (lease !== undefined) { lease.editsPending = booleanField(input, 'pending') }
        actor.tickers.setEditsUncommitted(leaseId, field(input, 'uncommitted') === undefined ?
          booleanField(input, 'pending') : booleanField(input, 'uncommitted'))
        return true
      }
      case 'COMPOSITION': actor.tickers.setComposing(leaseId, booleanField(input, 'composing')); return true
      default: return false
    }
  }

  private syncTickerUi(actor: AppActor): void {
    let eligible: string[] = []
    if (!this.quiesceRequested && !this.faulted) {
      this.leases.forEach((lease: WorkerLeaseState, id: string): void => {
        if (lease.tickerEnabled) { eligible.push(id) }
      })
    }
    actor.tickers.attachUi(eligible)
  }

  private editsPending(): boolean {
    return Array.from(this.leases.values()).some((lease: WorkerLeaseState): boolean => lease.editsPending)
  }

  private async surfaceFrame(actor: AppActor, input: Object): Promise<void> {
    let frame = asObject(field(input, 'frame')) as SurfaceFrameEvent | undefined
    if (frame === undefined || !Array.isArray(frame.actions) || !Array.isArray(frame.draws) || !Number.isFinite(frame.elapsed)) {
      throw new AppActorTurnError('HOST_INPUT_INVALID', 'frame')
    }
    let now = this.env.now()
    if (frame.loopStartedAt !== undefined) { actor.beginSurfaceLoop(frame.loopStartedAt) }
    let pending = this.editsPending()
    if (frame.worldOnly === true) {
      await actor.worldSave(now, pending, frame.worldStopping === true)
      return
    }
    let cap = frame.resumeFrame === true ? SURFACE_RESUME_ELAPSED_CAP_MS : SURFACE_FRAME_ELAPSED_CAP_MS
    await actor.frameHandlers(frame.actions, Math.min(cap, Math.max(0, frame.elapsed)))
    this.currentDraws = frame.draws
    try {
      await this.requestFrame(false, undefined, actor.viewDue(this.env.now()))
    } catch (error) {
      if (this.currentInputSeq > 0) { this.completeOrderedInput() }
      throw error as Error
    }
    await actor.surfaceSave(this.env.now(), pending)
  }

  private async changeStage2Runtime(actor: AppActor, entry: WorkerMailboxInput, kind: string): Promise<void> {
    let input = entry.input!
    let sourceAppId = this.appId
    let sourceMode = this.mode
    let targetAppId = stringField(input, 'targetAppId')
    let mode = stringField(input, 'mode')
    let spawnId = this.spawnId
    let generation = this.vmGeneration
    let leaseId = entry.leaseId || this.stage2Lease(input, kind)
    let reserved = false
    let cutover = false
    try {
      if (kind === 'REPLACE_PROGRAM') { throw new AppActorTurnError('HOST_REPLACE_UNSUPPORTED', 'host') }
      if (stringField(input, 'appId') !== sourceAppId || stringField(input, 'spawnId') !== spawnId ||
          entry.generation !== generation || !this.leases.has(leaseId)) {
        throw new AppActorTurnError('INVALID_HANDLE', 'host')
      }
      if (this.leases.size !== 1) { throw new AppActorTurnError('LEASE_CONFLICT', 'host') }
      if (!validMode(mode) || targetAppId.length === 0 || targetAppId === sourceAppId ||
          typeof field(input, 'persistKey') !== 'string') {
        throw new AppActorTurnError('HOST_INPUT_INVALID', 'host')
      }
      if (mode === 'LIVE_PERSISTENT' || sourceMode === 'LIVE_PERSISTENT') {
        throw new AppActorTurnError('HOST_PROMOTE_UNSUPPORTED', 'host')
      }
      if (!actor.ready() || this.faulted || this.quiesceRequested || this.sourceRoute !== null) {
        throw new AppActorTurnError('ACTOR_NOT_READY', 'host')
      }
      if (!this.reserveTarget(targetAppId)) { throw new AppActorTurnError('APP_ID_CONFLICT', 'host') }
      reserved = true
      this.flushPublications()
      await this.outbox.whenIdle()
      if (this.disposed) { return }
      if (this.quiesceRequested) { throw new AppActorTurnError('ACTOR_NOT_READY', 'host') }

      this.clearTransitionPublications()
      this.transitionAppId = targetAppId
      this.transitionGeneration = generation
      let targetMode = mode as RuntimeMode
      let target: AcquireOptions = { mode: targetMode, persistKey: '', seedState: '' }
      let sourceRoute = new WorkerSourceRoute(sourceAppId, spawnId, generation, false)
      let output = await actor.promoteMemory<WorkerActivationOutput>(sourceAppId, targetAppId, targetMode,
        (): WorkerActivationOutput => {
          if (this.disposed || this.quiesceRequested || !actor.readyInMode(targetMode)) {
            throw new AppActorTurnError('ACTOR_NOT_READY', 'host')
          }
          if (this.transitionError !== null) { throw this.transitionError }
          let frame = this.transitionFrame
          let version = this.transitionVersion
          if (frame === null || version === undefined || version.vmGeneration !== this.actorGeneration ||
              frame.runtimeMode !== targetMode || frame.stateRevision !== 0) {
            throw new AppActorTurnError('HOST_FRAME_UNAVAILABLE', 'host')
          }
          let wire = this.encodeFrame(frame)
          if (!frameFits(wire, this.maxFrameBytes)) { throw new AppActorTurnError('HOST_FRAME_TOO_LARGE', 'host') }
          let staged = new WorkerActivationOutput(frame, wire, this.transitionSnapshot, [],
            this.transitionWarning === 'HOST_SNAPSHOT_TOO_LARGE')
          this.sendConsumed()
          this.moveActor(sourceAppId, targetAppId)
          cutover = true
          this.sourceRoute = sourceRoute
          this.appId = targetAppId
          this.mode = targetMode
          this.options = target
          this.stateRevision = frame.stateRevision
          return staged
        })
      if (this.disposed) { return }

      this.transitionAppId = ''
      this.transitionGeneration = 0
      if (targetMode === 'PREVIEW') { actor.tickers.stop() }
      else { actor.tickers.reconcile(output.frame.view as VeraUiNode | null) }
      if (!this.outbox.emit(output.wire)) { throw new AppActorTurnError('HOST_FRAME_TOO_LARGE', 'host') }
      if (this.disposed) { return }
      this.port.postMessage({ type: 'PROMOTED', appId: sourceAppId, spawnId, vmGeneration: generation,
        targetAppId, afterFrameSeq: this.outbox.lastAccepted() })
      if (this.disposed) { return }
      if (output.snapshot.length > 0) { this.emitSnapshot(output.snapshot, this.stateRevision) }
      if (output.snapshotTooLarge) { this.report('host', 'HOST_SNAPSHOT_TOO_LARGE', false, false) }
    } catch (error) {
      if (this.disposed) { return }
      let fatal = cutover || actor.faulted() || (reserved && !actor.readyInMode(sourceMode))
      if (fatal) {
        this.faulted = true
        this.syncTickerUi(actor)
        this.effects.clear()
      }
      this.rejectStage2(input, (error as Error).message, fatal, sourceAppId)
    } finally {
      if (reserved) {
        this.transitionAppId = ''
        this.transitionGeneration = 0
        this.clearTransitionPublications()
        this.releaseTarget(targetAppId)
      }
    }
  }

  private async changeRuntime(actor: AppActor, entry: WorkerMailboxInput, kind: string, requestId: number): Promise<void> {
    let input = entry.input!
    let replace = kind === 'REPLACE_PROGRAM'
    let raw = asObject(field(input, 'options')) ?? input
    let mode = stringField(raw, 'mode') || stringField(input, 'mode')
    let persistKey = stringField(raw, 'persistKey') || stringField(input, 'persistKey') ||
      (mode === 'LIVE_PERSISTENT' ? this.appId : this.options.persistKey)
    let program = field(input, 'program')
    if (!Number.isSafeInteger(requestId) || !validMode(mode) || (replace && !validProgram(program))) {
      throw new AppActorTurnError('HOST_INPUT_INVALID', 'host')
    }
    if (!replace && mode === 'LIVE_PERSISTENT') {
      throw new AppActorTurnError('HOST_PROMOTE_UNSUPPORTED', 'host')
    }
    if (mode === 'LIVE_PERSISTENT' && (!this.fixture || persistKey !== this.appId)) {
      throw new AppActorTurnError('HOST_MODE_NOT_ALLOWED', 'host')
    }
    if (entry.generation !== this.vmGeneration || !this.leases.has(entry.leaseId)) {
      throw new AppActorTurnError('INVALID_HANDLE', 'host')
    }
    if (this.leases.size !== 1) { throw new AppActorTurnError('LEASE_CONFLICT', 'host') }
    if (!actor.ready() || this.faulted) { throw new AppActorTurnError('ACTOR_NOT_READY', 'host') }
    if (!replace && mode === this.mode && persistKey === this.options.persistKey) {
      this.barrier(requestId)
      return
    }
    let target: AcquireOptions = { mode: mode as RuntimeMode, persistKey, seedState: stringField(raw, 'seedState') }
    let targetProgram = replace ? program as ProgramRef : this.program
    let oldGeneration = this.vmGeneration
    this.segment++
    actor.tickers.stop()
    try {
      await this.outbox.whenIdle()
      if (this.disposed) { return }
      if (this.mode === 'LIVE_PERSISTENT' && replace && !await actor.saveNow()) {
        throw new AppActorTurnError('ACTOR_NOT_READY', 'state')
      }
      this.flushPublications()
      this.transitionGeneration = replace ? oldGeneration + 1 : oldGeneration
      this.clearTransitionPublications()
      if (replace) { await actor.initialize(targetProgram, target, false) }
      else { await actor.promote(target) }
      if (this.disposed) { return }
      let version = this.transitionVersion
      let frame = this.transitionFrame
      if (!actor.ready() || version === undefined || frame === null ||
          !frameFits(encodeWorkerFrame(frame, this.spawnId), this.maxFrameBytes)) {
        this.faulted = true
        throw new AppActorTurnError('HOST_FRAME_UNAVAILABLE', 'host')
      }
      let nextGeneration = oldGeneration
      if (replace || version.vmGeneration !== this.actorGeneration) {
        nextGeneration = Math.max(oldGeneration + 1, version.vmGeneration)
      }
      let reply: Record<string, Object> = { type: 'BARRIER_DONE', requestId, mode }
      if (nextGeneration !== oldGeneration) { reply['nextGeneration'] = nextGeneration }
      this.sendConsumed()
      this.postControl(reply)
      this.outbox.reset(nextGeneration === oldGeneration)
      if (nextGeneration !== oldGeneration) { this.effects.clear() }
      this.vmGeneration = nextGeneration
      this.actorGeneration = version.vmGeneration
      this.mode = target.mode
      this.options = target
      this.stateRevision = version.stateRevision
      if (replace) { this.appliedSeq = 0 }
      this.transitionGeneration = 0
      this.publishFrame({ ...frame, vmGeneration: this.vmGeneration, appliedSeq: this.appliedSeq })
      if (this.transitionSnapshot.length > 0) { this.emitSnapshot(this.transitionSnapshot, this.stateRevision) }
      if (this.transitionSavedProject.length > 0) { this.emitSaved(this.transitionSavedProject) }
      if (this.transitionWarning.length > 0) { this.report('state', this.transitionWarning, false, false) }
    } catch (error) {
      if (!actor.ready()) { this.faulted = true }
      throw error as Error
    } finally {
      this.transitionGeneration = 0
      this.clearTransitionPublications()
    }
  }

  private clearTransitionPublications(): void {
    this.transitionVersion = undefined
    this.transitionFrame = null
    this.transitionSnapshot = ''
    this.transitionSavedProject = ''
    this.transitionWarning = ''
    this.transitionEffects = []
    this.transitionError = null
  }

  private stopCheckpointTimer(): void {
    this.env.stopTimer('checkpoint')
    this.checkpointTimerArmed = false
    this.checkpointDue = false
  }

  private updateCheckpointTimer(): void {
    if (!this.ready || this.disposed || this.faulted || this.quiesceRequested || this.mode !== 'LIVE_PERSISTENT' ||
        this.actor?.worldDirty() !== true) {
      this.stopCheckpointTimer()
      return
    }
    if (this.checkpointQueued || this.current?.periodicCheckpoint === true) { return }
    if (this.checkpointDue) {
      if (this.editsPending()) { return }
      this.checkpointDue = false
      this.checkpointQueued = true
      let entry = new WorkerMailboxInput(null, 0, false, null, this.vmGeneration, '')
      entry.periodicCheckpoint = true
      this.segment++
      this.mailbox.push(entry)
      this.scheduleDrain()
      return
    }
    if (this.checkpointTimerArmed) { return }
    this.checkpointTimerArmed = true
    this.env.startTimer('checkpoint', this.checkpointMs, (): void => {
      this.stopCheckpointTimer()
      this.checkpointDue = true
      this.updateCheckpointTimer()
    })
  }

  private async checkpoint(actor: AppActor): Promise<string> {
    let checkpoint = await actor.checkpointBackground(this.env.now())
    let result = await checkpoint.completion
    if (result === 'ERROR') { throw new AppActorTurnError('STATE_CHECKPOINT_FAILED', 'state') }
    return result
  }

  private checkSnapshotSize(encoded: string): void {
    if (statePayloadBytes(encoded).byteLength > STATE_MAX_BYTES) {
      throw new AppActorTurnError('HOST_SNAPSHOT_TOO_LARGE', 'host')
    }
  }

  private emitSnapshot(encoded: string, stateRevision: number): void {
    if (this.mode === 'PREVIEW') { return }
    if (statePayloadBytes(encoded).byteLength > STATE_MAX_BYTES) {
      this.queuePublication({ type: 'ERROR', kind: 'host', message: 'HOST_SNAPSHOT_TOO_LARGE',
        fatal: false, appliedSeq: this.appliedSeq, stopEpoch: this.actor?.stopEpoch() ?? 0 })
      return
    }
    this.queuePublication({ type: 'STATE_SNAPSHOT', encoded, stateRevision, runtimeMode: this.mode, stamp: this.program.stamp })
  }

  private emitSaved(projectId: string): void {
    if (this.mode !== 'LIVE_PERSISTENT') { return }
    this.queuePublication({ type: 'COMMITTED', stateRevision: this.stateRevision, projectId, durable: true })
    this.queuePublication({ type: 'STATE_SAVED', stateRevision: this.stateRevision, projectId })
  }

  private emitEffects(effects: HostEffect[], version?: ActorVersion): void {
    let entry = this.current
    let mode = version?.mode ?? this.mode
    if (entry === null || mode === 'PREVIEW' || this.transitionGeneration !== 0) { return }
    let requests: RevisionedEffectRequest[] = []
    for (let effect of effects) {
      let params: string[] = []
      effect.values.forEach((value: string, key: string): void => { params.push(key, value) })
      let effectId = ++this.effectSeq
      let request: RevisionedEffectRequest = { appId: this.appId, vmGeneration: this.vmGeneration,
        stateRevision: version?.stateRevision ?? this.stateRevision, runtimeMode: mode,
        effectId, kind: effect.kind, rawTarget: effect.rawTarget, params, resultHandler: effect.resultHandler,
        mode: effect.rawMode || 'background' }
      requests.push(request)
      if (effect.resultHandler.length > 0) { this.effects.set(effectId, new WorkerEffectResult(entry.leaseId, effect.resultHandler)) }
    }
    if (requests.length > 0) { this.queuePublication({ type: 'EFFECT_REQUEST', effects: requests }) }
  }

  private queuePublication(message: Record<string, Object>): void {
    if (!this.disposed && this.transitionGeneration === 0) { this.publications.push(message) }
  }

  private flushPublications(): void {
    for (let message of this.publications.splice(0)) { this.postControl(message) }
  }

  private barrier(requestId: number, value?: Object, error?: string): void {
    let reply: Record<string, Object> = { type: 'BARRIER_DONE', requestId }
    if (value !== undefined) { reply['value'] = value }
    if (error !== undefined) { reply['error'] = error }
    this.postControl(reply)
  }

  private stage2Barrier(barrierId: number, encoded?: string, error?: string): void {
    let reply: Record<string, Object> = { type: 'BARRIER_DONE', barrierId, ok: error === undefined,
      appliedSeq: this.appliedSeq }
    if (encoded !== undefined) { reply['encoded'] = encoded }
    if (error !== undefined) { reply['error'] = error }
    this.postControl(reply)
  }

  private postControl(message: Record<string, Object>): void {
    if (this.disposed) { return }
    message['appId'] = this.appId
    message['spawnId'] = this.spawnId
    message['vmGeneration'] = this.vmGeneration
    message['afterFrameSeq'] = this.outbox.lastAccepted()
    this.port.postMessage(message)
  }

  private advanceAppliedSeq(): void {
    if (this.currentInputSeq > this.appliedSeq) { this.appliedSeq = this.currentInputSeq }
  }

  private afterTurn(entry: WorkerMailboxInput): void {
    this.running = false
    this.current = null
    this.currentInputSeq = 0
    this.currentDraws = []
    this.turnStartedAt = 0
    if (this.disposed) { return }
    this.flushPublications()
    this.finishInput(entry)
    this.sendConsumed()
    if (!this.quiesceRequested && !this.faulted) { this.actor?.tickers.retryWorkerFirings() }
    this.updateCheckpointTimer()
    this.scheduleDrain()
  }

  private sendConsumed(): void {
    if (!this.consumedDirty) { return }
    this.consumedDirty = false
    let firstPending = this.current?.firstAdmission ?? 0
    if (firstPending === 0) {
      firstPending = this.mailbox.find((entry: WorkerMailboxInput): boolean => entry.firstAdmission !== 0)?.firstAdmission ??
        this.inputReceived + 1
    }
    let consumed: WorkerConsumed = { type: 'CONSUMED', appId: this.appId, spawnId: this.spawnId,
      vmGeneration: this.vmGeneration, input: this.inputConsumed, critical: this.criticalConsumed,
      inputCompleted: firstPending - 1 }
    this.port.postMessage(consumed)
  }

  private finishQuiesce(): void {
    if (this.quiesceSent) { return }
    this.quiesceSent = true
    let stopped: WorkerStopped = { type: 'STOPPED', appId: this.appId, spawnId: this.spawnId,
      vmGeneration: this.vmGeneration }
    let actor = this.actor
    if (actor === null) { this.port.postMessage(stopped); return }
    this.settleQuiesce(actor, stopped)
  }

  private async settleQuiesce(actor: AppActor, stopped: WorkerStopped): Promise<void> {
    try {
      await actor.quiesce()
      if (this.disposed) { return }
      if (!this.faulted && actor.ready() && this.mode === 'LIVE_PERSISTENT' && actor.worldDirty()) {
        await this.checkpoint(actor)
      }
    } catch (error) {
      if (this.disposed) { return }
      this.flushPublications()
      this.report('state', (error as Error).message, actor.faulted())
    }
    if (this.disposed) { return }
    this.flushPublications()
    await this.outbox.whenPendingSent()
    if (!this.disposed) { this.port.postMessage(stopped) }
  }

  private reportTurn(error: Error): void {
    if (this.disposed) { return }
    let kind = error instanceof AppActorTurnError ? error.kind : 'host'
    let acceptance = error instanceof AppActorTurnError ? error.acceptance?.status : undefined
    let fatal = this.faulted || this.actor?.faulted() === true
    if (fatal) {
      this.faulted = true
      let actor = this.actor
      if (actor !== null) { this.syncTickerUi(actor) }
      this.effects.clear()
    }
    if (this.currentInputSeq > 0 && (acceptance === 'COMMITTED' || acceptance === 'IN_MEMORY' ||
        acceptance === 'UNCHANGED')) {
      this.completeOrderedInput()
    }
    let input = this.current?.input
    let requestId = input === undefined || input === null ? Number.NaN : numberField(input, 'requestId')
    let barrierId = this.current?.stage2 === true && input !== undefined && input !== null &&
      messageType(input) === 'BARRIER' ? numberField(input, 'barrierId') : Number.NaN
    this.flushPublications()
    if (safeCounter(barrierId)) { this.stage2Barrier(barrierId, undefined, error.message) }
    else if (Number.isSafeInteger(requestId)) { this.barrier(requestId, undefined, error.message) }
    if (fatal || (!safeCounter(barrierId) && !Number.isSafeInteger(requestId))) {
      this.report(kind, error.message, fatal)
    }
  }

  private report(kind: string, message: string, fatal: boolean, correlate: boolean = true): void {
    let error: WorkerActorError = { type: 'ERROR', appId: this.appId, spawnId: this.spawnId,
      vmGeneration: this.vmGeneration, afterFrameSeq: this.outbox.lastAccepted(), kind, message,
      appliedSeq: this.appliedSeq, stopEpoch: this.actor?.stopEpoch() ?? 0, fatal }
    if (correlate && this.currentInputSeq > 0) {
      error.inputSeq = this.currentInputSeq
      this.inputReported = true
    }
    this.port.postMessage(error)
  }

  private completeOrderedInput(): void {
    this.advanceAppliedSeq()
    if (!this.inputFramed) { this.publishCompletion() }
  }

  /** An unchanged or oversized turn must still tell the UI that its input completed. */
  private publishCompletion(): void {
    if (this.outbox.completePending(this.appliedSeq, this.stateRevision)) { return }
    let frame: UiFrame = { appId: this.appId, vmGeneration: this.vmGeneration, frameSeq: 0,
      appliedSeq: this.appliedSeq, reveal: false, view: null, gfx: [], timing: [],
      runtimeMode: this.mode, stateRevision: this.stateRevision }
    this.publishFrame(frame)
  }

  private encodeFrame(frame: UiFrame): FrameEnvelope {
    let encodeAt = this.measureFrames ? Date.now() : 0
    let wire = encodeWorkerFrame(frame, this.spawnId)
    if (this.measureFrames && frame.timing.length > 0) {
      wire.timing += ',' + (Date.now() - encodeAt).toString()
    }
    return wire
  }

  private publishFrame(frame: UiFrame): void {
    if (!this.outbox.emit(this.encodeFrame(frame))) {
      this.startupFrameError = 'HOST_FRAME_TOO_LARGE'
      let now = this.env.now()
      if (now - this.lastOversizeAt >= FRAME_OVERSIZE_WARNING_MS) {
        this.lastOversizeAt = now
        this.report('host', 'HOST_FRAME_TOO_LARGE', false, false)
      }
      return
    }
    this.inputFramed = true
    if (this.firstFrameSeq === 0) { this.firstFrameSeq = this.outbox.lastAccepted() }
  }

  private requestFrame(reveal: boolean, version?: ActorVersion, includeView: boolean = true): void | Promise<void> {
    let actor = this.actor
    if (this.disposed || actor === null) { return }
    let target: AppActor = actor
    let alive = (): boolean => !this.disposed && this.actor === target
    let builder = new FrameBuilder(new FrameBuildHooks((): string => '', alive, alive, alive,
      (_nodeId: number, _result: 'OK' | 'ERROR'): void => {}))
    let staging = this.transitionAppId.length > 0
    let measured = this.turnStartedAt > 0
    let drawAt = measured ? Date.now() : 0
    return chain(builder.draws(target, staging ? [] : this.currentDraws), (gfx): void | Promise<void> => {
      let viewAt = measured ? Date.now() : 0
      return chain(includeView ? builder.view(target, !staging) : null, (root): void | Promise<void> => chain(builder.content(target, root, gfx),
        (content): void => {
          if (!alive()) { return }
          let mode = version?.mode ?? this.mode
          let revision = version?.stateRevision ?? this.stateRevision
          let timing: number[] = measured ? [drawAt - this.turnStartedAt, viewAt - drawAt,
            Date.now() - viewAt, this.turnStartedAt] : []
          let frame: UiFrame = { appId: this.transitionAppId || this.appId,
            vmGeneration: this.transitionAppId.length > 0 ? this.transitionGeneration : this.vmGeneration,
            frameSeq: 0, appliedSeq: this.appliedSeq, reveal, view: content.view, gfx: content.gfx, timing,
            runtimeMode: mode, stateRevision: revision,
            scenes: content.view === null ? undefined : content.scenes }
          if (this.transitionGeneration !== 0) { this.transitionFrame = frame; return }
          if (!this.inputReported) { this.advanceAppliedSeq() }
          frame.appliedSeq = this.appliedSeq
          this.publishFrame(frame)
        }))
    })
  }

  private payload(payload: InputPayload): RuntimeValue {
    switch (payload.kind) {
      case 'NUMBER': return new VeraNumberValue(payload.num)
      case 'STRING': return new VeraStringValue(payload.str)
      case 'BOOLEAN': return new VeraBooleanValue(payload.bool)
      case 'POINTER': return pointerValue(payload.phase, payload.id, payload.x, payload.y)
      case 'SCENE': {
        let scene = payload.scene
        if (scene === undefined) { return new VeraNumberValue(0) }
        return sceneEventValue(scene.kind, scene.body, scene.other, scene.x, scene.y, scene.z,
          scene.speed, scene.bodies, scene.values, scene.dir === undefined ? [0, 0, 0] : scene.dir)
      }
      default: return new VeraNumberValue(0)
    }
  }
}

/**
 * Worker-thread side of the slot handshake (§5.2) and the actor registry of §8.1. Step 4 supports one ephemeral
 * actor over plain postMessage; the drain is round-robin-shaped but currently holds a single entry.
 */
export class WorkerRuntime {
  private readonly port: WorkerRuntimePort
  private slotId: number = -1
  private workerEpoch: number = -1
  private baseDir: string = ''
  private policy: HostPolicy | null = null
  private testMode: boolean = false
  private env: RealActorEnv | null = null
  private ready: boolean = false
  private readonly actors: Map<string, WorkerActorSession> = new Map<string, WorkerActorSession>()
  private readonly targets: Map<string, WorkerActorSession> = new Map<string, WorkerActorSession>()

  constructor(port: WorkerRuntimePort) {
    this.port = port
  }

  /** Worker — UI HELLO, sent once when the Worker script starts. */
  start(): void {
    let hello: WorkerHello = { type: 'HELLO', protocol: PROTOCOL_VERSION }
    this.port.postMessage(hello)
  }

  receive(message: Object): void {
    let type = messageType(message)
    if (type === 'INIT') { this.initialize(message); return }
    if (!this.ready) { return }
    if (type === 'SPAWN') { this.spawn(message); return }
    if (type === 'INPUT') { this.input(message); return }
    if (type === 'FRAME_ACK') {
      this.actors.get(stringField(message, 'appId'))?.acknowledge(message)
      return
    }
    if (type === 'QUIESCE' || type === 'DESTROY') { this.receiveLifecycle(type, message); return }
    if (!this.testMode) { return }
    if (type === 'TEST_ECHO') { this.echo(message); return }
    if (type === 'TEST_STUCK') {
      let entered: WorkerTestStuck = { type: 'TEST_STUCK' }
      this.port.postMessage(entered)
      this.stuck()
    }
  }

  receiveError(): void {
    let fault: WorkerMessageError = { type: 'WORKER_MESSAGE_ERROR' }
    this.port.postMessage(fault)
  }

  private spawn(message: Object): void {
    let appId = stringField(message, 'appId')
    let spawnId = stringField(message, 'spawnId')
    let mode = stringField(message, 'mode')
    let hint = numberField(message, 'vmGenerationHint')
    let program = field(message, 'program')
    let flags = field(message, 'flags')
    if (appId.length === 0 || spawnId.length === 0 || !validMode(mode) ||
        !Number.isSafeInteger(hint) || hint < 1 || !validProgram(program) || !validFlags(flags)) {
      this.spawnFailed(appId, spawnId, 'host', 'HOST_SPAWN_INVALID')
      return
    }
    let persistKey = stringField(message, 'persistKey')
    let fixtureBase = isWorkerStateFixtureAllowed(this.baseDir, this.testMode) ? this.baseDir : ''
    if (mode === 'LIVE_PERSISTENT') {
      if (fixtureBase.length === 0 || persistKey !== appId) {
        this.spawnFailed(appId, spawnId, 'host', 'HOST_MODE_NOT_ALLOWED')
        return
      }
      try { checkStateFixtureDirectory(fixtureBase) }
      catch (_error) { this.spawnFailed(appId, spawnId, 'state', 'STATE_UNAVAILABLE'); return }
    }
    if (this.actors.has(appId) || this.targets.has(appId)) {
      this.spawnFailed(appId, spawnId, 'host', 'APP_ID_CONFLICT')
      return
    }
    if (this.actors.size >= MAX_ACTORS_PER_WORKER) {
      this.spawnFailed(appId, spawnId, 'host', 'HOST_WORKER_BUSY')
      return
    }
    let programRef = program as Record<string, Object>
    let flagValues = flags as Record<string, Object>
    let spawn: WorkerSpawn = {
      type: 'SPAWN', appId, spawnId, vmGenerationHint: hint, mode: mode as RuntimeMode,
      program: { vbc2: programRef['vbc2'] as string, stamp: programRef['stamp'] as string,
        programHash: programRef['programHash'] as string },
      persistKey: stringField(message, 'persistKey'), seedState: stringField(message, 'seedState'),
      flags: { vmJournal: flagValues['vmJournal'] as boolean, journalMode: 'JOURNAL' }
    }
    let session: WorkerActorSession = new WorkerActorSession(this.port, spawn, this.policy!, this.testMode, fixtureBase,
      (currentId: string): void => { this.removeActor(currentId, session) },
      (target: string): boolean => {
        let owner = this.actors.get(target)
        if (target.length === 0 || (owner !== undefined && owner !== session) || this.targets.has(target)) {
          return false
        }
        this.targets.set(target, session)
        return true
      },
      (target: string): void => { this.releaseTarget(target, session) },
      (source: string, target: string): void => { this.moveActor(source, target, session) })
    this.actors.set(appId, session)
    session.start()
  }

  private releaseTarget(target: string, session: WorkerActorSession): void {
    if (this.targets.get(target) === session) { this.targets.delete(target) }
  }

  private moveActor(source: string, target: string, session: WorkerActorSession): void {
    if (this.actors.get(source) !== session || this.targets.get(target) !== session) {
      throw new Error('HOST_WORKER_REGISTRY_MISMATCH')
    }
    if (source !== target) {
      this.actors.delete(source)
      this.actors.set(target, session)
    }
    this.releaseTarget(target, session)
  }

  private removeActor(appId: string, session: WorkerActorSession): void {
    if (this.actors.get(appId) === session) { this.actors.delete(appId) }
    this.targets.forEach((owner: WorkerActorSession, target: string): void => {
      if (owner === session) { this.targets.delete(target) }
    })
  }

  private spawnFailed(appId: string, spawnId: string, kind: string, message: string): void {
    let failed: WorkerSpawnFailed = { type: 'SPAWN_FAILED', appId, spawnId, kind, message }
    this.port.postMessage(failed)
  }

  private input(message: Object): void {
    if (!validInput(message)) { return }
    this.actors.get(stringField(message, 'appId'))?.enqueue(message)
  }

  private receiveLifecycle(type: string, message: Object): void {
    let appId = stringField(message, 'appId')
    let session = this.actors.get(appId)
    if (session === undefined || !session.matchesLifecycle(message)) { return }
    if (type === 'QUIESCE') {
      session.quiesce()
    } else {
      session.destroy()
      this.removeActor(appId, session)
    }
  }

  private echo(message: Object): void {
    let id = numberField(message, 'id')
    let payload = field(message, 'payload')
    if (!Number.isSafeInteger(id) || typeof payload !== 'string') { throw new Error('WORKER_TEST_ECHO_INVALID') }
    let reply: WorkerTestEcho = { type: 'TEST_ECHO', id, payload: payload as string }
    this.port.postMessage(reply)
  }

  /** P-1 probe: never returns to the Worker event loop, so no onexit can follow terminate(). */
  private stuck(): void {
    let spin = 0
    while (true) { spin = (spin + 1) & 0x7fffffff }
  }

  private initialize(message: Object): void {
    if (this.ready) { throw new Error('WORKER_INIT_DUPLICATE') }
    let slotId = numberField(message, 'slotId')
    let workerEpoch = numberField(message, 'workerEpoch')
    let baseDir = stringField(message, 'baseDir')
    let policy = field(message, 'policy') as HostPolicy
    if (!Number.isSafeInteger(slotId) || slotId < 0 ||
        !Number.isSafeInteger(workerEpoch) || workerEpoch < 0 ||
        typeof field(message, 'baseDir') !== 'string' ||
        typeof field(message, 'sharedImmutable') !== 'boolean' ||
        typeof field(message, 'testMode') !== 'boolean' ||
        !validPolicy(policy)) {
      throw new Error('WORKER_INIT_INVALID')
    }
    this.slotId = slotId
    this.workerEpoch = workerEpoch
    this.baseDir = baseDir
    this.policy = policy
    this.testMode = booleanField(message, 'testMode')
    this.env = new RealActorEnv()
    this.ready = true
    let ready: WorkerReady = { type: 'READY_WORKER', protocol: PROTOCOL_VERSION }
    this.port.postMessage(ready)
  }

  slot(): number { return this.slotId }
  epoch(): number { return this.workerEpoch }
  stateBaseDir(): string { return this.baseDir }
  hostPolicy(): HostPolicy | null { return this.policy }
  isTestMode(): boolean { return this.testMode }
  environment(): RealActorEnv | null { return this.env }
  isReady(): boolean { return this.ready }
  actorCount(): number { return this.actors.size }
}
