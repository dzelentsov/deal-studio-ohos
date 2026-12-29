import type { DrawRequest, SceneDraw } from './Messages'
import type { VeraUiNode } from '../../vera/VeraUi'
import type { GfxOp } from '../../vera/VeraGfx'
import type { WorldSpec } from '../../vera/VeraScene'
import { attempt, chain } from './HostTurnResult'

/** The actor surface a frame is built from. FrameBuilder is the only caller of these methods. */
export interface FrameActor {
  view(reconcileTickers?: boolean): VeraUiNode | null | Promise<VeraUiNode | null>
  draw(entry: string): GfxOp[] | Promise<GfxOp[]>
  buildScene(entry: string): WorldSpec | Promise<WorldSpec>
}

/**
 * What FrameBuilder needs from its host, as plain functions so a host passes lambdas and no subclass is needed.
 * mark(kind) sets the host's read marker and returns the previous one; the *Alive functions say whether the
 * actor and delivery owner are still current; drawn reports one finished draw to the trace.
 */
export class FrameBuildHooks {
  readonly mark: (kind: string) => string
  readonly drawAlive: () => boolean
  readonly buildAlive: () => boolean
  readonly deliveryAlive: () => boolean
  readonly drawn: (nodeId: number, result: 'OK' | 'ERROR') => void

  constructor(mark: (kind: string) => string, drawAlive: () => boolean, buildAlive: () => boolean,
      deliveryAlive: () => boolean, drawn: (nodeId: number, result: 'OK' | 'ERROR') => void) {
    this.mark = mark
    this.drawAlive = drawAlive
    this.buildAlive = buildAlive
    this.deliveryAlive = deliveryAlive
    this.drawn = drawn
  }
 }

export interface FrameContent {
  view: VeraUiNode | null
  gfx: Object[]
  scenes: SceneDraw[]
}

interface SurfaceGfx {
  nodeId: number
  surfaceRevision: number
  ops: GfxOp[]
}

/**
 * Builds one frame content from one working state. It runs inside the actor's render window, so view/draw/
 * buildScene execute against the turn's state. All output is the returned FrameContent; HostPublication owns
 * numbering, revisioning, caching and delivery.
 */
export class FrameBuilder {
  private hooks: FrameBuildHooks

  constructor(hooks: FrameBuildHooks) {
    this.hooks = hooks
  }

  /** Marks the host's read kind while run executes, so an actor-side error is attributed to view, draw or world. */
  private read<T>(kind: string, run: () => T | Promise<T>): T | Promise<T> {
    let previous = this.hooks.mark(kind)
    return attempt<T>(() => chain(run(), (value: T): T => {
      this.hooks.mark(previous)
      return value
    }), (error: Error): T => {
      this.hooks.mark(previous)
      throw error
    })
  }

  view(actor: FrameActor, reconcileTickers: boolean = true): VeraUiNode | null | Promise<VeraUiNode | null> {
    return this.read('view', () => actor.view(reconcileTickers))
  }

  draws(actor: FrameActor, draws: DrawRequest[]): Object[] | Promise<Object[]> {
    let gfx: Object[] = []
    let current: DrawRequest | null = null
    let next = (index: number): void | Promise<void> => {
      for (let i = index; i < draws.length; i++) {
        if (!this.hooks.drawAlive()) { return }
        let draw = draws[i]
        current = draw
        let ops = this.read('draw', () => actor.draw(draw.entry))
        let append = (value: GfxOp[]): void => {
          let item: SurfaceGfx = { nodeId: draw.nodeId, surfaceRevision: draw.surfaceRevision, ops: value }
          gfx.push(item)
          this.hooks.drawn(draw.nodeId, 'OK')
        }
        if (ops instanceof Promise) {
          return chain(ops, (value: GfxOp[]) => {
            append(value)
            return next(i + 1)
          })
        }
        append(ops)
      }
    }
    return attempt<Object[]>(() => chain(next(0), (): Object[] => gfx), (error: Error): Object[] => {
      if (this.hooks.deliveryAlive() && current !== null) { this.hooks.drawn(current.nodeId, 'ERROR') }
      throw error
    })
  }

  content(actor: FrameActor, view: VeraUiNode | null, gfx: Object[]): FrameContent | Promise<FrameContent> {
    let scenes: SceneDraw[] = []
    let nodes: VeraUiNode[] = view === null ? [] : [view]
    let nextId = 1
    let build = (): void | Promise<void> => {
      while (nodes.length > 0) {
        if (!this.hooks.buildAlive()) { return }
        let node = nodes.pop()!
        node.id = nextId++
        for (let index = node.children.length - 1; index >= 0; index--) { nodes.push(node.children[index]) }
        if (node.kind === 'world') {
          if (!this.hooks.deliveryAlive()) { return }
          let spec = this.read('world', () => actor.buildScene(node.label))
          let nodeId = node.id
          if (spec instanceof Promise) {
            return chain(spec, (value: WorldSpec) => {
              if (!this.hooks.deliveryAlive()) { return }
              let scene: SceneDraw = { nodeId: nodeId, spec: value }
              scenes.push(scene)
              return build()
            })
          }
          let scene: SceneDraw = { nodeId: nodeId, spec: spec }
          scenes.push(scene)
        }
      }
    }
    return chain(build(), (): FrameContent => {
      let result: FrameContent = { view: view, gfx: gfx, scenes: scenes }
      return result
    })
  }
}
