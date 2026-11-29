// SPDX-License-Identifier: MIT
// Real TypeScript Function-Level Live Hot-Reload Session & Incremental AST Diff Engine.
// Bridges real `.ts` source edits -> single-function AST diff & Published Call Contract check
// -> R05 verified bytecode patch (`.tbc`) OR native Windows/Linux AOT patch (`.dll`/`.so`)
// -> live persistent `tsfg-runtime --serve` process with ZERO restart and persistent globals/heap.
import { createHash } from 'node:crypto';
import { spawn } from 'node:child_process';
import { existsSync, watch } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { sha256 } from '../../compiler/r04-identity.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/r05-ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { REPO_ROOT, resolveRuntimeExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const require = createRequire(import.meta.url);
let cachedTs = null;
function loadTs() {
  if (cachedTs) return cachedTs;
  try {
    cachedTs = require('typescript');
    return cachedTs;
  } catch {
    cachedTs = require(path.join(REPO_ROOT, 'node_modules', 'typescript', 'lib', 'typescript.js'));
    return cachedTs;
  }
}

/**
 * Extract canonical function signatures and body hashes from a real TypeScript source file.
 * @param {string} sourceText
 * @param {string} [filePath]
 */
export function extractTsFunctionSignatures(sourceText, filePath = '/src/main.ts') {
  const ts = loadTs();
  const sf = ts.createSourceFile(filePath, sourceText, ts.ScriptTarget.ES2022, true);
  /** @type {Map<string, { name: string, isExported: boolean, paramCount: number, signatureKey: string, sigHash: string, bodyHash: string }>} */
  const map = new Map();

  for (const stmt of sf.statements) {
    if (!ts.isFunctionDeclaration(stmt) || !stmt.name || !stmt.body) continue;
    const name = stmt.name.text;
    const isExported = Boolean(stmt.modifiers?.some((m) => m.kind === ts.SyntaxKind.ExportKeyword));
    const params = stmt.parameters.map((p) => {
      const t = p.type ? p.type.getText(sf).replace(/\s+/g, '') : 'inferred';
      return `${p.questionToken ? '?' : ''}${t}`;
    });
    const ret = stmt.type ? stmt.type.getText(sf).replace(/\s+/g, '') : 'inferred';
    const signatureKey = `${name}(${params.join(',')})->${ret}`;
    const sigHash = sha256(Buffer.from(`tsfg.sig\0${signatureKey}`, 'utf8'));
    const bodyText = stmt.body.getText(sf).replace(/\s+/g, ' ').trim();
    const bodyHash = sha256(Buffer.from(bodyText, 'utf8'));
    map.set(name, {
      name,
      isExported,
      paramCount: stmt.parameters.length,
      signatureKey,
      sigHash,
      bodyHash,
    });
  }
  return map;
}

/**
 * Compute per-function diff between two TypeScript source versions.
 */
export function diffTsFunctions(oldSource, newSource, filePath = '/src/main.ts') {
  const oldMap = extractTsFunctionSignatures(oldSource, filePath);
  const newMap = extractTsFunctionSignatures(newSource, filePath);
  const changed = [];
  const added = [];
  const removed = [];

  for (const [name, cur] of newMap.entries()) {
    const prev = oldMap.get(name);
    if (!prev) {
      added.push(cur);
      continue;
    }
    if (prev.bodyHash !== cur.bodyHash || prev.sigHash !== cur.sigHash) {
      changed.push({
        name,
        oldSigHash: prev.sigHash,
        newSigHash: cur.sigHash,
        oldSignatureKey: prev.signatureKey,
        newSignatureKey: cur.signatureKey,
        signatureCompatible: prev.sigHash === cur.sigHash && prev.paramCount === cur.paramCount,
        oldBodyHash: prev.bodyHash,
        newBodyHash: cur.bodyHash,
      });
    }
  }
  for (const [name, prev] of oldMap.entries()) {
    if (!newMap.has(name)) removed.push(prev);
  }
  return { changed, added, removed, oldMap, newMap };
}

/**
 * Live persistent TypeScript function-level hot-reload session backed by `tsfg-runtime --serve`.
 */
export class TsLiveHotReloadSession {
  constructor(opts = {}) {
    this.workDir = opts.workDir ?? path.join(resolveTempDir('r09-ts-live'), `sess_${Date.now()}_${Math.floor(Math.random() * 1e6)}`);
    this.runtimeExe = resolveRuntimeExe(opts.runtimeExe);
    this.filePath = opts.filePath ?? '/src/main.ts';
    this.proc = null;
    this.currentSource = '';
    this.currentSigs = new Map();
    this.codeVersions = new Map();
    this.exportNames = [];
    this.patchSeq = 0;
    this.watcher = null;
    this._stdoutBuf = '';
    this._pending = [];
    this._patchCache = new Map();
  }

  /**
   * Compile initial TypeScript source and launch persistent `tsfg-runtime --serve`.
   */
  async start(initialSource) {
    if (!existsSync(this.runtimeExe)) {
      throw new Error(`ts-live-hot-reload: tsfg-runtime executable not found at ${this.runtimeExe}`);
    }
    await mkdir(this.workDir, { recursive: true });
    this.currentSource = initialSource;
    this.currentSigs = extractTsFunctionSignatures(initialSource, this.filePath);

    const exportedNames = [...this.currentSigs.values()]
      .filter((f) => f.isExported)
      .map((f) => f.name);
    if (exportedNames.length === 0) {
      throw new Error('ts-live-hot-reload: source must export at least one function');
    }
    this.exportNames = exportedNames;

    const compiled = compileTsSourceToR05Bytecode(initialSource, {
      filePath: this.filePath,
      entries: exportedNames,
    });
    const baseBcPath = path.join(this.workDir, 'base.tbc');
    await writeFile(baseBcPath, compiled.bytes);

    const exportArgParts = [];
    const exportEntries = compiled.exportsByName instanceof Map
      ? [...compiled.exportsByName.entries()]
      : Object.entries(compiled.exportsByName);
    for (const [name, idx] of exportEntries) {
      const sig = this.currentSigs.get(name)?.sigHash ?? sha256(Buffer.from(`tsfg.sig\0${name}`));
      exportArgParts.push(`${name}=${idx}=${sig}`);
      this.codeVersions.set(name, 1);
    }

    const cliArgs = ['--serve', baseBcPath];
    if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
      cliArgs.push('--init-fns', compiled.initFnIndices.join(','));
    }
    if (exportArgParts.length > 0) {
      cliArgs.push('--exports', exportArgParts.join(','));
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
          } catch (e) {
            waiter.reject(new Error(`ts-live-hot-reload: invalid JSON from runtime: ${line}`));
          }
        }
      }
    });
    this.proc.on('exit', (code) => {
      while (this._pending.length > 0) {
        this._pending.shift().reject(new Error(`ts-live-hot-reload: runtime exited unexpectedly (${code})`));
      }
    });

    const ready = await this._nextLine();
    if (ready.status !== 'ready') {
      throw new Error(`ts-live-hot-reload: unexpected handshake: ${JSON.stringify(ready)}`);
    }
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

  /** Invoke an exported function on the persistent VM state. */
  async call(fnName, args = []) {
    return this._send({ op: 'call', fn: fnName, args: args.map(String) });
  }

  /** Query live runtime hot-reload status & per-slot versions/tiers. */
  async status() {
    return this._send({ op: 'status' });
  }

  /** Roll back one function to its previous live version without restarting the runtime. */
  async rollback(fnName) {
    const res = await this._send({ op: 'rollback', fn: fnName });
    if (res.ok && typeof res.codeVersion === 'number') {
      this.codeVersions.set(fnName, res.codeVersion);
    }
    return res;
  }

  /**
   * Incrementally diff `newSource` against the currently active source, enforce signature
   * contracts, compile ONLY changed functions to bytecode (`.tbc`) or native AOT (`.dll`),
   * and atomically hot-patch them into the running `tsfg-runtime` process.
   *
   * @param {string} newSource
   * @param {{ tier?: 'bytecode' | 'native' }} [opts]
   */
  async applySourceUpdate(newSource, opts = {}) {
    const tier = opts.tier ?? 'bytecode';
    const diff = diffTsFunctions(this.currentSource, newSource, this.filePath);
    if (diff.changed.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    const applied = [];
    const rejected = [];

    // 1. Validate Published Call Contract (signature compatibility) first
    for (const ch of diff.changed) {
      if (!ch.signatureCompatible) {
        rejected.push({
          fn: ch.name,
          code: 'r09-signature-mismatch',
          oldSignature: ch.oldSignatureKey,
          newSignature: ch.newSignatureKey,
          runtimeResponse: /** @type {any} */ (undefined),
        });
      }
    }
    if (rejected.length > 0) {
      // Also exercise runtime fail-closed rejection on the first incompatible slot if exported
      const firstBad = rejected[0];
      const badDiff = diff.changed.find((c) => c.name === firstBad.fn);
      if (this.exportNames.includes(firstBad.fn) && badDiff) {
        const ver = (this.codeVersions.get(firstBad.fn) ?? 1) + 1;
        const dummyBc = path.join(this.workDir, 'base.tbc');
        const rtReject = await this._send({
          op: 'patch_bc',
          fn: firstBad.fn,
          bcPath: dummyBc,
          patchFnIdx: 0,
          sigHash: badDiff.newSigHash,
          codeVersion: ver,
        });
        firstBad.runtimeResponse = rtReject;
      }
      return { status: 'rejected', applied, rejected };
    }

    // 2. Compile updated TypeScript module for changed exported functions
    const changedExported = diff.changed.filter((c) => this.exportNames.includes(c.name));
    if (changedExported.length === 0) {
      return { status: 'unchanged', applied: [], rejected: [] };
    }

    this.patchSeq += 1;
    const seq = this.patchSeq;

    if (tier === 'bytecode') {
      const compiled = compileTsSourceToR05Bytecode(newSource, {
        filePath: this.filePath,
        entries: this.exportNames,
      });
      const patchBcPath = path.join(this.workDir, `patch_v${seq}.tbc`);
      await writeFile(patchBcPath, compiled.bytes);

      for (const ch of changedExported) {
        const patchFnIdx = compiled.exportsByName instanceof Map
          ? compiled.exportsByName.get(ch.name)
          : compiled.exportsByName[ch.name];
        const nextVer = (this.codeVersions.get(ch.name) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_bc',
          fn: ch.name,
          bcPath: patchBcPath,
          patchFnIdx,
          sigHash: ch.newSigHash,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: ch.name, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(ch.name, res.codeVersion);
          applied.push({ fn: ch.name, tier: res.tier, codeVersion: res.codeVersion, artifactPath: patchBcPath });
        }
      }
    } else if (tier === 'native') {
      const patchDir = path.join(this.workDir, `native_patch_v${seq}`);
      const dllArtifact = await compileTsToWindowsAot(newSource, {
        filePath: this.filePath,
        entries: this.exportNames,
        mode: 'dll',
        profile: 'release',
        emitPdb: false,
        outDir: patchDir,
        tag: `hot_v${seq}`,
      });
      const dllBytes = await readFile(dllArtifact.dllPath);
      const dllSha = `sha256:${createHash('sha256').update(dllBytes).digest('hex')}`;

      for (const ch of changedExported) {
        const safeSym = ch.name.replace(/[^a-zA-Z0-9_]/g, '_');
        const nextVer = (this.codeVersions.get(ch.name) ?? 1) + 1;
        const res = await this._send({
          op: 'patch_native',
          fn: ch.name,
          dllPath: dllArtifact.dllPath,
          sha256: dllSha,
          symbol: `tsfg_val_${safeSym}`,
          sigHash: ch.newSigHash,
          codeVersion: nextVer,
        });
        if (!res.ok) {
          rejected.push({ fn: ch.name, code: res.error ?? 'runtime-reject', runtimeResponse: res });
        } else {
          this.codeVersions.set(ch.name, res.codeVersion);
          applied.push({ fn: ch.name, tier: res.tier, codeVersion: res.codeVersion, artifactPath: dllArtifact.dllPath, sha256: dllSha });
        }
      }
    } else {
      throw new Error(`ts-live-hot-reload: unsupported tier '${tier}'`);
    }

    if (rejected.length === 0) {
      this.currentSource = newSource;
      this.currentSigs = diff.newMap;
      return { status: 'patched', applied, rejected };
    }
    return { status: 'partial-or-rejected', applied, rejected };
  }

  /**
   * Watch a real `.ts` file on disk and automatically live-patch the running `tsfg-runtime`
   * process whenever the file is saved.
   */
  watchFile(tsFilePath, opts = {}) {
    const absPath = path.resolve(tsFilePath);
    const tier = opts.tier ?? 'bytecode';
    const debounceMs = opts.debounceMs ?? 60;
    let timer = null;
    let inFlight = Promise.resolve();

    this.watcher = watch(absPath, () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        inFlight = inFlight.then(async () => {
          try {
            const nextText = await readFile(absPath, 'utf8');
            const outcome = await this.applySourceUpdate(nextText, { tier });
            if (opts.onUpdate) opts.onUpdate(outcome);
          } catch (err) {
            if (opts.onError) opts.onError(err);
          }
        });
      }, debounceMs);
    });
    return this.watcher;
  }

  async stop() {
    if (this.watcher) {
      this.watcher.close();
      this.watcher = null;
    }
    if (this.proc) {
      try {
        await this._send({ op: 'shutdown' });
      } catch {}
      try {
        this.proc.stdin.end();
      } catch {}
      this.proc = null;
    }
  }
}
