// SPDX-License-Identifier: MIT
// Phase 6 S12 E2E Integration Test Suite:
//   1. `include/tsfg_runtime.h` C11/C++20 syntax & `cabi-01` `.tpak` symbol placement check
//   2. `tsfgc keygen` -> TS->.tbc compile -> `tsfgc pack-patch` -> `tsfgc verify-patch`:
//        - Ed25519 signature verification pass
//        - 1-byte tamper rejection (exit code != 0)
//        - Anti-downgrade `--min-epoch` rejection
//        - W^X iOS/console `--native` hard rejection
//   3. Real C host binary linked against `libtsfg_runtime` exercising:
//        - `tsfg_engine_set_tpak_public_key`, `tsfg_engine_set_tpak_base_hash`
//        - `tsfg_engine_bind_patch_redirect_table` + `PatchRedirectTable` live VM redirect
//        - `tsfg_engine_mount_tpak` (v1 -> tamper reject -> downgrade reject -> v2)
//        - `tsfg_engine_rollback_tpak` (v2 -> v1 -> unpatched C native base -> ERR_NO_ROLLBACK)
//        - `tsfg_engine_get_tpak_status` counters & cold-mount ECS guard (`ERR_NOT_COLD_MOUNT`)
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveCoreIrExe, resolveFrontendExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const IS_WIN = process.platform === 'win32';
const EXE_EXT = IS_WIN ? '.exe' : '';
const CORE_IR_LIB_NAME = IS_WIN ? 'tsfg_core_ir.dll' : 'libtsfg_core_ir.so';

function resolveExisting(candidates) {
  for (const c of candidates) {
    if (c && existsSync(c)) return c;
  }
  return null;
}

function resolveToolEnv() {
  const binCandidates = [
    process.env.TSFG_TEST_BIN_DIR,
    process.env.TSFG_SDK_ROOT ? path.join(process.env.TSFG_SDK_ROOT, 'bin') : null,
    process.env.TSFG_LINUX_BUILD_DIR,
    process.env.TSFG_BUILD_ROOT ? path.join(process.env.TSFG_BUILD_ROOT, IS_WIN ? 'runtime' : 'linux-x64') : null,
    !IS_WIN ? path.join(os.homedir(), '.local', 'tsfg-build', 'linux-x64') : null,
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'runtime', 'zig-out', 'bin'),
    path.join(REPO_ROOT, 'dist', IS_WIN ? 'windows-sdk' : 'linux-sdk', 'bin'),
  ].filter(Boolean);

  const tsfgcExe = resolveExisting([
    process.env.TSFGC_EXE,
    ...binCandidates.map((d) => path.join(d, `tsfgc${EXE_EXT}`)),
  ]);
  const frontendExe = resolveExisting([
    process.env.TSFG_FRONTEND_EXE,
    ...binCandidates.map((d) => path.join(d, `tsfg-frontend${EXE_EXT}`)),
    (() => { try { return resolveFrontendExe(); } catch { return null; } })(),
  ]);
  const coreIrExe = resolveExisting([
    process.env.TSFG_CORE_IR_EXE,
    ...binCandidates.map((d) => path.join(d, `tsfg-core-ir${EXE_EXT}`)),
    (() => { try { return resolveCoreIrExe(); } catch { return null; } })(),
  ]);
  const coreIrLib = resolveExisting([
    process.env.TSFG_CORE_IR_LIB,
    process.env.TSFG_CORE_IR_DLL,
    ...binCandidates.map((d) => path.join(d, CORE_IR_LIB_NAME)),
  ]);
  const runtimeLib = resolveExisting([
    process.env.TSFG_RUNTIME_LIB,
    ...binCandidates.map((d) => path.join(d, IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.so')),
    ...binCandidates.map((d) => path.join(d, '..', 'lib', IS_WIN ? 'tsfg_runtime.lib' : 'libtsfg_runtime.so')),
    ...binCandidates.map((d) => path.join(d, IS_WIN ? 'tsfg_runtime.dll.lib' : 'libtsfg_runtime.a')),
    ...binCandidates.map((d) => path.join(d, '..', 'lib', IS_WIN ? 'tsfg_runtime.dll.lib' : 'libtsfg_runtime.a')),
  ]);

  const env = { ...process.env };
  if (frontendExe) env.TSFG_FRONTEND_EXE = frontendExe;
  if (coreIrExe) env.TSFG_CORE_IR_EXE = coreIrExe;
  if (coreIrLib) env.TSFG_CORE_IR_LIB = coreIrLib;
  return { tsfgcExe, frontendExe, coreIrExe, coreIrLib, runtimeLib, env };
}

function runCmd(bin, args, env = process.env, cwd = REPO_ROOT) {
  const res = spawnSync(bin, args, { encoding: 'utf8', env, cwd });
  return {
    status: res.status ?? -1,
    stdout: res.stdout || '',
    stderr: res.stderr || '',
    error: res.error || null,
  };
}

test('S12 C-ABI header contract: all .tpak symbols declared before TsfgHostApi and valid C11/C++20', () => {
  const headerPath = path.join(REPO_ROOT, 'include', 'tsfg_runtime.h');
  const header = readFileSync(headerPath, 'utf8');
  const beforeHostApi = header.split('typedef struct TsfgHostApi')[0];
  const requiredFns = [
    'tsfg_engine_set_tpak_public_key',
    'tsfg_engine_set_tpak_base_hash',
    'tsfg_engine_bind_patch_redirect_table',
    'tsfg_engine_mount_tpak',
    'tsfg_engine_rollback_tpak',
    'tsfg_engine_get_tpak_status',
    'tsfg_engine_mount_patch_package',
    'tsfg_engine_rollback_patch_package',
  ];
  for (const fn of requiredFns) {
    assert.ok(beforeHostApi.includes(fn), `include/tsfg_runtime.h missing ${fn} before TsfgHostApi`);
  }
  for (const st of ['TsfgPatchRedirectEntry', 'TsfgTpakStatus', 'TSFG_TPAK_MAGIC', 'TSFG_TPAK_ERR_SIGNATURE']) {
    assert.ok(beforeHostApi.includes(st), `include/tsfg_runtime.h missing ${st}`);
  }

  if (!IS_WIN) {
    const cCheck = runCmd('gcc', ['-std=c11', '-Wall', '-Wextra', '-Werror', '-pedantic', '-fsyntax-only', '-x', 'c', headerPath]);
    if (!cCheck.error) {
      assert.equal(cCheck.status, 0, `gcc C11 syntax check failed: ${cCheck.stderr}`);
    }
    const cppCheck = runCmd('g++', ['-std=c++20', '-Wall', '-Wextra', '-Werror', '-fsyntax-only', '-x', 'c++', headerPath]);
    if (!cppCheck.error) {
      assert.equal(cppCheck.status, 0, `g++ C++20 syntax check failed: ${cppCheck.stderr}`);
    }
  }
});

test('S12 E2E CLI & C-host: keygen -> pack-patch -> verify-patch -> tamper/WX reject -> runtime mount & dual-slot rollback', async (t) => {
  const tools = resolveToolEnv();
  if (!tools.tsfgcExe || !tools.frontendExe || !tools.coreIrExe) {
    t.skip('tsfgc / tsfg-frontend / tsfg-core-ir binaries not staged in this environment');
    return;
  }

  const workDir = path.join(resolveTempDir(), `s12-tpak-e2e-${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  t.after(async () => {
    await rm(workDir, { recursive: true, force: true });
  });

  const privKey = path.join(workDir, 'release.key');
  const pubKey = path.join(workDir, 'release.pub');
  const tsV1 = path.join(workDir, 'patch_v1.ts');
  const tsV2 = path.join(workDir, 'patch_v2.ts');
  const tbcV1 = path.join(workDir, 'patch_v1.tbc');
  const tbcV2 = path.join(workDir, 'patch_v2.tbc');
  const tpakV1 = path.join(workDir, 'patch_v1.tpak');
  const tpakV2 = path.join(workDir, 'patch_v2.tpak');
  const tpakBad = path.join(workDir, 'patch_tampered.tpak');
  const fakeSo = path.join(workDir, 'fake_native.so');

  await writeFile(tsV1, 'export function calc(x: i32): i32 { return x + 100; }\n', 'utf8');
  await writeFile(tsV2, 'export function calc(x: i32): i32 { return x + 200; }\n', 'utf8');
  await writeFile(fakeSo, 'FAKE_NATIVE_ELF', 'utf8');

  // 1. Keygen
  const kg = runCmd(tools.tsfgcExe, ['keygen', '--out-priv', privKey, '--out-pub', pubKey, '--json'], tools.env, workDir);
  assert.equal(kg.status, 0, `tsfgc keygen failed: ${kg.stderr}\n${kg.stdout}`);
  const kgJson = JSON.parse(kg.stdout.trim());
  assert.equal(kgJson.ok, true);
  assert.equal(kgJson.publicKeyHex.length, 64);

  // 2. Compile v1 & v2 TS -> `.tbc`
  for (const [src, dst] of [[tsV1, tbcV1], [tsV2, tbcV2]]) {
    const comp = runCmd(tools.tsfgcExe, ['--ts', src, '--emit', 'r05-bytecode', '--out', dst], tools.env, workDir);
    assert.equal(comp.status, 0, `compile ${src} failed: ${comp.stderr}`);
    assert.ok(existsSync(dst), `missing compiled ${dst}`);
  }

  const baseHash = 'sha256:4242424242424242424242424242424242424242424242424242424242424242';

  // 3. W^X rejection: iOS MUST forbid `--native`
  const wxReject = runCmd(tools.tsfgcExe, [
    'pack-patch', tbcV1, '--signing-key', privKey, '--epoch', '1', '--base-hash', baseHash,
    '--platform', 'ios', '--native', fakeSo, '-o', path.join(workDir, 'wx_fail.tpak'),
  ], tools.env, workDir);
  assert.notEqual(wxReject.status, 0, 'pack-patch --platform ios --native MUST fail closed');

  // 4. Pack v1 (epoch 1) & v2 (epoch 2)
  const pk1 = runCmd(tools.tsfgcExe, [
    'pack-patch', tbcV1, '--signing-key', privKey, '--epoch', '1', '--base-hash', baseHash,
    '--platform', 'ios', '--slot-map', 'calc:0:0', '-o', tpakV1, '--json',
  ], tools.env, workDir);
  assert.equal(pk1.status, 0, `pack-patch v1 failed: ${pk1.stderr}`);
  const pk1Json = JSON.parse(pk1.stdout.trim());
  assert.equal(pk1Json.ok, true);
  assert.equal(pk1Json.patchEpoch, 1);
  assert.equal(pk1Json.entryCount, 1);

  const pk2 = runCmd(tools.tsfgcExe, [
    'pack-patch', tbcV2, '--signing-key', privKey, '--epoch', '2', '--base-hash', baseHash,
    '--platform', 'ios', '--slot-map', 'calc:0:0', '-o', tpakV2, '--json',
  ], tools.env, workDir);
  assert.equal(pk2.status, 0, `pack-patch v2 failed: ${pk2.stderr}`);

  // 5. Verify valid v1 & v2 + anti-downgrade check
  const vf1 = runCmd(tools.tsfgcExe, [
    'verify-patch', tpakV1, '--public-key', pubKey, '--base-hash', baseHash, '--min-epoch', '0', '--json',
  ], tools.env, workDir);
  assert.equal(vf1.status, 0, `verify-patch v1 failed: ${vf1.stderr}`);
  const vf1Json = JSON.parse(vf1.stdout.trim());
  assert.equal(vf1Json.ok, true);
  assert.equal(vf1Json.patchEpoch, 1);
  assert.equal(vf1Json.entries[0].fn, 'calc');

  const dgReject = runCmd(tools.tsfgcExe, [
    'verify-patch', tpakV1, '--public-key', pubKey, '--base-hash', baseHash, '--min-epoch', '1', '--json',
  ], tools.env, workDir);
  assert.notEqual(dgReject.status, 0, 'verify-patch MUST reject downgrade epoch <= min-epoch');

  // 6. 1-byte tamper rejection
  const tamperedBuf = Buffer.from(readFileSync(tpakV1));
  tamperedBuf[tamperedBuf.length - 8] ^= 0x01;
  writeFileSync(tpakBad, tamperedBuf);
  const vfBad = runCmd(tools.tsfgcExe, [
    'verify-patch', tpakBad, '--public-key', pubKey, '--base-hash', baseHash, '--json',
  ], tools.env, workDir);
  assert.notEqual(vfBad.status, 0, 'verify-patch MUST reject 1-byte tampered .tpak');

  // 7. Real C host binary exercising runtime cold-mount, PatchRedirectTable swap, tamper/downgrade, and dual-slot rollback
  if (IS_WIN || !tools.runtimeLib) return;
  const hostC = path.join(workDir, 'tpak_host.c');
  const hostBin = path.join(workDir, 'tpak_host');
  const cSource = `
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include "tsfg_runtime.h"

static uint8_t* read_all(const char* path, size_t* out_len) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t* buf = (uint8_t*)malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(buf); return NULL; }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static int parse_hex32(const char* hex, uint8_t out[32]) {
    for (int i = 0; i < 32; i++) {
        unsigned int b = 0;
        if (sscanf(hex + i * 2, "%2x", &b) != 1) return -1;
        out[i] = (uint8_t)b;
    }
    return 0;
}

static int32_t base_calc(TsfgEngineHandle eng, void* env, const TsfgVal* args, uint32_t argc, TsfgVal* out_val) {
    (void)eng; (void)env;
    int32_t x = (argc > 0 && args) ? (int32_t)(uint32_t)args[0].payload : 0;
    out_val->tag = 3; out_val->flags = 0; out_val->aux = 0;
    out_val->payload = (uint64_t)(uint32_t)(x + 10);
    return 0;
}

static int32_t call_slot(void* slot_fn, TsfgEngineHandle eng, int32_t x, int32_t* out_res) {
    TsfgHotNativeFn fp = (TsfgHotNativeFn)slot_fn;
    TsfgVal arg = { 3, 0, 0, (uint64_t)(uint32_t)x };
    TsfgVal res = { 0, 0, 0, 0 };
    int32_t rc = fp(eng, NULL, &arg, 1, &res);
    *out_res = (int32_t)(uint32_t)res.payload;
    return rc;
}

int main(int argc, char** argv) {
    if (argc < 5) return 10;
    uint8_t pubkey[32];
    if (parse_hex32(argv[1], pubkey) != 0) return 11;
    uint8_t base_hash[32];
    memset(base_hash, 0x42, 32);

    size_t l1 = 0, l2 = 0, lb = 0;
    uint8_t* b1 = read_all(argv[2], &l1);
    uint8_t* b2 = read_all(argv[3], &l2);
    uint8_t* bb = read_all(argv[4], &lb);
    if (!b1 || !b2 || !bb) return 12;

    TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 65536u, 1u);
    if (!eng) return 13;

    void* table[1] = { (void*)base_calc };
    TsfgPatchRedirectEntry descs[1] = {{ 0u, 1u, 0ull, "calc", (void*)base_calc }};

    if (tsfg_engine_set_tpak_public_key(eng, pubkey) != TSFG_TPAK_OK) return 14;
    if (tsfg_engine_set_tpak_base_hash(eng, base_hash) != TSFG_TPAK_OK) return 15;
    if (tsfg_engine_bind_patch_redirect_table(eng, table, descs, 1u) != TSFG_TPAK_OK) return 16;

    int32_t v = 0;
    if (call_slot(table[0], eng, 5, &v) != 0 || v != 15) return 20;

    TsfgTpakStatus st;
    memset(&st, 0, sizeof(st));
    if (tsfg_engine_mount_tpak(eng, b1, l1, &st) != TSFG_TPAK_OK) return 21;
    if (st.active_epoch != 1u || call_slot(table[0], eng, 5, &v) != 0 || v != 105) return 22;

    if (tsfg_engine_mount_tpak(eng, bb, lb, &st) != TSFG_TPAK_ERR_SIGNATURE) return 23;
    if (tsfg_engine_mount_tpak(eng, b1, l1, &st) != TSFG_TPAK_ERR_DOWNGRADE) return 24;

    if (tsfg_engine_mount_tpak(eng, b2, l2, &st) != TSFG_TPAK_OK) return 25;
    if (st.active_epoch != 2u || st.has_last_known_good != 1u || call_slot(table[0], eng, 5, &v) != 0 || v != 205) return 26;

    if (tsfg_engine_rollback_tpak(eng, &st) != TSFG_TPAK_OK) return 27;
    if (st.active_epoch != 1u || call_slot(table[0], eng, 5, &v) != 0 || v != 105) return 28;

    if (tsfg_engine_rollback_tpak(eng, &st) != TSFG_TPAK_OK) return 29;
    if (st.has_active_tpak != 0u || call_slot(table[0], eng, 5, &v) != 0 || v != 15) return 30;

    if (tsfg_engine_rollback_tpak(eng, &st) != TSFG_TPAK_ERR_NO_ROLLBACK) return 31;

    int32_t cid = tsfg_ecs_register_component(eng, "Pos", 8u, 4u);
    TsfgResourceHandle ent = {0, 0};
    if (cid < 0 || tsfg_ecs_spawn(eng, (1ull << (uint32_t)cid), &ent) != 0) return 32;
    if (tsfg_engine_mount_tpak(eng, b1, l1, &st) != TSFG_TPAK_ERR_NOT_COLD_MOUNT) return 33;

    tsfg_engine_destroy(eng);
    free(b1); free(b2); free(bb);
    printf("{\\"ok\\":true,\\"verified\\":\\"s12-c-host-tpak\\"}\\n");
    return 0;
}
`;
  await writeFile(hostC, cSource, 'utf8');
  const libDir = path.dirname(tools.runtimeLib);
  const ccArgs = [
    '-std=c11', '-O2',
    `-I${path.join(REPO_ROOT, 'include')}`,
    hostC,
    tools.runtimeLib,
    `-Wl,-rpath,${libDir}`,
    '-lpthread', '-ldl', '-lm',
    '-o', hostBin,
  ];
  const cc = runCmd('gcc', ccArgs, tools.env, workDir);
  assert.equal(cc.status, 0, `gcc host compile failed: ${cc.stderr}`);
  const runHost = runCmd(hostBin, [kgJson.publicKeyHex, tpakV1, tpakV2, tpakBad], tools.env, workDir);
  assert.equal(runHost.status, 0, `tpak_host failed (rc=${runHost.status}): ${runHost.stderr}\n${runHost.stdout}`);
  const hostOut = JSON.parse(runHost.stdout.trim());
  assert.equal(hostOut.ok, true);
});
