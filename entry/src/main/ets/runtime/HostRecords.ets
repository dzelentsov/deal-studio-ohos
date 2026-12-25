import type { ProjectStateRecoveryOwner } from '../vera/ProjectStateMigration'
import type { AcquireOptions, ActorHandle, AppSubscriber, DrawRequest, InputEvent,
  ProgramRef, SurfaceFrameEvent, UiFrame } from './shared/Messages'
import type { WidgetEventChain } from './host/WidgetChains'
import type { HostActor } from './shared/HostActor'
import type { ActorHooks, ActorPorts, ActorTicker, TickerFiring } from './shared/ActorPorts'
import type { HostPublicationFence } from './HostPublication'
import { ActorMailbox } from './shared/ActorMailbox'

export type HostActorFactory = (ports: ActorPorts, hooks: ActorHooks, traceOwner: Object) => HostActor

export class PendingEffect {
  handler: string = ''
  leaseId: string = ''
  admitted: boolean = false
}

export class HostLease {
  handle: ActorHandle
  record: ActorRecord | null
  state: string = 'PENDING'
  pending: number = 0
  editsPending: boolean = false
  releasePromise: Promise<void> | null = null
  widget: WidgetEventChain | null = null
  ui: boolean = false

  constructor(handle: ActorHandle, record: ActorRecord) {
    this.handle = handle
    this.record = record
  }
}

export class MailboxEntry {
  kind: string
  lease: HostLease
  handle: ActorHandle
  event: boolean = false
  critical: boolean = false
  coalescing: boolean = false
  key: string = ''
  segment: number = 0
  admissions: number = 0
  inputSeq: number | undefined = undefined
  input: InputEvent | null = null
  ticker: ActorTicker | null = null
  tickerFiring: TickerFiring | null = null
  /** Set on a TICK entry: the FLUSH_AWARE request it completes. */
  tickRequestId: string = ''
  surface: SurfaceFrameEvent | null = null
  draws: DrawRequest[] = []
  effectId: number = 0
  afterRevision: number = 0
  text: string = ''
  program: ProgramRef | null = null
  options: AcquireOptions | null = null
  saveState: boolean = false
  reopen: boolean = false
  appRefresh: boolean = false
  checkpointOwner: HostPublicationFence | null = null
  resolveHandle: ((handle: ActorHandle) => void) | null = null
  resolveSnapshot: ((encoded: string) => void) | null = null
  resolveVoid: (() => void) | null = null
  reject: ((error: Error) => void) | null = null

  constructor(kind: string, lease: HostLease) {
    this.kind = kind
    this.lease = lease
    this.handle = lease.handle
  }
}

export class ActorRecord {
  appId: string
  program: ProgramRef
  options: AcquireOptions
  actor: HostActor | null = null
  retiring: HostActor | null = null
  frames: Promise<void>[] = []
  checkpoints: number = 0
  closing: boolean = false
  starting: boolean = false
  subscriber: AppSubscriber | null
  leases: Map<string, HostLease> = new Map<string, HostLease>()
  readonly mailbox: ActorMailbox<MailboxEntry> = new ActorMailbox<MailboxEntry>()
  current: MailboxEntry | null = null
  effects: Map<number, PendingEffect> = new Map<number, PendingEffect>()
  tickerRetries: Map<string, MailboxEntry> = new Map<string, MailboxEntry>()
  vmGeneration: number = 1
  inputSeq: number = 0
  appliedSeq: number = 0
  frameSeq: number = 0
  lastFrame: UiFrame | null = null
  snapshotSeq: number = 0
  effectSeq: number = 0
  segment: number = 0
  eventSlots: number = 0
  noncriticalSlots: number = 0
  blockedCritical: boolean = false
  blockedNoncritical: boolean = false
  scheduled: boolean = false
  initialized: boolean = false
  transitioning: boolean = false
  destroyed: boolean = false
  destruction: Promise<void> | null = null
  idleTimer: number = -1
  idleSince: number = 0
  turnFailed: boolean = false
  reportedErrors: Set<string> = new Set<string>()
  readKind: string = ''
  firstFrameFailed: boolean = false
  requiringFirstFrame: boolean = false
  deliveries: (() => void)[] | null = null
  stateRevision: number = 0
  durable: boolean = false
  fenced: boolean = false
  recoveryOwner: ProjectStateRecoveryOwner | null = null
  settlementWaiters: (() => void)[] = []

  constructor(appId: string, program: ProgramRef, options: AcquireOptions, subscriber: AppSubscriber | null) {
    this.appId = appId
    this.program = program
    this.options = options
    this.subscriber = subscriber
  }
}
