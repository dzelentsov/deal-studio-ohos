import { application, common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { formBindingData, formProvider } from '@kit.FormKit'
import { store } from './ProjectStore'
import { LiveFrame, compactFrame, cardJsonBytes } from '../widget/CardModel'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame,
  PreparedWidgetFrame, WidgetFrameBudget, WidgetFrameProgram, WidgetFrameError, LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import type { StateSnapshot } from '../runtime/shared/StatePort'
import { WidgetStateReader } from '../runtime/WidgetStateReader'
import { WidgetSnapshotStore } from '../runtime/WidgetSnapshotStore'
import { veraStateStamp } from './VeraStateStamp'
import { formBindings, refreshFormBindings } from './FormBindings'
import { liveBinding } from './LiveFormService'
import { AbilityContext } from './VeraPermissions'

export type CardRefreshCommittedReader = (appId: string) => StateSnapshot | null | undefined

let committedReader: CardRefreshCommittedReader | null = null

export function configureCardRefreshCommittedReader(reader: CardRefreshCommittedReader): void {
  committedReader = reader
}

function actorSnapshot(appId: string): StateSnapshot | null | undefined {
  if (committedReader === null) { throw new Error('Card refresh committed reader is not configured') }
  return committedReader(appId)
}

async function refreshMainBindings(): Promise<void> {
  let context: common.UIAbilityContext | null = AbilityContext.value
  if (context === null) { throw new Error('Main ability context is unavailable') }
  await refreshFormBindings(context)
}

export function buildFormBinding(): formBindingData.FormBindingData {
  let projects = store.listProjects()
  let arr: Record<string, string>[] = []
  for (let p of projects) {
    let item: Record<string, string> = {}
    item['id'] = p.id
    item['name'] = p.name
    item['icon'] = p.icon
    arr.push(item)
  }
  let obj: Record<string, Object> = {}
  obj['count'] = arr.length
  obj['hasProjects'] = arr.length > 0
  obj['projects'] = arr
  return formBindingData.createFormBindingData(obj)
}

class CardReadIdentity {
  projectId: string
  formId: string
  dimension: number
  program: WidgetFrameProgram
  private exists: boolean
  private createdAt: number

  constructor(projectId: string, formId: string) {
    this.projectId = projectId
    this.formId = formId
    this.dimension = formId.length > 0 ? formBindings.dimensionFor(formId) : 2
    let project = projectId.length > 0 ? store.getProject(projectId) : null
    let version = project !== null ? store.getLatestVersion(projectId) : null
    this.exists = project !== null
    this.createdAt = project !== null ? project.createdAt : 0
    let versionId = version !== null ? version.id : ''
    this.program = { appId: projectId + '/' + versionId, projectId: projectId, versionId: versionId,
      title: project !== null ? project.name : '', icon: project !== null ? project.icon : '',
      vbc2: version !== null ? version.vbc2 : '' }
  }

  current(checkBinding: boolean = true): boolean {
    if (checkBinding && this.formId.length > 0 && (formBindings.projectFor(this.formId) !== this.projectId ||
        formBindings.dimensionFor(this.formId) !== this.dimension)) { return false }
    let project = this.projectId.length > 0 ? store.getProject(this.projectId) : null
    if ((project !== null) !== this.exists) { return false }
    if (project === null) { return true }
    let version = store.getLatestVersion(this.projectId)
    return project.createdAt === this.createdAt && project.name === this.program.title && project.icon === this.program.icon &&
      (version !== null ? version.id : '') === this.program.versionId &&
      (version !== null ? version.vbc2 : '') === this.program.vbc2
  }
}

interface FrameTask {
  immediate: boolean
  run: () => void
}

const frameTasks: FrameTask[] = []
let frameTasksRunning: boolean = false
let chargedFrameMs: number = 0
const WIDGET_REFRESH_DEADLINE_MS: number = 100
const WIDGET_UI_SLICE_MS: number = 8

function frameNow(): number { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) }

async function drainFrameTasks(): Promise<void> {
  try {
    while (frameTasks.length > 0) {
      if (chargedFrameMs >= WIDGET_UI_SLICE_MS) {
        await new Promise<void>((resolve): void => { setTimeout(resolve, 0) })
        chargedFrameMs = 0
      }
      let priority = frameTasks.findIndex((task: FrameTask): boolean => task.immediate)
      let task = frameTasks.splice(priority >= 0 ? priority : 0, 1)[0]
      task.run()
    }
  } finally { frameTasksRunning = false }
}

function frameTask<T>(work: (budget: WidgetFrameBudget, started: number) => T, current: () => boolean,
    immediate: boolean, accepted?: (result: T) => void): Promise<T> {
  return new Promise<T>((resolve, reject): void => {
    frameTasks.push({ immediate: immediate, run: (): void => {
      let started = frameNow()
      try {
        if (!current()) { throw new Error('Widget refresh superseded') }
        let budget = createWidgetFrameBudget({ deadlineMs: WIDGET_REFRESH_DEADLINE_MS, now: frameNow })
        let result = work(budget, started)
        if (!current()) { throw new Error('Widget refresh superseded') }
        if (frameNow() - started >= WIDGET_REFRESH_DEADLINE_MS) { throw new WidgetFrameError('OVERRUN') }
        if (accepted !== undefined) { accepted(result) }
        resolve(result)
      } catch (error) { reject(error as Error) }
      finally { chargedFrameMs += Math.max(0, frameNow() - started) }
    } })
    if (!frameTasksRunning) {
      frameTasksRunning = true
      Promise.resolve().then(drainFrameTasks)
    }
  })
}

interface CardSource {
  appId: string
  stamp: string
  generation: number
  revision: number
  encoded: string
  digest: string
  format2: boolean
}

interface PreparedCardSource {
  source: CardSource
  program: WidgetFrameProgram
  prepared: PreparedWidgetFrame | null
  failure: Error | null
  frames: Map<number, LiveFrame>
  failures: Map<number, Error>
}

interface MainCardBinding {
  source: CardSource | null
  frame: LiveFrame
  binding: formBindingData.FormBindingData
}

interface CardBatch {
  reads: Map<string, Promise<CardSource | null>>
  cached: Set<string>
}

const pendingLivePrograms: Map<string, WidgetFrameProgram> = new Map<string, WidgetFrameProgram>()
const knownSources: Map<string, CardSource> = new Map<string, CardSource>()
const preparedSources: Map<string, PreparedCardSource> = new Map<string, PreparedCardSource>()
interface CardProgramStamp {
  vbc2: string
  stamp: string
}

const programStamps: Map<string, CardProgramStamp> = new Map<string, CardProgramStamp>()

function sameSource(a: CardSource, b: CardSource): boolean {
  return a.appId === b.appId && a.stamp === b.stamp && a.generation === b.generation &&
    a.revision === b.revision && a.encoded === b.encoded && a.digest === b.digest && a.format2 === b.format2
}

function snapshotSource(snapshot: StateSnapshot): CardSource {
  return { appId: snapshot.identity.appId, stamp: snapshot.identity.stamp,
    generation: snapshot.version.vmGeneration, revision: snapshot.version.revision,
    encoded: snapshot.encoded, digest: snapshot.digest, format2: snapshot.version.revision > 0 }
}

function rememberSource(source: CardSource, authoritative: boolean = false): CardSource {
  let previous = knownSources.get(source.appId)
  if (!authoritative && previous !== undefined && (source.revision < previous.revision ||
      (source.revision === previous.revision && (source.stamp !== previous.stamp ||
        source.encoded !== previous.encoded)))) { throw new Error('Widget committed snapshot superseded') }
  knownSources.set(source.appId, source)
  let projectId = source.appId.slice(0, source.appId.lastIndexOf('/'))
  if (pendingLivePrograms.get(projectId)?.appId === source.appId) { pendingLivePrograms.delete(projectId) }
  return source
}

async function readCardSource(identity: CardReadIdentity, current: () => boolean,
    immediate: boolean): Promise<CardSource | null> {
  let program = identity.program
  if (program.versionId.length === 0 || program.vbc2.length === 0) { return null }
  let stamp = await frameTask((): string => {
    let previous = programStamps.get(program.appId)
    if (previous !== undefined && previous.vbc2 === program.vbc2) { return previous.stamp }
    let value = veraStateStamp(program.vbc2)
    programStamps.set(program.appId, { vbc2: program.vbc2, stamp: value })
    return value
  }, current, immediate)
  if (!current()) { throw new Error('Widget refresh superseded') }
  let snapshot = actorSnapshot(program.appId)
  if (snapshot === null) { throw new Error('Widget committed actor unavailable') }
  let source: CardSource
  if (snapshot !== undefined) {
    source = snapshotSource(snapshot)
  } else {
    let load = await new WidgetStateReader(store.stateRoot()).readCommitted(program.appId, stamp)
    if (!current()) { throw new Error('Widget refresh superseded') }
    snapshot = actorSnapshot(program.appId)
    if (snapshot === null) { throw new Error('Widget committed actor unavailable') }
    if (snapshot !== undefined) {
      source = snapshotSource(snapshot)
    } else {
      if (load.kind === 'ABSENT') {
        if (knownSources.has(program.appId)) { throw new Error('Widget committed state became absent') }
        return null
      }
      if (load.kind !== 'READY' || load.matchingStamp !== true || load.encodedState === undefined) {
        throw new Error('Widget committed state: ' + load.kind)
      }
      source = { appId: program.appId, stamp: load.stamp as string, generation: load.header?.vmGeneration || 0,
        revision: load.header?.revision || 0, encoded: load.encodedState, digest: '', format2: load.format === 'FORMAT2' }
    }
  }
  if (source.appId !== program.appId || source.stamp !== stamp) { throw new Error('Widget committed identity mismatch') }
  return rememberSource(source, snapshot !== undefined)
}

function sourceCurrent(identity: CardReadIdentity, source: CardSource | null): boolean {
  if (!identity.current()) { return false }
  if (identity.program.versionId.length === 0 || identity.program.vbc2.length === 0) { return source === null }
  let latest = actorSnapshot(identity.program.appId)
  if (latest === null) { return false }
  if (source === null) { return latest === undefined && !knownSources.has(identity.program.appId) }
  if (latest !== undefined) {
    let actor = snapshotSource(latest)
    if (actor.appId !== identity.program.appId || actor.stamp !== source.stamp) { return false }
    rememberSource(actor, true)
    return sameSource(source, actor)
  }
  let known = knownSources.get(source.appId)
  return known !== undefined && sameSource(source, known)
}

function newBatch(): CardBatch { return { reads: new Map<string, Promise<CardSource | null>>(), cached: new Set<string>() } }

function cardBinding(frame: LiveFrame, formId: string): formBindingData.FormBindingData {
  let copy = JSON.parse(JSON.stringify(frame)) as LiveFrame
  copy.formId = formId
  copy.seq = util.generateRandomUUID()
  let compact = compactFrame(copy)
  if (cardJsonBytes(JSON.stringify(compact)) > LIVE_MAX_JSON) { throw new WidgetFrameError('CARD_LIMIT') }
  return formBindingData.createFormBindingData(compact)
}

async function prepareMainBinding(identity: CardReadIdentity, current: () => boolean, batch: CardBatch,
    immediate: boolean, initial: boolean): Promise<MainCardBinding> {
  let program = identity.program
  let reading = batch.reads.get(program.appId)
  if (reading === undefined) {
    reading = readCardSource(identity, (): boolean => identity.current(false), immediate)
    batch.reads.set(program.appId, reading)
  }
  let source = await reading
  let built: PreparedCardSource | null = null
  return frameTask((budget: WidgetFrameBudget, buildStarted: number): MainCardBinding => {
    if (program.versionId.length > 0 && program.vbc2.length > 0) {
      let latest = actorSnapshot(program.appId)
      if (latest === null) { throw new Error('Widget committed actor unavailable') }
      if (latest !== undefined) {
        let committed = snapshotSource(latest)
        if (source !== null && committed.stamp !== source.stamp) { throw new Error('Widget committed identity mismatch') }
        source = rememberSource(committed, true)
      }
    }
    if (!sourceCurrent(identity, source)) { throw new Error('Widget refresh superseded') }
    if (source === null) {
      if (!initial) { throw new Error('Widget committed state absent; preserving previous frame') }
      let frame = placeholderFrame(identity.dimension, program.versionId)
      frame.projectId = identity.projectId
      if (program.title.length > 0) { frame.title = program.title; frame.icon = program.icon }
      return { source: null, frame: frame, binding: cardBinding(frame, identity.formId) }
    }
    let prepared = preparedSources.get(program.appId)
    if (prepared === undefined || !sameSource(prepared.source, source) ||
        prepared.program.vbc2 !== program.vbc2 || prepared.program.title !== program.title ||
        prepared.program.icon !== program.icon) {
      prepared = { source: source, program: program, prepared: null, failure: null,
        frames: new Map<number, LiveFrame>(), failures: new Map<number, Error>() }
      preparedSources.set(program.appId, prepared)
      try {
        prepared.prepared = prepareWidgetFrame(program, source.encoded, { vmGeneration: source.generation,
          revision: source.revision, stamp: source.stamp, stateDigest: source.format2 ? undefined : '' }, { budget: budget })
      } catch (error) {
        if (error instanceof WidgetFrameError && error.result === 'OVERRUN') {
          preparedSources.delete(program.appId)
          throw error as Error
        }
        prepared.failure = error as Error
      }
    }
    if (prepared.failure !== null) { throw prepared.failure }
    let failure = prepared.failures.get(identity.dimension)
    if (failure !== undefined) { throw failure }
    built = prepared
    let frame = prepared.frames.get(identity.dimension)
    try {
      if (frame === undefined) {
        frame = buildWidgetFrame(prepared.prepared!, identity.dimension, { budget: budget })
      }
      let binding = cardBinding(frame, identity.formId)
      if (frameNow() - buildStarted >= budget.deadlineMs) { throw new WidgetFrameError('OVERRUN') }
      return { source: source, frame: frame, binding: binding }
    } catch (error) {
      if (!(error instanceof WidgetFrameError) || error.result !== 'OVERRUN') {
        prepared.failures.set(identity.dimension, error as Error)
      }
      throw error as Error
    }
  }, (): boolean => current(), immediate, (data: MainCardBinding): void => {
    if (built !== null) { built.frames.set(identity.dimension, data.frame) }
  }).catch((error: Error): never => {
    if (built !== null && error instanceof WidgetFrameError && error.result !== 'OVERRUN') {
      built.failures.set(identity.dimension, error as Error)
    }
    throw error as Error
  })
}

interface CardPublication {
  request: number
  tail: Promise<void>
}

const cardPublications: Map<string, CardPublication> = new Map<string, CardPublication>()
let cardRefreshRequest: number = 0
const activeUpdates: Set<Promise<void>> = new Set<Promise<void>>()
const activeCacheWrites: Set<Promise<void>> = new Set<Promise<void>>()

function track<T>(work: Promise<T>, active: Set<Promise<void>>): Promise<T> {
  let settled = work.then((): void => {}, (): void => {})
  active.add(settled)
  settled.then((): void => { active.delete(settled) })
  return work
}

function reservePublication(formId: string, request: number): CardPublication | null {
  let previous = cardPublications.get(formId)
  if (previous !== undefined && previous.request > request) { return null }
  let publication: CardPublication = { request: request, tail: previous === undefined ? Promise.resolve() : previous.tail }
  cardPublications.set(formId, publication)
  return publication
}

async function publicationWork<T>(publication: CardPublication | null,
    work: (ready: Promise<void>) => Promise<T>): Promise<T> {
  if (publication === null) { return work(Promise.resolve()) }
  let ready = publication.tail
  let release: () => void = (): void => {}
  let completed = new Promise<void>((resolve): void => { release = resolve })
  publication.tail = ready.then((): Promise<void> => completed)
  try { return await work(ready) }
  finally { release() }
}

let cacheContext: common.Context | null = null
let cacheStore: Promise<WidgetSnapshotStore> | null = null

function deliveryCache(): Promise<WidgetSnapshotStore> {
  if (cacheStore === null) {
    cacheStore = (async (): Promise<WidgetSnapshotStore> => {
      let context: common.UIAbilityContext | null = AbilityContext.value
      if (context === null) { throw new Error('Main ability context is unavailable') }
      let dedicated = await application.createModuleContext(context, 'entry')
      if (dedicated === context) { throw new Error('EL1 cache requires a dedicated context') }
      dedicated.area = contextConstant.AreaMode.EL1
      cacheContext = dedicated
      return new WidgetSnapshotStore(cacheContext.cacheDir)
    })().catch((error: Error): never => {
      cacheStore = null
      throw error as Error
    })
  }
  return cacheStore
}

function cacheDelivered(identity: CardReadIdentity, data: MainCardBinding, current: () => boolean,
    batch: CardBatch): void {
  if (data.source === null || !data.source.format2 || !data.frame.sourceVersion?.stateDigest) { return }
  let source = data.source
  let key = JSON.stringify([source.appId, identity.dimension, source.stamp, source.generation, source.revision,
    data.frame.sourceVersion.stateDigest])
  let write = (async (): Promise<void> => {
    let cache = await deliveryCache()
    if (!current() || !sourceCurrent(identity, source) || batch.cached.has(key)) { return }
    batch.cached.add(key)
    let result = await cache.writeAfterDelivery(source.appId, data.frame, 1)
    if (result !== 'WRITTEN' && result !== 'STALE') {
      batch.cached.delete(key)
      console.warn('VERA-FORM cache: ' + result)
    }
  })().catch((error: Error): void => {
    batch.cached.delete(key)
    console.warn('VERA-FORM cache: ' + error.message)
  })
  track(write, activeCacheWrites)
}

export function mainLiveBinding(projectId: string, formId: string = ''): Promise<formBindingData.FormBindingData> {
  let request = ++cardRefreshRequest
  let identity = new CardReadIdentity(projectId, formId)
  let publication = formId.length > 0 ? reservePublication(formId, request) : null
  let current = (): boolean => identity.current() &&
    (formId.length === 0 || publication !== null && cardPublications.get(formId) === publication)
  return track(publicationWork(publication, async (ready: Promise<void>): Promise<formBindingData.FormBindingData> => {
    let data = await prepareMainBinding(identity, current, newBatch(), true, true)
    await ready
    if (!current() || !sourceCurrent(identity, data.source)) { throw new Error('Widget refresh superseded') }
    return data.binding
  }), activeUpdates)
}

async function updateCardById(formId: string, live: boolean, projectId: string, mainProcess: boolean,
    request: number, batch: CardBatch): Promise<void> {
  let publication = reservePublication(formId, request)
  if (publication === null) { return }
  let identity = new CardReadIdentity(projectId, formId)
  let current = (): boolean => cardPublications.get(formId) === publication && identity.current()
  if (!current()) { return }
  await publicationWork(publication, async (ready: Promise<void>): Promise<void> => {
    let data: MainCardBinding | null = null
    let binding: formBindingData.FormBindingData
    if (live && mainProcess) {
      let pending = pendingLivePrograms.get(projectId)
      let allowAbsent = pending !== undefined && pending.appId === identity.program.appId &&
        pending.vbc2 === identity.program.vbc2 && identity.program.vbc2.length > 0
      data = await prepareMainBinding(identity, current, batch, false, allowAbsent)
      binding = data.binding
    } else { binding = live ? liveBinding(projectId, formId) : buildFormBinding() }
    await ready
    if (!current() || data !== null && !sourceCurrent(identity, data.source)) { return }
    await formProvider.updateForm(formId, binding)
    if (data !== null) { cacheDelivered(identity, data, current, batch) }
  })
}

function refreshRunningForms(excludeFormId: string, includeLive: boolean): Promise<void> {
  let request = ++cardRefreshRequest
  return track((async (): Promise<void> => {
    try {
      await refreshMainBindings()
      let infos = await formProvider.getPublishedRunningFormInfos()
      let batch = newBatch()
      await Promise.all(infos.filter((info): boolean => info.formId !== excludeFormId &&
        (info.formName === 'widget' || includeLive && info.formName === 'live')).map(async (info): Promise<void> => {
        try {
          await updateCardById(info.formId, info.formName === 'live', formBindings.projectFor(info.formId), true, request, batch)
        } catch (error) {
          console.warn('VERA-FORM refresh: ' + (error as Error).message)
        }
      }))
    } catch (error) {
      console.warn('VERA-FORM list: ' + (error as Error).message)
    }
  })(), activeUpdates)
}

export function refreshForms(excludeFormId: string = ''): Promise<void> {
  return refreshRunningForms(excludeFormId, true)
}

export function refreshProjectListForms(): Promise<void> {
  return refreshRunningForms('', false)
}

function refreshBoundProject(projectId: string, excludeFormId: string, mainProcess: boolean,
    reconciliation: boolean): Promise<void> {
  let request = ++cardRefreshRequest
  return track((async (): Promise<void> => {
    if (mainProcess) { await refreshMainBindings() }
    if (reconciliation && (store.getProject(projectId) === null || store.getLatestVersion(projectId) === null)) { return }
    let batch = newBatch()
    await Promise.all(formBindings.formsFor(projectId).filter((id: string): boolean => id !== excludeFormId)
      .map(async (formId: string): Promise<void> => {
        try {
          await updateCardById(formId, true, projectId, mainProcess, request, batch)
        } catch (error) {
          console.warn('VERA-FORM refresh ' + formId + ': ' + (error as Error).message)
        }
      }))
  })(), activeUpdates)
}

export function refreshProjectCards(projectId: string, excludeFormId: string = '', mainProcess: boolean = false): Promise<void> {
  return refreshBoundProject(projectId, excludeFormId, mainProcess, false)
}

export function reconcileProject(projectId: string): Promise<void> {
  let identity = new CardReadIdentity(projectId, '')
  if (identity.program.versionId.length === 0) { pendingLivePrograms.delete(projectId); return Promise.resolve() }
  pendingLivePrograms.set(projectId, identity.program)
  return refreshBoundProject(projectId, '', true, true)
}

export const CARD_REFRESH_MS: number = 5000

let refreshTimer: number = -1
const pendingProjects: Set<string> = new Set<string>()
let flushing: boolean = false
let flushPromise: Promise<void> | null = null

function refreshPendingProjects(): void {
  let projects = Array.from(pendingProjects)
  pendingProjects.clear()
  for (let id of projects) {
    refreshProjectCards(id, '', true).catch((error: Error): void => {
      console.warn('VERA-FORM scheduled refresh: ' + error.message)
    })
  }
}

export function scheduleCardRefresh(projectId: string): void {
  if (projectId.length === 0) { return }
  pendingProjects.add(projectId)
  if (refreshTimer >= 0 || flushing) { return }
  refreshTimer = setTimeout((): void => {
    refreshTimer = -1
    refreshPendingProjects()
  }, CARD_REFRESH_MS)
}

export function flushCardRefreshes(): Promise<void> {
  if (flushPromise !== null) { return flushPromise }
  flushing = true
  if (refreshTimer >= 0) { clearTimeout(refreshTimer); refreshTimer = -1 }
  flushPromise = Promise.resolve().then(async (): Promise<void> => {
    try {
      do {
        refreshPendingProjects()
        await Promise.all(Array.from(activeUpdates).concat(Array.from(activeCacheWrites)))
      } while (pendingProjects.size > 0 || activeUpdates.size > 0 || activeCacheWrites.size > 0)
    } finally { flushing = false; flushPromise = null }
  })
  return flushPromise
}
