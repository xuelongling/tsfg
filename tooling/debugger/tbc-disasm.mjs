// SPDX-License-Identifier: MIT
// R12 Artifact Inspector (`.tbc` v1/v2/v3, `.tmeta`, `.tsfgabi`), Authoritative R05 Opcode Table,
// and Source Offset <-> Line/Column Mapping Helpers.
import { createHash } from 'node:crypto';
import { validateAbiArtifact } from '../../compiler/abi.mjs';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';

/**
 * Complete authoritative R05 Bytecode Opcode Table matching `runtime/tsfg-bytecode.zig`
 * and `m2-m5-frozen-contracts.md` (v1/v2 opcodes 0-105, v3 opcodes 106-159,
 * internal superinstructions 200-202).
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
  9: 'super_br_if_eq_imm',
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
  160: 'scratch_mark',
  161: 'scratch_rewind',
  162: 'scratch_alloc_span',
  163: 'scratch_alloc_read_span',
  164: 'scratch_span_len',
  165: 'scratch_span_get',
  166: 'scratch_span_set',
  167: 'vec_op',
  168: 'vec_field_get',
  169: 'byte_view_new',
  170: 'byte_view_release',
  171: 'byte_op',
  172: 'call_host',
  173: 'scratch_write',
  174: 'guard_fn_id',
  175: 'guard_shape',
  176: 'macro_arith_i32',
  177: 'macro_arith_f32',
  178: 'macro_arith_f64',
  179: 'macro_vec_math',
  180: 'macro_branch_loop',
  181: 'macro_field_ic',
  182: 'macro_array_span',
  183: 'macro_soa_ecs',
  184: 'ecs_chunk_len',
  185: 'vcol_add_f32',
  186: 'vcol_sub_f32',
  187: 'vcol_mul_f32',
  188: 'vcol_div_f32',
  189: 'vcol_mul_add_f32',
  190: 'vcol_scale_add_f32',
  191: 'vcol_add_i32',
  192: 'vcol_sub_i32',
  193: 'vcol_mul_i32',
  194: 'vcol_div_i32',
  195: 'vcol_add_f64',
  196: 'super_for_inc_imm_backedge',
  198: 'super_arith2',
  // Internal predecoded superinstructions (never serialized on disk)
  200: 'super_add_i32_imm',
  201: 'super_br_if_lt_i32',
  202: 'super_inc_local_i32',
  203: 'super_sub_mul_i32_imm',
  204: 'super_local_arith_mov',
  205: 'super_br_if_cmp_i32',
  206: 'super_fuel_br_if_cmp',
  207: 'super_for_inc_lt_backedge',
  208: 'super_span_get_const',
  209: 'super_span_get_add',
  210: 'super_field_get_ic_arith',
  211: 'super_field_inc_ic',
  212: 'super_ecs_col_get_arith',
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
  16: 'scratch_span',
  17: 'vec2f',
  18: 'vec3f',
  19: 'vec4f',
  20: 'quatf',
  21: 'mat4f',
  22: 'byte_reader',
  23: 'byte_writer',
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
