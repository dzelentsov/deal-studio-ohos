/**
 * Effect targets the runtime matches by name.
 *
 * A pure constant so AppActor can name the target without importing
 * VeraSource, which pulls NetworkKit into the Worker graph.
 */
export const SOURCE_TARGET: string = 'Vera.Source.fetch'
