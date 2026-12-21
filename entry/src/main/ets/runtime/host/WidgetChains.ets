import type { LiveFrame } from '../../widget/CardModel'
import type { WidgetAction, WidgetSourceDeliveryResult } from '../../widget/WidgetAction'
import type { WidgetSettleResult } from '../shared/HostActor'
import type { RevisionedEffectRequest } from '../shared/Messages'
import type { WidgetBackgroundGrant } from '../WidgetBackground'
import type { SourceCardHold, WidgetActionTarget } from '../../vera/FormUpdater'
import type { HostLease } from '../HostRecords'

export interface HostWidgetActionDiagnostic {
  readonly action: WidgetAction
  readonly outcome: 'executed' | 'stale' | 'rejected' | 'failed'
  readonly reason: string
  readonly settle?: WidgetSettleResult
  readonly delivery?: WidgetSourceDeliveryResult
}

export interface HostWidgetActionDependencies {
  active?: () => boolean
  refreshTarget(action: WidgetAction): Promise<boolean>
  targetCurrent(action: WidgetAction): boolean
  prepareFrame(action: WidgetAction): Promise<LiveFrame | null>
  holdSource(formId: string): SourceCardHold
  respond(formId: string, response: 'touch' | 'committed' | 'stale', alive: () => boolean,
    hold: SourceCardHold): Promise<WidgetSourceDeliveryResult>
  effect(request: RevisionedEffectRequest): Promise<string>
  diagnostic(event: HostWidgetActionDiagnostic): void
  settleDeadlineMs: number
  effectTimeoutMs: number
  effectResultReserveMs: number
}

export interface AppRefreshRequest {
  projectId: string
  resolveTarget: () => Promise<WidgetActionTarget | null>
  isCurrent: () => boolean
  settled: Promise<void>
  cancelWait: (() => void) | null
}

export class WidgetEventChain {
  grant: WidgetBackgroundGrant
  deadline: number
  lease: HostLease | null = null
  failed: boolean = false
  closed: boolean = false
  expired: boolean = false
  commitUncertainReported: boolean = false
  effect: Promise<string> | null = null
  cancelEffect: (() => void) | null = null
  effectHandler: string = ''
  effectRejected: boolean = false

  constructor(grant: WidgetBackgroundGrant, deadline: number) {
    this.grant = grant
    this.deadline = deadline
  }
}

export class WidgetActionChain extends WidgetEventChain {
  action: WidgetAction
  dependencies: HostWidgetActionDependencies
  hold: SourceCardHold

  constructor(action: WidgetAction, dependencies: HostWidgetActionDependencies, hold: SourceCardHold,
      grant: WidgetBackgroundGrant, deadline: number) {
    super(grant, deadline)
    this.action = action
    this.dependencies = dependencies
    this.hold = hold
  }
}

export interface HeadlessAppRefreshCompletion {
  appId: string
  stamp: string
  at: number
}

export class AppRefreshChain extends WidgetEventChain {
  request: AppRefreshRequest
  target: WidgetActionTarget
  completed: boolean = false
  succeeded: boolean = false
  settled: () => void = (): void => {}
  effectDeadline: number = Infinity

  constructor(request: AppRefreshRequest, target: WidgetActionTarget, grant: WidgetBackgroundGrant, deadline: number) {
    super(grant, deadline)
    this.request = request
    this.target = target
  }

  current(): boolean { return this.request.isCurrent() && this.target.current() }
}
