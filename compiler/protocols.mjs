// SPDX-License-Identifier: MIT
// R04 canonical producers & strict validators for:
//   - tsfg.tmeta (v1, with RF-01 deterministic Reflection Digest)
//   - tsfg.core-ir-exchange (v1)
//   - tsfg.native-patch (v1, .tpatch — cross-tier call & AOT GC stackmap contract)
//   - tsfg.module-reload (v1 — explicit transactional schema migration)
//   - tsfg.compiler-service (v1 — versioned RPC request/response protocol)
import { mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  canonical,
  contractSetId,
  effectHash,
  reflectionDigest,
  resolveTargetDescriptor,
  sealEnvelope,
  sha256,
  verifyEnvelope,
  WINDOWS_X64_TARGET,
} from './tsfg-identity.mjs';

const VALID_ROOT_KINDS = new Set(['derived_span', 'live_ref', 'nullable_ref', 'union_active_ref']);
const VALID_TIER_ADAPTERS = new Set(['aot_to_vm_thunk', 'direct_c_abi', 'vm_trampoline', 'wasm_table_slot']);
const VALID_CALLING_CONVENTIONS = new Set(['win64_c', 'sysv_c', 'wasm32_c', 'aapcs64_c', 'darwin_arm64_c']);
const VALID_ARTIFACT_FORMATS = new Set([
  'coff-dll',
  'coff-obj',
  'elf-so',
  'elf-static-obj',
  'macho-dylib',
  'macho-static-obj',
  'wasm-dylink',
  'wasm-module',
]);
const WASM_ARTIFACT_FORMATS = new Set(['wasm-dylink', 'wasm-module']);
const WASM_TIER_ADAPTERS = new Set(['aot_to_vm_thunk', 'vm_trampoline', 'wasm_table_slot']);
const VALID_DIALECTS = new Set(['tsfg_core', 'tsfg_program', 'tsfg_query']);
const VALID_RELOAD_PHASES = new Set(['begin', 'commit', 'rollback', 'stage', 'validate']);
const VALID_MIGRATION_MODES = new Set(['explicit_transform', 'none', 'reset_state']);
const VALID_SERVICE_OPS = new Set([
  'commit_pending_hot_reload',
  'compile_module_reload',
  'compile_patch',
  'discard_pending_hot_reload',
  'health',
  'inspect_abi',
  'migrate_begin',
  'migrate_commit',
  'migrate_rollback',
  'migrate_stage',
  'patch_batch_native',
  'patch_batch_stage',
]);
const VALID_SERVICE_STATUSES = new Set(['error', 'ok', 'rejected']);
const VALID_REFLECTION_MODES = new Set(['full', 'stripped']);
const DIGEST_RE = /^sha256:[0-9a-f]{64}$/;
const SEMANTIC_HASH_RE = /^[0-9a-f]{16}$/;
const VALID_VREG_RET_SLOTS = new Set([0, 1, 4]);
const VALID_GPU_BINDING_KINDS = new Set([
  'bindless_buffer_array',
  'bindless_texture_2d_array',
  'sampled_texture_2d',
  'sampler',
  'storage_buffer',
  'storage_texture_2d',
  'uniform_buffer',
]);
const VALID_GPU_BINDING_ACCESS = new Set(['readonly', 'readwrite', 'writeonly']);
const VALID_ACCUMULATE_OPS = new Set(['add', 'and', 'max', 'min', 'mul', 'or', 'sub', 'xor']);
const VALID_DOD_LAYOUT_KINDS = new Set(['abi_struct', 'component', 'coroutine', 'struct', 'value']);
const MAX_GPU_PUSH_CONSTANT_BYTES = 128;
const MAX_TMETA_P4_ENTRIES = 4096;

function isPowerOfTwoPositiveInt(n) {
  return Number.isInteger(n) && n >= 1 && (n & (n - 1)) === 0;
}

function isAbiTypeEntry(t) {
  return Boolean(
    t &&
      (t.abi === true ||
        t.isAbi === true ||
        t.kind === 'abi_struct' ||
        (Array.isArray(t.decorators) && t.decorators.some((d) => d === '@abi' || d === 'abi'))),
  );
}

function normalizeTmetaType(t, reflectionMode) {
  if (reflectionMode !== 'stripped') return t;
  if (isAbiTypeEntry(t)) {
    const fields = Array.isArray(t.fields)
      ? t.fields.map((f, idx) => ({
          ...(f.align !== undefined ? { align: f.align } : {}),
          fieldIndex: f.fieldIndex ?? idx,
          name: f.name,
          offset: f.offset,
          ...(f.size !== undefined ? { size: f.size } : {}),
          type: f.type,
        }))
      : [];
    return {
      ...(t.align !== undefined ? { align: t.align } : {}),
      abi: true,
      fields,
      id: t.id,
      ...(t.kind !== undefined ? { kind: t.kind } : {}),
      name: t.name,
      ...(t.size !== undefined ? { size: t.size } : {}),
      ...(t.stride !== undefined ? { stride: t.stride } : {}),
    };
  }
  const fields = Array.isArray(t.fields)
    ? t.fields.map((f, idx) => ({
        ...(f.align !== undefined ? { align: f.align } : {}),
        fieldIndex: idx,
        name: `f${idx}`,
        offset: f.offset,
        ...(f.size !== undefined ? { size: f.size } : {}),
        type: f.type,
      }))
    : [];
  return {
    ...(t.align !== undefined ? { align: t.align } : {}),
    fields,
    id: t.id,
    ...(t.kind !== undefined ? { kind: t.kind } : {}),
    name: t.name,
    ...(t.size !== undefined ? { size: t.size } : {}),
    ...(t.stride !== undefined ? { stride: t.stride } : {}),
    stripped: true,
  };
}

// ============================================================================
// 1. tsfg.tmeta (v1) + RF-01 Reflection Digest
// ============================================================================
export function emitTmetaArtifact(spec, opts = {}) {
  const reflectionMode = opts.reflectionMode ?? spec.reflectionMode ?? 'full';
  if (!VALID_REFLECTION_MODES.has(reflectionMode)) {
    throw new TypeError(`r04-tmeta-reflection-mode: invalid reflectionMode '${reflectionMode}' (expected 'full' or 'stripped')`);
  }
  const target = spec.target ?? WINDOWS_X64_TARGET;
  const components = [...(spec.components ?? [])].sort();
  const types = [...(spec.types ?? [])]
    .sort((a, b) => a.id.localeCompare(b.id))
    .map((t) => normalizeTmetaType(t, reflectionMode));
  const queries = [...(spec.queries ?? [])]
    .map((q) => ({
      conflictsWith: [...(q.conflictsWith ?? [])].sort(),
      name: q.name,
      queryTmetaDigest: q.queryTmetaDigest,
      reads: [...(q.reads ?? [])].sort(),
      writes: [...(q.writes ?? [])].sort(),
    }))
    .sort((a, b) => a.name.localeCompare(b.name));
  const functions = [...(spec.functions ?? [])]
    .sort((a, b) => a.functionId.localeCompare(b.functionId))
    .map((f, ordinal) => {
      const isExported = Boolean(f.exported ?? f.isExported ?? false);
      const emittedName = reflectionMode === 'stripped' && !isExported ? `fn_${ordinal}` : f.name;
      return {
        captureLayoutHash: f.captureLayoutHash,
        effectHash: f.effectHash ?? effectHash(f.effects ?? {}),
        functionId: f.functionId,
        name: emittedName,
        signatureHash: f.signatureHash,
        staticSchemaHash: f.staticSchemaHash,
      };
    });

  const coroutines = Array.isArray(spec.coroutines) && spec.coroutines.length > 0
    ? [...spec.coroutines]
      .map((c) => ({
        coroLayoutHash: c.coroLayoutHash,
        isValueCoroutine: Boolean(c.isValueCoroutine),
        stateCount: c.stateCount,
        stepFnId: c.stepFnId,
        suspendPoints: [...(c.suspendPoints ?? [])]
          .map((sp) => ({
            anchorKey: sp.anchorKey,
            liveSlots: [...(sp.liveSlots ?? [])]
              .map((ls) => ({
                name: ls.name,
                slotOffset: ls.slotOffset,
                type: ls.type,
              }))
              .sort((a, b) => a.slotOffset - b.slotOffset || a.name.localeCompare(b.name)),
            stateId: sp.stateId,
          }))
          .sort((a, b) => a.stateId - b.stateId),
      }))
      .sort((a, b) => a.stepFnId.localeCompare(b.stepFnId))
    : null;

  const functionHashes = Array.isArray(spec.functionHashes) && spec.functionHashes.length > 0
    ? [...spec.functionHashes]
      .map((fh) => ({
        fnIndex: fh.fnIndex,
        name: fh.name,
        ...(fh.scalarArgCount !== undefined ? { scalarArgCount: fh.scalarArgCount } : {}),
        semanticHash: fh.semanticHash,
        ...(fh.unboxedSymbol !== undefined ? { unboxedSymbol: fh.unboxedSymbol } : {}),
        ...(fh.vregArgCount !== undefined ? { vregArgCount: fh.vregArgCount } : {}),
        ...(fh.vregRetSlots !== undefined ? { vregRetSlots: fh.vregRetSlots } : {}),
      }))
      .sort((a, b) => a.fnIndex - b.fnIndex)
    : null;

  const gpuKernels = Array.isArray(spec.gpuKernels) && spec.gpuKernels.length > 0
    ? [...spec.gpuKernels]
      .map((k) => ({
        bindings: [...(k.bindings ?? [])]
          .map((b) => ({
            access: b.access,
            binding: b.binding,
            isBindless: Boolean(b.isBindless),
            kind: b.kind,
            name: b.name,
            nonUniformIndex: Boolean(b.nonUniformIndex),
          }))
          .sort((a, b) => a.binding - b.binding),
        indirectDispatch: Boolean(k.indirectDispatch),
        name: k.name,
        pushConstantBytes: k.pushConstantBytes ?? 0,
        usesSubgroups: Boolean(k.usesSubgroups),
        webgpuMegaBuffer: Boolean(k.webgpuMegaBuffer),
        workgroupSize: [...(k.workgroupSize ?? [1, 1, 1])],
      }))
      .sort((a, b) => a.name.localeCompare(b.name))
    : null;

  const accumulateQueries = Array.isArray(spec.accumulateQueries) && spec.accumulateQueries.length > 0
    ? [...spec.accumulateQueries]
      .map((q) => ({
        compName: q.compName,
        fieldName: q.fieldName,
        opKind: q.opKind,
        systemName: q.systemName,
      }))
      .sort((a, b) =>
        a.systemName.localeCompare(b.systemName) ||
        a.compName.localeCompare(b.compName) ||
        a.fieldName.localeCompare(b.fieldName) ||
        a.opKind.localeCompare(b.opKind))
    : null;

  const dodLayouts = Array.isArray(spec.dodLayouts) && spec.dodLayouts.length > 0
    ? [...spec.dodLayouts]
      .map((d) => ({
        alignment: d.alignment,
        byteSize: d.byteSize,
        kind: d.kind,
        paddingBytes: d.paddingBytes,
        soaCols: d.soaCols,
        typeName: d.typeName,
      }))
      .sort((a, b) => a.typeName.localeCompare(b.typeName))
    : null;

  const core = {
    abiHash: spec.abiHash,
    ...(accumulateQueries ? { accumulateQueries } : {}),
    components,
    ...(coroutines ? { coroutines } : {}),
    ...(dodLayouts ? { dodLayouts } : {}),
    ...(functionHashes ? { functionHashes } : {}),
    functions,
    ...(gpuKernels ? { gpuKernels } : {}),
    queries,
    target,
    types,
  };
  const payload = {
    abiHash: spec.abiHash,
    ...(accumulateQueries ? { accumulateQueries } : {}),
    components,
    contractSetId: spec.contractSetId ?? contractSetId(),
    ...(coroutines ? { coroutines } : {}),
    ...(dodLayouts ? { dodLayouts } : {}),
    ...(functionHashes ? { functionHashes } : {}),
    functions,
    ...(gpuKernels ? { gpuKernels } : {}),
    inputIdentity: spec.inputIdentity,
    queries,
    reflectionDigest: reflectionDigest(core),
    target,
    types,
  };
  return sealEnvelope('tsfg.tmeta', 1, payload);
}

export function validateTmetaArtifact(bytes, expected = {}) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.tmeta', 1, { maxBytes: 8388608, maxDepth: 64 });
  if (!DIGEST_RE.test(payload.abiHash) || !DIGEST_RE.test(payload.inputIdentity) || !DIGEST_RE.test(payload.contractSetId)) {
    throw new TypeError('r04-tmeta-digest: invalid identity digest in .tmeta');
  }
  if (payload.coroutines !== undefined) {
    if (!Array.isArray(payload.coroutines)) {
      throw new TypeError('r04-tmeta-coro-invalid: coroutines must be an array');
    }
    const seenFns = new Set();
    for (const c of payload.coroutines) {
      if (!c || typeof c.stepFnId !== 'string' || c.stepFnId.length === 0 ||
          typeof c.coroLayoutHash !== 'string' || c.coroLayoutHash.length === 0 ||
          !Number.isInteger(c.stateCount) || c.stateCount < 0 || c.stateCount > 65531 ||
          !Array.isArray(c.suspendPoints) || c.stateCount < c.suspendPoints.length) {
        throw new TypeError('r04-tmeta-coro-invalid: malformed coroutine reflection entry');
      }
      if (seenFns.has(c.stepFnId)) throw new TypeError(`r04-tmeta-coro-dup-fn: ${c.stepFnId}`);
      seenFns.add(c.stepFnId);
      const seenStates = new Set();
      const seenAnchors = new Set();
      for (const sp of c.suspendPoints) {
        if (!sp || !Number.isInteger(sp.stateId) || sp.stateId < 1 || sp.stateId > 65531 ||
            typeof sp.anchorKey !== 'string' || sp.anchorKey.length === 0 ||
            !Array.isArray(sp.liveSlots)) {
          throw new TypeError('r04-tmeta-coro-invalid: malformed suspendPoint entry');
        }
        if (seenStates.has(sp.stateId)) throw new TypeError(`r04-tmeta-coro-dup-state: ${sp.stateId}`);
        if (seenAnchors.has(sp.anchorKey)) throw new TypeError(`r04-tmeta-coro-dup-anchor: ${sp.anchorKey}`);
        seenStates.add(sp.stateId);
        seenAnchors.add(sp.anchorKey);
        const seenSlots = new Set();
        for (const ls of sp.liveSlots) {
          if (!ls || typeof ls.name !== 'string' || ls.name.length === 0 ||
              typeof ls.type !== 'string' || ls.type.length === 0 ||
              !Number.isInteger(ls.slotOffset) || ls.slotOffset < 0) {
            throw new TypeError('r04-tmeta-coro-bad-slot: malformed liveSlot entry');
          }
          if (seenSlots.has(ls.name)) throw new TypeError(`r04-tmeta-coro-dup-slot: ${ls.name}`);
          seenSlots.add(ls.name);
        }
      }
    }
  }
  if (payload.functionHashes !== undefined) {
    if (!Array.isArray(payload.functionHashes)) {
      throw new TypeError('r04-tmeta-fnhash-invalid: functionHashes must be an array');
    }
    const seenFnIndices = new Set();
    for (const fh of payload.functionHashes) {
      if (!fh || typeof fh !== 'object' || Array.isArray(fh) ||
          !Number.isInteger(fh.fnIndex) || fh.fnIndex < 0 ||
          typeof fh.name !== 'string' || fh.name.length === 0 ||
          typeof fh.semanticHash !== 'string' || !SEMANTIC_HASH_RE.test(fh.semanticHash)) {
        throw new TypeError('r04-tmeta-fnhash-invalid: malformed functionHash entry');
      }
      if (fh.unboxedSymbol !== undefined && (typeof fh.unboxedSymbol !== 'string' || fh.unboxedSymbol.length === 0)) {
        throw new TypeError('r04-tmeta-fnhash-invalid: unboxedSymbol must be a non-empty string');
      }
      if (fh.scalarArgCount !== undefined && (!Number.isInteger(fh.scalarArgCount) || fh.scalarArgCount < 0)) {
        throw new TypeError('r04-tmeta-fnhash-invalid: scalarArgCount must be a non-negative integer');
      }
      if (fh.vregArgCount !== undefined && (!Number.isInteger(fh.vregArgCount) || fh.vregArgCount < 0)) {
        throw new TypeError('r04-tmeta-fnhash-invalid: vregArgCount must be a non-negative integer');
      }
      if (fh.vregRetSlots !== undefined && !VALID_VREG_RET_SLOTS.has(fh.vregRetSlots)) {
        throw new TypeError('r04-tmeta-fnhash-invalid: vregRetSlots must be 0, 1, or 4');
      }
      if (seenFnIndices.has(fh.fnIndex)) throw new TypeError(`r04-tmeta-fnhash-dup-fn: ${fh.fnIndex}`);
      seenFnIndices.add(fh.fnIndex);
    }
  }
  if (payload.gpuKernels !== undefined) {
    if (!Array.isArray(payload.gpuKernels) || payload.gpuKernels.length > MAX_TMETA_P4_ENTRIES) {
      throw new TypeError('r04-tmeta-gpukernel-invalid: gpuKernels must be an array within limit');
    }
    const seenKernels = new Set();
    for (const k of payload.gpuKernels) {
      if (!k || typeof k !== 'object' || Array.isArray(k) ||
          typeof k.name !== 'string' || k.name.length === 0 ||
          !Array.isArray(k.workgroupSize) || k.workgroupSize.length !== 3 ||
          !k.workgroupSize.every((d) => Number.isInteger(d) && d >= 1 && d <= 0xffffffff) ||
          !Number.isInteger(k.pushConstantBytes) || k.pushConstantBytes < 0 || k.pushConstantBytes > MAX_GPU_PUSH_CONSTANT_BYTES ||
          typeof k.usesSubgroups !== 'boolean' ||
          typeof k.indirectDispatch !== 'boolean' ||
          typeof k.webgpuMegaBuffer !== 'boolean' ||
          !Array.isArray(k.bindings)) {
        throw new TypeError('r04-tmeta-gpukernel-invalid: malformed gpuKernel entry');
      }
      if (seenKernels.has(k.name)) throw new TypeError(`r04-tmeta-gpukernel-dup: ${k.name}`);
      seenKernels.add(k.name);
      const seenBindings = new Set();
      for (const b of k.bindings) {
        if (!b || typeof b !== 'object' || Array.isArray(b) ||
            !Number.isInteger(b.binding) || b.binding < 0 || b.binding > 0xffffffff ||
            typeof b.name !== 'string' || b.name.length === 0 ||
            !VALID_GPU_BINDING_KINDS.has(b.kind) ||
            !VALID_GPU_BINDING_ACCESS.has(b.access) ||
            typeof b.isBindless !== 'boolean' ||
            typeof b.nonUniformIndex !== 'boolean') {
          throw new TypeError('r04-tmeta-gpukernel-invalid: malformed gpuKernel binding entry');
        }
        if (seenBindings.has(b.binding)) throw new TypeError(`r04-tmeta-gpukernel-dup-binding: ${b.binding}`);
        seenBindings.add(b.binding);
      }
    }
  }
  if (payload.accumulateQueries !== undefined) {
    if (!Array.isArray(payload.accumulateQueries) || payload.accumulateQueries.length > MAX_TMETA_P4_ENTRIES) {
      throw new TypeError('r04-tmeta-accumulate-invalid: accumulateQueries must be an array within limit');
    }
    const seenAcc = new Set();
    for (const q of payload.accumulateQueries) {
      if (!q || typeof q !== 'object' || Array.isArray(q) ||
          typeof q.systemName !== 'string' || q.systemName.length === 0 ||
          typeof q.compName !== 'string' || q.compName.length === 0 ||
          typeof q.fieldName !== 'string' || q.fieldName.length === 0 ||
          !VALID_ACCUMULATE_OPS.has(q.opKind)) {
        throw new TypeError('r04-tmeta-accumulate-invalid: malformed accumulateQuery entry');
      }
      const key = `${q.systemName}\0${q.compName}\0${q.fieldName}\0${q.opKind}`;
      if (seenAcc.has(key)) throw new TypeError(`r04-tmeta-accumulate-dup: ${q.systemName}.${q.compName}.${q.fieldName}`);
      seenAcc.add(key);
    }
  }
  if (payload.dodLayouts !== undefined) {
    if (!Array.isArray(payload.dodLayouts) || payload.dodLayouts.length > MAX_TMETA_P4_ENTRIES) {
      throw new TypeError('r04-tmeta-dod-invalid: dodLayouts must be an array within limit');
    }
    const seenTypes = new Set();
    for (const d of payload.dodLayouts) {
      if (!d || typeof d !== 'object' || Array.isArray(d) ||
          typeof d.typeName !== 'string' || d.typeName.length === 0 ||
          !VALID_DOD_LAYOUT_KINDS.has(d.kind) ||
          !Number.isInteger(d.byteSize) || d.byteSize < 0 ||
          !isPowerOfTwoPositiveInt(d.alignment) ||
          !Number.isInteger(d.paddingBytes) || d.paddingBytes < 0 || d.paddingBytes > d.byteSize ||
          !Number.isInteger(d.soaCols) || d.soaCols < 0) {
        throw new TypeError('r04-tmeta-dod-invalid: malformed dodLayout entry');
      }
      if (seenTypes.has(d.typeName)) throw new TypeError(`r04-tmeta-dod-dup-type: ${d.typeName}`);
      seenTypes.add(d.typeName);
    }
  }
  const recomputed = reflectionDigest({
    abiHash: payload.abiHash,
    ...(payload.accumulateQueries !== undefined ? { accumulateQueries: payload.accumulateQueries } : {}),
    components: payload.components,
    ...(payload.coroutines !== undefined ? { coroutines: payload.coroutines } : {}),
    ...(payload.dodLayouts !== undefined ? { dodLayouts: payload.dodLayouts } : {}),
    ...(payload.functionHashes !== undefined ? { functionHashes: payload.functionHashes } : {}),
    functions: payload.functions,
    ...(payload.gpuKernels !== undefined ? { gpuKernels: payload.gpuKernels } : {}),
    queries: payload.queries,
    target: payload.target,
    types: payload.types,
  });
  if (payload.reflectionDigest !== recomputed) {
    throw new TypeError(`r04-tmeta-rf01: reflectionDigest mismatch (expected ${recomputed}, got ${payload.reflectionDigest})`);
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) {
    throw new TypeError('r04-tmeta-abi-mismatch');
  }
  if (expected.contractSetId && payload.contractSetId !== expected.contractSetId) {
    throw new TypeError('r04-tmeta-contract-set-mismatch');
  }
  return { envelope, payload };
}

/**
 * RF-01 helper: emit `.tmeta` into an isolated output directory and return the written path + reflectionDigest.
 * Guarantees zero output-path contamination in the canonical `.tmeta` bytes or reflectionDigest.
 */
export async function emitTmetaToDirectory(outDir, spec, opts = {}) {
  await mkdir(outDir, { recursive: true });
  const artifact = emitTmetaArtifact(spec, opts);
  const outPath = path.join(outDir, 'module.tmeta');
  await writeFile(outPath, artifact.bytes);
  return { bytes: artifact.bytes, outPath, reflectionDigest: artifact.payload.reflectionDigest };
}

// ============================================================================
// 2. tsfg.core-ir-exchange (v1)
// ============================================================================
export function emitCoreIrExchange(spec) {
  if (!VALID_DIALECTS.has(spec.irDialect)) {
    throw new TypeError(`r04-core-ir-dialect: unsupported dialect ${spec.irDialect}`);
  }
  if (typeof spec.canonicalIr !== 'string' || spec.canonicalIr.length === 0) {
    throw new TypeError('r04-core-ir-empty: canonicalIr must be non-empty MLIR text');
  }
  const payload = {
    abiHash: spec.abiHash,
    canonicalIr: spec.canonicalIr,
    capabilities: [...(spec.capabilities ?? [])].sort(),
    contractSetId: spec.contractSetId ?? contractSetId(),
    inputIdentity: spec.inputIdentity,
    irDialect: spec.irDialect,
    irDigest: sha256(Buffer.from(spec.canonicalIr, 'utf8')),
    publishedFunctions: [...(spec.publishedFunctions ?? [])].sort((a, b) => a.functionId.localeCompare(b.functionId)),
    sourceDigest: spec.sourceDigest,
    target: spec.target ?? WINDOWS_X64_TARGET,
  };
  return sealEnvelope('tsfg.core-ir-exchange', 1, payload);
}

export function validateCoreIrExchange(bytes, expected = {}) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.core-ir-exchange', 1, { maxBytes: 8388608, maxDepth: 32 });
  if (!VALID_DIALECTS.has(payload.irDialect)) {
    throw new TypeError(`r04-core-ir-dialect: invalid dialect ${payload.irDialect}`);
  }
  const actualIrDigest = sha256(Buffer.from(payload.canonicalIr, 'utf8'));
  if (payload.irDigest !== actualIrDigest) {
    throw new TypeError(`r04-core-ir-corrupted: irDigest mismatch (${payload.irDigest} !== ${actualIrDigest})`);
  }
  if (expected.target && payload.target.target !== expected.target) {
    throw new TypeError('r04-core-ir-target-mismatch');
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) {
    throw new TypeError('r04-core-ir-abi-mismatch');
  }
  return { envelope, payload };
}

// ============================================================================
// 3. tsfg.native-patch (v1, .tpatch)
// ============================================================================
export function emitNativePatch(spec) {
  if (spec.forbidDataMigration === false) {
    throw new TypeError('r04-patch-migration-forbidden: function-level patches cannot perform data migration');
  }
  if (!Number.isInteger(spec.codeVersion) || spec.codeVersion <= 0) {
    throw new TypeError('r04-patch-version: codeVersion must be a positive integer');
  }
  if (!VALID_ARTIFACT_FORMATS.has(spec.artifact?.format)) {
    throw new TypeError(`r04-patch-artifact-format: invalid format ${spec.artifact?.format}`);
  }
  const functions = (spec.functions ?? []).map((f) => {
    if (!VALID_TIER_ADAPTERS.has(f.tierAdapter)) {
      throw new TypeError(`r04-patch-tier-adapter: invalid adapter ${f.tierAdapter}`);
    }
    const stackMap = (f.stackMap ?? []).map((sp) => {
      const seenSlots = new Set();
      const roots = (sp.roots ?? []).map((r) => {
        if (!VALID_ROOT_KINDS.has(r.kind)) {
          throw new TypeError(`r04-patch-root-kind: invalid root kind ${r.kind}`);
        }
        if (seenSlots.has(r.slotOffset)) {
          throw new TypeError(`r04-patch-duplicate-root-slot: duplicate slot ${r.slotOffset}`);
        }
        seenSlots.add(r.slotOffset);
        return {
          kind: r.kind,
          slotOffset: r.slotOffset,
          tagOffset: r.tagOffset ?? -1,
        };
      }).sort((a, b) => a.slotOffset - b.slotOffset);
      return {
        frameSize: sp.frameSize,
        pcOffset: sp.pcOffset,
        roots,
      };
    }).sort((a, b) => a.pcOffset - b.pcOffset);
    const tgtName = spec.target?.target ?? '';
    const tgtTriple = spec.target?.triple ?? '';
    const isDarwinArm64Triple =
      (tgtTriple.startsWith('aarch64') || tgtTriple.startsWith('arm64')) &&
      (tgtTriple.includes('-apple-') || tgtTriple.includes('darwin') || tgtTriple.includes('macosx') || tgtTriple.includes('-ios'));
    const isElfArm64Triple =
      (tgtTriple.startsWith('aarch64') || tgtTriple.startsWith('arm64')) && !isDarwinArm64Triple;
    const defaultCc =
      tgtName === 'wasm32-web' || spec.target?.pointerBits === 32
        ? 'wasm32_c'
        : tgtName === 'macos-arm64' || tgtName === 'ios-arm64' || tgtName === 'ios-arm64-sim' || isDarwinArm64Triple
          ? 'darwin_arm64_c'
          : tgtName === 'linux-aarch64-gnu' || tgtName === 'linux-aarch64-musl' || tgtName === 'android-arm64' || isElfArm64Triple
            ? 'aapcs64_c'
            : tgtName === 'linux-x86_64-gnu' || tgtTriple === 'x86_64-unknown-linux-gnu'
              ? 'sysv_c'
              : 'win64_c';
    const abiCallConv = f.abiCallConv ?? defaultCc;
    if (!VALID_CALLING_CONVENTIONS.has(abiCallConv)) {
      throw new TypeError(`r04-patch-call-conv: invalid abiCallConv ${abiCallConv}`);
    }
    return {
      abiCallConv,
      captureLayoutHash: f.captureLayoutHash,
      effectHash: f.effectHash,
      entrySymbol: f.entrySymbol,
      functionId: f.functionId,
      signatureHash: f.signatureHash,
      stackMap,
      tierAdapter: f.tierAdapter,
    };
  }).sort((a, b) => a.functionId.localeCompare(b.functionId));

  const rawTarget = spec.target ?? WINDOWS_X64_TARGET;
  const target = {
    llvmDataLayout: rawTarget.llvmDataLayout ?? rawTarget.dataLayout,
    pointerBits: rawTarget.pointerBits,
    target: rawTarget.target,
    triple: rawTarget.triple,
  };

  const payload = {
    abiHash: spec.abiHash,
    artifact: {
      byteSize: spec.artifact.byteSize,
      format: spec.artifact.format,
      sha256: spec.artifact.sha256,
    },
    codeVersion: spec.codeVersion,
    epoch: spec.epoch,
    forbidDataMigration: true,
    functions,
    moduleId: spec.moduleId,
    patchId: spec.patchId,
    staticSchemaHash: spec.staticSchemaHash,
    target,
  };
  return sealEnvelope('tsfg.native-patch', 1, payload);
}

function isValidNativePatchFormatForTarget(targetName, fmt) {
  if (targetName === 'wasm32-web') {
    return fmt === 'wasm-dylink' || fmt === 'wasm-module';
  }
  if (targetName === 'windows-x86_64-msvc') {
    return fmt === 'coff-dll' || fmt === 'coff-obj';
  }
  if (targetName === 'linux-x86_64-gnu') {
    return fmt === 'elf-so' || fmt === 'elf-static-obj';
  }
  if (targetName === 'ios-arm64' || targetName === 'ios-arm64-sim') {
    return fmt === 'macho-static-obj';
  }
  if (targetName === 'macos-arm64') {
    return fmt === 'macho-dylib' || fmt === 'macho-static-obj';
  }
  if (targetName === 'linux-aarch64-gnu' || targetName === 'linux-aarch64-musl' || targetName === 'android-arm64') {
    return fmt === 'elf-so' || fmt === 'elf-static-obj';
  }
  return false;
}

function isValidNativePatchCallConvForTarget(targetName, cc) {
  if (targetName === 'wasm32-web') {
    return cc === 'wasm32_c';
  }
  if (targetName === 'windows-x86_64-msvc') {
    return cc === 'win64_c';
  }
  if (targetName === 'linux-x86_64-gnu') {
    return cc === 'sysv_c';
  }
  if (targetName === 'linux-aarch64-gnu' || targetName === 'linux-aarch64-musl' || targetName === 'android-arm64') {
    return cc === 'aapcs64_c';
  }
  if (targetName === 'macos-arm64' || targetName === 'ios-arm64' || targetName === 'ios-arm64-sim') {
    return cc === 'darwin_arm64_c';
  }
  return false;
}

function validateNativePatchTarget(targetObj) {
  if (!targetObj || typeof targetObj.target !== 'string' || typeof targetObj.triple !== 'string') {
    throw new TypeError('r04-patch-target: missing target descriptor');
  }
  let expected;
  try {
    expected = resolveTargetDescriptor(targetObj.target);
  } catch {
    throw new TypeError(`r04-patch-target: unsupported target '${targetObj.target}'`);
  }
  if (
    targetObj.target !== expected.target ||
    targetObj.triple !== expected.triple ||
    targetObj.llvmDataLayout !== expected.llvmDataLayout ||
    targetObj.pointerBits !== expected.pointerBits
  ) {
    throw new TypeError(
      `r04-patch-target: target descriptor mismatch for ${targetObj.target} (triple=${targetObj.triple}, pointerBits=${targetObj.pointerBits})`,
    );
  }
  return expected;
}

export function validateNativePatch(bytes, liveState = null) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.native-patch', 1, { maxBytes: 8388608, maxDepth: 32 });
  if (payload.forbidDataMigration !== true) {
    throw new TypeError('r04-patch-migration-forbidden: forbidDataMigration must be true');
  }
  if (!Number.isInteger(payload.codeVersion) || payload.codeVersion <= 0) {
    throw new TypeError('r04-patch-version: non-positive codeVersion');
  }
  if (!VALID_ARTIFACT_FORMATS.has(payload.artifact?.format) || !DIGEST_RE.test(payload.artifact?.sha256)) {
    throw new TypeError('r04-patch-artifact: invalid artifact metadata');
  }
  const targetObj = payload.target;
  validateNativePatchTarget(targetObj);
  const isWasmTarget = targetObj.target === 'wasm32-web';
  if (!isValidNativePatchFormatForTarget(targetObj.target, payload.artifact.format)) {
    throw new TypeError(
      `r04-patch-target-format-mismatch: artifact format ${payload.artifact.format} is not valid for target ${targetObj.target}`,
    );
  }
  const ptrBytes = targetObj.pointerBits === 32 ? 4 : 8;
  for (const fn of payload.functions) {
    if (!VALID_CALLING_CONVENTIONS.has(fn.abiCallConv)) {
      throw new TypeError(`r04-patch-call-conv: invalid abiCallConv ${fn.abiCallConv}`);
    }
    if (!VALID_TIER_ADAPTERS.has(fn.tierAdapter)) {
      throw new TypeError(`r04-patch-tier-adapter: ${fn.tierAdapter}`);
    }
    if (!isValidNativePatchCallConvForTarget(targetObj.target, fn.abiCallConv)) {
      throw new TypeError(
        `r04-patch-target-call-conv-mismatch: callingConvention ${fn.abiCallConv} is not valid for target ${targetObj.target}`,
      );
    }
    if (isWasmTarget) {
      if (!WASM_TIER_ADAPTERS.has(fn.tierAdapter)) {
        throw new TypeError(`r04-patch-target-tier-adapter-mismatch: ${fn.tierAdapter} is not valid for wasm32-web`);
      }
    } else if (fn.tierAdapter === 'wasm_table_slot') {
      throw new TypeError(`r04-patch-target-tier-adapter-mismatch: wasm_table_slot requires target wasm32-web, got ${targetObj.target}`);
    }
    for (const sp of fn.stackMap) {
      const seen = new Set();
      for (const r of sp.roots) {
        if (!VALID_ROOT_KINDS.has(r.kind)) throw new TypeError(`r04-patch-root-kind: ${r.kind}`);
        if (r.slotOffset < 0 || r.slotOffset + ptrBytes > sp.frameSize || seen.has(r.slotOffset)) {
          throw new TypeError(`r04-patch-root-slot: invalid or duplicate root slot ${r.slotOffset}`);
        }
        seen.add(r.slotOffset);
      }
    }
  }
  if (liveState) {
    if (payload.codeVersion <= liveState.codeVersion) {
      throw new TypeError(`r04-patch-stale-version: ${payload.codeVersion} <= ${liveState.codeVersion}`);
    }
    if (payload.abiHash !== liveState.abiHash) {
      throw new TypeError('r04-patch-abi-mismatch');
    }
    if (payload.staticSchemaHash !== liveState.staticSchemaHash) {
      throw new TypeError('r04-patch-static-schema-mismatch: use tsfg.module-reload for schema migration');
    }
    if (liveState.target !== undefined) {
      const expectedTarget = typeof liveState.target === 'string' ? liveState.target : liveState.target?.target;
      if (expectedTarget && payload.target.target !== expectedTarget) {
        throw new TypeError(`r04-patch-target-mismatch: expected ${expectedTarget}, got ${payload.target.target}`);
      }
      const expectedTripleFromObj = typeof liveState.target === 'object' ? liveState.target?.triple : undefined;
      if (expectedTripleFromObj && payload.target.triple !== expectedTripleFromObj) {
        throw new TypeError(`r04-patch-triple-mismatch: expected ${expectedTripleFromObj}, got ${payload.target.triple}`);
      }
    }
    if (liveState.triple && payload.target.triple !== liveState.triple) {
      throw new TypeError(`r04-patch-triple-mismatch: expected ${liveState.triple}, got ${payload.target.triple}`);
    }
    for (const fn of payload.functions) {
      const cell = liveState.cells?.get?.(fn.functionId);
      if (cell) {
        if (fn.signatureHash !== cell.signatureHash) throw new TypeError(`r04-patch-signature-mismatch: ${fn.functionId}`);
        if (fn.effectHash !== cell.effectHash) throw new TypeError(`r04-patch-effect-mismatch: ${fn.functionId}`);
        if (fn.captureLayoutHash !== cell.captureLayoutHash) throw new TypeError(`r04-patch-capture-mismatch: ${fn.functionId}`);
      }
    }
  }
  return { envelope, payload };
}

// ============================================================================
// 4. tsfg.module-reload (v1)
// ============================================================================
export function emitModuleReload(spec) {
  if (!VALID_RELOAD_PHASES.has(spec.phase)) {
    throw new TypeError(`r04-reload-phase: invalid phase ${spec.phase}`);
  }
  if (!VALID_MIGRATION_MODES.has(spec.migrationMode)) {
    throw new TypeError(`r04-reload-migration: invalid migrationMode ${spec.migrationMode}`);
  }
  if (spec.toEpoch !== spec.fromEpoch + 1) {
    throw new TypeError(`r04-reload-epoch: toEpoch (${spec.toEpoch}) must equal fromEpoch + 1`);
  }
  const schemaChanged = spec.previousSchemaHash !== spec.nextSchemaHash;
  if (schemaChanged && spec.migrationMode === 'none') {
    throw new TypeError('r04-reload-schema-change: schema changed without explicit migrationMode');
  }
  if (spec.migrationMode === 'explicit_transform' && !DIGEST_RE.test(spec.migrationHookFunctionId ?? '')) {
    throw new TypeError('r04-reload-missing-hook: explicit_transform requires valid migrationHookFunctionId');
  }
  const payload = {
    abiHash: spec.abiHash,
    affectedGlobals: [...(spec.affectedGlobals ?? [])].sort(),
    fromEpoch: spec.fromEpoch,
    migrationHookFunctionId: spec.migrationHookFunctionId ?? '',
    migrationMode: spec.migrationMode,
    moduleId: spec.moduleId,
    nextSchemaHash: spec.nextSchemaHash,
    patchDigest: spec.patchDigest,
    phase: spec.phase,
    previousSchemaHash: spec.previousSchemaHash,
    rollbackPolicy: 'restore_previous_snapshot',
    toEpoch: spec.toEpoch,
    transactionId: spec.transactionId,
  };
  return sealEnvelope('tsfg.module-reload', 1, payload);
}

export function validateModuleReload(bytes, expected = {}) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.module-reload', 1, { maxBytes: 4194304, maxDepth: 32 });
  if (!VALID_RELOAD_PHASES.has(payload.phase)) throw new TypeError(`r04-reload-phase: ${payload.phase}`);
  if (!VALID_MIGRATION_MODES.has(payload.migrationMode)) throw new TypeError(`r04-reload-migration: ${payload.migrationMode}`);
  if (payload.toEpoch !== payload.fromEpoch + 1) throw new TypeError('r04-reload-epoch');
  if (payload.previousSchemaHash !== payload.nextSchemaHash && payload.migrationMode === 'none') {
    throw new TypeError('r04-reload-schema-change');
  }
  if (payload.migrationMode === 'explicit_transform' && !DIGEST_RE.test(payload.migrationHookFunctionId)) {
    throw new TypeError('r04-reload-missing-hook');
  }
  if (payload.rollbackPolicy !== 'restore_previous_snapshot') {
    throw new TypeError('r04-reload-rollback-policy');
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) throw new TypeError('r04-reload-abi-mismatch');
  return { envelope, payload };
}

// ============================================================================
// 5. tsfg.compiler-service (v1)
// ============================================================================
export function emitCompilerServiceMessage(spec) {
  if (!VALID_SERVICE_OPS.has(spec.operation)) {
    throw new TypeError(`r04-service-op: unknown operation ${spec.operation}`);
  }
  if (spec.direction === 'request') {
    const payload = {
      contractSetId: spec.contractSetId ?? contractSetId(),
      direction: 'request',
      epoch: spec.epoch,
      inputDigest: spec.inputDigest,
      operation: spec.operation,
      options: spec.options ?? {},
      requestId: spec.requestId,
      target: spec.target ?? WINDOWS_X64_TARGET,
    };
    return sealEnvelope('tsfg.compiler-service', 1, payload);
  }
  if (spec.direction === 'response') {
    if (!VALID_SERVICE_STATUSES.has(spec.status)) {
      throw new TypeError(`r04-service-status: invalid status ${spec.status}`);
    }
    if (spec.status === 'ok' && spec.diagnosticCode) {
      throw new TypeError('r04-service-diag: ok response must have empty diagnosticCode');
    }
    if (spec.status !== 'ok' && !spec.diagnosticCode) {
      throw new TypeError('r04-service-diag: failure response requires non-empty diagnosticCode');
    }
    const payload = {
      artifactDigest: spec.artifactDigest ?? '',
      artifactFamily: spec.artifactFamily ?? '',
      diagnosticCode: spec.diagnosticCode ?? '',
      direction: 'response',
      elapsedMs: spec.elapsedMs ?? 0,
      epoch: spec.epoch,
      operation: spec.operation,
      requestId: spec.requestId,
      status: spec.status,
    };
    return sealEnvelope('tsfg.compiler-service', 1, payload);
  }
  throw new TypeError(`r04-service-direction: invalid direction ${spec.direction}`);
}

export function validateCompilerServiceMessage(bytes, expected = {}) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.compiler-service', 1, { maxBytes: 8388608, maxDepth: 32 });
  if (!VALID_SERVICE_OPS.has(payload.operation)) throw new TypeError(`r04-service-op: ${payload.operation}`);
  if (expected.minEpoch !== undefined && payload.epoch < expected.minEpoch) {
    throw new TypeError(`r04-service-stale-epoch: ${payload.epoch} < ${expected.minEpoch}`);
  }
  if (payload.direction === 'request') {
    if (!DIGEST_RE.test(payload.contractSetId) || !DIGEST_RE.test(payload.inputDigest)) {
      throw new TypeError('r04-service-request-digest');
    }
    if (expected.contractSetId && payload.contractSetId !== expected.contractSetId) {
      throw new TypeError('r04-service-contract-set-mismatch');
    }
  } else if (payload.direction === 'response') {
    if (!VALID_SERVICE_STATUSES.has(payload.status)) throw new TypeError('r04-service-status');
    if (payload.status === 'ok' && payload.diagnosticCode !== '') throw new TypeError('r04-service-diag');
    if (payload.status !== 'ok' && payload.diagnosticCode === '') throw new TypeError('r04-service-diag');
  } else {
    throw new TypeError(`r04-service-direction: ${payload.direction}`);
  }
  return { envelope, payload };
}
