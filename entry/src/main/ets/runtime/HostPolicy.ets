/** Host policy values of spec §5.1. Stage 2 fills the rest as the steps need them. */
export interface HostPolicy {
  maxMessageBytes: number
}

/** 256 KiB: applies to frames (payload plus gfx); control messages are far smaller. */
export const HOST_POLICY: HostPolicy = {
  maxMessageBytes: 256 * 1024
}
