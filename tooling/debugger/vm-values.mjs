// SPDX-License-Identifier: MIT
// Typed Value Representation, R05 Scalar Conversions, Value Formatting,
// and Safe Live Expression Evaluator for the Interactive Debugger VM.

export function tvUndef() { return { tag: 'undefined', val: undefined }; }
export function tvNull() { return { tag: 'null', val: null }; }
export function tvBool(v) { return { tag: 'bool', val: Boolean(v) }; }
export function tvI32(v) { return { tag: 'i32', val: v | 0 }; }
export function tvU32(v) { return { tag: 'u32', val: v >>> 0 }; }
export function tvI64(v) { return { tag: 'i64', val: BigInt.asIntN(64, BigInt(v)) }; }
export function tvU64(v) { return { tag: 'u64', val: BigInt.asUintN(64, BigInt(v)) }; }
export function tvF32(v) { return { tag: 'f32', val: Math.fround(Number(v)) }; }
export function tvF64(v) { return { tag: 'f64', val: Number(v) }; }
export function tvStr(v) { return { tag: 'string', val: String(v) }; }
export function tvRef(id) { return { tag: 'ref', val: id }; }
export function tvArray(id) { return { tag: 'array', val: id }; }
export function tvSpan(id) { return { tag: 'span', val: id }; }
export function tvClosure(id) { return { tag: 'closure', val: id }; }
export function tvMap(id) { return { tag: 'map', val: id }; }
export function tvSet(id) { return { tag: 'set', val: id }; }

export function parseCliArgToken(tok) {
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

export function asNum(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(tv.val);
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0);
}

export function asI32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(BigInt.asIntN(32, tv.val));
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0) | 0;
}

export function asU32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'i64' || tv.tag === 'u64') return Number(BigInt.asUintN(32, tv.val));
  if (tv.tag === 'bool') return tv.val ? 1 : 0;
  return Number(tv.val ?? 0) >>> 0;
}

export function asI64(tv) {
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

export function asU64(tv) {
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

export function asF32(tv) {
  if (!tv) return 0;
  if (tv.tag === 'f32') return Math.fround(tv.val);
  return Math.fround(asNum(tv));
}

export function mapKeyFor(tv) {
  if (!tv) return 'undefined:';
  return `${tv.tag}:${String(tv.val)}`;
}

export function hasLoneSurrogate(s) {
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

export const I64_MIN = -(1n << 63n);
export const I64_MAX = (1n << 63n) - 1n;
const CONV_SCRATCH_BUF = new ArrayBuffer(8);
const CONV_SCRATCH_DV = new DataView(CONV_SCRATCH_BUF);

/**
 * Exact R05 `conv_scalar` semantics matching `runtime/tsfg-bytecode.zig` (`ConvCode` 0..25)
 * and `runtime/tsfg-vm.zig` (`evalConvScalar`), including `r01-t-narrow` traps on NaN/Inf/OOB/f32-overflow,
 * modular wrapping (`10..17`), and IEEE-754 little-endian bit reinterpretations (`18..25`).
 */
export function evalR05ConvScalar(convCode, src) {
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
    case 10: return { val: tvI32((asI32(src) << 24) >> 24) };
    case 11: return { val: tvI32((asI32(src) << 16) >> 16) };
    case 12: return { val: tvI32(asI32(src)) };
    case 13: return { val: tvI64(asI64(src)) };
    case 14: return { val: tvU32(asU32(src) & 0xff) };
    case 15: return { val: tvU32(asU32(src) & 0xffff) };
    case 16: return { val: tvU32(asU32(src)) };
    case 17: return { val: tvU64(asU64(src)) };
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

export function formatTypedVal(tv, heap) {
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
 * Safe live expression evaluator against a paused frame (ZERO JS `eval`).
 */
export function evaluateFrameExpression(session, expression, frameId = 1) {
  const frame = session._frameByStackId(frameId);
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
      if (idx >= 0 && idx < session.globals.length) return session.globals[idx];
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
            const obj = session.heap.objects.get(cur.val);
            const fIdx = fieldTk.v.startsWith('field_') ? Number(fieldTk.v.slice(6)) : Number(fieldTk.v);
            cur = obj?.fields.get(fIdx) ?? tvUndef();
          } else if (cur.tag === 'array' && fieldTk.v === 'length') {
            cur = tvI32(session.heap.arrays.get(cur.val)?.items.length ?? 0);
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
          const arr = cur.tag === 'array' ? session.heap.arrays.get(cur.val) : null;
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
  const fmt = formatTypedVal(tv, session.heap);
  return { result: fmt.value, type: fmt.type, variablesReference: fmt.varRef, rawValue: tv };
}
