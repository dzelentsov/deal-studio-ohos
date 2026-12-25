import { util } from '@kit.ArkTS'
import type { SceneDraw, UiFrame } from './Messages'
import { decodeGfxOpsStrict, encodeGfxOps } from '../../vera/GfxPaint'
import type { GfxOp } from '../../vera/GfxPaint'
import { MAX_GFX_DEPTH } from '../../vera/VeraGfx'
import { VeraUiNode } from '../../vera/VeraUi'

const TREE_VERSION = 2
const MAX_TREE_DEPTH = 8

export const FRAME_TREE_FIELDS: readonly string[] = [
  'screenId', 'style', 'text', 'source', 'alt', 'action', 'eventValue', 'enabled', 'commands', 'spinPeriodMs',
  'label', 'tickerId', 'columns', 'value', 'checked', 'minimum', 'maximum', 'options', 'series', 'bars',
  'series2', 'series2Style', 'seriesLabel', 'series2Label', 'categories', 'numberValue', 'prefix', 'suffix',
  'minimumDigits', 'decimals', 'step', 'icon', 'keyboardType', 'required', 'requiredMessage', 'minLength',
  'minLengthMessage', 'maxLength', 'maxLengthMessage', 'pattern', 'patternMessage', 'email', 'emailMessage'
]
const FIELD_TYPES: string =
  'ssssssnbsn' + 'ssnsbnnSNb' + 'NsssSnssnn' + 'nssbsnsnss' + 'sbs'
const FIELD_BITS: number[] = FRAME_TREE_FIELDS.map((_key: string, index: number): number => Math.pow(2, index))
const MASK_LIMIT = Math.pow(2, FRAME_TREE_FIELDS.length)
const UI_NODE_DEFAULTS = new VeraUiNode() as Object as Record<string, Object>
const FIELD_DEFAULTS: Object[] = FRAME_TREE_FIELDS.map((key: string): Object => UI_NODE_DEFAULTS[key])

function integer(value: Object, min: number, max: number): boolean {
  return typeof value === 'number' && Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max
}

function badTree(): Error { return new Error('Invalid Worker frame tree') }

function wireNumber(value: Object): Object {
  if (typeof value !== 'number' || !Number.isFinite(value)) { throw badTree() }
  return value === 0 && 1 / (value as number) === Number.NEGATIVE_INFINITY ? '-0' : value
}

function treeNumber(value: Object): number {
  if (value === '-0') { return -0 }
  if (typeof value !== 'number' || !Number.isFinite(value)) { throw badTree() }
  return value as number
}

export function encodeFrameTree(root: Object, firstId: number = 1): string {
  const strings: string[] = []
  const interned = new Map<string, number>()
  const records: Object[][] = []
  const intern = (value: Object): number => {
    if (typeof value !== 'string') { throw badTree() }
    let text = value as string
    let index = interned.get(text)
    if (index !== undefined) { return index }
    index = strings.length
    strings.push(text)
    interned.set(text, index)
    return index
  }
  const visit = (item: Object, depth: number): void => {
    if (item === null || typeof item !== 'object' || Array.isArray(item) || depth > MAX_TREE_DEPTH) { throw badTree() }
    let node = item as Record<string, Object>
    if (node['id'] !== firstId + records.length) { throw badTree() }
    let record: Object[] = [intern(node['kind']), 0, 0]
    let mask = 0
    let absent = 0
    for (let i = 0; i < FRAME_TREE_FIELDS.length; i++) {
      let value = node[FRAME_TREE_FIELDS[i]]
      if (value === undefined) { absent += FIELD_BITS[i]; continue }
      let defaultValue = FIELD_DEFAULTS[i]
      if ((value === defaultValue && (value !== 0 || 1 / (value as number) !== Number.NEGATIVE_INFINITY)) ||
          (Array.isArray(value) && (value as Object[]).length === 0 && Array.isArray(defaultValue))) { continue }
      let type = FIELD_TYPES.charAt(i)
      if (type === 's') { record.push(intern(value)) }
      else if (type === 'n') { record.push(wireNumber(value)) }
      else if (type === 'b' && typeof value === 'boolean') { record.push(value) }
      else if (type === 'S' && Array.isArray(value)) { record.push((value as Object[]).map(intern)) }
      else if (type === 'N' && Array.isArray(value)) { record.push((value as Object[]).map(wireNumber)) }
      else { throw badTree() }
      mask += FIELD_BITS[i]
    }
    record[1] = mask
    record[2] = absent
    let children = node['children']
    if (children !== undefined && !Array.isArray(children)) { throw badTree() }
    record.push(children === undefined ? -1 : (children as Object[]).length)
    records.push(record)
    if (children !== undefined) {
      for (let child of children as Object[]) { visit(child, depth + 1) }
    }
  }
  visit(root, 0)
  const packet: Object[] = [TREE_VERSION, strings, records]
  return JSON.stringify(packet)
}

export function decodeFrameTree(encoded: string, firstId: number = 1): Object {
  let packet = JSON.parse(encoded) as Object[]
  if (!Array.isArray(packet) || packet.length !== 3 || packet[0] !== TREE_VERSION ||
      !Array.isArray(packet[1]) || !Array.isArray(packet[2])) { throw badTree() }
  let strings = packet[1] as Object[]
  let records = packet[2] as Object[]
  for (let text of strings) { if (typeof text !== 'string') { throw badTree() } }
  let cursor = 0
  const lookup = (index: Object): string => {
    if (!integer(index, 0, strings.length - 1)) { throw badTree() }
    return strings[index as number] as string
  }
  const visit = (depth: number): Object => {
    if (depth > MAX_TREE_DEPTH || cursor >= records.length) { throw badTree() }
    let id = firstId + cursor
    let row = records[cursor++] as Object[]
    if (!Array.isArray(row) || row.length < 4 || !integer(row[1], 0, MASK_LIMIT - 1) ||
        !integer(row[2], 0, MASK_LIMIT - 1)) { throw badTree() }
    let node: Record<string, Object> = {}
    node['id'] = id
    node['kind'] = lookup(row[0])
    let mask = row[1] as number
    let absent = row[2] as number
    let offset = 3
    for (let i = 0; i < FRAME_TREE_FIELDS.length; i++) {
      let bit = FIELD_BITS[i]
      let present = mask !== 0 && Math.floor(mask / bit) % 2 !== 0
      if (absent !== 0 && Math.floor(absent / bit) % 2 !== 0) {
        if (present) { throw badTree() }
        continue
      }
      let key = FRAME_TREE_FIELDS[i]
      if (!present) {
        let defaultValue = FIELD_DEFAULTS[i]
        if (Array.isArray(defaultValue)) { node[key] = [] }
        else { node[key] = defaultValue }
        continue
      }
      if (offset >= row.length - 1) { throw badTree() }
      let value = row[offset++]
      let type = FIELD_TYPES.charAt(i)
      if (type === 's') { node[key] = lookup(value) }
      else if (type === 'n') { node[key] = treeNumber(value) }
      else if (type === 'b' && typeof value === 'boolean') { node[key] = value }
      else if (type === 'S' && Array.isArray(value)) { node[key] = (value as Object[]).map(lookup) }
      else if (type === 'N' && Array.isArray(value)) { node[key] = (value as Object[]).map(treeNumber) }
      else { throw badTree() }
    }
    if (offset !== row.length - 1 || !integer(row[offset], -1, records.length - cursor)) { throw badTree() }
    let count = row[offset] as number
    if (count >= 0) {
      let children: Object[] = []
      for (let i = 0; i < count; i++) { children.push(visit(depth + 1)) }
      node['children'] = children
    }
    return node
  }
  let root = visit(0)
  if (cursor !== records.length) { throw badTree() }
  return root
}

interface FrameGfxSection {
  nodeId: number
  surfaceRevision: number
  ops: GfxOp[]
}

export function encodeFrameGfx(sections: Object[]): string {
  let parts: string[] = []
  for (let item of sections) {
    let draw = item as FrameGfxSection
    let ops = encodeGfxOps(draw.ops)
    parts.push(draw.nodeId.toString(), ':', draw.surfaceRevision.toString(), ':', ops.length.toString(), ':', ops)
  }
  return parts.join('')
}

function visitFrameGfx(encoded: string, visit: (nodeId: number, revision: number, text: string,
    start: number, end: number) => void): void {
  let offset = 0
  let readNumber = (): number => {
    let end = encoded.indexOf(':', offset)
    if (end < 0 || end - offset > 16) { throw new Error('Invalid Worker frame gfx') }
    let text = encoded.substring(offset, end)
    let value = Number(text)
    if (!integer(value, 0, Number.MAX_SAFE_INTEGER) || value.toString() !== text) {
      throw new Error('Invalid Worker frame gfx')
    }
    offset = end + 1
    return value
  }
  while (offset < encoded.length) {
    let start = offset
    let nodeId = readNumber()
    let surfaceRevision = readNumber()
    let length = readNumber()
    if (nodeId === 0 || length < 2 || length > encoded.length - offset) { throw new Error('Invalid Worker frame gfx') }
    let text = encoded.substring(offset, offset + length)
    offset += length
    visit(nodeId, surfaceRevision, text, start, offset)
  }
}

export function decodeFrameGfx(encoded: string): Object[] {
  let result: Object[] = []
  visitFrameGfx(encoded, (nodeId, surfaceRevision, text): void => {
    let ops = decodeGfxOpsStrict(text, MAX_GFX_DEPTH)
    let draw: FrameGfxSection = { nodeId, surfaceRevision, ops }
    result.push(draw)
  })
  return result
}

export function mergeFrameGfx(previous: string, incoming: string): string {
  if (previous === '' || incoming === '') { return previous === '' ? incoming : previous }
  let sections = new Map<number, string>()
  let add = (encoded: string): void => visitFrameGfx(encoded, (nodeId, _revision, _text, start, end): void => {
    sections.set(nodeId, encoded.substring(start, end))
  })
  add(previous)
  add(incoming)
  return Array.from(sections.values()).join('')
}

export function frameFits(frame: FrameEnvelope, maxBytes: number): boolean {
  // `scenes` is serialized into the same Worker frame envelope as the tree and gfx.
  let units = frame.payload.length + frame.gfx.length + frame.scenes.length
  if (units <= maxBytes / 3) { return true }
  if (units > maxBytes) { return false }
  let encoder = new util.TextEncoder()
  return encoder.encodeInto(frame.payload).length + encoder.encodeInto(frame.gfx).length +
    encoder.encodeInto(frame.scenes).length <= maxBytes
}

@Sendable
export class FrameEnvelope {
  readonly type: string = 'FRAME'
  readonly entry: string = 'view'
  readonly subtype: string = ''
  appId: string = ''
  spawnId: string = ''
  vmGeneration: number = 0
  frameSeq: number = 0
  appliedSeq: number = 0
  reveal: boolean = false
  payload: string = ''
  gfx: string = ''
  timing: string = ''
  runtimeMode: string = ''
  stateRevision: number = 0
  scenes: string = ''
}

export function encodeWorkerFrame(frame: UiFrame, spawnId: string): FrameEnvelope {
  let wire = new FrameEnvelope()
  wire.appId = frame.appId
  wire.spawnId = spawnId
  wire.vmGeneration = frame.vmGeneration
  wire.frameSeq = frame.frameSeq
  wire.appliedSeq = frame.appliedSeq
  wire.reveal = frame.reveal
  wire.payload = frame.view === null ? '' : encodeFrameTree(frame.view)
  wire.gfx = encodeFrameGfx(frame.gfx)
  wire.timing = frame.timing.join(',')
  wire.runtimeMode = frame.runtimeMode
  wire.stateRevision = frame.stateRevision
  wire.scenes = frame.scenes === undefined ? '' : JSON.stringify(frame.scenes)
  return wire
}

export function decodeWorkerFrame(message: Object): UiFrame | null {
  try {
    if (message === null || typeof message !== 'object' || Array.isArray(message)) { return null }
    let raw = message as Record<string, Object>
    if (raw['type'] !== 'FRAME' || raw['entry'] !== 'view' || raw['subtype'] !== '') { return null }
    let appId = raw['appId']
    let vmGeneration = raw['vmGeneration']
    let frameSeq = raw['frameSeq']
    let appliedSeq = raw['appliedSeq']
    let reveal = raw['reveal']
    let gfx = raw['gfx']
    let timing = raw['timing']
    let runtimeMode = raw['runtimeMode']
    let stateRevision = raw['stateRevision']
    if (typeof appId !== 'string' || appId.length === 0 ||
        typeof vmGeneration !== 'number' || !Number.isSafeInteger(vmGeneration) || vmGeneration < 1 ||
        typeof frameSeq !== 'number' || !Number.isSafeInteger(frameSeq) || frameSeq < 1 ||
        typeof appliedSeq !== 'number' || !Number.isSafeInteger(appliedSeq) || appliedSeq < 0 ||
        typeof reveal !== 'boolean' || typeof gfx !== 'string' || typeof timing !== 'string' ||
        (runtimeMode !== 'PREVIEW' && runtimeMode !== 'LIVE_EPHEMERAL' && runtimeMode !== 'LIVE_PERSISTENT') ||
        typeof stateRevision !== 'number' || !Number.isFinite(stateRevision)) {
      return null
    }
    let payload = raw['payload']
    if (typeof payload !== 'string') { return null }
    let view = payload === '' ? null : decodeFrameTree(payload as string)
    let sceneText = raw['scenes']
    if (typeof sceneText !== 'string') { return null }
    let scenes = sceneText === '' ? undefined : JSON.parse(sceneText as string) as SceneDraw[]
    if (scenes !== undefined && !Array.isArray(scenes)) { return null }
    let timingText = timing as string
    let samples = timingText === '' ? [] : timingText.split(',').map((sample: string): number => {
      let value = Number(sample)
      if (!Number.isFinite(value) || value.toString() !== sample) { throw new Error('Invalid Worker frame timing') }
      return value
    })
    let frame: UiFrame = {
      appId: appId as string, vmGeneration: vmGeneration as number, frameSeq: frameSeq as number,
      appliedSeq: appliedSeq as number, reveal: reveal as boolean,
      view: view === null || view === undefined ? null : view as Object,
      gfx: decodeFrameGfx(gfx as string),
      timing: samples,
      runtimeMode: runtimeMode as 'PREVIEW' | 'LIVE_EPHEMERAL' | 'LIVE_PERSISTENT',
      stateRevision: stateRevision as number,
      scenes
    }
    return frame
  } catch (_) {
    return null
  }
}
