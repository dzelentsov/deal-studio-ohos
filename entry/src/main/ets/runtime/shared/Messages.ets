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

export interface WorkerInput {
  type: 'INPUT'
  appId: string
  vmGeneration: number
  leaseId: string
  orderingSegment: number
  /** Set for ordered kinds; 0 for SURFACE_MOVE. */
  inputSeq: number
  kind: string
  action: string
  payload: InputPayload
  persist: boolean
  draws: DrawRequest[]
  skipIfSame?: boolean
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
