// SPDX-License-Identifier: MIT
// Wave P4-4.1 Subtrack B E2E Parity & Contract Suite (`VM === Stencil === AOT`):
//   1. Deterministic parallel `Accumulate<C>` write channel + `.tmeta 1.6.0` `accumulateQueries`
//      + alias conflict (`r10-query-alias-conflict`) & non-numeric rejection (`r10-ecs-accumulate-nonnumeric`).
//   2. Native `@Vector(4, f32)` SIMD CoW `SpatialGrid2D` / `SpatialGrid3D` / `StaticBVH`
//      (`ResMut<SpatialGrid2D>`, `ResMut<SpatialGrid3D>`, `Res<StaticBVH>`), deterministic sorted
//      `ReadScratchSpan<u64>`, CoW snapshot/restore rollback, and zero GC allocations.
//   3. Form B `@coroutine @component` structured concurrency `yield* race(...)` / `yield* all(...)`:
//      compile-time inline side-by-side child state slots, lexical stepping, strict reverse-lexical
//      `ACTION_CANCEL` cleanup trace on unfinished `race` siblings, zero heap allocations,
//      and `.tmeta 1.6.0` `coroutines` inline slot reflection.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import path from 'node:path';
import {
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLockedClosureDir,
  resolveRuntimeLib,
  resolveTempDir,
  resolveVmExe,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

const FRONTEND = process.env.TSFG_FRONTEND_EXE || resolveFrontendExe();
const CORE_IR = process.env.TSFG_CORE_IR_EXE || resolveCoreIrExe();
const VM_EXE = process.env.TSFG_VM_EXE || resolveVmExe();
const RUNTIME_LIB = process.env.TSFG_RUNTIME_LIB || resolveRuntimeLib();
const CLOSURE_DIR = resolveLockedClosureDir();

function findFirstDir(parent) {
  if (!existsSync(parent)) return null;
  const entries = readdirSync(parent, { withFileTypes: true }).filter((e) => e.isDirectory());
  entries.sort((a, b) => b.name.localeCompare(a.name));
  return entries.length > 0 ? path.join(parent, entries[0].name) : null;
}

function resolveWindowsLinkConfig() {
  assert.ok(CLOSURE_DIR && existsSync(CLOSURE_DIR), 'locked windows-x86_64-msvc closure required');
  const lldLink = path.join(CLOSURE_DIR, 'llvm', 'bin', 'lld-link.exe');
  assert.ok(existsSync(lldLink), `missing lld-link.exe at ${lldLink}`);

  const msvcVerDir = findFirstDir(path.join(CLOSURE_DIR, 'msvc-tools', 'VC', 'Tools', 'MSVC'));
  const directUcrt = path.join(CLOSURE_DIR, 'windows-sdk', 'c', 'ucrt', 'x64');
  const directUm = path.join(CLOSURE_DIR, 'windows-sdk', 'c', 'um', 'x64');
  if (msvcVerDir && existsSync(directUcrt) && existsSync(directUm)) {
    return {
      lldLink,
      msvcLib: path.join(msvcVerDir, 'lib', 'x64'),
      ucrtLib: directUcrt,
      umLib: directUm,
    };
  }
  const sdkVerDir = findFirstDir(path.join(CLOSURE_DIR, 'windows-sdk', 'c', 'Lib'));
  if (msvcVerDir && sdkVerDir) {
    return {
      lldLink,
      msvcLib: path.join(msvcVerDir, 'lib', 'x64'),
      ucrtLib: path.join(sdkVerDir, 'ucrt', 'x64'),
      umLib: path.join(sdkVerDir, 'um', 'x64'),
    };
  }
  const flatSdkDir = findFirstDir(path.join(CLOSURE_DIR, 'winsdk', 'Lib'));
  return {
    lldLink,
    msvcLib: path.join(CLOSURE_DIR, 'msvc', 'lib', 'x64'),
    ucrtLib: path.join(flatSdkDir, 'ucrt', 'x64'),
    umLib: path.join(flatSdkDir, 'um', 'x64'),
  };
}

function compileFrontendHir(dir, name, src) {
  const tsPath = path.join(dir, `${name}.ts`).replace(/\\/g, '/');
  writeFileSync(tsPath, src, 'utf8');
  const req = JSON.stringify({ rootFile: tsPath, files: [{ path: tsPath, content: src }] });
  const res = spawnSync(FRONTEND, ['--tsfg-hir-v1'], {
    input: req,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `${name} frontend exit ${res.status}: ${res.stderr}`);
  const raw = res.stdout.replace(/^\uFEFF/, '');
  return { tsPath, raw, parsed: JSON.parse(raw) };
}

function compileCoreIrBytecode(dir, name, hirRaw) {
  const tbcPath = path.join(dir, `${name}.tbc`);
  const tmetaPath = path.join(dir, `${name}.tmeta.json`);
  const res = spawnSync(
    CORE_IR,
    ['--tsfg-unified-v1', '--emit=bytecode', `--out=${tbcPath}`, `--out-meta=${tmetaPath}`],
    { input: hirRaw, encoding: 'utf8', windowsHide: true, maxBuffer: 32 * 1024 * 1024 },
  );
  assert.equal(res.status, 0, `${name} core-ir bytecode failed:\n${res.stderr}`);
  const tbcBytes = readFileSync(tbcPath);
  const tmeta = JSON.parse(readFileSync(tmetaPath, 'utf8'));
  const verify = spawnSync(VM_EXE, ['--verify-only'], {
    input: tbcBytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(verify.status, 0, `${name} bytecode verify failed: ${verify.stderr}`);
  return { tbcPath, tmetaPath, tbcBytes, tmeta };
}

function runVmCase(tbcBytes, tmeta, exportName, useStencil) {
  let fnIdx;
  if (Array.isArray(tmeta.exports)) {
    const exp = tmeta.exports.find((e) => e.name === exportName);
    fnIdx = exp?.fnIdx ?? exp?.fnIndex ?? exp?.index;
  } else if (tmeta.exports && Object.prototype.hasOwnProperty.call(tmeta.exports, exportName)) {
    const exp = tmeta.exports[exportName];
    fnIdx = typeof exp === 'number' ? exp : (exp?.fnIdx ?? exp?.fnIndex ?? exp?.index);
  }
  assert.equal(typeof fnIdx, 'number', `export '${exportName}' missing numeric fnIndex in ${JSON.stringify(tmeta.exports)}`);
  const args = ['--run', String(fnIdx)];
  if (Array.isArray(tmeta.initFnIndices) && tmeta.initFnIndices.length > 0) {
    args.push('--init-fns', tmeta.initFnIndices.join(','));
  }
  if (useStencil) args.push('--stencil');
  const res = spawnSync(VM_EXE, args, {
    input: tbcBytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `${exportName} (stencil=${useStencil}) failed: ${res.stderr}\n${res.stdout}`);
  return JSON.parse(res.stdout.toString('utf8').trim());
}

function buildAndRunAotCase(dir, name, hirRaw, exportName) {
  const irObj = path.join(dir, `${name}.obj`);
  const entryObj = path.join(dir, `${name}_entry.obj`);
  const exePath = path.join(dir, `${name}.exe`);

  const r1 = spawnSync(
    CORE_IR,
    ['--tsfg-unified-v1', '--emit=obj', `--out=${irObj}`],
    { input: hirRaw, encoding: 'utf8', windowsHide: true, maxBuffer: 32 * 1024 * 1024 },
  );
  assert.equal(r1.status, 0, `${name} core-ir --emit=obj failed:\n${r1.stderr}`);

  const r2 = spawnSync(
    CORE_IR,
    ['--tsfg-unified-v1', '--emit=aot-entry-obj', `--entry=${exportName}`, `--out=${entryObj}`],
    { input: hirRaw, encoding: 'utf8', windowsHide: true, maxBuffer: 32 * 1024 * 1024 },
  );
  assert.equal(r2.status, 0, `${name} core-ir --emit=aot-entry-obj failed:\n${r2.stderr}`);

  const linkCfg = resolveWindowsLinkConfig();
  assert.ok(existsSync(RUNTIME_LIB), `missing RUNTIME_LIB at ${RUNTIME_LIB}`);
  const rLink = spawnSync(
    linkCfg.lldLink,
    [
      '/MACHINE:X64',
      '/NODEFAULTLIB',
      '/STACK:8388608',
      `/OUT:${exePath}`,
      '/DEBUG:NONE',
      '/INCREMENTAL:NO',
      '/OPT:NOREF',
      '/OPT:NOICF',
      `/LIBPATH:${linkCfg.msvcLib}`,
      `/LIBPATH:${linkCfg.ucrtLib}`,
      `/LIBPATH:${linkCfg.umLib}`,
      entryObj,
      irObj,
      RUNTIME_LIB,
      'libcmt.lib',
      'libvcruntime.lib',
      'libucrt.lib',
      'kernel32.lib',
      'ntdll.lib',
    ],
    { encoding: 'utf8', windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  assert.equal(rLink.status, 0, `${name} lld-link failed:\n${rLink.stderr}\n${rLink.stdout}`);

  const run = spawnSync(exePath, [], {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(run.status, 0, `${name} AOT exe failed:\n${run.stderr}\n${run.stdout}`);
  return JSON.parse(run.stdout.trim());
}

async function withTempDir(prefix, fn) {
  const dir = await mkdtemp(path.join(resolveTempDir(), prefix));
  try {
    return await fn(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

test('P4-4B diagnostics reject Write+Accumulate conflict and non-numeric Accumulate<C>', async () => {
  await withTempDir('tsfg-p4-4b-diag-', async (dir) => {
    const src = `
      @component
      export class Health {
        hp: f32 = 100.0;
      }
      @component
      export class TagOnly {
        flag: bool = false;
      }
      @system
      export function badConflict(q: Query<[Write<Health>, Accumulate<Health>]>): void {
        for (const [h] of q) {
          h.hp = h.hp + toF32(1.0);
        }
      }
      @system
      export function badNonNumeric(acc: Accumulate<TagOnly>): void {
        let _ = acc;
      }
    `;
    const { parsed } = compileFrontendHir(dir, 'diag', src);
    const codes = new Set((parsed.diagnostics || []).map((d) => d.code));
    assert.ok(codes.has('r10-query-alias-conflict'), `expected r10-query-alias-conflict, got ${[...codes]}`);
    assert.ok(codes.has('r10-ecs-accumulate-nonnumeric'), `expected r10-ecs-accumulate-nonnumeric, got ${[...codes]}`);
  });
});

test('P4-4B tri-tier parity (VM === Stencil === AOT): Accumulate<C>, SpatialGrid2D/3D + StaticBVH CoW, and Form B race/all', async () => {
  await withTempDir('tsfg-p4-4b-e2e-', async (dir) => {
    const src = `
      let gCancelTrace: i32 = 0;

      @component
      export class Health {
        hp: f32 = 100.0;
        shield: i32 = 10;
      }

      @system
      export function applyDamage(acc: Accumulate<Health>, e: Handle<Health>, d: Health): void {
        acc.add(e, d);
      }

      @system
      export function spatialStep(
        g2: ResMut<SpatialGrid2D>,
        g3: ResMut<SpatialGrid3D>,
        bvh: Res<StaticBVH>
      ): u32 {
        g2.value.clear(toF32(4.0));
        g2.value.insert(toU64(1), toF32(0.0), toF32(0.0));
        const n2 = g2.value.build();
        g3.value.clear(toF32(4.0));
        g3.value.insert(toU64(2), toF32(0.0), toF32(0.0), toF32(0.0));
        const n3 = g3.value.build();
        bvh.value.clear();
        bvh.value.insertAabb(toU64(3), toF32(1.0), toF32(-1.0), toF32(-1.0), toF32(2.0), toF32(1.0), toF32(1.0));
        const nb = bvh.value.build();
        return n2 + n3 + nb;
      }

      @coroutine @component
      function* branchA(): Coroutine<YieldWait, u32, u32> {
        try {
          yield waitNextTick();
          yield waitNextTick();
          return toU32(11);
        } finally {
          gCancelTrace = gCancelTrace * 10 + 1;
        }
      }

      @coroutine @component
      function* branchB(): Coroutine<YieldWait, u32, u32> {
        yield waitNextTick();
        return toU32(22);
      }

      @coroutine @component
      function* branchC(): Coroutine<YieldWait, u32, u32> {
        try {
          yield waitNextTick();
          yield waitNextTick();
          return toU32(33);
        } finally {
          gCancelTrace = gCancelTrace * 10 + 3;
        }
      }

      @coroutine @component
      function* raceParent(): Coroutine<YieldWait, u32, u32> {
        const w: u32 = yield* race(branchA(), branchB(), branchC());
        return w;
      }

      @coroutine @component
      function* allParent(): Coroutine<YieldWait, void, u32> {
        yield* all(branchA(), branchC());
      }

      export function testAccumulate(): i32 {
        accReset();
        // Entity 10, field 0 (f32): start 100.0; out-of-order emissions sorted by (sys, chunk, seq, entity):
        //   (0,1,0): mul 2.0  -> 200.0
        //   (0,2,0): add 5.25 -> 205.25
        //   (1,0,0): sub 10.5 -> 194.75
        accSetF32(toU64(10), toU32(0), toF32(100.0));
        accEmitF32(toU32(1), toU64(0), toU32(0), toU64(10), toU32(0), toU32(1), toF32(10.5));
        accEmitF32(toU32(0), toU64(2), toU32(0), toU64(10), toU32(0), toU32(0), toF32(5.25));
        accEmitF32(toU32(0), toU64(1), toU32(0), toU64(10), toU32(0), toU32(2), toF32(2.0));

        // Entity 20, field 1 (i32): start 0x0F (15); sorted order:
        //   (0,0,0): and 0x05 -> 0x05
        //   (0,0,1): or  0x30 -> 0x35
        //   (1,0,0): xor 0x03 -> 0x36 (54)
        accSetI32(toU64(20), toU32(1), 15);
        accEmitI32(toU32(1), toU64(0), toU32(0), toU64(20), toU32(1), toU32(7), 3);
        accEmitI32(toU32(0), toU64(0), toU32(1), toU64(20), toU32(1), toU32(6), 48);
        accEmitI32(toU32(0), toU64(0), toU32(0), toU64(20), toU32(1), toU32(5), 5);

        const applied = accFlush();
        if (applied !== toU32(6)) return -1;
        const hp = toI32(accGetF32(toU64(10), toU32(0)) * toF32(100.0));
        const mask = accGetI32(toU64(20), toU32(1));
        return hp + mask;
      }

      declare const g2: SpatialGrid2D;
      declare const g3: SpatialGrid3D;
      declare const bvh: StaticBVH;

      export function testSpatialCow(): i32 {
        return withScratch((arena: ScratchArena): i32 => {
          g2.clear(toF32(2.0));
          g2.insert(toU64(4), toF32(0.0), toF32(0.0));
          g2.insert(toU64(1), toF32(1.0), toF32(0.0));
          g2.insert(toU64(9), toF32(9.0), toF32(9.0));
          g2.insert(toU64(2), toF32(-0.5), toF32(0.5));
          const c2 = g2.build();

          g3.clear(toF32(2.0));
          g3.insert(toU64(7), toF32(0.0), toF32(0.0), toF32(0.0));
          g3.insert(toU64(8), toF32(5.0), toF32(5.0), toF32(5.0));
          const c3 = g3.build();

          bvh.clear();
          bvh.insertAabb(toU64(30), toF32(2.0), toF32(-1.0), toF32(-1.0), toF32(4.0), toF32(1.0), toF32(1.0));
          bvh.insertAabb(toU64(10), toF32(6.0), toF32(-1.0), toF32(-1.0), toF32(8.0), toF32(1.0), toF32(1.0));
          const cb = bvh.build();

          if (c2 !== toU32(4) || c3 !== toU32(2) || cb !== toU32(2)) return -1;
          spatialSnapshot(toU64(1));

          const q2 = g2.queryRadius(toF32(0.0), toF32(0.0), toF32(1.2), arena);
          const q3 = g3.queryRadius(toF32(0.0), toF32(0.0), toF32(0.0), toF32(1.0), arena);
          const ray = bvh.raycast(toF32(0.0), toF32(0.0), toF32(0.0), toF32(1.0), toF32(0.0), toF32(0.0), toF32(20.0), arena);
          if (q2.length !== toU32(3) || q3.length !== toU32(1) || ray.length !== toU32(2)) return -2;
          // Sorted entity handles: q2 -> [1, 2, 4], ray (nearest t_enter first) -> [30, 10].
          if (toI32(q2[0]) !== 1 || toI32(q2[1]) !== 2 || toI32(q2[2]) !== 4) return -3;
          if (toI32(ray[0]) !== 30 || toI32(ray[1]) !== 10) return -4;

          // Mutate all 3 after snapshot -> counts drop to 0.
          g2.clear(toF32(2.0));
          g2.build();
          g3.clear(toF32(2.0));
          g3.build();
          bvh.clear();
          bvh.build();
          if (g2.count !== toU32(0) || g3.count !== toU32(0) || bvh.count !== toU32(0)) return -5;

          // Roll back snapshot 1 -> deterministic CoW restore!
          if (!spatialRestore(toU64(1))) return -6;
          if (g2.count !== toU32(4) || g3.count !== toU32(2) || bvh.count !== toU32(2)) return -7;
          return toI32(q2.length) * 100 + toI32(q3.length) * 10 + toI32(ray.length);
        });
      }

      export function testRace(): i32 {
        gCancelTrace = 0;
        const co = raceParent();
        const s1 = co.stepRaw(toU32(0));
        const s2 = co.stepRaw(toU32(0));
        if (s1.done || !s2.done) return -1;
        if (s2.returned !== toU32(22)) return -2;
        return gCancelTrace;
      }

      export function testAll(): i32 {
        gCancelTrace = 0;
        const co = allParent();
        const s1 = co.stepRaw(toU32(0));
        const s2 = co.stepRaw(toU32(0));
        const s3 = co.stepRaw(toU32(0));
        if (s1.done || s2.done || !s3.done) return -1;
        return gCancelTrace;
      }

      export function main(): i32 {
        return testAccumulate() + testSpatialCow() + testRace() + testAll();
      }
    `;

    const { raw, parsed } = compileFrontendHir(dir, 'p4_4b', src);
    assert.equal(parsed.status, 'ok', JSON.stringify(parsed.diagnostics));

    const { tbcBytes, tmeta } = compileCoreIrBytecode(dir, 'p4_4b', raw);

    // 1. Validate `.tmeta 1.6.0` `accumulateQueries` metadata.
    assert.deepEqual(tmeta.accumulateQueries, [
      { compName: 'Health', fieldName: 'hp', opKind: 'add', systemName: 'applyDamage' },
      { compName: 'Health', fieldName: 'shield', opKind: 'add', systemName: 'applyDamage' },
    ]);

    // 2. Validate `.tmeta 1.6.0` Form B `coroutines` inline combinator slots.
    const raceMeta = tmeta.coroutines.find((c) => c.stepFnId.includes('raceParent'));
    const allMeta = tmeta.coroutines.find((c) => c.stepFnId.includes('allParent'));
    assert.ok(raceMeta && raceMeta.isValueCoroutine, 'raceParent must be Form B value coroutine');
    assert.ok(allMeta && allMeta.isValueCoroutine, 'allParent must be Form B value coroutine');
    const raceSlots = raceMeta.suspendPoints.flatMap((sp) => sp.liveSlots.map((s) => s.name));
    const allSlots = allMeta.suspendPoints.flatMap((sp) => sp.liveSlots.map((s) => s.name));
    assert.ok(raceSlots.some((n) => n.startsWith('__coro_comb_race_s1_b2_')), `missing race b2 inline slot: ${raceSlots}`);
    assert.ok(allSlots.some((n) => n.startsWith('__coro_comb_all_s1_b1_')), `missing all b1 inline slot: ${allSlots}`);

    // 3. Verify `VM Interpreter === Stencil === AOT` across all 4 entry points!
    const expectations = [
      { fn: 'testAccumulate', expected: 19529, zeroGc: true },
      { fn: 'testSpatialCow', expected: 312, zeroGc: true },
      { fn: 'testRace', expected: 31, zeroGc: true },
      { fn: 'testAll', expected: 13, zeroGc: true },
    ];

    for (const c of expectations) {
      const vm = runVmCase(tbcBytes, tmeta, c.fn, false);
      const st = runVmCase(tbcBytes, tmeta, c.fn, true);
      const aot = buildAndRunAotCase(dir, `aot_${c.fn}`, raw, c.fn);

      assert.equal(vm.status, 'ok', `${c.fn} VM status mismatch: ${JSON.stringify(vm)}`);
      assert.equal(st.status, 'ok', `${c.fn} Stencil status mismatch: ${JSON.stringify(st)}`);
      assert.equal(aot.status, 'ok', `${c.fn} AOT status mismatch: ${JSON.stringify(aot)}`);
      assert.equal(vm.i32, c.expected, `${c.fn} VM mismatch: ${JSON.stringify(vm)}`);
      assert.equal(st.i32, c.expected, `${c.fn} Stencil mismatch: ${JSON.stringify(st)}`);
      assert.equal(aot.i32, c.expected, `${c.fn} AOT mismatch: ${JSON.stringify(aot)}`);

      if (c.zeroGc) {
        assert.equal(Number(vm.gcAllocDelta ?? 0), 0, `${c.fn} VM expected zero GC delta`);
        assert.equal(Number(st.gcAllocDelta ?? 0), 0, `${c.fn} Stencil expected zero GC delta`);
        assert.equal(Number(aot.gcAllocCount ?? 0), 0, `${c.fn} AOT expected zero GC allocs`);
      }
    }
  });
});

test('P4-5: Accumulate<C> monotonic local_seq + Vec2f decomposition + DynamicEcsWorld merge', async () => {
  await withTempDir('tsfg-p4-5-acc-', async (dir) => {
    const src = `
      @component
      export class Motion {
        pos: Vec2f = vec2f(0.0, 0.0);
        hp: u8 = 10 as u8;
        mana: i16 = 20;
        bonus: f64 = 1.0;
      }

      @system
      export function applyMotion(acc: Accumulate<Motion>, e: Handle<Motion>, d: Motion): void {
        acc.add(e, d);
        acc.add(e, d);
      }
    `;
    const { raw, parsed } = compileFrontendHir(dir, 'p4_5_acc', src);
    assert.equal(parsed.status, 'ok', JSON.stringify(parsed.diagnostics));
    const { tbcBytes, tmeta } = compileCoreIrBytecode(dir, 'p4_5_acc', raw);
    assert.ok(Array.isArray(tmeta.accumulateQueries), 'missing accumulateQueries');
    const fields = tmeta.accumulateQueries.map((q) => q.fieldName);
    assert.ok(fields.includes('pos.x') && fields.includes('pos.y'), `expected Vec2f decomposition, got ${fields}`);
    assert.ok(fields.includes('hp') && fields.includes('mana') && fields.includes('bonus'), `expected scalar fields, got ${fields}`);
    assert.equal(tmeta.accumulateQueries.length, 5, `expected 5 deduplicated flattened fields, got ${tmeta.accumulateQueries.length}`);
    // Verify both acc.add calls emitted distinct tsfg_rt_call_host_fn invocations (2 calls x 5 fields = 10 emits).
    const irRes = spawnSync(
      CORE_IR,
      ['--tsfg-unified-v1', '--emit=llvm-ir'],
      { input: raw, encoding: 'utf8', windowsHide: true, maxBuffer: 32 * 1024 * 1024 },
    );
    assert.equal(irRes.status, 0, irRes.stderr);
    const symMap = new Map();
    for (const m of irRes.stdout.matchAll(/^(@\.tsfg_u8_\d+) = private constant \[\d+ x i8\] c"(__tsfg_p4_acc_emit_\w+)\\00"/gm)) {
      symMap.set(m[1], m[2]);
    }
    const counts = {};
    let totalEmits = 0;
    for (const m of irRes.stdout.matchAll(/call i32 @tsfg_rt_call_host_fn\([^)]*?(@\.tsfg_u8_\d+)/g)) {
      const sym = symMap.get(m[1]);
      if (sym) {
        counts[sym] = (counts[sym] || 0) + 1;
        totalEmits++;
      }
    }
    assert.equal(totalEmits, 10, `expected 10 __tsfg_p4_acc_emit_* calls (2 x 5 fields), got ${totalEmits} (${JSON.stringify(counts)})`);
    assert.equal(counts.__tsfg_p4_acc_emit_f32, 4, JSON.stringify(counts));
    assert.equal(counts.__tsfg_p4_acc_emit_u8, 2, JSON.stringify(counts));
    assert.equal(counts.__tsfg_p4_acc_emit_i16, 2, JSON.stringify(counts));
    assert.equal(counts.__tsfg_p4_acc_emit_f64, 2, JSON.stringify(counts));
    assert.ok(tbcBytes.length > 0);
  });

  const zigExe = resolveZigExe();
  const repoRoot = path.resolve(import.meta.dirname, '..', '..');
  const r = spawnSync(
    zigExe,
    [
      'test',
      path.join(repoRoot, 'runtime', 'tsfg-core-runtime.zig'),
      '--test-filter',
      'all 10 Accumulate',
      '--cache-dir',
      process.env.ZIG_LOCAL_CACHE_DIR || path.join(resolveTempDir(), 'tsfg-zig-local'),
    ],
    {
      cwd: path.join(repoRoot, 'runtime'),
      encoding: 'utf8',
      windowsHide: true,
    },
  );
  assert.equal(r.status, 0, `DynamicEcsWorld Accumulate merge test failed:\n${r.stderr}\n${r.stdout}`);
});
