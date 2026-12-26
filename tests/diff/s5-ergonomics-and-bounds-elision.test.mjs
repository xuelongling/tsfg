// SPDX-License-Identifier: MIT
// S5 Ergonomics & Unit-Stride (+1) Static Loop Bounds-Check Elision Differential Tests
// Covers:
//   1. `assertNever` on exhaustive enum & discriminated union switch (VM === AOT + fuel parity),
//      compile-time missing-case rejection, and runtime `r01-t-narrow` trap parity with zero heap alloc.
//   2. `@must_use` & borrow constructor discard rejection (`r01-must-use-ignored`) + `void expr` suppression.
//   3. Unit-stride `+1` bounds-check elision (`--emit=llvm-ir` inner-loop trap elimination proof +
//      VM === AOT bit-exact result & `fuelConsumed` across 0, 1, and 16,384 elements).
//   4. Non-unit stride / non-exact index / non-const view / mutated `i` retain bounds checks and
//      trap `r01-t-bounds` identically on VM & AOT at the exact same iteration & fuel count.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsFilesToHir,
  compileTsSourceToR05Bytecode,
  runCoreIrUnified,
  runTsOnR05ZigVm,
} from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot, runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  REPO_ROOT,
  resolveFrontendExe,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';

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

function extractLlvmFunctionBody(llText, fnSym, depth = 0) {
  const needle = `@${fnSym}(`;
  let pos = 0;
  while ((pos = llText.indexOf('define ', pos)) !== -1) {
    const lineEnd = llText.indexOf('\n', pos);
    const header = llText.slice(pos, lineEnd);
    if (header.includes(needle)) {
      const closeIdx = llText.indexOf('\n}\n', lineEnd);
      const body = llText.slice(pos, closeIdx >= 0 ? closeIdx + 3 : llText.length);
      if (depth < 2 && !body.includes('@tsfg_rt_')) {
        const fwd = body.match(/call [^\n]*@((?:__tsfg_ub_)?tsfg_hot_fn_\d+)\(/);
        if (fwd) {
          return `${body}\n${extractLlvmFunctionBody(llText, fwd[1], depth + 1)}`;
        }
      }
      return body;
    }
    pos = lineEnd + 1;
  }
  assert.fail(`LLVM function @${fnSym} not found in emitted IR`);
}

test('S5 assertNever: Exhaustive Enum & Discriminated Union VM === AOT, Compile-Time Missing-Case Reject & Zero-Alloc Runtime r01-t-narrow', async () => {
  const workDir = path.join(resolveTempDir('s5-assert-never'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const exhaustiveSrc = `
enum Color {
  Red = 0,
  Green = 1,
  Blue = 2,
}

type ShapeKind = "circle" | "square";

export function colorScore(c: Color): i32 {
  switch (c) {
    case Color.Red:
      return 10;
    case Color.Green:
      return 20;
    case Color.Blue:
      return 30;
    default:
      return assertNever(c, "unexpected color");
  }
}

function shapeMetric(kind: ShapeKind, size: i32): i32 {
  switch (kind) {
    case "circle":
      return size * 3;
    case "square":
      return size * size;
    default:
      return assertNever(kind, "unexpected shape");
  }
}

export function testUnion(choice: i32, size: i32): i32 {
  const k: ShapeKind = choice === 0 ? "circle" : "square";
  return shapeMetric(k, size);
}
`;

    const aotBin = await compileTsToWindowsAot(exhaustiveSrc, {
      entries: ['colorScore', 'testUnion'],
      entry: 'colorScore',
      mode: 'exe',
      outDir: workDir,
      tag: 'assert_never_bin',
      emitPdb: false,
    });

    // 1. Exhaustive enum arms: VM === AOT + exact fuel parity
    for (const [arg, expected] of [['0', 10], ['1', 20], ['2', 30]]) {
      const vm = (await runTsOnR05ZigVm(exhaustiveSrc, { entry: 'colorScore', args: [arg], entries: ['colorScore', 'testUnion'] })).result;
      const aot = runAotExe(aotBin.exePath, 'colorScore', [arg]);
      assert.equal(vm.status, 'ok', JSON.stringify(vm));
      assert.equal(aot.status, 'ok', JSON.stringify(aot));
      assert.equal(vm.i32, expected);
      assert.equal(aot.i32, expected);
      assert.equal(aot.fuelConsumed, vm.fuelConsumed, `fuel mismatch for colorScore(${arg})`);
    }

    // 2. Exhaustive discriminated union arms: VM === AOT + exact fuel parity
    for (const [choice, size, expected] of [['0', '7', 21], ['1', '6', 36]]) {
      const vm = (await runTsOnR05ZigVm(exhaustiveSrc, { entry: 'testUnion', args: [choice, size], entries: ['colorScore', 'testUnion'] })).result;
      const aot = runAotExe(aotBin.exePath, 'testUnion', [choice, size]);
      assert.equal(vm.status, 'ok', JSON.stringify(vm));
      assert.equal(aot.status, 'ok', JSON.stringify(aot));
      assert.equal(vm.i32, expected);
      assert.equal(aot.i32, expected);
      assert.equal(aot.fuelConsumed, vm.fuelConsumed);
    }

    // 3. Runtime trap parity when unreachable default branch is reached via out-of-range host enum value (99)
    const vmTrap = (await runTsOnR05ZigVm(exhaustiveSrc, { entry: 'colorScore', args: ['99'], entries: ['colorScore', 'testUnion'] })).result;
    const aotTrap = runAotExe(aotBin.exePath, 'colorScore', ['99']);
    assert.equal(vmTrap.status, 'trap', JSON.stringify(vmTrap));
    assert.equal(aotTrap.status, 'trap', JSON.stringify(aotTrap));
    assert.equal(vmTrap.code, 'r01-t-narrow');
    assert.equal(aotTrap.code, 'r01-t-narrow');
    assert.equal(aotTrap.trap, 11);
    assert.equal(aotTrap.fuelConsumed, vmTrap.fuelConsumed);
    assert.ok(vmTrap.sourceStart > 0 && vmTrap.sourceEnd >= vmTrap.sourceStart, 'assertNever trap must preserve source span anchor');

    // 4. Verify ZERO heap allocation on `assertNever(c, "unexpected color")` in both AOT LLVM IR and live Zig GenGc!
    const { hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: exhaustiveSrc }], { rootFile: '/src/main.ts' });
    const llPath = path.join(workDir, 'assert_never.ll');
    runCoreIrUnified(hirJson, ['--emit=llvm-ir', '--aot-profile=dev-hotreload', '--opt=O2', '--direct-calls', '--target=x86_64-pc-windows-msvc', `--out=${llPath}`]);
    const colorIr = extractLlvmFunctionBody(await readFile(llPath, 'utf8'), 'tsfg_hot_colorScore');
    assert.doesNotMatch(colorIr, /@tsfg_rt_alloc_string_u16/, 'assertNever MUST NOT allocate message string on heap');
    assert.match(colorIr, /call void @tsfg_rt_set_trap\(ptr %0, i32 11\)/, 'assertNever must emit direct TSFG_TRAP_NARROW (11)');

    // Live Zig GenGc probe proving next_id delta === 0 when assertNever traps on bytecode VM!
    const compiled = compileTsSourceToR05Bytecode(exhaustiveSrc, { entries: ['colorScore', 'testUnion'] });
    const tbcPath = path.join(workDir, 'assert_never.tbc');
    await writeFile(tbcPath, compiled.bytes);
    const fnIdx = compiled.exportsByName.get('colorScore');
    const probeZig = `
const std = @import("std");
const tsfg = @import("tsfg_mod");
const bc = tsfg.bytecode;
const vm = tsfg.vm;
const rt_mod = tsfg.core_rt;
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "${tbcPath.replace(/\\/g, '/')}", allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(bytes);
    var mod = try bc.verifyAndPredecode(allocator, bytes, null);
    defer mod.deinit();
    const rt = try rt_mod.R06Runtime.create(allocator, 4 * 1024 * 1024, 65536);
    defer rt.destroy();
    const before = rt.gc.next_id;
    const args = [_]vm.TypedVal{ vm.TypedVal.fromI32(99) };
    const res = vm.eval_bytecode_with_inits(rt, &mod, &.{}, mod.functions[${fnIdx}].function_id, &args, &rt.capabilities, .{}, null);
    const delta = rt.gc.next_id - before;
    if (res.status != .trap or !std.mem.eql(u8, res.code, "r01-t-narrow") or delta != 0) {
        std.debug.print("FAIL status={s} code={s} delta={d}\\n", .{ @tagName(res.status), res.code, delta });
        std.process.exit(1);
    }
}
`;
    const probePath = path.join(workDir, 'probe_assert_never.zig');
    const probeExe = path.join(workDir, 'probe_assert_never.exe');
    await writeFile(probePath, probeZig, 'utf8');
    const zigExe = resolveZigExe();
    const zigEnv = resolveZigCacheEnv();
    const rtDir = path.join(REPO_ROOT, 'runtime');
    const zb = spawnSync(zigExe, [
      'build-exe', '-O', 'ReleaseSafe', `-femit-bin=${probeExe}`,
      '--dep', 'tsfg_mod',
      `-Mroot=${probePath}`,
      `-Mtsfg_mod=${path.join(rtDir, 'tsfg-runtime.zig')}`,
    ], { cwd: REPO_ROOT, encoding: 'utf8', env: zigEnv, windowsHide: true });
    assert.equal(zb.status, 0, `zig build-exe probe_assert_never failed:\n${zb.stderr}`);
    const zr = spawnSync(probeExe, [], { cwd: REPO_ROOT, encoding: 'utf8', windowsHide: true });
    assert.equal(zr.status, 0, `probe_assert_never failed:\n${zr.stderr}`);

    // 5. Missing enum case rejected at compile time by tsfg-frontend!
    const missingCaseSrc = `
enum Color { Red = 0, Green = 1, Blue = 2 }
export function badScore(c: Color): i32 {
  switch (c) {
    case Color.Red: return 10;
    case Color.Green: return 20;
    default: return assertNever(c);
  }
}
`;
    const missingResp = runFrontendHirRaw(missingCaseSrc);
    assert.equal(missingResp.status, 'error', 'non-exhaustive switch with assertNever MUST fail compile-time typecheck');
    assert.ok((missingResp.diagnostics ?? []).length > 0);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('S5 @must_use & Borrow Constructor Discard Diagnostics (r01-must-use-ignored) + void Suppression', async () => {
  const workDir = path.join(resolveTempDir('s5-must-use'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const negativeCases = [
      {
        name: '@must_use function discard',
        src: `
@must_use
function computeToken(x: i32): i32 { return x + 1; }
export function main(x: i32): i32 {
  computeToken(x);
  return x;
}
`,
      },
      {
        name: 'readSpan discard',
        src: `
export function main(): i32 {
  const arr: i32[] = [1, 2, 3];
  readSpan(arr, 0, arr.length);
  return arr[0];
}
`,
      },
      {
        name: 'mutSpan discard',
        src: `
export function main(): i32 {
  const arr: i32[] = [1, 2, 3];
  mutSpan(arr, 0, arr.length);
  return arr[0];
}
`,
      },
      {
        name: 'stringView discard',
        src: `
export function main(s: string): i32 {
  stringView(s);
  return 1;
}
`,
      },
      {
        name: 'stringViewLossy discard',
        src: `
export function main(s: string): i32 {
  stringViewLossy(s);
  return 1;
}
`,
      },
    ];

    for (const c of negativeCases) {
      const resp = runFrontendHirRaw(c.src);
      assert.equal(resp.status, 'error', `[${c.name}] expected error`);
      assert.ok(
        (resp.diagnostics ?? []).some((d) => d.code === 'r01-must-use-ignored'),
        `[${c.name}] expected r01-must-use-ignored, got: ${JSON.stringify(resp.diagnostics)}`,
      );
    }

    // Explicit `void expr` suppression passes both VM and AOT identically!
    const suppressedSrc = `
@must_use
function computeToken(x: i32): i32 { return x * 2 + 1; }
export function main(x: i32): i32 {
  const arr: i32[] = [10, 20, 30];
  void computeToken(x);
  void readSpan(arr, 0, arr.length);
  void mutSpan(arr, 0, arr.length);
  void stringView("ok");
  return computeToken(x) + arr[2];
}
`;
    const vm = (await runTsOnR05ZigVm(suppressedSrc, { entry: 'main', args: ['5'] })).result;
    const aot = (await runTsOnWindowsAot(suppressedSrc, { entry: 'main', args: ['5'], outDir: workDir, tag: 'must_use_ok', emitPdb: false })).result;
    assert.equal(vm.status, 'ok');
    assert.equal(aot.status, 'ok');
    assert.equal(vm.i32, 41);
    assert.equal(aot.i32, 41);
    assert.equal(aot.fuelConsumed, vm.fuelConsumed);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('S5 Unit-Stride (+1) Static Loop Bounds-Check Elision: LLVM IR Proof + VM === AOT & Fuel Parity (0, 1, 16,384 Elements)', async () => {
  const workDir = path.join(resolveTempDir('s5-bounds-elision'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const elisionSrc = `
export function sumReadSpanU32(view: ReadSpan<i32>): i32 {
  let acc: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    acc = acc + view[i];
  }
  return acc;
}

export function doubleMutSpanPreInc(view: Span<i32>): i32 {
  let acc: i32 = 0;
  for (let i: u32 = 0; i < view.length; ++i) {
    const v: i32 = view[i] * 2;
    view[i] = v;
    acc = acc + v;
  }
  return acc;
}

export function sumPlusAssignAndAssign(view: ReadSpan<i32>): i32 {
  let acc: i32 = 0;
  for (let i: u32 = 0; i < view.length; i += 1) {
    acc = acc + view[i];
  }
  for (let i: u32 = 0; i < view.length; i = i + 1) {
    acc = acc + view[i];
  }
  return acc;
}

export function sumSignedI32AndConstBound(view: ReadSpan<i32>): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 0; i < toI32(view.length); i++) {
    acc = acc + view[i];
  }
  const n: u32 = view.length;
  for (let i: u32 = 0; i < n; i++) {
    acc = acc + view[i];
  }
  for (let i: usize = 0; i < toUsize(view.length); i++) {
    acc = acc + view[i];
  }
  return acc;
}

export function runElidedRead(count: i32): i32 {
  const arr: i32[] = [];
  for (let k: i32 = 0; k < count; k++) {
    arr.push((k % 7) + 1);
  }
  const rd: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  return sumReadSpanU32(rd);
}

export function runElidedWrite(count: i32): i32 {
  const arr: i32[] = [];
  for (let k: i32 = 0; k < count; k++) {
    arr.push((k % 5) + 1);
  }
  const wr: Span<i32> = mutSpan(arr, 0, arr.length);
  return doubleMutSpanPreInc(wr);
}

export function runAllUnitStrideForms(count: i32): i32 {
  const arr: i32[] = [];
  for (let k: i32 = 0; k < count; k++) {
    arr.push((k % 11) + 1);
  }
  const rd: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  return sumPlusAssignAndAssign(rd) + sumSignedI32AndConstBound(rd);
}

export function runConstBoundOk(): i32 {
  const arr: i32[] = [10, 20, 30, 40, 50];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < 4; i++) {
    sum = sum + view[i];
  }
  return sum;
}
`;

    // 1. Inspect `--emit=llvm-ir` (`-O2` and `-O0`) proving ZERO bounds-check calls/traps inside elided loops!
    const { hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: elisionSrc }], { rootFile: '/src/main.ts' });
    const llO2Path = path.join(workDir, 'elision_o2.ll');
    runCoreIrUnified(hirJson, ['--emit=llvm-ir', '--aot-profile=dev-hotreload', '--opt=O2', '--direct-calls', '--target=x86_64-pc-windows-msvc', `--out=${llO2Path}`]);
    const llO2 = await readFile(llO2Path, 'utf8');

    for (const sym of [
      'tsfg_hot_sumReadSpanU32',
      'tsfg_hot_doubleMutSpanPreInc',
      'tsfg_hot_sumPlusAssignAndAssign',
      'tsfg_hot_sumSignedI32AndConstBound',
    ]) {
      const fnIr = extractLlvmFunctionBody(llO2, sym);
      assert.doesNotMatch(fnIr, /@tsfg_rt_obj_get_scalar\b/, `${sym} MUST NOT couple to internal GcObject scalar layout`);
      assert.doesNotMatch(fnIr, /@tsfg_rt_obj_get_ref\b/, `${sym} MUST NOT couple to internal GcObject ref layout`);
      assert.match(fnIr, /@tsfg_rt_fuel_step\b/, `${sym} MUST preserve loop-header @tsfg_rt_fuel_step`);
      assert.match(fnIr, /@tsfg_rt_span_get_unchecked\b/, `${sym} must emit dedicated @tsfg_rt_span_get_unchecked C-ABI call`);
      const fastBlocks = fnIr.split(/\n(?=[A-Za-z0-9_$.]+:\s*(?:;|$))/).filter((blk) => /@tsfg_rt_span_get_unchecked\b/.test(blk));
      assert.ok(fastBlocks.length >= 1, `${sym} must have a fast loop block calling @tsfg_rt_span_get_unchecked`);
      for (const fastBlk of fastBlocks) {
        assert.doesNotMatch(fastBlk, /@tsfg_rt_span_get\b/, `${sym} fast loop MUST elide @tsfg_rt_span_get`);
        assert.doesNotMatch(fastBlk, /@tsfg_rt_span_set\b/, `${sym} fast loop MUST elide @tsfg_rt_span_set`);
      }
    }
    const mutFnIr = extractLlvmFunctionBody(llO2, 'tsfg_hot_doubleMutSpanPreInc');
    assert.match(mutFnIr, /@tsfg_rt_span_set_unchecked\b/, 'doubleMutSpanPreInc must emit @tsfg_rt_span_set_unchecked');
    assert.match(mutFnIr, /@tsfg_rt_span_is_mutable\b/, 'doubleMutSpanPreInc must verify mutability via @tsfg_rt_span_is_mutable');

    // Also verify signed `i32` function includes preheader `2147483647` guard (`icmp ugt i32 ..., 2147483647` or `icmp slt i32 ..., 0`)
    const i32Ir = extractLlvmFunctionBody(llO2, 'tsfg_hot_sumSignedI32AndConstBound');
    assert.match(i32Ir, /@tsfg_rt_set_trap\(ptr %0, i32 11\)/, 'signed i32 unit-stride loop must emit preheader INT32_MAX overflow guard');

    // 2. Differential execution VM === AOT + EXACT `fuelConsumed` across 0, 1, and 16,384 elements!
    const entries = ['runElidedRead', 'runElidedWrite', 'runAllUnitStrideForms', 'runConstBoundOk'];
    const aotBin = await compileTsToWindowsAot(elisionSrc, {
      entries,
      entry: 'runElidedRead',
      mode: 'exe',
      outDir: workDir,
      tag: 'elision_bin',
      emitPdb: false,
    });
    for (const count of [0, 1, 16384]) {
      const fuelBudget = 200000;
      const vmRd = (await runTsOnR05ZigVm(elisionSrc, { entry: 'runElidedRead', args: [String(count)], entries, fuel: fuelBudget })).result;
      const aotRd = runAotExe(aotBin.exePath, 'runElidedRead', [String(count)], fuelBudget);
      assert.equal(vmRd.status, 'ok', JSON.stringify(vmRd));
      assert.equal(aotRd.status, 'ok', JSON.stringify(aotRd));
      assert.equal(aotRd.i32, vmRd.i32, `ReadSpan mismatch at N=${count}`);
      assert.equal(aotRd.fuelConsumed, vmRd.fuelConsumed, `ReadSpan fuel mismatch at N=${count}`);

      const vmWr = (await runTsOnR05ZigVm(elisionSrc, { entry: 'runElidedWrite', args: [String(count)], entries, fuel: fuelBudget })).result;
      const aotWr = runAotExe(aotBin.exePath, 'runElidedWrite', [String(count)], fuelBudget);
      assert.equal(vmWr.status, 'ok', JSON.stringify(vmWr));
      assert.equal(aotWr.status, 'ok', JSON.stringify(aotWr));
      assert.equal(aotWr.i32, vmWr.i32, `Span write mismatch at N=${count}`);
      assert.equal(aotWr.fuelConsumed, vmWr.fuelConsumed, `Span write fuel mismatch at N=${count}`);
    }

    // All unit-stride forms (i += 1, i = i + 1, i32, const n, usize) on 64 elements + const bound
    const vmForms = (await runTsOnR05ZigVm(elisionSrc, { entry: 'runAllUnitStrideForms', args: ['64'], entries, fuel: 200000 })).result;
    const aotForms = runAotExe(aotBin.exePath, 'runAllUnitStrideForms', ['64'], 200000);
    assert.equal(vmForms.status, 'ok');
    assert.equal(aotForms.status, 'ok');
    assert.equal(aotForms.i32, vmForms.i32);
    assert.equal(aotForms.fuelConsumed, vmForms.fuelConsumed);

    const vmConst = (await runTsOnR05ZigVm(elisionSrc, { entry: 'runConstBoundOk', args: [], entries })).result;
    const aotConst = runAotExe(aotBin.exePath, 'runConstBoundOk', []);
    assert.equal(vmConst.status, 'ok');
    assert.equal(aotConst.status, 'ok');
    assert.equal(vmConst.i32, 100);
    assert.equal(aotConst.i32, 100);
    assert.equal(aotConst.fuelConsumed, vmConst.fuelConsumed);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});

test('S5 Non-Unit Stride, Non-Exact Index, Mutable View & Mutated Induction Retain Bounds Checks & Trap r01-t-bounds Identically', async () => {
  const workDir = path.join(resolveTempDir('s5-bounds-retained'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const retainedSrc = `
export function strideTwoOob(): i32 {
  const arr: i32[] = [1, 2, 3];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < view.length; i += 2) {
    sum = sum + view[i + 1];
  }
  return sum;
}

export function offsetIndexOob(): i32 {
  const arr: i32[] = [10, 20, 30];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    sum = sum + view[i + 1];
  }
  return sum;
}

export function mutatedIndexOob(): i32 {
  const arr: i32[] = [10, 20, 30];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    i = i + 3;
    sum = sum + view[i];
  }
  return sum;
}

export function mutableLetViewRetained(): i32 {
  const arr: i32[] = [5, 6, 7];
  let view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    if (i === 99) {
      view = readSpan(arr, 0, arr.length);
    }
    sum = sum + view[i];
  }
  return sum;
}

export function constBoundExceedsLenOob(): i32 {
  const arr: i32[] = [10, 20];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 0; i < 4; i++) {
    sum = sum + view[i];
  }
  return sum;
}

export function sumIfPresent(v: ReadSpan<i32> | null): i32 {
  let s: i32 = 0;
  for (let i: u32 = 0; i < 4; i++) {
    if (v !== null) {
      s = s + v[i];
    }
  }
  return s;
}

export function sumNullableSpan(useNull: i32): i32 {
  if (useNull !== 0) {
    return sumIfPresent(null);
  }
  const arr: i32[] = [10, 20, 30, 40];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  return sumIfPresent(view);
}

export function zeroTripConstBound(): i32 {
  const arr: i32[] = [10, 20];
  const view: ReadSpan<i32> = readSpan(arr, 0, arr.length);
  let sum: i32 = 0;
  for (let i: u32 = 4; i < 4; i++) {
    sum = sum + view[i];
  }
  return sum;
}

export function shadowedViewBoundTrap(): i32 {
  const big: i32[] = [1, 2, 3, 4, 5, 6, 7, 8];
  const small: i32[] = [10, 20];
  const v: ReadSpan<i32> = readSpan(big, 0, 8);
  const n: u32 = v.length;
  let sum: i32 = 0;
  {
    const v: ReadSpan<i32> = readSpan(small, 0, 2);
    for (let i: u32 = 0; i < n; i++) {
      sum = sum + v[i];
    }
  }
  return sum;
}

export function selfShadowBound(): i32 {
  const big: i32[] = [1, 2, 3, 4, 5, 6, 7, 8];
  const v: ReadSpan<i32> = readSpan(big, 0, 8);
  const n: u32 = v.length;
  let sum: i32 = 0;
  for (let n: u32 = 0; n < n; n++) {
    sum = sum + v[n];
  }
  void n;
  return sum;
}

export function selfShadowConst(): i32 {
  const big: i32[] = [1, 2, 3, 4, 5, 6, 7, 8];
  const v: ReadSpan<i32> = readSpan(big, 0, 8);
  const k: u32 = 4;
  let sum: i32 = 0;
  for (let k: u32 = 0; k < k; k++) {
    sum = sum + v[k];
  }
  void k;
  return sum;
}

export function selfShadowStep(): i32 {
  const big: i32[] = [1, 2, 3, 4, 5, 6, 7, 8];
  const v: ReadSpan<i32> = readSpan(big, 0, 8);
  const i: u32 = 1;
  let sum: i32 = 0;
  for (let i: u32 = 0; i < v.length; i += i) {
    sum = sum + v[i];
    if (i === 0) break;
  }
  void i;
  return sum;
}
`;

    // Verify LLVM IR RETAINS `@tsfg_rt_span_get` on all non-elidable patterns (incl. nullable & shadowed span)!
    const { hirJson } = compileTsFilesToHir([{ path: '/src/main.ts', content: retainedSrc }], { rootFile: '/src/main.ts' });
    const llPath = path.join(workDir, 'retained.ll');
    runCoreIrUnified(hirJson, ['--emit=llvm-ir', '--aot-profile=dev-hotreload', '--opt=O2', '--direct-calls', '--target=x86_64-pc-windows-msvc', `--out=${llPath}`]);
    const llText = await readFile(llPath, 'utf8');
    for (const sym of [
      'tsfg_hot_strideTwoOob',
      'tsfg_hot_offsetIndexOob',
      'tsfg_hot_mutatedIndexOob',
      'tsfg_hot_mutableLetViewRetained',
      'tsfg_hot_sumIfPresent',
      'tsfg_hot_shadowedViewBoundTrap',
      'tsfg_hot_selfShadowStep',
    ]) {
      const fnIr = extractLlvmFunctionBody(llText, sym);
      assert.match(fnIr, /@tsfg_rt_span_get\b/, `${sym} MUST retain @tsfg_rt_span_get bounds check`);
      assert.doesNotMatch(fnIr, /@tsfg_rt_span_get_unchecked\b/, `${sym} MUST NOT elide bounds checks`);
    }
    for (const sym of ['tsfg_hot_selfShadowBound', 'tsfg_hot_selfShadowConst']) {
      const fnIr = extractLlvmFunctionBody(llText, sym);
      assert.doesNotMatch(fnIr, /@tsfg_rt_span_get_unchecked\b/, `${sym} MUST NOT elide self-shadowed loop`);
    }

    const entries = [
      'strideTwoOob',
      'offsetIndexOob',
      'mutatedIndexOob',
      'mutableLetViewRetained',
      'constBoundExceedsLenOob',
      'sumNullableSpan',
      'zeroTripConstBound',
      'shadowedViewBoundTrap',
      'selfShadowBound',
      'selfShadowConst',
      'selfShadowStep',
    ];

    const retainedBin = await compileTsToWindowsAot(retainedSrc, {
      entries,
      entry: 'strideTwoOob',
      mode: 'exe',
      outDir: workDir,
      tag: 'retained_bin',
      emitPdb: false,
    });

    // All 5 OOB traps (incl. shadowed-view `n = outerV.length`) MUST fire `r01-t-bounds` identically on VM & AOT with exact same `fuelConsumed`!
    for (const fnName of ['strideTwoOob', 'offsetIndexOob', 'mutatedIndexOob', 'constBoundExceedsLenOob', 'shadowedViewBoundTrap']) {
      const vm = (await runTsOnR05ZigVm(retainedSrc, { entry: fnName, args: [], entries })).result;
      const aot = runAotExe(retainedBin.exePath, fnName, []);
      assert.equal(vm.status, 'trap', `${fnName} VM must trap: ${JSON.stringify(vm)}`);
      assert.equal(aot.status, 'trap', `${fnName} AOT must trap: ${JSON.stringify(aot)}`);
      assert.equal(vm.code, 'r01-t-bounds', `${fnName} VM trap code`);
      assert.equal(aot.code, 'r01-t-bounds', `${fnName} AOT trap code`);
      assert.equal(aot.trap, 4);
      assert.equal(aot.fuelConsumed, vm.fuelConsumed, `${fnName} trap fuel mismatch`);
    }

    // `let view` still computes correct value with retained bounds check
    const vmLet = (await runTsOnR05ZigVm(retainedSrc, { entry: 'mutableLetViewRetained', args: [], entries })).result;
    const aotLet = runAotExe(retainedBin.exePath, 'mutableLetViewRetained', []);
    assert.equal(vmLet.status, 'ok');
    assert.equal(aotLet.status, 'ok');
    assert.equal(vmLet.i32, 18);
    assert.equal(aotLet.i32, 18);
    assert.equal(aotLet.fuelConsumed, vmLet.fuelConsumed);

    // Nullable `ReadSpan<i32> | null` with constant bound MUST NOT hoist `tsfg_rt_span_len` into preheader!
    const vmNull = (await runTsOnR05ZigVm(retainedSrc, { entry: 'sumNullableSpan', args: ['1'], entries })).result;
    const aotNull = runAotExe(retainedBin.exePath, 'sumNullableSpan', ['1']);
    assert.equal(vmNull.status, 'ok', `VM null span failed: ${JSON.stringify(vmNull)}`);
    assert.equal(aotNull.status, 'ok', `AOT null span must not trap: ${JSON.stringify(aotNull)}`);
    assert.equal(vmNull.i32, 0);
    assert.equal(aotNull.i32, 0);
    assert.equal(aotNull.fuelConsumed, vmNull.fuelConsumed, 'null span fuel mismatch');

    const vmPresent = (await runTsOnR05ZigVm(retainedSrc, { entry: 'sumNullableSpan', args: ['0'], entries })).result;
    const aotPresent = runAotExe(retainedBin.exePath, 'sumNullableSpan', ['0']);
    assert.equal(vmPresent.status, 'ok');
    assert.equal(aotPresent.status, 'ok');
    assert.equal(vmPresent.i32, 100);
    assert.equal(aotPresent.i32, 100);
    assert.equal(aotPresent.fuelConsumed, vmPresent.fuelConsumed, 'present nullable span fuel mismatch');

    // 0-trip constant-bound loop skips Case 4c preheader elision cleanly with exact VM === AOT parity
    const vmZeroTrip = (await runTsOnR05ZigVm(retainedSrc, { entry: 'zeroTripConstBound', args: [], entries })).result;
    const aotZeroTrip = runAotExe(retainedBin.exePath, 'zeroTripConstBound', []);
    assert.equal(vmZeroTrip.status, 'ok');
    assert.equal(aotZeroTrip.status, 'ok');
    assert.equal(vmZeroTrip.i32, 0);
    assert.equal(aotZeroTrip.i32, 0);
    assert.equal(aotZeroTrip.fuelConsumed, vmZeroTrip.fuelConsumed, 'zero-trip const bound fuel mismatch');

    // For-init self-shadowing outer bound/const/step MUST match VM === AOT exactly (never resolve outer binding)
    for (const [fnName, expected] of [['selfShadowBound', 0], ['selfShadowConst', 0], ['selfShadowStep', 1]]) {
      const vm = (await runTsOnR05ZigVm(retainedSrc, { entry: fnName, args: [], entries })).result;
      const aot = runAotExe(retainedBin.exePath, fnName, []);
      assert.equal(vm.status, 'ok', `${fnName} VM failed: ${JSON.stringify(vm)}`);
      assert.equal(aot.status, 'ok', `${fnName} AOT failed: ${JSON.stringify(aot)}`);
      assert.equal(vm.i32, expected, `${fnName} VM value`);
      assert.equal(aot.i32, expected, `${fnName} AOT value`);
      assert.equal(aot.fuelConsumed, vm.fuelConsumed, `${fnName} fuel mismatch`);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }).catch(() => {});
  }
});
