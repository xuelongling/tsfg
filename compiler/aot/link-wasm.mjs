// SPDX-License-Identifier: MIT
// Wasm32-Web AOT Compiler, Linker (`clang` + `wasm-ld`), Detached DWARF Splitter (`llvm-objcopy`),
// and Deterministic Brotli (`.wasm.br`) Driver for `wasm32-unknown-unknown` (single, shared, dylink.0).
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import { brotliCompressSync, constants as zlibConstants } from 'node:zlib';
import path from 'node:path';
import {
  buildTimingsMs,
  compileTsSourceToR05Bytecode,
  runCoreIrUnified,
} from '../ts-driver.mjs';
import {
  resolveClangExe,
  resolveLlvmObjcopyExe,
  resolveTempDir,
  resolveWasmLdExe,
} from '../tsfg-paths.mjs';
import { sha256, WASM32_WEB_TARGET } from '../tsfg-identity.mjs';
import { emitNativePatch } from '../protocols.mjs';

export const WASM32_COMMON_ISA_FLAGS = Object.freeze([
  '-mcpu=mvp',
  '-msimd128',
  '-mbulk-memory',
  '-msign-ext',
  '-mnontrapping-fptoint',
  '-mmutable-globals',
  '-mno-relaxed-simd',
  '-mno-reference-types',
  '-mno-multivalue',
]);

export const WASM32_SHARED_ISA_FLAGS = Object.freeze([
  '-matomics',
]);

export const WASM32_DEFAULT_INITIAL_MEMORY_BYTES = 2 * 1024 * 1024; // 2 MiB (32 pages)
export const WASM32_DEFAULT_MAX_MEMORY_BYTES = 64 * 1024 * 1024; // 64 MiB (1024 pages)

function sha256Prefixed(bytes) {
  return `sha256:${createHash('sha256').update(bytes).digest('hex')}`;
}

function normalizeThreadingMode(threading = 'single') {
  if (threading === 'single' || threading === 'shared') return threading;
  throw new TypeError(`tsfg-aot-wasm: unsupported threading mode '${threading}' (expected 'single' or 'shared')`);
}

function normalizeProfile(profile = 'release') {
  if (profile === 'debug' || profile === 'release') return profile;
  throw new TypeError(`tsfg-aot-wasm: unsupported profile '${profile}' (expected 'debug' or 'release')`);
}

function deriveVariantOutputPath(basePath, variant) {
  if (!basePath) return undefined;
  for (const suffix of ['.wasm.debug', '.wasm.br', '.wasm']) {
    if (basePath.endsWith(suffix)) {
      return `${basePath.slice(0, -suffix.length)}.${variant}${suffix}`;
    }
  }
  const ext = path.extname(basePath);
  if (ext) {
    return `${basePath.slice(0, -ext.length)}.${variant}${ext}`;
  }
  return `${basePath}.${variant}`;
}

/**
 * Deterministic RFC 7932 Brotli parameters converged in `docs/tsfg-web-platform.md` §7.2.
 */
export function getWasmBrotliParams(profile = 'release', byteLength = 0) {
  const normProfile = normalizeProfile(profile);
  return {
    [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_GENERIC,
    [zlibConstants.BROTLI_PARAM_LGWIN]: 22,
    [zlibConstants.BROTLI_PARAM_LGBLOCK]: 0,
    [zlibConstants.BROTLI_PARAM_QUALITY]: normProfile === 'release' ? 11 : 4,
    [zlibConstants.BROTLI_PARAM_SIZE_HINT]: byteLength,
  };
}

/**
 * Compress stripped `.wasm` bytes into deterministic `.wasm.br` using Node's built-in Brotli encoder.
 */
export function compressWasmBrotli(strippedWasmBytes, opts = {}) {
  const buf = Buffer.isBuffer(strippedWasmBytes)
    ? strippedWasmBytes
    : Buffer.from(strippedWasmBytes);
  const profile = normalizeProfile(opts.profile ?? 'release');
  const params = getWasmBrotliParams(profile, buf.length);
  const brBytes = brotliCompressSync(buf, { params });
  return {
    brBytes,
    brSha256: sha256Prefixed(brBytes),
    compressedSize: brBytes.length,
    params: {
      BROTLI_PARAM_LGBLOCK: 0,
      BROTLI_PARAM_LGWIN: 22,
      BROTLI_PARAM_MODE: 0,
      BROTLI_PARAM_QUALITY: profile === 'release' ? 11 : 4,
      BROTLI_PARAM_SIZE_HINT: buf.length,
    },
    profile,
    uncompressedSize: buf.length,
  };
}

/**
 * Read a stripped `.wasm` file and emit its deterministic `.wasm.br` sibling.
 */
export async function writeWasmBrotliFile(strippedWasmPath, brPath = `${strippedWasmPath}.br`, opts = {}) {
  const strippedBytes = await readFile(strippedWasmPath);
  const result = compressWasmBrotli(strippedBytes, opts);
  await mkdir(path.dirname(brPath), { recursive: true });
  await writeFile(brPath, result.brBytes);
  return {
    ...result,
    brPath,
  };
}

/**
 * Compile an LLVM IR (`.ll`) or C (`.c`) source file to a `wasm32-unknown-unknown` relocatable `.o`
 * using the locked LLVM 22.1.6 Clang driver and exact Tier 1 Web ISA flags.
 */
export function compileIrOrCToWasmObj(inputPath, outputObjPath, opts = {}) {
  const clangExe = resolveClangExe(opts.clang);
  const threading = normalizeThreadingMode(opts.threading ?? 'single');
  const profile = normalizeProfile(opts.profile ?? 'release');
  const pic = Boolean(opts.pic || opts.mode === 'dylink');
  const ext = path.extname(inputPath).toLowerCase();
  const isLlvmIr = opts.inputKind === 'ir' || ext === '.ll' || ext === '.bc';

  mkdirSync(path.dirname(outputObjPath), { recursive: true });

  const args = [
    `--target=${WASM32_WEB_TARGET.triple}`,
    profile === 'debug' ? '-O0' : '-O2',
    '-g',
    '-fdebug-compilation-dir=.',
    '-ffp-contract=off',
    ...WASM32_COMMON_ISA_FLAGS,
    ...(threading === 'shared' ? WASM32_SHARED_ISA_FLAGS : []),
    ...(pic ? ['-fPIC'] : []),
  ];
  if (!isLlvmIr) {
    args.push('-fno-fast-math', '-fno-exceptions', '-fno-builtin');
  } else {
    args.push('-Wno-override-module');
    if (opts.enableClangOptzns !== true) {
      args.push('-Xclang', '-disable-llvm-optzns');
    }
  }
  if (Array.isArray(opts.extraClangFlags)) {
    args.push(...opts.extraClangFlags);
  }
  args.push('-c', inputPath, '-o', outputObjPath);

  const res = spawnSync(clangExe, args, {
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`tsfg-aot-wasm: failed to spawn clang (${clangExe}): ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(`tsfg-aot-wasm: clang compile failed (exit ${res.status}):\n${res.stderr.toString('utf8')}`);
  }
  return {
    args,
    clangExe,
    objPath: outputObjPath,
    pic,
    profile,
    threading,
  };
}

/**
 * Link one or more wasm32 `.o` object files into either a main `.wasm` module
 * (`--no-entry --gc-sections --export-dynamic --export-table --growable-table`) or a `dylink.0`
 * side patch module (`--experimental-pic -shared --export-dynamic`) via `wasm-ld`.
 */
export function linkWasmModule(objectPaths, outputWasmPath, opts = {}) {
  if (!Array.isArray(objectPaths) || objectPaths.length === 0) {
    throw new TypeError('tsfg-aot-wasm: linkWasmModule requires at least one object file');
  }
  const wasmLdExe = resolveWasmLdExe(opts.wasmLd);
  const mode = opts.mode ?? 'main';
  if (mode !== 'main' && mode !== 'dylink') {
    throw new TypeError(`tsfg-aot-wasm: unsupported link mode '${mode}' (expected 'main' or 'dylink')`);
  }
  const threading = normalizeThreadingMode(opts.threading ?? 'single');
  const maxMemoryBytes = opts.maxMemoryBytes ?? WASM32_DEFAULT_MAX_MEMORY_BYTES;

  mkdirSync(path.dirname(outputWasmPath), { recursive: true });

  const args = ['--threads=1'];
  if (mode === 'dylink') {
    args.push('--experimental-pic', '-shared', '--export-dynamic');
    if (threading === 'shared') {
      args.push('--shared-memory', `--max-memory=${maxMemoryBytes}`);
    }
  } else {
    const initialMemoryBytes = opts.initialMemoryBytes ?? WASM32_DEFAULT_INITIAL_MEMORY_BYTES;
    args.push(
      '--no-entry',
      '--gc-sections',
      '--export-dynamic',
      '--export-table',
      '--growable-table',
      `--initial-memory=${initialMemoryBytes}`,
      '--export=__stack_pointer',
    );
    if (threading === 'shared') {
      args.push(
        '--import-memory',
        '--export-memory',
        '--shared-memory',
        `--max-memory=${maxMemoryBytes}`,
        '--export-if-defined=__tls_size',
        '--export-if-defined=__tls_align',
        '--export-if-defined=__wasm_init_tls',
      );
    }
  }
  if (opts.allowUndefined) {
    args.push('--allow-undefined');
  }
  if (Array.isArray(opts.extraExports)) {
    for (const sym of opts.extraExports) {
      if (sym) args.push(`--export=${sym}`);
    }
  }
  if (Array.isArray(opts.extraLinkFlags)) {
    args.push(...opts.extraLinkFlags);
  }
  args.push('-o', outputWasmPath, ...objectPaths);

  const res = spawnSync(wasmLdExe, args, {
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`tsfg-aot-wasm: failed to spawn wasm-ld (${wasmLdExe}): ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(`tsfg-aot-wasm: wasm-ld link failed (exit ${res.status}):\n${res.stderr.toString('utf8')}`);
  }
  return {
    args,
    mode,
    threading,
    wasmLdExe,
    wasmPath: outputWasmPath,
  };
}

/**
 * Split detached DWARF debug info out of a linked `.wasm` binary using `llvm-objcopy`:
 *   - `llvm-objcopy --only-keep-debug` -> `.wasm.debug`
 *   - `llvm-objcopy --strip-debug`     -> stripped `.wasm`
 */
export async function splitWasmDebugInfo(unstrippedWasmPath, strippedWasmPath, debugWasmPath, opts = {}) {
  const objcopyExe = resolveLlvmObjcopyExe(opts.llvmObjcopy);
  await mkdir(path.dirname(strippedWasmPath), { recursive: true });
  await mkdir(path.dirname(debugWasmPath), { recursive: true });

  const keepDebugArgs = ['--only-keep-debug', unstrippedWasmPath, debugWasmPath];
  const keepRes = spawnSync(objcopyExe, keepDebugArgs, {
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (keepRes.error) {
    throw new Error(`tsfg-aot-wasm: failed to spawn llvm-objcopy (${objcopyExe}): ${keepRes.error.message}`);
  }
  if (keepRes.status !== 0) {
    throw new Error(`tsfg-aot-wasm: llvm-objcopy --only-keep-debug failed:\n${keepRes.stderr.toString('utf8')}`);
  }

  const stripArgs = ['--strip-debug', unstrippedWasmPath, strippedWasmPath];
  const stripRes = spawnSync(objcopyExe, stripArgs, {
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (stripRes.error) {
    throw new Error(`tsfg-aot-wasm: failed to spawn llvm-objcopy (${objcopyExe}): ${stripRes.error.message}`);
  }
  if (stripRes.status !== 0) {
    throw new Error(`tsfg-aot-wasm: llvm-objcopy --strip-debug failed:\n${stripRes.stderr.toString('utf8')}`);
  }

  const [strippedBytes, debugBytes] = await Promise.all([
    readFile(strippedWasmPath),
    readFile(debugWasmPath),
  ]);
  return {
    debugBytes,
    debugSha256: sha256Prefixed(debugBytes),
    debugWasmPath,
    objcopyExe,
    strippedBytes,
    strippedSha256: sha256Prefixed(strippedBytes),
    strippedWasmPath,
  };
}

/**
 * Full Wasm32 AOT artifact pipeline from an LLVM IR string or `.ll`/`.c` path:
 *   1. Compile to wasm32 `.o` via locked Clang (`-mcpu=mvp`, strict `+simd128,-relaxed-simd`, optional `-matomics`/`-fPIC`)
 *   2. Link unstripped `.wasm` via `wasm-ld` (`main` or `dylink.0` side module)
 *   3. Split detached `.wasm.debug` and stripped `.wasm` via `llvm-objcopy`
 *   4. Emit deterministic `.wasm.br` via Node 24 `zlib.brotliCompressSync`
 */
export async function buildWasmAotFromLlvmIr(llvmIrOrPath, outDir, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const mode = opts.mode ?? 'main';
  const threading = normalizeThreadingMode(opts.threading ?? 'single');
  const profile = normalizeProfile(opts.profile ?? 'release');
  const tag = opts.tag ?? (mode === 'dylink' ? 'patch' : `app.${threading}`);
  const keepIntermediates = opts.keepIntermediates === true;

  await mkdir(outDir, { recursive: true });
  const isPath = Boolean(opts.isFile) || (
    typeof llvmIrOrPath === 'string' &&
    !llvmIrOrPath.includes('\n') &&
    existsSync(llvmIrOrPath)
  );
  const inputPath = isPath ? path.resolve(llvmIrOrPath) : path.join(outDir, `${tag}.ll`);
  const createdIntermediates = [];
  if (!isPath) {
    await writeFile(inputPath, llvmIrOrPath, 'utf8');
    createdIntermediates.push(inputPath);
  }

  const objPath = path.join(outDir, `${tag}.o`);
  const unstrippedWasmPath = path.join(outDir, `${tag}.unstripped.wasm`);
  const wasmPath = opts.outWasmPath ?? path.join(outDir, `${tag}.wasm`);
  const debugPath = opts.outDebugPath ?? `${wasmPath}.debug`;
  const brPath = opts.outBrPath ?? `${wasmPath}.br`;
  createdIntermediates.push(objPath, unstrippedWasmPath);

  let compileRes;
  let linkRes;
  let splitRes;
  let brotliRes;
  let codegenStartNs;
  let codegenEndNs;
  let linkStartNs;
  let linkEndNs;

  try {
    codegenStartNs = process.hrtime.bigint();
    compileRes = compileIrOrCToWasmObj(inputPath, objPath, {
      ...opts,
      mode,
      pic: opts.pic ?? (mode === 'dylink'),
      profile,
      threading,
    });
    codegenEndNs = process.hrtime.bigint();

    linkStartNs = process.hrtime.bigint();
    const linkInputs = [objPath, ...(opts.extraObjects ?? [])];
    linkRes = linkWasmModule(linkInputs, unstrippedWasmPath, {
      ...opts,
      mode,
      threading,
    });
    splitRes = await splitWasmDebugInfo(unstrippedWasmPath, wasmPath, debugPath, opts);
    brotliRes = await writeWasmBrotliFile(wasmPath, brPath, { profile });
    linkEndNs = process.hrtime.bigint();
  } catch (err) {
    if (!keepIntermediates) {
      await Promise.allSettled(createdIntermediates.map((p) => rm(p, { force: true })));
    }
    throw err;
  }

  if (!keepIntermediates) {
    await rm(unstrippedWasmPath, { force: true }).catch(() => {});
  }

  const stageTimingsNs = {
    mlirLlvmCodegenNs: codegenEndNs - codegenStartNs,
    lldLinkNs: linkEndNs - linkStartNs,
    totalNs: linkEndNs - totalStartNs,
  };

  return {
    brBytes: brotliRes.brBytes,
    brParams: brotliRes.params,
    brPath: brotliRes.brPath,
    brSha256: brotliRes.brSha256,
    compileArgs: compileRes.args,
    debugBytes: splitRes.debugBytes,
    debugPath: splitRes.debugWasmPath,
    debugSha256: splitRes.debugSha256,
    inputPath,
    linkArgs: linkRes.args,
    mode,
    objPath,
    profile,
    stageTimingsNs,
    target: WASM32_WEB_TARGET.target,
    threading,
    timingsMs: buildTimingsMs(stageTimingsNs),
    triple: WASM32_WEB_TARGET.triple,
    unstrippedWasmPath: keepIntermediates ? unstrippedWasmPath : null,
    wasmBytes: splitRes.strippedBytes,
    wasmPath: splitRes.strippedWasmPath,
    wasmSha256: splitRes.strippedSha256,
  };
}

/**
 * Compile a `dylink.0` Wasm32 hot-reload side module (`.wasm`, `.wasm.debug`, `.wasm.br`)
 * and optionally seal a canonical R04 `.tpatch` envelope (`format: "wasm-dylink"`).
 */
export async function buildWasmDylinkPatchFromLlvmIr(llvmIrOrPath, outDir, opts = {}) {
  const build = await buildWasmAotFromLlvmIr(llvmIrOrPath, outDir, {
    ...opts,
    mode: 'dylink',
    pic: true,
  });
  let patch = null;
  let tpatchPath = null;
  if (opts.emitTpatch !== false && opts.patchMeta) {
    const meta = opts.patchMeta;
    const codeVersion = meta.codeVersion ?? opts.codeVersion ?? 1;
    patch = emitNativePatch({
      abiHash: meta.abiHash,
      artifact: {
        byteSize: build.wasmBytes.length,
        format: 'wasm-dylink',
        sha256: build.wasmSha256,
      },
      codeVersion,
      epoch: meta.epoch ?? codeVersion,
      functions: (meta.functions ?? []).map((fn) => ({
        abiCallConv: 'wasm32_c',
        captureLayoutHash: fn.captureLayoutHash ?? sha256('capture-empty'),
        effectHash: fn.effectHash ?? sha256('effect-pure'),
        entrySymbol: fn.entrySymbol ?? fn.name,
        functionId: fn.functionId,
        signatureHash: fn.signatureHash ?? sha256(`sig:${fn.name}`),
        stackMap: fn.stackMap ?? [],
        tierAdapter: fn.tierAdapter ?? 'wasm_table_slot',
      })),
      moduleId: meta.moduleId ?? sha256('/src/wasm_patch.ts'),
      patchId: meta.patchId ?? sha256(`wasm-patch:${opts.tag ?? 'patch'}:v${codeVersion}`),
      staticSchemaHash: meta.staticSchemaHash ?? sha256('static-schema-v1'),
      target: WASM32_WEB_TARGET,
    });
    tpatchPath = path.join(outDir, `${opts.tag ?? 'patch'}.tpatch`);
    await writeFile(tpatchPath, patch.bytes);
  }
  return {
    ...build,
    patch,
    tpatchPath,
  };
}

/**
 * Compile TypeScript source through the unified HIR -> Core IR (`--target=wasm32-web --emit=llvm-ir`)
 * -> Clang (`wasm32-unknown-unknown`) -> `wasm-ld` -> `llvm-objcopy` -> deterministic `.wasm.br`.
 */
function sanitizeStaticModuleSlug(raw) {
  let out = '';
  let hasAlnum = false;
  for (const ch of String(raw ?? '')) {
    if (ch === '@') continue;
    const code = ch.charCodeAt(0);
    const isAlnum =
      (code >= 48 && code <= 57) ||
      (code >= 65 && code <= 90) ||
      (code >= 97 && code <= 122);
    if (isAlnum) {
      out += ch;
      hasAlnum = true;
    } else {
      out += '_';
    }
  }
  if (!out || !hasAlnum) return 'module';
  const c0 = out.charCodeAt(0);
  if (c0 >= 48 && c0 <= 57) out = `m${out}`;
  return out;
}

export async function compileTsToWasmAot(input, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const mode = opts.mode ?? 'main'; // 'main' | 'dylink' | 'static-obj'
  const isStaticObj = mode === 'static-obj';
  const threadingOpt = opts.webThreading ?? opts.threading ?? 'single'; // 'single' | 'shared' | 'auto'
  const profile = normalizeProfile(
    opts.profile ?? (opts.optLevel === 'O0' || opts.aotProfile === 'dev-hotreload' ? 'debug' : 'release'),
  );
  const aotProfile = opts.aotProfile ?? (profile === 'debug' ? 'dev-hotreload' : 'release-patchable');
  const isDevHotreload = aotProfile === 'dev-hotreload';
  const clangProfile = isDevHotreload ? 'debug' : profile;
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

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    bytecodeVersion: opts.bytecodeVersion ?? 3,
    entries,
    filePath,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    target: WASM32_WEB_TARGET.target,
  });

  const baseName = opts.tag ?? path.basename(filePath, path.extname(filePath)).replace(/[^a-zA-Z0-9_-]/g, '_');
  const staticModuleSlug = isStaticObj
    ? sanitizeStaticModuleSlug(opts.staticModule ?? opts.staticModuleSlug ?? baseName)
    : null;
  const hashTag = createHash('sha256')
    .update(`wasm32:${mode}:${staticModuleSlug ?? ''}:${threadingOpt}:${profile}:${aotProfile}:${emitOnlyFnIds.join(',')}:${entries.join(',')}:${compiled.hirJson.toString('utf8')}`)
    .digest('hex')
    .slice(0, 12);
  const workDir = opts.outDir ?? path.join(resolveTempDir('tsfg-aot-wasm'), `${opts.tag ?? 'app'}_${hashTag}`);
  await mkdir(workDir, { recursive: true });

  const variantsToBuild = threadingOpt === 'auto' ? ['single', 'shared'] : [normalizeThreadingMode(threadingOpt)];
  const multiVariant = variantsToBuild.length > 1;
  const variants = {};
  let codegenNs = 0n;
  let linkNs = 0n;
  let firstAotMeta = null;
  let firstLlPath = null;

  for (const variant of variantsToBuild) {
    const cgStart = process.hrtime.bigint();
    const llPath = path.join(workDir, `${baseName}.${variant}.ll`);
    const aotMetaPath = path.join(workDir, `${baseName}.${variant}_aot_meta.json`);
    const optArg = isDevHotreload ? '--opt=O0' : '--opt=O2';
    const coreArgs = [
      '--emit=llvm-ir',
      `--target=${WASM32_WEB_TARGET.triple}`,
      '--isa=simd128',
      `--profile=${aotProfile}`,
      optArg,
      '--runtime-abi=tsfg_rt',
      `--out=${llPath}`,
      `--out-meta=${aotMetaPath}`,
    ];
    if (variant === 'shared') coreArgs.push('--wasm-atomics');
    if (mode === 'dylink') coreArgs.push('--pic');
    if (isStaticObj) coreArgs.push(`--static-module=${staticModuleSlug}`);
    if (!isDevHotreload && (mode === 'main' || isStaticObj) && opts.useHotCalls !== true) {
      coreArgs.push('--direct-calls');
    }
    if (emitOnlyFnIds.length > 0) coreArgs.push(`--emit-only-fn-ids=${emitOnlyFnIds.join(',')}`);
    runCoreIrUnified(compiled.hirJson, coreArgs, opts);
    const aotMeta = JSON.parse(await readFile(aotMetaPath, 'utf8'));
    codegenNs += process.hrtime.bigint() - cgStart;
    if (!firstAotMeta) firstAotMeta = aotMeta;
    if (!firstLlPath) firstLlPath = llPath;

    const vStart = process.hrtime.bigint();
    if (isStaticObj) {
      const outObjPath = opts.outObjPath
        ? (multiVariant ? deriveVariantOutputPath(opts.outObjPath, variant) : opts.outObjPath)
        : path.join(workDir, `${baseName}.${variant}.o`);
      const compiledObj = compileIrOrCToWasmObj(llPath, outObjPath, {
        clang: opts.clang,
        debug: opts.debug ?? true,
        pic: false,
        profile: clangProfile,
        threading: variant,
      });
      variants[variant] = {
        ...compiledObj,
        aotMeta,
        llPath,
        mode: 'static-obj',
        staticModuleSlug,
        variant,
      };
      linkNs += process.hrtime.bigint() - vStart;
      continue;
    }

    const extraObjs = variant === 'shared'
      ? (opts.sharedRuntimeObjects ?? opts.extraObjects ?? [])
      : (opts.singleRuntimeObjects ?? opts.extraObjects ?? []);
    const outWasmPath = multiVariant ? deriveVariantOutputPath(opts.outWasmPath, variant) : opts.outWasmPath;
    const outDebugPath = multiVariant ? deriveVariantOutputPath(opts.outDebugPath, variant) : opts.outDebugPath;
    const outBrPath = multiVariant ? deriveVariantOutputPath(opts.outBrPath, variant) : opts.outBrPath;
    variants[variant] = await buildWasmAotFromLlvmIr(llPath, workDir, {
      ...opts,
      allowUndefined: opts.allowUndefined ?? (extraObjs.length === 0),
      extraObjects: extraObjs,
      isFile: true,
      mode,
      outBrPath,
      outDebugPath,
      outWasmPath,
      profile: clangProfile,
      tag: `${baseName}.${variant}`,
      threading: variant,
    });
    linkNs += process.hrtime.bigint() - vStart;
  }

  const primary = variants[variantsToBuild[0]];
  const totalNs = process.hrtime.bigint() - totalStartNs;
  const stageTimingsNs = {
    bytecodeEmitNs: compiled.stageTimingsNs?.bytecodeEmitNs ?? 0n,
    frontendSnapshotNs: (readEndNs - readStartNs) + (compiled.stageTimingsNs?.frontendSnapshotNs ?? 0n),
    hirCoreIrNs: compiled.stageTimingsNs?.hirCoreIrNs ?? 0n,
    lldLinkNs: linkNs,
    mlirLlvmCodegenNs: codegenNs,
    totalNs,
  };

  return {
    aotMeta: firstAotMeta,
    brPath: primary.brPath ?? null,
    compiled,
    debugPath: primary.debugPath ?? null,
    exports: firstAotMeta.exports,
    llPath: firstLlPath,
    mode,
    objPath: primary.objPath ?? null,
    profile,
    stageTimingsNs,
    staticModuleSlug,
    target: WASM32_WEB_TARGET.target,
    threading: threadingOpt,
    timingsMs: buildTimingsMs(stageTimingsNs),
    triple: WASM32_WEB_TARGET.triple,
    variants,
    wasmPath: primary.wasmPath ?? null,
  };
}
