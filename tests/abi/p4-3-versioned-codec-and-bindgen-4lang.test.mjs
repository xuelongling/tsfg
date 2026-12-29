// SPDX-License-Identifier: MIT
// Wave P4-3 E2E Acceptance Gate:
//   1. VersionedCodec<T> ("TSFGVC01") 3-generation V1 -> V2 -> V3 save corpus
//      (add/remove/reorder, i8/i16->i32/i64, u16->u32/u64, f32->f64, fx32->fx64,
//      nested @value struct, FixedArray/SmallVec/BitSet grow+shrink, @value tagged union,
//      direct V1->V3 jump, V3->V3 fast path, and r01-t-bounds corrupt/truncated traps;
//      VM === Stencil === AOT).
//   2. Full-domain `tsfgc bindgen --exports --compartment` across all 4 languages:
//      C11 (clang -std=c11 -Wall -Wextra -Werror), C++20 (clang++ -std=c++20 -Wall -Wextra -Werror),
//      Zig (0.17.1), and Rust (1.100.1 -D warnings, gracefully skipped only if rustc absent).
//      Includes string-bearing struct (InputPoint > 256B UTF-8), empty-variant union (Miss),
//      Vec3f/Quatf/Mat4f/Fx32/Handle<Entity>/FixedArray/SmallVec/BitSet/ReadSpan/MutSpan/u8[],
//      negative Rust borrow-escape check, and 500 tsfg_rt_set_gc_stress(eng, 1) rounds per tier
//      with separate TsfgEngineHandle per tier (VM === AOT, 0 dangling pointers).
//   3. Standalone C++20 compile & 100k-entity single-submit mock ingest for both
//      include/extras/tsfg_godot4_multimesh_bridge.hpp and include/extras/tsfg_ue5_mass_bridge.hpp.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLockedClosureDir,
  resolveRuntimeDll,
  resolveRuntimeExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveVmExe,
  resolveWindowsSdkPaths,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..', '..');
const EXE_EXT = process.platform === 'win32' ? '.exe' : '';
const HOT_EXT = process.platform === 'win32' ? '.dll' : '.so';
const HOT_MODE = process.platform === 'win32' ? 'hot-dll' : 'hot-so';

const FRONTEND = resolveFrontendExe();
const CORE_IR = resolveCoreIrExe();
const CORE_IR_DLL = path.join(path.dirname(CORE_IR), process.platform === 'win32' ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so');
const RUNTIME_DLL = resolveRuntimeDll();
const RUNTIME_LIB = resolveRuntimeLib();
const RUNTIME_EXE = resolveRuntimeExe();
const VM_EXE = resolveVmExe();
const CLOSURE_DIR = resolveLockedClosureDir();
const ZIG_EXE = resolveZigExe();
const WIN_SDK = process.platform === 'win32' ? resolveWindowsSdkPaths() : null;
const TSFGC = process.env.TSFG_TSFGC_EXE
  || process.env.TSFGC_EXE
  || (process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfgc${EXE_EXT}`) : '')
  || path.resolve(path.dirname(RUNTIME_LIB), '..', 'tsfgc', `tsfgc${EXE_EXT}`);
const INCLUDE_DIR = process.env.TSFG_SDK_ROOT && existsSync(path.join(process.env.TSFG_SDK_ROOT, 'include', 'tsfg_runtime.h'))
  ? path.join(process.env.TSFG_SDK_ROOT, 'include')
  : path.join(REPO_ROOT, 'include');

function findOnPath(exeName) {
  const cmd = process.platform === 'win32' ? 'where.exe' : 'which';
  const r = spawnSync(cmd, [exeName], { encoding: 'utf8', windowsHide: true });
  if (r.status === 0 && r.stdout) {
    const first = r.stdout.split(/\r?\n/).map((s) => s.trim()).find(Boolean);
    if (first && existsSync(first)) return first;
  }
  return null;
}

function resolveLlvmTool(name) {
  const file = `${name}${EXE_EXT}`;
  if (CLOSURE_DIR) {
    const p = path.join(CLOSURE_DIR, 'llvm', 'bin', file);
    if (existsSync(p)) return p;
  }
  return findOnPath(file);
}

function resolveRustc() {
  if (process.env.RUSTC && existsSync(process.env.RUSTC)) return process.env.RUSTC;
  const fromPath = findOnPath(`rustc${EXE_EXT}`);
  if (fromPath) return fromPath;
  if (process.env.CARGO_HOME) {
    const cand = path.join(process.env.CARGO_HOME, 'bin', `rustc${EXE_EXT}`);
    if (existsSync(cand)) return cand;
  }
  return null;
}

const CLANG_EXE = resolveLlvmTool('clang');
const CLANGXX_EXE = resolveLlvmTool('clang++');
const RUSTC_EXE = resolveRustc();

function baseEnv() {
  const env = {
    ...process.env,
    TSFG_FRONTEND_EXE: FRONTEND,
    TSFG_CORE_IR_DLL: CORE_IR_DLL,
    TSFG_CORE_IR_LIB: CORE_IR_DLL,
    TSFG_RUNTIME_DLL: RUNTIME_DLL,
    TSFG_RUNTIME_LIB: RUNTIME_LIB,
    TSFG_RUNTIME_EXE: RUNTIME_EXE,
    TSFG_VM_EXE: VM_EXE,
    TSFG_TSFGC_EXE: TSFGC,
  };
  if (CLOSURE_DIR) env.TSFG_AOT_TOOLCHAIN_DIR = CLOSURE_DIR;
  if (ZIG_EXE && existsSync(ZIG_EXE)) env.TSFG_LOCKED_ZIG = ZIG_EXE;
  delete env.TSFG_CORE_IR_EXE;
  return env;
}

function runBin(exe, args, { input = undefined, cwd = undefined, envExtra = {} } = {}) {
  return spawnSync(exe, args, {
    cwd,
    input,
    encoding: input ? null : 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
    env: { ...baseEnv(), ...envExtra },
  });
}

function asText(v) {
  return typeof v === 'string' ? v : (v ? Buffer.from(v).toString('utf8') : '');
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

function buildTbcProject(dir, name, code, entryName = 'main') {
  const projDir = path.join(dir, name);
  const srcPath = path.join(projDir, `${name}.ts`);
  const outDir = path.join(projDir, 'out');
  mkdirSync(projDir, { recursive: true });
  writeFileSync(srcPath, code, 'utf8');
  writeFileSync(
    path.join(projDir, 'tsfg.project.json'),
    JSON.stringify({
      name,
      version: '0.1.0',
      entries: [`${name}.ts`],
      entryFile: `${name}.ts`,
      entryFunction: entryName,
      reflection: 'full',
    }, null, 2) + '\n',
    'utf8',
  );
  const buildRes = runBin(TSFGC, ['build', projDir, '--out', outDir, '--emit', 'tbc']);
  assert.equal(buildRes.status, 0, `${name} build failed:\n${asText(buildRes.stderr)}\n${asText(buildRes.stdout)}`);
  const tbcFiles = existsSync(outDir) ? readdirSync(outDir).filter((f) => f.endsWith('.tbc')) : [];
  assert.ok(tbcFiles.length >= 1, `${name} missing .tbc in ${outDir}`);
  const tbcPath = path.join(outDir, tbcFiles[0]);
  const inspectRes = runBin(TSFGC, ['inspect', tbcPath]);
  assert.equal(inspectRes.status, 0, `${name} inspect failed:\n${asText(inspectRes.stderr)}`);
  const inspectObj = JSON.parse(asText(inspectRes.stdout));
  const entry = inspectObj.functions.find((f) => f.name === entryName);
  assert.ok(entry, `${name} missing entry ${entryName}`);
  return { projDir, srcPath, tbcPath, tbcBytes: readFileSync(tbcPath), fnIdx: String(entry.index) };
}

function runAllTiersMatch(dir, name, code, expectedI32) {
  const { projDir, srcPath, tbcBytes, fnIdx } = buildTbcProject(dir, name, code);
  const vmRes = runBin(VM_EXE, ['--run', fnIdx, '--fuel', '500000000'], { input: tbcBytes });
  assert.equal(vmRes.status, 0, `${name} VM failed:\n${asText(vmRes.stderr)}\n${asText(vmRes.stdout)}`);
  const vmOut = JSON.parse(asText(vmRes.stdout).trim());

  const stRes = runBin(VM_EXE, ['--run', fnIdx, '--fuel', '500000000', '--stencil'], { input: tbcBytes });
  assert.equal(stRes.status, 0, `${name} Stencil failed:\n${asText(stRes.stderr)}\n${asText(stRes.stdout)}`);
  const stOut = JSON.parse(asText(stRes.stdout).trim());

  const exePath = path.join(projDir, `${name}${EXE_EXT}`);
  const aotBuild = runBin(TSFGC, ['aot', srcPath, '--entry', 'main', '--mode', 'exe', '--out', exePath]);
  assert.equal(aotBuild.status, 0, `${name} AOT build failed:\n${asText(aotBuild.stderr)}\n${asText(aotBuild.stdout)}`);
  const aotRes = runBin(exePath, []);
  assert.equal(aotRes.status, 0, `${name} AOT run failed:\n${asText(aotRes.stderr)}\n${asText(aotRes.stdout)}`);
  const aotOut = JSON.parse(asText(aotRes.stdout).trim());

  assert.equal(vmOut.status, 'ok', `${name} VM status != ok: ${JSON.stringify(vmOut)}`);
  assert.equal(stOut.status, 'ok', `${name} Stencil status != ok: ${JSON.stringify(stOut)}`);
  assert.equal(aotOut.status, 'ok', `${name} AOT status != ok: ${JSON.stringify(aotOut)}`);
  assert.equal(vmOut.i32, expectedI32, `${name} VM expected ${expectedI32}, got ${vmOut.i32}`);
  assert.equal(stOut.i32, vmOut.i32, `${name} Stencil mismatch: ${stOut.i32} vs ${vmOut.i32}`);
  assert.equal(aotOut.i32, vmOut.i32, `${name} AOT mismatch: ${aotOut.i32} vs ${vmOut.i32}`);
}

function expectTrapAllTiers(dir, name, code, expectedTrap = 'r01-t-bounds') {
  const { projDir, srcPath, tbcBytes, fnIdx } = buildTbcProject(dir, name, code);
  const vmObj = JSON.parse(asText(runBin(VM_EXE, ['--run', fnIdx, '--fuel', '500000000'], { input: tbcBytes }).stdout).trim());
  const stObj = JSON.parse(asText(runBin(VM_EXE, ['--run', fnIdx, '--fuel', '500000000', '--stencil'], { input: tbcBytes }).stdout).trim());
  const exePath = path.join(projDir, `${name}${EXE_EXT}`);
  const aotBuild = runBin(TSFGC, ['aot', srcPath, '--entry', 'main', '--mode', 'exe', '--out', exePath]);
  assert.equal(aotBuild.status, 0, `${name} AOT build failed:\n${asText(aotBuild.stderr)}`);
  const aotObj = JSON.parse(asText(runBin(exePath, []).stdout).trim());
  for (const [tier, obj] of [['VM', vmObj], ['Stencil', stObj], ['AOT', aotObj]]) {
    assert.equal(obj.status, 'trap', `${name} ${tier} expected trap ${expectedTrap}, got ${JSON.stringify(obj)}`);
    assert.equal(obj.code, expectedTrap, `${name} ${tier} expected ${expectedTrap}, got ${JSON.stringify(obj)}`);
  }
}

function clangCompileAndLink(srcPath, outExe, { isCpp, includeDirs = [], extraArgs = [], linkRuntime = true } = {}) {
  const compiler = isCpp ? CLANGXX_EXE : CLANG_EXE;
  assert.ok(compiler, `missing ${isCpp ? 'clang++' : 'clang'}`);
  const args = [
    isCpp ? '-std=c++20' : '-std=c11',
    '-O2',
    '-Wall',
    '-Wextra',
    '-Werror',
    '-D_CRT_SECURE_NO_WARNINGS',
    ...includeDirs.map((d) => `-I${d}`),
    ...extraArgs,
  ];
  if (process.platform === 'win32' && WIN_SDK) {
    args.push(
      '-target', 'x86_64-pc-windows-msvc',
      '-isystem', WIN_SDK.msvcInc,
      '-isystem', WIN_SDK.ucrtInc,
      '-isystem', WIN_SDK.umInc,
      '-isystem', WIN_SDK.sharedInc,
    );
  }
  args.push(srcPath);
  if (linkRuntime) args.push(RUNTIME_LIB);
  if (process.platform === 'win32' && WIN_SDK) {
    args.push(
      `-L${WIN_SDK.msvcLib}`,
      `-L${WIN_SDK.ucrtLib}`,
      `-L${WIN_SDK.umLib}`,
      '-fuse-ld=lld',
      '-Xlinker', '/NODEFAULTLIB',
      '-Xlinker', 'libcmt.lib',
      ...(isCpp ? ['-Xlinker', 'libcpmt.lib'] : []),
      '-Xlinker', 'libvcruntime.lib',
      '-Xlinker', 'libucrt.lib',
      '-Xlinker', 'kernel32.lib',
      '-Xlinker', 'ntdll.lib',
      '-Xlinker', 'advapi32.lib',
      '-Xlinker', 'bcrypt.lib',
      '-Xlinker', 'ws2_32.lib',
    );
  } else {
    args.push('-lpthread', '-ldl', '-lm');
  }
  args.push('-o', outExe);
  const res = spawnSync(compiler, args, { encoding: 'utf8', windowsHide: true, maxBuffer: 16 * 1024 * 1024 });
  assert.equal(res.status, 0, `${path.basename(compiler)} failed on ${path.basename(srcPath)}:\n${res.stderr}\n${res.stdout}`);
}

test('VersionedCodec<T> TSFGVC01 V1->V2->V3 evolution, containers, tagged unions, and bounds traps (VM === Stencil === AOT)', async () => {
  await withTempDir('tsfg-p4-3-vc-', async (dir) => {
    const evolutionPureSrc = `
@value class NestedV1 { a: i16 = 0; oldTag: u8 = 0; }
@value class NestedV2 { bonus: i32 = 77; a: i32 = 0; }
@value class NestedV3 { a: i64 = 0; bonus: i32 = 77; tag3: u16 = 513; }
interface HitV1 { readonly kind: "hit"; dmg: i16; }
interface HealV1 { readonly kind: "heal"; amt: u16; }
type EventV1 = HitV1 | HealV1;
interface HealV2 { readonly kind: "heal"; amt: u32; }
interface HitV2 { readonly kind: "hit"; crit: bool; dmg: i32; }
type EventV2 = HealV2 | HitV2;
@value class SaveV1 {
  hp: i16 = 0; deprecatedId: u16 = 0; ratio: f32 = 0.0; speed: fx32 = fx32FromI32(0); tiny: i8 = 0;
  pos: Vec3f = vec3f(0.0, 0.0, 0.0); slots!: FixedArray<i16, 3>; nested: NestedV1 = new NestedV1(); evt: EventV1;
  constructor(evt: EventV1) { this.evt = evt; }
}
@value class SaveV2 {
  evt: EventV2; shield: i32 = 250; nested: NestedV2 = new NestedV2(); ratio: f64 = 0.0; hp: i32 = 0; tiny: i32 = 0;
  speed: fx64 = fx64FromI64(0); slots!: FixedArray<i32, 4>; pos: Vec3f = vec3f(0.0, 0.0, 0.0);
  constructor(evt: EventV2) { this.evt = evt; }
}
@value class SaveV3 {
  hp: i64 = 0; extra: u64 = 9999; shield: i32 = 250; tiny: i64 = 0; ratio: f64 = 0.0; speed: fx64 = fx64FromI64(0);
  slots!: FixedArray<i32, 4>; pos: Vec3f = vec3f(0.0, 0.0, 0.0); nested: NestedV3 = new NestedV3(); evt: EventV2;
  constructor(evt: EventV2) { this.evt = evt; }
}
export function main(): i32 {
  return withScratch((arena: ScratchArena): i32 => {
    const h1: u64 = VersionedCodec.schemaHash<SaveV1>();
    const h2: u64 = VersionedCodec.schemaHash<SaveV2>();
    const h3: u64 = VersionedCodec.schemaHash<SaveV3>();
    if (h1 === (0 as u64) || h1 === h2 || h2 === h3 || h1 === h3) return -1;
    const hit1: EventV1 = { kind: "hit", dmg: 321 as i16 };
    const v1 = new SaveV1(hit1);
    v1.slots[0] = -10; v1.slots[1] = 200; v1.slots[2] = -300;
    v1.hp = -1234; v1.deprecatedId = 4321; v1.ratio = 1.5; v1.speed = fx32FromI32(3); v1.tiny = -42;
    v1.pos = vec3f(1.25, -2.5, 4.0);
    const n1 = new NestedV1(); n1.a = -555; n1.oldTag = 99; v1.nested = n1;
    const b1: ScratchSpan<u8> = arena.allocSpan<u8>(1024);
    let len1: u32 = 0;
    { using w1 = byteWriter(b1); VersionedCodec.encode<SaveV1>(v1, w1); len1 = w1.offset; }
    if (b1[0] !== (84 as u8) || b1[1] !== (83 as u8) || b1[2] !== (70 as u8) || b1[3] !== (71 as u8)) return -2;
    if (b1[4] !== (86 as u8) || b1[5] !== (67 as u8) || b1[6] !== (48 as u8) || b1[7] !== (49 as u8)) return -3;
    if (len1 < (24 as u32)) return -4;
    const v2: SaveV2 = VersionedCodec.decode<SaveV2>(byteReader(b1));
    if (v2.hp !== -1234 || v2.shield !== 250 || v2.tiny !== -42 || v2.ratio !== 1.5 || fx64ToI64(v2.speed) !== (3 as i64)) return -10;
    if (v2.slots[0] !== -10 || v2.slots[1] !== 200 || v2.slots[2] !== -300 || v2.slots[3] !== 0) return -11;
    if (v2.pos.x !== 1.25 || v2.pos.y !== -2.5 || v2.pos.z !== 4.0) return -12;
    if (v2.nested.a !== -555 || v2.nested.bonus !== 77) return -13;
    const e2 = v2.evt;
    let e2Dmg: i32 = -1;
    if (e2.kind === "hit") { if (e2.crit) return -14; e2Dmg = e2.dmg; }
    if (e2Dmg !== 321) return -15;
    const b2: ScratchSpan<u8> = arena.allocSpan<u8>(1024);
    { using w2 = byteWriter(b2); VersionedCodec.encode<SaveV2>(v2, w2); }
    const v3: SaveV3 = VersionedCodec.decode<SaveV3>(byteReader(b2));
    if (v3.hp !== (-1234 as i64) || v3.extra !== (9999 as u64) || v3.shield !== 250 || v3.tiny !== (-42 as i64)) return -20;
    if (v3.ratio !== 1.5 || fx64ToI64(v3.speed) !== (3 as i64)) return -21;
    if (v3.nested.a !== (-555 as i64) || v3.nested.bonus !== 77 || v3.nested.tag3 !== (513 as u16)) return -22;
    const v3j: SaveV3 = VersionedCodec.decode<SaveV3>(byteReader(b1));
    if (v3j.hp !== (-1234 as i64) || v3j.shield !== 250 || v3j.extra !== (9999 as u64) || v3j.nested.tag3 !== (513 as u16)) return -30;
    const b3: ScratchSpan<u8> = arena.allocSpan<u8>(1024);
    { using w3 = byteWriter(b3); VersionedCodec.encode<SaveV3>(v3, w3); }
    const v3f: SaveV3 = VersionedCodec.decode<SaveV3>(byteReader(b3));
    const e3f = v3f.evt;
    let e3fDmg: i32 = -1;
    if (e3f.kind === "hit") { e3fDmg = e3f.dmg; }
    if (e3fDmg !== 321) return -40;
    return wrapI32(toI32(v3f.hp) + v3f.shield + toI32(v3f.extra) + toI32(v3f.nested.a) + v3f.nested.bonus + toI32(v3f.nested.tag3) + e3fDmg);
  });
}
`;
    runAllTiersMatch(dir, 'vc_evolution_pure', evolutionPureSrc, 9371);

    const containersSrc = `
@value class BagV1 {
  removedId: u64 = 0x1122334455667788 as u64;
  bag: SmallVec<i16, 4> = smallVec<i16, 4>();
  flags: BitSet<64> = bitSet<64>();
  grid!: FixedArray<u16, 4>;
}
@value class BagV2 {
  bag: SmallVec<i32, 6> = smallVec<i32, 6>();
  flags: BitSet<128> = bitSet<128>();
  grid!: FixedArray<u32, 2>;
  keepDefault: u32 = 888;
}
@value class BagV3 {
  bag: SmallVec<i64, 6> = smallVec<i64, 6>();
  flags: BitSet<64> = bitSet<64>();
  keepDefault: u64 = 123;
}
export function main(): i32 {
  const s1 = new BagV1();
  s1.grid[0] = 10; s1.grid[1] = 20; s1.grid[2] = 30; s1.grid[3] = 40;
  s1.removedId = 0xAABBCCDDEEFF0011 as u64;
  s1.bag.push(-11); s1.bag.push(22); s1.bag.push(-33);
  s1.flags.set(5); s1.flags.set(63);
  const buf: u8[] = [];
  for (let i: i32 = 0; i < 1024; i = i + 1) buf.push(0);
  { using w = byteWriter(mutSpan(buf, 0, 1024)); VersionedCodec.encode<BagV1>(s1, w); }
  const s2: BagV2 = VersionedCodec.decode<BagV2>(byteReader(readSpan(buf, 0, 1024)));
  if (s2.keepDefault !== (888 as u32) || s2.bag.length !== (3 as u32)) return -1;
  if (s2.bag.get(0) !== -11 || s2.bag.get(1) !== 22 || s2.bag.get(2) !== -33) return -2;
  if (!s2.flags.has(5) || !s2.flags.has(63) || s2.flags.has(64)) return -3;
  if (s2.grid[0] !== (10 as u32) || s2.grid[1] !== (20 as u32)) return -4;
  s2.flags.set(100);
  const buf2: u8[] = [];
  for (let i: i32 = 0; i < 1024; i = i + 1) buf2.push(0);
  { using w2 = byteWriter(mutSpan(buf2, 0, 1024)); VersionedCodec.encode<BagV2>(s2, w2); }
  const s3: BagV3 = VersionedCodec.decode<BagV3>(byteReader(readSpan(buf2, 0, 1024)));
  if (s3.keepDefault !== (888 as u64) || s3.bag.length !== (3 as u32)) return -10;
  if (s3.bag.get(0) !== (-11 as i64) || s3.bag.get(2) !== (-33 as i64)) return -11;
  if (!s3.flags.has(5) || !s3.flags.has(63)) return -12;
  return toI32(s3.keepDefault) + toI32(s3.bag.get(1)) + toI32(s2.grid[0] + s2.grid[1]);
}
`;
    runAllTiersMatch(dir, 'vc_containers', containersSrc, 940);

    expectTrapAllTiers(dir, 'vc_bad_magic', `
@value class P { x: i32 = 1; }
export function main(): i32 {
  return withScratch((arena: ScratchArena): i32 => {
    const b: ScratchSpan<u8> = arena.allocSpan<u8>(128);
    { using w = byteWriter(b); VersionedCodec.encode<P>(new P(), w); }
    b[0] = (0xFF as u8);
    return VersionedCodec.decode<P>(byteReader(b)).x;
  });
}
`);
    expectTrapAllTiers(dir, 'vc_truncated', `
@value class P { x: i32 = 1; y: i64 = 2; }
export function main(): i32 {
  return withScratch((arena: ScratchArena): i32 => {
    const b: ScratchSpan<u8> = arena.allocSpan<u8>(16);
    b[0] = (84 as u8); b[1] = (83 as u8); b[2] = (70 as u8); b[3] = (71 as u8);
    b[4] = (86 as u8); b[5] = (67 as u8); b[6] = (48 as u8); b[7] = (49 as u8);
    return VersionedCodec.decode<P>(byteReader(b)).x;
  });
}
`);
    expectTrapAllTiers(dir, 'vc_bad_field_len', `
@value class P { x: i32 = 1; }
export function main(): i32 {
  return withScratch((arena: ScratchArena): i32 => {
    const b: ScratchSpan<u8> = arena.allocSpan<u8>(128);
    { using w = byteWriter(b); VersionedCodec.encode<P>(new P(), w); }
    b[32] = (0 as u8); b[33] = (0 as u8); b[34] = (1 as u8); b[35] = (0 as u8);
    return VersionedCodec.decode<P>(byteReader(b)).x;
  });
}
`);
  });
});

test('Full-domain bindgen --exports --compartment in C11, C++20, Zig 0.17, and Rust (500 gc_stress rounds per tier)', async () => {
  await withTempDir('tsfg-p4-3-bg-', async (dir) => {
    const contractTs = `// Full value-domain bindgen contract (incl. string struct & empty-variant union)
export interface InputPoint {
  px: f32;
  py: f32;
  label: string;
}

@value export class PhysicsItem {
  pos: Vec3f = vec3f(0.0, 0.0, 0.0);
  rot: Quatf = quatfIdentity();
  mat: Mat4f = mat4fIdentity();
  speed: Fx32 = fx32FromI32(0);
  weights!: FixedArray<f32, 4>;
  ids: SmallVec<i32, 8> = smallVec<i32, 8>();
  mask: BitSet<128> = bitSet<128>();
  owner: u64 = 0;
}

export interface Circle { readonly kind: "circle"; radius: f32; }
export interface Box { readonly kind: "box"; w: f32; h: f32; }
export interface Miss { readonly kind: "miss"; }
export type Shape = Circle | Box | Miss;

declare function host_check_domain(
  pt: InputPoint,
  item: PhysicsItem,
  samples: ReadSpan<f32>,
  mutVals: Span<f32>,
  raw: u8[],
  sh: Shape
): i32;

export function runDomainCheck(round: i32): i32 {
  const longLabel = "lbl_" + "0123456789abcdef".repeat(20) + "_end";
  const pt: InputPoint = { px: 1.5, py: 2.5, label: longLabel };
  const item = new PhysicsItem();
  item.pos = vec3f(1.0, 2.0, 3.0);
  item.rot = quatfIdentity();
  item.mat = mat4fIdentity();
  item.speed = fx32FromI32(7);
  item.weights[0] = 1.0; item.weights[1] = 2.0; item.weights[2] = 3.0; item.weights[3] = 4.0;
  item.ids.push(11); item.ids.push(22);
  item.mask.set(3); item.mask.set(70);
  item.owner = 99 as u64;
  const srcArr: f32[] = [1.0, 2.0, 3.0, 4.0];
  const mutArr: f32[] = [10.0, 20.0];
  const raw: u8[] = [5, 10, 15];
  const sh: Shape = { kind: "miss" };
  const hostRc: i32 = host_check_domain(pt, item, readSpan(srcArr, 0, 4), mutSpan(mutArr, 0, 2), raw, sh);
  if (hostRc !== 777) return -hostRc - 10;
  if (mutArr[0] !== 100.0 || mutArr[1] !== 200.0) return -200;
  return round + 1000;
}

export function echoItem(item: PhysicsItem): PhysicsItem {
  return item;
}

export function echoShape(sh: Shape): Shape {
  return sh;
}

export function compStep(x: i32, y: i32): i32 {
  return x * 3 + y;
}
`;
    const handleContractPath = path.join(dir, 'handle_contract.d.ts');
    writeFileSync(handleContractPath, `
@value export class HandleItem {
  owner: Handle<Entity>;
  pos: Vec3f;
}
declare function host_touch_handle(h: HandleItem): Handle<Entity>;
`, 'utf8');
    const tsPath = path.join(dir, 'domain.ts');
    writeFileSync(tsPath, contractTs, 'utf8');

    // Compile .tbc and hot-dll/hot-so
    const projDir = path.join(dir, 'proj');
    const tbcOutDir = path.join(projDir, 'out');
    mkdirSync(projDir, { recursive: true });
    writeFileSync(path.join(projDir, 'domain.ts'), contractTs, 'utf8');
    writeFileSync(path.join(projDir, 'tsfg.project.json'), JSON.stringify({
      name: 'domain',
      version: '0.1.0',
      entries: ['domain.ts'],
      entryFile: 'domain.ts',
      entryFunction: 'runDomainCheck',
      reflection: 'full',
    }, null, 2) + '\n', 'utf8');
    const bcRes = runBin(TSFGC, ['build', projDir, '--out', tbcOutDir, '--emit', 'tbc']);
    assert.equal(bcRes.status, 0, `domain .tbc build failed:\n${asText(bcRes.stderr)}\n${asText(bcRes.stdout)}`);
    const tbcPath = path.join(tbcOutDir, readdirSync(tbcOutDir).find((f) => f.endsWith('.tbc')));

    const hotPath = path.join(dir, `domain_aot${HOT_EXT}`);
    const aotRes = runBin(TSFGC, ['aot', tsPath, '--mode', HOT_MODE, '--out', hotPath]);
    assert.equal(aotRes.status, 0, `domain ${HOT_MODE} build failed:\n${asText(aotRes.stderr)}\n${asText(aotRes.stdout)}`);

    // Generate all 4 language bindings
    const genC = path.join(dir, 'domain_bg.h');
    const genCpp = path.join(dir, 'domain_bg.hpp');
    const genZig = path.join(dir, 'domain_bg.zig');
    const genRs = path.join(dir, 'domain_bg.rs');
    for (const [lang, outFile, extra] of [
      ['c', genC, ['--prefix', 'dom']],
      ['cpp', genCpp, ['--namespace', 'dom', '--class', 'DomHost']],
      ['zig', genZig, []],
      ['rust', genRs, []],
    ]) {
      const g = runBin(TSFGC, ['bindgen', '--input', tsPath, '--lang', lang, '--exports', '--compartment', '--output', outFile, ...extra]);
      assert.equal(g.status, 0, `bindgen --lang ${lang} failed:\n${asText(g.stderr)}\n${asText(g.stdout)}`);
      const hg = runBin(TSFGC, ['bindgen', '--input', handleContractPath, '--lang', lang, '--output', path.join(dir, `handle_bg.${lang === 'cpp' ? 'hpp' : (lang === 'c' ? 'h' : (lang === 'rust' ? 'rs' : 'zig'))}`), ...extra]);
      assert.equal(hg.status, 0, `bindgen Handle<Entity> --lang ${lang} failed:\n${asText(hg.stderr)}\n${asText(hg.stdout)}`);
    }

    // --- 1. C11 Harness (strict -std=c11 -Wall -Wextra -Werror + 500 gc_stress rounds per tier) ---
    const cMain = path.join(dir, 'host_c.c');
    writeFileSync(cMain, `
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "tsfg_runtime.h"
#include "domain_bg.h"

static uint8_t* read_all(const char* p, size_t* out_len) {
    FILE* f = fopen(p, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    uint8_t* b = (uint8_t*)malloc((size_t)n);
    if (!b || fread(b, 1, (size_t)n, f) != (size_t)n) { fclose(f); free(b); return NULL; }
    fclose(f); *out_len = (size_t)n; return b;
}

static int32_t cb_check(void* ud, const InputPoint* pt, const PhysicsItem* item, DomReadSpan_f32 samples, DomSpan_f32 mut_vals, DomByteSlice raw, const Shape* sh) {
    (void)ud;
    if (!pt || pt->px != 1.5f || pt->py != 2.5f || pt->label.len != 328u) return 1;
    if (!item || item->pos.x != 1.0f || item->pos.y != 2.0f || item->pos.z != 3.0f || item->rot.w != 1.0f) return 2;
    if (item->mat.c0.x != 1.0f || item->mat.c3.w != 1.0f || item->speed.raw != (7 << 16)) return 3;
    if (item->weights[0] != 1.0f || item->weights[3] != 4.0f || item->ids.len != 2u || item->ids.data[0] != 11 || item->ids.data[1] != 22) return 4;
    if ((item->mask.words[0] & (1ULL << 3)) == 0 || (item->mask.words[1] & (1ULL << 6)) == 0) return 5;
    if (samples.len != 4u || samples.data[0] != 1.0f || samples.data[3] != 4.0f) return 6;
    if (mut_vals.len != 2u || mut_vals.data[0] != 10.0f || mut_vals.data[1] != 20.0f) return 7;
    mut_vals.data[0] = 100.0f; mut_vals.data[1] = 200.0f;
    if (raw.len != 3u || raw.data[0] != 5u || raw.data[2] != 15u) return 8;
    if (!sh || sh->tag != ShapeTag_Miss) return 9;
    return 777;
}

extern void tsfg_rt_set_gc_stress(TsfgEngineHandle eng, int32_t enabled);

static int run_tier(const uint8_t* bc, size_t bc_len, const char* hot_path) {
    TsfgEngineHandle eng = tsfg_engine_create(32u * 1024u * 1024u, 1024u * 1024u, 1u);
    if (!eng) return 1;
    tsfg_rt_set_gc_stress(eng, 1);
    DomHostVtable vt = { cb_check };
    DomHostContext ctx = { &vt, NULL };
    if (dom_register_host_vtable(eng, &ctx) != 0) return 2;
    TsfgModuleHandle mod = hot_path ? tsfg_engine_load_hot_library(eng, hot_path) : tsfg_engine_load_module(eng, bc, bc_len);
    if (!mod) return 3;
    tsfg_module_run_init(eng, mod);
    DomScriptExports exp;
    if (dom_bind_exports(eng, mod, &exp) != 0) return 4;
    for (int i = 0; i < 500; ++i) {
        int32_t out = 0;
        if (dom_call_runDomainCheck(&exp, i, &out) != 0 || out != i + 1000) return 10;
        PhysicsItem in_it; memset(&in_it, 0, sizeof(in_it));
        in_it.pos.x = (float)i; in_it.pos.z = 9.0f; in_it.rot.w = 1.0f; in_it.mat.c0.x = 1.0f; in_it.mat.c3.w = 1.0f;
        in_it.speed.raw = 13 << 16; in_it.weights[2] = 6.5f; in_it.ids.len = 1u; in_it.ids.data[0] = 42;
        in_it.mask.words[0] = 8ULL; in_it.owner = 99ULL;
        PhysicsItem out_it; memset(&out_it, 0, sizeof(out_it));
        if (dom_call_echoItem(&exp, &in_it, &out_it) != 0 || out_it.pos.x != (float)i || out_it.ids.data[0] != 42 || out_it.speed.raw != (13 << 16)) return 11;
        Shape sh; memset(&sh, 0, sizeof(sh)); sh.tag = ShapeTag_Miss;
        Shape sh_out; memset(&sh_out, 0, sizeof(sh_out));
        if (dom_call_echoShape(&exp, &sh, &sh_out) != 0 || sh_out.tag != ShapeTag_Miss) return 12;
    }
    if (!hot_path) {
        const char* allowed[1] = { "host_check_domain" };
        TsfgCompartmentPolicy pol; memset(&pol, 0, sizeof(pol));
        pol.struct_size = sizeof(pol); pol.max_call_depth = 64u; pol.max_heap_bytes = 8u * 1024u * 1024u; pol.frame_fuel_limit = 5000000ULL; pol.arena_bytes = 64u * 1024u;
        pol.allowed_host_fns = allowed; pol.allowed_host_fn_count = 1u;
        TsfgCompartmentHandle comp = tsfg_compartment_create(eng, &pol);
        if (!comp) return 20;
        TsfgModuleHandle cmod = tsfg_compartment_load_module(comp, bc, bc_len);
        if (!cmod) return 21;
        DomCompartmentExports cexp;
        if (dom_bind_compartment_exports(comp, eng, cmod, &cexp) != 0) return 22;
        int32_t cres = 0;
        if (dom_compartment_call_compStep(&cexp, 7, 5, &cres) != 0 || cres != 26) return 23;
        tsfg_compartment_destroy(comp);
    }
    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 3) return 99;
    size_t bc_len = 0; uint8_t* bc = read_all(argv[1], &bc_len);
    if (!bc) return 98;
    int r1 = run_tier(bc, bc_len, NULL);
    int r2 = run_tier(bc, bc_len, argv[2]);
    free(bc);
    if (r1 != 0 || r2 != 0) { fprintf(stderr, "C11 FAIL vm=%d aot=%d\\n", r1, r2); return 1; }
    printf("C11_500_OK\\n");
    return 0;
}
`, 'utf8');
    const cExe = path.join(dir, `host_c${EXE_EXT}`);
    clangCompileAndLink(cMain, cExe, { isCpp: false, includeDirs: [dir, INCLUDE_DIR] });
    const cRun = runBin(cExe, [tbcPath, hotPath]);
    assert.equal(cRun.status, 0, `C11 500r failed:\n${asText(cRun.stderr)}\n${asText(cRun.stdout)}`);
    assert.match(asText(cRun.stdout), /C11_500_OK/);

    // --- 2. C++20 Harness (strict -std=c++20 -Wall -Wextra -Werror + 500 gc_stress rounds per tier) ---
    const cppMain = path.join(dir, 'host_cpp.cpp');
    writeFileSync(cppMain, `
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "tsfg_runtime.h"
#include "domain_bg.hpp"

using namespace dom;

static std::vector<uint8_t> read_all(const char* p) {
    FILE* f = std::fopen(p, "rb"); if (!f) return {};
    std::fseek(f, 0, SEEK_END); long n = std::ftell(f); std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> b(n > 0 ? static_cast<size_t>(n) : 0u);
    if (!b.empty() && std::fread(b.data(), 1, b.size(), f) != b.size()) b.clear();
    std::fclose(f); return b;
}

struct MyHost {
    int32_t host_check_domain(const InputPoint& pt, const PhysicsItem& item, ReadSpan<float> samples, MutSpan<float> mut_vals, ByteSlice raw, const Shape& sh) {
        if (pt.px != 1.5f || pt.py != 2.5f || pt.label.size() != 328u) return 1;
        if (item.pos.x != 1.0f || item.pos.y != 2.0f || item.pos.z != 3.0f || item.rot.w != 1.0f) return 2;
        if (item.mat.c0.x != 1.0f || item.mat.c3.w != 1.0f || item.speed.raw != (7 << 16)) return 3;
        if (item.weights[0] != 1.0f || item.weights[3] != 4.0f || item.ids.len != 2u || item.ids.data[0] != 11 || item.ids.data[1] != 22) return 4;
        if ((item.mask.words[0] & (1ULL << 3)) == 0 || (item.mask.words[1] & (1ULL << 6)) == 0) return 5;
        if (samples.len != 4u || samples.data[0] != 1.0f || samples.data[3] != 4.0f) return 6;
        if (mut_vals.len != 2u || mut_vals.data[0] != 10.0f || mut_vals.data[1] != 20.0f) return 7;
        mut_vals.data[0] = 100.0f; mut_vals.data[1] = 200.0f;
        if (raw.len != 3u || raw.data[0] != 5u || raw.data[2] != 15u) return 8;
        if (sh.tag != static_cast<uint8_t>(ShapeTag::Miss)) return 9;
        return 777;
    }
};

extern "C" void tsfg_rt_set_gc_stress(TsfgEngineHandle eng, int32_t enabled);

static int run_tier(const std::vector<uint8_t>& bc, const char* hot_path) {
    TsfgEngineHandle eng = tsfg_engine_create(32u * 1024u * 1024u, 1024u * 1024u, 1u);
    if (!eng) return 1;
    tsfg_rt_set_gc_stress(eng, 1);
    MyHost host{};
    tsfg_engine_set_user_data(eng, &host);
    if (!DomHost<MyHost>::registerAll(eng)) return 2;
    TsfgModuleHandle mod = hot_path ? tsfg_engine_load_hot_library(eng, hot_path) : tsfg_engine_load_module(eng, bc.data(), bc.size());
    if (!mod) return 3;
    tsfg_module_run_init(eng, mod);
    ScriptExports exp;
    if (!exp.bind(eng, mod)) return 4;
    for (int i = 0; i < 500; ++i) {
        if (exp.runDomainCheck(i) != i + 1000) return 10;
        PhysicsItem in_it{};
        in_it.pos.x = static_cast<float>(i); in_it.pos.z = 9.0f; in_it.rot.w = 1.0f; in_it.mat.c0.x = 1.0f; in_it.mat.c3.w = 1.0f;
        in_it.speed.raw = 13 << 16; in_it.weights[2] = 6.5f; in_it.ids.len = 1u; in_it.ids.data[0] = 42;
        in_it.mask.words[0] = 8ULL; in_it.owner = 99ULL;
        const PhysicsItem out_it = exp.echoItem(in_it);
        if (exp.last_status != 0 || out_it.pos.x != static_cast<float>(i) || out_it.ids.data[0] != 42 || out_it.speed.raw != (13 << 16)) return 11;
        Shape sh{}; sh.tag = static_cast<uint8_t>(ShapeTag::Miss);
        const Shape sh_out = exp.echoShape(sh);
        if (exp.last_status != 0 || sh_out.tag != static_cast<uint8_t>(ShapeTag::Miss)) return 12;
    }
    if (!hot_path) {
        const char* allowed[1] = { "host_check_domain" };
        TsfgCompartmentPolicy pol{};
        pol.struct_size = sizeof(pol); pol.max_call_depth = 64u; pol.max_heap_bytes = 8u * 1024u * 1024u; pol.frame_fuel_limit = 5000000ULL; pol.arena_bytes = 64u * 1024u;
        pol.allowed_host_fns = allowed; pol.allowed_host_fn_count = 1u;
        TsfgCompartmentHandle comp = tsfg_compartment_create(eng, &pol);
        if (!comp) return 20;
        TsfgModuleHandle cmod = tsfg_compartment_load_module(comp, bc.data(), bc.size());
        if (!cmod) return 21;
        ScriptExportsCompartment cexp;
        if (!cexp.bind(comp, eng, cmod) || cexp.compStep(7, 5) != 26) return 22;
        tsfg_compartment_destroy(comp);
    }
    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 3) return 99;
    auto bc = read_all(argv[1]);
    if (bc.empty()) return 98;
    int r1 = run_tier(bc, nullptr);
    int r2 = run_tier(bc, argv[2]);
    if (r1 != 0 || r2 != 0) { std::fprintf(stderr, "CPP20 FAIL vm=%d aot=%d\\n", r1, r2); return 1; }
    std::printf("CPP20_500_OK\\n");
    return 0;
}
`, 'utf8');
    const cppExe = path.join(dir, `host_cpp${EXE_EXT}`);
    clangCompileAndLink(cppMain, cppExe, { isCpp: true, includeDirs: [dir, INCLUDE_DIR] });
    const cppRun = runBin(cppExe, [tbcPath, hotPath]);
    assert.equal(cppRun.status, 0, `C++20 500r failed:\n${asText(cppRun.stderr)}\n${asText(cppRun.stdout)}`);
    assert.match(asText(cppRun.stdout), /CPP20_500_OK/);

    // --- 3. Zig 0.17.1 Harness (500 gc_stress rounds per tier) ---
    assert.ok(ZIG_EXE && existsSync(ZIG_EXE), 'Zig compiler missing');
    const zigMain = path.join(dir, 'host_zig.zig');
    writeFileSync(zigMain, `
const std = @import("std");
const bg = @import("domain_bg.zig");

const MyHost = struct {
    pub fn host_check_domain(
        self: *@This(),
        pt: bg.InputPoint,
        item: bg.PhysicsItem,
        samples: []const f32,
        mut_vals: []f32,
        raw: []const u8,
        sh: bg.Shape,
    ) i32 {
        _ = self;
        if (pt.px != 1.5 or pt.py != 2.5 or pt.label.len != 328) return 1;
        if (item.pos.x != 1.0 or item.pos.y != 2.0 or item.pos.z != 3.0 or item.rot.w != 1.0) return 2;
        if (item.mat.c0.x != 1.0 or item.mat.c3.w != 1.0 or item.speed.raw != (7 << 16)) return 3;
        if (item.weights[0] != 1.0 or item.weights[3] != 4.0 or item.ids.len != 2 or item.ids.data[0] != 11 or item.ids.data[1] != 22) return 4;
        if ((item.mask.words[0] & (@as(u64, 1) << 3)) == 0 or (item.mask.words[1] & (@as(u64, 1) << 6)) == 0) return 5;
        if (samples.len != 4 or samples[0] != 1.0 or samples[3] != 4.0) return 6;
        if (mut_vals.len != 2 or mut_vals[0] != 10.0 or mut_vals[1] != 20.0) return 7;
        mut_vals[0] = 100.0;
        mut_vals[1] = 200.0;
        if (raw.len != 3 or raw[0] != 5 or raw[2] != 15) return 8;
        if (sh.tag != .Miss) return 9;
        return 777;
    }
};

const TsfgCompartmentPolicy = extern struct {
    struct_size: u32,
    max_call_depth: u32,
    max_heap_bytes: usize,
    frame_fuel_limit: u64,
    arena_bytes: usize,
    allowed_host_fns: ?[*]const ?[*:0]const u8,
    allowed_host_fn_count: u32,
    allowed_ecs_read_count: u32,
    allowed_ecs_read: ?[*]const u32,
    allowed_ecs_write: ?[*]const u32,
    allowed_ecs_write_count: u32,
    max_consecutive_faults: u32,
    callback_user_data: ?*anyopaque,
    discard_pending_fn: ?*anyopaque,
    rollback_fn: ?*anyopaque,
    fault_callback_fn: ?*anyopaque,
    mod_name: ?[*:0]const u8,
    mod_pubkey_fingerprint: ?[*:0]const u8,
};
extern fn tsfg_engine_create(max_heap: usize, arena: usize, threads: u32) bg.TsfgEngineHandle;
extern fn tsfg_engine_destroy(eng: bg.TsfgEngineHandle) void;
extern fn tsfg_engine_load_module(eng: bg.TsfgEngineHandle, bc: [*]const u8, bc_len: usize) bg.TsfgModuleHandle;
extern fn tsfg_engine_load_hot_library(eng: bg.TsfgEngineHandle, path: [*:0]const u8) bg.TsfgModuleHandle;
extern fn tsfg_module_run_init(eng: bg.TsfgEngineHandle, mod: bg.TsfgModuleHandle) i32;
extern fn tsfg_engine_unload_module(eng: bg.TsfgEngineHandle, mod: bg.TsfgModuleHandle) void;
extern fn tsfg_compartment_create(eng: bg.TsfgEngineHandle, pol: *const TsfgCompartmentPolicy) bg.TsfgCompartmentHandle;
extern fn tsfg_compartment_destroy(comp: bg.TsfgCompartmentHandle) void;
extern fn tsfg_compartment_load_module(comp: bg.TsfgCompartmentHandle, bc: [*]const u8, bc_len: usize) bg.TsfgModuleHandle;

fn runTier(bc: []const u8, hot_path: ?[*:0]const u8) !void {
    const eng = tsfg_engine_create(32 * 1024 * 1024, 1024 * 1024, 1) orelse return error.EngineNull;
    defer tsfg_engine_destroy(eng);
    bg.tsfg_rt_set_gc_stress(eng, 1);
    var host = MyHost{};
    bg.tsfg_engine_set_user_data(eng, &host);
    if (!bg.HostBindings(MyHost).registerAll(eng)) return error.RegisterFailed;
    const mod = if (hot_path) |hp| tsfg_engine_load_hot_library(eng, hp) else tsfg_engine_load_module(eng, bc.ptr, bc.len);
    if (mod == null) return error.ModuleNull;
    defer tsfg_engine_unload_module(eng, mod);
    _ = tsfg_module_run_init(eng, mod);
    var exp = bg.ScriptExports{};
    if (!exp.bind(eng, mod)) return error.BindFailed;
    var i: i32 = 0;
    while (i < 500) : (i += 1) {
        if (try exp.runDomainCheck(i) != i + 1000) return error.CheckMismatch;
        var it = std.mem.zeroes(bg.PhysicsItem);
        it.pos.x = @floatFromInt(i); it.pos.z = 9.0; it.rot.w = 1.0; it.mat.c0.x = 1.0; it.mat.c3.w = 1.0;
        it.speed.raw = 13 << 16; it.weights[2] = 6.5; it.ids.len = 1; it.ids.data[0] = 42;
        it.mask.words[0] = 8; it.owner = 99;
        const out_it = try exp.echoItem(it);
        if (out_it.pos.x != @as(f32, @floatFromInt(i)) or out_it.ids.data[0] != 42 or out_it.speed.raw != (13 << 16)) return error.EchoMismatch;
        var sh = std.mem.zeroes(bg.Shape);
        sh.tag = .Miss;
        const sh_out = try exp.echoShape(sh);
        if (sh_out.tag != .Miss) return error.ShapeMismatch;
    }
    if (hot_path == null) {
        const allowed = [_]?[*:0]const u8{"host_check_domain"};
        var pol = std.mem.zeroes(TsfgCompartmentPolicy);
        pol.struct_size = @sizeOf(TsfgCompartmentPolicy);
        pol.max_call_depth = 64; pol.max_heap_bytes = 8 * 1024 * 1024; pol.frame_fuel_limit = 5_000_000; pol.arena_bytes = 64 * 1024;
        pol.allowed_host_fns = &allowed; pol.allowed_host_fn_count = 1;
        const comp = tsfg_compartment_create(eng, &pol) orelse return error.CompNull;
        defer tsfg_compartment_destroy(comp);
        const cmod = tsfg_compartment_load_module(comp, bc.ptr, bc.len) orelse return error.CompModNull;
        var cexp = bg.CompartmentExports{};
        if (!cexp.bind(comp, eng, cmod)) return error.CompBindFailed;
        if (try cexp.compStep(7, 5) != 26) return error.CompCallMismatch;
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.BadArgs;
    const bc = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(bc);
    var hp_buf: [1024:0]u8 = @splat(0);
    if (args[2].len >= hp_buf.len) return error.PathTooLong;
    @memcpy(hp_buf[0..args[2].len], args[2]);
    try runTier(bc, null);
    try runTier(bc, @ptrCast(&hp_buf));
    std.debug.print("ZIG_500_OK\\n", .{});
}
`, 'utf8');
    const zigExeOut = path.join(dir, `host_zig${EXE_EXT}`);
    const zigBuild = runBin(ZIG_EXE, [
      'build-exe', zigMain, RUNTIME_LIB,
      '-O', 'ReleaseSafe',
      ...(process.platform === 'win32' ? ['-target', 'x86_64-windows-msvc'] : ['-lc']),
      `--cache-dir`, path.join(dir, 'zig-cache'),
      `-femit-bin=${zigExeOut}`,
    ], { cwd: dir });
    assert.equal(zigBuild.status, 0, `Zig build failed:\n${asText(zigBuild.stderr)}\n${asText(zigBuild.stdout)}`);
    const zigRun = runBin(zigExeOut, [tbcPath, hotPath]);
    assert.equal(zigRun.status, 0, `Zig 500r failed:\n${asText(zigRun.stderr)}\n${asText(zigRun.stdout)}`);
    assert.match(asText(zigRun.stderr) + asText(zigRun.stdout), /ZIG_500_OK/);

    // --- 4. Rust 1.100.1 Harness (strict -D warnings, borrow-escape reject, 500 gc_stress rounds per tier) ---
    if (RUSTC_EXE) {
      const rsMain = path.join(dir, 'host_rust.rs');
      writeFileSync(rsMain, `
#![deny(warnings)]
#[path = "domain_bg.rs"]
mod bg;

struct MyHost;
impl bg::HostApi for MyHost {
    fn host_check_domain<'a>(
        &mut self,
        pt: bg::InputPoint,
        item: bg::PhysicsItem,
        samples: bg::ReadSpan<'a, f32>,
        mut_vals: bg::MutSpan<'a, f32>,
        raw: bg::ReadSpan<'a, u8>,
        sh: bg::Shape,
    ) -> i32 {
        if pt.px != 1.5 || pt.py != 2.5 || pt.label.len != 328 { return 1; }
        if item.pos.x != 1.0 || item.pos.y != 2.0 || item.pos.z != 3.0 || item.rot.w != 1.0 { return 2; }
        if item.mat.c0.x != 1.0 || item.mat.c3.w != 1.0 || item.speed.raw != (7 << 16) { return 3; }
        if item.weights[0] != 1.0 || item.weights[3] != 4.0 || item.ids.len != 2 || item.ids.data[0] != 11 || item.ids.data[1] != 22 { return 4; }
        if (item.mask.words[0] & (1u64 << 3)) == 0 || (item.mask.words[1] & (1u64 << 6)) == 0 { return 5; }
        if samples.0.len() != 4 || samples.0[0] != 1.0 || samples.0[3] != 4.0 { return 6; }
        if mut_vals.0.len() != 2 || mut_vals.0[0] != 10.0 || mut_vals.0[1] != 20.0 { return 7; }
        mut_vals.0[0] = 100.0;
        mut_vals.0[1] = 200.0;
        if raw.0.len() != 3 || raw.0[0] != 5 || raw.0[2] != 15 { return 8; }
        if sh.tag != bg::ShapeTag::Miss as u8 { return 9; }
        777
    }
}

#[repr(C)]
struct TsfgCompartmentPolicy {
    struct_size: u32,
    max_call_depth: u32,
    max_heap_bytes: usize,
    frame_fuel_limit: u64,
    arena_bytes: usize,
    allowed_host_fns: *const *const core::ffi::c_char,
    allowed_host_fn_count: u32,
    allowed_ecs_read_count: u32,
    allowed_ecs_read: *const u32,
    allowed_ecs_write: *const u32,
    allowed_ecs_write_count: u32,
    max_consecutive_faults: u32,
    callback_user_data: *mut core::ffi::c_void,
    discard_pending_fn: *mut core::ffi::c_void,
    rollback_fn: *mut core::ffi::c_void,
    fault_callback_fn: *mut core::ffi::c_void,
    mod_name: *const core::ffi::c_char,
    mod_pubkey_fingerprint: *const core::ffi::c_char,
}
extern "C" {
    fn tsfg_engine_create(max_heap: usize, arena: usize, threads: u32) -> bg::TsfgEngineHandle;
    fn tsfg_engine_destroy(eng: bg::TsfgEngineHandle);
    fn tsfg_engine_load_module(eng: bg::TsfgEngineHandle, bc: *const u8, bc_len: usize) -> bg::TsfgModuleHandle;
    fn tsfg_engine_load_hot_library(eng: bg::TsfgEngineHandle, path: *const core::ffi::c_char) -> bg::TsfgModuleHandle;
    fn tsfg_module_run_init(eng: bg::TsfgEngineHandle, mod_h: bg::TsfgModuleHandle) -> i32;
    fn tsfg_engine_unload_module(eng: bg::TsfgEngineHandle, mod_h: bg::TsfgModuleHandle);
    fn tsfg_compartment_create(eng: bg::TsfgEngineHandle, pol: *const TsfgCompartmentPolicy) -> bg::TsfgCompartmentHandle;
    fn tsfg_compartment_destroy(comp: bg::TsfgCompartmentHandle);
    fn tsfg_compartment_load_module(comp: bg::TsfgCompartmentHandle, bc: *const u8, bc_len: usize) -> bg::TsfgModuleHandle;
}

fn run_tier(bc: &[u8], hot_path: Option<&str>) -> Result<(), i32> {
    unsafe {
        let eng = tsfg_engine_create(32 * 1024 * 1024, 1024 * 1024, 1);
        if eng.is_null() { return Err(1); }
        bg::tsfg_rt_set_gc_stress(eng, 1);
        let mut host = MyHost;
        bg::tsfg_engine_set_user_data(eng, (&mut host as *mut MyHost).cast());
        if !bg::register_all_host_fns::<MyHost>(eng) { tsfg_engine_destroy(eng); return Err(2); }
        let mod_h = match hot_path {
            Some(hp) => {
                let c = std::ffi::CString::new(hp).unwrap();
                tsfg_engine_load_hot_library(eng, c.as_ptr())
            }
            None => tsfg_engine_load_module(eng, bc.as_ptr(), bc.len()),
        };
        if mod_h.is_null() { tsfg_engine_destroy(eng); return Err(3); }
        tsfg_module_run_init(eng, mod_h);
        let mut exp = bg::ScriptExports::bind(eng, mod_h);
        for i in 0..500i32 {
            if exp.runDomainCheck(i) != Ok(i + 1000) { return Err(10); }
            let mut it = bg::PhysicsItem::default();
            it.pos.x = i as f32; it.pos.z = 9.0; it.rot.w = 1.0; it.mat.c0.x = 1.0; it.mat.c3.w = 1.0;
            it.speed.raw = 13 << 16; it.weights[2] = 6.5; it.ids.len = 1; it.ids.data[0] = 42;
            it.mask.words[0] = 8; it.owner = 99;
            let out_it = exp.echoItem(it)?;
            if out_it.pos.x != i as f32 || out_it.ids.data[0] != 42 || out_it.speed.raw != (13 << 16) { return Err(11); }
            let mut sh = bg::Shape::default();
            sh.tag = bg::ShapeTag::Miss as u8;
            let sh_out = exp.echoShape(sh)?;
            if sh_out.tag != bg::ShapeTag::Miss as u8 { return Err(12); }
        }
        if hot_path.is_none() {
            let allowed: [*const core::ffi::c_char; 1] = [b"host_check_domain\0".as_ptr().cast()];
            let mut pol: TsfgCompartmentPolicy = core::mem::zeroed();
            pol.struct_size = core::mem::size_of::<TsfgCompartmentPolicy>() as u32;
            pol.max_call_depth = 64; pol.max_heap_bytes = 8 * 1024 * 1024; pol.frame_fuel_limit = 5_000_000; pol.arena_bytes = 64 * 1024;
            pol.allowed_host_fns = allowed.as_ptr(); pol.allowed_host_fn_count = 1;
            let comp = tsfg_compartment_create(eng, &pol);
            if comp.is_null() { return Err(20); }
            let cmod = tsfg_compartment_load_module(comp, bc.as_ptr(), bc.len());
            if cmod.is_null() { return Err(21); }
            let mut cexp = bg::CompartmentExports::bind(comp, eng, cmod);
            if cexp.compStep(7, 5) != Ok(26) { return Err(22); }
            tsfg_compartment_destroy(comp);
        }
        tsfg_engine_unload_module(eng, mod_h);
        tsfg_engine_destroy(eng);
        Ok(())
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let bc = std::fs::read(&args[1]).expect("read tbc");
    run_tier(&bc, None).expect("vm tier failed");
    run_tier(&bc, Some(&args[2])).expect("aot tier failed");
    println!("RUST_500_OK");
}
`, 'utf8');
      const rsExe = path.join(dir, `host_rust${EXE_EXT}`);
      const rsLibDir = path.join(dir, 'rs_dll');
      mkdirSync(rsLibDir, { recursive: true });
      const rtDllBase = path.basename(RUNTIME_DLL);
      writeFileSync(path.join(rsLibDir, rtDllBase), readFileSync(RUNTIME_DLL));
      const rsBuild = runBin(RUSTC_EXE, [
        '--edition', '2021',
        '-O',
        '-D', 'warnings',
        '-L', `native=${rsLibDir}`,
        '-l', 'dylib=tsfg_runtime',
        rsMain,
        '-o', rsExe,
      ], { cwd: dir });
      assert.equal(rsBuild.status, 0, `Rust build failed:\n${asText(rsBuild.stderr)}\n${asText(rsBuild.stdout)}`);
      const rsRun = runBin(rsExe, [tbcPath, hotPath], {
        envExtra: {
          PATH: `${rsLibDir}${path.delimiter}${process.env.PATH || ''}`,
          LD_LIBRARY_PATH: `${rsLibDir}:${process.env.LD_LIBRARY_PATH || ''}`,
        },
      });
      assert.equal(rsRun.status, 0, `Rust 500r failed:\n${asText(rsRun.stderr)}\n${asText(rsRun.stdout)}`);
      assert.match(asText(rsRun.stdout), /RUST_500_OK/);

      // Negative borrow-escape test: ReadSpan<'a, f32> must not escape as &'static [f32]
      const rsNeg = path.join(dir, 'host_rust_neg.rs');
      writeFileSync(rsNeg, `
#[path = "domain_bg.rs"]
mod bg;
static mut ESC: &[f32] = &[];
struct Bad;
impl bg::HostApi for Bad {
    fn host_check_domain<'a>(&mut self, _: bg::InputPoint, _: bg::PhysicsItem, samples: bg::ReadSpan<'a, f32>, _: bg::MutSpan<'a, f32>, _: bg::ReadSpan<'a, u8>, _: bg::Shape) -> i32 {
        unsafe { ESC = samples.0; }
        0
    }
}
`, 'utf8');
      const negRes = runBin(RUSTC_EXE, ['--edition', '2021', '--crate-type', 'lib', rsNeg, '-o', path.join(dir, 'neg.rlib')], { cwd: dir });
      assert.notEqual(negRes.status, 0, 'Rust borrow-escape negative test unexpectedly compiled');
      assert.match(asText(negRes.stderr), /lifetime may not live long enough/);
    }
  });
});

test('Godot 4 MultiMesh and UE5 ISM/Mass C++20 bulk bridges ingest 100k entities in 1 submit each', async () => {
  await withTempDir('tsfg-p4-3-bridge-', async (dir) => {
    const bridgeCpp = path.join(dir, 'bridge_100k.cpp');
    writeFileSync(bridgeCpp, `
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>
#include "tsfg_runtime.h"
#include "extras/tsfg_godot4_multimesh_bridge.hpp"
#include "extras/tsfg_ue5_mass_bridge.hpp"

struct MockGodotSink {
    uint32_t calls = 0;
    uint32_t instances = 0;
    std::size_t floats = 0;
    float last_tx = 0.0f;
    void submit_multimesh_buffer(const float* data, std::size_t float_count, uint32_t count) {
        ++calls;
        instances = count;
        floats = float_count;
        if (count > 0) last_tx = data[(static_cast<std::size_t>(count) - 1u) * 12u + 3u];
    }
};

struct MockUe5IsmSink {
    uint32_t calls = 0;
    uint32_t instances = 0;
    float last_tx = 0.0f;
    void batch_update_instances_transforms(const tsfg::extras::ue5::Ue5Transform3f* items, uint32_t count) {
        ++calls;
        instances = count;
        if (count > 0) last_tx = items[count - 1u].translation[0];
    }
};

struct MockUe5MatSink {
    uint32_t calls = 0;
    uint32_t instances = 0;
    float last_tx = 0.0f;
    void submit_instance_matrices(const tsfg::extras::ue5::Ue5Matrix44f* items, uint32_t count) {
        ++calls;
        instances = count;
        if (count > 0) last_tx = items[count - 1u].m[12];
    }
};

int main() {
    constexpr uint32_t kTotal = 100000u;
    constexpr uint32_t kChunk = 64u;
    alignas(16) float chunk_mats[kChunk * 16u]{};

    tsfg::extras::godot4::MultiMeshBulkBridge gd;
    tsfg::extras::ue5::IsmTransformBulkBridge<tsfg::extras::ue5::Ue5Transform3f> ue_ism;
    tsfg::extras::ue5::MatrixBulkBridge<tsfg::extras::ue5::Ue5Matrix44f> ue_mat;
    gd.reserve_instances(kTotal);
    ue_ism.reserve_instances(kTotal);
    ue_mat.reserve_instances(kTotal);

    uint32_t remaining = kTotal;
    uint32_t base = 0;
    uint64_t cid = 1;
    while (remaining > 0) {
        const uint32_t rows = remaining < kChunk ? remaining : kChunk;
        for (uint32_t r = 0; r < rows; ++r) {
            float* m = chunk_mats + r * 16u;
            std::memset(m, 0, 16u * sizeof(float));
            m[0] = 1.0f; m[5] = 1.0f; m[10] = 1.0f; m[15] = 1.0f;
            m[12] = static_cast<float>(base + r);
            m[13] = 2.0f;
            m[14] = -3.0f;
        }
        TsfgEcsColumnSpanView view{};
        view.struct_size = sizeof(view);
        view.archetype_id = 1u;
        view.chunk_id = cid++;
        view.row_count = rows;
        view.comp_id = 7u;
        view.elem_stride = 64u;
        view.field_count = 0u;
        view.last_changed_tick = 1u;
        view.aos_data = reinterpret_cast<const uint8_t*>(chunk_mats);

        assert(gd.ingest_mat4(view));
        assert(ue_ism.ingest_mat4(view));
        assert(ue_mat.ingest_mat4(view));
        base += rows;
        remaining -= rows;
    }

    MockGodotSink gd_sink{};
    MockUe5IsmSink ue_ism_sink{};
    MockUe5MatSink ue_mat_sink{};
    assert(gd.flush(gd_sink) == 1u);
    assert(ue_ism.flush(ue_ism_sink) == 1u);
    assert(ue_mat.flush(ue_mat_sink) == 1u);

    assert(gd_sink.calls == 1u && gd_sink.instances == kTotal && gd_sink.floats == kTotal * 12u && gd_sink.last_tx == 99999.0f);
    assert(ue_ism_sink.calls == 1u && ue_ism_sink.instances == kTotal && ue_ism_sink.last_tx == 99999.0f);
    assert(ue_mat_sink.calls == 1u && ue_mat_sink.instances == kTotal && ue_mat_sink.last_tx == 99999.0f);
    std::printf("BRIDGE_100K_OK gd=%u ue_ism=%u ue_mat=%u\\n", gd_sink.calls, ue_ism_sink.calls, ue_mat_sink.calls);
    return 0;
}
`, 'utf8');
    const bridgeExe = path.join(dir, `bridge_100k${EXE_EXT}`);
    clangCompileAndLink(bridgeCpp, bridgeExe, { isCpp: true, includeDirs: [INCLUDE_DIR], linkRuntime: false });
    const res = runBin(bridgeExe, []);
    assert.equal(res.status, 0, `100k bridge failed:\n${asText(res.stderr)}\n${asText(res.stdout)}`);
    assert.match(asText(res.stdout), /BRIDGE_100K_OK gd=1 ue_ism=1 ue_mat=1/);
  });
});
