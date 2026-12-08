// SPDX-License-Identifier: MIT
// R12 Unified Artifact Inspector (`.tbc` v1/v2/v3 / `.tmeta` / `.tsfgabi` / `.tpkg`),
// Live Interactive Source-Mapped VM/AOT Unified Debugger (with exact `R05_OP_NAMES`,
// interactive live bytecode stepping, dynamic breakpoints, multi-frame stack inspection,
// scoped typed variable inspection, live expression evaluation, real `tsfg-vm.exe`
// verification & Win32 QPC Chrome Trace profiling, and Windows `.pdb` AOT verification).
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { validateAbiArtifact } from '../../compiler/abi.mjs';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';
import { compileTsSourceToR05Bytecode, runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';

/**
 * Complete authoritative R05 Bytecode Opcode Table matching `runtime/tsfg-bytecode.zig`
 * and `m2-m5-frozen-contracts.md` (v1/v2 opcodes 0-105, v3 opcodes 106-153,
 * internal superinstructions 200-202 — ZERO opcode drift!).
 */
export const R05_OP_NAMES = Object.freeze({
  0: 'nop',
  1: 'fuel',
  2: 'const_i32',
  3: 'const_bool',
  4: 'const_undef',
  5: 'const_null',
  6: 'const_f64',
  7: 'mov',
  10: 'add_i32',
  11: 'sub_i32',
  12: 'mul_i32',
  13: 'div_i32',
  14: 'rem_i32',
  15: 'neg_i32',
  16: 'bit_and',
  17: 'bit_or',
  18: 'bit_xor',
  19: 'shl_i32',
  20: 'shr_i32',
  21: 'ushr_i32',
  22: 'lt_i32',
  23: 'le_i32',
  24: 'gt_i32',
  25: 'ge_i32',
  26: 'add_f64',
  27: 'sub_f64',
  28: 'mul_f64',
  29: 'div_f64',
  30: 'lt_f64',
  31: 'strict_eq',
  32: 'bool_not',
  33: 'narrow_i32',
  34: 'br',
  35: 'cond_br',
  36: 'ret',
  37: 'call_direct',
  38: 'make_closure',
  39: 'call_indirect',
  40: 'global_get',
  41: 'global_set',
  42: 'new_obj',
  43: 'clone_obj',
  44: 'field_get',
  45: 'field_set',
  46: 'call_method',
  47: 'array_new',
  48: 'array_len',
  49: 'array_get',
  50: 'array_set',
  51: 'span_new',
  52: 'span_release',
  53: 'throw_exc',
  54: 'catch_take',
  55: 'host_call',
  56: 'gc_safepoint',
  57: 'bit_not',
  58: 'neg_f64',
  59: 'le_f64',
  60: 'gt_f64',
  61: 'ge_f64',
  62: 'assert_non_null',
  63: 'array_resize',
  64: 'get_type_id',
  65: 'mark_uninit',
  66: 'mark_init',
  67: 'check_init',
  68: 'new_obj_dyn',
  69: 'unreachable_trap',
  70: 'const_str',
  71: 'str_len',
  72: 'str_concat',
  73: 'str_slice',
  74: 'str_char_code_at',
  75: 'add_dyn',
  76: 'sub_dyn',
  77: 'mul_dyn',
  78: 'div_dyn',
  79: 'lt_dyn',
  80: 'le_dyn',
  81: 'gt_dyn',
  82: 'ge_dyn',
  83: 'neg_dyn',
  84: 'const_i64',
  85: 'const_u32',
  86: 'const_u64',
  87: 'const_f32',
  88: 'add_i64',
  89: 'sub_i64',
  90: 'mul_i64',
  91: 'div_i64',
  92: 'rem_i64',
  93: 'lt_i64',
  94: 'le_i64',
  95: 'gt_i64',
  96: 'ge_i64',
  97: 'div_u32',
  98: 'rem_u32',
  99: 'lt_u32',
  100: 'le_u32',
  101: 'gt_u32',
  102: 'ge_u32',
  103: 'f32_round',
  104: 'int_wrap',
  105: 'rem_dyn',
  // v3 opcodes (frozen contract section 2)
  106: 'call_hot',
  107: 'call_vtable',
  108: 'env_new',
  109: 'env_get',
  110: 'env_set',
  111: 'map_new',
  112: 'map_get',
  113: 'map_set',
  114: 'map_has',
  115: 'map_delete',
  116: 'map_size',
  117: 'set_new',
  118: 'set_add',
  119: 'set_has',
  120: 'set_delete',
  121: 'set_size',
  122: 'array_push',
  123: 'array_pop',
  124: 'span_mut_new',
  125: 'span_set',
  126: 'shl_i64',
  127: 'shr_i64',
  128: 'ushr_i64',
  129: 'div_u64',
  130: 'rem_u64',
  131: 'lt_u64',
  132: 'le_u64',
  133: 'gt_u64',
  134: 'ge_u64',
  135: 'add_f32',
  136: 'sub_f32',
  137: 'mul_f32',
  138: 'div_f32',
  139: 'rem_f32',
  140: 'neg_f32',
  141: 'lt_f32',
  142: 'le_f32',
  143: 'gt_f32',
  144: 'ge_f32',
  145: 'math_unary',
  146: 'math_binary',
  147: 'conv_scalar',
  148: 'str_view',
  149: 'str_to_string',
  150: 'typeof_op',
  151: 'instanceof_op',
  152: 'ecs_col_get',
  153: 'ecs_col_set',
  154: 'str_to_case',
  155: 'console_log',
  156: 'str_view_len',
  157: 'str_view_byte_at',
  158: 'collection_entries',
  159: 'f16_round',
  // Internal predecoded superinstructions (never serialized on disk)
  200: 'super_add_i32_imm',
  201: 'super_br_if_lt_i32',
  202: 'super_inc_local_i32',
});

export const R05_VAL_TAG_NAMES = Object.freeze({
  0: 'undefined',
  1: 'null',
  2: 'bool',
  3: 'i32',
  4: 'f64',
  5: 'ref',
  6: 'closure',
  7: 'array',
  8: 'span',
  9: 'string',
  10: 'i64',
  11: 'u32',
  12: 'u64',
  13: 'f32',
  14: 'map',
  15: 'set',
});

export function inspectTbcBytecode(bytes) {
  const buf = Buffer.from(bytes);
  if (buf.length < 48) throw new TypeError('r12-inspect-tbc: truncated header');
  const magic = buf.subarray(0, 8).toString('ascii');
  if (magic !== 'TSFGR05B') throw new TypeError(`r12-inspect-tbc: invalid magic ${magic}`);
  const formatVersion = buf.readUInt32LE(8);
  if (formatVersion < 1 || formatVersion > 3) {
    throw new TypeError(`r12-inspect-tbc: unsupported bytecode version ${formatVersion}`);
  }
  const totalBytes = buf.readUInt32LE(12);
  if (totalBytes !== buf.length) {
    throw new TypeError(`r12-inspect-tbc: size mismatch header=${totalBytes} actual=${buf.length}`);
  }
  const expectedSha = buf.subarray(16, 48);
  const payload = buf.subarray(48);
  const actualSha = createHash('sha256').update(payload).digest();
  if (!expectedSha.equals(actualSha)) {
    throw new TypeError('r12-inspect-tbc: payload SHA-256 integrity mismatch');
  }

  let off = 0;
  const moduleIdHex = payload.subarray(off, off + 32).toString('hex');
  off += 32;
  const abiHashHex = payload.subarray(off, off + 32).toString('hex');
  off += 32;
  const staticSchemaHashHex = payload.subarray(off, off + 32).toString('hex');
  off += 32;
  const codeVersion = Number(payload.readBigUInt64LE(off));
  off += 8;
  const globalCount = payload.readUInt16LE(off);
  off += 2;
  const capCount = payload.readUInt16LE(off);
  off += 2;
  const requiredCapabilities = [];
  for (let ci = 0; ci < capCount; ci++) {
    requiredCapabilities.push(payload.readUInt32LE(off));
    off += 4;
  }

  const f64Count = payload.readUInt16LE(off);
  off += 2;
  const f64PoolBits = [];
  const f64Pool = [];
  for (let fi = 0; fi < f64Count; fi++) {
    f64PoolBits.push(payload.readBigUInt64LE(off).toString(16).padStart(16, '0'));
    f64Pool.push(payload.readDoubleLE(off));
    off += 8;
  }

  let strCount = 0;
  const strPool = [];
  if (formatVersion >= 2) {
    strCount = payload.readUInt16LE(off);
    off += 2;
    for (let si = 0; si < strCount; si++) {
      const slen = payload.readUInt32LE(off);
      off += 4;
      const units = new Uint16Array(slen);
      for (let ui = 0; ui < slen; ui++) {
        units[ui] = payload.readUInt16LE(off);
        off += 2;
      }
      strPool.push(String.fromCharCode(...units));
    }
  }

  const typeTable = [];
  if (formatVersion >= 3) {
    const typeCount = payload.readUInt16LE(off);
    off += 2;
    for (let ti = 0; ti < typeCount; ti++) {
      const numericTypeId = payload.readUInt32LE(off);
      off += 4;
      const kind = payload[off];
      off += 1;
      const scalarFields = payload.readUInt16LE(off);
      off += 2;
      const refFields = payload.readUInt16LE(off);
      off += 2;
      const vtableLen = payload.readUInt16LE(off);
      off += 2;
      const vtableFnIndices = [];
      for (let vi = 0; vi < vtableLen; vi++) {
        vtableFnIndices.push(payload.readUInt32LE(off));
        off += 4;
      }
      typeTable.push({ numericTypeId, kind, scalarFields, refFields, vtableFnIndices });
    }
  }

  const fnCount = payload.readUInt16LE(off);
  off += 2;

  const functions = [];
  for (let f = 0; f < fnCount; f++) {
    const fnIdHex = payload.subarray(off, off + 32).toString('hex');
    off += 32;
    const paramCount = payload.readUInt16LE(off);
    off += 2;
    const regCount = payload.readUInt16LE(off);
    off += 2;
    const refRegMask = `0x${payload.readBigUInt64LE(off).toString(16)}`;
    off += 8;
    let isExported = false;
    let name = null;
    let sigHashHex = null;
    let effectHashHex = null;
    let captureLayoutHashHex = null;
    if (formatVersion >= 3) {
      isExported = payload[off] !== 0;
      off += 1;
      const nameLen = payload.readUInt16LE(off);
      off += 2;
      name = payload.subarray(off, off + nameLen).toString('utf8');
      off += nameLen;
      sigHashHex = payload.subarray(off, off + 32).toString('hex');
      off += 32;
      effectHashHex = payload.subarray(off, off + 32).toString('hex');
      off += 32;
      captureLayoutHashHex = payload.subarray(off, off + 32).toString('hex');
      off += 32;
    }
    const handlerCount = payload.readUInt16LE(off);
    off += 2;
    const handlers = [];
    for (let hi = 0; hi < handlerCount; hi++) {
      const tryStart = payload.readUInt32LE(off);
      const tryEnd = payload.readUInt32LE(off + 4);
      const handlerPc = payload.readUInt32LE(off + 8);
      const isFinally = payload[off + 12] !== 0;
      off += 13;
      handlers.push({ tryStart, tryEnd, handlerPc, isFinally });
    }
    const opCount = payload.readUInt32LE(off);
    off += 4;
    const instructions = [];
    for (let i = 0; i < opCount; i++) {
      const opcode = payload[off];
      const dst = payload.readUInt16LE(off + 2);
      const a = payload.readUInt16LE(off + 4);
      const b = payload.readUInt16LE(off + 6);
      const imm32 = payload.readInt32LE(off + 8);
      const spanStart = payload.readUInt32LE(off + 12);
      const spanEnd = payload.readUInt32LE(off + 16);
      off += 20;
      instructions.push({
        pc: i,
        opcode,
        op: R05_OP_NAMES[opcode] ?? `op_${opcode}`,
        dst,
        a,
        b,
        imm32,
        span: { start: spanStart, end: spanEnd },
      });
    }
    functions.push({
      fnIdHex,
      ...(name ? { name, isExported, sigHashHex, effectHashHex, captureLayoutHashHex } : {}),
      paramCount,
      regCount,
      refRegMask,
      handlers,
      instructions,
    });
  }

  return {
    formatVersion,
    magic,
    totalBytes,
    moduleIdHex,
    abiHashHex,
    staticSchemaHashHex,
    codeVersion,
    globalCount,
    capCount,
    requiredCapabilities,
    f64Pool,
    f64PoolBits,
    strCount,
    strPool,
    typeTable,
    functions,
  };
}

export function inspectTmeta(bytes) {
  const { payload } = validateTmetaArtifact(bytes);
  return {
    abiHash: payload.abiHash,
    components: payload.components,
    queries: payload.queries,
    reflectionDigest: payload.reflectionDigest,
    target: payload.target.target,
  };
}

export function inspectAbi(bytes) {
  const { payload } = validateAbiArtifact(bytes);
  return {
    abiHash: payload.abiHash,
    functions: payload.functions.map((f) => f.name),
    target: payload.target.target,
    types: payload.types.map((t) => ({ name: t.name, size: t.size, align: t.align })),
  };
}

export function offsetToLineCol(sourceText, byteOffset) {
  let line = 1;
  let col = 1;
  const lim = Math.min(Math.max(byteOffset, 0), sourceText.length);
  for (let i = 0; i < lim; i++) {
    if (sourceText[i] === '\n') {
      line += 1;
      col = 1;
    } else {
      col += 1;
    }
  }
  return { line, col };
}

export function lineToOffset(sourceText, targetLine) {
  const lines = sourceText.split(/\r?\n/);
  let offset = 0;
  for (let i = 0; i < Math.min(targetLine - 1, lines.length); i++) {
    offset += lines[i].length + 1;
  }
  const lineText = lines[targetLine - 1] ?? '';
  const lead = lineText.match(/^\s*/)?.[0].length ?? 0;
  return offset + lead;
}

// ============================================================================
// Live Interactive R05 Bytecode VM Debugger Engine (Driving DAP Interactively!)
// ============================================================================
function tvUndef() { return { tag: 'undefined', val: undefined }; }
function tvNull() { return { tag: 'null', val: null }; }
function tvBool(v) { return { tag: 'bool', val: Boolean(v) }; }
function tvI32(v) { return { tag: 'i32', val: v | 0 }; }
function tvU32(v) { return { tag: 'u32', val: v >>> 0 }; }
function tvI64(v) { return { tag: 'i64', val: BigInt.asIntN(64, BigInt(v)) }; }
function tvU64(v) { return { tag: 'u64', val: BigInt.asUintN(64, BigInt(v)) }; }
function tvF32(v) { return { tag: 'f32', val: Math.fround(Number(v)) }; }
function tvF64(v) { return { tag: 'f64', val: Number(v) }; }
function tvStr(v) { return { tag: 'string', val: String(v) }; }
function tvRef(id) { return { tag: 'ref', val: id }; }
function tvArray(id) { return { tag: 'array', val: id }; }
function tvSpan(id) { return { tag: 'span', val: id }; }
function tvClosure(id) { return { tag: 'closure', val: id }; }
function tvMap(id) { return { tag: 'map', val: id }; }
function tvSet(id) { return { tag: 'set', val: id }; }

function parseCliArgToken(tok) {
  const s = String(tok);
  if (s === 'undefined') return tvUndef();
  if (s === 'null') return tvNull();
  if (s === 'true') return tvBool(true);
  if (s === 'false') return tvBool(false);
  if (s.startsWith('f64:')) return tvF64(Number(s.slice(4)));
  if (s.startsWith('f32:')) return tvF32(Number(s.slice(4)));
  if (s.startsWith('i64:')) return tvI64(BigInt(s.slice(4)));
  if (s.startsWith('u32:')) return tvU32(Number(s.slice(4)));
  return tvI32(Number.parseInt(s, 10) || 0);
}

function asNum(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(tv.val);
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0);
}

function asI32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(BigInt.asIntN(32, tv.val));
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0) | 0;
}

function asU32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(BigInt.asUintN(32, tv.val));
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0) >>> 0;
}

function asI64(tv) {
  if (!tv) return 0n;
  if (tv.tag === 'i64' || tv.tag === 'u64') return BigInt.asIntN(64, tv.val);
  if (tv.tag === 'u32') return BigInt(tv.val >>> 0);
  if (tv.tag === 'bool') return tv.val ? 1n : 0n;
  if (tv.tag === 'f64' || tv.tag === 'f32') {
    const n = Number(tv.val ?? 0);
    if (!Number.isFinite(n)) return 0n;
    return BigInt.asIntN(64, BigInt(Math.trunc(n)));
  }
  return BigInt(Number(tv.val ?? 0) | 0);
}

function asU64(tv) {
  if (!tv) return 0n;
  if (tv.tag === 'u64' || tv.tag === 'i64') return BigInt.asUintN(64, tv.val);
  if (tv.tag === 'u32') return BigInt(tv.val >>> 0);
  if (tv.tag === 'bool') return tv.val ? 1n : 0n;
  if (tv.tag === 'f64' || tv.tag === 'f32') {
    const n = Number(tv.val ?? 0);
    if (!Number.isFinite(n)) return 0n;
    return BigInt.asUintN(64, BigInt(Math.trunc(n)));
  }
  return BigInt.asUintN(64, BigInt(Number(tv.val ?? 0) | 0));
}

function asF32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'f32') return Math.fround(tv.val);
  return Math.fround(asNum(tv));
}

function mapKeyFor(tv) {
  if (!tv) return 'undefined:';
  return `${tv.tag}:${String(tv.val)}`;
}

function hasLoneSurrogate(s) {
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c >= 0xd800 && c <= 0xdbff) {
      if (i + 1 >= s.length) return true;
      const next = s.charCodeAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) return true;
      i += 1;
    } else if (c >= 0xdc00 && c <= 0xdfff) {
      return true;
    }
  }
  return false;
}

const I64_MIN = -(1n << 63n);
const I64_MAX = (1n << 63n) - 1n;
const CONV_SCRATCH_BUF = new ArrayBuffer(8);
const CONV_SCRATCH_DV = new DataView(CONV_SCRATCH_BUF);

/**
 * Exact R05 `conv_scalar` semantics matching merged M2 `runtime/tsfg-bytecode.zig` (`ConvCode` 0..25)
 * and `runtime/tsfg-vm.zig` (`evalConvScalar`), including `r01-t-narrow` traps on NaN/Inf/OOB/f32-overflow,
 * modular wrapping (`10..17`), and IEEE-754 little-endian bit reinterpretations (`18..25`).
 */
function evalR05ConvScalar(convCode, src) {
  const checkedSignedRange = (lo, hi) => {
    if (src.tag === 'f32' || src.tag === 'f64') {
      const f = asNum(src);
      if (!Number.isFinite(f)) return { trap: 'r01-t-narrow' };
      const t = Math.trunc(f);
      if (t < lo || t > hi) return { trap: 'r01-t-narrow' };
      return { val: tvI32(t | 0) };
    }
    if (src.tag === 'u64') {
      const u = asU64(src);
      if (u > BigInt(hi)) return { trap: 'r01-t-narrow' };
      return { val: tvI32(Number(u) | 0) };
    }
    if (src.tag === 'i64') {
      const s = asI64(src);
      if (s < BigInt(lo) || s > BigInt(hi)) return { trap: 'r01-t-narrow' };
      return { val: tvI32(Number(s) | 0) };
    }
    if (src.tag === 'u32') {
      const u = asU32(src);
      if (u > hi) return { trap: 'r01-t-narrow' };
      return { val: tvI32(u | 0) };
    }
    const s = asI32(src);
    if (s < lo || s > hi) return { trap: 'r01-t-narrow' };
    return { val: tvI32(s | 0) };
  };

  const checkedUnsignedRange = (maxVal) => {
    if (src.tag === 'f32' || src.tag === 'f64') {
      const f = asNum(src);
      if (!Number.isFinite(f)) return { trap: 'r01-t-narrow' };
      const t = Math.trunc(f);
      if (t < 0 || t > maxVal) return { trap: 'r01-t-narrow' };
      return { val: tvU32(t >>> 0) };
    }
    if (src.tag === 'u64') {
      const u = asU64(src);
      if (u > BigInt(maxVal)) return { trap: 'r01-t-narrow' };
      return { val: tvU32(Number(u) >>> 0) };
    }
    if (src.tag === 'i64') {
      const s = asI64(src);
      if (s < 0n || s > BigInt(maxVal)) return { trap: 'r01-t-narrow' };
      return { val: tvU32(Number(s) >>> 0) };
    }
    if (src.tag === 'u32') {
      const u = asU32(src);
      if (u > maxVal) return { trap: 'r01-t-narrow' };
      return { val: tvU32(u >>> 0) };
    }
    const s = asI32(src);
    if (s < 0 || s > maxVal) return { trap: 'r01-t-narrow' };
    return { val: tvU32(s >>> 0) };
  };

  switch (convCode) {
    // 0..9: Checked conversions (R01 narrowing traps `r01-t-narrow`)
    case 0: return checkedSignedRange(-128, 127);
    case 1: return checkedSignedRange(-32768, 32767);
    case 2: return checkedSignedRange(-2147483648, 2147483647);
    case 3: {
      if (src.tag === 'f32' || src.tag === 'f64') {
        const f = asNum(src);
        if (!Number.isFinite(f)) return { trap: 'r01-t-narrow' };
        const t = Math.trunc(f);
        if (t < -9223372036854775808.0 || t >= 9223372036854775808.0) return { trap: 'r01-t-narrow' };
        return { val: tvI64(BigInt(t)) };
      }
      if (src.tag === 'u64') {
        const u = asU64(src);
        if (u > I64_MAX) return { trap: 'r01-t-narrow' };
        return { val: tvI64(u) };
      }
      if (src.tag === 'u32') return { val: tvI64(BigInt(asU32(src))) };
      return { val: tvI64(asI64(src)) };
    }
    case 4: return checkedUnsignedRange(255);
    case 5: return checkedUnsignedRange(65535);
    case 6: return checkedUnsignedRange(4294967295);
    case 7: {
      if (src.tag === 'f32' || src.tag === 'f64') {
        const f = asNum(src);
        if (!Number.isFinite(f)) return { trap: 'r01-t-narrow' };
        const t = Math.trunc(f);
        if (t < 0 || t >= 18446744073709551616.0) return { trap: 'r01-t-narrow' };
        return { val: tvU64(BigInt(t)) };
      }
      if (src.tag === 'u64') return { val: tvU64(asU64(src)) };
      if (src.tag === 'i64') {
        const s = asI64(src);
        if (s < 0n) return { trap: 'r01-t-narrow' };
        return { val: tvU64(s) };
      }
      if (src.tag === 'u32') return { val: tvU64(BigInt(asU32(src))) };
      const s = asI32(src);
      if (s < 0) return { trap: 'r01-t-narrow' };
      return { val: tvU64(BigInt(s)) };
    }
    case 8: {
      const f = asNum(src);
      const f32v = Math.fround(f);
      if (Number.isFinite(f) && !Number.isFinite(f32v)) return { trap: 'r01-t-narrow' };
      return { val: tvF32(f32v) };
    }
    case 9:
      return { val: tvF64(asNum(src)) };

    // 10..17: Two's-complement wrap conversions
    case 10: return { val: tvI32((asI32(src) << 24) >> 24) };
    case 11: return { val: tvI32((asI32(src) << 16) >> 16) };
    case 12: return { val: tvI32(asI32(src)) };
    case 13: return { val: tvI64(asI64(src)) };
    case 14: return { val: tvU32(asU32(src) & 0xff) };
    case 15: return { val: tvU32(asU32(src) & 0xffff) };
    case 16: return { val: tvU32(asU32(src)) };
    case 17: return { val: tvU64(asU64(src)) };

    // 18..25: Exact IEEE-754 little-endian bit reinterpretations
    case 18:
      CONV_SCRATCH_DV.setFloat32(0, asF32(src), true);
      return { val: tvU32(CONV_SCRATCH_DV.getUint32(0, true)) };
    case 19:
      CONV_SCRATCH_DV.setUint32(0, asU32(src), true);
      return { val: tvF32(CONV_SCRATCH_DV.getFloat32(0, true)) };
    case 20:
      CONV_SCRATCH_DV.setFloat64(0, asNum(src), true);
      return { val: tvU64(CONV_SCRATCH_DV.getBigUint64(0, true)) };
    case 21:
      CONV_SCRATCH_DV.setBigUint64(0, asU64(src), true);
      return { val: tvF64(CONV_SCRATCH_DV.getFloat64(0, true)) };
    case 22:
      CONV_SCRATCH_DV.setFloat32(0, asF32(src), true);
      return { val: tvI32(CONV_SCRATCH_DV.getInt32(0, true)) };
    case 23:
      CONV_SCRATCH_DV.setInt32(0, asI32(src), true);
      return { val: tvF32(CONV_SCRATCH_DV.getFloat32(0, true)) };
    case 24:
      CONV_SCRATCH_DV.setFloat64(0, asNum(src), true);
      return { val: tvI64(CONV_SCRATCH_DV.getBigInt64(0, true)) };
    case 25:
      CONV_SCRATCH_DV.setBigInt64(0, asI64(src), true);
      return { val: tvF64(CONV_SCRATCH_DV.getFloat64(0, true)) };
    default:
      return { trap: `r05-invalid-conv-scalar:${convCode}` };
  }
}

function formatTypedVal(tv, heap) {
  if (!tv || tv.tag === 'undefined') return { value: 'undefined', type: 'undefined', varRef: 0 };
  if (tv.tag === 'null') return { value: 'null', type: 'null', varRef: 0 };
  if (tv.tag === 'bool') return { value: String(tv.val), type: 'bool', varRef: 0 };
  if (tv.tag === 'string') return { value: JSON.stringify(tv.val), type: 'string', varRef: 0 };
  if (tv.tag === 'ref') {
    const obj = heap.objects.get(tv.val);
    return {
      value: obj ? `Object(type=${obj.typeId}, id=${tv.val})` : `ref#${tv.val}`,
      type: 'ref',
      varRef: obj ? 10000 + tv.val : 0,
    };
  }
  if (tv.tag === 'array') {
    const arr = heap.arrays.get(tv.val);
    return {
      value: arr ? `Array(${arr.items.length})` : `array#${tv.val}`,
      type: 'array',
      varRef: arr ? 20000 + tv.val : 0,
    };
  }
  if (tv.tag === 'closure') return { value: `Closure(fn=${heap.closures.get(tv.val)?.fnIdx ?? '?'})`, type: 'closure', varRef: 0 };
  if (tv.tag === 'map') return { value: `Map(${heap.maps.get(tv.val)?.size ?? 0})`, type: 'map', varRef: 0 };
  if (tv.tag === 'set') return { value: `Set(${heap.sets.get(tv.val)?.size ?? 0})`, type: 'set', varRef: 0 };
  return { value: String(tv.val), type: tv.tag, varRef: 0 };
}

/**
 * Live Interactive R05 Bytecode Debugger Session.
 * Executes verified `TSFGR05B` bytecode interactively on-demand for `next`, `stepIn`, `stepOut`,
 * `continue`, dynamic `setBreakpoints`, multi-frame `stackTrace`, per-frame `scopes`/`variables`,
 * and live expression `evaluate`, cross-verified against live `tsfg-vm.exe` + Win32 QPC trace!
 */
export class InteractiveVmSession {
  constructor({ file, sourceText, compiled, entry, args = [], fuel = 100_000, vmVerification = null, hostCapabilities = null, additionalSources = null }) {
    this.file = file;
    this.sourceText = sourceText ?? '';
    this.compiled = compiled;
    this.decoded = inspectTbcBytecode(compiled.bytes);
    this.entry = entry;
    this.entryFnIdx = compiled.exportsByName.get(entry);
    if (this.entryFnIdx === undefined) {
      throw new TypeError(`r12-dap-entry: exported function '${entry}' not found`);
    }
    this.entryArgs = args.map(parseCliArgToken);
    this.fuelBudget = fuel;
    this.fuelRemaining = fuel;
    this.fuelConsumed = 0;
    this.instructionsExecuted = 0;
    this.vmVerification = vmVerification;
    this.trace = vmVerification?.trace ?? null;
    this.hostCapabilities = hostCapabilities instanceof Map ? hostCapabilities : new Map();

    this.sourcesByPath = new Map();
    this.sourcesByPath.set(this._normFile(this.file), this.sourceText);
    if (additionalSources instanceof Map) {
      for (const [sp, txt] of additionalSources.entries()) {
        this.sourcesByPath.set(this._normFile(sp), txt);
      }
    } else if (additionalSources && typeof additionalSources === 'object') {
      for (const [sp, txt] of Object.entries(additionalSources)) {
        this.sourcesByPath.set(this._normFile(sp), txt);
      }
    }

    const resolveSourceFile = (rawPath) => {
      if (!rawPath) return this.file;
      const normRaw = String(rawPath).replaceAll('\\', '/');
      if (normRaw === '/src/main.ts' || path.basename(normRaw) === path.basename(String(this.file ?? ''))) {
        return this.file;
      }
      if (normRaw.startsWith('/src/') && this.file && !String(this.file).startsWith('/src/')) {
        const candidate = path.resolve(path.dirname(this.file), normRaw.slice(5));
        if (existsSync(candidate)) {
          const normCand = this._normFile(candidate);
          if (!this.sourcesByPath.has(normCand)) {
            try {
              this.sourcesByPath.set(normCand, readFileSync(candidate, 'utf8'));
            } catch {
              // ignore unreadable auxiliary source
            }
          }
          return candidate;
        }
      }
      return rawPath;
    };

    // Resolve function names, parameter names & per-function source file paths from compiled HIR + exportsByName
    this.fnMeta = this.decoded.functions.map((f, idx) => {
      let name = f.name ?? `fn_${idx}`;
      let paramNames = [];
      let sourceFile = this.file;
      for (const [expName, expIdx] of compiled.exportsByName.entries()) {
        if (expIdx === idx) name = expName;
      }
      const hirFn = (compiled.hir?.functions ?? []).find(
        (hf) => hf.id?.replace(/^sha256:/, '') === f.fnIdHex || hf.name === name,
      );
      if (hirFn) {
        if (hirFn.name) name = hirFn.name;
        paramNames = (hirFn.parameters ?? hirFn.params ?? []).map((p) => p.name);
        const rawSrc = hirFn.sourcePath ?? hirFn.sourceFile ?? hirFn.file ?? hirFn.modulePath ?? null;
        if (rawSrc) sourceFile = resolveSourceFile(rawSrc);
      }
      return { fnIdx: idx, name, paramNames, sourceFile };
    });

    // Live VM heap & global state
    this.globals = Array.from({ length: this.decoded.globalCount }, () => tvUndef());
    this.globalInit = Array.from({ length: this.decoded.globalCount }, () => false);
    this.typeTableById = new Map((this.decoded.typeTable ?? []).map((t) => [t.numericTypeId, t]));
    this.heap = {
      nextObjId: 1,
      nextArrId: 1,
      nextSpanId: 1,
      nextClosureId: 1,
      nextMapId: 1,
      nextSetId: 1,
      objects: new Map(),
      arrays: new Map(),
      spans: new Map(),
      closures: new Map(),
      maps: new Map(),
      sets: new Map(),
    };
    this.excActive = false;
    this.excVal = tvUndef();
    this.callStack = []; // bottom-to-top: callStack[callStack.length - 1] is innermost active frame
    this.state = 'ready'; // 'ready' | 'paused' | 'terminated' | 'trapped' | 'exception'
    this.trapCode = null;
    this.returnValue = tvUndef();
    this.breakpointsByFile = new Map(); // normalized path -> Set<number>
    this.nextFrameSeq = 1;
    this.stepHistoryCount = 0;
  }

  _normFile(f) {
    return String(f ?? '').replaceAll('\\', '/').toLowerCase();
  }

  _sourceTextForFile(filePath) {
    return this.sourcesByPath.get(this._normFile(filePath)) ?? this.sourceText;
  }

  setBreakpointsForFile(filePath, lines) {
    const key = this._normFile(filePath);
    const lineSet = new Set(lines.map((l) => Number(l)).filter((l) => Number.isFinite(l) && l > 0));
    this.breakpointsByFile.set(key, lineSet);
    return [...lineSet].sort((a, b) => a - b);
  }

  _isBreakpointLine(line, sourceFile = this.file) {
    const set = this.breakpointsByFile.get(this._normFile(sourceFile));
    return Boolean(set && set.has(line));
  }

  _currentFrame() {
    return this.callStack.length > 0 ? this.callStack[this.callStack.length - 1] : null;
  }

  _frameLineCol(frame) {
    if (!frame) return { line: 1, col: 1 };
    const fn = this.decoded.functions[frame.fnIdx];
    const srcText = this._sourceTextForFile(frame.sourceFile);
    const ins = fn.instructions[Math.min(frame.pc, fn.instructions.length - 1)];
    if (!ins || !srcText) return { line: 1, col: 1 };
    if (ins.span.start === 0 && ins.span.end <= 1) {
      // Fall forward to first instruction in same function with a real source span
      for (let p = frame.pc; p < fn.instructions.length; p++) {
        const sp = fn.instructions[p].span;
        if (sp.start > 0 || sp.end > 1) return offsetToLineCol(srcText, sp.start);
      }
    }
    return offsetToLineCol(srcText, ins.span.start);
  }

  _pushFrame(fnIdx, argVals, returnDstReg = null) {
    const fn = this.decoded.functions[fnIdx];
    const meta = this.fnMeta[fnIdx];
    const regs = Array.from({ length: fn.regCount }, () => tvUndef());
    for (let i = 0; i < Math.min(argVals.length, fn.paramCount); i++) {
      regs[i] = argVals[i];
    }
    const frame = {
      frameId: this.nextFrameSeq++,
      fnIdx,
      functionName: meta.name,
      paramNames: meta.paramNames,
      sourceFile: meta.sourceFile ?? this.file,
      pc: 0,
      regs,
      returnDstReg,
      localVarBindings: new Map(), // source variable name -> reg index
    };
    for (let i = 0; i < meta.paramNames.length && i < fn.paramCount; i++) {
      frame.localVarBindings.set(meta.paramNames[i], i);
    }
    this.callStack.push(frame);
    return frame;
  }

  _discoverAssignedVarName(span, sourceFile = this.file) {
    const srcText = this._sourceTextForFile(sourceFile);
    if (!srcText || !span || (span.start === 0 && span.end <= 1)) return null;
    const lc = offsetToLineCol(srcText, span.start);
    const lineText = srcText.split(/\r?\n/)[lc.line - 1] ?? '';
    const decl = lineText.match(/\b(?:const|let|var)\s+([A-Za-z_]\w*)\b/);
    if (decl) return decl[1];
    const assign = lineText.match(/^\s*([A-Za-z_]\w*)\s*=/);
    if (assign) return assign[1];
    return null;
  }

  _recordDstVarBinding(frame, dstReg, span) {
    if (dstReg < frame.paramNames.length) return;
    const varName = this._discoverAssignedVarName(span, frame.sourceFile);
    if (varName && !frame.paramNames.includes(varName)) {
      frame.localVarBindings.set(varName, dstReg);
    }
  }

  _trap(code) {
    this.state = 'trapped';
    this.trapCode = code;
    return { status: 'trapped', code };
  }

  _raiseException(payloadVal) {
    this.excActive = true;
    this.excVal = payloadVal;
    while (this.callStack.length > 0) {
      const frame = this._currentFrame();
      const fn = this.decoded.functions[frame.fnIdx];
      const curPc = frame.pc;
      const handler = fn.handlers.find((h) => curPc >= h.tryStart && curPc < h.tryEnd);
      if (handler) {
        frame.pc = handler.handlerPc;
        return { status: 'ok' };
      }
      this.callStack.pop();
    }
    this.state = 'exception';
    return { status: 'exception', value: payloadVal };
  }

  /** Execute exactly ONE live bytecode instruction on the top call frame. */
  stepInstruction() {
    const frame = this._currentFrame();
    if (!frame) {
      this.state = 'terminated';
      return { status: 'terminated' };
    }
    const fn = this.decoded.functions[frame.fnIdx];
    if (frame.pc >= fn.instructions.length) {
      return this._trap('r05-pc-oob');
    }

    const ins = fn.instructions[frame.pc];
    const regs = frame.regs;
    const op = ins.op;
    this.instructionsExecuted += 1;

    switch (op) {
      case 'nop':
      case 'gc_safepoint':
        frame.pc += 1;
        return { status: 'ok' };
      case 'mark_uninit': {
        if (regs[ins.a].tag === 'ref') {
          const obj = this.heap.objects.get(regs[ins.a].val);
          if (obj) obj.initialized = false;
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'mark_init': {
        if (regs[ins.a].tag === 'ref') {
          const obj = this.heap.objects.get(regs[ins.a].val);
          if (obj) obj.initialized = true;
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'fuel':
        if (this.fuelRemaining === 0) return this._trap('r01-t-fuel');
        this.fuelRemaining -= 1;
        this.fuelConsumed += 1;
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_i32':
        regs[ins.dst] = tvI32(ins.imm32);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_u32':
        regs[ins.dst] = tvU32(ins.imm32 >>> 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_bool':
        regs[ins.dst] = tvBool(ins.imm32 !== 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_undef':
        regs[ins.dst] = tvUndef();
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_null':
        regs[ins.dst] = tvNull();
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_f64':
        regs[ins.dst] = tvF64(this.decoded.f64Pool[ins.imm32] ?? 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'const_f32': {
        const tmp = Buffer.allocUnsafe(4);
        tmp.writeInt32LE(ins.imm32 | 0, 0);
        regs[ins.dst] = tvF32(tmp.readFloatLE(0));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'const_i64': {
        const hex = this.decoded.f64PoolBits[ins.imm32];
        regs[ins.dst] = tvI64(BigInt.asIntN(64, hex ? BigInt(`0x${hex}`) : 0n));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'const_u64': {
        const hex = this.decoded.f64PoolBits[ins.imm32];
        regs[ins.dst] = tvU64(hex ? BigInt(`0x${hex}`) : 0n);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'const_str':
        regs[ins.dst] = tvStr(this.decoded.strPool[ins.imm32] ?? '');
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'mov':
        regs[ins.dst] = regs[ins.a];
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      // i32 arithmetic & comparisons
      case 'add_i32':
        regs[ins.dst] = tvI32((asI32(regs[ins.a]) + asI32(regs[ins.b])) | 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'sub_i32':
        regs[ins.dst] = tvI32((asI32(regs[ins.a]) - asI32(regs[ins.b])) | 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'mul_i32':
        regs[ins.dst] = tvI32(Math.imul(asI32(regs[ins.a]), asI32(regs[ins.b])));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'div_i32': {
        const a = asI32(regs[ins.a]);
        const b = asI32(regs[ins.b]);
        if (b === 0) return this._trap('r01-t-divide-zero');
        regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? -2147483648 : Math.trunc(a / b));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'rem_i32': {
        const a = asI32(regs[ins.a]);
        const b = asI32(regs[ins.b]);
        if (b === 0) return this._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? 0 : a % b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'neg_i32':
        regs[ins.dst] = tvI32((-asI32(regs[ins.a])) | 0);
        frame.pc += 1;
        return { status: 'ok' };
      case 'bit_and':
        regs[ins.dst] = tvI32(asI32(regs[ins.a]) & asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'bit_or':
        regs[ins.dst] = tvI32(asI32(regs[ins.a]) | asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'bit_xor':
        regs[ins.dst] = tvI32(asI32(regs[ins.a]) ^ asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'bit_not':
        regs[ins.dst] = tvI32(~asI32(regs[ins.a]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'shl_i32':
      case 'shr_i32':
      case 'ushr_i32': {
        const cnt = asI32(regs[ins.b]);
        const limit = ins.imm32 > 0 ? ins.imm32 : 32;
        if (cnt < 0 || cnt >= limit) return this._trap('r01-t-shift-count');
        const a = asI32(regs[ins.a]);
        regs[ins.dst] = op === 'shl_i32' ? tvI32(a << cnt) : op === 'shr_i32' ? tvI32(a >> cnt) : tvI32(a >>> cnt);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'lt_i32':
        regs[ins.dst] = tvBool(asI32(regs[ins.a]) < asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_i32':
        regs[ins.dst] = tvBool(asI32(regs[ins.a]) <= asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_i32':
        regs[ins.dst] = tvBool(asI32(regs[ins.a]) > asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_i32':
        regs[ins.dst] = tvBool(asI32(regs[ins.a]) >= asI32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      // i64 arithmetic & comparisons
      case 'add_i64':
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) + asI64(regs[ins.b]));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'sub_i64':
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) - asI64(regs[ins.b]));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'mul_i64':
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) * asI64(regs[ins.b]));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      case 'div_i64': {
        const a = asI64(regs[ins.a]);
        const b = asI64(regs[ins.b]);
        if (b === 0n) return this._trap('r01-t-divide-zero');
        regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? I64_MIN : a / b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'rem_i64': {
        const a = asI64(regs[ins.a]);
        const b = asI64(regs[ins.b]);
        if (b === 0n) return this._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? 0n : a % b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'shl_i64': {
        const s = asU64(regs[ins.b]) & 63n;
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) << s);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'shr_i64': {
        const s = asU64(regs[ins.b]) & 63n;
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) >> s);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'ushr_i64': {
        const s = asU64(regs[ins.b]) & 63n;
        regs[ins.dst] = tvI64(asU64(regs[ins.a]) >> s);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'lt_i64':
        regs[ins.dst] = tvBool(asI64(regs[ins.a]) < asI64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_i64':
        regs[ins.dst] = tvBool(asI64(regs[ins.a]) <= asI64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_i64':
        regs[ins.dst] = tvBool(asI64(regs[ins.a]) > asI64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_i64':
        regs[ins.dst] = tvBool(asI64(regs[ins.a]) >= asI64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      // u32 & u64 arithmetic & comparisons
      case 'div_u32': {
        const b = asU32(regs[ins.b]);
        if (b === 0) return this._trap('r01-t-divide-zero');
        regs[ins.dst] = tvU32(Math.trunc(asU32(regs[ins.a]) / b));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'rem_u32': {
        const b = asU32(regs[ins.b]);
        if (b === 0) return this._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvU32(asU32(regs[ins.a]) % b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'lt_u32':
        regs[ins.dst] = tvBool(asU32(regs[ins.a]) < asU32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_u32':
        regs[ins.dst] = tvBool(asU32(regs[ins.a]) <= asU32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_u32':
        regs[ins.dst] = tvBool(asU32(regs[ins.a]) > asU32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_u32':
        regs[ins.dst] = tvBool(asU32(regs[ins.a]) >= asU32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'div_u64': {
        const b = asU64(regs[ins.b]);
        if (b === 0n) return this._trap('r01-t-divide-zero');
        regs[ins.dst] = tvU64(asU64(regs[ins.a]) / b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'rem_u64': {
        const b = asU64(regs[ins.b]);
        if (b === 0n) return this._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvU64(asU64(regs[ins.a]) % b);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'lt_u64':
        regs[ins.dst] = tvBool(asU64(regs[ins.a]) < asU64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_u64':
        regs[ins.dst] = tvBool(asU64(regs[ins.a]) <= asU64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_u64':
        regs[ins.dst] = tvBool(asU64(regs[ins.a]) > asU64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_u64':
        regs[ins.dst] = tvBool(asU64(regs[ins.a]) >= asU64(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      // f32 arithmetic & comparisons
      case 'add_f32':
        regs[ins.dst] = tvF32(asF32(regs[ins.a]) + asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'sub_f32':
        regs[ins.dst] = tvF32(asF32(regs[ins.a]) - asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'mul_f32':
        regs[ins.dst] = tvF32(asF32(regs[ins.a]) * asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'div_f32':
        regs[ins.dst] = tvF32(asF32(regs[ins.a]) / asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'rem_f32':
        regs[ins.dst] = tvF32(asF32(regs[ins.a]) % asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'neg_f32':
        regs[ins.dst] = tvF32(-asF32(regs[ins.a]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'lt_f32':
        regs[ins.dst] = tvBool(asF32(regs[ins.a]) < asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_f32':
        regs[ins.dst] = tvBool(asF32(regs[ins.a]) <= asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_f32':
        regs[ins.dst] = tvBool(asF32(regs[ins.a]) > asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_f32':
        regs[ins.dst] = tvBool(asF32(regs[ins.a]) >= asF32(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      // f64 arithmetic
      case 'add_f64':
        regs[ins.dst] = tvF64(asNum(regs[ins.a]) + asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'sub_f64':
        regs[ins.dst] = tvF64(asNum(regs[ins.a]) - asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'mul_f64':
        regs[ins.dst] = tvF64(asNum(regs[ins.a]) * asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'div_f64':
        regs[ins.dst] = tvF64(asNum(regs[ins.a]) / asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'neg_f64':
        regs[ins.dst] = tvF64(-asNum(regs[ins.a]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'lt_f64':
        regs[ins.dst] = tvBool(asNum(regs[ins.a]) < asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'le_f64':
        regs[ins.dst] = tvBool(asNum(regs[ins.a]) <= asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'gt_f64':
        regs[ins.dst] = tvBool(asNum(regs[ins.a]) > asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'ge_f64':
        regs[ins.dst] = tvBool(asNum(regs[ins.a]) >= asNum(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      // Dynamic numeric / string arithmetic (exact tsfg-vm.zig parity!)
      case 'add_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        if (ra.tag === 'string' && rb.tag === 'string') regs[ins.dst] = tvStr(ra.val + rb.val);
        else if (ra.tag === 'f64' || rb.tag === 'f64') regs[ins.dst] = tvF64(asNum(ra) + asNum(rb));
        else if (ra.tag === 'f32' || rb.tag === 'f32') regs[ins.dst] = tvF32(asF32(ra) + asF32(rb));
        else if (ra.tag === 'i64' || rb.tag === 'i64') regs[ins.dst] = tvI64(asI64(ra) + asI64(rb));
        else regs[ins.dst] = tvI32((asI32(ra) + asI32(rb)) | 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'sub_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        if (ra.tag === 'f64' || rb.tag === 'f64') regs[ins.dst] = tvF64(asNum(ra) - asNum(rb));
        else if (ra.tag === 'f32' || rb.tag === 'f32') regs[ins.dst] = tvF32(asF32(ra) - asF32(rb));
        else if (ra.tag === 'i64' || rb.tag === 'i64') regs[ins.dst] = tvI64(asI64(ra) - asI64(rb));
        else regs[ins.dst] = tvI32((asI32(ra) - asI32(rb)) | 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'mul_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        if (ra.tag === 'f64' || rb.tag === 'f64') regs[ins.dst] = tvF64(asNum(ra) * asNum(rb));
        else if (ra.tag === 'f32' || rb.tag === 'f32') regs[ins.dst] = tvF32(asF32(ra) * asF32(rb));
        else if (ra.tag === 'i64' || rb.tag === 'i64') regs[ins.dst] = tvI64(asI64(ra) * asI64(rb));
        else regs[ins.dst] = tvI32(Math.imul(asI32(ra), asI32(rb)));
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'div_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        if (ra.tag === 'f64' || rb.tag === 'f64') {
          regs[ins.dst] = tvF64(asNum(ra) / asNum(rb));
        } else if (ra.tag === 'f32' || rb.tag === 'f32') {
          regs[ins.dst] = tvF32(asF32(ra) / asF32(rb));
        } else if (ra.tag === 'i64' || rb.tag === 'i64') {
          const a = asI64(ra);
          const b = asI64(rb);
          if (b === 0n) return this._trap('r01-t-divide-zero');
          regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? I64_MIN : a / b);
        } else {
          const a = asI32(ra);
          const b = asI32(rb);
          if (b === 0) return this._trap('r01-t-divide-zero');
          regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? -2147483648 : Math.trunc(a / b));
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'rem_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        if (ra.tag === 'f64' || rb.tag === 'f64') {
          regs[ins.dst] = tvF64(asNum(ra) % asNum(rb));
        } else if (ra.tag === 'f32' || rb.tag === 'f32') {
          regs[ins.dst] = tvF32(asF32(ra) % asF32(rb));
        } else if (ra.tag === 'u32' || rb.tag === 'u32') {
          const b = asU32(rb);
          if (b === 0) return this._trap('r01-t-remainder-zero');
          regs[ins.dst] = tvU32(asU32(ra) % b);
        } else if (ra.tag === 'i64' || rb.tag === 'i64') {
          const a = asI64(ra);
          const b = asI64(rb);
          if (b === 0n) return this._trap('r01-t-remainder-zero');
          regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? 0n : a % b);
        } else {
          const a = asI32(ra);
          const b = asI32(rb);
          if (b === 0) return this._trap('r01-t-remainder-zero');
          regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? 0 : a % b);
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'lt_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        const res = (ra.tag === 'f64' || rb.tag === 'f64')
          ? asNum(ra) < asNum(rb)
          : (ra.tag === 'f32' || rb.tag === 'f32')
            ? asF32(ra) < asF32(rb)
            : (ra.tag === 'i64' || rb.tag === 'i64')
              ? asI64(ra) < asI64(rb)
              : asI32(ra) < asI32(rb);
        regs[ins.dst] = tvBool(res);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'le_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        const res = (ra.tag === 'f64' || rb.tag === 'f64')
          ? asNum(ra) <= asNum(rb)
          : (ra.tag === 'f32' || rb.tag === 'f32')
            ? asF32(ra) <= asF32(rb)
            : (ra.tag === 'i64' || rb.tag === 'i64')
              ? asI64(ra) <= asI64(rb)
              : asI32(ra) <= asI32(rb);
        regs[ins.dst] = tvBool(res);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'gt_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        const res = (ra.tag === 'f64' || rb.tag === 'f64')
          ? asNum(ra) > asNum(rb)
          : (ra.tag === 'f32' || rb.tag === 'f32')
            ? asF32(ra) > asF32(rb)
            : (ra.tag === 'i64' || rb.tag === 'i64')
              ? asI64(ra) > asI64(rb)
              : asI32(ra) > asI32(rb);
        regs[ins.dst] = tvBool(res);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'ge_dyn': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        const res = (ra.tag === 'f64' || rb.tag === 'f64')
          ? asNum(ra) >= asNum(rb)
          : (ra.tag === 'f32' || rb.tag === 'f32')
            ? asF32(ra) >= asF32(rb)
            : (ra.tag === 'i64' || rb.tag === 'i64')
              ? asI64(ra) >= asI64(rb)
              : asI32(ra) >= asI32(rb);
        regs[ins.dst] = tvBool(res);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'neg_dyn': {
        const v = regs[ins.a];
        if (v.tag === 'f64') regs[ins.dst] = tvF64(-asNum(v));
        else if (v.tag === 'f32') regs[ins.dst] = tvF32(-asF32(v));
        else if (v.tag === 'i64') regs[ins.dst] = tvI64(-asI64(v));
        else regs[ins.dst] = tvI32((-asI32(v)) | 0);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'strict_eq': {
        const ra = regs[ins.a];
        const rb = regs[ins.b];
        const eq = ra.tag === rb.tag && ra.val === rb.val;
        regs[ins.dst] = tvBool(ins.imm32 !== 0 ? !eq : eq);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'bool_not':
        regs[ins.dst] = tvBool(!regs[ins.a].val);
        frame.pc += 1;
        return { status: 'ok' };
      case 'narrow_i32': {
        const ra = regs[ins.a];
        if (ra.tag === 'undefined') return this._trap('r01-t-undefined-numeric');
        if (ra.tag !== 'i32') return this._trap('r01-t-narrow');
        regs[ins.dst] = ra;
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'assert_non_null': {
        const ra = regs[ins.a];
        if (ra.tag === 'undefined' || ra.tag === 'null') return this._trap('r01-t-narrow');
        regs[ins.dst] = ra;
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'f32_round':
        regs[ins.dst] = tvF32(asNum(regs[ins.a]));
        frame.pc += 1;
        return { status: 'ok' };
      case 'int_wrap': {
        const v = asI32(regs[ins.a]);
        const w = ins.imm32;
        if (w === 8) regs[ins.dst] = tvI32((v << 24) >> 24);
        else if (w === -8) regs[ins.dst] = tvU32(v & 0xff);
        else if (w === 16) regs[ins.dst] = tvI32((v << 16) >> 16);
        else if (w === -16) regs[ins.dst] = tvU32(v & 0xffff);
        else if (w === -32) regs[ins.dst] = tvU32(v >>> 0);
        else regs[ins.dst] = tvI32(v | 0);
        frame.pc += 1;
        return { status: 'ok' };
      }
      // v3 math & scalar conversion ops
      case 'math_unary': {
        const x = asNum(regs[ins.a]);
        let r;
        switch (ins.imm32) {
          case 0: r = Math.abs(x); break;
          case 1: r = Math.floor(x); break;
          case 2: r = Math.ceil(x); break;
          case 3: r = Math.round(x); break;
          case 4: r = Math.trunc(x); break;
          case 5: r = Math.sqrt(x); break;
          case 6: r = Math.sin(x); break;
          case 7: r = Math.cos(x); break;
          case 8: r = Math.tan(x); break;
          case 9: r = Math.exp(x); break;
          case 10: r = Math.log(x); break;
          case 11:
            regs[ins.dst] = tvI32(Math.clz32(asI32(regs[ins.a])));
            frame.pc += 1;
            return { status: 'ok' };
          default:
            return this._trap(`r05-invalid-math-unary:${ins.imm32}`);
        }
        regs[ins.dst] = regs[ins.a].tag === 'f32' ? tvF32(r) : tvF64(r);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'math_binary': {
        const a = asNum(regs[ins.a]);
        const b = asNum(regs[ins.b]);
        let r;
        switch (ins.imm32) {
          case 0: r = Math.min(a, b); break;
          case 1: r = Math.max(a, b); break;
          case 2: r = Math.pow(a, b); break;
          case 3: r = Math.atan2(a, b); break;
          case 4:
            regs[ins.dst] = tvI32(Math.imul(asI32(regs[ins.a]), asI32(regs[ins.b])));
            frame.pc += 1;
            return { status: 'ok' };
          default:
            return this._trap(`r05-invalid-math-binary:${ins.imm32}`);
        }
        regs[ins.dst] = (regs[ins.a].tag === 'f32' && regs[ins.b].tag === 'f32') ? tvF32(r) : tvF64(r);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'conv_scalar': {
        const res = evalR05ConvScalar(ins.imm32, regs[ins.a]);
        if (res.trap) return this._trap(res.trap);
        regs[ins.dst] = res.val;
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Superinstructions (200-202)
      case 'super_add_i32_imm':
      case 'super_inc_local_i32':
        regs[ins.dst] = tvI32((asI32(regs[ins.a]) + (ins.imm32 | 0)) | 0);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 2;
        return { status: 'ok' };
      case 'super_br_if_lt_i32': {
        const cond = asI32(regs[ins.a]) < asI32(regs[ins.b]);
        regs[ins.dst] = tvBool(cond);
        frame.pc = cond ? ins.imm32 : frame.pc + 2;
        return { status: 'ok' };
      }
      // Control flow
      case 'br':
        frame.pc = ins.imm32;
        return { status: 'ok' };
      case 'cond_br':
        frame.pc = regs[ins.a].val ? ins.imm32 : frame.pc + 1;
        return { status: 'ok' };
      case 'ret': {
        const rv = ins.a === 0xffff ? tvUndef() : regs[ins.a];
        this.callStack.pop();
        if (this.callStack.length === 0) {
          this.returnValue = rv;
          this.state = 'terminated';
          return { status: 'terminated', value: rv };
        }
        const caller = this._currentFrame();
        const callIns = this.decoded.functions[caller.fnIdx].instructions[caller.pc];
        if (frame.returnDstReg !== null) {
          caller.regs[frame.returnDstReg] = rv;
          this._recordDstVarBinding(caller, frame.returnDstReg, callIns?.span);
        }
        // Advance caller PC ONLY on normal return (matches tsfg-vm.zig so caller.pc == call site PC during unwinding!)
        caller.pc += 1;
        return { status: 'ok' };
      }
      // Calls & Closures (keep caller frame.pc at call instruction so try/catch [cpc, cpc+1) matches on unwind!)
      case 'call_direct':
      case 'call_hot':
      case 'call_method': {
        const calleeIdx = ins.imm32;
        if (calleeIdx < 0 || calleeIdx >= this.decoded.functions.length) {
          return this._trap('r01-t-invalid-handle');
        }
        const callArgs = [];
        for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + i]);
        this._pushFrame(calleeIdx, callArgs, ins.dst);
        return { status: 'ok' };
      }
      case 'call_vtable': {
        const recv = regs[ins.a];
        if (recv.tag !== 'ref') return this._trap('r01-t-invalid-handle');
        const obj = this.heap.objects.get(recv.val);
        if (!obj) return this._trap('r01-t-invalid-handle');
        const tInfo = this.typeTableById.get(obj.typeId);
        const calleeIdx = tInfo?.vtableFnIndices?.[ins.imm32];
        if (calleeIdx === undefined || calleeIdx >= this.decoded.functions.length) {
          return this._trap('r01-t-invalid-handle');
        }
        const callArgs = [];
        for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + i]);
        this._pushFrame(calleeIdx, callArgs, ins.dst);
        return { status: 'ok' };
      }
      case 'make_closure': {
        const id = this.heap.nextClosureId++;
        const envObjId = ins.a === 0xffff ? null : (regs[ins.a].tag === 'ref' ? regs[ins.a].val : null);
        this.heap.closures.set(id, { fnIdx: ins.imm32, envObjId });
        regs[ins.dst] = tvClosure(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'call_indirect': {
        const clTv = regs[ins.a];
        if (clTv.tag !== 'closure') return this._trap('r01-t-invalid-handle');
        const cl = this.heap.closures.get(clTv.val);
        if (!cl || cl.fnIdx < 0 || cl.fnIdx >= this.decoded.functions.length) {
          return this._trap('r01-t-invalid-handle');
        }
        const calleeFn = this.decoded.functions[cl.fnIdx];
        const callArgs = [];
        // Match tsfg-vm.zig line 1708: prepend captured environment object when callee expects env parameter!
        if (calleeFn.paramCount === ins.b + 1) {
          callArgs.push(cl.envObjId !== null && cl.envObjId !== undefined ? tvRef(cl.envObjId) : tvNull());
        }
        for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + 1 + i]);
        this._pushFrame(cl.fnIdx, callArgs, ins.dst);
        return { status: 'ok' };
      }
      // Lexical Closure Environments (v3)
      case 'env_new': {
        const id = this.heap.nextObjId++;
        const parentEnvId = ins.b === 0xffff ? null : (regs[ins.b].tag === 'ref' ? regs[ins.b].val : null);
        const fields = new Map();
        for (let s = 0; s < ins.a; s++) fields.set(s, tvUndef());
        this.heap.objects.set(id, { typeId: 0, fields, parentEnvId, initialized: true });
        regs[ins.dst] = tvRef(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'env_get': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        let envObj = this.heap.objects.get(regs[ins.a].val);
        for (let d = 0; d < ins.b && envObj; d++) {
          envObj = envObj.parentEnvId !== null ? this.heap.objects.get(envObj.parentEnvId) : null;
        }
        if (!envObj) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = envObj.fields.get(ins.imm32) ?? tvUndef();
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'env_set': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        let envObj = this.heap.objects.get(regs[ins.a].val);
        for (let d = 0; d < ins.b && envObj; d++) {
          envObj = envObj.parentEnvId !== null ? this.heap.objects.get(envObj.parentEnvId) : null;
        }
        if (!envObj) return this._trap('r01-t-invalid-handle');
        envObj.fields.set(ins.imm32, regs[ins.dst]);
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Globals
      case 'global_get': {
        const slot = ins.imm32;
        if (slot < 0 || slot >= this.globals.length || !this.globalInit[slot]) {
          return this._trap('r01-e-reference');
        }
        regs[ins.dst] = this.globals[slot];
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'global_set':
        this.globals[ins.imm32] = regs[ins.a];
        this.globalInit[ins.imm32] = true;
        frame.pc += 1;
        return { status: 'ok' };
      // Managed Objects
      case 'new_obj':
      case 'new_obj_dyn': {
        const id = this.heap.nextObjId++;
        const typeId = op === 'new_obj' ? ins.imm32 : asI32(regs[ins.imm32]);
        this.heap.objects.set(id, { typeId, fields: new Map(), parentEnvId: null, initialized: true });
        regs[ins.dst] = tvRef(id);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'clone_obj': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        const src = this.heap.objects.get(regs[ins.a].val);
        if (!src) return this._trap('r01-t-invalid-handle');
        const id = this.heap.nextObjId++;
        this.heap.objects.set(id, {
          typeId: src.typeId,
          fields: new Map(src.fields),
          parentEnvId: src.parentEnvId ?? null,
          initialized: src.initialized,
        });
        regs[ins.dst] = tvRef(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'field_get': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        const obj = this.heap.objects.get(regs[ins.a].val);
        if (!obj) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = obj.fields.get(ins.b) ?? tvUndef();
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'field_set': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        const obj = this.heap.objects.get(regs[ins.a].val);
        if (!obj) return this._trap('r01-t-invalid-handle');
        obj.fields.set(ins.b, regs[ins.dst]);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'get_type_id': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-invalid-handle');
        const obj = this.heap.objects.get(regs[ins.a].val);
        if (!obj) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvI32(obj.typeId);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'check_init': {
        if (regs[ins.a].tag !== 'ref') return this._trap('r01-t-tdz');
        const obj = this.heap.objects.get(regs[ins.a].val);
        if (!obj || !obj.initialized) return this._trap('r01-t-tdz');
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Dense Arrays & Spans
      case 'array_new': {
        const id = this.heap.nextArrId++;
        const items = [];
        for (let i = 0; i < ins.b; i++) items.push(regs[ins.a + i]);
        this.heap.arrays.set(id, { items, activeReaders: 0, activeWriters: 0 });
        regs[ins.dst] = tvArray(id);
        this._recordDstVarBinding(frame, ins.dst, ins.span);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_len': {
        const rv = regs[ins.a];
        if (rv.tag === 'array') {
          const arr = this.heap.arrays.get(rv.val);
          if (!arr) return this._trap('r01-t-invalid-handle');
          regs[ins.dst] = tvU32(arr.items.length);
        } else if (rv.tag === 'span') {
          const sp = this.heap.spans.get(rv.val);
          if (!sp) return this._trap('r01-t-invalid-handle');
          if (!sp.live) return this._trap('r01-t-span-expired');
          regs[ins.dst] = tvU32(sp.len);
        } else {
          return this._trap('r01-t-invalid-handle');
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_get': {
        const rv = regs[ins.a];
        const idx = asI32(regs[ins.b]);
        if (idx < 0) return this._trap('r01-t-bounds');
        if (rv.tag === 'array') {
          const arr = this.heap.arrays.get(rv.val);
          if (!arr) return this._trap('r01-t-invalid-handle');
          if (idx >= arr.items.length) return this._trap('r01-t-bounds');
          regs[ins.dst] = arr.items[idx];
        } else if (rv.tag === 'span') {
          const sp = this.heap.spans.get(rv.val);
          if (!sp) return this._trap('r01-t-invalid-handle');
          if (!sp.live) return this._trap('r01-t-span-expired');
          const arr = this.heap.arrays.get(sp.arrayId);
          if (!arr || idx >= sp.len) return this._trap('r01-t-bounds');
          regs[ins.dst] = arr.items[sp.start + idx];
        } else {
          return this._trap('r01-t-invalid-handle');
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_set': {
        const recv = regs[ins.a];
        if (recv.tag === 'span') return this._trap('r01-t-span-readonly');
        if (recv.tag !== 'array') return this._trap('r01-t-invalid-handle');
        const arr = this.heap.arrays.get(recv.val);
        if (!arr) return this._trap('r01-t-invalid-handle');
        const idx = asI32(regs[ins.b]);
        if (idx < 0 || idx > arr.items.length) return this._trap('r01-t-bounds');
        if (idx === arr.items.length) {
          if (arr.activeReaders > 0 || arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
          arr.items.push(regs[ins.dst]);
        } else {
          arr.items[idx] = regs[ins.dst];
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_resize': {
        const recv = regs[ins.a];
        if (recv.tag !== 'array') return this._trap('r01-t-invalid-handle');
        const arr = this.heap.arrays.get(recv.val);
        if (!arr) return this._trap('r01-t-invalid-handle');
        if (arr.activeReaders > 0 || arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
        const newLen = asI32(regs[ins.b]);
        if (newLen < 0) return this._trap('r01-t-bounds');
        if (newLen > arr.items.length && ins.dst === 0xffff) return this._trap('r01-t-bounds');
        const fill = ins.dst === 0xffff ? tvUndef() : regs[ins.dst];
        while (arr.items.length < newLen) arr.items.push(fill);
        if (arr.items.length > newLen) arr.items.length = newLen;
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_push': {
        if (regs[ins.a].tag !== 'array') return this._trap('r01-t-invalid-handle');
        const arr = this.heap.arrays.get(regs[ins.a].val);
        if (!arr) return this._trap('r01-t-invalid-handle');
        if (arr.activeReaders > 0 || arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
        arr.items.push(regs[ins.b]);
        regs[ins.dst] = tvU32(arr.items.length);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'array_pop': {
        if (regs[ins.a].tag !== 'array') return this._trap('r01-t-invalid-handle');
        const arr = this.heap.arrays.get(regs[ins.a].val);
        if (!arr) return this._trap('r01-t-invalid-handle');
        if (arr.activeReaders > 0 || arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
        if (arr.items.length === 0) return this._trap('r01-t-bounds');
        regs[ins.dst] = arr.items.pop();
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'span_new':
      case 'span_mut_new': {
        if (regs[ins.a].tag !== 'array') return this._trap('r01-t-invalid-handle');
        const arr = this.heap.arrays.get(regs[ins.a].val);
        const start = asI32(regs[ins.b]);
        const len = asI32(regs[ins.imm32]);
        if (!arr || start < 0 || len < 0 || start + len > arr.items.length) return this._trap('r01-t-bounds');
        const isMut = op === 'span_mut_new';
        if (isMut) {
          if (arr.activeReaders > 0 || arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
          arr.activeWriters += 1;
        } else {
          if (arr.activeWriters > 0) return this._trap('r01-t-borrow-conflict');
          arr.activeReaders += 1;
        }
        const id = this.heap.nextSpanId++;
        this.heap.spans.set(id, { arrayId: regs[ins.a].val, start, len, live: true, mutable: isMut });
        regs[ins.dst] = tvSpan(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'span_set': {
        if (regs[ins.a].tag !== 'span') return this._trap('r01-t-invalid-handle');
        const sp = this.heap.spans.get(regs[ins.a].val);
        if (!sp) return this._trap('r01-t-invalid-handle');
        if (!sp.live) return this._trap('r01-t-span-expired');
        if (!sp.mutable) return this._trap('r01-t-span-readonly');
        const idx = asI32(regs[ins.b]);
        const arr = this.heap.arrays.get(sp.arrayId);
        if (!arr || idx < 0 || idx >= sp.len) return this._trap('r01-t-bounds');
        arr.items[sp.start + idx] = regs[ins.dst];
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'span_release': {
        const sp = regs[ins.a].tag === 'span' ? this.heap.spans.get(regs[ins.a].val) : null;
        if (sp && sp.live) {
          sp.live = false;
          const arr = this.heap.arrays.get(sp.arrayId);
          if (arr) {
            if (sp.mutable && arr.activeWriters > 0) arr.activeWriters -= 1;
            else if (!sp.mutable && arr.activeReaders > 0) arr.activeReaders -= 1;
          }
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Map & Set (v3)
      case 'map_new': {
        const id = this.heap.nextMapId++;
        this.heap.maps.set(id, new Map());
        regs[ins.dst] = tvMap(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'map_get': {
        const m = regs[ins.a].tag === 'map' ? this.heap.maps.get(regs[ins.a].val) : null;
        if (!m) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = m.get(mapKeyFor(regs[ins.b])) ?? tvUndef();
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'map_set': {
        const m = regs[ins.a].tag === 'map' ? this.heap.maps.get(regs[ins.a].val) : null;
        if (!m) return this._trap('r01-t-invalid-handle');
        m.set(mapKeyFor(regs[ins.b]), regs[ins.dst]);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'map_has': {
        const m = regs[ins.a].tag === 'map' ? this.heap.maps.get(regs[ins.a].val) : null;
        if (!m) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvBool(m.has(mapKeyFor(regs[ins.b])));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'map_delete': {
        const m = regs[ins.a].tag === 'map' ? this.heap.maps.get(regs[ins.a].val) : null;
        if (!m) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvBool(m.delete(mapKeyFor(regs[ins.b])));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'map_size': {
        const m = regs[ins.a].tag === 'map' ? this.heap.maps.get(regs[ins.a].val) : null;
        if (!m) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvU32(m.size);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'set_new': {
        const id = this.heap.nextSetId++;
        this.heap.sets.set(id, new Set());
        regs[ins.dst] = tvSet(id);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'set_add': {
        const s = regs[ins.a].tag === 'set' ? this.heap.sets.get(regs[ins.a].val) : null;
        if (!s) return this._trap('r01-t-invalid-handle');
        s.add(mapKeyFor(regs[ins.b]));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'set_has': {
        const s = regs[ins.a].tag === 'set' ? this.heap.sets.get(regs[ins.a].val) : null;
        if (!s) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvBool(s.has(mapKeyFor(regs[ins.b])));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'set_delete': {
        const s = regs[ins.a].tag === 'set' ? this.heap.sets.get(regs[ins.a].val) : null;
        if (!s) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvBool(s.delete(mapKeyFor(regs[ins.b])));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'set_size': {
        const s = regs[ins.a].tag === 'set' ? this.heap.sets.get(regs[ins.a].val) : null;
        if (!s) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvU32(s.size);
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Strings
      case 'str_len': {
        if (regs[ins.a].tag !== 'string') return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvI32(regs[ins.a].val.length);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_concat': {
        if (regs[ins.a].tag !== 'string' || regs[ins.b].tag !== 'string') return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvStr(regs[ins.a].val + regs[ins.b].val);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_slice': {
        if (regs[ins.a].tag !== 'string') return this._trap('r01-t-invalid-handle');
        const s = regs[ins.a].val;
        const len = s.length;
        let st = asI32(regs[ins.b]);
        let en = asI32(regs[ins.imm32]);
        if (st < 0) st = Math.max(len + st, 0);
        if (st > len) st = len;
        if (en < 0) en = Math.max(len + en, 0);
        if (en > len) en = len;
        if (en < st) en = st;
        regs[ins.dst] = tvStr(s.slice(st, en));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_char_code_at': {
        if (regs[ins.a].tag !== 'string') return this._trap('r01-t-invalid-handle');
        const s = regs[ins.a].val;
        const idx = asI32(regs[ins.b]);
        if (idx < 0 || idx >= s.length) return this._trap('r01-t-bounds');
        regs[ins.dst] = tvI32(s.charCodeAt(idx));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_view': {
        if (regs[ins.a].tag !== 'string') return this._trap('r01-t-invalid-handle');
        if (hasLoneSurrogate(regs[ins.a].val)) return this._trap('r01-t-invalid-utf8');
        regs[ins.dst] = regs[ins.a];
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_to_string': {
        const v = regs[ins.a];
        if (v.tag === 'string') regs[ins.dst] = v;
        else if (v.tag === 'undefined') regs[ins.dst] = tvStr('undefined');
        else if (v.tag === 'null') regs[ins.dst] = tvStr('null');
        else regs[ins.dst] = tvStr(String(v.val));
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Runtime type queries & ECS column access (v3)
      case 'typeof_op': {
        const t = regs[ins.a].tag;
        let res = 'object';
        if (t === 'undefined') res = 'undefined';
        else if (t === 'bool') res = 'boolean';
        else if (t === 'i32' || t === 'u32' || t === 'f32' || t === 'f64') res = 'number';
        else if (t === 'i64' || t === 'u64') res = 'bigint';
        else if (t === 'string') res = 'string';
        else if (t === 'closure') res = 'function';
        regs[ins.dst] = tvStr(res);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'instanceof_op': {
        if (regs[ins.a].tag !== 'ref') {
          regs[ins.dst] = tvBool(false);
        } else {
          const obj = this.heap.objects.get(regs[ins.a].val);
          regs[ins.dst] = tvBool(Boolean(obj && obj.typeId === ins.imm32));
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'ecs_col_get': {
        const ctxTv = regs[ins.a];
        const row = asI32(regs[ins.b]);
        const key = `${ins.imm32}:${row}`;
        if (ctxTv.tag === 'ref') {
          const obj = this.heap.objects.get(ctxTv.val);
          if (!obj) return this._trap('r01-t-invalid-handle');
          regs[ins.dst] = obj.fields.get(key) ?? tvUndef();
        } else if (ctxTv.tag === 'array') {
          const arr = this.heap.arrays.get(ctxTv.val);
          if (!arr || row < 0 || row >= arr.items.length) return this._trap('r01-t-bounds');
          regs[ins.dst] = arr.items[row];
        } else {
          return this._trap('r01-t-invalid-handle');
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'ecs_col_set': {
        const ctxTv = regs[ins.a];
        const row = asI32(regs[ins.b]);
        const key = `${ins.imm32}:${row}`;
        if (ctxTv.tag === 'ref') {
          const obj = this.heap.objects.get(ctxTv.val);
          if (!obj) return this._trap('r01-t-invalid-handle');
          obj.fields.set(key, regs[ins.dst]);
        } else if (ctxTv.tag === 'array') {
          const arr = this.heap.arrays.get(ctxTv.val);
          if (!arr || row < 0 || row >= arr.items.length) return this._trap('r01-t-bounds');
          arr.items[row] = regs[ins.dst];
        } else {
          return this._trap('r01-t-invalid-handle');
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_to_case': {
        const tv = regs[ins.a];
        if (!tv || tv.tag !== 'str') return this._trap('r01-t-invalid-handle');
        const s = String(tv.val ?? '');
        regs[ins.dst] = { tag: 'str', val: ins.imm32 !== 0 ? s.toUpperCase() : s.toLowerCase() };
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'console_log': {
        const tv = regs[ins.a];
        const line = tv && tv.tag === 'str' ? String(tv.val ?? '') : String(tv?.val ?? '');
        if (ins.imm32 === 0) process.stdout.write(line + '\n');
        else process.stderr.write(line + '\n');
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_view_len': {
        const tv = regs[ins.a];
        if (!tv || (tv.tag !== 'string' && tv.tag !== 'str')) return this._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvU32(Buffer.byteLength(String(tv.val ?? ''), 'utf8'));
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'str_view_byte_at': {
        const tv = regs[ins.a];
        if (!tv || (tv.tag !== 'string' && tv.tag !== 'str')) return this._trap('r01-t-invalid-handle');
        const buf = Buffer.from(String(tv.val ?? ''), 'utf8');
        const idx = asI32(regs[ins.b]);
        if (idx < 0 || idx >= buf.length) return this._trap('r01-t-bounds');
        regs[ins.dst] = tvU32(buf[idx]);
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'collection_entries': {
        const tv = regs[ins.a];
        if (ins.imm32 === 1) {
          if (!tv || tv.tag !== 'set') return this._trap('r01-t-invalid-handle');
          const setObj = this.heap.sets.get(tv.val);
          if (!setObj) return this._trap('r01-t-invalid-handle');
          const id = this.heap.nextArrId++;
          this.heap.arrays.set(id, { elems: [...setObj.values()], activeBorrows: 0 });
          regs[ins.dst] = tvArray(id);
        } else {
          if (!tv || tv.tag !== 'map') return this._trap('r01-t-invalid-handle');
          const mapObj = this.heap.maps.get(tv.val);
          if (!mapObj) return this._trap('r01-t-invalid-handle');
          const elems = [];
          for (const entry of mapObj.values()) {
            const pairId = this.heap.nextArrId++;
            this.heap.arrays.set(pairId, { elems: [entry.key, entry.val], activeBorrows: 0 });
            elems.push(tvArray(pairId));
          }
          const id = this.heap.nextArrId++;
          this.heap.arrays.set(id, { elems, activeBorrows: 0 });
          regs[ins.dst] = tvArray(id);
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      case 'f16_round': {
        const v = asNum(regs[ins.a]);
        const f16a = typeof Float16Array !== 'undefined' ? new Float16Array(1) : null;
        if (f16a) {
          if (ins.imm32 === 1) {
            f16a[0] = v;
            regs[ins.dst] = tvU32(new Uint16Array(f16a.buffer)[0]);
          } else if (ins.imm32 === 2) {
            new Uint16Array(f16a.buffer)[0] = asU32(regs[ins.a]) & 0xffff;
            regs[ins.dst] = tvF32(f16a[0]);
          } else {
            f16a[0] = v;
            regs[ins.dst] = tvF32(f16a[0]);
          }
        } else {
          regs[ins.dst] = tvF32(v);
        }
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Host capability call
      case 'host_call': {
        if (this.fuelRemaining === 0) return this._trap('r01-t-fuel');
        this.fuelRemaining -= 1;
        this.fuelConsumed += 1;
        const capId = ins.imm32 >>> 0;
        const handler = this.hostCapabilities.get(capId);
        if (typeof handler !== 'function') return this._trap('r05-capability-denied');
        const rv = handler(asI32(regs[ins.a]), asI32(regs[ins.b]));
        regs[ins.dst] = tvI32(Number(rv) | 0);
        frame.pc += 1;
        return { status: 'ok' };
      }
      // Exceptions
      case 'throw_exc':
        return this._raiseException(regs[ins.a]);
      case 'catch_take':
        regs[ins.dst] = this.excVal;
        this.excActive = false;
        this.excVal = tvUndef();
        frame.pc += 1;
        return { status: 'ok' };
      case 'unreachable_trap':
        return this._trap('r01-t-invalid-handle');
      default:
        return this._trap(`r05-unimplemented-opcode:${op}`);
    }
  }

  _runInitFunctions() {
    const initIndices = this.compiled.initFnIndices?.length > 0
      ? this.compiled.initFnIndices.filter((i) => i !== this.entryFnIdx)
      : this.compiled.initFnIndex !== null && this.compiled.initFnIndex !== undefined && this.compiled.initFnIndex !== this.entryFnIdx
        ? [this.compiled.initFnIndex]
        : [];
    for (const initIdx of initIndices) {
      this._pushFrame(initIdx, [], null);
      while (this.callStack.length > 0) {
        const st = this.stepInstruction();
        if (st.status === 'trapped' || st.status === 'exception') {
          return st;
        }
        if (st.status !== 'ok') break;
      }
    }
    this.state = 'ready';
    return { status: 'ok' };
  }

  /** Start live execution: runs module initializers, enters `entry`, stops on entry or first breakpoint. */
  start({ stopOnEntry = false } = {}) {
    const initRes = this._runInitFunctions();
    if (initRes.status === 'trapped' || initRes.status === 'exception') {
      return {
        stopped: false,
        reason: initRes.status,
        returnValue: initRes.status === 'exception' ? this.excVal : this.returnValue,
        trapCode: this.trapCode,
      };
    }
    this._pushFrame(this.entryFnIdx, this.entryArgs, null);
    this.state = 'paused';
    // Step past entry `fuel` instruction so PC sits on the first real statement of `entry`
    const f0 = this._currentFrame();
    if (f0 && this.decoded.functions[f0.fnIdx].instructions[f0.pc]?.op === 'fuel') {
      const fst = this.stepInstruction();
      if (fst.status !== 'ok') {
        return { stopped: false, reason: fst.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
    }
    if (stopOnEntry) {
      return this._pauseResult('entry');
    }
    const cur = this._currentFrame();
    const line = this._frameLineCol(cur).line;
    if (cur && this._isBreakpointLine(line, cur.sourceFile)) {
      return this._pauseResult('breakpoint');
    }
    return this.continueRun();
  }

  _pauseResult(reason) {
    this.state = 'paused';
    this.stepHistoryCount += 1;
    const top = this._currentFrame();
    const lc = this._frameLineCol(top);
    return {
      stopped: true,
      reason,
      line: lc.line,
      column: lc.col,
      pc: top?.pc ?? 0,
      functionName: top?.functionName ?? this.entry,
      depth: this.callStack.length,
    };
  }

  /** Continue live VM execution forward until hitting a dynamic breakpoint or termination. */
  continueRun() {
    if (this.state === 'terminated' || this.state === 'trapped' || this.state === 'exception') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;
    let leftStartLine = false;
    let lastLine = startLine;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curLine = this._frameLineCol(cur).line;
      if (curLine !== startLine || cur.frameId !== startFrame?.frameId) {
        leftStartLine = true;
      }
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;
      if (leftStartLine && enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `next` (step over): execute to the next source line in the current frame (or return to caller). */
  stepOver() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;
    let lastLine = startLine;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curLine = this._frameLineCol(cur).line;
      const curDepth = this.callStack.length;
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;

      if (curDepth < startDepth) {
        return this._pauseResult('step');
      }
      if (curDepth === startDepth && curLine !== startLine) {
        return this._pauseResult('step');
      }
      if (curDepth > startDepth && enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `stepIn`: enter any callee frame on the current statement, or advance to next source line. */
  stepIn() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curDepth = this.callStack.length;
      if (curDepth > startDepth) {
        // Advance past callee's entry `fuel` op so we land on the first real line inside the callee
        if (this.decoded.functions[cur.fnIdx].instructions[cur.pc]?.op === 'fuel') {
          this.stepInstruction();
        }
        return this._pauseResult('step');
      }
      const curLine = this._frameLineCol(cur).line;
      if (curDepth < startDepth || curLine !== startLine) {
        return this._pauseResult('step');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `stepOut`: execute until returning from the current frame back to its caller (or hitting a breakpoint). */
  stepOut() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    let lastLine = this._frameLineCol(startFrame).line;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      if (this.callStack.length < startDepth) {
        return this._pauseResult('step');
      }
      const curLine = this._frameLineCol(cur).line;
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;
      if (enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Return full live multi-frame stack trace (innermost frame first, id=1..N). */
  getStackTrace() {
    if (this.state !== 'paused') return [];
    const frames = [];
    for (let i = this.callStack.length - 1; i >= 0; i--) {
      const f = this.callStack[i];
      const lc = this._frameLineCol(f);
      frames.push({
        id: this.callStack.length - i,
        name: f.functionName,
        source: { name: f.sourceFile, path: f.sourceFile },
        line: lc.line,
        column: lc.col,
        pc: f.pc,
        fnIdx: f.fnIdx,
      });
    }
    return frames;
  }

  _frameByStackId(frameId) {
    if (this.callStack.length === 0) return null;
    const id = Number(frameId) || 1;
    const idx = this.callStack.length - id;
    if (idx < 0 || idx >= this.callStack.length) return this._currentFrame();
    return this.callStack[idx];
  }

  getScopes(frameId = 1) {
    const id = Number(frameId) || 1;
    return [
      { name: 'Locals', variablesReference: id * 10 + 1, expensive: false },
      { name: 'Registers', variablesReference: id * 10 + 2, expensive: false },
      { name: 'Globals', variablesReference: id * 10 + 3, expensive: false },
      { name: 'VM State', variablesReference: id * 10 + 4, expensive: false },
    ];
  }

  getVariables(variablesReference) {
    const ref = Number(variablesReference) || 0;
    if (ref >= 20000) {
      const arr = this.heap.arrays.get(ref - 20000);
      if (!arr) return [];
      return arr.items.map((item, idx) => {
        const fmt = formatTypedVal(item, this.heap);
        return { name: String(idx), value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
      });
    }
    if (ref >= 10000) {
      const obj = this.heap.objects.get(ref - 10000);
      if (!obj) return [];
      return [...obj.fields.entries()]
        .sort((a, b) => a[0] - b[0])
        .map(([fidx, val]) => {
          const fmt = formatTypedVal(val, this.heap);
          return { name: `field_${fidx}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
        });
    }

    const scopeKind = ref % 10;
    const frameId = Math.floor(ref / 10) || 1;
    const frame = this._frameByStackId(frameId);
    if (!frame) return [];

    if (scopeKind === 1) {
      // Locals: named parameters + discovered local variables + live registers
      const vars = [];
      const emittedRegs = new Set();
      for (const [vname, ridx] of frame.localVarBindings.entries()) {
        emittedRegs.add(ridx);
        const fmt = formatTypedVal(frame.regs[ridx], this.heap);
        vars.push({ name: vname, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef });
      }
      for (let r = 0; r < frame.regs.length; r++) {
        if (emittedRegs.has(r) || frame.regs[r].tag === 'undefined') continue;
        const fmt = formatTypedVal(frame.regs[r], this.heap);
        vars.push({ name: `r${r}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef });
      }
      return vars;
    }

    if (scopeKind === 2) {
      return frame.regs
        .map((tv, idx) => ({ idx, fmt: formatTypedVal(tv, this.heap), tag: tv.tag }))
        .filter((x) => x.tag !== 'undefined')
        .map((x) => ({ name: `r${x.idx}`, value: x.fmt.value, type: x.fmt.type, variablesReference: x.fmt.varRef }));
    }

    if (scopeKind === 3) {
      return this.globals.map((gv, idx) => {
        const fmt = formatTypedVal(gv, this.heap);
        return { name: `global_${idx}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
      });
    }

    if (scopeKind === 4) {
      const fn = this.decoded.functions[frame.fnIdx];
      const ins = fn.instructions[frame.pc];
      return [
        { name: 'pc', value: String(frame.pc), type: 'u32', variablesReference: 0 },
        { name: 'opcode', value: ins ? ins.op : 'end', type: 'string', variablesReference: 0 },
        { name: 'depth', value: String(this.callStack.length), type: 'u32', variablesReference: 0 },
        { name: 'fuelConsumed', value: String(this.fuelConsumed), type: 'u64', variablesReference: 0 },
        { name: 'instructionsExecuted', value: String(this.instructionsExecuted), type: 'u64', variablesReference: 0 },
        { name: 'tier', value: 'bytecode', type: 'string', variablesReference: 0 },
      ];
    }

    return [];
  }

  /**
   * Safe live expression evaluator against the selected paused frame (ZERO JS `eval`!).
   * Supports named locals/params, register names (`r0`, `r1`), globals (`global_0`),
   * numeric/bool/string literals, member field access (`obj.0` / `obj.field_0`),
   * array indexing (`arr[0]`), unary (`-`, `!`), and binary operators (`+`, `-`, `*`, `/`, `%`,
   * `===`, `!==`, `<`, `<=`, `>`, `>=`, `&&`, `||`) + parentheses.
   */
  evaluate(expression, frameId = 1) {
    const frame = this._frameByStackId(frameId);
    if (!frame) throw new TypeError('tsfg-dap-eval: no active paused frame');
    const exprText = String(expression ?? '').trim();
    if (!exprText) throw new TypeError('tsfg-dap-eval: empty expression');

    const tokens = [];
    let i = 0;
    while (i < exprText.length) {
      if (/\s/.test(exprText[i])) { i += 1; continue; }
      if (exprText[i] === '"' || exprText[i] === "'") {
        const quote = exprText[i++];
        let out = '';
        let closed = false;
        while (i < exprText.length) {
          const ch = exprText[i++];
          if (ch === '\\') {
            if (i >= exprText.length) throw new TypeError('tsfg-dap-eval: unterminated string escape');
            const esc = exprText[i++];
            if (esc === 'n') out += '\n';
            else if (esc === 'r') out += '\r';
            else if (esc === 't') out += '\t';
            else if (esc === '\\') out += '\\';
            else if (esc === '"') out += '"';
            else if (esc === "'") out += "'";
            else out += esc;
          } else if (ch === quote) {
            closed = true;
            break;
          } else {
            out += ch;
          }
        }
        if (!closed) throw new TypeError('tsfg-dap-eval: unterminated string literal');
        tokens.push({ k: 'str', v: out });
        continue;
      }
      const three = exprText.slice(i, i + 3);
      if (three === '===' || three === '!==') { tokens.push({ k: 'op', v: three }); i += 3; continue; }
      const two = exprText.slice(i, i + 2);
      if (['<=', '>=', '&&', '||'].includes(two)) { tokens.push({ k: 'op', v: two }); i += 2; continue; }
      if ('+-*/%<>!()[].'.includes(exprText[i])) { tokens.push({ k: exprText[i], v: exprText[i] }); i += 1; continue; }
      const numM = exprText.slice(i).match(/^\d+(?:\.\d+)?n?/);
      if (numM) { tokens.push({ k: 'num', v: numM[0] }); i += numM[0].length; continue; }
      const idM = exprText.slice(i).match(/^[A-Za-z_]\w*/);
      if (idM) { tokens.push({ k: 'id', v: idM[0] }); i += idM[0].length; continue; }
      throw new TypeError(`tsfg-dap-eval: unexpected token '${exprText[i]}'`);
    }

    let pos = 0;
    const peek = () => tokens[pos];
    const resolveIdent = (name) => {
      if (name === 'true') return tvBool(true);
      if (name === 'false') return tvBool(false);
      if (name === 'null') return tvNull();
      if (name === 'undefined') return tvUndef();
      if (frame.localVarBindings.has(name)) {
        return frame.regs[frame.localVarBindings.get(name)];
      }
      const regM = name.match(/^r(\d+)$/);
      if (regM) {
        const idx = Number(regM[1]);
        if (idx >= 0 && idx < frame.regs.length) return frame.regs[idx];
      }
      const gM = name.match(/^global_(\d+)$/);
      if (gM) {
        const idx = Number(gM[1]);
        if (idx >= 0 && idx < this.globals.length) return this.globals[idx];
      }
      throw new TypeError(`tsfg-dap-eval: unknown identifier '${name}' in frame '${frame.functionName}'`);
    };

    const parsePrimary = () => {
      const tk = peek();
      if (!tk) throw new TypeError('tsfg-dap-eval: unexpected end of expression');
      if (tk.k === '(') {
        pos += 1;
        const inner = parseLogicalOr();
        if (peek()?.k !== ')') throw new TypeError('tsfg-dap-eval: missing closing )');
        pos += 1;
        return inner;
      }
      if (tk.k === 'str') {
        pos += 1;
        /** @type {{ tag: string, val: any }} */
        let cur = tvStr(tk.v);
        if (peek()?.k === '.' && tokens[pos + 1]?.v === 'length') {
          pos += 2;
          cur = tvI32(tk.v.length);
        }
        return cur;
      }
      if (tk.k === 'num') {
        pos += 1;
        if (tk.v.endsWith('n')) return tvI64(BigInt(tk.v.slice(0, -1)));
        return tk.v.includes('.') ? tvF64(Number(tk.v)) : tvI32(Number.parseInt(tk.v, 10));
      }
      if (tk.k === 'id') {
        pos += 1;
        let cur = resolveIdent(tk.v);
        while (peek()?.k === '.' || peek()?.k === '[') {
          if (peek().k === '.') {
            pos += 1;
            const fieldTk = peek();
            if (!fieldTk) throw new TypeError('tsfg-dap-eval: expected field after .');
            pos += 1;
            if (cur.tag === 'ref') {
              const obj = this.heap.objects.get(cur.val);
              const fIdx = fieldTk.v.startsWith('field_') ? Number(fieldTk.v.slice(6)) : Number(fieldTk.v);
              cur = obj?.fields.get(fIdx) ?? tvUndef();
            } else if (cur.tag === 'array' && fieldTk.v === 'length') {
              cur = tvI32(this.heap.arrays.get(cur.val)?.items.length ?? 0);
            } else if (cur.tag === 'string' && fieldTk.v === 'length') {
              cur = tvI32(cur.val.length);
            } else {
              throw new TypeError(`tsfg-dap-eval: cannot read property '${fieldTk.v}'`);
            }
          } else {
            pos += 1;
            const idxTv = parseLogicalOr();
            if (peek()?.k !== ']') throw new TypeError('tsfg-dap-eval: missing ]');
            pos += 1;
            const arr = cur.tag === 'array' ? this.heap.arrays.get(cur.val) : null;
            if (!arr) throw new TypeError('tsfg-dap-eval: target is not an array');
            cur = arr.items[asI32(idxTv)] ?? tvUndef();
          }
        }
        return cur;
      }
      throw new TypeError(`tsfg-dap-eval: unexpected token '${tk.v}'`);
    };

    const parseUnary = () => {
      if (peek()?.k === '-') {
        pos += 1;
        const v = parseUnary();
        if (v.tag === 'i64') return tvI64(-asI64(v));
        return v.tag === 'i32' ? tvI32((-v.val) | 0) : tvF64(-asNum(v));
      }
      if (peek()?.k === '!') {
        pos += 1;
        return tvBool(!parseUnary().val);
      }
      return parsePrimary();
    };

    const isFloatTag = (t) => t === 'f32' || t === 'f64';

    const parseMul = () => {
      let left = parseUnary();
      while (peek()?.k === '*' || peek()?.k === '/' || peek()?.k === '%') {
        const op = tokens[pos++].k;
        const right = parseUnary();
        const hasFloat = isFloatTag(left.tag) || isFloatTag(right.tag);
        if (!hasFloat && (left.tag === 'u64' || right.tag === 'u64')) {
          const la = asU64(left);
          const rb = asU64(right);
          if (op === '*') left = tvU64(la * rb);
          else {
            if (rb === 0n) throw new TypeError('tsfg-dap-eval: Division by zero');
            left = op === '/' ? tvU64(la / rb) : tvU64(la % rb);
          }
        } else if (!hasFloat && (left.tag === 'i64' || right.tag === 'i64')) {
          const la = asI64(left);
          const rb = asI64(right);
          if (op === '*') left = tvI64(la * rb);
          else if (op === '/') {
            if (rb === 0n) throw new TypeError('tsfg-dap-eval: Division by zero');
            left = tvI64(la === I64_MIN && rb === -1n ? I64_MIN : la / rb);
          } else {
            if (rb === 0n) throw new TypeError('tsfg-dap-eval: Division by zero');
            left = tvI64(la === I64_MIN && rb === -1n ? 0n : la % rb);
          }
        } else if (!hasFloat && (left.tag === 'u32' || right.tag === 'u32')) {
          const lu = asU32(left);
          const ru = asU32(right);
          if (op === '*') left = tvU32(Math.imul(lu, ru) >>> 0);
          else {
            if (ru === 0) throw new TypeError('tsfg-dap-eval: Division by zero');
            left = op === '/' ? tvU32(Math.trunc(lu / ru) >>> 0) : tvU32((lu % ru) >>> 0);
          }
        } else {
          const isInt = left.tag === 'i32' && right.tag === 'i32';
          if (op === '*') {
            left = isInt ? tvI32(Math.imul(left.val, right.val)) : tvF64(asNum(left) * asNum(right));
          } else if (op === '/') {
            if (isInt) {
              const li = left.val | 0;
              const ri = right.val | 0;
              if (ri === 0) throw new TypeError('tsfg-dap-eval: Division by zero');
              left = tvI32(li === -2147483648 && ri === -1 ? -2147483648 : Math.trunc(li / ri));
            } else {
              left = tvF64(asNum(left) / asNum(right));
            }
          } else {
            if (isInt) {
              const li = left.val | 0;
              const ri = right.val | 0;
              if (ri === 0) throw new TypeError('tsfg-dap-eval: Division by zero');
              left = tvI32(li === -2147483648 && ri === -1 ? 0 : li % ri);
            } else {
              left = tvF64(asNum(left) % asNum(right));
            }
          }
        }
      }
      return left;
    };

    const parseAdd = () => {
      let left = parseMul();
      while (peek()?.k === '+' || peek()?.k === '-') {
        const op = tokens[pos++].k;
        const right = parseMul();
        const hasFloat = isFloatTag(left.tag) || isFloatTag(right.tag);
        if (op === '+' && (left.tag === 'string' || right.tag === 'string')) {
          left = tvStr(String(left.val ?? '') + String(right.val ?? ''));
        } else if (!hasFloat && (left.tag === 'u64' || right.tag === 'u64')) {
          left = op === '+' ? tvU64(asU64(left) + asU64(right)) : tvU64(asU64(left) - asU64(right));
        } else if (!hasFloat && (left.tag === 'i64' || right.tag === 'i64')) {
          left = op === '+' ? tvI64(asI64(left) + asI64(right)) : tvI64(asI64(left) - asI64(right));
        } else if (!hasFloat && (left.tag === 'u32' || right.tag === 'u32')) {
          left = op === '+'
            ? tvU32((asU32(left) + asU32(right)) >>> 0)
            : tvU32((asU32(left) - asU32(right)) >>> 0);
        } else {
          const isInt = left.tag === 'i32' && right.tag === 'i32';
          left = op === '+'
            ? (isInt ? tvI32((left.val | 0) + (right.val | 0)) : tvF64(asNum(left) + asNum(right)))
            : (isInt ? tvI32((left.val | 0) - (right.val | 0)) : tvF64(asNum(left) - asNum(right)));
        }
      }
      return left;
    };

    const parseRel = () => {
      let left = parseAdd();
      while (peek() && (['<', '>'].includes(peek().k) || ['<=', '>='].includes(peek().v))) {
        const op = tokens[pos++].v;
        const right = parseAdd();
        const hasFloat = isFloatTag(left.tag) || isFloatTag(right.tag);
        if (!hasFloat && (left.tag === 'u64' || right.tag === 'u64')) {
          const la = asU64(left);
          const rb = asU64(right);
          if (op === '<') left = tvBool(la < rb);
          else if (op === '<=') left = tvBool(la <= rb);
          else if (op === '>') left = tvBool(la > rb);
          else left = tvBool(la >= rb);
        } else if (!hasFloat && (left.tag === 'i64' || right.tag === 'i64')) {
          const la = asI64(left);
          const rb = asI64(right);
          if (op === '<') left = tvBool(la < rb);
          else if (op === '<=') left = tvBool(la <= rb);
          else if (op === '>') left = tvBool(la > rb);
          else left = tvBool(la >= rb);
        } else {
          if (op === '<') left = tvBool(asNum(left) < asNum(right));
          else if (op === '<=') left = tvBool(asNum(left) <= asNum(right));
          else if (op === '>') left = tvBool(asNum(left) > asNum(right));
          else left = tvBool(asNum(left) >= asNum(right));
        }
      }
      return left;
    };

    const parseEq = () => {
      let left = parseRel();
      while (peek()?.v === '===' || peek()?.v === '!==') {
        const op = tokens[pos++].v;
        const right = parseRel();
        const eq = left.tag === right.tag && left.val === right.val;
        left = tvBool(op === '===' ? eq : !eq);
      }
      return left;
    };

    const parseLogicalAnd = () => {
      let left = parseEq();
      while (peek()?.v === '&&') {
        pos += 1;
        const right = parseEq();
        left = tvBool(Boolean(left.val) && Boolean(right.val));
      }
      return left;
    };

    const parseLogicalOr = () => {
      let left = parseLogicalAnd();
      while (peek()?.v === '||') {
        pos += 1;
        const right = parseLogicalAnd();
        left = tvBool(Boolean(left.val) || Boolean(right.val));
      }
      return left;
    };

    const tv = parseLogicalOr();
    if (pos < tokens.length) throw new TypeError(`tsfg-dap-eval: unexpected trailing token '${tokens[pos].v}'`);
    const fmt = formatTypedVal(tv, this.heap);
    return { result: fmt.value, type: fmt.type, variablesReference: fmt.varRef, rawValue: tv };
  }
}

/**
 * Unified VM & AOT Source-Mapped Debugger Session.
 * Supports direct callback step tracking, batch `runLiveVmSession`, live interactive
 * `startInteractiveSession` (for DAP `next`/`stepIn`/`stepOut`/`continue`/`evaluate`),
 * and Windows `.pdb` AOT symbol verification.
 */
export class UnifiedDebugSession {
  constructor(sourceMap = new Map()) {
    this.sourceMap = sourceMap;
    this.breakpoints = new Set();
    this.pausedEvents = [];
  }

  setBreakpoint(file, line) {
    this.breakpoints.add(`${file}:${line}`);
  }

  clearBreakpoint(file, line) {
    this.breakpoints.delete(`${file}:${line}`);
  }

  onStep({ tier, functionName, pc, locals, callStack }) {
    const loc = this.sourceMap.get(pc);
    if (!loc) return null;
    const key = `${loc.file}:${loc.line}`;
    if (!this.breakpoints.has(key)) return null;
    const frame = {
      tier,
      functionName,
      file: loc.file,
      line: loc.line,
      pc,
      locals: { ...locals },
      callStack: [...callStack],
    };
    this.pausedEvents.push(frame);
    return frame;
  }

  /**
   * Compile `.ts` into verified `TSFGR05B` bytecode, capture real Win32 QPC trace & reference
   * outcome via `tsfg-vm.exe`, and launch a LIVE interactive stepping session (`InteractiveVmSession`).
   */
  async startInteractiveSession(sourceOrPath, opts = {}) {
    const isFile = Boolean(opts.isFile);
    const file = opts.file ?? (isFile ? sourceOrPath : '/src/main.ts');
    const sourceText = opts.sourceText ?? (isFile ? null : sourceOrPath);
    const entry = opts.entry ?? 'main';

    // Run real Zig VM with --profile-trace to verify bytecode & collect real Win32 QPC Chrome trace!
    const { compiled, result } = await runTsOnR05ZigVm(sourceOrPath, {
      ...opts,
      entry,
      profileTrace: opts.profileTrace ?? true,
    });

    const session = new InteractiveVmSession({
      file,
      sourceText,
      compiled,
      entry,
      args: opts.args ?? [],
      fuel: opts.fuel ?? 100_000,
      vmVerification: result,
    });
    return { compiled, vmResult: result, trace: result.trace ?? null, session };
  }

  async runLiveVmSession(sourceOrPath, opts = {}) {
    const file = opts.file ?? (opts.isFile ? sourceOrPath : '/src/main.ts');
    const sourceText = opts.sourceText ?? (opts.isFile ? null : sourceOrPath);
    /** @type {any} */
    const vmOpts = {
      ...opts,
      profileTrace: opts.profileTrace ?? true,
    };
    if (opts.breakpointLine !== undefined && sourceText) {
      vmOpts.breakpointOffset = lineToOffset(sourceText, opts.breakpointLine);
    } else if (opts.breakpointPc === undefined && opts.breakpointOffset === undefined && !opts.debugStep) {
      vmOpts.breakpointPc = 0;
    }

    const { compiled, result } = await runTsOnR05ZigVm(sourceOrPath, vmOpts);
    const pauses = [];
    for (const p of result.debugPauses ?? []) {
      const lc = sourceText ? offsetToLineCol(sourceText, p.sourceStart ?? 0) : { line: 1, col: 1 };
      const localsObj = {};
      for (const l of p.locals ?? []) {
        localsObj[`r${l.reg}`] = l.i32;
      }
      const frame = {
        tier: 'bytecode',
        functionName: opts.entry ?? 'main',
        file,
        line: lc.line,
        column: lc.col,
        pc: p.pc,
        depth: p.depth,
        locals: localsObj,
        callStack: [opts.entry ?? 'main'],
      };
      this.pausedEvents.push(frame);
      pauses.push(frame);
    }
    return { compiled, result, pauses, trace: result.trace ?? null };
  }

  verifyAotPdb(aotArtifact) {
    const pdb = aotArtifact?.pdbPath;
    if (!pdb || !existsSync(pdb)) {
      return { ok: false, reason: 'missing_pdb' };
    }
    const size = statSync(pdb).size;
    return { ok: size > 0, pdbPath: pdb, pdbBytes: size, targetPath: aotArtifact.outPath };
  }
}

export class TsfgTraceProfiler {
  constructor() {
    this.events = [];
    this.seq = 0;
  }

  record(category, name, durationUs, args = {}, tid = 1) {
    const ts = this.seq * 100;
    this.seq += 1;
    this.events.push({
      cat: category,
      name,
      ph: 'X',
      pid: 1,
      tid,
      ts,
      dur: durationUs,
      args,
    });
  }

  ingestChromeTrace(traceInput) {
    const parsed = typeof traceInput === 'string' ? JSON.parse(traceInput) : traceInput;
    const list = Array.isArray(parsed?.traceEvents) ? parsed.traceEvents : [];
    for (const ev of list) {
      this.events.push(ev);
    }
    return list.length;
  }

  summary() {
    const byCategory = {};
    for (const ev of this.events) {
      byCategory[ev.cat] = (byCategory[ev.cat] ?? 0) + 1;
    }
    return { totalEvents: this.events.length, byCategory };
  }

  toChromeTraceJson() {
    return JSON.stringify({ traceEvents: this.events });
  }
}
