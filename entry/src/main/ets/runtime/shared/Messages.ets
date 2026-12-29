import { WorldSpec } from '../../vera/VeraScene'
import type { TickerDue } from './ActorPorts'
import type { HostPolicy } from '../HostPolicy'

export interface ProgramRef {
  vbc2: string
  stamp: string
  programHash: string
}

export type RuntimeMode = 'PREVIEW' | 'LIVE_EPHEMERAL' | 'LIVE_PERSISTENT'

export interface AcquireOptions {
  mode: RuntimeMode
  persistKey: string
  seedState: string
  /** Router hint only: a chat actor that may go live must start on InProcessHost. */
  mayGoLive?: boolean
}

export interface ActorHandle {
  appId: string
  vmGeneration: number
  leaseId: string
}

/**
 * Slot handshake of §5.2. Callbacks are bound to (slotId, workerEpoch) by WorkerSlot, so the messages carry
 * those fields only in INIT (to reject a HELLO/INIT mix-up) and never need them on the wire afterwards.
 */
export interface WorkerHello {
  type: 'HELLO'
  protocol: number
}

export interface WorkerInit {
  type: 'INIT'
  slotId: number
  workerEpoch: number
  baseDir: string
  /** Host Policy now; the 1B ADR parameters join this DTO with the StateIoDirect path (§5.2). */
  policy: HostPolicy
  /** Reserved and disabled (§5.2). */
  sharedImmutable: boolean
  /** Never set by the production entry. */
  testMode: boolean
}

export interface WorkerReady {
  type: 'READY_WORKER'
  protocol: number
}

export interface WorkerMessageError {
  type: 'WORKER_MESSAGE_ERROR'
}

/** Test-only controls, honoured only when INIT.testMode is true (§16.4 probe hooks). */
export interface WorkerTestEcho {
  type: 'TEST_ECHO'
  id: number
  payload: string
}

/** Spins synchronously in the Worker; P-1 probe. The Node harness models no-onexit instead of running this. */
export interface WorkerTestStuck {
  type: 'TEST_STUCK'
}

export interface DrawRequest {
  nodeId: number
  entry: string
  surfaceRevision: number
}

export interface SurfaceFrameEvent {
  elapsed: number
  actions: string[]
  draws: DrawRequest[]
  loopStartedAt?: number
  resumeFrame?: boolean
  worldOnly?: boolean
  worldStopping?: boolean
}

export interface SceneEventPayload {
  kind: string
  body: string
  other: string
  x: number
  y: number
  z: number
  speed: number
  bodies: string[]
  values: number[]
  dir?: number[]
}

export interface InputPayload {
  kind: string
  num: number
  str: string
  bool: boolean
  phase: string
  id: number
  x: number
  y: number
  scene?: SceneEventPayload
}

export interface InputEvent {
  appId: string
  vmGeneration: number
  kind: string
  action: string
  payload: InputPayload
  persist: boolean
  draws: DrawRequest[]
  skipIfSame?: boolean
}

export type PauseReason = 'BACKGROUND' | 'PAGE_HIDDEN'

export interface EditsState {
  uncommitted: boolean
  pending: boolean
}

export interface SceneDraw {
  nodeId: number
  spec: WorldSpec
}

export interface FrameEnvelope {
  appId: string
  readonly vmGeneration: number
  frameSeq: number
  appliedSeq: number
  reveal: boolean
  view: Object | null
  gfx: Object[]
  timing: number[]
  scenes?: SceneDraw[]
}

export interface HostStateVersion {
  readonly runtimeMode: RuntimeMode
  readonly vmGeneration: number
  readonly stateRevision: number
}

export interface UiFrame extends FrameEnvelope, HostStateVersion {
  readonly vmGeneration: number
}

export interface EffectRequest {
  appId: string
  readonly vmGeneration: number
  effectId: number
  kind: string
  rawTarget: string
  params: string[]
  resultHandler: string
  mode: string
}

export interface RevisionedEffectRequest extends EffectRequest, HostStateVersion {
  readonly vmGeneration: number
}

export interface StateSnapshotEnvelope extends HostStateVersion {
  readonly appId: string
  readonly encoded: string
}

export interface AppSubscriber {
  onViewFrame(frame: UiFrame): void
  onError(kind: string, message: string, inputSeq?: number): void
  onStateSnapshot(encoded: string, snapshot?: StateSnapshotEnvelope): void
  onStateSaved(projectId: string): void
  onEffectRequest(effect: RevisionedEffectRequest): void
  onActorHandle?(handle: ActorHandle, reason?: 'REPLACE' | 'PROMOTE'): void
  flushPendingInputFor(appId: string): void | Promise<void>
  onMailboxWritable(): void
  onTickerDue?(due: TickerDue): void
}

export type HostOperationError =
  'LEASE_CONFLICT' | 'APP_ID_CONFLICT' | 'INVALID_HANDLE' | 'ACTOR_NOT_READY' | 'SUBSCRIBER_CONFLICT'

export interface AcceptedAdmission {
  status: 'ACCEPTED'
  inputSeq?: number
}

export interface CoalescedAdmission {
  status: 'COALESCED'
}

export interface BackpressureAdmission {
  status: 'BACKPRESSURE'
}

export interface RejectedAdmission {
  status: 'REJECTED'
  reason: string
}

export type AdmissionResult = AcceptedAdmission | CoalescedAdmission | BackpressureAdmission | RejectedAdmission

/** Runtime flags carried by SPAWN (§6.2); the Worker has no project store to read them from. */
export interface WorkerRuntimeFlags {
  vmJournal: boolean
  journalMode: 'JOURNAL'
}

export interface WorkerSpawn {
  type: 'SPAWN'
  appId: string
  spawnId: string
  vmGenerationHint: number
  mode: RuntimeMode
  program: ProgramRef
  persistKey: string
  seedState: string
  flags: WorkerRuntimeFlags
}

/**
 * UI -> Worker actor messages. WorkerHost.wire() fills the route, so a sender writes only the body; the
 * compiler then checks that body against the one declaration both sides share.
 */
export interface WorkerRoute {
  appId?: string
  spawnId?: string
  vmGeneration?: number
  orderingSegment?: number
  leaseId?: string
  /** Set at admission for ordered kinds; 0 for SURFACE_MOVE. */
  inputSeq?: number
}

export interface WorkerInputMessage extends WorkerRoute {
  type: 'INPUT'
  kind: string
  action: string
  payload: InputPayload
  persist: boolean
  draws: DrawRequest[]
  skipIfSame?: boolean
}

export interface WorkerSurfaceFrame extends WorkerRoute {
  type: 'SURFACE_FRAME'
  elapsed: number
  actions: string[]
  draws: DrawRequest[]
  stopEpoch: number
  resumeFrame?: boolean
  loopStartedAt?: number
  worldOnly?: boolean
  worldStopping?: boolean
}

export interface WorkerRequestView extends WorkerRoute {
  type: 'REQUEST_VIEW'
  draws: DrawRequest[]
}

export interface WorkerRequestDraw extends WorkerRoute {
  type: 'REQUEST_DRAW'
  draws: DrawRequest[]
}

export interface WorkerTickMessage extends WorkerRoute {
  type: 'TICK'
  tickRequestId: string
  stopEpoch: number
}

export interface WorkerRefresh extends WorkerRoute {
  type: 'REFRESH'
  source: 'APP'
}

export interface WorkerEffectResultMessage extends WorkerRoute {
  type: 'EFFECT_RESULT'
  effectId: number
  text: string
}

export interface WorkerStopTickers extends WorkerRoute {
  type: 'STOP_TICKERS'
  hold: boolean
}

export interface WorkerPause extends WorkerRoute {
  type: 'PAUSE'
  reason: 'BACKGROUND'
}

export interface WorkerResume extends WorkerRoute {
  type: 'RESUME'
}

export interface WorkerComposition extends WorkerRoute {
  type: 'COMPOSITION'
  composing: boolean
}

export interface WorkerEdits extends WorkerRoute {
  type: 'EDITS'
  uncommitted: boolean
  pending: boolean
}

export interface WorkerAttach extends WorkerRoute {
  type: 'ATTACH'
  tickerEnabled: boolean
}

export interface WorkerBarrierMessage extends WorkerRoute {
  type: 'BARRIER'
  barrierId: number
  kind: 'RELEASE' | 'SNAPSHOT' | 'IDLE'
  saveState: boolean
  last: boolean
}

export interface WorkerPromote extends WorkerRoute {
  type: 'PROMOTE'
  targetAppId: string
  mode: RuntimeMode
  persistKey: string
}

export interface WorkerReplaceProgram extends WorkerRoute {
  type: 'REPLACE_PROGRAM'
  targetAppId: string
  mode: RuntimeMode
  persistKey: string
  oldSpawnId: string
  oldGeneration: number
  program: ProgramRef
  vmGenerationHint: number
  seedState: string
  flags: WorkerRuntimeFlags
}

/** Worker -> UI control messages. The session stamps identity and the frame gate before posting. */
export interface WorkerStamp {
  appId?: string
  spawnId?: string
  vmGeneration?: number
  afterFrameSeq?: number
}

export interface WorkerTickDue extends WorkerStamp {
  type: 'TICK_DUE'
  tickRequestId: string
  tickerId: string
  elapsed: number
  stopEpoch: number
}

export interface WorkerPauseDone extends WorkerStamp {
  type: 'PAUSE_DONE'
  durable: boolean
  leaseId: string
}

export interface WorkerPromoted extends WorkerStamp {
  type: 'PROMOTED'
  targetAppId: string
}

export interface WorkerBarrierDone extends WorkerStamp {
  type: 'BARRIER_DONE'
  barrierId: number
  ok: boolean
  appliedSeq: number
  encoded?: string
  error?: string
}

export interface WorkerStateSnapshot extends WorkerStamp {
  type: 'STATE_SNAPSHOT'
  encoded: string
  stateRevision: number
  runtimeMode: RuntimeMode
  stamp: string
}

export interface WorkerCommitted extends WorkerStamp {
  type: 'COMMITTED'
  stateRevision: number
  projectId: string
  durable: boolean
}

export interface WorkerEffectItem {
  appId: string
  vmGeneration: number
  stateRevision: number
  runtimeMode: RuntimeMode
  effectId: number
  kind: string
  rawTarget: string
  params: string[]
  resultHandler: string
  mode: string
  leaseId: string
}

export interface WorkerEffectBatch extends WorkerStamp {
  type: 'EFFECT_REQUEST'
  effects: WorkerEffectItem[]
}

/** An ERROR held back until the turn's acceptance boundary. */
export interface WorkerQueuedError extends WorkerStamp {
  type: 'ERROR'
  kind: string
  message: string
  fatal: boolean
  appliedSeq: number
  stopEpoch: number
}

export interface WorkerFrameAck {
  type: 'FRAME_ACK'
  appId: string
  spawnId: string
  vmGeneration: number
  frameSeq: number
}

export interface WorkerActorReady {
  type: 'READY'
  appId: string
  spawnId: string
  vmGeneration: number
  firstFrameSeq: number
  afterFrameSeq?: number
  handoff?: boolean
  stopEpoch?: number
}

export interface WorkerHandoff {
  type: 'HANDOFF'
  appId: string
  spawnId: string
  vmGeneration: number
  oldAppId: string
  oldSpawnId: string
  oldGeneration: number
  paused: boolean
}

export interface WorkerSpawnFailed {
  type: 'SPAWN_FAILED'
  appId: string
  spawnId: string
  targetAppId?: string
  kind: string
  message: string
  fatal?: boolean
}

/** Cumulative per actor, sent at most once after a drain pass in which a count changed (§6.3). */
export interface WorkerConsumed {
  type: 'CONSUMED'
  appId: string
  spawnId: string
  vmGeneration: number
  input: number
  critical: number
  inputCompleted: number
}

export interface WorkerActorError {
  type: 'ERROR'
  appId: string
  spawnId: string
  vmGeneration: number
  afterFrameSeq: number
  kind: string
  message: string
  inputSeq?: number
  appliedSeq: number
  stopEpoch: number
  fatal: boolean
  bytes?: number
  limit?: number
}

export interface WorkerQuiesce {
  type: 'QUIESCE'
  appId: string
  spawnId: string
  vmGeneration: number
}

export interface WorkerDestroyMessage {
  type: 'DESTROY'
  appId: string
  spawnId: string
  vmGeneration: number
}

export interface WorkerStopped {
  type: 'STOPPED'
  appId: string
  spawnId: string
  vmGeneration: number
}
