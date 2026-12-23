import type { AdmissionResult, ActorHandle, AcquireOptions, AppSubscriber, DrawRequest, InputEvent,
  EditsState, PauseReason, ProgramRef, RuntimeMode, SurfaceFrameEvent } from './shared/Messages'
import type { EffectResultHost } from './HostEffectsBridge'
import type { HostWidgetActionDependencies } from './host/WidgetChains'
import type { StateSnapshot } from './shared/StatePort'
import type { WidgetAction } from '../widget/WidgetAction'
import type { WidgetActionTarget } from '../vera/FormUpdater'

export interface ReleaseOptions {
  saveState?: boolean
}

/**
 * The contract the UI uses to run actors. InProcessHost implements it today; WorkerHost will implement the same
 * methods as a proxy, so callers must not depend on which host they hold.
 */
export interface ExecutionHost extends EffectResultHost {
  whenIdle(): Promise<void>
  acquire(appId: string, program: ProgramRef, options: AcquireOptions,
    subscriber: AppSubscriber): Promise<ActorHandle>
  promote(handle: ActorHandle, mode: RuntimeMode, persistKey: string): Promise<ActorHandle>
  replaceProgram(handle: ActorHandle, program: ProgramRef, options: AcquireOptions): Promise<ActorHandle>
  release(handle: ActorHandle, options?: ReleaseOptions): Promise<void>
  postInput(handle: ActorHandle, input: InputEvent): AdmissionResult
  completeTickerFlush(handle: ActorHandle, tickRequestId: string): AdmissionResult
  /**
   * UI-initiated stop for what the actor cannot see: tearing a program down, or a painting or world-build failure.
   * Needs the UI lease that owns the tickers. The next successful view rebuilds the table, unless hold is set:
   * then no view restarts tickers for this lease, which is for teardown ahead of release.
   */
  stopTickers(handle: ActorHandle, hold?: boolean): void
  postSurfaceFrame(handle: ActorHandle, frame: SurfaceFrameEvent): AdmissionResult
  acquireWidgetAction(program: ProgramRef, options: AcquireOptions, action: WidgetAction,
    dependencies: HostWidgetActionDependencies,
    protection?: 'REQUIRED' | 'CALL_BEST_EFFORT'): Promise<AdmissionResult>
  postWidgetAction(handle: ActorHandle, action: WidgetAction,
    dependencies: HostWidgetActionDependencies): AdmissionResult
  configureAppRefreshCoverage(coverage: (appId: string) => Promise<boolean>): void
  postAppRefresh(projectId: string, resolveTarget: () => Promise<WidgetActionTarget | null>,
    isCurrent: () => boolean): void
  whenAppRefreshSettled(projectId: string): Promise<void>
  postRefresh(handle: ActorHandle, source: 'APP'): AdmissionResult
  requestView(handle: ActorHandle): AdmissionResult
  requestDraw(handle: ActorHandle, draws: DrawRequest[]): AdmissionResult
  committedState(appId: string): StateSnapshot | null | undefined
  requestSnapshot(handle: ActorHandle): Promise<string>
  checkpointBackground(): Promise<void>
  pause(handle: ActorHandle, reason: PauseReason): void
  resume(handle: ActorHandle): void
  notifyComposition(handle: ActorHandle, composing: boolean): void
  notifyEdits(handle: ActorHandle, state: EditsState): void
  dispose(): Promise<void>
}
