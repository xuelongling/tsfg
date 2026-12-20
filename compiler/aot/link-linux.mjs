// SPDX-License-Identifier: MIT
// Linux x86_64 GNU AOT Cross-Compilation, Static Runtime Preparation, and Linking (`zig cc`).
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  buildTimingsMs,
  compileTsSourceToR05Bytecode,
  isRuntimeArtifactStale,
  runCoreIrUnified,
} from '../ts-driver.mjs';
import {
  REPO_ROOT,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../tsfg-paths.mjs';
import {
  generateHotHostShimC,
  generateSharedLibHarnessC,
  generateTsfgRtExeHarnessC,
} from './c-entry-stub.mjs';

/**
 * Ensure Linux x86_64 GNU `libtsfg_runtime.a` exists and is fresher than all `.zig` sources under `runtime/`.
 */
export async function ensureLinuxTsfgRuntimeLib(overridePath = undefined, opts = {}) {
  const defaultOut = path.join(resolveTempDir('linux-x64'), 'libtsfg_runtime.a');
  const targetLib = overridePath ? path.resolve(overridePath) : defaultOut;
  if (!opts.forceRebuild && !isRuntimeArtifactStale(targetLib)) return targetLib;

  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  await mkdir(path.dirname(targetLib), { recursive: true });
  const useBuildZig = existsSync(path.join(runtimeDir, 'build.zig')) && path.basename(targetLib) === 'libtsfg_runtime.a';
  const zigArgs = useBuildZig
    ? [
        'build',
        '-Dtarget=x86_64-linux-gnu',
        '-Dcpu=x86_64_v2',
        '--release=safe',
        '-Dflat=true',
        '--prefix', path.dirname(targetLib),
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ]
    : [
        'build-lib',
        'tsfg-runtime.zig',
        '-target', 'x86_64-linux-gnu',
        '-mcpu', 'x86_64_v2',
        '-O', 'ReleaseSafe',
        '-fPIC',
        '-lc',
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
    throw new Error(`tsfg-aot-linux: failed to build libtsfg_runtime.a:\n${res.stderr.toString('utf8')}`);
  }
  return targetLib;
}

/**
 * Cross-compile TypeScript directly into a native Linux x86_64 GNU ELF64 executable
 * or shared library (`.so`) using C++ MLIR Core IR (`--tsfg-unified-v1 --emit=obj --target=linux-x86_64-gnu`)
 * + Zig's cross-target C/ELF linker (`zig cc -target x86_64-linux-gnu`).
 */
export async function compileTsToLinuxAot(input, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const fastDevLink = Boolean(opts.fastDevLink || opts.fastDev || opts.fastLink);
  if (fastDevLink && (opts.forbidFastDev || opts.profile === 'release')) {
    throw new TypeError('tsfg-aot-linux: --fast-dev / fastDevLink is forbidden with release profile or release packaging');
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
  const mode = opts.mode ?? 'exe'; // 'exe' | 'so' | 'hot-so'
  const profile = opts.profile ?? (fastDevLink || opts.optLevel === 'O0' ? 'debug' : 'release');
  const runtimeAbi = 'tsfg_rt';

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    filePath,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    entries,
    bytecodeVersion: opts.bytecodeVersion ?? 3,
  });

  const isHotSo = mode === 'hot-so';
  const effectiveAbi = runtimeAbi;
  const libPath = isHotSo
    ? null
    : await ensureLinuxTsfgRuntimeLib(opts.runtimeLib, opts);

  const isaTag = opts.isa ?? 'x86-64-v2';
  const hashTag = createHash('sha256')
    .update(`linux:${mode}:${profile}:${isaTag}:${fastDevLink ? 'fastdev' : 'std'}:${emitOnlyFnIds.join(',')}:${effectiveAbi}:${entries.join(',')}:${compiled.hirJson.toString('utf8')}`)
    .digest('hex')
    .slice(0, 12);
  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot-linux'), `${opts.tag ?? 'app'}_${hashTag}`);
  await mkdir(workDir, { recursive: true });

  const baseName = opts.tag ?? path.basename(filePath, path.extname(filePath)).replace(/[^a-zA-Z0-9_-]/g, '_');
  const irObjPath = path.join(workDir, `${baseName}_ir.o`);
  const aotMetaPath = path.join(workDir, `${baseName}_aot_meta.json`);
  const drvCPath = path.join(workDir, `${baseName}_entry.c`);
  const outPath = opts.outPath ?? path.join(workDir, (mode === 'so' || isHotSo) ? `lib${baseName}.so` : baseName);
  await mkdir(path.dirname(outPath), { recursive: true });

  const codegenStartNs = process.hrtime.bigint();
  const optArg = (fastDevLink || profile === 'debug') ? '--opt=O0' : '--opt=O2';
  const coreArgs = [
    '--emit=obj',
    '--target=x86_64-unknown-linux-gnu',
    optArg,
    `--runtime-abi=${effectiveAbi}`,
    `--out=${irObjPath}`,
    `--out-meta=${aotMetaPath}`,
  ];
  if (opts.isa) coreArgs.push(`--isa=${opts.isa}`);
  if (opts.emitOptGoals) coreArgs.push(`--emit-opt-goals=${opts.emitOptGoals}`);
  if (emitOnlyFnIds.length > 0) coreArgs.push(`--emit-only-fn-ids=${emitOnlyFnIds.join(',')}`);
  runCoreIrUnified(compiled.hirJson, coreArgs, opts);
  const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));
  const codegenEndNs = process.hrtime.bigint();

  const linkStartNs = process.hrtime.bigint();
  const soMeta = {
    abiHash: compiled.abiHashHex || (compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : ''),
    staticSchemaHash: compiled.staticSchemaHashHex || (compiled.staticSchemaHash ? `sha256:${Buffer.from(compiled.staticSchemaHash).toString('hex')}` : ''),
    globalCount: aotMeta.globalCount ?? compiled.globalCount ?? 0,
  };
  const harnessC = isHotSo
    ? generateHotHostShimC(aotMeta, '__attribute__((visibility("default")))', soMeta)
    : (mode === 'so'
        ? generateSharedLibHarnessC(aotMeta, '__attribute__((visibility("default")))', 'tsfg_aot_call_', soMeta)
        : generateTsfgRtExeHarnessC(aotMeta, entry));
  await writeFile(drvCPath, harnessC, 'utf8');

  const zigExe = resolveZigExe(opts.zig);
  const optFlag = (fastDevLink || profile === 'debug') ? '-O0' : '-O2';

  const linkArgs = [
    'cc',
    '-target', 'x86_64-linux-gnu',
    '-mcpu=x86_64_v2',
    '-fno-lto',
    '-fno-fast-math',
    optFlag,
    ...((mode === 'so' || isHotSo) ? ['-shared', '-fPIC'] : []),
    drvCPath,
    irObjPath,
    ...(libPath ? [libPath] : []),
    '-lm',
    '-lpthread',
    '-ldl',
    '-o', outPath,
  ];
  const linkRes = spawnSync(zigExe, linkArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: resolveZigCacheEnv(),
  });
  if (linkRes.status !== 0) {
    throw new Error(`tsfg-aot-linux link failed:\n${linkRes.stderr.toString('utf8')}`);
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
    target: 'linux-x86_64-gnu',
    triple: 'x86_64-unknown-linux-gnu',
    mode,
    profile,
    fastDevLink,
    outPath,
    exePath: mode === 'exe' ? outPath : null,
    soPath: (mode === 'so' || isHotSo) ? outPath : null,
    objPath: irObjPath,
    aotMeta,
    exports: aotMeta.exports,
    compiled,
    stageTimingsNs,
    timingsMs: buildTimingsMs(stageTimingsNs),
  };
}
