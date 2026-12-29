import { MAX_QUARANTINED_SLOTS, MAX_WORKERS } from './HostPolicy'
import { WorkerSlot } from './WorkerSlot'
import type { WorkerSlotCallbacks, WorkerSlotOptions } from './WorkerSlot'
import { WorkerHost } from './WorkerHost'
import type { WorkerHostTransport } from './WorkerHost'
import type { WorkerRuntimeFlags } from './shared/Messages'

export interface WorkerSlotPoolCallbacks extends WorkerSlotCallbacks {
  onNativeExit?: (code: number, slotId: number, workerEpoch: number) => void
}

class SlotHostTransport implements WorkerHostTransport {
  private readonly slot: WorkerSlot

  constructor(slot: WorkerSlot) { this.slot = slot }

  whenReady(): Promise<void> { return this.slot.whenReady() }
  post(message: Object): boolean { return this.slot.post(message) }
  setActorCount(count: number): void { this.slot.setActorCount(count) }
  fault(reason: string): void { this.slot.faultCurrent(reason) }
  reserveWriter(persistKey: string): boolean { return this.slot.reserveWriter(persistKey) }
  releaseWriter(persistKey: string): void { this.slot.releaseWriter(persistKey) }
}

export class WorkerSlotPool {
  private readonly callbacks: WorkerSlotPoolCallbacks
  private readonly quarantined: Set<number> = new Set<number>()
  private current: WorkerSlot | null = null
  private currentHost: WorkerHost | null = null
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
    this.currentHost = null
    return created
  }

  ensureHost(options: WorkerSlotOptions, flags?: WorkerRuntimeFlags): WorkerHost | null {
    const slot = this.ensure(options)
    if (slot === null) { return null }
    let host = this.currentHost
    if (host === null || host.retired()) {
      host = new WorkerHost(new SlotHostTransport(slot), flags)
      this.currentHost = host
    }
    return host
  }

  private retireHost(reason: string): void {
    const host = this.currentHost
    this.currentHost = null
    this.current = null
    host?.workerFault(reason)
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
        if (!this.isCurrent(slotId, epoch)) { return }
        this.currentHost?.receive(message)
        if (this.isCurrent(slotId, epoch)) { this.callbacks.onMessage?.(message, slotId, epoch) }
      },
      onFault: (reason: string, slotId: number, epoch: number): void => {
        if (this.isCurrent(slotId, epoch) && this.current?.state() === 'TERMINATED') { this.retireHost(reason) }
        this.callbacks.onFault?.(reason, slotId, epoch)
      },
      onTerminating: (slotId: number, epoch: number, reason?: string): void => {
        if (!this.isCurrent(slotId, epoch)) { return }
        this.quarantined.add(epoch)
        this.retireHost(reason ?? 'HOST_WORKER_TERMINATED')
        this.callbacks.onTerminating?.(slotId, epoch, reason)
      },
      onStuck: (slotId: number, epoch: number): void => {
        if (this.quarantined.has(epoch)) { this.callbacks.onStuck?.(slotId, epoch) }
      },
      onTerminated: (code: number, slotId: number, epoch: number): void => {
        const wasQuarantined = this.quarantined.delete(epoch)
        const wasCurrent = !wasQuarantined && this.isCurrent(slotId, epoch)
        if (!wasQuarantined && !wasCurrent) { return }
        if (wasCurrent) { this.retireHost('HOST_WORKER_EXIT') }
        try {
          if (wasCurrent) { this.callbacks.onTerminated?.(code, slotId, epoch) }
        } finally {
          this.callbacks.onNativeExit?.(code, slotId, epoch)
        }
      }
    }
  }
}
