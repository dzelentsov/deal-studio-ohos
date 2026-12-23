import { MAX_QUARANTINED_SLOTS, MAX_WORKERS } from './HostPolicy'
import { WorkerSlot } from './WorkerSlot'
import type { WorkerSlotCallbacks, WorkerSlotOptions } from './WorkerSlot'

export interface WorkerSlotPoolCallbacks extends WorkerSlotCallbacks {
  onNativeExit?: (code: number, slotId: number, workerEpoch: number) => void
}

export class WorkerSlotPool {
  private readonly callbacks: WorkerSlotPoolCallbacks
  private readonly quarantined: Set<number> = new Set<number>()
  private current: WorkerSlot | null = null
  private nextEpoch: number = 1

  constructor(callbacks: WorkerSlotPoolCallbacks = {}) {
    this.callbacks = callbacks
  }

  slot(): WorkerSlot | null { return this.current }

  canPlace(): boolean {
    return this.current?.state() !== 'DRAINING' && this.quarantined.size <= MAX_QUARANTINED_SLOTS
  }

  ensure(options: WorkerSlotOptions): WorkerSlot | null {
    if (!this.canPlace()) { return null }
    let current = this.current
    if (current !== null && current.state() !== 'TERMINATED') { return current }
    let epoch = this.nextEpoch
    let created = new WorkerSlot(epoch, epoch, options, this.slotCallbacks())
    this.nextEpoch += 1
    this.current = created
    return created
  }

  quarantineCount(): number { return this.quarantined.size }
  quarantinedEpochs(): number[] { return Array.from(this.quarantined) }
  maxWorkers(): number { return MAX_WORKERS }
  maxQuarantinedSlots(): number { return MAX_QUARANTINED_SLOTS }

  private isCurrent(slotId: number, epoch: number): boolean {
    let current = this.current
    return current !== null && current.slot() === slotId && current.epoch() === epoch
  }

  private slotCallbacks(): WorkerSlotCallbacks {
    return {
      onReady: (slotId: number, epoch: number): void => {
        if (this.isCurrent(slotId, epoch)) { this.callbacks.onReady?.(slotId, epoch) }
      },
      onMessage: (message: Object, slotId: number, epoch: number): void => {
        if (this.isCurrent(slotId, epoch)) { this.callbacks.onMessage?.(message, slotId, epoch) }
      },
      onFault: (reason: string, slotId: number, epoch: number): void => {
        if (this.isCurrent(slotId, epoch) && this.current?.state() === 'TERMINATED') { this.current = null }
        this.callbacks.onFault?.(reason, slotId, epoch)
      },
      onTerminating: (slotId: number, epoch: number): void => {
        if (!this.isCurrent(slotId, epoch)) { return }
        this.current = null
        this.quarantined.add(epoch)
        this.callbacks.onTerminating?.(slotId, epoch)
      },
      onStuck: (slotId: number, epoch: number): void => {
        if (this.quarantined.has(epoch)) { this.callbacks.onStuck?.(slotId, epoch) }
      },
      onTerminated: (code: number, slotId: number, epoch: number): void => {
        const wasQuarantined = this.quarantined.delete(epoch)
        const wasCurrent = !wasQuarantined && this.isCurrent(slotId, epoch)
        if (!wasQuarantined && !wasCurrent) { return }
        if (wasCurrent) { this.current = null }
        try {
          if (wasCurrent) { this.callbacks.onTerminated?.(code, slotId, epoch) }
        } finally {
          this.callbacks.onNativeExit?.(code, slotId, epoch)
        }
      }
    }
  }
}
