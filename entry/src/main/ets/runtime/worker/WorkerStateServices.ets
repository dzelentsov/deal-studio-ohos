import type { ProjectStateRecoveryOwner, ProjectStateRecoveryScope } from '../../vera/ProjectStateMigration'
import type { StateStoragePort } from '../shared/StatePort'
import type { ProjectRuntimeFlags, StateServices } from '../shared/StateServices'

/**
 * Step 4 runs ephemeral actors only, so the Worker has no state storage yet. The flags arrive in SPAWN
 * (there is no project store in the Worker to read runtime-flags.json); Stage 6 adds StateIoDirect here.
 */
export class WorkerStateServices implements StateServices {
  private readonly flags: ProjectRuntimeFlags

  constructor(flags: ProjectRuntimeFlags) {
    this.flags = flags
  }

  createStateStorage(): StateStoragePort {
    throw new Error('WORKER_STATE_STORAGE_UNSUPPORTED')
  }

  trackStateOperation<T>(_appId: string, operation: () => Promise<T>): Promise<T> {
    return operation()
  }

  trackStateActivation<T>(_appId: string,
      _operation: (owner: ProjectStateRecoveryOwner) => Promise<T>): Promise<T> {
    throw new Error('WORKER_STATE_STORAGE_UNSUPPORTED')
  }

  runtimeFlags(): ProjectRuntimeFlags {
    return { vmJournal: this.flags.vmJournal, journalMode: 'JOURNAL' }
  }

  withExclusiveStateRecovery<T>(_appId: string, _owner: ProjectStateRecoveryOwner,
      _operation: (scope: ProjectStateRecoveryScope) => Promise<T>): Promise<T> {
    throw new Error('WORKER_STATE_STORAGE_UNSUPPORTED')
  }
}
