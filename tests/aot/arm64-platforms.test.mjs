// SPDX-License-Identifier: MIT
// End-to-End Verification Suite for ARM64 Linux, macOS Apple Silicon, Android ARM64 (16 KB),
// and iOS ARM64 (Device + Simulator + XCFramework) under ECP 2026-0016 / ADR-0027:
//   1. Native build descriptors (`eng/sdk-descriptors.mjs`) for ios-arm64-sim, Android 16 KB + -llog, and Apple static link.
//   2. iOS App Store compliance fail-closed rejection (`ios-arm64`, `ios-arm64-sim` disallow dynamic/exe modes).
//   3. 9-target runtime static matrix (`eng/build-runtime-matrix.mjs`) + `TsfgRuntime.xcframework`
//      (`eng/build-apple-xcframework.mjs`) with Mach-O `LC_BUILD_VERSION` (MACOS=1 / IOS=2 / IOSSIMULATOR=7)
//      and zero symlinks/hardlinks.
//   4. Linux ARM64 LIVE under `qemu-aarch64`:
//      - 4-module `static-obj` (`mod_alpha` + `@interpreted` + closures + `mod_beta` + `mod_gamma_dev` + `mod_delta_lto`)
//        linked into ONE AArch64 ELF binary with `linux-arm64/libtsfg_runtime.a` + signed `.tpak` patch & rollback.
//      - `hot-so` (`--target linux-aarch64-gnu --mode hot-so --profile release-patchable`) loaded via `dlopen`
//        (`tsfg_engine_load_hot_library_ex`) inside an AArch64 C host binary.
//      - `exe` (`--target linux-aarch64-gnu --mode exe`) executed LIVE under `qemu-aarch64`.
//      - 0-ULP determinism: identical TS math/FP/Vec2f/Vec3f/Vec4f/Mat4f kernel executed on native x86_64
//        AND `linux-aarch64-gnu` under `qemu-aarch64`, asserting exact bit-for-bit IEEE-754 hex equality
//        and ZERO FMA instructions (`fmadd`/`fmsub`/`fnmadd`/`fnmsub`/`fmla`/`fmls`) in AArch64 disassembly.
//   5. macOS ARM64 (`static-obj` + `hot-dylib` via `ld64.lld -adhoc_codesign`), Android ARM64 (`static-obj` +
//      16 KB `PT_LOAD` `hot-so`), and iOS/iOS-sim (`static-obj` with `PLATFORM_IOS=2` / `PLATFORM_IOSSIMULATOR=7`),
//      all verified via `tsfgc audit` + zero-FMA disassembly inspection.
//   6. `tsfg-sdk-linux-arm64.tar.gz` + `tsfg-aot-toolchain-linux-arm64.tar.gz` packaging, zero symlinks/hardlinks,
//      zero Node/mjs, `GLIBC <= 2.36`, `EM_AARCH64`, `tsfgc audit`, and LIVE `qemu-aarch64` smoke execution of
//      native ARM64 `tsfgc` + `tsfg-frontend` + `libtsfg_core_ir.so`.
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { link, lstat, mkdir, mkdtemp, readdir, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { spawn, spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';
import { buildAppleXcframework, verifyAppleXcframework } from '../../eng/build-apple-xcframework.mjs';
import {
  buildLinuxArm64AotToolchain,
  buildLinuxArm64ProductSdk,
  inspectCoreIrTargets,
} from '../../eng/build-linux-sdk.mjs';
import {
  buildMacosArm64ProductSdk,
  inspectMachO64Binary,
  inspectMachO64Bytes,
  renderMacosLldTrampolineC,
} from '../../eng/build-macos-sdk.mjs';
import {
  buildRuntimeStaticMatrix,
  MACHO_PLATFORM_IOS,
  MACHO_PLATFORM_IOSSIMULATOR,
  MACHO_PLATFORM_MACOS,
  RUNTIME_MATRIX_TARGETS,
} from '../../eng/build-runtime-matrix.mjs';
import { renderCmakeConfig, renderPkgConfig, renderZigSdkHelper } from '../../eng/sdk-descriptors.mjs';
import {
  auditDisassemblyForAArch64NoFmaNoSve,
  inspectElf64Bytes,
} from '../../tooling/release/isa-and-elf-audit.mjs';

const IS_LINUX = process.platform === 'linux';
const TOOLS_CACHE = process.env.TSFG_TOOLS_CACHE ?? path.join(os.homedir(), '.cache', 'tsfg-tools');
const AARCH64_FMA_RE = /\b(fmadd|fmsub|fnmadd|fnmsub|fmla|fmls|fmlal|fmlsl|fmlal2|fmlsl2)\b/i;

function firstExisting(candidates) {
  for (const c of candidates) {
    if (c && existsSync(c)) return c;
  }
  return null;
}

function runChecked(exe, args, opts = {}) {
  const res = spawnSync(exe, args, {
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    ...opts,
  });
  if (res.error) {
    throw new Error(`spawn ${exe} failed: ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(
      `Command failed (exit ${res.status}): ${exe} ${args.join(' ')}\n--- stdout ---\n${res.stdout}\n--- stderr ---\n${res.stderr}`,
    );
  }
  return res;
}

function resolveEnvPaths() {
  const zig = resolveZigExe();
  const llvmBin = firstExisting([
    process.env.TSFG_LOCKED_LLVM,
    path.join(TOOLS_CACHE, 'llvm', 'bin'),
  ]);
  const llvmArm64Bin = firstExisting([
    process.env.TSFG_LOCKED_LLVM_ARM64,
    path.join(TOOLS_CACHE, 'llvm-arm64', 'bin'),
  ]);
  const sysrootArm64 = firstExisting([
    process.env.TSFG_DEBIAN_SYSROOT_ARM64,
    path.join(TOOLS_CACHE, 'debian-sysroot-arm64'),
  ]);
  const qemuAarch64 = firstExisting([
    process.env.TSFG_QEMU_AARCH64,
    '/usr/bin/qemu-aarch64',
    '/usr/local/bin/qemu-aarch64',
  ]);
  const objdump = firstExisting([
    process.env.TSFG_LLVM_OBJDUMP,
    llvmBin ? path.join(llvmBin, 'llvm-objdump') : null,
    '/usr/bin/llvm-objdump',
  ]);
  const objcopy = firstExisting([
    process.env.TSFG_LLVM_OBJCOPY,
    llvmBin ? path.join(llvmBin, 'llvm-objcopy') : null,
    '/usr/bin/llvm-objcopy',
  ]);
  const ldLld = firstExisting([
    process.env.TSFG_LD_LLD,
    llvmBin ? path.join(llvmBin, 'ld.lld') : null,
    '/usr/bin/ld.lld',
  ]);
  const ld64Lld = firstExisting([
    process.env.TSFG_LD64_LLD,
    llvmBin ? path.join(llvmBin, 'ld64.lld') : null,
  ]);
  const clang = firstExisting([
    process.env.TSFG_CLANG,
    llvmBin ? path.join(llvmBin, 'clang') : null,
    '/usr/bin/clang',
  ]);
  const nm = firstExisting([
    llvmBin ? path.join(llvmBin, 'llvm-nm') : null,
    '/usr/bin/llvm-nm',
    '/usr/bin/nm',
  ]);
  const readobj = firstExisting([
    llvmBin ? path.join(llvmBin, 'llvm-readobj') : null,
    '/usr/bin/llvm-readobj',
  ]);
  return { zig, llvmBin, llvmArm64Bin, sysrootArm64, qemuAarch64, objdump, objcopy, ldLld, ld64Lld, clang, nm, readobj };
}

let suiteStageRootPromise = null;
let ownedSuiteStageRoot = null;
async function getSuiteStageRoot() {
  if (suiteStageRootPromise) return suiteStageRootPromise;
  suiteStageRootPromise = (async () => {
    if (process.env.TSFG_ARM64_E2E_STAGE_DIR) {
      const explicit = path.resolve(process.env.TSFG_ARM64_E2E_STAGE_DIR);
      await mkdir(explicit, { recursive: true });
      return explicit;
    }
    const created = await mkdtemp(path.join(resolveTempDir(), 'tsfg-arm64-e2e-stage-'));
    ownedSuiteStageRoot = created;
    return created;
  })();
  return suiteStageRootPromise;
}

after(async () => {
  if (ownedSuiteStageRoot) {
    await rm(ownedSuiteStageRoot, { recursive: true, force: true });
    ownedSuiteStageRoot = null;
  }
});

let cachedTsfgcPromise = null;
async function ensureTsfgcExe() {
  if (cachedTsfgcPromise) return cachedTsfgcPromise;
  cachedTsfgcPromise = (async () => {
    const envP = resolveEnvPaths();
    if (process.env.TSFG_TSFGC_EXE && existsSync(process.env.TSFG_TSFGC_EXE)) {
      return process.env.TSFG_TSFGC_EXE;
    }
    const zigEnv = resolveZigCacheEnv();
    const stageRoot = await getSuiteStageRoot();
    const tsfgcDir = path.join(stageRoot, 'tsfgc-bin');
    const tsfgcExe = path.join(tsfgcDir, 'tsfgc');
    await mkdir(tsfgcDir, { recursive: true });
    runChecked(envP.zig, [
      'build',
      '-Dtarget=x86_64-linux-gnu.2.36',
      '-Dcpu=x86_64_v2',
      '-Dflat=true',
      '--release=safe',
      '--prefix', tsfgcDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ], { cwd: path.join(REPO_ROOT, 'tooling', 'tsfgc'), env: zigEnv });
    return tsfgcExe;
  })();
  return cachedTsfgcPromise;
}

let cachedFrontendAndCoreIrPromise = null;
async function ensureFrontendAndCoreIr() {
  if (cachedFrontendAndCoreIrPromise) return cachedFrontendAndCoreIrPromise;
  cachedFrontendAndCoreIrPromise = (async () => {
    const envP = resolveEnvPaths();
    const stageRoot = await getSuiteStageRoot();

    let frontendExe = firstExisting([
      process.env.TSFG_FRONTEND_EXE,
      path.join(stageRoot, 'tsfg-frontend'),
    ]);
    if (!frontendExe) {
      const goRoot = firstExisting([
        process.env.TSFG_TYPESCRIPT_GO_ROOT,
        path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
        path.resolve(REPO_ROOT, '..', 'TypeScript', 'tsc'),
      ]);
      const goExe = firstExisting([
        process.env.TSFG_LOCKED_GO,
        path.join(TOOLS_CACHE, 'go', 'bin', 'go'),
        '/usr/bin/go',
      ]);
      if (goRoot && goExe) {
        frontendExe = path.join(stageRoot, 'tsfg-frontend');
        runChecked(goExe, [
          'build', '-trimpath', '-mod=readonly', '-buildvcs=false', '-ldflags=-s -w -buildid=',
          '-o', frontendExe, './cmd/tsfg-frontend',
        ], {
          cwd: goRoot,
          env: {
            ...process.env,
            GOOS: 'linux',
            GOARCH: 'amd64',
            GOAMD64: 'v2',
            CGO_ENABLED: '0',
            GOTOOLCHAIN: process.env.GOTOOLCHAIN ?? 'local',
            GOCACHE: process.env.GOCACHE ?? path.join(TOOLS_CACHE, 'go-build-cache'),
            GOMODCACHE: process.env.GOMODCACHE ?? path.join(TOOLS_CACHE, 'go-mod-cache'),
          },
        });
      }
    }

    const candidateCoreIrs = [
      process.env.TSFG_CORE_IR_LIB,
      path.join(stageRoot, 'core-ir-build', 'lib', 'libtsfg_core_ir.so'),
      path.join(REPO_ROOT, 'compiler', 'core-ir', 'build', 'lib', 'libtsfg_core_ir.so'),
    ].filter(Boolean);
    let coreIrLib = null;
    for (const c of candidateCoreIrs) {
      if (existsSync(c)) {
        const tinfo = await inspectCoreIrTargets(c);
        if (tinfo.coreIrAArch64Target) {
          coreIrLib = c;
          break;
        }
      }
    }
    if (!coreIrLib && envP.llvmBin && envP.clang) {
      const mlirSdkDir = path.resolve(envP.llvmBin, '..');
      const buildDir = path.join(stageRoot, 'core-ir-build');
      await mkdir(buildDir, { recursive: true });
      const sysrootX64 = firstExisting([
        process.env.TSFG_DEBIAN_SYSROOT,
        path.join(TOOLS_CACHE, 'debian-sysroot'),
      ]);
      const gccDir = sysrootX64 && existsSync(path.join(sysrootX64, 'usr', 'lib', 'gcc', 'x86_64-linux-gnu', '12'))
        ? path.join(sysrootX64, 'usr', 'lib', 'gcc', 'x86_64-linux-gnu', '12')
        : null;
      const flags = ['--target=x86_64-linux-gnu', '-march=x86-64-v2', '-mno-avx', ...(gccDir ? [`--gcc-install-dir=${gccDir}`] : [])].join(' ');
      const lflags = ['-fuse-ld=lld', ...(gccDir ? [`--gcc-install-dir=${gccDir}`] : [])].join(' ');
      const cmakeArgs = [
        '-S', path.join(REPO_ROOT, 'compiler', 'core-ir'),
        '-B', buildDir,
        '-G', 'Ninja',
        '-DCMAKE_BUILD_TYPE=Release',
        `-DTSFG_MLIR_SDK_DIR=${mlirSdkDir}`,
        `-DCMAKE_C_COMPILER=${path.join(envP.llvmBin, 'clang')}`,
        `-DCMAKE_CXX_COMPILER=${path.join(envP.llvmBin, 'clang++')}`,
        `-DCMAKE_AR=${path.join(envP.llvmBin, 'llvm-ar')}`,
        `-DCMAKE_RANLIB=${path.join(envP.llvmBin, 'llvm-ranlib')}`,
        `-DCMAKE_C_FLAGS=${flags}`,
        `-DCMAKE_CXX_FLAGS=${flags}`,
        `-DCMAKE_SHARED_LINKER_FLAGS=${lflags}`,
        `-DCMAKE_EXE_LINKER_FLAGS=${lflags}`,
      ];
      if (sysrootX64) {
        cmakeArgs.push(
          `-DCMAKE_SYSROOT=${sysrootX64}`,
          `-DCMAKE_FIND_ROOT_PATH=${sysrootX64}`,
          '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY',
          '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY',
          '-DCMAKE_IGNORE_PATH=/usr/lib/x86_64-linux-gnu/cmake;/usr/local/lib/cmake',
        );
        const libz = path.join(sysrootX64, 'usr', 'lib', 'x86_64-linux-gnu', 'libz.a');
        if (existsSync(libz)) cmakeArgs.push(`-DZLIB_LIBRARY=${libz}`, `-DZLIB_INCLUDE_DIR=${path.join(sysrootX64, 'usr', 'include')}`);
        const libzstd = path.join(sysrootX64, 'usr', 'lib', 'x86_64-linux-gnu', 'libzstd.a');
        if (existsSync(libzstd)) cmakeArgs.push(`-Dzstd_LIBRARY=${libzstd}`, `-Dzstd_STATIC_LIBRARY=${libzstd}`, `-Dzstd_INCLUDE_DIR=${path.join(sysrootX64, 'usr', 'include')}`);
      }
      runChecked('cmake', cmakeArgs, { cwd: REPO_ROOT });
      runChecked('cmake', ['--build', buildDir, '--target', 'tsfg_core_ir', '-j', String(Math.max(1, os.cpus().length))], { cwd: REPO_ROOT });
      coreIrLib = path.join(buildDir, 'lib', 'libtsfg_core_ir.so');
    }

    return { stageRoot, frontendExe, coreIrLib };
  })();
  return cachedFrontendAndCoreIrPromise;
}

let cachedStaticRuntimesPromise = null;
async function ensureStaticRuntimes() {
  if (cachedStaticRuntimesPromise) return cachedStaticRuntimesPromise;
  cachedStaticRuntimesPromise = (async () => {
    const envP = resolveEnvPaths();
    const zigEnv = resolveZigCacheEnv();
    const stageRoot = await getSuiteStageRoot();
    const rtX64Dir = path.join(stageRoot, 'rt-linux-x64');
    const rtArm64Dir = path.join(stageRoot, 'rt-linux-arm64');
    const rtMacosDir = path.join(stageRoot, 'rt-macos-arm64');
    const rtX64Lib = firstExisting([process.env.TSFG_RUNTIME_LIB]) ?? path.join(rtX64Dir, 'libtsfg_runtime.a');
    const rtArm64Lib = firstExisting([process.env.TSFG_LINUX_ARM64_RUNTIME_LIB]) ?? path.join(rtArm64Dir, 'libtsfg_runtime.a');
    const rtMacosLib = firstExisting([process.env.TSFG_MACOS_ARM64_RUNTIME_LIB]) ?? path.join(rtMacosDir, 'libtsfg_runtime.a');
    if (!existsSync(rtX64Lib)) {
      runChecked(envP.zig, [
        'build', '-Dtarget=x86_64-linux-gnu.2.36', '-Dcpu=x86_64_v2', '-Dflat=true', '-Dlib-only=true', '--release=safe',
        '--prefix', rtX64Dir,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ], { cwd: path.join(REPO_ROOT, 'runtime'), env: zigEnv });
    }
    if (!existsSync(rtArm64Lib)) {
      runChecked(envP.zig, [
        'build', '-Dtarget=aarch64-linux-gnu.2.36', '-Dflat=true', '-Dlib-only=true', '--release=safe',
        '--prefix', rtArm64Dir,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ], { cwd: path.join(REPO_ROOT, 'runtime'), env: zigEnv });
    }
    if (!existsSync(rtMacosLib)) {
      runChecked(envP.zig, [
        'build', '-Dtarget=aarch64-macos', '-Dflat=true', '-Dlib-only=true', '--release=safe',
        '--prefix', rtMacosDir,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ], { cwd: path.join(REPO_ROOT, 'runtime'), env: zigEnv });
    }
    return { rtX64Lib, rtArm64Lib, rtMacosLib };
  })();
  return cachedStaticRuntimesPromise;
}

async function ensureHostCrossToolchain(opts = {}) {
  const { needCoreIr = true, needStaticRuntimes = true } = opts;
  const envP = resolveEnvPaths();
  const tsfgcExe = await ensureTsfgcExe();
  const stageRoot = await getSuiteStageRoot();
  const feCore = needCoreIr ? await ensureFrontendAndCoreIr() : { stageRoot, frontendExe: null, coreIrLib: null };
  const rts = needStaticRuntimes ? await ensureStaticRuntimes() : { rtX64Lib: null, rtArm64Lib: null, rtMacosLib: null };
  return { ...envP, ...feCore, ...rts, tsfgcExe };
}

function assertNoAArch64Fma(objdumpExe, binaryPath, label) {
  const res = runChecked(objdumpExe, ['-d', binaryPath]);
  const badLines = [];
  let insnCount = 0;
  for (const line of res.stdout.split('\n')) {
    if (!/^\s*[0-9a-fA-F]+:\s+[0-9a-fA-F]{2}\s+/.test(line) && !/^\s*[0-9a-fA-F]+:\s+[0-9a-fA-F]{8}\s+/.test(line)) {
      continue;
    }
    insnCount++;
    const codePart = line.split('#')[0];
    if (AARCH64_FMA_RE.test(codePart)) {
      badLines.push(line.trim());
    }
  }
  assert.ok(insnCount > 0, `${label}: llvm-objdump decoded 0 instructions from ${binaryPath}`);
  assert.equal(
    badLines.length,
    0,
    `${label}: forbidden AArch64 FMA instructions detected (${badLines.length}):\n${badLines.slice(0, 10).join('\n')}`,
  );
  return insnCount;
}

async function assertZeroSymlinksAndHardlinks(dirPath) {
  const entries = await readdir(dirPath, { withFileTypes: true });
  for (const e of entries) {
    const full = path.join(dirPath, e.name);
    const st = await lstat(full);
    assert.equal(st.isSymbolicLink(), false, `Symlink forbidden: ${full}`);
    if (st.isDirectory()) {
      await assertZeroSymlinksAndHardlinks(full);
    } else if (st.isFile()) {
      assert.equal(st.nlink, 1, `Hardlink forbidden (nlink=${st.nlink}): ${full}`);
    }
  }
}

function bytesToCArray(name, buf) {
  const parts = [];
  for (let i = 0; i < buf.length; i++) parts.push(String(buf[i]));
  return `static const uint8_t ${name}[${buf.length}] = { ${parts.join(',')} };\n`;
}

// --- Shared TypeScript test fixtures ---
const MOD_ALPHA_SRC = `// SPDX-License-Identifier: MIT
let gAlphaBase: i32 = 10;

function alphaHelper(v: i32): i32 {
  return v + 3;
}

export function aUpdate(x: i32): i32 {
  return x + gAlphaBase;
}

@interpreted
export function alphaInterp(x: i32): i32 {
  gAlphaBase = gAlphaBase + x;
  return gAlphaBase;
}

@interpreted
export function alphaInterpCallsAot(x: i32): i32 {
  return alphaStep(x) + 1;
}

export function alphaStep(x: i32): i32 {
  return alphaHelper(x) + gAlphaBase;
}

export function alphaClosure(seed: i32): i32 {
  const adder = (n: i32): i32 => n + seed + gAlphaBase;
  return adder(7);
}
`;

const MOD_ALPHA_PATCH_SRC = `// SPDX-License-Identifier: MIT
let gAlphaBase: i32 = 10;

function patchScaleHelper(v: i32): i32 {
  return v * 100;
}

export function aUpdate(x: i32): i32 {
  return x * 10 + gAlphaBase + 1000;
}

export function alphaStep(x: i32): i32 {
  const scaled = patchScaleHelper(x);
  const combine = (bias: i32): i32 => scaled + gAlphaBase + bias;
  return combine(2);
}
`;

const MOD_BETA_SRC = `// SPDX-License-Identifier: MIT
let gBetaBase: i32 = 100;

function betaHelper(v: i32): i32 {
  return v * 2;
}

export function aUpdate(x: i32): i32 {
  return x * 3 + gBetaBase;
}

export function betaStep(x: i32): i32 {
  return betaHelper(x) + gBetaBase;
}

export function betaBump(delta: i32): i32 {
  gBetaBase = gBetaBase + delta;
  return gBetaBase;
}

export function betaClosure(seed: i32): i32 {
  const mul = (n: i32): i32 => n * seed + gBetaBase;
  return mul(4);
}
`;

const MOD_BETA_PATCH_SRC = `// SPDX-License-Identifier: MIT
let gBetaBase: i32 = 100;

export function aUpdate(x: i32): i32 {
  return x * 20 + gBetaBase + 2000;
}
`;

const MOD_GAMMA_DEV_SRC = `// SPDX-License-Identifier: MIT
let gGammaAcc: i32 = 50;

function gammaAdd(a: i32, b: i32): i32 {
  return a + b;
}

export function gammaRun(x: i32): i32 {
  gGammaAcc = gammaAdd(gGammaAcc, x);
  return gGammaAcc;
}
`;

const MOD_DELTA_LTO_SRC = `// SPDX-License-Identifier: MIT
let gDeltaBias: i32 = 7;

function deltaPrivateSquare(n: i32): i32 {
  return n * n;
}

export function deltaEval(x: i32): i32 {
  return deltaPrivateSquare(x) + gDeltaBias;
}
`;

const HOT_LIB_SRC = `// SPDX-License-Identifier: MIT
let gCounter: i32 = 10;

export function hotAdd(a: i32, b: i32): i32 {
  gCounter = gCounter + a + b;
  return gCounter;
}

export function hotMul(x: i32): i32 {
  return x * 7 + gCounter;
}
`;

// 0-ULP determinism kernel exercising FP mul+add chains (FMA trap!), transcendentals, Vec2f/Vec3f/Vec4f, and Mat4f.
const DETERMINISM_MATH_SRC = `// SPDX-License-Identifier: MIT
export function fpFmaSensitive(iter: i32): number {
  let acc: number = 1.0000001192092896;
  let a: number = 1.3333333333333333;
  let b: number = 0.7777777777777778;
  for (let i: i32 = 0; i < iter; i = i + 1) {
    acc = acc * a + b;
    acc = acc - (a * b) * 0.5;
    a = a * 0.999999 + 0.0000013;
    b = b * 1.0000007 - 0.0000009;
  }
  return acc;
}

export function fpTranscendentals(k: i32): number {
  const x: number = toF64(k) * 0.137 + 0.42;
  const s: number = Math.sin(x);
  const c: number = Math.cos(x);
  const q: number = Math.sqrt(s * s + c * c + 1.25);
  return s * c + q * 0.375;
}

export function fpVecMatKernel(step: i32): number {
  const s: f32 = toF32(step) * toF32(0.25) + toF32(0.5);
  const v2a: Vec2f = vec2f(s, toF32(1.5));
  const v2b: Vec2f = vec2f(toF32(2.25), toF32(-0.75));
  const d2: f32 = vecDot(vecAdd(v2a, v2b), v2b);

  const v3a: Vec3f = vecNormalize(vec3f(s, toF32(2.0), toF32(-1.25)));
  const v3b: Vec3f = vec3f(toF32(0.5), toF32(-1.5), toF32(3.0));
  const cr: Vec3f = vecCross(v3a, v3b);
  const d3: f32 = vecDot(cr, v3b) + vecLength(cr);

  const axis: Vec3f = vecNormalize(vec3f(toF32(0.0), toF32(1.0), toF32(0.25)));
  const rot: Quatf = quatfFromAxisAngle(axis, toF32(0.6));
  const trs: Mat4f = mat4fTRS(vec3f(toF32(1.0), toF32(-2.0), toF32(3.5)), rot, vec3f(toF32(1.25), toF32(0.75), toF32(1.5)));
  const proj: Mat4f = mat4fPerspective(toF32(1.0471976), toF32(1.7777778), toF32(0.1), toF32(100.0));
  const mvp: Mat4f = mat4Mul(proj, trs);
  const p4: Vec4f = mat4TransformVec4(mvp, vec4f(s, toF32(0.5), toF32(-2.0), toF32(1.0)));
  const d4: f32 = vecDot(p4, vec4f(toF32(1.0), toF32(0.5), toF32(0.25), toF32(0.125)));
  return toF64(d2) + toF64(d3) + toF64(d4);
}
`;

// ============================================================================
// 1. Native Build Descriptors (`eng/sdk-descriptors.mjs`)
// ============================================================================
test('sdk-descriptors.mjs renders ios-arm64-sim, Android 16 KB page alignment + -llog, rpath tsfg.pc, CMake runtime matrix + wasm32, and musl guard', () => {
  const zigHelper = renderZigSdkHelper({ platform: 'linux', arch: 'arm64', version: '1.0.0-rc.7' });
  assert.match(zigHelper, /\.ios => if \(target\.abi == \.simulator\) "ios-arm64-sim" else "ios-arm64"/);
  assert.match(zigHelper, /configureAndroid16KbPageAlignment/);
  assert.match(zigHelper, /link_z_max_page_size = 16384/);
  assert.match(zigHelper, /link_z_common_page_size = 16384/);
  assert.match(zigHelper, /module\.linkSystemLibrary\("log", \.\{\}\)/);
  assert.match(zigHelper, /linux_glibc_baseline = "2\.36"/);
  assert.match(zigHelper, /target\.abi\.isMusl\(\).*@panic\(/s);

  const cmakeLinux = renderCmakeConfig({ platform: 'linux', arch: 'arm64', version: '1.0.0-rc.7' });
  assert.match(cmakeLinux, /TSFG_RUNTIME_TARGETS_DIR/);
  assert.match(cmakeLinux, /_tsfg_is_wasm/);
  assert.match(cmakeLinux, /if\(ANDROID\)/);
  assert.match(cmakeLinux, /INTERFACE_LINK_LIBRARIES "m;dl;log"/);
  assert.match(cmakeLinux, /-Wl,-z,max-page-size=16384,-z,common-page-size=16384/);
  assert.match(cmakeLinux, /elseif\(APPLE\)/);
  assert.match(cmakeLinux, /elseif\(_tsfg_is_wasm\)/);

  const pcLinux = renderPkgConfig({ platform: 'linux', version: '1.0.0-rc.7' });
  assert.match(pcLinux, /-Wl,-rpath,\$\{libdir\}/);
  const pcMac = renderPkgConfig({ platform: 'macos', version: '1.0.0-rc.7' });
  assert.match(pcMac, /-Wl,-rpath,\$\{libdir\}/);
  assert.doesNotMatch(pcMac, /-ldl|-lpthread/);
});

// ============================================================================
// 2. iOS App Store Compliance Fail-Closed Rejection & CLI Policy Guards
// ============================================================================
test('tsfgc aot/build fails closed on iOS dynamic/exe modes (including without manifest emit and workspace upfront), --fast-dev --profile lto, and Android so without NDK', async (t) => {
  if (!IS_LINUX) {
    t.skip('Linux cross-toolchain test');
    return;
  }
  const tc = await ensureHostCrossToolchain({ needCoreIr: false, needStaticRuntimes: false });
  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-ios-policy-'));
  try {
    const sampleTs = path.join(workDir, 'app.ts');
    await writeFile(sampleTs, HOT_LIB_SRC, 'utf8');
    for (const iosTarget of ['ios-arm64', 'ios-arm64-sim', 'arm64-apple-ios16.0', 'arm64-apple-ios16.0-simulator']) {
      for (const badMode of ['hot-dylib', 'hot-so', 'hot-dll', 'dylib', 'exe']) {
        const res = spawnSync(tc.tsfgcExe, ['aot', sampleTs, '--target', iosTarget, '--mode', badMode], {
          encoding: 'utf8',
        });
        assert.notEqual(res.status, 0, `${iosTarget} --mode ${badMode} must exit non-zero`);
        assert.match(
          `${res.stdout}\n${res.stderr}`,
          /App Store compliance/i,
          `${iosTarget} --mode ${badMode} must emit App Store compliance diagnostic`,
        );
      }
    }

    // --fast-dev combined with --profile lto or --profile=release-lto must fail closed
    for (const badProfArgs of [
      ['aot', sampleTs, '--fast-dev', '--profile', 'lto', '--mode', 'obj'],
      ['aot', sampleTs, '--fast-dev', '--profile=lto', '--mode', 'obj'],
      ['aot', sampleTs, '--fast-dev', '--profile=release-lto', '--mode', 'obj'],
      ['aot', sampleTs, '--fast-dev', '--profile=release-patchable', '--mode', 'obj'],
    ]) {
      const r = spawnSync(tc.tsfgcExe, badProfArgs, { encoding: 'utf8' });
      assert.notEqual(r.status, 0, `${badProfArgs.join(' ')} must exit non-zero`);
      assert.match(`${r.stdout}\n${r.stderr}`, /--fast-dev cannot be combined with --profile/i);
    }

    // Also verify `tsfgc build` fails closed via CLI flags AND via `tsfg.project.json` manifest
    const projDir = path.join(workDir, 'ios-proj');
    await mkdir(path.join(projDir, 'src'), { recursive: true });
    await writeFile(path.join(projDir, 'src', 'main.ts'), HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(projDir, 'tsfg.project.json'), JSON.stringify({
      name: 'ios_disallowed_app',
      version: '0.1.0',
      entry: 'src/main.ts',
      emit: ['tbc', 'aot'],
      aotMode: 'hot-dylib',
    }, null, 2) + '\n', 'utf8');
    for (const iosTarget of ['ios-arm64', 'ios-arm64-sim']) {
      const cliBuild = spawnSync(tc.tsfgcExe, ['build', projDir, '--target', iosTarget, '--mode', 'hot-dylib'], { encoding: 'utf8' });
      assert.notEqual(cliBuild.status, 0, `tsfgc build --target ${iosTarget} --mode hot-dylib must exit non-zero`);
      assert.match(`${cliBuild.stdout}\n${cliBuild.stderr}`, /App Store compliance/i);

      const mfBuild = spawnSync(tc.tsfgcExe, ['build', projDir, '--target', iosTarget], { encoding: 'utf8' });
      assert.notEqual(mfBuild.status, 0, `tsfgc build manifest aotMode=hot-dylib on ${iosTarget} must exit non-zero`);
      assert.match(`${mfBuild.stdout}\n${mfBuild.stderr}`, /App Store compliance/i);
    }

    // Regression (#196 MEDIUM #8): `tsfgc build proj --target ios-arm64 --mode hot-dylib` MUST fail closed
    // even when `tsfg.project.json` omits the `emit` field!
    const projNoEmit = path.join(workDir, 'ios-proj-no-emit');
    await mkdir(path.join(projNoEmit, 'src'), { recursive: true });
    await writeFile(path.join(projNoEmit, 'src', 'main.ts'), HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(projNoEmit, 'tsfg.project.json'), JSON.stringify({
      name: 'ios_no_emit_app',
      version: '0.1.0',
      entry: 'src/main.ts',
    }, null, 2) + '\n', 'utf8');
    for (const iosTarget of ['ios-arm64', 'ios-arm64-sim']) {
      const r = spawnSync(tc.tsfgcExe, ['build', projNoEmit, '--target', iosTarget, '--mode', 'hot-dylib'], { encoding: 'utf8' });
      assert.notEqual(r.status, 0, `tsfgc build without manifest emit on ${iosTarget} --mode hot-dylib must exit non-zero`);
      assert.match(`${r.stdout}\n${r.stderr}`, /App Store compliance/i);
    }

    // Regression (#196 MEDIUM #8): workspace iOS compliance must validate ALL targets upfront before writing dist/
    const wsDir = path.join(workDir, 'ios-workspace');
    await mkdir(path.join(wsDir, 'src'), { recursive: true });
    await writeFile(path.join(wsDir, 'src', 'good.ts'), HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(wsDir, 'src', 'bad.ts'), HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(wsDir, 'tsfg.project.json'), JSON.stringify({
      name: 'ios_ws_test',
      version: '0.1.0',
      targets: [
        { name: 'good_pkg', entryFile: 'src/good.ts', emit: ['tbc'] },
        { name: 'bad_pkg', entryFile: 'src/bad.ts', emit: ['tbc', 'hot-dylib'] },
      ],
    }, null, 2) + '\n', 'utf8');
    const wsRes = spawnSync(tc.tsfgcExe, ['build', wsDir, '--target', 'ios-arm64'], { encoding: 'utf8' });
    assert.notEqual(wsRes.status, 0, 'workspace build with forbidden iOS target must fail closed');
    assert.match(`${wsRes.stdout}\n${wsRes.stderr}`, /App Store compliance/i);
    assert.equal(existsSync(path.join(wsDir, 'dist')), false, 'earlier workspace target must NOT write dist/ before upfront validation fails');
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

// ============================================================================
// 3. 9-Target Runtime Matrix + Apple Multi-Slice XCFramework
// ============================================================================
test('build-runtime-matrix.mjs builds all 9 stripped targets (0 /home/ DWARF leaks, pinned Apple minos) and build-apple-xcframework.mjs emits BinaryPath in Info.plist', async (t) => {
  if (!IS_LINUX) {
    t.skip('Linux cross-toolchain test');
    return;
  }
  assert.equal(RUNTIME_MATRIX_TARGETS.length, 9, 'Runtime matrix must declare all 9 targets');
  assert.ok(RUNTIME_MATRIX_TARGETS.some((x) => x.id === 'ios-arm64-sim'), 'ios-arm64-sim must be present');
  const targetSpecById = new Map(RUNTIME_MATRIX_TARGETS.map((x) => [x.id, x]));
  assert.equal(targetSpecById.get('macos-arm64')?.zigTarget, 'aarch64-macos.13.0');
  assert.equal(targetSpecById.get('ios-arm64')?.zigTarget, 'aarch64-ios.16.0');
  assert.equal(targetSpecById.get('ios-arm64-sim')?.zigTarget, 'aarch64-ios.16.0-simulator');

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-matrix-xcf-'));
  try {
    const matrixDir = path.join(workDir, 'tsfg-runtime-targets-1.0.0');
    const matrixRes = await buildRuntimeStaticMatrix(matrixDir, { version: '1.0.0', sha256SumsOut: false });
    assert.equal(matrixRes.manifest.targetCount, 9);

    const byId = new Map(matrixRes.manifest.targets.map((x) => [x.id, x]));
    assert.equal(byId.get('macos-arm64')?.machoPlatform, 'macos');
    assert.equal(byId.get('ios-arm64')?.machoPlatform, 'ios');
    assert.equal(byId.get('ios-arm64-sim')?.machoPlatform, 'iossimulator');
    assert.equal(byId.get('linux-arm64')?.format, 'elf64');
    assert.equal(byId.get('android-arm64')?.format, 'elf64');

    // Regression (#196 MEDIUM #11): every stripped archive must contain ZERO `/home/` DWARF path leaks
    const homeNeedle = Buffer.from('/home/');
    for (const entry of matrixRes.manifest.targets) {
      const archiveAbs = path.join(matrixDir, entry.path);
      const archiveBytes = await readFile(archiveAbs);
      assert.equal(
        archiveBytes.includes(homeNeedle),
        false,
        `runtime-matrix archive ${entry.path} leaked /home/ DWARF path`,
      );
    }

    const xcfDir = path.join(workDir, 'TsfgRuntime.xcframework');
    const xcfArchive = path.join(workDir, 'TsfgRuntime.xcframework.tar.gz');
    const xcfRes = await buildAppleXcframework(xcfDir, {
      matrixDir,
      archivePath: xcfArchive,
      version: '1.0.0',
    });
    assert.equal(xcfRes.verification.ok, true);
    assert.equal(xcfRes.verification.slices.length, 3);
    assert.ok(existsSync(xcfArchive) && xcfRes.archiveBytes > 1024);

    // Regression (#196 MEDIUM #12): Info.plist must include BinaryPath for all 3 slices
    const plistText = await readFile(path.join(xcfDir, 'Info.plist'), 'utf8');
    const binaryPathMatches = plistText.match(/<key>BinaryPath<\/key>\s*<string>libtsfg_runtime\.a<\/string>/g) ?? [];
    assert.equal(binaryPathMatches.length, 3, 'Info.plist must emit BinaryPath for all 3 XCFramework slices');

    // Static-library XCFramework must ship ONLY <slice>/Headers/module.modulemap (no duplicate Modules/ shadow)
    for (const sliceId of ['ios-arm64', 'ios-arm64-simulator', 'macos-arm64']) {
      assert.equal(existsSync(path.join(xcfDir, sliceId, 'Headers', 'module.modulemap')), true);
      assert.equal(existsSync(path.join(xcfDir, sliceId, 'Modules', 'module.modulemap')), false);
    }

    // Live Clang -fmodules check confirming `@import TsfgRuntime;` resolves cleanly without shadowed module errors
    const envP = resolveEnvPaths();
    if (envP.clang) {
      const modTestM = path.join(workDir, 'mod_import.m');
      const modCacheDir = path.join(workDir, 'clang-mod-cache');
      await writeFile(modTestM, '@import TsfgRuntime;\nuint32_t probe(void) { return tsfg_runtime_abi_version(); }\n', 'utf8');
      for (const sliceId of ['ios-arm64', 'ios-arm64-simulator', 'macos-arm64']) {
        runChecked(envP.clang, [
          '-fmodules',
          `-fmodules-cache-path=${modCacheDir}`,
          '-fsyntax-only',
          `-I${path.join(xcfDir, sliceId, 'Headers')}`,
          modTestM,
        ]);
      }
    }

    const recheck = await verifyAppleXcframework(xcfDir);
    assert.equal(recheck.ok, true);
    await assertZeroSymlinksAndHardlinks(xcfDir);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

// ============================================================================
// 4. Linux ARM64 LIVE under qemu-aarch64 (static-obj + .tpak, hot-so dlopen, exe, 0-ULP determinism + zero-FMA)
// ============================================================================
test('Linux ARM64 LIVE under qemu-aarch64: 4-module static-obj + .tpak, hot-so dlopen, exe, and 0-ULP x86_64 vs AArch64 FP/Vec/Mat4 determinism', async (t) => {
  if (!IS_LINUX) {
    t.skip('Linux qemu-aarch64 test');
    return;
  }
  const tc = await ensureHostCrossToolchain();
  if (!tc.qemuAarch64 || !tc.sysrootArm64 || !tc.frontendExe || !tc.coreIrLib) {
    t.skip('Missing qemu-aarch64, debian-sysroot-arm64, tsfg-frontend, or AArch64-enabled libtsfg_core_ir.so');
    return;
  }

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-arm64-live-'));
  try {
    const toolEnv = {
      ...process.env,
      TSFG_FRONTEND_EXE: tc.frontendExe,
      TSFG_CORE_IR_LIB: tc.coreIrLib,
      TSFG_LD_LLD: tc.ldLld,
      TSFG_LD64_LLD: tc.ld64Lld,
      TSFG_LLVM_OBJCOPY: tc.objcopy,
      TSFG_LOCKED_ZIG: tc.zig,
      TSFG_RUNTIME_LIB: tc.rtX64Lib,
      TSFG_LINUX_ARM64_RUNTIME_LIB: tc.rtArm64Lib,
    };
    const zigEnv = resolveZigCacheEnv();
    const runQemu = (binPath, args = []) =>
      runChecked(tc.qemuAarch64, ['-L', tc.sysrootArm64, binPath, ...args]);

    // --- 4a. 4-module static-obj + signed multi-module .tpak patch & rollback LIVE on AArch64 ---
    const alphaTs = path.join(workDir, 'mod_alpha.ts');
    const alphaPatchTs = path.join(workDir, 'mod_alpha_patch.ts');
    const betaTs = path.join(workDir, 'mod_beta.ts');
    const betaPatchTs = path.join(workDir, 'mod_beta_patch.ts');
    const gammaTs = path.join(workDir, 'mod_gamma_dev.ts');
    const deltaTs = path.join(workDir, 'mod_delta_lto.ts');
    await Promise.all([
      writeFile(alphaTs, MOD_ALPHA_SRC, 'utf8'),
      writeFile(alphaPatchTs, MOD_ALPHA_PATCH_SRC, 'utf8'),
      writeFile(betaTs, MOD_BETA_SRC, 'utf8'),
      writeFile(betaPatchTs, MOD_BETA_PATCH_SRC, 'utf8'),
      writeFile(gammaTs, MOD_GAMMA_DEV_SRC, 'utf8'),
      writeFile(deltaTs, MOD_DELTA_LTO_SRC, 'utf8'),
    ]);

    const privKeyPath = path.join(workDir, 'ed25519.key');
    const pubKeyPath = path.join(workDir, 'ed25519.pub');
    runChecked(tc.tsfgcExe, ['keygen', '--out-priv', privKeyPath, '--out-pub', pubKeyPath], { env: toolEnv });
    const pubRaw = await readFile(pubKeyPath);
    const pubKeyBytes = pubRaw.length === 32 ? pubRaw : Buffer.from(pubRaw.toString('utf8').trim(), 'hex');

    const aPatchOut = JSON.parse(runChecked(tc.tsfgcExe, [
      'aot', alphaPatchTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj',
      '--static-module', 'mod_alpha_patch', '--emit', 'tbc,static-obj', '--profile', 'release-patchable',
      '--out', path.join(workDir, 'mod_alpha_patch.o'),
    ], { env: toolEnv }).stdout.trim());
    const bPatchOut = JSON.parse(runChecked(tc.tsfgcExe, [
      'aot', betaPatchTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj',
      '--static-module', 'mod_beta_patch', '--emit', 'tbc,static-obj', '--profile', 'release-patchable',
      '--out', path.join(workDir, 'mod_beta_patch.o'),
    ], { env: toolEnv }).stdout.trim());

    const objs = {
      alpha: path.join(workDir, 'arm64_mod_alpha.o'),
      beta: path.join(workDir, 'arm64_mod_beta.o'),
      gamma: path.join(workDir, 'arm64_mod_gamma_dev.o'),
      delta: path.join(workDir, 'arm64_mod_delta_lto.o'),
    };
    runChecked(tc.tsfgcExe, ['aot', alphaTs, '--target', 'linux-arm64', '--mode', 'static-obj', '--static-module', 'mod_alpha', '--profile', 'release-patchable', '--out', objs.alpha], { env: toolEnv });
    runChecked(tc.tsfgcExe, ['aot', betaTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj', '--static-module', 'mod_beta', '--profile', 'release-patchable', '--out', objs.beta], { env: toolEnv });
    runChecked(tc.tsfgcExe, ['aot', gammaTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj', '--static-module', 'mod_gamma_dev', '--profile', 'dev-hotreload', '--out', objs.gamma], { env: toolEnv });
    runChecked(tc.tsfgcExe, ['aot', deltaTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj', '--static-module', 'mod_delta_lto', '--profile', 'release-lto', '--out', objs.delta], { env: toolEnv });

    const baseHashHex = '22'.repeat(32);
    const baseHashBytes = Buffer.from(baseHashHex, 'hex');
    const tpakPath = path.join(workDir, 'arm64_multi.tpak');
    runChecked(tc.tsfgcExe, [
      'pack-patch',
      '--tbc', `mod_alpha=${aPatchOut.bytecodePath}`,
      '--tbc', `mod_beta=${bPatchOut.bytecodePath}`,
      '--signing-key', privKeyPath,
      '--epoch', '1',
      '--base-hash', baseHashHex,
      '--slot-map', 'mod_alpha::aUpdate:0,mod_alpha::alphaStep:4,mod_beta::aUpdate:0',
      '-o', tpakPath,
    ], { env: toolEnv });
    const tpakBytes = await readFile(tpakPath);

    const staticHarnessC = path.join(workDir, 'arm64_static_harness.c');
    const staticExe = path.join(workDir, 'arm64_static_multi_bin');
    await writeFile(staticHarnessC, `
#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include "tsfg_runtime.h"

#define DECLARE_STATIC_MODULE(slug) \\
  extern const TsfgHotModuleDesc tsfg_static_module_##slug##_desc; \\
  extern const TsfgHotModuleDesc* tsfg_static_module_##slug##_desc_ptr(void); \\
  extern int32_t tsfg_static_module_##slug##_fn_count(void); \\
  extern void* tsfg_static_module_##slug##_get_fn(uint32_t fn_idx); \\
  extern void** tsfg_static_module_##slug##_redirect_table_ptr(void); \\
  extern uint32_t tsfg_static_module_##slug##_redirect_table_len(void); \\
  extern const TsfgPatchRedirectEntry* tsfg_static_module_##slug##_redirect_descriptors_ptr(void); \\
  extern const uint8_t* tsfg_static_module_##slug##_companion_tbc_ptr(void); \\
  extern size_t tsfg_static_module_##slug##_companion_tbc_len(void)

DECLARE_STATIC_MODULE(mod_alpha);
DECLARE_STATIC_MODULE(mod_beta);
DECLARE_STATIC_MODULE(mod_gamma_dev);
DECLARE_STATIC_MODULE(mod_delta_lto);

${bytesToCArray('g_pubkey', pubKeyBytes)}
${bytesToCArray('g_base_hash', baseHashBytes)}
${bytesToCArray('g_tpak', tpakBytes)}

static TsfgVal mk_i32(int32_t v) { TsfgVal o = {0}; o.tag = TSFG_TAG_I32; o.payload = (uint64_t)(uint32_t)v; return o; }
static int32_t as_i32(TsfgVal v) { return (int32_t)(uint32_t)v.payload; }
static int32_t call1(TsfgModuleHandle m, const char* n, int32_t x, int32_t* out) {
  TsfgVal a = mk_i32(x); TsfgVal rv = {0}; rv.tag = TSFG_TAG_UNDEFINED;
  int32_t st = tsfg_module_call(m, n, &a, 1, &rv);
  if (st != 0) return st;
  *out = as_i32(rv);
  return 0;
}

int main(void) {
  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 256u * 1024u, 1u);
  if (!eng) return 10;
  TsfgStaticHotModuleBind ba = {
    .struct_size = (uint32_t)sizeof(ba),
    .desc = &tsfg_static_module_mod_alpha_desc,
    .patch_redirect_table = tsfg_static_module_mod_alpha_redirect_table_ptr(),
    .patch_redirect_descs = tsfg_static_module_mod_alpha_redirect_descriptors_ptr(),
    .patch_redirect_count = tsfg_static_module_mod_alpha_redirect_table_len(),
    .companion_tbc_ptr = tsfg_static_module_mod_alpha_companion_tbc_ptr(),
    .companion_tbc_len = tsfg_static_module_mod_alpha_companion_tbc_len(),
    .module_name = "mod_alpha",
    .aot_fn_count = (uint32_t)tsfg_static_module_mod_alpha_fn_count(),
    .aot_get_fn = tsfg_static_module_mod_alpha_get_fn
  };
  TsfgStaticHotModuleBind bb = {
    .struct_size = (uint32_t)sizeof(bb),
    .desc = &tsfg_static_module_mod_beta_desc,
    .patch_redirect_table = tsfg_static_module_mod_beta_redirect_table_ptr(),
    .patch_redirect_descs = tsfg_static_module_mod_beta_redirect_descriptors_ptr(),
    .patch_redirect_count = tsfg_static_module_mod_beta_redirect_table_len(),
    .companion_tbc_ptr = tsfg_static_module_mod_beta_companion_tbc_ptr(),
    .companion_tbc_len = tsfg_static_module_mod_beta_companion_tbc_len(),
    .module_name = "mod_beta",
    .aot_fn_count = (uint32_t)tsfg_static_module_mod_beta_fn_count(),
    .aot_get_fn = tsfg_static_module_mod_beta_get_fn
  };
  TsfgStaticHotModuleBind bg = {
    .struct_size = (uint32_t)sizeof(bg),
    .desc = &tsfg_static_module_mod_gamma_dev_desc,
    .patch_redirect_table = tsfg_static_module_mod_gamma_dev_redirect_table_ptr(),
    .patch_redirect_descs = tsfg_static_module_mod_gamma_dev_redirect_descriptors_ptr(),
    .patch_redirect_count = tsfg_static_module_mod_gamma_dev_redirect_table_len(),
    .module_name = "mod_gamma_dev",
    .aot_fn_count = (uint32_t)tsfg_static_module_mod_gamma_dev_fn_count(),
    .aot_get_fn = tsfg_static_module_mod_gamma_dev_get_fn
  };
  TsfgStaticHotModuleBind bd = {
    .struct_size = (uint32_t)sizeof(bd),
    .desc = &tsfg_static_module_mod_delta_lto_desc,
    .patch_redirect_table = tsfg_static_module_mod_delta_lto_redirect_table_ptr(),
    .patch_redirect_descs = tsfg_static_module_mod_delta_lto_redirect_descriptors_ptr(),
    .patch_redirect_count = tsfg_static_module_mod_delta_lto_redirect_table_len(),
    .module_name = "mod_delta_lto",
    .aot_fn_count = (uint32_t)tsfg_static_module_mod_delta_lto_fn_count(),
    .aot_get_fn = tsfg_static_module_mod_delta_lto_get_fn
  };
  TsfgModuleHandle ma = tsfg_engine_load_static_hot_module_ex(eng, &ba, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mb = tsfg_engine_load_static_hot_module_ex(eng, &bb, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle mg = tsfg_engine_load_static_hot_module_ex(eng, &bg, TSFG_LOAD_AUTO_INIT);
  TsfgModuleHandle md = tsfg_engine_load_static_hot_module_ex(eng, &bd, TSFG_LOAD_AUTO_INIT);
  if (!ma || !mb || !mg || !md) return 11;
  int32_t r = 0;
  if (call1(ma, "alphaStep", 5, &r) != 0 || r != 18) return 21;
  if (call1(mb, "betaStep", 5, &r) != 0 || r != 110) return 22;
  if (call1(mg, "gammaRun", 12, &r) != 0 || r != 62) return 23;
  if (call1(md, "deltaEval", 6, &r) != 0 || r != 43) return 24;
  if (call1(ma, "alphaInterp", 5, &r) != 0 || r != 15) return 25;
  if (call1(ma, "alphaInterpCallsAot", 5, &r) != 0 || r != 24) return 26;
  if (call1(ma, "alphaClosure", 2, &r) != 0 || r != 24) return 27;
  if (call1(mb, "betaBump", 5, &r) != 0 || r != 105) return 28;
  if (call1(mb, "betaClosure", 3, &r) != 0 || r != 117) return 29;
  if (tsfg_engine_set_tpak_public_key(eng, g_pubkey) != 0) return 31;
  if (tsfg_engine_set_tpak_base_hash(eng, g_base_hash) != 0) return 32;
  TsfgTpakStatus st = {0}; st.struct_size = (uint32_t)sizeof(st);
  if (tsfg_engine_mount_tpak(eng, g_tpak, sizeof(g_tpak), &st) != 0 || st.has_active_tpak != 1) return 33;
  if (call1(ma, "alphaStep", 5, &r) != 0 || r != 517) return 34;
  if (call1(ma, "alphaInterpCallsAot", 5, &r) != 0 || r != 518) return 35;
  if (call1(ma, "aUpdate", 5, &r) != 0 || r != 1065) return 36;
  if (call1(mb, "aUpdate", 5, &r) != 0 || r != 2205) return 37;
  if (call1(mb, "betaStep", 5, &r) != 0 || r != 115) return 38;
  if (tsfg_engine_rollback_tpak(eng, &st) != 0 || st.has_active_tpak != 0) return 39;
  if (call1(ma, "alphaStep", 5, &r) != 0 || r != 23) return 40;
  if (call1(ma, "aUpdate", 5, &r) != 0 || r != 20) return 41;
  if (call1(mb, "aUpdate", 5, &r) != 0 || r != 120) return 42;
  tsfg_engine_destroy(eng);
  printf("ARM64_STATIC_MULTI_TPAK_OK\\n");
  return 0;
}
`, 'utf8');

    runChecked(tc.zig, [
      'cc', '-target', 'aarch64-linux-gnu.2.36', '-O2', '-fno-lto', '-fno-fast-math',
      `-I${path.join(REPO_ROOT, 'include')}`,
      staticHarnessC, objs.alpha, objs.beta, objs.gamma, objs.delta, tc.rtArm64Lib,
      '-lm', '-lpthread', '-ldl', '-o', staticExe,
    ], { env: zigEnv });
    const staticRun = runQemu(staticExe);
    assert.match(staticRun.stdout, /ARM64_STATIC_MULTI_TPAK_OK/);

    // --- 4b. hot-so loaded via dlopen (`tsfg_engine_load_hot_library_ex`) LIVE under qemu-aarch64 ---
    const hotTs = path.join(workDir, 'hot_mod.ts');
    await writeFile(hotTs, HOT_LIB_SRC, 'utf8');
    const hotSoPath = path.join(workDir, 'libhot_mod.so');
    const hotRes = JSON.parse(runChecked(tc.tsfgcExe, [
      'aot', hotTs, '--target', 'linux-aarch64-gnu', '--mode', 'hot-so',
      '--profile', 'release-patchable', '--out', hotSoPath,
    ], { env: toolEnv }).stdout.trim());
    assert.equal(hotRes.status, 'ok');
    assert.ok(existsSync(hotSoPath));

    const dlopenHostC = path.join(workDir, 'arm64_dlopen_host.c');
    const dlopenHostBin = path.join(workDir, 'arm64_dlopen_host');
    await writeFile(dlopenHostC, `
#include <stdio.h>
#include <stdint.h>
#include "tsfg_runtime.h"
int main(int argc, char** argv) {
  if (argc < 2) return 1;
  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 256u * 1024u, 1u);
  if (!eng) return 2;
  TsfgModuleHandle mod = tsfg_engine_load_hot_library_ex(eng, argv[1], TSFG_LOAD_AUTO_INIT);
  if (!mod) return 3;
  TsfgVal args[2] = {{0}, {0}};
  args[0].tag = TSFG_TAG_I32; args[0].payload = 7;
  args[1].tag = TSFG_TAG_I32; args[1].payload = 5;
  TsfgVal rv = {0};
  if (tsfg_module_call(mod, "hotAdd", args, 2, &rv) != 0) return 4;
  int32_t v1 = (int32_t)(uint32_t)rv.payload; // 10 + 7 + 5 = 22
  TsfgVal a1 = {0}; a1.tag = TSFG_TAG_I32; a1.payload = 3;
  if (tsfg_module_call(mod, "hotMul", &a1, 1, &rv) != 0) return 5;
  int32_t v2 = (int32_t)(uint32_t)rv.payload; // 3 * 7 + 22 = 43
  tsfg_engine_unload_module(eng, mod);
  tsfg_engine_destroy(eng);
  if (v1 != 22 || v2 != 43) { fprintf(stderr, "got v1=%d v2=%d\\n", v1, v2); return 6; }
  printf("ARM64_HOT_SO_DLOPEN_OK v1=%d v2=%d\\n", v1, v2);
  return 0;
}
`, 'utf8');
    runChecked(tc.zig, [
      'cc', '-target', 'aarch64-linux-gnu.2.36', '-O2', '-fno-lto', '-rdynamic',
      `-I${path.join(REPO_ROOT, 'include')}`,
      dlopenHostC, tc.rtArm64Lib, '-lm', '-lpthread', '-ldl', '-o', dlopenHostBin,
    ], { env: zigEnv });
    const dlopenRun = runQemu(dlopenHostBin, [hotSoPath]);
    assert.match(dlopenRun.stdout, /ARM64_HOT_SO_DLOPEN_OK v1=22 v2=43/);

    // --- 4c. Standalone AArch64 exe (`--target linux-aarch64-gnu --mode exe`) LIVE under qemu-aarch64 ---
    const exeTs = path.join(workDir, 'standalone_exe.ts');
    await writeFile(exeTs, `// SPDX-License-Identifier: MIT\nexport function main(a: i32, b: i32): i32 { return (a + b) * 7; }\n`, 'utf8');
    const arm64ExePath = path.join(workDir, 'standalone_arm64_exe');
    const exeRes = JSON.parse(runChecked(tc.tsfgcExe, [
      'aot', exeTs, '--target', 'linux-aarch64-gnu', '--mode', 'exe',
      '--profile', 'release-patchable', '--out', arm64ExePath,
    ], { env: toolEnv }).stdout.trim());
    assert.equal(exeRes.status, 'ok');
    assert.ok(existsSync(arm64ExePath));
    const exeRun = runQemu(arm64ExePath, ['--entry', 'main', '--args', '4,5']);
    const exeOut = JSON.parse(exeRun.stdout.trim().split('\n').pop());
    assert.equal(exeOut.status, 'ok');
    assert.equal(exeOut.i32, 63);

    // --- 4d. 0-ULP Determinism: x86_64 native vs linux-aarch64-gnu under qemu-aarch64 + Zero FMA audit ---
    const detTs = path.join(workDir, 'det_math.ts');
    await writeFile(detTs, DETERMINISM_MATH_SRC, 'utf8');
    const detObjX64 = path.join(workDir, 'det_math_x64.o');
    const detObjArm64 = path.join(workDir, 'det_math_arm64.o');
    runChecked(tc.tsfgcExe, [
      'aot', detTs, '--target', 'linux-x86_64-gnu', '--mode', 'static-obj',
      '--static-module', 'det_math', '--profile', 'release-patchable', '--out', detObjX64,
    ], { env: toolEnv });
    runChecked(tc.tsfgcExe, [
      'aot', detTs, '--target', 'linux-aarch64-gnu', '--mode', 'static-obj',
      '--static-module', 'det_math', '--profile', 'release-patchable', '--out', detObjArm64,
    ], { env: toolEnv });

    // Audit AArch64 object disassembly for ZERO FMA instructions!
    assertNoAArch64Fma(tc.objdump, detObjArm64, 'linux-aarch64-gnu det_math.o');

    const detHostC = path.join(workDir, 'det_host.c');
    await writeFile(detHostC, `
#include <stdio.h>
#include <stdint.h>
#include <inttypes.h>
#include "tsfg_runtime.h"

extern const TsfgHotModuleDesc tsfg_static_module_det_math_desc;
extern int32_t tsfg_static_module_det_math_fn_count(void);
extern void* tsfg_static_module_det_math_get_fn(uint32_t fn_idx);
extern void** tsfg_static_module_det_math_redirect_table_ptr(void);
extern uint32_t tsfg_static_module_det_math_redirect_table_len(void);
extern const TsfgPatchRedirectEntry* tsfg_static_module_det_math_redirect_descriptors_ptr(void);

static int call_f64(TsfgModuleHandle m, const char* fn, int32_t arg0, uint64_t* out_bits) {
  TsfgVal a = {0}; a.tag = TSFG_TAG_I32; a.payload = (uint64_t)(uint32_t)arg0;
  TsfgVal rv = {0}; rv.tag = TSFG_TAG_UNDEFINED;
  int32_t st = tsfg_module_call(m, fn, &a, 1, &rv);
  if (st != 0) return st;
  *out_bits = rv.payload;
  return 0;
}

int main(void) {
  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 256u * 1024u, 1u);
  if (!eng) return 1;
  TsfgStaticHotModuleBind b = {
    .struct_size = (uint32_t)sizeof(b),
    .desc = &tsfg_static_module_det_math_desc,
    .patch_redirect_table = tsfg_static_module_det_math_redirect_table_ptr(),
    .patch_redirect_descs = tsfg_static_module_det_math_redirect_descriptors_ptr(),
    .patch_redirect_count = tsfg_static_module_det_math_redirect_table_len(),
    .module_name = "det_math",
    .aot_fn_count = (uint32_t)tsfg_static_module_det_math_fn_count(),
    .aot_get_fn = tsfg_static_module_det_math_get_fn
  };
  TsfgModuleHandle mod = tsfg_engine_load_static_hot_module_ex(eng, &b, TSFG_LOAD_AUTO_INIT);
  if (!mod) return 2;
  uint64_t b1 = 0, b2 = 0, b3 = 0;
  if (call_f64(mod, "fpFmaSensitive", 64, &b1) != 0) return 3;
  if (call_f64(mod, "fpTranscendentals", 17, &b2) != 0) return 4;
  if (call_f64(mod, "fpVecMatKernel", 9, &b3) != 0) return 5;
  printf("{\\"fma\\":\\"0x%016" PRIx64 "\\",\\"trig\\":\\"0x%016" PRIx64 "\\",\\"vecmat\\":\\"0x%016" PRIx64 "\\"}\\n", b1, b2, b3);
  tsfg_engine_destroy(eng);
  return 0;
}
`, 'utf8');

    const detBinX64 = path.join(workDir, 'det_x64');
    const detBinArm64 = path.join(workDir, 'det_arm64');
    runChecked(tc.zig, [
      'cc', '-target', 'x86_64-linux-gnu.2.36', '-mcpu=x86_64_v2', '-O2', '-fno-lto', '-fno-fast-math',
      `-I${path.join(REPO_ROOT, 'include')}`, detHostC, detObjX64, tc.rtX64Lib, '-lm', '-lpthread', '-ldl', '-o', detBinX64,
    ], { env: zigEnv });
    runChecked(tc.zig, [
      'cc', '-target', 'aarch64-linux-gnu.2.36', '-O2', '-fno-lto', '-fno-fast-math',
      `-I${path.join(REPO_ROOT, 'include')}`, detHostC, detObjArm64, tc.rtArm64Lib, '-lm', '-lpthread', '-ldl', '-o', detBinArm64,
    ], { env: zigEnv });

    const x64Bits = JSON.parse(runChecked(detBinX64, []).stdout.trim());
    const arm64Bits = JSON.parse(runQemu(detBinArm64).stdout.trim());
    assert.deepEqual(arm64Bits, x64Bits, `0-ULP determinism mismatch between x86_64 (${JSON.stringify(x64Bits)}) and AArch64 (${JSON.stringify(arm64Bits)})`);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

// ============================================================================
// 5. macOS ARM64, Android ARM64 (16 KB), & iOS/iOS-sim Cross-AOT Verification
// ============================================================================
test('macOS ARM64 (hot-dylib + dylib + static-obj), Android ARM64 (16 KB hot-so + static-obj), and iOS/iOS-sim (static-obj) pass Mach-O/ELF/16KB/zero-FMA/negative audits', async (t) => {
  if (!IS_LINUX) {
    t.skip('Linux cross-toolchain test');
    return;
  }
  const tc = await ensureHostCrossToolchain({ needCoreIr: true, needStaticRuntimes: true });
  if (!tc.frontendExe || !tc.coreIrLib || !tc.ld64Lld || !tc.ldLld || !tc.objdump) {
    t.skip('Missing required cross-link toolchain binaries');
    return;
  }

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-arm64-cross-'));
  try {
    const toolEnv = {
      ...process.env,
      TSFG_FRONTEND_EXE: tc.frontendExe,
      TSFG_CORE_IR_LIB: tc.coreIrLib,
      TSFG_LD_LLD: tc.ldLld,
      TSFG_LD64_LLD: tc.ld64Lld,
      TSFG_LLVM_OBJCOPY: tc.objcopy,
      TSFG_LOCKED_ZIG: tc.zig,
      TSFG_MACOS_ARM64_RUNTIME_LIB: tc.rtMacosLib,
    };
    const mathTs = path.join(workDir, 'kernel.ts');
    await writeFile(mathTs, DETERMINISM_MATH_SRC + '\n' + HOT_LIB_SRC, 'utf8');

    // --- 5a. macOS ARM64: static-obj + hot-dylib via ld64.lld -adhoc_codesign + standalone dylib @rpath ---
    const macObj = path.join(workDir, 'kernel_macos.o');
    const macDylib = path.join(workDir, 'libkernel_macos.dylib');
    const macStandaloneDylib = path.join(workDir, 'libkernel_standalone.dylib');
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'macos-arm64', '--mode', 'static-obj',
      '--static-module', 'kernel_mac', '--profile', 'release-patchable', '--out', macObj,
    ], { env: toolEnv });
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'macos-arm64', '--mode', 'hot-dylib',
      '--profile', 'release-patchable', '--out', macDylib,
    ], { env: toolEnv });
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'macos-arm64', '--mode', 'dylib',
      '--profile', 'release-patchable', '--out', macStandaloneDylib,
    ], { env: toolEnv });

    const macInfo = await inspectMachO64Binary(macDylib);
    assert.equal(macInfo.isMachO64, true);
    assert.equal(macInfo.isArm64, true);
    assert.equal(macInfo.hasBuildVersion, true);
    assert.equal(macInfo.platform, MACHO_PLATFORM_MACOS);
    assert.equal(macInfo.installName, '@rpath/libkernel_macos.dylib');
    assert.equal(macInfo.hasCodeSignature, true, 'macOS ARM64 hot-dylib must have LC_CODE_SIGNATURE');
    assert.equal(macInfo.codeSignatureValidSuperBlob, true, 'macOS ARM64 LC_CODE_SIGNATURE must have valid CSMAGIC_EMBEDDED_SIGNATURE');
    assert.equal(macInfo.ok, true);

    // Non-hot standalone dylib must also bake `@rpath/<basename>`, never temp `.tsfg_inode_*` path
    const macStandaloneInfo = await inspectMachO64Binary(macStandaloneDylib);
    assert.equal(macStandaloneInfo.isMachO64, true);
    assert.equal(macStandaloneInfo.isArm64, true);
    assert.equal(macStandaloneInfo.installName, '@rpath/libkernel_standalone.dylib');
    assert.equal(macStandaloneInfo.hasCodeSignature, true);
    assert.equal(macStandaloneInfo.codeSignatureValidSuperBlob, true);
    assert.equal(macStandaloneInfo.ok, true);

    const macAudit = JSON.parse(runChecked(tc.tsfgcExe, [
      'audit', '--binaries', `${macDylib},${macStandaloneDylib},${macObj}`, '--expect-macho-platform', 'macos', '--skip-isa',
    ], { env: toolEnv }).stdout.trim());
    assert.equal(macAudit.ok, true, `tsfgc audit failed on macOS artifacts: ${JSON.stringify(macAudit)}`);

    if (tc.nm) {
      const nmOut = runChecked(tc.nm, ['-gU', macDylib]).stdout;
      assert.match(nmOut, /_tsfg_hot_module_fn_count/);
      assert.match(nmOut, /_tsfg_hot_module_get_fn/);
      assert.match(nmOut, /_tsfg_patch_redirect_table_ptr/);
    }
    assertNoAArch64Fma(tc.objdump, macDylib, 'macos-arm64 hot-dylib');
    assertNoAArch64Fma(tc.objdump, macObj, 'macos-arm64 static-obj');

    // --- 5b. Android ARM64: static-obj + 16 KB PT_LOAD hot-so ---
    const andObj = path.join(workDir, 'kernel_android.o');
    const andSo = path.join(workDir, 'libkernel_android.so');
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'android-arm64', '--mode', 'static-obj',
      '--static-module', 'kernel_android', '--profile', 'release-patchable', '--out', andObj,
    ], { env: toolEnv });
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'android-arm64', '--mode', 'hot-so',
      '--profile', 'release-patchable', '--out', andSo,
    ], { env: toolEnv });

    const andAudit = JSON.parse(runChecked(tc.tsfgcExe, [
      'audit', '--binaries', andSo, '--require-16kb-align', '--skip-isa',
    ], { env: toolEnv }).stdout.trim());
    assert.equal(andAudit.ok, true, `Android 16 KB audit failed: ${JSON.stringify(andAudit)}`);
    assertNoAArch64Fma(tc.objdump, andSo, 'android-arm64 hot-so');
    assertNoAArch64Fma(tc.objdump, andObj, 'android-arm64 static-obj');

    // --- 5c. iOS ARM64 & iOS ARM64 Simulator: static-obj with distinct LC_BUILD_VERSION platforms ---
    const iosObj = path.join(workDir, 'kernel_ios.o');
    const iosSimObj = path.join(workDir, 'kernel_ios_sim.o');
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'ios-arm64', '--mode', 'static-obj',
      '--static-module', 'kernel_ios', '--profile', 'release-patchable', '--out', iosObj,
    ], { env: toolEnv });
    runChecked(tc.tsfgcExe, [
      'aot', mathTs, '--target', 'ios-arm64-sim', '--mode', 'static-obj',
      '--static-module', 'kernel_ios_sim', '--profile', 'release-patchable', '--out', iosSimObj,
    ], { env: toolEnv });

    const iosInfo = await inspectMachO64Binary(iosObj);
    assert.equal(iosInfo.isMachO64, true);
    assert.equal(iosInfo.isArm64, true);
    assert.equal(iosInfo.platform, MACHO_PLATFORM_IOS);
    const iosSimInfo = await inspectMachO64Binary(iosSimObj);
    assert.equal(iosSimInfo.isMachO64, true);
    assert.equal(iosSimInfo.isArm64, true);
    assert.equal(iosSimInfo.platform, MACHO_PLATFORM_IOSSIMULATOR);

    const iosAudit = JSON.parse(runChecked(tc.tsfgcExe, [
      'audit', '--binaries', iosObj, '--expect-macho-platform', 'ios', '--skip-isa',
    ], { env: toolEnv }).stdout.trim());
    assert.equal(iosAudit.ok, true, `iOS audit failed: ${JSON.stringify(iosAudit)}`);
    const iosSimAudit = JSON.parse(runChecked(tc.tsfgcExe, [
      'audit', '--binaries', iosSimObj, '--expect-macho-platform', 'ios-sim', '--skip-isa',
    ], { env: toolEnv }).stdout.trim());
    assert.equal(iosSimAudit.ok, true, `iOS-sim audit failed: ${JSON.stringify(iosSimAudit)}`);

    assertNoAArch64Fma(tc.objdump, iosObj, 'ios-arm64 static-obj');
    assertNoAArch64Fma(tc.objdump, iosSimObj, 'ios-arm64-sim static-obj');

    // --- 5d. Fail-closed `tsfgc audit` negative tests (bogus, truncated ELF/Mach-O, mismatched flags) ---
    const bogusBin = path.join(workDir, 'bogus.bin');
    const truncMacho = path.join(workDir, 'trunc_8byte.macho');
    const truncElf = path.join(workDir, 'trunc_10byte.elf');
    await Promise.all([
      writeFile(bogusBin, Buffer.from('not-a-binary-payload')),
      writeFile(truncMacho, Buffer.from([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01])),
      writeFile(truncElf, Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00])),
    ]);
    const negativeCases = [
      ['audit', '--binaries', bogusBin, '--require-16kb-align', '--expect-macho-platform', 'ios', '--skip-isa'],
      ['audit', '--binaries', truncMacho, '--expect-macho-platform', 'macos', '--skip-isa'],
      ['audit', '--binaries', truncElf, '--skip-isa'],
      ['audit', '--binaries', andSo, '--expect-macho-platform', 'ios', '--skip-isa'],
      ['audit', '--binaries', macDylib, '--require-16kb-align', '--skip-isa'],
      ['audit', '--binaries', andObj, '--require-16kb-align', '--skip-isa'],
    ];
    for (const negArgs of negativeCases) {
      const r = spawnSync(tc.tsfgcExe, negArgs, { encoding: 'utf8', env: toolEnv });
      assert.equal(r.status, 2, `negative audit case must exit 2 (not crash or pass): ${negArgs.join(' ')}\nstderr=${r.stderr}`);
      const parsed = JSON.parse(r.stdout.trim());
      assert.equal(parsed.ok, false, `negative audit case must report ok=false: ${negArgs.join(' ')}`);
      assert.ok(Array.isArray(parsed.violations) && parsed.violations.length > 0);
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

// ============================================================================
// 6. Linux ARM64 SDK + AOT Toolchain Packaging & LIVE qemu-aarch64 Native Host Smoke
// ============================================================================
test('tsfg-sdk-linux-arm64 + tsfg-aot-toolchain-linux-arm64 build, audit cleanly, and run native ARM64 tsfgc+frontend+core-ir LIVE under qemu-aarch64', async (t) => {
  if (!IS_LINUX) {
    t.skip('Linux ARM64 SDK packaging test');
    return;
  }
  const tc = await ensureHostCrossToolchain({ needCoreIr: false, needStaticRuntimes: false });
  if (!tc.qemuAarch64 || !tc.sysrootArm64 || !tc.llvmArm64Bin) {
    t.skip('Missing qemu-aarch64, debian-sysroot-arm64, or llvm-arm64 cache');
    return;
  }

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-linux-arm64-sdk-'));
  try {
    const sdkDir = path.join(workDir, 'tsfg-sdk-linux-arm64');
    const sdkArchive = path.join(workDir, 'tsfg-sdk-linux-arm64.tar.gz');
    const tcDir = path.join(workDir, 'tsfg-aot-toolchain-linux-arm64');
    const tcArchive = path.join(workDir, 'tsfg-aot-toolchain-linux-arm64.tar.gz');

    const sdkRes = await buildLinuxArm64ProductSdk(sdkDir, {
      archivePath: sdkArchive,
      version: '1.0.0',
      requireCoreIrSo: true,
      requireWasmCoreIr: true,
      requireAArch64CoreIr: true,
    });
    assert.equal(sdkRes.manifest.sdkName, 'tsfg-sdk-linux-arm64');
    assert.equal(sdkRes.manifest.target.target, 'linux-aarch64-gnu');
    assert.equal(sdkRes.manifest.components.coreIrSharedLib, true);
    assert.equal(sdkRes.manifest.components.coreIrWasm32Target, true);
    assert.equal(sdkRes.manifest.components.coreIrAArch64Target, true);
    assert.equal(sdkRes.manifest.zeroNodeAudit.nodeBinaries, 0);
    assert.equal(sdkRes.manifest.zeroNodeAudit.productScripts, 0);
    assert.ok(Array.isArray(sdkRes.manifest.isaBaselineAudits) && sdkRes.manifest.isaBaselineAudits.length === 3, 'ARM64 SDK must record AArch64 zero-FMA/zero-SVE ISA baseline audits');
    for (const b of sdkRes.manifest.isaBaselineAudits) {
      assert.equal(b.ok, true);
      assert.equal(b.fmaCount, 0);
      assert.equal(b.sveCount, 0);
    }
    assert.ok(existsSync(sdkArchive) && sdkRes.archiveBytes > 1024);

    const tcRes = await buildLinuxArm64AotToolchain(tcDir, {
      archivePath: tcArchive,
      version: '1.0.0',
    });
    assert.equal(tcRes.manifest.sdkName, 'tsfg-aot-toolchain-linux-arm64');
    assert.equal(tcRes.manifest.components.ldLld, true);
    assert.equal(tcRes.manifest.components.wasmLd, true);
    assert.equal(tcRes.manifest.components.ld64Lld, true);
    assert.ok(Array.isArray(tcRes.manifest.hostRuntimeDependencies), 'AOT toolchain manifest must record hostRuntimeDependencies');
    assert.ok(existsSync(tcArchive) && tcRes.archiveBytes > 1024);

    await assertZeroSymlinksAndHardlinks(sdkDir);
    await assertZeroSymlinksAndHardlinks(tcDir);

    // Host `tsfgc audit` verifies BOTH ARM64 SDK and ARM64 AOT toolchain
    const auditOut = JSON.parse(runChecked(tc.tsfgcExe, [
      'audit', '--sdk', sdkDir, '--aot-toolchain', tcDir, '--max-glibc', '2.36', '--skip-isa',
    ]).stdout.trim());
    assert.equal(auditOut.ok, true, `tsfgc audit failed on ARM64 SDK: ${JSON.stringify(auditOut)}`);

    // LIVE qemu-aarch64 smoke test: run native ARM64 `tsfgc` + `tsfg-frontend` + `libtsfg_core_ir.so`
    // + ARM64 `ld.lld` / `ld64.lld` trampolines!
    const arm64Tsfgc = path.join(sdkDir, 'bin', 'tsfgc');
    const smokeTs = path.join(workDir, 'smoke_arm64.ts');
    await writeFile(smokeTs, `// SPDX-License-Identifier: MIT\nexport function main(a: i32, b: i32): i32 { return a * 10 + b; }\n`, 'utf8');

    const qemuEnv = { ...process.env };
    for (const k of [
      'TSFG_CORE_IR_LIB',
      'TSFG_CORE_IR_EXE',
      'TSFG_FRONTEND_EXE',
      'TSFG_SDK_ROOT',
      'TSFG_RUNTIME_LIB',
      'TSFG_LINUX_ARM64_RUNTIME_LIB',
      'TSFG_LOCKED_LLVM',
      'TSFG_LD_LLD',
      'TSFG_LD64_LLD',
      'TSFG_LLVM_OBJCOPY',
    ]) {
      delete qemuEnv[k];
    }
    qemuEnv.QEMU_LD_PREFIX = tc.sysrootArm64;
    qemuEnv.TSFG_AOT_TOOLCHAIN_DIR = tcDir;
    const verRun = runChecked(tc.qemuAarch64, ['-L', tc.sysrootArm64, arm64Tsfgc, 'version'], { env: qemuEnv });
    assert.match(verRun.stdout, /linux-aarch64-gnu/);

    const runRes = runChecked(tc.qemuAarch64, [
      '-L', tc.sysrootArm64, arm64Tsfgc, 'run', smokeTs, '--args', '4,2', '--json',
    ], { env: qemuEnv });
    const runJson = JSON.parse(runRes.stdout.trim().split('\n').pop());
    assert.equal(runJson.status, 'ok');
    assert.equal(runJson.i32, 42);

    // Also smoke-test native ARM64 `tsfgc aot --target linux-aarch64-gnu --mode hot-so` under qemu-aarch64!
    const arm64HotSo = path.join(workDir, 'libsmoke_from_arm64_host.so');
    const aotRun = runChecked(tc.qemuAarch64, [
      '-L', tc.sysrootArm64, arm64Tsfgc, 'aot', smokeTs,
      '--target', 'linux-aarch64-gnu', '--mode', 'hot-so', '--out', arm64HotSo,
    ], { env: qemuEnv });
    const aotJson = JSON.parse(aotRun.stdout.trim());
    assert.equal(aotJson.status, 'ok');
    assert.ok(existsSync(arm64HotSo));

    // Also smoke-test native ARM64 `tsfgc aot --target macos-arm64 --mode hot-dylib` using ARM64 ld64.lld trampoline!
    const arm64MacDylib = path.join(workDir, 'libsmoke_mac_from_arm64_host.dylib');
    const macAotRun = runChecked(tc.qemuAarch64, [
      '-L', tc.sysrootArm64, arm64Tsfgc, 'aot', smokeTs,
      '--target', 'macos-arm64', '--mode', 'hot-dylib', '--out', arm64MacDylib,
    ], { env: qemuEnv });
    const macAotJson = JSON.parse(macAotRun.stdout.trim());
    assert.equal(macAotJson.status, 'ok');
    const macInfo = await inspectMachO64Binary(arm64MacDylib);
    assert.equal(macInfo.ok, true);
    assert.equal(macInfo.hasCodeSignature, true);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

// ============================================================================
// 7. RNF Regression Suite (.tmeta target, --watch cache isolation, audit negative bypasses,
//    Android NDK diagnostic, macOS trampoline/guards, AArch64 ISA auditor)
// ============================================================================
test('RNF regressions: .tmeta target fidelity, --watch Mach-O cache isolation, tsfgc audit fail-closed checks, Android NDK error, macOS guards, and AArch64 ISA audit', async (t) => {
  // 7a. macOS trampoline realpath + build-macos-sdk guards + AArch64 ISA disassembly rules
  const trampC = renderMacosLldTrampolineC('wasm-ld', 'ld64.lld');
  assert.match(trampC, /_NSGetExecutablePath/);
  assert.match(trampC, /realpath\(/);

  await assert.rejects(
    () => buildMacosArm64ProductSdk('/tmp/should-never-create-macos-fastdev', { fastDev: true }),
    /--fast-dev is forbidden/i,
  );
  if (process.platform !== 'darwin') {
    await assert.rejects(
      () => buildMacosArm64ProductSdk('/tmp/should-never-create-macos-nondarwin', {}),
      /--allow-partial-cross-stage/i,
    );
  }

  const cleanArm64Disasm = [
    '0000000000000000 <neon_ok>:',
    '       0: 4e210400  fadd v0.4s, v0.4s, v1.4s',
    '       4: 4eb1b800  addv s0, v0.4s',
    '       8: 6e30f800  fmaxv s0, v0.4s',
    '       c: d65f03c0  ret',
  ].join('\n');
  const cleanIsa = auditDisassemblyForAArch64NoFmaNoSve(cleanArm64Disasm, { label: 'clean_neon' });
  assert.equal(cleanIsa.ok, true);
  assert.equal(cleanIsa.fmaCount, 0);
  assert.equal(cleanIsa.sveCount, 0);

  const badArm64Disasm = [
    '0000000000000000 <bad_ops>:',
    '       0: 1f010800  fmadd s0, s0, s1, s2',
    '       4: 4e21cc00  fmla v0.4s, v0.4s, v1.4s',
    '       8: 2598e3e0  ptrue p0.s',
    '       c: 65c02000  faddv d0, p0, z0.d',
    '      10: 85804000  ldr z0, [x0]',
  ].join('\n');
  const badIsa = auditDisassemblyForAArch64NoFmaNoSve(badArm64Disasm, { label: 'bad_ops' });
  assert.equal(badIsa.ok, false);
  assert.equal(badIsa.fmaCount, 2);
  assert.equal(badIsa.sveCount, 3);

  if (!IS_LINUX) {
    t.skip('Linux cross-toolchain regression checks');
    return;
  }
  const tc = await ensureHostCrossToolchain({ needCoreIr: true, needStaticRuntimes: false });
  if (!tc.frontendExe || !tc.coreIrLib || !tc.ld64Lld || !tc.ldLld) {
    t.skip('Missing required cross-link toolchain binaries');
    return;
  }

  const workDir = await mkdtemp(path.join(resolveTempDir(), 'tsfg-rnf-reg-'));
  try {
    const toolEnv = {
      ...process.env,
      TSFG_FRONTEND_EXE: tc.frontendExe,
      TSFG_CORE_IR_LIB: tc.coreIrLib,
      TSFG_LD_LLD: tc.ldLld,
      TSFG_LD64_LLD: tc.ld64Lld,
      TSFG_LLVM_OBJCOPY: tc.objcopy,
      TSFG_LOCKED_ZIG: tc.zig,
    };

    // 7b. HIGH #1 & MEDIUM #7: `tsfgc build` and `tsfgc pkg pack --target` emit resolved target into `.tmeta`
    const metaProj = path.join(workDir, 'tmeta-proj');
    await mkdir(path.join(metaProj, 'src'), { recursive: true });
    await writeFile(path.join(metaProj, 'src', 'main.ts'), HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(metaProj, 'tsfg.project.json'), JSON.stringify({
      name: 'tmeta_check',
      version: '0.1.0',
      entry: 'src/main.ts',
    }, null, 2) + '\n', 'utf8');

    const parseTmetaPayload = (raw) => {
      const env = JSON.parse(raw);
      return typeof env.payload === 'string' ? JSON.parse(env.payload) : env.payload;
    };

    const macOut = path.join(workDir, 'dist-mac');
    runChecked(tc.tsfgcExe, [
      'build', metaProj, '--target', 'arm64-apple-darwin', '--emit', 'tbc,static-obj',
      '--out', macOut, '--cache', path.join(workDir, 'cache-mac'),
    ], { env: toolEnv });
    const macTmetaRaw = await readFile(path.join(macOut, 'tmeta_check.tmeta'), 'utf8');
    const macTmeta = parseTmetaPayload(macTmetaRaw);
    assert.equal(macTmeta.target.target, 'macos-arm64');
    assert.equal(macTmeta.target.triple, 'aarch64-apple-macosx13.0.0');
    assert.equal(macTmeta.target.pointerBits, 64);
    assert.equal(macTmetaRaw.includes('windows-x86_64-msvc'), false, 'macOS .tmeta must not leak windows-x86_64-msvc');

    const wasmOut = path.join(workDir, 'dist-wasm');
    runChecked(tc.tsfgcExe, [
      'build', metaProj, '--target', 'wasm32-web', '--emit', 'tbc,static-obj',
      '--out', wasmOut, '--cache', path.join(workDir, 'cache-wasm'),
    ], { env: toolEnv });
    const wasmTmeta = parseTmetaPayload(await readFile(path.join(wasmOut, 'tmeta_check.tmeta'), 'utf8'));
    assert.equal(wasmTmeta.target.target, 'wasm32-web');
    assert.equal(wasmTmeta.target.triple, 'wasm32-unknown-unknown');
    assert.equal(wasmTmeta.target.pointerBits, 32);

    const pkgOut = path.join(workDir, 'dist-pkg-arm64');
    runChecked(tc.tsfgcExe, [
      'pkg', 'pack', metaProj, '--target', 'linux-arm64', '--out', pkgOut,
    ], { env: toolEnv });
    const pkgTmeta = parseTmetaPayload(await readFile(path.join(pkgOut, 'tmeta_check.tmeta'), 'utf8'));
    assert.equal(pkgTmeta.target.target, 'linux-aarch64-gnu');
    assert.equal(pkgTmeta.target.triple, 'aarch64-unknown-linux-gnu');

    // 7c. HIGH #4: `--watch` -> non-watch macOS `hot-dylib` cache isolation (no leaked `.2.dylib` LC_ID_DYLIB!)
    const watchProj = path.join(workDir, 'watch-mac-proj');
    const watchDist = path.join(watchProj, 'dist');
    const watchCache = path.join(watchProj, '.tsfg-cache');
    await mkdir(path.join(watchProj, 'src'), { recursive: true });
    const watchMainTs = path.join(watchProj, 'src', 'main.ts');
    await writeFile(watchMainTs, HOT_LIB_SRC, 'utf8');
    await writeFile(path.join(watchProj, 'tsfg.project.json'), JSON.stringify({
      name: 'mac_hud',
      version: '0.1.0',
      entry: 'src/main.ts',
    }, null, 2) + '\n', 'utf8');

    const watchExitCode = await new Promise((resolve, reject) => {
      const child = spawn(tc.tsfgcExe, [
        'build', watchProj, '--target', 'macos-arm64', '--emit', 'tbc,hot-dylib',
        '--watch', '--json-events', '--poll-ms', '20', '--debounce-ms', '20', '--max-events', '1',
      ], { env: toolEnv });
      let stdoutBuf = '';
      let stderrBuf = '';
      let triggeredEdit = false;
      const timer = setTimeout(() => {
        child.kill('SIGKILL');
        reject(new Error(`tsfgc --watch timed out\nstdout=${stdoutBuf}\nstderr=${stderrBuf}`));
      }, 20000);
      child.stdout.on('data', (chunk) => {
        stdoutBuf += chunk.toString('utf8');
        if (!triggeredEdit && stdoutBuf.includes('"event":"watching"')) {
          triggeredEdit = true;
          writeFile(watchMainTs, HOT_LIB_SRC + '\nexport function hotExtra(v: i32): i32 { return v + 42; }\n', 'utf8')
            .catch((e) => {
              clearTimeout(timer);
              child.kill('SIGKILL');
              reject(e);
            });
        }
      });
      child.stderr.on('data', (chunk) => {
        stderrBuf += chunk.toString('utf8');
      });
      child.on('error', (err) => {
        clearTimeout(timer);
        reject(err);
      });
      child.on('close', (code) => {
        clearTimeout(timer);
        if (code !== 0) {
          reject(new Error(`tsfgc --watch exited ${code}\nstdout=${stdoutBuf}\nstderr=${stderrBuf}`));
        } else {
          resolve(code);
        }
      });
    });
    assert.equal(watchExitCode, 0);
    const epoch2Dylib = path.join(watchDist, 'libmac_hud.2.dylib');
    assert.equal(existsSync(epoch2Dylib), true, 'watch rebuild must emit epoch-stamped libmac_hud.2.dylib');
    const epoch2Info = await inspectMachO64Binary(epoch2Dylib);
    assert.equal(epoch2Info.installName, '@rpath/libmac_hud.2.dylib');

    // Now run non-watch release build reusing the exact same `.tsfg-cache`!
    const relBuildOut = JSON.parse(runChecked(tc.tsfgcExe, [
      'build', watchProj, '--target', 'macos-arm64', '--emit', 'tbc,hot-dylib', '--cache', watchCache,
    ], { env: toolEnv }).stdout.trim());
    assert.equal(relBuildOut.status, 'ok');
    const relDylib = path.join(watchDist, 'libmac_hud.dylib');
    assert.equal(existsSync(relDylib), true);
    const relInfo = await inspectMachO64Binary(relDylib);
    assert.equal(
      relInfo.installName,
      '@rpath/libmac_hud.dylib',
      `non-watch release dylib LC_ID_DYLIB was poisoned by --watch cache: got ${relInfo.installName}`,
    );

    // 7d. HIGH #6: standalone Android `so` without NDK sysroot fails fast with actionable error
    const noNdkEnv = { ...toolEnv };
    delete noNdkEnv.ANDROID_NDK_HOME;
    delete noNdkEnv.ANDROID_NDK_ROOT;
    delete noNdkEnv.TSFG_ANDROID_NDK_SYSROOT;
    const andSoNoNdk = spawnSync(tc.tsfgcExe, [
      'aot', watchMainTs, '--target', 'aarch64-linux-android28', '--mode', 'so',
      '--out', path.join(workDir, 'liband_nondk.so'),
    ], { encoding: 'utf8', env: noNdkEnv });
    assert.notEqual(andSoNoNdk.status, 0);
    assert.match(`${andSoNoNdk.stdout}\n${andSoNoNdk.stderr}`, /ANDROID_NDK_HOME|TSFG_ANDROID_NDK_SYSROOT/);
    assert.match(`${andSoNoNdk.stdout}\n${andSoNoNdk.stderr}`, /static-obj|hot-so/);

    // 7e. HIGH #3: `tsfgc audit` fail-closed negative tests
    // (i) Symlink SDK injection (`bin/node -> /bin/true`, `bin/evil.mjs -> /bin/true`)
    const symSdk = path.join(workDir, 'sym-sdk');
    await mkdir(path.join(symSdk, 'bin'), { recursive: true });
    await mkdir(path.join(symSdk, 'lib', 'pkgconfig'), { recursive: true });
    await mkdir(path.join(symSdk, 'include'), { recursive: true });
    await mkdir(path.join(symSdk, 'cmake'), { recursive: true });
    await mkdir(path.join(symSdk, 'zig'), { recursive: true });
    await Promise.all([
      writeFile(path.join(symSdk, 'bin', 'tsfgc'), 'stub', 'utf8'),
      writeFile(path.join(symSdk, 'bin', 'tsfg-frontend'), 'stub', 'utf8'),
      writeFile(path.join(symSdk, 'lib', 'libtsfg_runtime.a'), '!<arch>\n', 'utf8'),
      writeFile(path.join(symSdk, 'include', 'tsfg_runtime.h'), '/* h */\n', 'utf8'),
      writeFile(path.join(symSdk, 'cmake', 'tsfgConfig.cmake'), '# cmake\n', 'utf8'),
      writeFile(path.join(symSdk, 'lib', 'pkgconfig', 'tsfg.pc'), 'Name: tsfg\n', 'utf8'),
      writeFile(path.join(symSdk, 'zig', 'tsfg_sdk.zig'), 'pub const v = 1;\n', 'utf8'),
    ]);
    await symlink('/bin/true', path.join(symSdk, 'bin', 'node'));
    await symlink('/bin/true', path.join(symSdk, 'bin', 'evil.mjs'));
    const symAudit = spawnSync(tc.tsfgcExe, ['audit', '--sdk', symSdk, '--skip-isa'], { encoding: 'utf8' });
    assert.equal(symAudit.status, 2, `symlink SDK must fail audit (got rc=${symAudit.status})`);
    const symJson = JSON.parse(symAudit.stdout.trim());
    assert.equal(symJson.ok, false);
    assert.ok(symJson.sdk.nodeBinaries >= 1);
    assert.ok(symJson.sdk.mjsScripts >= 1);
    assert.ok(symJson.violations.some((v) => /symlink/i.test(v)));

    // (ii) Hardlink SDK injection
    const hlSdk = path.join(workDir, 'hardlink-sdk');
    await mkdir(path.join(hlSdk, 'bin'), { recursive: true });
    await mkdir(path.join(hlSdk, 'lib', 'pkgconfig'), { recursive: true });
    await mkdir(path.join(hlSdk, 'include'), { recursive: true });
    await mkdir(path.join(hlSdk, 'cmake'), { recursive: true });
    await mkdir(path.join(hlSdk, 'zig'), { recursive: true });
    await Promise.all([
      writeFile(path.join(hlSdk, 'bin', 'tsfgc'), 'stub', 'utf8'),
      writeFile(path.join(hlSdk, 'bin', 'tsfg-frontend'), 'stub', 'utf8'),
      writeFile(path.join(hlSdk, 'lib', 'libtsfg_runtime.a'), '!<arch>\n', 'utf8'),
      writeFile(path.join(hlSdk, 'include', 'tsfg_runtime.h'), '/* h */\n', 'utf8'),
      writeFile(path.join(hlSdk, 'cmake', 'tsfgConfig.cmake'), '# cmake\n', 'utf8'),
      writeFile(path.join(hlSdk, 'lib', 'pkgconfig', 'tsfg.pc'), 'Name: tsfg\n', 'utf8'),
      writeFile(path.join(hlSdk, 'zig', 'tsfg_sdk.zig'), 'pub const v = 1;\n', 'utf8'),
    ]);
    await link(path.join(hlSdk, 'include', 'tsfg_runtime.h'), path.join(hlSdk, 'include', 'tsfg_runtime_hardlink.h'));
    const hlAudit = spawnSync(tc.tsfgcExe, ['audit', '--sdk', hlSdk, '--skip-isa'], { encoding: 'utf8' });
    assert.equal(hlAudit.status, 2, `hardlink SDK must fail audit (got rc=${hlAudit.status})`);
    const hlJson = JSON.parse(hlAudit.stdout.trim());
    assert.equal(hlJson.ok, false);
    assert.ok(hlJson.violations.some((v) => /hardlink/i.test(v)));

    // (iii) Section-header-stripped ELF64 (`e_shoff=0, e_shnum=0`) MUST still catch GLIBC ceiling via `PT_DYNAMIC`!
    const strippedElfBuf = Buffer.from(await readFile(tc.tsfgcExe));
    strippedElfBuf.writeBigUInt64LE(0n, 40); // e_shoff = 0
    strippedElfBuf.writeUInt16LE(0, 60); // e_shnum = 0
    strippedElfBuf.writeUInt16LE(0, 62); // e_shstrndx = 0
    const strippedElfPath = path.join(workDir, 'tsfgc_shstripped');
    await writeFile(strippedElfPath, strippedElfBuf);
    const strippedAudit = spawnSync(tc.tsfgcExe, [
      'audit', '--binaries', strippedElfPath, '--max-glibc', '2.1', '--skip-isa',
    ], { encoding: 'utf8' });
    assert.equal(strippedAudit.status, 2, 'section-header-stripped ELF64 must still fail --max-glibc 2.1 via PT_DYNAMIC');
    const strippedJson = JSON.parse(strippedAudit.stdout.trim());
    assert.equal(strippedJson.ok, false);
    assert.ok(strippedJson.violations.some((v) => /GLIBC_/i.test(v)));
    const jsStrippedInfo = inspectElf64Bytes(strippedElfBuf, 'tsfgc_shstripped', { maxGlibc: '2.1' });
    assert.equal(jsStrippedInfo.ok, false);
    assert.ok(jsStrippedInfo.glibcViolations.length > 0);

    // (iv) Non-Android ELF64 with OOB `PT_LOAD` (`p_filesz=999999`) MUST fail unconditionally without `--require-16kb-align`
    const oobElf = Buffer.alloc(256);
    oobElf.write('\x7fELF', 0, 'latin1');
    oobElf[4] = 2; // ELFCLASS64
    oobElf[5] = 1; // ELFDATA2LSB
    oobElf.writeUInt16LE(183, 18); // EM_AARCH64
    oobElf.writeBigUInt64LE(64n, 32); // e_phoff
    oobElf.writeUInt16LE(56, 54); // e_phentsize
    oobElf.writeUInt16LE(1, 56); // e_phnum
    oobElf.writeUInt32LE(1, 64); // PT_LOAD
    oobElf.writeBigUInt64LE(999999n, 64 + 32); // p_filesz OOB
    oobElf.writeBigUInt64LE(0x4000n, 64 + 48); // p_align
    const oobElfPath = path.join(workDir, 'oob_pt_load.so');
    await writeFile(oobElfPath, oobElf);
    const oobAudit = spawnSync(tc.tsfgcExe, ['audit', '--binaries', oobElfPath, '--skip-isa'], { encoding: 'utf8' });
    assert.equal(oobAudit.status, 2, 'OOB PT_LOAD ELF64 must fail unconditionally');
    const oobJson = JSON.parse(oobAudit.stdout.trim());
    assert.equal(oobJson.ok, false);
    assert.ok(oobJson.violations.some((v) => /PT_LOAD.*bounds/i.test(v)));

    // (v) Fake 4-byte `0xfade0cc0` Mach-O `LC_CODE_SIGNATURE` MUST fail BOTH Zig & JS parsers
    const fakeSigMacho = Buffer.alloc(128);
    fakeSigMacho.writeUInt32LE(0xfeedfacf, 0); // MH_MAGIC_64
    fakeSigMacho.writeUInt32LE(0x0100000c, 4); // CPU_TYPE_ARM64
    fakeSigMacho.writeUInt32LE(6, 12); // MH_DYLIB
    fakeSigMacho.writeUInt32LE(2, 16); // ncmds
    fakeSigMacho.writeUInt32LE(40, 20); // sizeofcmds (24 + 16)
    fakeSigMacho.writeUInt32LE(0x32, 32); // LC_BUILD_VERSION
    fakeSigMacho.writeUInt32LE(24, 36);
    fakeSigMacho.writeUInt32LE(1, 40); // PLATFORM_MACOS
    fakeSigMacho.writeUInt32LE(0x1d, 56); // LC_CODE_SIGNATURE
    fakeSigMacho.writeUInt32LE(16, 60);
    fakeSigMacho.writeUInt32LE(96, 64); // dataoff
    fakeSigMacho.writeUInt32LE(4, 68); // datasize = 4 (truncated fake!)
    fakeSigMacho.writeUInt32BE(0xfade0cc0, 96);
    const fakeSigPath = path.join(workDir, 'fake_4b_sig.dylib');
    await writeFile(fakeSigPath, fakeSigMacho);
    const fakeSigJs = inspectMachO64Bytes(fakeSigMacho, 'fake_4b_sig.dylib');
    assert.equal(fakeSigJs.codeSignatureValidSuperBlob, false);
    assert.equal(fakeSigJs.ok, false);
    const fakeSigAudit = spawnSync(tc.tsfgcExe, ['audit', '--binaries', fakeSigPath, '--skip-isa'], { encoding: 'utf8' });
    assert.equal(fakeSigAudit.status, 2, 'fake 4-byte Mach-O LC_CODE_SIGNATURE must fail tsfgc audit');

    // (vi) Mach-O `LC_LOAD_UPWARD_DYLIB` (`0x80000023`) loading `libnode.dylib` MUST fail BOTH Zig & JS parsers
    const upwardMacho = Buffer.alloc(224);
    upwardMacho.writeUInt32LE(0xfeedfacf, 0);
    upwardMacho.writeUInt32LE(0x0100000c, 4);
    upwardMacho.writeUInt32LE(6, 12); // MH_DYLIB
    upwardMacho.writeUInt32LE(3, 16); // ncmds
    upwardMacho.writeUInt32LE(80, 20); // sizeofcmds (24 + 16 + 40)
    // Cmd 0 @ 32: LC_BUILD_VERSION (24)
    upwardMacho.writeUInt32LE(0x32, 32);
    upwardMacho.writeUInt32LE(24, 36);
    upwardMacho.writeUInt32LE(1, 40);
    // Cmd 1 @ 56: LC_CODE_SIGNATURE (16) -> valid CS_SuperBlob + CS_CodeDirectory @ 128 (64 bytes)
    upwardMacho.writeUInt32LE(0x1d, 56);
    upwardMacho.writeUInt32LE(16, 60);
    upwardMacho.writeUInt32LE(128, 64);
    upwardMacho.writeUInt32LE(64, 68);
    // Cmd 2 @ 72: LC_LOAD_UPWARD_DYLIB (40) -> "libnode.dylib\0" at name_off=24
    upwardMacho.writeUInt32LE(0x80000023, 72);
    upwardMacho.writeUInt32LE(40, 76);
    upwardMacho.writeUInt32LE(24, 80);
    upwardMacho.write('libnode.dylib\0', 96, 'utf8');
    // Valid CS_SuperBlob @ 128
    upwardMacho.writeUInt32BE(0xfade0cc0, 128);
    upwardMacho.writeUInt32BE(64, 132); // sb_len
    upwardMacho.writeUInt32BE(1, 136); // sb_count
    upwardMacho.writeUInt32BE(0, 140); // CSSLOT_CODEDIRECTORY
    upwardMacho.writeUInt32BE(20, 144); // rel offset to CodeDirectory
    upwardMacho.writeUInt32BE(0xfade0c02, 148); // CSMAGIC_CODEDIRECTORY
    upwardMacho.writeUInt32BE(44, 152); // CodeDirectory length
    const upwardPath = path.join(workDir, 'upward_libnode.dylib');
    await writeFile(upwardPath, upwardMacho);
    const upwardJs = inspectMachO64Bytes(upwardMacho, 'upward_libnode.dylib');
    assert.equal(upwardJs.codeSignatureValidSuperBlob, true);
    assert.ok(upwardJs.forbidden.includes('libnode.dylib'));
    assert.equal(upwardJs.ok, false);
    const upwardAudit = spawnSync(tc.tsfgcExe, ['audit', '--binaries', upwardPath, '--skip-isa'], { encoding: 'utf8' });
    assert.equal(upwardAudit.status, 2, 'Mach-O LC_LOAD_UPWARD_DYLIB libnode.dylib must fail tsfgc audit');
    const upwardJson = JSON.parse(upwardAudit.stdout.trim());
    assert.equal(upwardJson.ok, false);
    assert.ok(upwardJson.violations.some((v) => /libnode\.dylib/i.test(v)));
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});
