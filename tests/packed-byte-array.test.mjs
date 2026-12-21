// SPDX-License-Identifier: MIT
// End-to-End Verification Suite for P3 2.2: Compact Packed `Array<u8>` Storage,
// True Zero-Copy `tsfg_rt_byte_array_data`, `ByteWriter` Fast-Path, and >=10x Memory Reduction (VM === AOT).
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLldLinkExe,
  resolveLockedClosureDir,
  resolveRuntimeLib,
  resolveWindowsSdkPaths,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';

function resolveLinuxBinDir() {
  const candidates = [
    process.env.TSFG_LINUX_BUILD_DIR,
    path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64'),
    path.join(REPO_ROOT, 'bin'),
  ].filter(Boolean);
  for (const dir of candidates) {
    if (existsSync(path.join(dir, 'tsfgc')) && existsSync(path.join(dir, 'libtsfg_runtime.a'))) {
      return dir;
    }
  }
  return null;
}

function resolveWindowsToolchain() {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const sdkBin = process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null;
  const tsfgcCandidates = [
    process.env.TSFGC_EXE,
    process.env.TSFG_TEST_BIN_DIR ? path.join(process.env.TSFG_TEST_BIN_DIR, 'tsfgc.exe') : null,
    sdkBin ? path.join(sdkBin, 'tsfgc.exe') : null,
    path.join(buildRoot, 'tsfgc', 'tsfgc.exe'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', 'tsfgc.exe'),
  ].filter(Boolean);
  const tsfgc = tsfgcCandidates.find((p) => existsSync(p)) ?? null;
  const rtCandidates = [
    process.env.TSFG_RUNTIME_LIB,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'lib', 'tsfg_runtime.lib') : null,
    path.join(buildRoot, 'runtime', 'tsfg_runtime.lib'),
    resolveRuntimeLib(),
    path.join(REPO_ROOT, 'runtime', 'zig-out', 'lib', 'tsfg_runtime.lib'),
  ].filter(Boolean);
  const runtimeLib = rtCandidates.find((p) => existsSync(p)) ?? null;
  const coreDllCandidates = [
    process.env.TSFG_CORE_IR_DLL,
    process.env.TSFG_CORE_IR_LIB,
    sdkBin ? path.join(sdkBin, 'tsfg_core_ir.dll') : null,
    path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean);
  const coreDll = coreDllCandidates.find((p) => existsSync(p)) ?? null;
  const feExe = (sdkBin && existsSync(path.join(sdkBin, 'tsfg-frontend.exe')))
    ? path.join(sdkBin, 'tsfg-frontend.exe')
    : resolveFrontendExe();
  const coreExe = resolveCoreIrExe();
  const zigExe = resolveZigExe();
  const lldExe = resolveLldLinkExe();
  const closureDir = resolveLockedClosureDir();
  const env = {
    ...process.env,
    TSFG_BUILD_ROOT: buildRoot,
    ...(feExe && existsSync(feExe) ? { TSFG_FRONTEND_EXE: feExe } : {}),
    ...(coreDll ? { TSFG_CORE_IR_DLL: coreDll, TSFG_CORE_IR_LIB: coreDll } : {}),
    ...(coreExe && existsSync(coreExe) ? { TSFG_CORE_IR_EXE: coreExe } : {}),
    ...(runtimeLib ? { TSFG_RUNTIME_LIB: runtimeLib } : {}),
    ...(zigExe && existsSync(zigExe) ? { TSFG_LOCKED_ZIG: zigExe } : {}),
    ...(lldExe && existsSync(lldExe) ? { TSFG_LLD_LINK: lldExe, TSFG_LOCKED_LLVM: path.dirname(lldExe) } : {}),
    ...(closureDir ? { TSFG_CACHE_DIR: path.resolve(closureDir, '..', '..', '..') } : {}),
  };
  return { tsfgc, runtimeLib, env };
}

const SCRIPT_TS = `// Packed Array<u8> E2E test script
declare function host_flush_bytes(buf: u8[], len: u32): u32;
declare function host_verify_raw_packed(buf: u8[]): u32;

export function __test_build_and_flush(tag: u32, text: string): u32 {
  let buf: u8[] = [0, 0, 0, 0, 0, 0, 0, 0];
  buf = buf.concat(buf);
  buf = buf.concat(buf);
  buf = buf.concat(buf); // 64 bytes packed u8[]
  let strBytes: u32 = 0;
  let written: u32 = 0;
  {
    const sp = mutSpan(buf, 0, buf.length);
    const bw = byteWriter(sp);
    bw.writeU16LE(0xBEEF);
    bw.writeU32LE(tag);
    strBytes = bw.writeUtf8(text);
    bw.writeU8(0xAA);
    written = bw.offset;
  }
  return host_flush_bytes(buf, written) + strBytes;
}

export function __test_slice_filter_splice(): u32 {
  let src: u8[] = [10, 20, 30, 40, 50, 60];
  src.push(70);
  const popped: u8 = src.pop() ?? 0;
  const sliced: u8[] = src.slice(1, 5); // [20, 30, 40, 50]
  const filtered: u8[] = sliced.filter((v: u8): bool => v >= 30); // [30, 40, 50]
  const removed: u8[] = src.splice(2, 2, 99); // removed=[30, 40], src=[10, 20, 99, 50, 60]
  const c1: u32 = host_flush_bytes(sliced, sliced.length);
  const c2: u32 = host_flush_bytes(filtered, filtered.length);
  const c3: u32 = host_flush_bytes(removed, removed.length);
  return c1 ^ c2 ^ c3 ^ toU32(popped);
}

export function __test_alloc_1mb(): u32 {
  let buf: u8[] = [
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
  ];
  // 16 * 2^16 = 1,048,576 bytes (1 MiB)
  for (let i: i32 = 0; i < 16; i += 1) {
    buf = buf.concat(buf);
  }
  buf[0] = 0x5A;
  buf[1048575] = 0xA5;
  const csum: u32 = host_flush_bytes(buf, buf.length);
  const vlen1: u32 = host_verify_raw_packed(buf);
  const csum2: u32 = host_flush_bytes(buf, buf.length);
  const vlen2: u32 = host_verify_raw_packed(buf);
  return csum ^ csum2 ^ vlen1 ^ vlen2;
}
`;

const HOST_CPP = `#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

#include "packed_bindings.hpp"

struct PackedHost {
    TsfgEngineHandle eng = nullptr;
    uint32_t zero_copy_calls = 0;
    uint32_t last_len = 0;
    uint32_t last_backing_len = 0;
    uint8_t last_first = 0;
    uint8_t last_last = 0;
    const uint8_t* last_ptr = nullptr;
    const uint8_t* expected_direct_ptr = nullptr;
    std::string last_utf8;

    uint32_t host_flush_bytes(packed::test::ByteSlice buf, uint32_t len) {
        if (!buf.data) {
            std::fprintf(stderr, "FAIL: ByteSlice.data is nullptr\\n");
            std::exit(10);
        }
        if (buf.len < len) {
            std::fprintf(stderr, "FAIL: buf.len=%u < len=%u\\n", buf.len, len);
            std::exit(11);
        }
        // Verify stack_buf was NOT used (for small buffers <=4096, ByteArrayArg stack_buf lives on caller stack)
        volatile uint8_t stack_probe = 0;
        const uintptr_t sp_addr = reinterpret_cast<uintptr_t>(&stack_probe);
        const uintptr_t data_addr = reinterpret_cast<uintptr_t>(buf.data);
        const uintptr_t dist = (sp_addr > data_addr) ? (sp_addr - data_addr) : (data_addr - sp_addr);
        if (dist < 65536u) {
            std::fprintf(stderr, "FAIL: ByteSlice pointed into stack_buf (fallback copy instead of zero-copy!)\\n");
            std::exit(12);
        }
        zero_copy_calls += 1;
        last_len = len;
        last_backing_len = buf.len;
        last_ptr = buf.data;
        if (len > 0) {
            last_first = buf.data[0];
            last_last = buf.data[len - 1];
        }
        uint32_t h = 2166136261u;
        for (uint32_t i = 0; i < len; ++i) {
            h ^= buf.data[i];
            h *= 16777619u;
        }
        if (len >= 7 && buf.data[0] == 0xEF && buf.data[1] == 0xBE && buf.data[len - 1] == 0xAA) {
            last_utf8.assign(reinterpret_cast<const char*>(buf.data + 6), len - 7);
        }
        return h;
    }

    uint32_t host_verify_raw_packed(packed::test::ByteSlice /*buf*/) { return 0u; }
};

static int32_t raw_verify_packed_cb(
    TsfgEngineHandle eng,
    void* /*env*/,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
) {
    if (argc < 1 || args[0].tag != TSFG_TAG_ARRAY) {
        std::fprintf(stderr, "FAIL: raw_verify_packed expected TSFG_TAG_ARRAY\\n");
        std::exit(20);
    }
    uint64_t gc_before = tsfg_rt_gc_alloc_count(eng);
    uint32_t dlen = 0;
    const uint8_t* ptr = tsfg_rt_byte_array_data(tsfg_val_as_ptr(args[0]), &dlen);
    uint64_t gc_after = tsfg_rt_gc_alloc_count(eng);
    if (!ptr || dlen != 1048576u || ptr[0] != 0x5Au || ptr[1048575] != 0xA5u) {
        std::fprintf(stderr, "FAIL: raw tsfg_rt_byte_array_data failed ptr=%p dlen=%u\\n",
                     static_cast<const void*>(ptr), dlen);
        std::exit(21);
    }
    if (gc_after != gc_before) {
        std::fprintf(stderr, "FAIL: tsfg_rt_byte_array_data allocated GC objects\\n");
        std::exit(22);
    }
    auto* host = static_cast<PackedHost*>(tsfg_engine_get_user_data(eng));
    if (host) {
        if (host->expected_direct_ptr != nullptr && host->last_ptr != ptr) {
            std::fprintf(stderr, "FAIL: ByteSlice ptr (%p) != direct tsfg_rt_byte_array_data ptr (%p)\\n",
                         static_cast<const void*>(host->last_ptr), static_cast<const void*>(ptr));
            std::exit(23);
        }
        host->expected_direct_ptr = ptr;
    }
    if (out_val) *out_val = tsfg_val_u32(dlen);
    return 0;
}

static std::vector<uint8_t> read_file_bytes(const char* path) {
    FILE* f = std::fopen(path, "rb");
    if (!f) return {};
    std::fseek(f, 0, SEEK_END);
    long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> out(sz > 0 ? static_cast<size_t>(sz) : 0u);
    if (!out.empty()) {
        if (std::fread(out.data(), 1, out.size(), f) != out.size()) out.clear();
    }
    std::fclose(f);
    return out;
}

static uint32_t run_mode(const char* label, const char* mod_path, bool is_aot, size_t* out_heap_bytes) {
    TsfgEngineHandle eng = tsfg_engine_create(32u * 1024u * 1024u, 256u * 1024u, 1u);
    if (!eng) {
        std::fprintf(stderr, "[%s] engine create failed\\n", label);
        std::exit(1);
    }
    PackedHost host{};
    host.eng = eng;
    tsfg_engine_set_user_data(eng, &host);
    if (!packed::test::PackedHostBindings<PackedHost>::registerAll(eng)) {
        std::fprintf(stderr, "[%s] host bind failed\\n", label);
        std::exit(2);
    }
    if (tsfg_rt_register_host_fn(eng, "host_verify_raw_packed", &raw_verify_packed_cb) != 0) {
        std::fprintf(stderr, "[%s] raw host bind failed\\n", label);
        std::exit(2);
    }

    TsfgModuleHandle mod = nullptr;
    if (is_aot) {
        mod = tsfg_engine_load_hot_library_ex(eng, mod_path, TSFG_LOAD_AUTO_INIT);
    } else {
        auto bytes = read_file_bytes(mod_path);
        if (!bytes.empty()) {
            mod = tsfg_engine_load_module_ex(eng, bytes.data(), bytes.size(), TSFG_LOAD_AUTO_INIT);
        }
    }
    if (!mod) {
        std::fprintf(stderr, "[%s] load module failed: %s\\n", label, mod_path);
        std::exit(3);
    }

    packed::test::PackedExports exp{};
    if (!exp.bindAll(eng, mod)) {
        std::fprintf(stderr, "[%s] bindAll failed\\n", label);
        std::exit(3);
    }

    uint32_t r1 = exp.__test_build_and_flush(0x12345678u, "Dong🚀OK");
    if (exp.last_status != 0) {
        std::fprintf(stderr, "[%s] build_and_flush failed status=%d trap=%d\\n",
                     label, exp.last_status, tsfg_rt_get_trap(eng));
        std::exit(4);
    }
    if (host.last_utf8 != "Dong🚀OK") {
        std::fprintf(stderr, "[%s] utf8 mismatch: got '%s'\\n", label, host.last_utf8.c_str());
        std::exit(5);
    }

    uint32_t r2 = exp.__test_slice_filter_splice();
    if (exp.last_status != 0) {
        std::fprintf(stderr, "[%s] slice_filter_splice failed status=%d trap=%d\\n",
                     label, exp.last_status, tsfg_rt_get_trap(eng));
        std::exit(6);
    }

    tsfg_engine_set_call_budget(eng, 50000000ULL, 64u);
    uint32_t r3 = exp.__test_alloc_1mb();
    if (exp.last_status != 0) {
        TsfgTrapInfo ti{};
        tsfg_engine_get_last_trap_info(eng, &ti);
        std::fprintf(stderr, "[%s] alloc_1mb failed status=%d trap=%d ti_trap=%d fn=%s line=%u col=%u\\n",
                     label, exp.last_status, tsfg_rt_get_trap(eng), ti.trap_code,
                     ti.function_name ? ti.function_name : "?", ti.line, ti.column);
        std::exit(7);
    }
    if (host.last_len != 1048576u || host.last_first != 0x5Au || host.last_last != 0xA5u) {
        std::fprintf(stderr, "[%s] 1mb check failed len=%u first=0x%02X last=0x%02X\\n",
                     label, host.last_len, host.last_first, host.last_last);
        std::exit(8);
    }
    if (host.zero_copy_calls != 6u) {
        std::fprintf(stderr, "[%s] expected 6 zero-copy calls, got %u\\n", label, host.zero_copy_calls);
        std::exit(9);
    }

    TsfgEngineStats stats{};
    if (!tsfg_engine_get_stats(eng, &stats)) {
        std::fprintf(stderr, "[%s] get_stats failed\\n", label);
        std::exit(13);
    }
    *out_heap_bytes = stats.gc_heap_bytes;
    if (stats.gc_heap_bytes > 4u * 1024u * 1024u) {
        std::fprintf(stderr, "[%s] 1 MiB packed Array<u8> heap too large: %zu bytes\\n",
                     label, stats.gc_heap_bytes);
        std::exit(14);
    }

    tsfg_engine_unload_module(eng, mod);
    tsfg_engine_destroy(eng);
    return r1 ^ r2 ^ r3;
}

int main(int argc, char** argv) {
    if (argc < 3) return 99;
    size_t vm_heap = 0;
    size_t aot_heap = 0;
    uint32_t vm_hash = run_mode("VM", argv[1], false, &vm_heap);
    uint32_t aot_hash = run_mode("AOT", argv[2], true, &aot_heap);
    if (vm_hash != aot_hash) {
        std::fprintf(stderr, "VM/AOT hash mismatch: vm=0x%08X aot=0x%08X\\n", vm_hash, aot_hash);
        return 15;
    }
    std::printf("PACKED_U8_OK hash=0x%08X vm_heap=%zu aot_heap=%zu\\n", vm_hash, vm_heap, aot_heap);
    return 0;
}
`;

test('P3 2.2: packed Array<u8> zero-copy host flush, ByteWriter fast-path, and 1 MiB heap footprint (VM === AOT)', async () => {
  if (process.platform !== 'linux' && !IS_WIN) return;
  let tsfgc;
  let runtimeLib;
  let env;
  if (IS_WIN) {
    const win = resolveWindowsToolchain();
    assert.ok(win.tsfgc, 'Windows tsfgc.exe not found');
    assert.ok(win.runtimeLib, 'Windows tsfg_runtime.lib not found');
    tsfgc = win.tsfgc;
    runtimeLib = win.runtimeLib;
    env = win.env;
  } else {
    const binDir = resolveLinuxBinDir();
    assert.ok(binDir, 'Linux build dir with tsfgc and libtsfg_runtime.a not found');
    env = {
      ...process.env,
      TSFG_FRONTEND_EXE: path.join(binDir, 'tsfg-frontend'),
      TSFG_CORE_IR_LIB: path.join(binDir, 'libtsfg_core_ir.so'),
      TSFG_CORE_IR_EXE: path.join(binDir, 'tsfg-core-ir'),
      TSFG_RUNTIME_LIB: path.join(binDir, 'libtsfg_runtime.a'),
      LD_LIBRARY_PATH: `${binDir}:${process.env.LD_LIBRARY_PATH ?? ''}`,
    };
    tsfgc = path.join(binDir, 'tsfgc');
    runtimeLib = path.join(binDir, 'libtsfg_runtime.a');
  }

  const tmp = await mkdtemp(path.join(os.tmpdir(), 'tsfg-packed-u8-'));
  try {
    const scriptPath = path.join(tmp, 'packed_script.ts');
    const hdrPath = path.join(tmp, 'packed_bindings.hpp');
    const tbcPath = path.join(tmp, 'packed_script.tbc');
    const aotPath = path.join(tmp, IS_WIN ? 'packed_script.dll' : 'packed_script.so');
    const emitArg = IS_WIN ? 'tbc,hot-dll' : 'tbc,hot-so';
    const cppPath = path.join(tmp, 'host_main.cpp');
    const binPath = path.join(tmp, `host_main${EXE_EXT}`);

    await writeFile(scriptPath, SCRIPT_TS, 'utf8');
    await writeFile(cppPath, HOST_CPP, 'utf8');

    const bg = spawnSync(
      tsfgc,
      [
        'bindgen',
        '--input', scriptPath,
        '--lang', 'cpp',
        '--namespace', 'packed::test',
        '--class', 'PackedHostBindings',
        '--exports',
        '--exports-class', 'PackedExports',
        '--exports-prefix', '__test_',
        '--output', hdrPath,
      ],
      { env, encoding: 'utf8', windowsHide: true },
    );
    assert.equal(bg.status, 0, `bindgen failed:\n${bg.stdout}\n${bg.stderr}`);

    const buildRes = spawnSync(
      tsfgc,
      ['aot', scriptPath, '--emit', emitArg, '--out', aotPath],
      { env, encoding: 'utf8', windowsHide: true },
    );
    assert.equal(buildRes.status, 0, `tsfgc build failed:\n${buildRes.stdout}\n${buildRes.stderr}`);

    if (IS_WIN) {
      const clangCl = resolveClangClExe();
      const lldLink = resolveLldLinkExe();
      const winSdk = resolveWindowsSdkPaths();
      assert.ok(clangCl && lldLink && winSdk, 'Windows clang-cl/lld-link/SDK must resolve');
      const objPath = path.join(tmp, 'host_main.obj');
      const cc = spawnSync(
        clangCl,
        [
          '/nologo',
          '/c',
          '/std:c++20',
          '/utf-8',
          '/D_CRT_SECURE_NO_WARNINGS',
          '/EHsc',
          '/MD',
          '/O2',
          `/I${path.join(REPO_ROOT, 'include')}`,
          `/I${tmp}`,
          `/I${winSdk.msvcInclude}`,
          `/I${winSdk.ucrtInclude}`,
          `/I${winSdk.umInclude}`,
          `/I${winSdk.sharedInclude}`,
          `/Fo${objPath}`,
          cppPath,
        ],
        { env, encoding: 'utf8', windowsHide: true },
      );
      assert.equal(cc.status, 0, `clang-cl failed:\n${cc.stdout}\n${cc.stderr}`);
      const ld = spawnSync(
        lldLink,
        [
          '/nologo',
          `/OUT:${binPath}`,
          `/LIBPATH:${winSdk.msvcLib}`,
          `/LIBPATH:${winSdk.ucrtLib}`,
          `/LIBPATH:${winSdk.umLib}`,
          objPath,
          runtimeLib,
          'msvcrt.lib',
          'ucrt.lib',
          'vcruntime.lib',
          'legacy_stdio_definitions.lib',
          'kernel32.lib',
          'advapi32.lib',
          'ntdll.lib',
        ],
        { env, encoding: 'utf8', windowsHide: true },
      );
      assert.equal(ld.status, 0, `lld-link failed:\n${ld.stdout}\n${ld.stderr}`);
    } else {
      const cc = spawnSync(
        'g++',
        [
          '-std=c++20',
          '-Wall',
          '-Wextra',
          '-Werror',
          '-O2',
          `-I${path.join(REPO_ROOT, 'include')}`,
          `-I${tmp}`,
          cppPath,
          runtimeLib,
          '-ldl',
          '-lpthread',
          '-lm',
          '-o',
          binPath,
        ],
        { env, encoding: 'utf8' },
      );
      assert.equal(cc.status, 0, `g++ failed:\n${cc.stdout}\n${cc.stderr}`);
    }

    const run = spawnSync(binPath, [tbcPath, aotPath], { env, encoding: 'utf8', windowsHide: true });
    assert.equal(run.status, 0, `host_main failed:\n${run.stdout}\n${run.stderr}`);
    assert.match(run.stdout, /PACKED_U8_OK hash=0x[0-9A-F]{8} vm_heap=\d+ aot_heap=\d+/);
  } finally {
    try {
      await rm(tmp, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    } catch (err) {
      if (!err || (err.code !== 'EBUSY' && err.code !== 'EPERM' && err.code !== 'ENOTEMPTY')) throw err;
    }
  }
});
