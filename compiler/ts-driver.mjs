// SPDX-License-Identifier: MIT
// Unified Production TypeScript -> Go Frontend (`--tsfg-hir-v1`) -> C++ MLIR Core IR
// (`--tsfg-unified-v1 --emit=bytecode`) -> Verified `TSFGR05B` v3 Bytecode -> Zig R05 VM Driver.
// Zero regex AST scraping and zero `ts-canonical-lower.mjs` on the production path.
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { inspectTbcBytecode } from '../tooling/debugger/tbc-disasm.mjs';
import {
  REPO_ROOT,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveR05VmExe,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from './tsfg-paths.mjs';

/**
 * Basic file-extension gate rejecting `.js` / `.mjs` / `.cjs` inputs before frontend invocation.
 * All TypeScript static-subset AST prohibitions (`any`, `eval`, `Proxy`, `__proto__`, `delete`,
 * loose equality, JS imports) are enforced by the official Go TypeScript 7.0.2 frontend AST checker.
 */
export function checkTsfgForbiddenSyntax(filePath, _sourceText = '') {
  if (/\.(?:m?js|cjs|jsx)$/i.test(filePath)) {
    return [{ code: 'r01-forbid-js-file', message: `JS input file '${filePath}' is forbidden in tsfg` }];
  }
  return [];
}

/**
 * Discover relative `.ts` imports transitively from a root `.ts` file on disk
 * using the official Go TypeScript 7.0.2 AST frontend (`tsfg-frontend.exe --tsfg-module-graph-v1`).
 * Preserves exact tsfg diagnostics (`r01-forbid-js-file`, `r01-forbid-js-import`,
 * `r05-module-escape`, `r05-module-not-found`) without regex source scraping.
 */
export function collectTsModuleGraphFromDisk(rootAbsPath, projectRoot = path.dirname(rootAbsPath), opts = {}) {
  const normRoot = path.resolve(projectRoot);
  const normRootFile = path.resolve(rootAbsPath);
  const frontendExe = resolveFrontendExe(opts.frontend);
  const req = { projectRoot: normRoot, rootFile: normRootFile };
  const fe = spawnSync(frontendExe, ['--tsfg-module-graph-v1'], {
    input: Buffer.from(JSON.stringify(req), 'utf8'),
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (fe.error) {
    throw new Error(`r05-frontend-spawn: ${fe.error.message}`);
  }
  const rawStdout = fe.stdout.toString('utf8').replace(/^\uFEFF/, '').trim();
  if (fe.status !== 0 && !rawStdout) {
    throw new Error(`r05-frontend-reject: ${fe.stderr.toString('utf8').trim() || `exit ${fe.status}`}`);
  }
  let parsed;
  try {
    parsed = JSON.parse(rawStdout);
  } catch (e) {
    throw new Error(
      `r05-frontend-parse: invalid JSON from tsfg-frontend --tsfg-module-graph-v1 (${e.message}): ${fe.stderr.toString('utf8').trim()}`,
    );
  }
  if (parsed.status !== 'ok') {
    const code = parsed.code || 'r05-module-graph-error';
    const message = parsed.message || fe.stderr.toString('utf8').trim() || 'unknown module graph error';
    throw Object.assign(new TypeError(`${code}: ${message}`), { code });
  }
  return {
    rootVirtualPath: parsed.rootVirtualPath,
    files: Array.isArray(parsed.files) ? parsed.files : [],
    importOrder: Array.isArray(parsed.importOrder) ? parsed.importOrder : [],
  };
}

/**
 * Unified R05 VM runtime supports `TSFGR05B` v3 by default.
 */
export function detectR05VmSupportsV3() {
  if (process.env.TSFG_R05_BYTECODE_VERSION === '2') return false;
  return true;
}

/**
 * Compute the latest modification timestamp across `runtime/build.zig` and all `.zig` sources
 * under `runtime/` so editing any transitive runtime submodule invalidates stale binaries.
 */
export function latestRuntimeZigMtimeMs() {
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  if (!existsSync(runtimeDir)) return 0;
  let latest = 0;
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === '.zig-cache' || entry.name === 'zig-out') continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile() && entry.name.endsWith('.zig')) {
        try {
          const mt = statSync(full).mtimeMs;
          if (mt > latest) latest = mt;
        } catch {
          // ignore transient stat error
        }
      }
    }
  };
  walk(runtimeDir);
  return latest;
}

export function isRuntimeArtifactStale(artifactPath) {
  if (!existsSync(artifactPath)) return true;
  try {
    return latestRuntimeZigMtimeMs() > statSync(artifactPath).mtimeMs;
  } catch {
    return true;
  }
}

export async function ensureR05VmBinary(vmExePath = undefined, opts = {}) {
  const targetExe = resolveR05VmExe(vmExePath);
  if (!opts.forceRebuild && !isRuntimeArtifactStale(targetExe)) return targetExe;
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  await mkdir(path.dirname(targetExe), { recursive: true });
  const useBuildZig = existsSync(path.join(runtimeDir, 'build.zig')) && path.basename(targetExe) === 'tsfg-vm.exe';
  const zigArgs = useBuildZig
    ? [
        'build',
        '-Dflat=true',
        '--release=safe',
        '--prefix', path.dirname(targetExe),
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ]
    : [
        'build-exe',
        'tsfg-vm-cli.zig',
        '-target', 'x86_64-windows-msvc',
        '-mcpu', 'x86_64_v2',
        '-O', 'ReleaseSafe',
        '-fno-lto',
        `-femit-bin=${targetExe}`,
      ];
  const res = spawnSync(zigExe, zigArgs, {
    cwd: runtimeDir,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
    env: zigEnv,
  });
  if (res.status !== 0) {
    throw new Error(`r05-driver: failed to build tsfg-vm.exe:\n${res.stderr.toString('utf8')}`);
  }
  return targetExe;
}

function digestToRaw32(hashStr) {
  if (hashStr instanceof Uint8Array || Buffer.isBuffer(hashStr)) {
    return Buffer.from(hashStr.subarray(0, 32));
  }
  if (typeof hashStr === 'string') {
    const hex = hashStr.startsWith('sha256:') ? hashStr.slice(7) : hashStr;
    if (/^[0-9a-f]{64}$/i.test(hex)) {
      return Buffer.from(hex, 'hex');
    }
    return createHash('sha256').update(hashStr, 'utf8').digest();
  }
  return Buffer.alloc(32);
}

/** Convert monotonic nanosecond duration to milliseconds rounded to 2 decimal places. */
export function nsToMs2(ns) {
  const ms = Number(ns ?? 0n) / 1e6;
  return Math.max(0, Math.round(ms * 100) / 100);
}

/** Build canonical 5-stage + total monotonic timing telemetry (milliseconds, 2 decimal places). */
export function buildTimingsMs({
  frontendSnapshotNs = 0n,
  hirCoreIrNs = 0n,
  bytecodeEmitNs = 0n,
  mlirLlvmCodegenNs = 0n,
  lldLinkNs = 0n,
  totalNs = 0n,
} = {}) {
  const effectiveTotalNs = totalNs > 0n
    ? totalNs
    : (frontendSnapshotNs + hirCoreIrNs + bytecodeEmitNs + mlirLlvmCodegenNs + lldLinkNs);
  return {
    frontendSnapshot: nsToMs2(frontendSnapshotNs),
    hirCoreIr: nsToMs2(hirCoreIrNs),
    bytecodeEmit: nsToMs2(bytecodeEmitNs),
    mlirLlvmCodegen: nsToMs2(mlirLlvmCodegenNs),
    lldLink: nsToMs2(lldLinkNs),
    total: nsToMs2(effectiveTotalNs),
  };
}

/**
 * Lower one or more TypeScript files through the frozen official Go TypeScript 7.0.2 frontend
 * (`tsfg-frontend.exe --tsfg-hir-v1`) into canonical typed HIR JSON (`tsfg.hir.v1`).
 */
export function rewriteFastMathDecoratorsTs(src) {
  if (!src.includes('@fast_math') && !src.includes('@fastMath')) return src;
  let out = '';
  let i = 0;
  const n = src.length;
  let pendingFastMath = false;
  let sawParamOpen = false;
  let sawParamClose = false;
  let parenDepth = 0;
  let bracketDepth = 0;
  let typeBraceDepth = 0;
  let afterReturnColon = false;
  const isIdentChar = (c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c === '_' || c === '$';
  while (i < n) {
    const ch = src[i];
    if (ch === '/' && i + 1 < n && src[i + 1] === '/') {
      const nl = src.indexOf('\n', i + 2);
      const end = nl < 0 ? n : nl + 1;
      out += src.slice(i, end);
      i = end;
      continue;
    }
    if (ch === '/' && i + 1 < n && src[i + 1] === '*') {
      const cl = src.indexOf('*/', i + 2);
      const end = cl < 0 ? n : cl + 2;
      out += src.slice(i, end);
      i = end;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === '`') {
      const q = ch;
      out += ch;
      i++;
      while (i < n) {
        const c2 = src[i];
        out += c2;
        i++;
        if (c2 === '\\' && i < n) { out += src[i]; i++; continue; }
        if (c2 === q) break;
      }
      continue;
    }
    if (ch === '@') {
      if (src.startsWith('@fast_math', i) && (i + 10 >= n || !isIdentChar(src[i + 10]))) {
        out += '          ';
        i += 10;
        pendingFastMath = true;
        sawParamOpen = false;
        sawParamClose = false;
        parenDepth = 0;
        bracketDepth = 0;
        typeBraceDepth = 0;
        afterReturnColon = false;
        continue;
      }
      if (src.startsWith('@fastMath', i) && (i + 9 >= n || !isIdentChar(src[i + 9]))) {
        out += '         ';
        i += 9;
        pendingFastMath = true;
        sawParamOpen = false;
        sawParamClose = false;
        parenDepth = 0;
        bracketDepth = 0;
        typeBraceDepth = 0;
        afterReturnColon = false;
        continue;
      }
    }
    if (pendingFastMath) {
      if (ch === '(' && typeBraceDepth === 0) {
        if (!sawParamClose) sawParamOpen = true;
        parenDepth++;
      } else if (ch === ')' && typeBraceDepth === 0) {
        if (parenDepth > 0) parenDepth--;
        if (sawParamOpen && parenDepth === 0) sawParamClose = true;
      } else if (ch === '[') {
        bracketDepth++;
      } else if (ch === ']') {
        if (bracketDepth > 0) bracketDepth--;
      } else if (sawParamClose && parenDepth === 0 && bracketDepth === 0) {
        if (ch === ':' && typeBraceDepth === 0) {
          afterReturnColon = true;
        } else if (ch === '{') {
          let prevIdx = out.length - 1;
          while (prevIdx >= 0 && (out[prevIdx] === ' ' || out[prevIdx] === '\t' || out[prevIdx] === '\r' || out[prevIdx] === '\n')) prevIdx--;
          const prevCh = prevIdx >= 0 ? out[prevIdx] : '';
          if (afterReturnColon && (prevCh === ':' || prevCh === '|' || prevCh === '&' || typeBraceDepth > 0)) {
            typeBraceDepth++;
          } else if (typeBraceDepth === 0) {
            out += '{ 0x7A573A74;';
            i++;
            pendingFastMath = false;
            continue;
          }
        } else if (ch === '}' && typeBraceDepth > 0) {
          typeBraceDepth--;
        }
      }
    }
    out += ch;
    i++;
  }
  return out;
}

export function compileTsFilesToHir(files, opts = {}) {
  const snapStartNs = process.hrtime.bigint();
  if (!Array.isArray(files) || files.length === 0) {
    throw new TypeError('r05-driver: at least one TypeScript source file is required');
  }
  const normalizedFiles = [];
  for (const f of files) {
    const forbidden = checkTsfgForbiddenSyntax(f.path, f.content);
    if (forbidden.length > 0) {
      const first = forbidden[0];
      throw Object.assign(new TypeError(`${first.code}: ${first.message}`), { diagnostics: forbidden });
    }
    const vpath = f.path.startsWith('/src/') ? f.path : `/src/${f.path.replace(/^\/+/, '')}`;
    const rawContent = f.content.charCodeAt(0) === 0xfeff ? f.content.slice(1) : f.content;
    const content = rewriteFastMathDecoratorsTs(rawContent);
    normalizedFiles.push({ path: vpath, content });
  }

  const rootFileRaw = opts.rootFile ?? normalizedFiles[0].path;
  const rootFile = rootFileRaw.startsWith('/src/') ? rootFileRaw : `/src/${rootFileRaw.replace(/^\/+/, '')}`;
  const req = {
    rootFile,
    files: normalizedFiles,
    ...(opts.target ? { target: opts.target } : {}),
  };

  const frontendExe = resolveFrontendExe(opts.frontend);
  const reqBuf = Buffer.from(JSON.stringify(req), 'utf8');
  const snapEndNs = process.hrtime.bigint();
  const fe = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: reqBuf,
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (fe.error) {
    throw new Error(`r05-frontend-spawn: ${fe.error.message}`);
  }
  const rawStdout = fe.stdout.toString('utf8').replace(/^\uFEFF/, '').trim();
  if (fe.status !== 0 && !rawStdout) {
    throw new Error(`r05-frontend-reject: ${fe.stderr.toString('utf8').trim() || `exit ${fe.status}`}`);
  }
  let parsed;
  try {
    parsed = JSON.parse(rawStdout);
  } catch (e) {
    throw new Error(`r05-frontend-parse: invalid JSON from tsfg-frontend --tsfg-hir-v1 (${e.message}): ${fe.stderr.toString('utf8').trim()}`);
  }
  if (parsed.status !== 'ok' || !parsed.program) {
    const diags = parsed.diagnostics ?? [];
    const summary = diags.map((d) => `${d.code}: ${d.message}`).join('; ') || fe.stderr.toString('utf8').trim() || 'unknown frontend error';
    throw Object.assign(new TypeError(`r05-frontend-reject: ${summary}`), { diagnostics: diags });
  }
  const hirEndNs = process.hrtime.bigint();
  return {
    hir: parsed.program,
    hirJson: Buffer.from(rawStdout, 'utf8'),
    rootFile,
    stageTimingsNs: {
      frontendSnapshotNs: snapEndNs - snapStartNs,
      hirCoreIrNs: hirEndNs - snapEndNs,
    },
  };
}

/**
 * Invoke `tsfg-core-ir.exe --tsfg-unified-v1` on a `tsfg.hir.v1` JSON payload.
 */
export function runCoreIrUnified(hirJsonBuffer, extraArgs = [], opts = {}) {
  const coreExe = resolveCoreIrExe(opts.core);
  const res = spawnSync(coreExe, ['--tsfg-unified-v1', ...extraArgs], {
    input: Buffer.isBuffer(hirJsonBuffer) ? hirJsonBuffer : Buffer.from(hirJsonBuffer, 'utf8'),
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`r05-core-ir-spawn: ${res.error.message}`);
  }
  if (res.status !== 0) {
    const stderr = res.stderr.toString('utf8').trim();
    throw new Error(`r05-core-ir-reject: ${stderr || `exit ${res.status}`}`);
  }
  return res.stdout;
}

/**
 * Compile one or more TypeScript files through the unified pipeline:
 *   `tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1 --emit=bytecode`.
 *
 * Emits canonical verified `TSFGR05B` v3 bytecode by default (pass `opts.bytecodeVersion = 2`
 * only when explicitly targeting a legacy v2-only VM binary).
 */
export function compileTsFilesToCoreAndR05(files, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const { hir, hirJson, rootFile, stageTimingsNs: hirStageNs } = compileTsFilesToHir(files, opts);

  const bcStartNs = process.hrtime.bigint();
  const wireVer = opts.bytecodeVersion ?? 3;
  const metaDir = resolveTempDir('tsfg-unified-meta');
  try {
    mkdirSync(metaDir, { recursive: true });
  } catch (err) {
    throw new Error(
      `r05-temp-dir: failed to create temporary directory '${metaDir}' (${err?.message ?? err}); set TSFG_TEMP_DIR to a writable directory`,
    );
  }
  const metaPath = path.join(
    metaDir,
    `tmeta_${process.pid}_${Date.now()}_${Math.random().toString(36).slice(2, 8)}.json`,
  );

  const coreArgs = [
    '--emit=bytecode',
    `--bytecode-version=${wireVer}`,
    `--out-meta=${metaPath}`,
  ];
  if (opts.codeVersion !== undefined) coreArgs.push(`--code-version=${opts.codeVersion}`);
  if (opts.moduleId) coreArgs.push(`--module-id=${opts.moduleId}`);
  if (opts.abiHash) coreArgs.push(`--abi-hash=${typeof opts.abiHash === 'string' ? opts.abiHash : Buffer.from(opts.abiHash).toString('hex')}`);
  if (opts.staticSchemaHash) coreArgs.push(`--static-schema-hash=${typeof opts.staticSchemaHash === 'string' ? opts.staticSchemaHash : Buffer.from(opts.staticSchemaHash).toString('hex')}`);
  if (opts.directCalls) coreArgs.push('--direct-calls');

  let bytes;
  let tmeta = null;
  try {
    try {
      bytes = runCoreIrUnified(hirJson, coreArgs, opts);
    } catch (err) {
      const msg = String(err?.message ?? err);
      if (msg.includes('cannot open output file') || msg.includes(metaPath)) {
        throw new Error(`${msg} (check temp directory permissions or set TSFG_TEMP_DIR to a writable directory)`);
      }
      throw err;
    }
    if (existsSync(metaPath)) {
      tmeta = JSON.parse(readFileSync(metaPath, 'utf8'));
    }
  } finally {
    try {
      if (existsSync(metaPath)) rmSync(metaPath, { force: true });
    } catch {
      // ignore temp cleanup errors
    }
  }

  const exportsByName = new Map();
  if (tmeta && tmeta.exports) {
    for (const [name, info] of Object.entries(tmeta.exports)) {
      exportsByName.set(name, info.fnIdx);
    }
  }

  const initFnIndices = Array.isArray(tmeta?.initFnIndices) ? tmeta.initFnIndices : [];
  const initFnIndex = initFnIndices.length > 0 ? initFnIndices[0] : null;
  const abiHashHex = tmeta?.abiHash ?? hir.abiHash ?? '';
  const staticSchemaHashHex = tmeta?.staticSchemaHash ?? hir.staticSchemaHash ?? '';

  const bcEndNs = process.hrtime.bigint();
  const stageTimingsNs = {
    frontendSnapshotNs: hirStageNs?.frontendSnapshotNs ?? 0n,
    hirCoreIrNs: hirStageNs?.hirCoreIrNs ?? 0n,
    bytecodeEmitNs: bcEndNs - bcStartNs,
    mlirLlvmCodegenNs: 0n,
    lldLinkNs: 0n,
    totalNs: bcEndNs - totalStartNs,
  };

  return {
    hir,
    hirJson,
    tmeta,
    rootFile,
    bytes,
    bytecodeVersion: wireVer,
    exportsByName,
    initFnIndices,
    initFnIndex,
    functions: tmeta?.functions ?? [],
    globalCount: tmeta?.globalCount ?? hir.globals?.length ?? 0,
    abiHash: digestToRaw32(abiHashHex),
    staticSchemaHash: digestToRaw32(staticSchemaHashHex),
    abiHashHex,
    staticSchemaHashHex,
    stageTimingsNs,
    timingsMs: buildTimingsMs(stageTimingsNs),
  };
}

function normalizeVirtualTsPath(filePath) {
  if (!filePath) return '/src/main.ts';
  const norm = String(filePath).replace(/\\/g, '/');
  if (norm.startsWith('/src/') && norm.endsWith('.ts')) return norm;
  const base = path.basename(norm).replace(/[^a-zA-Z0-9._-]/g, '_') || 'main.ts';
  return `/src/${base.endsWith('.ts') ? base : `${base}.ts`}`;
}

/**
 * Compile raw TypeScript source (or disk file with transitive relative imports) directly through
 * `tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1 --emit=bytecode`.
 */
export function compileTsSourceToR05Bytecode(sourceText, opts = {}) {
  const filePath = opts.filePath ?? '/src/main.ts';
  if (/\.(?:m?js|cjs|jsx)$/i.test(filePath)) {
    const err = Object.assign(new TypeError(`r01-forbid-js-file: JS input file '${filePath}' is forbidden in tsfg`), {
      diagnostics: [{ code: 'r01-forbid-js-file', message: `r01-forbid-js-file: JS input file '${filePath}' is forbidden in tsfg` }],
    });
    throw err;
  }

  if (opts.additionalFiles && opts.additionalFiles.length > 0) {
    const rootVirtual = normalizeVirtualTsPath(filePath);
    return compileTsFilesToCoreAndR05(
      [{ path: rootVirtual, content: sourceText }, ...opts.additionalFiles],
      { ...opts, rootFile: rootVirtual },
    );
  }

  if (opts.resolveImports && filePath && existsSync(filePath)) {
    const graphStartNs = process.hrtime.bigint();
    const graph = collectTsModuleGraphFromDisk(
      filePath,
      opts.projectRoot ?? path.dirname(filePath),
      { frontend: opts.frontend },
    );
    const graphNs = process.hrtime.bigint() - graphStartNs;
    const res = compileTsFilesToCoreAndR05(
      graph.files.map((f) => ({ path: f.virtualPath, content: f.content })),
      { ...opts, rootFile: graph.rootVirtualPath },
    );
    res.stageTimingsNs.frontendSnapshotNs += graphNs;
    res.stageTimingsNs.totalNs += graphNs;
    res.timingsMs = buildTimingsMs(res.stageTimingsNs);
    return res;
  }

  const rootVirtual = normalizeVirtualTsPath(filePath);
  return compileTsFilesToCoreAndR05(
    [{ path: rootVirtual, content: sourceText }],
    { ...opts, rootFile: rootVirtual },
  );
}

const INT_TYPE_RANGES = {
  i8: [-128n, 127n],
  i16: [-32768n, 32767n],
  i32: [-2147483648n, 2147483647n],
  i64: [-9223372036854775808n, 9223372036854775807n],
  isize: [-9223372036854775808n, 9223372036854775807n],
  u8: [0n, 255n],
  u16: [0n, 65535n],
  u32: [0n, 4294967295n],
  u64: [0n, 18446744073709551615n],
  usize: [0n, 18446744073709551615n],
};

const FLOAT_TYPES = new Set(['f16', 'f32', 'f64']);
const EXPLICIT_PREFIXES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
  'f16', 'f32', 'f64', 'bool', 'string',
]);

function normalizeTypeMember(t) {
  const s = String(t ?? '').trim();
  if (s === 'number') return 'f64';
  if (s === 'boolean') return 'bool';
  return s;
}

function splitUnionMembers(typeStr) {
  return String(typeStr ?? '')
    .split('|')
    .map(normalizeTypeMember)
    .filter(Boolean);
}

function makeArgRejectError(message) {
  return Object.assign(new TypeError(`r05-arg-type-mismatch: ${message}`), {
    code: 'r05-arg-type-mismatch',
    status: 'reject',
  });
}

/**
 * Validate CLI `--args` tokens against the target entry function's static parameter types.
 * Rejects mismatched explicit type prefixes (e.g. `i64:...` or `f64:...` or `true` for an `i32` param)
 * and out-of-range integer literals instead of silently truncating.
 */
export function validateAndNormalizeCliArgs(rawArgs, paramTypes, entryName = 'main') {
  if (!Array.isArray(rawArgs) || rawArgs.length === 0) return [];
  if (!Array.isArray(paramTypes)) return [...rawArgs];
  const out = [];
  for (let i = 0; i < rawArgs.length; i++) {
    const tok = String(rawArgs[i]);
    if (i >= paramTypes.length) {
      out.push(tok);
      continue;
    }
    const members = splitUnionMembers(paramTypes[i]);
    const allowAny = members.length === 0 || members.includes('unknown');
    const colonIdx = tok.indexOf(':');
    const maybePrefix = colonIdx > 0 ? tok.slice(0, colonIdx) : null;

    if (maybePrefix && EXPLICIT_PREFIXES.has(maybePrefix)) {
      const valStr = tok.slice(colonIdx + 1);
      if (maybePrefix in INT_TYPE_RANGES) {
        if (!/^-?\d+$/.test(valStr)) {
          throw makeArgRejectError(`argument #${i} for '${entryName}' has invalid ${maybePrefix} integer literal '${tok}'`);
        }
        const n = BigInt(valStr);
        const [lo, hi] = INT_TYPE_RANGES[maybePrefix];
        if (n < lo || n > hi) {
          throw makeArgRejectError(`argument #${i} for '${entryName}' value '${tok}' out of range for ${maybePrefix}`);
        }
      } else if (FLOAT_TYPES.has(maybePrefix)) {
        if (!Number.isFinite(Number(valStr)) && valStr !== 'NaN' && valStr !== 'Infinity' && valStr !== '-Infinity') {
          throw makeArgRejectError(`argument #${i} for '${entryName}' has invalid ${maybePrefix} float literal '${tok}'`);
        }
      } else if (maybePrefix === 'bool') {
        if (valStr !== 'true' && valStr !== 'false') {
          throw makeArgRejectError(`argument #${i} for '${entryName}' has invalid bool literal '${tok}'`);
        }
      }
      if (!allowAny && !members.includes(maybePrefix)) {
        throw makeArgRejectError(
          `argument #${i} for '${entryName}' has type '${maybePrefix}' (${tok}), expected '${paramTypes[i]}'`,
        );
      }
      out.push(tok);
      continue;
    }

    if (tok === 'true' || tok === 'false') {
      if (!allowAny && !members.includes('bool')) {
        throw makeArgRejectError(
          `argument #${i} for '${entryName}' has type 'bool' (${tok}), expected '${paramTypes[i]}'`,
        );
      }
      out.push(tok);
      continue;
    }
    if (tok === 'null') {
      if (!allowAny && !members.includes('null')) {
        throw makeArgRejectError(
          `argument #${i} for '${entryName}' is 'null', expected '${paramTypes[i]}'`,
        );
      }
      out.push(tok);
      continue;
    }
    if (tok === 'undefined') {
      if (!allowAny && !members.includes('undefined')) {
        throw makeArgRejectError(
          `argument #${i} for '${entryName}' is 'undefined', expected '${paramTypes[i]}'`,
        );
      }
      out.push(tok);
      continue;
    }

    // Unprefixed integer literal
    if (/^-?\d+$/.test(tok)) {
      if (allowAny) {
        out.push(tok);
        continue;
      }
      const n = BigInt(tok);
      const targetInt = members.find((m) => m in INT_TYPE_RANGES);
      if (targetInt) {
        const [lo, hi] = INT_TYPE_RANGES[targetInt];
        if (n < lo || n > hi) {
          throw makeArgRejectError(
            `argument #${i} for '${entryName}' integer '${tok}' out of range for '${targetInt}'`,
          );
        }
        out.push(targetInt === 'i32' ? tok : `${targetInt}:${tok}`);
        continue;
      }
      const targetFloat = members.find((m) => FLOAT_TYPES.has(m));
      if (targetFloat) {
        out.push(`${targetFloat}:${tok}`);
        continue;
      }
      throw makeArgRejectError(
        `argument #${i} for '${entryName}' numeric literal '${tok}' is not assignable to '${paramTypes[i]}'`,
      );
    }

    // Unprefixed float literal
    if (/^-?(?:\d+\.\d*|\.\d+)(?:[eE][+-]?\d+)?$/.test(tok)) {
      if (allowAny) {
        out.push(`f64:${tok}`);
        continue;
      }
      const targetFloat = members.find((m) => FLOAT_TYPES.has(m));
      if (targetFloat) {
        out.push(`${targetFloat}:${tok}`);
        continue;
      }
      throw makeArgRejectError(
        `argument #${i} for '${entryName}' float literal '${tok}' is not assignable to '${paramTypes[i]}'`,
      );
    }

    throw makeArgRejectError(
      `argument #${i} for '${entryName}' has unrecognized token '${tok}' (expected '${paramTypes[i]}')`,
    );
  }
  return out;
}

/**
 * Separate console output lines written before the final JSON result line on stdout.
 */
export function parseStdoutWithJsonResult(rawStdout) {
  const text = String(rawStdout ?? '');
  const trimmedEnd = text.replace(/[\r\n]+$/, '');
  const lastNl = trimmedEnd.lastIndexOf('\n');
  if (lastNl < 0) {
    return { result: JSON.parse(trimmedEnd.trim()), consoleOutput: '' };
  }
  const lastLine = trimmedEnd.slice(lastNl + 1).trim();
  const prefix = trimmedEnd.slice(0, lastNl + 1);
  return { result: JSON.parse(lastLine), consoleOutput: prefix };
}

/**
 * Compile a `.ts` file or source string and execute an exported function on the Zig R05 VM (`tsfg-vm.exe`).
 */
export async function runTsOnR05ZigVm(input, opts = {}) {
  const isFile = Boolean(opts.isFile);
  const filePath = isFile ? input : (opts.filePath ?? '/src/main.ts');
  const sourceText = isFile ? await readFile(input, 'utf8') : input;
  const entry = opts.entry ?? 'main';

  const bytecodeVersion = opts.bytecodeVersion ?? (process.env.TSFG_R05_BYTECODE_VERSION === '2' ? 2 : 3);

  const compiled = compileTsSourceToR05Bytecode(sourceText, {
    ...opts,
    filePath,
    bytecodeVersion,
    resolveImports: isFile ? (opts.resolveImports ?? true) : false,
    entries: opts.entries ?? [entry],
  });
  const fnIdx = compiled.exportsByName.get(entry);
  if (fnIdx === undefined) {
    throw new TypeError(`r05-driver-entry: exported function '${entry}' not found`);
  }

  const exportMeta = compiled.tmeta?.exports?.[entry];
  const normalizedArgs = validateAndNormalizeCliArgs(opts.args ?? [], exportMeta?.paramTypes, entry);

  const vmExe = await ensureR05VmBinary(opts.vm);
  const vmArgs = ['--run', String(fnIdx)];
  if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
    const filteredInits = compiled.initFnIndices.filter((i) => i !== fnIdx);
    if (filteredInits.length > 0) {
      vmArgs.push('--init-fns', filteredInits.join(','));
    }
  } else if (compiled.initFnIndex !== null && compiled.initFnIndex !== fnIdx) {
    vmArgs.push('--init-fn', String(compiled.initFnIndex));
  }
  if (opts.unfused) vmArgs.push('--unfused');
  if (opts.fuel !== undefined) vmArgs.push('--fuel', String(opts.fuel));
  if (normalizedArgs.length > 0) vmArgs.push('--args', normalizedArgs.join(','));
  if (opts.breakpointPc !== undefined) vmArgs.push('--breakpoint-pc', String(opts.breakpointPc));
  if (opts.breakpointOffset !== undefined) vmArgs.push('--breakpoint-offset', String(opts.breakpointOffset));
  if (opts.debugStep) vmArgs.push('--debug-step');
  if (opts.profileTrace) vmArgs.push('--profile-trace');
  if (opts.emitOptGoals) vmArgs.push(`--emit-opt-goals=${opts.emitOptGoals}`);

  const run = spawnSync(vmExe, vmArgs, {
    input: compiled.bytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`r05-vm-exec-error (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  const { result, consoleOutput } = parseStdoutWithJsonResult(run.stdout.toString('utf8'));
  const consoleStderr = run.stderr ? run.stderr.toString('utf8') : '';
  if (typeof opts.profileTrace === 'string') {
    mkdirSync(path.dirname(path.resolve(opts.profileTrace)), { recursive: true });
    const tracePayload = result.trace ?? { traceEvents: [] };
    await writeFile(opts.profileTrace, JSON.stringify(tracePayload, null, 2), 'utf8');
  }
  return { compiled, result, consoleOutput, consoleStderr };
}

/**
 * Execute a precompiled `.tbc` bytecode artifact directly on the Zig R05 VM (`tsfg-vm.exe`).
 */
export async function runTbcOnR05ZigVm(tbcPath, opts = {}) {
  const bytes = await readFile(tbcPath);
  const inspected = inspectTbcBytecode(bytes);
  const entry = opts.entry ?? 'main';

  let fnIdx = -1;
  if (/^\d+$/.test(String(entry))) {
    fnIdx = Number(entry);
  } else {
    fnIdx = inspected.functions.findIndex((f) => f.name === entry && f.isExported);
    if (fnIdx < 0) {
      fnIdx = inspected.functions.findIndex((f) => f.name === entry);
    }
  }
  if (fnIdx < 0 || fnIdx >= inspected.functions.length) {
    throw new TypeError(`r05-driver-entry: exported function '${entry}' not found in '${tbcPath}'`);
  }

  const initFnIndices = [];
  for (let i = 0; i < inspected.functions.length; i++) {
    const f = inspected.functions[i];
    if (i === fnIdx) continue;
    if (f.name === '$moduleInit' || f.name.endsWith('::$moduleInit')) {
      const ops = f.instructions ?? [];
      const isEmptyStub =
        (ops.length === 2 && ops[0].op === 'fuel' && ops[1].op === 'ret') ||
        (ops.length === 3 && ops[0].op === 'fuel' && ops[1].op === 'const_undef' && ops[2].op === 'ret');
      if (!isEmptyStub) initFnIndices.push(i);
    }
  }

  const vmExe = await ensureR05VmBinary(opts.vm);
  const vmArgs = ['--run', String(fnIdx)];
  if (initFnIndices.length > 0) vmArgs.push('--init-fns', initFnIndices.join(','));
  if (opts.unfused) vmArgs.push('--unfused');
  if (opts.fuel !== undefined) vmArgs.push('--fuel', String(opts.fuel));
  if (opts.args && opts.args.length > 0) vmArgs.push('--args', opts.args.join(','));
  if (opts.breakpointPc !== undefined) vmArgs.push('--breakpoint-pc', String(opts.breakpointPc));
  if (opts.breakpointOffset !== undefined) vmArgs.push('--breakpoint-offset', String(opts.breakpointOffset));
  if (opts.debugStep) vmArgs.push('--debug-step');
  if (opts.profileTrace) vmArgs.push('--profile-trace');
  if (opts.emitOptGoals) vmArgs.push(`--emit-opt-goals=${opts.emitOptGoals}`);

  const run = spawnSync(vmExe, vmArgs, {
    input: bytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`r05-vm-exec-error (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  const { result, consoleOutput } = parseStdoutWithJsonResult(run.stdout.toString('utf8'));
  const consoleStderr = run.stderr ? run.stderr.toString('utf8') : '';
  if (typeof opts.profileTrace === 'string') {
    mkdirSync(path.dirname(path.resolve(opts.profileTrace)), { recursive: true });
    const tracePayload = result.trace ?? { traceEvents: [] };
    await writeFile(opts.profileTrace, JSON.stringify(tracePayload, null, 2), 'utf8');
  }
  return { inspected, result, consoleOutput, consoleStderr };
}
