import type { EffectRequest, UiFrame } from './Messages'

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

export interface TickerDue {
  tickRequestId: string
  tickerId: string
  elapsed: number
}

export interface ActorTickerPort {
  emitTickerDue(due: TickerDue): void
}

/**
 * The only output path from AppActor to its host. InProcessHost passes frames by reference; WorkerRuntime encodes
 * them instead. AppActor must not import the frame codec or the message DTOs directly.
 */
export interface ActorPorts extends ActorTickerPort {
  emitFrame(frame: UiFrame): void
  emitEffect(effect: EffectRequest): void
  emitError(kind: string, message: string, inputSeq?: number): void
  emitStateSnapshot(encoded: string, stateRevision: number): void
  emitCommitted(stateRevision: number, durable: boolean): void
}
