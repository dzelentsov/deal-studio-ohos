import { fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { isWorkerStateFixtureAllowed } from '../../../main/ets/runtime/worker/StateFixture'

export async function provisionWorkerStateFixture(cacheDir: string): Promise<string> {
  let baseDir = cacheDir + '/vera-state-fixture-' + util.generateRandomUUID()
  if (!isWorkerStateFixtureAllowed(baseDir, true)) { throw new Error('HOST_MODE_NOT_ALLOWED') }
  let path = ''
  for (let part of cacheDir.slice(1).split('/')) {
    path += '/' + part
    if (!(await fs.lstat(path)).isDirectory()) { throw new Error('HOST_MODE_NOT_ALLOWED') }
  }
  await fs.mkdir(baseDir)
  return baseDir
}
