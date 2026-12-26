// SPDX-License-Identifier: MIT
// R09 Production Incremental Compiler Service (`tsfg-compiler-service`).
// Speaks versioned R04 `tsfg.compiler-service` envelopes, compiles a SINGLE Core IR /
// `tsfg` dialect source into BOTH verified R05 `TSFGR05B` bytecode (Phase 2) AND real
// Windows x64 LLD `.dll` + `.tpatch` (Phase 1 / Phase 3 — supporting both legacy `NativeI32Fn`
// and unified frozen `TsfgHotNativeFn` ABI), supports non-blocking background native DLL
// compilation for true 3-phase hot reload (`Old Native -> Bytecode -> Background New Native`),
// maintains an incremental IR digest cache, enforces Published Call Contract / signature /
// capture / static-schema compatibility before publishing, and guarantees clean `stop()`
// teardown with zero hanging child processes or timers.
import { createHash } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, sha256, WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import {
  emitCompilerServiceMessage,
  emitModuleReload,
  emitNativePatch,
  validateCompilerServiceMessage,
} from '../../compiler/protocols.mjs';
import { compileTsfgPatchDll } from '../../compiler/aot-backend.mjs';
import { buildTimingsMs } from '../../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveClangClExe,
  resolveLldLinkExe,
  resolveTempDir,
} from '../../compiler/tsfg-paths.mjs';
import { encodeDialectToR05Bytecode } from '../diff-platform/generator.mjs';

/**
 * Compile a pure C / LLVM IR function implementing the frozen 16-byte `TsfgVal` /
 * `TsfgHotNativeFn` C-ABI into a real Windows x64 DLL + sealed R04 `.tpatch`.
 */
export async function compileHotValPatchDll(spec, outDir, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const fastDevLink = Boolean(opts.fastDevLink || opts.fastDev || opts.fastLink);
  const tag = opts.tag ?? `hot_val_v${spec.codeVersion ?? 1}`;
  const codeVersion = spec.codeVersion ?? 1;
  const abiHash = spec.abiHash ?? sha256(Buffer.from('r09-hot-val-abi-v1'));
  const staticSchemaHash = spec.staticSchemaHash ?? sha256(Buffer.from('schema:v1'));
  const fnName = spec.name ?? 'hot_compute';
  const fnId = spec.functionId?.startsWith('sha256:')
    ? spec.functionId
    : sha256(Buffer.from(spec.functionId ?? `fn:${fnName}`));
  const bodyC = spec.bodyC ?? `
  int32_t a = (argc > 0 && args) ? (int32_t)(uint32_t)args[0].payload : 0;
  int32_t b = (argc > 1 && args) ? (int32_t)(uint32_t)args[1].payload : 0;
  out_val->tag = 3;
  out_val->flags = 0;
  out_val->aux = 0;
  out_val->payload = (uint64_t)(uint32_t)(a + b);
  return 0;`;

  await mkdir(outDir, { recursive: true });
  const cPath = path.join(outDir, `${tag}.c`);
  const objPath = path.join(outDir, `${tag}.obj`);
  const dllPath = path.join(outDir, `${tag}.dll`);
  const tpatchPath = path.join(outDir, `${tag}.tpatch`);

  const cSrc = `/* Auto-generated tsfg R09 TsfgHotNativeFn patch DLL */
typedef unsigned short uint16_t;
typedef int int32_t;
typedef unsigned int uint32_t;
typedef unsigned long long uint64_t;

typedef struct TsfgVal {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} TsfgVal;

__declspec(dllexport) const char tsfg_patch_abi_hash[] = "${abiHash}";
__declspec(dllexport) const uint64_t tsfg_patch_code_version = ${codeVersion}ULL;

__declspec(dllexport) int32_t ${fnName}(
    void* eng,
    void* env_obj,
    const TsfgVal* args,
    uint32_t argc,
    TsfgVal* out_val
) {
  (void)eng;
  (void)env_obj;
  if (!out_val) return 1;
${bodyC}
}
`;
  await writeFile(cPath, cSrc, 'utf8');

  const clangCl = resolveClangClExe(opts.clangCl);
  const lldLink = resolveLldLinkExe(opts.lldLink);
  const codegenStartNs = process.hrtime.bigint();
  const cc = spawnSync(
    clangCl,
    ['/c', fastDevLink ? '/Od' : '/O2', '/GS-', '-fno-stack-protector', '-march=x86-64-v2', '-mno-avx', cPath, `/Fo${objPath}`],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (cc.status !== 0) {
    throw new Error(`r09-hot-val clang-cl failed:\n${cc.stderr.toString('utf8')}\n${cc.stdout.toString('utf8')}`);
  }
  const codegenEndNs = process.hrtime.bigint();

  const linkStartNs = process.hrtime.bigint();
  const linkModeFlags = fastDevLink ? ['/DEBUG:NONE', '/INCREMENTAL:NO', '/OPT:NOREF', '/OPT:NOICF'] : [];
  const ld = spawnSync(
    lldLink,
    ['/DLL', '/NOENTRY', '/MACHINE:X64', ...linkModeFlags, `/OUT:${dllPath}`, objPath],
    { windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  );
  if (ld.status !== 0) {
    throw new Error(`r09-hot-val lld-link /DLL failed:\n${ld.stderr.toString('utf8')}\n${ld.stdout.toString('utf8')}`);
  }
  const linkEndNs = process.hrtime.bigint();

  const dllBytes = await readFile(dllPath);
  const dllSha = `sha256:${createHash('sha256').update(dllBytes).digest('hex')}`;

  const patch = emitNativePatch({
    abiHash,
    artifact: { byteSize: dllBytes.length, format: 'coff-dll', sha256: dllSha },
    codeVersion,
    epoch: opts.epoch ?? codeVersion,
    functions: [
      {
        abiCallConv: 'win64_c',
        captureLayoutHash: spec.captureLayoutHash ?? sha256(Buffer.from('cap:empty')),
        effectHash: spec.effectHash ?? sha256(Buffer.from('eff:pure')),
        entrySymbol: fnName,
        functionId: fnId,
        signatureHash: spec.signatureHash ?? sha256(Buffer.from(`sig:${fnName}`)),
        stackMap: spec.stackMap ?? [],
        tierAdapter: 'direct_c_abi',
      },
    ],
    moduleId: spec.moduleId ?? sha256(Buffer.from(`/src/${tag}.ts`)),
    patchId: sha256(Buffer.from(`hot_val_patch:${tag}:v${codeVersion}`)),
    staticSchemaHash,
  });
  await writeFile(tpatchPath, patch.bytes);

  const stageTimingsNs = {
    mlirLlvmCodegenNs: codegenEndNs - codegenStartNs,
    lldLinkNs: linkEndNs - linkStartNs,
    totalNs: process.hrtime.bigint() - totalStartNs,
  };
  return {
    dllPath,
    tpatchPath,
    dllSha,
    dllBytes,
    patch,
    fastDevLink,
    linkModeFlags,
    stageTimingsNs,
    timingsMs: buildTimingsMs(stageTimingsNs),
  };
}

export class R09CompilerService {
  constructor(opts = {}) {
    this.workRoot = opts.workRoot ?? resolveTempDir('r09-service');
    this.abiHash = opts.abiHash ?? sha256(Buffer.from('r09-service-abi-v1'));
    this.fastDevLink = Boolean(opts.fastDevLink ?? opts.fastLink);
    this.publishedContracts = new Map(); // functionId -> { signatureHash, effectHash, captureLayoutHash, staticSchemaHash, codeVersion }
    this.irCache = new Map(); // irDigest -> compiled artifact entry
    this.crashed = false;
    this.stopped = false;
    this.requestCount = 0;
    this.cacheHits = 0;
    this.activeChildren = new Set();
    this.activeTimers = new Set();
  }

  /** Register a baseline Published Call Contract for a hot-reloadable function. */
  registerContract(functionId, contract) {
    this.publishedContracts.set(functionId, {
      signatureHash: contract.signatureHash,
      effectHash: contract.effectHash,
      captureLayoutHash: contract.captureLayoutHash,
      staticSchemaHash: contract.staticSchemaHash,
      codeVersion: contract.codeVersion ?? 0,
    });
  }

  /** Simulate a compiler-service crash (runtime retains previous working version!). */
  simulateCrash(flag = true) {
    this.crashed = flag;
  }

  /**
   * Compile a TypeScript native AOT patch DLL/SO asynchronously in an isolated child process
   * so the live runtime event loop stays 100% responsive during Phase 1 Bytecode execution.
   * Cleanly aborted on `stop()` or `signal` with zero orphan child processes or timers.
   */
  compileTsNativeBackground(opts) {
    if (this.stopped) {
      return Promise.reject(new Error('r09-service: compiler service is stopped'));
    }
    if (opts?.signal?.aborted) {
      return Promise.reject(new Error('r09-service: background native compilation aborted'));
    }
    const aotDriverUrl = pathToFileURL(path.join(REPO_ROOT, 'compiler', 'tsfg-aot-driver.mjs')).href;
    const workerScript = `
import { readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { compileTsToLinuxAot, compileTsToWindowsAot } from ${JSON.stringify(aotDriverUrl)};

let raw = '';
for await (const chunk of process.stdin) raw += chunk;
const cfg = JSON.parse(raw);
const isLinux = cfg.targetTriple === 'linux-x86_64-gnu';
const fastDevLink = Boolean(cfg.fastDevLink);
const commonOpts = {
  filePath: cfg.filePath,
  entries: cfg.entries,
  profile: fastDevLink ? 'debug' : 'release',
  fastDevLink,
  ...(Array.isArray(cfg.emitOnlyFnIds) && cfg.emitOnlyFnIds.length > 0 ? { emitOnlyFnIds: cfg.emitOnlyFnIds } : {}),
  outDir: cfg.outDir,
  tag: cfg.tag,
  abiHash: cfg.abiHash,
  staticSchemaHash: cfg.staticSchemaHash,
};
const art = isLinux
  ? await compileTsToLinuxAot(cfg.sourceText, { ...commonOpts, mode: 'hot-so' })
  : await compileTsToWindowsAot(cfg.sourceText, { ...commonOpts, mode: 'hot-dll', emitPdb: false });
const libPath = art.outPath ?? art.dllPath;
const libBytes = await readFile(libPath);
const libSha = 'sha256:' + createHash('sha256').update(libBytes).digest('hex');
process.stdout.write(JSON.stringify({
  ok: true,
  libPath,
  libSha,
  mode: art.mode,
  fastDevLink: Boolean(art.fastDevLink),
  linkModeFlags: art.linkModeFlags ?? [],
  emittedFnIndices: art.aotMeta?.emittedFnIndices ?? null,
  timingsMs: art.timingsMs ?? null,
}) + '\\n');
`;

    return new Promise((resolve, reject) => {
      const child = spawn(process.execPath, ['--input-type=module', '-e', workerScript], {
        cwd: REPO_ROOT,
        windowsHide: true,
        stdio: ['pipe', 'pipe', 'pipe'],
        env: process.env,
      });
      this.activeChildren.add(child);

      let stdout = '';
      let stderr = '';
      let settled = false;

      const finish = (err, val) => {
        if (settled) return;
        settled = true;
        this.activeChildren.delete(child);
        if (opts.signal && onAbort) {
          opts.signal.removeEventListener('abort', onAbort);
        }
        if (err) reject(err);
        else resolve(val);
      };

      const onAbort = () => {
        try {
          child.kill();
        } catch {}
        finish(new Error('r09-service: background native compilation aborted'));
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          onAbort();
          return;
        }
        opts.signal.addEventListener('abort', onAbort, { once: true });
      }

      child.stdout.setEncoding('utf8');
      child.stderr.setEncoding('utf8');
      child.stdout.on('data', (d) => { stdout += d; });
      child.stderr.on('data', (d) => { stderr += d; });
      child.on('error', (err) => finish(err));
      child.on('exit', (code, signal) => {
        if (settled) return;
        if (code !== 0) {
          finish(new Error(`r09-service: background native compile failed (code=${code}, signal=${signal}): ${stderr.trim() || stdout.trim()}`));
          return;
        }
        try {
          const lines = stdout.trim().split('\n').filter(Boolean);
          const last = JSON.parse(lines[lines.length - 1]);
          finish(null, last);
        } catch (err) {
          finish(new Error(`r09-service: invalid background native compile output: ${stdout.trim()}`));
        }
      });

      const fastDevLink = opts.fastDevLink !== undefined
        ? Boolean(opts.fastDevLink)
        : (opts.fastLink !== undefined ? Boolean(opts.fastLink) : this.fastDevLink);
      child.stdin.end(JSON.stringify({
        sourceText: opts.sourceText,
        filePath: opts.filePath,
        entries: opts.entries,
        outDir: opts.outDir,
        tag: opts.tag,
        abiHash: opts.abiHash,
        staticSchemaHash: opts.staticSchemaHash,
        targetTriple: opts.targetTriple,
        fastDevLink,
        emitOnlyFnIds: Array.isArray(opts.emitOnlyFnIds) ? opts.emitOnlyFnIds : [],
      }));
    });
  }

  /** Cleanly terminate all active background compiler processes and timers (zero hanging handles). */
  async stop() {
    this.stopped = true;
    for (const t of this.activeTimers) {
      clearTimeout(t);
    }
    this.activeTimers.clear();

    const waitExits = [];
    for (const child of [...this.activeChildren]) {
      waitExits.push(new Promise((resolve) => {
        let done = false;
        const finish = () => {
          if (done) return;
          done = true;
          clearTimeout(killTimer);
          resolve();
        };
        child.once('exit', finish);
        child.once('close', finish);
        const killTimer = setTimeout(finish, 1500);
        if (typeof killTimer.unref === 'function') killTimer.unref();
        try {
          child.kill();
        } catch {
          finish();
        }
      }));
    }
    await Promise.all(waitExits);
    this.activeChildren.clear();
  }

  /** Process an R04 `tsfg.compiler-service` request envelope and return a sealed response envelope. */
  async handleRequest(reqBytes, extra = {}) {
    const reqStartNs = process.hrtime.bigint();
    this.requestCount += 1;
    const { payload: req } = validateCompilerServiceMessage(reqBytes);
    if (req.direction !== 'request') {
      throw new TypeError('r09-service: expected direction=request');
    }

    if (this.crashed || this.stopped) {
      return {
        envelope: emitCompilerServiceMessage({
          direction: 'response',
          operation: req.operation,
          requestId: req.requestId,
          epoch: req.epoch,
          status: 'error',
          diagnosticCode: this.stopped ? 'r09-service-stopped' : 'r09-service-crashed',
        }),
        artifacts: null,
        timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
      };
    }

    if (req.operation === 'health') {
      return {
        envelope: emitCompilerServiceMessage({
          direction: 'response',
          operation: 'health',
          requestId: req.requestId,
          epoch: req.epoch,
          status: 'ok',
          artifactDigest: sha256(Buffer.from(`healthy:${this.requestCount}:${this.cacheHits}`)),
        }),
        artifacts: { cacheHits: this.cacheHits, requestCount: this.requestCount },
        timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
      };
    }

    if (req.operation === 'inspect_abi') {
      return {
        envelope: emitCompilerServiceMessage({
          direction: 'response',
          operation: 'inspect_abi',
          requestId: req.requestId,
          epoch: req.epoch,
          status: 'ok',
          artifactDigest: this.abiHash,
        }),
        artifacts: { target: WINDOWS_X64_TARGET, abiHash: this.abiHash },
        timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
      };
    }

    if (req.operation === 'compile_patch') {
      return this.#compilePatch(req, extra, reqStartNs);
    }

    if (req.operation === 'compile_module_reload') {
      return this.#compileModuleReload(req, extra, reqStartNs);
    }

    throw new TypeError(`r09-service: unsupported operation ${req.operation}`);
  }

  async #compilePatch(req, extra, reqStartNs = process.hrtime.bigint()) {
    const {
      functionId,
      contract,
      program,
      codeVersion,
      phase = 'both',
      patchName = `patch_v${codeVersion}`,
      nativeAbi = 'legacy_i32',
    } = extra;
    const fastDevLink = extra.fastDevLink !== undefined
      ? Boolean(extra.fastDevLink)
      : (extra.fastLink !== undefined ? Boolean(extra.fastLink) : this.fastDevLink);
    const baseline = this.publishedContracts.get(functionId);

    // Enforce Published Call Contract, signature, capture layout, and static schema invariants
    if (baseline) {
      const reject = (code) => ({
        envelope: emitCompilerServiceMessage({
          direction: 'response',
          operation: 'compile_patch',
          requestId: req.requestId,
          epoch: req.epoch,
          status: 'rejected',
          diagnosticCode: code,
        }),
        artifacts: null,
        timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
      });

      if (codeVersion <= baseline.codeVersion) {
        return reject('r09-stale-version');
      }
      if (contract.staticSchemaHash !== baseline.staticSchemaHash) {
        return reject('r09-data-migration-forbidden');
      }
      if (contract.signatureHash !== baseline.signatureHash) {
        return reject('r09-signature-mismatch');
      }
      if (contract.effectHash !== baseline.effectHash) {
        return reject('r09-published-effect-mismatch');
      }
      if (contract.captureLayoutHash !== baseline.captureLayoutHash) {
        return reject('r09-capture-layout-mismatch');
      }
    }

    // Incremental cache lookup keyed by canonical program + contract + codeVersion + phase + nativeAbi (+ fastDevLink when enabled)
    const cacheKeyObj = fastDevLink
      ? { program, contract, codeVersion, phase, nativeAbi, fastDevLink: true }
      : { program, contract, codeVersion, phase, nativeAbi };
    const irDigest = sha256(Buffer.from(canonical(cacheKeyObj)));
    if (this.irCache.has(irDigest)) {
      this.cacheHits += 1;
      const cached = this.irCache.get(irDigest);
      return {
        envelope: emitCompilerServiceMessage({
          direction: 'response',
          operation: 'compile_patch',
          requestId: req.requestId,
          epoch: req.epoch,
          status: 'ok',
          artifactDigest: cached.artifactDigest,
        }),
        artifacts: { ...cached, cacheHit: true },
        timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
      };
    }

    const hirStartNs = process.hrtime.bigint();
    const outDir = path.join(this.workRoot, patchName);
    await mkdir(outDir, { recursive: true });

    let bytecodePath = null;
    let bytecodeFnHex = null;
    let dllPath = null;
    let tpatchPath = null;
    let artifactDigest = irDigest;
    let bytecodeEmitNs = 0n;
    let mlirLlvmCodegenNs = 0n;
    let lldLinkNs = 0n;
    let linkModeFlags = [];

    const canonicalFnId = functionId.startsWith('sha256:') ? functionId : sha256(Buffer.from(functionId));
    const mod = {
      dialect: 'tsfg',
      version: 1,
      target: WINDOWS_X64_TARGET,
      moduleId: sha256(Buffer.from(patchName)),
      abiHash: this.abiHash,
      staticSchemaHash: contract.staticSchemaHash,
      functions: [
        {
          functionId: canonicalFnId,
          name: program.name,
          returnType: program.returnType,
          params: [
            { name: 'a', type: program.returnType },
            { name: 'b', type: program.returnType },
          ],
          ops: program.ops,
          signatureHash: contract.signatureHash,
          effectHash: contract.effectHash,
          captureLayoutHash: contract.captureLayoutHash,
          staticSchemaHash: contract.staticSchemaHash,
        },
      ],
    };
    const hirEndNs = process.hrtime.bigint();

    // Emit verified R05 bytecode (Phase 2) from the SAME Core IR program
    if (phase === 'bytecode' || phase === 'both') {
      const bcStartNs = process.hrtime.bigint();
      const bcOps = program.ops[0]?.op === 'tsfg.fuel' ? program.ops : [{ op: 'tsfg.fuel' }, ...program.ops];
      const bcMod = { ...mod, functions: [{ ...mod.functions[0], ops: bcOps }] };
      const bcBytes = encodeDialectToR05Bytecode(bcMod);
      bytecodePath = path.join(outDir, `${patchName}.tbc`);
      await writeFile(bytecodePath, bcBytes);
      bytecodeFnHex = createHash('sha256').update(mod.functions[0].functionId).digest('hex');
      artifactDigest = sha256(bcBytes);
      bytecodeEmitNs = process.hrtime.bigint() - bcStartNs;
    }

    // Emit REAL Windows x64 LLD `.dll` + R04 `.tpatch` (Phase 1 / Phase 3)
    if (phase === 'native' || phase === 'both') {
      if (nativeAbi === 'hot_val') {
        const compiled = await compileHotValPatchDll(
          {
            name: program.name,
            functionId: canonicalFnId,
            abiHash: this.abiHash,
            signatureHash: contract.signatureHash,
            effectHash: contract.effectHash,
            captureLayoutHash: contract.captureLayoutHash,
            staticSchemaHash: contract.staticSchemaHash,
            codeVersion,
            bodyC: program.bodyC,
            stackMap: program.stackMap ?? [],
          },
          outDir,
          { tag: patchName, epoch: req.epoch, fastDevLink },
        );
        dllPath = compiled.dllPath;
        tpatchPath = compiled.tpatchPath;
        artifactDigest = compiled.dllSha;
        linkModeFlags = compiled.linkModeFlags ?? [];
        mlirLlvmCodegenNs = compiled.stageTimingsNs?.mlirLlvmCodegenNs ?? 0n;
        lldLinkNs = compiled.stageTimingsNs?.lldLinkNs ?? 0n;
      } else {
        const compiled = await compileTsfgPatchDll(mod, outDir, {
          tag: patchName,
          optLevel: fastDevLink ? 'O0' : 'O2',
          fastDevLink,
          codeVersion,
        });
        dllPath = 'dllPath' in compiled ? compiled.dllPath : compiled.wasmPath;
        tpatchPath = compiled.tpatchPath;
        artifactDigest = 'dllSha' in compiled ? compiled.dllSha : compiled.wasmSha256;
        linkModeFlags = 'linkModeFlags' in compiled ? (compiled.linkModeFlags ?? []) : [];
        mlirLlvmCodegenNs = compiled.stageTimingsNs?.mlirLlvmCodegenNs ?? 0n;
        lldLinkNs = compiled.stageTimingsNs?.lldLinkNs ?? 0n;
      }
    }

    if (baseline) {
      baseline.codeVersion = codeVersion;
    } else {
      this.registerContract(functionId, { ...contract, codeVersion });
    }

    const artifacts = {
      bytecodePath,
      bytecodeFnHex,
      dllPath,
      tpatchPath,
      artifactDigest,
      codeVersion,
      fastDevLink,
      linkModeFlags,
      cacheHit: false,
    };
    this.irCache.set(irDigest, artifacts);

    const timingsMs = buildTimingsMs({
      frontendSnapshotNs: hirStartNs - reqStartNs,
      hirCoreIrNs: hirEndNs - hirStartNs,
      bytecodeEmitNs,
      mlirLlvmCodegenNs,
      lldLinkNs,
      totalNs: process.hrtime.bigint() - reqStartNs,
    });
    return {
      envelope: emitCompilerServiceMessage({
        direction: 'response',
        operation: 'compile_patch',
        requestId: req.requestId,
        epoch: req.epoch,
        status: 'ok',
        artifactDigest,
      }),
      artifacts,
      timingsMs,
    };
  }

  async #compileModuleReload(req, extra, reqStartNs = process.hrtime.bigint()) {
    const previousSchemaHash = extra.previousSchemaHash ?? extra.oldSchemaHash;
    const nextSchemaHash = extra.nextSchemaHash ?? extra.newSchemaHash;
    const hookFnId = extra.migrationHookFunctionId ?? (
      typeof extra.migrationHook === 'string' && /^sha256:[0-9a-f]{64}$/.test(extra.migrationHook)
        ? extra.migrationHook
        : sha256(Buffer.from(`migration-hook:${extra.migrationHook ?? 'default'}`))
    );
    const tx = emitModuleReload({
      abiHash: extra.abiHash ?? this.abiHash,
      affectedGlobals: extra.affectedGlobals ?? extra.affectedFunctions ?? [],
      fromEpoch: extra.fromEpoch,
      migrationHookFunctionId: hookFnId,
      migrationMode: extra.migrationMode ?? 'explicit_transform',
      moduleId: extra.moduleId,
      nextSchemaHash,
      patchDigest: extra.patchDigest ?? sha256(Buffer.from(`reload-patch:${extra.moduleId}:${extra.toEpoch}`)),
      phase: extra.phase ?? 'stage',
      previousSchemaHash,
      toEpoch: extra.toEpoch,
      transactionId: extra.transactionId ?? sha256(Buffer.from(`tx:${extra.moduleId}:${extra.fromEpoch}->${extra.toEpoch}`)),
    });

    // Update registered contracts to new static schema hash upon committed reload planning
    if (extra.applyToContracts) {
      for (const c of this.publishedContracts.values()) {
        c.staticSchemaHash = nextSchemaHash;
      }
    }

    return {
      envelope: emitCompilerServiceMessage({
        direction: 'response',
        operation: 'compile_module_reload',
        requestId: req.requestId,
        epoch: req.epoch,
        status: 'ok',
        artifactDigest: sha256(tx.bytes),
      }),
      artifacts: { reloadEnvelope: tx },
      timingsMs: buildTimingsMs({ totalNs: process.hrtime.bigint() - reqStartNs }),
    };
  }
}
