import type { AppActorTurnVersion } from './AppActor'
import type { AppSubscriber, DrawRequest, EffectRequest, FrameEnvelope, HostStateVersion,
  RevisionedEffectRequest, UiFrame, RuntimeMode, SceneDraw, StateSnapshotEnvelope } from './shared/Messages'
import type { VeraUiNode } from '../vera/VeraUi'
import type { WorldSpec } from '../vera/VeraScene'
import { StageTrace } from './trace/StageTrace'
import type { StageTraceAttributes } from './trace/StageTrace'
import type { WidgetEventChain } from './host/WidgetChains'
import type { ActorRecord, HostLease, MailboxEntry } from './HostRecords'
import type { HostActor } from './shared/HostActor'
import { FrameBuilder, FrameBuildHooks } from './shared/FrameBuilder'
import type { FrameContent } from './shared/FrameBuilder'
import { attempt, chain, safe } from './shared/HostTurnResult'


export interface HostPublicationFence {
  readonly incarnation: Object
  readonly appId: string
  readonly runtimeMode: RuntimeMode
  readonly vmGeneration: number
}

interface HostDeliveryOwner {
  fence: HostPublicationFence
  subscriber: AppSubscriber | null
  lease: HostLease | null
}

export interface HostPublicationPort {
  disposed: () => boolean
  now: () => number
  initializingUiLease: (record: ActorRecord, entry: MailboxEntry) => HostLease | null
  startupAlive: (record: ActorRecord, entry: MailboxEntry) => boolean
  widgetActive: (widget: WidgetEventChain, checkDeadline: boolean) => boolean
  report: (record: ActorRecord, kind: string, message: string) => void
}

export function publicationCounter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value < Number.MAX_SAFE_INTEGER
}

function publicationMode(mode: RuntimeMode): boolean {
  return mode === 'PREVIEW' || mode === 'LIVE_EPHEMERAL' || mode === 'LIVE_PERSISTENT'
}

function validateHostVersion(version: HostStateVersion): void {
  if (!publicationMode(version.runtimeMode) || !publicationCounter(version.vmGeneration) ||
      !publicationCounter(version.stateRevision) ||
      (version.runtimeMode !== 'LIVE_PERSISTENT' && version.stateRevision !== 0)) {
    throw new Error('Invalid host state version')
  }
}

function validatePublicationIdentity(appId: string, generation: number, version: HostStateVersion): void {
  validateHostVersion(version)
  if (typeof appId !== 'string' || appId.length === 0 || generation !== version.vmGeneration) {
    throw new Error('Invalid host publication identity')
  }
}

export function makeRevisionedFrame(frame: FrameEnvelope, version: HostStateVersion): UiFrame {
  validatePublicationIdentity(frame.appId, frame.vmGeneration, version)
  if (!publicationCounter(frame.frameSeq) || !publicationCounter(frame.appliedSeq)) {
    throw new Error('Invalid frame counters')
  }
  let result: UiFrame = {
    appId: frame.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, frameSeq: frame.frameSeq, appliedSeq: frame.appliedSeq,
    reveal: frame.reveal, view: frame.view === null ? null : JSON.parse(JSON.stringify(frame.view)) as Object,
    gfx: JSON.parse(JSON.stringify(frame.gfx)) as Object[], timing: frame.timing.slice()
  }
  if (frame.scenes !== undefined) {
    result.scenes = frame.scenes.map((scene: SceneDraw): SceneDraw => {
      let copy: SceneDraw = { nodeId: scene.nodeId, spec: JSON.parse(JSON.stringify(scene.spec)) as WorldSpec }
      return copy
    })
  }
  return result
}

export function makeRevisionedEffect(effect: EffectRequest,
    version: HostStateVersion): RevisionedEffectRequest | null {
  validatePublicationIdentity(effect.appId, effect.vmGeneration, version)
  if (!publicationCounter(effect.effectId)) { throw new Error('Invalid effect counter') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  let result: RevisionedEffectRequest = {
    appId: effect.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, effectId: effect.effectId, kind: effect.kind,
    rawTarget: effect.rawTarget, params: effect.params.slice(), resultHandler: effect.resultHandler,
    mode: effect.mode
  }
  return result
}

export function makeStateSnapshot(appId: string, encoded: string,
    version: HostStateVersion): StateSnapshotEnvelope | null {
  validatePublicationIdentity(appId, version.vmGeneration, version)
  if (typeof encoded !== 'string' || encoded.length === 0) { throw new Error('Invalid snapshot encoding') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  let result: StateSnapshotEnvelope = { appId: appId, encoded: encoded, runtimeMode: version.runtimeMode,
    vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
  return result
}

export function sameHostPublication(captured: HostPublicationFence, current: HostPublicationFence): boolean {
  return typeof captured.incarnation === 'object' && captured.incarnation !== null &&
    captured.incarnation === current.incarnation && typeof captured.appId === 'string' &&
    captured.appId.length > 0 && captured.appId === current.appId &&
    publicationMode(captured.runtimeMode) && captured.runtimeMode === current.runtimeMode &&
    publicationCounter(captured.vmGeneration) && captured.vmGeneration === current.vmGeneration
}

interface FrameGfxEntry {
  nodeId: number
}

function mergeGfx(previous: Object[], incoming: Object[]): Object[] {
  let result: Object[] = previous.slice()
  for (let i = 0; i < incoming.length; i++) {
    let nodeId = (incoming[i] as FrameGfxEntry).nodeId
    let found = -1
    for (let j = 0; j < result.length; j++) {
      if ((result[j] as FrameGfxEntry).nodeId === nodeId) { found = j; break }
    }
    if (found >= 0) { result[found] = incoming[i] } else { result.push(incoming[i]) }
  }
  return result
}

/** §12.1: a draw-only frame keeps the cached view and scenes and merges gfx per nodeId. */
export function mergeLastFrame(previous: UiFrame | null, frame: UiFrame): UiFrame {
  if (previous === null || previous.vmGeneration !== frame.vmGeneration || frame.view !== null) { return frame }
  let merged: UiFrame = {
    appId: frame.appId, vmGeneration: frame.vmGeneration, runtimeMode: frame.runtimeMode,
    stateRevision: frame.stateRevision, frameSeq: frame.frameSeq, appliedSeq: frame.appliedSeq,
    reveal: previous.reveal, view: previous.view, gfx: mergeGfx(previous.gfx, frame.gfx),
    timing: frame.timing.slice()
  }
  if (previous.scenes !== undefined) { merged.scenes = previous.scenes }
  return merged
}

export class HostPublication {
  private readonly port: HostPublicationPort

  constructor(port: HostPublicationPort) { this.port = port }

  hostVersion(record: ActorRecord, version?: AppActorTurnVersion): HostStateVersion {
    let result: HostStateVersion = version === undefined ?
      { runtimeMode: record.options.mode, vmGeneration: record.vmGeneration, stateRevision: record.stateRevision } :
      { runtimeMode: version.mode, vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
    validateHostVersion(result)
    return result
  }

  publicationFence(record: ActorRecord): HostPublicationFence {
    let fence: HostPublicationFence = { incarnation: record.actor!, appId: record.appId, runtimeMode: record.options.mode,
      vmGeneration: record.vmGeneration }
    return fence
  }

  render(record: ActorRecord, reveal: boolean,
      version: HostStateVersion = this.hostVersion(record)): void | Promise<void> {
    if (this.port.disposed() || record.destroyed) { return }
    if (record.current !== null && record.current!.lease.widget !== null &&
        !this.port.startupAlive(record, record.current!)) { return }
    let turnKind = record.current?.kind
    let owner = this.deliveryOwner(record)
    if (owner.subscriber === null && record.initialized && !record.requiringFirstFrame &&
        (turnKind === 'APP_REFRESH' || turnKind === 'WIDGET_ACTION' || turnKind === 'WIDGET_EFFECT' || turnKind === 'WIDGET_SETTLE')) {
      if (this.ownsDelivery(record, owner, true)) { record.frameSeq++ }
      return
    }
    let started = this.port.now()
    let actor = record.actor!
    let current = (): boolean => {
      let entry = record.current
      if (owner.subscriber === null && entry !== null && owner.lease === entry.lease) {
        let ui = this.port.initializingUiLease(record, entry)
        if (ui !== null) {
          owner.subscriber = record.subscriber
          owner.lease = ui
        }
      }
      return this.ownsDelivery(record, owner, true)
    }
    let builder = this.frameBuilder(record, owner)
    return attempt<void>(() => chain(builder.view(actor), (view: VeraUiNode | null) => {
      if (!current()) { return }
      if (view === null && record.requiringFirstFrame) {
        this.failFirstFrame(record)
        return
      }
      if (owner.subscriber === null) { record.frameSeq++; return }
      return this.renderFrame(record, owner, actor, builder, view, [], reveal,
        [0, 0, this.port.now() - started], version)
    }), (error: Error): void => {
      if (!current()) { return }
      this.failFirstFrame(record)
      let kind = record.current?.kind
      if (kind !== 'WIDGET_ACTION' && kind !== 'WIDGET_EFFECT') { this.port.report(record, 'view', error.message) }
    })
  }

  private failFirstFrame(record: ActorRecord): void {
    if (!record.requiringFirstFrame) { return }
    record.firstFrameFailed = true
    if (record.current !== null &&
        (record.current!.kind === 'INITIALIZE' || record.current!.kind === 'REPLACE')) {
      record.actor!.cancel()
    }
  }

  surfaceRender(record: ActorRecord, draws: DrawRequest[], withView: boolean,
      handlersMs: number): void | Promise<void> {
    if (this.port.disposed() || record.destroyed) { return }
    let actor = record.actor!
    let owner = this.deliveryOwner(record)
    let version = this.hostVersion(record)
    let started = this.port.now()
    let builder = this.frameBuilder(record, owner)
    let gfx: Object[] = []
    let failed = false
    return chain(attempt<Object[]>(() => builder.draws(actor, draws), (error: Error): Object[] => {
      failed = true
      if (!this.ownsDelivery(record, owner)) { return [] }
      actor.clearEffects()
      this.port.report(record, 'draw', error.message)
      return []
    }), (built: Object[]) => {
      gfx = built
      if (failed || !this.ownsDelivery(record, owner)) { return }
      let drawMs = this.port.now() - started
      started = this.port.now()
      let view = withView ? attempt<VeraUiNode | null>(() => builder.view(actor), (error: Error): null => {
         if (this.ownsDelivery(record, owner)) { this.port.report(record, 'view', error.message) }
        return null
      }) : null
      return chain(view, (node: VeraUiNode | null) => {
        if (!this.ownsDelivery(record, owner) || withView && node === null && gfx.length === 0) { return }
        return this.renderFrame(record, owner, actor, builder, node, gfx, false,
          [handlersMs, drawMs, this.port.now() - started], version)
      })
    })
  }

  private frameBuilder(record: ActorRecord, owner: HostDeliveryOwner): FrameBuilder {
    let actor = record.actor
    return new FrameBuilder(new FrameBuildHooks(
      (kind: string): string => {
        let previous = record.readKind
        record.readKind = kind
        return previous
      },
      (): boolean => !this.port.disposed() && !record.destroyed && record.actor !== null && record.actor === actor,
      (): boolean => !this.port.disposed() && !record.destroyed && record.actor === actor &&
        this.ownsDelivery(record, owner, false, false),
      (): boolean => this.ownsDelivery(record, owner),
      (nodeId: number, result: 'OK' | 'ERROR'): void => {
        let trace: StageTraceAttributes = { nodeId: nodeId, result: result }
        StageTrace.emit(record, 'DRAW', trace)
      }))
  }

  private renderFrame(record: ActorRecord, owner: HostDeliveryOwner, actor: HostActor, builder: FrameBuilder,
      view: VeraUiNode | null, gfx: Object[], reveal: boolean, timing: number[],
      version: HostStateVersion): void | Promise<void> {
    if (!this.ownsDelivery(record, owner)) { return }
    let fence = owner.fence
    let subscriber = owner.subscriber!
    let appliedSeq = record.appliedSeq
    return attempt<void>(() => chain(builder.content(actor, view, gfx), (content: FrameContent) => {
      if (this.port.disposed() || record.destroyed || record.actor !== actor) { return }
      if (!this.ownsDelivery(record, owner)) { return }
      let envelope: FrameEnvelope = { appId: fence.appId, vmGeneration: version.vmGeneration,
        frameSeq: ++record.frameSeq, appliedSeq: appliedSeq, reveal: reveal,
        view: content.view, gfx: content.gfx, timing: timing,
        scenes: content.view === null ? undefined : content.scenes }
      let frame = makeRevisionedFrame(envelope, version)
      if (!this.frameSequenceAdvances(record, frame)) {
        StageTrace.emit(record, 'FRAME_DROPPED', { result: 'SEQUENCE' })
        return
      }
      record.lastFrame = mergeLastFrame(record.lastFrame, frame)
      StageTrace.frame(record, content.view, reveal)
      this.deliver(record, () => subscriber.onViewFrame(frame), owner)
    }), (error: Error): void => {
      if (!this.ownsDelivery(record, owner)) { return }
      actor.clearEffects()
      this.failFirstFrame(record)
      this.port.report(record, 'WORLD', 'World error: ' + error.message)
    })
  }

  /** frameSeq must rise within a vmGeneration; a frame that breaks this is dropped, never reported as a program error. */
  private frameSequenceAdvances(record: ActorRecord, frame: UiFrame): boolean {
    let cached = record.lastFrame
    return cached === null || cached.vmGeneration !== frame.vmGeneration || frame.frameSeq > cached.frameSeq
  }

  deliveryOwner(record: ActorRecord): HostDeliveryOwner {
    let current = record.current
    let lease = current === null ? null : this.port.initializingUiLease(record, current) ?? current.lease
    let owner: HostDeliveryOwner = { fence: this.publicationFence(record), subscriber: record.subscriber, lease: lease }
    return owner
  }

  ownsDelivery(record: ActorRecord, owner: HostDeliveryOwner, headless: boolean = false,
      checkDeadline: boolean = true): boolean {
    return !this.port.disposed() && !record.destroyed && !record.fenced && (headless || owner.subscriber !== null) &&
      record.subscriber === owner.subscriber && sameHostPublication(owner.fence, this.publicationFence(record)) &&
      (owner.lease === null || owner.lease!.record === record && owner.lease!.state !== 'RELEASED' &&
        (owner.lease!.widget === null || this.port.widgetActive(owner.lease!.widget!, checkDeadline)))
  }

  deliver(record: ActorRecord, callback: () => void,
      owner: HostDeliveryOwner = this.deliveryOwner(record)): void {
    let delivery = (): void => {
      if (this.ownsDelivery(record, owner)) { safe(callback) }
    }
    if (record.deliveries !== null) { record.deliveries!.push(delivery) }
    else { delivery() }
  }
}
