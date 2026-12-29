import type { HostEffect } from '../../vera/VeraUi'
import type { ProjectStateRecoveryOwner } from '../../vera/ProjectStateMigration'
import type { RuntimeMode } from './Messages'

export interface ActorTicker {
  readonly tickerId: string
  readonly interval: number
  readonly action: string
  isCurrent(): boolean
}

/** One firing of an `AppActor` ticker. The actor classifies it against the Host Policy threshold; the host only
 *  transports the result. InProcessHost emits TICK_DUE on the actor's behalf inside this process; WorkerRuntime
 *  will carry the same decision as a message. Do not re-derive HOT_PATH/FLUSH_AWARE in a host.
 */
export interface TickerFiring {
  readonly ticker: ActorTicker
  readonly firedAt: number
  /** HOT_PATH: coalesced, no flush, no inputSeq. FLUSH_AWARE: TICK_DUE -> flush -> TICK. */
  readonly hot: boolean
  readonly peekElapsed: () => number
  readonly takeElapsed: () => number
}

export interface WorkerTickerEntry {
  readonly ticker: ActorTicker
}

export interface WorkerTickerPorts {
  slowTickerThresholdMs: number
  segment: () => number
  enqueue: (entry: WorkerTickerEntry) => boolean
  discard: (entry: WorkerTickerEntry) => void
}

export interface TickerDue {
  tickRequestId: string
  tickerId: string
  elapsed: number
}

export interface ActorVersion {
  readonly mode: RuntimeMode
  readonly vmGeneration: number
  readonly stateRevision: number
}

/**
 * Everything that leaves an AppActor (spec §4.2). InProcessHost implements it on the UI thread; WorkerRuntime will
 * turn the same calls into messages. Members are function-typed so that an ArkTS object literal can implement them.
 * AppActor must not import the frame codec or the message DTOs.
 */
export interface ActorPorts {
  /** Build a frame through the shared FrameBuilder. A Promise means building finished, never that it was delivered. */
  requestFrame: (reveal: boolean, version?: ActorVersion) => void | Promise<void>
  /** Generation or durable revision changed. */
  emitVersion: (version: ActorVersion) => void
  /** Only after the acceptance boundary of the turn (INV-6). */
  emitEffects: (effects: HostEffect[], version?: ActorVersion) => void
  /** The runner adds inputSeq from its current entry. */
  emitError: (kind: string, message: string, rejectsTurn?: boolean) => void
  emitStateSnapshot: (encoded: string, version?: ActorVersion) => void
  /** The state has become durable for the first time. */
  emitDurable: () => void
  /** A save was confirmed. */
  emitSaved: (projectId: string) => void
  /** Must not run the VM before returning. */
  enqueueTickerFiring: (firing: TickerFiring) => void
  /** FLUSH_AWARE only. */
  emitTickerDue: (due: TickerDue) => void
  workerTickers?: WorkerTickerPorts
}

/** What an AppActor asks of its turn runner or coordinates with it; never a protocol message by itself. */
export interface ActorHooks {
  identity: () => string
  generation: () => number
  /** Recovery-lock bookkeeping of the host; a no-op where there is no project store. */
  recoveryOwner: (owner: ProjectStateRecoveryOwner | null) => void}
