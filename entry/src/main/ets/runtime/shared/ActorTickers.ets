import type { VeraUiNode } from '../../vera/VeraUi'
import { HOST_POLICY, TICK_FLUSH_TIMEOUT_MS } from '../HostPolicy'
import { StageTrace } from '../trace/StageTrace'
import type { ActorEnv } from './ActorEnv'
import type { ActorTicker, TickerDue, TickerFiring } from './ActorPorts'

/** Flags the UI pushes; they decide whether a firing runs (spec 9.3). */
export class TickerGates {
  paused: boolean = false
  composing: boolean = false
  editsUncommitted: boolean = false
  /** The lease is being torn down: a view must not rebuild the table. */
  held: boolean = false
}

/** What the ticker table needs from the AppActor that owns it. No host types. */
export interface ActorTickerHooks {
  /** The actor can run a mutating turn: ready and not PREVIEW. */
  alive: () => boolean
  /** Admit the firing into the host mailbox. Must not run the VM synchronously before returning. */
  enqueue: (firing: TickerFiring) => void
  emitDue: (due: TickerDue) => void
  run: (action: string, elapsed: number) => void | Promise<void>
}

class TableTicker implements ActorTicker {
  readonly tickerId: string
  readonly interval: number
  readonly action: string
  private current: (ticker: ActorTicker) => boolean

  constructor(id: string, interval: number, action: string, current: (ticker: ActorTicker) => boolean) {
    this.tickerId = id
    this.interval = interval
    this.action = action
    this.current = current
  }

  isCurrent(): boolean { return this.current(this) }
}

class RunningTicker {
  ticker: ActorTicker
  lastFire: number

  constructor(ticker: ActorTicker, now: number) {
    this.ticker = ticker
    this.lastFire = now
  }
}

class PendingTickFlush {
  requestId: string
  firing: TickerFiring
  deadline: number
  admitted: boolean = false

  constructor(requestId: string, firing: TickerFiring, deadline: number) {
    this.requestId = requestId
    this.firing = firing
    this.deadline = deadline
  }
}

/**
 * Ticker table, gating and the FLUSH_AWARE protocol of one AppActor, shared by every host.
 * A host only orders firings and completed flushes in its mailbox.
 */
export class ActorTickers {
  private static requestSeq: number = 0
  private env: ActorEnv
  private traceOwner: Object
  private hooks: ActorTickerHooks
  private running: Map<string, RunningTicker> = new Map<string, RunningTicker>()
  private flushes: Map<string, PendingTickFlush> = new Map<string, PendingTickFlush>()
  /** UI leases of the subscriber that can run tickers; a lease's flags count only while it is listed. */
  private uiLeases: string[] = []
  private leaseGates: Map<string, TickerGates> = new Map<string, TickerGates>()

  constructor(env: ActorEnv, traceOwner: Object, hooks: ActorTickerHooks) {
    this.env = env
    this.traceOwner = traceOwner
    this.hooks = hooks
  }

  attachUi(leaseIds: string[]): void {
    if (this.uiLeases.some((id: string): boolean => leaseIds.indexOf(id) < 0)) { this.cancelFlushes() }
    this.uiLeases = leaseIds.slice()
    if (this.uiLeases.length === 0 || this.allHeld()) { this.stop() }
  }

  isUi(leaseId: string): boolean { return this.uiLeases.indexOf(leaseId) >= 0 }

  /** Teardown holds the table only once no attached lease still wants it. */
  allHeld(): boolean {
    return this.uiLeases.length > 0 &&
      this.uiLeases.every((id: string): boolean => this.leaseGates.get(id)?.held === true)
  }

  forgetUi(leaseId: string): void { this.leaseGates.delete(leaseId) }

  hold(leaseId: string): void { this.gatesFor(leaseId).held = true }

  private gatesFor(leaseId: string): TickerGates {
    let gates = this.leaseGates.get(leaseId)
    if (gates === undefined) {
      gates = new TickerGates()
      this.leaseGates.set(leaseId, gates)
    }
    return gates
  }

  /** Returns true when the lease gate changed, so the host can close its coalescing segment on resume. */
  setPaused(leaseId: string, paused: boolean): boolean {
    let gates = this.gatesFor(leaseId)
    let changed = gates.paused !== paused
    gates.paused = paused
    return changed
  }

  setComposing(leaseId: string, composing: boolean): void { this.gatesFor(leaseId).composing = composing }

  setEditsUncommitted(leaseId: string, uncommitted: boolean): void {
    this.gatesFor(leaseId).editsUncommitted = uncommitted
  }

  adoptUi(source: ActorTickers): void {
    this.leaseGates.clear()
    source.leaseGates.forEach((gates: TickerGates, leaseId: string): void => {
      let copy = this.gatesFor(leaseId)
      copy.paused = gates.paused
      copy.composing = gates.composing
      copy.editsUncommitted = gates.editsUncommitted
      copy.held = gates.held
    })
    this.attachUi(source.uiLeases)
  }

  /** Called after each successful view, before the frame leaves the actor. */
  reconcile(view: VeraUiNode | null): void {
    if (!this.hooks.alive() || this.uiLeases.length === 0 || this.allHeld()) { return }
    let wanted = new Map<string, VeraUiNode>()
    if (view !== null) { this.collect(view, wanted) }
    this.running.forEach((running: RunningTicker, id: string): void => {
      let node = wanted.get(id)
      if (node === undefined || Math.max(16, node.minimum) !== running.ticker.interval) { this.stopTicker(id) }
    })
    wanted.forEach((node: VeraUiNode, id: string): void => {
      let running = this.running.get(id)
      let interval = Math.max(16, node.minimum)
      if (running !== undefined) {
        if (running.ticker.action !== node.action) {
          this.cancelFlushOf(id)
          running.ticker = this.ticker(id, interval, node.action)
        }
        return
      }
      let started = new RunningTicker(this.ticker(id, interval, node.action), this.env.now())
      this.running.set(id, started)
      this.env.startTimer('ticker:' + id, interval, (): void => this.fire(id, started))
    })
  }

  /** A HOT_PATH or FLUSH_AWARE firing reached the head of the mailbox. */
  runFiring(firing: TickerFiring): void | Promise<void> {
    if (this.uiLeases.length === 0 || !firing.ticker.isCurrent() || !this.allowed(firing.ticker, firing.hot)) { return }
    if (firing.hot) { return this.deliver(firing, true) }
    this.issue(firing)
  }

  /** The ticker of a request the UI may still complete; undefined when stale, expired or already completed. */
  flushTicker(requestId: string): ActorTicker | undefined {
    let request = this.find(requestId)
    if (request === undefined || request.admitted) { return undefined }
    if (!request.firing.ticker.isCurrent() || this.env.now() >= request.deadline) {
      this.cancel(request)
      return undefined
    }
    return request.firing.ticker
  }

  /** The host queued the TICK behind the flushed inputs: the timeout no longer applies. */
  admitFlush(requestId: string): void {
    let request = this.find(requestId)
    if (request === undefined) { return }
    request.admitted = true
    this.env.stopTimer(this.timeoutId(requestId))
    StageTrace.emit(this.traceOwner, 'TICK_FLUSHED', { tickerId: request.firing.ticker.tickerId })
  }

  /** The queued TICK reached the head of the mailbox. hostValid covers the host's lease and record checks. */
  runFlushed(requestId: string, hostValid: boolean): void | Promise<void> {
    let request = this.find(requestId)
    if (request === undefined) { return }
    this.cancel(request)
    let ticker = request.firing.ticker
    if (!hostValid || !ticker.isCurrent() || !this.allowed(ticker, false)) { return }
    return this.deliver(request.firing, false)
  }

  cancelFlushes(): void {
    this.flushes.forEach((request: PendingTickFlush): void => this.cancel(request))
  }

  stop(): void {
    for (let id of Array.from(this.running.keys())) { this.stopTicker(id) }
    this.cancelFlushes()
  }

  private fire(id: string, started: RunningTicker): void {
    if (this.running.get(id) !== started || !this.hooks.alive()) { return }
    let ticker = started.ticker
    let now = this.env.now()
    let hot = ticker.interval < HOST_POLICY.slowTickerThresholdMs
    if (!this.allowed(ticker, hot)) { return }
    let firing: TickerFiring = { ticker: ticker, firedAt: now, hot: hot,
      peekElapsed: (): number => ticker.isCurrent() ? Math.round(Math.max(0, now - started.lastFire)) : 0,
      takeElapsed: (): number => {
        if (!ticker.isCurrent()) { return 0 }
        let elapsed = Math.max(0, now - started.lastFire)
        started.lastFire += elapsed
        return Math.round(elapsed)
      } }
    // One request per ticker: later firings join an outstanding one instead of entering the mailbox.
    let request = this.flushes.get(id)
    if (request !== undefined) {
      if (request.firing.ticker !== ticker || (!request.admitted && now >= request.deadline)) {
        this.cancel(request)
      } else if (!request.admitted) {
        if (firing.firedAt >= request.firing.firedAt) { request.firing = firing }
        return
      }
    }
    this.hooks.enqueue(firing)
  }

  private reported(flag: (gates: TickerGates) => boolean): boolean {
    return this.uiLeases.some((id: string): boolean => {
      let gates = this.leaseGates.get(id)
      return gates !== undefined && flag(gates)
    })
  }

  private allowed(ticker: ActorTicker, hot: boolean): boolean {
    // Any attached lease can report a condition, as with the host's pending-edits save gate.
    let reason = this.reported((gates: TickerGates): boolean => gates.paused) ? 'BACKGROUND' :
      this.reported((gates: TickerGates): boolean => gates.composing) ? 'COMPOSING' :
      hot && this.reported((gates: TickerGates): boolean => gates.editsUncommitted) ? 'PENDING_EDIT' : ''
    if (reason.length === 0) { return true }
    StageTrace.emit(this.traceOwner, 'TICK_SKIPPED', { tickerId: ticker.tickerId, reason: reason })
    return false
  }

  private issue(firing: TickerFiring): void {
    let id = firing.ticker.tickerId
    let pending = this.flushes.get(id)
    if (pending !== undefined) {
      if (pending.firing.ticker === firing.ticker && (pending.admitted || this.env.now() < pending.deadline)) {
        if (!pending.admitted && firing.firedAt >= pending.firing.firedAt) { pending.firing = firing }
        return
      }
      this.cancel(pending)
    }
    let requestId = '' + ++ActorTickers.requestSeq
    let request = new PendingTickFlush(requestId, firing, this.env.now() + TICK_FLUSH_TIMEOUT_MS)
    this.flushes.set(id, request)
    this.env.startTimer(this.timeoutId(requestId), TICK_FLUSH_TIMEOUT_MS, (): void => {
      if (!request.admitted) { this.cancel(request) }
    })
    let due: TickerDue = { tickRequestId: requestId, tickerId: id, elapsed: firing.peekElapsed() }
    StageTrace.emit(this.traceOwner, 'TICK_DUE', { tickerId: id })
    this.hooks.emitDue(due)
  }

  private deliver(firing: TickerFiring, hot: boolean): void | Promise<void> {
    let ticker = firing.ticker
    StageTrace.emit(this.traceOwner, 'TICK_DELIVERED', { tickerId: ticker.tickerId, action: ticker.action,
      class: hot ? 'fast' : 'slow' })
    return this.hooks.run(ticker.action, firing.takeElapsed())
  }

  private collect(node: VeraUiNode, wanted: Map<string, VeraUiNode>, screen: string = ''): void {
    let scope = node.kind === 'screen' ? node.screenId : screen
    if (node.kind === 'ticker' && node.checked && Number.isFinite(node.minimum) && node.minimum > 0 &&
        node.tickerId.length > 0 && node.action.length > 0) {
      let id = scope.length > 0 ? JSON.stringify([scope, node.tickerId]) : node.tickerId
      wanted.set(id, node)
    }
    for (let child of node.children) { this.collect(child, wanted, scope) }
  }

  private ticker(id: string, interval: number, action: string): ActorTicker {
    return new TableTicker(id, interval, action,
      (ticker: ActorTicker): boolean => this.running.get(id)?.ticker === ticker)
  }

  private stopTicker(id: string): void {
    this.running.delete(id)
    this.env.stopTimer('ticker:' + id)
    this.cancelFlushOf(id)
  }

  private timeoutId(requestId: string): string { return 'flush:' + requestId }

  private find(requestId: string): PendingTickFlush | undefined {
    return Array.from(this.flushes.values()).find((pending: PendingTickFlush): boolean =>
      pending.requestId === requestId)
  }

  private cancelFlushOf(id: string): void {
    let request = this.flushes.get(id)
    if (request !== undefined) { this.cancel(request) }
  }

  private cancel(request: PendingTickFlush): void {
    let id = request.firing.ticker.tickerId
    if (this.flushes.get(id) !== request) { return }
    this.flushes.delete(id)
    this.env.stopTimer(this.timeoutId(request.requestId))
  }
}
