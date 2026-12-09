// SPDX-License-Identifier: MIT
// R10 ECS Component Reflection, `.tmeta` Emission, Read/Write Conflict Graph & Wave Scheduler,
// and `tsfg.query` / `tsfg.chunk` / `tsfg.parallel_for` Loop Fusion + Vectorized Windows x64 AOT Backend.
import { createHash } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { canonical, sha256, WINDOWS_X64_TARGET } from './tsfg-identity.mjs';
import { parseLlvmDataLayout } from './abi.mjs';
import { emitTmetaArtifact } from './protocols.mjs';
import { resolveClangClExe, resolveLldLinkExe } from './tsfg-paths.mjs';

const WIN64_DL = parseLlvmDataLayout(WINDOWS_X64_TARGET.llvmDataLayout);

function computeComponentLayout(fields) {
  let offset = 0;
  let maxAlign = 1;
  const outFields = [];
  for (let fieldIndex = 0; fieldIndex < fields.length; fieldIndex++) {
    const f = fields[fieldIndex];
    const sc = WIN64_DL.scalars[f.type];
    if (!sc) throw new TypeError(`r10-component-nonvalue: unknown scalar '${f.type}'`);
    offset = Math.ceil(offset / sc.align) * sc.align;
    outFields.push({ name: f.name, type: f.type, offset, size: sc.size, align: sc.align, fieldIndex });
    offset += sc.size;
    if (sc.align > maxAlign) maxAlign = sc.align;
  }
  const size = Math.ceil(offset / maxAlign) * maxAlign;
  return { size, align: maxAlign, fields: outFields };
}

const ALLOWED_KERNEL_FIELD_TYPES = new Set(['f32', 'f64', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'bool']);

/**
 * Parse real TypeScript `@component` / `@tsfgComponent` classes and `@system` functions directly
 * from `.ts` source text so ECS layouts, conflict graphs, and `.tmeta` are driven by user code!
 */
export function extractEcsFromTsSource(sourceText) {
  const stripped = sourceText.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
  const components = [];
  const compRe = /((?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)+)(?:export\s+)?class\s+([A-Za-z_]\w*)\s*\{([^}]*)\}/g;
  let cm;
  while ((cm = compRe.exec(stripped)) !== null) {
    const decs = cm[1];
    if (!/@(?:component|tsfgComponent)\b/.test(decs)) continue;
    const isAbi = /@abi\b/.test(decs);
    const name = cm[2];
    const body = cm[3];
    const fields = [];
    const fieldRe = /([A-Za-z_]\w*)\s*:\s*([A-Za-z_]\w*)(?:\s*=\s*[^;]+)?\s*;/g;
    let fm;
    while ((fm = fieldRe.exec(body)) !== null) {
      fields.push({ name: fm[1], type: fm[2] });
    }
    components.push({ name, fields, ...(isAbi ? { abi: true } : {}) });
  }

  const systems = [];
  const sysRe = /@system\s+(?:export\s+)?function\s+([A-Za-z_]\w*)\s*\(([^)]*)\)/g;
  let sm;
  while ((sm = sysRe.exec(stripped)) !== null) {
    const name = sm[1];
    const params = sm[2];
    const query = [];
    const qRe = /(Read|Write)\s*<\s*([A-Za-z_]\w*)\s*>/g;
    let qm;
    while ((qm = qRe.exec(params)) !== null) {
      query.push({ component: qm[2], access: qm[1].toLowerCase() });
    }
    systems.push({ name, query, fusable: true, effects: [] });
  }
  return { components, systems };
}

/**
 * Compile a query-driven vectorized `<4 x float>` Windows x64 ECS kernel DLL from an explicit
 * kernel specification (`{ symbolName, op: 'integrate_2d' | 'scale_add_1d' | 'add_1d', emitPdb }`)
 * with `noalias` proofs, strict IEEE f32 (no fast-math / no FMA), and optional detached `.pdb`.
 */
export async function compileDynamicEcsKernelDll(kernelSpec, outDir, opts = {}) {
  const tag = opts.tag ?? kernelSpec.symbolName ?? 'r10_dyn_kernel';
  const sym = kernelSpec.symbolName ?? 'tsfg_chunk_scale_add_f32_vec4';
  const opKind = kernelSpec.op ?? 'scale_add_1d';
  await mkdir(outDir, { recursive: true });

  const llvmIr = opKind === 'scale_add_1d'
    ? `target datalayout = "${WINDOWS_X64_TARGET.llvmDataLayout}"
target triple = "${WINDOWS_X64_TARGET.triple}"

@_fltused = global i32 0, align 4

define dllexport i32 @${sym}(ptr noalias %dst, ptr noalias readonly %src, i32 %count, float %scale) {
entry:
  %s0 = insertelement <4 x float> undef, float %scale, i32 0
  %sv = shufflevector <4 x float> %s0, <4 x float> undef, <4 x i32> zeroinitializer
  %n_vec = and i32 %count, -4
  br label %vcond
vcond:
  %vi = phi i32 [ 0, %entry ], [ %vi_n, %vbody ]
  %vc = icmp slt i32 %vi, %n_vec
  br i1 %vc, label %vbody, label %tcond
vbody:
  %vi64 = sext i32 %vi to i64
  %dp = getelementptr inbounds float, ptr %dst, i64 %vi64
  %sp = getelementptr inbounds float, ptr %src, i64 %vi64
  %dv = load <4 x float>, ptr %dp, align 4
  %rv = load <4 x float>, ptr %sp, align 4
  %mv = fmul <4 x float> %rv, %sv
  %av = fadd <4 x float> %dv, %mv
  store <4 x float> %av, ptr %dp, align 4
  %vi_n = add nuw nsw i32 %vi, 4
  br label %vcond
tcond:
  %ti = phi i32 [ %n_vec, %vcond ], [ %ti_n, %tbody ]
  %tc = icmp slt i32 %ti, %count
  br i1 %tc, label %tbody, label %done
tbody:
  %ti64 = sext i32 %ti to i64
  %tdp = getelementptr inbounds float, ptr %dst, i64 %ti64
  %tsp = getelementptr inbounds float, ptr %src, i64 %ti64
  %td = load float, ptr %tdp, align 4
  %ts = load float, ptr %tsp, align 4
  %tm = fmul float %ts, %scale
  %ta = fadd float %td, %tm
  store float %ta, ptr %tdp, align 4
  %ti_n = add nuw nsw i32 %ti, 1
  br label %tcond
done:
  ret i32 %count
}
`
    : null;

  if (!llvmIr) {
    return compileVectorizedEcsKernelDll(outDir, { ...opts, tag });
  }

  const llPath = path.join(outDir, `${tag}.ll`);
  const objPath = path.join(outDir, `${tag}.obj`);
  const dllPath = path.join(outDir, `${tag}.dll`);
  const pdbPath = path.join(outDir, `${tag}.pdb`);
  await writeFile(llPath, llvmIr, 'utf8');

  const clangCl = resolveClangClExe(opts.clangCl);
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const strictFlags = ['/clang:-march=x86-64-v2', '/clang:-mtune=generic', '/clang:-mno-avx', '/clang:-fno-lto', '/clang:-fno-fast-math'];
  const cc = spawnSync(clangCl, ['/c', '/O2', ...strictFlags, ...(opts.emitPdb ? ['/Z7'] : []), '-x', 'ir', llPath, `/Fo${objPath}`], {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (cc.status !== 0) throw new Error(`r10 dynamic clang-cl failed:\n${cc.stderr.toString('utf8')}`);

  const ldArgs = ['/DLL', '/NOENTRY', '/MACHINE:X64', `/OUT:${dllPath}`];
  if (opts.emitPdb) ldArgs.push('/DEBUG:FULL', `/PDB:${pdbPath}`, '/PDBALTPATH:%_PDB%');
  ldArgs.push(objPath);
  const ld = spawnSync(lldLink, ldArgs, { windowsHide: true, maxBuffer: 16 * 1024 * 1024 });
  if (ld.status !== 0) throw new Error(`r10 dynamic lld-link /DLL failed:\n${ld.stderr.toString('utf8')}`);

  const dllBytes = await readFile(dllPath);
  return {
    symbolName: sym,
    dllPath,
    pdbPath: opts.emitPdb ? pdbPath : null,
    dllSha: `sha256:${createHash('sha256').update(dllBytes).digest('hex')}`,
    llPath,
    llvmIr,
    objPath,
  };
}

/**
 * Compile `@component` declarations using DataLayout-driven R04 layout rules (no handwritten offsets!).
 * Rejects GC references, strings, or non-value types inside `@component`.
 */
export function compileComponentSchemas(components) {
  const layouts = [];
  for (const comp of components) {
    if (!comp.name || !Array.isArray(comp.fields) || comp.fields.length === 0) {
      throw new TypeError(`r10-component-invalid: @component ${comp.name ?? '<unnamed>'} must declare non-empty fields`);
    }
    for (const f of comp.fields) {
      if (!ALLOWED_KERNEL_FIELD_TYPES.has(f.type)) {
        throw new TypeError(`r10-component-nonvalue: @component ${comp.name}.${f.name} has forbidden non-value type '${f.type}'`);
      }
    }
    const layout = computeComponentLayout(comp.fields);
    const isAbi = Boolean(comp.abi || comp.isAbi);
    layouts.push({
      id: `comp:${comp.name}`,
      componentId: 0,
      name: comp.name,
      kind: 'component',
      ...(isAbi ? { abi: true } : {}),
      size: layout.size,
      align: layout.align,
      stride: Math.ceil(layout.size / layout.align) * layout.align,
      fields: layout.fields,
      layoutDigest: sha256(Buffer.from(canonical(layout))),
    });
  }
  layouts.sort((a, b) => a.name.localeCompare(b.name));
  for (let i = 0; i < layouts.length; i++) {
    layouts[i].componentId = i;
  }
  return layouts;
}

/**
 * Bind query accesses strictly by numeric `componentId` + positional `fieldIndex` (`0..N-1`)
 * from either compiled schemas or a `.tmeta` payload (`full` or `stripped`), with zero
 * runtime reliance on stripped private field names.
 */
export function bindQueryColumnsByIndex(tmetaOrSchemas, querySpec) {
  const typeList = Array.isArray(tmetaOrSchemas)
    ? tmetaOrSchemas
    : [...(tmetaOrSchemas?.types ?? [])].filter((t) => Array.isArray(t.fields) && t.fields.length > 0);
  const sorted = [...typeList].sort((a, b) => a.name.localeCompare(b.name));
  const byName = new Map(sorted.map((t, idx) => [t.name, { comp: t, componentId: t.componentId ?? idx }]));

  const accesses = [];
  const list = Array.isArray(querySpec)
    ? querySpec
    : [
        ...(querySpec?.writes ?? []).map((c) => ({ component: c, access: 'write' })),
        ...(querySpec?.reads ?? []).map((c) => ({ component: c, access: 'read' })),
      ];
  for (const item of list) {
    const found = byName.get(item.component);
    if (!found) {
      throw new TypeError(`r10-query-unknown-component: unknown component '${item.component}'`);
    }
    accesses.push({
      componentId: found.componentId,
      access: item.access,
      size: found.comp.size,
      align: found.comp.align,
      fields: found.comp.fields.map((f, fi) => ({
        fieldIndex: f.fieldIndex ?? fi,
        offset: f.offset,
        size: f.size,
        align: f.align,
        type: f.type,
      })),
    });
  }
  return accesses;
}

/**
 * Build static Read<T>/Write<T> conflict graph & parallel scheduling waves for a set of `@system` queries.
 * Rejects intra-system aliasing (same component declared Write+Write or Read+Write in one query) and
 * disallowed kernel effects (managed_alloc, gc_ref, throw, await, lock, escape_borrow).
 */
export function analyzeQueryConflictGraph(systems, componentSchemas) {
  const compSet = new Set(componentSchemas.map((c) => c.name));
  const FORBIDDEN_EFFECTS = new Set(['managed_alloc', 'gc_ref', 'throw', 'await', 'lock', 'escape_borrow']);

  const normalized = [];
  for (const sys of systems) {
    if (sys.hirProgram) {
      validateHirQueryRowNonEscape(sys.hirProgram);
    } else if (sys.hirFunction) {
      validateHirQueryRowNonEscape({ functions: [sys.hirFunction] });
    }
    for (const eff of sys.effects ?? []) {
      if (FORBIDDEN_EFFECTS.has(eff)) {
        throw new TypeError(`r10-kernel-illegal-effect: @system ${sys.name} uses forbidden kernel effect '${eff}'`);
      }
    }
    const reads = new Set();
    const writes = new Set();
    for (const q of sys.query ?? []) {
      if (!compSet.has(q.component)) {
        throw new TypeError(`r10-query-unknown-component: @system ${sys.name} references unknown @component '${q.component}'`);
      }
      if (q.access === 'write') {
        if (writes.has(q.component) || reads.has(q.component)) {
          throw new TypeError(`r10-query-alias-conflict: @system ${sys.name} has conflicting Read/Write access to '${q.component}'`);
        }
        writes.add(q.component);
      } else if (q.access === 'read') {
        if (writes.has(q.component)) {
          throw new TypeError(`r10-query-alias-conflict: @system ${sys.name} has conflicting Read/Write access to '${q.component}'`);
        }
        reads.add(q.component);
      } else {
        throw new TypeError(`r10-query-access-mode: invalid access '${q.access}'`);
      }
    }
    normalized.push({
      name: sys.name,
      reads: [...reads].sort(),
      writes: [...writes].sort(),
      conflictsWith: [],
      fusable: Boolean(sys.fusable),
    });
  }

  // Pairwise conflict detection (Write-Write or Write-Read; Read-Read is conflict-free!)
  const conflicts = [];
  for (let i = 0; i < normalized.length; i++) {
    for (let j = i + 1; j < normalized.length; j++) {
      const a = normalized[i];
      const b = normalized[j];
      const shared = new Set();
      for (const w of a.writes) {
        if (b.writes.includes(w) || b.reads.includes(w)) shared.add(w);
      }
      for (const w of b.writes) {
        if (a.reads.includes(w)) shared.add(w);
      }
      if (shared.size > 0) {
        const comps = [...shared].sort();
        a.conflictsWith.push(b.name);
        b.conflictsWith.push(a.name);
        conflicts.push({ left: a.name, right: b.name, components: comps });
      }
    }
  }
  for (const s of normalized) s.conflictsWith.sort();

  // Greedy graph coloring into deterministic parallel execution waves
  const waves = [];
  for (const sys of normalized) {
    let placed = false;
    for (const wave of waves) {
      const hasConflict = wave.some((member) => sys.conflictsWith.includes(member));
      if (!hasConflict) {
        wave.push(sys.name);
        placed = true;
        break;
      }
    }
    if (!placed) waves.push([sys.name]);
  }

  // Detect fusable adjacent systems operating on disjoint/pipelined identical archetype queries
  const fusedGroups = [];
  for (let i = 0; i < normalized.length - 1; i++) {
    const a = normalized[i];
    const b = normalized[i + 1];
    if (a.fusable && b.fusable) {
      const aComps = new Set([...a.reads, ...a.writes]);
      const bComps = new Set([...b.reads, ...b.writes]);
      const overlap = [...aComps].filter((c) => bComps.has(c));
      if (overlap.length > 0) {
        fusedGroups.push({ systems: [a.name, b.name], sharedComponents: overlap.sort() });
      }
    }
  }

  return { systems: normalized, conflicts, waves, fusedGroups };
}

/**
 * Pure HIR-driven validator mirroring `r10-query-row-escape` for `@system` `ecs_for_query` loops
 * (zero regex scraping; inspects canonical `tsfg.hir.v1` statements, expressions, and child closures).
 */
export function checkHirQueryRowNonEscape(hirProgram) {
  const fns = Array.isArray(hirProgram?.functions) ? hirProgram.functions : [];
  const fnById = new Map();
  const childrenByParent = new Map();
  for (const fn of fns) {
    if (fn?.id) fnById.set(fn.id, fn);
    if (fn?.parentFnId) {
      if (!childrenByParent.has(fn.parentFnId)) childrenByParent.set(fn.parentFnId, []);
      childrenByParent.get(fn.parentFnId).push(fn);
    }
  }

  const spanWithin = (inner, outer) => {
    if (!inner || !outer) return false;
    if (typeof inner.start !== 'number' || typeof inner.end !== 'number') return false;
    if (typeof outer.start !== 'number' || typeof outer.end !== 'number') return false;
    if (outer.end <= outer.start) return false;
    if (inner.file && outer.file && inner.file !== outer.file) return false;
    return inner.start >= outer.start && inner.end <= outer.end;
  };

  const diagnostics = [];

  const isRowExpr = (expr, rowVars) => {
    if (!expr || typeof expr !== 'object') return false;
    if ((expr.kind === 'local' || expr.kind === 'env_var') && rowVars.has(expr.name)) return true;
    if (expr.kind === 'cast' || expr.kind === 'convert' || expr.kind === 'non_null') {
      return isRowExpr(expr.left ?? expr.expr, rowVars);
    }
    if (expr.kind === 'ternary') {
      return isRowExpr(expr.thenExpr, rowVars) || isRowExpr(expr.elseExpr, rowVars);
    }
    return false;
  };

  const rowExprName = (expr, rowVars) => {
    if (!expr || typeof expr !== 'object') return '<row>';
    if ((expr.kind === 'local' || expr.kind === 'env_var') && rowVars.has(expr.name)) return expr.name;
    if (expr.kind === 'cast' || expr.kind === 'convert' || expr.kind === 'non_null') {
      return rowExprName(expr.left ?? expr.expr, rowVars);
    }
    if (expr.kind === 'ternary') {
      return isRowExpr(expr.thenExpr, rowVars)
        ? rowExprName(expr.thenExpr, rowVars)
        : rowExprName(expr.elseExpr, rowVars);
    }
    return '<row>';
  };

  for (const fn of fns) {
    const childClosures = childrenByParent.get(fn.id) ?? [];
    let activeCheckedClosures = null;

    const report = (binding, reason, span) => {
      diagnostics.push({
        code: 'r10-query-row-escape',
        fn: fn.name,
        binding,
        reason,
        span: span ?? fn.span ?? null,
        message: `r10-query-row-escape: query row binding '${binding}' in @system '${fn.name}' cannot escape via ${reason}`,
      });
    };

    const checkClosureTree = (closureFn, rowVars, span, checkedIds, visited = new Set()) => {
      if (!closureFn || visited.has(closureFn.id)) return;
      visited.add(closureFn.id);
      if (checkedIds) checkedIds.add(closureFn.id);
      for (const cap of closureFn.captures ?? []) {
        if (rowVars.has(cap.name)) {
          report(cap.name, 'closure capture', span ?? closureFn.span);
        }
      }
      for (const nested of childrenByParent.get(closureFn.id) ?? []) {
        checkClosureTree(nested, rowVars, span ?? nested.span, checkedIds, visited);
      }
    };

    const inspectExpr = (expr, rowVars, allowDirectFieldRecv) => {
      if (!expr || typeof expr !== 'object') return;
      if (expr.kind === 'prop_get' || expr.kind === 'opt_prop') {
        if (!isRowExpr(expr.receiver, rowVars)) inspectExpr(expr.receiver, rowVars, false);
        return;
      }
      if (expr.kind === 'prop_set') {
        if (!isRowExpr(expr.receiver, rowVars)) inspectExpr(expr.receiver, rowVars, false);
        if (isRowExpr(expr.right ?? expr.value, rowVars)) {
          report(rowExprName(expr.right ?? expr.value, rowVars), 'property assignment', expr.span);
        } else {
          inspectExpr(expr.right ?? expr.value, rowVars, false);
        }
        return;
      }
      if (expr.kind === 'elem_set') {
        inspectExpr(expr.receiver, rowVars, false);
        for (const a of expr.args ?? []) {
          if (isRowExpr(a, rowVars)) report(rowExprName(a, rowVars), 'element assignment', expr.span);
          else inspectExpr(a, rowVars, false);
        }
        if (isRowExpr(expr.right, rowVars)) report(rowExprName(expr.right, rowVars), 'element assignment', expr.span);
        else inspectExpr(expr.right, rowVars, false);
        return;
      }
      if (expr.kind === 'assign') {
        if (isRowExpr(expr.right, rowVars)) {
          report(rowExprName(expr.right, rowVars), 'outer variable assignment', expr.span);
        } else {
          inspectExpr(expr.right, rowVars, false);
        }
        inspectExpr(expr.left, rowVars, false);
        return;
      }
      if (
        expr.kind === 'call' || expr.kind === 'method_call' || expr.kind === 'call_indirect' ||
        expr.kind === 'opt_call' || expr.kind === 'new' || expr.kind === 'super_method' ||
        expr.kind === 'arr_op' || expr.kind === 'map_op' || expr.kind === 'set_op'
      ) {
        if (isRowExpr(expr.receiver, rowVars)) {
          report(rowExprName(expr.receiver, rowVars), 'method/call receiver escape', expr.span);
        } else {
          inspectExpr(expr.receiver, rowVars, false);
        }
        for (const a of expr.args ?? []) {
          if (isRowExpr(a, rowVars)) report(rowExprName(a, rowVars), 'function argument', expr.span);
          else inspectExpr(a, rowVars, false);
        }
        return;
      }
      if (expr.kind === 'object_lit' || expr.kind === 'array_lit' || expr.kind === 'tuple_lit' || expr.kind === 'spread') {
        if (isRowExpr(expr.left ?? expr.expr, rowVars)) {
          report(rowExprName(expr.left ?? expr.expr, rowVars), 'object/array spread', expr.span);
        }
        for (const p of expr.props ?? []) {
          if (isRowExpr(p?.value, rowVars)) {
            report(rowExprName(p.value, rowVars), 'object literal/spread', p.span ?? expr.span);
          } else {
            inspectExpr(p?.value, rowVars, false);
          }
        }
        for (const a of expr.args ?? []) {
          if (isRowExpr(a, rowVars)) report(rowExprName(a, rowVars), 'array/tuple literal', expr.span);
          else inspectExpr(a, rowVars, false);
        }
        inspectExpr(expr.left, rowVars, false);
        return;
      }
      if (expr.kind === 'closure' || expr.kind === 'alloc_closure' || expr.kind === 'fn_ref') {
        const targetClosure = childClosures.find((c) => c.id === expr.target) ?? fnById.get(expr.target);
        if (targetClosure) {
          checkClosureTree(targetClosure, rowVars, expr.span, activeCheckedClosures);
        }
        return;
      }
      if (!allowDirectFieldRecv && isRowExpr(expr, rowVars)) {
        report(rowExprName(expr, rowVars), 'value escape', expr.span);
        return;
      }
      inspectExpr(expr.left, rowVars, false);
      inspectExpr(expr.right, rowVars, false);
      inspectExpr(expr.cond, rowVars, false);
      inspectExpr(expr.then ?? expr.thenExpr, rowVars, false);
      inspectExpr(expr.else ?? expr.elseExpr, rowVars, false);
      inspectExpr(expr.receiver, rowVars, false);
      for (const a of expr.args ?? []) inspectExpr(a, rowVars, false);
    };

    const inspectStmts = (stmts, rowVars) => {
      if (!Array.isArray(stmts)) return;
      const scopedRows = new Set(rowVars);
      for (const st of stmts) {
        if (!st || typeof st !== 'object') continue;
        if (st.kind === 'ecs_for_query') {
          const nextRows = new Set(scopedRows);
          for (const iv of st.iterVars ?? []) {
            if (typeof iv === 'string' && iv.length > 0) nextRows.add(iv);
          }
          const prevChecked = activeCheckedClosures;
          const loopChecked = new Set();
          activeCheckedClosures = loopChecked;
          inspectStmts(st.body, nextRows);
          for (const ch of childClosures) {
            if (!loopChecked.has(ch.id) && spanWithin(ch.span, st.span)) {
              checkClosureTree(ch, nextRows, ch.span ?? st.span, loopChecked);
            }
          }
          if (prevChecked) {
            for (const cid of loopChecked) prevChecked.add(cid);
          }
          activeCheckedClosures = prevChecked;
          continue;
        }
        if (scopedRows.size === 0) {
          inspectStmts(st.body, scopedRows);
          inspectStmts(st.then ?? st.thenStmts, scopedRows);
          inspectStmts(st.else ?? st.elseStmts, scopedRows);
          inspectStmts(st.tryBody, scopedRows);
          inspectStmts(st.catchBody, scopedRows);
          inspectStmts(st.finally ?? st.finallyBody, scopedRows);
          for (const sc of st.cases ?? []) inspectStmts(sc.body, scopedRows);
          continue;
        }
        if (st.kind === 'var') {
          if (isRowExpr(st.expr, scopedRows)) {
            report(rowExprName(st.expr, scopedRows), 'local alias binding', st.span);
          } else {
            inspectExpr(st.expr, scopedRows, false);
          }
          if (st.name) scopedRows.delete(st.name);
          continue;
        }
        if (st.kind === 'return') {
          if (isRowExpr(st.expr, scopedRows)) {
            report(rowExprName(st.expr, scopedRows), 'return statement', st.span);
          } else {
            inspectExpr(st.expr, scopedRows, false);
          }
          continue;
        }
        inspectExpr(st.expr, scopedRows, false);
        inspectExpr(st.cond, scopedRows, false);
        inspectExpr(st.update, scopedRows, false);
        if (st.init) inspectStmts([st.init], scopedRows);
        inspectStmts(st.body, scopedRows);
        inspectStmts(st.then ?? st.thenStmts, scopedRows);
        inspectStmts(st.else ?? st.elseStmts, scopedRows);
        inspectStmts(st.tryBody, scopedRows);
        inspectStmts(st.catchBody, scopedRows);
        inspectStmts(st.finally ?? st.finallyBody, scopedRows);
        for (const sc of st.cases ?? []) {
          inspectExpr(sc.test, scopedRows, false);
          inspectStmts(sc.body, scopedRows);
        }
      }
    };

    inspectStmts(fn.body, new Set());
  }

  return diagnostics;
}

export function validateHirQueryRowNonEscape(hirProgram) {
  const diagnostics = checkHirQueryRowNonEscape(hirProgram);
  if (diagnostics.length > 0) {
    const err = Object.assign(
      new TypeError(diagnostics.map((d) => d.message).join('; ')),
      { code: 'r10-query-row-escape', diagnostics },
    );
    throw err;
  }
  return { ok: true, diagnostics: [] };
}

/**
 * Emit canonical R04 `.tmeta` capturing all `@component` layouts + `@system` Read/Write conflict graph.
 */
export function emitEcsTmeta(componentSchemas, conflictGraph, opts = {}) {
  const abiHash = opts.abiHash ?? sha256(Buffer.from(canonical(componentSchemas)));
  const reflectionMode = opts.reflectionMode ?? 'full';
  const extraTypes = opts.extraTypes ?? [];
  const functions = opts.functions ?? [];
  return emitTmetaArtifact(
    {
      abiHash,
      inputIdentity: sha256(Buffer.from(canonical({ componentSchemas, systems: conflictGraph.systems, functions }))),
      components: componentSchemas.map((c) => c.name),
      types: [
        ...componentSchemas.map((c) => ({
          id: c.id,
          name: c.name,
          ...(c.abi ? { abi: true } : {}),
          size: c.size,
          align: c.align,
          fields: c.fields,
        })),
        ...extraTypes,
      ],
      queries: conflictGraph.systems.map((s) => ({
        name: s.name,
        reads: s.reads,
        writes: s.writes,
        conflictsWith: s.conflictsWith,
        queryTmetaDigest: sha256(Buffer.from(canonical(s))),
      })),
      functions,
    },
    { reflectionMode },
  );
}

/**
 * Lower a `tsfg.query` / `tsfg.chunk` / `tsfg.parallel_for` integrate+damp fused kernel
 * (Position { x: f32, y: f32 }, Velocity { x: f32, y: f32 }) into strictly non-aliasing (`noalias`)
 * 4-wide SIMD `<4 x float>` vectorized Windows x86-64 LLVM IR + scalar tail,
 * and compile to a native Windows x64 Patch DLL via `clang-cl /O2` + `lld-link /DLL /NOENTRY`.
 */
export async function compileVectorizedEcsKernelDll(outDir, opts = {}) {
  const tag = opts.tag ?? 'r10_ecs_kernel';
  await mkdir(outDir, { recursive: true });

  // Strict IEEE f32 semantics (no fast-math / no FMA) with explicit `noalias` column proofs
  // from R10 static Read/Write analysis and explicit 4-wide <4 x float> vector loop + scalar tail.
  const llvmIr = `target datalayout = "${WINDOWS_X64_TARGET.llvmDataLayout}"
target triple = "${WINDOWS_X64_TARGET.triple}"

@_fltused = global i32 0, align 4

; tsfg.chunk + tsfg.parallel_for lowered kernel:
;   for (i in 0..count) { pos_x[i] += vel_x[i] * dt; pos_y[i] += vel_y[i] * dt; }
; Proven disjoint columns (noalias) by R10 Read<Velocity>/Write<Position> conflict analysis.
define dllexport i32 @tsfg_chunk_integrate_f32_vec4(
    ptr noalias %pos_x,
    ptr noalias %pos_y,
    ptr noalias readonly %vel_x,
    ptr noalias readonly %vel_y,
    i32 %count,
    float %dt) {
entry:
  %dt_ins0 = insertelement <4 x float> undef, float %dt, i32 0
  %dt_vec = shufflevector <4 x float> %dt_ins0, <4 x float> undef, <4 x i32> zeroinitializer
  %n_vec = and i32 %count, -4
  br label %vec_cond

vec_cond:
  %vi = phi i32 [ 0, %entry ], [ %vi_next, %vec_body ]
  %vcmp = icmp slt i32 %vi, %n_vec
  br i1 %vcmp, label %vec_body, label %tail_cond

vec_body:
  %vi64 = sext i32 %vi to i64
  %px_p = getelementptr inbounds float, ptr %pos_x, i64 %vi64
  %py_p = getelementptr inbounds float, ptr %pos_y, i64 %vi64
  %vx_p = getelementptr inbounds float, ptr %vel_x, i64 %vi64
  %vy_p = getelementptr inbounds float, ptr %vel_y, i64 %vi64
  %px_v = load <4 x float>, ptr %px_p, align 4
  %py_v = load <4 x float>, ptr %py_p, align 4
  %vx_v = load <4 x float>, ptr %vx_p, align 4
  %vy_v = load <4 x float>, ptr %vy_p, align 4
  %dx_v = fmul <4 x float> %vx_v, %dt_vec
  %dy_v = fmul <4 x float> %vy_v, %dt_vec
  %nx_v = fadd <4 x float> %px_v, %dx_v
  %ny_v = fadd <4 x float> %py_v, %dy_v
  store <4 x float> %nx_v, ptr %px_p, align 4
  store <4 x float> %ny_v, ptr %py_p, align 4
  %vi_next = add nuw nsw i32 %vi, 4
  br label %vec_cond

tail_cond:
  %ti = phi i32 [ %n_vec, %vec_cond ], [ %ti_next, %tail_body ]
  %tcmp = icmp slt i32 %ti, %count
  br i1 %tcmp, label %tail_body, label %done

tail_body:
  %ti64 = sext i32 %ti to i64
  %tpx_p = getelementptr inbounds float, ptr %pos_x, i64 %ti64
  %tpy_p = getelementptr inbounds float, ptr %pos_y, i64 %ti64
  %tvx_p = getelementptr inbounds float, ptr %vel_x, i64 %ti64
  %tvy_p = getelementptr inbounds float, ptr %vel_y, i64 %ti64
  %tpx = load float, ptr %tpx_p, align 4
  %tpy = load float, ptr %tpy_p, align 4
  %tvx = load float, ptr %tvx_p, align 4
  %tvy = load float, ptr %tvy_p, align 4
  %tdx = fmul float %tvx, %dt
  %tdy = fmul float %tvy, %dt
  %tnx = fadd float %tpx, %tdx
  %tny = fadd float %tpy, %tdy
  store float %tnx, ptr %tpx_p, align 4
  store float %tny, ptr %tpy_p, align 4
  %ti_next = add nuw nsw i32 %ti, 1
  br label %tail_cond

done:
  ret i32 %count
}
`;

  const llPath = path.join(outDir, `${tag}.ll`);
  const objPath = path.join(outDir, `${tag}.obj`);
  const dllPath = path.join(outDir, `${tag}.dll`);
  await writeFile(llPath, llvmIr, 'utf8');

  const clangCl = resolveClangClExe(opts.clangCl);
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const cc = spawnSync(clangCl, ['/c', '/O2', '-x', 'ir', llPath, `/Fo${objPath}`], {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (cc.status !== 0) throw new Error(`r10 clang-cl failed:\n${cc.stderr.toString('utf8')}`);

  const ld = spawnSync(lldLink, ['/DLL', '/NOENTRY', '/MACHINE:X64', `/OUT:${dllPath}`, objPath], {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (ld.status !== 0) throw new Error(`r10 lld-link /DLL failed:\n${ld.stderr.toString('utf8')}`);

  const dllBytes = await readFile(dllPath);
  const dllSha = `sha256:${createHash('sha256').update(dllBytes).digest('hex')}`;
  return { dllPath, dllSha, llPath, llvmIr, objPath };
}
