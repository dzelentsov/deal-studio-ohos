interface FixtureWriterSlot {
  readonly slotId: number
  readonly workerEpoch: number
  dispatched: boolean
}

function validSlot(slotId: number, workerEpoch: number): boolean {
  return Number.isSafeInteger(slotId) && slotId >= 0 && Number.isSafeInteger(workerEpoch) && workerEpoch > 0
}

export class FixtureWriterGate {
  private readonly writers: Map<string, FixtureWriterSlot> = new Map<string, FixtureWriterSlot>()
  private readonly exitedEpochs: Map<number, number> = new Map<number, number>()

  reserve(appId: string, slotId: number, workerEpoch: number): boolean {
    if (typeof appId !== 'string' || appId.length === 0 || !validSlot(slotId, workerEpoch) ||
        this.writers.has(appId) || workerEpoch <= (this.exitedEpochs.get(slotId) ?? 0)) { return false }
    this.writers.set(appId, { slotId: slotId, workerEpoch: workerEpoch, dispatched: false })
    return true
  }

  dispatch(appId: string, slotId: number, workerEpoch: number): boolean {
    const writer = this.writers.get(appId)
    if (writer === undefined || writer.slotId !== slotId || writer.workerEpoch !== workerEpoch ||
        writer.dispatched) { return false }
    writer.dispatched = true
    return true
  }

  release(appId: string, slotId: number, workerEpoch: number): void {
    const writer = this.writers.get(appId)
    if (writer !== undefined && writer.slotId === slotId && writer.workerEpoch === workerEpoch &&
        !writer.dispatched) { this.writers.delete(appId) }
  }

  onNativeExit(slotId: number, workerEpoch: number): void {
    if (!validSlot(slotId, workerEpoch)) { return }
    if (workerEpoch > (this.exitedEpochs.get(slotId) ?? 0)) { this.exitedEpochs.set(slotId, workerEpoch) }
    this.writers.forEach((writer: FixtureWriterSlot, appId: string): void => {
      if (writer.slotId === slotId && writer.workerEpoch === workerEpoch) { this.writers.delete(appId) }
    })
  }
}
