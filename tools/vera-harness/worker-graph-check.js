#!/usr/bin/env node
/**
 * Worker runtime dependency-graph guard.
 *
 * Checks the runtime-import closure of the modules assigned to the future
 * Worker runtime. It is deliberately dependency-free: only Node built-ins are
 * used, so it can run in the repository harness without installing packages.
 *
 * By default this command runs its regression tests and then scans the project:
 *
 *   node tools/vera-harness/worker-graph-check.js
 *
 * Other modes:
 *   node tools/vera-harness/worker-graph-check.js --self-test
 *   node tools/vera-harness/worker-graph-check.js --scan-only
 *   node tools/vera-harness/worker-graph-check.js --source-root <ets-root>
 *   node tools/vera-harness/worker-graph-check.js --print-files
 *
 * The source root is the directory containing runtime/, vera/, pages/, etc.
 * Type-only imports are checked for resolution but are not traversed: they are
 * erased from the emitted runtime graph. Runtime imports, side-effect imports,
 * re-exports, literal dynamic imports and literal require() calls are traversed.
 * Non-literal dynamic imports/require() calls fail closed because their target
 * cannot be established statically.
 *
 * IMPORTANT: an allowlisted platform module is only an explicit policy
 * exception. This checker does not prove that every API exported by that module
 * is legal/supported in a ThreadWorker. API-level Worker compatibility still
 * requires HarmonyOS documentation/build/device verification.
 */
'use strict'

const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const os = require('node:os')

const DEFAULT_SOURCE_ROOT = path.resolve(__dirname, '../../entry/src/main/ets')

// Keep this list narrow and intentional. These are the platform modules
// currently used by the proposed Worker graph; new imports require review.
const ALLOWED_PLATFORM_IMPORTS = new Set([
  '@kit.ArkTS',
  '@kit.BasicServicesKit',
  '@kit.CoreFileKit',
  '@kit.CryptoArchitectureKit',
  '@kit.PerformanceAnalysisKit',
  '@ohos.fileio',
  '@ohos.worker'
])

// These are host/UI implementations or render-pipeline modules, not Actor/VM
// runtime dependencies. Match source-root-relative, slash-normalized paths.
const FORBIDDEN_PATH_RULES = [
  { label: 'ProjectStore implementation', test: p => p === 'vera/ProjectStore.ets' },
  { label: 'UI-side StateServices implementation', test: p => p === 'runtime/ProjectStoreStateServices.ets' },
  { label: 'In-process host implementation', test: p => p === 'runtime/InProcessHost.ets' },
  { label: 'Host publication/rendering implementation', test: p => p === 'runtime/HostPublication.ets' },
  { label: 'Host widget-event implementation', test: p => p === 'runtime/HostWidgetEvents.ets' },
  { label: 'Host record implementation', test: p => p === 'runtime/HostRecords.ets' },
  { label: 'Host widget-chain implementation', test: p => p.startsWith('runtime/host/') },
  { label: 'Widget background/UI implementation', test: p => p === 'runtime/WidgetBackground.ets' },
  { label: 'Widget snapshot implementation', test: p => /^runtime\/WidgetSnapshot(?:Io|Store)\.ets$/.test(p) },
  { label: 'Widget state reader implementation', test: p => p === 'runtime/WidgetStateReader.ets' },
  { label: 'Widget action-port implementation', test: p => p === 'runtime/WidgetActionPort.ets' },
  { label: 'Card rendering scheduler', test: p => p.startsWith('runtime/card/') },
  { label: 'Widget frame builder/rendering', test: p => p === 'runtime/WidgetFrameBuilder.ets' },
  { label: 'Form updater', test: p => p === 'vera/FormUpdater.ets' },
  { label: 'Form-card frame/rendering implementation', test: p => p === 'vera/FormCardFrames.ets' },
  { label: 'Form-card publication implementation', test: p => p === 'vera/FormCardPublication.ets' },
  { label: 'Form ability', test: p => p.startsWith('formability/') },
  { label: 'Entry ability', test: p => p.startsWith('entryability/') },
  { label: 'Page/UI composition', test: p => p.startsWith('pages/') },
  { label: 'UI component', test: p => p.startsWith('components/') },
  { label: 'Widget view', test: p => p === 'widget/CardView.ets' || p.startsWith('widget/pages/') }
]

const FORBIDDEN_PLATFORM_RULES = [
  { label: 'ArkUI platform API', test: s => s === '@kit.ArkUI' || s.startsWith('@kit.ArkUI.') },
  { label: 'ArkUI platform API', test: s => s === '@ohos.arkui' || s.startsWith('@ohos.arkui.') }
]

// Future Worker runtime dependency roots. Keep the list explicit: if a new
// Worker-owned subsystem is introduced, add its entry module here deliberately.
const WORKER_ROOTS = [
  'runtime/worker/WorkerEntry.ets',
  'runtime/AppActor.ets',
  'runtime/StateManager.ets',
  'runtime/StateIo.ets',
  'runtime/StateFormat.ets',
  'runtime/StateFileFormat.ets',
  'runtime/CommitPolicy.ets',
  'runtime/WidgetSettle.ets',
  'runtime/shared/Messages.ets',
  'runtime/shared/StatePort.ets',
  'runtime/shared/StateServices.ets',
  'runtime/shared/Limits.ets',
  'runtime/trace/StageTrace.ets',
  'vera/VeraInterpreter.ets',
  'vera/VeraUi.ets',
  'vera/VeraGfx.ets',
  'vera/VeraScene.ets',
  'vera/VeraStateCarry.ets',
  'vera/VeraEffectTargets.ets'
]

const SOURCE_EXTENSIONS = ['.ets', '.ts', '.js', '.mjs', '.cjs']

function isInside(parent, candidate) {
  const rel = path.relative(parent, candidate)
  return rel === '' || (!rel.startsWith('..' + path.sep) && rel !== '..' && !path.isAbsolute(rel))
}

function normalizeRelative(file) {
  return file.split(path.sep).join('/').replace(/^\.\//, '')
}

function sourceRelative(sourceRoot, file) {
  return normalizeRelative(path.relative(sourceRoot, file))
}

/**
 * Small lexer for the module syntax used by ETS/TypeScript. It deliberately
 * ignores comments, ordinary strings, template bodies and regular-expression
 * literals, preventing the false positives caused by import/export regexes.
 */
function tokenize(source) {
  const tokens = []
  let i = 0
  let line = 1
  let column = 1
  let lineBreakPending = false
  let previousSignificant = null

  function advanceOne() {
    const ch = source[i]
    i += 1
    if (ch === '\n') {
      line += 1
      column = 1
      lineBreakPending = true
    } else {
      column += 1
    }
    return ch
  }

  function push(kind, value, startLine, startColumn) {
    tokens.push({ kind, value, line: startLine, column: startColumn, lineBreakBefore: lineBreakPending })
    lineBreakPending = false
    previousSignificant = tokens[tokens.length - 1]
  }

  function canStartRegex() {
    if (previousSignificant === null) return true
    const v = previousSignificant.value
    return previousSignificant.kind === 'identifier' &&
      ['return', 'throw', 'case', 'delete', 'void', 'typeof', 'instanceof', 'in', 'of', 'yield', 'await'].includes(v) ||
      ['(', '[', '{', '=', ':', ',', ';', '!', '?', '&&', '||', '??', '=>', '+', '-', '*', '%', '&', '|', '^', '~', '<', '>', '==', '===', '!=', '!=='].includes(v)
  }

  while (i < source.length) {
    const ch = source[i]

    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n' || ch === '\f') {
      advanceOne()
      continue
    }

    // Line and block comments.
    if (ch === '/' && source[i + 1] === '/') {
      advanceOne(); advanceOne()
      while (i < source.length && source[i] !== '\n') advanceOne()
      continue
    }
    if (ch === '/' && source[i + 1] === '*') {
      advanceOne(); advanceOne()
      while (i < source.length && !(source[i] === '*' && source[i + 1] === '/')) advanceOne()
      if (i < source.length) { advanceOne(); advanceOne() }
      continue
    }

    // Quoted string literal.
    if (ch === '\'' || ch === '"') {
      const quote = ch
      const startLine = line
      const startColumn = column
      advanceOne()
      let raw = ''
      let closed = false
      while (i < source.length) {
        const current = source[i]
        if (current === quote) {
          advanceOne()
          closed = true
          break
        }
        if (current === '\\') {
          raw += advanceOne()
          if (i < source.length) raw += advanceOne()
          continue
        }
        if (current === '\n' || current === '\r') break
        raw += advanceOne()
      }
      if (!closed) {
        tokens.push({ kind: 'lex-error', value: 'unterminated string literal', line: startLine, column: startColumn, lineBreakBefore: lineBreakPending })
        previousSignificant = tokens[tokens.length - 1]
      } else {
        push('string', decodeStringLiteral(raw), startLine, startColumn)
      }
      continue
    }

    // A template literal is not a module specifier. Skip it as one token so
    // text such as `import('./not-a-real-import')` is not scanned as code.
    if (ch === '`') {
      const startLine = line
      const startColumn = column
      advanceOne()
      let closed = false
      while (i < source.length) {
        if (source[i] === '\\') {
          advanceOne()
          if (i < source.length) advanceOne()
          continue
        }
        if (source[i] === '`') {
          advanceOne()
          closed = true
          break
        }
        advanceOne()
      }
      push(closed ? 'template' : 'lex-error', closed ? '<template>' : 'unterminated template literal', startLine, startColumn)
      continue
    }

    // Regular-expression literal. The context heuristic is sufficient for
    // dependency scanning and avoids treating /import('./fake')/ as code.
    if (ch === '/' && canStartRegex()) {
      const startLine = line
      const startColumn = column
      advanceOne()
      let inClass = false
      let closed = false
      while (i < source.length) {
        const current = source[i]
        if (current === '\\') {
          advanceOne()
          if (i < source.length) advanceOne()
          continue
        }
        if (current === '[') inClass = true
        if (current === ']') inClass = false
        if (current === '/' && !inClass) {
          advanceOne()
          closed = true
          while (i < source.length && /[A-Za-z]/.test(source[i])) advanceOne()
          break
        }
        if (current === '\n' || current === '\r') break
        advanceOne()
      }
      push(closed ? 'regex' : 'punct', '/', startLine, startColumn)
      continue
    }

    if (/[A-Za-z_$]/.test(ch)) {
      const startLine = line
      const startColumn = column
      let value = ''
      while (i < source.length && /[A-Za-z0-9_$]/.test(source[i])) value += advanceOne()
      push('identifier', value, startLine, startColumn)
      continue
    }

    const startLine = line
    const startColumn = column
    const three = source.slice(i, i + 3)
    const two = source.slice(i, i + 2)
    if (['===', '!==', '...', '>>>', '**='].includes(three)) {
      advanceOne(); advanceOne(); advanceOne(); push('punct', three, startLine, startColumn)
    } else if (['?.', '=>', '==', '!=', '<=', '>=', '&&', '||', '??', '++', '--', '+=', '-=', '*=', '/=', '<<', '>>'].includes(two)) {
      advanceOne(); advanceOne(); push('punct', two, startLine, startColumn)
    } else {
      const value = advanceOne()
      push('punct', value, startLine, startColumn)
    }
  }

  return tokens
}

function decodeStringLiteral(raw) {
  // Module specifiers normally contain no escapes. Decode the common escapes
  // without evaluating source text or invoking eval().
  return raw.replace(/\\([\\'"nrtbfv0])/g, (_match, ch) => {
    const map = { n: '\n', r: '\r', t: '\t', b: '\b', f: '\f', v: '\v', '0': '\0' }
    return Object.prototype.hasOwnProperty.call(map, ch) ? map[ch] : ch
  })
}

function matchingDelimiter(tokens, startIndex, open, close) {
  let depth = 0
  for (let i = startIndex; i < tokens.length; i += 1) {
    if (tokens[i].value === open) depth += 1
    else if (tokens[i].value === close) {
      depth -= 1
      if (depth === 0) return i
    }
  }
  return -1
}

function isAllTypeNamedSpecifiers(tokens, start, end) {
  if (tokens[start] === undefined || tokens[start].value !== '{') return false
  const close = matchingDelimiter(tokens, start, '{', '}')
  if (close < 0 || close >= end) return false
  const specifiers = []
  let partStart = start + 1
  let braceDepth = 0
  for (let i = start + 1; i < close; i += 1) {
    const value = tokens[i].value
    if (value === '{' || value === '[' || value === '(') braceDepth += 1
    else if (value === '}' || value === ']' || value === ')') braceDepth -= 1
    else if (value === ',' && braceDepth === 0) {
      if (i > partStart) specifiers.push(tokens.slice(partStart, i))
      partStart = i + 1
    }
  }
  if (close > partStart) specifiers.push(tokens.slice(partStart, close))
  return specifiers.length > 0 && specifiers.every(part => part.length > 0 && part[0].value === 'type')
}

function clauseIsTypeOnly(tokens, keywordIndex, fromIndex) {
  const first = tokens[keywordIndex + 1]
  if (first === undefined) return false
  if (first.value === 'type') return true
  // An import/export with a default or namespace binding has a runtime edge.
  // The only inline type-only form is a named-specifier list where every
  // individual specifier is prefixed by `type`.
  return isAllTypeNamedSpecifiers(tokens, keywordIndex + 1, fromIndex)
}

function findTopLevelFrom(tokens, startIndex) {
  let brace = 0
  let bracket = 0
  let paren = 0
  const limit = Math.min(tokens.length, startIndex + 300)
  for (let i = startIndex; i < limit; i += 1) {
    const value = tokens[i].value
    if (brace === 0 && bracket === 0 && paren === 0 && i > startIndex &&
        tokens[i].kind === 'identifier' && (value === 'import' || value === 'export')) return -1
    if (value === 'from' && brace === 0 && bracket === 0 && paren === 0 && tokens[i + 1] && tokens[i + 1].kind === 'string') {
      return i
    }
    if (value === ';' && brace === 0 && bracket === 0 && paren === 0) return -1
    if (value === '{') brace += 1
    else if (value === '}') brace = Math.max(0, brace - 1)
    else if (value === '[') bracket += 1
    else if (value === ']') bracket = Math.max(0, bracket - 1)
    else if (value === '(') paren += 1
    else if (value === ')') paren = Math.max(0, paren - 1)
  }
  return -1
}

function parseDependencies(source, fileLabel) {
  const tokens = tokenize(source)
  const dependencies = []
  const diagnostics = []
  const topLevel = []
  let braceDepth = 0
  let bracketDepth = 0
  let parenDepth = 0
  for (let i = 0; i < tokens.length; i += 1) {
    topLevel[i] = braceDepth === 0 && bracketDepth === 0 && parenDepth === 0
    if (tokens[i].kind !== 'punct') continue
    if (tokens[i].value === '{') braceDepth += 1
    else if (tokens[i].value === '}') braceDepth = Math.max(0, braceDepth - 1)
    else if (tokens[i].value === '[') bracketDepth += 1
    else if (tokens[i].value === ']') bracketDepth = Math.max(0, bracketDepth - 1)
    else if (tokens[i].value === '(') parenDepth += 1
    else if (tokens[i].value === ')') parenDepth = Math.max(0, parenDepth - 1)
  }

  for (const token of tokens) {
    if (token.kind === 'lex-error') {
      diagnostics.push({ code: 'LEX_ERROR', file: fileLabel, line: token.line, column: token.column, message: token.value })
    }
  }

  function add(specifier, token, kind, typeOnly) {
    dependencies.push({
      specifier,
      kind,
      typeOnly: !!typeOnly,
      line: token.line,
      column: token.column,
      file: fileLabel
    })
  }

  for (let i = 0; i < tokens.length; i += 1) {
    const token = tokens[i]
    if (token.kind !== 'identifier') continue
    const previous = tokens[i - 1]
    if (previous && (previous.value === '.' || previous.value === '?.')) continue

    if (token.value === 'import') {
      const next = tokens[i + 1]
      if (next === undefined) continue
      if (next.value === '.') continue // import.meta

      if (next.value === '(') {
        const close = matchingDelimiter(tokens, i + 1, '(', ')')
        const argument = tokens[i + 2]
        const afterArgument = tokens[i + 3]
        const literalSpecifier = argument && argument.kind === 'string' &&
          (afterArgument && (afterArgument.value === ')' || afterArgument.value === ','))
        if (literalSpecifier && close > i) {
          add(argument.value, argument, 'dynamic-import', false)
        } else {
          diagnostics.push({
            code: 'NON_LITERAL_DYNAMIC_IMPORT', file: fileLabel,
            line: token.line, column: token.column,
            message: 'dynamic import() must use a string-literal module specifier'
          })
        }
        if (close > i) i = Math.max(i, i + 1) // retain outer scan; nested imports are still visited
        continue
      }

      if (!topLevel[i]) continue
      if (next.kind === 'string') {
        add(next.value, next, 'side-effect-import', false)
        continue
      }

      const fromIndex = findTopLevelFrom(tokens, i + 1)
      if (fromIndex >= 0) {
        const spec = tokens[fromIndex + 1]
        add(spec.value, spec, 'import', clauseIsTypeOnly(tokens, i, fromIndex))
      }
      continue
    }

    if (token.value === 'export') {
      if (!topLevel[i]) continue
      let clauseStart = i + 1
      if (tokens[clauseStart] && tokens[clauseStart].value === 'type') clauseStart += 1
      const next = tokens[clauseStart]
      // Only `export { ... } from` and `export * from` are re-exports.
      // Do not scan forward from class/function/const declarations and
      // accidentally bind them to a later import's `from` token.
      if (next === undefined || (next.value !== '{' && next.value !== '*')) continue
      const fromIndex = findTopLevelFrom(tokens, i + 1)
      if (fromIndex >= 0) {
        const spec = tokens[fromIndex + 1]
        add(spec.value, spec, 're-export', clauseIsTypeOnly(tokens, i, fromIndex))
      }
      continue
    }

    if (token.value === 'require' && tokens[i + 1] && tokens[i + 1].value === '(') {
      const argument = tokens[i + 2]
      const afterArgument = tokens[i + 3]
      if (argument && argument.kind === 'string' && afterArgument && afterArgument.value === ')') {
        add(argument.value, argument, 'require', false)
      } else {
        diagnostics.push({
          code: 'NON_LITERAL_REQUIRE', file: fileLabel,
          line: token.line, column: token.column,
          message: 'require() must use a string-literal module specifier'
        })
      }
    }
  }

  return { dependencies, diagnostics }
}

function resolveRelative(sourceRoot, fromFile, specifier) {
  if (!specifier.startsWith('.')) return null
  const base = path.resolve(path.dirname(fromFile), specifier)
  const candidates = [base]
  for (const extension of SOURCE_EXTENSIONS) candidates.push(base + extension)
  for (const extension of SOURCE_EXTENSIONS) candidates.push(path.join(base, 'index' + extension))

  for (const candidate of candidates) {
    if (!fs.existsSync(candidate)) continue
    let stat
    try { stat = fs.statSync(candidate) } catch (_error) { continue }
    if (!stat.isFile()) continue
    let real
    try { real = fs.realpathSync(candidate) } catch (_error) { continue }
    if (!isInside(sourceRoot, real)) {
      return { outsideRoot: real }
    }
    return { file: real }
  }
  return null
}

function forbiddenPath(relativeFile) {
  for (const rule of FORBIDDEN_PATH_RULES) {
    if (rule.test(relativeFile)) return rule.label
  }
  return null
}

function forbiddenPlatform(specifier) {
  for (const rule of FORBIDDEN_PLATFORM_RULES) {
    if (rule.test(specifier)) return rule.label
  }
  return null
}

function analyzeGraph(options) {
  const sourceRoot = fs.realpathSync(options.sourceRoot)
  const roots = options.roots || WORKER_ROOTS
  const allowedPlatformImports = options.allowedPlatformImports || ALLOWED_PLATFORM_IMPORTS
  const seen = new Set()
  const activeStack = []
  const failures = []
  const platformImports = new Set()
  const typeOnlyImports = new Set()
  const edges = []

  function fail(code, file, specifier, label, chain, line) {
    failures.push({ code, file, specifier, label, chain: chain ? chain.slice() : undefined, line })
  }

  function visit(file) {
    const real = fs.realpathSync(file)
    if (!isInside(sourceRoot, real)) {
      fail('IMPORT_OUTSIDE_ROOT', sourceRelative(sourceRoot, file), '', 'resolved file escapes source root', activeStack.concat([real]))
      return
    }
    if (seen.has(real)) return
    seen.add(real)
    activeStack.push(real)

    const relativeFile = sourceRelative(sourceRoot, real)
    const pathViolation = forbiddenPath(relativeFile)
    if (pathViolation) {
      fail('FORBIDDEN_PATH', relativeFile, '', pathViolation, activeStack)
      activeStack.pop()
      return
    }

    let source
    try { source = fs.readFileSync(real, 'utf8') } catch (error) {
      fail('READ_FAILED', relativeFile, '', error.message, activeStack)
      activeStack.pop()
      return
    }

    const parsed = parseDependencies(source, relativeFile)
    for (const diagnostic of parsed.diagnostics) {
      fail(diagnostic.code, relativeFile, '', diagnostic.message, activeStack, diagnostic.line)
    }

    for (const dependency of parsed.dependencies) {
      const specifier = dependency.specifier
      const edge = {
        from: relativeFile,
        to: specifier,
        kind: dependency.kind,
        typeOnly: dependency.typeOnly,
        line: dependency.line
      }
      edges.push(edge)

      if (dependency.typeOnly) {
        typeOnlyImports.add(specifier)
        // Type-only imports do not enter the emitted Worker graph. We still
        // check local resolution so a typo is not hidden by this exemption.
        if (specifier.startsWith('.')) {
          const resolved = resolveRelative(sourceRoot, real, specifier)
          if (resolved === null) {
            fail('UNRESOLVED_TYPE_IMPORT', relativeFile, specifier, 'unresolved type-only import', activeStack, dependency.line)
          } else if (resolved.outsideRoot) {
            fail('IMPORT_OUTSIDE_ROOT', relativeFile, specifier, 'type-only import resolves outside source root', activeStack.concat([resolved.outsideRoot]), dependency.line)
          }
        }
        continue
      }

      if (specifier.startsWith('.')) {
        const resolved = resolveRelative(sourceRoot, real, specifier)
        if (resolved === null) {
          fail('UNRESOLVED_IMPORT', relativeFile, specifier, 'unresolved relative import', activeStack, dependency.line)
          continue
        }
        if (resolved.outsideRoot) {
          fail('IMPORT_OUTSIDE_ROOT', relativeFile, specifier, 'relative import resolves outside source root', activeStack.concat([resolved.outsideRoot]), dependency.line)
          continue
        }
        const childRelative = sourceRelative(sourceRoot, resolved.file)
        const violation = forbiddenPath(childRelative)
        if (violation) {
          fail('FORBIDDEN_PATH', relativeFile, specifier, violation, activeStack.concat([resolved.file]), dependency.line)
          continue
        }
        visit(resolved.file)
        continue
      }

      const forbidden = forbiddenPlatform(specifier)
      if (forbidden) {
        fail('FORBIDDEN_PLATFORM_IMPORT', relativeFile, specifier, forbidden, activeStack, dependency.line)
        continue
      }

      platformImports.add(specifier)
      if (!allowedPlatformImports.has(specifier)) {
        fail('PLATFORM_IMPORT_NOT_ALLOWLISTED', relativeFile, specifier,
          'external/platform module is not in the reviewed Worker allowlist', activeStack, dependency.line)
      }
    }

    activeStack.pop()
  }

  for (const root of roots) {
    const absolute = path.resolve(sourceRoot, root)
    if (!isInside(sourceRoot, absolute)) {
      fail('ROOT_OUTSIDE_SOURCE', root, '', 'Worker root escapes source root')
      continue
    }
    if (!fs.existsSync(absolute) || !fs.statSync(absolute).isFile()) {
      fail('MISSING_ROOT', root, '', 'Worker root does not exist')
      continue
    }
    const real = fs.realpathSync(absolute)
    if (!isInside(sourceRoot, real)) {
      fail('ROOT_OUTSIDE_SOURCE', root, '', 'Worker root symlink escapes source root')
      continue
    }
    visit(real)
  }

  return {
    sourceRoot,
    roots,
    files: Array.from(seen).map(file => sourceRelative(sourceRoot, file)).sort(),
    edges,
    failures,
    platformImports: Array.from(platformImports).sort(),
    typeOnlyImports: Array.from(typeOnlyImports).sort()
  }
}

function printReport(result, printFiles) {
  console.log('Worker runtime graph: ' + result.files.length + ' files reachable from ' + result.roots.length + ' roots')
  console.log('Reviewed platform imports: ' + (result.platformImports.length ? result.platformImports.join(', ') : '(none)'))
  console.log('Type-only import specifiers observed: ' + result.typeOnlyImports.length)
  if (printFiles) {
    console.log('\nReachable runtime files:')
    for (const file of result.files) console.log('  ' + file)
  }

  if (result.failures.length > 0) {
    console.error('\nWORKER GRAPH FAIL: ' + result.failures.length + ' issue(s)')
    for (const failure of result.failures) {
      const location = failure.line ? ':' + failure.line : ''
      const from = failure.file ? failure.file + location : '(root configuration)'
      const target = failure.specifier ? ' -> ' + failure.specifier : ''
      console.error('  [' + failure.code + '] ' + from + target + ': ' + failure.label)
      if (failure.chain && failure.chain.length > 0) {
        console.error('    chain: ' + failure.chain.map(file => {
          return path.isAbsolute(file) ? sourceRelative(result.sourceRoot, file) : file
        }).join(' -> '))
      }
    }
    return false
  }

  console.log('\nWORKER GRAPH PASS: no forbidden host/rendering dependencies or unreviewed external modules')
  return true
}

// ---------------------------------------------------------------------------
// Regression tests for the scanner itself. These are run by default and can
// also be invoked independently with --self-test.
// ---------------------------------------------------------------------------
function withFixture(files, callback) {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'worker-graph-check-'))
  try {
    for (const [relative, contents] of Object.entries(files)) {
      const target = path.join(tempRoot, relative)
      fs.mkdirSync(path.dirname(target), { recursive: true })
      fs.writeFileSync(target, contents, 'utf8')
    }
    callback(tempRoot)
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
}

function selfTest() {
  const tests = []
  function test(name, body) {
    body()
    tests.push(name)
  }
  function scan(files, roots, extra) {
    let result
    withFixture(files, root => {
      result = analyzeGraph(Object.assign({
        sourceRoot: root,
        roots,
        allowedPlatformImports: ALLOWED_PLATFORM_IMPORTS
      }, extra || {}))
    })
    return result
  }
  function hasCode(result, code) {
    return result.failures.some(failure => failure.code === code)
  }

  test('ignores comments, ordinary strings and template-literal text', () => {
    const parsed = parseDependencies(`
      // import './commented'
      /* export * from './commented-too' */
      const a = "import './string-text'"
      const b = \`import('./template-text')\`
      const r = /import\\('regex-text'\\)/
      import './real'
    `, 'fixture.ets')
    assert.deepEqual(parsed.dependencies.map(item => item.specifier), ['./real'])
  })

  test('detects multiline, side-effect, default, namespace and re-export imports', () => {
    const parsed = parseDependencies(`
      import DefaultThing,
        { NamedThing, OtherThing as Alias }
        from './multi'
      import * as Namespace from './namespace'
      import './side-effect'
      export { NamedThing } from './re-export'
      export * from './star-export'
    `, 'fixture.ets')
    assert.deepEqual(parsed.dependencies.map(item => item.specifier), [
      './multi', './namespace', './side-effect', './re-export', './star-export'
    ])
  })

  test('does not mistake ordinary export declarations or object keys for imports', () => {
    const parsed = parseDependencies(`
      export interface Contract {}
      export const value = 1
      const object = { import: 'not-a-module', export: 'not-a-re-export' }
      import { Real } from './real'
    `, 'fixture.ets')
    assert.deepEqual(parsed.dependencies.map(item => item.specifier), ['./real'])
  })

  test('excludes whole-clause and inline all-type-only imports from runtime graph', () => {
    const parsed = parseDependencies(`
      import type { One, Two } from './type-a'
      import { type Three, type Four as Alias } from './type-b'
      export type { Five } from './type-c'
      import { type Six, RuntimeValue } from './mixed'
    `, 'fixture.ets')
    assert.deepEqual(parsed.dependencies.map(item => [item.specifier, item.typeOnly]), [
      ['./type-a', true], ['./type-b', true], ['./type-c', true], ['./mixed', false]
    ])
  })

  test('follows literal dynamic imports and literal require calls', () => {
    const parsed = parseDependencies(`
      const a = import('./lazy')
      const b = require('./required')
    `, 'fixture.ets')
    assert.deepEqual(parsed.dependencies.map(item => [item.specifier, item.kind]), [
      ['./lazy', 'dynamic-import'], ['./required', 'require']
    ])
  })

  test('fails closed on non-literal dynamic import and require', () => {
    const parsed = parseDependencies(`
      const a = import(resolveName())
      const b = require(moduleName)
      const c = import('./prefix-' + moduleName)
      const d = require('./prefix-' + moduleName)
    `, 'fixture.ets')
    assert(parsed.diagnostics.some(item => item.code === 'NON_LITERAL_DYNAMIC_IMPORT'))
    assert(parsed.diagnostics.some(item => item.code === 'NON_LITERAL_REQUIRE'))
  })

  test('detects a forbidden dependency reached indirectly', () => {
    const result = scan({
      'runtime/Root.ets': "import { A } from './A'\n",
      'runtime/A.ets': "export { B } from '../vera/ProjectStore'\n",
      'vera/ProjectStore.ets': 'export const B = 1\n'
    }, ['runtime/Root.ets'])
    assert(hasCode(result, 'FORBIDDEN_PATH'))
    assert(result.failures.some(failure => failure.label === 'ProjectStore implementation'))
  })

  test('detects side-effect imports of forbidden modules', () => {
    const result = scan({
      'runtime/Root.ets': "import '../vera/ProjectStore'\n",
      'vera/ProjectStore.ets': 'export const X = 1\n'
    }, ['runtime/Root.ets'])
    assert(hasCode(result, 'FORBIDDEN_PATH'))
  })

  test('does not traverse type-only imports but checks their local resolution', () => {
    const result = scan({
      'runtime/Root.ets': "import type { Store } from '../vera/ProjectStore'\n",
      'vera/ProjectStore.ets': 'export interface Store {}\n'
    }, ['runtime/Root.ets'])
    assert.equal(result.failures.length, 0)
    assert.deepEqual(result.files, ['runtime/Root.ets'])
  })

  test('reports unresolved runtime and type-only relative imports', () => {
    const runtime = scan({ 'runtime/Root.ets': "import { Missing } from './missing'\n" }, ['runtime/Root.ets'])
    assert(hasCode(runtime, 'UNRESOLVED_IMPORT'))
    const typeOnly = scan({ 'runtime/Root.ets': "import type { Missing } from './missing'\n" }, ['runtime/Root.ets'])
    assert(hasCode(typeOnly, 'UNRESOLVED_TYPE_IMPORT'))
  })

  test('fails closed on platform imports outside the allowlist', () => {
    const result = scan({
      'runtime/Root.ets': "import { http } from '@kit.NetworkKit'\n"
    }, ['runtime/Root.ets'])
    assert(hasCode(result, 'PLATFORM_IMPORT_NOT_ALLOWLISTED'))
  })

  test('rejects ArkUI even if someone adds it to the allowlist', () => {
    const result = scan({
      'runtime/Root.ets': "import { View } from '@kit.ArkUI'\n"
    }, ['runtime/Root.ets'], {
      allowedPlatformImports: new Set([...ALLOWED_PLATFORM_IMPORTS, '@kit.ArkUI'])
    })
    assert(hasCode(result, 'FORBIDDEN_PLATFORM_IMPORT'))
  })

  test('accepts a specifically allowlisted platform module', () => {
    const result = scan({
      'runtime/Root.ets': "import { systemDateTime } from '@kit.BasicServicesKit'\n"
    }, ['runtime/Root.ets'])
    assert.equal(result.failures.length, 0)
    assert.deepEqual(result.platformImports, ['@kit.BasicServicesKit'])
  })

  test('visits cyclic graphs once without recursion failure', () => {
    const result = scan({
      'runtime/Root.ets': "import { A } from './A'\n",
      'runtime/A.ets': "import { B } from './B'\n",
      'runtime/B.ets': "import { A } from './A'\n"
    }, ['runtime/Root.ets'])
    assert.equal(result.failures.length, 0)
    assert.equal(result.files.length, 3)
  })

  test('reports a missing configured Worker root', () => {
    const result = scan({}, ['runtime/Missing.ets'])
    assert(hasCode(result, 'MISSING_ROOT'))
  })

  test('detects a static ArkUI import through a re-export chain', () => {
    const result = scan({
      'runtime/Root.ets': "export * from './Bridge'\n",
      'runtime/Bridge.ets': "export { X } from './UiBridge'\n",
      'runtime/UiBridge.ets': "import { View } from '@ohos.arkui.component'\nexport const X = 1\n"
    }, ['runtime/Root.ets'])
    assert(hasCode(result, 'FORBIDDEN_PLATFORM_IMPORT'))
  })

  test('rejects a symlink that resolves outside the source root', () => {
    withFixture({
      'runtime/Root.ets': "import './linked'\n"
    }, root => {
      const outside = fs.mkdtempSync(path.join(os.tmpdir(), 'worker-graph-outside-'))
      try {
        fs.writeFileSync(path.join(outside, 'outside.ets'), 'export const X = 1\n', 'utf8')
        fs.symlinkSync(path.join(outside, 'outside.ets'), path.join(root, 'runtime/linked.ets'))
        const result = analyzeGraph({ sourceRoot: root, roots: ['runtime/Root.ets'] })
        assert(hasCode(result, 'IMPORT_OUTSIDE_ROOT'))
      } finally {
        fs.rmSync(outside, { recursive: true, force: true })
      }
    })
  })

  test('does not double-count duplicate imports', () => {
    const result = scan({
      'runtime/Root.ets': "import './A'\nimport { A } from './A'\n",
      'runtime/A.ets': 'export const A = 1\n'
    }, ['runtime/Root.ets'])
    assert.equal(result.files.length, 2)
  })

  console.log('worker-graph-check self-tests: ' + tests.length + ' passed')
  for (const name of tests) console.log('  PASS ' + name)
}

function parseArgs(argv) {
  const options = {
    sourceRoot: DEFAULT_SOURCE_ROOT,
    selfTestOnly: false,
    skipSelfTest: false,
    printFiles: false
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--self-test') options.selfTestOnly = true
    else if (arg === '--scan-only') options.skipSelfTest = true
    else if (arg === '--print-files') options.printFiles = true
    else if (arg === '--source-root') {
      if (!argv[i + 1]) throw new Error('--source-root requires a path')
      options.sourceRoot = path.resolve(argv[++i])
    } else if (arg === '--help' || arg === '-h') {
      options.help = true
    } else {
      throw new Error('unknown argument: ' + arg)
    }
  }
  return options
}

function main() {
  let options
  try { options = parseArgs(process.argv.slice(2)) } catch (error) {
    console.error(error.message)
    process.exitCode = 2
    return
  }

  if (options.help) {
    console.log('Usage: node worker-graph-check.js [--self-test] [--scan-only] [--print-files] [--source-root <path>]')
    return
  }

  if (!options.skipSelfTest) {
    try { selfTest() } catch (error) {
      console.error('\nworker-graph-check self-test FAILED')
      console.error(error && error.stack ? error.stack : String(error))
      process.exitCode = 1
      return
    }
    if (options.selfTestOnly) return
    console.log('')
  }

  if (!fs.existsSync(options.sourceRoot) || !fs.statSync(options.sourceRoot).isDirectory()) {
    console.error('source root does not exist or is not a directory: ' + options.sourceRoot)
    process.exitCode = 2
    return
  }

  let result
  try {
    result = analyzeGraph({ sourceRoot: options.sourceRoot, roots: WORKER_ROOTS })
  } catch (error) {
    console.error('could not analyze Worker graph: ' + (error && error.message ? error.message : String(error)))
    process.exitCode = 2
    return
  }

  if (!printReport(result, options.printFiles)) process.exitCode = 1
}

if (require.main === module) main()

module.exports = {
  analyzeGraph,
  parseDependencies,
  tokenize,
  selfTest,
  ALLOWED_PLATFORM_IMPORTS,
  FORBIDDEN_PATH_RULES,
  WORKER_ROOTS
}
