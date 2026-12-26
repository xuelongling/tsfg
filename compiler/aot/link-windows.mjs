// SPDX-License-Identifier: MIT
// Windows x64 AOT Compilation, Runtime Static Library Preparation, and Linking (`clang-cl` + `lld-link`).
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  buildTimingsMs,
  compileTsSourceToR05Bytecode,
  isRuntimeArtifactStale,
  parseStdoutWithJsonResult,
  runCoreIrUnified,
  validateAndNormalizeCliArgs,
} from '../ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveLldLinkExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveWindowsSdkPaths,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../tsfg-paths.mjs';
import {
  generateHotHostShimC,
  generateSharedLibHarnessC,
  generateTsfgRtExeHarnessC,
} from './c-entry-stub.mjs';

/**
 * Unified Milestone 2 `tsfg_runtime.lib` exports the frozen `tsfg_rt_*` C-ABI.
 */
export function detectRuntimeSupportsTsfgRtAbi() {
  return true;
}

/**
 * Ensure `tsfg_runtime.lib` exists and is fresher than all `.zig` sources under `runtime/`.
 */
export async function ensureTsfgRuntimeLib(overridePath = undefined, opts = {}) {
  const targetLib = resolveRuntimeLib(overridePath);
  if (!opts.forceRebuild && !isRuntimeArtifactStale(targetLib)) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  await mkdir(path.dirname(targetLib), { recursive: true });
  const useBuildZig = existsSync(path.join(runtimeDir, 'build.zig')) && path.basename(targetLib) === 'tsfg_runtime.lib';
  const zigArgs = useBuildZig
    ? [
        'build',
        '-Dflat=true',
        '--release=safe',
        '--prefix', path.dirname(targetLib),
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ]
    : [
        'build-lib',
        'tsfg-runtime.zig',
        '-target', 'x86_64-windows-msvc',
        '-mcpu', 'x86_64_v2',
        '-O', 'ReleaseSafe',
        '-fno-lto',
        `-femit-bin=${targetLib}`,
      ];
  const res = spawnSync(zigExe, zigArgs, {
    cwd: runtimeDir,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: zigEnv,
  });
  if (res.status !== 0) {
    throw new Error(`tsfg-aot: failed to build tsfg_runtime.lib:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

/**
 * Compile TypeScript source (single or multi-file) all the way to a native Windows x64
 * `.exe` + `.pdb` OR `.dll` + `.pdb` through the unified frontend + C++ MLIR Core IR
 * (`--tsfg-unified-v1 --emit=obj`) + `lld-link` pipeline.
 */
export async function compileTsToWindowsAot(input, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const fastDevLink = Boolean(opts.fastDevLink || opts.fastDev || opts.fastLink);
  if (fastDevLink && (opts.forbidFastDev || opts.profile === 'release')) {
    throw new TypeError('tsfg-aot: --fast-dev / fastDevLink is forbidden with release profile or release packaging');
  }
  const emitOnlyFnIds = Array.isArray(opts.emitOnlyFnIds)
    ? opts.emitOnlyFnIds.map((s) => String(s).trim()).filter(Boolean)
    : (typeof opts.emitOnlyFnIds === 'string'
        ? opts.emitOnlyFnIds.split(',').map((s) => s.trim()).filter(Boolean)
        : []);

  const readStartNs = process.hrtime.bigint();
  const isFile = Boolean(opts.isFile);
  const filePath = isFile ? input : (opts.filePath ?? '/src/main.ts');
  const sourceText = isFile ? await readFile(input, 'utf8') : input;
  const readEndNs = process.hrtime.bigint();
  const entry = opts.entry ?? 'main';
  const entries = opts.entries ?? [entry];
  const mode = opts.mode ?? 'exe'; // 'exe' | 'dll' | 'hot-dll'
  const profile = opts.profile ?? (fastDevLink || opts.optLevel === 'O0' ? 'debug' : 'release');
  const emitPdb = fastDevLink ? false : (opts.emitPdb !== false);
  const runtimeAbi = 'tsfg_rt';

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    filePath,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    entries,
    bytecodeVersion: opts.bytecodeVersion ?? 3,
  });

  const isHotDll = mode === 'hot-dll';
  const libPath = isHotDll
    ? null
    : await ensureTsfgRuntimeLib(opts.runtimeLib, opts);

  const winSdk = resolveWindowsSdkPaths();
  if (!winSdk) {
    throw new Error('tsfg-aot: could not locate MSVC/Windows SDK headers and libs in active toolchain closure');
  }

  const optArg = (fastDevLink || profile === 'debug') ? '--opt=O0' : '--opt=O2';
  const isaTag = opts.isa ?? 'x86-64-v2';
  const effectiveAbi = runtimeAbi;
  const hashTag = createHash('sha256')
    .update(`${mode}:${profile}:${isaTag}:${fastDevLink ? 'fastdev' : 'std'}:${emitOnlyFnIds.join(',')}:${effectiveAbi}:${entries.join(',')}:${compiled.hirJson.toString('utf8')}`)
    .digest('hex')
    .slice(0, 12);
  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot'), `${opts.tag ?? 'app'}_${hashTag}`);
  await mkdir(workDir, { recursive: true });

  const baseName = opts.tag ?? path.basename(filePath, path.extname(filePath)).replace(/[^a-zA-Z0-9_-]/g, '_');
  const irObjPath = path.join(workDir, `${baseName}_ir.obj`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const drvObjPath = path.join(workDir, `${baseName}_entry.obj`);
  const fileExt = isHotDll ? 'dll' : mode;
  const outPath = opts.outPath ?? path.join(workDir, `${baseName}.${fileExt}`);
  const pdbPath = opts.pdbPath ?? outPath.replace(/\.(exe|dll)$/i, '.pdb');
  await mkdir(path.dirname(outPath), { recursive: true });

  const codegenStartNs = process.hrtime.bigint();
  const coreArgs = [
    '--emit=obj',
    '--target=x86_64-pc-windows-msvc',
    optArg,
    `--runtime-abi=${effectiveAbi}`,
    `--out=${irObjPath}`,
    `--out-meta=${aotMetaPath}`,
  ];
  if (opts.isa) {
    coreArgs.push(`--isa=${opts.isa}`);
  }
  if (isHotDll) {
    coreArgs.push('--entry-kind=hot');
  }
  if (emitOnlyFnIds.length > 0) {
    coreArgs.push(`--emit-only-fn-ids=${emitOnlyFnIds.join(',')}`);
  }
  runCoreIrUnified(compiled.hirJson, coreArgs, opts);
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));
  const codegenEndNs = process.hrtime.bigint();

  const linkStartNs = process.hrtime.bigint();
  const dllMeta = {
    abiHash: compiled.abiHashHex || (compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : ''),
    staticSchemaHash: compiled.staticSchemaHashHex || (compiled.staticSchemaHash ? `sha256:${Buffer.from(compiled.staticSchemaHash).toString('hex')}` : ''),
    globalCount: aotMeta.globalCount ?? compiled.globalCount ?? 0,
  };
  const harnessC = isHotDll
    ? generateHotHostShimC(aotMeta, '__declspec(dllexport)', dllMeta)
    : (mode === 'dll'
        ? generateSharedLibHarnessC(aotMeta, '__declspec(dllexport)', 'tsfg_aot_call_', dllMeta)
        : generateTsfgRtExeHarnessC(aotMeta, entry));
  await writeFile(drvCPath, harnessC, 'utf8');

  const clangCl = resolveClangClExe(opts.clangCl);
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const optFlag = (fastDevLink || profile === 'debug') ? '/Od' : '/O2';
  const strictArchFlags = [
    '/clang:-march=x86-64-v2',
    '/clang:-mtune=generic',
    '/clang:-mno-avx',
    '/clang:-fno-lto',
    '/clang:-fno-fast-math',
  ];
  const cDebugFlags = emitPdb ? ['/Z7'] : [];

  const ccDrv = spawnSync(
    clangCl,
    [
      '/c', optFlag, '/MT', ...strictArchFlags, ...cDebugFlags,
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      drvCPath, `/Fo${drvObjPath}`,
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (ccDrv.status !== 0) {
    throw new Error(`tsfg-aot clang-cl entry failed:\n${ccDrv.stderr.toString('utf8')}`);
  }

  let hotExportFlags = [];
  if (isHotDll) {
    const emittedIndices = (aotMeta.partialEmit && Array.isArray(aotMeta.emittedFnIndices))
      ? aotMeta.emittedFnIndices
      : (compiled.tmeta?.functions ?? [])
          .map((f, idx) => ({ idx: Number.isInteger(f.index) ? f.index : idx, kind: f.kind }))
          .filter((f) => f.kind !== 'gpu_kernel')
          .map((f) => f.idx);
    hotExportFlags = [
      ...emittedIndices.map((idx) => `/EXPORT:tsfg_hot_fn_${idx}`),
      '/EXPORT:tsfg_hot_module_fn_count',
      '/EXPORT:tsfg_hot_module_get_fn',
    ];
  } else if (mode === 'dll' && effectiveAbi === 'tsfg_rt') {
    const ecsKernelExports = (aotMeta.ecsKernels ?? [])
      .flatMap((k) => [k?.symV2, k?.symAvx2].filter(Boolean))
      .map((sym) => `/EXPORT:${sym}`);
    hotExportFlags = [
      ...Object.values(aotMeta.exports ?? {})
        .filter((info) => info?.emitted !== false)
        .map((info) => `/EXPORT:${info.hotSym}`),
      ...ecsKernelExports,
    ];
  }
  const linkModeFlags = fastDevLink
    ? ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF']
    : (emitPdb ? ['/DEBUG:FULL', `/PDB:${pdbPath}`, '/PDBALTPATH:%_PDB%'] : []);
  const linkArgs = [
    ...((mode === 'dll' || isHotDll) ? ['/DLL'] : []),
    ...hotExportFlags,
    '/MACHINE:X64',
    '/NODEFAULTLIB',
    `/OUT:${outPath}`,
    ...linkModeFlags,
    `/LIBPATH:${winSdk.msvcLib}`,
    `/LIBPATH:${winSdk.ucrtLib}`,
    `/LIBPATH:${winSdk.umLib}`,
    drvObjPath,
    irObjPath,
    ...(libPath ? [libPath] : []),
    ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
    'libcmt.lib',
    'libvcruntime.lib',
    'libucrt.lib',
    'kernel32.lib',
    'ntdll.lib',
  ];
  const ld = spawnSync(lldLink, linkArgs, { windowsHide: true, maxBuffer: 16 * 1024 * 1024 });
  if (ld.status !== 0) {
    throw new Error(`tsfg-aot lld-link failed:\n${ld.stderr.toString('utf8')}`);
  }
  const linkEndNs = process.hrtime.bigint();
  const stageTimingsNs = {
    frontendSnapshotNs: (readEndNs - readStartNs) + (compiled.stageTimingsNs?.frontendSnapshotNs ?? 0n),
    hirCoreIrNs: compiled.stageTimingsNs?.hirCoreIrNs ?? 0n,
    bytecodeEmitNs: compiled.stageTimingsNs?.bytecodeEmitNs ?? 0n,
    mlirLlvmCodegenNs: codegenEndNs - codegenStartNs,
    lldLinkNs: linkEndNs - linkStartNs,
    totalNs: linkEndNs - totalStartNs,
  };

  return {
    mode,
    profile,
    fastDevLink,
    linkModeFlags,
    runtimeAbi: effectiveAbi,
    outPath,
    exePath: mode === 'exe' ? outPath : null,
    dllPath: (mode === 'dll' || isHotDll) ? outPath : null,
    pdbPath: emitPdb && existsSync(pdbPath) ? pdbPath : null,
    objPath: irObjPath,
    aotMeta,
    exports: aotMeta.exports,
    compiled,
    stageTimingsNs,
    timingsMs: buildTimingsMs(stageTimingsNs),
  };
}

/**
 * Compile TypeScript to a standalone Windows x64 `.exe` + `.pdb` and execute it directly.
 */
export async function runTsOnWindowsAot(input, opts = {}) {
  const entry = opts.entry ?? 'main';
  const artifact = await compileTsToWindowsAot(input, { ...opts, mode: 'exe', entry });
  const exportMeta = artifact.aotMeta?.exports?.[entry] ?? artifact.compiled?.tmeta?.exports?.[entry];
  const normalizedArgs = validateAndNormalizeCliArgs(opts.args ?? [], exportMeta?.paramTypes, entry);
  const runArgs = ['--entry', entry];
  if (normalizedArgs.length > 0) runArgs.push('--args', normalizedArgs.join(','));
  if (opts.fuel !== undefined) runArgs.push('--fuel', String(opts.fuel));

  const run = spawnSync(artifact.exePath, runArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  const rawOut = run.stdout.toString('utf8');
  const consoleStderr = run.stderr ? run.stderr.toString('utf8') : '';
  let parsed = null;
  try {
    parsed = parseStdoutWithJsonResult(rawOut);
  } catch {
    parsed = null;
  }
  if (run.status !== 0) {
    if (run.status === 2 && parsed && (parsed.result.status === 'trap' || parsed.result.status === 'managed_exception')) {
      return { artifact, result: parsed.result, consoleOutput: parsed.consoleOutput, consoleStderr };
    }
    throw new Error(`tsfg-aot exe failed (exit ${run.status}): ${consoleStderr.trim()}`);
  }
  if (!parsed) {
    throw new Error(`tsfg-aot exe produced invalid JSON output: ${rawOut.trim()}`);
  }
  return { artifact, result: parsed.result, consoleOutput: parsed.consoleOutput, consoleStderr };
}

/**
 * Compile a `tsfg.hir.v1` JSON payload directly to a standalone Windows x64 `.exe`
 * via `tsfg-core-ir.exe --tsfg-unified-v1 --emit=obj --runtime-abi=tsfg_rt` + `tsfg_runtime.lib`.
 */
export async function compileHirJsonToWindowsAotExe(hirJsonInput, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const fastDevLink = Boolean(opts.fastDevLink || opts.fastDev || opts.fastLink);
  if (fastDevLink && (opts.forbidFastDev || opts.profile === 'release')) {
    throw new TypeError('tsfg-aot: --fast-dev / fastDevLink is forbidden with release profile or release packaging');
  }
  const emitOnlyFnIds = Array.isArray(opts.emitOnlyFnIds)
    ? opts.emitOnlyFnIds.map((s) => String(s).trim()).filter(Boolean)
    : (typeof opts.emitOnlyFnIds === 'string'
        ? opts.emitOnlyFnIds.split(',').map((s) => s.trim()).filter(Boolean)
        : []);
  const hirBuf = Buffer.isBuffer(hirJsonInput)
    ? hirJsonInput
    : Buffer.from(typeof hirJsonInput === 'string' ? hirJsonInput : JSON.stringify(hirJsonInput), 'utf8');
  const entry = opts.entry ?? 'main';
  const profile = opts.profile ?? (fastDevLink || opts.optLevel === 'O0' ? 'debug' : 'release');
  const runtimeAbi = 'tsfg_rt';
  const libPath = await ensureTsfgRuntimeLib(opts.runtimeLib, opts);
  const winSdk = resolveWindowsSdkPaths();
  if (!winSdk) throw new Error('tsfg-aot: could not locate MSVC/Windows SDK headers and libs');

  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot-hir'), `${opts.tag ?? 'hir'}_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  const baseName = opts.tag ?? 'hir_app';
  const irObjPath = path.join(workDir, `${baseName}_ir.obj`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const drvObjPath = path.join(workDir, `${baseName}_entry.obj`);
  const exePath = opts.outPath ?? path.join(workDir, `${baseName}.exe`);

  const codegenStartNs = process.hrtime.bigint();
  const coreArgs = [
    '--emit=obj',
    '--target=x86_64-pc-windows-msvc',
    (fastDevLink || profile === 'debug') ? '--opt=O0' : '--opt=O2',
    `--runtime-abi=${runtimeAbi}`,
    `--out=${irObjPath}`,
    `--out-meta=${aotMetaPath}`,
  ];
  if (opts.isa) coreArgs.push(`--isa=${opts.isa}`);
  if (emitOnlyFnIds.length > 0) coreArgs.push(`--emit-only-fn-ids=${emitOnlyFnIds.join(',')}`);
  runCoreIrUnified(hirBuf, coreArgs, opts);
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));
  const codegenEndNs = process.hrtime.bigint();

  const linkStartNs = process.hrtime.bigint();
  const harnessC = generateTsfgRtExeHarnessC(aotMeta, entry);
  await writeFile(drvCPath, harnessC, 'utf8');

  const cc = spawnSync(
    resolveClangClExe(opts.clangCl),
    [
      '/c', (fastDevLink || profile === 'debug') ? '/Od' : '/O2', '/MT',
      '/clang:-march=x86-64-v2', '/clang:-mtune=generic', '/clang:-mno-avx', '/clang:-fno-lto', '/clang:-fno-fast-math',
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      drvCPath, `/Fo${drvObjPath}`,
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (cc.status !== 0) throw new Error(`tsfg-aot-hir clang-cl failed:\n${cc.stderr.toString('utf8')}`);

  const linkModeFlags = fastDevLink ? ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF'] : [];
  const ld = spawnSync(
    resolveLldLinkExe(opts.lldLink),
    [
      '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${exePath}`,
      ...linkModeFlags,
      `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
      drvObjPath, irObjPath, libPath,
      ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
    ],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (ld.status !== 0) throw new Error(`tsfg-aot-hir lld-link failed:\n${ld.stderr.toString('utf8')}`);
  const linkEndNs = process.hrtime.bigint();
  return {
    exePath,
    objPath: irObjPath,
    aotMeta,
    fastDevLink,
    linkModeFlags,
    timingsMs: buildTimingsMs({
      mlirLlvmCodegenNs: codegenEndNs - codegenStartNs,
      lldLinkNs: linkEndNs - linkStartNs,
      totalNs: linkEndNs - totalStartNs,
    }),
  };
}
