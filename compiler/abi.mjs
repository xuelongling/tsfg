// SPDX-License-Identifier: MIT
// R04 DataLayout-driven ABI layout engine and Win64 / Wasm32 C ABI classifiers.
// Single source of truth for `.tsfgabi` generation and validation:
// queries `tsfg-core-ir --tsfg-unified-v1 --emit=abi` (real `llvm::DataLayout` + `llvm::StructLayout`),
// with exact deterministic LLVM DataLayout fallback when `tsfg-core-ir` is not built in the environment.
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import {
  abiHash,
  canonicalTargetInfo,
  functionId,
  HANDLE_LAYOUT,
  resolveTargetDescriptor,
  sealEnvelope,
  signatureHash,
  typeIdFnPtr,
  typeIdHandle,
  typeIdNominal,
  typeIdScalar,
  typeIdSpan,
  typeIdStringView,
  verifyEnvelope,
  WASM32_WEB_TARGET,
  WINDOWS_X64_TARGET,
} from './tsfg-identity.mjs';
import { resolveCoreIrExe } from './tsfg-paths.mjs';
import { compileTsFilesToHir } from './ts-driver.mjs';

const FORBIDDEN_KINDS = new Set([
  'any',
  'bare_gc_ref',
  'closure_env',
  'js_object',
  'managed_string',
  'unspecialized_generic',
]);

const INT_EXTENSIONS = Object.freeze({
  bool: 'zeroext',
  i8: 'signext',
  i16: 'signext',
  u8: 'zeroext',
  u16: 'zeroext',
});

const ENUM_UNDERLYING_TYPES = new Set(['i8', 'u8', 'i16', 'u16', 'i32', 'u32', 'i64', 'u64']);
const GP_REGS = ['RCX', 'RDX', 'R8', 'R9'];
const XMM_REGS = ['XMM0', 'XMM1', 'XMM2', 'XMM3'];
const ARM64_GP_REGS = ['X0', 'X1', 'X2', 'X3', 'X4', 'X5', 'X6', 'X7'];
const ARM64_FP_REGS = ['V0', 'V1', 'V2', 'V3', 'V4', 'V5', 'V6', 'V7'];
const WIN64_BYVAL_SIZES = new Set([1, 2, 4, 8]);
const SUPPORTED_CALLING_CONVENTIONS = new Set(['win64_c', 'wasm32_c', 'aapcs64_c', 'darwin_arm64_c']);
const BASE_SCALAR_NAMES = [
  'void', 'bool', 'i8', 'u8', 'i16', 'u16', 'i32', 'u32', 'i64', 'u64', 'isize', 'usize', 'f32', 'f64',
];
const ALL_SCALAR_NAMES = [...BASE_SCALAR_NAMES, 'f16', 'v128'];

function isArm64DarwinTarget(target) {
  const t = target?.target ?? '';
  const tr = target?.triple ?? '';
  return (
    t === 'macos-arm64' ||
    t === 'ios-arm64' ||
    t === 'ios-arm64-sim' ||
    ((tr.startsWith('aarch64') || tr.startsWith('arm64')) &&
      (tr.includes('-apple-') || tr.includes('darwin') || tr.includes('macosx') || tr.includes('-ios')))
  );
}

function isArm64ElfTarget(target) {
  const t = target?.target ?? '';
  const tr = target?.triple ?? '';
  return (
    t === 'linux-aarch64-gnu' ||
    t === 'linux-aarch64-musl' ||
    t === 'linux-arm64' ||
    t === 'android-arm64' ||
    ((tr.startsWith('aarch64') || tr.startsWith('arm64')) && !isArm64DarwinTarget(target))
  );
}

function defaultCallingConventionForTarget(target) {
  if (target?.callingConvention && SUPPORTED_CALLING_CONVENTIONS.has(target.callingConvention)) {
    return target.callingConvention;
  }
  if (target?.target === 'wasm32-web' || target?.triple?.startsWith('wasm32') || target?.pointerBits === 32) {
    return 'wasm32_c';
  }
  if (isArm64DarwinTarget(target)) return 'darwin_arm64_c';
  if (isArm64ElfTarget(target)) return 'aapcs64_c';
  return 'win64_c';
}

function shouldUseLlvmCoreIrBinary(opts = {}) {
  if (opts.skipLlvmCheck === true || opts.pureDataLayout === true) return false;
  if (opts.core) return true;
  const exe = resolveCoreIrExe();
  return Boolean(exe && existsSync(exe));
}

/**
 * Query real LLVM `llvm::DataLayout` + `llvm::StructLayout` via `tsfg-core-ir --tsfg-unified-v1 --emit=abi`.
 */
export function queryLlvmDataLayoutAbi(payloadObj, opts = {}) {
  const coreExe = resolveCoreIrExe(opts.core);
  const args = ['--tsfg-unified-v1', '--emit=abi'];
  if (opts.triple) args.push(`--target=${opts.triple}`);
  let normalized = payloadObj;
  if (!Buffer.isBuffer(payloadObj) && typeof payloadObj !== 'string') {
    if (Array.isArray(payloadObj)) {
      normalized = {
        kind: 'tsfg.abi-layout-request',
        triple: opts.triple ?? WINDOWS_X64_TARGET.triple,
        types: payloadObj,
      };
    } else if (payloadObj && typeof payloadObj === 'object' && !payloadObj.kind && !payloadObj.schemaVersion && !payloadObj.program && Array.isArray(payloadObj.types) && !payloadObj.functions) {
      normalized = {
        kind: 'tsfg.abi-layout-request',
        triple: payloadObj.triple ?? opts.triple ?? WINDOWS_X64_TARGET.triple,
        ...payloadObj,
      };
    }
  }
  const inputBuf = Buffer.isBuffer(normalized)
    ? normalized
    : Buffer.from(typeof normalized === 'string' ? normalized : JSON.stringify(normalized), 'utf8');
  const res = spawnSync(coreExe, args, {
    input: inputBuf,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`r04-abi-llvm-spawn: ${res.error.message}`);
  }
  if (res.status !== 0) {
    const errText = res.stderr.toString('utf8').trim();
    throw new TypeError(errText || `r04-abi-llvm-error: exit ${res.status}`);
  }
  return JSON.parse(res.stdout.toString('utf8'));
}

/**
 * Parse an LLVM DataLayout string and derive pointer/integer/float/vector ABI sizes & alignments.
 * No layout constants are guessed outside DataLayout.
 */
export function parseLlvmDataLayout(dlString) {
  if (typeof dlString !== 'string' || dlString.length === 0) {
    throw new TypeError('r04-abi-datalayout: missing LLVM DataLayout string');
  }
  const parts = dlString.split('-');
  const endian = parts[0] === 'e' ? 'little' : parts[0] === 'E' ? 'big' : null;
  if (!endian) throw new TypeError(`r04-abi-datalayout: unsupported endianness in ${dlString}`);

  let ptrBits = 64;
  let ptrAlignBytes = 8;
  const intAlignBytes = new Map([
    [1, 1],
    [8, 1],
    [16, 2],
    [32, 4],
    [64, 8],
  ]);
  const floatAlignBytes = new Map([
    [16, 2],
    [32, 4],
    [64, 8],
  ]);
  const vecAlignBytes = new Map([
    [64, 8],
    [128, 16],
  ]);

  for (const token of parts.slice(1)) {
    if (token.startsWith('p:') || token.startsWith('p0:')) {
      const nums = token.slice(token.indexOf(':') + 1).split(':').map(Number);
      ptrBits = nums[0];
      ptrAlignBytes = Math.floor((nums[1] ?? nums[0]) / 8);
    } else if (/^i\d+:\d+/.test(token)) {
      const m = token.match(/^i(\d+):(\d+)/);
      intAlignBytes.set(Number(m[1]), Math.floor(Number(m[2]) / 8));
    } else if (/^f\d+:\d+/.test(token)) {
      const m = token.match(/^f(\d+):(\d+)/);
      floatAlignBytes.set(Number(m[1]), Math.floor(Number(m[2]) / 8));
    } else if (/^v\d+:\d+/.test(token)) {
      const m = token.match(/^v(\d+):(\d+)/);
      vecAlignBytes.set(Number(m[1]), Math.floor(Number(m[2]) / 8));
    }
  }

  const ptrBytes = Math.floor(ptrBits / 8);
  const scalars = {
    void: { align: 1, size: 0, stride: 0 },
    bool: { align: intAlignBytes.get(8) ?? 1, size: 1, stride: 1 },
    i8: { align: intAlignBytes.get(8) ?? 1, size: 1, stride: 1 },
    u8: { align: intAlignBytes.get(8) ?? 1, size: 1, stride: 1 },
    i16: { align: intAlignBytes.get(16) ?? 2, size: 2, stride: 2 },
    u16: { align: intAlignBytes.get(16) ?? 2, size: 2, stride: 2 },
    i32: { align: intAlignBytes.get(32) ?? 4, size: 4, stride: 4 },
    u32: { align: intAlignBytes.get(32) ?? 4, size: 4, stride: 4 },
    i64: { align: intAlignBytes.get(64) ?? 8, size: 8, stride: 8 },
    u64: { align: intAlignBytes.get(64) ?? 8, size: 8, stride: 8 },
    isize: { align: ptrAlignBytes, size: ptrBytes, stride: ptrBytes },
    usize: { align: ptrAlignBytes, size: ptrBytes, stride: ptrBytes },
    f16: { align: floatAlignBytes.get(16) ?? 2, size: 2, stride: 2 },
    f32: { align: floatAlignBytes.get(32) ?? 4, size: 4, stride: 4 },
    f64: { align: floatAlignBytes.get(64) ?? 8, size: 8, stride: 8 },
    v128: { align: vecAlignBytes.get(128) ?? 16, size: 16, stride: 16 },
  };
  return { endian, ptrAlignBytes, ptrBits, ptrBytes, scalars };
}

function alignUp(offset, align) {
  return Math.ceil(offset / align) * align;
}

/**
 * Pure DataLayout layout calculator mirroring LLVM `DataLayout`/`StructLayout` rules
 * field-for-field across 64-bit (`x86_64`) and 32-bit (`wasm32-unknown-unknown`) targets.
 * @param {any[]} typeSpecs
 * @param {import('./tsfg-identity.mjs').TargetDescriptorInput} [targetInput]
 */
export function computeAbiLayoutFromDataLayout(typeSpecs, targetInput = WINDOWS_X64_TARGET) {
  const target = resolveTargetDescriptor(targetInput);
  const dl = parseLlvmDataLayout(target.llvmDataLayout);
  if (dl.ptrBits !== target.pointerBits) {
    throw new TypeError(`r04-abi-target: pointerBits ${target.pointerBits} disagrees with DataLayout ${dl.ptrBits}`);
  }

  const specByName = new Map();
  for (const spec of typeSpecs) {
    if (!spec?.name) throw new TypeError('r04-abi-invalid-type: ABI type specification missing non-empty name');
    if (FORBIDDEN_KINDS.has(spec.kind)) {
      throw new TypeError(`r04-abi-forbidden-type: ${spec.name} (${spec.kind}) is not ABI-safe`);
    }
    if (specByName.has(spec.name)) throw new TypeError(`r04-abi-duplicate-type: ${spec.name}`);
    specByName.set(spec.name, spec);
  }

  const resolved = new Map();
  const visiting = new Set();

  for (const scName of ALL_SCALAR_NAMES) {
    const s = dl.scalars[scName];
    resolved.set(scName, {
      align: s.align,
      byteSize: s.size,
      fields: [],
      kind: 'scalar',
      name: scName,
      padding: [],
      stride: s.stride,
    });
  }

  const computeOne = (name) => {
    if (resolved.has(name)) return resolved.get(name);
    const spec = specByName.get(name);
    if (!spec) throw new TypeError(`r04-abi-unknown-type: ${name}`);
    if (visiting.has(name)) throw new TypeError(`r04-abi-recursive-type: cycle through ${name}`);
    visiting.add(name);

    let rec;
    if (spec.kind === 'scalar') {
      const s = dl.scalars[name];
      if (!s) throw new TypeError(`r04-abi-unknown-scalar: ${name}`);
      rec = {
        align: s.align,
        byteSize: s.size,
        fields: [],
        kind: 'scalar',
        name,
        padding: [],
        stride: s.stride,
      };
    } else if (spec.kind === 'enum') {
      if (!ENUM_UNDERLYING_TYPES.has(spec.underlyingType)) {
        throw new TypeError(`r04-abi-enum-backing: invalid underlying type ${spec.underlyingType} for ${name}`);
      }
      if (!Array.isArray(spec.variants) || spec.variants.length === 0) {
        throw new TypeError(`r04-abi-enum-empty: ${name} requires at least one variant`);
      }
      const backing = computeOne(spec.underlyingType);
      rec = {
        align: backing.align,
        byteSize: backing.byteSize,
        fields: [],
        kind: 'enum',
        name,
        padding: [],
        stride: backing.stride,
        underlyingType: spec.underlyingType,
      };
    } else if (spec.kind === 'handle') {
      rec = {
        align: 4,
        byteSize: 8,
        fields: [
          { align: 4, name: 'index', offset: 0, readonly: false, size: 4, type: 'u32' },
          { align: 4, name: 'generation', offset: 4, readonly: false, size: 4, type: 'u32' },
        ],
        kind: 'handle',
        name,
        padding: [],
        stride: 8,
      };
    } else if (spec.kind === 'span' || spec.kind === 'read_span' || spec.kind === 'string_view') {
      if (spec.kind !== 'string_view') computeOne(spec.elementType);
      const ptrSz = dl.ptrBytes;
      const ptrAl = dl.ptrAlignBytes;
      const total = alignUp(alignUp(ptrSz, ptrAl) + ptrSz, ptrAl);
      rec = {
        align: ptrAl,
        byteSize: total,
        ...(spec.kind !== 'string_view' ? { elementType: spec.elementType } : {}),
        fields: [
          { align: ptrAl, name: 'ptr', offset: 0, readonly: spec.kind !== 'span', size: ptrSz, type: 'usize' },
          { align: ptrAl, name: 'len', offset: alignUp(ptrSz, ptrAl), readonly: true, size: ptrSz, type: 'usize' },
        ],
        kind: spec.kind,
        name,
        padding: [],
        stride: total,
      };
    } else if (spec.kind === 'fn_ptr' || spec.kind === 'function_entry') {
      if (spec.kind === 'fn_ptr') {
        computeOne(spec.returnType ?? 'void');
        for (const p of spec.paramTypes ?? []) computeOne(p);
      }
      rec = {
        align: dl.ptrAlignBytes,
        byteSize: dl.ptrBytes,
        fields: [],
        kind: spec.kind,
        name,
        padding: [],
        stride: dl.ptrBytes,
      };
    } else if (spec.kind === 'struct') {
      const seen = new Set();
      let off = 0;
      let maxA = 1;
      const fields = [];
      const padding = [];
      for (const f of spec.fields ?? []) {
        if (seen.has(f.name)) throw new TypeError(`r04-abi-duplicate-field: ${name}.${f.name}`);
        seen.add(f.name);
        if (FORBIDDEN_KINDS.has(f.type)) {
          throw new TypeError(`r04-abi-forbidden-field: ${name}.${f.name} has forbidden type ${f.type}`);
        }
        const ft = computeOne(f.type);
        if (ft.byteSize === 0) throw new TypeError(`r04-abi-zero-sized-field: ${name}.${f.name}`);
        const aligned = alignUp(off, ft.align);
        if (aligned > off) padding.push({ end: aligned, start: off });
        fields.push({
          align: ft.align,
          name: f.name,
          offset: aligned,
          readonly: Boolean(f.readonly),
          size: ft.byteSize,
          type: f.type,
        });
        off = aligned + ft.byteSize;
        if (ft.align > maxA) maxA = ft.align;
      }
      const total = alignUp(off, maxA);
      if (total > 65536) throw new TypeError(`r04-abi-type-limit: ${name} exceeds 65536 bytes`);
      if (total > off) padding.push({ end: total, start: off });
      rec = {
        align: maxA,
        byteSize: total,
        fields,
        kind: 'struct',
        name,
        padding,
        stride: total,
      };
    } else if (spec.kind === 'tagged_union') {
      const tagT = spec.tagType ?? 'u8';
      if (!ENUM_UNDERLYING_TYPES.has(tagT)) {
        throw new TypeError(`r04-abi-union-tag: invalid tagType ${tagT} for ${name}`);
      }
      const tagRec = computeOne(tagT);
      if (!Array.isArray(spec.variants) || spec.variants.length === 0) {
        throw new TypeError(`r04-abi-union-empty: ${name} requires variants`);
      }
      let maxPayloadSize = 0;
      let maxPayloadAlign = 1;
      for (const v of spec.variants) {
        const vt = computeOne(v.type);
        if (vt.byteSize > maxPayloadSize) maxPayloadSize = vt.byteSize;
        if (vt.align > maxPayloadAlign) maxPayloadAlign = vt.align;
      }
      const payloadOffset = alignUp(tagRec.byteSize, maxPayloadAlign);
      const unionAlign = Math.max(tagRec.align, maxPayloadAlign);
      const total = alignUp(payloadOffset + maxPayloadSize, unionAlign);
      const padding = [];
      if (payloadOffset > tagRec.byteSize) padding.push({ end: payloadOffset, start: tagRec.byteSize });
      if (total > payloadOffset + maxPayloadSize) padding.push({ end: total, start: payloadOffset + maxPayloadSize });
      rec = {
        align: unionAlign,
        byteSize: total,
        fields: [
          { align: tagRec.align, name: 'tag', offset: 0, readonly: false, size: tagRec.byteSize, type: tagT },
          {
            align: maxPayloadAlign,
            name: 'payload',
            offset: payloadOffset,
            readonly: false,
            size: maxPayloadSize,
            type: `opaque_${maxPayloadSize}B_a${maxPayloadAlign}`,
          },
        ],
        kind: 'tagged_union',
        name,
        padding,
        payloadAlign: maxPayloadAlign,
        payloadOffset,
        payloadSize: maxPayloadSize,
        stride: total,
        tagType: tagT,
      };
    } else {
      throw new TypeError(`r04-abi-unknown-kind: ${spec.kind}`);
    }

    visiting.delete(name);
    resolved.set(name, rec);
    return rec;
  };

  for (const spec of typeSpecs) computeOne(spec.name);
  return {
    family: 'tsfg.abi-layout-response',
    llvmDataLayout: target.llvmDataLayout,
    pointerBits: dl.ptrBits,
    source: 'datalayout-fallback',
    triple: target.triple,
    types: [...resolved.values()],
    version: 1,
  };
}

/**
 * Compute DataLayout-driven type records for all ABI declarations via real LLVM `DataLayout`
 * (`tsfg-core-ir --tsfg-unified-v1 --emit=abi`) or deterministic DataLayout fallback.
 * @param {any[]} typeSpecs
 * @param {import('./tsfg-identity.mjs').TargetDescriptorInput} [targetInput]
 * @param {any} [opts]
 */
export function resolveAbiTypes(typeSpecs, targetInput = WINDOWS_X64_TARGET, opts = {}) {
  const target = resolveTargetDescriptor(targetInput);
  const dl = parseLlvmDataLayout(target.llvmDataLayout);
  if (dl.ptrBits !== target.pointerBits) {
    throw new TypeError(`r04-abi-target: pointerBits ${target.pointerBits} disagrees with DataLayout ${dl.ptrBits}`);
  }

  for (const spec of typeSpecs) {
    if (FORBIDDEN_KINDS.has(spec.kind)) {
      throw new TypeError(`r04-abi-forbidden-type: ${spec.name} (${spec.kind}) is not ABI-safe`);
    }
  }

  const llvmResp = shouldUseLlvmCoreIrBinary(opts)
    ? queryLlvmDataLayoutAbi(
        {
          kind: 'tsfg.abi-layout-request',
          triple: target.triple ?? 'x86_64-pc-windows-msvc',
          llvmDataLayout: target.llvmDataLayout,
          types: typeSpecs,
        },
        opts,
      )
    : computeAbiLayoutFromDataLayout(typeSpecs, target);
  const llvmByName = new Map((llvmResp.types ?? []).map((t) => [t.name, t]));

  const resolvedByName = new Map();
  const visiting = new Set();

  const seedScalar = (scName) => {
    if (resolvedByName.has(scName)) return resolvedByName.get(scName);
    const lt = llvmByName.get(scName);
    const fallback = dl.scalars[scName];
    if (!fallback) return null;
    const rec = {
      align: lt ? lt.align : fallback.align,
      byteSize: lt ? lt.byteSize : fallback.size,
      fields: [],
      id: typeIdScalar(scName),
      kind: 'scalar',
      name: scName,
      padding: [],
      sourcePath: '',
      stride: lt ? lt.stride : fallback.stride,
    };
    resolvedByName.set(scName, rec);
    return rec;
  };

  // Seed canonical base scalars from LLVM DataLayout response
  for (const scName of BASE_SCALAR_NAMES) {
    seedScalar(scName);
  }

  const specByName = new Map();
  for (const spec of typeSpecs) {
    if (specByName.has(spec.name)) throw new TypeError(`r04-abi-duplicate-type: ${spec.name}`);
    specByName.set(spec.name, spec);
  }

  const resolve = (name) => {
    if (resolvedByName.has(name)) return resolvedByName.get(name);
    if (dl.scalars[name] && (!specByName.has(name) || specByName.get(name).kind === 'scalar')) {
      return seedScalar(name);
    }
    const spec = specByName.get(name);
    if (!spec) throw new TypeError(`r04-abi-unknown-type: ${name}`);
    if (visiting.has(name)) throw new TypeError(`r04-abi-recursive-type: cycle through ${name}`);
    visiting.add(name);

    const lt = llvmByName.get(name);
    if (!lt) throw new TypeError(`r04-abi-llvm-missing: LLVM DataLayout omitted type ${name}`);

    const sourcePath = spec.sourcePath ?? '/src/abi.ts';
    let rec;
    if (spec.kind === 'enum') {
      if (!ENUM_UNDERLYING_TYPES.has(spec.underlyingType)) {
        throw new TypeError(`r04-abi-enum-backing: invalid underlying type ${spec.underlyingType} for ${name}`);
      }
      resolve(spec.underlyingType);
      const variants = (spec.variants ?? []).map((v) => ({ name: v.name, value: v.value }));
      if (variants.length === 0) throw new TypeError(`r04-abi-enum-empty: ${name} requires at least one variant`);
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: [],
        id: typeIdNominal('enum', sourcePath, name),
        kind: 'enum',
        name,
        padding: [],
        sourcePath,
        stride: lt.stride,
        underlyingType: spec.underlyingType,
        variants,
      };
    } else if (spec.kind === 'handle') {
      const targetId = spec.targetTypeId ?? typeIdNominal('class', sourcePath, spec.targetName ?? name);
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: lt.fields.map((f) => ({
          name: f.name,
          offset: f.offset,
          readonly: false,
          type: f.type,
        })),
        id: typeIdHandle(targetId),
        kind: 'handle',
        name,
        padding: [],
        sourcePath,
        stride: lt.stride,
        targetTypeId: targetId,
      };
    } else if (spec.kind === 'span' || spec.kind === 'read_span') {
      const elem = resolve(spec.elementType);
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        elementType: elem.name,
        fields: lt.fields.map((f) => ({
          name: f.name,
          offset: f.offset,
          readonly: Boolean(f.readonly),
          type: f.type,
        })),
        id: typeIdSpan(spec.kind === 'span', elem.id),
        kind: spec.kind,
        name,
        padding: [],
        sourcePath,
        stride: lt.stride,
      };
    } else if (spec.kind === 'string_view') {
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: lt.fields.map((f) => ({
          name: f.name,
          offset: f.offset,
          readonly: true,
          type: f.type,
        })),
        id: typeIdStringView(),
        kind: 'string_view',
        name,
        padding: [],
        sourcePath,
        stride: lt.stride,
      };
    } else if (spec.kind === 'fn_ptr') {
      const ret = resolve(spec.returnType);
      const params = (spec.paramTypes ?? []).map((p) => resolve(p).name);
      const sHash = signatureHash(ret.name, params);
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: [],
        id: typeIdFnPtr(sHash),
        kind: 'fn_ptr',
        name,
        padding: [],
        paramTypes: params,
        returnType: ret.name,
        signatureHash: sHash,
        sourcePath,
        stride: lt.stride,
      };
    } else if (spec.kind === 'function_entry') {
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: [],
        id: typeIdNominal('function_entry', sourcePath, name),
        kind: 'function_entry',
        name,
        padding: [],
        sourcePath,
        stride: lt.stride,
      };
    } else if (spec.kind === 'struct') {
      for (const f of spec.fields ?? []) resolve(f.type);
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: lt.fields.map((f) => ({
          name: f.name,
          offset: f.offset,
          readonly: Boolean(f.readonly),
          type: f.type,
        })),
        id: typeIdNominal(spec.category ?? 'struct', sourcePath, name),
        kind: 'struct',
        name,
        padding: (lt.padding ?? []).map((p) => ({ end: p.end, start: p.start })),
        sourcePath,
        stride: lt.stride,
      };
    } else if (spec.kind === 'tagged_union') {
      const tagTypeName = spec.tagType ?? 'u8';
      resolve(tagTypeName);
      const variants = (spec.variants ?? []).map((v) => ({
        name: v.name,
        tagValue: v.tagValue,
        type: resolve(v.type).name,
      }));
      rec = {
        align: lt.align,
        byteSize: lt.byteSize,
        fields: lt.fields.map((f) => ({
          name: f.name,
          offset: f.offset,
          readonly: false,
          type: f.type,
        })),
        id: typeIdNominal('tagged_union', sourcePath, name),
        kind: 'tagged_union',
        name,
        padding: (lt.padding ?? []).map((p) => ({ end: p.end, start: p.start })),
        payloadAlign: lt.payloadAlign,
        payloadOffset: lt.payloadOffset,
        payloadSize: lt.payloadSize,
        sourcePath,
        stride: lt.stride,
        tagType: tagTypeName,
        variants,
      };
    } else {
      throw new TypeError(`r04-abi-unknown-kind: ${spec.kind}`);
    }

    visiting.delete(name);
    resolvedByName.set(name, rec);
    return rec;
  };

  for (const spec of typeSpecs) resolve(spec.name);
  return [...resolvedByName.values()].sort((a, b) => a.name.localeCompare(b.name));
}

/**
 * Compile TypeScript source (`@abi` / `@value` / `@component` classes) through
 * `tsfg-frontend --tsfg-hir-v1` -> `tsfg-core-ir --tsfg-unified-v1 --emit=abi`
 * to produce exact LLVM `DataLayout`-computed ABI layouts for Windows x64, Linux x64, and Wasm32!
 */
export function queryTsSourceAbiLayouts(sourceText, opts = {}) {
  const files = opts.files ?? [{ path: opts.filePath ?? '/src/abi.ts', content: sourceText }];
  const { hir, hirJson } = compileTsFilesToHir(files, opts);
  const abiReport = queryLlvmDataLayoutAbi(hirJson, opts);
  return { hir, abiReport };
}

/**
 * Classify a single function signature under Microsoft Windows x64 C ABI (`win64_c`).
 */
export function classifyWin64Function(fnSpec, typeMap) {
  const retType = typeMap.get(fnSpec.returnType);
  if (!retType) throw new TypeError(`r04-abi-unknown-return: ${fnSpec.name} -> ${fnSpec.returnType}`);

  let retClass;
  let usesSret = false;
  if (retType.name === 'void') {
    retClass = { extension: 'none', mode: 'void', register: '', type: 'void' };
  } else if (retType.kind === 'scalar' && (retType.name === 'f32' || retType.name === 'f64' || retType.name === 'v128')) {
    retClass = { extension: 'none', mode: 'xmm_reg', register: 'XMM0', type: retType.name };
  } else if (retType.kind === 'scalar' || retType.kind === 'enum' || retType.kind === 'fn_ptr' || retType.kind === 'function_entry') {
    const extKey = retType.kind === 'enum' ? retType.underlyingType : retType.name;
    retClass = { extension: INT_EXTENSIONS[extKey] ?? 'none', mode: 'gp_reg', register: 'RAX', type: retType.name };
  } else if (WIN64_BYVAL_SIZES.has(retType.byteSize)) {
    retClass = { extension: 'none', mode: 'by_val_reg', register: 'RAX', type: retType.name };
  } else {
    usesSret = true;
    retClass = { extension: 'none', mode: 'sret_indirect', register: 'RCX', type: retType.name };
  }

  const params = [];
  let slot = usesSret ? 1 : 0;
  for (const p of fnSpec.params ?? []) {
    const pt = typeMap.get(p.type);
    if (!pt || pt.name === 'void') {
      throw new TypeError(`r04-abi-invalid-param: ${fnSpec.name}(${p.name}: ${p.type})`);
    }
    const isFloat = pt.kind === 'scalar' && (pt.name === 'f32' || pt.name === 'f64' || pt.name === 'v128');
    const isScalarLike = pt.kind === 'scalar' || pt.kind === 'enum' || pt.kind === 'fn_ptr' || pt.kind === 'function_entry';
    const isSmallAgg = !isScalarLike && WIN64_BYVAL_SIZES.has(pt.byteSize);
    const mode = isFloat ? 'xmm_reg' : isScalarLike || isSmallAgg ? 'direct' : 'by_ref_copy';
    const semanticKind = p.semanticKind ?? (pt.kind === 'span' || pt.kind === 'read_span' || pt.kind === 'string_view' ? 'borrow' : 'value');
    const extKey = pt.kind === 'enum' ? pt.underlyingType : pt.name;
    const extension = isScalarLike ? (INT_EXTENSIONS[extKey] ?? 'none') : 'none';
    const location = slot < 4 ? (isFloat ? XMM_REGS[slot] : GP_REGS[slot]) : `STACK_${(slot - 4) * 8}`;
    params.push({
      extension,
      location,
      mode,
      name: p.name,
      semanticKind,
      slot,
      type: pt.name,
    });
    slot++;
  }

  const paramTypeNames = params.map((p) => p.type);
  const sigHash = signatureHash(retType.name, paramTypeNames);
  const sourcePath = fnSpec.sourcePath ?? '/src/abi.ts';
  return {
    callingConvention: 'win64_c',
    functionId: functionId(sourcePath, fnSpec.name, retType.name, paramTypeNames),
    name: fnSpec.name,
    params,
    returnClass: retClass,
    signatureHash: sigHash,
    sourcePath,
    symbol: fnSpec.symbol ?? fnSpec.name,
  };
}

function isWasm32ScalarLike(t) {
  return Boolean(
    t &&
      t.name !== 'void' &&
      (t.kind === 'scalar' || t.kind === 'enum' || t.kind === 'fn_ptr' || t.kind === 'function_entry'),
  );
}

/**
 * Unwrap a C single-element aggregate recursively to its underlying scalar-like leaf type,
 * matching Clang's `WebAssemblyABIInfo::isSingleElementStruct`.
 * Never unwraps `handle`, `span`, `read_span`, `string_view`, or `tagged_union`.
 */
function unwrapSingleScalarAggregate(type, typeMap, visited = new Set()) {
  if (!type || type.kind !== 'struct') return null;
  if (visited.has(type.name)) return null;
  const fields = type.fields ?? [];
  if (fields.length !== 1) return null;
  visited.add(type.name);
  const fieldType = typeMap.get(fields[0].type);
  if (!fieldType) return null;
  if (isWasm32ScalarLike(fieldType)) return fieldType;
  if (fieldType.kind === 'struct') {
    return unwrapSingleScalarAggregate(fieldType, typeMap, visited);
  }
  return null;
}

function classifyWasm32ScalarRegister(scalarType) {
  if (scalarType.kind === 'scalar' && scalarType.name === 'f32') {
    return { mode: 'wasm_f32', register: 'WASM_F32' };
  }
  if (scalarType.kind === 'scalar' && scalarType.name === 'f64') {
    return { mode: 'wasm_f64', register: 'WASM_F64' };
  }
  if (scalarType.kind === 'scalar' && scalarType.name === 'v128') {
    return { mode: 'wasm_v128', register: 'WASM_V128' };
  }
  const extKey = scalarType.kind === 'enum' ? scalarType.underlyingType : scalarType.name;
  const isI64 = extKey === 'i64' || extKey === 'u64';
  return {
    mode: isI64 ? 'wasm_i64' : 'wasm_i32',
    register: isI64 ? 'WASM_I64' : 'WASM_I32',
  };
}

/**
 * Classify a single function signature under the WebAssembly 32-bit C ABI (`wasm32_c`).
 * Matches `contracts/abi.schema.json#callingConventions.wasm32_c` and Clang `--target=wasm32-unknown-unknown`
 * (`WebAssemblyABIInfo::isSingleElementStruct`).
 */
export function classifyWasm32Function(fnSpec, typeMap) {
  const retType = typeMap.get(fnSpec.returnType);
  if (!retType) throw new TypeError(`r04-abi-unknown-return: ${fnSpec.name} -> ${fnSpec.returnType}`);

  let retClass;
  let usesSret = false;
  if (retType.name === 'void') {
    retClass = { extension: 'none', mode: 'void', register: '', type: 'void' };
  } else if (isWasm32ScalarLike(retType)) {
    const { mode, register } = classifyWasm32ScalarRegister(retType);
    const extKey = retType.kind === 'enum' ? retType.underlyingType : retType.name;
    const extension = (mode === 'wasm_i32' || mode === 'wasm_i64') ? (INT_EXTENSIONS[extKey] ?? 'none') : 'none';
    retClass = { extension, mode, register, type: retType.name };
  } else {
    const unwrappedRet = unwrapSingleScalarAggregate(retType, typeMap);
    if (unwrappedRet) {
      const { mode, register } = classifyWasm32ScalarRegister(unwrappedRet);
      retClass = { extension: 'none', mode, register, type: retType.name };
    } else {
      usesSret = true;
      retClass = { extension: 'none', mode: 'sret_indirect', register: 'PARAM_0', type: retType.name };
    }
  }

  const params = [];
  let slot = usesSret ? 1 : 0;
  for (const p of fnSpec.params ?? []) {
    const pt = typeMap.get(p.type);
    if (!pt || pt.name === 'void') {
      throw new TypeError(`r04-abi-invalid-param: ${fnSpec.name}(${p.name}: ${p.type})`);
    }
    const isScalarLike = isWasm32ScalarLike(pt);
    const unwrappedParam = isScalarLike ? null : unwrapSingleScalarAggregate(pt, typeMap);
    const effectiveScalar = isScalarLike ? pt : unwrappedParam;
    const mode = !effectiveScalar
      ? 'linear_stack_ptr'
      : effectiveScalar.kind === 'scalar' && effectiveScalar.name === 'v128'
        ? 'wasm_v128'
        : 'direct';
    const semanticKind = p.semanticKind ?? (pt.kind === 'span' || pt.kind === 'read_span' || pt.kind === 'string_view' ? 'borrow' : 'value');
    const extKey = pt.kind === 'enum' ? pt.underlyingType : pt.name;
    const extension = isScalarLike ? (INT_EXTENSIONS[extKey] ?? 'none') : 'none';
    params.push({
      extension,
      location: `PARAM_${slot}`,
      mode,
      name: p.name,
      semanticKind,
      slot,
      type: pt.name,
    });
    slot++;
  }

  const paramTypeNames = params.map((p) => p.type);
  const sigHash = signatureHash(retType.name, paramTypeNames);
  const sourcePath = fnSpec.sourcePath ?? '/src/abi.ts';
  return {
    callingConvention: 'wasm32_c',
    functionId: functionId(sourcePath, fnSpec.name, retType.name, paramTypeNames),
    name: fnSpec.name,
    params,
    returnClass: retClass,
    signatureHash: sigHash,
    sourcePath,
    symbol: fnSpec.symbol ?? fnSpec.name,
  };
}

function detectArm64Hfa(type, typeMap, visited = new Set()) {
  if (!type || type.kind !== 'struct') return null;
  if (visited.has(type.name)) return null;
  const fields = type.fields ?? [];
  if (fields.length === 0) return null;
  visited.add(type.name);
  let baseFloat = null;
  let count = 0;
  for (const f of fields) {
    const ft = typeMap.get(f.type);
    if (!ft) return null;
    if (ft.kind === 'scalar' && (ft.name === 'f16' || ft.name === 'f32' || ft.name === 'f64' || ft.name === 'v128')) {
      if (baseFloat && baseFloat !== ft.name) return null;
      baseFloat = ft.name;
      count += 1;
    } else if (ft.kind === 'struct') {
      const sub = detectArm64Hfa(ft, typeMap, new Set(visited));
      if (!sub) return null;
      if (baseFloat && baseFloat !== sub.elemType) return null;
      baseFloat = sub.elemType;
      count += sub.count;
    } else {
      return null;
    }
    if (count > 4) return null;
  }
  return baseFloat && count >= 1 && count <= 4 ? { count, elemType: baseFloat } : null;
}

function classifyArm64Function(fnSpec, typeMap, callingConvention) {
  const isDarwin = callingConvention === 'darwin_arm64_c';
  const retType = typeMap.get(fnSpec.returnType);
  if (!retType) throw new TypeError(`r04-abi-unknown-return: ${fnSpec.name} -> ${fnSpec.returnType}`);

  const isArm64FloatScalar = (t) =>
    t.kind === 'scalar' && (t.name === 'f16' || t.name === 'f32' || t.name === 'f64' || t.name === 'v128');
  const isArm64ScalarLike = (t) =>
    t.kind === 'scalar' || t.kind === 'enum' || t.kind === 'fn_ptr' || t.kind === 'function_entry';

  let retClass;
  if (retType.name === 'void') {
    retClass = { extension: 'none', mode: 'void', register: '', type: 'void' };
  } else if (isArm64FloatScalar(retType)) {
    retClass = { extension: 'none', mode: 'v_reg', register: 'V0', type: retType.name };
  } else if (isArm64ScalarLike(retType)) {
    const extKey = retType.kind === 'enum' ? retType.underlyingType : retType.name;
    retClass = { extension: INT_EXTENSIONS[extKey] ?? 'none', mode: 'gp_reg', register: 'X0', type: retType.name };
  } else {
    const hfa = detectArm64Hfa(retType, typeMap);
    if (hfa) {
      const reg = hfa.count === 1 ? 'V0' : `V0..V${hfa.count - 1}`;
      retClass = { extension: 'none', mode: 'hfa_reg', register: reg, type: retType.name };
    } else if (retType.byteSize <= 16) {
      retClass = {
        extension: 'none',
        mode: 'by_val_reg',
        register: retType.byteSize <= 8 ? 'X0' : 'X0_X1',
        type: retType.name,
      };
    } else {
      retClass = { extension: 'none', mode: 'sret_indirect', register: 'X8', type: retType.name };
    }
  }

  const params = [];
  let nextGp = 0;
  let nextFp = 0;
  let stackOffset = 0;
  let slot = 0;
  const allocStack = (size, align, packSub8 = isDarwin) => {
    const effAlign = packSub8 ? Math.max(1, align) : Math.max(8, align);
    const effSize = packSub8 ? size : alignUp(size, 8);
    stackOffset = alignUp(stackOffset, effAlign);
    const off = stackOffset;
    stackOffset += effSize;
    return `STACK_${off}`;
  };

  for (const p of fnSpec.params ?? []) {
    const pt = typeMap.get(p.type);
    if (!pt || pt.name === 'void') {
      throw new TypeError(`r04-abi-invalid-param: ${fnSpec.name}(${p.name}: ${p.type})`);
    }
    const semanticKind =
      p.semanticKind ?? (pt.kind === 'span' || pt.kind === 'read_span' || pt.kind === 'string_view' ? 'borrow' : 'value');
    let mode;
    let location;
    let extension = 'none';

    if (isArm64FloatScalar(pt)) {
      mode = 'v_reg';
      location = nextFp < 8 ? ARM64_FP_REGS[nextFp++] : allocStack(pt.byteSize, pt.align);
    } else if (isArm64ScalarLike(pt)) {
      const extKey = pt.kind === 'enum' ? pt.underlyingType : pt.name;
      extension = INT_EXTENSIONS[extKey] ?? 'none';
      mode = 'direct';
      location = nextGp < 8 ? ARM64_GP_REGS[nextGp++] : allocStack(pt.byteSize, pt.align);
    } else {
      const hfa = detectArm64Hfa(pt, typeMap);
      if (hfa) {
        mode = 'hfa_reg';
        if (nextFp + hfa.count <= 8) {
          location = hfa.count === 1 ? ARM64_FP_REGS[nextFp] : `${ARM64_FP_REGS[nextFp]}..${ARM64_FP_REGS[nextFp + hfa.count - 1]}`;
          nextFp += hfa.count;
        } else {
          nextFp = 8;
          location = allocStack(pt.byteSize, pt.align);
        }
      } else if (pt.byteSize <= 16) {
        const regCount = pt.byteSize <= 8 ? 1 : 2;
        if (!isDarwin && pt.align >= 16 && (nextGp & 1) === 1) {
          nextGp += 1;
        }
        mode = 'direct';
        if (nextGp + regCount <= 8) {
          location = regCount === 1 ? ARM64_GP_REGS[nextGp] : `${ARM64_GP_REGS[nextGp]}_${ARM64_GP_REGS[nextGp + 1]}`;
          nextGp += regCount;
        } else {
          nextGp = 8;
          // DarwinPCS only packs fundamental scalars and HFAs/HVAs below 8 bytes;
          // non-HFA composite structs still occupy 8-byte-aligned multiples of 8 bytes.
          location = allocStack(pt.byteSize, pt.align, false);
        }
      } else {
        mode = 'by_ref_pointer';
        location = nextGp < 8 ? ARM64_GP_REGS[nextGp++] : allocStack(8, 8, false);
      }
    }

    params.push({
      extension,
      location,
      mode,
      name: p.name,
      semanticKind,
      slot,
      type: pt.name,
    });
    slot++;
  }

  const paramTypeNames = params.map((p) => p.type);
  const sigHash = signatureHash(retType.name, paramTypeNames);
  const sourcePath = fnSpec.sourcePath ?? '/src/abi.ts';
  return {
    callingConvention,
    functionId: functionId(sourcePath, fnSpec.name, retType.name, paramTypeNames),
    name: fnSpec.name,
    params,
    returnClass: retClass,
    signatureHash: sigHash,
    sourcePath,
    symbol: fnSpec.symbol ?? fnSpec.name,
  };
}

export function classifyAapcs64Function(fnSpec, typeMap) {
  return classifyArm64Function(fnSpec, typeMap, 'aapcs64_c');
}

export function classifyDarwinArm64Function(fnSpec, typeMap) {
  return classifyArm64Function(fnSpec, typeMap, 'darwin_arm64_c');
}

export function classifyAbiFunction(fnSpec, typeMap, callingConvention = 'win64_c') {
  if (callingConvention === 'wasm32_c') return classifyWasm32Function(fnSpec, typeMap);
  if (callingConvention === 'win64_c') return classifyWin64Function(fnSpec, typeMap);
  if (callingConvention === 'aapcs64_c') return classifyAapcs64Function(fnSpec, typeMap);
  if (callingConvention === 'darwin_arm64_c') return classifyDarwinArm64Function(fnSpec, typeMap);
  throw new TypeError(`r04-abi-cc: unsupported callingConvention ${callingConvention}`);
}

/**
 * Emit a canonical, verified `.tsfgabi` artifact from ABI declarations backed by real LLVM `DataLayout`.
 */
export function emitAbiArtifact(spec, opts = {}) {
  const rawTarget = resolveTargetDescriptor(spec.target ?? WINDOWS_X64_TARGET);
  const target = canonicalTargetInfo(rawTarget);
  const callingConvention = spec.callingConvention ?? defaultCallingConventionForTarget(rawTarget);
  if (!SUPPORTED_CALLING_CONVENTIONS.has(callingConvention)) {
    throw new TypeError(`r04-abi-cc: unsupported callingConvention ${callingConvention}`);
  }
  const types = resolveAbiTypes(spec.types ?? [], rawTarget, opts);
  const typeMap = new Map(types.map((t) => [t.name, t]));
  const functions = (spec.functions ?? [])
    .map((f) => classifyAbiFunction(f, typeMap, callingConvention))
    .sort((a, b) => a.name.localeCompare(b.name));

  const core = { callingConvention, functions, target, types };
  const hash = abiHash(core);
  const payload = {
    abiHash: hash,
    callingConvention,
    functions,
    handleLayout: HANDLE_LAYOUT,
    target,
    types,
  };
  return sealEnvelope('tsfg.abi', 1, payload);
}

/**
 * Validate a `.tsfgabi` binary envelope, verifying every type & field offset against real LLVM `DataLayout`
 * (`tsfg-core-ir --tsfg-unified-v1 --emit=abi`) and recomputing `abiHash`.
 */
export function validateAbiArtifact(bytes, expected = {}) {
  const { envelope, payload } = verifyEnvelope(bytes, 'tsfg.abi', 1, { maxBytes: 4194304, maxDepth: 32 });
  if (!SUPPORTED_CALLING_CONVENTIONS.has(payload.callingConvention)) {
    throw new TypeError(`r04-abi-cc: unsupported callingConvention ${payload.callingConvention}`);
  }
  if (payload.target?.target === WASM32_WEB_TARGET.target && payload.callingConvention !== 'wasm32_c') {
    throw new TypeError(`r04-abi-cc: wasm32-web requires wasm32_c, got ${payload.callingConvention}`);
  }
  if (isArm64DarwinTarget(payload.target) && payload.callingConvention !== 'darwin_arm64_c') {
    throw new TypeError(`r04-abi-cc: ${payload.target.target} requires darwin_arm64_c, got ${payload.callingConvention}`);
  }
  if (isArm64ElfTarget(payload.target) && payload.callingConvention !== 'aapcs64_c') {
    throw new TypeError(`r04-abi-cc: ${payload.target.target} requires aapcs64_c, got ${payload.callingConvention}`);
  }
  if (expected.target && payload.target.target !== expected.target) {
    throw new TypeError(`r04-abi-target-mismatch: expected ${expected.target}, got ${payload.target.target}`);
  }
  if (expected.triple && payload.target.triple !== expected.triple) {
    throw new TypeError(`r04-abi-triple-mismatch: expected ${expected.triple}, got ${payload.target.triple}`);
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) {
    throw new TypeError(`r04-abi-hash-mismatch: expected ${expected.abiHash}, got ${payload.abiHash}`);
  }

  const dl = parseLlvmDataLayout(payload.target.llvmDataLayout);
  if (dl.ptrBits !== payload.target.pointerBits) {
    throw new TypeError('r04-abi-datalayout: pointerBits mismatch');
  }
  const typeMap = new Map(payload.types.map((t) => [t.name, t]));
  for (const t of payload.types) {
    if (FORBIDDEN_KINDS.has(t.kind)) throw new TypeError(`r04-abi-forbidden-type: ${t.name}`);
    if (t.kind === 'scalar') {
      const exp = dl.scalars[t.name];
      if (!exp || t.byteSize !== exp.size || t.align !== exp.align || t.stride !== exp.stride) {
        throw new TypeError(`r04-abi-layout-mismatch: scalar ${t.name}`);
      }
    } else if (t.kind === 'struct') {
      let off = 0;
      let maxA = 1;
      for (const f of t.fields) {
        const ft = typeMap.get(f.type);
        if (!ft) throw new TypeError(`r04-abi-unknown-field-type: ${t.name}.${f.name}`);
        const aligned = alignUp(off, ft.align);
        if (f.offset !== aligned) {
          throw new TypeError(`r04-abi-offset-mismatch: ${t.name}.${f.name} expected ${aligned}, got ${f.offset}`);
        }
        off = aligned + ft.byteSize;
        if (ft.align > maxA) maxA = ft.align;
      }
      const expSize = alignUp(off, maxA);
      if (t.align !== maxA || t.byteSize !== expSize || t.stride !== expSize) {
        throw new TypeError(`r04-abi-struct-size-mismatch: ${t.name}`);
      }
    } else if (t.kind === 'handle') {
      if (t.byteSize !== 8 || t.align !== 4) throw new TypeError(`r04-abi-handle-layout: ${t.name}`);
    } else if (t.kind === 'span' || t.kind === 'read_span' || t.kind === 'string_view') {
      const expSize = dl.ptrBytes * 2;
      if (t.byteSize !== expSize || t.align !== dl.ptrAlignBytes) {
        throw new TypeError(`r04-abi-span-layout: ${t.name}`);
      }
    } else if (t.kind === 'fn_ptr' || t.kind === 'function_entry') {
      if (t.byteSize !== dl.ptrBytes || t.align !== dl.ptrAlignBytes) {
        throw new TypeError(`r04-abi-fn-layout: ${t.name}`);
      }
    }
  }

  // Re-verify non-scalar types directly against LLVM DataLayout single source of truth when available!
  const nonScalars = payload.types.filter((t) => t.kind !== 'scalar');
  if (nonScalars.length > 0 && shouldUseLlvmCoreIrBinary(expected)) {
    const llvmResp = queryLlvmDataLayoutAbi(
      {
        kind: 'tsfg.abi-layout-request',
        triple: payload.target.triple ?? 'x86_64-pc-windows-msvc',
        llvmDataLayout: payload.target.llvmDataLayout,
        types: nonScalars,
      },
      expected,
    );
    const llvmMap = new Map((llvmResp.types ?? []).map((t) => [t.name, t]));
    for (const t of nonScalars) {
      const lt = llvmMap.get(t.name);
      if (!lt || lt.byteSize !== t.byteSize || lt.align !== t.align) {
        throw new TypeError(`r04-abi-llvm-layout-mismatch: ${t.name}`);
      }
      if (t.kind === 'struct') {
        for (let i = 0; i < t.fields.length; i++) {
          if (lt.fields[i]?.offset !== t.fields[i].offset) {
            throw new TypeError(`r04-abi-llvm-offset-mismatch: ${t.name}.${t.fields[i].name}`);
          }
        }
      }
    }
  }

  const recomputedHash = abiHash({
    callingConvention: payload.callingConvention,
    functions: payload.functions,
    target: payload.target,
    types: payload.types,
  });
  if (recomputedHash !== payload.abiHash) {
    throw new TypeError(`r04-abi-hash-corrupted: expected ${recomputedHash}, got ${payload.abiHash}`);
  }
  return { envelope, payload };
}
