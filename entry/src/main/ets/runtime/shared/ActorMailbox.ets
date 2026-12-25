export class ActorMailbox<T> {
  private queue: T[] = []

  get length(): number { return this.queue.length }

  push(entry: T): void { this.queue.push(entry) }

  shift(): T | undefined { return this.queue.shift() }

  peek(): T | undefined { return this.queue[0] }

  clear(): void { this.queue.length = 0 }

  snapshot(): T[] { return this.queue.slice() }

  find(matches: (entry: T) => boolean): T | undefined { return this.queue.find(matches) }

  findInTail(within: (entry: T) => boolean, matches: (entry: T) => boolean): T | undefined {
    for (let i = this.queue.length - 1; i >= 0; i--) {
      let entry = this.queue[i]
      if (!within(entry)) { break }
      if (matches(entry)) { return entry }
    }
    return undefined
  }

  extract(matches: (entry: T) => boolean): T[] {
    let removed: T[] = []
    let retained: T[] = []
    for (let entry of this.queue) {
      if (matches(entry)) { removed.push(entry) } else { retained.push(entry) }
    }
    this.queue = retained
    return removed
  }
}
