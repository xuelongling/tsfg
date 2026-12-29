// SPDX-License-Identifier: MIT
// Shared target, concurrency pool, and temporary workdir resolution for `tests/acceptance/*`.
// Works identically against:
//   1. The `tcfg` source repository (`--cli node` default, or `--cli native` / `TSFG_ACCEPTANCE_CLI=native` using `tsfgc.exe`)
//   2. Any unpacked Windows x64 SDK (`--sdk <dir>` or `TSFG_SDK_ROOT=<dir>`), supporting BOTH
//      N8 zero-Node SDKs (`bin/tsfgc.exe`) and legacy SDKs (`tooling/tsfgc.mjs`)
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, rmSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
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
  resolveVmExe,
  resolveWindowsSdkPaths,
} from '../../compiler/tsfg-paths.mjs';

export function argOf(argv, name) {
  const i = argv.indexOf(name);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : null;
}

export function resolveJobs(argv = process.argv.slice(2), defaultCap = 12) {
  const raw = argOf(argv, '--jobs') ?? process.env.TSFG_ACCEPTANCE_JOBS ?? null;
  if (raw !== null) {
    const n = Number(raw);
    if (Number.isFinite(n) && n >= 1) return Math.floor(n);
  }
  const cores = typeof os.availableParallelism === 'function' ? os.availableParallelism() : 4;
  return Math.max(2, Math.min(cores, defaultCap));
}

export async function runPool(items, concurrency, workerFn) {
  const results = new Array(items.length);
  if (items.length === 0) return results;
  let cursor = 0;
  const n = Math.max(1, Math.min(concurrency, items.length));
  await Promise.all(Array.from({ length: n }, async () => {
    while (true) {
      const idx = cursor++;
      if (idx >= items.length) break;
      results[idx] = await workerFn(items[idx], idx);
    }
  }));
  return results;
}

export function spawnAsync(exe, args, { cwd, env, timeout = 120_000 } = {}) {
  return new Promise((resolvePromise) => {
    const child = spawn(exe, args, {
      cwd,
      env,
      windowsHide: true,
    });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try { child.kill(); } catch { /* ignore */ }
    }, timeout);
    child.stdout.on('data', (d) => { stdout += d.toString('utf8'); });
    child.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
    child.on('error', (err) => {
      clearTimeout(timer);
      resolvePromise({ status: -1, stdout, stderr: stderr || err.message, timedOut });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolvePromise({ status: code, stdout, stderr, timedOut });
    });
  });
}

function resolveNativeTsfgcExe(sdkRoot) {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const candidates = [
    process.env.TSFG_TSFGC_EXE,
    sdkRoot ? path.join(sdkRoot, 'bin', 'tsfgc.exe') : null,
    path.join(buildRoot, 'tsfgc', 'tsfgc.exe'),
    path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', 'tsfgc.exe'),
  ].filter(Boolean);
  return candidates.find((p) => existsSync(p)) ?? null;
}

function resolveCoreIrDll(sdkRoot) {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const coreExe = resolveCoreIrExe();
  const candidates = [
    process.env.TSFG_CORE_IR_DLL,
    sdkRoot ? path.join(sdkRoot, 'bin', 'tsfg_core_ir.dll') : null,
    coreExe ? path.join(path.dirname(coreExe), 'tsfg_core_ir.dll') : null,
    path.join(buildRoot, 'mlir-sdk', 'bin', 'tsfg_core_ir.dll'),
    path.join(buildRoot, 'core-ir-unified', 'bin', 'tsfg_core_ir.dll'),
  ].filter(Boolean);
  return candidates.find((p) => existsSync(p)) ?? null;
}

export function resolveAcceptanceTarget(argv = process.argv.slice(2)) {
  const explicitSdk = argOf(argv, '--sdk') ?? process.env.TSFG_SDK_ROOT ?? null;
  const sdkRoot = explicitSdk ? path.resolve(explicitSdk) : null;
  const requestedCli = argOf(argv, '--cli') ?? process.env.TSFG_ACCEPTANCE_CLI ?? null;
  const sdkNativeExe = sdkRoot ? path.join(sdkRoot, 'bin', 'tsfgc.exe') : null;
  const sdkMjs = sdkRoot ? path.join(sdkRoot, 'tooling', 'tsfgc.mjs') : null;
  const isPackagedSdk = Boolean(
    sdkRoot &&
    existsSync(path.join(sdkRoot, 'bin', 'tsfg-vm.exe')) &&
    (existsSync(sdkNativeExe) || existsSync(sdkMjs))
  );

  if (isPackagedSdk) {
    const aotToolchainRoot = [
      process.env.TSFG_AOT_TOOLCHAIN_DIR,
      path.join(path.dirname(sdkRoot), 'tsfg-aot-toolchain-windows-x64'),
      path.join(path.dirname(sdkRoot), 'tsfg-aot-toolchain'),
    ].filter(Boolean).find((d) => existsSync(path.join(d, 'toolchain', 'llvm', 'bin', 'lld-link.exe'))) ?? null;

    const toolchainRoot = existsSync(path.join(sdkRoot, 'toolchain', 'llvm', 'bin', 'lld-link.exe'))
      ? sdkRoot
      : (aotToolchainRoot ?? sdkRoot);

    const prevSdk = process.env.TSFG_SDK_ROOT;
    process.env.TSFG_SDK_ROOT = toolchainRoot;
    const winSdkPaths = resolveWindowsSdkPaths();
    if (prevSdk === undefined) delete process.env.TSFG_SDK_ROOT;
    else process.env.TSFG_SDK_ROOT = prevSdk;

    const useNative = requestedCli === 'native' || (!requestedCli && existsSync(sdkNativeExe));
    const cliExe = useNative ? sdkNativeExe : process.execPath;
    const sdkLavapipeDir = path.join(sdkRoot, 'redist', 'lavapipe');
    const hasPackagedLavapipe = existsSync(sdkLavapipeDir);
    const resolvedLavapipeDir = hasPackagedLavapipe
      ? sdkLavapipeDir
      : (resolveLavapipeDir() ?? sdkLavapipeDir);

    return {
      isPackagedSdk: true,
      hasPackagedLavapipe,
      cliMode: useNative ? 'native' : 'node',
      label: `${sdkRoot} (${useNative ? 'native tsfgc.exe' : 'tsfgc.mjs'})`,
      sdkRoot,
      tsfgc: useNative ? sdkNativeExe : sdkMjs,
      nativeTsfgcExe: existsSync(sdkNativeExe) ? sdkNativeExe : null,
      cliExe,
      cliArgs(args) {
        return useNative ? [...args] : [sdkMjs, ...args];
      },
      preludePath: path.join(sdkRoot, 'stdlib', 'tsfg-prelude.d.ts'),
      includeDir: path.join(sdkRoot, 'include'),
      headerPath: path.join(sdkRoot, 'include', 'tsfg_runtime.h'),
      runtimeExe: path.join(sdkRoot, 'bin', 'tsfg-runtime.exe'),
      vmExe: path.join(sdkRoot, 'bin', 'tsfg-vm.exe'),
      runtimeDll: path.join(sdkRoot, 'bin', 'tsfg_runtime.dll'),
      runtimeLib: path.join(sdkRoot, 'lib', 'tsfg_runtime.lib'),
      runtimeImpLib: path.join(sdkRoot, 'lib', 'tsfg_runtime.dll.lib'),
      clangCl: path.join(toolchainRoot, 'toolchain', 'llvm', 'bin', 'clang-cl.exe'),
      lldLink: path.join(toolchainRoot, 'toolchain', 'llvm', 'bin', 'lld-link.exe'),
      lavapipeDir: resolvedLavapipeDir,
      winSdkPaths,
      childEnv(tmpDir, extraEnv = {}) {
        return {
          ...process.env,
          TSFG_SDK_ROOT: sdkRoot,
          ...(aotToolchainRoot && !process.env.TSFG_AOT_TOOLCHAIN_DIR ? { TSFG_AOT_TOOLCHAIN_DIR: aotToolchainRoot } : {}),
          TSFG_TEMP_DIR: tmpDir,
          ...extraEnv,
        };
      },
    };
  }

  const coreIr = resolveCoreIrExe();
  const coreIrDll = resolveCoreIrDll(null);
  const nativeTsfgcExe = resolveNativeTsfgcExe(null);
  const repoMjs = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
  const useNative = requestedCli === 'native' && Boolean(nativeTsfgcExe);
  const cliExe = useNative ? nativeTsfgcExe : process.execPath;
  const lldLink = resolveLldLinkExe();
  const llvmBinDir = lldLink ? path.dirname(lldLink) : null;
  const llvmObjdump = llvmBinDir ? path.join(llvmBinDir, 'llvm-objdump.exe') : null;

  const baseEnv = {
    ...(coreIr && !process.env.TSFG_CORE_IR_BIN ? { TSFG_CORE_IR_BIN: coreIr } : {}),
    ...(coreIrDll && !process.env.TSFG_CORE_IR_DLL ? { TSFG_CORE_IR_DLL: coreIrDll } : {}),
    ...(resolveFrontendExe() && !process.env.TSFG_FRONTEND_EXE ? { TSFG_FRONTEND_EXE: resolveFrontendExe() } : {}),
    ...(resolveRuntimeExe() && !process.env.TSFG_RUNTIME_EXE ? { TSFG_RUNTIME_EXE: resolveRuntimeExe() } : {}),
    ...(resolveVmExe() && !process.env.TSFG_VM_EXE ? { TSFG_VM_EXE: resolveVmExe() } : {}),
    ...(resolveRuntimeLib() && !process.env.TSFG_RUNTIME_LIB ? { TSFG_RUNTIME_LIB: resolveRuntimeLib() } : {}),
    ...(lldLink && !process.env.TSFG_LLD_LINK ? { TSFG_LLD_LINK: lldLink } : {}),
    ...(llvmBinDir && !process.env.TSFG_LOCKED_LLVM ? { TSFG_LOCKED_LLVM: llvmBinDir } : {}),
    ...(llvmObjdump && existsSync(llvmObjdump) && !process.env.TSFG_LLVM_OBJDUMP ? { TSFG_LLVM_OBJDUMP: llvmObjdump } : {}),
  };

  return {
    isPackagedSdk: false,
    cliMode: useNative ? 'native' : 'node',
    label: `repo:${REPO_ROOT} (${useNative ? 'native tsfgc.exe' : 'tsfgc.mjs'})`,
    sdkRoot: REPO_ROOT,
    tsfgc: useNative ? nativeTsfgcExe : repoMjs,
    nativeTsfgcExe,
    cliExe,
    cliArgs(args) {
      return useNative ? [...args] : [repoMjs, ...args];
    },
    preludePath: path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'),
    includeDir: path.join(REPO_ROOT, 'include'),
    headerPath: path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'),
    runtimeExe: resolveRuntimeExe(),
    vmExe: resolveVmExe(),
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
