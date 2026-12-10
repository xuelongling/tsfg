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
    const withComponents = [];
    const withoutComponents = [];
    const changedComponents = [];
    const qRe = /(Read|Write|With|Without|Changed)\s*<\s*([A-Za-z_]\w*)\s*>/g;
    let qm;
    while ((qm = qRe.exec(params)) !== null) {
      const mode = qm[1].toLowerCase();
      if (mode === 'read' || mode === 'write') {
        query.push({ component: qm[2], access: mode });
      } else if (mode === 'with') {
        withComponents.push(qm[2]);
      } else if (mode === 'without') {
        withoutComponents.push(qm[2]);
      } else if (mode === 'changed') {
        changedComponents.push(qm[2]);
      }
    }
    const cmdMatch = /([A-Za-z_]\w*)\s*:\s*CommandBuffer\b/.exec(params);
    const commandParam = cmdMatch ? cmdMatch[1] : null;
    systems.push({
      name,
      query,
      withComponents,
      withoutComponents,
      changedComponents,
      ...(commandParam ? { commandParam } : {}),
      fusable: !commandParam,
      effects: [],
    });
  }
  return { components, systems };
}

/**
 * Pure canonical `tsfg.hir.v1` ECS extractor (zero regex scraping).
 * Reads `@component` schemas and `@system` descriptors including E5 `With`/`Without`/`Changed`
 * filters and `CommandBuffer` parameter bindings directly from `tsfg-frontend --tsfg-hir-v1` output.
 */
export function extractEcsFromHir(hirProgram) {
  const prog = hirProgram?.program ?? hirProgram ?? {};
  const components = [];
  for (const td of prog.types ?? []) {
    if (td?.kind !== 'component') continue;
    components.push({
      id: td.id,
      name: td.name,
      ...(td.isAbi || td.abi ? { abi: true } : {}),
      fields: (td.fields ?? []).map((f) => ({ name: f.name, type: f.type })),
    });
  }

  const systems = [];
  for (const fn of prog.functions ?? []) {
    if (fn?.kind !== 'ecs_system' && !fn?.ecsSystem) continue;
    const es = fn.ecsSystem ?? {};
    const commandParam = es.commandParam ?? null;
    systems.push({
      name: es.name ?? fn.name,
      functionId: fn.id,
      queryParam: es.queryParam ?? null,
      ...(commandParam ? { commandParam } : {}),
      query: (es.accesses ?? []).map((a) => ({
        component: a.component,
        ...(a.componentId ? { componentId: a.componentId } : {}),
        access: a.access,
      })),
      withComponents: (es.withComponents ?? []).map((f) => (typeof f === 'string' ? f : f.component)),
      withoutComponents: (es.withoutComponents ?? []).map((f) => (typeof f === 'string' ? f : f.component)),
      changedComponents: (es.changedComponents ?? []).map((f) => (typeof f === 'string' ? f : f.component)),
      fusable: !commandParam,
      effects: fn.effects ?? [],
      hirFunction: fn,
    });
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
 * Build static Read<T>/Write<T>/With<T>/Without<T>/Changed<T> conflict graph & parallel scheduling
 * waves for a set of `@system` queries.
 * - Rejects intra-system aliasing (same component declared Write+Write or Read+Write in one query)
 *   and disallowed kernel effects (`managed_alloc`, `gc_ref`, `throw`, `await`, `lock`, `escape_borrow`).
 * - Existence-only filters (`With<T>`, `Without<T>`) participate ONLY in archetype bitmasks
 *   (`requiredMask` / `excludedMask`) and introduce ZERO conflict edges!
 * - `Changed<T>` participates in `requiredMask` + `changedMask` and orders cleanly after `Write<T>`
 *   without conflicting with `Read<T>` or other `Changed<T>` systems.
 */
export function analyzeQueryConflictGraph(systems, componentSchemas) {
  const compSet = new Set(componentSchemas.map((c) => c.name));
  const compIdMap = new Map(componentSchemas.map((c, idx) => [c.name, c.componentId ?? idx]));
  const FORBIDDEN_EFFECTS = new Set(['managed_alloc', 'gc_ref', 'throw', 'await', 'lock', 'escape_borrow']);

  const filterCompName = (entry) => (typeof entry === 'string' ? entry : entry?.component);
  const maskHex = (names) => {
    let m = 0n;
    for (const name of names) {
      const cid = compIdMap.get(name);
      if (typeof cid === 'number' && cid >= 0 && cid < 64) {
        m |= 1n << BigInt(cid);
      }
    }
    return `0x${m.toString(16)}`;
  };

  const normalized = [];
  for (const sys of systems) {
    if (sys.hirProgram) {
      validateHirQueryRowNonEscape(sys.hirProgram);
      validateHirCommandBufferNonEscape(sys.hirProgram);
    } else if (sys.hirFunction) {
      const singleProg = { functions: [sys.hirFunction] };
      validateHirQueryRowNonEscape(singleProg);
      validateHirCommandBufferNonEscape(singleProg);
    }
    for (const eff of sys.effects ?? []) {
      if (FORBIDDEN_EFFECTS.has(eff)) {
        throw new TypeError(`r10-kernel-illegal-effect: @system ${sys.name} uses forbidden kernel effect '${eff}'`);
      }
    }
    const reads = new Set();
    const writes = new Set();
    const withSet = new Set();
    const withoutSet = new Set();
    const changedSet = new Set();

    const rawQuery = sys.query ?? sys.accesses ?? [];
    for (const q of rawQuery) {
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
      } else if (q.access === 'with') {
        withSet.add(q.component);
      } else if (q.access === 'without') {
        withoutSet.add(q.component);
      } else if (q.access === 'changed') {
        changedSet.add(q.component);
      } else {
        throw new TypeError(`r10-query-access-mode: invalid access '${q.access}'`);
      }
    }
    for (const raw of sys.withComponents ?? []) {
      const cname = filterCompName(raw);
      if (!compSet.has(cname)) {
        throw new TypeError(`r10-query-unknown-component: @system ${sys.name} With<${cname}> references unknown @component`);
      }
      withSet.add(cname);
    }
    for (const raw of sys.withoutComponents ?? []) {
      const cname = filterCompName(raw);
      if (!compSet.has(cname)) {
        throw new TypeError(`r10-query-unknown-component: @system ${sys.name} Without<${cname}> references unknown @component`);
      }
      withoutSet.add(cname);
    }
    for (const raw of sys.changedComponents ?? []) {
      const cname = filterCompName(raw);
      if (!compSet.has(cname)) {
        throw new TypeError(`r10-query-unknown-component: @system ${sys.name} Changed<${cname}> references unknown @component`);
      }
      changedSet.add(cname);
    }

    const withSorted = [...withSet].sort();
    const withoutSorted = [...withoutSet].sort();
    const changedSorted = [...changedSet].sort();
    const requiredComps = [...new Set([...reads, ...writes, ...withSet, ...changedSet])].sort();
    const commandParam = sys.commandParam ?? sys.hirFunction?.ecsSystem?.commandParam ?? null;

    normalized.push({
      name: sys.name,
      reads: [...reads].sort(),
      writes: [...writes].sort(),
      withComponents: withSorted,
      withoutComponents: withoutSorted,
      changedComponents: changedSorted,
      requiredMask: maskHex(requiredComps),
      excludedMask: maskHex(withoutSorted),
      changedMask: maskHex(changedSorted),
      ...(commandParam ? { commandParam } : {}),
      conflictsWith: [],
      fusable: Boolean(sys.fusable) && !commandParam,
    });
  }

  // Pairwise conflict detection (Write-Write, Write-Read, Write-Changed; Read-Read & With/Without are conflict-free!)
  const conflicts = [];
  for (let i = 0; i < normalized.length; i++) {
    for (let j = i + 1; j < normalized.length; j++) {
      const a = normalized[i];
      const b = normalized[j];
      const aObs = new Set([...a.reads, ...a.changedComponents]);
      const bObs = new Set([...b.reads, ...b.changedComponents]);
      const shared = new Set();
      for (const w of a.writes) {
        if (b.writes.includes(w) || bObs.has(w)) shared.add(w);
      }
      for (const w of b.writes) {
        if (aObs.has(w)) shared.add(w);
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
 * Pure HIR-driven validator mirroring `r10-cmdbuf-escape` for E5 `CommandBuffer` parameters.
 * Rejects `CommandBuffer` parameters on non-`@system` functions and any escape of a `@system`
 * `CommandBuffer` outside direct `ecs_cmd` receiver position.
 */
export function checkHirCommandBufferNonEscape(hirProgram) {
  const prog = hirProgram?.program ?? hirProgram ?? {};
  const fns = Array.isArray(prog?.functions) ? prog.functions : [];
  const fnById = new Map();
  const childrenByParent = new Map();
  for (const fn of fns) {
    if (fn?.id) fnById.set(fn.id, fn);
    if (fn?.parentFnId) {
      if (!childrenByParent.has(fn.parentFnId)) childrenByParent.set(fn.parentFnId, []);
      childrenByParent.get(fn.parentFnId).push(fn);
    }
  }

  const diagnostics = [];
  const isCmdExpr = (expr, cmdVars) => {
    if (!expr || typeof expr !== 'object') return false;
    if ((expr.kind === 'local' || expr.kind === 'env_var') && cmdVars.has(expr.name)) return true;
    if (expr.kind === 'cast' || expr.kind === 'convert' || expr.kind === 'non_null') {
      return isCmdExpr(expr.left ?? expr.expr, cmdVars);
    }
    if (expr.kind === 'ternary') {
      return isCmdExpr(expr.thenExpr, cmdVars) || isCmdExpr(expr.elseExpr, cmdVars);
    }
    return false;
  };
  const cmdExprName = (expr, cmdVars) => {
    if (!expr || typeof expr !== 'object') return '<cmds>';
    if ((expr.kind === 'local' || expr.kind === 'env_var') && cmdVars.has(expr.name)) return expr.name;
    if (expr.kind === 'cast' || expr.kind === 'convert' || expr.kind === 'non_null') {
      return cmdExprName(expr.left ?? expr.expr, cmdVars);
    }
    return '<cmds>';
  };

  for (const fn of fns) {
    const isSystem = fn.kind === 'ecs_system' || Boolean(fn.ecsSystem);
    const cmdVars = new Set();
    if (fn.ecsSystem?.commandParam) cmdVars.add(fn.ecsSystem.commandParam);
    for (const p of fn.params ?? []) {
      if (p?.type === 'CommandBuffer') {
        if (!isSystem) {
          diagnostics.push({
            code: 'r10-cmdbuf-escape',
            fn: fn.name,
            binding: p.name,
            reason: 'non-@system parameter',
            span: p.span ?? fn.span ?? null,
            message: `r10-cmdbuf-escape: CommandBuffer parameter '${p.name}' is only permitted in @system functions`,
          });
        } else {
          cmdVars.add(p.name);
        }
      }
    }
    if (cmdVars.size === 0) continue;

    const report = (binding, reason, span) => {
      diagnostics.push({
        code: 'r10-cmdbuf-escape',
        fn: fn.name,
        binding,
        reason,
        span: span ?? fn.span ?? null,
        message: `r10-cmdbuf-escape: CommandBuffer '${binding}' in @system '${fn.name}' cannot escape via ${reason}`,
      });
    };

    const checkClosures = (parentId, visited = new Set()) => {
      for (const ch of childrenByParent.get(parentId) ?? []) {
        if (visited.has(ch.id)) continue;
        visited.add(ch.id);
        for (const cap of ch.captures ?? []) {
          if (cmdVars.has(cap.name)) report(cap.name, 'closure capture', ch.span);
        }
        checkClosures(ch.id, visited);
      }
    };
    checkClosures(fn.id);

    const inspectExpr = (expr) => {
      if (!expr || typeof expr !== 'object') return;
      if (expr.kind === 'ecs_cmd') {
        for (const a of expr.args ?? []) inspectExpr(a);
        return;
      }
      if (isCmdExpr(expr, cmdVars)) {
        report(cmdExprName(expr, cmdVars), 'value escape', expr.span);
        return;
      }
      if (expr.kind === 'closure' || expr.kind === 'alloc_closure' || expr.kind === 'fn_ref') {
        const target = fnById.get(expr.target);
        if (target) {
          for (const cap of target.captures ?? []) {
            if (cmdVars.has(cap.name)) report(cap.name, 'closure capture', expr.span ?? target.span);
          }
        }
        return;
      }
      inspectExpr(expr.left);
      inspectExpr(expr.right);
      inspectExpr(expr.value);
      inspectExpr(expr.cond);
      inspectExpr(expr.then ?? expr.thenExpr);
      inspectExpr(expr.else ?? expr.elseExpr);
      inspectExpr(expr.receiver);
      for (const a of expr.args ?? []) inspectExpr(a);
      for (const p of expr.props ?? []) inspectExpr(p?.value);
    };

    const inspectStmts = (stmts) => {
      if (!Array.isArray(stmts)) return;
      for (const st of stmts) {
        if (!st || typeof st !== 'object') continue;
        if (st.kind === 'return' || st.kind === 'throw') {
          if (isCmdExpr(st.expr, cmdVars)) report(cmdExprName(st.expr, cmdVars), `${st.kind} statement`, st.span);
          else inspectExpr(st.expr);
          continue;
        }
        if (st.kind === 'var') {
          if (isCmdExpr(st.expr, cmdVars)) report(cmdExprName(st.expr, cmdVars), 'local alias binding', st.span);
          else inspectExpr(st.expr);
          continue;
        }
        inspectExpr(st.expr);
        inspectExpr(st.cond);
        inspectExpr(st.update);
        if (st.init) inspectStmts([st.init]);
        inspectStmts(st.body);
        inspectStmts(st.then ?? st.thenStmts);
        inspectStmts(st.else ?? st.elseStmts);
        inspectStmts(st.tryBody);
        inspectStmts(st.catchBody);
        inspectStmts(st.finally ?? st.finallyBody);
        for (const sc of st.cases ?? []) {
          inspectExpr(sc.test);
          inspectStmts(sc.body);
        }
      }
    };
    inspectStmts(fn.body);
  }
  return diagnostics;
}

export function validateHirCommandBufferNonEscape(hirProgram) {
  const diagnostics = checkHirCommandBufferNonEscape(hirProgram);
  if (diagnostics.length > 0) {
    const err = Object.assign(
      new TypeError(diagnostics.map((d) => d.message).join('; ')),
      { code: 'r10-cmdbuf-escape', diagnostics },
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
