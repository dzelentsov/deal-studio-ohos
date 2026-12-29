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

/** Worker mailbox credits of §6.3: UI-origin non-critical and critical partitions. */
export const MAILBOX_INPUT_SLOTS: number = 224
export const MAILBOX_CRITICAL_SLOTS: number = 16
export const MAILBOX_WORKER_TICK_SLOTS: number = 16
export const MAX_PENDING_EFFECTS: number = 256
/** §11.1: a further ordinary barrier is refused; RELEASE stays admissible. */
export const MAX_PENDING_BARRIERS: number = 32
export const MAX_PENDING_TICK_REQUESTS: number = 256

/** Worker protocol version of §5.1/§5.2; a HELLO with any other value ends the slot with PROTOCOL_MISMATCH. */
export const PROTOCOL_VERSION: number = 2

/** Slot timeouts of §5.1/§13.3. */
export const SLOT_START_TIMEOUT_MS: number = 5000
export const GRACEFUL_TERMINATE_TIMEOUT_MS: number = 2000
/** Diagnostic only: after this the slot is reported stuck; it never becomes TERMINATED without onexit (P-1). */
export const FORCE_TERMINATE_TIMEOUT_MS: number = 5000
export const IDLE_WORKER_TTL_MS: number = 30000
/** §7.3: an actor with no leases stays IDLE for 5 s before QUIESCE; a compatible acquire cancels it. */
export const WORKER_IDLE_GRACE_MS: number = 5000
export const FRAME_GATE_TIMEOUT_MS: number = 2000
export const MAX_HELD_FRAME_MESSAGES: number = 256
export const FRAME_OVERSIZE_WARNING_MS: number = 5000

/** §5.1/§5.4 placement: one current Worker; quarantined Workers leave placement and are capped at 1. */
export const MAX_WORKERS: number = 1
/** §5.1: the ninth new actor is refused; HostRouter then places it on InProcessHost (§5.4). */
export const MAX_ACTORS_PER_WORKER: number = 8
export const MAX_QUARANTINED_SLOTS: number = 1
