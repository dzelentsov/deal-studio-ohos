import type { EffectRequest, UiFrame } from './Messages'

export interface TickerDue {
  tickRequestId: string
  tickerId: string
  elapsed: number
}

/**
 * The only output path from AppActor to its host. InProcessHost passes frames by reference; WorkerRuntime encodes
 * them instead. AppActor must not import the frame codec or the message DTOs directly.
 */
export interface ActorPorts {
  emitFrame(frame: UiFrame): void
  emitEffect(effect: EffectRequest): void
  emitError(kind: string, message: string, inputSeq?: number): void
  emitStateSnapshot(encoded: string, stateRevision: number): void
  emitCommitted(stateRevision: number, durable: boolean): void
  emitTickerDue(due: TickerDue): void
}
