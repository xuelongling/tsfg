// SPDX-License-Identifier: MIT
// Unified Production TypeScript -> Go Frontend (`--tsfg-hir-v1`) -> C++ MLIR Core IR
// (`--tsfg-unified-v1 --emit=bytecode`) -> Verified `TSFGR05B` v3 Bytecode -> Zig R05 VM Driver.
// Zero regex AST scraping and zero `ts-canonical-lower.mjs` on the production path.
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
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
 * so multi-module TypeScript projects compile cleanly through the Go TypeScript frontend.
 */
export function collectTsModuleGraphFromDisk(rootAbsPath, projectRoot = path.dirname(rootAbsPath)) {
  const normRoot = path.resolve(projectRoot);
  const visited = new Map(); // virtualPath -> { virtualPath, absPath, content }
  const importOrder = [];

  const toVirtual = (absPath) => {
    const rel = path.relative(normRoot, absPath).replaceAll('\\', '/');
    if (rel.startsWith('..') || path.isAbsolute(rel)) {
      throw new TypeError(`r05-module-escape: imported module '${absPath}' escapes project root '${normRoot}'`);
    }
    return `/src/${rel}`;
  };

  const resolveImport = (fromAbs, spec) => {
    if (/\.(?:m?js|cjs)$/i.test(spec)) {
      throw new TypeError(`r01-forbid-js-import: JS module import '${spec}' is forbidden in tsfg`);
    }
    if (!spec.startsWith('./') && !spec.startsWith('../')) return null;
    const base = path.resolve(path.dirname(fromAbs), spec);
    const candidates = spec.endsWith('.ts')
      ? [base]
      : [`${base}.ts`, path.join(base, 'index.ts')];
    for (const c of candidates) {
      if (existsSync(c)) return c;
    }
    throw new TypeError(`r05-module-not-found: cannot resolve import '${spec}' from '${fromAbs}'`);
  };

  const visit = (absPath) => {
    const resolved = path.resolve(absPath);
    const vpath = toVirtual(resolved);
    if (visited.has(vpath)) return;
    const content = readFileSync(resolved, 'utf8');
    visited.set(vpath, { virtualPath: vpath, absPath: resolved, content });

    const stripped = content.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
    const re = /\b(?:import|export)\s+(?:[^'"]*?\s+from\s+)?['"]([^'"]+)['"]/g;
    let m;
    while ((m = re.exec(stripped)) !== null) {
      const targetAbs = resolveImport(resolved, m[1]);
      if (targetAbs) visit(targetAbs);
    }
    importOrder.push(vpath);
  };

  visit(rootAbsPath);
  return {
    rootVirtualPath: toVirtual(path.resolve(rootAbsPath)),
    files: [...visited.values()],
    importOrder,
  };
}

let cachedVmSupportsV3 = null;

/**
 * Detect whether the active Zig R05 VM runtime supports `TSFGR05B` v3.
 * Returns true once M2's v3 VM is present; falls back to v2 only for pre-M2 v2-only binaries.
 */
export function detectR05VmSupportsV3() {
  if (process.env.TSFG_R05_BYTECODE_VERSION === '3') return true;
  if (process.env.TSFG_R05_BYTECODE_VERSION === '2') return false;
  if (cachedVmSupportsV3 !== null) return cachedVmSupportsV3;
  try {
    const bcZig = path.join(REPO_ROOT, 'runtime', 'r05-bytecode.zig');
    if (existsSync(bcZig)) {
      const txt = readFileSync(bcZig, 'utf8');
      cachedVmSupportsV3 = txt.includes('VERSION_V3');
      return cachedVmSupportsV3;
    }
  } catch {
    // ignore
  }
  cachedVmSupportsV3 = true;
  return true;
}

export async function ensureR05VmBinary(vmExePath = undefined, opts = {}) {
  const targetExe = resolveR05VmExe(vmExePath);
  if (existsSync(targetExe) && !opts.forceRebuild) return targetExe;
  const zigExe = resolveZigExe(opts.zig);
  await mkdir(path.dirname(targetExe), { recursive: true });
  const res = spawnSync(
    zigExe,
    [
      'build-exe',
      'r05-vm-cli.zig',
      '-target', 'x86_64-windows-msvc',
      '-mcpu', 'x86_64_v2',
      '-O', 'ReleaseSafe',
      '-fno-lto',
      `-femit-bin=${targetExe}`,
    ],
    {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: resolveZigCacheEnv(),
    },
  );
  if (res.status !== 0) {
    throw new Error(`r05-driver: failed to build tsfg-r05-vm.exe:\n${res.stderr.toString('utf8')}`);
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

/**
 * Lower one or more TypeScript files through the frozen official Go TypeScript 7.0.2 frontend
 * (`tsfg-frontend.exe --tsfg-hir-v1`) into canonical typed HIR JSON (`tsfg.hir.v1`).
 */
export function compileTsFilesToHir(files, opts = {}) {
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
    const content = f.content.charCodeAt(0) === 0xfeff ? f.content.slice(1) : f.content;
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
  const fe = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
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
    throw new Error(`r05-frontend-parse: invalid JSON from tsfg-frontend --tsfg-hir-v1 (${e.message}): ${fe.stderr.toString('utf8').trim()}`);
  }
  if (parsed.status !== 'ok' || !parsed.program) {
    const diags = parsed.diagnostics ?? [];
    const summary = diags.map((d) => `${d.code}: ${d.message}`).join('; ') || fe.stderr.toString('utf8').trim() || 'unknown frontend error';
    throw Object.assign(new TypeError(`r05-frontend-reject: ${summary}`), { diagnostics: diags });
  }
  return {
    hir: parsed.program,
    hirJson: Buffer.from(rawStdout, 'utf8'),
    rootFile,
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
  const { hir, hirJson, rootFile } = compileTsFilesToHir(files, opts);

  const wireVer = opts.bytecodeVersion ?? 3;
  const metaDir = resolveTempDir('tsfg-unified-meta');
  mkdirSync(metaDir, { recursive: true });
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
    bytes = runCoreIrUnified(hirJson, coreArgs, opts);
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
  };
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
    const rootVirtual = '/src/main.ts';
    return compileTsFilesToCoreAndR05(
      [{ path: rootVirtual, content: sourceText }, ...opts.additionalFiles],
      { ...opts, rootFile: rootVirtual },
    );
  }

  if (opts.resolveImports && filePath && existsSync(filePath)) {
    const graph = collectTsModuleGraphFromDisk(filePath, opts.projectRoot ?? path.dirname(filePath));
    return compileTsFilesToCoreAndR05(
      graph.files.map((f) => ({ path: f.virtualPath, content: f.content })),
      { ...opts, rootFile: graph.rootVirtualPath },
    );
  }

  return compileTsFilesToCoreAndR05(
    [{ path: '/src/main.ts', content: sourceText }],
    { ...opts, rootFile: '/src/main.ts' },
  );
}

/**
 * Compile a `.ts` file or source string and execute an exported function on the Zig R05 VM (`tsfg-r05-vm.exe`).
 */
export async function runTsOnR05ZigVm(input, opts = {}) {
  const isFile = Boolean(opts.isFile);
  const filePath = isFile ? input : (opts.filePath ?? '/src/main.ts');
  const sourceText = isFile ? await readFile(input, 'utf8') : input;
  const entry = opts.entry ?? 'main';

  const vmSupportsV3 = detectR05VmSupportsV3();
  const bytecodeVersion = opts.bytecodeVersion ?? (vmSupportsV3 ? 3 : 2);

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
  if (opts.args && opts.args.length > 0) vmArgs.push('--args', opts.args.join(','));
  if (opts.breakpointPc !== undefined) vmArgs.push('--breakpoint-pc', String(opts.breakpointPc));
  if (opts.breakpointOffset !== undefined) vmArgs.push('--breakpoint-offset', String(opts.breakpointOffset));
  if (opts.debugStep) vmArgs.push('--debug-step');
  if (opts.profileTrace) vmArgs.push('--profile-trace');

  const run = spawnSync(vmExe, vmArgs, {
    input: compiled.bytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`r05-vm-exec-error (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  const result = JSON.parse(run.stdout.toString('utf8').trim());
  if (typeof opts.profileTrace === 'string' && result.trace) {
    await writeFile(opts.profileTrace, JSON.stringify(result.trace, null, 2), 'utf8');
  }
  return { compiled, result };
}
