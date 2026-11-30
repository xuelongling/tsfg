// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload Session & Canonical Contract Diff Engine.
// Bridges real `.ts` source edits -> TypeChecker+AST Published Call Contract & static schema diff
// -> R05 verified bytecode patch (`.tbc`) OR native Windows/Linux AOT patch (`.dll`/`.so`)
// -> live persistent `tsfg-runtime --serve` process with ZERO restart, synced globals, and epoch reclamation.
import { createHash } from 'node:crypto';
import { spawn } from 'node:child_process';
import { existsSync, watch } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { sha256 } from '../../compiler/r04-identity.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/r05-ts-driver.mjs';
import { TSFG_PRELUDE_DTS, TSFG_PRELUDE_VIRTUAL_PATH } from '../../compiler/stdlib/tsfg-prelude.mjs';
import { compileTsToLinuxAot, compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { REPO_ROOT, resolveRuntimeExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const require = createRequire(import.meta.url);
let cachedTs = null;
function loadTs() {
  if (cachedTs) return cachedTs;
  try {
    cachedTs = require('typescript');
    return cachedTs;
  } catch {
    cachedTs = require(path.join(REPO_ROOT, 'node_modules', 'typescript', 'lib', 'typescript.js'));
    return cachedTs;
  }
}

const TSFG_FIXED_SCALARS = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
  'f32', 'f64', 'bool',
]);

function canonicalHostTriple() {
  if (process.platform === 'linux') return 'linux-x86_64-gnu';
  return 'windows-x86_64-msvc';
}

function createMemoryTypeProgram(sourceText, filePath) {
  const ts = loadTs();
  const normFile = filePath.replace(/\\/g, '/');
  const files = new Map([
    [normFile, sourceText],
    [TSFG_PRELUDE_VIRTUAL_PATH, TSFG_PRELUDE_DTS],
  ]);
  const options = {
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.ESNext,
    strict: true,
    noLib: true,
    noEmit: true,
  };
  const host = {
    getSourceFile(name, langVer) {
      const n = name.replace(/\\/g, '/');
      if (files.has(n)) return ts.createSourceFile(n, files.get(n), langVer, true);
      return undefined;
    },
    writeFile() {},
    getCurrentDirectory: () => '/',
    getDirectories: () => [],
    fileExists: (name) => files.has(name.replace(/\\/g, '/')),
    readFile: (name) => files.get(name.replace(/\\/g, '/')),
    getCanonicalFileName: (name) => name.replace(/\\/g, '/'),
    useCaseSensitiveFileNames: () => true,
    getNewLine: () => '\n',
    getDefaultLibFileName: () => TSFG_PRELUDE_VIRTUAL_PATH,
  };
  const program = ts.createProgram([TSFG_PRELUDE_VIRTUAL_PATH, normFile], options, host);
  const sf = program.getSourceFile(normFile) ?? ts.createSourceFile(normFile, sourceText, ts.ScriptTarget.ES2022, true);
  return { ts, program, checker: program.getTypeChecker(), sf };
}

/**
 * Recursively resolve a TypeScript TypeNode into a canonical ABI-preserving type string.
 * Preserves all 13 tsfg fixed-width scalar names (`i8..f64`, `bool`) while still resolving
 * user-defined type aliases (`type Score = i32` -> `i32`).
 */
function resolveTypeNodeCanonical(ts, checker, typeNode, sf, userTypeAliases, depth = 0) {
  if (!typeNode || depth > 12) return 'unknown';
  if (ts.isParenthesizedTypeNode(typeNode)) {
    return resolveTypeNodeCanonical(ts, checker, typeNode.type, sf, userTypeAliases, depth + 1);
  }
  if (typeNode.kind === ts.SyntaxKind.NumberKeyword) return 'f64';
  if (typeNode.kind === ts.SyntaxKind.BooleanKeyword) return 'bool';
  if (typeNode.kind === ts.SyntaxKind.StringKeyword) return 'string';
  if (typeNode.kind === ts.SyntaxKind.VoidKeyword) return 'void';
  if (typeNode.kind === ts.SyntaxKind.NullKeyword) return 'null';
  if (typeNode.kind === ts.SyntaxKind.UndefinedKeyword) return 'undefined';
  if (ts.isLiteralTypeNode(typeNode)) {
    if (typeNode.literal.kind === ts.SyntaxKind.NullKeyword) return 'null';
    return typeNode.getText(sf).replace(/\s+/g, '');
  }
  if (ts.isArrayTypeNode(typeNode)) {
    return `Array<${resolveTypeNodeCanonical(ts, checker, typeNode.elementType, sf, userTypeAliases, depth + 1)}>`;
  }
  if (ts.isUnionTypeNode(typeNode)) {
    const parts = typeNode.types
      .map((t) => resolveTypeNodeCanonical(ts, checker, t, sf, userTypeAliases, depth + 1))
      .sort();
    return [...new Set(parts)].join('|');
  }
  if (ts.isTupleTypeNode(typeNode)) {
    const parts = typeNode.elements.map((el) => resolveTypeNodeCanonical(ts, checker, el, sf, userTypeAliases, depth + 1));
    return `[${parts.join(',')}]`;
  }
  if (ts.isFunctionTypeNode(typeNode)) {
    const ps = typeNode.parameters.map((p) => `${p.questionToken ? '?' : ''}${resolveTypeNodeCanonical(ts, checker, p.type, sf, userTypeAliases, depth + 1)}`);
    const rt = resolveTypeNodeCanonical(ts, checker, typeNode.type, sf, userTypeAliases, depth + 1);
    return `(${ps.join(',')})=>${rt}`;
  }
  if (ts.isTypeReferenceNode(typeNode)) {
    const refName = typeNode.typeName.getText(sf);
    if (TSFG_FIXED_SCALARS.has(refName)) return refName;
    if (userTypeAliases.has(refName) && !typeNode.typeArguments?.length) {
      return resolveTypeNodeCanonical(ts, checker, userTypeAliases.get(refName), sf, userTypeAliases, depth + 1);
    }
    if (typeNode.typeArguments?.length) {
      const args = typeNode.typeArguments.map((a) => resolveTypeNodeCanonical(ts, checker, a, sf, userTypeAliases, depth + 1));
      return `${refName}<${args.join(',')}>`;
    }
    return refName;
  }
  const t = checker.getTypeFromTypeNode(typeNode);
  const s = checker.typeToString(t, typeNode, ts.TypeFormatFlags.NoTruncation);
  if (s && s !== 'error' && s !== 'any') return s.replace(/\s+/g, '');
  return typeNode.getText(sf).replace(/\s+/g, '');
}

function resolveCanonicalTypeStr(ts, checker, typeNode, declNode, sf, userTypeAliases) {
  if (typeNode) {
    return resolveTypeNodeCanonical(ts, checker, typeNode, sf, userTypeAliases, 0);
  }
  const t = checker.getTypeAtLocation(declNode);
  const s = checker.typeToString(t, declNode, ts.TypeFormatFlags.NoTruncation);
  if (s === 'number') return 'f64';
  if (s === 'boolean') return 'bool';
  return (s || 'inferred').replace(/\s+/g, '');
}

function rootIdentifierNode(ts, expr) {
  let cur = expr;
  while (cur) {
    if (ts.isIdentifier(cur)) return cur;
    if (ts.isParenthesizedExpression(cur) || ts.isNonNullExpression(cur) || ts.isAsExpression(cur)) {
      cur = cur.expression;
    } else if (ts.isPropertyAccessExpression(cur) || ts.isElementAccessExpression(cur)) {
      cur = cur.expression;
    } else {
      return null;
    }
  }
  return null;
}

/**
 * Derive real AST-based function direct effects and intra-module call/reference edges
 * (ADR-0018: forbids direct or transitive effect widening across patches).
 * Uses TypeScript's TypeChecker symbol resolution (with lexical scope fallback) so
 * block/arrow/nested-function shadowing never masks real reads/writes to module globals.
 */
function summarizeFunctionEffects(ts, checker, fnDecl, topLevelGlobals, topLevelGlobalSyms, moduleFnNames, moduleFnSyms, sf) {
  const effects = new Set();
  const directCalls = new Set();
  /** @type {Array<Set<string>>} */
  const lexicalScopes = [new Set()];

  const pushScope = () => lexicalScopes.push(new Set());
  const popScope = () => lexicalScopes.pop();
  const declareLocal = (name) => lexicalScopes[lexicalScopes.length - 1].add(name);
  const isLexicallyShadowed = (name) => {
    for (let i = lexicalScopes.length - 1; i >= 0; i--) {
      if (lexicalScopes[i].has(name)) return true;
    }
    return false;
  };

  function resolveValueSymbol(identNode) {
    if (identNode.parent && ts.isShorthandPropertyAssignment(identNode.parent) && identNode.parent.name === identNode) {
      return checker.getShorthandAssignmentValueSymbol(identNode.parent);
    }
    return checker.getSymbolAtLocation(identNode);
  }

  function resolveTopLevelGlobal(identNode) {
    const sym = resolveValueSymbol(identNode);
    if (sym) {
      return topLevelGlobalSyms.get(sym) ?? null;
    }
    const name = identNode.text;
    return (topLevelGlobals.has(name) && !isLexicallyShadowed(name)) ? name : null;
  }

  function resolveModuleFn(identNode) {
    const sym = resolveValueSymbol(identNode);
    if (sym) {
      return moduleFnSyms.get(sym) ?? null;
    }
    const name = identNode.text;
    return (moduleFnNames.has(name) && !isLexicallyShadowed(name)) ? name : null;
  }

  const ASSIGN_OPS = new Set([
    ts.SyntaxKind.EqualsToken,
    ts.SyntaxKind.PlusEqualsToken,
    ts.SyntaxKind.MinusEqualsToken,
    ts.SyntaxKind.AsteriskEqualsToken,
    ts.SyntaxKind.AsteriskAsteriskEqualsToken,
    ts.SyntaxKind.SlashEqualsToken,
    ts.SyntaxKind.PercentEqualsToken,
    ts.SyntaxKind.AmpersandEqualsToken,
    ts.SyntaxKind.BarEqualsToken,
    ts.SyntaxKind.CaretEqualsToken,
    ts.SyntaxKind.LessThanLessThanEqualsToken,
    ts.SyntaxKind.GreaterThanGreaterThanEqualsToken,
    ts.SyntaxKind.GreaterThanGreaterThanGreaterThanEqualsToken,
    ts.SyntaxKind.AmpersandAmpersandEqualsToken,
    ts.SyntaxKind.BarBarEqualsToken,
    ts.SyntaxKind.QuestionQuestionEqualsToken,
  ]);

  function walk(node) {
    // Enter lexical scopes cleanly for blocks, loops, catch clauses, and nested functions/arrows
    if (ts.isBlock(node) || ts.isForStatement(node) || ts.isForOfStatement(node) || ts.isForInStatement(node)) {
      pushScope();
      ts.forEachChild(node, walk);
      popScope();
      return;
    }
    if (ts.isCatchClause(node)) {
      pushScope();
      if (node.variableDeclaration && ts.isIdentifier(node.variableDeclaration.name)) {
        declareLocal(node.variableDeclaration.name.text);
      }
      ts.forEachChild(node, walk);
      popScope();
      return;
    }
    if (node !== fnDecl && (ts.isFunctionDeclaration(node) || ts.isFunctionExpression(node) || ts.isArrowFunction(node))) {
      if (ts.isFunctionDeclaration(node) && node.name) {
        declareLocal(node.name.text);
      }
      pushScope();
      if (ts.isFunctionExpression(node) && node.name) {
        declareLocal(node.name.text);
      }
      for (const p of node.parameters) {
        if (p.initializer) walk(p.initializer);
        if (ts.isIdentifier(p.name)) declareLocal(p.name.text);
      }
      if (node.body) walk(node.body);
      popScope();
      return;
    }
    if (ts.isVariableDeclaration(node) && ts.isIdentifier(node.name)) {
      declareLocal(node.name.text);
    }

    if (ts.isThrowStatement(node)) {
      effects.add('throws');
    } else if (ts.isNewExpression(node)) {
      effects.add('allocates');
    } else if (ts.isCallExpression(node)) {
      const callee = node.expression;
      if (ts.isIdentifier(callee)) {
        const modFn = resolveModuleFn(callee);
        if (modFn) {
          directCalls.add(modFn);
        } else {
          effects.add(`calls-external:${callee.text}`);
        }
      } else if (ts.isPropertyAccessExpression(callee)) {
        const isPureMath = ts.isIdentifier(callee.expression) && callee.expression.text === 'Math';
        if (!isPureMath) {
          effects.add(`calls-method:${callee.name.text}`);
        }
      } else {
        effects.add('calls-indirect');
      }
    } else if (ts.isBinaryExpression(node)) {
      const k = node.operatorToken.kind;
      if (ASSIGN_OPS.has(k)) {
        const rootNode = rootIdentifierNode(ts, node.left);
        const gName = rootNode ? resolveTopLevelGlobal(rootNode) : null;
        if (gName) {
          effects.add(`writes-global:${gName}`);
          if (k !== ts.SyntaxKind.EqualsToken || !ts.isIdentifier(node.left)) {
            effects.add(`reads-global:${gName}`);
          }
        }
      }
    } else if (ts.isPrefixUnaryExpression(node) || ts.isPostfixUnaryExpression(node)) {
      if (node.operator === ts.SyntaxKind.PlusPlusToken || node.operator === ts.SyntaxKind.MinusMinusToken) {
        const rootNode = rootIdentifierNode(ts, node.operand);
        const gName = rootNode ? resolveTopLevelGlobal(rootNode) : null;
        if (gName) {
          effects.add(`reads-global:${gName}`);
          effects.add(`writes-global:${gName}`);
        }
      }
    } else if (ts.isIdentifier(node)) {
      const p = node.parent;
      const isNonValueRef = p && (
        (ts.isPropertyAccessExpression(p) && p.name === node) ||
        (ts.isPropertyAssignment(p) && p.name === node) ||
        (ts.isPropertySignature(p) && p.name === node) ||
        (ts.isMethodDeclaration(p) && p.name === node) ||
        ts.isTypeReferenceNode(p) ||
        ts.isQualifiedName(p) ||
        (ts.isVariableDeclaration(p) && p.name === node) ||
        (ts.isParameter(p) && p.name === node) ||
        (ts.isFunctionDeclaration(p) && p.name === node) ||
        (ts.isFunctionExpression(p) && p.name === node) ||
        (ts.isClassDeclaration(p) && p.name === node) ||
        (ts.isInterfaceDeclaration(p) && p.name === node) ||
        (ts.isBinaryExpression(p) && p.operatorToken.kind === ts.SyntaxKind.EqualsToken && p.left === node)
      );
      if (!isNonValueRef) {
        const gName = resolveTopLevelGlobal(node);
        if (gName) {
          effects.add(`reads-global:${gName}`);
        }
        // Record value references to module functions (callbacks like `arr.map(helper)` or `const f = helper`)
        const modFn = resolveModuleFn(node);
        if (modFn) {
          directCalls.add(modFn);
        }
      }
    }
    ts.forEachChild(node, walk);
  }
  for (const p of fnDecl.parameters) {
    if (p.initializer) walk(p.initializer);
    if (ts.isIdentifier(p.name)) declareLocal(p.name.text);
  }
  walk(fnDecl.body);
  return { effects, directCalls };
}

/**
 * Extract canonical ABI-preserving module static schema hash (for `forbidDataMigration`)
 * and per-function Published Call Contracts (ADR-0018), including transitive call-effect propagation.
 * @param {string} sourceText
 * @param {string} [filePath]
 */
export function extractTsModuleContracts(sourceText, filePath = '/src/main.ts') {
  const { ts, checker, sf } = createMemoryTypeProgram(sourceText, filePath);
  const userTypeAliases = new Map();
  for (const stmt of sf.statements) {
    if (ts.isTypeAliasDeclaration(stmt)) {
      userTypeAliases.set(stmt.name.text, stmt.type);
    }
  }

  const topLevelGlobals = new Set();
  /** @type {Map<any, string>} */
  const topLevelGlobalSyms = new Map();
  const globalEntries = [];
  for (const stmt of sf.statements) {
    if (!ts.isVariableStatement(stmt)) continue;
    const isConst = Boolean(stmt.declarationList.flags & ts.NodeFlags.Const);
    for (const d of stmt.declarationList.declarations) {
      if (!ts.isIdentifier(d.name)) continue;
      topLevelGlobals.add(d.name.text);
      const sym = checker.getSymbolAtLocation(d.name);
      if (sym) topLevelGlobalSyms.set(sym, d.name.text);
      const tStr = resolveCanonicalTypeStr(ts, checker, d.type, d, sf, userTypeAliases);
      globalEntries.push(`${isConst ? 'const' : 'let'}:${d.name.text}:${tStr}`);
    }
  }
  const staticSchemaKey = globalEntries.join(';');
  const staticSchemaHash = sha256(Buffer.from(`tsfg.static-schema.v1\0${staticSchemaKey}`, 'utf8'));

  const fnDecls = [];
  const moduleFnNames = new Set();
  /** @type {Map<any, string>} */
  const moduleFnSyms = new Map();
  for (const stmt of sf.statements) {
    if (!ts.isFunctionDeclaration(stmt) || !stmt.name || !stmt.body) continue;
    fnDecls.push(stmt);
    moduleFnNames.add(stmt.name.text);
    const sym = checker.getSymbolAtLocation(stmt.name);
    if (sym) moduleFnSyms.set(sym, stmt.name.text);
  }

  /** @type {Map<string, Set<string>>} */
  const effectsByFn = new Map();
  /** @type {Map<string, Set<string>>} */
  const directCallsByFn = new Map();
  for (const stmt of fnDecls) {
    const { effects, directCalls } = summarizeFunctionEffects(
      ts,
      checker,
      stmt,
      topLevelGlobals,
      topLevelGlobalSyms,
      moduleFnNames,
      moduleFnSyms,
      sf,
    );
    effectsByFn.set(stmt.name.text, effects);
    directCallsByFn.set(stmt.name.text, directCalls);
  }

  // Transitive fixed-point effect propagation across intra-module calls
  let effectChanged = true;
  while (effectChanged) {
    effectChanged = false;
    for (const [fnName, effSet] of effectsByFn.entries()) {
      for (const callee of directCallsByFn.get(fnName) ?? []) {
        const calleeEffs = effectsByFn.get(callee);
        if (!calleeEffs) continue;
        for (const e of calleeEffs) {
          if (!effSet.has(e)) {
            effSet.add(e);
            effectChanged = true;
          }
        }
      }
    }
  }

  /** @type {Map<string, { name: string, isExported: boolean, paramCount: number, signatureKey: string, sigHash: string, effects: string[], effectKey: string, effectHash: string, captureLayoutHash: string, staticSchemaHash: string, bodyHash: string, directCalls: string[] }>} */
  const functions = new Map();
  for (const stmt of fnDecls) {
    const name = stmt.name.text;
    const isExported = Boolean(stmt.modifiers?.some((m) => m.kind === ts.SyntaxKind.ExportKeyword));
    const sig = checker.getSignatureFromDeclaration(stmt);
    const params = stmt.parameters.map((p) => {
      const tStr = resolveCanonicalTypeStr(ts, checker, p.type, p, sf, userTypeAliases);
      return `${p.questionToken ? '?' : ''}${tStr}`;
    });
    const ret = stmt.type
      ? resolveCanonicalTypeStr(ts, checker, stmt.type, stmt, sf, userTypeAliases)
      : (sig ? (() => {
          const rs = checker.typeToString(sig.getReturnType(), stmt, ts.TypeFormatFlags.NoTruncation).replace(/\s+/g, '');
          return rs === 'number' ? 'f64' : rs === 'boolean' ? 'bool' : rs;
        })() : 'void');
    const signatureKey = `${name}(${params.join(',')})->${ret}`;
    const sigHash = sha256(Buffer.from(`tsfg.sig.v1\0${signatureKey}`, 'utf8'));
    const effectList = [...(effectsByFn.get(name) ?? [])].sort();
    const effectKey = effectList.length > 0 ? effectList.join(',') : 'pure';
    const effectHash = sha256(Buffer.from(`tsfg.effect.v1\0${effectKey}`, 'utf8'));
    const captureLayoutHash = sha256(Buffer.from(`tsfg.capture.v1\0top-level:0`, 'utf8'));
    const defaultInitsText = stmt.parameters
      .map((p, idx) => (p.initializer ? `${idx}=${p.initializer.getText(sf).replace(/\s+/g, ' ').trim()}` : ''))
      .filter(Boolean)
      .join(';');
    const bodyText = stmt.body.getText(sf).replace(/\s+/g, ' ').trim();
    const bodyHash = sha256(Buffer.from(`${defaultInitsText}\0${bodyText}`, 'utf8'));
    functions.set(name, {
      name,
      isExported,
      paramCount: stmt.parameters.length,
      signatureKey,
      sigHash,
      effects: effectList,
      effectKey,
      effectHash,
      captureLayoutHash,
      staticSchemaHash,
      bodyHash,
      directCalls: [...(directCallsByFn.get(name) ?? [])].sort(),
    });
  }
  return { functions, staticSchemaKey, staticSchemaHash };
}

/**
 * Extract canonical function signatures and body hashes from a real TypeScript source file.
 * @param {string} sourceText
 * @param {string} [filePath]
 */
export function extractTsFunctionSignatures(sourceText, filePath = '/src/main.ts') {
  return extractTsModuleContracts(sourceText, filePath).functions;
}

/**
 * Compute per-function & module static-schema diff between two TypeScript source versions.
 */
export function diffTsFunctions(oldSource, newSource, filePath = '/src/main.ts') {
  const oldMod = extractTsModuleContracts(oldSource, filePath);
  const newMod = extractTsModuleContracts(newSource, filePath);
  const oldMap = oldMod.functions;
  const newMap = newMod.functions;
  const changed = [];
  const added = [];
  const removed = [];

  for (const [name, cur] of newMap.entries()) {
    const prev = oldMap.get(name);
    if (!prev) {
      added.push(cur);
      continue;
    }
    if (prev.bodyHash !== cur.bodyHash || prev.sigHash !== cur.sigHash || prev.effectHash !== cur.effectHash) {
      const prevEffSet = new Set(prev.effects ?? []);
      changed.push({
        name,
        oldSigHash: prev.sigHash,
        newSigHash: cur.sigHash,
        oldEffects: prev.effects ?? [],
        newEffects: cur.effects ?? [],
        oldEffectKey: prev.effectKey,
        newEffectKey: cur.effectKey,
        oldEffectHash: prev.effectHash,
        newEffectHash: cur.effectHash,
        // ADR-0018: effect narrowing (cur ⊆ prev) is allowed; effect widening is rejected.
        effectCompatible: (cur.effects ?? []).every((e) => prevEffSet.has(e)),
        captureLayoutHash: cur.captureLayoutHash,
        oldSignatureKey: prev.signatureKey,
        newSignatureKey: cur.signatureKey,
        signatureCompatible: prev.sigHash === cur.sigHash && prev.paramCount === cur.paramCount,
        oldBodyHash: prev.bodyHash,
        newBodyHash: cur.bodyHash,
      });
    }
  }
  for (const [name, prev] of oldMap.entries()) {
    if (!newMap.has(name)) removed.push(prev);
  }
  return {
    changed,
    added,
    removed,
    oldMap,
    newMap,
    staticSchemaCompatible: oldMod.staticSchemaHash === newMod.staticSchemaHash,
    oldStaticSchemaHash: oldMod.staticSchemaHash,
    newStaticSchemaHash: newMod.staticSchemaHash,
  };
}

/**
 * Live persistent TypeScript function-level hot-reload session backed by `tsfg-runtime --serve`.
 */
export class TsLiveHotReloadSession {
  constructor(opts = {}) {
    this.workDir = opts.workDir ?? path.join(resolveTempDir('r09-ts-live'), `sess_${Date.now()}_${Math.floor(Math.random() * 1e6)}`);
    this.runtimeExe = resolveRuntimeExe(opts.runtimeExe);
    this.filePath = opts.filePath ?? '/src/main.ts';
    this.targetTriple = opts.targetTriple ?? canonicalHostTriple();
    this.proc = null;
    this.currentSource = '';
    this.currentSigs = new Map();
    this.currentStaticSchemaHash = '';
    this.abiHash = '';
    this.codeVersions = new Map();
    this.activeTiers = new Map();
    /** @type {Map<string, { sigHash: string, effectHash: string, effectKey: string, effectSet: Set<string>, captureLayoutHash: string }>} */
    this.publishedContracts = new Map();
    this.exportNames = [];
    this.patchSeq = 0;
    this.watcher = null;
    this._stdoutBuf = '';
    this._pending = [];
  }

  /**
   * Compile initial TypeScript source and launch persistent `tsfg-runtime --serve`.
   */
  async start(initialSource) {
    if (!existsSync(this.runtimeExe)) {
      throw new Error(`ts-live-hot-reload: tsfg-runtime executable not found at ${this.runtimeExe}`);
    }
    await mkdir(this.workDir, { recursive: true });
    this.currentSource = initialSource;
    const modContracts = extractTsModuleContracts(initialSource, this.filePath);
    this.currentSigs = modContracts.functions;
    this.currentStaticSchemaHash = modContracts.staticSchemaHash;

    const exportedNames = [...this.currentSigs.values()]
      .filter((f) => f.isExported)
      .map((f) => f.name);
    if (exportedNames.length === 0) {
      throw new Error('ts-live-hot-reload: source must export at least one function');
    }
    this.exportNames = exportedNames;

    const compiled = compileTsSourceToR05Bytecode(initialSource, {
      filePath: this.filePath,
      entries: exportedNames,
      staticSchemaHash: this.currentStaticSchemaHash,
    });
    this.abiHash = compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : '';
    const baseBcPath = path.join(this.workDir, 'base.tbc');
    await writeFile(baseBcPath, compiled.bytes);

    const exportArgParts = [];
    const exportEntries = compiled.exportsByName instanceof Map
      ? [...compiled.exportsByName.entries()]
      : Object.entries(compiled.exportsByName);
    for (const [name, idx] of exportEntries) {
      const c = this.currentSigs.get(name);
      const sig = c?.sigHash ?? sha256(Buffer.from(`tsfg.sig.v1\0${name}`));
      const eff = c?.effectHash ?? sha256(Buffer.from(`tsfg.effect.v1\0pure`));
      const cap = c?.captureLayoutHash ?? sha256(Buffer.from(`tsfg.capture.v1\0top-level:0`));
      exportArgParts.push(`${name}=${idx}=${sig}=${eff}=${cap}=${this.currentStaticSchemaHash}`);
      this.codeVersions.set(name, 1);
      this.activeTiers.set(name, 'base_bytecode');
      // Pin the fixed Published Call Contract upper bound per ADR-0018 (never widened or narrowed).
      this.publishedContracts.set(name, {
        sigHash: sig,
        effectHash: eff,
        effectKey: c?.effectKey ?? 'pure',
        effectSet: new Set(c?.effects ?? []),
        captureLayoutHash: cap,
      });
    }

    const cliArgs = ['--serve', baseBcPath];
    if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
      cliArgs.push('--init-fns', compiled.initFnIndices.join(','));
    }
    if (exportArgParts.length > 0) {
      cliArgs.push('--exports', exportArgParts.join(','));
    }

    this.proc = spawn(this.runtimeExe, cliArgs, {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    this.proc.stdout.setEncoding('utf8');
    this.proc.stdout.on('data', (chunk) => {
      this._stdoutBuf += chunk;
      let nl;
      while ((nl = this._stdoutBuf.indexOf('\n')) !== -1) {
        const line = this._stdoutBuf.slice(0, nl).trim();
        this._stdoutBuf = this._stdoutBuf.slice(nl + 1);
        if (!line) continue;
        const waiter = this._pending.shift();
        if (waiter) {
          try {
            waiter.resolve(JSON.parse(line));
          } catch {
            waiter.reject(new Error(`ts-live-hot-reload: invalid JSON from runtime: ${line}`));
          }
        }
      }
    });
    this.proc.on('exit', (code) => {
      while (this._pending.length > 0) {
        this._pending.shift().reject(new Error(`ts-live-hot-reload: runtime exited unexpectedly (${code})`));
      }
    });

    const ready = await this._nextLine();
    if (ready.status !== 'ready') {
      throw new Error(`ts-live-hot-reload: unexpected handshake: ${JSON.stringify(ready)}`);
    }
    return ready;
  }

  _nextLine() {
    return new Promise((resolve, reject) => {
      this._pending.push({ resolve, reject });
    });
  }

  async _send(obj) {
    if (!this.proc || !this.proc.stdin.writable) {
      throw new Error('ts-live-hot-reload: runtime session is not active');
    }
    const p = this._nextLine();
    this.proc.stdin.write(JSON.stringify(obj) + '\n');
    return p;
  }

  /** Invoke an exported function on the persistent VM state. */
  async call(fnName, args = []) {
    return this._send({ op: 'call', fn: fnName, args: args.map(String) });
  }

  /** Query live runtime hot-reload status & per-slot versions/tiers. */
  async status() {
    return this._send({ op: 'status' });
  }

  _reachesTargets(startFn, targets, contractMaps, includeExports) {
    if (targets.size === 0) return false;
    const exportSet = new Set(this.exportNames);
    const visited = new Set([startFn]);
    const stack = [];
    const enqueueCallees = (fnName) => {
      for (const map of contractMaps) {
        const meta = map?.get(fnName);
        if (!meta?.directCalls) continue;
        for (const callee of meta.directCalls) {
          if ((includeExports || !exportSet.has(callee)) && !visited.has(callee)) {
            stack.push(callee);
          }
        }
      }
    };
    enqueueCallees(startFn);
    while (stack.length > 0) {
      const cur = stack.pop();
      if (visited.has(cur)) continue;
      visited.add(cur);
      if (targets.has(cur)) return true;
      enqueueCallees(cur);
    }
    return false;
  }

  /** Roll back one function to its previous live target with strictly monotonic codeVersion. */
  async rollback(fnName, opts = {}) {
    const res = await this._send({ op: 'rollback', fn: fnName });
    if (res.ok && typeof res.codeVersion === 'number') {
      this.codeVersions.set(fnName, res.codeVersion);
      if (res.tier) this.activeTiers.set(fnName, res.tier);

      // Native AOT patches statically link callees inside their DLL/SO. If any other exported function
      // is currently running on `patch_native` and reaches `fnName`, demote it to `patch_bytecode`
      // from `this.currentSource` so it dynamically dispatches to the rolled-back `FunctionCell`.
      if (!opts._skipNativeCallerSync) {
        const rolledTarget = new Set([fnName]);
        const staleNativeCallers = this.exportNames.filter((expName) =>
          expName !== fnName &&
          this.activeTiers.get(expName) === 'patch_native' &&
          this._reachesTargets(expName, rolledTarget, [this.currentSigs], true),
        );
        if (staleNativeCallers.length > 0) {
          this.patchSeq += 1;
          const syncBcPath = path.join(this.workDir, `rollback_sync_v${this.patchSeq}.tbc`);
          const compiled = compileTsSourceToR05Bytecode(this.currentSource, {
            filePath: this.filePath,
            entries: this.exportNames,
            abiHash: this.abiHash,
            staticSchemaHash: this.currentStaticSchemaHash,
          });
          await writeFile(syncBcPath, compiled.bytes);
          for (const caller of staleNativeCallers) {
            const pub = this.publishedContracts.get(caller);
            const meta = this.currentSigs.get(caller);
            const patchFnIdx = compiled.exportsByName instanceof Map
              ? compiled.exportsByName.get(caller)
              : compiled.exportsByName[caller];
            const nextVer = (this.codeVersions.get(caller) ?? 1) + 1;
            const demote = await this._send({
              op: 'patch_bc',
              fn: caller,
              bcPath: syncBcPath,
              patchFnIdx,
              sigHash: pub?.sigHash ?? meta?.sigHash ?? '',
              effectHash: pub?.effectHash ?? meta?.effectHash ?? '',
              captureLayoutHash: pub?.captureLayoutHash ?? meta?.captureLayoutHash ?? '',
              staticSchemaHash: this.currentStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (demote.ok) {
              this.codeVersions.set(caller, demote.codeVersion);
              this.activeTiers.set(caller, demote.tier);
            }
          }
        }
      }
    }
    return res;
  }

  /**
   * Incrementally diff `newSource` against the currently active source, enforce Published Call
   * Contracts (signatures, effects, captures) & static schema invariance (`forbidDataMigration`),
   * compile changed functions to bytecode (`.tbc`) or native AOT (`.dll`/`.so`), and atomically
   * hot-patch the running process (rolling back partial batch failures cleanly).
   *
   * @param {string} newSource
   * @param {{ tier?: 'bytecode' | 'native' }} [opts]
   */
  async applySourceUpdate(newSource, opts = {}) {
    const tier = opts.tier ?? 'bytecode';
    const diff = diffTsFunctions(this.currentSource, newSource, this.filePath);

    const applied = [];
    const rejected = [];

    // 1. Fail closed on module-level static global schema changes (`forbidDataMigration: true`)
    if (!diff.staticSchemaCompatible) {
      const targetFn = this.exportNames[0];
      const ver = (this.codeVersions.get(targetFn) ?? 1) + 1;
      const curMeta = this.currentSigs.get(targetFn);
      const rtReject = await this._send({
        op: 'patch_bc',
        fn: targetFn,
        bcPath: path.join(this.workDir, 'base.tbc'),
        patchFnIdx: 0,
        sigHash: curMeta?.sigHash ?? '',
        effectHash: curMeta?.effectHash ?? '',
        captureLayoutHash: curMeta?.captureLayoutHash ?? '',
        staticSchemaHash: diff.newStaticSchemaHash,
        abiHash: this.abiHash,
        targetTriple: this.targetTriple,
        codeVersion: ver,
      });
      rejected.push({
        fn: targetFn,
        code: 'r09-static-schema-mismatch',
        oldStaticSchemaHash: diff.oldStaticSchemaHash,
        newStaticSchemaHash: diff.newStaticSchemaHash,
        runtimeResponse: rtReject,
      });
      return { status: 'rejected', applied, rejected };
    }

    // 1b. Reject removal or de-exporting of previously exported functions cleanly
    const removedExports = this.exportNames.filter((name) => !diff.newMap.get(name)?.isExported);
    if (removedExports.length > 0) {
      for (const name of removedExports) {
        rejected.push({ fn: name, code: 'r09-export-removed' });
      }
      return { status: 'rejected', applied, rejected };
    }

    if (diff.changed.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    // 2. Validate against each exported function's fixed Published Call Contract (ADR-0018):
    //    - signature must match the published contract exactly
    //    - derived effects may narrow (`curEffects ⊆ publishedEffects`) while keeping the pinned
    //      `published.effectHash`; widening beyond `publishedEffects` is rejected fail-closed.
    const exportSet = new Set(this.exportNames);
    for (const ch of diff.changed) {
      if (!exportSet.has(ch.name)) continue;
      const pub = this.publishedContracts.get(ch.name);
      const curMeta = diff.newMap.get(ch.name);
      const sigOk = ch.signatureCompatible && (!pub || ch.newSigHash === pub.sigHash);
      const curEffects = curMeta?.effects ?? ch.newEffects ?? [];
      const effectOk = pub
        ? curEffects.every((e) => pub.effectSet.has(e))
        : ch.effectCompatible;
      if (!sigOk) {
        rejected.push({
          fn: ch.name,
          code: 'r09-signature-mismatch',
          oldSignature: ch.oldSignatureKey,
          newSignature: ch.newSignatureKey,
          runtimeResponse: /** @type {any} */ (undefined),
        });
      } else if (!effectOk) {
        rejected.push({
          fn: ch.name,
          code: 'r09-effect-mismatch',
          oldEffect: pub?.effectKey ?? ch.oldEffectKey,
          newEffect: ch.newEffectKey,
          runtimeResponse: /** @type {any} */ (undefined),
        });
      }
    }
    if (rejected.length > 0) {
      const firstBad = rejected.find((r) => exportSet.has(r.fn)) ?? rejected[0];
      const badDiff = diff.changed.find((c) => c.name === firstBad.fn);
      if (exportSet.has(firstBad.fn) && badDiff) {
        const ver = (this.codeVersions.get(firstBad.fn) ?? 1) + 1;
        const dummyBc = path.join(this.workDir, 'base.tbc');
        const rtReject = await this._send({
          op: 'patch_bc',
          fn: firstBad.fn,
          bcPath: dummyBc,
          patchFnIdx: 0,
          sigHash: badDiff.newSigHash,
          effectHash: badDiff.newEffectHash,
          captureLayoutHash: badDiff.captureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: ver,
        });
        firstBad.runtimeResponse = rtReject;
      }
      return { status: 'rejected', applied, rejected };
    }

    // 3. Collect directly changed exported functions plus:
    //    - exported bytecode callers that transitively call a changed/added/removed UNEXPORTED helper
    //      (bytecode callers already dispatch exported callees dynamically through FunctionCell), AND
    //    - exported `patch_native` callers that transitively call ANY changed/added/removed function
    //      (because native AOT DLLs/SOs statically link callees inside their compiled binary).
    const dirtyUnexported = new Set([
      ...diff.changed.filter((c) => !exportSet.has(c.name)).map((c) => c.name),
      ...diff.added.filter((a) => !exportSet.has(a.name)).map((a) => a.name),
      ...diff.removed.filter((r) => !exportSet.has(r.name)).map((r) => r.name),
    ]);
    const dirtyAll = new Set([
      ...diff.changed.map((c) => c.name),
      ...diff.added.map((a) => a.name),
      ...diff.removed.map((r) => r.name),
    ]);
    const changedByName = new Map(diff.changed.map((c) => [c.name, c]));
    const changedExported = [];
    for (const expName of this.exportNames) {
      const pub = this.publishedContracts.get(expName);
      if (changedByName.has(expName)) {
        const ch = changedByName.get(expName);
        changedExported.push({
          ...ch,
          // Pin Published Call Contract hashes on accepted narrowing patches (ADR-0018).
          newSigHash: pub?.sigHash ?? ch.newSigHash,
          newEffectHash: pub?.effectHash ?? ch.newEffectHash,
          captureLayoutHash: pub?.captureLayoutHash ?? ch.captureLayoutHash,
        });
      } else if (
        this._reachesTargets(expName, dirtyUnexported, [diff.newMap, diff.oldMap], false) ||
        (this.activeTiers.get(expName) === 'patch_native' &&
          this._reachesTargets(expName, dirtyAll, [diff.newMap, diff.oldMap], true))
      ) {
        const cur = diff.newMap.get(expName);
        if (cur) {
          changedExported.push({
            name: expName,
            newSigHash: pub?.sigHash ?? cur.sigHash,
            newEffectHash: pub?.effectHash ?? cur.effectHash,
            captureLayoutHash: pub?.captureLayoutHash ?? cur.captureLayoutHash,
          });
        }
      }
    }
    if (changedExported.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    this.patchSeq += 1;
    const seq = this.patchSeq;

    if (tier === 'bytecode') {
      const compiled = compileTsSourceToR05Bytecode(newSource, {
        filePath: this.filePath,
        entries: this.exportNames,
        abiHash: this.abiHash,
        staticSchemaHash: diff.newStaticSchemaHash,
      });
      const patchBcPath = path.join(this.workDir, `patch_v${seq}.tbc`);
      await writeFile(patchBcPath, compiled.bytes);

      for (const ch of changedExported) {
        const patchFnIdx = compiled.exportsByName instanceof Map
          ? compiled.exportsByName.get(ch.name)
          : compiled.exportsByName[ch.name];
        const nextVer = (this.codeVersions.get(ch.name) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_bc',
          fn: ch.name,
          bcPath: patchBcPath,
          patchFnIdx,
          sigHash: ch.newSigHash,
          effectHash: ch.newEffectHash,
          captureLayoutHash: ch.captureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: ch.name, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(ch.name, res.codeVersion);
          this.activeTiers.set(ch.name, res.tier);
          applied.push({ fn: ch.name, tier: res.tier, codeVersion: res.codeVersion, artifactPath: patchBcPath });
        }
      }
    } else if (tier === 'native') {
      const patchDir = path.join(this.workDir, `native_patch_v${seq}`);
      const isLinux = this.targetTriple === 'linux-x86_64-gnu';
      const commonNativeOpts = {
        filePath: this.filePath,
        entries: this.exportNames,
        profile: 'release',
        outDir: patchDir,
        tag: `hot_v${seq}`,
        abiHash: this.abiHash,
        staticSchemaHash: diff.newStaticSchemaHash,
      };
      const libArtifact = isLinux
        ? await compileTsToLinuxAot(newSource, { ...commonNativeOpts, mode: 'so' })
        : await compileTsToWindowsAot(newSource, { ...commonNativeOpts, mode: 'dll', emitPdb: false });
      const libPath = libArtifact.outPath ?? libArtifact.dllPath;
      const libBytes = await readFile(libPath);
      const libSha = `sha256:${createHash('sha256').update(libBytes).digest('hex')}`;

      for (const ch of changedExported) {
        const safeSym = ch.name.replace(/[^a-zA-Z0-9_]/g, '_');
        const nextVer = (this.codeVersions.get(ch.name) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_native',
          fn: ch.name,
          dllPath: libPath,
          sha256: libSha,
          symbol: `tsfg_val_${safeSym}`,
          sigHash: ch.newSigHash,
          effectHash: ch.newEffectHash,
          captureLayoutHash: ch.captureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: ch.name, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(ch.name, res.codeVersion);
          this.activeTiers.set(ch.name, res.tier);
          applied.push({ fn: ch.name, tier: res.tier, codeVersion: res.codeVersion, artifactPath: libPath, sha256: libSha });
        }
      }
    } else {
      throw new Error(`ts-live-hot-reload: unsupported tier '${tier}'`);
    }

    if (rejected.length === 0) {
      this.currentSource = newSource;
      this.currentSigs = diff.newMap;
      return { status: 'patched', applied, rejected };
    }
    // Atomic rollback of any functions applied earlier in this failed batch so session state never drifts.
    for (const a of applied) {
      await this.rollback(a.fn, { _skipNativeCallerSync: true });
    }
    return { status: 'rejected', applied: [], rejected };
  }

  /**
   * Watch a real `.ts` file on disk and automatically live-patch the running `tsfg-runtime`
   * process whenever the file is saved.
   */
  watchFile(tsFilePath, opts = {}) {
    const absPath = path.resolve(tsFilePath);
    const tier = opts.tier ?? 'bytecode';
    const debounceMs = opts.debounceMs ?? 60;
    let timer = null;
    let inFlight = Promise.resolve();

    this.watcher = watch(absPath, () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        inFlight = inFlight.then(async () => {
          try {
            const nextText = await readFile(absPath, 'utf8');
            const outcome = await this.applySourceUpdate(nextText, { tier });
            if (opts.onUpdate) opts.onUpdate(outcome);
          } catch (err) {
            if (opts.onError) opts.onError(err);
          }
        });
      }, debounceMs);
    });
    return this.watcher;
  }

  async stop() {
    if (this.watcher) {
      this.watcher.close();
      this.watcher = null;
    }
    if (this.proc) {
      try {
        await this._send({ op: 'shutdown' });
      } catch {}
      try {
        this.proc.stdin.end();
      } catch {}
      this.proc = null;
    }
  }
}
