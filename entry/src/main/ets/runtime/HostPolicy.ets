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

/** Worker protocol version of §5.1/§5.2; a HELLO with any other value ends the slot with PROTOCOL_MISMATCH. */
export const PROTOCOL_VERSION: number = 2

/** Slot timeouts of §5.1/§13.3. */
export const SLOT_START_TIMEOUT_MS: number = 5000
export const GRACEFUL_TERMINATE_TIMEOUT_MS: number = 2000
/** Diagnostic only: after this the slot is reported stuck; it never becomes TERMINATED without onexit (P-1). */
export const FORCE_TERMINATE_TIMEOUT_MS: number = 5000
export const IDLE_WORKER_TTL_MS: number = 30000

/** §5.1/§5.4 placement: one current Worker; quarantined Workers leave placement and are capped at 1. */
export const MAX_WORKERS: number = 1
export const MAX_QUARANTINED_SLOTS: number = 1
