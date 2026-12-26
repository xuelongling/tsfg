// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLockedClosureDir,
  resolveRuntimeDll,
  resolveRuntimeExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveVmExe,
} from '../../compiler/tsfg-paths.mjs';

const FRONTEND = resolveFrontendExe();
const CORE_IR = resolveCoreIrExe();
const CORE_IR_DLL = path.join(path.dirname(CORE_IR), 'tsfg_core_ir.dll');
const RUNTIME_DLL = resolveRuntimeDll();
const RUNTIME_LIB = resolveRuntimeLib();
const RUNTIME_EXE = resolveRuntimeExe();
const VM_EXE = resolveVmExe();
const CLOSURE_DIR = resolveLockedClosureDir();
const TSFGC = process.env.TSFG_TSFGC_EXE
  || path.resolve(path.dirname(CORE_IR), '..', '..', 'tsfgc', process.platform === 'win32' ? 'tsfgc.exe' : 'tsfgc');

function baseEnv() {
  const env = {
    ...process.env,
    TSFG_FRONTEND_EXE: FRONTEND,
    TSFG_CORE_IR_DLL: CORE_IR_DLL,
    TSFG_RUNTIME_DLL: RUNTIME_DLL,
    TSFG_RUNTIME_LIB: RUNTIME_LIB,
    TSFG_RUNTIME_EXE: RUNTIME_EXE,
    TSFG_VM_EXE: VM_EXE,
  };
  if (CLOSURE_DIR) env.TSFG_AOT_TOOLCHAIN_DIR = CLOSURE_DIR;
  delete env.TSFG_CORE_IR_EXE;
  return env;
}

function runBin(exe, args, envExtra = {}) {
  return spawnSync(exe, args, {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: { ...baseEnv(), ...envExtra },
  });
}

async function withTempDir(prefix, fn) {
  const base = resolveTempDir ? resolveTempDir() : os.tmpdir();
  const dir = await mkdtemp(path.join(base, prefix));
  try {
    return await fn(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

function expectDiagnostic(dir, name, code, expectedCode) {
  const tsPath = path.join(dir, `${name}.ts`);
  writeFileSync(tsPath, code, 'utf8');
  const res = runBin(TSFGC, ['run', tsPath, '--json']);
  const combined = `${res.stdout}\n${res.stderr}`;
  assert.notEqual(res.status, 0, `${name} expected failure with '${expectedCode}', stdout:\n${combined}`);
  assert.ok(combined.includes(expectedCode), `${name} expected '${expectedCode}', got:\n${combined}`);
}

function parsePeExportNames(dllPath) {
  const buf = readFileSync(dllPath);
  const peOff = buf.readUInt32LE(0x3c);
  const numSections = buf.readUInt16LE(peOff + 6);
  const optSize = buf.readUInt16LE(peOff + 20);
  const optOff = peOff + 24;
  const magic = buf.readUInt16LE(optOff);
  const exportDirRva = buf.readUInt32LE(optOff + (magic === 0x20b ? 112 : 96));
  const sections = [];
  const secBase = optOff + optSize;
  for (let i = 0; i < numSections; i++) {
    const s = secBase + i * 40;
    sections.push({
      va: buf.readUInt32LE(s + 12),
      vsize: buf.readUInt32LE(s + 8),
      rawOff: buf.readUInt32LE(s + 20),
      rawSize: buf.readUInt32LE(s + 16),
    });
  }
  const rvaToOff = (rva) => {
    for (const s of sections) {
      if (rva >= s.va && rva < s.va + Math.max(s.vsize, s.rawSize)) {
        return s.rawOff + (rva - s.va);
      }
    }
    throw new Error(`unmapped RVA 0x${rva.toString(16)}`);
  };
  const expOff = rvaToOff(exportDirRva);
  const numNames = buf.readUInt32LE(expOff + 24);
  const namesRva = buf.readUInt32LE(expOff + 32);
  const namesOff = rvaToOff(namesRva);
  const names = new Set();
  for (let i = 0; i < numNames; i++) {
    const strOff = rvaToOff(buf.readUInt32LE(namesOff + i * 4));
    const end = buf.indexOf(0, strOff);
    names.add(buf.toString('utf8', strOff, end));
  }
  return names;
}

test('P0-P1 compiler diagnostics enforce all 9 static coroutine, ECS v3, and rollback rules', async () => {
  await withTempDir('tsfg-p0p1-diag-', async (dir) => {
    expectDiagnostic(dir, 'd_coro_borrow', `
      function* bad(xs: i32[]): Coroutine<YieldWait, i32, void> {
        const s: ReadSpan<i32> = xs;
        yield waitNextTick();
        return s[0];
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-borrow-across-yield');

    expectDiagnostic(dir, 'd_coro_scratch', `
      function* bad(arena: ScratchArena): Coroutine<YieldWait, i32, void> {
        const buf: ScratchSpan<i32> = arena.allocSpan<i32>(4);
        buf[0] = 1;
        yield waitNextTick();
        return buf[0];
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-scratch-across-yield');

    expectDiagnostic(dir, 'd_coro_ecs_escape', `
      @component class Pos { x: f32 = 0; }
      function* badEcs(lk: Lookup<Pos>, e: Handle<unknown>): Coroutine<YieldWait, i32, void> {
        yield waitNextTick();
        const p = lk.getOrTrap(e);
        return p.x > 0 ? 1 : 0;
      }
      export function main(): i32 { return 0; }
    `, 'r10-coro-ecs-escape');

    expectDiagnostic(dir, 'd_coro_gpu', `
      @gpu_kernel
      function badGpu(): void {
        const w = waitNextTick();
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-gpu-forbidden');

    expectDiagnostic(dir, 'd_coro_val_ref', `
      @coroutine @component
      function* badValRef(s: string): Coroutine<YieldWait, i32, void> {
        yield waitNextTick();
        return 0;
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-value-ref-slot');

    expectDiagnostic(dir, 'd_coro_rec_del', `
      @coroutine @component
      function* ping(n: i32): Coroutine<YieldWait, i32, void> {
        if (n <= 0) return 0;
        return yield* pong(n - 1);
      }
      @coroutine @component
      function* pong(n: i32): Coroutine<YieldWait, i32, void> {
        yield waitNextTick();
        return yield* ping(n - 1);
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-recursive-delegate');

    expectDiagnostic(dir, 'd_coro_map_iter', `
      @coroutine @component
      function* badMapIter(): Coroutine<YieldWait, i32, void> {
        const m = new Map<i32, i32>();
        let sum: i32 = 0;
        for (const [k, v] of m) {
          yield waitNextTick();
          sum = sum + k + v;
        }
        return sum;
      }
      export function main(): i32 { return 0; }
    `, 'r03-coro-map-iter-alloc');

    expectDiagnostic(dir, 'd_sys_cycle', `
      @component class Tag { v: i32 = 0; }
      @stage("FixedUpdate", { after: ["s2"] })
      @system function s1(q: Query<[Read<Tag>]>): void {}
      @stage("FixedUpdate", { after: ["s1"] })
      @system function s2(q: Query<[Read<Tag>]>): void {}
      export function main(): i32 { return 0; }
    `, 'r10-system-cycle');

    expectDiagnostic(dir, 'd_rb_global', `
      let gCounter: i32 = 0;
      function innerTouch(): void { gCounter += 1; }
      @rollback_safe
      export function rbStep(): i32 {
        innerTouch();
        return 1;
      }
      export function main(): i32 { return rbStep(); }
    `, 'r10-rollback-global-mutation');
  });
});

test('P0-P1 Form B zero-GC coroutine, FixedArray, TypedArrayView direct pass, and det-math match VM === AOT', async () => {
  await withTempDir('tsfg-p0p1-exec-', async (dir) => {
    const cases = [
      {
        name: 'coro_form_b',
        code: `
          @coroutine @component
          function* sub(base: i32): Coroutine<YieldWait, i32, i32> {
            const d: i32 = yield waitNextTick();
            return base + d;
          }
          @coroutine @component
          function* outer(base: i32): Coroutine<YieldWait, i32, i32> {
            const r: i32 = yield* sub(base);
            return r + 10;
          }
          export function main(): i32 {
            const co = outer(5);
            const s1 = co.stepRaw(3);
            const s2 = co.stepRaw(7);
            if (s1.done || !s2.done) return -1;
            return s2.returned;
          }
        `,
        expectValue: 22,
        expectZeroGc: true,
      },
      {
        name: 'fixed_array_bag',
        code: `
          @component class Bag {
            small!: FixedArray<i32, 4>;
            big!: FixedArray<f32, 64>;
          }
          export function main(): i32 {
            const b = new Bag();
            b.small[0] = 10;
            b.small[3] = 20;
            b.big[63] = 3.0;
            return b.small[0] + b.small[3] + toI32(b.big[63]) + toI32(b.small.length) + toI32(b.big.length);
          }
        `,
        expectValue: 101,
      },
      {
        name: 'typed_view_direct',
        code: `
          function sumViews(u: Uint8ArrayView, i: Int32ArrayView, f: Float32ArrayView): i32 {
            return toI32(u[0]) + i[1] + toI32(f[0]) + toI32(u.length) + toI32(i.length) + toI32(f.length);
          }
          export function main(): i32 {
            const u: u8[] = [10, 20];
            const i: i32[] = [1, 100];
            const f: f32[] = [96.0, 2.0];
            return sumViews(u, i, f);
          }
        `,
        expectValue: 212,
      },
      {
        name: 'det_math_and_prng',
        code: `
          export function main(): i32 {
            const a = fx32FromI32(3);
            const b = fx32FromI32(4);
            const p = pcg32Seed(42, 54);
            const r0 = p.nextU32();
            const s = detSinF32(0.5);
            const c = detCosF32(0.5);
            const norm = s * s + c * c;
            if (norm < 0.999 || norm > 1.001) return -1;
            if (fx32ToI32(fxMul(a, b)) !== 12) return -2;
            if (r0 === 0) return -3;
            return fx32ToI32(fxSqrt(fx32FromI32(25)));
          }
        `,
        expectValue: 5,
      },
    ];

    for (const c of cases) {
      const tsPath = path.join(dir, `${c.name}.ts`);
      writeFileSync(tsPath, c.code, 'utf8');
      const vm = runBin(TSFGC, ['run', tsPath, '--json']);
      assert.equal(vm.status, 0, `${c.name} tsfgc run failed: ${vm.stderr}\n${vm.stdout}`);
      const vmOut = JSON.parse(vm.stdout.trim());
      assert.equal(vmOut.i32, c.expectValue, `${c.name} VM value mismatch: ${vm.stdout}`);
      if (c.expectZeroGc) {
        assert.equal(Number(vmOut.gcAllocCount ?? 0), 0, `${c.name} expected zero GC allocations`);
      }

      const exePath = path.join(dir, `${c.name}.exe`);
      const aotBuild = runBin(TSFGC, ['aot', tsPath, '--mode', 'exe', '--out', exePath]);
      assert.equal(aotBuild.status, 0, `${c.name} tsfgc aot failed: ${aotBuild.stderr}\n${aotBuild.stdout}`);
      const aotRun = runBin(exePath, []);
      assert.equal(aotRun.status, 0, `${c.name} AOT run failed: ${aotRun.stderr}\n${aotRun.stdout}`);
      const aotOut = JSON.parse(aotRun.stdout.trim());
      assert.equal(aotOut.status, 'ok', `${c.name} AOT status mismatch: ${aotRun.stdout}`);
      assert.equal(aotOut.i32, c.expectValue, `${c.name} AOT value mismatch: ${aotRun.stdout}`);
      if (c.expectZeroGc) {
        assert.equal(Number(aotOut.gcAllocCount ?? 0), 0, `${c.name} AOT expected zero GC allocations`);
      }
    }
  });
});

test('tsfgc test, bindgen C/C++, and tsfg_compartment_* PE exports work end-to-end', async () => {
  await withTempDir('tsfg-p0p1-cli-', async (dir) => {
    const suitePath = path.join(dir, 'suite.ts');
    writeFileSync(suitePath, `
      @test
      @max_fuel(500)
      @max_alloc_bytes(0)
      export function testAdd(): bool { return 2 + 2 === 4; }

      @test_dual_tier
      export function testDual(): i32 { return 42; }

      @property_test({ runs: 25 })
      export function testProp(x: i32): bool { return x === x; }
      export function main(): i32 { return 0; }
    `, 'utf8');
    const tr = runBin(TSFGC, ['test', suitePath, '--dual-tier', '--json']);
    assert.equal(tr.status, 0, `tsfgc test failed: ${tr.stderr}\n${tr.stdout}`);
    const trJson = JSON.parse(tr.stdout.trim());
    assert.equal(trJson.failed, 0);
    assert.ok(trJson.passed >= 3);

    const abiPath = path.join(dir, 'abi.ts');
    writeFileSync(abiPath, `
      @value @abi export class Payload {
        weights!: FixedArray<f32, 8>;
      }
      export interface HitCircle { readonly kind: "circle"; readonly radius: f32; }
      export interface HitBox { readonly kind: "box"; readonly w: f32; readonly h: f32; }
      export type HitShape = HitCircle | HitBox;
    `, 'utf8');
    const hPath = path.join(dir, 'abi.h');
    const bgC = runBin(TSFGC, ['bindgen', '--lang', 'c', '--input', abiPath, '--output', hPath]);
    assert.equal(bgC.status, 0, `tsfgc bindgen c failed: ${bgC.stderr}\n${bgC.stdout}`);
    const header = readFileSync(hPath, 'utf8');
    assert.ok(header.includes('HitShape'), 'generated C header missing HitShape');

    assert.ok(existsSync(RUNTIME_DLL), `missing ${RUNTIME_DLL}`);
    const exports = parsePeExportNames(RUNTIME_DLL);
    const required = [
      'tsfg_compartment_create', 'tsfg_compartment_destroy', 'tsfg_compartment_load_module',
      'tsfg_compartment_load_module_with_tmeta', 'tsfg_compartment_verify_tmeta',
      'tsfg_compartment_unload', 'tsfg_compartment_call', 'tsfg_compartment_call_i32',
      'tsfg_compartment_register_host_fn', 'tsfg_compartment_check_capability',
      'tsfg_compartment_check_ecs_access', 'tsfg_compartment_reset_frame',
      'tsfg_compartment_set_rollback_token', 'tsfg_compartment_trip',
      'tsfg_compartment_is_tripped', 'tsfg_compartment_get_status',
      'tsfg_compartment_get_last_error', 'tsfg_compartment_stats',
    ];
    for (const sym of required) {
      assert.ok(exports.has(sym), `missing PE export ${sym} in ${RUNTIME_DLL}`);
    }
  });
});
