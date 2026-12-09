// SPDX-License-Identifier: MIT
// Live Persistent TypeScript Function-Level Hot-Reload Session (`tsfg-runtime --serve`).
import { createHash } from 'node:crypto';
import { spawn } from 'node:child_process';
import { existsSync, watch } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { compileTsSourceToR05Bytecode } from '../../compiler/ts-driver.mjs';
import { compileTsToLinuxAot, compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  resolveFrontendExe,
  resolveRuntimeExe,
  resolveTempDir,
} from '../../compiler/tsfg-paths.mjs';
import { R09CompilerService } from './compiler-service.mjs';
import {
  canonicalHostTriple,
  classifyHotReloadForbiddenEffect,
  diffTsFunctions,
  evaluateHotReloadPolicyViolations,
  extractTsModuleContracts,
  mapCompiledModuleToHir,
} from './hir-contract-diff.mjs';
import { normalizeEffectPolicies } from '../project/manifest.mjs';
import { executeModuleReloadTx } from './module-reload-tx.mjs';
import {
  applyTmetaTweakRpc,
  closeTweakWatcher,
  loadEcsTmetaRpc,
  sendEcsJsonRpc,
  watchTweakFileOnSession,
} from './tmeta-tweak-client.mjs';

/**
 * Live persistent TypeScript function-level hot-reload session backed by `tsfg-runtime --serve`
 * (routing ALL functions through `eng.hot.cells`), official `tsfg-frontend.exe --tsfg-hir-v1`,
 * background native compilation (`R09CompilerService`), and transactional `ModuleReloadTx`.
 */
export class TsLiveHotReloadSession {
  constructor(opts = {}) {
    this.workDir = opts.workDir ?? path.join(resolveTempDir('r09-ts-live'), `sess_${Date.now()}_${Math.floor(Math.random() * 1e6)}`);
    this.runtimeExe = resolveRuntimeExe(opts.runtimeExe);
    this.frontendExe = resolveFrontendExe(opts.frontendExe ?? opts.frontend);
    this.filePath = opts.filePath ?? '/src/main.ts';
    this.tmetaPath = opts.tmetaPath ? path.resolve(opts.tmetaPath) : null;
    this.targetTriple = opts.targetTriple ?? canonicalHostTriple();
    this.fastDevLink = Boolean(opts.fastDevLink ?? opts.fastLink);
    this.compilerService = opts.compilerService ?? new R09CompilerService({
      workRoot: path.join(this.workDir, 'svc'),
      fastDevLink: this.fastDevLink,
    });
    this._ownsCompilerService = !opts.compilerService;
    this.effectPolicies = normalizeEffectPolicies(opts.effectPolicies);

    this.proc = null;
    this.currentSource = '';
    this.currentHir = null;
    this.currentSigs = new Map();
    this.currentById = new Map();
    this.currentStaticSchemaHash = '';
    this.staticEpoch = 1;
    this.abiHash = '';
    this.codeVersions = new Map();
    this.activeTiers = new Map();
    this.fnIdxByHirId = new Map();
    this.hirIdByName = new Map();
    this.globalSlotsByName = new Map();
    /** @type {Map<string, { hirId: string, name: string, sigHash: string, effectHash: string, effectKey: string, effectSet: Set<string>, markers?: string[], captureLayoutHash: string }>} */
    this.publishedContracts = new Map();
    this.exportNames = [];
    this.patchSeq = 0;
    this._rpcSeq = 0;
    this.watcher = null;
    this._watchTimer = null;
    this._tweakWatcher = null;
    this._tweakWatchTimer = null;
    this._activeTimers = new Set();
    this._bgAbortControllers = new Set();
    this._bgPromises = new Set();
    this._editGeneration = 0;
    this._stopped = false;
    this._stdoutBuf = '';
    this._pending = [];
  }

  _hirIdFor(nameOrId) {
    if (this.fnIdxByHirId.has(nameOrId)) return nameOrId;
    return this.hirIdByName.get(nameOrId) ?? null;
  }

  _bindModuleState(hirMod, mapping) {
    this.currentHir = hirMod;
    this.currentSigs = hirMod.functions;
    this.currentById = hirMod.functionsById;
    this.currentStaticSchemaHash = hirMod.staticSchemaHash;
    this.fnIdxByHirId = mapping.fnIdxByHirId;
    this.globalSlotsByName = mapping.globalSlotsByName;
    this.hirIdByName.clear();
    this.codeVersions.clear();
    this.activeTiers.clear();
    this.publishedContracts.clear();

    for (const m of mapping.manifest) {
      if (!m.hirId) continue;
      const entry = hirMod.functionsById.get(m.hirId);
      if (!entry) continue;
      this.hirIdByName.set(entry.friendlyKey, m.hirId);
      if (entry.kind === 'function') this.hirIdByName.set(entry.name, m.hirId);
      this.codeVersions.set(m.hirId, 1);
      this.activeTiers.set(m.hirId, 'base_bytecode');
      this.publishedContracts.set(m.hirId, {
        hirId: m.hirId,
        name: entry.friendlyKey,
        sigHash: entry.sigHash,
        effectHash: entry.effectHash,
        effectKey: entry.effectKey,
        effectSet: new Set(entry.effects ?? []),
        markers: [...(entry.markers ?? [])],
        captureLayoutHash: entry.captureLayoutHash,
      });
    }
    this.exportNames = [...hirMod.functionsById.values()]
      .filter((f) => f.isExported && f.kind === 'function')
      .map((f) => f.name);
  }

  /**
   * Compile initial TypeScript source and launch persistent `tsfg-runtime --serve`.
   */
  async start(initialSource) {
    if (!existsSync(this.runtimeExe)) {
      throw new Error(`ts-live-hot-reload: tsfg-runtime executable not found at ${this.runtimeExe}`);
    }
    this._stopped = false;
    await mkdir(this.workDir, { recursive: true });
    this.currentSource = initialSource;

    const hirMod = extractTsModuleContracts(initialSource, this.filePath, {
      frontend: this.frontendExe,
      targetTriple: this.targetTriple,
    });
    const exportedNames = [...hirMod.functionsById.values()]
      .filter((f) => f.isExported && f.kind === 'function')
      .map((f) => f.name);
    if (exportedNames.length === 0) {
      throw new Error('ts-live-hot-reload: source must export at least one function');
    }

    const compiled = compileTsSourceToR05Bytecode(initialSource, {
      filePath: this.filePath,
      entries: exportedNames,
      staticSchemaHash: hirMod.staticSchemaHash,
      frontend: this.frontendExe,
    });
    this.lastStartTimingsMs = compiled.timingsMs ?? null;
    this.abiHash = compiled.abiHash ? `sha256:${Buffer.from(compiled.abiHash).toString('hex')}` : '';
    const mapping = mapCompiledModuleToHir(compiled, hirMod);
    this._bindModuleState(hirMod, mapping);

    const baseBcPath = path.join(this.workDir, 'base.tbc');
    await writeFile(baseBcPath, compiled.bytes);
    const manifestPath = path.join(this.workDir, 'functions_manifest.json');
    await writeFile(manifestPath, JSON.stringify(mapping.manifest), 'utf8');

    const cliArgs = [
      '--serve',
      baseBcPath,
      '--static-schema',
      hirMod.staticSchemaHash,
      '--functions-manifest',
      manifestPath,
    ];
    if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
      cliArgs.push('--init-fns', compiled.initFnIndices.join(','));
    }
    if (this.tmetaPath) {
      cliArgs.push('--tmeta', this.tmetaPath);
    }

    this.proc = spawn(this.runtimeExe, cliArgs, {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    this.proc.stdout.setEncoding('utf8');
    this.proc.stdout.on('data', (chunk) => {
      this._stdoutBuf += chunk;
      let nl;
      while ((nl = this._stdoutBuf.indexOf('\n')) !== -1) {
        const line = this._stdoutBuf.slice(0, nl).trim();
        this._stdoutBuf = this._stdoutBuf.slice(nl + 1);
        if (!line) continue;
        const waiter = this._pending.shift();
        if (waiter) {
          try {
            waiter.resolve(JSON.parse(line));
          } catch {
            waiter.reject(new Error(`ts-live-hot-reload: invalid JSON from runtime: ${line}`));
          }
        }
      }
    });
    this.proc.on('exit', (code) => {
      while (this._pending.length > 0) {
        this._pending.shift().reject(new Error(`ts-live-hot-reload: runtime exited (${code})`));
      }
    });

    const ready = await this._nextLine();
    if (ready.status !== 'ready') {
      throw new Error(`ts-live-hot-reload: unexpected handshake: ${JSON.stringify(ready)}`);
    }
    this.staticEpoch = ready.staticEpoch ?? 1;
    return ready;
  }

  _nextLine() {
    return new Promise((resolve, reject) => {
      this._pending.push({ resolve, reject });
    });
  }

  async _send(obj) {
    if (!this.proc || !this.proc.stdin.writable) {
      throw new Error('ts-live-hot-reload: runtime session is not active');
    }
    const p = this._nextLine();
    this.proc.stdin.write(JSON.stringify(obj) + '\n');
    return p;
  }

  /** Invoke a function on the persistent VM state (with optional debug hook parameters). */
  async call(fnName, args = [], opts = {}) {
    const req = { op: 'call', fn: fnName, args: args.map(String) };
    if (opts.fuel !== undefined) req.fuel = opts.fuel;
    if (opts.breakpointPc !== undefined) req.breakpointPc = opts.breakpointPc;
    if (opts.breakpointOffset !== undefined) req.breakpointOffset = opts.breakpointOffset;
    if (opts.debugStep !== undefined) req.debugStep = Boolean(opts.debugStep);
    return this._send(req);
  }

  /** Query live runtime hot-reload status & per-cell versions/tiers/epoch. */
  async status() {
    return this._send({ op: 'status' });
  }

  /** Trigger explicit epoch reclamation on the running runtime. */
  async reclaim() {
    return this._send({ op: 'reclaim' });
  }

  /** Load `.tmeta` component schemas (full or stripped) into the live runtime's `DynamicEcsWorld`. */
  async loadEcsTmeta(tmetaOrPath) {
    return loadEcsTmetaRpc(this, tmetaOrPath);
  }

  /** Register dynamic `@component` schemas directly on the live `--serve` `DynamicEcsWorld`. */
  async registerEcsComponents(components) {
    return sendEcsJsonRpc(this, 'ecs_register_components', { components });
  }

  /** Spawn entities into the live `--serve` `DynamicEcsWorld`. */
  async spawnEcsEntities(spec) {
    return sendEcsJsonRpc(this, 'ecs_spawn', spec);
  }

  /** Despawn an entity handle in the live `--serve` `DynamicEcsWorld`. */
  async despawnEcsEntity(entity) {
    return sendEcsJsonRpc(this, 'ecs_despawn', { entity });
  }

  /** Acquire/release a column borrow lock on the live `--serve` `DynamicEcsWorld` (for conflict verification). */
  async lockEcsColumn(spec) {
    return sendEcsJsonRpc(this, 'ecs_lock_column', spec);
  }

  async unlockEcsColumns() {
    return sendEcsJsonRpc(this, 'ecs_unlock_column', {});
  }

  /** Execute SIMD batch VM or vectorized AOT DLL ECS systems on the live `--serve` `DynamicEcsWorld`. */
  async stepEcsSystems(spec) {
    return sendEcsJsonRpc(this, 'ecs_step', spec);
  }

  /** Inspect live SoA + packed AoS entity bytes and verify bit-exact dual-layer sync. */
  async inspectEcsEntities(spec = {}) {
    return sendEcsJsonRpc(this, 'ecs_inspect', spec);
  }

  /** Apply an atomic `.tmeta`-validated dual-layer component tweak packet via `--serve` JSON-RPC `tweak_components`. */
  async applyTmetaTweak(tweakPacket) {
    return applyTmetaTweakRpc(this, tweakPacket);
  }

  /** Watch a live JSON tweak parameter file (`--tweak-file <params.json>`) and atomically apply changes. */
  watchTweakFile(tweakFilePath, opts = {}) {
    return watchTweakFileOnSession(this, tweakFilePath, opts);
  }

  _reachesHirTargets(startHirId, targetHirIds, byIdMaps) {
    if (targetHirIds.size === 0) return false;
    const visited = new Set([startHirId]);
    const stack = [];
    const enqueue = (id) => {
      for (const map of byIdMaps) {
        const meta = map?.get(id);
        if (!meta?.directCalls) continue;
        for (const calleeId of meta.directCalls) {
          if (!visited.has(calleeId)) stack.push(calleeId);
        }
      }
    };
    enqueue(startHirId);
    while (stack.length > 0) {
      const cur = stack.pop();
      if (visited.has(cur)) continue;
      visited.add(cur);
      if (targetHirIds.has(cur)) return true;
      enqueue(cur);
    }
    return false;
  }

  _cancelBackgroundCompiles() {
    this._editGeneration += 1;
    for (const ac of [...this._bgAbortControllers]) {
      try {
        ac.abort();
      } catch {}
    }
    this._bgAbortControllers.clear();
  }

  /** Roll back one function (exported, helper, class method, or closure) to its previous live target. */
  async rollback(fnNameOrId, opts = {}) {
    if (!opts._skipBgCancel) {
      this._cancelBackgroundCompiles();
    }
    const hirId = this._hirIdFor(fnNameOrId);
    const req = hirId && this.fnIdxByHirId.has(hirId)
      ? { op: 'rollback', hirId, fnIdx: this.fnIdxByHirId.get(hirId) }
      : { op: 'rollback', fn: fnNameOrId };
    const res = await this._send(req);
    if (res.ok && typeof res.codeVersion === 'number' && hirId) {
      this.codeVersions.set(hirId, res.codeVersion);
      if (res.tier) this.activeTiers.set(hirId, res.tier);

      if (!opts._skipNativeCallerSync) {
        const rolledTarget = new Set([hirId]);
        const staleNativeCallers = this.exportNames
          .map((n) => this._hirIdFor(n))
          .filter((id) =>
            id &&
            id !== hirId &&
            this.activeTiers.get(id) === 'patch_native' &&
            this._reachesHirTargets(id, rolledTarget, [this.currentById]),
          );
        if (staleNativeCallers.length > 0) {
          this.patchSeq += 1;
          const syncBcPath = path.join(this.workDir, `rollback_sync_v${this.patchSeq}.tbc`);
          const compiled = compileTsSourceToR05Bytecode(this.currentSource, {
            filePath: this.filePath,
            entries: this.exportNames,
            abiHash: this.abiHash,
            staticSchemaHash: this.currentStaticSchemaHash,
            frontend: this.frontendExe,
          });
          const mapping = mapCompiledModuleToHir(compiled, this.currentHir);
          await writeFile(syncBcPath, compiled.bytes);
          for (const callerId of staleNativeCallers) {
            const pub = this.publishedContracts.get(callerId);
            const patchFnIdx = mapping.fnIdxByHirId.get(callerId);
            const fnIdx = this.fnIdxByHirId.get(callerId);
            if (patchFnIdx === undefined || fnIdx === undefined) continue;
            const nextVer = (this.codeVersions.get(callerId) ?? 1) + 1;
            const demote = await this._send({
              op: 'patch_bytecode',
              hirId: callerId,
              fnIdx,
              bcPath: syncBcPath,
              patchFnIdx,
              sigHash: pub?.sigHash ?? '',
              effectHash: pub?.effectHash ?? '',
              captureLayoutHash: pub?.captureLayoutHash ?? '',
              staticSchemaHash: this.currentStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (demote.ok) {
              this.codeVersions.set(callerId, demote.codeVersion);
              this.activeTiers.set(callerId, demote.tier);
            }
          }
        }
      }
    }
    return res;
  }

  /**
   * Incrementally diff `newSource` against the currently active source via `tsfg-frontend.exe --tsfg-hir-v1`,
   * enforce Published Call Contracts (signatureHash, effectHash, captureLayoutHash) & static schema
   * invariance (`forbidDataMigration`), and hot-patch ALL changed function units in `eng.hot.cells`.
   *
   * @param {string} newSource
   * @param {{ tier?: 'bytecode' | 'native' | 'three_phase', onBytecodePhase?: Function, onNativePhase?: Function, waitForNative?: boolean, compileNative?: Function, fastDevLink?: boolean, fastLink?: boolean, emitOnlyFnIds?: string[], effectPolicies?: Array<{ entry: string, forbid: string[] }> }} [opts]
   */
  async applySourceUpdate(newSource, opts = {}) {
    if (this._stopped) {
      throw new Error('ts-live-hot-reload: session has been stopped');
    }
    const tier = opts.tier ?? 'bytecode';
    const activePolicies = opts.effectPolicies !== undefined
      ? normalizeEffectPolicies(opts.effectPolicies)
      : this.effectPolicies;

    const applied = [];
    const rejected = [];

    let diff;
    try {
      diff = diffTsFunctions(this.currentSource, newSource, this.filePath, {
        frontend: this.frontendExe,
        targetTriple: this.targetTriple,
      });
    } catch (err) {
      const effectDiags = Array.isArray(err?.diagnostics)
        ? err.diagnostics.filter((d) => typeof d?.code === 'string' && d.code.startsWith('r03-effect-'))
        : [];
      if (effectDiags.length > 0) {
        for (const d of effectDiags) {
          rejected.push({
            fn: d.fn ?? '',
            code: d.code,
            message: d.message,
            diagnostic: d,
          });
        }
        return { status: 'rejected', applied, rejected };
      }
      throw err;
    }

    if (!diff.staticSchemaCompatible) {
      const targetName = this.exportNames[0];
      const targetId = this._hirIdFor(targetName);
      const targetFnIdx = targetId ? this.fnIdxByHirId.get(targetId) : 0;
      const ver = (this.codeVersions.get(targetId) ?? 1) + 1;
      const pub = this.publishedContracts.get(targetId);
      const rtReject = await this._send({
        op: 'patch_bytecode',
        fn: targetName,
        fnIdx: targetFnIdx,
        bcPath: path.join(this.workDir, 'base.tbc'),
        patchFnIdx: 0,
        sigHash: pub?.sigHash ?? '',
        effectHash: pub?.effectHash ?? '',
        captureLayoutHash: pub?.captureLayoutHash ?? '',
        staticSchemaHash: diff.newStaticSchemaHash,
        abiHash: this.abiHash,
        targetTriple: this.targetTriple,
        codeVersion: ver,
      });
      rejected.push({
        fn: targetName,
        hirId: targetId,
        code: 'r09-static-schema-mismatch',
        oldStaticSchemaHash: diff.oldStaticSchemaHash,
        newStaticSchemaHash: diff.newStaticSchemaHash,
        runtimeResponse: rtReject,
      });
      return { status: 'rejected', applied, rejected };
    }

    const removedExports = this.exportNames.filter((name) => {
      const fn = diff.newMap.get(name);
      return !fn || !fn.isExported;
    });
    if (removedExports.length > 0) {
      for (const name of removedExports) {
        rejected.push({ fn: name, code: 'r09-export-removed' });
      }
      return { status: 'rejected', applied, rejected };
    }

    if (diff.changed.length === 0 && diff.added.length === 0 && diff.removed.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    for (const ch of diff.changed) {
      const pub = this.publishedContracts.get(ch.id);
      if (!pub) continue;
      const curMeta = diff.newById.get(ch.id);
      const sigOk = ch.signatureCompatible && ch.newSigHash === pub.sigHash;
      const capOk = ch.captureLayoutCompatible && ch.newCaptureLayoutHash === pub.captureLayoutHash;
      const curEffects = curMeta?.effects ?? ch.newEffects ?? [];
      const effectOk = curEffects.every((e) => pub.effectSet.has(e));

      if (!sigOk) {
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: 'r09-signature-mismatch',
          oldSignature: ch.oldSignatureKey,
          newSignature: ch.newSignatureKey,
          runtimeResponse: undefined,
        });
      } else if (!capOk) {
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: 'r09-capture-layout-mismatch',
          oldCaptureLayoutHash: ch.oldCaptureLayoutHash,
          newCaptureLayoutHash: ch.newCaptureLayoutHash,
          runtimeResponse: undefined,
        });
      } else if (!effectOk) {
        const s2Violation = classifyHotReloadForbiddenEffect({
          ch,
          curMeta,
          pub,
          diff,
          publishedContracts: this.publishedContracts,
          effectPolicies: activePolicies,
        });
        rejected.push({
          fn: ch.friendlyKey,
          hirId: ch.id,
          code: s2Violation ? s2Violation.code : 'r09-effect-mismatch',
          forbiddenEffect: s2Violation?.forbiddenEffect,
          callChain: s2Violation?.callChain,
          message: s2Violation?.message,
          oldEffect: pub.effectKey,
          newEffect: ch.newEffectKey,
          runtimeResponse: undefined,
        });
      } else if (activePolicies.length > 0) {
        const s2Violation = classifyHotReloadForbiddenEffect({
          ch,
          curMeta,
          pub,
          diff,
          publishedContracts: this.publishedContracts,
          effectPolicies: activePolicies,
        });
        if (s2Violation) {
          rejected.push({
            fn: ch.friendlyKey,
            hirId: ch.id,
            code: s2Violation.code,
            forbiddenEffect: s2Violation.forbiddenEffect,
            callChain: s2Violation.callChain,
            message: s2Violation.message,
            oldEffect: pub.effectKey,
            newEffect: ch.newEffectKey,
            runtimeResponse: undefined,
          });
        }
      }
    }

    if (rejected.length === 0 && activePolicies.length > 0) {
      for (const v of evaluateHotReloadPolicyViolations(diff.newMod?.program, activePolicies)) {
        rejected.push({
          fn: v.entry,
          hirId: v.hirId ?? '',
          code: v.code,
          forbiddenEffect: v.forbid,
          callChain: v.callChain,
          message: v.message,
          runtimeResponse: undefined,
        });
      }
    }

    if (rejected.length > 0) {
      const firstBad = rejected.find((r) => this.exportNames.includes(r.fn)) ?? rejected[0];
      const badDiff = diff.changed.find((c) => c.id === firstBad.hirId);
      const fnIdx = firstBad.hirId ? this.fnIdxByHirId.get(firstBad.hirId) : undefined;
      if (badDiff && fnIdx !== undefined) {
        const ver = (this.codeVersions.get(firstBad.hirId) ?? 1) + 1;
        const rtReject = await this._send({
          op: 'patch_bytecode',
          hirId: firstBad.hirId,
          fnIdx,
          bcPath: path.join(this.workDir, 'base.tbc'),
          patchFnIdx: 0,
          sigHash: badDiff.newSigHash,
          effectHash: badDiff.newEffectHash,
          captureLayoutHash: badDiff.newCaptureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: ver,
        });
        firstBad.runtimeResponse = rtReject;
      }
      return { status: 'rejected', applied, rejected };
    }

    const dirtyAllIds = new Set([
      ...diff.changed.map((c) => c.id),
      ...diff.added.map((a) => a.id),
      ...diff.removed.map((r) => r.id),
    ]);
    const unmappedDirtyIds = new Set([
      ...diff.added.map((a) => a.id),
      ...diff.removed.map((r) => r.id),
      ...diff.changed.filter((c) => !this.fnIdxByHirId.has(c.id)).map((c) => c.id),
    ]);
    const targetIds = new Set();

    for (const ch of diff.changed) {
      if (this.fnIdxByHirId.has(ch.id)) {
        targetIds.add(ch.id);
      }
    }
    for (const liveId of this.fnIdxByHirId.keys()) {
      if (targetIds.has(liveId)) continue;
      if (
        this._reachesHirTargets(liveId, unmappedDirtyIds, [diff.newById, diff.oldById]) ||
        (this.activeTiers.get(liveId) === 'patch_native' &&
          this._reachesHirTargets(liveId, dirtyAllIds, [diff.newById, diff.oldById]))
      ) {
        targetIds.add(liveId);
      }
    }

    if (targetIds.size === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    const targets = [...targetIds].map((id) => {
      const pub = this.publishedContracts.get(id);
      const cur = diff.newById.get(id);
      return {
        hirId: id,
        fnIdx: this.fnIdxByHirId.get(id),
        name: cur?.friendlyKey ?? pub?.name ?? id,
        kind: cur?.kind ?? 'function',
        isExported: Boolean(cur?.isExported),
        sigHash: pub?.sigHash ?? cur?.sigHash ?? '',
        effectHash: pub?.effectHash ?? cur?.effectHash ?? '',
        captureLayoutHash: pub?.captureLayoutHash ?? cur?.captureLayoutHash ?? '',
      };
    });

    this._cancelBackgroundCompiles();
    const myGen = this._editGeneration;
    this.patchSeq += 1;
    const seq = this.patchSeq;

    const rollbackAppliedBatch = async () => {
      for (let i = applied.length - 1; i >= 0; i--) {
        try {
          await this.rollback(applied[i].hirId, { _skipNativeCallerSync: true, _skipBgCancel: true });
        } catch {}
      }
    };

    const buildCellMap = (mapping, fnCount) => {
      const cm = [];
      for (let li = 0; li < fnCount; li++) {
        const hid = mapping.hirIdByFnIdx.get(li);
        const baseIdx = hid !== undefined ? this.fnIdxByHirId.get(hid) : undefined;
        cm.push(baseIdx !== undefined ? baseIdx : 0xFFFFFFFF);
      }
      return cm;
    };

    const applyBytecodeTargets = async (bcTargets, bcTag = `patch_v${seq}`) => {
      const compiled = compileTsSourceToR05Bytecode(newSource, {
        filePath: this.filePath,
        entries: this.exportNames,
        abiHash: this.abiHash,
        staticSchemaHash: diff.newStaticSchemaHash,
        frontend: this.frontendExe,
      });
      const mapping = mapCompiledModuleToHir(compiled, diff.newMod);
      const patchBcPath = path.join(this.workDir, `${bcTag}.tbc`);
      await writeFile(patchBcPath, compiled.bytes);

      const batchApplied = [];
      for (const t of bcTargets) {
        const patchFnIdx = mapping.fnIdxByHirId.get(t.hirId);
        if (patchFnIdx === undefined) {
          rejected.push({ fn: t.name, hirId: t.hirId, code: 'r09-function-not-found-in-patch' });
          continue;
        }
        const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_bytecode',
          hirId: t.hirId,
          fnIdx: t.fnIdx,
          bcPath: patchBcPath,
          patchFnIdx,
          sigHash: t.sigHash,
          effectHash: t.effectHash,
          captureLayoutHash: t.captureLayoutHash,
          staticSchemaHash: diff.newStaticSchemaHash,
          abiHash: this.abiHash,
          targetTriple: this.targetTriple,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: t.name, hirId: t.hirId, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(t.hirId, res.codeVersion);
          this.activeTiers.set(t.hirId, res.tier);
          const rec = {
            fn: t.name,
            hirId: t.hirId,
            functionId: res.functionId,
            kind: t.kind,
            tier: res.tier,
            codeVersion: res.codeVersion,
            artifactPath: patchBcPath,
          };
          applied.push(rec);
          batchApplied.push(rec);
        }
      }
      return {
        applied: batchApplied,
        mapping,
        fnCount: compiled.tmeta?.functions?.length ?? mapping.hirIdByFnIdx.size,
        timingsMs: compiled.timingsMs ?? null,
      };
    };

      const patchEmitFnIds = [...new Set([
        ...targets.map((t) => t.hirId),
        ...diff.added.map((a) => a.id),
      ])];
      let patchTimingsMs = null;
      if (tier === 'bytecode') {
      try {
        const bcRes = await applyBytecodeTargets(targets);
        patchTimingsMs = bcRes.timingsMs ?? null;
      } catch (err) {
        rejected.push({
          fn: targets[0]?.name ?? '',
          hirId: targets[0]?.hirId ?? '',
          code: 'r09-bytecode-compile-failed',
          error: err?.message ?? String(err),
        });
      }
    } else if (tier === 'native') {
      try {
        const patchDir = path.join(this.workDir, `native_patch_v${seq}`);
        const isLinux = this.targetTriple === 'linux-x86_64-gnu';
        const fastDevLink = opts.fastDevLink !== undefined
          ? Boolean(opts.fastDevLink)
          : (opts.fastLink !== undefined ? Boolean(opts.fastLink) : this.fastDevLink);
        const emitOnlyFnIds = opts.emitOnlyFnIds ?? (fastDevLink ? patchEmitFnIds : undefined);
        const commonNativeOpts = {
          filePath: this.filePath,
          entries: this.exportNames,
          profile: fastDevLink ? 'debug' : 'release',
          fastDevLink,
          ...(Array.isArray(emitOnlyFnIds) && emitOnlyFnIds.length > 0 ? { emitOnlyFnIds } : {}),
          outDir: patchDir,
          tag: `hot_v${seq}`,
          abiHash: this.abiHash,
          staticSchemaHash: diff.newStaticSchemaHash,
        };
        const compileNativeFn = opts.compileNative ?? (isLinux
          ? (src, o) => compileTsToLinuxAot(src, { ...o, mode: 'hot-so' })
          : (src, o) => compileTsToWindowsAot(src, { ...o, mode: 'hot-dll', emitPdb: false }));
        const libArtifact = await compileNativeFn(newSource, commonNativeOpts);
        patchTimingsMs = libArtifact.timingsMs ?? null;
        const libPath = libArtifact.outPath ?? libArtifact.dllPath;
        const libBytes = await readFile(libPath);
        const libSha = `sha256:${createHash('sha256').update(libBytes).digest('hex')}`;

        const isSharedHostHot = libArtifact.mode === 'hot-dll' || libArtifact.mode === 'hot-so';
        if (isSharedHostHot) {
          const compiledInfo = libArtifact.compiled ?? compileTsSourceToR05Bytecode(newSource, {
            filePath: this.filePath,
            entries: this.exportNames,
            abiHash: this.abiHash,
            staticSchemaHash: diff.newStaticSchemaHash,
            frontend: this.frontendExe,
          });
          const mapping = mapCompiledModuleToHir(compiledInfo, diff.newMod);
          const fnCount = compiledInfo.tmeta?.functions?.length ?? mapping.hirIdByFnIdx.size;
          const cellMap = buildCellMap(mapping, fnCount);

          for (const t of targets) {
            const patchFnIdx = mapping.fnIdxByHirId.get(t.hirId);
            if (patchFnIdx === undefined) {
              rejected.push({ fn: t.name, hirId: t.hirId, code: 'r09-function-not-found-in-patch' });
              continue;
            }
            const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
            const res = await this._send({
              op: 'patch_native',
              hirId: t.hirId,
              fnIdx: t.fnIdx,
              dllPath: libPath,
              sha256: libSha,
              symbol: `tsfg_hot_fn_${patchFnIdx}`,
              cellMap,
              sigHash: t.sigHash,
              effectHash: t.effectHash,
              captureLayoutHash: t.captureLayoutHash,
              staticSchemaHash: diff.newStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (!res.ok) {
              rejected.push({ fn: t.name, hirId: t.hirId, code: res.error ?? 'runtime-reject', runtimeResponse: res });
            } else {
              this.codeVersions.set(t.hirId, res.codeVersion);
              this.activeTiers.set(t.hirId, res.tier);
              applied.push({
                fn: t.name,
                hirId: t.hirId,
                functionId: res.functionId,
                kind: t.kind,
                tier: res.tier,
                codeVersion: res.codeVersion,
                artifactPath: libPath,
                sha256: libSha,
              });
            }
          }
        } else {
          const exportedTargets = targets.filter((t) => t.isExported && t.kind === 'function');
          const nonExportedTargets = targets.filter((t) => !(t.isExported && t.kind === 'function'));
          if (nonExportedTargets.length > 0) {
            await applyBytecodeTargets(nonExportedTargets, `patch_nonexp_v${seq}`);
          }
          if (rejected.length === 0) {
            for (const t of exportedTargets) {
              const safeSym = t.name.replace(/[^a-zA-Z0-9_]/g, '_');
              const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
              const res = await this._send({
                op: 'patch_native',
                hirId: t.hirId,
                fnIdx: t.fnIdx,
                dllPath: libPath,
                sha256: libSha,
                symbol: `tsfg_val_${safeSym}`,
                sigHash: t.sigHash,
                effectHash: t.effectHash,
                captureLayoutHash: t.captureLayoutHash,
                staticSchemaHash: diff.newStaticSchemaHash,
                abiHash: this.abiHash,
                targetTriple: this.targetTriple,
                codeVersion: nextVer,
              });
              if (!res.ok) {
                rejected.push({ fn: t.name, hirId: t.hirId, code: res.error ?? 'runtime-reject', runtimeResponse: res });
              } else {
                this.codeVersions.set(t.hirId, res.codeVersion);
                this.activeTiers.set(t.hirId, res.tier);
                applied.push({
                  fn: t.name,
                  hirId: t.hirId,
                  functionId: res.functionId,
                  kind: t.kind,
                  tier: res.tier,
                  codeVersion: res.codeVersion,
                  artifactPath: libPath,
                  sha256: libSha,
                });
              }
            }
          }
        }
      } catch (err) {
        rejected.push({
          fn: targets[0]?.name ?? '',
          hirId: targets[0]?.hirId ?? '',
          code: 'r09-native-compile-failed',
          error: err?.message ?? String(err),
        });
      }
    } else if (tier === 'three_phase') {
      let phase1Applied = [];
      let phase1Mapping = null;
      let phase1FnCount = 0;
      let phase1TimingsMs = null;
      try {
        const bcRes = await applyBytecodeTargets(targets, `phase1_bc_v${seq}`);
        phase1Applied = bcRes.applied;
        phase1Mapping = bcRes.mapping;
        phase1FnCount = bcRes.fnCount;
        phase1TimingsMs = bcRes.timingsMs ?? null;
      } catch (err) {
        rejected.push({
          fn: targets[0]?.name ?? '',
          hirId: targets[0]?.hirId ?? '',
          code: 'r09-bytecode-compile-failed',
          error: err?.message ?? String(err),
        });
      }
      if (rejected.length > 0) {
        await rollbackAppliedBatch();
        return { status: 'rejected', applied: [], rejected };
      }

      this.currentSource = newSource;
      this.currentHir = diff.newMod;
      this.currentSigs = diff.newMap;
      this.currentById = diff.newById;

      if (typeof opts.onBytecodePhase === 'function') {
        await opts.onBytecodePhase({ status: 'bytecode_live', applied: phase1Applied });
      }

      const nativeCandidates = targets;
      const cellMap = buildCellMap(phase1Mapping, phase1FnCount);

      const bgFastDevLink = opts.fastDevLink !== undefined
        ? Boolean(opts.fastDevLink)
        : (opts.fastLink !== undefined ? Boolean(opts.fastLink) : true);
      const bgEmitOnlyFnIds = opts.emitOnlyFnIds ?? patchEmitFnIds;
      const ac = new AbortController();
      this._bgAbortControllers.add(ac);
      const patchDir = path.join(this.workDir, `phase2_native_v${seq}`);
      const bgPromise = (async () => {
        try {
          const compiledNative = await this.compilerService.compileTsNativeBackground({
            sourceText: newSource,
            filePath: this.filePath,
            entries: this.exportNames,
            outDir: patchDir,
            tag: `hot_3p_v${seq}`,
            abiHash: this.abiHash,
            staticSchemaHash: diff.newStaticSchemaHash,
            targetTriple: this.targetTriple,
            fastDevLink: bgFastDevLink,
            emitOnlyFnIds: bgEmitOnlyFnIds,
            signal: ac.signal,
          });
          if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
            return { status: 'superseded', applied: [] };
          }
          const phase2Applied = [];
          for (const t of nativeCandidates) {
            if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
              return { status: 'superseded', applied: phase2Applied };
            }
            const patchFnIdx = phase1Mapping.fnIdxByHirId.get(t.hirId);
            if (patchFnIdx === undefined) continue;
            const nextVer = (this.codeVersions.get(t.hirId) ?? 1) + 1;
            const res = await this._send({
              op: 'patch_native',
              hirId: t.hirId,
              fnIdx: t.fnIdx,
              dllPath: compiledNative.libPath,
              sha256: compiledNative.libSha,
              symbol: `tsfg_hot_fn_${patchFnIdx}`,
              cellMap,
              sigHash: t.sigHash,
              effectHash: t.effectHash,
              captureLayoutHash: t.captureLayoutHash,
              staticSchemaHash: diff.newStaticSchemaHash,
              abiHash: this.abiHash,
              targetTriple: this.targetTriple,
              codeVersion: nextVer,
            });
            if (res.ok) {
              this.codeVersions.set(t.hirId, res.codeVersion);
              this.activeTiers.set(t.hirId, res.tier);
              phase2Applied.push({
                fn: t.name,
                hirId: t.hirId,
                functionId: res.functionId,
                kind: t.kind,
                tier: res.tier,
                codeVersion: res.codeVersion,
                artifactPath: compiledNative.libPath,
                sha256: compiledNative.libSha,
              });
            }
          }
          const rec = await this.reclaim();
          const outcome = {
            status: 'native_live',
            applied: phase2Applied,
            reclaim: rec,
            ...(compiledNative.timingsMs ? { timingsMs: compiledNative.timingsMs } : {}),
          };
          if (typeof opts.onNativePhase === 'function') {
            await opts.onNativePhase(outcome);
          }
          return outcome;
        } catch (err) {
          if (this._stopped || ac.signal.aborted || this._editGeneration !== myGen) {
            return { status: 'aborted', applied: [] };
          }
          throw err;
        } finally {
          this._bgAbortControllers.delete(ac);
        }
      })();
      this._bgPromises.add(bgPromise);
      bgPromise.then(() => { this._bgPromises.delete(bgPromise); }, () => { this._bgPromises.delete(bgPromise); });

      if (opts.waitForNative) {
        /** @type {any} */
        const p2 = await bgPromise;
        return {
          status: 'patched',
          phase1Bytecode: phase1Applied,
          phase2Native: p2.applied ?? [],
          reclaim: p2.reclaim,
          applied: [...phase1Applied, ...(p2.applied ?? [])],
          rejected: [],
          ...(p2.timingsMs ? { timingsMs: p2.timingsMs } : {}),
        };
      }
      return {
        status: 'patched',
        phase1Bytecode: phase1Applied,
        applied: phase1Applied,
        rejected: [],
        backgroundNativePromise: bgPromise,
        ...(phase1TimingsMs ? { timingsMs: phase1TimingsMs } : {}),
      };
    } else {
      throw new Error(`ts-live-hot-reload: unsupported tier '${tier}'`);
    }

    if (rejected.length === 0) {
      this.currentSource = newSource;
      this.currentHir = diff.newMod;
      this.currentSigs = diff.newMap;
      this.currentById = diff.newById;
      return {
        status: 'patched',
        applied,
        rejected,
        ...(patchTimingsMs ? { timingsMs: patchTimingsMs } : {}),
      };
    }
    await rollbackAppliedBatch();
    return { status: 'rejected', applied: [], rejected };
  }

  /**
   * Execute an explicit transactional `.ts` static-state schema migration (`ModuleReloadTx`).
   */
  async applyModuleReloadTx(newSource, opts = {}) {
    return executeModuleReloadTx(this, newSource, opts);
  }

  /**
   * Watch a real `.ts` file on disk and automatically live-patch the running `tsfg-runtime`
   * process whenever the file is saved. All debounce timers are tracked & cleared on `stop()`.
   */
  watchFile(tsFilePath, opts = {}) {
    if (this._stopped) return null;
    if (this._watchTimer) {
      clearTimeout(this._watchTimer);
      this._activeTimers.delete(this._watchTimer);
      this._watchTimer = null;
    }
    if (this.watcher) {
      try {
        this.watcher.close();
      } catch {}
      this.watcher = null;
    }
    const absPath = path.resolve(tsFilePath);
    const tier = opts.tier ?? 'bytecode';
    const debounceMs = opts.debounceMs ?? 60;
    let inFlight = Promise.resolve();

    this.watcher = watch(absPath, () => {
      if (this._stopped) return;
      if (this._watchTimer) {
        clearTimeout(this._watchTimer);
        this._activeTimers.delete(this._watchTimer);
      }
      const t = setTimeout(() => {
        this._activeTimers.delete(t);
        if (this._watchTimer === t) this._watchTimer = null;
        if (this._stopped) return;
        inFlight = inFlight.then(async () => {
          if (this._stopped) return;
          try {
            const nextText = await readFile(absPath, 'utf8');
            if (this._stopped) return;
            const fastDevLink = opts.fastDevLink ?? opts.fastLink ?? this.fastDevLink;
            const outcome = await this.applySourceUpdate(nextText, { tier, fastDevLink });
            if (opts.onUpdate && !this._stopped) opts.onUpdate(outcome);
          } catch (err) {
            if (opts.onError && !this._stopped) opts.onError(err);
          }
        });
      }, debounceMs);
      this._watchTimer = t;
      this._activeTimers.add(t);
    });
    return this.watcher;
  }

  /**
   * Cleanly tear down file watchers, pending debounce/shutdown timers, background native
   * compilation workers, and the persistent `tsfg-runtime --serve` child process with zero hanging handles.
   */
  async stop() {
    this._stopped = true;
    this._cancelBackgroundCompiles();

    closeTweakWatcher(this);

    if (this._watchTimer) {
      clearTimeout(this._watchTimer);
      this._activeTimers.delete(this._watchTimer);
      this._watchTimer = null;
    }
    for (const t of this._activeTimers) {
      clearTimeout(t);
    }
    this._activeTimers.clear();

    if (this.watcher) {
      try {
        this.watcher.close();
      } catch {}
      this.watcher = null;
    }

    if (this._ownsCompilerService && this.compilerService) {
      await this.compilerService.stop();
    }
    if (this._bgPromises.size > 0) {
      await Promise.allSettled([...this._bgPromises]);
      this._bgPromises.clear();
    }

    if (this.proc) {
      const child = this.proc;
      this.proc = null;
      const exitPromise = new Promise((resolve) => {
        if (child.exitCode !== null || child.signalCode !== null) {
          resolve();
          return;
        }
        let settled = false;
        const done = () => {
          if (settled) return;
          settled = true;
          clearTimeout(forceTimer);
          resolve();
        };
        child.once('exit', done);
        child.once('close', done);
        const forceTimer = setTimeout(() => {
          try {
            child.kill();
          } catch {}
          done();
        }, 2000);
        if (typeof forceTimer.unref === 'function') forceTimer.unref();
      });

      try {
        if (child.stdin?.writable) {
          const stopSend = new Promise((resolve) => {
            const t = setTimeout(resolve, 1000);
            if (typeof t.unref === 'function') t.unref();
            this._pending.push({
              resolve: () => { clearTimeout(t); resolve(); },
              reject: () => { clearTimeout(t); resolve(); },
            });
            child.stdin.write(JSON.stringify({ op: 'stop' }) + '\n');
          });
          await stopSend;
        }
      } catch {}
      try {
        child.stdin?.end();
      } catch {}
      await exitPromise;
      try {
        child.stdout?.destroy();
        child.stderr?.destroy();
      } catch {}
    }
  }
}
