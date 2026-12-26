// SPDX-License-Identifier: MIT
// Single-Instruction Dispatch for InteractiveVmSession (Constants, Control Flow, Calls,
// Objects, Arrays, Spans, Maps, Sets, Strings, ECS Columns, Host Capabilities, Exceptions).
import {
  asI32,
  hasLoneSurrogate,
  mapKeyFor,
  tvArray,
  tvBool,
  tvClosure,
  tvF32,
  tvF64,
  tvI32,
  tvI64,
  tvMap,
  tvNull,
  tvRef,
  tvSet,
  tvSpan,
  tvStr,
  tvU32,
  tvU64,
  tvUndef,
} from './vm-values.mjs';
import { R05_VAL_TAG_NAMES } from './tbc-disasm.mjs';
import { stepNumericOp } from './vm-numeric-ops.mjs';

const VAL_TAG_ORDINAL = new Map(Object.entries(R05_VAL_TAG_NAMES).map(([k, v]) => [v, Number(k)]));

/**
 * Execute exactly ONE live bytecode instruction on the top call frame of `session`.
 */
export function stepVmInstruction(session) {
  const frame = session._currentFrame();
  if (!frame) {
    session.state = 'terminated';
    return { status: 'terminated' };
  }
  const fn = session.decoded.functions[frame.fnIdx];
  if (frame.pc >= fn.instructions.length) {
    return session._trap('r05-pc-oob');
  }

  const ins = fn.instructions[frame.pc];
  const regs = frame.regs;
  const op = ins.op;
  session.instructionsExecuted += 1;

  const numRes = stepNumericOp(session, frame, ins);
  if (numRes !== null) return numRes;

  switch (op) {
    case 'nop':
    case 'gc_safepoint':
      frame.pc += 1;
      return { status: 'ok' };
    case 'mark_uninit': {
      if (regs[ins.a].tag === 'ref') {
        const obj = session.heap.objects.get(regs[ins.a].val);
        if (obj) obj.initialized = false;
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'mark_init': {
      if (regs[ins.a].tag === 'ref') {
        const obj = session.heap.objects.get(regs[ins.a].val);
        if (obj) obj.initialized = true;
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'fuel':
      if (session.fuelRemaining === 0) return session._trap('r01-t-fuel');
      session.fuelRemaining -= 1;
      session.fuelConsumed += 1;
      frame.pc += 1;
      return { status: 'ok' };
    case 'const_i32':
      regs[ins.dst] = tvI32(ins.imm32);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'const_u32':
      regs[ins.dst] = tvU32(ins.imm32 >>> 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'const_bool':
      regs[ins.dst] = tvBool(ins.imm32 !== 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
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
      regs[ins.dst] = tvF64(session.decoded.f64Pool[ins.imm32] ?? 0);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'const_f32': {
      const tmp = Buffer.allocUnsafe(4);
      tmp.writeInt32LE(ins.imm32 | 0, 0);
      regs[ins.dst] = tvF32(tmp.readFloatLE(0));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'const_i64': {
      const hex = session.decoded.f64PoolBits[ins.imm32];
      regs[ins.dst] = tvI64(BigInt.asIntN(64, hex ? BigInt(`0x${hex}`) : 0n));
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'const_u64': {
      const hex = session.decoded.f64PoolBits[ins.imm32];
      regs[ins.dst] = tvU64(hex ? BigInt(`0x${hex}`) : 0n);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'const_str':
      regs[ins.dst] = tvStr(session.decoded.strPool[ins.imm32] ?? '');
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    case 'mov':
      regs[ins.dst] = regs[ins.a];
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    // Control flow
    case 'br':
      frame.pc = ins.imm32;
      return { status: 'ok' };
    case 'cond_br':
      frame.pc = regs[ins.a].val ? ins.imm32 : frame.pc + 1;
      return { status: 'ok' };
    case 'ret': {
      const rv = ins.a === 0xffff ? tvUndef() : regs[ins.a];
      session.callStack.pop();
      if (session.callStack.length === 0) {
        session.returnValue = rv;
        session.state = 'terminated';
        return { status: 'terminated', value: rv };
      }
      const caller = session._currentFrame();
      const callIns = session.decoded.functions[caller.fnIdx].instructions[caller.pc];
      if (frame.returnDstReg !== null) {
        caller.regs[frame.returnDstReg] = rv;
        session._recordDstVarBinding(caller, frame.returnDstReg, callIns?.span);
      }
      caller.pc += 1;
      return { status: 'ok' };
    }
    // Calls & Closures
    case 'call_direct':
    case 'call_hot':
    case 'call_method': {
      const calleeIdx = ins.imm32;
      if (calleeIdx < 0 || calleeIdx >= session.decoded.functions.length) {
        return session._trap('r01-t-invalid-handle');
      }
      const callArgs = [];
      for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + i]);
      session._pushFrame(calleeIdx, callArgs, ins.dst);
      return { status: 'ok' };
    }
    case 'call_vtable': {
      const recv = regs[ins.a];
      if (recv.tag !== 'ref') return session._trap('r01-t-invalid-handle');
      const obj = session.heap.objects.get(recv.val);
      if (!obj) return session._trap('r01-t-invalid-handle');
      const tInfo = session.typeTableById.get(obj.typeId);
      const calleeIdx = tInfo?.vtableFnIndices?.[ins.imm32];
      if (calleeIdx === undefined || calleeIdx >= session.decoded.functions.length) {
        return session._trap('r01-t-invalid-handle');
      }
      const callArgs = [];
      for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + i]);
      session._pushFrame(calleeIdx, callArgs, ins.dst);
      return { status: 'ok' };
    }
    case 'make_closure': {
      const id = session.heap.nextClosureId++;
      const envObjId = ins.a === 0xffff ? null : (regs[ins.a].tag === 'ref' ? regs[ins.a].val : null);
      session.heap.closures.set(id, { fnIdx: ins.imm32, envObjId });
      regs[ins.dst] = tvClosure(id);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'call_indirect': {
      const clTv = regs[ins.a];
      if (clTv.tag !== 'closure') return session._trap('r01-t-invalid-handle');
      const cl = session.heap.closures.get(clTv.val);
      if (!cl || cl.fnIdx < 0 || cl.fnIdx >= session.decoded.functions.length) {
        return session._trap('r01-t-invalid-handle');
      }
      const calleeFn = session.decoded.functions[cl.fnIdx];
      const callArgs = [];
      if (calleeFn.paramCount === ins.b + 1) {
        callArgs.push(cl.envObjId !== null && cl.envObjId !== undefined ? tvRef(cl.envObjId) : tvNull());
      }
      for (let i = 0; i < ins.b; i++) callArgs.push(regs[ins.a + 1 + i]);
      session._pushFrame(cl.fnIdx, callArgs, ins.dst);
      return { status: 'ok' };
    }
    // Lexical Closure Environments (v3)
    case 'env_new': {
      const id = session.heap.nextObjId++;
      const parentEnvId = ins.b === 0xffff ? null : (regs[ins.b].tag === 'ref' ? regs[ins.b].val : null);
      const fields = new Map();
      for (let s = 0; s < ins.a; s++) fields.set(s, tvUndef());
      session.heap.objects.set(id, { typeId: 0, fields, parentEnvId, initialized: true });
      regs[ins.dst] = tvRef(id);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'env_get': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      let envObj = session.heap.objects.get(regs[ins.a].val);
      for (let d = 0; d < ins.b && envObj; d++) {
        envObj = envObj.parentEnvId !== null ? session.heap.objects.get(envObj.parentEnvId) : null;
      }
      if (!envObj) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = envObj.fields.get(ins.imm32) ?? tvUndef();
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'env_set': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      let envObj = session.heap.objects.get(regs[ins.a].val);
      for (let d = 0; d < ins.b && envObj; d++) {
        envObj = envObj.parentEnvId !== null ? session.heap.objects.get(envObj.parentEnvId) : null;
      }
      if (!envObj) return session._trap('r01-t-invalid-handle');
      envObj.fields.set(ins.imm32, regs[ins.dst]);
      frame.pc += 1;
      return { status: 'ok' };
    }
    // Globals
    case 'global_get': {
      const slot = ins.imm32;
      if (slot < 0 || slot >= session.globals.length || !session.globalInit[slot]) {
        return session._trap('r01-e-reference');
      }
      regs[ins.dst] = session.globals[slot];
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'global_set':
      session.globals[ins.imm32] = regs[ins.a];
      session.globalInit[ins.imm32] = true;
      frame.pc += 1;
      return { status: 'ok' };
    // Managed Objects
    case 'new_obj':
    case 'new_obj_dyn': {
      const id = session.heap.nextObjId++;
      const typeId = op === 'new_obj' ? ins.imm32 : asI32(regs[ins.imm32]);
      session.heap.objects.set(id, { typeId, fields: new Map(), parentEnvId: null, initialized: true });
      regs[ins.dst] = tvRef(id);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'clone_obj': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      const src = session.heap.objects.get(regs[ins.a].val);
      if (!src) return session._trap('r01-t-invalid-handle');
      const id = session.heap.nextObjId++;
      session.heap.objects.set(id, {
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
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      const obj = session.heap.objects.get(regs[ins.a].val);
      if (!obj) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = obj.fields.get(ins.b) ?? tvUndef();
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'field_set': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      const obj = session.heap.objects.get(regs[ins.a].val);
      if (!obj) return session._trap('r01-t-invalid-handle');
      obj.fields.set(ins.b, regs[ins.dst]);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'get_type_id': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-invalid-handle');
      const obj = session.heap.objects.get(regs[ins.a].val);
      if (!obj) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvI32(obj.typeId);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'check_init': {
      if (regs[ins.a].tag !== 'ref') return session._trap('r01-t-tdz');
      const obj = session.heap.objects.get(regs[ins.a].val);
      if (!obj || !obj.initialized) return session._trap('r01-t-tdz');
      frame.pc += 1;
      return { status: 'ok' };
    }
    // Dense Arrays & Spans
    case 'array_new': {
      const id = session.heap.nextArrId++;
      const items = [];
      for (let i = 0; i < ins.b; i++) items.push(regs[ins.a + i]);
      session.heap.arrays.set(id, { items, activeReaders: 0, activeWriters: 0 });
      regs[ins.dst] = tvArray(id);
      session._recordDstVarBinding(frame, ins.dst, ins.span);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_len': {
      const rv = regs[ins.a];
      if (rv.tag === 'array') {
        const arr = session.heap.arrays.get(rv.val);
        if (!arr) return session._trap('r01-t-invalid-handle');
        regs[ins.dst] = tvU32(arr.items.length);
      } else if (rv.tag === 'span') {
        const sp = session.heap.spans.get(rv.val);
        if (!sp) return session._trap('r01-t-invalid-handle');
        if (!sp.live) return session._trap('r01-t-span-expired');
        regs[ins.dst] = tvU32(sp.len);
      } else {
        return session._trap('r01-t-invalid-handle');
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_get': {
      const rv = regs[ins.a];
      const idx = asI32(regs[ins.b]);
      if (idx < 0) return session._trap('r01-t-bounds');
      if (rv.tag === 'array') {
        const arr = session.heap.arrays.get(rv.val);
        if (!arr) return session._trap('r01-t-invalid-handle');
        if (idx >= arr.items.length) return session._trap('r01-t-bounds');
        regs[ins.dst] = arr.items[idx];
      } else if (rv.tag === 'span') {
        const sp = session.heap.spans.get(rv.val);
        if (!sp) return session._trap('r01-t-invalid-handle');
        if (!sp.live) return session._trap('r01-t-span-expired');
        const arr = session.heap.arrays.get(sp.arrayId);
        if (!arr || idx >= sp.len) return session._trap('r01-t-bounds');
        regs[ins.dst] = arr.items[sp.start + idx];
      } else {
        return session._trap('r01-t-invalid-handle');
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_set': {
      const recv = regs[ins.a];
      if (recv.tag === 'span') return session._trap('r01-t-span-readonly');
      if (recv.tag !== 'array') return session._trap('r01-t-invalid-handle');
      const arr = session.heap.arrays.get(recv.val);
      if (!arr) return session._trap('r01-t-invalid-handle');
      const idx = asI32(regs[ins.b]);
      if (idx < 0 || idx > arr.items.length) return session._trap('r01-t-bounds');
      if (idx === arr.items.length) {
        if (arr.activeReaders > 0 || arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
        arr.items.push(regs[ins.dst]);
      } else {
        arr.items[idx] = regs[ins.dst];
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_resize': {
      const recv = regs[ins.a];
      if (recv.tag !== 'array') return session._trap('r01-t-invalid-handle');
      const arr = session.heap.arrays.get(recv.val);
      if (!arr) return session._trap('r01-t-invalid-handle');
      if (arr.activeReaders > 0 || arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
      const newLen = asI32(regs[ins.b]);
      if (newLen < 0) return session._trap('r01-t-bounds');
      if (newLen > arr.items.length && ins.dst === 0xffff) return session._trap('r01-t-bounds');
      const fill = ins.dst === 0xffff ? tvUndef() : regs[ins.dst];
      while (arr.items.length < newLen) arr.items.push(fill);
      if (arr.items.length > newLen) arr.items.length = newLen;
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_push': {
      if (regs[ins.a].tag !== 'array') return session._trap('r01-t-invalid-handle');
      const arr = session.heap.arrays.get(regs[ins.a].val);
      if (!arr) return session._trap('r01-t-invalid-handle');
      if (arr.activeReaders > 0 || arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
      arr.items.push(regs[ins.b]);
      regs[ins.dst] = tvU32(arr.items.length);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'array_pop': {
      if (regs[ins.a].tag !== 'array') return session._trap('r01-t-invalid-handle');
      const arr = session.heap.arrays.get(regs[ins.a].val);
      if (!arr) return session._trap('r01-t-invalid-handle');
      if (arr.activeReaders > 0 || arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
      if (arr.items.length === 0) return session._trap('r01-t-bounds');
      regs[ins.dst] = arr.items.pop();
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'span_new':
    case 'span_mut_new': {
      if (regs[ins.a].tag !== 'array') return session._trap('r01-t-invalid-handle');
      const arr = session.heap.arrays.get(regs[ins.a].val);
      const start = asI32(regs[ins.b]);
      const len = asI32(regs[ins.imm32]);
      if (!arr || start < 0 || len < 0 || start + len > arr.items.length) return session._trap('r01-t-bounds');
      const isMut = op === 'span_mut_new';
      if (isMut) {
        if (arr.activeReaders > 0 || arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
        arr.activeWriters += 1;
      } else {
        if (arr.activeWriters > 0) return session._trap('r01-t-borrow-conflict');
        arr.activeReaders += 1;
      }
      const id = session.heap.nextSpanId++;
      session.heap.spans.set(id, { arrayId: regs[ins.a].val, start, len, live: true, mutable: isMut });
      regs[ins.dst] = tvSpan(id);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'span_set': {
      if (regs[ins.a].tag !== 'span') return session._trap('r01-t-invalid-handle');
      const sp = session.heap.spans.get(regs[ins.a].val);
      if (!sp) return session._trap('r01-t-invalid-handle');
      if (!sp.live) return session._trap('r01-t-span-expired');
      if (!sp.mutable) return session._trap('r01-t-span-readonly');
      const idx = asI32(regs[ins.b]);
      const arr = session.heap.arrays.get(sp.arrayId);
      if (!arr || idx < 0 || idx >= sp.len) return session._trap('r01-t-bounds');
      arr.items[sp.start + idx] = regs[ins.dst];
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'span_release': {
      const sp = regs[ins.a].tag === 'span' ? session.heap.spans.get(regs[ins.a].val) : null;
      if (sp && sp.live) {
        sp.live = false;
        const arr = session.heap.arrays.get(sp.arrayId);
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
      const id = session.heap.nextMapId++;
      session.heap.maps.set(id, new Map());
      regs[ins.dst] = tvMap(id);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'map_get': {
      const m = regs[ins.a].tag === 'map' ? session.heap.maps.get(regs[ins.a].val) : null;
      if (!m) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = m.get(mapKeyFor(regs[ins.b])) ?? tvUndef();
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'map_set': {
      const m = regs[ins.a].tag === 'map' ? session.heap.maps.get(regs[ins.a].val) : null;
      if (!m) return session._trap('r01-t-invalid-handle');
      m.set(mapKeyFor(regs[ins.b]), regs[ins.dst]);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'map_has': {
      const m = regs[ins.a].tag === 'map' ? session.heap.maps.get(regs[ins.a].val) : null;
      if (!m) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvBool(m.has(mapKeyFor(regs[ins.b])));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'map_delete': {
      const m = regs[ins.a].tag === 'map' ? session.heap.maps.get(regs[ins.a].val) : null;
      if (!m) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvBool(m.delete(mapKeyFor(regs[ins.b])));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'map_size': {
      const m = regs[ins.a].tag === 'map' ? session.heap.maps.get(regs[ins.a].val) : null;
      if (!m) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvU32(m.size);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'set_new': {
      const id = session.heap.nextSetId++;
      session.heap.sets.set(id, new Set());
      regs[ins.dst] = tvSet(id);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'set_add': {
      const s = regs[ins.a].tag === 'set' ? session.heap.sets.get(regs[ins.a].val) : null;
      if (!s) return session._trap('r01-t-invalid-handle');
      s.add(mapKeyFor(regs[ins.b]));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'set_has': {
      const s = regs[ins.a].tag === 'set' ? session.heap.sets.get(regs[ins.a].val) : null;
      if (!s) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvBool(s.has(mapKeyFor(regs[ins.b])));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'set_delete': {
      const s = regs[ins.a].tag === 'set' ? session.heap.sets.get(regs[ins.a].val) : null;
      if (!s) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvBool(s.delete(mapKeyFor(regs[ins.b])));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'set_size': {
      const s = regs[ins.a].tag === 'set' ? session.heap.sets.get(regs[ins.a].val) : null;
      if (!s) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvU32(s.size);
      frame.pc += 1;
      return { status: 'ok' };
    }
    // Strings
    case 'str_len': {
      if (regs[ins.a].tag !== 'string') return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvI32(regs[ins.a].val.length);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'str_concat': {
      if (regs[ins.a].tag !== 'string' || regs[ins.b].tag !== 'string') return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvStr(regs[ins.a].val + regs[ins.b].val);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'str_slice': {
      if (regs[ins.a].tag !== 'string') return session._trap('r01-t-invalid-handle');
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
      if (regs[ins.a].tag !== 'string') return session._trap('r01-t-invalid-handle');
      const s = regs[ins.a].val;
      const idx = asI32(regs[ins.b]);
      if (idx < 0 || idx >= s.length) return session._trap('r01-t-bounds');
      regs[ins.dst] = tvI32(s.charCodeAt(idx));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'str_view': {
      if (regs[ins.a].tag !== 'string') return session._trap('r01-t-invalid-handle');
      if (hasLoneSurrogate(regs[ins.a].val)) return session._trap('r01-t-invalid-utf8');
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
        const obj = session.heap.objects.get(regs[ins.a].val);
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
        const obj = session.heap.objects.get(ctxTv.val);
        if (!obj) return session._trap('r01-t-invalid-handle');
        regs[ins.dst] = obj.fields.get(key) ?? tvUndef();
      } else if (ctxTv.tag === 'array') {
        const arr = session.heap.arrays.get(ctxTv.val);
        if (!arr || row < 0 || row >= arr.items.length) return session._trap('r01-t-bounds');
        regs[ins.dst] = arr.items[row];
      } else {
        return session._trap('r01-t-invalid-handle');
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'ecs_col_set': {
      const ctxTv = regs[ins.a];
      const row = asI32(regs[ins.b]);
      const key = `${ins.imm32}:${row}`;
      if (ctxTv.tag === 'ref') {
        const obj = session.heap.objects.get(ctxTv.val);
        if (!obj) return session._trap('r01-t-invalid-handle');
        obj.fields.set(key, regs[ins.dst]);
      } else if (ctxTv.tag === 'array') {
        const arr = session.heap.arrays.get(ctxTv.val);
        if (!arr || row < 0 || row >= arr.items.length) return session._trap('r01-t-bounds');
        arr.items[row] = regs[ins.dst];
      } else {
        return session._trap('r01-t-invalid-handle');
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'str_to_case': {
      const tv = regs[ins.a];
      if (!tv || tv.tag !== 'str') return session._trap('r01-t-invalid-handle');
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
      if (!tv || (tv.tag !== 'string' && tv.tag !== 'str')) return session._trap('r01-t-invalid-handle');
      regs[ins.dst] = tvU32(Buffer.byteLength(String(tv.val ?? ''), 'utf8'));
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'str_view_byte_at': {
      const tv = regs[ins.a];
      if (!tv || (tv.tag !== 'string' && tv.tag !== 'str')) return session._trap('r01-t-invalid-handle');
      const buf = Buffer.from(String(tv.val ?? ''), 'utf8');
      const idx = asI32(regs[ins.b]);
      if (idx < 0 || idx >= buf.length) return session._trap('r01-t-bounds');
      regs[ins.dst] = tvU32(buf[idx]);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'collection_entries': {
      const tv = regs[ins.a];
      if (ins.imm32 === 1) {
        if (!tv || tv.tag !== 'set') return session._trap('r01-t-invalid-handle');
        const setObj = session.heap.sets.get(tv.val);
        if (!setObj) return session._trap('r01-t-invalid-handle');
        const id = session.heap.nextArrId++;
        session.heap.arrays.set(id, { elems: [...setObj.values()], activeBorrows: 0 });
        regs[ins.dst] = tvArray(id);
      } else {
        if (!tv || tv.tag !== 'map') return session._trap('r01-t-invalid-handle');
        const mapObj = session.heap.maps.get(tv.val);
        if (!mapObj) return session._trap('r01-t-invalid-handle');
        const elems = [];
        for (const entry of mapObj.values()) {
          const pairId = session.heap.nextArrId++;
          session.heap.arrays.set(pairId, { elems: [entry.key, entry.val], activeBorrows: 0 });
          elems.push(tvArray(pairId));
        }
        const id = session.heap.nextArrId++;
        session.heap.arrays.set(id, { elems, activeBorrows: 0 });
        regs[ins.dst] = tvArray(id);
      }
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'host_call': {
      if (session.fuelRemaining === 0) return session._trap('r01-t-fuel');
      session.fuelRemaining -= 1;
      session.fuelConsumed += 1;
      const capId = ins.imm32 >>> 0;
      const handler = session.hostCapabilities.get(capId);
      if (typeof handler !== 'function') return session._trap('r05-capability-denied');
      const rv = handler(asI32(regs[ins.a]), asI32(regs[ins.b]));
      regs[ins.dst] = tvI32(Number(rv) | 0);
      frame.pc += 1;
      return { status: 'ok' };
    }
    case 'throw_exc':
      return session._raiseException(regs[ins.a]);
    case 'catch_take':
      regs[ins.dst] = session.excVal;
      session.excActive = false;
      session.excVal = tvUndef();
      frame.pc += 1;
      return { status: 'ok' };
    case 'guard_fn_id': {
      const mode = ins.b;
      let ok = true;
      if (mode === 0) {
        const clTv = regs[ins.a];
        const cl = clTv?.tag === 'closure' ? session.heap.closures.get(clTv.val) : null;
        ok = Boolean(cl && cl.fnIdx === ins.imm32);
      } else if (mode === 1) {
        const expectedTag = ins.imm32 & 0xff;
        ok = (VAL_TAG_ORDINAL.get(regs[ins.a]?.tag) ?? -1) === expectedTag;
      } else if (mode === 2) {
        const recv = regs[ins.a];
        const obj = recv?.tag === 'ref' ? session.heap.objects.get(recv.val) : null;
        ok = Boolean(obj && (obj.typeId >>> 0) === (ins.imm32 >>> 0));
      }
      frame.pc = ok ? frame.pc + 1 : ins.dst;
      return { status: 'ok' };
    }
    case 'guard_shape': {
      const expectedTid = ins.imm32 >>> 0;
      const recv = regs[ins.a];
      const obj = recv?.tag === 'ref' ? session.heap.objects.get(recv.val) : null;
      let ok = Boolean(obj && (obj.typeId >>> 0) === expectedTid);
      if (ok && ins.b > 0) {
        const te = session.typeTableById.get(obj.typeId);
        const totalFields = te ? te.scalarFields + te.refFields : obj.fields.size;
        ok = ins.b <= totalFields;
      }
      frame.pc = ok ? frame.pc + 1 : ins.dst;
      return { status: 'ok' };
    }
    case 'unreachable_trap':
      return session._trap('r01-t-invalid-handle');
    default:
      return session._trap(`r05-unimplemented-opcode:${op}`);
  }
}
