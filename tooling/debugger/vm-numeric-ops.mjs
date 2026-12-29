// SPDX-License-Identifier: MIT
// Numeric, Comparison, Conversion, Math, and Superinstruction Handlers for InteractiveVmSession.
import {
  I64_MIN,
  asF32,
  asI32,
  asI64,
  asNum,
  asU32,
  asU64,
  evalR05ConvScalar,
  tvBool,
  tvF32,
  tvF64,
  tvI32,
  tvI64,
  tvStr,
  tvU32,
  tvU64,
} from './vm-values.mjs';

/**
 * Execute a numeric/arithmetic/comparison/math/conversion/superinstruction opcode.
 * Returns a step result object if handled, or `null` if the opcode belongs to `vm-step-ops.mjs`.
 */
export function stepNumericOp(session, frame, ins) {
  const regs = frame.regs;
  const op = ins.op;

  switch (op) {
    case 'add_i32':
      regs[ins.dst] = tvI32((asI32(regs[ins.a]) + asI32(regs[ins.b])) | 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'sub_i32':
      regs[ins.dst] = tvI32((asI32(regs[ins.a]) - asI32(regs[ins.b])) | 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'mul_i32':
      regs[ins.dst] = tvI32(Math.imul(asI32(regs[ins.a]), asI32(regs[ins.b])));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'div_i32': {
      const a = asI32(regs[ins.a]);
      const b = asI32(regs[ins.b]);
      if (b === 0) return session._trap('r01-t-divide-zero');
      regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? -2147483648 : Math.trunc(a / b));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'rem_i32': {
      const a = asI32(regs[ins.a]);
      const b = asI32(regs[ins.b]);
      if (b === 0) return session._trap('r01-t-remainder-zero');
      regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? 0 : a % b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
      if (cnt < 0 || cnt >= limit) return session._trap('r01-t-shift-count');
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
    case 'add_i64':
      regs[ins.dst] = tvI64(asI64(regs[ins.a]) + asI64(regs[ins.b]));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'sub_i64':
      regs[ins.dst] = tvI64(asI64(regs[ins.a]) - asI64(regs[ins.b]));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'mul_i64':
      regs[ins.dst] = tvI64(asI64(regs[ins.a]) * asI64(regs[ins.b]));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'div_i64': {
      const a = asI64(regs[ins.a]);
      const b = asI64(regs[ins.b]);
      if (b === 0n) return session._trap('r01-t-divide-zero');
      regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? I64_MIN : a / b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'rem_i64': {
      const a = asI64(regs[ins.a]);
      const b = asI64(regs[ins.b]);
      if (b === 0n) return session._trap('r01-t-remainder-zero');
      regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? 0n : a % b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
    case 'div_u32': {
      const b = asU32(regs[ins.b]);
      if (b === 0) return session._trap('r01-t-divide-zero');
      regs[ins.dst] = tvU32(Math.trunc(asU32(regs[ins.a]) / b));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'rem_u32': {
      const b = asU32(regs[ins.b]);
      if (b === 0) return session._trap('r01-t-remainder-zero');
      regs[ins.dst] = tvU32(asU32(regs[ins.a]) % b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
      if (b === 0n) return session._trap('r01-t-divide-zero');
      regs[ins.dst] = tvU64(asU64(regs[ins.a]) / b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'rem_u64': {
      const b = asU64(regs[ins.b]);
      if (b === 0n) return session._trap('r01-t-remainder-zero');
      regs[ins.dst] = tvU64(asU64(regs[ins.a]) % b);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
    case 'add_dyn': {
      const ra = regs[ins.a];
      const rb = regs[ins.b];
      if (ra.tag === 'string' && rb.tag === 'string') regs[ins.dst] = tvStr(ra.val + rb.val);
      else if (ra.tag === 'f64' || rb.tag === 'f64') regs[ins.dst] = tvF64(asNum(ra) + asNum(rb));
      else if (ra.tag === 'f32' || rb.tag === 'f32') regs[ins.dst] = tvF32(asF32(ra) + asF32(rb));
      else if (ra.tag === 'i64' || rb.tag === 'i64') regs[ins.dst] = tvI64(asI64(ra) + asI64(rb));
      else regs[ins.dst] = tvI32((asI32(ra) + asI32(rb)) | 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
        if (b === 0n) return session._trap('r01-t-divide-zero');
        regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? I64_MIN : a / b);
      } else {
        const a = asI32(ra);
        const b = asI32(rb);
        if (b === 0) return session._trap('r01-t-divide-zero');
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
        if (b === 0) return session._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvU32(asU32(ra) % b);
      } else if (ra.tag === 'i64' || rb.tag === 'i64') {
        const a = asI64(ra);
        const b = asI64(rb);
        if (b === 0n) return session._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvI64(a === I64_MIN && b === -1n ? 0n : a % b);
      } else {
        const a = asI32(ra);
        const b = asI32(rb);
        if (b === 0) return session._trap('r01-t-remainder-zero');
        regs[ins.dst] = tvI32(a === -2147483648 && b === -1 ? 0 : a % b);
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'lt_dyn':
    case 'le_dyn':
    case 'gt_dyn':
    case 'ge_dyn': {
      const ra = regs[ins.a];
      const rb = regs[ins.b];
      const cmp = (lhs, rhs) => (
        op === 'lt_dyn' ? lhs < rhs : op === 'le_dyn' ? lhs <= rhs : op === 'gt_dyn' ? lhs > rhs : lhs >= rhs
      );
      const res = (ra.tag === 'f64' || rb.tag === 'f64')
        ? cmp(asNum(ra), asNum(rb))
        : (ra.tag === 'f32' || rb.tag === 'f32')
          ? cmp(asF32(ra), asF32(rb))
          : (ra.tag === 'i64' || rb.tag === 'i64')
            ? cmp(asI64(ra), asI64(rb))
            : cmp(asI32(ra), asI32(rb));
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
      if (ra.tag === 'undefined') return session._trap('r01-t-undefined-numeric');
      if (ra.tag !== 'i32') return session._trap('r01-t-narrow');
      regs[ins.dst] = ra;
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'assert_non_null': {
      const ra = regs[ins.a];
      if (ra.tag === 'undefined' || ra.tag === 'null') return session._trap('r01-t-narrow');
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
          return session._trap(`r05-invalid-math-unary:${ins.imm32}`);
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
          return session._trap(`r05-invalid-math-binary:${ins.imm32}`);
      }
      regs[ins.dst] = (regs[ins.a].tag === 'f32' && regs[ins.b].tag === 'f32') ? tvF32(r) : tvF64(r);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'conv_scalar': {
      const res = evalR05ConvScalar(ins.imm32, regs[ins.a]);
      if (res.trap) return session._trap(res.trap);
      regs[ins.dst] = res.val;
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'macro_arith_i32': {
      const sub = ins.imm32 & 7;
      const imm29 = ins.imm32 >> 3;
      const regC = (ins.imm32 >>> 3) & 0x3ff;
      const av = asI32(regs[ins.a]);
      const bv = asI32(regs[ins.b]);
      let res = 0;
      switch (sub) {
        case 0: res = (Math.imul(av, bv) + asI32(regs[regC])) | 0; break;
        case 1: res = (Math.imul(av, bv) - asI32(regs[regC])) | 0; break;
        case 2: res = Math.imul((av + bv) | 0, imm29); break;
        case 3: res = (Math.imul(av, bv) + imm29) | 0; break;
        case 4: res = (Math.imul(av, imm29) + bv) | 0; break;
        case 5: res = (Math.imul(av, imm29) - bv) | 0; break;
        case 6:
          if (bv < 0 || bv >= 32) return session._trap('r01-t-shift-count');
          res = ((av << bv) + asI32(regs[regC])) | 0;
          break;
        case 7: {
          const hi = asI32(regs[regC]);
          const lo = av < bv ? bv : av;
          res = lo > hi ? hi : lo;
          break;
        }
        default: return session._trap(`r05-invalid-macro-i32:${sub}`);
      }
      regs[ins.dst] = tvI32(res);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'macro_arith_f32': {
      const sub = ins.imm32 & 7;
      const regC = (ins.imm32 >>> 3) & 0x3ff;
      const regD = (ins.imm32 >>> 13) & 0x3ff;
      const av = asF32(regs[ins.a]);
      const bv = asF32(regs[ins.b]);
      const f = Math.fround;
      const clampF = (x, lo, hi) => (Number.isNaN(x) || Number.isNaN(lo) || Number.isNaN(hi) ? NaN : (x < lo ? lo : (x > hi ? hi : x)));
      let res = 0;
      switch (sub) {
        case 0: res = f(f(av * bv) + asF32(regs[regC])); break;
        case 1: res = f(f(av * bv) - asF32(regs[regC])); break;
        case 2: res = f(asF32(regs[regC]) - f(av * bv)); break;
        case 3: res = f(av + f(f(bv - av) * asF32(regs[regC]))); break;
        case 4: res = f(clampF(av, bv, asF32(regs[regC]))); break;
        case 5: {
          const t = f(clampF(asF32(regs[regC]), 0, 1));
          res = f(av + f(f(bv - av) * t));
          break;
        }
        case 6: {
          const vNext = f(av + f(bv * asF32(regs[regC])));
          res = f(vNext * asF32(regs[regD]));
          break;
        }
        case 7: res = f(f(av * av) + f(bv * bv)); break;
        default: return session._trap(`r05-invalid-macro-f32:${sub}`);
      }
      regs[ins.dst] = tvF32(res);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'macro_arith_f64': {
      const sub = ins.imm32 & 7;
      const imm29 = ins.imm32 >> 3;
      const regC = (ins.imm32 >>> 3) & 0x3ff;
      if (sub === 6) {
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) * asI64(regs[ins.b]) + asI64(regs[regC]));
        frame.pc += 1;
        return { status: 'ok' };
      }
      if (sub === 7) {
        regs[ins.dst] = tvI64(asI64(regs[ins.a]) + BigInt(imm29));
        frame.pc += 1;
        return { status: 'ok' };
      }
      const av = asNum(regs[ins.a]);
      const bv = asNum(regs[ins.b]);
      const clampD = (x, lo, hi) => (Number.isNaN(x) || Number.isNaN(lo) || Number.isNaN(hi) ? NaN : (x < lo ? lo : (x > hi ? hi : x)));
      let res = 0;
      switch (sub) {
        case 0: res = av * bv + asNum(regs[regC]); break;
        case 1: res = av * bv - asNum(regs[regC]); break;
        case 2: res = asNum(regs[regC]) - av * bv; break;
        case 3: res = av + (bv - av) * asNum(regs[regC]); break;
        case 4: res = clampD(av, bv, asNum(regs[regC])); break;
        case 5: res = av * av + bv * bv; break;
        default: return session._trap(`r05-invalid-macro-f64:${sub}`);
      }
      regs[ins.dst] = tvF64(res);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'macro_branch_loop': {
      const sub = ins.imm32 & 7;
      const imm29 = ins.imm32 >> 3;
      const av = asI32(regs[ins.a]);
      let taken = false;
      switch (sub) {
        case 0: taken = av < asI32(regs[ins.b]); break;
        case 1: taken = av <= asI32(regs[ins.b]); break;
        case 2: taken = av >= asI32(regs[ins.b]); break;
        case 3: taken = av > asI32(regs[ins.b]); break;
        case 4: taken = av === asI32(regs[ins.b]); break;
        case 5: taken = av !== asI32(regs[ins.b]); break;
        case 6: taken = av < imm29; break;
        case 7: {
          if (session.fuelRemaining === 0) return session._trap('r01-t-fuel');
          session.fuelRemaining -= 1;
          session.fuelConsumed += 1;
          const nextV = (av + imm29) | 0;
          regs[ins.a] = tvI32(nextV);
          taken = nextV < asI32(regs[ins.b]);
          break;
        }
        default: return session._trap(`r05-invalid-macro-branch:${sub}`);
      }
      frame.pc = taken ? ins.dst : frame.pc + 1;
      return { status: 'ok' };
    }
    case 'super_add_i32_imm':
    case 'super_inc_local_i32':
      regs[ins.dst] = tvI32((asI32(regs[ins.a]) + (ins.imm32 | 0)) | 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 2;
      return { status: 'ok' };
    case 'super_br_if_lt_i32': {
      const cond = asI32(regs[ins.a]) < asI32(regs[ins.b]);
      regs[ins.dst] = tvBool(cond);
      frame.pc = cond ? ins.imm32 : frame.pc + 2;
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
    default:
      return null;
  }
}
