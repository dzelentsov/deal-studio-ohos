import type { StateStoragePort } from './StatePort'
import type { ProjectStateRecoveryOwner, ProjectStateRecoveryScope } from '../../vera/ProjectStateMigration'

export interface ProjectRuntimeFlags {
  vmJournal: boolean
  journalMode: 'JOURNAL'
}


/**
 * Everything AppActor needs from the project store, injected.
 *
 * ProjectStore is a UI-side singleton (it pulls StateIoTaskPool and the
 * migration bookkeeping). AppActor used to import it directly, which meant the
 * would-be Worker graph contained ProjectStore. Passing this interface instead
 * lets the same actor run in the UI process today and in a Worker later.
 */
export interface StateServices {
  createStateStorage(): StateStoragePort
  trackStateOperation<T>(appId: string, operation: () => Promise<T>): Promise<T>
  trackStateActivation<T>(appId: string,
    operation: (owner: ProjectStateRecoveryOwner) => Promise<T>): Promise<T>
  runtimeFlags(): ProjectRuntimeFlags
  withExclusiveStateRecovery<T>(appId: string, owner: ProjectStateRecoveryOwner,
    operation: (scope: ProjectStateRecoveryScope) => Promise<T>): Promise<T>
}
