// SPDX-License-Identifier: MIT
// Shared target and temporary workdir resolution for `tests/acceptance/*`.
// Works identically against:
//   1. The `tcfg` source repository (default when running `npm/pnpm test` in repo)
//   2. Any unpacked Windows x64 SDK (`--sdk <dir>` or `TSFG_SDK_ROOT=<dir>`)
import { existsSync, mkdirSync, rmSync } from 'node:fs';
import path from 'node:path';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveCoreIrExe,
  resolveLavapipeDir,
  resolveLldLinkExe,
  resolveRuntimeDll,
  resolveRuntimeExe,
  resolveRuntimeImpLib,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
} from '../../compiler/tsfg-paths.mjs';

export function argOf(argv, name) {
  const i = argv.indexOf(name);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : null;
}

export function resolveAcceptanceTarget(argv = process.argv.slice(2)) {
  const explicitSdk = argOf(argv, '--sdk') ?? process.env.TSFG_SDK_ROOT ?? null;
  const sdkRoot = explicitSdk ? path.resolve(explicitSdk) : null;
  const isPackagedSdk = Boolean(
    sdkRoot &&
    existsSync(path.join(sdkRoot, 'bin', 'tsfg-vm.exe')) &&
    existsSync(path.join(sdkRoot, 'tooling', 'tsfgc.mjs'))
  );

  if (isPackagedSdk) {
    const prevSdk = process.env.TSFG_SDK_ROOT;
    process.env.TSFG_SDK_ROOT = sdkRoot;
    const winSdkPaths = resolveWindowsSdkPaths();
    if (prevSdk === undefined) delete process.env.TSFG_SDK_ROOT;
    else process.env.TSFG_SDK_ROOT = prevSdk;

    return {
      isPackagedSdk: true,
      label: sdkRoot,
      sdkRoot,
      tsfgc: path.join(sdkRoot, 'tooling', 'tsfgc.mjs'),
      preludePath: path.join(sdkRoot, 'stdlib', 'tsfg-prelude.d.ts'),
      includeDir: path.join(sdkRoot, 'include'),
      headerPath: path.join(sdkRoot, 'include', 'tsfg_runtime.h'),
      runtimeExe: path.join(sdkRoot, 'bin', 'tsfg-runtime.exe'),
      runtimeDll: path.join(sdkRoot, 'bin', 'tsfg_runtime.dll'),
      runtimeLib: path.join(sdkRoot, 'lib', 'tsfg_runtime.lib'),
      runtimeImpLib: path.join(sdkRoot, 'lib', 'tsfg_runtime.dll.lib'),
      clangCl: path.join(sdkRoot, 'toolchain', 'llvm', 'bin', 'clang-cl.exe'),
      lldLink: path.join(sdkRoot, 'toolchain', 'llvm', 'bin', 'lld-link.exe'),
      lavapipeDir: path.join(sdkRoot, 'redist', 'lavapipe'),
      winSdkPaths,
      childEnv(tmpDir, extraEnv = {}) {
        return {
          ...process.env,
          TSFG_SDK_ROOT: sdkRoot,
          TSFG_TEMP_DIR: tmpDir,
          ...extraEnv,
        };
      },
    };
  }

  const coreIr = resolveCoreIrExe();
  const baseEnv = coreIr && !process.env.TSFG_CORE_IR_BIN
    ? { TSFG_CORE_IR_BIN: coreIr }
    : {};

  return {
    isPackagedSdk: false,
    label: `repo:${REPO_ROOT}`,
    sdkRoot: REPO_ROOT,
    tsfgc: path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs'),
    preludePath: path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'),
    includeDir: path.join(REPO_ROOT, 'include'),
    headerPath: path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'),
    runtimeExe: resolveRuntimeExe(),
    runtimeDll: resolveRuntimeDll(),
    runtimeLib: resolveRuntimeLib(),
    runtimeImpLib: resolveRuntimeImpLib(),
    clangCl: resolveClangClExe(),
    lldLink: resolveLldLinkExe(),
    lavapipeDir: resolveLavapipeDir() ?? path.join(REPO_ROOT, 'redist', 'lavapipe'),
    winSdkPaths: resolveWindowsSdkPaths(),
    childEnv(tmpDir, extraEnv = {}) {
      return {
        ...process.env,
        ...baseEnv,
        TSFG_TEMP_DIR: tmpDir,
        ...extraEnv,
      };
    },
  };
}

export function createWorkDir(tag, argv = process.argv.slice(2)) {
  const explicit = argOf(argv, '--work-dir') ?? process.env.TSFG_ACCEPTANCE_WORK_DIR ?? null;
  if (explicit) {
    const dir = path.resolve(explicit);
    mkdirSync(dir, { recursive: true });
    return { dir, owned: false };
  }
  const dir = resolveTempDir(`tsfg-acceptance-${tag}-${process.pid}-${Date.now()}`);
  mkdirSync(dir, { recursive: true });
  return { dir, owned: true };
}

export function cleanupWorkDir(work) {
  if (!work?.owned || !work.dir) return;
  try {
    rmSync(work.dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  } catch {
    // ignore cleanup races on Windows file handles
  }
}

export function resolveResultsDir(argv = process.argv.slice(2)) {
  const explicit = argOf(argv, '--results-dir') ?? process.env.TSFG_ACCEPTANCE_RESULTS_DIR ?? null;
  if (!explicit) return null;
  const dir = path.resolve(explicit);
  mkdirSync(dir, { recursive: true });
  return dir;
}
