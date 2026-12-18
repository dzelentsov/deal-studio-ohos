import { STATE_MAX_BYTES } from './shared/Limits'
import { store } from '../vera/ProjectStore'
import type { ProjectStateRecoveryOwner, ProjectStateRecoveryScope } from '../vera/ProjectStateMigration'
import type { StateStoragePort } from './shared/StatePort'
import type { ProjectRuntimeFlags, StateServices } from './shared/StateServices'

/**
 * The UI-process implementation of StateServices: the project store singleton.
 *
 * WorkerHost will supply a different implementation over the same StateIo, so
 * AppActor must not name this class (or ProjectStore) itself.
 */
export class ProjectStoreStateServices implements StateServices {
  createStateStorage(): StateStoragePort {
    return store.createStateStorage()
  }

  trackStateOperation<T>(appId: string, operation: () => Promise<T>): Promise<T> {
    return store.trackStateOperation(appId, operation)
  }

  trackStateActivation<T>(appId: string,
      operation: (owner: ProjectStateRecoveryOwner) => Promise<T>): Promise<T> {
    return store.trackStateActivation(appId, operation)
  }

  runtimeFlags(): ProjectRuntimeFlags {
    return store.runtimeFlags()
  }

  withExclusiveStateRecovery<T>(appId: string, owner: ProjectStateRecoveryOwner,
      operation: (scope: ProjectStateRecoveryScope) => Promise<T>): Promise<T> {
    return store.withExclusiveStateRecovery(appId, owner, operation)
  }
}
