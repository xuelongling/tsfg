// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload Session & Canonical HIR Contract Diff Engine.
// Drives real `.ts` source edits (exported functions, non-exported internal helpers,
// class constructors/methods/getters/setters/static methods, AND closures!) directly
// through the frozen official Go TypeScript frontend (`tsfg-frontend.exe --tsfg-hir-v1`),
// reading exact `function.id`, `signatureHash`, `effectHash`, `captureLayoutHash`, and
// `staticSchemaHash` straight from `tsfg.hir.v1`.
//
// Supports:
//   - Immediate Phase 1 Verified R05 Bytecode hot-patching (`patch_bytecode`)
//   - Direct Native AOT `.dll`/`.so` hot-patching (`patch_native`)
//   - True 3-Phase Hot Reload (`tier: 'three_phase'`): Old Native -> Immediate Verified Bytecode
//     -> Background Native DLL -> Atomic Swap & Epoch Reclamation (`reclaim`)
//   - Full End-to-End Transactional Module Schema Migration (`applyModuleReloadTx`:
//     `migrate_begin` -> `migrate_stage` -> `migrate_commit` | `migrate_rollback`)
//   - Live Rollback (`rollback`) & Interactive Debug Hooks (`call(..., { breakpointPc, debugStep })`)
//   - Guaranteed leak-free `stop()` tearing down child processes, file watchers, background
//     compiler workers, and pending debounce timers.
import { createHash } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, watch } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { parseCommonCoreMlir } from '../../compiler/common-mlir-parser.mjs';
import { canonical, sha256 } from '../../compiler/r04-identity.mjs';
import { emitCompilerServiceMessage } from '../../compiler/r04-protocols.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/r05-ts-driver.mjs';
import { compileTsToLinuxAot, compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  resolveFrontendExe,
  resolveRuntimeExe,
  resolveTempDir,
} from '../../compiler/tsfg-paths.mjs';
import { R09CompilerService } from './r09-compiler-service.mjs';

function canonicalHostTriple() {
  if (process.platform === 'linux') return 'linux-x86_64-gnu';
  return 'windows-x86_64-msvc';
}

function normalizeVirtualTsPath(filePath) {
  if (!filePath) return '/src/main.ts';
  const norm = filePath.replace(/\\/g, '/');
  if (norm.startsWith('/src/') && norm.endsWith('.ts')) return norm;
  const base = path.basename(norm).replace(/[^a-zA-Z0-9._-]/g, '_') || 'main.ts';
  return `/src/${base.endsWith('.ts') ? base : `${base}.ts`}`;
}

function stripSpans(value) {
  if (Array.isArray(value)) {
    return value.map(stripSpans);
  }
  if (value && typeof value === 'object') {
    const out = {};
    for (const k of Object.keys(value)) {
      if (k === 'span') continue;
      out[k] = stripSpans(value[k]);
    }
    return out;
  }
  return value;
}

function shortNameFromHirId(hirId) {
  if (typeof hirId !== 'string') return '';
  const idx = hirId.lastIndexOf(':');
  return idx >= 0 ? hirId.slice(idx + 1) : hirId;
}

function friendlyKeyForHirFn(fn) {
  if (fn.kind === 'function') return fn.name;
  if (fn.kind === 'getter') return `get:${fn.name}`;
  if (fn.kind === 'setter') return `set:${fn.name}`;
  if (fn.kind === 'static_method') return `static:${fn.name}`;
  if (fn.kind === 'method' || fn.kind === 'constructor') return fn.name;
  return fn.id;
}

/**
 * Invoke the frozen official Go TypeScript frontend (`tsfg-frontend.exe --tsfg-hir-v1`)
 * and return the canonical `tsfg.hir.v1` program.
 */
export function extractTsHirProgram(sourceText, filePath = '/src/main.ts', opts = {}) {
  const frontendExe = resolveFrontendExe(opts.frontend);
  if (!frontendExe || !existsSync(frontendExe)) {
    throw new Error(`ts-live-hot-reload: tsfg-frontend executable not found at ${frontendExe}`);
  }
  const rootFile = normalizeVirtualTsPath(filePath);
  const req = {
    rootFile,
    files: [{ path: rootFile, content: sourceText }],
    target: opts.targetTriple ?? canonicalHostTriple(),
  };
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify(req),
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (res.status !== 0) {
    throw new Error(`ts-live-hot-reload: tsfg-frontend --tsfg-hir-v1 failed (${res.status}): ${res.stderr || res.stdout}`);
  }
  const parsed = JSON.parse(res.stdout);
  if (parsed.status !== 'ok' || !parsed.program) {
    const diagText = (parsed.diagnostics ?? []).map((d) => `${d.code}: ${d.message}`).join('; ');
    const err = new Error(`ts-live-hot-reload: tsfg-frontend HIR error: ${diagText || 'unknown error'}`);
    err.diagnostics = parsed.diagnostics ?? [];
    throw err;
  }
  return { program: parsed.program, rootFile };
}

/**
 * Extract canonical module static schema hash and per-function Published Call Contracts
 * (covering exported functions, non-exported helpers, class constructors/methods/getters/setters/
 * static methods, AND closures) directly from `tsfg-frontend.exe --tsfg-hir-v1`.
 */
export function extractTsModuleContracts(sourceText, filePath = '/src/main.ts', opts = {}) {
  const { program } = extractTsHirProgram(sourceText, filePath, opts);
  const staticSchemaKey = program.staticSchemaKey ?? '';
  const staticSchemaHash = program.staticSchemaHash;
  const abiHash = program.abiHash ?? '';

  /** @type {Map<string, any>} */
  const functions = new Map();
  /** @type {Map<string, any>} */
  const functionsById = new Map();

  for (const fn of program.functions ?? []) {
    const effects = [...(fn.effects ?? [])].sort();
    const effectKey = effects.length > 0 ? effects.join(',') : 'pure';
    const directCalls = [...(fn.directCalls ?? [])].sort();
    const directCallNames = directCalls.map(shortNameFromHirId);
    const bodyHash = sha256(Buffer.from(canonical(stripSpans(fn.body ?? [])), 'utf8'));
    const entry = {
      id: fn.id,
      name: fn.name,
      friendlyKey: friendlyKeyForHirFn(fn),
      kind: fn.kind,
      isExported: Boolean(fn.exported),
      exported: Boolean(fn.exported),
      ownerClass: fn.ownerClass ?? null,
      parentFnId: fn.parentFnId ?? null,
      paramCount: (fn.params ?? []).length,
      params: fn.params ?? [],
      returnType: fn.returnType ?? 'void',
      captures: fn.captures ?? [],
      needsEnv: Boolean(fn.needsEnv),
      signatureKey: fn.signatureKey,
      signatureHash: fn.signatureHash,
      sigHash: fn.signatureHash,
      effects,
      effectKey,
      effectHash: fn.effectHash,
      captureLayoutHash: fn.captureLayoutHash,
      staticSchemaHash,
      bodyHash,
      directCalls,
      directCallNames,
    };
    functionsById.set(fn.id, entry);
    if (fn.kind !== 'module_init') {
      functions.set(entry.friendlyKey, entry);
    }
  }

  return {
    program,
    functions,
    functionsById,
    globals: program.globals ?? [],
    types: program.types ?? [],
    staticSchemaKey,
    staticSchemaHash,
    abiHash,
  };
}

/**
 * Extract canonical function contracts map from a TypeScript source file via `tsfg.hir.v1`.
 */
export function extractTsFunctionSignatures(sourceText, filePath = '/src/main.ts', opts = {}) {
  return extractTsModuleContracts(sourceText, filePath, opts).functions;
}

/**
 * Compute full per-function (exported, helper, class method/ctor/getter/setter/static, closure)
 * and module static-schema + globals diff between two TypeScript source versions using `tsfg.hir.v1`.
 */
export function diffTsFunctions(oldSource, newSource, filePath = '/src/main.ts', opts = {}) {
  const oldMod = extractTsModuleContracts(oldSource, filePath, opts);
  const newMod = extractTsModuleContracts(newSource, filePath, opts);
  const oldById = oldMod.functionsById;
  const newById = newMod.functionsById;

  const changed = [];
  const added = [];
  const removed = [];

  for (const [id, cur] of newById.entries()) {
    if (cur.kind === 'module_init') continue;
    const prev = oldById.get(id);
    if (!prev) {
      added.push(cur);
      continue;
    }
    if (
      prev.bodyHash !== cur.bodyHash ||
      prev.sigHash !== cur.sigHash ||
      prev.effectHash !== cur.effectHash ||
      prev.captureLayoutHash !== cur.captureLayoutHash
    ) {
      const prevEffSet = new Set(prev.effects ?? []);
      changed.push({
        id,
        name: cur.name,
        friendlyKey: cur.friendlyKey,
        kind: cur.kind,
        isExported: cur.isExported,
        ownerClass: cur.ownerClass,
        parentFnId: cur.parentFnId,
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
        oldCaptureLayoutHash: prev.captureLayoutHash,
        newCaptureLayoutHash: cur.captureLayoutHash,
        captureLayoutHash: cur.captureLayoutHash,
        captureLayoutCompatible: prev.captureLayoutHash === cur.captureLayoutHash,
        oldSignatureKey: prev.signatureKey,
        newSignatureKey: cur.signatureKey,
        signatureCompatible: prev.sigHash === cur.sigHash && prev.paramCount === cur.paramCount,
        oldBodyHash: prev.bodyHash,
        newBodyHash: cur.bodyHash,
      });
    }
  }
  for (const [id, prev] of oldById.entries()) {
    if (prev.kind === 'module_init') continue;
    if (!newById.has(id)) removed.push(prev);
  }

  // Compute global variable migration plan diff
  const oldGlobalsByName = new Map((oldMod.globals ?? []).map((g) => [g.name, g]));
  const newGlobalsByName = new Map((newMod.globals ?? []).map((g) => [g.name, g]));
  const preservedGlobals = [];
  const addedGlobals = [];
  const removedGlobals = [];
  const typeChangedGlobals = [];

  for (const [name, ng] of newGlobalsByName.entries()) {
    const og = oldGlobalsByName.get(name);
    if (!og) {
      addedGlobals.push({ name, type: ng.type, toSlot: ng.slotIndex, mutable: ng.mutable });
    } else if (og.type === ng.type) {
      preservedGlobals.push({ name, type: ng.type, fromSlot: og.slotIndex, toSlot: ng.slotIndex });
    } else {
      typeChangedGlobals.push({ name, oldType: og.type, newType: ng.type, fromSlot: og.slotIndex, toSlot: ng.slotIndex });
    }
  }
  for (const [name, og] of oldGlobalsByName.entries()) {
    if (!newGlobalsByName.has(name)) {
      removedGlobals.push({ name, type: og.type, fromSlot: og.slotIndex });
    }
  }

  return {
    changed,
    added,
    removed,
    oldMap: oldMod.functions,
    newMap: newMod.functions,
    oldById,
    newById,
    oldMod,
    newMod,
    staticSchemaCompatible: oldMod.staticSchemaHash === newMod.staticSchemaHash,
    oldStaticSchemaHash: oldMod.staticSchemaHash,
    newStaticSchemaHash: newMod.staticSchemaHash,
    globalsDiff: {
      preserved: preservedGlobals,
      added: addedGlobals,
      removed: removedGlobals,
      typeChanged: typeChangedGlobals,
    },
  };
}

function staticMethodMlirName(hf) {
  const ownerName = shortNameFromHirId(hf.ownerClass ?? '');
  const methodName = hf.name.includes('#') ? hf.name.slice(hf.name.lastIndexOf('#') + 1) : hf.name;
  return ownerName ? `__tsfg_static_${ownerName}_${methodName}` : `__tsfg_static_${methodName}`;
}

function syntheticClosureIndex(name) {
  if (typeof name !== 'string') return Number.MAX_SAFE_INTEGER;
  const m = name.match(/^__tsfg_fn_(\d+)$/);
  return m ? Number(m[1]) : Number.MAX_SAFE_INTEGER;
}

/**
 * Deterministically map every compiled R05 bytecode function index (`compiled.functions[i]`)
 * to its exact `tsfg.hir.v1` function unit (exported functions, non-exported helpers,
 * class constructors/methods/getters/setters/static methods, AND anonymous/sibling/nested/named
 * closures), plus map every compiled global variable name to its exact bytecode slot index.
 */
export function mapCompiledModuleToHir(compiled, hirMod) {
  // Unified M3 Core IR path: `compiled.tmeta.functions` carries exact 1-to-1 `tsfg.hir.v1` IDs & metadata!
  if (compiled.tmeta && Array.isArray(compiled.tmeta.functions)) {
    const fnIdxByHirId = new Map();
    const hirIdByFnIdx = new Map();
    const manifest = [];
    for (let i = 0; i < compiled.tmeta.functions.length; i++) {
      const tf = compiled.tmeta.functions[i];
      const idx = Number.isInteger(tf.index) ? tf.index : i;
      const entry = tf.id ? (hirMod.functionsById.get(tf.id) ?? null) : null;
      const matched = entry?.fn ?? null;
      if (matched) {
        fnIdxByHirId.set(matched.id, idx);
        hirIdByFnIdx.set(idx, matched.id);
        const kindForRuntime = (matched.kind === 'function' && !matched.exported)
          ? 'internal_helper'
          : matched.kind;
        manifest.push({
          fnIdx: idx,
          hirId: matched.id,
          name: entry?.friendlyKey ?? matched.name,
          kind: kindForRuntime,
          exported: Boolean(matched.exported),
          sigHash: matched.signatureHash,
          effectHash: matched.effectHash,
          captureLayoutHash: matched.captureLayoutHash,
          staticSchemaHash: hirMod.staticSchemaHash,
        });
      } else {
        manifest.push({
          fnIdx: idx,
          hirId: tf.id ?? '',
          name: tf.name ?? `fn_${idx}`,
          kind: tf.kind === 'module_init' ? 'module_init' : (tf.exported ? (tf.kind ?? 'function') : 'internal_helper'),
          exported: Boolean(tf.exported),
          sigHash: tf.signatureHash,
          effectHash: tf.effectHash,
          captureLayoutHash: tf.captureLayoutHash,
          staticSchemaHash: hirMod.staticSchemaHash,
        });
      }
    }
    const globalSlotsByName = new Map();
    const globalsList = Array.isArray(compiled.tmeta.globals)
      ? compiled.tmeta.globals
      : (Array.isArray(compiled.hir?.globals) ? compiled.hir.globals : []);
    for (let slot = 0; slot < globalsList.length; slot++) {
      const g = globalsList[slot];
      const slotIdx = Number.isInteger(g?.slot) ? g.slot : slot;
      if (g?.name) globalSlotsByName.set(g.name, slotIdx);
    }
    return { fnIdxByHirId, hirIdByFnIdx, manifest, globalSlotsByName };
  }

  const parsedMlir = parseCommonCoreMlir(compiled.canonicalMlir);
  const cHir = compiled.hir ?? { functions: [], types: [], globals: [] };

  const typeNameById = new Map();
  for (const t of cHir.types ?? []) {
    if (t.id && t.name) typeNameById.set(t.id, t.name);
  }
  const cFnById = new Map();
  for (const f of cHir.functions ?? []) {
    if (f.id) cFnById.set(f.id, f);
  }

  const hirFns = hirMod.program.functions ?? [];
  const usedHirIds = new Set();
  const matchedByFnIdx = new Map(); // mlir fnIdx -> matched HIR fn
  const hirIdByCanonicalId = new Map(); // canonical functionId -> matched HIR fn.id

  const lexicalDepthOf = (cf) => {
    let depth = 0;
    let cur = cf;
    const seen = new Set();
    while (cur?.lexicalParent && !seen.has(cur.lexicalParent)) {
      seen.add(cur.lexicalParent);
      depth += 1;
      cur = cFnById.get(cur.lexicalParent) ?? null;
    }
    return depth;
  };

  // Pass 1: Map ALL non-closure functions FIRST and record `hirIdByCanonicalId`.
  const closureItems = [];
  for (let i = 0; i < parsedMlir.functions.length; i++) {
    const mf = parsedMlir.functions[i];
    const cf = cFnById.get(mf.functionId);
    const isClosure = Boolean(cf?.lexicalParent) || mf.name.startsWith('__tsfg_fn_');
    if (isClosure) {
      closureItems.push({ idx: i, mf, cf, depth: Math.max(1, lexicalDepthOf(cf)) });
      continue;
    }

    let matched = null;
    if (mf.name === '$moduleInit' || mf.role === 'module-initializer' || mf.role === 'module-initialization') {
      matched = hirFns.find((hf) => hf.kind === 'module_init' && !usedHirIds.has(hf.id)) ?? null;
    } else if (cf?.ownerType) {
      const ownerName = typeNameById.get(cf.ownerType) ?? '';
      if (mf.name === 'constructor') {
        matched = hirFns.find(
          (hf) => hf.kind === 'constructor' && !usedHirIds.has(hf.id) &&
            (hf.ownerClass?.endsWith(`:${ownerName}`) || hf.name === `${ownerName}.constructor`),
        ) ?? null;
      } else if (mf.name.startsWith('__tsfg_get_')) {
        const propName = mf.name.slice('__tsfg_get_'.length);
        matched = hirFns.find(
          (hf) => hf.kind === 'getter' && !usedHirIds.has(hf.id) &&
            hf.ownerClass?.endsWith(`:${ownerName}`) &&
            (hf.name === `${ownerName}#${propName}` || hf.name.endsWith(`#${propName}`)),
        ) ?? null;
      } else if (mf.name.startsWith('__tsfg_set_')) {
        const propName = mf.name.slice('__tsfg_set_'.length);
        matched = hirFns.find(
          (hf) => hf.kind === 'setter' && !usedHirIds.has(hf.id) &&
            hf.ownerClass?.endsWith(`:${ownerName}`) &&
            (hf.name === `${ownerName}#${propName}` || hf.name.endsWith(`#${propName}`)),
        ) ?? null;
      } else if (mf.name.startsWith('__tsfg_static_')) {
        matched = hirFns.find(
          (hf) => hf.kind === 'static_method' && !usedHirIds.has(hf.id) &&
            hf.ownerClass?.endsWith(`:${ownerName}`) &&
            staticMethodMlirName(hf) === mf.name,
        ) ?? null;
      } else {
        matched = hirFns.find(
          (hf) => hf.kind === 'method' && !usedHirIds.has(hf.id) &&
            hf.ownerClass?.endsWith(`:${ownerName}`) &&
            (hf.name === `${ownerName}#${mf.name}` || hf.name.endsWith(`#${mf.name}`)),
        ) ?? null;
      }
    } else if (mf.name.startsWith('__tsfg_static_')) {
      matched = hirFns.find(
        (hf) => hf.kind === 'static_method' && !usedHirIds.has(hf.id) &&
          staticMethodMlirName(hf) === mf.name,
      ) ?? null;
    } else {
      matched = hirFns.find(
        (hf) => hf.kind === 'function' && hf.name === mf.name && !usedHirIds.has(hf.id),
      ) ?? null;
    }

    if (matched) {
      usedHirIds.add(matched.id);
      matchedByFnIdx.set(i, matched);
      if (mf.functionId) hirIdByCanonicalId.set(mf.functionId, matched.id);
    }
  }

  // Pass 2: Map ALL closures in ascending lexical depth order (depth 1, depth 2, ...),
  // resolving `parentHirId = hirIdByCanonicalId.get(cf.lexicalParent)` directly!
  const hirClosuresByParentId = new Map();
  const allHirClosures = [];
  for (let declIdx = 0; declIdx < hirFns.length; declIdx++) {
    const hf = hirFns[declIdx];
    if (hf.kind !== 'closure') continue;
    const entry = {
      hf,
      declIdx,
      start: Number.isFinite(hf.span?.start) ? hf.span.start : Number.MAX_SAFE_INTEGER,
    };
    allHirClosures.push(entry);
    const pId = hf.parentFnId ?? '';
    if (!hirClosuresByParentId.has(pId)) hirClosuresByParentId.set(pId, []);
    hirClosuresByParentId.get(pId).push(entry);
  }
  const sortHirClosures = (list) => list.sort((a, b) => (a.start - b.start) || (a.declIdx - b.declIdx));
  sortHirClosures(allHirClosures);
  for (const list of hirClosuresByParentId.values()) sortHirClosures(list);

  const sortCanonicalClosures = (list) => list.sort((a, b) => {
    const aStart = Number.isFinite(a.cf?.range?.start) ? a.cf.range.start : Number.MAX_SAFE_INTEGER;
    const bStart = Number.isFinite(b.cf?.range?.start) ? b.cf.range.start : Number.MAX_SAFE_INTEGER;
    if (aStart !== bStart) return aStart - bStart;
    const aNum = syntheticClosureIndex(a.mf.name);
    const bNum = syntheticClosureIndex(b.mf.name);
    if (aNum !== bNum) return aNum - bNum;
    return a.idx - b.idx;
  });

  const depths = [...new Set(closureItems.map((it) => it.depth))].sort((a, b) => a - b);
  for (const d of depths) {
    const atDepth = closureItems.filter((it) => it.depth === d);
    const byParentHirId = new Map();
    for (const item of atDepth) {
      const parentHirId = (item.cf?.lexicalParent ? hirIdByCanonicalId.get(item.cf.lexicalParent) : null) ?? '';
      if (!byParentHirId.has(parentHirId)) byParentHirId.set(parentHirId, []);
      byParentHirId.get(parentHirId).push(item);
    }

    for (const [parentHirId, group] of byParentHirId.entries()) {
      sortCanonicalClosures(group);
      const candidates = (hirClosuresByParentId.get(parentHirId) ?? []).filter((e) => !usedHirIds.has(e.hf.id));
      const unmatched = [];

      // Sub-pass 2a: Exact-name match priority for named function expression closures (e.g. `function myCl(...)`)
      for (const item of group) {
        const isNamedExpr = Boolean(item.mf.name) && !item.mf.name.startsWith('__tsfg_fn_');
        if (isNamedExpr) {
          const hit = candidates.find((e) => !usedHirIds.has(e.hf.id) && e.hf.name === item.mf.name);
          if (hit) {
            usedHirIds.add(hit.hf.id);
            matchedByFnIdx.set(item.idx, hit.hf);
            if (item.mf.functionId) hirIdByCanonicalId.set(item.mf.functionId, hit.hf.id);
            continue;
          }
        }
        unmatched.push(item);
      }

      // Sub-pass 2b: Pair remaining canonical closures 1-to-1 in source order against remaining parent HIR closures
      for (const item of unmatched) {
        const hit = candidates.find((e) => !usedHirIds.has(e.hf.id)) ??
          allHirClosures.find((e) => !usedHirIds.has(e.hf.id)) ?? null;
        if (hit) {
          usedHirIds.add(hit.hf.id);
          matchedByFnIdx.set(item.idx, hit.hf);
          if (item.mf.functionId) hirIdByCanonicalId.set(item.mf.functionId, hit.hf.id);
        }
      }
    }
  }

  // Pass 3: Emit index maps and manifest in exact MLIR function index order
  const fnIdxByHirId = new Map();
  const hirIdByFnIdx = new Map();
  const manifest = [];
  for (let i = 0; i < parsedMlir.functions.length; i++) {
    const mf = parsedMlir.functions[i];
    const matched = matchedByFnIdx.get(i) ?? null;
    if (matched) {
      const entry = hirMod.functionsById.get(matched.id);
      fnIdxByHirId.set(matched.id, i);
      hirIdByFnIdx.set(i, matched.id);
      const kindForRuntime = (matched.kind === 'function' && !matched.exported)
        ? 'internal_helper'
        : matched.kind;
      manifest.push({
        fnIdx: i,
        hirId: matched.id,
        name: entry?.friendlyKey ?? matched.name,
        kind: kindForRuntime,
        exported: Boolean(matched.exported),
        sigHash: matched.signatureHash,
        effectHash: matched.effectHash,
        captureLayoutHash: matched.captureLayoutHash,
        staticSchemaHash: hirMod.staticSchemaHash,
      });
    } else {
      manifest.push({
        fnIdx: i,
        hirId: '',
        name: mf.name,
        kind: mf.name === '$moduleInit' ? 'module_init' : 'internal_helper',
        exported: false,
        staticSchemaHash: hirMod.staticSchemaHash,
      });
    }
  }

  // Exact bytecode global slot index by global variable name
  const globalSlotsByName = new Map();
  for (const g of parsedMlir.globalsById.values()) {
    if (g.name && Number.isInteger(g.index)) {
      globalSlotsByName.set(g.name, g.index);
    }
  }

  return { fnIdxByHirId, hirIdByFnIdx, manifest, globalSlotsByName };
}

/**
 * Live persistent TypeScript function-level hot-reload session backed by `tsfg-runtime --serve`
 * (routing ALL functions through `eng.hot.cells`), official `tsfg-frontend.exe --tsfg-hir-v1`,
 * background native compilation (`R09CompilerService`), and transactional `ModuleReloadTx`.
 */
export class TsLiveHotReloadSession {
  constructor(opts = {}) {
    this.workDir = opts.workDir ?? path.join(resolveTempDir('r09-ts-live'), `sess_${Date.now()}_${Math.floor(Math.random() * 1e6)}`);
    this.runtimeExe = resolveRuntimeExe(opts.runtimeExe);
    this.frontendExe = resolveFrontendExe(opts.frontendExe ?? opts.frontend);
    this.filePath = opts.filePath ?? '/src/main.ts';
    this.targetTriple = opts.targetTriple ?? canonicalHostTriple();
    this.compilerService = opts.compilerService ?? new R09CompilerService({ workRoot: path.join(this.workDir, 'svc') });
    this._ownsCompilerService = !opts.compilerService;

    this.proc = null;
    this.currentSource = '';
    this.currentHir = null;
    this.currentSigs = new Map();
    this.currentById = new Map();
    this.currentStaticSchemaHash = '';
    this.staticEpoch = 1;
    this.abiHash = '';
    this.codeVersions = new Map(); // hirId -> u64
    this.activeTiers = new Map(); // hirId -> tier string
    this.fnIdxByHirId = new Map(); // hirId -> live FunctionCell fnIdx
    this.hirIdByName = new Map(); // friendly name -> hirId
    this.globalSlotsByName = new Map(); // global var name -> bytecode slot index
    /** @type {Map<string, { hirId: string, name: string, sigHash: string, effectHash: string, effectKey: string, effectSet: Set<string>, captureLayoutHash: string }>} */
    this.publishedContracts = new Map(); // hirId -> pinned Published Call Contract (ADR-0018)
    this.exportNames = [];
    this.patchSeq = 0;
    this.watcher = null;
    this._watchTimer = null;
    this._activeTimers = new Set();
    this._bgAbortControllers = new Set();
    this._bgPromises = new Set();
    this._editGeneration = 0;
    this._stopped = false;
    this._stdoutBuf = '';
    this._pending = [];
  }

  _hirIdFor(nameOrId) {
    if (this.fnIdxByHirId.has(nameOrId)) return nameOrId;
    return this.hirIdByName.get(nameOrId) ?? null;
  }

  _bindModuleState(hirMod, mapping) {
    this.currentHir = hirMod;
    this.currentSigs = hirMod.functions;
    this.currentById = hirMod.functionsById;
    this.currentStaticSchemaHash = hirMod.staticSchemaHash;
    this.fnIdxByHirId = mapping.fnIdxByHirId;
    this.globalSlotsByName = mapping.globalSlotsByName;
    this.hirIdByName.clear();
    this.codeVersions.clear();
    this.activeTiers.clear();
    this.publishedContracts.clear();

    for (const m of mapping.manifest) {
      if (!m.hirId) continue;
      const entry = hirMod.functionsById.get(m.hirId);
      if (!entry) continue;
      this.hirIdByName.set(entry.friendlyKey, m.hirId);
      if (entry.kind === 'function') this.hirIdByName.set(entry.name, m.hirId);
      this.codeVersions.set(m.hirId, 1);
      this.activeTiers.set(m.hirId, 'base_bytecode');
      this.publishedContracts.set(m.hirId, {
        hirId: m.hirId,
        name: entry.friendlyKey,
        sigHash: entry.sigHash,
        effectHash: entry.effectHash,
        effectKey: entry.effectKey,
        effectSet: new Set(entry.effects ?? []),
        captureLayoutHash: entry.captureLayoutHash,
      });
    }
    this.exportNames = [...hirMod.functionsById.values()]
      .filter((f) => f.isExported && f.kind === 'function')
      .map((f) => f.name);
  }

  /**
   * Compile initial TypeScript source and launch persistent `tsfg-runtime --serve`.
   */
  async start(initialSource) {
    if (!existsSync(this.runtimeExe)) {
      throw new Error(`ts-live-hot-reload: tsfg-runtime executable not found at ${this.runtimeExe}`);
    }
    this._stopped = false;
    await mkdir(this.workDir, { recursive: true });
    this.currentSource = initialSource;

    const hirMod = extractTsModuleContracts(initialSource, this.filePath, {
      frontend: this.frontendExe,
      targetTriple: this.targetTriple,
    });
    const exportedNames = [...hirMod.functionsById.values()]
      .filter((f) => f.isExported && f.kind === 'function')
      .map((f) => f.name);
    if (exportedNames.length === 0) {
      throw new Error('ts-live-hot-reload: source must export at least one function');
    }

    const compiled = compileTsSourceToR05Bytecode(initialSource, {
      filePath: this.filePath,
      entries: exportedNames,
      staticSchemaHash: hirMod.staticSchemaHash,
      frontend: this.frontendExe,
    });
    this.abiHash = compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : '';
    const mapping = mapCompiledModuleToHir(compiled, hirMod);
    this._bindModuleState(hirMod, mapping);

    const baseBcPath = path.join(this.workDir, 'base.tbc');
    await writeFile(baseBcPath, compiled.bytes);
    const manifestPath = path.join(this.workDir, 'functions_manifest.json');
    await writeFile(manifestPath, JSON.stringify(mapping.manifest), 'utf8');

    const cliArgs = [
      '--serve',
      baseBcPath,
      '--static-schema',
      hirMod.staticSchemaHash,
      '--functions-manifest',
      manifestPath,
    ];
    if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
      cliArgs.push('--init-fns', compiled.initFnIndices.join(','));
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
        this._pending.shift().reject(new Error(`ts-live-hot-reload: runtime exited (${code})`));
      }
    });

    const ready = await this._nextLine();
    if (ready.status !== 'ready') {
      throw new Error(`ts-live-hot-reload: unexpected handshake: ${JSON.stringify(ready)}`);
    }
    this.staticEpoch = ready.staticEpoch ?? 1;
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

  /** Invoke a function on the persistent VM state (with optional debug hook parameters). */
  async call(fnName, args = [], opts = {}) {
    const req = { op: 'call', fn: fnName, args: args.map(String) };
    if (opts.fuel !== undefined) req.fuel = opts.fuel;
    if (opts.breakpointPc !== undefined) req.breakpointPc = opts.breakpointPc;
    if (opts.breakpointOffset !== undefined) req.breakpointOffset = opts.breakpointOffset;
    if (opts.debugStep !== undefined) req.debugStep = Boolean(opts.debugStep);
    return this._send(req);
  }

  /** Query live runtime hot-reload status & per-cell versions/tiers/epoch. */
  async status() {
    return this._send({ op: 'status' });
  }

  /** Trigger explicit epoch reclamation on the running runtime. */
  async reclaim() {
    return this._send({ op: 'reclaim' });
  }

  _reachesHirTargets(startHirId, targetHirIds, byIdMaps) {
    if (targetHirIds.size === 0) return false;
    const visited = new Set([startHirId]);
    const stack = [];
    const enqueue = (id) => {
      for (const map of byIdMaps) {
        const meta = map?.get(id);
        if (!meta?.directCalls) continue;
        for (const calleeId of meta.directCalls) {
          if (!visited.has(calleeId)) stack.push(calleeId);
        }
      }
    };
    enqueue(startHirId);
    while (stack.length > 0) {
      const cur = stack.pop();
      if (visited.has(cur)) continue;
      visited.add(cur);
      if (targetHirIds.has(cur)) return true;
      enqueue(cur);
    }
    return false;
  }

  _cancelBackgroundCompiles() {
    this._editGeneration += 1;
    for (const ac of [...this._bgAbortControllers]) {
      try {
        ac.abort();
      } catch {}
    }
    this._bgAbortControllers.clear();
  }

  /** Roll back one function (exported, helper, class method, or closure) to its previous live target. */
  async rollback(fnNameOrId, opts = {}) {
    if (!opts._skipBgCancel) {
      this._cancelBackgroundCompiles();
    }
    const hirId = this._hirIdFor(fnNameOrId);
    const req = hirId && this.fnIdxByHirId.has(hirId)
      ? { op: 'rollback', hirId, fnIdx: this.fnIdxByHirId.get(hirId) }
      : { op: 'rollback', fn: fnNameOrId };
    const res = await this._send(req);
    if (res.ok && typeof res.codeVersion === 'number' && hirId) {
      this.codeVersions.set(hirId, res.codeVersion);
      if (res.tier) this.activeTiers.set(hirId, res.tier);

      // Native AOT patches statically link callees inside their DLL/SO. If any other exported function
      // is currently running on `patch_native` and reaches `hirId`, demote it to `patch_bytecode`
      // from `this.currentSource` so it dynamically dispatches through `eng.hot.cells`.
      if (!opts._skipNativeCallerSync) {
        const rolledTarget = new Set([hirId]);
        const staleNativeCallers = this.exportNames
          .map((n) => this._hirIdFor(n))
          .filter((id) =>
            id &&
            id !== hirId &&
            this.activeTiers.get(id) === 'patch_native' &&
            this._reachesHirTargets(id, rolledTarget, [this.currentById]),
          );
        if (staleNativeCallers.length > 0) {
          this.patchSeq += 1;
          const syncBcPath = path.join(this.workDir, `rollback_sync_v${this.patchSeq}.tbc`);
          const compiled = compileTsSourceToR05Bytecode(this.currentSource, {
            filePath: this.filePath,
            entries: this.exportNames,
            abiHash: this.abiHash,
            staticSchemaHash: this.currentStaticSchemaHash,
            frontend: this.frontendExe,
          });
          const mapping = mapCompiledModuleToHir(compiled, this.currentHir);
          await writeFile(syncBcPath, compiled.bytes);
          for (const callerId of staleNativeCallers) {
            const pub = this.publishedContracts.get(callerId);
            const patchFnIdx = mapping.fnIdxByHirId.get(callerId);
            const fnIdx = this.fnIdxByHirId.get(callerId);
            if (patchFnIdx === undefined || fnIdx === undefined) continue;
            const nextVer = (this.codeVersions.get(callerId) ?? 1) + 1;
            const demote = await this._send({
              op: 'patch_bytecode',
              hirId: callerId,
              fnIdx,
              bcPath: syncBcPath,
              patchFnIdx,
              sigHash: pub?.sigHash ?? '',
              effectHash: pub?.effectHash ?? '',
              captureLayoutHash: pub?.captureLayoutHash ?? '',
              staticSchemaHash: this.currentStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (demote.ok) {
              this.codeVersions.set(callerId, demote.codeVersion);
              this.activeTiers.set(callerId, demote.tier);
            }
          }
        }
      }
    }
    return res;
  }

  /**
   * Incrementally diff `newSource` against the currently active source via `tsfg-frontend.exe --tsfg-hir-v1`,
   * enforce Published Call Contracts (signatureHash, effectHash, captureLayoutHash) & static schema
   * invariance (`forbidDataMigration`), and hot-patch ALL changed function units (exported functions,
   * non-exported helpers, class methods/constructors/getters/setters, AND closures!) in `eng.hot.cells`.
   *
   * Supports:
   *   - `tier: 'bytecode'` (immediate verified R05 bytecode patch)
   *   - `tier: 'native'` (direct native AOT DLL patch)
   *   - `tier: 'three_phase'` (true 3-phase: Old Native -> Immediate Verified Bytecode -> Background Native DLL -> Atomic Swap & Reclaim)
   *
   * @param {string} newSource
   * @param {{ tier?: 'bytecode' | 'native' | 'three_phase', onBytecodePhase?: Function, onNativePhase?: Function, waitForNative?: boolean }} [opts]
   */
  async applySourceUpdate(newSource, opts = {}) {
    if (this._stopped) {
      throw new Error('ts-live-hot-reload: session has been stopped');
    }
    const tier = opts.tier ?? 'bytecode';
    const diff = diffTsFunctions(this.currentSource, newSource, this.filePath, {
      frontend: this.frontendExe,
      targetTriple: this.targetTriple,
    });

    const applied = [];
    const rejected = [];

    // 1. Fail closed on module-level static global schema changes (`forbidDataMigration: true`)
    if (!diff.staticSchemaCompatible) {
      const targetName = this.exportNames[0];
      const targetId = this._hirIdFor(targetName);
      const targetFnIdx = targetId ? this.fnIdxByHirId.get(targetId) : 0;
      const ver = (this.codeVersions.get(targetId) ?? 1) + 1;
      const pub = this.publishedContracts.get(targetId);
      const rtReject = await this._send({
        op: 'patch_bytecode',
        fn: targetName,
        fnIdx: targetFnIdx,
        bcPath: path.join(this.workDir, 'base.tbc'),
        patchFnIdx: 0,
        sigHash: pub?.sigHash ?? '',
        effectHash: pub?.effectHash ?? '',
        captureLayoutHash: pub?.captureLayoutHash ?? '',
        staticSchemaHash: diff.newStaticSchemaHash,
        abiHash: this.abiHash,
        targetTriple: this.targetTriple,
        codeVersion: ver,
      });
      rejected.push({
        fn: targetName,
        hirId: targetId,
        code: 'r09-static-schema-mismatch',
        oldStaticSchemaHash: diff.oldStaticSchemaHash,
        newStaticSchemaHash: diff.newStaticSchemaHash,
        runtimeResponse: rtReject,
      });
      return { status: 'rejected', applied, rejected };
    }

    // 1b. Reject removal or de-exporting of previously exported functions cleanly
    const removedExports = this.exportNames.filter((name) => {
      const fn = diff.newMap.get(name);
      return !fn || !fn.isExported;
    });
    if (removedExports.length > 0) {
      for (const name of removedExports) {
        rejected.push({ fn: name, code: 'r09-export-removed' });
      }
      return { status: 'rejected', applied, rejected };
    }

    if (diff.changed.length === 0 && diff.added.length === 0 && diff.removed.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    // 2. Validate ALL changed functions (exported, helpers, class methods, AND closures!)
    //    against their pinned Published Call Contracts (ADR-0018):
    //    - signatureHash must match pinned contract
    //    - captureLayoutHash must match pinned contract (critical for live closures!)
    //    - derived effects may narrow (`curEffects ⊆ publishedEffects`) while preserving the pinned
    //      `published.effectHash`; widening beyond `publishedEffects` is rejected fail-closed.
    for (const ch of diff.changed) {
      const pub = this.publishedContracts.get(ch.id);
      if (!pub) continue; // Newly added function not in base cells
      const curMeta = diff.newById.get(ch.id);
      const sigOk = ch.signatureCompatible && ch.newSigHash === pub.sigHash;
      const capOk = ch.captureLayoutCompatible && ch.newCaptureLayoutHash === pub.captureLayoutHash;
      const curEffects = curMeta?.effects ?? ch.newEffects ?? [];
      const effectOk = curEffects.every((e) => pub.effectSet.has(e));

      if (!sigOk) {
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: 'r09-signature-mismatch',
          oldSignature: ch.oldSignatureKey,
          newSignature: ch.newSignatureKey,
          runtimeResponse: undefined,
        });
      } else if (!capOk) {
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: 'r09-capture-layout-mismatch',
          oldCaptureLayoutHash: ch.oldCaptureLayoutHash,
          newCaptureLayoutHash: ch.newCaptureLayoutHash,
          runtimeResponse: undefined,
        });
      } else if (!effectOk) {
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: 'r09-effect-mismatch',
          oldEffect: pub.effectKey,
          newEffect: ch.newEffectKey,
          runtimeResponse: undefined,
        });
      }
    }

    if (rejected.length > 0) {
      // Prefer reporting exported function violation first if present (matches caller expectations)
      const firstBad = rejected.find((r) => this.exportNames.includes(r.fn)) ?? rejected[0];
      const badDiff = diff.changed.find((c) => c.id === firstBad.hirId);
      const fnIdx = firstBad.hirId ? this.fnIdxByHirId.get(firstBad.hirId) : undefined;
      if (badDiff && fnIdx !== undefined) {
        const ver = (this.codeVersions.get(firstBad.hirId) ?? 1) + 1;
        const rtReject = await this._send({
          op: 'patch_bytecode',
          hirId: firstBad.hirId,
          fnIdx,
          bcPath: path.join(this.workDir, 'base.tbc'),
          patchFnIdx: 0,
          sigHash: badDiff.newSigHash,
          effectHash: badDiff.newEffectHash,
          captureLayoutHash: badDiff.newCaptureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: ver,
        });
        firstBad.runtimeResponse = rtReject;
      }
      return { status: 'rejected', applied, rejected };
    }

    // 3. Collect EVERY FunctionCell to patch:
    //    - Directly changed functions that already have a FunctionCell (exported, internal helpers,
    //      class methods/constructors/getters/setters/static methods, AND closures!)
    //    - ANY live FunctionCell (across ALL tiers!) reaching added, removed, or unmapped changed
    //      functions (e.g., helpers added post-start() and modified in subsequent edits!)
    //    - `patch_native` live cells that transitively reach ANY changed/added/removed function
    const dirtyAllIds = new Set([
      ...diff.changed.map((c) => c.id),
      ...diff.added.map((a) => a.id),
      ...diff.removed.map((r) => r.id),
    ]);
    const unmappedDirtyIds = new Set([
      ...diff.added.map((a) => a.id),
      ...diff.removed.map((r) => r.id),
      ...diff.changed.filter((c) => !this.fnIdxByHirId.has(c.id)).map((c) => c.id),
    ]);
    const targetIds = new Set();

    for (const ch of diff.changed) {
      if (this.fnIdxByHirId.has(ch.id)) {
        targetIds.add(ch.id);
      }
    }
    for (const liveId of this.fnIdxByHirId.keys()) {
      if (targetIds.has(liveId)) continue;
      if (
        this._reachesHirTargets(liveId, unmappedDirtyIds, [diff.newById, diff.oldById]) ||
        (this.activeTiers.get(liveId) === 'patch_native' &&
          this._reachesHirTargets(liveId, dirtyAllIds, [diff.newById, diff.oldById]))
      ) {
        targetIds.add(liveId);
      }
    }

    if (targetIds.size === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    const targets = [...targetIds].map((id) => {
      const pub = this.publishedContracts.get(id);
      const cur = diff.newById.get(id);
      return {
        hirId: id,
        fnIdx: this.fnIdxByHirId.get(id),
        name: cur?.friendlyKey ?? pub?.name ?? id,
        kind: cur?.kind ?? 'function',
        isExported: Boolean(cur?.isExported),
        sigHash: pub?.sigHash ?? cur?.sigHash ?? '',
        effectHash: pub?.effectHash ?? cur?.effectHash ?? '',
        captureLayoutHash: pub?.captureLayoutHash ?? cur?.captureLayoutHash ?? '',
      };
    });

    // Abort any stale background native compilation workers from an earlier edit generation!
    this._cancelBackgroundCompiles();
    const myGen = this._editGeneration;
    this.patchSeq += 1;
    const seq = this.patchSeq;

    const rollbackAppliedBatch = async () => {
      for (let i = applied.length - 1; i >= 0; i--) {
        try {
          await this.rollback(applied[i].hirId, { _skipNativeCallerSync: true, _skipBgCancel: true });
        } catch {}
      }
    };

    const applyBytecodeTargets = async (bcTargets, bcTag = `patch_v${seq}`) => {
      const compiled = compileTsSourceToR05Bytecode(newSource, {
        filePath: this.filePath,
        entries: this.exportNames,
        abiHash: this.abiHash,
        staticSchemaHash: diff.newStaticSchemaHash,
        frontend: this.frontendExe,
      });
      const mapping = mapCompiledModuleToHir(compiled, diff.newMod);
      const patchBcPath = path.join(this.workDir, `${bcTag}.tbc`);
      await writeFile(patchBcPath, compiled.bytes);

      const batchApplied = [];
      for (const t of bcTargets) {
        const patchFnIdx = mapping.fnIdxByHirId.get(t.hirId);
        if (patchFnIdx === undefined) {
          rejected.push({ fn: t.name, hirId: t.hirId, code: 'r09-function-not-found-in-patch' });
          continue;
        }
        const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_bytecode',
          hirId: t.hirId,
          fnIdx: t.fnIdx,
          bcPath: patchBcPath,
          patchFnIdx,
          sigHash: t.sigHash,
          effectHash: t.effectHash,
          captureLayoutHash: t.captureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: t.name, hirId: t.hirId, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(t.hirId, res.codeVersion);
          this.activeTiers.set(t.hirId, res.tier);
          const rec = {
            fn: t.name,
            hirId: t.hirId,
            functionId: res.functionId,
            kind: t.kind,
            tier: res.tier,
            codeVersion: res.codeVersion,
            artifactPath: patchBcPath,
          };
          applied.push(rec);
          batchApplied.push(rec);
        }
      }
      return batchApplied;
    };

    if (tier === 'bytecode') {
      try {
        await applyBytecodeTargets(targets);
      } catch (err) {
        rejected.push({
          fn: targets[0]?.name ?? '',
          hirId: targets[0]?.hirId ?? '',
          code: 'r09-bytecode-compile-failed',
          error: err?.message ?? String(err),
        });
      }
    } else if (tier === 'native') {
      const exportedTargets = targets.filter((t) => t.isExported && t.kind === 'function');
      const nonExportedTargets = targets.filter((t) => !(t.isExported && t.kind === 'function'));

      try {
        // Patch any non-exported helpers/methods/closures via verified bytecode cells first
        if (nonExportedTargets.length > 0) {
          await applyBytecodeTargets(nonExportedTargets, `patch_nonexp_v${seq}`);
        }
        if (rejected.length === 0 && exportedTargets.length > 0) {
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
          const compileNativeFn = opts.compileNative ?? (isLinux
            ? (src, o) => compileTsToLinuxAot(src, { ...o, mode: 'so' })
            : (src, o) => compileTsToWindowsAot(src, { ...o, mode: 'dll', emitPdb: false }));
          const libArtifact = await compileNativeFn(newSource, commonNativeOpts);
          const libPath = libArtifact.outPath ?? libArtifact.dllPath;
          const libBytes = await readFile(libPath);
          const libSha = `sha256:${createHash('sha256').update(libBytes).digest('hex')}`;

          for (const t of exportedTargets) {
            const safeSym = t.name.replace(/[^a-zA-Z0-9_]/g, '_');
            const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
            const res = await this._send({
              op: 'patch_native',
              hirId: t.hirId,
              fnIdx: t.fnIdx,
              dllPath: libPath,
              sha256: libSha,
              symbol: `tsfg_val_${safeSym}`,
              sigHash: t.sigHash,
              effectHash: t.effectHash,
              captureLayoutHash: t.captureLayoutHash,
              staticSchemaHash: diff.newStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (!res.ok) {
              rejected.push({ fn: t.name, hirId: t.hirId, code: res.error ?? 'runtime-reject', runtimeResponse: res });
            } else {
              this.codeVersions.set(t.hirId, res.codeVersion);
              this.activeTiers.set(t.hirId, res.tier);
              applied.push({
                fn: t.name,
                hirId: t.hirId,
                functionId: res.functionId,
                kind: t.kind,
                tier: res.tier,
                codeVersion: res.codeVersion,
                artifactPath: libPath,
                sha256: libSha,
              });
            }
          }
        }
      } catch (err) {
        rejected.push({
          fn: exportedTargets[0]?.name ?? targets[0]?.name ?? '',
          hirId: exportedTargets[0]?.hirId ?? targets[0]?.hirId ?? '',
          code: 'r09-native-compile-failed',
          error: err?.message ?? String(err),
        });
      }
    } else if (tier === 'three_phase') {
      // Phase 1 (IMMEDIATE): Publish verified R05 bytecode for ALL changed cells
      // (atomically transitions Old Native -> Verified Bytecode with zero stall!)
      let phase1Applied = [];
      try {
        phase1Applied = await applyBytecodeTargets(targets, `phase1_bc_v${seq}`);
      } catch (err) {
        rejected.push({
          fn: targets[0]?.name ?? '',
          hirId: targets[0]?.hirId ?? '',
          code: 'r09-bytecode-compile-failed',
          error: err?.message ?? String(err),
        });
      }
      if (rejected.length > 0) {
        await rollbackAppliedBatch();
        return { status: 'rejected', applied: [], rejected };
      }

      this.currentSource = newSource;
      this.currentHir = diff.newMod;
      this.currentSigs = diff.newMap;
      this.currentById = diff.newById;

      if (typeof opts.onBytecodePhase === 'function') {
        await opts.onBytecodePhase({ status: 'bytecode_live', applied: phase1Applied });
      }

      // Phase 2 (BACKGROUND): Compile native AOT DLL in background worker process while
      // live frames execute concurrently on Phase 1 Bytecode, then swap Bytecode -> New Native!
      const nativeCandidates = targets.filter((t) => t.isExported && t.kind === 'function');
      if (nativeCandidates.length === 0) {
        return {
          status: 'patched',
          phase1Bytecode: phase1Applied,
          phase2Native: [],
          applied: phase1Applied,
          rejected: [],
          backgroundNativePromise: Promise.resolve({ status: 'skipped', applied: [] }),
        };
      }

      const ac = new AbortController();
      this._bgAbortControllers.add(ac);
      const patchDir = path.join(this.workDir, `phase2_native_v${seq}`);
      const bgPromise = (async () => {
        try {
          const compiledNative = await this.compilerService.compileTsNativeBackground({
            sourceText: newSource,
            filePath: this.filePath,
            entries: this.exportNames,
            outDir: patchDir,
            tag: `hot_3p_v${seq}`,
            abiHash: this.abiHash,
            staticSchemaHash: diff.newStaticSchemaHash,
            targetTriple: this.targetTriple,
            signal: ac.signal,
          });
          if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
            return { status: 'superseded', applied: [] };
          }
          const phase2Applied = [];
          for (const t of nativeCandidates) {
            if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
              return { status: 'superseded', applied: phase2Applied };
            }
            const safeSym = t.name.replace(/[^a-zA-Z0-9_]/g, '_');
            const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
            const res = await this._send({
              op: 'patch_native',
              hirId: t.hirId,
              fnIdx: t.fnIdx,
              dllPath: compiledNative.libPath,
              sha256: compiledNative.libSha,
              symbol: `tsfg_val_${safeSym}`,
              sigHash: t.sigHash,
              effectHash: t.effectHash,
              captureLayoutHash: t.captureLayoutHash,
              staticSchemaHash: diff.newStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (res.ok) {
              this.codeVersions.set(t.hirId, res.codeVersion);
              this.activeTiers.set(t.hirId, res.tier);
              phase2Applied.push({
                fn: t.name,
                hirId: t.hirId,
                functionId: res.functionId,
                tier: res.tier,
                codeVersion: res.codeVersion,
                artifactPath: compiledNative.libPath,
                sha256: compiledNative.libSha,
              });
            }
          }
          const rec = await this.reclaim();
          const outcome = { status: 'native_live', applied: phase2Applied, reclaim: rec };
          if (typeof opts.onNativePhase === 'function') {
            await opts.onNativePhase(outcome);
          }
          return outcome;
        } catch (err) {
          if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
            return { status: 'aborted', applied: [] };
          }
          throw err;
        } finally {
          this._bgAbortControllers.delete(ac);
        }
      })();
      this._bgPromises.add(bgPromise);
      bgPromise.then(() => { this._bgPromises.delete(bgPromise); }, () => { this._bgPromises.delete(bgPromise); });

      if (opts.waitForNative) {
        const p2 = await bgPromise;
        return {
          status: 'patched',
          phase1Bytecode: phase1Applied,
          phase2Native: p2.applied ?? [],
          reclaim: p2.reclaim,
          applied: [...phase1Applied, ...(p2.applied ?? [])],
          rejected: [],
        };
      }
      return {
        status: 'patched',
        phase1Bytecode: phase1Applied,
        applied: phase1Applied,
        rejected: [],
        backgroundNativePromise: bgPromise,
      };
    } else {
      throw new Error(`ts-live-hot-reload: unsupported tier '${tier}'`);
    }

    if (rejected.length === 0) {
      this.currentSource = newSource;
      this.currentHir = diff.newMod;
      this.currentSigs = diff.newMap;
      this.currentById = diff.newById;
      return { status: 'patched', applied, rejected };
    }
    // Atomic rollback of any functions applied earlier in this failed batch so session state never drifts.
    await rollbackAppliedBatch();
    return { status: 'rejected', applied: [], rejected };
  }

  /**
   * Execute an explicit transactional `.ts` static-state schema migration (`ModuleReloadTx`:
   * `migrate_begin` -> `migrate_stage` -> `validate` -> `migrate_commit` | `migrate_rollback`)
   * when a `.ts` edit adds, removes, or modifies module globals!
   *
   * On ANY validation/stage error (or explicit rollback), pre-tx live state & staticEpoch are preserved untouched!
   */
  async applyModuleReloadTx(newSource, opts = {}) {
    if (this._stopped) {
      throw new Error('ts-live-hot-reload: session has been stopped');
    }
    // Abort any stale background native compilation workers so they can NEVER overwrite migrated cells!
    this._cancelBackgroundCompiles();
    const diff = diffTsFunctions(this.currentSource, newSource, this.filePath, {
      frontend: this.frontendExe,
      targetTriple: this.targetTriple,
    });
    const toEpoch = opts.toEpoch ?? (this.staticEpoch + 1);

    // 1. Begin transaction on live runtime
    const beginRes = await this._send({
      op: 'migrate_begin',
      staticSchemaHash: diff.newStaticSchemaHash,
      toEpoch,
    });
    if (!beginRes.ok) {
      return {
        status: 'rolled_back',
        phase: 'begin',
        error: beginRes.error,
        staticEpoch: this.staticEpoch,
        runtimeResponse: beginRes,
      };
    }

    // 2. Compile new module & compute exact bytecode global slot preservation plan
    let compiled;
    let mapping;
    try {
      const newExportNames = [...diff.newById.values()]
        .filter((f) => f.isExported && f.kind === 'function')
        .map((f) => f.name);
      if (newExportNames.length === 0) {
        throw new Error('r09-tx-no-exports');
      }
      compiled = compileTsSourceToR05Bytecode(newSource, {
        filePath: this.filePath,
        entries: newExportNames,
        abiHash: this.abiHash,
        staticSchemaHash: diff.newStaticSchemaHash,
        frontend: this.frontendExe,
      });
      mapping = mapCompiledModuleToHir(compiled, diff.newMod);
    } catch (err) {
      await this._send({ op: 'migrate_rollback' });
      return {
        status: 'rolled_back',
        phase: 'compile',
        error: err.message,
        staticEpoch: this.staticEpoch,
      };
    }

    const preserveSlots = [];
    for (const pg of diff.globalsDiff.preserved) {
      const fromSlot = this.globalSlotsByName.get(pg.name);
      const toSlot = mapping.globalSlotsByName.get(pg.name);
      if (fromSlot !== undefined && toSlot !== undefined) {
        preserveSlots.push({ fromSlot, toSlot, name: pg.name });
      }
    }

    // Allow caller-provided migration validator/transform to inspect or customize slot mappings & defaults
    let defaultValues = [];
    if (opts.defaultValues) {
      for (const dv of opts.defaultValues) {
        const slot = typeof dv.slot === 'number'
          ? dv.slot
          : mapping.globalSlotsByName.get(dv.name);
        defaultValues.push({ slot: slot ?? 9999, value: String(dv.value) });
      }
    }
    const plan = {
      fromEpoch: this.staticEpoch,
      toEpoch,
      oldStaticSchemaHash: diff.oldStaticSchemaHash,
      newStaticSchemaHash: diff.newStaticSchemaHash,
      globalsDiff: diff.globalsDiff,
      preserveSlots,
      defaultValues,
    };
    if (typeof opts.validate === 'function') {
      try {
        const ok = await opts.validate(plan);
        if (ok === false) {
          await this._send({ op: 'migrate_rollback' });
          return { status: 'rolled_back', phase: 'validate', error: 'migration-validation-rejected', staticEpoch: this.staticEpoch };
        }
      } catch (err) {
        await this._send({ op: 'migrate_rollback' });
        return { status: 'rolled_back', phase: 'validate', error: err.message, staticEpoch: this.staticEpoch };
      }
    }

    // Emit sealed R04 `tsfg.module-reload` envelope via R09CompilerService
    const txReq = emitCompilerServiceMessage({
      direction: 'request',
      operation: 'compile_module_reload',
      requestId: `tx-${this.staticEpoch}->${toEpoch}`,
      epoch: toEpoch,
      inputDigest: diff.newStaticSchemaHash,
    });
    const svcTx = await this.compilerService.handleRequest(txReq.bytes, {
      moduleId: sha256(Buffer.from(this.filePath)),
      fromEpoch: this.staticEpoch,
      toEpoch,
      previousSchemaHash: diff.oldStaticSchemaHash,
      nextSchemaHash: diff.newStaticSchemaHash,
      affectedGlobals: [
        ...diff.globalsDiff.added.map((g) => g.name),
        ...diff.globalsDiff.removed.map((g) => g.name),
        ...diff.globalsDiff.typeChanged.map((g) => g.name),
      ],
      phase: 'stage',
    });

    this.patchSeq += 1;
    const txBcPath = path.join(this.workDir, `migrate_epoch${toEpoch}_v${this.patchSeq}.tbc`);
    await writeFile(txBcPath, compiled.bytes);

    // 3. Stage migration on live runtime (validates bytecode, schema hash, slot bounds & transform!)
    const stageRes = await this._send({
      op: 'migrate_stage',
      bcPath: txBcPath,
      preserveSlots: (opts.preserveSlots ?? preserveSlots).map((p) => ({ fromSlot: p.fromSlot, toSlot: p.toSlot })),
      defaultValues,
      initFnIndices: compiled.initFnIndices ?? [],
      failTransform: Boolean(opts.failTransform),
    });
    if (!stageRes.ok) {
      return {
        status: 'rolled_back',
        phase: 'stage',
        error: stageRes.error,
        staticEpoch: this.staticEpoch,
        runtimeResponse: stageRes,
        reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
      };
    }

    if (opts.forceRollbackAfterStage) {
      const rbRes = await this._send({ op: 'migrate_rollback' });
      return {
        status: 'rolled_back',
        phase: 'rollback',
        staticEpoch: rbRes.staticEpoch ?? this.staticEpoch,
        runtimeResponse: rbRes,
        reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
      };
    }

    // 4. Commit migration atomically on live runtime!
    const commitRes = await this._send({
      op: 'migrate_commit',
      functions: mapping.manifest,
    });
    if (!commitRes.ok) {
      await this._send({ op: 'migrate_rollback' }).catch(() => {});
      return {
        status: 'rolled_back',
        phase: 'commit',
        error: commitRes.error,
        staticEpoch: this.staticEpoch,
        runtimeResponse: commitRes,
      };
    }

    this.currentSource = newSource;
    this.staticEpoch = commitRes.staticEpoch ?? toEpoch;
    this._bindModuleState(diff.newMod, mapping);

    return {
      status: 'committed',
      staticEpoch: this.staticEpoch,
      staticSchemaHash: this.currentStaticSchemaHash,
      globalsDiff: diff.globalsDiff,
      preservedSlots: preserveSlots,
      runtimeResponse: commitRes,
      reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
    };
  }

  /**
   * Watch a real `.ts` file on disk and automatically live-patch the running `tsfg-runtime`
   * process whenever the file is saved. All debounce timers are tracked & cleared on `stop()`.
   */
  watchFile(tsFilePath, opts = {}) {
    if (this._stopped) return null;
    if (this._watchTimer) {
      clearTimeout(this._watchTimer);
      this._activeTimers.delete(this._watchTimer);
      this._watchTimer = null;
    }
    if (this.watcher) {
      try {
        this.watcher.close();
      } catch {}
      this.watcher = null;
    }
    const absPath = path.resolve(tsFilePath);
    const tier = opts.tier ?? 'bytecode';
    const debounceMs = opts.debounceMs ?? 60;
    let inFlight = Promise.resolve();

    this.watcher = watch(absPath, () => {
      if (this._stopped) return;
      if (this._watchTimer) {
        clearTimeout(this._watchTimer);
        this._activeTimers.delete(this._watchTimer);
      }
      const t = setTimeout(() => {
        this._activeTimers.delete(t);
        if (this._watchTimer === t) this._watchTimer = null;
        if (this._stopped) return;
        inFlight = inFlight.then(async () => {
          if (this._stopped) return;
          try {
            const nextText = await readFile(absPath, 'utf8');
            if (this._stopped) return;
            const outcome = await this.applySourceUpdate(nextText, { tier });
            if (opts.onUpdate && !this._stopped) opts.onUpdate(outcome);
          } catch (err) {
            if (opts.onError && !this._stopped) opts.onError(err);
          }
        });
      }, debounceMs);
      this._watchTimer = t;
      this._activeTimers.add(t);
    });
    return this.watcher;
  }

  /**
   * Cleanly tear down file watchers, pending debounce/shutdown timers, background native
   * compilation workers, and the persistent `tsfg-runtime --serve` child process with zero hanging handles.
   */
  async stop() {
    this._stopped = true;
    this._cancelBackgroundCompiles();

    if (this._watchTimer) {
      clearTimeout(this._watchTimer);
      this._activeTimers.delete(this._watchTimer);
      this._watchTimer = null;
    }
    for (const t of this._activeTimers) {
      clearTimeout(t);
    }
    this._activeTimers.clear();

    if (this.watcher) {
      try {
        this.watcher.close();
      } catch {}
      this.watcher = null;
    }

    if (this._ownsCompilerService && this.compilerService) {
      await this.compilerService.stop();
    }
    if (this._bgPromises.size > 0) {
      await Promise.allSettled([...this._bgPromises]);
      this._bgPromises.clear();
    }

    if (this.proc) {
      const child = this.proc;
      this.proc = null;
      const exitPromise = new Promise((resolve) => {
        if (child.exitCode !== null || child.signalCode !== null) {
          resolve();
          return;
        }
        let settled = false;
        const done = () => {
          if (settled) return;
          settled = true;
          clearTimeout(forceTimer);
          resolve();
        };
        child.once('exit', done);
        child.once('close', done);
        const forceTimer = setTimeout(() => {
          try {
            child.kill();
          } catch {}
          done();
        }, 2000);
        if (typeof forceTimer.unref === 'function') forceTimer.unref();
      });

      try {
        if (child.stdin?.writable) {
          const stopSend = new Promise((resolve) => {
            const t = setTimeout(resolve, 1000);
            if (typeof t.unref === 'function') t.unref();
            this._pending.push({
              resolve: () => { clearTimeout(t); resolve(); },
              reject: () => { clearTimeout(t); resolve(); },
            });
            child.stdin.write(JSON.stringify({ op: 'stop' }) + '\n');
          });
          await stopSend;
        }
      } catch {}
      try {
        child.stdin?.end();
      } catch {}
      await exitPromise;
      try {
        child.stdout?.destroy();
        child.stderr?.destroy();
      } catch {}
    }
  }
}
