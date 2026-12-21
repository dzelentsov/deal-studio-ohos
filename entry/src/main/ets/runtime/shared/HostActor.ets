import type { ActorTickers } from './ActorTickers'
import type { AppActorCallbacks, AppActorCheckpoint } from '../AppActor'
import type { ProgramRef, AcquireOptions } from './Messages'
import type { RuntimeValue } from '../../vera/VeraInterpreter'
import type { StateSnapshot } from './StatePort'
import type { FrameActor } from './FrameBuilder'

export interface WidgetActorResult {
  readonly revision: number
  readonly effects: number
  readonly settlePending: boolean
}

export interface AppActorTurnCall {
  readonly entry: string
  readonly args: RuntimeValue[]
  readonly useState: boolean
  readonly value?: RuntimeValue
  readonly prepare?: (value: RuntimeValue) => RuntimeValue
}

export interface WidgetSettleResult {
  readonly revision: number
  readonly outcome: 'rested' | 'left' | 'skipped' | 'none'
  readonly steps: number
  readonly work: number
  readonly durationMs: number
}

export interface WidgetTurnActor {
  ready(): boolean
  hasWidgetRefresh?(): boolean
  runWidgetAction?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runWidgetEffectResult?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runSettleTurn?(afterRevision: number, deadlineMs: number, validate?: () => void): Promise<WidgetSettleResult>
}

export interface HostActor extends WidgetTurnActor, FrameActor {
  readonly tickers?: ActorTickers
  initialize(program: ProgramRef, options: AcquireOptions, refresh?: boolean, validate?: () => void): void | Promise<void>
  promote(options: AcquireOptions): void | Promise<void>
  reconcileState(): void | Promise<void>
  resume(refresh?: boolean): boolean | void | Promise<boolean | void>
  snapshot(): string | Promise<string>
  committedState?(): StateSnapshot | null
  notifyStateSnapshot(): void | Promise<void>
  runWidgetRefresh(): boolean | void | Promise<boolean | void>
  saveNow(): boolean | Promise<boolean>
  dispatch(action: string, payload: RuntimeValue, persist?: boolean, kind?: string,
    skipIfSame?: boolean): void | Promise<void>
  frameHandlers(actions: string[], elapsed: number): void | Promise<void>
  move(action: string, payload: RuntimeValue): void | Promise<void>
  checkpointBackground?(now: number): AppActorCheckpoint | Promise<AppActorCheckpoint>
  surfaceSave(now: number, editsPending: boolean): string | Promise<string>
  worldSave(now: number, editsPending: boolean, stopping: boolean): string | Promise<string>
  viewDue(now: number): boolean
  worldDirty(): boolean
  beginSurfaceLoop(now: number): void
  clearEffects(): void
  cancel(): void
  quiesce?(): void | Promise<void>
  closureConfirmed?(): boolean
  dispose(): void | Promise<void>
}
