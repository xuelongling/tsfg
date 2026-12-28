// SPDX-License-Identifier: MIT
// Cross-Platform Linux (`linux-x86_64-gnu` & `linux-aarch64-gnu`) Product SDK Packager (zero-Node layout, ECP 2026-0012 / 2026-0016):
//   Cross-compiles native ELF64 x86-64 / AArch64 binaries (`tsfgc`, `tsfg-runtime`, `tsfg-vm`, `tsfg-frontend`),
//   shared runtime (`libtsfg_runtime.so`), and static archive (`libtsfg_runtime.a`) directly from Windows or Linux,
//   stages the `libtsfg_core_ir.so` C-ABI compiler backend (verifying Wasm32 + AArch64 LLVM targets),
//   stages the companion `tsfg-aot-toolchain-linux-{x64,arm64}` (`ld.lld`, 4 KB `wasm-ld` & `ld64.lld` trampolines,
//   `llvm-objcopy`, `llvm-objdump`, zero symlinks/hardlinks),
//   audits ELF64 headers, `DT_NEEDED` dynamic closure, R13 Debian 12 GLIBC baseline (`<= GLIBC_2.36`),
//   and x86-64-v2 baseline ISA disassembly (on x64),
//   and emits a self-contained Linux SDK layout (zero Node.js runtime, zero product `.mjs`) with docs,
//   examples, SPDX 2.3 SBOM, SHA-256 manifest, and Ed25519 provenance.
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { chmod, cp, lstat, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, LINUX_X64_TARGET, sha256 } from '../compiler/tsfg-identity.mjs';
import { isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveLlvmObjcopyExe,
  resolveLlvmObjdumpExe,
  resolveTempDir,
  resolveWasmLdExe,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';
import {
  auditElf64DependencyAndGlibcBaseline,
  auditShippingRuntimeAArch64IsaBaseline,
  auditShippingRuntimeIsaBaseline,
  inspectElf64Binary,
  inspectUnixStaticArchive,
  R13_LINUX_GLIBC_BASELINE,
} from '../tooling/release/isa-and-elf-audit.mjs';
import {
  auditSpdxAndGenerateSbom,
  signAndVerifyReleaseBundle,
} from '../tooling/release/release-audit.mjs';
import { stageNativeBuildDescriptors, writeSha256Sums } from './sdk-descriptors.mjs';

export { inspectElf64Binary, inspectUnixStaticArchive };

export const LINUX_ARM64_TARGET = Object.freeze({
  llvmDataLayout: 'e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32',
  pointerBits: 64,
  target: 'linux-aarch64-gnu',
  triple: 'aarch64-unknown-linux-gnu',
});

export function resolveLinuxArchProfile(rawArch = 'x64') {
  const norm = String(rawArch ?? 'x64').trim().toLowerCase();
  if (norm === 'arm64' || norm === 'aarch64' || norm === 'linux-arm64' || norm === 'linux-aarch64-gnu') {
    return {
      arch: 'arm64',
      label: 'Linux ARM64',
      isaBaselineLabel: 'ARMv8.0-A + NEON (no-FMA)',
      targetName: 'linux-aarch64-gnu',
      triple: 'aarch64-unknown-linux-gnu',
      targetObj: LINUX_ARM64_TARGET,
      zigTarget: 'aarch64-linux-gnu.2.36',
      zigCpu: null,
      goArch: 'arm64',
      goEnvExtra: {},
      clangTarget: 'aarch64-linux-gnu',
      clangExtraFlags: ['-mcpu=generic'],
      multiarchDir: 'aarch64-linux-gnu',
      elfMachine: 183,
      cmakeProcessor: 'aarch64',
      llvmCacheName: 'llvm-arm64',
      sysrootCacheName: 'debian-sysroot-arm64',
      sdkName: 'tsfg-sdk-linux-arm64',
      aotToolchainName: 'tsfg-aot-toolchain-linux-arm64',
      buildSubdir: 'linux-arm64',
    };
  }
  if (norm === 'x64' || norm === 'x86_64' || norm === 'amd64' || norm === 'linux-x64' || norm === 'linux-x86_64-gnu') {
    return {
      arch: 'x64',
      label: 'Linux x64',
      isaBaselineLabel: 'x86-64-v2',
      targetName: 'linux-x86_64-gnu',
      triple: 'x86_64-unknown-linux-gnu',
      targetObj: LINUX_X64_TARGET,
      zigTarget: 'x86_64-linux-gnu.2.36',
      zigCpu: 'x86_64_v2',
      goArch: 'amd64',
      goEnvExtra: { GOAMD64: 'v2' },
      clangTarget: 'x86_64-linux-gnu',
      clangExtraFlags: ['-march=x86-64-v2', '-mno-avx'],
      multiarchDir: 'x86_64-linux-gnu',
      elfMachine: 62,
      cmakeProcessor: 'x86_64',
      llvmCacheName: 'llvm',
      sysrootCacheName: 'debian-sysroot',
      sdkName: 'tsfg-sdk-linux-x64',
      aotToolchainName: 'tsfg-aot-toolchain-linux-x64',
      buildSubdir: 'linux-x64',
    };
  }
  throw new Error(`linux-sdk: unsupported --arch '${rawArch}' (expected x64 or arm64)`);
}

const SDK_USER_DOC_FILES = [
  'README.md',
  'getting-started.md',
  'language-guide.md',
  'cli-and-project.md',
  'embedding-c-abi.md',
  'gpu-and-deployment.md',
];

const REQUIRED_RUNTIME_VM_SOURCES = [
  'runtime/core/vec-math.zig',
  'runtime/core/binary-codec.zig',
  'runtime/c-abi/vec-binary-abi.zig',
  'runtime/vm/dispatch-scratch-vec.zig',
  'runtime/vm/dispatch-super.zig',
  'runtime/vm/dispatch-tile-simd.zig',
  'runtime/vm/tile-simd-match.zig',
  'runtime/vm/predecode.zig',
  'runtime/vm/stencil-arm64.zig',
  'runtime/vm/stencil-arm64-inst.zig',
  'runtime/vm/stencil-x64.zig',
  'runtime/vm/stencil-x64-buf.zig',
  'runtime/vm/stencil-x64-inst.zig',
  'runtime/vm/stencil-x64-oop.zig',
  'runtime/vm/stencil-x64-alloc.zig',
  'runtime/vm/stencil-x64-loop-plan.zig',
  'runtime/vm/stencil-x64-loop-emit.zig',
  'runtime/vm/stencil-x64-loop-ops.zig',
  'runtime/vm/stencil-x64-tests.zig',
  'runtime/vm/superinstructions.zig',
  'runtime/ecs/isa-dispatch.zig',
  'runtime/ecs/query-filters.zig',
  'runtime/ecs/command-buffer.zig',
  'runtime/c-abi/ecs-abi.zig',
  'runtime/gpu/shared-atomics.zig',
  'runtime/gpu/ecs-gpu-bridge.zig',
];

const REQUIRED_SDK_TOOLING_FILES = [
  'tooling/vscode-tsfg/disasm-tweak-panel.js',
  'tooling/vscode-tsfg/extension.js',
  'tooling/vscode-tsfg/lsp-client.js',
  'tooling/vscode-tsfg/package.json',
  'tooling/vscode-tsfg/status-telemetry.js',
  'tooling/vscode-tsfg/syntaxes/tsfg.tm-language.json',
];

const REQUIRED_CORE_IR_HEADER_SYMBOLS = [
  'TSFG_CORE_IR_ABI_VERSION',
  'tsfg_core_ir_context_create',
  'tsfg_core_ir_compile_hir_bin',
  'tsfg_core_ir_result_destroy',
];

const REQUIRED_FLAGSHIP_EXAMPLE_FILES = [
  'examples/flagship-swarm-sim/README.md',
  'examples/flagship-swarm-sim/host/host-main.c',
  'examples/flagship-swarm-sim/src/codec-snapshot.ts',
  'examples/flagship-swarm-sim/src/components.ts',
  'examples/flagship-swarm-sim/src/kernels-gpu.ts',
  'examples/flagship-swarm-sim/src/main.ts',
  'examples/flagship-swarm-sim/src/spatial-grid.ts',
  'examples/flagship-swarm-sim/src/systems-cpu.ts',
  'examples/flagship-swarm-sim/tsconfig.json',
  'examples/flagship-swarm-sim/tsfg.project.json',
  'examples/flagship-swarm-sim/tweaks/live.tweak.json',
];

const REQUIRED_HEADER_SYMBOLS = [
  'tsfg_rt_scratch_mark_gen',
  'tsfg_rt_vec_op',
  'tsfg_rt_byte_op',
  'tsfg_ecs_cmd_queue_create',
  'tsfg_ecs_iter_component_columns_ro',
];

const REQUIRED_EXTRAS_HEADERS = [
  'tsfg_godot4_multimesh_bridge.hpp',
  'tsfg_gpu_d3d12_adapter.h',
  'tsfg_gpu_godot_rd_adapter.h',
  'tsfg_gpu_metal_adapter.h',
  'tsfg_gpu_webgpu_adapter.h',
  'tsfg_ue5_mass_bridge.hpp',
];

const REQUIRED_VAL_HELPERS_SYMBOLS = [
  'tsfg_val_i32',
  'tsfg_val_as_i32',
  'tsfg_val_vec2f',
  'ScopedShadowFrame',
];

const REQUIRED_PRELUDE_SYMBOLS = [
  'withScratch',
  'Vec2f',
  'ByteReader',
  'CommandBuffer',
  'WorkgroupShared',
  'gpuAtomicAdd',
];

function renderLinuxSdkReadmeMd(profile) {
  return `<!-- SPDX-License-Identifier: MIT -->

# tsfg ${profile.label} Binary SDK

Self-contained lightweight ${profile.label} (\`${profile.targetName}\`, baseline \`${profile.isaBaselineLabel}\`, Debian 12 \`<= GLIBC_${R13_LINUX_GLIBC_BASELINE}\`) binary distribution for **tsfg (TypeScript for Games)**.

## Contents

- \`bin/\` — \`tsfgc\`, \`tsfg-frontend\`, \`libtsfg_core_ir.so\`, \`tsfg-runtime\`, \`tsfg-vm\`
- \`lib/\` — \`libtsfg_runtime.a\`, \`libtsfg_runtime.so\`, \`lib/pkgconfig/tsfg.pc\`
- \`cmake/\` — \`tsfgConfig.cmake\`, \`tsfgConfigVersion.cmake\`
- \`zig/\` — \`tsfg_sdk.zig\` Zig 0.17.1 integration helper
- \`include/\` — \`tsfg_runtime.h\` public C/C++ host & AOT ABI header, \`tsfg_val_helpers.h\` C99/C++ TsfgVal & ScopedShadowFrame helpers, \`tsfg_core_ir.h\` compiler toolchain embedding ABI header
- \`stdlib/\` — \`tsfg-prelude.d.ts\` built-in language type & marker declarations
- \`tooling/vscode-tsfg/\` — VS Code extension (native \`tsfgc lsp\` / \`tsfgc dap\` over stdio)
- \`contracts/\` — registered contract schemas and specifications
- \`docs/\` — user documentation ([Documentation Index](docs/README.md))
- \`examples/\` — runnable TypeScript (\`examples/hello/hello.ts\`), C host (\`examples/c-host/main.c\`), and 100k-entity swarm showcase (\`examples/flagship-swarm-sim/\`)
- \`sdk-manifest.json\`, \`sdk-provenance.sig.json\`, \`spdx-sbom.json\`, \`LICENSE\`, \`NOTICE\`

For AOT native, macOS Mach-O cross-linking, Android 16 KB ELF linking, and WebAssembly linking (\`--emit tbc,hot-so\` / \`--target macos-arm64\` / \`--target android-arm64\` / \`--target wasm32-web\`), extract the companion \`${profile.aotToolchainName}\` archive (providing \`ld.lld\`, \`wasm-ld\`, \`ld64.lld\`, \`llvm-objcopy\`, and \`llvm-objdump\`) next to this directory or set \`TSFG_AOT_TOOLCHAIN_DIR\`. Note: companion LLVM tools dynamically link system \`libxml2.so.2\` (not bundled to avoid pulling in ~30 MB of \`libicudata\`; install \`libxml2\` via your distribution package manager if not already present).
`;
}

const EXAMPLE_HELLO_TS = `// SPDX-License-Identifier: MIT
export function main(a: i32, b: i32): i32 {
  return (a + b) * 3;
}
`;

const EXAMPLE_C_HOST_C = `/* SPDX-License-Identifier: MIT */
#include <stdio.h>
#include "tsfg_runtime.h"

int main(void) {
  uint32_t abi = tsfg_runtime_abi_version();
  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);
  if (!eng) {
    fprintf(stderr, "tsfg_engine_create failed\\n");
    return 1;
  }
  tsfg_rt_reset_call(eng, 100000u, 64u);
  uint64_t fuel = tsfg_rt_get_fuel(eng);
  tsfg_engine_destroy(eng);
  printf("{\\"status\\":\\"ok\\",\\"abiVersion\\":%u,\\"fuel\\":%llu}\\n", abi, (unsigned long long)fuel);
  return 0;
}
`;

/**
 * Render a 4 KB ELF64 execv trampoline invoking sibling `ld.lld` with `argv[0] = argv0Name`
 * (e.g. `"wasm-ld"` or `"ld64.lld"`), avoiding symlinks/hardlinks and avoiding duplicating
 * the multi-call `lld` binary.
 */
function renderLldTrampolineC(argv0Name) {
  return `/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc <= 0 || !argv || !argv[0]) {
    fprintf(stderr, "${argv0Name}: missing argv[0]\\n");
    return 127;
  }
  char self[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", self, sizeof(self) - 1);
  if (n <= 0 || (size_t)n >= sizeof(self) - 1) {
    fprintf(stderr, "${argv0Name}: failed to resolve /proc/self/exe\\n");
    return 127;
  }
  self[n] = '\\0';
  char *slash = strrchr(self, '/');
  if (!slash) {
    fprintf(stderr, "${argv0Name}: invalid executable path\\n");
    return 127;
  }
  size_t dir_len = (size_t)(slash - self + 1);
  const char *target = "ld.lld";
  size_t target_len = strlen(target);
  if (dir_len + target_len + 1 > sizeof(self)) {
    fprintf(stderr, "${argv0Name}: path too long\\n");
    return 127;
  }
  memcpy(self + dir_len, target, target_len + 1);
  argv[0] = (char *)"${argv0Name}";
  execv(self, argv);
  fprintf(stderr, "${argv0Name}: failed to exec %s: %s\\n", self, strerror(errno));
  return 127;
}
`;
}

function cachedTsfgToolsPath(...segments) {
  const roots = [
    process.env.TSFG_TOOLS_CACHE,
    path.join(os.homedir(), '.cache', 'tsfg-tools'),
  ].filter(Boolean);
  for (const r of roots) {
    const p = path.join(r, ...segments);
    if (existsSync(p)) return p;
  }
  return null;
}

function resolveGoExe(overridePath = undefined) {
  const exeName = process.platform === 'win32' ? 'go.exe' : 'go';
  const candidates = [
    overridePath,
    process.env.TSFG_LOCKED_GO,
    process.env.TSFG_GO_EXE,
    cachedTsfgToolsPath('go', 'bin', exeName),
    'go',
  ].filter(Boolean);
  for (const c of candidates) {
    if (c === 'go' || existsSync(c)) return c;
  }
  return 'go';
}

function resolveHostLlvmBinDir(overrideDir = undefined) {
  const hostCacheName = process.arch === 'arm64' ? 'llvm-arm64' : 'llvm';
  const candidates = [
    overrideDir,
    process.env.TSFG_HOST_LLVM_BIN,
    process.env.TSFG_LOCKED_LLVM,
    cachedTsfgToolsPath(hostCacheName, 'bin'),
    cachedTsfgToolsPath('llvm', 'bin'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c)) return path.resolve(c);
  }
  return null;
}

function resolveLlvmBinDir(overrideDir = undefined, arch = 'x64') {
  const profile = resolveLinuxArchProfile(arch);
  const candidates = profile.arch === 'arm64'
    ? [
        overrideDir,
        process.env.TSFG_LOCKED_LLVM_ARM64,
        process.env.TSFG_MLIR_SDK_DIR_ARM64 ? path.join(process.env.TSFG_MLIR_SDK_DIR_ARM64, 'bin') : null,
        cachedTsfgToolsPath(profile.llvmCacheName, 'bin'),
        ...(process.arch === 'arm64' ? [process.env.TSFG_LOCKED_LLVM, cachedTsfgToolsPath('llvm', 'bin')] : []),
      ]
    : [
        overrideDir,
        process.env.TSFG_LOCKED_LLVM,
        process.env.TSFG_MLIR_SDK_DIR ? path.join(process.env.TSFG_MLIR_SDK_DIR, 'bin') : null,
        cachedTsfgToolsPath('llvm', 'bin'),
      ];
  for (const c of candidates.filter(Boolean)) {
    if (existsSync(c)) return path.resolve(c);
  }
  return null;
}

function resolveMlirSdkDir(overrideDir = undefined, llvmBinOverride = undefined, arch = 'x64') {
  const profile = resolveLinuxArchProfile(arch);
  const llvmBin = resolveLlvmBinDir(llvmBinOverride, profile.arch);
  const candidates = profile.arch === 'arm64'
    ? [
        overrideDir,
        llvmBinOverride ? path.resolve(llvmBinOverride, '..') : null,
        process.env.TSFG_MLIR_SDK_DIR_ARM64,
        llvmBin ? path.resolve(llvmBin, '..') : null,
        cachedTsfgToolsPath(profile.llvmCacheName),
        ...(process.arch === 'arm64' ? [process.env.TSFG_MLIR_SDK_DIR, cachedTsfgToolsPath('llvm')] : []),
      ]
    : [
        overrideDir,
        llvmBinOverride ? path.resolve(llvmBinOverride, '..') : null,
        process.env.TSFG_MLIR_SDK_DIR,
        llvmBin ? path.resolve(llvmBin, '..') : null,
        cachedTsfgToolsPath('llvm'),
      ];
  for (const c of candidates.filter(Boolean)) {
    const abs = path.resolve(c);
    if (
      existsSync(path.join(abs, 'lib', 'cmake', 'llvm', 'LLVMConfig.cmake')) &&
      existsSync(path.join(abs, 'lib', 'cmake', 'mlir', 'MLIRConfig.cmake'))
    ) {
      return abs;
    }
  }
  return null;
}

function resolveDebianSysroot(overrideDir = undefined, arch = 'x64') {
  const profile = resolveLinuxArchProfile(arch);
  const candidates = profile.arch === 'arm64'
    ? [
        overrideDir,
        process.env.TSFG_DEBIAN_SYSROOT_ARM64,
        process.env.TSFG_SYSROOT_DIR_ARM64,
        cachedTsfgToolsPath(profile.sysrootCacheName),
        ...(process.arch === 'arm64' ? [process.env.TSFG_DEBIAN_SYSROOT, process.env.TSFG_SYSROOT_DIR] : []),
      ]
    : [
        overrideDir,
        process.env.TSFG_DEBIAN_SYSROOT,
        process.env.TSFG_SYSROOT_DIR,
        cachedTsfgToolsPath('debian-sysroot'),
      ];
  for (const c of candidates.filter(Boolean)) {
    const abs = path.resolve(c);
    if (existsSync(path.join(abs, 'usr', 'include', 'assert.h'))) return abs;
  }
  return null;
}

function resolveTsFrontendGoRoot(overrideRoot = undefined) {
  const candidates = [
    overrideRoot,
    process.env.TSFG_TYPESCRIPT_GO_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
    path.resolve(REPO_ROOT, '..', 'TypeScript', 'tsc'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (
      existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'frontend_command.go')) ||
      existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'main.go'))
    ) {
      return path.resolve(c);
    }
  }
  return null;
}

/**
 * Inspect a compiled `libtsfg_core_ir.{so,dylib}` binary to confirm which LLVM cross-targets
 * (`WebAssembly` and `AArch64`) are linked into the backend.
 * @param {string} coreIrPath
 */
export async function inspectCoreIrTargets(coreIrPath) {
  const raw = await readFile(coreIrPath);
  const wasmTargetInfo = raw.indexOf(Buffer.from('WebAssembly 32-bit', 'ascii')) !== -1;
  const wasmCodeGenPass = raw.indexOf(Buffer.from('WebAssembly Argument Move', 'ascii')) !== -1;
  const aarch64TargetInfo = raw.indexOf(Buffer.from('AArch64 (little endian)', 'ascii')) !== -1;
  const aarch64CodeGenPass =
    raw.indexOf(Buffer.from('AArch64 Instruction Selection', 'ascii')) !== -1 ||
    raw.indexOf(Buffer.from('AArch64 Assembly Printer', 'ascii')) !== -1;
  const coreIrWasm32Target = wasmTargetInfo && wasmCodeGenPass;
  const coreIrAArch64Target = aarch64TargetInfo && aarch64CodeGenPass;
  return {
    wasm32: { hasTargetInfo: wasmTargetInfo, hasCodeGenPass: wasmCodeGenPass, supported: coreIrWasm32Target },
    aarch64: { hasTargetInfo: aarch64TargetInfo, hasCodeGenPass: aarch64CodeGenPass, supported: coreIrAArch64Target },
    coreIrWasm32Target,
    coreIrAArch64Target,
  };
}

/**
 * Inspect a compiled `libtsfg_core_ir.so` binary to confirm `LLVMWebAssemblyCodeGen`
 * (`TSFG_HAS_LLVM_WASM_TARGET=1`) is linked in for out-of-the-box `wasm32-web` AOT.
 * @param {string} coreIrSoPath
 */
export async function inspectCoreIrWasm32Support(coreIrSoPath) {
  const targets = await inspectCoreIrTargets(coreIrSoPath);
  return targets.wasm32;
}

/**
 * Audit a batch of Linux ELF64 binaries for architecture (`EM_X86_64` or `EM_AARCH64`),
 * zero forbidden `DT_NEEDED` libraries, and Debian 12 GLIBC ceiling (`<= GLIBC_2.36`).
 */
export async function auditLinuxElf64Binaries(binaryPaths, opts = {}) {
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const maxGlibc = opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE;
  if (profile.arch === 'x64') {
    return auditElf64DependencyAndGlibcBaseline(binaryPaths, { maxGlibc });
  }
  const binaries = [];
  const violations = [];
  for (const binPath of binaryPaths) {
    const info = await inspectElf64Binary(binPath, { maxGlibc });
    const isExpectedMachine = info.eMachine === profile.elfMachine;
    const adjusted = {
      ...info,
      isAArch64: info.eMachine === 183,
      ok:
        info.isElf64 &&
        isExpectedMachine &&
        !info.phdrTableTruncated &&
        !info.shdrTableTruncated &&
        !info.dynamicTableMalformed &&
        info.ptLoadBoundsOk &&
        info.forbidden.length === 0 &&
        info.glibcViolations.length === 0,
      fullPath: binPath,
    };
    binaries.push(adjusted);
    if (!info.isElf64 || !isExpectedMachine) {
      violations.push({
        file: binPath,
        kind: 'invalid_elf64_arch',
        detail: `isElf64=${info.isElf64} eMachine=${info.eMachine} (expected ${profile.elfMachine})`,
      });
    }
    if (info.phdrTableTruncated) {
      violations.push({ file: binPath, kind: 'truncated_phdr_table', detail: 'ELF64 program header table truncated or malformed' });
    }
    if (info.shdrTableTruncated) {
      violations.push({ file: binPath, kind: 'truncated_shdr_table', detail: 'ELF64 section header table truncated or malformed' });
    }
    if (info.dynamicTableMalformed) {
      violations.push({ file: binPath, kind: 'malformed_pt_dynamic', detail: 'ELF64 PT_DYNAMIC metadata malformed or unmappable' });
    }
    if (!info.ptLoadBoundsOk) {
      violations.push({ file: binPath, kind: 'pt_load_out_of_bounds', detail: 'ELF64 PT_LOAD segment extends beyond file bounds' });
    }
    for (const lib of info.forbidden) {
      violations.push({
        file: binPath,
        kind: 'forbidden_dt_needed',
        detail: lib,
      });
    }
    for (const gv of info.glibcViolations) {
      violations.push({
        file: binPath,
        kind: 'glibc_baseline_exceeded',
        detail: `${gv.file}: ${gv.version} (${gv.reason})`,
      });
    }
  }
  return {
    ok: violations.length === 0 && binaries.length > 0,
    maxGlibcBaseline: `GLIBC_${maxGlibc}`,
    binaries,
    violations,
  };
}

/**
 * Create a gzipped tar archive (preferring `gzip -9` on GNU tar for compact release artifacts).
 */
function createTarGzArchive(stageDir, archivePath, label) {
  const baseArgs = ['-C', path.dirname(stageDir), path.basename(stageDir)];
  let tr = null;
  if (process.platform === 'linux') {
    tr = spawnSync('tar', ['-I', 'gzip -9', '-cf', archivePath, ...baseArgs], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
  }
  if (!tr || tr.status !== 0) {
    tr = spawnSync('tar', ['-czf', archivePath, ...baseArgs], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
  }
  if (tr.status !== 0) {
    throw new Error(`${label}: tar archive failed:\n${tr.stderr.toString('utf8')}`);
  }
}

function resolveDefaultBuildRoot() {
  return process.env.TSFG_BUILD_ROOT ?? resolveTempDir('tsfg-build');
}

/**
 * Cross-compile all Linux (`x64` or `arm64`) GNU native artifacts (`tsfg-runtime`, `tsfg-vm`,
 * `libtsfg_runtime.a`, `libtsfg_runtime.so`, and Go `tsfg-frontend`).
 */
export async function ensureLinuxRuntimeArtifacts(opts = {}) {
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const zigExe = resolveZigExe(opts.zig);
  const outRoot = path.resolve(
    opts.artifactDir ??
      (profile.arch === 'arm64' ? process.env.TSFG_LINUX_ARM64_BUILD_DIR : process.env.TSFG_LINUX_BUILD_DIR) ??
      path.join(resolveDefaultBuildRoot(), profile.buildSubdir),
  );
  await mkdir(outRoot, { recursive: true });

  const runtimeLib = path.join(outRoot, 'libtsfg_runtime.a');
  const runtimeSo = path.join(outRoot, 'libtsfg_runtime.so');
  const vmExe = path.join(outRoot, 'tsfg-vm');
  const runtimeExe = path.join(outRoot, 'tsfg-runtime');
  const frontendExe = path.join(outRoot, 'tsfg-frontend');

  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const zigEnv = resolveZigCacheEnv();
  const needsZigBuild =
    opts.forceRebuild ||
    isRuntimeArtifactStale(runtimeLib) ||
    isRuntimeArtifactStale(runtimeSo) ||
    isRuntimeArtifactStale(vmExe) ||
    isRuntimeArtifactStale(runtimeExe);

  if (needsZigBuild && existsSync(path.join(runtimeDir, 'build.zig'))) {
    const zigArgs = [
      'build',
      `-Dtarget=${profile.zigTarget}`,
      ...(profile.zigCpu ? [`-Dcpu=${profile.zigCpu}`] : []),
      '-Dflat=true',
      '--release=safe',
      '--prefix', outRoot,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ];
    const r = spawnSync(zigExe, zigArgs, {
      cwd: runtimeDir,
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    });
    if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): zig build runtime artifacts failed:\n${r.stderr.toString('utf8')}`);
  } else if (needsZigBuild) {
    const cpuArgs = profile.zigCpu ? ['-mcpu', profile.zigCpu] : [];
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeLib)) {
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-target', profile.zigTarget, ...cpuArgs, '-O', 'safe', '-fPIC', '-fno-lto', '-lc', `-femit-bin=${runtimeLib}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): build libtsfg_runtime.a failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeSo)) {
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-dynamic', '-target', profile.zigTarget, ...cpuArgs, '-O', 'safe', '-fPIC', '-fno-lto', '-lc', `-femit-bin=${runtimeSo}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): build libtsfg_runtime.so failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(vmExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-vm-cli.zig', '-target', profile.zigTarget, ...cpuArgs, '-O', 'safe', '-fno-lto', '-lc', `-femit-bin=${vmExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): build tsfg-vm failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-runtime-cli.zig', '-target', profile.zigTarget, ...cpuArgs, '-O', 'safe', '-fno-lto', '-lc', `-femit-bin=${runtimeExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): build tsfg-runtime failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (!existsSync(frontendExe) || opts.forceRebuild) {
    const goRoot = resolveTsFrontendGoRoot(opts.tsGoRoot);
    if (goRoot) {
      const goExe = resolveGoExe(opts.go);
      const buildRoot = resolveDefaultBuildRoot();
      const goBuildCache = process.env.GOCACHE ?? cachedTsfgToolsPath('go-build-cache') ?? path.join(buildRoot, 'go-build-cache');
      const goModCache = process.env.GOMODCACHE ?? cachedTsfgToolsPath('go-mod-cache') ?? path.join(buildRoot, 'go-mod-cache');
      const r = spawnSync(
        goExe,
        ['build', '-trimpath', '-mod=readonly', '-buildvcs=false', '-ldflags=-s -w -buildid=', '-o', frontendExe, './cmd/tsfg-frontend'],
        {
          cwd: goRoot,
          windowsHide: true,
          maxBuffer: 16 * 1024 * 1024,
          env: {
            ...process.env,
            GOOS: 'linux',
            GOARCH: profile.goArch,
            ...profile.goEnvExtra,
            CGO_ENABLED: '0',
            GOTOOLCHAIN: process.env.GOTOOLCHAIN ?? 'local',
            GOCACHE: goBuildCache,
            GOMODCACHE: goModCache,
          },
        },
      );
      if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): Go tsfg-frontend cross-build failed:\n${r.stderr ? r.stderr.toString('utf8') : (r.error?.message ?? 'spawn failed')}`);
    } else if (!existsSync(frontendExe)) {
      throw new Error(`linux-sdk (${profile.arch}): tsfg-frontend Linux binary not found and sibling typescript/tsc source absent`);
    }
  }

  return { vmExe, runtimeExe, runtimeLib, runtimeSo, frontendExe };
}

/**
 * Configure and build `compiler/core-ir` (`tsfg_core_ir` -> `libtsfg_core_ir.so`) for `x64` or `arm64`
 * using the locked target LLVM/MLIR SDK (`llvm` or `llvm-arm64`) and Debian 12 Bookworm sysroot
 * (`<= GLIBC_2.36`, `<= GLIBCXX_3.4.30`). Supports both native builds and x64->arm64 cross-builds!
 */
async function buildLinuxCoreIrSharedLib(outRoot, opts = {}) {
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const mlirSdkDir = resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir, profile.arch);
  if (!mlirSdkDir) {
    throw new Error(`linux-sdk (${profile.arch}): cannot build libtsfg_core_ir.so without an LLVM/MLIR SDK (set TSFG_MLIR_SDK_DIR${profile.arch === 'arm64' ? '_ARM64' : ''} or pass --mlir-sdk)`);
  }
  const hostMatchesTarget = (process.arch === 'arm64' && profile.arch === 'arm64') || (process.arch === 'x64' && profile.arch === 'x64');
  const compilerBinDir = hostMatchesTarget
    ? path.join(mlirSdkDir, 'bin')
    : (resolveHostLlvmBinDir(opts.hostLlvmBinDir) ?? path.join(mlirSdkDir, 'bin'));
  const clang = path.join(compilerBinDir, 'clang');
  const clangxx = path.join(compilerBinDir, 'clang++');
  const llvmAr = path.join(compilerBinDir, 'llvm-ar');
  const llvmRanlib = path.join(compilerBinDir, 'llvm-ranlib');
  const sysroot = resolveDebianSysroot(opts.sysroot, profile.arch);
  const coreIrSrc = path.join(REPO_ROOT, 'compiler', 'core-ir');
  const buildDir = path.join(outRoot, 'core-ir-build');
  if (opts.forceRebuild || opts.buildCoreIr) {
    await Promise.all([
      rm(path.join(buildDir, 'CMakeCache.txt'), { force: true }),
      rm(path.join(buildDir, 'CMakeFiles'), { recursive: true, force: true }),
    ]);
  }
  await mkdir(buildDir, { recursive: true });

  const gccInstallDir = sysroot && existsSync(path.join(sysroot, 'usr', 'lib', 'gcc', profile.multiarchDir, '12'))
    ? path.join(sysroot, 'usr', 'lib', 'gcc', profile.multiarchDir, '12')
    : null;
  const gccToolchainFlag = sysroot && !gccInstallDir && existsSync(path.join(sysroot, 'usr'))
    ? `--gcc-toolchain=${path.join(sysroot, 'usr')}`
    : null;
  const targetFlags = [
    `--target=${profile.clangTarget}`,
    ...profile.clangExtraFlags,
    ...(gccInstallDir ? [`--gcc-install-dir=${gccInstallDir}`] : []),
    ...(gccToolchainFlag ? [gccToolchainFlag] : []),
  ].join(' ');
  const linkerFlags = [
    '-fuse-ld=lld',
    ...(gccInstallDir ? [`--gcc-install-dir=${gccInstallDir}`] : []),
    ...(gccToolchainFlag ? [gccToolchainFlag] : []),
  ].join(' ');

  const cmakeArgs = [
    '-S', coreIrSrc,
    '-B', buildDir,
    '-G', 'Ninja',
    '-DCMAKE_BUILD_TYPE=Release',
    `-DTSFG_MLIR_SDK_DIR=${mlirSdkDir}`,
    `-DCMAKE_C_COMPILER=${clang}`,
    `-DCMAKE_CXX_COMPILER=${clangxx}`,
    `-DCMAKE_AR=${llvmAr}`,
    `-DCMAKE_RANLIB=${llvmRanlib}`,
    `-DCMAKE_C_FLAGS=${targetFlags}`,
    `-DCMAKE_CXX_FLAGS=${targetFlags}`,
    `-DCMAKE_SHARED_LINKER_FLAGS=${linkerFlags}`,
    `-DCMAKE_EXE_LINKER_FLAGS=${linkerFlags}`,
  ];
  if (!hostMatchesTarget) {
    cmakeArgs.push(
      '-DCMAKE_SYSTEM_NAME=Linux',
      `-DCMAKE_SYSTEM_PROCESSOR=${profile.cmakeProcessor}`,
      `-DCMAKE_C_COMPILER_TARGET=${profile.clangTarget}`,
      `-DCMAKE_CXX_COMPILER_TARGET=${profile.clangTarget}`,
    );
  }
  if (sysroot) {
    const findRootPaths = hostMatchesTarget ? sysroot : `${sysroot};${mlirSdkDir}`;
    cmakeArgs.push(
      `-DCMAKE_SYSROOT=${sysroot}`,
      `-DCMAKE_FIND_ROOT_PATH=${findRootPaths}`,
      '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY',
      '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY',
      `-DCMAKE_IGNORE_PATH=/usr/lib/x86_64-linux-gnu/cmake;/usr/lib/aarch64-linux-gnu/cmake;/usr/local/lib/cmake`,
    );
    const libzStatic = path.join(sysroot, 'usr', 'lib', profile.multiarchDir, 'libz.a');
    if (existsSync(libzStatic)) {
      cmakeArgs.push(
        `-DZLIB_LIBRARY=${libzStatic}`,
        `-DZLIB_INCLUDE_DIR=${path.join(sysroot, 'usr', 'include')}`,
      );
    }
    const libzstdStatic = path.join(sysroot, 'usr', 'lib', profile.multiarchDir, 'libzstd.a');
    if (existsSync(libzstdStatic)) {
      cmakeArgs.push(
        `-Dzstd_LIBRARY=${libzstdStatic}`,
        `-Dzstd_STATIC_LIBRARY=${libzstdStatic}`,
        `-Dzstd_INCLUDE_DIR=${path.join(sysroot, 'usr', 'include')}`,
      );
    }
  }

  const cfg = spawnSync('cmake', cmakeArgs, {
    cwd: REPO_ROOT,
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (cfg.status !== 0) {
    throw new Error(`linux-sdk (${profile.arch}): cmake configure compiler/core-ir failed:\n${cfg.stderr.toString('utf8')}`);
  }
  const jobs = String(Math.max(1, os.cpus().length));
  const bld = spawnSync('cmake', ['--build', buildDir, '--target', 'tsfg_core_ir', '-j', jobs], {
    cwd: REPO_ROOT,
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (bld.status !== 0) {
    throw new Error(`linux-sdk (${profile.arch}): cmake build tsfg_core_ir failed:\n${bld.stderr.toString('utf8')}`);
  }
  const builtSo = path.join(buildDir, 'lib', 'libtsfg_core_ir.so');
  if (!existsSync(builtSo)) {
    throw new Error(`linux-sdk (${profile.arch}): built libtsfg_core_ir.so missing at ${builtSo}`);
  }
  const outSo = path.join(outRoot, 'libtsfg_core_ir.so');
  await cp(builtSo, outSo);
  return outSo;
}

function isCoreIrArtifactStale(soPath) {
  if (!soPath || !existsSync(soPath)) return true;
  let artifactMtimeMs = 0;
  try {
    artifactMtimeMs = statSync(soPath).mtimeMs;
  } catch {
    return true;
  }
  const coreIrHeader = path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h');
  try {
    if (existsSync(coreIrHeader) && statSync(coreIrHeader).mtimeMs > artifactMtimeMs) return true;
  } catch {
    return true;
  }
  const rootDir = path.join(REPO_ROOT, 'compiler', 'core-ir');
  if (!existsSync(rootDir)) return false;
  const stack = [rootDir];
  while (stack.length > 0) {
    const dir = stack.pop();
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of entries) {
      if (ent.name === 'build' || ent.name.startsWith('.')) continue;
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        stack.push(full);
      } else if (
        ent.name.endsWith('.cpp') ||
        ent.name.endsWith('.h') ||
        ent.name === 'CMakeLists.txt' ||
        ent.name === 'sources.json'
      ) {
        try {
          if (statSync(full).mtimeMs > artifactMtimeMs) return true;
        } catch {
          return true;
        }
      }
    }
  }
  return false;
}

/**
 * Cross-compile the native Zig master CLI (`tsfgc`) for Linux (`x64` or `arm64`) GNU and resolve (or build)
 * the `libtsfg_core_ir.so` C-ABI compiler backend plus its `include/tsfg_core_ir.h` header.
 */
export async function ensureLinuxCompilerArtifacts(opts = {}) {
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const outRoot = path.resolve(
    opts.artifactDir ??
      (profile.arch === 'arm64' ? process.env.TSFG_LINUX_ARM64_BUILD_DIR : process.env.TSFG_LINUX_BUILD_DIR) ??
      path.join(resolveDefaultBuildRoot(), profile.buildSubdir),
  );
  await mkdir(outRoot, { recursive: true });
  const tsfgcExe = path.join(outRoot, 'tsfgc');
  const tsfgcSrcDir = path.join(REPO_ROOT, 'tooling', 'tsfgc');
  if ((!existsSync(tsfgcExe) || opts.forceRebuild) && existsSync(path.join(tsfgcSrcDir, 'build.zig'))) {
    const zigEnv = resolveZigCacheEnv();
    const r = spawnSync(
      resolveZigExe(opts.zig),
      [
        'build',
        `-Dtarget=${profile.zigTarget}`,
        ...(profile.zigCpu ? [`-Dcpu=${profile.zigCpu}`] : []),
        '-Dflat=true',
        '--release=safe',
        '--prefix', outRoot,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ],
      { cwd: tsfgcSrcDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) throw new Error(`linux-sdk (${profile.arch}): zig build tooling/tsfgc failed:\n${r.stderr.toString('utf8')}`);
  }
  if (!existsSync(tsfgcExe)) {
    throw new Error(`linux-sdk (${profile.arch}): native tsfgc Linux binary not found and tooling/tsfgc/build.zig absent`);
  }

  const defaultCoreIrSo = path.join(outRoot, 'libtsfg_core_ir.so');
  const envCoreIrSo = profile.arch === 'arm64' ? process.env.TSFG_LINUX_ARM64_CORE_IR_SO : process.env.TSFG_LINUX_CORE_IR_SO;
  const explicitCoreIrSo = opts.coreIrSo || envCoreIrSo || null;
  const localCoreIrStale = !explicitCoreIrSo && existsSync(defaultCoreIrSo) && isCoreIrArtifactStale(defaultCoreIrSo);
  const canBuildCoreIr =
    opts.buildCoreIr !== false &&
    process.platform === 'linux' &&
    Boolean(resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir, profile.arch));
  const shouldRebuildCoreIr = Boolean(
    !opts.coreIrSo &&
      opts.buildCoreIr !== false &&
      (opts.buildCoreIr || opts.forceRebuild || (localCoreIrStale && canBuildCoreIr)),
  );
  if (localCoreIrStale && !shouldRebuildCoreIr) {
    process.stderr.write(
      `linux-sdk (${profile.arch}): warning: ${defaultCoreIrSo} is older than compiler/core-ir sources (re-run with --build-core-ir / --force-rebuild)\n`,
    );
  }
  let coreIrSo = shouldRebuildCoreIr
    ? null
    : ([opts.coreIrSo, envCoreIrSo, defaultCoreIrSo].find((candidate) => candidate && existsSync(candidate)) ?? null);
  if ((!coreIrSo || shouldRebuildCoreIr) && !opts.coreIrSo && canBuildCoreIr) {
    coreIrSo = await buildLinuxCoreIrSharedLib(outRoot, opts);
  }
  if (!coreIrSo && opts.requireCoreIrSo) {
    throw new Error(`linux-sdk (${profile.arch}): libtsfg_core_ir.so not found (pass --core-ir-so or --build-core-ir)`);
  }
  let coreIrWasm32Target = false;
  let coreIrAArch64Target = false;
  if (coreIrSo) {
    const targetInfo = await inspectCoreIrTargets(coreIrSo);
    coreIrWasm32Target = targetInfo.coreIrWasm32Target;
    coreIrAArch64Target = targetInfo.coreIrAArch64Target;
    if (!coreIrWasm32Target && opts.requireWasmCoreIr) {
      throw new Error(
        `linux-sdk (${profile.arch}): ${coreIrSo} lacks LLVMWebAssemblyCodeGen (TSFG_HAS_LLVM_WASM_TARGET=1 required for wasm32-web AOT)`,
      );
    }
    if (!coreIrAArch64Target && opts.requireAArch64CoreIr) {
      throw new Error(
        `linux-sdk (${profile.arch}): ${coreIrSo} lacks LLVMAArch64CodeGen (TSFG_HAS_LLVM_AARCH64_TARGET=1 required for ARM64 AOT)`,
      );
    }
  }
  const coreIrHeader = path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h');
  if (!existsSync(coreIrHeader)) throw new Error(`linux-sdk (${profile.arch}): required header missing: ${coreIrHeader}`);
  return { tsfgcExe, coreIrSo, coreIrHeader, coreIrWasm32Target, coreIrAArch64Target };
}

function resolveStripExe(overrideExe = undefined, hostLlvmBinOverride = undefined) {
  const llvmDir = resolveHostLlvmBinDir(hostLlvmBinOverride);
  const candidates = [
    overrideExe,
    process.env.TSFG_LLVM_STRIP,
    llvmDir ? path.join(llvmDir, 'llvm-strip') : null,
    'llvm-strip',
    'strip',
  ].filter(Boolean);
  for (const c of candidates) {
    if (c === 'llvm-strip' || c === 'strip') {
      const probe = spawnSync(c, ['--version'], { windowsHide: true });
      if (probe.status === 0) return c;
    } else if (existsSync(c)) {
      return c;
    }
  }
  return null;
}

function stripElfFilesBestEffort(filePaths, opts = {}) {
  if (opts.stripBinaries === false) return { stripped: 0, tool: null };
  const stripExe = resolveStripExe(opts.stripExe, opts.hostLlvmBinDir);
  if (!stripExe) return { stripped: 0, tool: null };
  let stripped = 0;
  for (const fp of filePaths) {
    if (!fp || !existsSync(fp)) continue;
    const isShared = fp.endsWith('.so');
    const args = (isShared || opts.stripUnneeded) ? ['--strip-unneeded', fp] : ['--strip-debug', fp];
    const r = spawnSync(stripExe, args, { windowsHide: true, maxBuffer: 8 * 1024 * 1024 });
    if (r.status === 0) stripped++;
  }
  return { stripped, tool: stripExe };
}

/**
 * Reject any Node.js runtime, Node launcher, or product `.mjs`/`.cjs` script in the staged SDK.
 */
function auditZeroNodeSdkFiles(sdkFiles) {
  const nodeFiles = sdkFiles.filter((rel) => /(^|\/)node(\.exe)?$/i.test(rel) || rel.startsWith('toolchain/node/'));
  const scriptFiles = sdkFiles.filter((rel) => /\.(mjs|cjs)$/i.test(rel));
  const launcherFiles = sdkFiles.filter((rel) => /^bin\/tsfgc\.(cmd|bat|ps1)$/i.test(rel));
  const violations = [...new Set([...nodeFiles, ...scriptFiles, ...launcherFiles])].sort();
  return {
    ok: violations.length === 0,
    nodeBinaries: nodeFiles.length,
    productScripts: scriptFiles.length,
    violations,
  };
}

async function stageLinuxDocsAndExamples(sdkDir, profile) {
  const docsDst = path.join(sdkDir, 'docs');
  const examplesHelloDst = path.join(sdkDir, 'examples', 'hello');
  const examplesCHostDst = path.join(sdkDir, 'examples', 'c-host');
  const flagshipSrc = path.join(REPO_ROOT, 'examples', 'flagship-swarm-sim');
  const flagshipDst = path.join(sdkDir, 'examples', 'flagship-swarm-sim');

  await Promise.all([
    mkdir(docsDst, { recursive: true }),
    mkdir(examplesHelloDst, { recursive: true }),
    mkdir(examplesCHostDst, { recursive: true }),
  ]);

  const ops = [
    writeFile(path.join(sdkDir, 'README.md'), renderLinuxSdkReadmeMd(profile), 'utf8'),
    writeFile(path.join(examplesHelloDst, 'hello.ts'), EXAMPLE_HELLO_TS, 'utf8'),
    writeFile(path.join(examplesCHostDst, 'main.c'), EXAMPLE_C_HOST_C, 'utf8'),
  ];

  const copiedDocs = [];
  for (const docFile of SDK_USER_DOC_FILES) {
    const src = path.join(REPO_ROOT, 'docs', 'sdk', docFile);
    if (!existsSync(src)) {
      throw new Error(`linux-sdk: required user doc missing: ${src}`);
    }
    ops.push(cp(src, path.join(docsDst, docFile), { dereference: true }));
    copiedDocs.push(docFile);
  }

  if (!existsSync(flagshipSrc)) {
    throw new Error(`linux-sdk: required flagship example missing: ${flagshipSrc}`);
  }
  ops.push(
    cp(flagshipSrc, flagshipDst, {
      recursive: true,
      dereference: true,
      filter: (src) => {
        const base = path.basename(src);
        return base !== 'dist' && base !== '.tsfg-cache' && base !== '.tmp';
      },
    }),
  );

  await Promise.all(ops);

  const stagedTsconfigPath = path.join(flagshipDst, 'tsconfig.json');
  if (existsSync(stagedTsconfigPath)) {
    const rawTsconfig = await readFile(stagedTsconfigPath, 'utf8');
    await writeFile(
      stagedTsconfigPath,
      rawTsconfig.replace('../../compiler/stdlib/tsfg-prelude.d.ts', '../../stdlib/tsfg-prelude.d.ts'),
      'utf8',
    );
  }
  for (const rel of REQUIRED_FLAGSHIP_EXAMPLE_FILES) {
    if (!existsSync(path.join(sdkDir, ...rel.split('/')))) {
      throw new Error(`linux-sdk: required flagship example file missing from staged SDK: ${rel}`);
    }
  }

  return { included: true, docFiles: copiedDocs, flagshipExampleFiles: REQUIRED_FLAGSHIP_EXAMPLE_FILES.length };
}

async function listFilesRecursive(dir, relBase = '') {
  const entries = await readdir(dir, { withFileTypes: true });
  const out = [];
  for (const e of entries) {
    const rel = relBase ? `${relBase}/${e.name}` : e.name;
    const full = path.join(dir, e.name);
    const st = await lstat(full);
    if (st.isSymbolicLink()) {
      throw new Error(`linux-sdk: symlink forbidden in staged release bundle: ${rel}`);
    }
    if (st.isDirectory()) {
      out.push(...(await listFilesRecursive(full, rel)));
    } else if (st.isFile()) {
      if (st.nlink > 1) {
        throw new Error(`linux-sdk: hardlink forbidden in staged release bundle (nlink=${st.nlink}): ${rel}`);
      }
      out.push(rel);
    }
  }
  return out.sort();
}

/**
 * Emit a self-contained ~4 KB ELF64 (`<= GLIBC_2.36`) trampoline executable for `x64` or `arm64`
 * that invokes sibling `ld.lld` with `argv[0] = argv0Name` (`"wasm-ld"` or `"ld64.lld"`).
 * Avoids tar symlinks/hardlinks while avoiding duplicating the ~190 MB multi-call `lld` binary.
 */
async function buildLldTrampoline(outPath, argv0Name, profile, opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const safeName = argv0Name.replace(/[^a-z0-9]/gi, '_');
  const tmpDir = await mkdtemp(path.join(resolveTempDir(), `tsfg-${safeName}-trampoline-`));
  try {
    const srcPath = path.join(tmpDir, `${safeName}_trampoline.c`);
    await writeFile(srcPath, renderLldTrampolineC(argv0Name), 'utf8');
    const r = spawnSync(
      zigExe,
      [
        'cc',
        '-target',
        profile.zigTarget,
        ...(profile.zigCpu ? [`-mcpu=${profile.zigCpu}`] : []),
        '-Os',
        '-s',
        srcPath,
        '-o',
        outPath,
      ],
      { windowsHide: true, maxBuffer: 8 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) {
      throw new Error(`zig cc ${argv0Name} (${profile.arch}) trampoline failed:\n${r.stderr.toString('utf8')}`);
    }
    await chmod(outPath, 0o755);
  } finally {
    await rm(tmpDir, { recursive: true, force: true });
  }
}

function sameRealFile(a, b) {
  try {
    return realpathSync(a) === realpathSync(b);
  } catch {
    return false;
  }
}

/**
 * Assemble the optional companion Linux (`x64` or `arm64`) AOT toolchain package
 * (`tsfg-aot-toolchain-linux-{x64,arm64}`) containing LLD (`ld.lld`, 4 KB `wasm-ld` & `ld64.lld`
 * ELF64 trampolines, `llvm-objcopy`, `llvm-objdump`) with zero symlinks/hardlinks so both Linux x64
 * and Linux ARM64 hosts can link Linux ELF64, Android 16 KB ELF64, ad-hoc signed macOS `hot-dylib`,
 * and `wasm32-web` out of the box.
 */
export async function buildLinuxAotToolchain(outDir, opts = {}) {
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const version = opts.version ?? '1.0.0';
  const tcDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), profile.aotToolchainName));
  await rm(tcDir, { recursive: true, force: true });
  const llvmBinDst = path.join(tcDir, 'toolchain', 'llvm', 'bin');
  await mkdir(llvmBinDst, { recursive: true });

  const llvmBinSrc = resolveLlvmBinDir(opts.llvmBinDir, profile.arch);
  const hostMatchesTarget = (process.arch === 'arm64' && profile.arch === 'arm64') || (process.arch === 'x64' && profile.arch === 'x64');
  const resolveTool = (name, fallbackPath = null) => {
    if (llvmBinSrc && existsSync(path.join(llvmBinSrc, name))) return path.join(llvmBinSrc, name);
    if (hostMatchesTarget && fallbackPath && path.isAbsolute(fallbackPath) && existsSync(fallbackPath)) return fallbackPath;
    if (hostMatchesTarget) {
      const w = spawnSync('which', [name], { windowsHide: true });
      if (w.status === 0) {
        const p = w.stdout.toString('utf8').trim();
        if (p && existsSync(p)) return p;
      }
    }
    return null;
  };

  const ldLld = resolveTool('ld.lld');
  if (!ldLld) {
    throw new Error(`linux-aot-toolchain (${profile.arch}): ld.lld not found (pass --llvm-bin or stage ${profile.llvmCacheName})`);
  }
  const wasmLd = resolveTool('wasm-ld', hostMatchesTarget ? resolveWasmLdExe() : null);
  const ld64Lld = resolveTool('ld64.lld');
  const objcopy = resolveTool('llvm-objcopy', hostMatchesTarget ? resolveLlvmObjcopyExe() : null);
  const objdump = resolveTool('llvm-objdump', hostMatchesTarget ? resolveLlvmObjdumpExe() : null);

  const requireWasmTools = opts.requireWasmTools !== false;
  if (requireWasmTools && !wasmLd) {
    throw new Error(`linux-aot-toolchain (${profile.arch}): wasm-ld not found (pass --llvm-bin or stage ${profile.llvmCacheName})`);
  }
  if (requireWasmTools && !objcopy) {
    throw new Error(`linux-aot-toolchain (${profile.arch}): llvm-objcopy not found (pass --llvm-bin or stage ${profile.llvmCacheName})`);
  }

  const ldLldDst = path.join(llvmBinDst, 'ld.lld');
  const wasmLdDst = path.join(llvmBinDst, 'wasm-ld');
  const ld64LldDst = path.join(llvmBinDst, 'ld64.lld');
  const objcopyDst = path.join(llvmBinDst, 'llvm-objcopy');
  const objdumpDst = path.join(llvmBinDst, 'llvm-objdump');

  const copies = [
    cp(ldLld, ldLldDst, { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(tcDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(tcDir, 'NOTICE')),
  ];
  if (objcopy) copies.push(cp(objcopy, objcopyDst, { dereference: true }));
  if (objdump) copies.push(cp(objdump, objdumpDst, { dereference: true }));

  const stripTargets = [
    ldLldDst,
    ...(objcopy ? [objcopyDst] : []),
    ...(objdump ? [objdumpDst] : []),
  ];

  let wasmLdStaged = false;
  let wasmLdMode = null;
  let ld64LldStaged = false;
  let ld64LldMode = null;

  const isMultiCallLld = (() => {
    try {
      return path.basename(realpathSync(ldLld)) === 'lld';
    } catch {
      return false;
    }
  })();

  const needWasmTrampoline = Boolean(wasmLd && sameRealFile(wasmLd, ldLld));
  const needLd64Trampoline = Boolean((ld64Lld && sameRealFile(ld64Lld, ldLld)) || (!ld64Lld && isMultiCallLld));

  if (wasmLd && !needWasmTrampoline) {
    copies.push(cp(wasmLd, wasmLdDst, { dereference: true }));
    stripTargets.push(wasmLdDst);
    wasmLdStaged = true;
    wasmLdMode = 'standalone';
  }
  if (ld64Lld && !needLd64Trampoline) {
    copies.push(cp(ld64Lld, ld64LldDst, { dereference: true }));
    stripTargets.push(ld64LldDst);
    ld64LldStaged = true;
    ld64LldMode = 'standalone';
  }

  await Promise.all(copies);

  if (needWasmTrampoline) {
    await buildLldTrampoline(wasmLdDst, 'wasm-ld', profile, opts);
    wasmLdStaged = true;
    wasmLdMode = 'elf64-trampoline';
  }
  if (needLd64Trampoline) {
    await buildLldTrampoline(ld64LldDst, 'ld64.lld', profile, opts);
    ld64LldStaged = true;
    ld64LldMode = 'elf64-trampoline';
  }

  stripElfFilesBestEffort(stripTargets, { ...opts, stripUnneeded: true });
  const stagedElfBinaries = [
    ldLldDst,
    ...(wasmLdStaged ? [wasmLdDst] : []),
    ...(ld64LldStaged ? [ld64LldDst] : []),
    ...(objcopy ? [objcopyDst] : []),
    ...(objdump ? [objdumpDst] : []),
  ];
  for (const binPath of stagedElfBinaries) {
    if (existsSync(binPath)) await chmod(binPath, 0o755);
  }

  const elfDepAudit = await auditLinuxElf64Binaries(stagedElfBinaries, {
    arch: profile.arch,
    maxGlibc: opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE,
  });
  if (!elfDepAudit.ok) {
    throw new Error(`linux-aot-toolchain (${profile.arch}): ELF64/GLIBC audit failed: ${JSON.stringify(elfDepAudit.violations)}`);
  }
  const elfAudits = elfDepAudit.binaries.map(({ fullPath: _fp, ...rest }) => rest);

  const files = await listFilesRecursive(tcDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(files);
  if (!zeroNodeAudit.ok) {
    throw new Error(`linux-aot-toolchain (${profile.arch}): zero-Node violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
  }
  const entries = [];
  let totalBytes = 0;
  for (const rel of files) {
    const raw = await readFile(path.join(tcDir, rel));
    totalBytes += raw.length;
    entries.push({
      path: rel,
      bytes: raw.length,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const hostDepMap = new Map();
  for (const audit of elfAudits) {
    for (const dep of audit.needed ?? []) {
      if (dep === 'libxml2.so.2' || dep.startsWith('libxml2.so')) {
        if (!hostDepMap.has(dep)) hostDepMap.set(dep, new Set());
        hostDepMap.get(dep).add(audit.path);
      }
    }
  }
  const hostRuntimeDependencies = [...hostDepMap.entries()]
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([soname, reqSet]) => ({
      notes: 'System package dependency of prebuilt LLVM tools (not bundled because Debian libxml2 links ~30 MB libicudata; install libxml2 on host)',
      requiredBy: [...reqSet].sort(),
      soname,
    }));

  const manifest = {
    components: {
      ld64Lld: ld64LldStaged,
      ...(ld64LldMode ? { ld64LldMode } : {}),
      ldLld: true,
      llvmObjcopy: Boolean(objcopy),
      llvmObjdump: Boolean(objdump),
      wasmLd: wasmLdStaged,
      ...(wasmLdMode ? { wasmLdMode } : {}),
    },
    contractSetId: contractSetId(),
    elfBinaryAudits: elfAudits,
    fileCount: entries.length,
    files: entries,
    glibcBaseline: elfDepAudit.maxGlibcBaseline,
    hostRuntimeDependencies,
    packageKind: 'aot-toolchain',
    sdkName: profile.aotToolchainName,
    target: profile.targetObj,
    totalBytes,
    version,
    zeroNodeAudit: { nodeBinaries: zeroNodeAudit.nodeBinaries, productScripts: zeroNodeAudit.productScripts },
  };
  await writeFile(path.join(tcDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  let archivePath = null;
  let archiveBytes = 0;
  if (opts.archivePath) {
    archivePath = path.resolve(opts.archivePath);
    await mkdir(path.dirname(archivePath), { recursive: true });
    createTarGzArchive(tcDir, archivePath, `linux-aot-toolchain-${profile.arch}`);
    archiveBytes = (await readFile(archivePath)).length;
  }

  return {
    toolchainDir: tcDir,
    manifest,
    archivePath,
    archiveBytes,
    elfDepAudit,
    elfAudits,
    digest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

export async function buildLinuxX64AotToolchain(outDir, opts = {}) {
  return buildLinuxAotToolchain(outDir, { ...opts, arch: 'x64' });
}

export async function buildLinuxArm64AotToolchain(outDir, opts = {}) {
  return buildLinuxAotToolchain(outDir, { ...opts, arch: 'arm64' });
}

/**
 * Assemble a complete standalone lightweight Linux (`x64` or `arm64`) GNU Product SDK in `outDir`.
 */
export async function buildLinuxProductSdk(outDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const profile = resolveLinuxArchProfile(opts.arch ?? 'x64');
  const version = opts.version ?? '1.0.0';
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), profile.sdkName));
  await rm(sdkDir, { recursive: true, force: true });
  for (const sub of ['bin', 'lib', 'include', 'stdlib', 'tooling', 'contracts']) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  for (const rel of REQUIRED_RUNTIME_VM_SOURCES) {
    if (!existsSync(path.join(REPO_ROOT, rel))) {
      throw new Error(`linux-sdk: required VM runtime source missing: ${rel}`);
    }
  }
  const archOpts = { ...opts, arch: profile.arch };
  const bins = await ensureLinuxRuntimeArtifacts(archOpts);
  const compiler = await ensureLinuxCompilerArtifacts(archOpts);

  const binaryCopies = [
    cp(compiler.tsfgcExe, path.join(sdkDir, 'bin', 'tsfgc'), { dereference: true }),
    cp(bins.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime'), { dereference: true }),
    cp(bins.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm'), { dereference: true }),
    cp(bins.frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend'), { dereference: true }),
    cp(bins.runtimeLib, path.join(sdkDir, 'lib', 'libtsfg_runtime.a'), { dereference: true }),
    cp(bins.runtimeSo, path.join(sdkDir, 'lib', 'libtsfg_runtime.so'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(sdkDir, 'include', 'tsfg_val_helpers.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'extras'), path.join(sdkDir, 'include', 'extras'), { recursive: true, dereference: true }),
    cp(compiler.coreIrHeader, path.join(sdkDir, 'include', 'tsfg_core_ir.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE'), { dereference: true }),
  ];
  if (compiler.coreIrSo) {
    binaryCopies.push(cp(compiler.coreIrSo, path.join(sdkDir, 'bin', 'libtsfg_core_ir.so'), { dereference: true }));
  }
  await Promise.all(binaryCopies);

  stripElfFilesBestEffort(
    [
      path.join(sdkDir, 'bin', 'tsfgc'),
      path.join(sdkDir, 'bin', 'tsfg-runtime'),
      path.join(sdkDir, 'bin', 'tsfg-vm'),
      path.join(sdkDir, 'lib', 'libtsfg_runtime.a'),
      path.join(sdkDir, 'lib', 'libtsfg_runtime.so'),
      ...(compiler.coreIrSo ? [path.join(sdkDir, 'bin', 'libtsfg_core_ir.so')] : []),
    ],
    archOpts,
  );

  const descriptors = await stageNativeBuildDescriptors(sdkDir, {
    platform: 'linux',
    arch: profile.arch,
    version,
  });

  await Promise.all([
    cp(path.join(REPO_ROOT, 'tooling', 'vscode-tsfg'), path.join(sdkDir, 'tooling', 'vscode-tsfg'), { recursive: true, dereference: true }),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true, dereference: true }),
  ]);
  for (const rel of REQUIRED_SDK_TOOLING_FILES) {
    if (!existsSync(path.join(sdkDir, ...rel.split('/')))) {
      throw new Error(`linux-sdk: required tooling file missing from staged SDK: ${rel}`);
    }
  }
  const stagedHeaderText = await readFile(path.join(sdkDir, 'include', 'tsfg_runtime.h'), 'utf8');
  for (const sym of REQUIRED_HEADER_SYMBOLS) {
    if (!stagedHeaderText.includes(sym)) {
      throw new Error(`linux-sdk: staged include/tsfg_runtime.h missing required symbol: ${sym}`);
    }
  }
  for (const extra of REQUIRED_EXTRAS_HEADERS) {
    if (!existsSync(path.join(sdkDir, 'include', 'extras', extra))) {
      throw new Error(`linux-sdk: staged include/extras/${extra} missing`);
    }
  }
  const stagedValHelpersText = await readFile(path.join(sdkDir, 'include', 'tsfg_val_helpers.h'), 'utf8');
  for (const sym of REQUIRED_VAL_HELPERS_SYMBOLS) {
    if (!stagedValHelpersText.includes(sym)) {
      throw new Error(`linux-sdk: staged include/tsfg_val_helpers.h missing required symbol: ${sym}`);
    }
  }
  const stagedCoreIrHeaderText = await readFile(path.join(sdkDir, 'include', 'tsfg_core_ir.h'), 'utf8');
  for (const sym of REQUIRED_CORE_IR_HEADER_SYMBOLS) {
    if (!stagedCoreIrHeaderText.includes(sym)) {
      throw new Error(`linux-sdk: staged include/tsfg_core_ir.h missing required symbol: ${sym}`);
    }
  }
  const stagedPreludeText = await readFile(path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts'), 'utf8');
  for (const sym of REQUIRED_PRELUDE_SYMBOLS) {
    if (!stagedPreludeText.includes(sym)) {
      throw new Error(`linux-sdk: staged stdlib/tsfg-prelude.d.ts missing required symbol: ${sym}`);
    }
  }

  const docsInfo = await stageLinuxDocsAndExamples(sdkDir, profile);

  // ELF64 binary dependency closure + R13 Debian 12 GLIBC baseline (`<= GLIBC_2.36`) + x86-64-v2 ISA audit (x64)
  const shippingElfRuntimeBinaries = [
    path.join(sdkDir, 'bin', 'tsfg-runtime'),
    path.join(sdkDir, 'bin', 'tsfg-vm'),
    path.join(sdkDir, 'lib', 'libtsfg_runtime.so'),
  ];
  const elfDepAudit = await auditLinuxElf64Binaries(
    [
      ...shippingElfRuntimeBinaries,
      path.join(sdkDir, 'bin', 'tsfg-frontend'),
      path.join(sdkDir, 'bin', 'tsfgc'),
      ...(compiler.coreIrSo ? [path.join(sdkDir, 'bin', 'libtsfg_core_ir.so')] : []),
    ],
    { arch: profile.arch, maxGlibc: opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE },
  );
  if (!elfDepAudit.ok) {
    throw new Error(`linux-sdk (${profile.arch}): ELF64/GLIBC audit failed: ${JSON.stringify(elfDepAudit.violations)}`);
  }
  const elfAudits = elfDepAudit.binaries.map(({ fullPath: _fp, ...rest }) => rest);

  const isaAudit = opts.auditIsa === false
    ? null
    : profile.arch === 'x64'
      ? auditShippingRuntimeIsaBaseline(shippingElfRuntimeBinaries, { objdumpExe: opts.objdumpExe })
      : profile.arch === 'arm64'
        ? auditShippingRuntimeAArch64IsaBaseline(shippingElfRuntimeBinaries, { objdumpExe: opts.objdumpExe })
        : null;
  if (isaAudit && !isaAudit.ok) {
    throw new Error(`linux-sdk (${profile.arch}): ${isaAudit.isaBaseline} ISA baseline violation: ${JSON.stringify(isaAudit.violations)}`);
  }

  const archiveAudits = await Promise.all([
    inspectUnixStaticArchive(path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
  ]);
  for (const a of archiveAudits) {
    if (!a.ok) throw new Error(`linux-sdk (${profile.arch}): archive audit failed for ${a.path}: ${JSON.stringify(a)}`);
  }

  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  const sdkFiles = await listFilesRecursive(sdkDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(sdkFiles);
  if (!zeroNodeAudit.ok) {
    throw new Error(`linux-sdk (${profile.arch}): zero-Node SDK violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
  }
  const entries = [];
  let totalBytes = 0;
  for (const rel of sdkFiles) {
    const raw = await readFile(path.join(sdkDir, rel));
    totalBytes += raw.length;
    entries.push({
      path: rel,
      bytes: raw.length,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const manifest = {
    archiveAudits: archiveAudits.map(({ path: archPath, ...rest }) => ({
      ...rest,
      path: path.isAbsolute(archPath) ? path.relative(sdkDir, archPath).replace(/\\/g, '/') : archPath,
    })),
    components: {
      coreIrAArch64Target: Boolean(compiler.coreIrAArch64Target),
      coreIrSharedLib: Boolean(compiler.coreIrSo),
      coreIrWasm32Target: Boolean(compiler.coreIrWasm32Target),
      descriptors,
      docs: docsInfo,
      sharedRuntime: true,
    },
    contractSetId: contractSetId(),
    elfBinaryAudits: elfAudits,
    fileCount: entries.length,
    files: entries,
    glibcBaseline: elfDepAudit.maxGlibcBaseline,
    ...(isaAudit ? { isaBaselineAudits: isaAudit.binaries } : {}),
    packageKind: 'sdk-lightweight',
    sbomDigest: spdxAudit.sbomDigest,
    sdkName: profile.sdkName,
    target: profile.targetObj,
    totalBytes,
    version,
    zeroNodeAudit: { nodeBinaries: zeroNodeAudit.nodeBinaries, productScripts: zeroNodeAudit.productScripts },
  };
  await writeFile(path.join(sdkDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  const provenance = signAndVerifyReleaseBundle(manifest);
  await writeFile(
    path.join(sdkDir, 'sdk-provenance.sig.json'),
    JSON.stringify(
      {
        algorithm: provenance.algorithm,
        payloadDigest: provenance.payloadDigest,
        publicKeyPem: provenance.publicKeyPem,
        signatureBase64: provenance.signatureBase64,
        signatureHex: provenance.signatureHex,
      },
      null,
      2,
    ) + '\n',
    'utf8',
  );

  let archivePath = null;
  let archiveBytes = 0;
  if (opts.archivePath) {
    archivePath = path.resolve(opts.archivePath);
    await mkdir(path.dirname(archivePath), { recursive: true });
    createTarGzArchive(sdkDir, archivePath, `linux-sdk-${profile.arch}`);
    archiveBytes = (await readFile(archivePath)).length;
  }

  return {
    sdkDir,
    archivePath,
    archiveBytes,
    manifest,
    provenance,
    elfDepAudit,
    elfAudits,
    isaAudit,
    archiveAudits,
    spdxAudit,
    sdkDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

export async function buildLinuxX64ProductSdk(outDir, opts = {}) {
  return buildLinuxProductSdk(outDir, { ...opts, arch: 'x64' });
}

export async function buildLinuxArm64ProductSdk(outDir, opts = {}) {
  return buildLinuxProductSdk(outDir, { ...opts, arch: 'arm64' });
}

function cliFlagValue(flag) {
  const idx = process.argv.indexOf(flag);
  return idx >= 0 ? process.argv[idx + 1] : undefined;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const arch = cliFlagValue('--arch') ?? 'x64';
  const profile = resolveLinuxArchProfile(arch);
  const outDir = cliFlagValue('--out');
  const archivePath = cliFlagValue('--archive');
  const tcOutDir = cliFlagValue('--aot-toolchain-out');
  const tcArchivePath = cliFlagValue('--aot-toolchain-archive');
  const sha256SumsOut = cliFlagValue('--sha256sums');
  const version = cliFlagValue('--version');
  const coreIrSo = cliFlagValue('--core-ir-so');
  const artifactDir = cliFlagValue('--artifact-dir');
  const tsGoRoot = cliFlagValue('--ts-go-root');
  const go = cliFlagValue('--go');
  const zig = cliFlagValue('--zig');
  const llvmBinDir = cliFlagValue('--llvm-bin');
  const mlirSdkDir = cliFlagValue('--mlir-sdk');
  const sysroot = cliFlagValue('--sysroot');
  const forceRebuild = process.argv.includes('--force-rebuild');
  const requireCoreIrSo = process.argv.includes('--require-core-ir');
  const buildCoreIr = process.argv.includes('--no-build-core-ir')
    ? false
    : (process.argv.includes('--build-core-ir') ? true : undefined);

  const res = await buildLinuxProductSdk(outDir, {
    arch: profile.arch,
    archivePath,
    version,
    coreIrSo,
    artifactDir,
    tsGoRoot,
    go,
    zig,
    llvmBinDir,
    mlirSdkDir,
    sysroot,
    forceRebuild,
    buildCoreIr,
    requireCoreIrSo,
    requireWasmCoreIr: requireCoreIrSo,
    requireAArch64CoreIr: requireCoreIrSo,
  });
  let tcRes = null;
  if (tcOutDir || tcArchivePath) {
    tcRes = await buildLinuxAotToolchain(tcOutDir, {
      arch: profile.arch,
      archivePath: tcArchivePath,
      version,
      llvmBinDir,
      zig,
    });
  }
  const sumTargets = [res.archivePath, tcRes?.archivePath].filter(Boolean);
  let sha256Sums = null;
  if (sha256SumsOut && sumTargets.length > 0) {
    sha256Sums = await writeSha256Sums(path.resolve(sha256SumsOut), sumTargets);
  } else if (sumTargets.length > 0) {
    sha256Sums = await writeSha256Sums(path.join(path.dirname(sumTargets[0]), 'SHA256SUMS.txt'), sumTargets);
  }

  process.stdout.write(JSON.stringify({
    status: 'ok',
    arch: profile.arch,
    version: res.manifest.version,
    target: profile.targetName,
    sdkDir: res.sdkDir,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    fileCount: res.manifest.fileCount,
    totalBytes: res.manifest.totalBytes,
    glibcBaseline: res.manifest.glibcBaseline,
    coreIrWasm32Target: res.manifest.components.coreIrWasm32Target,
    coreIrAArch64Target: res.manifest.components.coreIrAArch64Target,
    sdkDigest: res.sdkDigest,
    aotToolchain: tcRes ? {
      toolchainDir: tcRes.toolchainDir,
      archivePath: tcRes.archivePath,
      archiveBytes: tcRes.archiveBytes,
      fileCount: tcRes.manifest.fileCount,
      components: tcRes.manifest.components,
    } : null,
    sha256SumsPath: sha256Sums?.outFile ?? null,
    elfBinaries: res.elfAudits.map((a) => ({
      path: a.path,
      bytes: a.bytes,
      eMachine: a.eMachine,
      needed: a.needed,
      maxGlibcVersion: a.maxGlibcVersion,
    })),
    isaBaselineAudits: res.isaAudit?.binaries ?? [],
  }) + '\n');
}
