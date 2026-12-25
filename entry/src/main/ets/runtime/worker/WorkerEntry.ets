import worker, { ThreadWorkerGlobalScope } from '@ohos.worker'
import { WorkerRuntime } from './WorkerRuntime'
import type { WorkerRuntimePort } from './WorkerRuntime'
import type { FrameEnvelope } from '../shared/FrameCodec'

// ArkTS uses nominal typing: the platform scope is adapted explicitly instead of being passed structurally.
class WorkerPortAdapter implements WorkerRuntimePort {
  private readonly target: ThreadWorkerGlobalScope

  constructor(target: ThreadWorkerGlobalScope) { this.target = target }

  postMessage(message: Object): void {
    try {
      this.target.postMessage(message)
    } catch (error) {
      throw error as Error
    }
  }

  postFrame(frame: FrameEnvelope): void {
    this.target.postMessageWithSharedSendable(frame)
  }
}

// Worker entry of §4.1/§5.2: install the port, send HELLO, and hand every host message to WorkerRuntime.
// This module exports no declarations; ThreadWorker loads it by URL.
const port: ThreadWorkerGlobalScope = worker.workerPort
const runtime = new WorkerRuntime(new WorkerPortAdapter(port))

port.onmessage = (event): void => { runtime.receive(event.data as Object) }
port.onmessageerror = (): void => { runtime.receiveError() }
setTimeout((): void => { runtime.start() }, 0)
