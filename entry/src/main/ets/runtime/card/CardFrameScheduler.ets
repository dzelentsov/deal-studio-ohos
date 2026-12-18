import { systemDateTime } from '@kit.BasicServicesKit'
import { createWidgetFrameBudget, WidgetFrameBudget, WidgetFrameError } from '../WidgetFrameBuilder'

interface FrameTask {
  immediate: boolean
  run: () => void
}

const frameTasks: FrameTask[] = []
let frameTasksRunning: boolean = false
let chargedFrameMs: number = 0
let frameChargeTimer: number = -1
const WIDGET_REFRESH_DEADLINE_MS: number = 100
const WIDGET_UI_SLICE_MS: number = 8

export function frameNow(): number { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) }

export function frameChargeMs(): number { return chargedFrameMs }

async function drainFrameTasks(): Promise<void> {
  try {
    while (frameTasks.length > 0) {
      if (chargedFrameMs >= WIDGET_UI_SLICE_MS) {
        await new Promise<void>((resolve): void => { setTimeout(resolve, 0) })
        chargedFrameMs = 0
      }
      let priority = frameTasks.findIndex((task: FrameTask): boolean => task.immediate)
      let task = frameTasks.splice(priority >= 0 ? priority : 0, 1)[0]
      task.run()
    }
  } finally {
    frameTasksRunning = false
  }
}

export function frameTask<T>(work: (budget: WidgetFrameBudget, started: number) => T, current: () => boolean,
    immediate: boolean, accepted?: (result: T) => void, failed?: (error: Error) => void): Promise<T> {
  return new Promise<T>((resolve, reject): void => {
    frameTasks.push({ immediate: immediate, run: (): void => {
      let started = frameNow()
      try {
        if (!current()) { throw new Error('Widget refresh superseded') }
        let budget = createWidgetFrameBudget({ deadlineMs: WIDGET_REFRESH_DEADLINE_MS, now: frameNow })
        let result = work(budget, started)
        if (!current()) { throw new Error('Widget refresh superseded') }
        if (frameNow() - started >= WIDGET_REFRESH_DEADLINE_MS) { throw new WidgetFrameError('OVERRUN') }
        if (accepted !== undefined) { accepted(result) }
        resolve(result)
      } catch (error) {
        if (failed !== undefined) { failed(error as Error) }
        reject(error as Error)
      }
      finally {
        chargedFrameMs += Math.max(0, frameNow() - started)
        if (chargedFrameMs > 0 && frameChargeTimer < 0) {
          frameChargeTimer = setTimeout((): void => {
            frameChargeTimer = -1
            chargedFrameMs = 0
          }, 0)
        }
      }
    } })
    if (!frameTasksRunning) {
      frameTasksRunning = true
      Promise.resolve().then(drainFrameTasks)
    }
  })
}
