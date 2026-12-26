// SPDX-License-Identifier: MIT
// Canonical HIR Contract Extraction, Function/Schema Diffing, and Bytecode Module Mapping.
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { canonical, sha256 } from '../../compiler/tsfg-identity.mjs';
import { resolveFrontendExe } from '../../compiler/tsfg-paths.mjs';
import {
  EFFECT_TO_DIAG_CODE,
  MARKER_TO_FORBIDDEN_EFFECT,
  effectViolatesForbidden,
  evaluateHirEffectPolicies,
} from '../project/manifest.mjs';

export function canonicalHostTriple() {
  if (process.platform === 'linux') return 'linux-x86_64-gnu';
  return 'windows-x86_64-msvc';
}

export function normalizeVirtualTsPath(filePath) {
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
    const err = Object.assign(
      new Error(`ts-live-hot-reload: tsfg-frontend HIR error: ${diagText || 'unknown error'}`),
      { diagnostics: parsed.diagnostics ?? [] },
    );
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
      markers: [...(fn.markers ?? [])].sort(),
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
        oldMarkers: prev.markers ?? [],
        newMarkers: cur.markers ?? [],
        oldEffects: prev.effects ?? [],
        newEffects: cur.effects ?? [],
        oldEffectKey: prev.effectKey,
        newEffectKey: cur.effectKey,
        oldEffectHash: prev.effectHash,
        newEffectHash: cur.effectHash,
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

/**
 * Deterministically map every compiled R05 bytecode function index (`compiled.tmeta.functions[i]`)
 * directly to its exact `tsfg.hir.v1` function unit, plus map every compiled global variable name
 * to its exact bytecode slot index.
 */
export function mapCompiledModuleToHir(compiled, hirMod) {
  const tmetaFns = compiled?.tmeta?.functions;
  if (!Array.isArray(tmetaFns)) {
    throw new TypeError('ts-live-hot-reload: compiled module missing unified tmeta.functions metadata');
  }
  const fnIdxByHirId = new Map();
  const hirIdByFnIdx = new Map();
  const manifest = [];
  for (let i = 0; i < tmetaFns.length; i++) {
    const tf = tmetaFns[i];
    const idx = Number.isInteger(tf.index) ? tf.index : i;
    const matched = tf.id ? (hirMod.functionsById.get(tf.id) ?? null) : null;
    if (matched) {
      fnIdxByHirId.set(matched.id, idx);
      hirIdByFnIdx.set(idx, matched.id);
      const kindForRuntime = (matched.kind === 'function' && !matched.exported)
        ? 'internal_helper'
        : matched.kind;
      manifest.push({
        fnIdx: idx,
        hirId: matched.id,
        name: matched.friendlyKey ?? matched.name,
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

/**
 * Classify whether a changed function violates an S2 forbidden effect upper bound
 * (`heap_alloc`, `gc_touch`, `host_io`) derived from its own markers, restricted callers,
 * session `effectPolicies`, or its Published Call Contract.
 * Returns null if the effect widening is not an S2 forbidden-effect expansion (e.g. `global_write`).
 */
export function classifyHotReloadForbiddenEffect({
  ch,
  curMeta,
  pub,
  diff,
  publishedContracts,
  effectPolicies = [],
}) {
  const curEffects = new Set(curMeta?.effects ?? ch.newEffects ?? []);
  const pubEffects = pub?.effectSet ?? new Set(ch.oldEffects ?? []);

  // 1. Collect explicit forbidden effects from this function's published/current markers
  //    AND from any transitive caller carrying @no_alloc / @no_gc / @no_host_io.
  const explicitForbids = new Set();
  const addMarkers = (markers) => {
    for (const mk of markers ?? []) {
      const f = MARKER_TO_FORBIDDEN_EFFECT[mk];
      if (f) explicitForbids.add(f);
    }
  };
  addMarkers(pub?.markers);
  addMarkers(curMeta?.markers);

  const reverseCallers = new Map();
  for (const map of [diff?.newById, diff?.oldById]) {
    if (!map) continue;
    for (const [callerId, meta] of map.entries()) {
      for (const calleeId of meta.directCalls ?? []) {
        if (!reverseCallers.has(calleeId)) reverseCallers.set(calleeId, new Set());
        reverseCallers.get(calleeId).add(callerId);
      }
    }
  }
  const visitedCallers = new Set([ch.id]);
  const stack = [...(reverseCallers.get(ch.id) ?? [])];
  while (stack.length > 0) {
    const cid = stack.pop();
    if (visitedCallers.has(cid)) continue;
    visitedCallers.add(cid);
    addMarkers(publishedContracts?.get(cid)?.markers);
    addMarkers(diff?.newById?.get(cid)?.markers);
    for (const up of reverseCallers.get(cid) ?? []) {
      if (!visitedCallers.has(up)) stack.push(up);
    }
  }

  for (const pol of effectPolicies ?? []) {
    const entryMeta = diff?.newById?.get(pol.entry) ?? diff?.newMap?.get(pol.entry) ?? diff?.oldMap?.get(pol.entry);
    if (entryMeta && visitedCallers.has(entryMeta.id)) {
      for (const f of pol.forbid ?? []) explicitForbids.add(f);
    }
  }

  // Check explicit marker / restricted-caller / policy prohibitions first (priority: no_alloc -> no_gc -> no_host_io).
  for (const forbidEff of ['heap_alloc', 'gc_touch', 'host_io']) {
    if (explicitForbids.has(forbidEff) && effectViolatesForbidden(curEffects, forbidEff)) {
      const policyDiags = evaluateHirEffectPolicies(
        diff?.newMod?.program,
        [{ entry: ch.id, forbid: [forbidEff] }],
      );
      const chain = policyDiags[0]?.callChain ?? [ch.friendlyKey ?? ch.name];
      return {
        code: EFFECT_TO_DIAG_CODE[forbidEff],
        forbiddenEffect: forbidEff,
        callChain: chain,
        message: `${EFFECT_TO_DIAG_CODE[forbidEff]}: hot-reload patch for '${ch.friendlyKey}' introduces forbidden effect '${forbidEff}' (call chain: ${chain.join(' -> ')} [${forbidEff}])`,
      };
    }
  }

  // 2. Published Call Contract upper bound for S2 effects (`heap_alloc`, `gc_touch`, `host_io`):
  //    expanding beyond a published contract that forbade these effects emits the S2 code.
  for (const forbidEff of ['heap_alloc', 'gc_touch', 'host_io']) {
    if (!pubEffects.has(forbidEff) && curEffects.has(forbidEff)) {
      const policyDiags = evaluateHirEffectPolicies(
        diff?.newMod?.program,
        [{ entry: ch.id, forbid: [forbidEff] }],
      );
      const chain = policyDiags[0]?.callChain ?? [ch.friendlyKey ?? ch.name];
      return {
        code: EFFECT_TO_DIAG_CODE[forbidEff],
        forbiddenEffect: forbidEff,
        callChain: chain,
        message: `${EFFECT_TO_DIAG_CODE[forbidEff]}: hot-reload patch for '${ch.friendlyKey}' widens Published Call Contract into '${forbidEff}' (call chain: ${chain.join(' -> ')} [${forbidEff}])`,
      };
    }
  }

  return null;
}

export function evaluateHotReloadPolicyViolations(hirProgram, effectPolicies = []) {
  if (!hirProgram || !Array.isArray(effectPolicies) || effectPolicies.length === 0) return [];
  return evaluateHirEffectPolicies(hirProgram, effectPolicies);
}
