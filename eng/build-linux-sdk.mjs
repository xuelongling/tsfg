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
import { existsSync } from 'node:fs';
import { cp, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, LINUX_X64_TARGET, sha256 } from '../compiler/tsfg-identity.mjs';
import { isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveTempDir,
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

For AOT native linking (\`--emit tbc,hot-so\` / \`tsfgc aot\`), extract the companion \`tsfg-aot-toolchain-linux-x64\` archive next to this directory or set \`TSFG_AOT_TOOLCHAIN_DIR\`.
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

function resolveGoExe(overridePath = undefined) {
  const candidates = [
    overridePath,
    process.env.TSFG_LOCKED_GO,
    process.env.TSFG_GO_EXE,
    'go',
  ].filter(Boolean);
  for (const c of candidates) {
    if (c === 'go' || existsSync(c)) return c;
  }
  return 'go';
}

function resolveTsFrontendGoRoot(overrideRoot = undefined) {
  const candidates = [
    overrideRoot,
    process.env.TSFG_TYPESCRIPT_GO_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
    path.resolve(REPO_ROOT, '..', 'TypeScript', 'tsc'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'main.go'))) return path.resolve(c);
  }
  return null;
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
            GOCACHE: process.env.GOCACHE ?? path.join(buildRoot, 'go-build-cache'),
            GOMODCACHE: process.env.GOMODCACHE ?? path.join(buildRoot, 'go-mod-cache'),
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
 * Cross-compile the native Zig master CLI (`tsfgc`) for Linux x86_64 GNU and resolve the
 * `libtsfg_core_ir.so` C-ABI compiler backend plus its `include/tsfg_core_ir.h` header.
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

  const coreIrSo = [opts.coreIrSo, process.env.TSFG_LINUX_CORE_IR_SO, path.join(outRoot, 'libtsfg_core_ir.so')]
    .find((candidate) => candidate && existsSync(candidate)) ?? null;
  if (!coreIrSo && opts.requireCoreIrSo) {
    throw new Error('linux-sdk: libtsfg_core_ir.so not found (set TSFG_LINUX_CORE_IR_SO or cross-build compiler/core-ir)');
  }
  const coreIrHeader = path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h');
  if (!existsSync(coreIrHeader)) throw new Error(`linux-sdk: required header missing: ${coreIrHeader}`);
  return { tsfgcExe, coreIrSo, coreIrHeader };
}

function resolveStripExe(overrideExe = undefined) {
  const llvmDir = process.env.TSFG_LOCKED_LLVM;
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
  const stripExe = resolveStripExe(opts.stripExe);
  if (!stripExe) return { stripped: 0, tool: null };
  let stripped = 0;
  for (const fp of filePaths) {
    if (!fp || !existsSync(fp)) continue;
    const isShared = fp.endsWith('.so');
    const args = isShared ? ['--strip-unneeded', fp] : ['--strip-debug', fp];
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
 * Assemble the optional companion Linux x64 AOT toolchain package (`tsfg-aot-toolchain-linux-x64`)
 * containing LLD (`ld.lld`, `llvm-objdump`) and optional Zig helper so `tsfgc` discovers it via
 * sibling directory or `TSFG_AOT_TOOLCHAIN_DIR`.
 */
export async function buildLinuxX64AotToolchain(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const tcDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-aot-toolchain-linux-x64'));
  await rm(tcDir, { recursive: true, force: true });
  const llvmBinDst = path.join(tcDir, 'toolchain', 'llvm', 'bin');
  await mkdir(llvmBinDst, { recursive: true });

  const llvmBinSrc = opts.llvmBinDir ?? process.env.TSFG_LOCKED_LLVM ?? null;
  const resolveTool = (name) => {
    if (llvmBinSrc && existsSync(path.join(llvmBinSrc, name))) return path.join(llvmBinSrc, name);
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
  const objdump = resolveTool('llvm-objdump');

  const copies = [
    cp(ldLld, path.join(llvmBinDst, 'ld.lld'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(tcDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(tcDir, 'NOTICE')),
  ];
  if (objdump) copies.push(cp(objdump, path.join(llvmBinDst, 'llvm-objdump'), { dereference: true }));
  await Promise.all(copies);
  stripElfFilesBestEffort(
    [
      path.join(llvmBinDst, 'ld.lld'),
      ...(objdump ? [path.join(llvmBinDst, 'llvm-objdump')] : []),
    ],
    opts,
  );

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
      llvmObjdump: Boolean(objdump),
    },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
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
    const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(tcDir), path.basename(tcDir)], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
    if (tr.status !== 0) {
      throw new Error(`linux-aot-toolchain: tar archive failed:\n${tr.stderr.toString('utf8')}`);
    }
    archiveBytes = (await readFile(archivePath)).length;
  }

  return {
    toolchainDir: tcDir,
    manifest,
    archivePath,
    archiveBytes,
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
    const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(sdkDir), path.basename(sdkDir)], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
    if (tr.status !== 0) {
      throw new Error(`linux-sdk: tar archive failed:\n${tr.stderr.toString('utf8')}`);
    }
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

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const outIdx = process.argv.indexOf('--out');
  const outDir = outIdx >= 0 ? process.argv[outIdx + 1] : undefined;
  const archIdx = process.argv.indexOf('--archive');
  const archivePath = archIdx >= 0 ? process.argv[archIdx + 1] : undefined;
  const tcOutIdx = process.argv.indexOf('--aot-toolchain-out');
  const tcOutDir = tcOutIdx >= 0 ? process.argv[tcOutIdx + 1] : undefined;
  const tcArchIdx = process.argv.indexOf('--aot-toolchain-archive');
  const tcArchivePath = tcArchIdx >= 0 ? process.argv[tcArchIdx + 1] : undefined;
  const sumsIdx = process.argv.indexOf('--sha256sums');
  const sha256SumsOut = sumsIdx >= 0 ? process.argv[sumsIdx + 1] : undefined;

  const res = await buildLinuxX64ProductSdk(outDir, { archivePath });
  let tcRes = null;
  if (tcOutDir || tcArchivePath) {
    tcRes = await buildLinuxX64AotToolchain(tcOutDir, { archivePath: tcArchivePath });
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
    target: LINUX_X64_TARGET.target,
    sdkDir: res.sdkDir,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    fileCount: res.manifest.fileCount,
    totalBytes: res.manifest.totalBytes,
    glibcBaseline: res.manifest.glibcBaseline,
    sdkDigest: res.sdkDigest,
    aotToolchain: tcRes ? {
      toolchainDir: tcRes.toolchainDir,
      archivePath: tcRes.archivePath,
      archiveBytes: tcRes.archiveBytes,
      fileCount: tcRes.manifest.fileCount,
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
