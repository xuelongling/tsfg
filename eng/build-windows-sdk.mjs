// SPDX-License-Identifier: MIT
// Hermetic Windows x64 Product SDK Packager (zero-Node layout, ECP 2026-0012 / ADR-0023):
//   Assembles a complete, self-contained Windows x64 `tsfg` SDK layout (`bin/`, `lib/`, `symbols/`,
//   `include/`, `stdlib/`, `toolchain/`, `redist/lavapipe/`, `docs/`, `examples/`,
//   `tooling/vscode-tsfg/`, `contracts/`, `README.md`, `LICENSE`, `NOTICE`, `spdx-sbom.json`,
//   `sdk-manifest.json`, `sdk-provenance.sig.json`) that runs native `tsfgc.exe run`/`aot`,
//   `tsfg-runtime.exe`, `tsfg-vm.exe`, and C/C++ host static/dynamic linking from an isolated
//   directory with ZERO repository checkout, ZERO Node.js runtime, and ZERO product `.mjs` scripts!
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { cp, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, sha256, WINDOWS_X64_TARGET } from '../compiler/tsfg-identity.mjs';
import { ensureR05VmBinary, isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveLavapipeDir,
  resolveLldLinkExe,
  resolveRuntimeDll,
  resolveRuntimeExe,
  resolveRuntimeImpLib,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';
import {
  auditRuntimeDependencyClosure,
  auditShippingRuntimeIsaBaseline,
  auditSpdxAndGenerateSbom,
  signAndVerifyReleaseBundle,
} from '../tooling/release/release-audit.mjs';
import { stageNativeBuildDescriptors, writeSha256Sums } from './sdk-descriptors.mjs';

const MSVC_CORE_LIBS = [
  'libcmt.lib',
  'libvcruntime.lib',
  'oldnames.lib',
  'libcpmt.lib',
  'msvcrt.lib',
  'vcruntime.lib',
  'msvcprt.lib',
];

const UCRT_CORE_LIBS = ['libucrt.lib', 'ucrt.lib'];

const WINSDK_UM_CORE_LIBS = [
  'kernel32.lib',
  'ntdll.lib',
  'advapi32.lib',
  'ws2_32.lib',
  'uuid.lib',
  'user32.lib',
  'shell32.lib',
  'ole32.lib',
  'oleaut32.lib',
  'bcrypt.lib',
  'dbghelp.lib',
  'winmm.lib',
  'version.lib',
  'synchronization.lib',
];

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

const SDK_README_MD = `<!-- SPDX-License-Identifier: MIT -->

# tsfg Windows x64 Binary SDK

Self-contained Windows x64 (\`windows-x86_64-msvc\`, baseline \`x86-64-v2\`) binary distribution for **tsfg (TypeScript for Games)**.

## Contents

- \`bin/\` — \`tsfgc.exe\`, \`tsfg-frontend.exe\`, \`tsfg_core_ir.dll\`, \`tsfg-runtime.exe\`, \`tsfg-vm.exe\`, \`tsfg_runtime.dll\`
- \`lib/\` — \`tsfg_runtime.lib\`, \`tsfg_runtime.dll.lib\`
- \`symbols/\` — detached \`tsfg_runtime.pdb\` debug symbols
- \`include/\` — \`tsfg_runtime.h\` public C/C++ host & AOT ABI header, \`tsfg_val_helpers.h\` C99/C++ TsfgVal & ScopedShadowFrame helpers, \`tsfg_core_ir.h\` compiler toolchain embedding ABI header
- \`stdlib/\` — \`tsfg-prelude.d.ts\` built-in language type & marker declarations
- \`toolchain/\` — \`llvm/\` (\`clang-cl.exe\`, \`lld-link.exe\`, builtins & headers), \`msvc/\`, and \`winsdk/\`
- \`redist/lavapipe/\` — optional Mesa Lavapipe Vulkan 1.3 software compute fallback (\`vulkan-1.dll\`, \`vulkan_lvp.dll\`, \`lvp_icd.x86_64.json\`)
- \`tooling/vscode-tsfg/\` — VS Code extension (native \`tsfgc lsp\` / \`tsfgc dap\` over stdio)
- \`contracts/\` — registered contract schemas and specifications
- \`docs/\` — user documentation ([Documentation Index](docs/README.md))
- \`examples/\` — runnable TypeScript (\`examples/hello/hello.ts\`), C host (\`examples/c-host/main.c\`), and 100k-entity swarm showcase (\`examples/flagship-swarm-sim/\`)
- \`sdk-manifest.json\`, \`sdk-provenance.sig.json\`, \`spdx-sbom.json\`, \`LICENSE\`, \`NOTICE\`

## Quick Start

\`\`\`cmd
:: Run TypeScript via the in-process Bytecode VM (native tsfgc, zero Node.js)
bin\\tsfgc.exe run examples\\hello\\hello.ts --entry main --args 6,4

:: Compile & run native Windows x64 AOT executable + detached PDB
bin\\tsfgc.exe aot examples\\hello\\hello.ts --entry main --mode exe --profile release --args 6,4 --run

:: Inspect runtime binary info
bin\\tsfg-runtime.exe --info
\`\`\`

## Documentation

- [Documentation Index](docs/README.md)
- [Getting Started](docs/getting-started.md)
- [Language & Type Guide](docs/language-guide.md)
- [CLI & Project Workflow](docs/cli-and-project.md)
- [C/C++ Embedding & ABI Reference](docs/embedding-c-abi.md)
- [GPU Compute, Deployment & Verification](docs/gpu-and-deployment.md)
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

async function ensureRuntimeBinaries(opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const vmExe = await ensureR05VmBinary(opts.vmExe, opts);
  const runtimeExe = resolveRuntimeExe(opts.runtimeExe);
  const runtimeLib = resolveRuntimeLib(opts.runtimeLib);
  const runtimeDll = resolveRuntimeDll(opts.runtimeDll);
  const runtimeImpLib = resolveRuntimeImpLib(opts.runtimeImpLib);
  const runtimePdb = runtimeDll.replace(/\.dll$/i, '.pdb');
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const zigEnv = resolveZigCacheEnv();

  const needsBuild =
    opts.forceRebuild ||
    isRuntimeArtifactStale(runtimeExe) ||
    isRuntimeArtifactStale(runtimeLib) ||
    isRuntimeArtifactStale(runtimeDll) ||
    isRuntimeArtifactStale(runtimeImpLib);

  const sameOutDir =
    path.dirname(runtimeExe) === path.dirname(runtimeLib) &&
    path.dirname(runtimeExe) === path.dirname(runtimeDll) &&
    path.dirname(runtimeExe) === path.dirname(runtimeImpLib) &&
    path.basename(runtimeExe) === 'tsfg-runtime.exe' &&
    path.basename(runtimeLib) === 'tsfg_runtime.lib' &&
    path.basename(runtimeDll) === 'tsfg_runtime.dll' &&
    path.basename(runtimeImpLib) === 'tsfg_runtime.dll.lib';

  if (needsBuild && sameOutDir && existsSync(path.join(runtimeDir, 'build.zig'))) {
    await mkdir(path.dirname(runtimeExe), { recursive: true });
    const zigArgs = [
      'build',
      '-Dflat=true',
      '--release=safe',
      '--prefix', path.dirname(runtimeExe),
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ];
    const r = spawnSync(zigExe, zigArgs, {
      cwd: runtimeDir,
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    });
    if (r.status !== 0) {
      throw new Error(`sdk: zig build runtime artifacts failed:\n${r.stderr.toString('utf8')}`);
    }
  } else if (needsBuild) {
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeExe)) {
      await mkdir(path.dirname(runtimeExe), { recursive: true });
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-runtime-cli.zig', '-target', 'x86_64-windows-msvc', '-mcpu', 'x86_64_v2', '-O', 'safe', '-fno-lto', `-femit-bin=${runtimeExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`sdk: build tsfg-runtime.exe failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeLib)) {
      await mkdir(path.dirname(runtimeLib), { recursive: true });
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-target', 'x86_64-windows-msvc', '-mcpu', 'x86_64_v2', '-O', 'safe', '-fno-lto', `-femit-bin=${runtimeLib}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`sdk: build tsfg_runtime.lib failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeDll) || isRuntimeArtifactStale(runtimeImpLib)) {
      await mkdir(path.dirname(runtimeDll), { recursive: true });
      await mkdir(path.dirname(runtimeImpLib), { recursive: true });
      const r = spawnSync(
        zigExe,
        [
          'build-lib',
          'tsfg-runtime.zig',
          '-dynamic',
          '-target', 'x86_64-windows-msvc',
          '-mcpu', 'x86_64_v2',
          '-O', 'safe',
          '-fno-lto',
          `-femit-bin=${runtimeDll}`,
          `-femit-implib=${runtimeImpLib}`,
        ],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`sdk: build tsfg_runtime.dll failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  return {
    vmExe,
    runtimeExe,
    runtimeLib,
    runtimeDll,
    runtimeImpLib,
    runtimePdb: existsSync(runtimePdb) ? runtimePdb : null,
  };
}

function firstExistingPath(candidates) {
  return candidates.find((candidate) => candidate && existsSync(candidate)) ?? null;
}

function isTsfgcBinaryStale(exePath, tsfgcSrcDir) {
  if (!exePath || !existsSync(exePath)) return true;
  if (isRuntimeArtifactStale(exePath)) return true;
  const binMtime = statSync(exePath).mtimeMs;
  const stack = [tsfgcSrcDir];
  while (stack.length > 0) {
    const dir = stack.pop();
    if (!dir || !existsSync(dir)) continue;
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        if (ent.name !== '.zig-cache' && ent.name !== 'zig-out') stack.push(full);
      } else if (ent.name.endsWith('.zig') || ent.name === 'build.zig.zon') {
        if (statSync(full).mtimeMs > binMtime) return true;
      }
    }
  }
  return false;
}

/**
 * Resolve the native Zig master CLI `tsfgc.exe` (building `tooling/tsfgc` when absent, stale, or forced),
 * plus the `tsfg_core_ir.dll` C-ABI compiler backend and its `include/tsfg_core_ir.h` header.
 */
async function ensureNativeCompilerBinaries(opts = {}) {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build');
  const tsfgcOutDir = path.join(buildRoot, 'tsfgc');
  const tsfgcSrcDir = path.join(REPO_ROOT, 'tooling', 'tsfgc');
  const explicitTsfgc = firstExistingPath([opts.tsfgcExe, process.env.TSFG_TSFGC_EXE]);
  let tsfgcExe = explicitTsfgc ?? firstExistingPath([path.join(tsfgcOutDir, 'tsfgc.exe')]);
  const needRebuildTsfgc = !tsfgcExe || opts.forceRebuild || (!explicitTsfgc && isTsfgcBinaryStale(tsfgcExe, tsfgcSrcDir));
  if (needRebuildTsfgc && existsSync(path.join(tsfgcSrcDir, 'build.zig'))) {
    const zigEnv = resolveZigCacheEnv();
    await mkdir(tsfgcOutDir, { recursive: true });
    const r = spawnSync(
      resolveZigExe(opts.zig),
      [
        'build',
        '-Dflat=true',
        '--release=safe',
        '--prefix', tsfgcOutDir,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ],
      { cwd: tsfgcSrcDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) throw new Error(`sdk: zig build tooling/tsfgc failed:\n${r.stderr.toString('utf8')}`);
    tsfgcExe = path.join(tsfgcOutDir, 'tsfgc.exe');
  }
  if (!tsfgcExe || !existsSync(tsfgcExe)) {
    throw new Error('sdk: native tsfgc.exe not found (set TSFG_TSFGC_EXE or build tooling/tsfgc)');
  }

  const coreIrExe = resolveCoreIrExe(opts.coreIrExe);
  const coreIrDll = firstExistingPath([
    opts.coreIrDll,
    process.env.TSFG_CORE_IR_DLL,
    coreIrExe ? path.join(path.dirname(coreIrExe), 'tsfg_core_ir.dll') : null,
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
  ]);
  if (!coreIrDll) throw new Error('sdk: tsfg_core_ir.dll not found (set TSFG_CORE_IR_DLL or build compiler/core-ir)');
  const coreIrHeader = path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h');
  if (!existsSync(coreIrHeader)) throw new Error(`sdk: required header missing: ${coreIrHeader}`);
  return { tsfgcExe, coreIrDll, coreIrHeader };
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

async function copyFileList(srcDir, dstDir, fileNames, requiredNames = []) {
  await mkdir(dstDir, { recursive: true });
  const copied = [];
  for (const name of fileNames) {
    const src = path.join(srcDir, name);
    if (existsSync(src)) {
      await cp(src, path.join(dstDir, name));
      copied.push(name);
    } else if (requiredNames.includes(name)) {
      throw new Error(`sdk: required toolchain library missing: ${src}`);
    }
  }
  return copied;
}

async function stagePortableToolchain(sdkDir, opts = {}) {
  const clangClExe = resolveClangClExe(opts.clangCl);
  const lldLinkExe = resolveLldLinkExe(opts.lldLink);
  const winSdk = resolveWindowsSdkPaths();

  if (!clangClExe || !existsSync(clangClExe)) throw new Error('sdk: clang-cl.exe not found for portable toolchain');
  if (!lldLinkExe || !existsSync(lldLinkExe)) throw new Error('sdk: lld-link.exe not found for portable toolchain');
  if (!winSdk) throw new Error('sdk: MSVC/Windows SDK headers and libraries not found in toolchain closure');

  const llvmBinDstDir = path.join(sdkDir, 'toolchain', 'llvm', 'bin');
  const msvcIncDstDir = path.join(sdkDir, 'toolchain', 'msvc', 'include');
  const msvcLibDstDir = path.join(sdkDir, 'toolchain', 'msvc', 'lib', 'x64');

  const winSdkVer = path.basename(path.dirname(winSdk.ucrtInc));
  const winSdkIncDstRoot = path.join(sdkDir, 'toolchain', 'winsdk', 'Include', winSdkVer);
  const winSdkUcrtLibDst = path.join(sdkDir, 'toolchain', 'winsdk', 'Lib', winSdkVer, 'ucrt', 'x64');
  const winSdkUmLibDst = path.join(sdkDir, 'toolchain', 'winsdk', 'Lib', winSdkVer, 'um', 'x64');

  await Promise.all([
    mkdir(llvmBinDstDir, { recursive: true }),
    mkdir(msvcIncDstDir, { recursive: true }),
    mkdir(msvcLibDstDir, { recursive: true }),
    mkdir(winSdkIncDstRoot, { recursive: true }),
    mkdir(winSdkUcrtLibDst, { recursive: true }),
    mkdir(winSdkUmLibDst, { recursive: true }),
  ]);

  const llvmObjdumpExe = path.join(path.dirname(lldLinkExe), 'llvm-objdump.exe');
  const llvmObjcopyExe = path.join(path.dirname(lldLinkExe), 'llvm-objcopy.exe');

  const copyOps = [
    cp(clangClExe, path.join(llvmBinDstDir, 'clang-cl.exe')),
    cp(lldLinkExe, path.join(llvmBinDstDir, 'lld-link.exe')),
    ...(existsSync(llvmObjdumpExe) ? [cp(llvmObjdumpExe, path.join(llvmBinDstDir, 'llvm-objdump.exe'))] : []),
    ...(existsSync(llvmObjcopyExe) ? [cp(llvmObjcopyExe, path.join(llvmBinDstDir, 'llvm-objcopy.exe'))] : []),
    cp(winSdk.msvcInc, msvcIncDstDir, { recursive: true }),
    copyFileList(winSdk.msvcLib, msvcLibDstDir, MSVC_CORE_LIBS, ['libcmt.lib', 'libvcruntime.lib']),
    cp(winSdk.ucrtInc, path.join(winSdkIncDstRoot, 'ucrt'), { recursive: true }),
    cp(winSdk.sharedInc, path.join(winSdkIncDstRoot, 'shared'), { recursive: true }),
    cp(winSdk.umInc, path.join(winSdkIncDstRoot, 'um'), { recursive: true }),
    copyFileList(winSdk.ucrtLib, winSdkUcrtLibDst, UCRT_CORE_LIBS, ['libucrt.lib']),
    copyFileList(winSdk.umLib, winSdkUmLibDst, WINSDK_UM_CORE_LIBS, ['kernel32.lib', 'ntdll.lib']),
  ];

  let clangVer = null;
  if (winSdk.builtinsLib && existsSync(winSdk.builtinsLib)) {
    const clangVerRoot = path.resolve(winSdk.builtinsLib, '..', '..', '..');
    clangVer = path.basename(clangVerRoot);
    const builtinsDstDir = path.join(sdkDir, 'toolchain', 'llvm', 'lib', 'clang', clangVer, 'lib', 'windows');
    await mkdir(builtinsDstDir, { recursive: true });
    copyOps.push(cp(winSdk.builtinsLib, path.join(builtinsDstDir, path.basename(winSdk.builtinsLib))));

    const clangIncSrc = path.join(clangVerRoot, 'include');
    if (existsSync(clangIncSrc)) {
      const clangIncDst = path.join(sdkDir, 'toolchain', 'llvm', 'lib', 'clang', clangVer, 'include');
      copyOps.push(cp(clangIncSrc, clangIncDst, { recursive: true }));
    }
  }

  await Promise.all(copyOps);
  return { included: true, winSdkVer, clangVer };
}

async function stageLavapipeRedist(sdkDir, opts = {}) {
  const srcDir = resolveLavapipeDir(opts.lavapipeDir);
  if (!srcDir || !existsSync(srcDir)) {
    throw new Error('sdk: Lavapipe directory not found (set TSFG_LAVAPIPE_DIR or pass --no-lavapipe)');
  }
  const loaderSrc = path.join(srcDir, 'vulkan-1.dll');
  const lvpSrc = path.join(srcDir, 'vulkan_lvp.dll');
  const icdSrc = path.join(srcDir, 'lvp_icd.x86_64.json');
  if (!existsSync(loaderSrc) || !existsSync(lvpSrc)) {
    throw new Error(`sdk: incomplete Lavapipe redistributables in ${srcDir}`);
  }

  const dstDir = path.join(sdkDir, 'redist', 'lavapipe');
  await mkdir(dstDir, { recursive: true });
  await Promise.all([
    cp(loaderSrc, path.join(dstDir, 'vulkan-1.dll')),
    cp(lvpSrc, path.join(dstDir, 'vulkan_lvp.dll')),
  ]);

  let apiVersion = '1.4.354';
  let fileFormatVersion = '1.0.1';
  if (existsSync(icdSrc)) {
    try {
      const parsed = JSON.parse(await readFile(icdSrc, 'utf8'));
      if (parsed?.ICD?.api_version) apiVersion = parsed.ICD.api_version;
      if (parsed?.file_format_version) fileFormatVersion = parsed.file_format_version;
    } catch {
      // keep defaults
    }
  }

  const portableIcd = {
    ICD: {
      api_version: apiVersion,
      library_arch: '64',
      library_path: './vulkan_lvp.dll',
    },
    file_format_version: fileFormatVersion,
  };
  await writeFile(path.join(dstDir, 'lvp_icd.x86_64.json'), JSON.stringify(portableIcd, null, 2) + '\n', 'utf8');
  return { included: true, apiVersion };
}

async function stageDocsAndExamples(sdkDir) {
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
    writeFile(path.join(sdkDir, 'README.md'), SDK_README_MD, 'utf8'),
    writeFile(path.join(examplesHelloDst, 'hello.ts'), EXAMPLE_HELLO_TS, 'utf8'),
    writeFile(path.join(examplesCHostDst, 'main.c'), EXAMPLE_C_HOST_C, 'utf8'),
  ];

  const copiedDocs = [];
  for (const docFile of SDK_USER_DOC_FILES) {
    const src = path.join(REPO_ROOT, 'docs', 'sdk', docFile);
    if (!existsSync(src)) {
      throw new Error(`sdk: required user doc missing: ${src}`);
    }
    ops.push(cp(src, path.join(docsDst, docFile)));
    copiedDocs.push(docFile);
  }

  if (!existsSync(flagshipSrc)) {
    throw new Error(`sdk: required flagship example missing: ${flagshipSrc}`);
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
      throw new Error(`sdk: required flagship example file missing from staged SDK: ${rel}`);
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

async function createZipArchive(sdkDir, zipPath) {
  await rm(zipPath, { force: true });
  await mkdir(path.dirname(zipPath), { recursive: true });

  // Prefer Windows built-in bsdtar (`tar.exe -a -c -f`) which streams fast and handles large archives cleanly
  const tarRes = spawnSync('tar.exe', ['-a', '-c', '-f', zipPath, '-C', sdkDir, '.'], {
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
  if (tarRes.status === 0 && existsSync(zipPath)) {
    return;
  }

  // Fallback to .NET ZipFile (faster and more reliable than PowerShell Compress-Archive)
  const psScript = [
    'Add-Type -AssemblyName System.IO.Compression.FileSystem',
    `[System.IO.Compression.ZipFile]::CreateFromDirectory('${sdkDir.replace(/'/g, "''")}', '${zipPath.replace(/'/g, "''")}', [System.IO.Compression.CompressionLevel]::Optimal, $false)`,
  ].join('; ');
  const psRes = spawnSync('powershell', ['-NoProfile', '-Command', psScript], {
    windowsHide: true,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
  if (psRes.status !== 0 || !existsSync(zipPath)) {
    throw new Error(`sdk: ZIP archive creation failed:\n${tarRes.stderr ?? ''}\n${psRes.stderr ?? ''}`);
  }
}

function stripCoffArchiveBestEffort(archivePath, opts = {}) {
  if (!archivePath || !existsSync(archivePath)) return false;
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const candidates = [
    lldLink ? path.join(path.dirname(lldLink), 'llvm-strip.exe') : null,
    'llvm-strip.exe',
  ].filter(Boolean);
  const stripExe = candidates.find((c) => c === 'llvm-strip.exe' || existsSync(c));
  if (!stripExe) return false;
  const r = spawnSync(stripExe, ['--strip-debug', archivePath], {
    windowsHide: true,
    maxBuffer: 8 * 1024 * 1024,
  });
  return r.status === 0;
}

/**
 * Assemble a complete standalone Windows x64 Product SDK in `outDir` (and optional `.zip`).
 */
export async function buildWindowsX64ProductSdk(outDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new Error('sdk: --fast-dev is forbidden in release Windows SDK packaging');
  }
  const includeToolchain = opts.includeToolchain !== false;
  const includeLavapipe = opts.includeLavapipe !== false;
  const includeSymbols = opts.includeSymbols ?? includeToolchain;
  const defaultDirName = includeToolchain ? 'tsfg-windows-x64-sdk' : 'tsfg-sdk-windows-x64';
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), defaultDirName));
  await rm(sdkDir, { recursive: true, force: true });
  const subdirs = includeSymbols
    ? ['bin', 'lib', 'symbols', 'include', 'stdlib', 'tooling', 'contracts']
    : ['bin', 'lib', 'include', 'stdlib', 'tooling', 'contracts'];
  for (const sub of subdirs) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  for (const rel of REQUIRED_RUNTIME_VM_SOURCES) {
    if (!existsSync(path.join(REPO_ROOT, rel))) {
      throw new Error(`sdk: required VM runtime source missing: ${rel}`);
    }
  }
  const bins = await ensureRuntimeBinaries(opts);
  const compiler = await ensureNativeCompilerBinaries(opts);
  const frontendExe = resolveFrontendExe(opts.frontendExe);
  if (!frontendExe || !existsSync(frontendExe)) throw new Error('sdk: tsfg-frontend.exe not found');

  // 1. Copy native executables, static & dynamic libraries, symbols, headers, and prelude
  const coreCopies = [
    cp(compiler.tsfgcExe, path.join(sdkDir, 'bin', 'tsfgc.exe')),
    cp(bins.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime.exe')),
    cp(bins.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm.exe')),
    cp(bins.runtimeDll, path.join(sdkDir, 'bin', 'tsfg_runtime.dll')),
    cp(frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend.exe')),
    cp(compiler.coreIrDll, path.join(sdkDir, 'bin', 'tsfg_core_ir.dll')),
    cp(bins.runtimeLib, path.join(sdkDir, 'lib', 'tsfg_runtime.lib')),
    cp(bins.runtimeImpLib, path.join(sdkDir, 'lib', 'tsfg_runtime.dll.lib')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(sdkDir, 'include', 'tsfg_val_helpers.h')),
    cp(path.join(REPO_ROOT, 'include', 'extras'), path.join(sdkDir, 'include', 'extras'), { recursive: true }),
    cp(compiler.coreIrHeader, path.join(sdkDir, 'include', 'tsfg_core_ir.h')),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts')),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE')),
  ];
  if (includeSymbols && bins.runtimePdb) {
    coreCopies.push(cp(bins.runtimePdb, path.join(sdkDir, 'symbols', 'tsfg_runtime.pdb')));
  }
  await Promise.all(coreCopies);
  if (!includeToolchain) {
    stripCoffArchiveBestEffort(path.join(sdkDir, 'lib', 'tsfg_runtime.lib'), opts);
  }

  // 2. Copy the VS Code extension (run by the editor's own extension host) and registered contracts
  await Promise.all([
    cp(path.join(REPO_ROOT, 'tooling', 'vscode-tsfg'), path.join(sdkDir, 'tooling', 'vscode-tsfg'), { recursive: true }),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true }),
  ]);
  for (const rel of REQUIRED_SDK_TOOLING_FILES) {
    if (!existsSync(path.join(sdkDir, ...rel.split('/')))) {
      throw new Error(`sdk: required tooling file missing from staged SDK: ${rel}`);
    }
  }
  const stagedHeaderText = await readFile(path.join(sdkDir, 'include', 'tsfg_runtime.h'), 'utf8');
  for (const sym of REQUIRED_HEADER_SYMBOLS) {
    if (!stagedHeaderText.includes(sym)) {
      throw new Error(`sdk: staged include/tsfg_runtime.h missing required symbol: ${sym}`);
    }
  }
  for (const extra of REQUIRED_EXTRAS_HEADERS) {
    if (!existsSync(path.join(sdkDir, 'include', 'extras', extra))) {
      throw new Error(`sdk: staged include/extras/${extra} missing`);
    }
  }
  const stagedValHelpersText = await readFile(path.join(sdkDir, 'include', 'tsfg_val_helpers.h'), 'utf8');
  for (const sym of REQUIRED_VAL_HELPERS_SYMBOLS) {
    if (!stagedValHelpersText.includes(sym)) {
      throw new Error(`sdk: staged include/tsfg_val_helpers.h missing required symbol: ${sym}`);
    }
  }
  const stagedCoreIrHeaderText = await readFile(path.join(sdkDir, 'include', 'tsfg_core_ir.h'), 'utf8');
  for (const sym of REQUIRED_CORE_IR_HEADER_SYMBOLS) {
    if (!stagedCoreIrHeaderText.includes(sym)) {
      throw new Error(`sdk: staged include/tsfg_core_ir.h missing required symbol: ${sym}`);
    }
  }
  const stagedPreludeText = await readFile(path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts'), 'utf8');
  for (const sym of REQUIRED_PRELUDE_SYMBOLS) {
    if (!stagedPreludeText.includes(sym)) {
      throw new Error(`sdk: staged stdlib/tsfg-prelude.d.ts missing required symbol: ${sym}`);
    }
  }

  // 3. Stage portable toolchain, Lavapipe Vulkan software fallback, native build descriptors & docs
  const [toolchainInfo, lavapipeInfo, docsInfo, descriptors] = await Promise.all([
    includeToolchain ? stagePortableToolchain(sdkDir, opts) : Promise.resolve({ included: false }),
    includeLavapipe ? stageLavapipeRedist(sdkDir, opts) : Promise.resolve({ included: false }),
    stageDocsAndExamples(sdkDir),
    stageNativeBuildDescriptors(sdkDir, { platform: 'windows', arch: 'x64', version: '1.0.0' }),
  ]);

  // 4. Run Zero-Compiler-Dependency PE32+ closure audit (exe + dll), baseline x86-64-v2 ISA audit & SPDX 2.3 SBOM generation
  const shippingPeBinaries = [
    path.join(sdkDir, 'bin', 'tsfg-runtime.exe'),
    path.join(sdkDir, 'bin', 'tsfg-vm.exe'),
    path.join(sdkDir, 'bin', 'tsfg_runtime.dll'),
  ];
  const depAudit = await auditRuntimeDependencyClosure(REPO_ROOT, {
    binaries: shippingPeBinaries,
  });
  if (!depAudit.ok) {
    throw new Error(`sdk: runtime dependency closure violation: ${JSON.stringify(depAudit.violations)}`);
  }

  const isaAudit = opts.auditIsa === false
    ? null
    : auditShippingRuntimeIsaBaseline(shippingPeBinaries, { objdumpExe: opts.objdumpExe });
  if (isaAudit && !isaAudit.ok) {
    throw new Error(`sdk: x86-64-v2 ISA baseline violation: ${JSON.stringify(isaAudit.violations)}`);
  }

  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  // 5. Zero-Node audit + canonical SHA-256 manifest for every SDK file + Ed25519 provenance signature
  const sdkFiles = await listFilesRecursive(sdkDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(sdkFiles);
  if (!zeroNodeAudit.ok) {
    throw new Error(`sdk: zero-Node SDK violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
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

  const packageKind = includeToolchain ? 'sdk-monolith' : 'sdk-lightweight';
  const manifest = {
    components: {
      descriptors,
      docs: docsInfo,
      dynamicRuntime: true,
      lavapipe: lavapipeInfo,
      toolchain: toolchainInfo,
    },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
    ...(isaAudit ? { isaBaselineAudits: isaAudit.binaries } : {}),
    packageKind,
    peBinaryAudits: depAudit.binaryAudits.map(({ path: binPath, ...rest }) => ({
      ...rest,
      path: path.relative(sdkDir, binPath).replace(/\\/g, '/'),
    })),
    sbomDigest: spdxAudit.sbomDigest,
    sdkName: includeToolchain ? 'tsfg-windows-x64-sdk' : 'tsfg-sdk-windows-x64',
    target: WINDOWS_X64_TARGET,
    totalBytes,
    version: '1.0.0',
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

  // 6. Optional Windows ZIP archive
  let zipPath = null;
  if (opts.zip) {
    zipPath = typeof opts.zip === 'string' ? path.resolve(opts.zip) : `${sdkDir}.zip`;
    await createZipArchive(sdkDir, zipPath);
  }

  return {
    sdkDir,
    zipPath,
    manifest,
    provenance,
    depAudit,
    isaAudit,
    spdxAudit,
    sdkDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

/**
 * Assemble the companion Windows x64 AOT toolchain package (`tsfg-aot-toolchain-windows-x64`)
 * containing `toolchain/llvm/`, `toolchain/msvc/`, and `toolchain/winsdk/` plus `sdk-manifest.json`.
 */
export async function buildWindowsX64AotToolchain(outDir, opts = {}) {
  const tcDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-aot-toolchain-windows-x64'));
  await rm(tcDir, { recursive: true, force: true });
  await mkdir(tcDir, { recursive: true });
  await Promise.all([
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(tcDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(tcDir, 'NOTICE')),
  ]);
  const toolchainInfo = await stagePortableToolchain(tcDir, opts);
  const files = await listFilesRecursive(tcDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(files);
  if (!zeroNodeAudit.ok) {
    throw new Error(`windows-aot-toolchain: zero-Node violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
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
    components: { toolchain: toolchainInfo },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
    packageKind: 'aot-toolchain',
    sdkName: 'tsfg-aot-toolchain-windows-x64',
    target: WINDOWS_X64_TARGET,
    totalBytes,
    version: '1.0.0',
    zeroNodeAudit: { nodeBinaries: zeroNodeAudit.nodeBinaries, productScripts: zeroNodeAudit.productScripts },
  };
  await writeFile(path.join(tcDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  let zipPath = null;
  if (opts.zip) {
    zipPath = typeof opts.zip === 'string' ? path.resolve(opts.zip) : `${tcDir}.zip`;
    await createZipArchive(tcDir, zipPath);
  }
  return {
    toolchainDir: tcDir,
    zipPath,
    manifest,
    digest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('sdk: --fast-dev is forbidden in release Windows SDK packaging');
  }
  const outIdx = process.argv.indexOf('--out');
  const outDir = outIdx >= 0 ? process.argv[outIdx + 1] : undefined;
  const zipIdx = process.argv.indexOf('--zip');
  /** @type {boolean | string} */
  let wantZip = false;
  if (zipIdx >= 0) {
    const next = process.argv[zipIdx + 1];
    wantZip = next && !next.startsWith('--') ? next : true;
  }
  const splitMode = process.argv.includes('--split');
  const includeToolchain = !splitMode && !process.argv.includes('--no-toolchain');
  const includeLavapipe = !splitMode && !process.argv.includes('--no-lavapipe');
  const forceRebuild = process.argv.includes('--force-rebuild');
  const tcOutIdx = process.argv.indexOf('--aot-toolchain-out');
  const tcOutDir = tcOutIdx >= 0
    ? process.argv[tcOutIdx + 1]
    : (splitMode ? path.join(path.dirname(path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-sdk-windows-x64'))), 'tsfg-aot-toolchain-windows-x64') : undefined);

  const res = await buildWindowsX64ProductSdk(outDir, {
    zip: wantZip,
    includeToolchain,
    includeLavapipe,
    forceRebuild,
  });
  let tcRes = null;
  if (tcOutDir) {
    const tcZipOpt = typeof wantZip === 'string' && res.zipPath
      ? path.join(path.dirname(res.zipPath), 'tsfg-aot-toolchain-windows-x64.zip')
      : Boolean(wantZip);
    tcRes = await buildWindowsX64AotToolchain(tcOutDir, {
      zip: tcZipOpt,
    });
  }
  const sumTargets = [res.zipPath, tcRes?.zipPath].filter(Boolean);
  let sha256Sums = null;
  if (sumTargets.length > 0) {
    sha256Sums = await writeSha256Sums(path.join(path.dirname(sumTargets[0]), 'SHA256SUMS.txt'), sumTargets);
  }
  process.stdout.write(
    JSON.stringify({
      status: 'ok',
      sdkDir: res.sdkDir,
      zipPath: res.zipPath,
      fileCount: res.manifest.fileCount,
      totalBytes: res.manifest.totalBytes,
      packageKind: res.manifest.packageKind,
      components: res.manifest.components,
      sdkDigest: res.sdkDigest,
      aotToolchain: tcRes ? {
        toolchainDir: tcRes.toolchainDir,
        zipPath: tcRes.zipPath,
        fileCount: tcRes.manifest.fileCount,
        totalBytes: tcRes.manifest.totalBytes,
      } : null,
      sha256SumsPath: sha256Sums?.outFile ?? null,
    }) + '\n',
  );
}
