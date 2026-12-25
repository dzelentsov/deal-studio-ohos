import { MAX_ACTORS_PER_WORKER, FRAME_OVERSIZE_WARNING_MS, PROTOCOL_VERSION } from '../HostPolicy'
import type { HostPolicy } from '../HostPolicy'
import type { AcquireOptions, DrawRequest, InputPayload, ProgramRef, RuntimeMode, UiFrame, WorkerActorError,
  WorkerActorReady, WorkerConsumed, WorkerHello, WorkerInit, WorkerInput, WorkerMessageError,
  WorkerReady, WorkerSpawn, WorkerSpawnFailed, WorkerStopped, WorkerTestEcho,
  WorkerTestStuck } from '../shared/Messages'
import type { HostEffect } from '../../vera/VeraUi'
import type { ProjectStateRecoveryOwner } from '../../vera/ProjectStateMigration'
import { RealActorEnv } from '../shared/ActorEnv'
import type { ActorHooks, ActorPorts, ActorVersion, TickerDue, TickerFiring } from '../shared/ActorPorts'
import type { ProjectRuntimeFlags } from '../shared/StateServices'
import { AppActor, AppActorTurnError } from '../AppActor'
import type { RuntimeValue } from '../../vera/VeraInterpreter'
import { VeraBooleanValue, VeraNumberValue, VeraStringValue } from '../../vera/VeraInterpreter'
import { pointerValue } from '../../vera/VeraGfx'
import { sceneEventValue } from '../../vera/VeraScene'
import { FrameBuilder, FrameBuildHooks } from '../shared/FrameBuilder'
import { encodeWorkerFrame, frameFits, mergeFrameGfx } from '../shared/FrameCodec'
import type { FrameEnvelope } from '../shared/FrameCodec'
import { chain } from '../shared/HostTurnResult'
import { ActorMailbox } from '../shared/ActorMailbox'
import { WorkerStateServices } from './WorkerStateServices'

/** The part of ThreadWorkerGlobalScope this runtime needs; WorkerEntry passes the real port. */
export interface WorkerRuntimePort {
  postMessage(message: Object): void
  postFrame(frame: FrameEnvelope): void
}

function messageType(message: Object): string {
  if (message === null || typeof message !== 'object') { return '' }
  let value = (message as Record<string, Object>)['type']
  return typeof value === 'string' ? value as string : ''
}

function field(message: Object, key: string): Object | undefined {
  return (message as Record<string, Object>)[key]
}

function numberField(message: Object, key: string): number {
  let value = field(message, key)
  return typeof value === 'number' ? value as number : Number.NaN
}

function booleanField(message: Object, key: string): boolean {
  return field(message, key) === true
}

function stringField(message: Object, key: string): string {
  let value = field(message, key)
  return typeof value === 'string' ? value as string : ''
}

function validPolicy(policy: HostPolicy | null | undefined): boolean {
  return policy !== null && policy !== undefined &&
    Number.isSafeInteger(policy.maxMessageBytes) && policy.maxMessageBytes > 0 &&
    Number.isSafeInteger(policy.slowTickerThresholdMs) && policy.slowTickerThresholdMs > 0
}

function validMode(mode: string): boolean {
  return mode === 'PREVIEW' || mode === 'LIVE_EPHEMERAL' || mode === 'LIVE_PERSISTENT'
}

function validProgram(program: Object | undefined): boolean {
  if (program === null || program === undefined || typeof program !== 'object') { return false }
  let raw = program as Record<string, Object>
  return typeof raw['vbc2'] === 'string' && (raw['vbc2'] as string).length > 0 &&
    typeof raw['stamp'] === 'string' && typeof raw['programHash'] === 'string' &&
    /^sha256:[0-9a-f]{64}$/.test(raw['programHash'] as string)
}

function validFlags(flags: Object | undefined): boolean {
  if (flags === null || flags === undefined || typeof flags !== 'object') { return false }
  let raw = flags as Record<string, Object>
  return typeof raw['vmJournal'] === 'boolean' && raw['journalMode'] === 'JOURNAL'
}

export class FrameOutbox {
  private readonly maxBytes: number
  private readonly send: (frame: FrameEnvelope) => void
  private pending: FrameEnvelope | null = null
  private inFlight: number = 0
  private lastSequence: number = 0

  constructor(maxBytes: number, send: (frame: FrameEnvelope) => void) {
    this.maxBytes = maxBytes
    this.send = send
  }

  lastAccepted(): number { return this.lastSequence }

  reset(): void {
    this.pending = null
    this.inFlight = 0
    this.lastSequence = 0
  }

  emit(frame: FrameEnvelope): boolean {
    if (!frameFits(frame, this.maxBytes)) { return false }
    let previous = this.pending
    if (previous !== null) {
      let payload = frame.payload
      let scenes = frame.scenes
      let gfx = frame.gfx
      if (payload === '') { frame.payload = previous.payload }
      if (scenes === '') { frame.scenes = previous.scenes }
      frame.gfx = mergeFrameGfx(previous.gfx, gfx)
      if (!frameFits(frame, this.maxBytes)) {
        // A draw-only frame must not take the place of a pending view.
        if (payload === '') { return false }
        frame.payload = payload
        frame.scenes = scenes
        frame.gfx = gfx
      }
      frame.reveal = previous.reveal || frame.reveal
      frame.appliedSeq = Math.max(previous.appliedSeq, frame.appliedSeq)
      frame.stateRevision = Math.max(previous.stateRevision, frame.stateRevision)
    }
    frame.frameSeq = ++this.lastSequence
    if (this.inFlight !== 0) { this.pending = frame }
    else { this.sendNext(frame) }
    return true
  }

  acknowledge(sequence: number): void {
    if (this.inFlight === 0 || sequence !== this.inFlight) { return }
    this.inFlight = 0
    let pending = this.pending
    this.pending = null
    if (pending !== null) { this.sendNext(pending) }
  }

  private sendNext(frame: FrameEnvelope): void {
    this.inFlight = frame.frameSeq
    this.send(frame)
  }
}

class WorkerMailboxInput {
  readonly firstAdmission: number
  input: WorkerInput

  constructor(firstAdmission: number, input: WorkerInput) {
    this.firstAdmission = firstAdmission
    this.input = input
  }
}

function validInput(message: Object): boolean {
  let raw = message as Record<string, Object>
  return typeof raw['appId'] === 'string' && (raw['appId'] as string).length > 0 &&
    Number.isSafeInteger(numberField(message, 'vmGeneration')) && numberField(message, 'vmGeneration') >= 1 &&
    typeof raw['leaseId'] === 'string' &&
    Number.isSafeInteger(numberField(message, 'orderingSegment')) && numberField(message, 'orderingSegment') >= 0 &&
    Number.isSafeInteger(numberField(message, 'inputSeq')) && numberField(message, 'inputSeq') >= 0 &&
    typeof raw['kind'] === 'string' && (raw['kind'] as string).length > 0 &&
    typeof raw['action'] === 'string' &&
    raw['payload'] !== null && typeof raw['payload'] === 'object' &&
    typeof raw['persist'] === 'boolean' && Array.isArray(raw['draws'])
}

/**
 * One actor inside the Worker. Step 4 runs ephemeral actors over plain postMessage: SPAWN initializes, INPUT
 * goes through one turn per drain pass in UI channel order, CONSUMED follows each pass, and QUIESCE answers
 * STOPPED after the mailbox drains. Tickers, effects, barriers and Worker-side state land in later steps.
 */
class WorkerActorSession {
  private readonly port: WorkerRuntimePort
  private readonly appId: string
  private readonly spawnId: string
  private readonly program: ProgramRef
  private readonly options: AcquireOptions
  private readonly flags: ProjectRuntimeFlags
  private readonly failed: () => void
  private mode: RuntimeMode
  private vmGeneration: number
  private actor: AppActor | null = null
  private readonly mailbox: ActorMailbox<WorkerMailboxInput> = new ActorMailbox<WorkerMailboxInput>()
  private drainTimer: number = -1
  private ready: boolean = false
  private running: boolean = false
  private disposed: boolean = false
  private faulted: boolean = false
  private quiesceRequested: boolean = false
  private quiesceSent: boolean = false
  private appliedSeq: number = 0
  private readonly outbox: FrameOutbox
  private readonly measureFrames: boolean
  private currentDraws: DrawRequest[] = []
  private turnStartedAt: number = 0
  private firstFrameSeq: number = 0
  private inputReported: boolean = false
  private inputFramed: boolean = false
  private lastOversizeAt: number = -Infinity
  private startupFrameError: string = ''
  private readonly env: RealActorEnv = new RealActorEnv()
  private inputReceived: number = 0
  private inputConsumed: number = 0
  private consumedDirty: boolean = false
  private currentAdmission: number = 0
  private currentInputSeq: number = 0

  constructor(port: WorkerRuntimePort, spawn: WorkerSpawn, maxFrameBytes: number, measureFrames: boolean,
      failed: () => void) {
    this.port = port
    this.measureFrames = measureFrames
    this.outbox = new FrameOutbox(maxFrameBytes, (frame: FrameEnvelope): void => {
      if (this.measureFrames && frame.timing !== '') {
        let split = frame.timing.lastIndexOf(',')
        frame.timing = frame.timing.slice(0, split) + ',' + Date.now().toString() + frame.timing.slice(split)
      }
      try { this.port.postFrame(frame) } catch (_) {
        let fault: WorkerMessageError = { type: 'WORKER_MESSAGE_ERROR' }
        this.port.postMessage(fault)
      }
    })
    this.failed = failed
    this.appId = spawn.appId
    this.spawnId = spawn.spawnId
    this.program = { vbc2: spawn.program.vbc2, stamp: spawn.program.stamp, programHash: spawn.program.programHash }
    this.mode = spawn.mode
    this.vmGeneration = spawn.vmGenerationHint
    this.flags = { vmJournal: spawn.flags.vmJournal, journalMode: 'JOURNAL' }
    this.options = { mode: spawn.mode, persistKey: spawn.persistKey, seedState: spawn.seedState }
  }

  start(): void {
    let hooks: ActorHooks = {
      identity: (): string => this.appId,
      generation: (): number => this.vmGeneration,
      recoveryOwner: (_owner: ProjectStateRecoveryOwner | null): void => {}
    }
    let ports: ActorPorts = {
      requestFrame: (reveal: boolean, version?: ActorVersion): void | Promise<void> =>
        this.requestFrame(reveal, version),
      emitVersion: (version: ActorVersion): void => {
        if (version.vmGeneration !== this.vmGeneration) {
          this.vmGeneration = version.vmGeneration
          this.outbox.reset()
          this.firstFrameSeq = 0
        }
      },
      // Until Step 6 carries EFFECT_REQUEST, fail visibly instead of dropping (§11.1).
      emitEffects: (effects: HostEffect[], _version?: ActorVersion): void => {
        if (effects.length > 0) { this.report('host', 'HOST_EFFECT_UNSUPPORTED', false, false) }
      },
      emitError: (kind: string, message: string, rejectsTurn?: boolean): void => {
        if (!this.running || rejectsTurn !== true) { this.report(kind, message, false) }
      },
      emitStateSnapshot: (_encoded: string, _version?: ActorVersion): void => {},
      emitDurable: (): void => {},
      emitSaved: (_projectId: string): void => {},
      enqueueTickerFiring: (_firing: TickerFiring): void => {},
      emitTickerDue: (_due: TickerDue): void => {}
    }
    this.actor = new AppActor(ports, hooks, this, new WorkerStateServices(this.flags), this.env)
    this.actor.initialize(this.program, this.options, false).then((): void => {
      if (this.disposed) { return }
      if (this.firstFrameSeq === 0) {
        this.failSpawn('host', this.startupFrameError || 'HOST_FRAME_UNAVAILABLE')
        return
      }
      this.ready = true
      let ready: WorkerActorReady = { type: 'READY', appId: this.appId, spawnId: this.spawnId,
        vmGeneration: this.vmGeneration, firstFrameSeq: this.firstFrameSeq }
      this.port.postMessage(ready)
      this.scheduleDrain()
    }, (error: Error): void => {
      if (this.disposed) { return }
      this.failSpawn(error instanceof AppActorTurnError ? error.kind : 'init', error.message)
    })
  }

  private failSpawn(kind: string, message: string): void {
    this.destroy()
    this.failed()
    let failed: WorkerSpawnFailed = { type: 'SPAWN_FAILED', appId: this.appId, spawnId: this.spawnId, kind, message }
    this.port.postMessage(failed)
  }

  acknowledge(message: Object): void {
    if (!this.disposed && stringField(message, 'spawnId') === this.spawnId &&
        numberField(message, 'vmGeneration') === this.vmGeneration) {
      this.outbox.acknowledge(numberField(message, 'frameSeq'))
    }
  }

  enqueue(input: WorkerInput): void {
    if (this.disposed || this.quiesceRequested) { return }
    let admission = ++this.inputReceived
    if (input.kind === 'SURFACE_MOVE') {
      let pending = this.mailbox.findInTail(
        (entry: WorkerMailboxInput): boolean => entry.input.kind === 'SURFACE_MOVE' &&
          entry.input.orderingSegment === input.orderingSegment,
        (entry: WorkerMailboxInput): boolean => entry.input.vmGeneration === input.vmGeneration &&
          entry.input.leaseId === input.leaseId && entry.input.action === input.action &&
          entry.input.payload.id === input.payload.id)
      if (pending !== undefined) {
        pending.input = input
        this.inputConsumed++
        this.consumedDirty = true
        this.scheduleDrain()
        return
      }
    }
    this.mailbox.push(new WorkerMailboxInput(admission, input))
    this.scheduleDrain()
  }

  matchesLifecycle(message: Object): boolean {
    let generation = numberField(message, 'vmGeneration')
    return stringField(message, 'spawnId') === this.spawnId &&
      Number.isSafeInteger(generation) && generation === this.vmGeneration
  }

  quiesce(): void {
    if (this.disposed || this.quiesceRequested) { return }
    this.quiesceRequested = true
    this.actor?.tickers.stop()
    this.scheduleDrain()
  }

  destroy(): void {
    if (this.disposed) { return }
    this.disposed = true
    if (this.drainTimer !== -1) { clearTimeout(this.drainTimer); this.drainTimer = -1 }
    this.mailbox.clear()
    this.outbox.reset()
    let actor = this.actor
    this.actor = null
    if (actor !== null) { actor.dispose().catch((): void => {}) }
  }

  private scheduleDrain(): void {
    if (this.disposed || !this.ready || this.drainTimer !== -1) { return }
    this.drainTimer = setTimeout((): void => {
      this.drainTimer = -1
      this.drain()
    }, 0)
  }

  private drain(): void {
    if (this.disposed) { return }
    if (this.running) { this.sendConsumed(); return }
    if (this.mailbox.length === 0) {
      this.sendConsumed()
      if (this.quiesceRequested) { this.finishQuiesce() }
      return
    }
    let entry = this.mailbox.shift()!
    let input = entry.input
    this.running = true
    this.currentAdmission = entry.firstAdmission
    this.currentInputSeq = input.inputSeq
    this.currentDraws = input.draws
    this.turnStartedAt = this.measureFrames ? Date.now() : 0
    this.inputReported = false
    this.inputFramed = false
    this.runTurn(input).then((): void => {
      if (!this.disposed && input.vmGeneration === this.vmGeneration && input.inputSeq > 0 &&
          !this.inputFramed && !this.inputReported) {
        this.publishCompletion()
      }
      this.afterTurn()
    }, (error: Error): void => {
      this.reportTurn(error)
      this.afterTurn()
    })
  }

  private async runTurn(input: WorkerInput): Promise<void> {
    if (this.actor === null || this.disposed) { return }
    if (this.faulted) { throw new AppActorTurnError('ACTOR_NOT_READY', 'handler') }
    if (input.vmGeneration !== this.vmGeneration) { return }
    let value = this.payload(input.payload)
    if (input.kind === 'SURFACE_MOVE') {
      await this.actor.move(input.action, value)
    } else {
      await this.actor.dispatch(input.action, value, input.persist, input.kind, input.skipIfSame === true)
    }
    this.advanceAppliedSeq()
  }

  private advanceAppliedSeq(): void {
    if (this.currentInputSeq > this.appliedSeq) { this.appliedSeq = this.currentInputSeq }
  }

  private afterTurn(): void {
    this.running = false
    this.currentAdmission = 0
    this.currentInputSeq = 0
    this.currentDraws = []
    this.turnStartedAt = 0
    if (this.disposed) { return }
    this.inputConsumed++
    this.consumedDirty = true
    this.sendConsumed()
    this.scheduleDrain()
  }

  private sendConsumed(): void {
    if (!this.consumedDirty) { return }
    this.consumedDirty = false
    let firstPending = this.running ? this.currentAdmission :
      (this.mailbox.peek()?.firstAdmission ?? this.inputReceived + 1)
    let consumed: WorkerConsumed = { type: 'CONSUMED', appId: this.appId,
      input: this.inputConsumed, critical: 0, inputCompleted: firstPending - 1 }
    this.port.postMessage(consumed)
  }

  private finishQuiesce(): void {
    if (this.quiesceSent) { return }
    this.quiesceSent = true
    let stopped: WorkerStopped = { type: 'STOPPED', appId: this.appId, spawnId: this.spawnId,
      vmGeneration: this.vmGeneration }
    let actor = this.actor
    if (actor === null) { this.port.postMessage(stopped); return }
    actor.quiesce().then((): void => {
      if (!this.disposed) { this.port.postMessage(stopped) }
    }, (error: Error): void => {
      if (this.disposed) { return }
      this.report('state', error.message, false)
      this.port.postMessage(stopped)
    })
  }

  private reportTurn(error: Error): void {
    if (this.disposed) { return }
    let kind = error instanceof AppActorTurnError ? error.kind : 'host'
    let fatal = !this.faulted && this.actor?.faulted() === true
    if (fatal) { this.faulted = true }
    this.report(kind, error.message, fatal)
  }

  private report(kind: string, message: string, fatal: boolean, correlate: boolean = true): void {
    let error: WorkerActorError = { type: 'ERROR', appId: this.appId, spawnId: this.spawnId,
      vmGeneration: this.vmGeneration, afterFrameSeq: this.outbox.lastAccepted(), kind, message,
      appliedSeq: this.appliedSeq, stopEpoch: 0, fatal }
    if (correlate && this.currentInputSeq > 0) {
      error.inputSeq = this.currentInputSeq
      this.inputReported = true
    }
    this.port.postMessage(error)
  }

  /** An unchanged or oversized turn must still tell the UI that its input completed. */
  private publishCompletion(): void {
    let frame: UiFrame = { appId: this.appId, vmGeneration: this.vmGeneration, frameSeq: 0,
      appliedSeq: this.appliedSeq, reveal: false, view: null, gfx: [], timing: [],
      runtimeMode: this.mode, stateRevision: 0 }
    this.publishFrame(frame)
  }

  private publishFrame(frame: UiFrame): void {
    let encodeAt = this.measureFrames ? Date.now() : 0
    let wire = encodeWorkerFrame(frame, this.spawnId)
    if (this.measureFrames && frame.timing.length > 0) {
      wire.timing += ',' + (Date.now() - encodeAt).toString()
    }
    if (!this.outbox.emit(wire)) {
      this.startupFrameError = 'HOST_FRAME_TOO_LARGE'
      let now = this.env.now()
      if (now - this.lastOversizeAt >= FRAME_OVERSIZE_WARNING_MS) {
        this.lastOversizeAt = now
        this.report('host', 'HOST_FRAME_TOO_LARGE', false, false)
      }
      return
    }
    this.inputFramed = true
    if (this.firstFrameSeq === 0) { this.firstFrameSeq = this.outbox.lastAccepted() }
  }

  private requestFrame(reveal: boolean, version?: ActorVersion): void | Promise<void> {
    let actor = this.actor
    if (this.disposed || actor === null) { return }
    this.advanceAppliedSeq()
    let target: AppActor = actor
    let alive = (): boolean => !this.disposed && this.actor === target
    let builder = new FrameBuilder(new FrameBuildHooks((): string => '', alive, alive, alive,
      (_nodeId: number, _result: 'OK' | 'ERROR'): void => {}))
    let measured = this.turnStartedAt > 0
    let drawAt = measured ? Date.now() : 0
    return chain(builder.draws(target, this.currentDraws), (gfx): void | Promise<void> => {
      let viewAt = measured ? Date.now() : 0
      return chain(builder.view(target), (root): void | Promise<void> => chain(builder.content(target, root, gfx),
        (content): void => {
          if (!alive()) { return }
          let generation = version === undefined ? this.vmGeneration : version.vmGeneration
          let mode = version === undefined ? this.mode : version.mode
          let revision = version === undefined ? 0 : version.stateRevision
          if (generation !== this.vmGeneration) { return }
          let timing: number[] = measured ? [drawAt - this.turnStartedAt, viewAt - drawAt,
            Date.now() - viewAt, this.turnStartedAt] : []
          let frame: UiFrame = { appId: this.appId, vmGeneration: generation, frameSeq: 0,
            appliedSeq: this.appliedSeq, reveal, view: content.view, gfx: content.gfx, timing,
            runtimeMode: mode, stateRevision: revision,
            scenes: content.view === null ? undefined : content.scenes }
          this.publishFrame(frame)
        }))
    })
  }

  private payload(payload: InputPayload): RuntimeValue {
    switch (payload.kind) {
      case 'NUMBER': return new VeraNumberValue(payload.num)
      case 'STRING': return new VeraStringValue(payload.str)
      case 'BOOLEAN': return new VeraBooleanValue(payload.bool)
      case 'POINTER': return pointerValue(payload.phase, payload.id, payload.x, payload.y)
      case 'SCENE': {
        let scene = payload.scene
        if (scene === undefined) { return new VeraNumberValue(0) }
        return sceneEventValue(scene.kind, scene.body, scene.other, scene.x, scene.y, scene.z,
          scene.speed, scene.bodies, scene.values, scene.dir === undefined ? [0, 0, 0] : scene.dir)
      }
      default: return new VeraNumberValue(0)
    }
  }
}

/**
 * Worker-thread side of the slot handshake (§5.2) and the actor registry of §8.1. Step 4 supports one ephemeral
 * actor over plain postMessage; the drain is round-robin-shaped but currently holds a single entry.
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
  private readonly actors: Map<string, WorkerActorSession> = new Map<string, WorkerActorSession>()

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
    if (!this.ready) { return }
    if (type === 'SPAWN') { this.spawn(message); return }
    if (type === 'INPUT') { this.input(message); return }
    if (type === 'FRAME_ACK') {
      this.actors.get(stringField(message, 'appId'))?.acknowledge(message)
      return
    }
    if (type === 'QUIESCE' || type === 'DESTROY') { this.receiveLifecycle(type, message); return }
    if (!this.testMode) { return }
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

  private spawn(message: Object): void {
    let appId = stringField(message, 'appId')
    let spawnId = stringField(message, 'spawnId')
    let mode = stringField(message, 'mode')
    let hint = numberField(message, 'vmGenerationHint')
    let program = field(message, 'program')
    let flags = field(message, 'flags')
    if (appId.length === 0 || spawnId.length === 0 || !validMode(mode) ||
        !Number.isSafeInteger(hint) || hint < 1 || !validProgram(program) || !validFlags(flags)) {
      this.spawnFailed(appId, spawnId, 'host', 'HOST_SPAWN_INVALID')
      return
    }
    if (mode === 'LIVE_PERSISTENT') {
      this.spawnFailed(appId, spawnId, 'host', 'HOST_MODE_NOT_ALLOWED')
      return
    }
    if (this.actors.has(appId) || this.actors.size >= MAX_ACTORS_PER_WORKER) {
      this.spawnFailed(appId, spawnId, 'host', this.actors.has(appId) ? 'APP_ID_CONFLICT' : 'HOST_WORKER_BUSY')
      return
    }
    let programRef = program as Record<string, Object>
    let flagValues = flags as Record<string, Object>
    let spawn: WorkerSpawn = {
      type: 'SPAWN', appId, spawnId, vmGenerationHint: hint, mode: mode as RuntimeMode,
      program: { vbc2: programRef['vbc2'] as string, stamp: programRef['stamp'] as string,
        programHash: programRef['programHash'] as string },
      persistKey: stringField(message, 'persistKey'), seedState: stringField(message, 'seedState'),
      flags: { vmJournal: flagValues['vmJournal'] as boolean, journalMode: 'JOURNAL' }
    }
    let session = new WorkerActorSession(this.port, spawn, this.policy!.maxMessageBytes, this.testMode,
      (): void => { this.actors.delete(appId) })
    this.actors.set(appId, session)
    session.start()
  }

  private spawnFailed(appId: string, spawnId: string, kind: string, message: string): void {
    let failed: WorkerSpawnFailed = { type: 'SPAWN_FAILED', appId, spawnId, kind, message }
    this.port.postMessage(failed)
  }

  private input(message: Object): void {
    if (!validInput(message)) { return }
    let raw = message as Record<string, Object>
    let input: WorkerInput = {
      type: 'INPUT', appId: raw['appId'] as string, vmGeneration: raw['vmGeneration'] as number,
      leaseId: raw['leaseId'] as string, orderingSegment: raw['orderingSegment'] as number,
      inputSeq: raw['inputSeq'] as number,
      kind: raw['kind'] as string, action: raw['action'] as string,
      payload: raw['payload'] as InputPayload, persist: raw['persist'] as boolean,
      draws: raw['draws'] as DrawRequest[]
    }
    if (typeof raw['skipIfSame'] === 'boolean') { input.skipIfSame = raw['skipIfSame'] as boolean }
    let session = this.actors.get(input.appId)
    if (session === undefined) { return }
    session.enqueue(input)
  }

  private receiveLifecycle(type: string, message: Object): void {
    let appId = stringField(message, 'appId')
    let session = this.actors.get(appId)
    if (session === undefined || !session.matchesLifecycle(message)) { return }
    if (type === 'QUIESCE') {
      session.quiesce()
    } else {
      session.destroy()
      this.actors.delete(appId)
    }
  }

  private echo(message: Object): void {
    let id = numberField(message, 'id')
    let payload = field(message, 'payload')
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
    let policy = field(message, 'policy') as HostPolicy
    if (!Number.isSafeInteger(slotId) || slotId < 0 ||
        !Number.isSafeInteger(workerEpoch) || workerEpoch < 0 ||
        typeof field(message, 'baseDir') !== 'string' ||
        typeof field(message, 'sharedImmutable') !== 'boolean' ||
        typeof field(message, 'testMode') !== 'boolean' ||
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
  actorCount(): number { return this.actors.size }
}
