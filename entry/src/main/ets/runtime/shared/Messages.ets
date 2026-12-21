import { WorldSpec } from '../../vera/VeraScene'
import type { TickerDue } from './ActorPorts'

export interface ProgramRef {
  vbc2: string
  stamp: string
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
