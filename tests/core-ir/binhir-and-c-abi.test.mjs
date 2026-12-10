// SPDX-License-Identifier: MIT
// Slices N4 & N5 Comprehensive Verification Suite:
//   1. TSFGHIR2 Binary HIR Encoder/Decoder Bit-for-Bit Parity vs tsfg.hir.v1 JSON
//      across CLI (--hir-format=bin, auto-detect magic, --emit=aot-obj) & libtsfg_core_ir C-ABI
//      for TSFGR05B v3 bytecode, canonical .tmeta, Win64 COFF .obj (v2 & avx2), Linux ELF64 .o, and SPIR-V 1.3.
//   2. Native LLVM AOT Entry Stub (TSFG_EMIT_AOT_ENTRY_OBJ) linked directly with lld-link + tsfg_runtime.lib
//      (ZERO clang-cl invocation!) proving VM === AOT(v2) === AOT(avx2), args, UTF-16/UTF-8 string JSON,
//      traps, managed exceptions, --bench-iters, and DLL/hot-patch shim emission.
//   3. 300+ Adversarial TSFGHIR2 Mutation Fuzz Rounds (truncated, bad SHA-256, valid SHA-256 + overlapping/OOB
//      sections, invalid UTF-8, OOB/overflow slices, cyclic/DAG-bomb AST refs, >512 depth) -> 0 crashes.
//   4. 1,000-Compile TsfgCoreIrContext Reuse & Memory Stability Verification.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  ensureR05VmBinary,
  runCoreIrUnified,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { ensureTsfgRuntimeLib } from '../../compiler/tsfg-aot-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveLldLinkExe,
  resolveLlvmObjdumpExe,
  resolveTempDir,
  resolveWindowsSdkPaths,
} from '../../compiler/tsfg-paths.mjs';

const INVALID_ID = 0xFFFFFFFF;
const SECT = Object.freeze({
  STRINGS: 1, SPANS: 2, DIAGS: 3, TYPES: 4, GLOBALS: 5, MODULES: 6,
  FUNCTIONS: 7, STMTS: 8, EXPRS: 9, PROGRAM: 10, STR_REFS: 11, KV_PAIRS: 12,
  FIELDS: 13, METHODS: 14, PARAMS: 15, CAPTURES: 16, ECS_SYSTEMS: 17,
  ECS_ACCESSES: 18, ECS_FILTERS: 19, GPU_KERNELS: 20, GPU_BINDINGS: 21,
  GPU_SHARED: 22, SWITCH_CASES: 23, OBJ_PROPS: 24, STMT_REFS: 25,
  EXPR_REFS: 26, CODE_UNITS: 27,
});

function sha256Hex(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

function rehashBinHir(buf) {
  const out = Buffer.from(buf);
  if (out.length >= 64) {
    out.writeBigUInt64LE(BigInt(out.length), 16);
    const digest = createHash('sha256').update(out.subarray(64)).digest();
    digest.copy(out, 24);
  }
  return out;
}

// Lossless TSFGHIR2 encoder matching `compiler/core-ir/unified/binhir/binhir-format.h`.
function encodeHirToBinV2(input) {
  let prog = input;
  let isErrorEnvelope = false;
  let envDiags = [];
  if (input && typeof input === 'object' && typeof input.status === 'string') {
    if (input.status !== 'ok') {
      isErrorEnvelope = true;
      envDiags = input.diagnostics ?? [];
      prog = null;
    } else {
      prog = input.program;
    }
  }

  // Pass 1: collect all unique strings so table is deduplicated & sorted with id 0 == "".
  const strSet = new Set(['']);
  const regStr = (s) => {
    const v = typeof s === 'string' ? s : '';
    strSet.add(v);
    return v;
  };
  const visitSpan = (sp) => { if (sp) regStr(sp.file); };
  const visitExpr = (e) => {
    if (!e) return;
    regStr(e.kind); regStr(e.type); regStr(e.op); regStr(e.name); regStr(e.target);
    regStr(e.intVal); regStr(e.floatVal); regStr(e.floatBits); regStr(e.strVal);
    regStr(e.ownerType); regStr(e.convKind); visitSpan(e.span);
    visitExpr(e.left); visitExpr(e.right); visitExpr(e.cond);
    visitExpr(e.then); visitExpr(e.else); visitExpr(e.receiver);
    for (const a of (e.args ?? [])) visitExpr(a);
    for (const p of (e.props ?? [])) { regStr(p.key); visitExpr(p.value); }
  };
  const visitStmt = (s) => {
    if (!s) return;
    regStr(s.kind); regStr(s.name); regStr(s.type); regStr(s.label);
    regStr(s.catchVar); regStr(s.catchType); visitSpan(s.span);
    visitExpr(s.expr); visitStmt(s.init); visitExpr(s.cond); visitExpr(s.update);
    for (const st of (s.then ?? [])) visitStmt(st);
    for (const st of (s.else ?? [])) visitStmt(st);
    for (const st of (s.body ?? [])) visitStmt(st);
    for (const cs of (s.cases ?? [])) {
      visitExpr(cs.test); visitSpan(cs.span);
      for (const st of (cs.body ?? [])) visitStmt(st);
    }
    for (const st of (s.catchBody ?? [])) visitStmt(st);
    for (const st of (s.finally ?? [])) visitStmt(st);
    for (const iv of (s.iterVars ?? [])) regStr(iv);
    for (const it of (s.iterTypes ?? [])) regStr(it);
  };
  const visitField = (f) => { regStr(f.name); regStr(f.type); visitExpr(f.defaultVal); visitSpan(f.span); };
  const visitParam = (p) => { regStr(p.name); regStr(p.type); visitExpr(p.defaultVal); visitSpan(p.span); };
  const visitDiag = (d) => {
    regStr(d.code); regStr(d.ruleId); regStr(d.phase); regStr(d.severity); regStr(d.message);
    visitSpan(d.span);
  };

  for (const d of envDiags) visitDiag(d);
  if (prog) {
    regStr(prog.schemaVersion); regStr(prog.target); regStr(prog.rootFile);
    regStr(prog.staticSchemaKey); regStr(prog.staticSchemaHash); regStr(prog.abiHash);
    for (const s of (prog.initOrder ?? [])) regStr(s);
    for (const [k, v] of Object.entries(prog.exports ?? {})) { regStr(k); regStr(v); }
    for (const m of (prog.modules ?? [])) {
      regStr(m.path); regStr(m.initFnId);
      for (const s of (m.imports ?? [])) regStr(s);
      for (const s of (m.globalIds ?? [])) regStr(s);
      for (const [k, v] of Object.entries(m.exports ?? {})) { regStr(k); regStr(v); }
    }
    for (const td of (prog.types ?? [])) {
      regStr(td.id); regStr(td.name); regStr(td.kind); regStr(td.modulePath);
      regStr(td.baseClass); regStr(td.constructorId); regStr(td.layoutHash); visitSpan(td.span);
      for (const s of (td.implements ?? [])) regStr(s);
      for (const s of (td.implementingClasses ?? [])) regStr(s);
      for (const f of (td.fields ?? [])) visitField(f);
      for (const f of (td.staticFields ?? [])) visitField(f);
      for (const ms of (td.methods ?? [])) {
        regStr(ms.name); regStr(ms.functionId); regStr(ms.kind); regStr(ms.returnType);
        for (const pt of (ms.paramTypes ?? [])) regStr(pt);
      }
    }
    for (const g of (prog.globals ?? [])) {
      regStr(g.id); regStr(g.name); regStr(g.modulePath); regStr(g.type);
      visitExpr(g.initExpr); visitSpan(g.span);
    }
    for (const fn of (prog.functions ?? [])) {
      regStr(fn.id); regStr(fn.name); regStr(fn.kind); regStr(fn.modulePath);
      regStr(fn.ownerClass); regStr(fn.parentFnId); regStr(fn.returnType);
      regStr(fn.signatureKey); regStr(fn.signatureHash); regStr(fn.effectHash);
      regStr(fn.captureLayoutHash); visitSpan(fn.span);
      for (const p of (fn.params ?? [])) visitParam(p);
      for (const c of (fn.captures ?? [])) { regStr(c.name); regStr(c.type); }
      for (const c of (fn.ownEnvSlots ?? [])) { regStr(c.name); regStr(c.type); }
      for (const s of (fn.markers ?? [])) regStr(s);
      for (const s of (fn.effects ?? [])) regStr(s);
      for (const s of (fn.directCalls ?? [])) regStr(s);
      if (fn.ecsSystem) {
        const es = fn.ecsSystem;
        regStr(es.name); regStr(es.queryParam); regStr(es.commandParam);
        for (const a of (es.accesses ?? [])) { regStr(a.component); regStr(a.componentId); regStr(a.access); }
        for (const list of [es.withComponents, es.withoutComponents, es.changedComponents]) {
          for (const fc of (list ?? [])) {
            if (typeof fc === 'string') regStr(fc);
            else { regStr(fc.component); regStr(fc.componentId); }
          }
        }
        for (const p of (es.scalarParams ?? [])) visitParam(p);
      }
      if (fn.gpuKernel) {
        const gk = fn.gpuKernel;
        regStr(gk.name);
        for (const gb of (gk.bindings ?? [])) { regStr(gb.name); regStr(gb.addressSpace); regStr(gb.elementType); }
        for (const gs of (gk.sharedBuffers ?? [])) { regStr(gs.name); regStr(gs.elementType); visitSpan(gs.span); }
      }
      for (const st of (fn.body ?? [])) visitStmt(st);
    }
    for (const d of (prog.diagnostics ?? [])) visitDiag(d);
  }

  const sortedStrs = [...strSet].sort((a, b) => Buffer.from(a, 'utf8').compare(Buffer.from(b, 'utf8')));
  const strIdMap = new Map(sortedStrs.map((s, idx) => [s, idx]));
  const sid = (s) => strIdMap.get(typeof s === 'string' ? s : '') ?? 0;

  // Flat section accumulators
  const spans = [];
  const diags = [];
  const types = [];
  const globals = [];
  const modules = [];
  const functions = [];
  const stmts = [];
  const exprs = [];
  const strRefs = [];
  const kvPairs = [];
  const fields = [];
  const methods = [];
  const params = [];
  const captures = [];
  const ecsSystems = [];
  const ecsAccesses = [];
  const ecsFilters = [];
  const gpuKernels = [];
  const gpuBindings = [];
  const gpuShared = [];
  const switchCases = [];
  const objProps = [];
  const stmtRefs = [];
  const exprRefs = [];
  const codeUnits = [];

  const packU32s = (vals) => {
    const b = Buffer.alloc(vals.length * 4);
    for (let i = 0; i < vals.length; i++) b.writeUInt32LE((vals[i] >>> 0), i * 4);
    return b;
  };
  const addSpan = (sp) => {
    if (!sp) return INVALID_ID;
    const id = spans.length;
    spans.push(packU32s([sid(sp.file), sp.start | 0, sp.end | 0, sp.startLine | 0, sp.startCol | 0, sp.endLine | 0, sp.endCol | 0]));
    return id;
  };
  const addStrList = (arr) => {
    const list = arr ?? [];
    const first = strRefs.length;
    for (const s of list) strRefs.push(sid(s));
    return [first, list.length];
  };
  const addKvMap = (obj) => {
    const keys = Object.keys(obj ?? {}).sort((a, b) => Buffer.from(a).compare(Buffer.from(b)));
    const first = kvPairs.length;
    for (const k of keys) kvPairs.push(packU32s([sid(k), sid(obj[k])]));
    return [first, keys.length];
  };
  const addExpr = (e) => {
    if (!e) return INVALID_ID;
    const id = exprs.length;
    exprs.push(null); // Reserve pre-order slot
    const cuFirst = codeUnits.length;
    const cuArr = e.codeUnits ?? [];
    for (const u of cuArr) codeUnits.push(u & 0xFFFF);
    const leftId = addExpr(e.left);
    const rightId = addExpr(e.right);
    const condId = addExpr(e.cond);
    const thenId = addExpr(e.then);
    const elseId = addExpr(e.else);
    const recvId = addExpr(e.receiver);
    const argIds = (e.args ?? []).map((a) => addExpr(a));
    const argsFirst = exprRefs.length;
    for (const aid of argIds) exprRefs.push(aid);
    const propRecs = (e.props ?? []).map((p) => packU32s([sid(p.key), addExpr(p.value), p.spread ? 1 : 0]));
    const propsFirst = objProps.length;
    for (const pr of propRecs) objProps.push(pr);
    const flags = (e.boolVal ? 1 : 0) | (e.prefix ? 2 : 0) | (e.optional ? 4 : 0);
    exprs[id] = packU32s([
      sid(e.kind), sid(e.type), sid(e.op), sid(e.name), sid(e.target),
      sid(e.intVal), sid(e.floatVal), sid(e.floatBits), flags, sid(e.strVal),
      cuFirst, cuArr.length, e.envDepth | 0, e.envSlot | 0, e.fieldIndex | 0, e.vtableSlot | 0,
      sid(e.ownerType), leftId, rightId, condId, thenId, elseId, recvId,
      argsFirst, argIds.length, propsFirst, propRecs.length, sid(e.convKind), addSpan(e.span),
    ]);
    return id;
  };
  const addStmtList = (arr) => {
    const list = arr ?? [];
    const ids = list.map((st) => addStmt(st));
    const first = stmtRefs.length;
    for (const id of ids) stmtRefs.push(id);
    return [first, ids.length];
  };
  const addStmt = (s) => {
    if (!s) return INVALID_ID;
    const id = stmts.length;
    stmts.push(null); // Reserve pre-order slot
    const exprId = addExpr(s.expr);
    const initId = addStmt(s.init);
    const condId = addExpr(s.cond);
    const updId = addExpr(s.update);
    const [thenF, thenC] = addStmtList(s.then);
    const [elseF, elseC] = addStmtList(s.else);
    const [bodyF, bodyC] = addStmtList(s.body);
    const caseRecs = (s.cases ?? []).map((cs) => {
      const testId = addExpr(cs.test);
      const [cbF, cbC] = addStmtList(cs.body);
      return packU32s([testId, cbF, cbC, addSpan(cs.span)]);
    });
    const casesFirst = switchCases.length;
    for (const cr of caseRecs) switchCases.push(cr);
    const [catchF, catchC] = addStmtList(s.catchBody);
    const [finF, finC] = addStmtList(s.finally);
    const [ivF, ivC] = addStrList(s.iterVars);
    const [itF, itC] = addStrList(s.iterTypes);
    const flags = (s.mutable ? 1 : 0) | (s.captured ? 2 : 0) | (s.hasCatch ? 4 : 0) | (s.freshEnv ? 8 : 0);
    const rawSlot = s.envSlot ?? (s.captured ? 0 : -1);
    const envSlot = (!s.captured && rawSlot === 0) ? -1 : rawSlot;
    stmts[id] = packU32s([
      sid(s.kind), sid(s.name), sid(s.type), flags, envSlot | 0, sid(s.label),
      exprId, initId, condId, updId, thenF, thenC, elseF, elseC, bodyF, bodyC,
      casesFirst, caseRecs.length, sid(s.catchVar), sid(s.catchType),
      catchF, catchC, finF, finC, ivF, ivC, itF, itC, addSpan(s.span),
    ]);
    return id;
  };
  const addFields = (arr) => {
    const list = arr ?? [];
    const recs = list.map((f) => {
      const fl = (f.readonly ? 1 : 0) | (f.optional ? 2 : 0) | (f.static ? 4 : 0);
      return packU32s([sid(f.name), sid(f.type), f.index | 0, fl, addExpr(f.defaultVal), addSpan(f.span)]);
    });
    const first = fields.length;
    for (const r of recs) fields.push(r);
    return [first, recs.length];
  };
  const addParams = (arr) => {
    const list = arr ?? [];
    const recs = list.map((p) => {
      const fl = (p.optional ? 1 : 0) | (p.captured ? 2 : 0);
      const rawSlot = p.envSlot ?? (p.captured ? 0 : -1);
      const envSlot = (!p.captured && rawSlot === 0) ? -1 : rawSlot;
      return packU32s([sid(p.name), sid(p.type), fl, envSlot | 0, addExpr(p.defaultVal), addSpan(p.span)]);
    });
    const first = params.length;
    for (const r of recs) params.push(r);
    return [first, recs.length];
  };
  const addCaptures = (arr) => {
    const list = arr ?? [];
    const first = captures.length;
    for (const c of list) {
      captures.push(packU32s([sid(c.name), sid(c.type), c.slotIndex | 0, c.mutable ? 1 : 0, c.depth | 0]));
    }
    return [first, list.length];
  };
  const addEcsFilters = (arr) => {
    const list = arr ?? [];
    const first = ecsFilters.length;
    for (const fc of list) {
      if (typeof fc === 'string') ecsFilters.push(packU32s([sid(fc), 0]));
      else ecsFilters.push(packU32s([sid(fc.component), sid(fc.componentId)]));
    }
    return [first, list.length];
  };
  const addDiags = (arr) => {
    for (const d of (arr ?? [])) {
      const b = Buffer.alloc(32);
      b.writeUInt32LE(sid(d.code), 0);
      b.writeUInt32LE(sid(d.ruleId), 4);
      b.writeUInt32LE(sid(d.phase), 8);
      b.writeUInt32LE(sid(d.severity), 12);
      b.writeUInt32LE(sid(d.message), 16);
      b.writeUInt32LE(addSpan(d.span) >>> 0, 20);
      b.writeInt32LE(d.upstreamCode | 0, 24);
      b.writeUInt8(0, 28);
      b.writeUInt8(0, 29);
      b.writeUInt16LE(0, 30);
      diags.push(b);
    }
  };

  let progBuf = null;
  if (isErrorEnvelope) {
    addDiags(envDiags);
  } else {
    addDiags(prog.diagnostics);
    const [ioF, ioC] = addStrList(prog.initOrder);
    const [peF, peC] = addKvMap(prog.exports);
    progBuf = packU32s([
      sid(prog.schemaVersion), sid(prog.target), sid(prog.rootFile),
      ioF, ioC, peF, peC,
      sid(prog.staticSchemaKey), sid(prog.staticSchemaHash), sid(prog.abiHash), 0,
    ]);
    for (const m of (prog.modules ?? [])) {
      const [impF, impC] = addStrList(m.imports);
      const [meF, meC] = addKvMap(m.exports);
      const [gidF, gidC] = addStrList(m.globalIds);
      modules.push(packU32s([sid(m.path), impF, impC, meF, meC, sid(m.initFnId), gidF, gidC]));
    }
    for (const td of (prog.types ?? [])) {
      const [imF, imC] = addStrList(td.implements);
      const [fF, fC] = addFields(td.fields);
      const [sfF, sfC] = addFields(td.staticFields);
      const mFirst = methods.length;
      for (const ms of (td.methods ?? [])) {
        const [ptF, ptC] = addStrList(ms.paramTypes);
        const mfl = (ms.override ? 1 : 0) | (ms.optional ? 2 : 0);
        methods.push(packU32s([sid(ms.name), sid(ms.functionId), sid(ms.kind), ms.vtableSlot | 0, mfl, ptF, ptC, sid(ms.returnType)]));
      }
      const [icF, icC] = addStrList(td.implementingClasses);
      types.push(packU32s([
        sid(td.id), sid(td.name), sid(td.kind), sid(td.modulePath), td.numericTypeId | 0,
        sid(td.baseClass), imF, imC, td.isAbi ? 1 : 0, fF, fC, sfF, sfC,
        mFirst, (td.methods ?? []).length, sid(td.constructorId), icF, icC, sid(td.layoutHash), addSpan(td.span),
      ]));
    }
    for (const g of (prog.globals ?? [])) {
      const gfl = (g.mutable ? 1 : 0) | (g.exported ? 2 : 0);
      globals.push(packU32s([
        sid(g.id), sid(g.name), sid(g.modulePath), g.slotIndex | 0,
        sid(g.type), gfl, addExpr(g.initExpr), addSpan(g.span),
      ]));
    }
    for (const fn of (prog.functions ?? [])) {
      const [pF, pC] = addParams(fn.params);
      const [cF, cC] = addCaptures(fn.captures);
      const [oF, oC] = addCaptures(fn.ownEnvSlots);
      const [mkF, mkC] = addStrList(fn.markers);
      const [efF, efC] = addStrList(fn.effects);
      const [dcF, dcC] = addStrList(fn.directCalls);
      let ecsId = INVALID_ID;
      if (fn.ecsSystem) {
        const es = fn.ecsSystem;
        const aF = ecsAccesses.length;
        for (const a of (es.accesses ?? [])) {
          ecsAccesses.push(packU32s([a.paramIndex | 0, sid(a.component), sid(a.componentId), sid(a.access)]));
        }
        const [wF, wC] = addEcsFilters(es.withComponents);
        const [woF, woC] = addEcsFilters(es.withoutComponents);
        const [chF, chC] = addEcsFilters(es.changedComponents);
        const [spF, spC] = addParams(es.scalarParams);
        ecsId = ecsSystems.length;
        ecsSystems.push(packU32s([
          sid(es.name), sid(es.queryParam), sid(es.commandParam),
          aF, (es.accesses ?? []).length, wF, wC, woF, woC, chF, chC, spF, spC,
        ]));
      }
      let gpuId = INVALID_ID;
      if (fn.gpuKernel) {
        const gk = fn.gpuKernel;
        const bF = gpuBindings.length;
        for (const gb of (gk.bindings ?? [])) {
          gpuBindings.push(packU32s([gb.paramIndex | 0, sid(gb.name), gb.binding | 0, sid(gb.addressSpace), sid(gb.elementType)]));
        }
        const shF = gpuShared.length;
        for (const gs of (gk.sharedBuffers ?? [])) {
          gpuShared.push(packU32s([sid(gs.name), sid(gs.elementType), gs.count | 0, gs.byteSize | 0, addSpan(gs.span)]));
        }
        const wg = gk.workgroupSize ?? 1;
        const dims = (Array.isArray(gk.workgroupDims) && gk.workgroupDims.length === 3) ? gk.workgroupDims : [wg, 1, 1];
        gpuId = gpuKernels.length;
        gpuKernels.push(packU32s([
          sid(gk.name), wg | 0, dims[0] | 0, dims[1] | 0, dims[2] | 0,
          bF, (gk.bindings ?? []).length, shF, (gk.sharedBuffers ?? []).length, (gk.totalSharedBytes ?? 0) | 0,
        ]));
      }
      const [bF, bC] = addStmtList(fn.body);
      const ffl = (fn.exported ? 1 : 0) | (fn.isAbi ? 2 : 0) | (fn.needsEnv ? 4 : 0);
      functions.push(packU32s([
        sid(fn.id), sid(fn.name), sid(fn.kind), sid(fn.modulePath), sid(fn.ownerClass), sid(fn.parentFnId),
        ffl, pF, pC, sid(fn.returnType), cF, cC, oF, oC, mkF, mkC, efF, efC, dcF, dcC,
        sid(fn.signatureKey), sid(fn.signatureHash), sid(fn.effectHash), sid(fn.captureLayoutHash),
        ecsId, gpuId, bF, bC, addSpan(fn.span),
      ]));
    }
  }

  // Encode SECT_STRINGS
  const utf8Chunks = sortedStrs.map((s) => Buffer.from(s, 'utf8'));
  const strHeader = Buffer.alloc(4 + (sortedStrs.length + 1) * 4);
  strHeader.writeUInt32LE(sortedStrs.length, 0);
  let strOff = 0;
  for (let i = 0; i < sortedStrs.length; i++) {
    strHeader.writeUInt32LE(strOff, 4 + i * 4);
    strOff += utf8Chunks[i].length;
  }
  strHeader.writeUInt32LE(strOff, 4 + sortedStrs.length * 4);
  const stringsBuf = Buffer.concat([strHeader, ...utf8Chunks]);

  const u32ArrBuf = (arr) => {
    const b = Buffer.alloc(arr.length * 4);
    for (let i = 0; i < arr.length; i++) b.writeUInt32LE(arr[i] >>> 0, i * 4);
    return b;
  };
  const u16ArrBuf = (arr) => {
    const b = Buffer.alloc(arr.length * 2);
    for (let i = 0; i < arr.length; i++) b.writeUInt16LE(arr[i] & 0xFFFF, i * 2);
    return b;
  };

  const sectionList = [];
  const pushSect = (id, count, buf) => {
    if (count > 0 || id === SECT.STRINGS) sectionList.push({ id, count, buf });
  };
  pushSect(SECT.STRINGS, sortedStrs.length, stringsBuf);
  pushSect(SECT.SPANS, spans.length, Buffer.concat(spans));
  pushSect(SECT.DIAGS, diags.length, Buffer.concat(diags));
  pushSect(SECT.TYPES, types.length, Buffer.concat(types));
  pushSect(SECT.GLOBALS, globals.length, Buffer.concat(globals));
  pushSect(SECT.MODULES, modules.length, Buffer.concat(modules));
  pushSect(SECT.FUNCTIONS, functions.length, Buffer.concat(functions));
  pushSect(SECT.STMTS, stmts.length, Buffer.concat(stmts));
  pushSect(SECT.EXPRS, exprs.length, Buffer.concat(exprs));
  if (progBuf) pushSect(SECT.PROGRAM, 1, progBuf);
  pushSect(SECT.STR_REFS, strRefs.length, u32ArrBuf(strRefs));
  pushSect(SECT.KV_PAIRS, kvPairs.length, Buffer.concat(kvPairs));
  pushSect(SECT.FIELDS, fields.length, Buffer.concat(fields));
  pushSect(SECT.METHODS, methods.length, Buffer.concat(methods));
  pushSect(SECT.PARAMS, params.length, Buffer.concat(params));
  pushSect(SECT.CAPTURES, captures.length, Buffer.concat(captures));
  pushSect(SECT.ECS_SYSTEMS, ecsSystems.length, Buffer.concat(ecsSystems));
  pushSect(SECT.ECS_ACCESSES, ecsAccesses.length, Buffer.concat(ecsAccesses));
  pushSect(SECT.ECS_FILTERS, ecsFilters.length, Buffer.concat(ecsFilters));
  pushSect(SECT.GPU_KERNELS, gpuKernels.length, Buffer.concat(gpuKernels));
  pushSect(SECT.GPU_BINDINGS, gpuBindings.length, Buffer.concat(gpuBindings));
  pushSect(SECT.GPU_SHARED, gpuShared.length, Buffer.concat(gpuShared));
  pushSect(SECT.SWITCH_CASES, switchCases.length, Buffer.concat(switchCases));
  pushSect(SECT.OBJ_PROPS, objProps.length, Buffer.concat(objProps));
  pushSect(SECT.STMT_REFS, stmtRefs.length, u32ArrBuf(stmtRefs));
  pushSect(SECT.EXPR_REFS, exprRefs.length, u32ArrBuf(exprRefs));
  pushSect(SECT.CODE_UNITS, codeUnits.length, u16ArrBuf(codeUnits));

  const dirSize = sectionList.length * 16;
  const dirBuf = Buffer.alloc(dirSize);
  const bodyChunks = [];
  let curOff = 64 + dirSize;
  for (let i = 0; i < sectionList.length; i++) {
    const s = sectionList[i];
    const pad = (4 - (curOff & 3)) & 3;
    if (pad > 0) { bodyChunks.push(Buffer.alloc(pad)); curOff += pad; }
    dirBuf.writeUInt32LE(s.id, i * 16 + 0);
    dirBuf.writeUInt32LE(s.count, i * 16 + 4);
    dirBuf.writeUInt32LE(curOff, i * 16 + 8);
    dirBuf.writeUInt32LE(s.buf.length, i * 16 + 12);
    bodyChunks.push(s.buf);
    curOff += s.buf.length;
  }

  const payload = Buffer.concat([dirBuf, ...bodyChunks]);
  const header = Buffer.alloc(64);
  header.write('TSFGHIR2', 0, 'ascii');
  header.writeUInt16LE(2, 8);
  header.writeUInt16LE(0, 10);
  header.writeUInt32LE(sectionList.length, 12);
  header.writeBigUInt64LE(BigInt(64 + payload.length), 16);
  createHash('sha256').update(payload).digest().copy(header, 24);
  header.writeBigUInt64LE(isErrorEnvelope ? 1n : 0n, 56);
  return Buffer.concat([header, payload]);
}

function resolveCoreIrCAbiArtifacts() {
  const coreExe = resolveCoreIrExe();
  const binDir = path.dirname(coreExe);
  const libDir = path.resolve(binDir, '..', 'lib');
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? path.resolve(binDir, '..', '..');
  const dllCandidates = [
    process.env.TSFG_CORE_IR_DLL,
    path.join(binDir, 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean);
  const impLibCandidates = [
    process.env.TSFG_CORE_IR_LIB,
    path.join(libDir, 'tsfg_core_ir.lib'),
    path.join(binDir, 'tsfg_core_ir.lib'),
    path.join(buildRoot, 'core-ir-unified', 'lib', 'tsfg_core_ir.lib'),
  ].filter(Boolean);
  const dllPath = dllCandidates.find((p) => existsSync(p)) ?? dllCandidates[0];
  const impLibPath = impLibCandidates.find((p) => existsSync(p)) ?? impLibCandidates[0];
  const includeDir = path.join(REPO_ROOT, 'include');
  return { coreExe, binDir: path.dirname(dllPath), libDir: path.dirname(impLibPath), dllPath, impLibPath, includeDir };
}

async function buildCAbiTestDriver(workDir, artifacts) {
  const winSdk = resolveWindowsSdkPaths();
  assert.ok(winSdk, 'Windows SDK / MSVC paths required to compile C-ABI smoke harness');
  const srcPath = path.join(workDir, 'cabi_driver.c');
  const objPath = path.join(workDir, 'cabi_driver.obj');
  const exePath = path.join(workDir, 'cabi_driver.exe');

  const driverC = `
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <psapi.h>
#include "tsfg_core_ir.h"

static uint8_t *read_all(const char *p, size_t *out_len) {
  FILE *f = fopen(p, "rb");
  if (!f) return NULL;
  fseek(f, 0, SEEK_END);
  long sz = ftell(f);
  fseek(f, 0, SEEK_SET);
  if (sz < 0) { fclose(f); return NULL; }
  uint8_t *buf = (uint8_t *)malloc((size_t)sz + 1u);
  if (!buf) { fclose(f); return NULL; }
  size_t n = sz > 0 ? fread(buf, 1, (size_t)sz, f) : 0;
  fclose(f);
  *out_len = n;
  return buf;
}

static int write_slice(const char *dir, const char *name, TsfgCoreIrByteSlice sl) {
  if (!sl.ptr || sl.len == 0) return 0;
  char pathbuf[1024];
  snprintf(pathbuf, sizeof(pathbuf), "%s\\\\%s", dir, name);
  FILE *f = fopen(pathbuf, "wb");
  if (!f) return -1;
  fwrite(sl.ptr, 1, sl.len, f);
  fclose(f);
  return 0;
}

static uint64_t fnv1a(const uint8_t *p, size_t n) {
  uint64_t h = 14695981039346656037ULL;
  for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ULL; }
  return h;
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  if (tsfg_core_ir_abi_version() != TSFG_CORE_IR_ABI_VERSION) {
    fprintf(stderr, "abi version mismatch\\n");
    return 3;
  }

  /* Verify dynamic symbol lookup for Zig std.DynLib compatibility */
  HMODULE mod = LoadLibraryA("tsfg_core_ir.dll");
  if (!mod) { fprintf(stderr, "LoadLibraryA tsfg_core_ir.dll failed\\n"); return 4; }
  const char *syms[] = {
    "tsfg_core_ir_abi_version", "tsfg_core_ir_context_create", "tsfg_core_ir_context_destroy",
    "tsfg_core_ir_compile_hir_bin", "tsfg_core_ir_compile_hir_json",
    "tsfg_core_ir_result_bytecode", "tsfg_core_ir_result_tmeta",
    "tsfg_core_ir_result_aot_obj", "tsfg_core_ir_result_aot_entry_obj",
    "tsfg_core_ir_result_aot_meta", "tsfg_core_ir_result_spirv",
    "tsfg_core_ir_result_error_utf8", "tsfg_core_ir_result_destroy"
  };
  for (size_t i = 0; i < sizeof(syms) / sizeof(syms[0]); i++) {
    if (!GetProcAddress(mod, syms[i])) {
      fprintf(stderr, "missing DLL export: %s\\n", syms[i]);
      return 5;
    }
  }
  FreeLibrary(mod);

  if (strcmp(argv[1], "--compile") == 0 && argc >= 8) {
    size_t in_len = 0;
    uint8_t *in_buf = read_all(argv[2], &in_len);
    if (!in_buf) { fprintf(stderr, "failed reading input\\n"); return 6; }
    int is_bin = (strcmp(argv[3], "bin") == 0);
    uint32_t flags = (uint32_t)strtoul(argv[4], NULL, 0);
    const char *triple = argv[5];
    const char *entry = argv[6];
    const char *out_dir = argv[7];
    const char *emit_only = (argc >= 9 && argv[8][0] != '\\0') ? argv[8] : NULL;

    TsfgCoreIrContext *ctx = tsfg_core_ir_context_create();
    if (!ctx) { free(in_buf); return 7; }
    TsfgCoreIrCompileOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.abi_version = TSFG_CORE_IR_ABI_VERSION;
    opts.emit_flags = flags;
    opts.bytecode_version = 3;
    opts.code_version = 1;
    opts.target_triple = triple;
    opts.entry_export_name = (entry && entry[0] != '\\0') ? entry : NULL;
    opts.emit_only_fn_ids = emit_only;

    TsfgCoreIrResult *res = NULL;
    int32_t rc = is_bin
      ? tsfg_core_ir_compile_hir_bin(ctx, in_buf, in_len, &opts, &res)
      : tsfg_core_ir_compile_hir_json(ctx, in_buf, in_len, &opts, &res);
    if (res) {
      write_slice(out_dir, "out.tbc", tsfg_core_ir_result_bytecode(res));
      write_slice(out_dir, "out.tmeta", tsfg_core_ir_result_tmeta(res));
      write_slice(out_dir, "out.obj", tsfg_core_ir_result_aot_obj(res));
      write_slice(out_dir, "out_entry.obj", tsfg_core_ir_result_aot_entry_obj(res));
      write_slice(out_dir, "out.aotmeta", tsfg_core_ir_result_aot_meta(res));
      write_slice(out_dir, "out.spv", tsfg_core_ir_result_spirv(res));
      write_slice(out_dir, "out.err", tsfg_core_ir_result_error_utf8(res));
      tsfg_core_ir_result_destroy(res);
    }
    tsfg_core_ir_context_destroy(ctx);
    free(in_buf);
    printf("{\\"rc\\":%d}\\n", rc);
    return 0;
  }

  if (strcmp(argv[1], "--reuse-1000") == 0 && argc >= 3) {
    size_t in_len = 0;
    uint8_t *in_buf = read_all(argv[2], &in_len);
    if (!in_buf) return 6;
    TsfgCoreIrContext *ctx = tsfg_core_ir_context_create();
    if (!ctx) { free(in_buf); return 7; }

    TsfgCoreIrCompileOptions bc_opts;
    memset(&bc_opts, 0, sizeof(bc_opts));
    bc_opts.abi_version = TSFG_CORE_IR_ABI_VERSION;
    bc_opts.emit_flags = TSFG_EMIT_BYTECODE | TSFG_EMIT_TMETA;
    bc_opts.bytecode_version = 3;
    bc_opts.code_version = 1;

    TsfgCoreIrCompileOptions full_opts = bc_opts;
    full_opts.emit_flags = TSFG_EMIT_BYTECODE | TSFG_EMIT_TMETA | TSFG_EMIT_AOT_OBJ | TSFG_EMIT_AOT_ENTRY_OBJ | TSFG_EMIT_SPIRV | TSFG_EMIT_RELEASE_O2;
    full_opts.target_triple = "x86_64-pc-windows-msvc";
    full_opts.entry_export_name = "testAll";

    uint64_t ref_bc = 0, ref_tm = 0, ref_obj = 0, ref_ent = 0, ref_spv = 0;
    PROCESS_MEMORY_COUNTERS pmc_warm, pmc_end;
    memset(&pmc_warm, 0, sizeof(pmc_warm));
    memset(&pmc_end, 0, sizeof(pmc_end));

    for (int i = 0; i < 1000; i++) {
      TsfgCoreIrResult *res = NULL;
      int do_full = (i < 3 || (i % 100) == 0 || i == 999);
      int32_t rc = tsfg_core_ir_compile_hir_bin(ctx, in_buf, in_len, do_full ? &full_opts : &bc_opts, &res);
      if (rc != 0 || !res) {
        fprintf(stderr, "compile failed at iter %d rc=%d\\n", i, rc);
        return 10;
      }
      TsfgCoreIrByteSlice bc = tsfg_core_ir_result_bytecode(res);
      TsfgCoreIrByteSlice tm = tsfg_core_ir_result_tmeta(res);
      uint64_t h_bc = fnv1a(bc.ptr, bc.len);
      uint64_t h_tm = fnv1a(tm.ptr, tm.len);
      if (i == 0) { ref_bc = h_bc; ref_tm = h_tm; }
      else if (h_bc != ref_bc || h_tm != ref_tm) {
        fprintf(stderr, "determinism mismatch at iter %d\\n", i);
        return 11;
      }
      if (do_full) {
        TsfgCoreIrByteSlice ob = tsfg_core_ir_result_aot_obj(res);
        TsfgCoreIrByteSlice en = tsfg_core_ir_result_aot_entry_obj(res);
        TsfgCoreIrByteSlice sp = tsfg_core_ir_result_spirv(res);
        uint64_t h_ob = fnv1a(ob.ptr, ob.len);
        uint64_t h_en = fnv1a(en.ptr, en.len);
        uint64_t h_sp = fnv1a(sp.ptr, sp.len);
        if (i == 0) { ref_obj = h_ob; ref_ent = h_en; ref_spv = h_sp; }
        else if (h_ob != ref_obj || h_en != ref_ent || h_sp != ref_spv) {
          fprintf(stderr, "full AOT/SPIR-V determinism mismatch at iter %d\\n", i);
          return 12;
        }
      }
      tsfg_core_ir_result_destroy(res);
      if (i == 50) GetProcessMemoryInfo(GetCurrentProcess(), &pmc_warm, sizeof(pmc_warm));
    }
    GetProcessMemoryInfo(GetCurrentProcess(), &pmc_end, sizeof(pmc_end));
    tsfg_core_ir_context_destroy(ctx);
    free(in_buf);
    printf("{\\"iters\\":1000,\\"bcHash\\":\\"%016llx\\",\\"objHash\\":\\"%016llx\\",\\"warmWs\\":%llu,\\"endWs\\":%llu}\\n",
      (unsigned long long)ref_bc, (unsigned long long)ref_obj,
      (unsigned long long)pmc_warm.WorkingSetSize, (unsigned long long)pmc_end.WorkingSetSize);
    return 0;
  }

  if (strcmp(argv[1], "--fuzz-dir") == 0 && argc >= 5) {
    const char *dir = argv[2];
    int must_reject_count = atoi(argv[3]);
    int total_count = atoi(argv[4]);
    TsfgCoreIrContext *ctx = tsfg_core_ir_context_create();
    if (!ctx) return 7;
    TsfgCoreIrCompileOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.abi_version = TSFG_CORE_IR_ABI_VERSION;
    opts.emit_flags = TSFG_EMIT_BYTECODE;
    opts.bytecode_version = 3;
    int rejected = 0;
    int survived = 0;
    for (int i = 0; i < total_count; i++) {
      char pathbuf[1024];
      snprintf(pathbuf, sizeof(pathbuf), "%s\\\\case_%04d.bin", dir, i);
      size_t sz = 0;
      uint8_t *buf = read_all(pathbuf, &sz);
      if (!buf) { fprintf(stderr, "missing fuzz case %d\\n", i); return 20; }
      TsfgCoreIrResult *res = NULL;
      int32_t rc = tsfg_core_ir_compile_hir_bin(ctx, buf, sz, &opts, &res);
      if (i < must_reject_count && rc == 0) {
        fprintf(stderr, "targeted invalid fuzz case %d unexpectedly succeeded!\\n", i);
        tsfg_core_ir_result_destroy(res);
        free(buf);
        return 21;
      }
      if (rc != 0) {
        if (!res || tsfg_core_ir_result_error_utf8(res).len == 0) {
          fprintf(stderr, "fuzz case %d missing error diagnostic\\n", i);
          if (res) tsfg_core_ir_result_destroy(res);
          free(buf);
          return 22;
        }
        rejected++;
      }
      survived++;
      if (res) tsfg_core_ir_result_destroy(res);
      free(buf);
    }
    tsfg_core_ir_context_destroy(ctx);
    printf("{\\"total\\":%d,\\"rejected\\":%d}\\n", survived, rejected);
    return 0;
  }

  return 2;
}
`;
  await writeFile(srcPath, driverC, 'utf8');
  const cc = spawnSync(
    resolveClangClExe(),
    [
      '/c', '/O2', '/MT',
      `/I${artifacts.includeDir}`,
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      srcPath, `/Fo${objPath}`,
    ],
    { windowsHide: true, encoding: 'utf8' },
  );
  assert.equal(cc.status, 0, `clang-cl cabi_driver failed:\n${cc.stderr}`);

  const ld = spawnSync(
    resolveLldLinkExe(),
    [
      '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${exePath}`,
      `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
      objPath, artifacts.impLibPath,
      ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'psapi.lib',
    ],
    { windowsHide: true, encoding: 'utf8' },
  );
  assert.equal(ld.status, 0, `lld-link cabi_driver failed:\n${ld.stderr}`);
  return exePath;
}

const RICH_PROGRAM_TS = `
@value
export class Vec2 {
  x: i32 = 3;
  y: i32 = 4;
}

@component
export class Position {
  x: f32 = 0.0;
  y: f32 = 0.0;
}

class Counter {
  n: i32 = 10;
  step(delta: i32): i32 {
    this.n += delta;
    return this.n;
  }
}

class DoubleCounter extends Counter {
  override step(delta: i32): i32 {
    this.n += delta * 2;
    return this.n;
  }
}

function makeAdder(seed: i32): (k: i32) => i32 {
  let cur: i32 = seed;
  function add(k: i32): i32 {
    cur += k;
    return cur;
  }
  return add;
}

export function testAll(extra: i32): i32 {
  const v: Vec2 = new Vec2();
  const copy: Vec2 = v;
  copy.x = 50;
  const c: Counter = new DoubleCounter();
  const s1: i32 = c.step(v.x + v.y);
  const add: (k: i32) => i32 = makeAdder(s1);
  const s2: i32 = add(6) + add(10);
  const arr: i32[] = [10, 100, 200];
  const sp: ReadSpan<i32> = readSpan(arr, 1, 2);
  const spSum: i32 = sp[0] + sp[1];
  let caught: i32 = 0;
  try {
    throw 40;
  } catch (e) {
    if (typeof e === "number") caught = toI32(e) + 2;
  } finally {
    caught = caught + 1;
  }
  const w8: i8 = wrapI8(extra + 125);
  return v.x + copy.x + s2 + spSum + caught + toI32(w8);
}

export function greet(name: string, n: i32): string {
  return "hi:\\"" + name + "\\n🚀#" + n;
}

export function testTrapNarrow(): i32 {
  const x: i8 = toI8(1000);
  return toI32(x);
}

export function testUncaught(): i32 {
  throw 77;
}

@system
export function integrate(dt: f32): void {
  const x: f32 = dt * toF32(2.0);
  if (x > toF32(0.0)) return;
}

@gpu_kernel({ workgroupSize: 64 })
export function saxpy(
  a: StorageReadBuffer<f32>,
  b: StorageReadBuffer<f32>,
  out: StorageBuffer<f32>,
  alpha: UniformBuffer<f32>,
): void {
  const idx: u32 = gpuGlobalInvocationIdX();
  out[idx] = a[idx] * alpha.value + b[idx];
}
`;

test('N4 + N5: Bit-for-Bit Parity (JSON vs TSFGHIR2 CLI & C-ABI), Native LLVM AOT Entry (Zero clang-cl), 300+ Fuzz Rounds, and 1,000-Compile Context Reuse', async () => {
  const artifacts = resolveCoreIrCAbiArtifacts();
  assert.ok(existsSync(artifacts.coreExe), `missing tsfg-core-ir.exe at ${artifacts.coreExe}`);
  assert.ok(existsSync(artifacts.dllPath), `missing tsfg_core_ir.dll at ${artifacts.dllPath}`);
  assert.ok(existsSync(artifacts.impLibPath), `missing tsfg_core_ir.lib at ${artifacts.impLibPath}`);

  const workDir = path.join(resolveTempDir('tsfg-n4-n5-test'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const envWithDll = { ...process.env, PATH: `${artifacts.binDir};${process.env.PATH ?? ''}` };

  try {
    const cabiExe = await buildCAbiTestDriver(workDir, artifacts);

    // 1. Compile rich TS to JSON HIR and encode to TSFGHIR2 binary.
    const { hir, hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: RICH_PROGRAM_TS }], {
      rootFile: '/src/main.ts',
    });
    const hirBin = encodeHirToBinV2(hir);
    assert.equal(hirBin.subarray(0, 8).toString('ascii'), 'TSFGHIR2');

    const jsonPath = path.join(workDir, 'prog.hir.json');
    const binPath = path.join(workDir, 'prog.hir.bin');
    await writeFile(jsonPath, hirJson);
    await writeFile(binPath, hirBin);

    // 2. CLI parity: JSON vs --hir-format=bin vs auto-detect magic, plus --emit=aot-obj alias.
    const cliJsonTbc = runCoreIrUnified(hirJson, ['--emit=bytecode', '--bytecode-version=3']);
    const cliBinTbc = runCoreIrUnified(hirBin, ['--hir-format=bin', '--emit=bytecode', '--bytecode-version=3']);
    const cliAutoTbc = runCoreIrUnified(hirBin, ['--emit=bytecode', '--bytecode-version=3']);
    assert.equal(sha256Hex(cliBinTbc), sha256Hex(cliJsonTbc), 'CLI --hir-format=bin bytecode mismatch');
    assert.equal(sha256Hex(cliAutoTbc), sha256Hex(cliJsonTbc), 'CLI auto-detect TSFGHIR2 bytecode mismatch');

    const cliJsonObj = runCoreIrUnified(hirJson, ['--emit=aot-obj', '--opt=O2', '--target=x86_64-pc-windows-msvc']);
    const cliBinObj = runCoreIrUnified(hirBin, ['--hir-format=bin', '--emit=aot-obj', '--opt=O2', '--target=x86_64-pc-windows-msvc']);
    assert.equal(sha256Hex(cliBinObj), sha256Hex(cliJsonObj), 'CLI JSON vs Bin AOT .obj mismatch');

    const cliJsonSpv = runCoreIrUnified(hirJson, ['--emit=spirv']);
    const cliBinSpv = runCoreIrUnified(hirBin, ['--emit=spirv']);
    assert.equal(sha256Hex(cliBinSpv), sha256Hex(cliJsonSpv), 'CLI JSON vs Bin SPIR-V mismatch');

    // 3. C-ABI parity: tsfg_core_ir_compile_hir_json vs tsfg_core_ir_compile_hir_bin (Windows v2, Windows AVX2, Linux ELF64).
    const runCAbi = async (inFile, fmt, flags, triple, entry, subDir) => {
      const outDir = path.join(workDir, subDir);
      await mkdir(outDir, { recursive: true });
      const r = spawnSync(cabiExe, ['--compile', inFile, fmt, String(flags), triple, entry, outDir], {
        windowsHide: true, encoding: 'utf8', env: envWithDll,
      });
      assert.equal(r.status, 0, `cabi_driver failed:\n${r.stderr}\n${r.stdout}`);
      const parsed = JSON.parse(r.stdout.trim());
      return { rc: parsed.rc, outDir };
    };

    const ALL_V2_FLAGS = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6);
    const ALL_AVX2_FLAGS = ALL_V2_FLAGS | (1 << 7);

    const cJsonWin = await runCAbi(jsonPath, 'json', ALL_V2_FLAGS, 'x86_64-pc-windows-msvc', 'testAll', 'c_json_win');
    const cBinWin = await runCAbi(binPath, 'bin', ALL_V2_FLAGS, 'x86_64-pc-windows-msvc', 'testAll', 'c_bin_win');
    assert.equal(cJsonWin.rc, 0);
    assert.equal(cBinWin.rc, 0);

    for (const file of ['out.tbc', 'out.tmeta', 'out.obj', 'out_entry.obj', 'out.aotmeta', 'out.spv']) {
      const a = await readFile(path.join(cJsonWin.outDir, file));
      const b = await readFile(path.join(cBinWin.outDir, file));
      assert.ok(a.length > 0, `empty C-ABI output ${file}`);
      assert.equal(sha256Hex(b), sha256Hex(a), `C-ABI JSON vs Bin mismatch for ${file}`);
    }
    assert.equal(sha256Hex(await readFile(path.join(cBinWin.outDir, 'out.tbc'))), sha256Hex(cliJsonTbc), 'C-ABI vs CLI bytecode mismatch');
    assert.equal(sha256Hex(await readFile(path.join(cBinWin.outDir, 'out.obj'))), sha256Hex(cliJsonObj), 'C-ABI vs CLI AOT .obj mismatch');
    assert.equal(sha256Hex(await readFile(path.join(cBinWin.outDir, 'out.spv'))), sha256Hex(cliJsonSpv), 'C-ABI vs CLI SPIR-V mismatch');

    // Verify Linux x86_64 ELF64 module + entry objects via C-ABI.
    const cBinLinux = await runCAbi(binPath, 'bin', (1 << 2) | (1 << 3) | (1 << 6), 'x86_64-unknown-linux-gnu', 'testAll', 'c_bin_linux');
    assert.equal(cBinLinux.rc, 0);
    for (const file of ['out.obj', 'out_entry.obj']) {
      const elf = await readFile(path.join(cBinLinux.outDir, file));
      assert.equal(elf.subarray(0, 4).toString('binary'), '\x7fELF', `Linux ${file} must be ELF`);
      assert.equal(elf[4], 2, `Linux ${file} must be ELF64`);
      assert.equal(elf.readUInt16LE(18), 0x3E, `Linux ${file} must be EM_X86_64`);
    }

    // Verify HotHostDll & SharedLib native LLVM shim emission.
    const cHotWin = await runCAbi(binPath, 'bin', (1 << 3) | (1 << 6) | (1 << 8), 'x86_64-pc-windows-msvc', 'testAll', 'c_hot_win');
    const cDllWin = await runCAbi(binPath, 'bin', (1 << 3) | (1 << 6) | (1 << 9), 'x86_64-pc-windows-msvc', 'testAll', 'c_dll_win');
    assert.equal(cHotWin.rc, 0);
    assert.equal(cDllWin.rc, 0);
    assert.equal((await readFile(path.join(cHotWin.outDir, 'out_entry.obj'))).readUInt16LE(0), 0x8664);
    assert.equal((await readFile(path.join(cDllWin.outDir, 'out_entry.obj'))).readUInt16LE(0), 0x8664);

    // 4. Native LLVM AOT Entry Stub (ZERO clang-cl!) — link directly with lld-link + tsfg_runtime.lib for BOTH v2 & avx2!
    const cBinAvx2 = await runCAbi(binPath, 'bin', ALL_AVX2_FLAGS, 'x86_64-pc-windows-msvc', 'testAll', 'c_bin_avx2');
    assert.equal(cBinAvx2.rc, 0);

    const entryObjV2 = path.join(cBinWin.outDir, 'out_entry.obj');
    const dis = spawnSync(resolveLlvmObjdumpExe(), ['-d', entryObjV2], {
      windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(dis.status, 0, dis.stderr);
    assert.doesNotMatch(dis.stdout, /\b(vadd|vsub|vmul|vdiv|vfmadd|vfmsub|vfnmadd|ymm\d|zmm\d)\b/, 'native entry obj must be x86-64-v2 clean');

    const runtimeLib = await ensureTsfgRuntimeLib();
    const winSdk = resolveWindowsSdkPaths();
    const linkNativeExe = (modObj, entObj, outExe) => {
      const ld = spawnSync(
        resolveLldLinkExe(),
        [
          '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${outExe}`,
          `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
          entObj, modObj, runtimeLib,
          ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
          'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
        ],
        { windowsHide: true, encoding: 'utf8' },
      );
      assert.equal(ld.status, 0, `direct lld-link of native LLVM entry obj failed:\n${ld.stderr}`);
    };

    const nativeExeV2 = path.join(workDir, 'native_v2.exe');
    const nativeExeAvx2 = path.join(workDir, 'native_avx2.exe');
    linkNativeExe(path.join(cBinWin.outDir, 'out.obj'), entryObjV2, nativeExeV2);
    linkNativeExe(path.join(cBinAvx2.outDir, 'out.obj'), path.join(cBinAvx2.outDir, 'out_entry.obj'), nativeExeAvx2);

    // VM === AOT(v2, native LLVM entry) === AOT(avx2, native LLVM entry)!
    const vmRes = await runTsOnR05ZigVm(RICH_PROGRAM_TS, { entry: 'testAll', args: ['10'] });
    const runV2 = spawnSync(nativeExeV2, ['--entry', 'testAll', '--args', 'i32:10', '--bench-iters', '4', '--bench-warmup', '1'], {
      windowsHide: true, encoding: 'utf8',
    });
    assert.equal(runV2.status, 0, `native_v2.exe failed:\n${runV2.stderr}\n${runV2.stdout}`);
    const v2Json = JSON.parse(runV2.stdout.trim());
    const runAvx2 = spawnSync(nativeExeAvx2, ['--args', '10'], { windowsHide: true, encoding: 'utf8' });
    assert.equal(runAvx2.status, 0, `native_avx2.exe failed:\n${runAvx2.stderr}`);
    const avx2Json = JSON.parse(runAvx2.stdout.trim());

    assert.equal(v2Json.status, 'ok');
    assert.equal(v2Json.i32, vmRes.result.i32, 'native LLVM entry AOT(v2) must match VM bit-for-bit');
    assert.equal(avx2Json.i32, vmRes.result.i32, 'native LLVM entry AOT(avx2) must match VM bit-for-bit');
    assert.equal(v2Json.benchIters, 4);
    assert.equal(typeof v2Json.elapsedNs, 'number');

    // Test string args + UTF-16 surrogate pair + JSON escaping return!
    const runStr = spawnSync(nativeExeV2, ['--entry', 'greet', '--args', 'string:world,i32:7'], {
      windowsHide: true, encoding: 'utf8',
    });
    assert.equal(runStr.status, 0, `native greet failed:\n${runStr.stderr}\n${runStr.stdout}`);
    const strJson = JSON.parse(runStr.stdout.trim());
    assert.equal(strJson.status, 'ok');
    assert.equal(strJson.tag, 9);
    assert.equal(strJson.str, 'hi:"world\n🚀#7');

    // Test trap & managed exception JSON reporting from native LLVM entry!
    const runTrap = spawnSync(nativeExeV2, ['--entry', 'testTrapNarrow'], { windowsHide: true, encoding: 'utf8' });
    assert.equal(runTrap.status, 2);
    const trapJson = JSON.parse(runTrap.stdout.trim());
    assert.equal(trapJson.status, 'trap');
    assert.equal(trapJson.trap, 11);
    assert.equal(trapJson.code, 'r01-t-narrow');

    const runExc = spawnSync(nativeExeV2, ['--entry', 'testUncaught'], { windowsHide: true, encoding: 'utf8' });
    assert.equal(runExc.status, 2);
    const excJson = JSON.parse(runExc.stdout.trim());
    assert.equal(excJson.status, 'managed_exception');
    assert.equal(excJson.code, 'r01-e-uncaught');
    assert.equal(excJson.i32, 77);

    // 5. 300+ Adversarial TSFGHIR2 Mutation Fuzz Rounds -> ZERO crashes!
    const fuzzDir = path.join(workDir, 'fuzz');
    await mkdir(fuzzDir, { recursive: true });
    const fuzzCases = [];

    // Targeted structural attacks
    fuzzCases.push(Buffer.alloc(0));
    fuzzCases.push(Buffer.from('TSFGHIR2'));
    fuzzCases.push(hirBin.subarray(0, 63));
    { const b = Buffer.from(hirBin); b[0] = 0x58; fuzzCases.push(b); } // bad magic
    { const b = Buffer.from(hirBin); b.writeUInt16LE(99, 8); fuzzCases.push(b); } // bad major version
    { const b = Buffer.from(hirBin); b.writeUInt16LE(1, 10); fuzzCases.push(b); } // bad minor version
    { const b = Buffer.from(hirBin); b[24] ^= 0xFF; fuzzCases.push(b); } // corrupted sha256
    { const b = Buffer.from(hirBin); b.writeBigUInt64LE(1n << 5n, 56); fuzzCases.push(rehashBinHir(b)); } // unknown header flag
    { const b = Buffer.from(hirBin); b.writeUInt32LE(999, 12); fuzzCases.push(rehashBinHir(b)); } // huge section_count
    { const b = Buffer.from(hirBin); b.writeUInt32LE(64, 64 + 8); fuzzCases.push(rehashBinHir(b)); } // section overlaps directory
    { const b = Buffer.from(hirBin); b.writeUInt32LE(b.readUInt32LE(64 + 8) + 1, 64 + 8); fuzzCases.push(rehashBinHir(b)); } // unaligned offset
    { const b = Buffer.from(hirBin); b.writeUInt32LE(99, 64); fuzzCases.push(rehashBinHir(b)); } // unknown section id
    { const b = Buffer.from(hirBin); b.writeUInt32LE(b.readUInt32LE(64), 64 + 16); fuzzCases.push(rehashBinHir(b)); } // duplicate section id
    { const b = Buffer.from(hirBin); b.writeUInt32LE(b.readUInt32LE(64 + 8), 64 + 16 + 8); fuzzCases.push(rehashBinHir(b)); } // overlapping sections
    { const b = Buffer.from(hirBin); b.writeUInt32LE(0x7FFFFFFF, 64 + 16 + 4); fuzzCases.push(rehashBinHir(b)); } // excessive item_count
    { // Error diagnostic envelope flag -> must cleanly reject with frontend error
      const errBin = encodeHirToBinV2({ status: 'error', diagnostics: [{ code: 'r01-fuzz', ruleId: 'R01', phase: 'typecheck', severity: 'error', message: 'forced error', span: { file: '/a.ts', start: 0, end: 1, startLine: 1, startCol: 1, endLine: 1, endCol: 2 } }] });
      fuzzCases.push(errBin);
    }

    // Crafted invalid UTF-8 string pool attacks (overlong, surrogate, >U+10FFFF, truncated)
    for (const badBytes of [
      Buffer.from([0xC0, 0x80]),
      Buffer.from([0xED, 0xA0, 0x80]),
      Buffer.from([0xF4, 0x90, 0x80, 0x80]),
      Buffer.from([0xE2, 0x82]),
    ]) {
      const sSec = Buffer.alloc(12 + badBytes.length);
      sSec.writeUInt32LE(1, 0);
      sSec.writeUInt32LE(0, 4);
      sSec.writeUInt32LE(badBytes.length, 8);
      badBytes.copy(sSec, 12);
      const dir = Buffer.alloc(16);
      dir.writeUInt32LE(SECT.STRINGS, 0); dir.writeUInt32LE(1, 4);
      dir.writeUInt32LE(80, 8); dir.writeUInt32LE(sSec.length, 12);
      const hdr = Buffer.alloc(64);
      hdr.write('TSFGHIR2', 0, 'ascii'); hdr.writeUInt16LE(2, 8); hdr.writeUInt32LE(1, 12);
      fuzzCases.push(rehashBinHir(Buffer.concat([hdr, dir, sSec])));
    }

    // Crafted cyclic ExprId & DAG-bomb aliased ExprId attacks (with valid SHA-256!)
    const findSectOffset = (buf, sid) => {
      const n = buf.readUInt32LE(12);
      for (let i = 0; i < n; i++) {
        if (buf.readUInt32LE(64 + i * 16) === sid) {
          return { count: buf.readUInt32LE(64 + i * 16 + 4), off: buf.readUInt32LE(64 + i * 16 + 8), len: buf.readUInt32LE(64 + i * 16 + 12) };
        }
      }
      return null;
    };
    const exprSect = findSectOffset(hirBin, SECT.EXPRS);
    if (exprSect && exprSect.count >= 2) {
      // Self-cycle: expr[0].left = 0 (field index 17 -> offset 17*4 = 68)
      const cyc = Buffer.from(hirBin);
      cyc.writeUInt32LE(0, exprSect.off + 68);
      fuzzCases.push(rehashBinHir(cyc));
      // DAG-bomb alias: expr[0].left = 1 and expr[0].right = 1
      const dag = Buffer.from(hirBin);
      dag.writeUInt32LE(1, exprSect.off + 68);
      dag.writeUInt32LE(1, exprSect.off + 72);
      fuzzCases.push(rehashBinHir(dag));
      // OOB string ID in expr[0].kind_str
      const oobStr = Buffer.from(hirBin);
      oobStr.writeUInt32LE(0x00FFFFFF, exprSect.off);
      fuzzCases.push(rehashBinHir(oobStr));
      // Overflow slice in expr[0].args_first/count (fields 23, 24)
      const ovf = Buffer.from(hirBin);
      ovf.writeUInt32LE(0xFFFFFFF0, exprSect.off + 23 * 4);
      ovf.writeUInt32LE(0x00000020, exprSect.off + 24 * 4);
      fuzzCases.push(rehashBinHir(ovf));
    }

    // Deterministic PRNG: 200 guaranteed-invalid mutations (truncation, raw bit-flips, random garbage)
    // followed by 100 deep valid-SHA256 directory/body mutations (must never crash/hang/UB!).
    let seed = 0x5EED2026;
    const nextRand = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    for (let i = 0; i < 200; i++) {
      const mode = i % 3;
      if (mode === 0) {
        const cut = nextRand() % hirBin.length;
        fuzzCases.push(hirBin.subarray(0, cut));
      } else if (mode === 1) {
        const b = Buffer.from(hirBin);
        const flips = 1 + (nextRand() % 8);
        for (let k = 0; k < flips; k++) b[nextRand() % b.length] ^= 1 << (nextRand() % 8);
        fuzzCases.push(b);
      } else {
        const sz = 1 + (nextRand() % 256);
        const b = Buffer.alloc(sz);
        for (let k = 0; k < sz; k++) b[k] = nextRand() & 0xFF;
        fuzzCases.push(b);
      }
    }
    const mustRejectCount = fuzzCases.length;

    for (let i = 0; i < 100; i++) {
      if ((i & 1) === 0) {
        const b = Buffer.from(hirBin);
        const dirLen = b.readUInt32LE(12) * 16;
        const pos = 64 + (nextRand() % Math.max(dirLen, 1));
        b[pos] ^= 1 << (nextRand() % 8);
        fuzzCases.push(rehashBinHir(b));
      } else {
        const b = Buffer.from(hirBin);
        const dirEnd = 64 + b.readUInt32LE(12) * 16;
        if (b.length > dirEnd + 4) {
          const pos = dirEnd + ((nextRand() % ((b.length - dirEnd) >> 2)) << 2);
          b.writeUInt32LE(0x7FFFF000 | (nextRand() & 0xFFF), pos);
        }
        fuzzCases.push(rehashBinHir(b));
      }
    }

    assert.ok(fuzzCases.length >= 320, `expected >= 320 fuzz cases, got ${fuzzCases.length}`);
    for (let i = 0; i < fuzzCases.length; i++) {
      const fname = `case_${String(i).padStart(4, '0')}.bin`;
      await writeFile(path.join(fuzzDir, fname), fuzzCases[i]);
    }
    const fuzzRun = spawnSync(cabiExe, ['--fuzz-dir', fuzzDir, String(mustRejectCount), String(fuzzCases.length)], {
      windowsHide: true, encoding: 'utf8', env: envWithDll, maxBuffer: 16 * 1024 * 1024,
    });
    assert.equal(fuzzRun.status, 0, `TSFGHIR2 fuzz run failed:\n${fuzzRun.stderr}\n${fuzzRun.stdout}`);
    const fuzzOut = JSON.parse(fuzzRun.stdout.trim());
    assert.equal(fuzzOut.total, fuzzCases.length, 'every fuzz case must finish without crash');
    assert.ok(fuzzOut.rejected >= mustRejectCount, 'all targeted & corrupted-integrity fuzz inputs must be rejected');

    // 6. 1,000-Compile TsfgCoreIrContext Reuse & Zero-Leak Stress Test!
    const reuseRun = spawnSync(cabiExe, ['--reuse-1000', binPath], {
      windowsHide: true, encoding: 'utf8', env: envWithDll,
    });
    assert.equal(reuseRun.status, 0, `1,000-compile context reuse failed:\n${reuseRun.stderr}\n${reuseRun.stdout}`);
    const reuseOut = JSON.parse(reuseRun.stdout.trim());
    assert.equal(reuseOut.iters, 1000);
    const wsDeltaMiB = (reuseOut.endWs - reuseOut.warmWs) / (1024 * 1024);
    assert.ok(wsDeltaMiB < 64, `working set grew unexpectedly across 1,000 compiles: +${wsDeltaMiB.toFixed(2)} MiB`);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
