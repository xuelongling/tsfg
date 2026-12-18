// SPDX-License-Identifier: MIT
// Multi-Type AOT C-ABI DLL Verification & `tsfgc aot --target linux-x86_64-gnu` CLI Suite:
//   1. Compiles a real TypeScript module exporting `f64`, `i32`, `bool`, and `string` functions
//      to a native Windows x64 `.dll`, loads it via a real compiled Zig native host binary
//      (`LoadLibraryW` + `GetProcAddress`), and invokes all typed C-ABI & generic `TypedVal` exports.
//   2. Verifies `tsfgc aot --target linux-x86_64-gnu --mode exe|so` produces real ELF64 binaries.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';
import { inspectElf64Binary } from '../../eng/build-linux-sdk.mjs';

test('R07 AOT Multi-Type C-ABI DLL: native host invokes exported f64, i32, bool, string & generic TypedVal functions', async () => {
  const workDir = path.join(resolveTempDir('r07-multitype-cabi'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const tsSource = `
export function addF64(a: f64, b: f64): f64 {
  return a + b;
}
export function mulI32(a: i32, b: i32): i32 {
  return a * b;
}
export function isPositive(x: f64): bool {
  return x > 0;
}
export function shout(s: string): string {
  return s + "!";
}
`;
    const dll = await compileTsToWindowsAot(tsSource, {
      entries: ['addF64', 'mulI32', 'isPositive', 'shout'],
      mode: 'dll',
      profile: 'release',
      emitPdb: false,
      outDir: workDir,
      tag: 'multitype',
    });
    assert.ok(existsSync(dll.dllPath), 'missing compiled DLL');

    const hostZigPath = path.join(workDir, 'host.zig');
    const hostExePath = path.join(workDir, 'host.exe');
    const hostZig = `
const std = @import("std");
extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) c_int;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const wpath = try std.unicode.utf8ToUtf16LeAllocZ(allocator, args[1]);
    defer allocator.free(wpath);
    const lib = LoadLibraryW(wpath) orelse return error.LoadFailed;
    defer _ = FreeLibrary(lib);

    const create: *const fn () callconv(.c) ?*anyopaque = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_create").?));
    const destroy: *const fn (*anyopaque) callconv(.c) void = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_destroy").?));
    const trapFn: *const fn (*const anyopaque) callconv(.c) u32 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_trap").?));
    const addF64: *const fn (*anyopaque, f64, f64) callconv(.c) f64 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_call_addF64").?));
    const mulI32: *const fn (*anyopaque, i32, i32) callconv(.c) i32 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_call_mulI32").?));
    const isPos: *const fn (*anyopaque, f64) callconv(.c) u8 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_call_isPositive").?));
    const shout: *const fn (*anyopaque, u64) callconv(.c) u64 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_call_shout").?));
    const strFrom: *const fn (*anyopaque, [*]const u8, u32) callconv(.c) u64 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_str_from_utf8").?));
    const strFromU16: *const fn (*anyopaque, [*]const u16, u32) callconv(.c) u64 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_str_from_u16").?));
    const strTo: *const fn (*anyopaque, u64, ?[*]u8, u32) callconv(.c) i32 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_str_to_utf8").?));
    const strToLossy: *const fn (*anyopaque, u64, ?[*]u8, u32) callconv(.c) i32 = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_aot_str_to_utf8_lossy").?));
    const valAdd: *const fn (*anyopaque, *u16, *u64, u32, [*]const u16, [*]const u64) callconv(.c) void = @ptrCast(@alignCast(GetProcAddress(lib, "tsfg_val_addF64").?));

    const e = create() orelse return error.CreateFailed;
    defer destroy(e);

    const f_res = addF64(e, 12.5, 29.5);
    const i_res = mulI32(e, 6, 7);
    const b_pos = isPos(e, 7.0);
    const b_neg = isPos(e, -3.0);
    const sh_in = strFrom(e, "ok", 2);
    const sh_out = shout(e, sh_in);
    var buf: [64]u8 = undefined;
    const slen = strTo(e, sh_out, &buf, 64);

    // ADR-0019 strict UTF-8 multi-byte Unicode roundtrip + invalid UTF-8 + cap=0 size query + small buffer + lone surrogate
    const uni_src = "\\xE4\\xBD\\xA0\\xE5\\xA5\\xBD\\xF0\\x9F\\x9A\\x80"; // "你好🚀" (10 UTF-8 bytes)
    const uni_in = strFrom(e, uni_src.ptr, uni_src.len);
    const uni_out = shout(e, uni_in);
    const uni_size_q = strTo(e, uni_out, null, 0);
    const uni_small = strTo(e, uni_out, &buf, 2);
    var uni_buf: [64]u8 = undefined;
    const uni_len = strTo(e, uni_out, &uni_buf, 64);
    const bad_utf8 = [_]u8{ 0xFF, 0xFE };
    const bad_h = strFrom(e, &bad_utf8, 2);
    const bad_h_to_utf8 = strTo(e, bad_h, &buf, 64);
    const trap_after_bad_h = trapFn(e);
    const lone_u16 = [_]u16{ 0xD800 };
    const lone_h = strFromU16(e, &lone_u16, 1);
    const lone_strict = strTo(e, lone_h, &buf, 64);
    var lossy_buf: [16]u8 = undefined;
    const lone_lossy = strToLossy(e, lone_h, &lossy_buf, 16);
    const lossy_is_fffd: u8 = if (lone_lossy == 3 and lossy_buf[0] == 0xEF and lossy_buf[1] == 0xBF and lossy_buf[2] == 0xBD) 1 else 0;

    var ot: u16 = 0;
    var op: u64 = 0;
    const tags = [_]u16{ 4, 4 };
    const pays = [_]u64{ @bitCast(@as(f64, 19.25)), @bitCast(@as(f64, 22.75)) };
    valAdd(e, &ot, &op, 2, &tags, &pays);
    const v_res: f64 = @bitCast(op);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\\"f64\\":{d:.2},\\"i32\\":{d},\\"pos\\":{d},\\"neg\\":{d},\\"str\\":\\"{s}\\",\\"valTag\\":{d},\\"valF64\\":{d:.2},\\"uniQ\\":{d},\\"uniSmall\\":{d},\\"uniLen\\":{d},\\"uniStr\\":\\"{s}\\",\\"badH\\":{d},\\"badHTo\\":{d},\\"trapAfterBadH\\":{d},\\"loneStrict\\":{d},\\"lossyFffd\\":{d}}}\\n",
        .{ f_res, i_res, b_pos, b_neg, buf[0..@intCast(slen)], ot, v_res, uni_size_q, uni_small, uni_len, uni_buf[0..@intCast(uni_len)], bad_h, bad_h_to_utf8, trap_after_bad_h, lone_strict, lossy_is_fffd },
    );
    var wb: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &wb);
    try w.interface.writeAll(out.items);
    try w.interface.flush();
}
`;
    await writeFile(hostZigPath, hostZig, 'utf8');
    const zigExe = resolveZigExe();
    const buildHost = spawnSync(
      zigExe,
      ['build-exe', hostZigPath, '-target', 'x86_64-windows-msvc', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fno-lto', `-femit-bin=${hostExePath}`],
      { windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: resolveZigCacheEnv() },
    );
    assert.equal(buildHost.status, 0, buildHost.stderr.toString('utf8'));

    const runHost = spawnSync(hostExePath, [dll.dllPath], { windowsHide: true, encoding: 'utf8' });
    assert.equal(runHost.status, 0, runHost.stderr);
    const payload = JSON.parse(runHost.stdout.trim());
    assert.equal(payload.f64, 42);
    assert.equal(payload.i32, 42);
    assert.equal(payload.pos, 1);
    assert.equal(payload.neg, 0);
    assert.equal(payload.str, 'ok!');
    assert.equal(payload.valTag, 4);
    assert.equal(payload.valF64, 42);
    assert.equal(payload.uniQ, 11);
    assert.equal(payload.uniSmall, -2);
    assert.equal(payload.uniLen, 11);
    assert.equal(payload.uniStr, '你好🚀!');
    assert.equal(payload.badH, 0);
    assert.equal(payload.badHTo, -1);
    assert.equal(payload.trapAfterBadH, 0);
    assert.equal(payload.loneStrict, -1);
    assert.equal(payload.lossyFffd, 1);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 8, retryDelay: 150 });
  }
});

test('R07 CLI `tsfgc aot --target linux-x86_64-gnu` compiles ELF64 executable & .so shared library', async () => {
  const workDir = path.join(resolveTempDir('r07-cli-linux-aot'), `cli_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const tsFile = path.join(workDir, 'app.ts');
    await writeFile(tsFile, 'export function main(): i32 { return 42; }\nexport function add(a: f64, b: f64): f64 { return a + b; }\n', 'utf8');

    const tsfgc = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
    const exeOut = path.join(workDir, 'app_linux');
    const rExe = spawnSync(process.execPath, [tsfgc, 'aot', tsFile, '--target', 'linux-x86_64-gnu', '--mode', 'exe', '--out', exeOut], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
    });
    assert.equal(rExe.status, 0, rExe.stderr);
    const exeJson = JSON.parse(rExe.stdout.trim());
    assert.equal(exeJson.target, 'linux-x86_64-gnu');
    const exeAudit = await inspectElf64Binary(exeOut);
    assert.equal(exeAudit.ok, true);

    const soOut = path.join(workDir, 'libapp_linux.so');
    const rSo = spawnSync(process.execPath, [tsfgc, 'aot', tsFile, '--target', 'linux-x86_64-gnu', '--mode', 'so', '--entries', 'main,add', '--out', soOut], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
    });
    assert.equal(rSo.status, 0, rSo.stderr);
    const soAudit = await inspectElf64Binary(soOut);
    assert.equal(soAudit.ok, true);
    assert.equal(soAudit.eType, 3);
  } finally {
    await rm(workDir, { recursive: true, force: true, maxRetries: 8, retryDelay: 150 });
  }
});
