// SPDX-License-Identifier: MIT
// Cross-Platform Linux x86_64 GNU (`linux-x86_64-gnu`) Product SDK Packager (zero-Node layout, ECP 2026-0012 / ADR-0023):
//   Cross-compiles native ELF64 x86-64 binaries (`tsfgc`, `tsfg-runtime`, `tsfg-vm`, `tsfg-frontend`),
//   shared runtime (`libtsfg_runtime.so`), and static archive (`libtsfg_runtime.a`) directly from Windows or Linux,
//   stages the `libtsfg_core_ir.so` C-ABI compiler backend,
//   audits ELF64 headers, `DT_NEEDED` dynamic closure, R13 Debian 12 GLIBC baseline (`<= GLIBC_2.36`),
//   and strict `x86-64-v2` baseline ISA disassembly (zero VEX/EVEX/AVX/FMA leakage),
//   and emits a self-contained Linux x64 SDK layout (zero Node.js runtime, zero product `.mjs`) with docs,
//   examples, SPDX 2.3 SBOM, SHA-256 manifest, and Ed25519 provenance.
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { chmod, cp, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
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
  'runtime/vm/predecode.zig',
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

const LINUX_SDK_README_MD = `<!-- SPDX-License-Identifier: MIT -->

# tsfg Linux x64 Binary SDK

Self-contained lightweight Linux x64 (\`linux-x86_64-gnu\`, baseline \`x86-64-v2\`, Debian 12 \`<= GLIBC_${R13_LINUX_GLIBC_BASELINE}\`) binary distribution for **tsfg (TypeScript for Games)**.

## Contents

- \`bin/\` — \`tsfgc\`, \`tsfg-frontend\`, \`libtsfg_core_ir.so\`, \`tsfg-runtime\`, \`tsfg-vm\`
- \`lib/\` — \`libtsfg_runtime.a\`, \`libtsfg_runtime.so\`, \`lib/pkgconfig/tsfg.pc\`
- \`cmake/\` — \`tsfgConfig.cmake\`, \`tsfgConfigVersion.cmake\`
- \`zig/\` — \`tsfg_sdk.zig\` Zig 0.16 integration helper
- \`include/\` — \`tsfg_runtime.h\` public C/C++ host & AOT ABI header, \`tsfg_val_helpers.h\` C99/C++ TsfgVal & ScopedShadowFrame helpers, \`tsfg_core_ir.h\` compiler toolchain embedding ABI header
- \`stdlib/\` — \`tsfg-prelude.d.ts\` built-in language type & marker declarations
- \`tooling/vscode-tsfg/\` — VS Code extension (native \`tsfgc lsp\` / \`tsfgc dap\` over stdio)
- \`contracts/\` — registered contract schemas and specifications
- \`docs/\` — user documentation ([Documentation Index](docs/README.md))
- \`examples/\` — runnable TypeScript (\`examples/hello/hello.ts\`), C host (\`examples/c-host/main.c\`), and 100k-entity swarm showcase (\`examples/flagship-swarm-sim/\`)
- \`sdk-manifest.json\`, \`sdk-provenance.sig.json\`, \`spdx-sbom.json\`, \`LICENSE\`, \`NOTICE\`

For AOT native and WebAssembly linking (\`--emit tbc,hot-so\` / \`tsfgc aot\` / \`--target wasm32-web\`), extract the companion \`tsfg-aot-toolchain-linux-x64\` archive (providing \`ld.lld\`, \`wasm-ld\`, \`llvm-objcopy\`, and \`llvm-objdump\`) next to this directory or set \`TSFG_AOT_TOOLCHAIN_DIR\`.
`;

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

const WASM_LD_TRAMPOLINE_C = `/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc <= 0 || !argv || !argv[0]) {
    fprintf(stderr, "wasm-ld: missing argv[0]\\n");
    return 127;
  }
  char self[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", self, sizeof(self) - 1);
  if (n <= 0 || (size_t)n >= sizeof(self) - 1) {
    fprintf(stderr, "wasm-ld: failed to resolve /proc/self/exe\\n");
    return 127;
  }
  self[n] = '\\0';
  char *slash = strrchr(self, '/');
  if (!slash) {
    fprintf(stderr, "wasm-ld: invalid executable path\\n");
    return 127;
  }
  size_t dir_len = (size_t)(slash - self + 1);
  const char *target = "ld.lld";
  size_t target_len = strlen(target);
  if (dir_len + target_len + 1 > sizeof(self)) {
    fprintf(stderr, "wasm-ld: path too long\\n");
    return 127;
  }
  memcpy(self + dir_len, target, target_len + 1);
  argv[0] = (char *)"wasm-ld";
  execv(self, argv);
  fprintf(stderr, "wasm-ld: failed to exec %s: %s\\n", self, strerror(errno));
  return 127;
}
`;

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

function resolveLlvmBinDir(overrideDir = undefined) {
  const candidates = [
    overrideDir,
    process.env.TSFG_LOCKED_LLVM,
    process.env.TSFG_MLIR_SDK_DIR ? path.join(process.env.TSFG_MLIR_SDK_DIR, 'bin') : null,
    cachedTsfgToolsPath('llvm', 'bin'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c)) return path.resolve(c);
  }
  return null;
}

function resolveMlirSdkDir(overrideDir = undefined, llvmBinOverride = undefined) {
  const llvmBin = resolveLlvmBinDir(llvmBinOverride);
  const candidates = [
    overrideDir,
    llvmBinOverride ? path.resolve(llvmBinOverride, '..') : null,
    process.env.TSFG_MLIR_SDK_DIR,
    llvmBin ? path.resolve(llvmBin, '..') : null,
    cachedTsfgToolsPath('llvm'),
  ].filter(Boolean);
  for (const c of candidates) {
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

function resolveDebianSysroot(overrideDir = undefined) {
  const candidates = [
    overrideDir,
    process.env.TSFG_DEBIAN_SYSROOT,
    process.env.TSFG_SYSROOT_DIR,
    cachedTsfgToolsPath('debian-sysroot'),
  ].filter(Boolean);
  for (const c of candidates) {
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
 * Inspect a compiled `libtsfg_core_ir.so` binary to confirm `LLVMWebAssemblyCodeGen`
 * (`TSFG_HAS_LLVM_WASM_TARGET=1`) is linked in for out-of-the-box `wasm32-web` AOT.
 * @param {string} coreIrSoPath
 */
export async function inspectCoreIrWasm32Support(coreIrSoPath) {
  const raw = await readFile(coreIrSoPath);
  const hasTargetInfo = raw.indexOf(Buffer.from('WebAssembly 32-bit', 'ascii')) !== -1;
  const hasCodeGenPass = raw.indexOf(Buffer.from('WebAssembly Argument Move', 'ascii')) !== -1;
  return {
    hasTargetInfo,
    hasCodeGenPass,
    supported: hasTargetInfo && hasCodeGenPass,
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

/**
 * Cross-compile all Linux x86_64 GNU native artifacts (`tsfg-runtime`, `tsfg-vm`,
 * `libtsfg_runtime.a`, `libtsfg_runtime.so`, and Go `tsfg-frontend`).
 */
export async function ensureLinuxRuntimeArtifacts(opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const outRoot = path.resolve(
    opts.artifactDir ??
      process.env.TSFG_LINUX_BUILD_DIR ??
      path.join(process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build'), 'linux-x64'),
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
      '-Dtarget=x86_64-linux-gnu.2.36',
      '-Dcpu=x86_64_v2',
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
    if (r.status !== 0) throw new Error(`linux-sdk: zig build runtime artifacts failed:\n${r.stderr.toString('utf8')}`);
  } else if (needsZigBuild) {
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeLib)) {
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fPIC', '-fno-lto', '-lc', `-femit-bin=${runtimeLib}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build libtsfg_runtime.a failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeSo)) {
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-dynamic', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fPIC', '-fno-lto', '-lc', `-femit-bin=${runtimeSo}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build libtsfg_runtime.so failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(vmExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-vm-cli.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fno-lto', '-lc', `-femit-bin=${vmExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build tsfg-vm failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-runtime-cli.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fno-lto', '-lc', `-femit-bin=${runtimeExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build tsfg-runtime failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (!existsSync(frontendExe) || opts.forceRebuild) {
    const goRoot = resolveTsFrontendGoRoot(opts.tsGoRoot);
    if (goRoot) {
      const goExe = resolveGoExe(opts.go);
      const buildRoot = process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build');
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
            GOARCH: 'amd64',
            GOAMD64: 'v2',
            CGO_ENABLED: '0',
            GOTOOLCHAIN: process.env.GOTOOLCHAIN ?? 'local',
            GOCACHE: goBuildCache,
            GOMODCACHE: goModCache,
          },
        },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: Go tsfg-frontend cross-build failed:\n${r.stderr.toString('utf8')}`);
    } else if (!existsSync(frontendExe)) {
      throw new Error('linux-sdk: tsfg-frontend Linux binary not found and sibling typescript/tsc source absent');
    }
  }

  return { vmExe, runtimeExe, runtimeLib, runtimeSo, frontendExe };
}

/**
 * Configure and build `compiler/core-ir` (`tsfg_core_ir` -> `libtsfg_core_ir.so`) on Linux hosts
 * using the locked LLVM/MLIR SDK (with `LLVMWebAssemblyCodeGen` -> `TSFG_HAS_LLVM_WASM_TARGET=1`)
 * and Debian 12 Bookworm sysroot (`<= GLIBC_2.36`, `<= GLIBCXX_3.4.30`, `x86-64-v2`).
 */
async function buildLinuxCoreIrSharedLib(outRoot, opts = {}) {
  const mlirSdkDir = resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir);
  if (!mlirSdkDir) {
    throw new Error('linux-sdk: cannot build libtsfg_core_ir.so without an LLVM/MLIR SDK (set TSFG_MLIR_SDK_DIR)');
  }
  const llvmBin = path.join(mlirSdkDir, 'bin');
  const clang = path.join(llvmBin, 'clang');
  const clangxx = path.join(llvmBin, 'clang++');
  const llvmAr = path.join(llvmBin, 'llvm-ar');
  const llvmRanlib = path.join(llvmBin, 'llvm-ranlib');
  const sysroot = resolveDebianSysroot(opts.sysroot);
  const coreIrSrc = path.join(REPO_ROOT, 'compiler', 'core-ir');
  const buildDir = path.join(outRoot, 'core-ir-build');
  if (opts.forceRebuild || opts.buildCoreIr) {
    await Promise.all([
      rm(path.join(buildDir, 'CMakeCache.txt'), { force: true }),
      rm(path.join(buildDir, 'CMakeFiles'), { recursive: true, force: true }),
    ]);
  }
  await mkdir(buildDir, { recursive: true });

  const gccInstallDir = sysroot && existsSync(path.join(sysroot, 'usr', 'lib', 'gcc', 'x86_64-linux-gnu', '12'))
    ? path.join(sysroot, 'usr', 'lib', 'gcc', 'x86_64-linux-gnu', '12')
    : null;
  const targetFlags = [
    '--target=x86_64-linux-gnu',
    '-march=x86-64-v2',
    '-mno-avx',
    ...(gccInstallDir ? [`--gcc-install-dir=${gccInstallDir}`] : []),
  ].join(' ');
  const linkerFlags = [
    '-fuse-ld=lld',
    ...(gccInstallDir ? [`--gcc-install-dir=${gccInstallDir}`] : []),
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
  if (sysroot) {
    cmakeArgs.push(
      `-DCMAKE_SYSROOT=${sysroot}`,
      `-DCMAKE_FIND_ROOT_PATH=${sysroot}`,
      '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY',
      '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY',
      '-DCMAKE_IGNORE_PATH=/usr/lib/x86_64-linux-gnu/cmake;/usr/local/lib/cmake',
    );
    const libzStatic = path.join(sysroot, 'usr', 'lib', 'x86_64-linux-gnu', 'libz.a');
    if (existsSync(libzStatic)) {
      cmakeArgs.push(
        `-DZLIB_LIBRARY=${libzStatic}`,
        `-DZLIB_INCLUDE_DIR=${path.join(sysroot, 'usr', 'include')}`,
      );
    }
    const libzstdStatic = path.join(sysroot, 'usr', 'lib', 'x86_64-linux-gnu', 'libzstd.a');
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
    throw new Error(`linux-sdk: cmake configure compiler/core-ir failed:\n${cfg.stderr.toString('utf8')}`);
  }
  const jobs = String(Math.max(1, os.cpus().length));
  const bld = spawnSync('cmake', ['--build', buildDir, '--target', 'tsfg_core_ir', '-j', jobs], {
    cwd: REPO_ROOT,
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (bld.status !== 0) {
    throw new Error(`linux-sdk: cmake build tsfg_core_ir failed:\n${bld.stderr.toString('utf8')}`);
  }
  const builtSo = path.join(buildDir, 'lib', 'libtsfg_core_ir.so');
  if (!existsSync(builtSo)) {
    throw new Error(`linux-sdk: built libtsfg_core_ir.so missing at ${builtSo}`);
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
 * Cross-compile the native Zig master CLI (`tsfgc`) for Linux x86_64 GNU and resolve (or build)
 * the `libtsfg_core_ir.so` C-ABI compiler backend plus its `include/tsfg_core_ir.h` header.
 */
export async function ensureLinuxCompilerArtifacts(opts = {}) {
  const outRoot = path.resolve(
    opts.artifactDir ??
      process.env.TSFG_LINUX_BUILD_DIR ??
      path.join(process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build'), 'linux-x64'),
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
        '-Dtarget=x86_64-linux-gnu.2.36',
        '-Dcpu=x86_64_v2',
        '-Dflat=true',
        '--release=safe',
        '--prefix', outRoot,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ],
      { cwd: tsfgcSrcDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) throw new Error(`linux-sdk: zig build tooling/tsfgc failed:\n${r.stderr.toString('utf8')}`);
  }
  if (!existsSync(tsfgcExe)) {
    throw new Error('linux-sdk: native tsfgc Linux binary not found and tooling/tsfgc/build.zig absent');
  }

  const defaultCoreIrSo = path.join(outRoot, 'libtsfg_core_ir.so');
  const explicitCoreIrSo = opts.coreIrSo || process.env.TSFG_LINUX_CORE_IR_SO || null;
  const localCoreIrStale = !explicitCoreIrSo && existsSync(defaultCoreIrSo) && isCoreIrArtifactStale(defaultCoreIrSo);
  const canBuildCoreIr = opts.buildCoreIr !== false && process.platform === 'linux' && Boolean(resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir));
  const shouldRebuildCoreIr = Boolean(
    !opts.coreIrSo &&
      opts.buildCoreIr !== false &&
      (opts.buildCoreIr || opts.forceRebuild || (localCoreIrStale && canBuildCoreIr)),
  );
  if (localCoreIrStale && !shouldRebuildCoreIr) {
    process.stderr.write(
      `linux-sdk: warning: ${defaultCoreIrSo} is older than compiler/core-ir sources (re-run with --build-core-ir / --force-rebuild or pass TSFG_LINUX_CORE_IR_SO)\n`,
    );
  }
  let coreIrSo = shouldRebuildCoreIr
    ? null
    : ([opts.coreIrSo, process.env.TSFG_LINUX_CORE_IR_SO, defaultCoreIrSo]
      .find((candidate) => candidate && existsSync(candidate)) ?? null);
  if ((!coreIrSo || shouldRebuildCoreIr) && !opts.coreIrSo && canBuildCoreIr) {
    coreIrSo = await buildLinuxCoreIrSharedLib(outRoot, opts);
  }
  if (!coreIrSo && opts.requireCoreIrSo) {
    throw new Error('linux-sdk: libtsfg_core_ir.so not found (set TSFG_LINUX_CORE_IR_SO or cross-build compiler/core-ir)');
  }
  let coreIrWasm32Target = false;
  if (coreIrSo) {
    const wasmInfo = await inspectCoreIrWasm32Support(coreIrSo);
    coreIrWasm32Target = wasmInfo.supported;
    if (!coreIrWasm32Target && opts.requireWasmCoreIr) {
      throw new Error(
        `linux-sdk: ${coreIrSo} lacks LLVMWebAssemblyCodeGen (TSFG_HAS_LLVM_WASM_TARGET=1 required for wasm32-web AOT)`,
      );
    }
  }
  const coreIrHeader = path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h');
  if (!existsSync(coreIrHeader)) throw new Error(`linux-sdk: required header missing: ${coreIrHeader}`);
  return { tsfgcExe, coreIrSo, coreIrHeader, coreIrWasm32Target };
}

function resolveStripExe(overrideExe = undefined, llvmBinOverride = undefined) {
  const llvmDir = resolveLlvmBinDir(llvmBinOverride);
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
  const stripExe = resolveStripExe(opts.stripExe, opts.llvmBinDir);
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

async function stageLinuxDocsAndExamples(sdkDir) {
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
    writeFile(path.join(sdkDir, 'README.md'), LINUX_SDK_README_MD, 'utf8'),
    writeFile(path.join(examplesHelloDst, 'hello.ts'), EXAMPLE_HELLO_TS, 'utf8'),
    writeFile(path.join(examplesCHostDst, 'main.c'), EXAMPLE_C_HOST_C, 'utf8'),
  ];

  const copiedDocs = [];
  for (const docFile of SDK_USER_DOC_FILES) {
    const src = path.join(REPO_ROOT, 'docs', 'sdk', docFile);
    if (!existsSync(src)) {
      throw new Error(`linux-sdk: required user doc missing: ${src}`);
    }
    ops.push(cp(src, path.join(docsDst, docFile)));
    copiedDocs.push(docFile);
  }

  if (!existsSync(flagshipSrc)) {
    throw new Error(`linux-sdk: required flagship example missing: ${flagshipSrc}`);
  }
  ops.push(
    cp(flagshipSrc, flagshipDst, {
      recursive: true,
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
    if (e.isDirectory()) {
      out.push(...(await listFilesRecursive(path.join(dir, e.name), rel)));
    } else if (e.isFile()) {
      out.push(rel);
    }
  }
  return out.sort();
}

/**
 * Emit a self-contained ELF64 x86-64-v2 (`<= GLIBC_2.36`) `wasm-ld` trampoline executable
 * that invokes sibling `ld.lld` with `argv[0] = "wasm-ld"`. Avoids tar symlinks/hardlinks
 * (rejected by strict unpackers) while avoiding duplicating the ~190 MB multi-call `lld` binary.
 */
async function buildWasmLdTrampoline(outPath, opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const tmpDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-wasm-ld-trampoline-'));
  try {
    const srcPath = path.join(tmpDir, 'wasm_ld_trampoline.c');
    await writeFile(srcPath, WASM_LD_TRAMPOLINE_C, 'utf8');
    const r = spawnSync(
      zigExe,
      ['cc', '-target', 'x86_64-linux-gnu.2.36', '-mcpu=x86_64_v2', '-Os', '-s', srcPath, '-o', outPath],
      { windowsHide: true, maxBuffer: 8 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) {
      throw new Error(`zig cc wasm-ld trampoline failed:\n${r.stderr.toString('utf8')}`);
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
 * Assemble the optional companion Linux x64 AOT toolchain package (`tsfg-aot-toolchain-linux-x64`)
 * containing LLD (`ld.lld`, `wasm-ld`, `llvm-objcopy`, `llvm-objdump`) so `tsfgc` discovers it
 * via sibling directory or `TSFG_AOT_TOOLCHAIN_DIR` for both Linux ELF64 and `wasm32-web` AOT linking.
 */
export async function buildLinuxX64AotToolchain(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const tcDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-aot-toolchain-linux-x64'));
  await rm(tcDir, { recursive: true, force: true });
  const llvmBinDst = path.join(tcDir, 'toolchain', 'llvm', 'bin');
  await mkdir(llvmBinDst, { recursive: true });

  const llvmBinSrc = resolveLlvmBinDir(opts.llvmBinDir);
  const resolveTool = (name, fallbackPath = null) => {
    if (llvmBinSrc && existsSync(path.join(llvmBinSrc, name))) return path.join(llvmBinSrc, name);
    if (fallbackPath && path.isAbsolute(fallbackPath) && existsSync(fallbackPath)) return fallbackPath;
    const w = spawnSync('which', [name], { windowsHide: true });
    if (w.status === 0) {
      const p = w.stdout.toString('utf8').trim();
      if (p && existsSync(p)) return p;
    }
    return null;
  };

  const ldLld = resolveTool('ld.lld');
  if (!ldLld) {
    throw new Error('linux-aot-toolchain: ld.lld not found (set TSFG_LOCKED_LLVM or install lld)');
  }
  const wasmLd = resolveTool('wasm-ld', resolveWasmLdExe());
  const objcopy = resolveTool('llvm-objcopy', resolveLlvmObjcopyExe());
  const objdump = resolveTool('llvm-objdump', resolveLlvmObjdumpExe());

  const requireWasmTools = opts.requireWasmTools !== false;
  if (requireWasmTools && !wasmLd) {
    throw new Error('linux-aot-toolchain: wasm-ld not found (set TSFG_LOCKED_LLVM or install lld)');
  }
  if (requireWasmTools && !objcopy) {
    throw new Error('linux-aot-toolchain: llvm-objcopy not found (set TSFG_LOCKED_LLVM or install llvm)');
  }

  const ldLldDst = path.join(llvmBinDst, 'ld.lld');
  const wasmLdDst = path.join(llvmBinDst, 'wasm-ld');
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
  if (wasmLd) {
    if (sameRealFile(wasmLd, ldLld)) {
      await Promise.all(copies);
      await buildWasmLdTrampoline(wasmLdDst, opts);
      wasmLdStaged = true;
      wasmLdMode = 'elf64-trampoline';
    } else {
      copies.push(cp(wasmLd, wasmLdDst, { dereference: true }));
      stripTargets.push(wasmLdDst);
      await Promise.all(copies);
      wasmLdStaged = true;
      wasmLdMode = 'standalone';
    }
  } else {
    await Promise.all(copies);
  }

  stripElfFilesBestEffort(stripTargets, { ...opts, stripUnneeded: true });
  const stagedElfBinaries = [
    ldLldDst,
    ...(wasmLdStaged ? [wasmLdDst] : []),
    ...(objcopy ? [objcopyDst] : []),
    ...(objdump ? [objdumpDst] : []),
  ];
  for (const binPath of stagedElfBinaries) {
    if (existsSync(binPath)) await chmod(binPath, 0o755);
  }

  const elfDepAudit = await auditElf64DependencyAndGlibcBaseline(stagedElfBinaries, {
    maxGlibc: opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE,
  });
  if (!elfDepAudit.ok) {
    throw new Error(`linux-aot-toolchain: ELF64/GLIBC audit failed: ${JSON.stringify(elfDepAudit.violations)}`);
  }
  const elfAudits = elfDepAudit.binaries.map(({ fullPath: _fp, ...rest }) => rest);

  const files = await listFilesRecursive(tcDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(files);
  if (!zeroNodeAudit.ok) {
    throw new Error(`linux-aot-toolchain: zero-Node violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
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

  const manifest = {
    components: {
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
    packageKind: 'aot-toolchain',
    sdkName: 'tsfg-aot-toolchain-linux-x64',
    target: LINUX_X64_TARGET,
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
    createTarGzArchive(tcDir, archivePath, 'linux-aot-toolchain');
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

/**
 * Assemble a complete standalone lightweight Linux x86_64 GNU Product SDK in `outDir`.
 */
export async function buildLinuxX64ProductSdk(outDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const version = opts.version ?? '1.0.0';
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-sdk-linux-x64'));
  await rm(sdkDir, { recursive: true, force: true });
  for (const sub of ['bin', 'lib', 'include', 'stdlib', 'tooling', 'contracts']) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  for (const rel of REQUIRED_RUNTIME_VM_SOURCES) {
    if (!existsSync(path.join(REPO_ROOT, rel))) {
      throw new Error(`linux-sdk: required VM runtime source missing: ${rel}`);
    }
  }
  const bins = await ensureLinuxRuntimeArtifacts(opts);
  const compiler = await ensureLinuxCompilerArtifacts(opts);

  const binaryCopies = [
    cp(compiler.tsfgcExe, path.join(sdkDir, 'bin', 'tsfgc')),
    cp(bins.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime')),
    cp(bins.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm')),
    cp(bins.frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend')),
    cp(bins.runtimeLib, path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
    cp(bins.runtimeSo, path.join(sdkDir, 'lib', 'libtsfg_runtime.so')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(sdkDir, 'include', 'tsfg_val_helpers.h')),
    cp(compiler.coreIrHeader, path.join(sdkDir, 'include', 'tsfg_core_ir.h')),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts')),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE')),
  ];
  if (compiler.coreIrSo) {
    binaryCopies.push(cp(compiler.coreIrSo, path.join(sdkDir, 'bin', 'libtsfg_core_ir.so')));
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
    opts,
  );

  const descriptors = await stageNativeBuildDescriptors(sdkDir, {
    platform: 'linux',
    arch: 'x64',
    version,
  });

  await Promise.all([
    cp(path.join(REPO_ROOT, 'tooling', 'vscode-tsfg'), path.join(sdkDir, 'tooling', 'vscode-tsfg'), { recursive: true }),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true }),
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

  const docsInfo = await stageLinuxDocsAndExamples(sdkDir);

  // ELF64 binary dependency closure + R13 Debian 12 GLIBC baseline (`<= GLIBC_2.36`) + x86-64-v2 ISA audit
  const shippingElfRuntimeBinaries = [
    path.join(sdkDir, 'bin', 'tsfg-runtime'),
    path.join(sdkDir, 'bin', 'tsfg-vm'),
    path.join(sdkDir, 'lib', 'libtsfg_runtime.so'),
  ];
  const elfDepAudit = await auditElf64DependencyAndGlibcBaseline(
    [
      ...shippingElfRuntimeBinaries,
      path.join(sdkDir, 'bin', 'tsfg-frontend'),
      path.join(sdkDir, 'bin', 'tsfgc'),
      ...(compiler.coreIrSo ? [path.join(sdkDir, 'bin', 'libtsfg_core_ir.so')] : []),
    ],
    { maxGlibc: opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE },
  );
  if (!elfDepAudit.ok) {
    throw new Error(`linux-sdk: ELF64/GLIBC audit failed: ${JSON.stringify(elfDepAudit.violations)}`);
  }
  const elfAudits = elfDepAudit.binaries.map(({ fullPath: _fp, ...rest }) => rest);

  const isaAudit = opts.auditIsa === false
    ? null
    : auditShippingRuntimeIsaBaseline(shippingElfRuntimeBinaries, { objdumpExe: opts.objdumpExe });
  if (isaAudit && !isaAudit.ok) {
    throw new Error(`linux-sdk: x86-64-v2 ISA baseline violation: ${JSON.stringify(isaAudit.violations)}`);
  }

  const archiveAudits = await Promise.all([
    inspectUnixStaticArchive(path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
  ]);
  for (const a of archiveAudits) {
    if (!a.ok) throw new Error(`linux-sdk: archive audit failed for ${a.path}: ${JSON.stringify(a)}`);
  }

  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  const sdkFiles = await listFilesRecursive(sdkDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(sdkFiles);
  if (!zeroNodeAudit.ok) {
    throw new Error(`linux-sdk: zero-Node SDK violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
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
    sdkName: 'tsfg-sdk-linux-x64',
    target: LINUX_X64_TARGET,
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
    createTarGzArchive(sdkDir, archivePath, 'linux-sdk');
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

function cliFlagValue(flag) {
  const idx = process.argv.indexOf(flag);
  return idx >= 0 ? process.argv[idx + 1] : undefined;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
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
  const sysroot = cliFlagValue('--sysroot');
  const forceRebuild = process.argv.includes('--force-rebuild');
  const requireCoreIrSo = process.argv.includes('--require-core-ir');
  const buildCoreIr = process.argv.includes('--no-build-core-ir')
    ? false
    : (process.argv.includes('--build-core-ir') ? true : undefined);

  const res = await buildLinuxX64ProductSdk(outDir, {
    archivePath,
    version,
    coreIrSo,
    artifactDir,
    tsGoRoot,
    go,
    zig,
    llvmBinDir,
    sysroot,
    forceRebuild,
    buildCoreIr,
    requireCoreIrSo,
    requireWasmCoreIr: requireCoreIrSo,
  });
  let tcRes = null;
  if (tcOutDir || tcArchivePath) {
    tcRes = await buildLinuxX64AotToolchain(tcOutDir, {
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
    version: res.manifest.version,
    target: LINUX_X64_TARGET.target,
    sdkDir: res.sdkDir,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    fileCount: res.manifest.fileCount,
    totalBytes: res.manifest.totalBytes,
    glibcBaseline: res.manifest.glibcBaseline,
    coreIrWasm32Target: res.manifest.components.coreIrWasm32Target,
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
      needed: a.needed,
      maxGlibcVersion: a.maxGlibcVersion,
    })),
    isaBaselineAudits: res.isaAudit?.binaries ?? [],
  }) + '\n');
}
