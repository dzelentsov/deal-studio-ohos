import { fileIo as fs } from '@kit.CoreFileKit'
import { StateIoError } from '../StateIo'
import { workerStateFixtureBuildEnabled } from './StateFixtureBuild'

const FIXTURE_BASE_DIR: RegExp = /^\/data\/storage\/el[12]\/base\/cache\/vera-state-fixture-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

export function isStateFixtureBaseDir(baseDir: string): boolean {
  return typeof baseDir === 'string' && !/[\s\u0000-\u001f]/.test(baseDir) && FIXTURE_BASE_DIR.test(baseDir)
}

export function isStateFixtureAppId(appId: string): boolean {
  if (typeof appId !== 'string') { return false }
  const parts = appId.split('/')
  return parts.length === 2 && parts.every((part: string): boolean =>
    part.length > 0 && part !== '.' && part !== '..' && !/[\u0000-\u001f\\]/.test(part))
}

export function isWorkerStateFixtureAllowed(baseDir: string, testMode: boolean): boolean {
  return workerStateFixtureBuildEnabled() && testMode === true && isStateFixtureBaseDir(baseDir)
}

export function checkStateFixtureDirectory(baseDir: string): void {
  let path = ''
  try {
    if (!isStateFixtureBaseDir(baseDir)) { throw new StateIoError('STATE_UNAVAILABLE', 'fixture-directory') }
    for (let part of baseDir.slice(1).split('/')) {
      path += '/' + part
      if (!fs.lstatSync(path).isDirectory()) { throw new StateIoError('STATE_UNAVAILABLE', 'fixture-directory') }
    }
  } catch (_error) { throw new StateIoError('STATE_UNAVAILABLE', 'fixture-directory') }
}
