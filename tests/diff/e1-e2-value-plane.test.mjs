// SPDX-License-Identifier: MIT
// E1 + E2 Value-Plane Differential Tests (VM === AOT)
// Covers:
//   1. 10,000-iteration nested `withScratch` + `ScratchSpan<T>` + `Vec2f..Mat4f` + `ByteWriter`/`ByteReader`
//      inside `@no_alloc @no_gc` -> `gcAllocDelta === 0`, `arenaUsedBytes === 0`, bit-exact VM === AOT.
//   2. IEEE-754 edge cases (`-0.0`, canonical `NaN`, subnormals, zero-FMA `vecDot` & `mat4Mul`) bit-exact VM === AOT.
//   3. Exception unwind safety (`throw` inside nested `withScratch` caught outside -> `arenaUsedBytes === 0`),
//      `with_scratch_call`, `with_scratch_expr`, `allocReadSpan<T>`, and GC `Span<u8>`-backed `ByteReader`/`ByteWriter`.
//   4. Runtime trap parity (`r05-execution-abort-oom` / `TSFG_TRAP_OOM`, `r01-t-bounds` on `ScratchSpan` & `ByteReader`/`ByteWriter`).
//   5. Negative compile-time diagnostics: `r01-scratch-managed-elem`, `r03-scratch-escape`, `r01-span-borrow-conflict`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  runCoreIrUnified,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { resolveFrontendExe, resolveTempDir, resolveVmExe } from '../../compiler/tsfg-paths.mjs';

function runFrontendHirRaw(source) {
  const frontendExe = resolveFrontendExe();
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify({ rootFile: '/src/main.ts', files: [{ path: '/src/main.ts', content: source }] }),
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `tsfg-frontend crashed (${res.status}): ${res.stderr}`);
  return JSON.parse(res.stdout);
}

function runAotExe(exePath, entry, args = [], fuel = undefined) {
  const cli = ['--entry', entry];
  if (args.length > 0) cli.push('--args', args.join(','));
  if (fuel !== undefined) cli.push('--fuel', String(fuel));
  const run = spawnSync(exePath, cli, { windowsHide: true, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  const lines = run.stdout.trim().split(/\r?\n/).filter(Boolean);
  assert.ok(lines.length > 0, `AOT exe produced empty stdout (exit ${run.status}): ${run.stderr}`);
  return JSON.parse(lines[lines.length - 1]);
}

function assertDiagCode(source, expectedCode, label) {
  const resp = runFrontendHirRaw(source);
  assert.equal(resp.status, 'error', `${label}: expected compile error '${expectedCode}', got ok`);
  const codes = (resp.diagnostics ?? []).map((d) => d.code);
  assert.ok(
    codes.includes(expectedCode),
    `${label}: expected diagnostic '${expectedCode}', got [${codes.join(', ')}]`,
  );
}

test('E1+E2 Hot Loop: 10,000 iterations nested withScratch + Vec2f..Mat4f + ByteWriter/ByteReader inside @no_alloc @no_gc (VM === AOT, 0 GenGc)', async () => {
  const workDir = path.join(resolveTempDir('e1-e2-hot-loop'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
@no_alloc
@no_gc
export function runHotLoop(iters: i32): u32 {
  let accBits: u32 = 0;
  let i: i32 = 0;
  while (i < iters) {
    const stepHash: u32 = withScratch((outer) => {
      const buf = outer.allocSpan<u8>(64);
      const scalars = outer.allocSpan<i32>(4);
      scalars[0] = i;
      scalars[1] = i + 1;
      scalars[2] = i * 3;
      scalars[3] = scalars[0] + scalars[1] + scalars[2];

      const angle: f32 = toF32(i & 63) * 0.05;
      const axis = vecNormalize(vec3f(0.0, 1.0, 0.25));
      const q = quatfFromAxisAngle(axis, angle);
      const q2 = quatMul(q, quatfIdentity());
      const qs = quatSlerp(quatfIdentity(), q2, 0.5);
      const trs = mat4fTRS(vec3f(toF32(i & 15), 2.0, -3.0), qs, vec3f(1.5, 1.5, 1.5));
      const m = mat4Mul(mat4fIdentity(), mat4Transpose(trs));
      const p4 = mat4TransformVec4(m, vec4f(1.0, 2.0, 3.0, 1.0));
      const v2 = vecClamp(vecLerp(vec2f(p4.x, p4.y), vec2f(4.0, -4.0), 0.25), vec2f(-10.0, -10.0), vec2f(10.0, 10.0));
      const v3 = quatRotateVec3(qs, vecCross(vec3f(1.0, 0.0, 0.0), vec3f(0.0, 1.0, 0.0)));
      const d = vecDot(vecAdd(vecSub(vecMul(v3, vec3f(2.0, 2.0, 2.0)), vec3f(0.5, 0.5, 0.5)), vecScale(v3, 0.25)), v3);
      const lenSq = vecLengthSq(v2) + vecLength(v2);

      const bw = byteWriter(buf);
      bw.writeU8(toU8(i & 255));
      bw.writeI8(toI8((i & 63) - 32));
      bw.writeU16LE(toU16(i & 65535));
      bw.writeU16BE(toU16((i * 7) & 65535));
      bw.writeI16LE(toI16((i & 1023) - 512));
      bw.writeI16BE(toI16((i & 511) - 256));
      bw.writeI32LE(scalars[3]);
      bw.writeI32BE(-scalars[3]);
      bw.writeU32LE(f32ToU32Bits(d));
      bw.writeU32BE(f32ToU32Bits(lenSq));
      bw.writeF32LE(p4.z);
      bw.writeF32BE(p4.w);
      bw.writeI64LE(toI64(scalars[3]) * 1000);
      bw.writeU64BE(toU64(i) + 999999);
      bw.writeF64LE(toF64(d) + 0.125);
      const remAfterWrite = bw.remaining;

      const innerHash: u32 = withScratch((inner) => {
        const ro = inner.allocReadSpan<u8>(buf);
        const br = byteReader(ro);
        const r0 = toU32(br.readU8());
        const r1 = wrapU32(toI32(br.readI8()));
        const r2 = toU32(br.readU16LE());
        const r3 = toU32(br.readU16BE());
        const r4 = wrapU32(toI32(br.readI16LE()));
        const r5 = wrapU32(toI32(br.readI16BE()));
        const r6 = wrapU32(br.readI32LE());
        const r7 = wrapU32(br.readI32BE());
        const r8 = br.readU32LE();
        const r9 = br.readU32BE();
        const r10 = f32ToU32Bits(br.readF32LE());
        const r11 = f32ToU32Bits(br.readF32BE());
        const r12 = wrapU32(br.readI64LE());
        const r13 = wrapU32(br.readU64BE());
        const r14 = wrapU32(f64ToU64Bits(br.readF64LE()));
        br.seek(0);
        const rSeek = toU32(br.readU8()) + br.offset + remAfterWrite + ro.length;
        return (((r0 ^ r1 ^ r2 ^ r3 ^ r4 ^ r5) + (r6 ^ r7 ^ r8 ^ r9)) ^ (r10 ^ r11 ^ r12 ^ r13 ^ r14 ^ rSeek));
      });
      return innerHash;
    });
    accBits = (accBits * 16777619) ^ stepHash;
    i = i + 1;
  }
  return accBits;
}

@no_alloc
@no_gc
export function testMat4Perspective(): u32 {
  const m = mat4fPerspective(1.5707964, 1.5, 0.1, 100.0);
  const c0 = m.c0;
  const c2 = m.c2;
  return f32ToU32Bits(c0.x) ^ f32ToU32Bits(c2.z) ^ f32ToU32Bits(c2.w);
}
`;

    const entries = ['runHotLoop', 'testMat4Perspective'];
    const aotBin = await compileTsToWindowsAot(src, {
      entries,
      entry: 'runHotLoop',
      mode: 'exe',
      outDir: workDir,
      tag: 'e1_e2_hot',
      emitPdb: false,
    });

    const fuel = 100_000_000;
    const vm = (await runTsOnR05ZigVm(src, { entry: 'runHotLoop', args: ['10000'], entries, fuel })).result;
    const aot = runAotExe(aotBin.exePath, 'runHotLoop', ['10000'], fuel);

    assert.equal(vm.status, 'ok', JSON.stringify(vm));
    assert.equal(aot.status, 'ok', JSON.stringify(aot));
    assert.equal(aot.u32, vm.u32, `VM (${vm.u32}) !== AOT (${aot.u32}) after 10,000 iterations`);
    assert.equal(vm.gcAllocDelta, 0, `VM must have 0 GenGc allocations, got ${vm.gcAllocDelta}`);
    assert.equal(aot.gcAllocDelta, 0, `AOT must have 0 GenGc allocations, got ${aot.gcAllocDelta}`);
    assert.equal(vm.arenaUsedBytes, 0, `VM arenaUsedBytes must rewind to 0, got ${vm.arenaUsedBytes}`);
    assert.equal(aot.arenaUsedBytes, 0, `AOT arenaUsedBytes must rewind to 0, got ${aot.arenaUsedBytes}`);
    assert.ok(vm.arenaPeakBytes > 0 && aot.arenaPeakBytes > 0, 'both backends must allocate from ValueArena');

    const vmPersp = (await runTsOnR05ZigVm(src, { entry: 'testMat4Perspective', args: [], entries })).result;
    const aotPersp = runAotExe(aotBin.exePath, 'testMat4Perspective', []);
    assert.equal(vmPersp.status, 'ok', JSON.stringify(vmPersp));
    assert.equal(aotPersp.status, 'ok', JSON.stringify(aotPersp));
    assert.equal(aotPersp.u32, vmPersp.u32);
    assert.equal(vmPersp.gcAllocDelta, 0);
    assert.equal(aotPersp.gcAllocDelta, 0);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E2 IEEE-754 Bit-Exact Determinism: -0.0, canonical NaN, subnormals, zero-FMA vecDot (VM === AOT)', async () => {
  const workDir = path.join(resolveTempDir('e2-ieee754'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
@no_alloc
@no_gc
export function testNegZeroBits(): u32 {
  const nz = u32BitsToF32(0x80000000);
  const v = vec4f(nz, 0.0, nz, 1.0);
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(8);
    const bw = byteWriter(buf);
    bw.writeF32LE(v.x);
    bw.writeF32BE(v.z);
    const br = byteReader(buf);
    const r0 = f32ToU32Bits(br.readF32LE());
    const r1 = f32ToU32Bits(br.readF32BE());
    return (r0 === 0x80000000 && r1 === 0x80000000) ? r0 : 1;
  });
}

@no_alloc
@no_gc
export function testSubnormalBits(): u32 {
  const sub = u32BitsToF32(0x00000001);
  const v = vecScale(vec2f(sub, sub), 2.0);
  return f32ToU32Bits(v.x);
}

@no_alloc
@no_gc
export function testCanonicalNanBits(): u32 {
  const customNan = u32BitsToF32(0x7FC12345);
  const v = vec3f(customNan, 1.0, 2.0);
  return f32ToU32Bits(v.x);
}

@no_alloc
@no_gc
export function testNoFmaDotBits(): u32 {
  const a = u32BitsToF32(0x3F800001);
  const b = u32BitsToF32(0x3F7FFFFF);
  const d = vecDot(vec2f(a, 1.0), vec2f(b, -1.0));
  return f32ToU32Bits(d);
}

@no_alloc
@no_gc
export function testZeroNormalizeBits(): u32 {
  const n = vecNormalize(vec4f(0.0, 0.0, 0.0, 0.0));
  return f32ToU32Bits(n.x) | f32ToU32Bits(n.w);
}

@no_alloc
@no_gc
export function testAll14ScratchScalarKinds(): u32 {
  return withScratch((a) => {
    const sb = a.allocSpan<bool>(2); sb[0] = true; sb[1] = false;
    const si8 = a.allocSpan<i8>(2); si8[0] = toI8(-120); si8[1] = toI8(120);
    const su8 = a.allocSpan<u8>(2); su8[0] = toU8(250); su8[1] = toU8(5);
    const si16 = a.allocSpan<i16>(2); si16[0] = toI16(-30000); si16[1] = toI16(1234);
    const su16 = a.allocSpan<u16>(2); su16[0] = toU16(65000); su16[1] = toU16(7);
    const sf16 = a.allocSpan<f16>(2); sf16[0] = toF16(1.5); sf16[1] = toF16(-2.25);
    const si32 = a.allocSpan<i32>(2); si32[0] = -100000; si32[1] = 200000;
    const su32 = a.allocSpan<u32>(2); su32[0] = 0xDEADBEEF; su32[1] = 42;
    const sf32 = a.allocSpan<f32>(2); sf32[0] = 3.5; sf32[1] = -0.5;
    const si64 = a.allocSpan<i64>(2); si64[0] = toI64(-9000000); si64[1] = toI64(123456);
    const su64 = a.allocSpan<u64>(2); su64[0] = toU64(987654321); su64[1] = toU64(11);
    const sis = a.allocSpan<isize>(2); sis[0] = toIsize(-77); sis[1] = toIsize(88);
    const sus = a.allocSpan<usize>(2); sus[0] = toUsize(99); sus[1] = toUsize(101);
    const sf64 = a.allocSpan<f64>(2); sf64[0] = 12.75; sf64[1] = -4.25;

    let h: u32 = sb[0] && !sb[1] ? 1 : 0;
    h = h ^ wrapU32(toI32(si8[0]) + toI32(si8[1]));
    h = h ^ (toU32(su8[0]) + toU32(su8[1]));
    h = h ^ wrapU32(toI32(si16[0]) + toI32(si16[1]));
    h = h ^ (toU32(su16[0]) + toU32(su16[1]));
    h = h ^ toU32(f16ToU16Bits(sf16[0])) ^ toU32(f16ToU16Bits(sf16[1]));
    h = h ^ wrapU32(si32[0] + si32[1]) ^ su32[0] ^ su32[1];
    h = h ^ f32ToU32Bits(sf32[0]) ^ f32ToU32Bits(sf32[1]);
    h = h ^ wrapU32(si64[0] + si64[1]) ^ wrapU32(su64[0] + su64[1]);
    h = h ^ wrapU32(sis[0] + sis[1]) ^ wrapU32(sus[0] + sus[1]);
    h = h ^ wrapU32(f64ToU64Bits(sf64[0])) ^ wrapU32(f64ToU64Bits(sf64[1]));
    return h;
  });
}
`;
    const entries = [
      'testNegZeroBits',
      'testSubnormalBits',
      'testCanonicalNanBits',
      'testNoFmaDotBits',
      'testZeroNormalizeBits',
      'testAll14ScratchScalarKinds',
    ];
    const aotBin = await compileTsToWindowsAot(src, {
      entries,
      entry: 'testNegZeroBits',
      mode: 'exe',
      outDir: workDir,
      tag: 'e2_ieee754',
      emitPdb: false,
    });

    const expected = [
      ['testNegZeroBits', 0x80000000],
      ['testSubnormalBits', 0x00000002],
      ['testCanonicalNanBits', 0x7fc00000],
      ['testNoFmaDotBits', 0x00000000],
      ['testZeroNormalizeBits', 0x00000000],
    ];
    for (const [fn, bits] of expected) {
      const vm = (await runTsOnR05ZigVm(src, { entry: fn, args: [], entries })).result;
      const aot = runAotExe(aotBin.exePath, fn, []);
      assert.equal(vm.status, 'ok', `${fn} VM: ${JSON.stringify(vm)}`);
      assert.equal(aot.status, 'ok', `${fn} AOT: ${JSON.stringify(aot)}`);
      assert.equal(vm.u32, bits, `${fn} VM bits mismatch`);
      assert.equal(aot.u32, bits, `${fn} AOT bits mismatch`);
      assert.equal(vm.gcAllocDelta, 0, `${fn} VM gcAllocDelta`);
      assert.equal(aot.gcAllocDelta, 0, `${fn} AOT gcAllocDelta`);
      assert.equal(vm.arenaUsedBytes, 0, `${fn} VM arenaUsedBytes`);
      assert.equal(aot.arenaUsedBytes, 0, `${fn} AOT arenaUsedBytes`);
    }

    const vm14 = (await runTsOnR05ZigVm(src, { entry: 'testAll14ScratchScalarKinds', args: [], entries })).result;
    const aot14 = runAotExe(aotBin.exePath, 'testAll14ScratchScalarKinds', []);
    assert.equal(vm14.status, 'ok', JSON.stringify(vm14));
    assert.equal(aot14.status, 'ok', JSON.stringify(aot14));
    assert.equal(aot14.u32, vm14.u32, 'all 14 ScratchSpan scalar kinds VM === AOT');
    assert.ok(vm14.u32 !== 0, 'all 14 ScratchSpan scalar kinds checksum non-zero');
    assert.equal(vm14.gcAllocDelta, 0);
    assert.equal(aot14.gcAllocDelta, 0);
    assert.equal(vm14.arenaUsedBytes, 0);
    assert.equal(aot14.arenaUsedBytes, 0);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E1+E2 Exception Unwind Safety, with_scratch_call, with_scratch_expr, and GC Span ByteCodec (VM === AOT)', async () => {
  const workDir = path.join(resolveTempDir('e1-e2-unwind'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
function scratchWorkerFn(arena: ScratchArena): i32 {
  const s = arena.allocSpan<i32>(64);
  s[0] = 100;
  s[63] = 23;
  return s[0] + s[63];
}

function scratchThrowingFn(arena: ScratchArena): i32 {
  const s = arena.allocSpan<u8>(4096);
  s[0] = 9;
  throw 777;
}

export function testNestedThrowUnwind(): i32 {
  let caught: i32 = 0;
  try {
    withScratch((outer) => {
      const b1 = outer.allocSpan<u8>(4096);
      b1[0] = 1;
      withScratch((inner) => {
        const b2 = inner.allocSpan<u8>(8192);
        b2[0] = 2;
        throw 42;
      });
    });
  } catch (e) {
    caught = 42;
  }
  // Allocate again after unwind to verify arena is fully reclaimed!
  const after = withScratch((a) => {
    const b = a.allocSpan<i32>(8);
    b[0] = caught + 8;
    return b[0];
  });
  return after;
}

export function testWithScratchCallAndThrow(): i32 {
  const okVal = withScratch(scratchWorkerFn);
  let excRecovered: i32 = 0;
  try {
    withScratch(scratchThrowingFn);
  } catch (e) {
    excRecovered = 10;
  }
  return okVal + excRecovered;
}

export function testWithScratchExprInLoop(): i32 {
  let total: i32 = 0;
  for (let k: i32 = 0; k < 5; k = k + withScratch((a) => toI32(a.allocSpan<i32>(2).length) - 1)) {
    total = total + k;
  }
  return total;
}

export function testGcSpanByteCodecAndAllocReadSpan(): u32 {
  const arr: u8[] = [0, 0, 0, 0, 0, 0, 0, 0];
  const sp = mutSpan(arr, 0, 8);
  const bw = byteWriter(sp);
  bw.writeU32LE(0x11223344);
  bw.writeU32BE(0x55667788);
  const roSp = readSpan(arr, 0, 8);
  const br = byteReader(roSp);
  const a0 = br.readU32LE();
  const a1 = br.readU32BE();
  const copyCheck: u32 = withScratch((a) => {
    const rs = a.allocReadSpan<u8>([10, 20, 30, 40]);
    const r2 = byteReader(rs);
    return toU32(r2.readU8()) + toU32(r2.readU8()) + toU32(r2.readU8()) + toU32(r2.readU8());
  });
  return (a0 ^ a1) + copyCheck;
}
`;
    const entries = [
      'testNestedThrowUnwind',
      'testWithScratchCallAndThrow',
      'testWithScratchExprInLoop',
      'testGcSpanByteCodecAndAllocReadSpan',
    ];
    const aotBin = await compileTsToWindowsAot(src, {
      entries,
      entry: 'testNestedThrowUnwind',
      mode: 'exe',
      outDir: workDir,
      tag: 'e1_e2_unwind',
      emitPdb: false,
    });

    const cases = [
      { fn: 'testNestedThrowUnwind', field: 'i32', expected: 50 },
      { fn: 'testWithScratchCallAndThrow', field: 'i32', expected: 133 },
      { fn: 'testWithScratchExprInLoop', field: 'i32', expected: 10 },
      { fn: 'testGcSpanByteCodecAndAllocReadSpan', field: 'u32', expected: ((0x11223344 ^ 0x55667788) >>> 0) + 100 },
    ];
    for (const tc of cases) {
      const vm = (await runTsOnR05ZigVm(src, { entry: tc.fn, args: [], entries })).result;
      const aot = runAotExe(aotBin.exePath, tc.fn, []);
      assert.equal(vm.status, 'ok', `${tc.fn} VM: ${JSON.stringify(vm)}`);
      assert.equal(aot.status, 'ok', `${tc.fn} AOT: ${JSON.stringify(aot)}`);
      assert.equal(vm[tc.field], tc.expected, `${tc.fn} VM result`);
      assert.equal(aot[tc.field], tc.expected, `${tc.fn} AOT result`);
      assert.equal(vm.arenaUsedBytes, 0, `${tc.fn} VM arenaUsedBytes must be 0 after unwind`);
      assert.equal(aot.arenaUsedBytes, 0, `${tc.fn} AOT arenaUsedBytes must be 0 after unwind`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E1+E2 Runtime Trap Parity (VM === AOT): Arena OOM, ScratchSpan OOB, ByteWriter OOB, ByteReader OOB/Seek', async () => {
  const workDir = path.join(resolveTempDir('e1-e2-traps'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
export function trapArenaOom(): i32 {
  return withScratch((a) => {
    const huge = a.allocSpan<u8>(80000);
    return toI32(huge.length);
  });
}

export function trapScratchOobRead(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    return s[4];
  });
}

export function trapScratchOobWrite(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[5] = 99;
    return s[0];
  });
}

export function trapByteWriterOob(): i32 {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(6);
    buf[4] = 0xAA;
    buf[5] = 0xAA;
    const bw = byteWriter(buf);
    bw.writeU32LE(0x12345678);
    // Only 2 bytes left -> MUST trap r01-t-bounds with zero partial write!
    bw.writeU32LE(0x99887766);
    return 0;
  });
}

export function trapByteReaderOob(): u32 {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(2);
    const br = byteReader(buf);
    return br.readU32LE();
  });
}

export function trapByteReaderSeekOob(): u32 {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(4);
    const br = byteReader(buf);
    br.seek(5);
    return br.offset;
  });
}
`;
    const entries = [
      'trapArenaOom',
      'trapScratchOobRead',
      'trapScratchOobWrite',
      'trapByteWriterOob',
      'trapByteReaderOob',
      'trapByteReaderSeekOob',
    ];
    const aotBin = await compileTsToWindowsAot(src, {
      entries,
      entry: 'trapArenaOom',
      mode: 'exe',
      outDir: workDir,
      tag: 'e1_e2_traps',
      emitPdb: false,
    });

    const trapCases = [
      { fn: 'trapArenaOom', code: 'r05-execution-abort-oom', trap: 12 },
      { fn: 'trapScratchOobRead', code: 'r01-t-bounds', trap: 4 },
      { fn: 'trapScratchOobWrite', code: 'r01-t-bounds', trap: 4 },
      { fn: 'trapByteWriterOob', code: 'r01-t-bounds', trap: 4 },
      { fn: 'trapByteReaderOob', code: 'r01-t-bounds', trap: 4 },
      { fn: 'trapByteReaderSeekOob', code: 'r01-t-bounds', trap: 4 },
    ];
    for (const tc of trapCases) {
      const vm = (await runTsOnR05ZigVm(src, { entry: tc.fn, args: [], entries })).result;
      const aot = runAotExe(aotBin.exePath, tc.fn, []);
      assert.equal(vm.status, 'trap', `${tc.fn} VM expected trap: ${JSON.stringify(vm)}`);
      assert.equal(aot.status, 'trap', `${tc.fn} AOT expected trap: ${JSON.stringify(aot)}`);
      assert.equal(vm.code, tc.code, `${tc.fn} VM trap code`);
      assert.equal(aot.code, tc.code, `${tc.fn} AOT trap code`);
      assert.equal(aot.trap, tc.trap, `${tc.fn} AOT trap numeric code`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('E1+E2 Negative Compile-Time Diagnostics: r01-scratch-managed-elem, r03-scratch-escape, r01-span-borrow-conflict', () => {
  // 1. r01-scratch-managed-elem
  assertDiagCode(
    `
export function badStringElem(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<string>(4);
    return toI32(s.length);
  });
}
`,
    'r01-scratch-managed-elem',
    'ScratchSpan<string>',
  );

  assertDiagCode(
    `
class Box { v: i32 = 0; }
export function badClassElem(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<Box>(4);
    return toI32(s.length);
  });
}
`,
    'r01-scratch-managed-elem',
    'ScratchSpan<class>',
  );

  // 2. r03-scratch-escape
  assertDiagCode(
    `
export function badReturnSpan(): ScratchSpan<i32> {
  return withScratch((a) => {
    return a.allocSpan<i32>(4);
  });
}
`,
    'r03-scratch-escape',
    'return ScratchSpan from withScratch',
  );

  assertDiagCode(
    `
export function badReturnArena(): ScratchArena {
  return withScratch((a) => {
    return a;
  });
}
`,
    'r03-scratch-escape',
    'return ScratchArena from withScratch',
  );

  assertDiagCode(
    `
export function badEscapeByteWriter(): ByteWriter {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(8);
    return byteWriter(buf);
  });
}
`,
    'r03-scratch-escape',
    'return scratch-backed ByteWriter from withScratch',
  );

  assertDiagCode(
    `
export function badInnerToOuterEscape(): i32 {
  return withScratch((outer) => {
    let escaped: ScratchSpan<i32> = outer.allocSpan<i32>(2);
    withScratch((inner) => {
      escaped = inner.allocSpan<i32>(2);
    });
    return escaped[0];
  });
}
`,
    'r03-scratch-escape',
    'inner ScratchSpan assigned to outer variable',
  );

  // 3. r01-span-borrow-conflict on ByteReader / ByteWriter
  assertDiagCode(
    `
export function badConcurrentWriterAndReader(): u32 {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(8);
    const bw = byteWriter(buf);
    const br = byteReader(buf);
    bw.writeU32LE(1);
    return br.readU32LE();
  });
}
`,
    'r01-span-borrow-conflict',
    'concurrent ByteWriter + ByteReader on ScratchSpan<u8>',
  );

  assertDiagCode(
    `
export function badMutateScratchWhileReaderLive(): u32 {
  return withScratch((a) => {
    const buf = a.allocSpan<u8>(8);
    const br = byteReader(buf);
    buf[0] = 9;
    return br.readU32LE();
  });
}
`,
    'r01-span-borrow-conflict',
    'mutate ScratchSpan<u8> while ByteReader is live',
  );

  assertDiagCode(
    `
export function badPushBackingWhileReaderLive(): u32 {
  const arr: u8[] = [1, 2, 3, 4];
  const ro = readSpan(arr, 0, 4);
  const br = byteReader(ro);
  arr.push(9);
  return br.readU32LE();
}
`,
    'r01-span-borrow-conflict',
    'push to u8[] while ByteReader over ReadSpan<u8> is live',
  );
});

test('E1+E2 Verifier Regressions: compound OOB eval-order & fuel parity, unconditional throw/trap in idx/RHS, and 64-bit idx/len OOB parity (VM === AOT)', async () => {
  const workDir = path.join(resolveTempDir('e1-e2-verifier-reg'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
let sideEffectHits: i32 = 0;

function sideEffectOrThrow(): i32 {
  sideEffectHits = sideEffectHits + 1;
  throw 999;
}

function failIdx(): i32 {
  throw 111;
}

function failRhs(): i32 {
  throw 222;
}

export function compoundOobFirstTrap(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[0] = 10;
    s[10] += sideEffectOrThrow();
    return s[0] + sideEffectHits;
  });
}

export function compoundValidOps(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[1] = 10;
    s[1] += 7;
    s[1] -= 3;
    return s[1];
  });
}

export function throwInIdxAndRhsUnwind(): i32 {
  let sum: i32 = 0;
  try {
    withScratch((a) => {
      const s = a.allocSpan<i32>(8);
      s[failIdx()] = 1;
    });
  } catch (e) {
    sum = sum + 1;
  }
  try {
    withScratch((a) => {
      const s = a.allocSpan<i32>(8);
      s[0] = failRhs();
    });
  } catch (e) {
    sum = sum + 10;
  }
  try {
    withScratch((a) => {
      const s = a.allocSpan<i32>(8);
      s[0] += failRhs();
    });
  } catch (e) {
    sum = sum + 100;
  }
  try {
    withScratch((a) => {
      const s = a.allocSpan<i32>(8);
      const v = s[failIdx()];
      sum = sum + v;
    });
  } catch (e) {
    sum = sum + 1000;
  }
  return sum;
}

export function uncondTrapInIdx(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    const z: i32 = 0;
    s[1 / z] = 9;
    return s[0];
  });
}

export function uncondTrapInRhs(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    const z: i32 = 0;
    s[0] += 1 / z;
    return s[0];
  });
}

enum OneCase { Only = 0 }

export function uncondNeverInIdx(c: OneCase): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    switch (c) {
      case OneCase.Only: return 1;
      default:
        s[toI32(assertNever(c))] = 5;
        return 0;
    }
  });
}

export function uncondNeverInRhs(c: OneCase): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    switch (c) {
      case OneCase.Only: return 1;
      default:
        s[0] += toI32(assertNever(c));
        return 0;
    }
  });
}

export function trapGetU64Wrap0(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[0] = 77;
    const idx: u64 = toU64(1) << 32;
    return s[idx];
  });
}

export function trapSetU64Wrap0(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[0] = 77;
    const idx: u64 = toU64(1) << 32;
    s[idx] = 88;
    return s[0];
  });
}

export function trapGetI64Neg1(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    const idx: i64 = toI64(-1);
    return s[idx];
  });
}

export function trapGetI64Wrap0(): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<i32>(4);
    s[0] = 77;
    const idx: i64 = toI64(1) << 32;
    return s[idx];
  });
}
`;
    const entries = [
      'compoundOobFirstTrap',
      'compoundValidOps',
      'throwInIdxAndRhsUnwind',
      'uncondTrapInIdx',
      'uncondTrapInRhs',
      'uncondNeverInIdx',
      'uncondNeverInRhs',
      'trapGetU64Wrap0',
      'trapSetU64Wrap0',
      'trapGetI64Neg1',
      'trapGetI64Wrap0',
    ];
    const aotBin = await compileTsToWindowsAot(src, {
      entries,
      entry: 'compoundValidOps',
      mode: 'exe',
      outDir: workDir,
      tag: 'e1_e2_vreg',
      emitPdb: false,
    });

    // (a) Compound OOB traps r01-t-bounds BEFORE evaluating RHS (exact trap + fuel parity!)
    const vmOobComp = (await runTsOnR05ZigVm(src, { entry: 'compoundOobFirstTrap', args: [], entries })).result;
    const aotOobComp = runAotExe(aotBin.exePath, 'compoundOobFirstTrap', []);
    assert.equal(vmOobComp.status, 'trap', JSON.stringify(vmOobComp));
    assert.equal(aotOobComp.status, 'trap', JSON.stringify(aotOobComp));
    assert.equal(vmOobComp.code, 'r01-t-bounds');
    assert.equal(aotOobComp.code, 'r01-t-bounds');
    assert.equal(aotOobComp.trap, 4);
    assert.equal(aotOobComp.fuelConsumed, vmOobComp.fuelConsumed, 'compound OOB fuelConsumed must match VM === AOT');

    // Valid compound += / -=
    const vmCompOk = (await runTsOnR05ZigVm(src, { entry: 'compoundValidOps', args: [], entries })).result;
    const aotCompOk = runAotExe(aotBin.exePath, 'compoundValidOps', []);
    assert.equal(vmCompOk.status, 'ok');
    assert.equal(aotCompOk.status, 'ok');
    assert.equal(vmCompOk.i32, 14);
    assert.equal(aotCompOk.i32, 14);
    assert.equal(vmCompOk.arenaUsedBytes, 0);
    assert.equal(aotCompOk.arenaUsedBytes, 0);

    // (b) Managed throw & unconditional trap in ScratchSpan idx/RHS
    const vmThr = (await runTsOnR05ZigVm(src, { entry: 'throwInIdxAndRhsUnwind', args: [], entries })).result;
    const aotThr = runAotExe(aotBin.exePath, 'throwInIdxAndRhsUnwind', []);
    assert.equal(vmThr.status, 'ok', JSON.stringify(vmThr));
    assert.equal(aotThr.status, 'ok', JSON.stringify(aotThr));
    assert.equal(vmThr.i32, 1111);
    assert.equal(aotThr.i32, 1111);
    assert.equal(vmThr.arenaUsedBytes, 0);
    assert.equal(aotThr.arenaUsedBytes, 0);

    for (const fn of ['uncondTrapInIdx', 'uncondTrapInRhs']) {
      const vmT = (await runTsOnR05ZigVm(src, { entry: fn, args: [], entries })).result;
      const aotT = runAotExe(aotBin.exePath, fn, []);
      assert.equal(vmT.status, 'trap', `${fn} VM: ${JSON.stringify(vmT)}`);
      assert.equal(aotT.status, 'trap', `${fn} AOT: ${JSON.stringify(aotT)}`);
      assert.equal(vmT.code, 'r01-t-divide-zero');
      assert.equal(aotT.code, 'r01-t-divide-zero');
    }

    // Unconditional assertNever() terminator directly inside ScratchSpan elem_set idx and compound RHS!
    for (const fn of ['uncondNeverInIdx', 'uncondNeverInRhs']) {
      const vmN = (await runTsOnR05ZigVm(src, { entry: fn, args: ['99'], entries })).result;
      const aotN = runAotExe(aotBin.exePath, fn, ['99']);
      assert.equal(vmN.status, 'trap', `${fn} VM: ${JSON.stringify(vmN)}`);
      assert.equal(aotN.status, 'trap', `${fn} AOT: ${JSON.stringify(aotN)}`);
      assert.equal(vmN.code, 'r01-t-narrow');
      assert.equal(aotN.code, 'r01-t-narrow');
      assert.equal(aotN.trap, 11);
    }

    // (c) 64-bit u64/i64 index truncation traps r01-t-bounds identically on VM and AOT
    for (const fn of ['trapGetU64Wrap0', 'trapSetU64Wrap0', 'trapGetI64Neg1', 'trapGetI64Wrap0']) {
      const vm64 = (await runTsOnR05ZigVm(src, { entry: fn, args: [], entries })).result;
      const aot64 = runAotExe(aotBin.exePath, fn, []);
      assert.equal(vm64.status, 'trap', `${fn} VM: ${JSON.stringify(vm64)}`);
      assert.equal(aot64.status, 'trap', `${fn} AOT: ${JSON.stringify(aot64)}`);
      assert.equal(vm64.code, 'r01-t-bounds');
      assert.equal(aot64.code, 'r01-t-bounds');
      assert.equal(aot64.trap, 4);
    }

    // (c2) Direct HIR Core IR proof: 64-bit alloc_span length (u64 0x1_0000_0000 & i64 -1)
    // guards ugt 0xFFFF_FFFF -> RT_TRAP_OOM (12) on BOTH AOT LLVM IR and VM!
    const baseSrc = `
export function allocLen64(n: u64): i32 {
  return withScratch((a) => {
    const s = a.allocSpan<u8>(4);
    return toI32(s.length) + toI32(wrapU32(n));
  });
}
`;
    const { hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: baseSrc }], { rootFile: '/src/main.ts' });
    const root = JSON.parse(hirJson.toString('utf8'));
    const prog = root.program;
    const fnAlloc = prog.functions.find((f) => f.name === 'allocLen64');
    // Patch alloc_span arg from literal 4 to param `n` (u64) so Core IR exercises 64-bit length directly!
    const scScope = fnAlloc.body.find((st) => st.kind === 'scratch_scope');
    scScope.body[0].expr.args[0] = {
      kind: 'local',
      type: 'u64',
      name: 'n',
      boolVal: false,
      envDepth: 0,
      envSlot: 0,
      fieldIndex: 0,
      vtableSlot: 0,
      prefix: false,
      optional: false,
      span: scScope.body[0].expr.args[0].span,
    };
    const patchedHir = JSON.stringify(root);
    const tbcPath = path.join(workDir, 'len64.tbc');
    const llPath = path.join(workDir, 'len64.ll');
    runCoreIrUnified(patchedHir, ['--emit=bytecode', `--out=${tbcPath}`]);
    runCoreIrUnified(patchedHir, ['--emit=llvm-ir', '--opt=O0', '--target=x86_64-pc-windows-msvc', `--out=${llPath}`]);
    const llText = await readFile(llPath, 'utf8');
    // Confirm AOT LLVM IR checks 64-bit ugt 4294967295 -> RT_TRAP_OOM (12)!
    assert.match(llText, /icmp ugt i64 .*, 4294967295/, 'AOT alloc_span must guard 64-bit length > 0xFFFF_FFFF');
    assert.match(llText, /call void @tsfg_rt_set_trap\(ptr .*, i32 12\)/, 'AOT 64-bit alloc_span must trap RT_TRAP_OOM (12)');

    // Run patched bytecode on VM with u64:4294967296 and i64:-1 -> both must trap r05-execution-abort-oom!
    const tbcBytes = await readFile(tbcPath);
    for (const argTok of ['u64:4294967296', 'i64:-1']) {
      const vmLen64 = spawnSync(resolveVmExe(), ['--fn-idx', '0', '--args', argTok], {
        input: tbcBytes,
        encoding: 'utf8',
        windowsHide: true,
      });
      const vmLen64Res = JSON.parse(vmLen64.stdout.trim().split(/\r?\n/).pop());
      assert.equal(vmLen64Res.status, 'trap', `${argTok}: ${JSON.stringify(vmLen64Res)}`);
      assert.equal(vmLen64Res.code, 'r05-execution-abort-oom', `${argTok}: trap code`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});
