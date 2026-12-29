import { StateIo, StateIoError } from '../StateIo'
import type { CommitResult, CommitTaskRequest, CommitTaskResult, LoadResult, PublishGenerationRequest, StateHeader } from '../StateIo'
import type { StateStoragePort } from '../shared/StatePort'
import { checkStateFixtureDirectory, isStateFixtureAppId, isWorkerStateFixtureAllowed } from './StateFixture'

function check(valid: boolean, stage: string): void {
  if (!valid) { throw new StateIoError('STATE_VALIDATION_FAILED', stage) }
}

function validId(id: string): boolean {
  return typeof id === 'string' && id.length > 0 && id.length <= 256
}

function validStamp(stamp: string): boolean {
  return typeof stamp === 'string' && stamp.indexOf('\u0000') < 0
}

function counter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value < Number.MAX_SAFE_INTEGER
}

export class StateIoDirect implements StateStoragePort {
  readonly requiresAbsentPublication: boolean = true
  private readonly io: StateIo
  private readonly baseDir: string
  private readonly appId: string
  private readonly stateMaxBytes: number
  private generation: number = 0
  private writeReady: boolean = false
  private accepting: boolean = true
  private busy: boolean = false
  private fenced: boolean = false
  private uncertain: boolean = false

  constructor(baseDir: string, testMode: boolean, appId: string, stateMaxBytes: number) {
    if (!isWorkerStateFixtureAllowed(baseDir, testMode)) { throw new Error('HOST_MODE_NOT_ALLOWED') }
    check(isStateFixtureAppId(appId) && Number.isSafeInteger(stateMaxBytes) && stateMaxBytes > 0 &&
      stateMaxBytes < 16 * 1024 * 1024, 'fixture-options')
    this.baseDir = baseDir
    this.appId = appId
    this.stateMaxBytes = stateMaxBytes
    checkStateFixtureDirectory(baseDir)
    this.io = new StateIo(baseDir, { directoryFsync: 'REQUIRED', deferAbsentLockToPublication: true })
  }

  private admit(appId: string): void {
    check(appId === this.appId, 'fixture-app-id')
    if (!this.accepting || this.fenced || this.busy) { throw new StateIoError('STATE_UNAVAILABLE', 'fixture-fenced') }
    checkStateFixtureDirectory(this.baseDir)
  }

  private observeUncertain(): void {
    this.uncertain = true
    this.fenced = true
  }

  private read(appId: string, stamp: string, recover: boolean): LoadResult {
    try {
      check(validStamp(stamp), recover ? 'lost-request' : 'load-request')
      this.admit(appId)
      let result = recover ? this.io.recoverLost(appId, stamp) : this.io.load(appId, stamp)
      if (result.code === 'STATE_COMMIT_UNCERTAIN') { this.observeUncertain() }
      return result
    } catch (error) {
      let issue = error instanceof StateIoError ? error :
        new StateIoError('STATE_COMMIT_UNCERTAIN', recover ? 'fixture-recovery' : 'fixture-load')
      if (issue.code === 'STATE_COMMIT_UNCERTAIN') { this.observeUncertain() }
      return { kind: 'UNAVAILABLE', code: issue.code, stage: issue.stage }
    }
  }

  async load(appId: string, expectedStamp: string): Promise<LoadResult> {
    return this.read(appId, expectedStamp, false)
  }

  async recoverLost(appId: string, expectedStamp: string): Promise<LoadResult> {
    return this.read(appId, expectedStamp, true)
  }

  async readHeader(appId: string): Promise<StateHeader | null> {
    this.admit(appId)
    return this.io.readHeader(appId)
  }

  private write(appId: string, beforeSubmit: (() => void) | undefined, operation: () => CommitResult): CommitResult {
    this.admit(appId)
    this.busy = true
    try {
      try { beforeSubmit?.() }
      catch (_error) { return { status: 'FAILED', code: 'STATE_UNAVAILABLE', stage: 'submission-guard' } }
      if (!this.accepting || this.fenced) { return { status: 'FAILED', code: 'STATE_UNAVAILABLE', stage: 'fixture-fenced' } }
      checkStateFixtureDirectory(this.baseDir)
      let result: CommitResult
      try { result = operation() }
      catch (error) {
        result = { status: 'COMMIT_UNCERTAIN', code: 'STATE_COMMIT_UNCERTAIN',
          stage: error instanceof StateIoError ? error.stage : 'fixture-write' }
      }
      if (result.status === 'COMMIT_UNCERTAIN') { this.observeUncertain() }
      if (result.status === 'FENCED_COMMIT' || result.status === 'STALE_REVISION') { this.fenced = true }
      return result
    } finally { this.busy = false }
  }

  async commit(request: CommitTaskRequest, beforeSubmit?: () => void): Promise<CommitTaskResult> {
    let id = ''
    try {
      id = typeof request?.operationId === 'string' ? request.operationId : ''
      check(validId(id) && request.pre !== undefined && request.pre !== null && isStateFixtureAppId(request.pre.appId) &&
        counter(request.pre.vmGeneration) && counter(request.pre.baseRevision) &&
        counter(request.pre.baseRevision + 1) && request.schemaVersion === 1 && validStamp(request.stamp) &&
        request.payload instanceof ArrayBuffer && request.backupPolicy !== undefined && request.backupPolicy !== null &&
        typeof request.backupPolicy.eligible === 'boolean' && typeof request.backupPolicy.retry === 'boolean' &&
        counter(request.backupPolicy.everyNCommits) && request.backupPolicy.everyNCommits > 0 &&
        counter(request.backupPolicy.minIntervalMs), 'commit-request')
      check(request.payload.byteLength <= this.stateMaxBytes, 'payload-size')
      let owned: CommitTaskRequest = {
        operationId: id, pre: { appId: request.pre.appId, vmGeneration: request.pre.vmGeneration,
          baseRevision: request.pre.baseRevision }, schemaVersion: request.schemaVersion, stamp: request.stamp,
        payload: request.payload.slice(0), backupPolicy: {
          eligible: request.backupPolicy.eligible, everyNCommits: request.backupPolicy.everyNCommits,
          minIntervalMs: request.backupPolicy.minIntervalMs, retry: request.backupPolicy.retry
        }
      }
      check(owned.pre.appId === this.appId, 'fixture-app-id')
      if (!this.accepting || this.fenced || this.busy) { throw new StateIoError('STATE_UNAVAILABLE', 'fixture-fenced') }
      if (!this.writeReady || owned.pre.vmGeneration !== this.generation) {
        return { operationId: id, result: { status: 'FENCED_COMMIT' } }
      }
      let result = this.write(owned.pre.appId, beforeSubmit, (): CommitResult => this.io.commit(owned))
      return { operationId: id, result: result }
    } catch (error) { return this.refused(id, error) }
  }

  async publishGeneration(request: PublishGenerationRequest, beforeSubmit?: () => void): Promise<CommitTaskResult> {
    let id = ''
    try {
      id = typeof request?.operationId === 'string' ? request.operationId : ''
      check(validId(id) && isStateFixtureAppId(request.appId) && counter(request.nextVmGeneration) &&
        request.nextVmGeneration > 0 && counter(request.expectedRevision) && validStamp(request.expectedStamp) &&
        ['MAIN', 'BAK', 'LEGACY', 'ABSENT'].indexOf(request.expectedSource) >= 0, 'publication-request')
      let owned: PublishGenerationRequest = {
        operationId: id, appId: request.appId, nextVmGeneration: request.nextVmGeneration,
        expectedSource: request.expectedSource, expectedRevision: request.expectedRevision,
        expectedStamp: request.expectedStamp
      }
      check(owned.appId === this.appId, 'fixture-app-id')
      if (!this.busy) { this.writeReady = false }
      let result = this.write(owned.appId, beforeSubmit, (): CommitResult => {
        if (owned.nextVmGeneration <= this.generation) { return { status: 'STALE_REVISION' } }
        return this.io.publishGeneration(owned)
      })
      if (result.status === 'COMMITTED') {
        this.generation = owned.nextVmGeneration
        this.writeReady = true
      }
      return { operationId: id, result: result }
    } catch (error) { return this.refused(id, error) }
  }

  private refused(id: string, error: Object): CommitTaskResult {
    let issue = error instanceof StateIoError ? error : new StateIoError('STATE_SERIALIZATION_FAILED', 'fixture-request')
    return { operationId: id, result: { status: 'FAILED', code: issue.code, stage: issue.stage } }
  }

  async whenIdle(): Promise<void> {
    if (this.uncertain) { throw new StateIoError('STATE_COMMIT_UNCERTAIN', 'fixture-drain-uncertain') }
  }

  close(): Promise<void> {
    this.accepting = false
    return this.whenIdle()
  }
}
