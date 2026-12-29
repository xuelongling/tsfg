// SPDX-License-Identifier: MIT
// Wave P4-2 E2E Acceptance Test:
//   1. Chained Vec*f/Quatf/Mat4f/fx* methods + .xy/.xyz/.zw swizzles + contextual f32/fx32/fx64 literals
//      (vec3d-trs-skinning rewrite with original-form checksum parity, VM === Stencil === AOT, gcAllocs == 0)
//   2. Combat HUD using `using guard = arena.scopeMark()`, SmallVec, FixedMap, FixedSet, BitSet, and
//      arena.format("HP: {}/{}", hp, maxHp) (VM === Stencil === AOT, gcAllocs == 0, r01-t-bounds traps)
//   3. Compile-time negative checks (implicit f64 -> f32, arena.format placeholder mismatch, r03-scratch-escape)
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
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

const EXE_EXT = process.platform === 'win32' ? '.exe' : '';
const FRONTEND = resolveFrontendExe();
const CORE_IR = resolveCoreIrExe();
const CORE_IR_DLL = path.join(path.dirname(CORE_IR), 'tsfg_core_ir.dll');
const RUNTIME_DLL = resolveRuntimeDll();
const RUNTIME_LIB = resolveRuntimeLib();
const RUNTIME_EXE = resolveRuntimeExe();
const VM_EXE = resolveVmExe();
const CLOSURE_DIR = resolveLockedClosureDir();
const TSFGC = process.env.TSFG_TSFGC_EXE
  || (process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfgc${EXE_EXT}`) : '')
  || path.resolve(path.dirname(CORE_IR), '..', '..', 'tsfgc', `tsfgc${EXE_EXT}`);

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

function runBin(exe, args, { input = undefined, envExtra = {}, cwd = undefined } = {}) {
  return spawnSync(exe, args, {
    cwd,
    input,
    encoding: input ? null : 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: { ...baseEnv(), ...envExtra },
  });
}

function decodeText(bufOrStr) {
  if (typeof bufOrStr === 'string') return bufOrStr;
  return bufOrStr ? Buffer.from(bufOrStr).toString('utf8') : '';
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

function compileAndRunAllTiers(dir, name, code, entryArgs = [], { expectZeroGc = true, entryName = 'main' } = {}) {
  const projDir = path.join(dir, name);
  const srcPath = path.join(projDir, `${name}.ts`);
  const outDir = path.join(projDir, 'out');
  mkdirSync(projDir, { recursive: true });
  writeFileSync(srcPath, code, 'utf8');

  // 1. Emit .tbc via tsfgc build (project manifest) so we can run both plain VM and --stencil
  const projCfg = {
    name,
    version: '0.1.0',
    entries: [`${name}.ts`],
    entryFile: `${name}.ts`,
    entryFunction: entryName,
    reflection: 'full',
  };
  writeFileSync(path.join(projDir, 'tsfg.project.json'), JSON.stringify(projCfg, null, 2) + '\n', 'utf8');
  const buildRes = runBin(TSFGC, ['build', projDir, '--out', outDir, '--emit', 'tbc']);
  assert.equal(
    buildRes.status,
    0,
    `${name} tsfgc build --emit tbc failed:\n${decodeText(buildRes.stderr)}\n${decodeText(buildRes.stdout)}`,
  );

  const tbcFiles = existsSync(outDir) ? readdirSync(outDir).filter((f) => f.endsWith('.tbc')) : [];
  assert.ok(tbcFiles.length >= 1, `${name} missing emitted .tbc in ${outDir}`);
  const tbcPath = path.join(outDir, tbcFiles[0]);
  const tbcBytes = readFileSync(tbcPath);

  // Discover entry function index from tsfgc inspect
  const inspectRes = runBin(TSFGC, ['inspect', tbcPath]);
  assert.equal(
    inspectRes.status,
    0,
    `${name} tsfgc inspect failed:\n${decodeText(inspectRes.stderr)}\n${decodeText(inspectRes.stdout)}`,
  );
  const inspectText = decodeText(inspectRes.stdout);
  let fnIdx = null;
  const fnRe = new RegExp(`\\[(\\d+)\\]\\s+${entryName}\\b`);
  const fnMatch = fnRe.exec(inspectText);
  if (fnMatch) {
    fnIdx = Number(fnMatch[1]);
  } else {
    try {
      const parsed = JSON.parse(inspectText);
      const list = parsed.functions || parsed.exports || [];
      const hit = list.find((f) => f.name === entryName);
      if (hit && Number.isInteger(hit.index ?? hit.id)) fnIdx = hit.index ?? hit.id;
    } catch {
      // fall through to diagnostic assert
    }
  }
  assert.notEqual(fnIdx, null, `${name} could not find '${entryName}' fn index in inspect output:\n${inspectText}`);

  const vmArgsBase = ['--run', String(fnIdx), '--fuel', '500000000'];
  if (entryArgs.length > 0) vmArgsBase.push('--args', entryArgs.join(','));

  // 2. VM (interpreter) via tsfg-vm.exe
  const vmRes = runBin(VM_EXE, vmArgsBase, { input: tbcBytes });
  assert.equal(
    vmRes.status,
    0,
    `${name} VM failed:\n${decodeText(vmRes.stderr)}\n${decodeText(vmRes.stdout)}`,
  );
  const vmOut = JSON.parse(decodeText(vmRes.stdout).trim());

  // 3. Stencil (copy-and-patch) via tsfg-vm.exe --stencil
  const stencilRes = runBin(VM_EXE, [...vmArgsBase, '--stencil'], { input: tbcBytes });
  assert.equal(
    stencilRes.status,
    0,
    `${name} Stencil failed:\n${decodeText(stencilRes.stderr)}\n${decodeText(stencilRes.stdout)}`,
  );
  const stencilOut = JSON.parse(decodeText(stencilRes.stdout).trim());

  // 4. Also verify tsfgc run --json matches
  const runArgs = ['run', srcPath, '--entry', entryName, '--fuel', '500000000', '--json'];
  if (entryArgs.length > 0) runArgs.push('--args', entryArgs.join(','));
  const cliVmRes = runBin(TSFGC, runArgs);
  assert.equal(
    cliVmRes.status,
    0,
    `${name} tsfgc run failed:\n${decodeText(cliVmRes.stderr)}\n${decodeText(cliVmRes.stdout)}`,
  );
  const cliVmOut = JSON.parse(decodeText(cliVmRes.stdout).trim());

  // 5. AOT standalone executable
  const exePath = path.join(dir, `${name}${EXE_EXT}`);
  const aotBuildArgs = ['aot', srcPath, '--entry', entryName, '--mode', 'exe', '--out', exePath];
  const aotBuild = runBin(TSFGC, aotBuildArgs);
  assert.equal(
    aotBuild.status,
    0,
    `${name} tsfgc aot failed:\n${decodeText(aotBuild.stderr)}\n${decodeText(aotBuild.stdout)}`,
  );
  const aotRunArgs = entryArgs.length > 0 ? ['--args', entryArgs.join(',')] : [];
  const aotRes = runBin(exePath, aotRunArgs);
  assert.equal(
    aotRes.status,
    0,
    `${name} AOT run failed:\n${decodeText(aotRes.stderr)}\n${decodeText(aotRes.stdout)}`,
  );
  const aotOut = JSON.parse(decodeText(aotRes.stdout).trim());

  assert.equal(aotOut.status, 'ok', `${name} AOT status != ok: ${JSON.stringify(aotOut)}`);
  assert.equal(vmOut.i32, stencilOut.i32, `${name} VM vs Stencil mismatch: ${vmOut.i32} vs ${stencilOut.i32}`);
  assert.equal(vmOut.i32, cliVmOut.i32, `${name} VM vs tsfgc run mismatch: ${vmOut.i32} vs ${cliVmOut.i32}`);
  assert.equal(vmOut.i32, aotOut.i32, `${name} VM vs AOT mismatch: ${vmOut.i32} vs ${aotOut.i32}`);

  if (expectZeroGc) {
    assert.equal(Number(vmOut.gcAllocCount ?? 0), 0, `${name} VM gcAllocCount != 0: ${JSON.stringify(vmOut)}`);
    assert.equal(Number(stencilOut.gcAllocCount ?? 0), 0, `${name} Stencil gcAllocCount != 0: ${JSON.stringify(stencilOut)}`);
    assert.equal(Number(cliVmOut.gcAllocCount ?? 0), 0, `${name} tsfgc run gcAllocCount != 0: ${JSON.stringify(cliVmOut)}`);
    assert.equal(Number(aotOut.gcAllocCount ?? 0), 0, `${name} AOT gcAllocCount != 0: ${JSON.stringify(aotOut)}`);
  }

  return { vmOut, stencilOut, cliVmOut, aotOut };
}

function expectDiagnostic(dir, name, code, expectedCode) {
  const tsPath = path.join(dir, `${name}.ts`);
  writeFileSync(tsPath, code, 'utf8');
  const res = runBin(TSFGC, ['run', tsPath, '--json']);
  const combined = `${decodeText(res.stdout)}\n${decodeText(res.stderr)}`;
  assert.notEqual(res.status, 0, `${name} expected compile failure with '${expectedCode}', got exit 0:\n${combined}`);
  assert.ok(combined.includes(expectedCode), `${name} expected '${expectedCode}', got:\n${combined}`);
}

function expectTrap(dir, name, code, expectedTrap) {
  const tsPath = path.join(dir, `${name}.ts`);
  writeFileSync(tsPath, code, 'utf8');
  const res = runBin(TSFGC, ['run', tsPath, '--json']);
  const combined = `${decodeText(res.stdout)}\n${decodeText(res.stderr)}`;
  assert.notEqual(res.status, 0, `${name} expected runtime trap '${expectedTrap}', got exit 0:\n${combined}`);
  assert.ok(combined.includes(expectedTrap), `${name} expected trap '${expectedTrap}', got:\n${combined}`);
}

test('P4-2 chained Vec3f/Quatf/Mat4f/fx* methods, swizzles, and contextual literals match VM === Stencil === AOT with 0 GC allocs', async () => {
  await withTempDir('tsfg-p4-2-math-', async (dir) => {
    const prefixTrs = `
      @no_alloc
      @no_gc
      function stepHierarchy(joints: i32, stepIdx: i32): i32 {
        const angleBase: f32 = toF32(stepIdx) * toF32(0.03125);
        const qAxis: Quatf = quatfFromAxisAngle(vec3f(toF32(0.0), toF32(1.0), toF32(0.0)), angleBase);
        const qStep: Quatf = quatMul(quatfIdentity(), qAxis);
        const parentTrs: Mat4f = mat4fTRS(
          vec3f(toF32(1.25), toF32(-0.5), toF32(2.0)),
          qStep,
          vec3f(toF32(1.0), toF32(1.0), toF32(1.0))
        );
        let acc: Vec3f = vec3f(toF32(0.0), toF32(0.0), toF32(0.0));
        for (let i: i32 = 0; i < joints; i = i + 1) {
          const fi: f32 = toF32(i) * toF32(0.00390625);
          const localPos: Vec3f = vec3f(fi, fi * toF32(0.5), toF32(1.0) - fi);
          const rotPos: Vec3f = quatRotateVec3(qStep, localPos);
          const localMat: Mat4f = mat4fTRS(rotPos, qStep, vec3f(toF32(1.0), toF32(1.0), toF32(1.0)));
          const worldMat: Mat4f = mat4Mul(parentTrs, localMat);
          const p4: Vec4f = mat4TransformVec4(worldMat, vec4f(localPos.x, localPos.y, localPos.z, toF32(1.0)));
          acc = vecAdd(acc, vec3f(p4.x, p4.y, p4.z));
        }
        return toI32(acc.x * toF32(16.0)) ^ toI32(acc.y * toF32(16.0)) ^ toI32(acc.z * toF32(16.0));
      }
      export function main(): i32 {
        let chk: i32 = 0;
        for (let s: i32 = 0; s < 16; s = s + 1) {
          chk = wrapI32(chk * 31) ^ stepHierarchy(128, s);
        }
        return chk;
      }
    `;

    const chainedTrs = `
      @no_alloc
      @no_gc
      function stepHierarchy(joints: i32, stepIdx: i32): i32 {
        const angleBase: f32 = toF32(stepIdx) * 0.03125;
        const qAxis: Quatf = quatfFromAxisAngle(vec3f(0.0, 1.0, 0.0), angleBase);
        const qStep: Quatf = quatfIdentity().mul(qAxis);
        const parentTrs: Mat4f = mat4fTRS(vec3f(1.25, -0.5, 2.0), qStep, vec3f(1.0, 1.0, 1.0));
        let acc: Vec3f = vec3f(0.0, 0.0, 0.0);
        for (let i: i32 = 0; i < joints; i = i + 1) {
          const fi: f32 = toF32(i) * 0.00390625;
          const localPos: Vec3f = vec3f(fi, fi * 0.5, 1.0 - fi);
          const rotPos: Vec3f = qStep.rot(localPos);
          const localMat: Mat4f = mat4fTRS(rotPos, qStep, vec3f(1.0, 1.0, 1.0));
          const worldMat: Mat4f = parentTrs.mul(localMat);
          const xy: Vec2f = localPos.xy;
          const p4: Vec4f = worldMat.transformVec4(vec4f(xy.x, xy.y, localPos.z, 1.0));
          acc = acc.add(p4.xyz);
        }
        return toI32(acc.x * 16.0) ^ toI32(acc.y * 16.0) ^ toI32(acc.z * 16.0);
      }
      export function main(): i32 {
        let chk: i32 = 0;
        for (let s: i32 = 0; s < 16; s = s + 1) {
          chk = wrapI32(chk * 31) ^ stepHierarchy(128, s);
        }
        return chk;
      }
    `;

    const prefixOut = compileAndRunAllTiers(dir, 'trs_prefix', prefixTrs);
    const chainedOut = compileAndRunAllTiers(dir, 'trs_chained', chainedTrs);
    assert.equal(
      chainedOut.vmOut.i32,
      prefixOut.vmOut.i32,
      `chained TRS rewrite diverged from prefix reference: ${chainedOut.vmOut.i32} vs ${prefixOut.vmOut.i32}`,
    );

    const extrasCode = `
      @no_alloc
      @no_gc
      export function main(): i32 {
        const a: Vec3f = vec3f(6.0, 8.0, 2.0);
        const b: Vec3f = vec3f(2.0, 4.0, 1.0);
        const d: Vec3f = a.div(b).min(vec3f(5.0, 3.0, 5.0)).max(vec3f(1.0, 1.0, 1.0));
        const q0: Quatf = quatfIdentity().norm();
        const q1: Quatf = quatfFromAxisAngle(vec3f(0.0, 1.0, 0.0), 0.5).norm();
        const ql: Quatf = q0.lerp(q1, 0.5).norm();
        const m: Mat4f = mat4fTRS(vec3f(1.0, 2.0, 3.0), ql, vec3f(1.0, 1.0, 1.0));
        const tp: Vec3f = m.transformPoint3(vec3f(1.0, 0.0, 0.0));
        const v4: Vec4f = vec4f(1.0, 2.0, 3.0, 4.0);
        const zw: Vec2f = v4.zw;
        const fxA: fx32 = 3.0;
        const fxB: fx32 = 4.0;
        const fxLen: i32 = fx32ToI32(fxA.mul(fxB).add(fxA));
        const fx64Root: i32 = toI32(fx64ToI64(fx64Sqrt(fx64FromI64(9 as i64))));
        return toI32(d.x + d.y + d.z + zw.x + zw.y + tp.x + tp.y + tp.z) + fxLen + fx64Root;
      }
    `;
    const extrasOut = compileAndRunAllTiers(dir, 'ergonomics_extras', extrasCode);
    assert.ok(extrasOut.vmOut.i32 > 0, `unexpected extras result: ${extrasOut.vmOut.i32}`);

    const vfxCode = `
      export function main(): i32 {
        const vfx: Vec2fx = vec2fx(3.0, 4.0);
        return fx32ToI32(vfx.lenSq());
      }
    `;
    const vfxOut = compileAndRunAllTiers(dir, 'vec2fx_methods', vfxCode, [], { expectZeroGc: false });
    assert.equal(vfxOut.vmOut.i32, 25, `unexpected Vec2fx.lenSq result: ${vfxOut.vmOut.i32}`);
  });
});

test('P4-2 combat HUD with using scopeMark, SmallVec, FixedMap, FixedSet, BitSet, and arena.format matches VM === Stencil === AOT with 0 GC allocs and r01-t-bounds traps', async () => {
  await withTempDir('tsfg-p4-2-hud-', async (dir) => {
    const hudCode = `
      @no_alloc
      @no_gc
      function computeHudChecksum(hp: i32, maxHp: i32): i32 {
        return withScratch<i32>((arena: ScratchArena): i32 => {
          using guard = arena.scopeMark();
          using zone = profilerZone("combat_hud");
          const dmg = smallVec<i32, 8>();
          dmg.push(15);
          dmg.push(25);
          dmg.push(10);
          let totalDmg: i32 = 0;
          for (let i: u32 = 0; i < dmg.length; i = i + 1) {
            totalDmg = totalDmg + dmg.get(i);
          }
          const popped: i32 = dmg.pop();

          const stats = fixedMap<i32, i32, 16>();
          stats.set(1, hp - totalDmg);
          stats.set(2, maxHp);
          stats.set(3, popped);
          const curHp: i32 = stats.get(1) ?? 0;
          const hadDeleted: bool = stats.delete(3);
          let mapAcc: i32 = 0;
          for (let s: u32 = 0; s < stats.slotCount(); s = s + 1) {
            const k = stats.keyAt(s);
            const v = stats.valueAt(s);
            if (k !== undefined && v !== undefined) {
              mapAcc = mapAcc + k * 100 + v;
            }
          }

          const buffs = fixedSet<i32, 8>();
          const addedA: bool = buffs.add(7);
          const addedDup: bool = buffs.add(7);
          const addedB: bool = buffs.add(11);
          const setBonus: i32 = (addedA && !addedDup && addedB && buffs.has(11)) ? 10 : 0;

          const flags = bitSet<128>();
          flags.set(3);
          flags.set(65);
          flags.set(127);
          flags.toggle(3);
          const other = bitSet<128>();
          other.set(65);
          other.set(4);
          flags.unionWith(other);
          const bitsCount: i32 = toI32(flags.count());
          const firstBit: i32 = flags.nextSetBit(0);

          const label: StringView = arena.format("HP: {}/{}", curHp, maxHp);
          return toI32(label.byteLength) + (hadDeleted ? 1 : 0) + mapAcc + setBonus + bitsCount * 10 + firstBit + toI32(dmg.length);
        });
      }

      export function main(): i32 {
        return computeHudChecksum(120, 200);
      }
    `;

    // HP: 70/200 -> length 10
    // hadDeleted = true -> 1
    // stats: (1 -> 70) + (2 -> 200) -> 100+70 + 200+200 = 570
    // setBonus = 10
    // flags: {4, 65, 127} -> count 3 (*10 = 30), nextSetBit(0) = 4
    // dmg.length after pop = 2
    // total = 10 + 1 + 570 + 10 + 30 + 4 + 2 = 627
    const out = compileAndRunAllTiers(dir, 'combat_hud', hudCode);
    assert.equal(out.vmOut.i32, 627, `combat HUD checksum mismatch: ${out.vmOut.i32}`);
    assert.equal(Number(out.vmOut.arenaUsedBytes ?? 0), 0, `using scopeMark leaked arena bytes in VM: ${JSON.stringify(out.vmOut)}`);
    assert.equal(Number(out.aotOut.arenaUsedBytes ?? 0), 0, `using scopeMark leaked arena bytes in AOT: ${JSON.stringify(out.aotOut)}`);

    // Also verify Path 1 SmallVec.readSpan() and nested mutating return expressions match VM === Stencil === AOT.
    const svReadSpan = compileAndRunAllTiers(dir, 'smallvec_readspan', `
      export function main(): i32 {
        const dmg = smallVec<i32, 8>();
        dmg.push(15);
        dmg.push(25);
        dmg.push(10);
        let t: i32 = 0;
        const sp: ReadSpan<i32> = dmg.readSpan();
        for (let i: u32 = 0; i < sp.length; i = i + 1) {
          t = t + sp[i];
        }
        return t + dmg.pop() + toI32(dmg.length);
      }
    `, [], { expectZeroGc: false });
    assert.equal(svReadSpan.vmOut.i32, 62, `smallvec_readspan mismatch: ${svReadSpan.vmOut.i32}`);

    const svNestedPop = compileAndRunAllTiers(dir, 'smallvec_nested_pop', `
      export function main(): i32 {
        const dmg = smallVec<i32, 8>();
        dmg.push(15);
        dmg.push(25);
        dmg.push(10);
        let t: i32 = 0;
        for (let i: u32 = 0; i < dmg.length; i = i + 1) {
          t = t + dmg.get(i);
        }
        return t + dmg.pop() + toI32(dmg.length);
      }
    `, [], { expectZeroGc: false });
    assert.equal(svNestedPop.vmOut.i32, 62, `smallvec_nested_pop mismatch: ${svNestedPop.vmOut.i32}`);

    expectTrap(dir, 'trap_smallvec_overflow', `
      export function main(): i32 {
        const sv = smallVec<i32, 2>();
        sv.push(1);
        sv.push(2);
        sv.push(3);
        return toI32(sv.length);
      }
    `, 'r01-t-bounds');

    expectTrap(dir, 'trap_fixedmap_overflow', `
      export function main(): i32 {
        const fm = fixedMap<i32, i32, 2>();
        fm.set(1, 10);
        fm.set(2, 20);
        fm.set(3, 30);
        return toI32(fm.size);
      }
    `, 'r01-t-bounds');

    expectTrap(dir, 'trap_bitset_oob', `
      export function main(): i32 {
        const bs = bitSet<64>();
        bs.set(64);
        return toI32(bs.count());
      }
    `, 'r01-t-bounds');

    // Wave P4-5: ByteWriter + ProfilerZoneGuard `using` guards (zero GC allocs, VM === Stencil === AOT).
    const usingGuardsOut = compileAndRunAllTiers(dir, 'using_byte_writer_and_zone', `
      export function main(): i32 {
        return withScratch<i32>((arena: ScratchArena): i32 => {
          using _z: ProfilerZoneGuard = profilerZone("p4_5_using_zone");
          const buf: ScratchSpan<u8> = arena.allocSpan<u8>(16 as u32);
          let sum: i32 = 0;
          {
            using bw: ByteWriter = byteWriter(buf);
            bw.writeU32LE(42 as u32);
            bw.writeI32LE(58);
            sum = toI32(bw.offset);
          }
          const br: ByteReader = byteReader(buf);
          const a: i32 = toI32(br.readU32LE());
          const b: i32 = br.readI32LE();
          return a + b + sum;
        });
      }
    `);
    assert.equal(usingGuardsOut.vmOut.i32, 108, `ByteWriter + ProfilerZoneGuard checksum mismatch: ${usingGuardsOut.vmOut.i32}`);
    assert.equal(Number(usingGuardsOut.vmOut.arenaUsedBytes ?? 0), 0);
    assert.equal(Number(usingGuardsOut.aotOut.arenaUsedBytes ?? 0), 0);
  });
});

test('P4-2 negative compile-time checks reject implicit f64->f32, arena.format mismatch, and r03-scratch-escape', async () => {
  await withTempDir('tsfg-p4-2-neg-', async (dir) => {
    expectDiagnostic(dir, 'neg_f64_to_f32', `
      export function main(): i32 {
        const a: f64 = 1.5;
        const b: f32 = a;
        return toI32(b);
      }
    `, 'f64');

    expectDiagnostic(dir, 'neg_format_mismatch', `
      export function main(): i32 {
        return withScratch<i32>((arena: ScratchArena): i32 => {
          const s: StringView = arena.format("HP: {}/{}", 42);
          return toI32(s.length);
        });
      }
    `, 'format');

    expectDiagnostic(dir, 'neg_scratch_escape', `
      export function main(): i32 {
        const leaked: StringView = withScratch<StringView>((arena: ScratchArena): StringView => {
          return arena.format("HP: {}", 10);
        });
        return toI32(leaked.byteLength);
      }
    `, 'r03-scratch-escape');
  });
});
