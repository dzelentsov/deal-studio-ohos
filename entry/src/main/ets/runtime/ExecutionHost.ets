import type { AdmissionResult, ActorHandle, AcquireOptions, AppSubscriber, DrawRequest, InputEvent,
  ProgramRef, RuntimeMode, SurfaceFrameEvent, TickEvent } from './shared/Messages'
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
  postTick(handle: ActorHandle, tick: TickEvent, ordered: boolean): AdmissionResult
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
  notifyEdits(handle: ActorHandle, pending: boolean): void
  dispose(): Promise<void>
}
