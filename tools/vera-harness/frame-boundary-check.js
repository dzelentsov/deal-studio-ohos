'use strict'
// Frame boundary guard (Stage 2, step 1; spec 4.2 and 12.1).
//  A. Host-side code never calls actor.view()/draw()/buildScene(); only FrameBuilder does. The one allowed
//     host-side call is builder.view(...), which goes through FrameBuilder.
//  B. AppActor, ActorPorts, FrameBuilder and everything under runtime/shared import no host, publication or
//     UI module. Direct imports only, type imports included.
const fs = require('node:fs')
const path = require('node:path')
const ts = require(process.env.VERA_TYPESCRIPT_PATH || 'typescript')
const root = path.resolve(process.env.VERA_SOURCE_ROOT || path.join(__dirname, '../../entry/src/main/ets'))

const FRAME_CALLS = ['view', 'draw', 'buildScene']
const HOST_SIDE_FILES = ['runtime/HostPublication.ets', 'runtime/InProcessHost.ets', 'runtime/HostRecords.ets',
  'runtime/HostWidgetEvents.ets']
const ACTOR_SIDE_FILES = ['runtime/AppActor.ets', 'runtime/shared/ActorPorts.ets', 'runtime/shared/FrameBuilder.ets']
const FORBIDDEN_IMPORTS = [/(^|\/)InProcessHost$/, /(^|\/)HostPublication$/, /(^|\/)HostRecords$/,
  /(^|\/)HostWidgetEvents$/, /(^|\/)ExecutionHost$/, /(^|\/)host\//, /(^|\/)components\//, /^@kit\.ArkUI/, /^@ohos\.arkui/]

const isHostSide = file => HOST_SIDE_FILES.includes(file) || file.startsWith('runtime/host/')
const isActorSide = file => ACTOR_SIDE_FILES.includes(file) || file.startsWith('runtime/shared/')

function listEts(dir, base = dir, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) listEts(full, base, out)
    else if (entry.name.endsWith('.ets')) out.push(path.relative(base, full).split(path.sep).join('/'))
  }
  return out
}

// files: Map<relative path, source text>. Returns { violations, debt }.
function scan(files) {
  const violations = [], debt = []
  for (const [file, text] of files) {
    const host = isHostSide(file), actor = isActorSide(file)
    if (!host && !actor) continue
    const source = ts.createSourceFile(file, text, ts.ScriptTarget.ES2020, true)
    const visit = node => {
      if (actor && (ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) && node.moduleSpecifier &&
          ts.isStringLiteral(node.moduleSpecifier)) {
        const specifier = node.moduleSpecifier.text
        if (FORBIDDEN_IMPORTS.some(pattern => pattern.test(specifier))) {
          violations.push(file + ': forbidden import ' + specifier)
        }
      }
      if (host && ts.isCallExpression(node) && ts.isPropertyAccessExpression(node.expression) &&
          FRAME_CALLS.includes(node.expression.name.text)) {
        const name = node.expression.name.text, receiver = node.expression.expression.getText()
        if (!(name === 'view' && receiver === 'builder')) {
          violations.push(file + ': host-side call ' + receiver + '.' + name + '(); frame content comes from FrameBuilder')
        }
      }
      ts.forEachChild(node, visit)
    }
    visit(source)
  }
  return { violations, debt }
}

function load() {
  const files = new Map()
  for (const file of listEts(path.join(root, 'runtime'), root)) files.set(file, fs.readFileSync(path.join(root, file), 'utf8'))
  return files
}

function probes(files) {
  const expect = (name, mutate, pattern) => {
    const copy = new Map(files)
    mutate(copy)
    const { violations } = scan(copy)
    if (!violations.some(item => pattern.test(item))) throw Error('guard missed probe: ' + name)
  }
  const append = (file, text) => copy => copy.set(file, copy.get(file) + '\n' + text)
  expect('direct view() in HostPublication', append('runtime/HostPublication.ets', 'function f(a) { return a.view() }'),
    /HostPublication.*host-side call a\.view/)
  expect('draw() in InProcessHost', append('runtime/InProcessHost.ets', 'function f(a) { return a.draw("x") }'),
    /InProcessHost.*host-side call a\.draw/)
  expect('buildScene() in HostWidgetEvents', append('runtime/HostWidgetEvents.ets', 'function f(a) { return a.buildScene("x") }'),
    /HostWidgetEvents.*host-side call a\.buildScene/)
  expect('AppActor imports HostPublication', append('runtime/AppActor.ets', "import type { HostPublication } from './HostPublication'"),
    /AppActor.*forbidden import \.\/HostPublication/)
  expect('ActorPorts imports UI', append('runtime/shared/ActorPorts.ets', "import type { VeraPreview } from '../../components/VeraPreview'"),
    /ActorPorts.*forbidden import/)
  expect('shared imports InProcessHost', append('runtime/shared/Messages.ets', "import type { InProcessHost } from '../InProcessHost'"),
    /Messages.*forbidden import/)
  const ok = new Map(files)
  ok.set('runtime/HostPublication.ets', ok.get('runtime/HostPublication.ets') + '\nfunction g(builder, a) { return builder.view(a) }')
  if (scan(ok).violations.some(item => /builder/.test(item))) throw Error('guard rejected builder.view()')
}

const files = load()
const { violations, debt } = scan(files)
for (const item of debt) console.log('known debt: ' + item)
if (violations.length > 0) {
  for (const item of violations) console.error('FAIL ' + item)
  process.exit(1)
}
probes(files)
console.log('frame-boundary-check: ok (' + files.size + ' runtime files scanned; 7 mutation probes)')
