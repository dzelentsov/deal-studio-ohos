import { PROTOCOL_VERSION } from '../HostPolicy'
import type { HostPolicy } from '../HostPolicy'
import type { WorkerHello, WorkerInit, WorkerMessageError, WorkerReady, WorkerTestEcho, WorkerTestStuck }
  from '../shared/Messages'
import { RealActorEnv } from '../shared/ActorEnv'

/** The part of ThreadWorkerGlobalScope this runtime needs; WorkerEntry passes the real port. */
export interface WorkerRuntimePort {
  postMessage(message: Object): void
}

function messageType(message: Object): string {
  if (message === null || typeof message !== 'object') { return '' }
  let value = (message as Record<string, Object>)['type']
  return typeof value === 'string' ? value as string : ''
}

function numberField(message: Object, key: string): number {
  let value = (message as Record<string, Object>)[key]
  return typeof value === 'number' ? value as number : Number.NaN
}

function booleanField(message: Object, key: string): boolean {
  return (message as Record<string, Object>)[key] === true
}

function stringField(message: Object, key: string): string {
  let value = (message as Record<string, Object>)[key]
  return typeof value === 'string' ? value as string : ''
}

function validPolicy(policy: HostPolicy | null | undefined): boolean {
  return policy !== null && policy !== undefined &&
    Number.isSafeInteger(policy.maxMessageBytes) && policy.maxMessageBytes > 0 &&
    Number.isSafeInteger(policy.slowTickerThresholdMs) && policy.slowTickerThresholdMs > 0
}

/**
 * Worker-thread side of the slot handshake (§5.2). It owns no actors yet: once INIT arrives it keeps the slot
 * identity, the StateIo base directory, the Host Policy and the real ActorEnv for the actor registry that follows.
 * WorkerEntry installs the port and calls start(); nothing else in the Worker exports a declaration.
 */
export class WorkerRuntime {
  private readonly port: WorkerRuntimePort
  private slotId: number = -1
  private workerEpoch: number = -1
  private baseDir: string = ''
  private policy: HostPolicy | null = null
  private testMode: boolean = false
  private env: RealActorEnv | null = null
  private ready: boolean = false

  constructor(port: WorkerRuntimePort) {
    this.port = port
  }

  /** Worker — UI HELLO, sent once when the Worker script starts. */
  start(): void {
    let hello: WorkerHello = { type: 'HELLO', protocol: PROTOCOL_VERSION }
    this.port.postMessage(hello)
  }

  receive(message: Object): void {
    let type = messageType(message)
    if (type === 'INIT') { this.initialize(message); return }
    if (!this.ready || !this.testMode) { return }
    if (type === 'TEST_ECHO') { this.echo(message); return }
    if (type === 'TEST_STUCK') {
      let entered: WorkerTestStuck = { type: 'TEST_STUCK' }
      this.port.postMessage(entered)
      this.stuck()
    }
  }

  receiveError(): void {
    let fault: WorkerMessageError = { type: 'WORKER_MESSAGE_ERROR' }
    this.port.postMessage(fault)
  }

  private echo(message: Object): void {
    let id = numberField(message, 'id')
    let payload = (message as Record<string, Object>)['payload']
    if (!Number.isSafeInteger(id) || typeof payload !== 'string') { throw new Error('WORKER_TEST_ECHO_INVALID') }
    let reply: WorkerTestEcho = { type: 'TEST_ECHO', id, payload: payload as string }
    this.port.postMessage(reply)
  }

  /** P-1 probe: never returns to the Worker event loop, so no onexit can follow terminate(). */
  private stuck(): void {
    let spin = 0
    while (true) { spin = (spin + 1) & 0x7fffffff }
  }

  private initialize(message: Object): void {
    if (this.ready) { throw new Error('WORKER_INIT_DUPLICATE') }
    let slotId = numberField(message, 'slotId')
    let workerEpoch = numberField(message, 'workerEpoch')
    let baseDir = stringField(message, 'baseDir')
    let policy = (message as Record<string, Object>)['policy'] as HostPolicy
    if (!Number.isSafeInteger(slotId) || slotId < 0 ||
        !Number.isSafeInteger(workerEpoch) || workerEpoch < 0 ||
        typeof (message as Record<string, Object>)['baseDir'] !== 'string' ||
        typeof (message as Record<string, Object>)['sharedImmutable'] !== 'boolean' ||
        typeof (message as Record<string, Object>)['testMode'] !== 'boolean' ||
        !validPolicy(policy)) {
      throw new Error('WORKER_INIT_INVALID')
    }
    this.slotId = slotId
    this.workerEpoch = workerEpoch
    this.baseDir = baseDir
    this.policy = policy
    this.testMode = booleanField(message, 'testMode')
    this.env = new RealActorEnv()
    this.ready = true
    let ready: WorkerReady = { type: 'READY_WORKER', protocol: PROTOCOL_VERSION }
    this.port.postMessage(ready)
  }

  slot(): number { return this.slotId }
  epoch(): number { return this.workerEpoch }
  stateBaseDir(): string { return this.baseDir }
  hostPolicy(): HostPolicy | null { return this.policy }
  isTestMode(): boolean { return this.testMode }
  environment(): RealActorEnv | null { return this.env }
  isReady(): boolean { return this.ready }
}
