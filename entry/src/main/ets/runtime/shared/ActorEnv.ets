/** Clock, randomness and timers an AppActor may use; tests substitute a virtual clock. */
export interface ActorEnv {
  now(): number
  random(): number
  startTimer(id: string, intervalMs: number, cb: () => void): void
  stopTimer(id: string): void
}

export class RealActorEnv implements ActorEnv {
  private timers: Map<string, number> = new Map<string, number>()
  private clock: () => number

  constructor(clock: () => number = () => Date.now()) { this.clock = clock }

  now(): number { return this.clock() }
  random(): number { return Math.random() }

  startTimer(id: string, intervalMs: number, cb: () => void): void {
    this.stopTimer(id)
    if (!(intervalMs > 0) || !Number.isFinite(intervalMs)) { return }
    this.timers.set(id, setInterval(cb, intervalMs))
  }

  stopTimer(id: string): void {
    let timer: number | undefined = this.timers.get(id)
    if (timer === undefined) { return }
    clearInterval(timer)
    this.timers.delete(id)
  }

  dispose(): void {
    for (let id of Array.from(this.timers.keys())) { this.stopTimer(id) }
  }
}

class VirtualTimer {
  interval: number
  cb: () => void
  next: number

  constructor(interval: number, cb: () => void, next: number) {
    this.interval = interval
    this.cb = cb
    this.next = next
  }
}

/** Deterministic ActorEnv for harnesses: advance(ms) fires due timers in order, and random is seeded. */
export class VirtualActorEnv implements ActorEnv {
  private current: number
  private seed: number
  private timers: Map<string, VirtualTimer> = new Map<string, VirtualTimer>()

  constructor(now: number = 0, seed: number = 1) {
    this.current = now
    this.seed = seed === 0 ? 1 : seed
  }

  now(): number { return this.current }
  random(): number {
    this.seed ^= this.seed << 13
    this.seed ^= this.seed >>> 17
    this.seed ^= this.seed << 5
    return (this.seed >>> 0) / 4294967296
  }

  startTimer(id: string, intervalMs: number, cb: () => void): void {
    this.stopTimer(id)
    if (!(intervalMs > 0) || !Number.isFinite(intervalMs)) { return }
    this.timers.set(id, new VirtualTimer(intervalMs, cb, this.current + intervalMs))
  }

  stopTimer(id: string): void { this.timers.delete(id) }

  /** Fire every timer whose next deadline is within the interval, then end exactly at now + ms. */
  advance(ms: number): void {
    if (!(ms > 0) || !Number.isFinite(ms)) { return }
    let target: number = this.current + ms
    while (true) {
      let chosen: string = ''
      let chosenTimer: VirtualTimer | null = null
      let at: number = Infinity
      this.timers.forEach((timer: VirtualTimer, id: string): void => {
        if (timer.next <= target && timer.next < at) { at = timer.next; chosen = id; chosenTimer = timer }
      })
      if (chosenTimer === null) { break }
      let timer: VirtualTimer = chosenTimer as VirtualTimer
      this.current = timer.next
      timer.next += timer.interval
      timer.cb()
    }
    this.current = target
  }

  dispose(): void { this.timers.clear() }
}
