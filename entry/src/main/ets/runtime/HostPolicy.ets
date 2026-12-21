/** Host policy values of spec §5.1. Stage 2 fills the rest as the steps need them. */
export interface HostPolicy {
  maxMessageBytes: number
  slowTickerThresholdMs: number
}

/** 256 KiB: applies to frames (payload plus gfx); control messages are far smaller. */
export const HOST_POLICY: HostPolicy = {
  maxMessageBytes: 256 * 1024,
  slowTickerThresholdMs: 500
}

export const SURFACE_FRAME_ELAPSED_CAP_MS: number = 100
export const SURFACE_RESUME_ELAPSED_CAP_MS: number = 1000
/** A TICK_DUE request not completed in time is dropped; ticker elapsed stays accumulated. */
export const TICK_FLUSH_TIMEOUT_MS: number = 2000
