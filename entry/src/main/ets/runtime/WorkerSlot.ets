import worker, { ThreadWorkerPriority } from '@ohos.worker'
import type { ErrorEvent } from '@ohos.worker'
import { GRACEFUL_TERMINATE_TIMEOUT_MS, HOST_POLICY, PROTOCOL_VERSION, SLOT_START_TIMEOUT_MS,
  FORCE_TERMINATE_TIMEOUT_MS, IDLE_WORKER_TTL_MS } from './HostPolicy'
import type { HostPolicy } from './HostPolicy'
import type { WorkerInit } from './shared/Messages'
import { FixtureWriterGate } from './FixtureWriterGate'
import { isStateFixtureAppId, isWorkerStateFixtureAllowed } from './worker/StateFixture'

const fixtureWriters = new FixtureWriterGate()
let nextFixtureOwner: number = 0

/** ThreadWorker script URL of §4.1. HostRouter passes another value only for an isolated test build. */
export const WORKER_ENTRY_URL: string = 'entry/ets/runtime/worker/WorkerEntry.ets'

/** §5.2: CREATING — STARTING — READY — DRAINING — TERMINATING — TERMINATED; a fault goes through FAULTED. */
export type WorkerSlotState = 'CREATING' | 'STARTING' | 'READY' | 'DRAINING' | 'TERMINATING' |
  'TERMINATED' | 'FAULTED'

export interface WorkerSlotOptions {
  scriptUrl?: string
  baseDir: string
  policy?: HostPolicy
  testMode?: boolean
  slotStartTimeoutMs?: number
  gracefulTerminateTimeoutMs?: number
  forceTerminateTimeoutMs?: number
  idleWorkerTtlMs?: number
}

export interface WorkerSlotCallbacks {
  onReady?: (slotId: number, workerEpoch: number) => void
  /** Every non-handshake Worker — UI message of the current epoch, still serialized. */
  onMessage?: (message: Object, slotId: number, workerEpoch: number) => void
  onFault?: (reason: string, slotId: number, workerEpoch: number) => void
  /** The slot entered TERMINATING (quarantine); onexit has not arrived. Placement retires it here. */
  onTerminating?: (slotId: number, workerEpoch: number, reason?: string) => void
  onStuck?: (slotId: number, workerEpoch: number) => void
  onTerminated?: (code: number, slotId: number, workerEpoch: number) => void
}

function messageType(message: Object): string {
  if (message === null || typeof message !== 'object') { return '' }
  let value = (message as Record<string, Object>)['type']
  return typeof value === 'string' ? value as string : ''
}

function stringField(value: Object | undefined): string {
  return typeof value === 'string' ? value as string : ''
}

function numberField(message: Object, key: string): number {
  let value = (message as Record<string, Object>)[key]
  return typeof value === 'number' ? value as number : Number.NaN
}

function validPolicy(policy: HostPolicy): boolean {
  return Number.isSafeInteger(policy.maxMessageBytes) && policy.maxMessageBytes > 0 &&
    Number.isSafeInteger(policy.slowTickerThresholdMs) && policy.slowTickerThresholdMs > 0
}

/**
 * UI-side ThreadWorker wrapper (§5). Every callback is bound to the (slotId, workerEpoch) pair that created it:
 * a stale pair is ignored. Only onexit proves the Worker stopped; terminate() is never proof (P-1, §13.3).
 */
export class WorkerSlot {
  private readonly slotIdValue: number
  private readonly scriptUrl: string
  private readonly baseDir: string
  private readonly policy: HostPolicy
  private readonly testMode: boolean
  private readonly slotStartTimeoutMs: number
  private readonly gracefulTerminateTimeoutMs: number
  private readonly forceTerminateTimeoutMs: number
  private readonly idleWorkerTtlMs: number
  private readonly callbacks: WorkerSlotCallbacks
  private readonly fixtureOwner: number
  private worker: worker.ThreadWorker | null = null
  private readonly workerEpochValue: number
  private readonly readyPromise: Promise<void>
  private slotState: WorkerSlotState = 'CREATING'
  private startTimer: number = -1
  private gracefulTimer: number = -1
  private forceTimer: number = -1
  private idleTimer: number = -1
  private actorCount: number = 0
  private initSent: boolean = false
  private stuckFlag: boolean = false
  private allErrors: number = 0
  private startResolve: (() => void) | null = null
  private startReject: ((error: Error) => void) | null = null

  constructor(slotId: number, epoch: number, options: WorkerSlotOptions, callbacks: WorkerSlotCallbacks) {
    if (!Number.isSafeInteger(slotId) || slotId < 1 || !Number.isSafeInteger(epoch) || epoch < 1) {
      throw new Error('WORKER_SLOT_CONFIG')
    }
    let scriptUrl = options.scriptUrl === undefined ? WORKER_ENTRY_URL : options.scriptUrl
    let policy = options.policy === undefined ? HOST_POLICY : options.policy
    let startTimeout = options.slotStartTimeoutMs === undefined ? SLOT_START_TIMEOUT_MS : options.slotStartTimeoutMs
    let gracefulTimeout = options.gracefulTerminateTimeoutMs === undefined ? GRACEFUL_TERMINATE_TIMEOUT_MS :
      options.gracefulTerminateTimeoutMs
    let forceTimeout = options.forceTerminateTimeoutMs === undefined ? FORCE_TERMINATE_TIMEOUT_MS :
      options.forceTerminateTimeoutMs
    let idleTtl = options.idleWorkerTtlMs === undefined ? IDLE_WORKER_TTL_MS : options.idleWorkerTtlMs
    if (scriptUrl.length === 0 || typeof options.baseDir !== 'string' || !validPolicy(policy) ||
        !Number.isSafeInteger(startTimeout) || startTimeout <= 0 ||
        !Number.isSafeInteger(gracefulTimeout) || gracefulTimeout <= 0 ||
        !Number.isSafeInteger(forceTimeout) || forceTimeout <= 0 ||
        !Number.isSafeInteger(idleTtl) || idleTtl <= 0) {
      throw new Error('WORKER_SLOT_CONFIG')
    }
    this.slotIdValue = slotId
    this.workerEpochValue = epoch
    this.scriptUrl = scriptUrl
    this.baseDir = options.baseDir
    this.policy = policy
    this.testMode = options.testMode === true
    this.fixtureOwner = isWorkerStateFixtureAllowed(this.baseDir, this.testMode) ? ++nextFixtureOwner : 0
    this.slotStartTimeoutMs = startTimeout
    this.gracefulTerminateTimeoutMs = gracefulTimeout
    this.forceTerminateTimeoutMs = forceTimeout
    this.idleWorkerTtlMs = idleTtl
    this.callbacks = callbacks
    this.readyPromise = new Promise<void>((resolve, reject): void => {
      this.startResolve = (): void => { resolve() }
      this.startReject = (error: Error): void => { reject(error) }
    })
    this.readyPromise.catch((): void => {})
    Promise.resolve().then((): void => { this.begin() })
  }

  whenReady(): Promise<void> { return this.readyPromise }

  private begin(): void {
    if (this.slotState !== 'CREATING') { return }
    let epoch = this.workerEpochValue
    this.slotState = 'STARTING'
    let created: worker.ThreadWorker
    try {
      created = new worker.ThreadWorker(this.scriptUrl, {
        name: 'vera-worker-' + this.slotIdValue + '-' + epoch,
        priority: ThreadWorkerPriority.MEDIUM
      })
    } catch (_) {
      // No ThreadWorker exists, so there is nothing to quarantine or wait an onexit for; HostRouter falls back.
      this.slotState = 'TERMINATED'
      this.logFault('HOST_WORKER_CREATE_FAILED')
      this.failStart('HOST_WORKER_CREATE_FAILED')
      this.notify((): void => { this.callbacks.onFault?.('HOST_WORKER_CREATE_FAILED', this.slotIdValue, epoch) })
      return
    }
    this.worker = created
    this.bind(created, this.slotIdValue, epoch)
    this.armStartTimer(epoch)
  }

  /**
   * Graceful shutdown (§13.3): QUIESCE every actor and wait for STOPPED until gracefulTerminateTimeoutMs.
   * The actor registry calls drained() when the last STOPPED arrives; the timer is the fallback.
   */
  shutdown(): void {
    if (this.slotState === 'CREATING') {
      this.terminate()
      return
    }
    if (this.slotState !== 'STARTING' && this.slotState !== 'READY') { return }
    this.clearIdleTimer()
    this.slotState = 'DRAINING'
    this.failStart('HOST_WORKER_DRAINING')
    this.armGracefulTimer()
  }

  /** Every actor answered STOPPED; finish shutdown without waiting for the graceful timeout. */
  drained(): void {
    if (this.slotState !== 'DRAINING') { return }
    this.clearGracefulTimer()
    this.enterTerminating(this.workerEpochValue)
  }

  /** Stop the Worker immediately. The state stays TERMINATING until onexit arrives (§13.3, P-1). */
  terminate(): void {
    if (this.slotState === 'TERMINATED' || this.slotState === 'TERMINATING' || this.slotState === 'FAULTED') {
      return
    }
    this.clearGracefulTimer()
    this.clearIdleTimer()
    if (this.slotState === 'CREATING') {
      this.slotState = 'TERMINATED'
      this.failStart('HOST_WORKER_TERMINATED')
      return
    }
    this.slotState = 'DRAINING'
    this.failStart('HOST_WORKER_TERMINATED')
    this.enterTerminating(this.workerEpochValue)
  }

  faultCurrent(reason: string): void { this.fault(this.workerEpochValue, reason) }

  reserveWriter(persistKey: string): boolean {
    return this.fixtureOwner !== 0 && this.slotState === 'READY' && isStateFixtureAppId(persistKey) &&
      fixtureWriters.reserve(persistKey, this.fixtureOwner, this.workerEpochValue)
  }

  releaseWriter(persistKey: string): void {
    if (this.fixtureOwner !== 0) {
      fixtureWriters.release(persistKey, this.fixtureOwner, this.workerEpochValue)
    }
  }

  post(message: Object): boolean {
    const type = messageType(message)
    if (this.slotState !== 'READY' && (this.slotState !== 'DRAINING' || type !== 'QUIESCE')) { return false }
    if (type === '') { return false }
    const fields = message as Record<string, Object>
    if (type === 'SPAWN' && fields['mode'] === 'LIVE_PERSISTENT' &&
        !this.dispatchWriter(stringField(fields['appId']), stringField(fields['persistKey']))) { return false }
    if (type === 'REPLACE_PROGRAM' || type === 'PROMOTE') {
      const options = fields['options']
      if (options !== undefined) { return false }
      if (fields['mode'] === 'LIVE_PERSISTENT' && (type !== 'REPLACE_PROGRAM' ||
          !this.dispatchWriter(stringField(fields['targetAppId']), stringField(fields['persistKey'])))) { return false }
    }
    if (type === 'INPUT' && (fields['kind'] === 'REPLACE_PROGRAM' || fields['kind'] === 'PROMOTE')) {
      const raw = fields['options']
      const options = raw !== null && typeof raw === 'object' && !Array.isArray(raw) ?
        raw as Record<string, Object> : fields
      const nestedMode = stringField(options['mode'])
      const outerMode = stringField(fields['mode'])
      if (nestedMode === 'LIVE_PERSISTENT' || outerMode === 'LIVE_PERSISTENT') {
        if (fields['kind'] !== 'REPLACE_PROGRAM' ||
            (nestedMode !== '' && outerMode !== '' && nestedMode !== outerMode)) { return false }
        const appId = stringField(fields['appId'])
        const targetAppId = fields['targetAppId']
        const nestedKey = stringField(options['persistKey'])
        const outerKey = stringField(fields['persistKey'])
        if ((targetAppId !== undefined && targetAppId !== appId) ||
            (nestedKey !== '' && nestedKey !== appId) || (outerKey !== '' && outerKey !== appId) ||
            !this.dispatchWriter(appId, nestedKey || outerKey || appId)) { return false }
      }
    }
    return this.send(message)
  }

  private dispatchWriter(appId: string, persistKey: string): boolean {
    return this.fixtureOwner !== 0 && appId === persistKey &&
      fixtureWriters.dispatch(appId, this.fixtureOwner, this.workerEpochValue)
  }

  slot(): number { return this.slotIdValue }
  epoch(): number { return this.workerEpochValue }
  state(): WorkerSlotState { return this.slotState }
  isReady(): boolean { return this.slotState === 'READY' }
  isStuck(): boolean { return this.stuckFlag }

  /**
   * Actor registry hook (§5.1): an empty READY slot is terminated after idleWorkerTtlMs; a slot with actors is
   * never terminated by that timer.
   */
  setActorCount(count: number): void {
    if (!Number.isSafeInteger(count) || count < 0) { throw new Error('WORKER_SLOT_CONFIG') }
    this.actorCount = count
    if (count === 0 && this.slotState === 'READY') { this.armIdleTimer() }
    else { this.clearIdleTimer() }
  }

  allErrorCount(): number { return this.allErrors }

  private bind(target: worker.ThreadWorker, slotId: number, epoch: number): void {
    target.onmessage = (event): void => { this.acceptMessage(slotId, epoch, event.data as Object) }
    target.onmessageerror = (): void => { this.acceptMessageError(slotId, epoch) }
    target.onerror = (event): void => { this.acceptError(slotId, epoch, event) }
    target.onAllErrors = (event): void => { this.acceptAllErrors(slotId, epoch, event) }
    target.onexit = (code: number): void => { this.acceptExit(slotId, epoch, code) }
  }

  private current(slotId: number, epoch: number): boolean {
    return slotId === this.slotIdValue && epoch === this.workerEpochValue
  }

  private acceptMessage(slotId: number, epoch: number, message: Object): void {
    if (!this.current(slotId, epoch) ||
        this.slotState === 'FAULTED' || this.slotState === 'TERMINATING' || this.slotState === 'TERMINATED') {
      return
    }
    let type = messageType(message)
    if (type === 'HELLO') { this.acceptHello(epoch, message); return }
    if (type === 'READY_WORKER') { this.acceptReady(epoch, message); return }
    if (type === 'WORKER_MESSAGE_ERROR') { this.acceptMessageError(slotId, epoch); return }
    if (this.slotState === 'READY' || (this.slotState === 'DRAINING' && type === 'STOPPED')) {
      this.notify((): void => { this.callbacks.onMessage?.(message, slotId, epoch) })
    }
  }

  private acceptHello(epoch: number, message: Object): void {
    if (this.slotState !== 'STARTING' || this.initSent || epoch !== this.workerEpochValue) { return }
    if (numberField(message, 'protocol') !== PROTOCOL_VERSION) {
      this.fault(epoch, 'PROTOCOL_MISMATCH')
      return
    }
    this.initSent = true
    let init: WorkerInit = {
      type: 'INIT', slotId: this.slotIdValue, workerEpoch: epoch, baseDir: this.baseDir,
      policy: this.policy, sharedImmutable: false, testMode: this.testMode
    }
    if (!this.send(init)) { this.fault(epoch, 'HOST_WORKER_POST_FAILED') }
  }

  private acceptReady(epoch: number, message: Object): void {
    if (this.slotState !== 'STARTING' || !this.initSent || epoch !== this.workerEpochValue) { return }
    if (numberField(message, 'protocol') !== PROTOCOL_VERSION) {
      this.fault(epoch, 'PROTOCOL_MISMATCH')
      return
    }
    this.clearStartTimer()
    this.slotState = 'READY'
    this.settleStart(true, '')
    if (this.actorCount === 0) { this.armIdleTimer() }
    this.notify((): void => { this.callbacks.onReady?.(this.slotIdValue, epoch) })
  }

  private acceptMessageError(slotId: number, epoch: number): void {
    if (!this.current(slotId, epoch) || this.terminal()) { return }
    this.fault(epoch, 'HOST_WORKER_MESSAGE_ERROR')
  }

  private acceptError(slotId: number, epoch: number, event: ErrorEvent): void {
    if (!this.current(slotId, epoch) || this.terminal()) { return }
    this.fault(epoch, 'HOST_WORKER_ERROR', event)
  }

  private acceptAllErrors(slotId: number, epoch: number, event: ErrorEvent): void {
    if (!this.current(slotId, epoch) || this.terminal()) { return }
    this.allErrors += 1
    // No VM turn is running yet, so every lifecycle error is outside a turn: fault (§13.1). Turn-awareness
    // joins the drain loop with the actor registry.
    this.fault(epoch, 'HOST_WORKER_LIFECYCLE_ERROR', event)
  }

  private acceptExit(slotId: number, epoch: number, code: number): void {
    if (!this.current(slotId, epoch) || this.slotState === 'TERMINATED') { return }
    this.clearTimers()
    this.slotState = 'TERMINATED'
    this.worker = null
    if (this.fixtureOwner !== 0) { fixtureWriters.onNativeExit(this.fixtureOwner, epoch) }
    this.failStart('HOST_WORKER_EXIT')
    this.notify((): void => { this.callbacks.onTerminated?.(code, slotId, epoch) })
  }

  private fault(epoch: number, reason: string, event?: ErrorEvent): void {
    if (epoch !== this.workerEpochValue || this.terminal()) { return }
    this.slotState = 'FAULTED'
    this.logFault(reason, event)
    this.failStart(reason)
    this.enterTerminating(epoch, reason)
    this.notify((): void => { this.callbacks.onFault?.(reason, this.slotIdValue, epoch) })
  }

  private logFault(reason: string, event?: ErrorEvent): void {
    try {
      let location = ''
      if (event !== undefined && event !== null) {
        if (typeof event.filename === 'string') {
          let path = event.filename.split(/[?#]/, 1)[0]
          let basename = path.slice(Math.max(path.lastIndexOf('/'), path.lastIndexOf('\\')) + 1)
          if (basename.length > 0 && basename.length <= 160 && !/[^A-Za-z0-9._-]/.test(basename) &&
              basename !== '.' && basename !== '..') {
            location += ' file=' + basename
          }
        }
        if (Number.isSafeInteger(event.lineno) && event.lineno > 0) {
          location += ' line=' + event.lineno
          if (Number.isSafeInteger(event.colno) && event.colno > 0) { location += ' column=' + event.colno }
        }
      }
      console.error('VERA-WORKER ' + reason + ' slotId=' + this.slotIdValue +
        ' workerEpoch=' + this.workerEpochValue + location)
    } catch (_) { }
  }

  private enterTerminating(epoch: number, reason?: string): void {
    if (epoch !== this.workerEpochValue) { return }
    this.clearStartTimer()
    this.clearGracefulTimer()
    this.clearIdleTimer()
    this.slotState = 'TERMINATING'
    this.armForceTimer(epoch)
    let target = this.worker
    this.worker = null
    this.notify((): void => { this.callbacks.onTerminating?.(this.slotIdValue, epoch, reason) })
    if (target !== null) {
      try { target.terminate() } catch (_) { }
    }
  }

  private notify(observer: () => void): void {
    try { observer() } catch (_) { console.error('WorkerSlot observer failed') }
  }

  private terminal(): boolean {
    return this.slotState === 'FAULTED' || this.slotState === 'TERMINATING' || this.slotState === 'TERMINATED'
  }

  private send(message: Object): boolean {
    let target = this.worker
    if (target === null) { return false }
    try {
      target.postMessage(message)
      return true
    } catch (_) {
      return false
    }
  }

  private armStartTimer(epoch: number): void {
    this.clearStartTimer()
    this.startTimer = setTimeout((): void => {
      this.startTimer = -1
      if (epoch === this.workerEpochValue && this.slotState === 'STARTING') {
        this.fault(epoch, 'HOST_WORKER_START_TIMEOUT')
      }
    }, this.slotStartTimeoutMs)
  }

  private armGracefulTimer(): void {
    this.clearGracefulTimer()
    let epoch = this.workerEpochValue
    this.gracefulTimer = setTimeout((): void => {
      this.gracefulTimer = -1
      if (epoch === this.workerEpochValue && this.slotState === 'DRAINING') {
        this.failStart('HOST_WORKER_TERMINATE_TIMEOUT')
        this.enterTerminating(epoch)
      }
    }, this.gracefulTerminateTimeoutMs)
  }

  private armIdleTimer(): void {
    this.clearIdleTimer()
    let epoch = this.workerEpochValue
    this.idleTimer = setTimeout((): void => {
      this.idleTimer = -1
      if (epoch === this.workerEpochValue && this.actorCount === 0 && this.slotState === 'READY') {
        this.terminate()
      }
    }, this.idleWorkerTtlMs)
  }

  private armForceTimer(epoch: number): void {
    this.clearForceTimer()
    this.forceTimer = setTimeout((): void => {
      this.forceTimer = -1
      if (epoch === this.workerEpochValue && this.slotState === 'TERMINATING') {
        this.stuckFlag = true
        this.logFault('HOST_WORKER_STUCK')
        this.notify((): void => { this.callbacks.onStuck?.(this.slotIdValue, epoch) })
      }
    }, this.forceTerminateTimeoutMs)
  }

  private clearStartTimer(): void {
    if (this.startTimer >= 0) { clearTimeout(this.startTimer); this.startTimer = -1 }
  }

  private clearGracefulTimer(): void {
    if (this.gracefulTimer >= 0) { clearTimeout(this.gracefulTimer); this.gracefulTimer = -1 }
  }

  private clearIdleTimer(): void {
    if (this.idleTimer >= 0) { clearTimeout(this.idleTimer); this.idleTimer = -1 }
  }

  private clearForceTimer(): void {
    if (this.forceTimer >= 0) { clearTimeout(this.forceTimer); this.forceTimer = -1 }
  }

  private clearTimers(): void {
    this.clearStartTimer()
    this.clearGracefulTimer()
    this.clearForceTimer()
    this.clearIdleTimer()
  }

  private settleStart(ready: boolean, reason: string): void {
    let resolve = this.startResolve
    let reject = this.startReject
    this.startResolve = null
    this.startReject = null
    if (ready) {
      if (resolve !== null) { resolve() }
    } else if (reject !== null) {
      reject(new Error(reason))
    }
  }

  private failStart(reason: string): void {
    this.settleStart(false, reason)
  }
}
