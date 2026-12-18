/**
 * Byte limits shared by the UI host and (from Stage 2) the Worker.
 *
 * Kept in its own module so the actor and the state stack can enforce them
 * without importing ProjectStore, which is UI-side code.
 */
export const STATE_MAX_BYTES: number = 1048576
