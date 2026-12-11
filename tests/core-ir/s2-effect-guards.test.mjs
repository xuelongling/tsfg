// SPDX-License-Identifier: MIT
// S2 Static Call-Graph Effect Guards End-to-End Verification Suite:
//   1. `@no_gc @no_host_io` positive hot-path test executing 1,000 times on BOTH VM & Native AOT
//      with verified ZERO Zig `GenGc` allocation count (`next_id`) & live-byte delta!
//   2. All S2 negative cases: direct alloc, 3-hop cross-module alloc, `NeedsEnv` closure capture,
//      `Map`/`Set` `for-of`, `@no_gc` ref field write, `@no_host_io` `console.warn`, plus LSP hover & diagnostics.
//   3. `tsfg.project.json` `effectPolicies` + `.tpkg` persisted `exportEffects` cross-package enforcement
//      (both materialized HIR `.tpkg` and `.d.ts`-only `.tpkg`) with shortest violation call chain.
//   4. Live hot-reload (`TsLiveHotReloadSession`) effect upper-bound enforcement rejecting
//      `heap_alloc`/`gc_touch`/`host_io` expansion and preserving the previous live version.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  compileTsSourceToR05Bytecode,
  runCoreIrUnified,
} from '../../compiler/ts-driver.mjs';
import { emitAbiArtifact } from '../../compiler/abi.mjs';
import { emitEcsTmeta } from '../../compiler/ecs-query-compiler.mjs';
import { sha256 } from '../../compiler/tsfg-identity.mjs';
import {
  REPO_ROOT,
  resolveFrontendExe,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import {
  buildTsfgProject,
  loadLocalPackage,
  sealLocalPackage,
} from '../../tooling/project-and-pkg.mjs';
import { evaluateHirEffectPolicies } from '../../tooling/project/manifest.mjs';
import { TsfgLspServer } from '../../tooling/lsp/tsfg-lsp.mjs';
import { TsLiveHotReloadSession } from '../../tooling/compiler-service/ts-live-hot-reload.mjs';

function runFrontendHirFiles(files, rootFile = '/src/main.ts') {
  const frontendExe = resolveFrontendExe();
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify({ rootFile, files }),
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `tsfg-frontend crashed (${res.status}): ${res.stderr}`);
  return JSON.parse(res.stdout);
}

test('S2 Positive: @no_gc @no_host_io executes 1,000x on BOTH Bytecode VM & Native AOT with ZERO GenGc allocation delta', async () => {
  const workDir = path.join(resolveTempDir('s2-positive-zero-gc'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const src = `
@no_gc
@no_host_io
export function hotSpanCompute(rd: ReadSpan<i32>, wr: Span<i32>, label: string, scale: f64): f64 {
  let acc: f64 = 0.0;
  for (let i: u32 = 0; i < rd.length; i++) {
    const v: i32 = rd[i];
    wr[i] = v + 1;
    acc = acc + Math.abs(toF64(v) * scale);
  }
  const svLen: u32 = stringView(label).byteLength;
  return acc + Math.floor(toF64(svLen) * 1.5);
}
`;
    const { hir, hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: src }], { rootFile: '/src/main.ts' });
    const hotFn = hir.functions.find((f) => f.name === 'hotSpanCompute');
    assert.ok(hotFn, 'hotSpanCompute must exist in HIR');
    assert.deepEqual([...(hotFn.markers ?? [])].sort(), ['no_gc', 'no_host_io']);
    assert.ok(!(hotFn.effects ?? []).includes('heap_alloc'));
    assert.ok(!(hotFn.effects ?? []).includes('gc_touch'));
    assert.ok(!(hotFn.effects ?? []).includes('host_io'));

    // Emit bytecode, LLVM IR, and native COFF .obj via worktree `tsfg-core-ir.exe`
    const compiled = compileTsSourceToR05Bytecode(src, { entries: ['hotSpanCompute'] });
    const tbcPath = path.join(workDir, 'hot.tbc');
    const llPath = path.join(workDir, 'hot.ll');
    const objPath = path.join(workDir, 'hot.obj');
    await writeFile(tbcPath, compiled.bytes);
    runCoreIrUnified(hirJson, ['--emit=llvm-ir', '--opt=O2', '--target=x86_64-pc-windows-msvc', `--out=${llPath}`]);
    runCoreIrUnified(hirJson, ['--emit=obj', '--opt=O2', '--runtime-abi=tsfg_rt', `--out=${objPath}`]);

    const llText = await readFile(llPath, 'utf8');
    const fnStart = llText.indexOf('define i32 @tsfg_hot_hotSpanCompute(');
    assert.ok(fnStart >= 0, 'tsfg_hot_hotSpanCompute must be emitted in LLVM IR');
    const fnEnd = llText.indexOf('\n}\n', fnStart);
    const fnIr = llText.slice(fnStart, fnEnd + 3);
    assert.doesNotMatch(fnIr, /@tsfg_rt_alloc_/, '@no_gc function LLVM IR must contain ZERO heap allocation calls');

    const fnIdx = compiled.exportsByName.get('hotSpanCompute');

    // Single Zig probe directly inspects `rt.gc.next_id` (VM) and monotonic `GcObject.id` sentinel
    // difference (AOT) BEFORE & AFTER 1,000 invocations of BOTH Bytecode VM & Native AOT!
    const probeZig = `
const std = @import("std");
const tsfg = @import("tsfg_mod");
const bc = tsfg.bytecode;
const vm = tsfg.vm;
const rt_mod = tsfg.core_rt;

export var _fltused: i32 = 0;

comptime {
    std.testing.refAllDecls(tsfg);
}

extern fn tsfg_aot_bootstrap(eng: *anyopaque) callconv(.c) i32;
extern fn tsfg_hot_hotSpanCompute(
    eng: *anyopaque,
    env_obj: ?*anyopaque,
    args: [*]const tsfg.TsfgVal,
    argc: u32,
    out_val: *tsfg.TsfgVal,
) callconv(.c) i32;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "${tbcPath.replace(/\\/g, '/')}", allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(bytes);
    var mod = try bc.verifyAndPredecode(allocator, bytes, null);
    defer mod.deinit();

    // 1. Bytecode VM 1,000-iteration zero-GenGc-delta check
    const vm_rt = try rt_mod.R06Runtime.create(allocator, 8 * 1024 * 1024, 65536);
    defer vm_rt.destroy();
    var src_arr: ?*rt_mod.GcObject = try vm_rt.allocArray(4, 4);
    var dst_arr: ?*rt_mod.GcObject = try vm_rt.allocArray(4, 4);
    const vals = [_]i32{ 2, -4, 6, -8 };
    for (vals, 0..) |v, idx| {
        try vm_rt.arraySet(&src_arr, @intCast(idx), rt_mod.TsfgVal.fromI32(v));
        try vm_rt.arraySet(&dst_arr, @intCast(idx), rt_mod.TsfgVal.fromI32(0));
    }
    const vm_rd = try vm_rt.allocSpan(&src_arr, 0, 4, false);
    const vm_wr = try vm_rt.allocSpan(&dst_arr, 0, 4, true);
    const vm_str = try vm_rt.allocStringUtf8("audio_bus");

    const vm_args = [_]vm.TypedVal{
        vm.TypedVal.fromSpanObj(vm_rd),
        vm.TypedVal.fromSpanObj(vm_wr),
        vm.TypedVal.fromStringObj(vm_str),
        vm.TypedVal.fromF64Bits(@bitCast(@as(f64, 0.5))),
    };

    const vm_gc_before = vm_rt.gc.next_id;
    const vm_live_before = vm_rt.gc.stats.live_bytes;
    var vm_last_bits: u64 = 0;
    for (0..1000) |_| {
        const res = vm.eval_bytecode_with_inits(vm_rt, &mod, &.{}, mod.functions[${fnIdx}].function_id, &vm_args, &vm_rt.capabilities, .{ .semantic_fuel = 100000 }, null);
        if (res.status != .ok) {
            std.debug.print("VM_FAIL status={s} code={s}\\n", .{ @tagName(res.status), res.code });
            std.process.exit(1);
        }
        vm_last_bits = res.value.payload;
    }
    const vm_alloc_delta = vm_rt.gc.next_id - vm_gc_before;
    const vm_live_delta = vm_rt.gc.stats.live_bytes - vm_live_before;
    const vm_minor = vm_rt.gc.stats.minor_collections;
    const vm_w3 = (try rt_mod.R06Runtime.spanGet(vm_wr, 3)).asI32();

    // 2. Native AOT 1,000-iteration zero-GenGc-delta check (via public C-ABI + monotonic GcObject.id sentinel)
    const eng = tsfg.tsfg_engine_create(8 * 1024 * 1024, 65536, 1) orelse return error.OutOfMemory;
    defer tsfg.tsfg_engine_destroy(eng);
    _ = tsfg_aot_bootstrap(eng);

    const a_src = tsfg.tsfg_rt_alloc_array(eng, 4) orelse return error.OutOfMemory;
    const a_dst = tsfg.tsfg_rt_alloc_array(eng, 4) orelse return error.OutOfMemory;
    for (vals, 0..) |v, idx| {
        tsfg.tsfg_rt_array_set(eng, a_src, @intCast(idx), tsfg.TsfgVal.fromI32(v));
        tsfg.tsfg_rt_array_set(eng, a_dst, @intCast(idx), tsfg.TsfgVal.fromI32(0));
    }
    const a_rd = tsfg.tsfg_rt_alloc_span(eng, a_src, 0, 4, 0) orelse return error.OutOfMemory;
    const a_wr = tsfg.tsfg_rt_alloc_span(eng, a_dst, 0, 4, 1) orelse return error.OutOfMemory;
    const u16_label = [_]u16{ 'a', 'u', 'd', 'i', 'o', '_', 'b', 'u', 's' };
    const a_str = tsfg.tsfg_rt_alloc_string_u16(eng, &u16_label, u16_label.len) orelse return error.OutOfMemory;

    const aot_args = [_]tsfg.TsfgVal{
        .{ .tag = rt_mod.TAG_SPAN, .payload = @intFromPtr(a_rd) },
        .{ .tag = rt_mod.TAG_SPAN, .payload = @intFromPtr(a_wr) },
        .{ .tag = rt_mod.TAG_STRING, .payload = @intFromPtr(a_str) },
        tsfg.TsfgVal.fromF64Bits(@bitCast(@as(f64, 0.5))),
    };

    const before_sentinel: *const tsfg.gc.GcObject = @ptrCast(@alignCast(tsfg.tsfg_rt_alloc_obj(eng, 1, 0, 0) orelse return error.OutOfMemory));
    const before_id = before_sentinel.id;
    var aot_last_bits: u64 = 0;
    for (0..1000) |_| {
        tsfg.tsfg_rt_reset_call(eng, 100000, 64);
        var out_v = tsfg.TsfgVal.undef();
        const rc = tsfg_hot_hotSpanCompute(eng, null, &aot_args, 4, &out_v);
        if (rc != 0 or tsfg.tsfg_rt_get_trap(eng) != 0 or tsfg.tsfg_rt_has_exc(eng) != 0) {
            std.debug.print("AOT_FAIL rc={d} trap={d}\\n", .{ rc, tsfg.tsfg_rt_get_trap(eng) });
            std.process.exit(2);
        }
        aot_last_bits = out_v.payload;
    }
    const after_sentinel: *const tsfg.gc.GcObject = @ptrCast(@alignCast(tsfg.tsfg_rt_alloc_obj(eng, 1, 0, 0) orelse return error.OutOfMemory));
    const aot_alloc_delta = (after_sentinel.id - before_id) - 1;
    const aot_w3 = tsfg.tsfg_rt_span_get(eng, a_wr, 3).asI32();

    const stdout_file = std.Io.File.stdout();
    var wbuf: [1024]u8 = undefined;
    var writer = stdout_file.writer(io, &wbuf);
    var out_s: std.ArrayListUnmanaged(u8) = .empty;
    defer out_s.deinit(allocator);
    try out_s.print(allocator, "{{\\"vmAllocDelta\\":{d},\\"vmLiveDelta\\":{d},\\"vmMinor\\":{d},\\"vmBits\\":\\"{x:0>16}\\",\\"vmW3\\":{d},\\"aotAllocDelta\\":{d},\\"aotBits\\":\\"{x:0>16}\\",\\"aotW3\\":{d}}}\\n", .{
        vm_alloc_delta, vm_live_delta, vm_minor, vm_last_bits, vm_w3,
        aot_alloc_delta, aot_last_bits, aot_w3,
    });
    try writer.interface.writeAll(out_s.items);
    try writer.interface.flush();
}
`;
    const probePath = path.join(workDir, 'probe_zero_gc.zig');
    const probeExe = path.join(workDir, 'probe_zero_gc.exe');
    await writeFile(probePath, probeZig, 'utf8');
    const zigExe = resolveZigExe();
    const zigEnv = resolveZigCacheEnv();
    const rtDir = path.join(REPO_ROOT, 'runtime');

    const zb = spawnSync(zigExe, [
      'build-exe', '-O', 'ReleaseSafe', `-femit-bin=${probeExe}`,
      '--dep', 'tsfg_mod',
      `-Mroot=${probePath}`,
      `-Mtsfg_mod=${path.join(rtDir, 'tsfg-runtime.zig')}`,
      objPath,
      '-lc',
    ], { cwd: REPO_ROOT, encoding: 'utf8', env: zigEnv, windowsHide: true });
    assert.equal(zb.status, 0, `zig build-exe probe_zero_gc failed:\n${zb.stderr}`);
    const zr = spawnSync(probeExe, [], { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true });
    assert.equal(zr.status, 0, `probe_zero_gc execution failed:\n${zr.stderr}`);
    const stats = JSON.parse(zr.stdout.trim());

    // Expected result: (|2| + |-4| + |6| + |-8|)*0.5 + floor(9 * 1.5) = 10 + 13 = 23.0 (0x4037000000000000)
    assert.equal(stats.vmAllocDelta, 0, `VM GenGc alloc delta MUST be strictly 0 over 1,000 runs: ${JSON.stringify(stats)}`);
    assert.equal(stats.vmLiveDelta, 0);
    assert.equal(stats.vmMinor, 0);
    assert.equal(stats.aotAllocDelta, 0, `AOT GenGc alloc delta MUST be strictly 0 over 1,000 runs: ${JSON.stringify(stats)}`);
    assert.equal(stats.vmBits, '4037000000000000');
    assert.equal(stats.aotBits, stats.vmBits, 'AOT and VM f64 bits must match exactly');
    assert.equal(stats.vmW3, -7);
    assert.equal(stats.aotW3, -7);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('S2 Negatives & LSP: Direct/3-Hop Cross-Module Alloc, NeedsEnv Closure, Map/Set for-of, @no_gc Ref Write, @no_host_io console.warn & LSP Hover', () => {
  // 1. Direct alloc in @no_alloc
  const rDirect = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `@no_alloc\nexport function f(): i32[] { return [1, 2, 3]; }\n`,
  }]);
  assert.equal(rDirect.status, 'error');
  assert.ok((rDirect.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-alloc'), JSON.stringify(rDirect.diagnostics));

  // 2. 3-hop cross-module allocation (`entry -> mid -> leaf`)
  const r3Hop = runFrontendHirFiles([
    { path: '/src/leaf.ts', content: `export function buildLabel(s: string): string { return s + "!"; }\n` },
    { path: '/src/mid.ts', content: `import { buildLabel } from './leaf';\nexport function applyFilter(s: string): string { return buildLabel(s); }\n` },
    { path: '/src/main.ts', content: `import { applyFilter } from './mid';\n@no_alloc\nexport function mixAudio(s: string): i32 { return applyFilter(s).length; }\n` },
  ], '/src/main.ts');
  assert.equal(r3Hop.status, 'error');
  const hopDiag = (r3Hop.diagnostics ?? []).find((d) => d.code === 'r03-effect-no-alloc');
  assert.ok(hopDiag, JSON.stringify(r3Hop.diagnostics));
  assert.match(hopDiag.message, /mixAudio.*applyFilter.*buildLabel/, `expected 3-hop chain in message: ${hopDiag.message}`);

  // 3. `NeedsEnv == true` closure capture in @no_alloc
  const rEnv = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `
@no_alloc
export function envLeak(seed: i32): i32 {
  let acc: i32 = seed;
  function bump(k: i32): i32 {
    acc += k;
    return acc;
  }
  return bump(1);
}
`,
  }]);
  assert.equal(rEnv.status, 'error');
  assert.ok((rEnv.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-alloc'), JSON.stringify(rEnv.diagnostics));

  // 4. Map & Set `for-of` iteration in @no_alloc
  const rMapForOf = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `
@no_alloc
export function scanMap(m: Map<i32, i32>): i32 {
  let sum: i32 = 0;
  for (const kv of m) {
    sum += kv[0];
  }
  return sum;
}
`,
  }]);
  assert.equal(rMapForOf.status, 'error');
  assert.ok((rMapForOf.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-alloc'), JSON.stringify(rMapForOf.diagnostics));

  const rSetForOf = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `
@no_alloc
export function scanSet(s: Set<i32>): i32 {
  let sum: i32 = 0;
  for (const v of s) {
    sum += v;
  }
  return sum;
}
`,
  }]);
  assert.equal(rSetForOf.status, 'error');
  assert.ok((rSetForOf.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-alloc'), JSON.stringify(rSetForOf.diagnostics));

  // 5. @no_gc writing managed reference field
  const rNoGc = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `
class Node { next: Node | null = null; }
@no_gc
export function linkNode(a: Node, b: Node): void {
  a.next = b;
}
`,
  }]);
  assert.equal(rNoGc.status, 'error');
  assert.ok((rNoGc.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-gc'), JSON.stringify(rNoGc.diagnostics));

  // 6. @no_host_io calling console.warn
  const rNoIo = runFrontendHirFiles([{
    path: '/src/main.ts',
    content: `
@no_host_io
export function quietTick(x: i32): i32 {
  console.warn("noise");
  return x;
}
`,
  }]);
  assert.equal(rNoIo.status, 'error');
  assert.ok((rNoIo.diagnostics ?? []).some((d) => d.code === 'r03-effect-no-host-io'), JSON.stringify(rNoIo.diagnostics));

  // 7. LSP hover effect summary + real-time diagnostic with violation chain
  const lsp = new TsfgLspServer();
  try {
    lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });
    const pureSrc = [
      '@no_gc',
      '@no_host_io',
      'export function pureMath(a: i32, b: i32): i32 {',
      '  return a * 2 + b;',
      '}',
    ].join('\n');
    const openOk = lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didOpen',
      params: { textDocument: { uri: 'file:///s2/pure.ts', text: pureSrc } },
    });
    assert.equal(openOk.params.diagnostics.length, 0, JSON.stringify(openOk.params.diagnostics));

    const hover = lsp.handleMessage({
      id: 2,
      jsonrpc: '2.0',
      method: 'textDocument/hover',
      params: { textDocument: { uri: 'file:///s2/pure.ts' }, position: { line: 2, character: 18 } },
    });
    assert.match(hover.result?.contents?.value ?? '', /Effects:/, `expected Effects summary in hover: ${JSON.stringify(hover)}`);

    const badLspSrc = [
      'function leafAlloc(): i32[] { return [1, 2]; }',
      'function midStep(): i32 { return leafAlloc().length; }',
      '@no_alloc',
      'export function topEntry(): i32 { return midStep(); }',
    ].join('\n');
    const openBad = lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didOpen',
      params: { textDocument: { uri: 'file:///s2/bad.ts', text: badLspSrc } },
    });
    const lspDiag = (openBad.params?.diagnostics ?? []).find((d) => d.code === 'r03-effect-no-alloc');
    assert.ok(lspDiag, `expected r03-effect-no-alloc from tsfg-lsp: ${JSON.stringify(openBad.params?.diagnostics)}`);
    assert.match(lspDiag.message, /topEntry.*midStep.*leafAlloc/);
  } finally {
    lsp.close();
  }
});

test('S2 Project effectPolicies & .tpkg Export Effect Persistence + Cross-Package Enforcement', async () => {
  const root = path.join(resolveTempDir('s2-project-policies'), `run_${Date.now()}`);
  const libDir = path.join(root, 'audio_lib');
  const appDir = path.join(root, 'game_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  try {
    // 1. Build standalone library `.tpkg` exporting pure, allocating, and host-IO functions
    await writeFile(
      path.join(libDir, 'audio.ts'),
      [
        'export function pureMix(a: i32, b: i32): i32 {',
        '  return a * 3 + b;',
        '}',
        'export function allocMix(a: i32): i32 {',
        '  const buf: i32[] = [a, a + 1];',
        '  return buf[0] + buf[1];',
        '}',
        'export function logMix(a: i32): i32 {',
        '  console.warn("mix");',
        '  return a;',
        '}',
      ].join('\n') + '\n',
      'utf8',
    );
    await writeFile(
      path.join(libDir, 'tsfg.project.json'),
      JSON.stringify({ name: 'audio_lib', version: '1.0.0', entries: ['audio.ts'] }, null, 2),
      'utf8',
    );
    const libBuild = await buildTsfgProject(libDir, { clean: true });
    const libPkgBytes = await readFile(libBuild.paths.tpkgPath);
    const loadedLib = loadLocalPackage(libPkgBytes);

    // Verify `.tpkg` persists verified per-export effect sets!
    assert.deepEqual(loadedLib.exportEffects.pureMix, []);
    assert.ok(loadedLib.exportEffects.allocMix.includes('heap_alloc'), JSON.stringify(loadedLib.exportEffects));
    assert.ok(loadedLib.exportEffects.allocMix.includes('gc_touch'));
    assert.ok(loadedLib.exportEffects.logMix.includes('host_io'));

    // Copy `.tpkg` to detached store and delete original library source directory!
    const detachedPkgPath = path.join(pkgStore, 'audio_lib.tpkg');
    await writeFile(detachedPkgPath, libPkgBytes);
    await rm(libDir, { recursive: true, force: true });

    // 2. Consumer with `effectPolicies` calling `pureMix` -> PASSES!
    const writeApp = async (code, effectPolicies, deps = [{ name: 'audio_lib', path: detachedPkgPath }]) => {
      await writeFile(path.join(appDir, 'main.ts'), code, 'utf8');
      await writeFile(
        path.join(appDir, 'tsfg.project.json'),
        JSON.stringify({
          name: 'game_app',
          version: '1.0.0',
          entries: ['main.ts'],
          dependencies: deps,
          effectPolicies,
        }, null, 2),
        'utf8',
      );
    };

    await writeApp(
      [
        'import { pureMix } from "audio_lib";',
        'function midStep(x: i32): i32 { return pureMix(x, 7); }',
        'export function tickFrame(x: i32): i32 { return midStep(x); }',
      ].join('\n') + '\n',
      [{ entry: 'tickFrame', forbid: ['heap_alloc', 'gc_touch', 'host_io'] }],
    );
    const okBuild = await buildTsfgProject(appDir, { clean: true });
    assert.ok(okBuild.outputs.bytecodeBytes.length > 0);

    // 3. Consumer `effectPolicies` calling `allocMix` across `.tpkg` -> REJECTED with `r03-effect-no-alloc` + shortest call chain!
    await writeApp(
      [
        'import { allocMix } from "audio_lib";',
        'function midStep(x: i32): i32 { return allocMix(x); }',
        'export function tickFrame(x: i32): i32 { return midStep(x); }',
      ].join('\n') + '\n',
      [{ entry: 'tickFrame', forbid: ['heap_alloc', 'gc_touch', 'host_io'] }],
    );
    await assert.rejects(
      () => buildTsfgProject(appDir, { clean: true }),
      /** @param {any} err */
      (err) => {
        const msg = String(err?.message ?? err);
        assert.match(msg, /r03-effect-no-alloc/);
        assert.match(msg, /tickFrame -> midStep -> .*allocMix/);
        return true;
      },
    );

    // 4. Consumer `effectPolicies` calling `logMix` across `.tpkg` -> REJECTED with `r03-effect-no-host-io`!
    await writeApp(
      [
        'import { logMix } from "audio_lib";',
        'export function tickFrame(x: i32): i32 { return logMix(x); }',
      ].join('\n') + '\n',
      [{ entry: 'tickFrame', forbid: ['host_io'] }],
    );
    await assert.rejects(
      () => buildTsfgProject(appDir, { clean: true }),
      /r03-effect-no-host-io/,
    );

    // 5. `.d.ts`-only `.tpkg` with persisted `exportEffects` enforces cross-package `@no_alloc` contract!
    const abiArt = emitAbiArtifact({
      moduleId: sha256(Buffer.from('mod:native_audio')),
      types: [],
      functions: [{ name: 'remoteAlloc', params: [{ name: 'x', type: 'i32' }], returnType: 'i32' }],
    });
    const tmetaArt = emitEcsTmeta([], { systems: [], conflicts: [], waves: [], fusedGroups: [] }, {
      abiHash: abiArt.payload.abiHash,
    });
    const dtsOnlyPkg = sealLocalPackage({
      name: 'native_audio',
      version: '1.0.0',
      abiHash: abiArt.payload.abiHash,
      abiBytes: abiArt.bytes,
      tmetaBytes: tmetaArt.bytes,
      bytecodeBytes: libBuild.outputs.bytecodeBytes,
      exports: ['remoteAlloc'],
      exportEffects: { remoteAlloc: ['heap_alloc', 'gc_touch'] },
      zigBindings: '',
      dtsDeclarations: 'export declare function remoteAlloc(x: i32): i32;\n',
      hirProgram: null,
      genericTemplates: [],
    });
    const dtsOnlyPath = path.join(pkgStore, 'native_audio.tpkg');
    await writeFile(dtsOnlyPath, dtsOnlyPkg.bytes);
    const loadedDtsOnly = loadLocalPackage(dtsOnlyPkg.bytes);
    assert.deepEqual(loadedDtsOnly.exportEffects.remoteAlloc, ['gc_touch', 'heap_alloc']);

    await writeApp(
      [
        'import { remoteAlloc } from "native_audio";',
        '@no_alloc',
        'export function tickNative(x: i32): i32 { return remoteAlloc(x); }',
      ].join('\n') + '\n',
      [],
      [{ name: 'native_audio', path: dtsOnlyPath }],
    );
    await assert.rejects(
      () => buildTsfgProject(appDir, { clean: true }),
      /** @param {any} err */
      (err) => {
        const msg = String(err?.message ?? err);
        assert.match(msg, /r03-effect-no-alloc/);
        assert.match(msg, /tickNative -> native_audio\.remoteAlloc/);
        return true;
      },
    );
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('S2 Hot-Reload Upper-Bound Enforcement: Rejects heap_alloc / gc_touch / host_io Expansion & Preserves Live Version', async () => {
  const workDir = path.join(resolveTempDir('s2-hot-reload-effects'), `run_${Date.now()}`);
  const session = new TsLiveHotReloadSession({
    workDir,
    filePath: '/src/audio_hot.ts',
    effectPolicies: [{ entry: 'policyEntry', forbid: ['heap_alloc'] }],
  });

  const v1 = `
class Box {
  child: Box | null = null;
}

function worker(x: i32): i32 {
  return x + 5;
}

@no_alloc
export function tick(x: i32): i32 {
  return worker(x) * 2;
}

@no_host_io
export function quiet(x: i32): i32 {
  return x + 1;
}

export function policyEntry(x: i32): i32 {
  return worker(x) + 10;
}

export function touchBox(x: i32): i32 {
  const b: Box | null = null;
  void b;
  return x * 3;
}
`;

  try {
    await session.start(v1);
    assert.equal((await session.call('tick', ['4'])).i32, 18); // (4 + 5) * 2
    assert.equal((await session.call('policyEntry', ['4'])).i32, 19);

    // 1. Valid zero-alloc patch to `worker` succeeds!
    const v2Valid = v1.replace('return x + 5;', 'return x + 7;');
    const pOk = await session.applySourceUpdate(v2Valid, { tier: 'bytecode' });
    assert.equal(pOk.status, 'patched', JSON.stringify(pOk));
    assert.equal((await session.call('tick', ['4'])).i32, 22); // (4 + 7) * 2

    // 2. Patching `worker` to allocate while `@no_alloc tick` calls it -> rejected with `r03-effect-no-alloc`, v2 preserved!
    const v3AllocWorker = v2Valid.replace('return x + 7;', 'const a: i32[] = [x, 7]; return a[0] + a[1];');
    const pAlloc1 = await session.applySourceUpdate(v3AllocWorker, { tier: 'bytecode' });
    assert.equal(pAlloc1.status, 'rejected', JSON.stringify(pAlloc1));
    assert.ok(pAlloc1.rejected.some((r) => r.code === 'r03-effect-no-alloc'), JSON.stringify(pAlloc1));
    assert.equal((await session.call('tick', ['4'])).i32, 22, 'previous live version MUST be preserved');

    // 3. Stripping `@no_alloc` from `tick` AND adding allocation -> STILL rejected against Published Call Contract (`r03-effect-no-alloc`)!
    const v4StripAndAlloc = v2Valid
      .replace('@no_alloc\nexport function tick(x: i32): i32 {\n  return worker(x) * 2;\n}', 'export function tick(x: i32): i32 {\n  const tmp: i32[] = [x];\n  return worker(tmp[0]) * 2;\n}');
    const pAlloc2 = await session.applySourceUpdate(v4StripAndAlloc, { tier: 'bytecode' });
    assert.equal(pAlloc2.status, 'rejected', JSON.stringify(pAlloc2));
    assert.ok(pAlloc2.rejected.some((r) => r.code === 'r03-effect-no-alloc'), JSON.stringify(pAlloc2));
    assert.equal((await session.call('tick', ['4'])).i32, 22, 'previous live version MUST be preserved');

    // 4. Expanding `quiet` into `console.warn` (even if `@no_host_io` removed) -> rejected with `r03-effect-no-host-io`!
    const v5HostIo = v2Valid
      .replace('@no_host_io\nexport function quiet(x: i32): i32 {\n  return x + 1;\n}', 'export function quiet(x: i32): i32 {\n  console.warn("bad");\n  return x + 1;\n}');
    const pIo = await session.applySourceUpdate(v5HostIo, { tier: 'bytecode' });
    assert.equal(pIo.status, 'rejected', JSON.stringify(pIo));
    assert.ok(pIo.rejected.some((r) => r.code === 'r03-effect-no-host-io'), JSON.stringify(pIo));
    assert.equal((await session.call('quiet', ['4'])).i32, 5);

    // 5. Session `effectPolicies` (`policyEntry` forbids `heap_alloc`) catches expansion even without `@no_alloc` decorator!
    const v6PolicyAlloc = v2Valid.replace(
      'export function policyEntry(x: i32): i32 {\n  return worker(x) + 10;\n}',
      'export function policyEntry(x: i32): i32 {\n  const arr: i32[] = [x];\n  return worker(arr[0]) + 10;\n}',
    );
    const pPol = await session.applySourceUpdate(v6PolicyAlloc, { tier: 'bytecode' });
    assert.equal(pPol.status, 'rejected', JSON.stringify(pPol));
    assert.ok(pPol.rejected.some((r) => r.code === 'r03-effect-no-alloc'), JSON.stringify(pPol));
    assert.equal((await session.call('policyEntry', ['4'])).i32, 21); // (4 + 7) + 10
  } finally {
    await session.stop();
    await rm(workDir, { recursive: true, force: true });
  }
});

test('S2 Shortest Violation Call Chain: evaluateHirEffectPolicies reports 2-hop entry -> mid on canonical HIR direct hits', () => {
  const src = `
class Node {
  next: Node | null = null;
}

function deepAlloc(x: i32): i32 {
  const d: i32[] = [x, 9];
  return d[0];
}
function midAlloc(x: i32): i32 {
  const m: i32[] = [1, 2];
  return m[0] + deepAlloc(x);
}
export function entryAlloc(x: i32): i32 {
  return midAlloc(x);
}

function deepIo(x: i32): i32 {
  console.warn("deep");
  return x;
}
function midIo(x: i32): i32 {
  console.log("mid");
  return deepIo(x);
}
export function entryIo(x: i32): i32 {
  return midIo(x);
}

function deepGc(n: Node, m: Node): i32 {
  n.next = m;
  return 1;
}
function midGc(n: Node, m: Node): i32 {
  n.next = m;
  return deepGc(n, m);
}
export function entryGc(n: Node, m: Node): i32 {
  return midGc(n, m);
}
`;
  const resp = runFrontendHirFiles([{ path: '/src/main.ts', content: src }], '/src/main.ts');
  assert.equal(resp.status, 'ok', JSON.stringify(resp.diagnostics));

  const violations = evaluateHirEffectPolicies(resp.program, [
    { entry: 'entryAlloc', forbid: ['heap_alloc'] },
    { entry: 'entryIo', forbid: ['host_io'] },
    { entry: 'entryGc', forbid: ['gc_touch'] },
  ]);
  const byEntry = new Map(violations.map((v) => [v.entry, v]));

  assert.equal(byEntry.get('entryAlloc')?.code, 'r03-effect-no-alloc');
  assert.deepEqual(byEntry.get('entryAlloc')?.callChain, ['entryAlloc', 'midAlloc']);

  assert.equal(byEntry.get('entryIo')?.code, 'r03-effect-no-host-io');
  assert.deepEqual(byEntry.get('entryIo')?.callChain, ['entryIo', 'midIo']);

  assert.equal(byEntry.get('entryGc')?.code, 'r03-effect-no-gc');
  assert.deepEqual(byEntry.get('entryGc')?.callChain, ['entryGc', 'midGc']);
});

test('S2 Regression: manifest.mjs detects arr.sort() heap_alloc/gc_touch and string field/element write shortest-chain gc_touch', () => {
  const src = `
class LabelBox {
  label: string = "";
}

function deepSort(arr: i32[]): u32 {
  arr.sort();
  return arr.length;
}
function midSort(arr: i32[]): u32 {
  arr.sort();
  return deepSort(arr);
}
export function entrySort(arr: i32[]): u32 {
  return midSort(arr);
}

function deepStrField(box: LabelBox, s: string): i32 {
  box.label = s;
  return 1;
}
function midStrField(box: LabelBox, s: string): i32 {
  box.label = s;
  return deepStrField(box, s);
}
export function entryStrField(box: LabelBox, s: string): i32 {
  return midStrField(box, s);
}

function deepStrElem(arr: string[], s: string): i32 {
  arr[0] = s;
  return 1;
}
function midStrElem(arr: string[], s: string): i32 {
  arr[0] = s;
  return deepStrElem(arr, s);
}
export function entryStrElem(arr: string[], s: string): i32 {
  return midStrElem(arr, s);
}
`;
  const resp = runFrontendHirFiles([{ path: '/src/main.ts', content: src }], '/src/main.ts');
  assert.equal(resp.status, 'ok', JSON.stringify(resp.diagnostics));

  // 1. effectPolicies catches arr.sort() (heap_alloc & gc_touch) and string writes (gc_touch) with 2-hop shortest chain
  const violations = evaluateHirEffectPolicies(resp.program, [
    { entry: 'entrySort', forbid: ['heap_alloc', 'gc_touch'] },
    { entry: 'entryStrField', forbid: ['gc_touch'] },
    { entry: 'entryStrElem', forbid: ['gc_touch'] },
  ]);
  const sortAlloc = violations.find((v) => v.entry === 'entrySort' && v.forbid === 'heap_alloc');
  const sortGc = violations.find((v) => v.entry === 'entrySort' && v.forbid === 'gc_touch');
  const strFieldGc = violations.find((v) => v.entry === 'entryStrField' && v.forbid === 'gc_touch');
  const strElemGc = violations.find((v) => v.entry === 'entryStrElem' && v.forbid === 'gc_touch');

  assert.equal(sortAlloc?.code, 'r03-effect-no-alloc');
  assert.deepEqual(sortAlloc?.callChain, ['entrySort', 'midSort']);
  assert.equal(sortGc?.code, 'r03-effect-no-gc');
  assert.deepEqual(sortGc?.callChain, ['entrySort', 'midSort']);

  assert.equal(strFieldGc?.code, 'r03-effect-no-gc');
  assert.deepEqual(strFieldGc?.callChain, ['entryStrField', 'midStrField']);
  assert.equal(strElemGc?.code, 'r03-effect-no-gc');
  assert.deepEqual(strElemGc?.callChain, ['entryStrElem', 'midStrElem']);

  // 2. `@no_alloc` marker on entrySort is also enforced via manifest.mjs evaluateHirEffectPolicies
  const markedProgram = {
    ...resp.program,
    functions: resp.program.functions.map((fn) =>
      fn.name === 'entrySort' ? { ...fn, markers: ['no_alloc'] } : fn,
    ),
  };
  const markerViolations = evaluateHirEffectPolicies(markedProgram, []);
  const sortMarker = markerViolations.find((v) => v.entry === 'entrySort');
  assert.equal(sortMarker?.code, 'r03-effect-no-alloc');
  assert.deepEqual(sortMarker?.callChain, ['entrySort', 'midSort']);
});
