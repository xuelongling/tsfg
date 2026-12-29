// SPDX-License-Identifier: MIT
// R12 Production `tsfg-lsp`: Full JSON-RPC 2.0 Language Server over stdio (and programmatic API)
// powered exclusively by a persistent official Go TypeScript 7.0.2 frontend process
// (`tsfg-frontend.exe --tsfg-lsp-v1 --serve`) — ZERO regex/line-scanner parsing!
// Serves merged TypeScript + tsfg semantic/kernel/ABI/hot-reload `diagnostics`, `hover`,
// `definition`, `completion`, `documentSymbol`, `signatureHelp`, and `references`,
// with cross-file and `.tpkg` declaration support and clean child process shutdown.
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { resolveFrontendExe } from '../../compiler/tsfg-paths.mjs';

const BRIDGE_BUFFER_BYTES = 8 * 1024 * 1024;
const STATE_IDLE = 0;
const STATE_REQUEST = 1;
const STATE_RESPONSE = 2;
const STATE_SHUTDOWN = 3;
const STATE_EXITED = 4;

const PERSISTENT_LSP_WORKER_CODE = `
import { spawn } from 'node:child_process';
import { workerData } from 'node:worker_threads';

const { frontendExe, ctrlBuf, dataBuf } = workerData;
const ctrl = new Int32Array(ctrlBuf);
const dataView = new Uint8Array(dataBuf);

const STATE_IDLE = 0;
const STATE_REQUEST = 1;
const STATE_RESPONSE = 2;
const STATE_SHUTDOWN = 3;
const STATE_EXITED = 4;

const child = spawn(frontendExe, ['--tsfg-lsp-v1', '--serve'], {
  stdio: ['pipe', 'pipe', 'pipe'],
  windowsHide: true,
});
Atomics.store(ctrl, 2, child.pid ?? 0);

let stdoutBuf = '';
let stderrTail = '';
let childClosed = false;
let spawnError = null;
const pendingLines = [];
const lineWaiters = [];

function deliverLine(line) {
  if (lineWaiters.length > 0) {
    const resolve = lineWaiters.shift();
    resolve(line);
  } else {
    pendingLines.push(line);
  }
}

child.stdout.setEncoding('utf8');
child.stdout.on('data', (chunk) => {
  stdoutBuf += chunk;
  while (true) {
    const nl = stdoutBuf.indexOf('\\n');
    if (nl < 0) break;
    const line = stdoutBuf.slice(0, nl).trim();
    stdoutBuf = stdoutBuf.slice(nl + 1);
    if (line.length > 0) deliverLine(line);
  }
});

child.stderr.setEncoding('utf8');
child.stderr.on('data', (chunk) => {
  stderrTail = (stderrTail + chunk).slice(-4096);
});

let resolveExit;
const exitPromise = new Promise((r) => { resolveExit = r; });

child.on('error', (err) => {
  spawnError = err;
  childClosed = true;
  Atomics.store(ctrl, 2, 0);
  while (lineWaiters.length > 0) {
    lineWaiters.shift()(JSON.stringify({ status: 'error', error: 'tsfg-frontend spawn error: ' + err.message }));
  }
  resolveExit();
});

child.on('close', (code) => {
  childClosed = true;
  Atomics.store(ctrl, 2, 0);
  while (lineWaiters.length > 0) {
    lineWaiters.shift()(JSON.stringify({ status: 'error', error: 'tsfg-frontend exited (' + code + '): ' + stderrTail.trim() }));
  }
  resolveExit();
});

function readNextLine() {
  if (pendingLines.length > 0) return Promise.resolve(pendingLines.shift());
  if (spawnError) return Promise.resolve(JSON.stringify({ status: 'error', error: spawnError.message }));
  if (childClosed) return Promise.resolve(JSON.stringify({ status: 'error', error: 'tsfg-frontend process closed' }));
  return new Promise((resolve) => lineWaiters.push(resolve));
}

async function pump() {
  while (true) {
    let st = Atomics.load(ctrl, 0);
    if (st === STATE_IDLE) {
      const wait = Atomics.waitAsync(ctrl, 0, STATE_IDLE);
      if (wait.async) await wait.value;
      st = Atomics.load(ctrl, 0);
    }
    if (st === STATE_SHUTDOWN) {
      try {
        if (!childClosed && child.stdin && !child.stdin.destroyed) child.stdin.end();
      } catch {}
      const timer = setTimeout(() => {
        try { if (!childClosed) child.kill(); } catch {}
      }, 2000);
      await exitPromise;
      clearTimeout(timer);
      Atomics.store(ctrl, 2, 0);
      Atomics.store(ctrl, 0, STATE_EXITED);
      Atomics.notify(ctrl, 0, 1);
      return;
    }
    if (st === STATE_REQUEST) {
      const reqLen = Atomics.load(ctrl, 1);
      const reqText = Buffer.from(dataView.subarray(0, reqLen)).toString('utf8');
      let respLine;
      if (spawnError) {
        respLine = JSON.stringify({ status: 'error', error: spawnError.message });
      } else if (childClosed) {
        respLine = JSON.stringify({ status: 'error', error: 'tsfg-frontend process closed' });
      } else {
        const linePromise = readNextLine();
        child.stdin.write(reqText + '\\n');
        respLine = await linePromise;
      }
      const encoded = Buffer.from(respLine, 'utf8');
      if (encoded.length > dataView.length) {
        const err = Buffer.from(JSON.stringify({ status: 'error', error: 'LSP response exceeded IPC buffer' }), 'utf8');
        dataView.set(err, 0);
        Atomics.store(ctrl, 1, err.length);
      } else {
        dataView.set(encoded, 0);
        Atomics.store(ctrl, 1, encoded.length);
      }
      Atomics.add(ctrl, 3, 1);
      Atomics.store(ctrl, 0, STATE_RESPONSE);
      Atomics.notify(ctrl, 0, 1);
    }
  }
}

pump();
`;

const activeBridges = new Set();
let exitCleanupRegistered = false;

function registerExitCleanup() {
  if (exitCleanupRegistered) return;
  exitCleanupRegistered = true;
  process.once('exit', () => {
    for (const bridge of activeBridges) {
      bridge.forceKillChildOnExit();
    }
  });
}

/**
 * Persistent child-process bridge to `tsfg-frontend.exe --tsfg-lsp-v1 --serve`.
 * Keeps ONE long-lived Go frontend process alive across requests and supports
 * both synchronous (`requestSync`) and asynchronous (`requestAsync`) queries,
 * plus clean graceful shutdown (`close()`).
 */
class PersistentGoLspBridge {
  constructor(frontendExe) {
    this.frontendExe = frontendExe;
    this.ctrlBuf = new SharedArrayBuffer(64);
    this.ctrl = new Int32Array(this.ctrlBuf);
    this.dataBuf = new SharedArrayBuffer(BRIDGE_BUFFER_BYTES);
    this.dataView = new Uint8Array(this.dataBuf);
    this.closed = false;
    this.worker = new Worker(PERSISTENT_LSP_WORKER_CODE, {
      eval: true,
      workerData: {
        frontendExe: this.frontendExe,
        ctrlBuf: this.ctrlBuf,
        dataBuf: this.dataBuf,
      },
    });
    // Do not keep Node alive if a short-lived script/test exits without calling shutdown()
    this.worker.unref();
    activeBridges.add(this);
    registerExitCleanup();
  }

  get pid() {
    return Atomics.load(this.ctrl, 2);
  }

  get requestCount() {
    return Atomics.load(this.ctrl, 3);
  }

  requestSync(payload) {
    if (this.closed) {
      throw new Error('tsfg-lsp: bridge already shut down');
    }
    const reqBytes = Buffer.from(JSON.stringify(payload), 'utf8');
    if (reqBytes.length > this.dataView.length) {
      throw new Error('tsfg-lsp: request payload exceeds IPC buffer');
    }
    this.dataView.set(reqBytes, 0);
    Atomics.store(this.ctrl, 1, reqBytes.length);
    Atomics.store(this.ctrl, 0, STATE_REQUEST);
    Atomics.notify(this.ctrl, 0, 1);

    const deadline = Date.now() + 30_000;
    while (true) {
      const st = Atomics.load(this.ctrl, 0);
      if (st === STATE_RESPONSE) break;
      if (st === STATE_EXITED) {
        throw new Error('tsfg-lsp: persistent tsfg-frontend worker exited unexpectedly');
      }
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        throw new Error('tsfg-lsp: timeout waiting for tsfg-frontend --tsfg-lsp-v1 --serve');
      }
      Atomics.wait(this.ctrl, 0, STATE_REQUEST, Math.min(remaining, 1000));
    }

    const respLen = Atomics.load(this.ctrl, 1);
    const respText = Buffer.from(this.dataView.subarray(0, respLen)).toString('utf8');
    Atomics.store(this.ctrl, 0, STATE_IDLE);
    return JSON.parse(respText);
  }

  async requestAsync(payload) {
    if (this.closed) {
      throw new Error('tsfg-lsp: bridge already shut down');
    }
    const reqBytes = Buffer.from(JSON.stringify(payload), 'utf8');
    if (reqBytes.length > this.dataView.length) {
      throw new Error('tsfg-lsp: request payload exceeds IPC buffer');
    }
    this.dataView.set(reqBytes, 0);
    Atomics.store(this.ctrl, 1, reqBytes.length);
    Atomics.store(this.ctrl, 0, STATE_REQUEST);
    Atomics.notify(this.ctrl, 0, 1);

    while (true) {
      const st = Atomics.load(this.ctrl, 0);
      if (st === STATE_RESPONSE) break;
      if (st === STATE_EXITED) {
        throw new Error('tsfg-lsp: persistent tsfg-frontend worker exited unexpectedly');
      }
      const wait = Atomics.waitAsync(this.ctrl, 0, STATE_REQUEST, 30_000);
      if (wait.async) {
        const res = await wait.value;
        if (res === 'timed-out') {
          throw new Error('tsfg-lsp: timeout waiting for tsfg-frontend --tsfg-lsp-v1 --serve');
        }
      }
    }

    const respLen = Atomics.load(this.ctrl, 1);
    const respText = Buffer.from(this.dataView.subarray(0, respLen)).toString('utf8');
    Atomics.store(this.ctrl, 0, STATE_IDLE);
    return JSON.parse(respText);
  }

  closeSync() {
    if (this.closed) return;
    this.closed = true;
    activeBridges.delete(this);
    try {
      Atomics.store(this.ctrl, 0, STATE_SHUTDOWN);
      Atomics.notify(this.ctrl, 0, 1);
      const deadline = Date.now() + 3000;
      while (Atomics.load(this.ctrl, 0) !== STATE_EXITED) {
        const rem = deadline - Date.now();
        if (rem <= 0) break;
        Atomics.wait(this.ctrl, 0, STATE_SHUTDOWN, Math.min(rem, 250));
      }
    } catch {}
    const pid = Atomics.load(this.ctrl, 2);
    if (pid > 0) {
      try { process.kill(pid); } catch {}
      Atomics.store(this.ctrl, 2, 0);
    }
    this.worker.terminate().catch(() => {});
  }

  async closeAsync() {
    if (this.closed) return;
    this.closed = true;
    activeBridges.delete(this);
    try {
      Atomics.store(this.ctrl, 0, STATE_SHUTDOWN);
      Atomics.notify(this.ctrl, 0, 1);
      const wait = Atomics.waitAsync(this.ctrl, 0, STATE_SHUTDOWN, 3000);
      if (wait.async) await wait.value;
    } catch {}
    const pid = Atomics.load(this.ctrl, 2);
    if (pid > 0) {
      try { process.kill(pid); } catch {}
      Atomics.store(this.ctrl, 2, 0);
    }
    await this.worker.terminate().catch(() => {});
  }

  forceKillChildOnExit() {
    const pid = Atomics.load(this.ctrl, 2);
    if (pid > 0) {
      try { process.kill(pid); } catch {}
      Atomics.store(this.ctrl, 2, 0);
    }
  }
}

function uriToVirtualPath(uri) {
  if (typeof uri !== 'string' || uri.length === 0) return '/src/main.ts';
  if (uri.startsWith('tsfg-pkg:///')) {
    return `/__tpkg__/${uri.slice('tsfg-pkg:///'.length)}`;
  }
  if (uri.startsWith('file://')) {
    try {
      // Handle POSIX-style `file:///game/main.ts` as `/game/main.ts` and Windows `file:///E:/a/b.ts` as `E:/a/b.ts`
      const url = new URL(uri);
      const pathname = decodeURIComponent(url.pathname);
      if (/^\/[A-Za-z]:\//.test(pathname)) {
        return pathname.slice(1);
      }
      if (pathname.startsWith('/')) return pathname;
      return '/' + pathname;
    } catch {
      return fileURLToPath(uri).replaceAll('\\', '/');
    }
  }
  const normalized = uri.replaceAll('\\', '/');
  if (/^[A-Za-z]:\//.test(normalized) || normalized.startsWith('/')) return normalized;
  return `/${normalized}`;
}

function applyIncrementalChanges(text, changes) {
  let cur = text;
  for (const ch of changes) {
    if (!ch.range) {
      cur = ch.text;
      continue;
    }
    const lines = cur.split('\n');
    const sLine = ch.range.start.line;
    const sChar = ch.range.start.character;
    const eLine = ch.range.end.line;
    const eChar = ch.range.end.character;
    const prefix = (lines[sLine] ?? '').slice(0, sChar);
    const suffix = (lines[eLine] ?? '').slice(eChar);
    lines.splice(sLine, eLine - sLine + 1, prefix + ch.text + suffix);
    cur = lines.join('\n');
  }
  return cur;
}

/**
 * Convert exported `.d.ts` declarations into ambient script declarations so bare references
 * (without explicit `import`) resolve via Go TypeScript 7.0.2 alongside `declare module "<pkg>"`.
 */
function makeAmbientDeclarationTwin(dtsText) {
  return dtsText
    .replace(/^(\s*)export\s+declare\s+/gm, '$1declare ')
    .replace(/^(\s*)export\s+(interface|type|class|enum|function|const|let|var)\s+/gm, '$1declare $2 ')
    .replace(/^(\s*)declare\s+(interface|type)\s+/gm, '$1$2 ');
}

function collectCallableSymbols(symbols, out = []) {
  for (const sym of symbols ?? []) {
    if (!sym || typeof sym !== 'object') continue;
    // LSP SymbolKind: 12 = Function, 6 = Method
    if (sym.kind === 12 || sym.kind === 6) {
      out.push(sym);
    }
    if (Array.isArray(sym.children) && sym.children.length > 0) {
      collectCallableSymbols(sym.children, out);
    }
  }
  return out;
}

function rangesOverlap(a, b) {
  if (!a?.start || !a?.end || !b?.start || !b?.end) return false;
  if (a.end.line < b.start.line || b.end.line < a.start.line) return false;
  return true;
}

function buildCodeLensItem(doc, sym, hoverText) {
  const effMatch = typeof hoverText === 'string' ? hoverText.match(/(?:^|\n)Effects:\s*([^\n]+)/i) : null;
  const effectsSummary = effMatch ? effMatch[1].trim() : 'pure';
  const isGpuKernel = typeof hoverText === 'string' && /@gpu_kernel\b/.test(hoverText);
  const isEcsSystem = typeof hoverText === 'string' && /@system\b/.test(hoverText);

  const hotReloadDiags = (doc.diagnostics ?? []).filter((d) => {
    const code = String(d?.code ?? '');
    if (!code.startsWith('r09-hot-reload')) return false;
    return rangesOverlap(d.range, sym.range) || String(d.message ?? '').includes(sym.name);
  });

  const hotReloadCompatible = hotReloadDiags.length === 0;
  let hotReloadStatus = 'hot-reload: compatible';
  if (!hotReloadCompatible) {
    const codes = [...new Set(hotReloadDiags.map((d) => String(d.code)))].join(', ');
    hotReloadStatus = `hot-reload: incompatible (${codes})`;
  } else if (isGpuKernel) {
    hotReloadStatus = 'hot-reload: gpu-pipeline';
  } else if (isEcsSystem) {
    hotReloadStatus = 'hot-reload: compatible (ecs-system)';
  }

  return {
    range: sym.range,
    command: {
      title: `tsfg effects: ${effectsSummary} | ${hotReloadStatus}`,
      command: 'tsfg.inspectBytecode',
      arguments: [doc.uri, sym.name],
    },
    data: {
      symbol: sym.name,
      effectsSummary,
      hotReloadCompatible,
      hotReloadStatus,
    },
  };
}

export class TsfgLspServer {
  constructor(opts = {}) {
    this.frontendExe = resolveFrontendExe(opts.frontendExe);
    this.documents = new Map(); // uri -> { uri, vpath, text, diagnostics, signatures }
    this.packages = new Map(); // pkgName -> { uri, vpath, modVpath, ambientText, moduleText }
    this.vpathToUri = new Map(); // normalized vpath -> client URI
    this.initialized = false;
    this.shutdownRequested = false;
    this._bridge = null;
    this._asyncQueue = Promise.resolve();
    /** @type {Promise<number> | null} */
    this.closed = null;
  }

  _ensureBridge() {
    if (!this._bridge || this._bridge.closed) {
      this._bridge = new PersistentGoLspBridge(this.frontendExe);
    }
    return this._bridge;
  }

  get backendPid() {
    return this._bridge ? this._bridge.pid : 0;
  }

  get backendRequestCount() {
    return this._bridge ? this._bridge.requestCount : 0;
  }

  /** Register declarations from a loaded precompiled `.tpkg` so cross-package hover/definition/completion work via Go TypeScript 7.0.2! */
  registerPackageDeclarations(pkgName, dtsText) {
    const safeName = String(pkgName).replace(/[^A-Za-z0-9_.-]/g, '_');
    const uri = `tsfg-pkg:///${safeName}.d.ts`;
    const vpath = `/__tpkg__/${safeName}.d.ts`;
    const modVpath = `/__tpkg__/${safeName}.mod.d.ts`;
    const hasDeclareModule = /\bdeclare\s+module\s+['"]/.test(dtsText);
    const ambientText = hasDeclareModule ? dtsText : makeAmbientDeclarationTwin(dtsText);
    const moduleText = hasDeclareModule
      ? null
      : `declare module ${JSON.stringify(pkgName)} {\n${dtsText}\n}\n`;

    this.packages.set(pkgName, { uri, vpath, modVpath, ambientText, moduleText });
    this.vpathToUri.set(vpath.toLowerCase(), uri);
    this.vpathToUri.set(modVpath.toLowerCase(), uri);
  }

  _buildFilesMap() {
    const files = {};
    for (const doc of this.documents.values()) {
      files[doc.vpath] = doc.text;
    }
    for (const pkg of this.packages.values()) {
      files[pkg.vpath] = pkg.ambientText;
      if (pkg.moduleText) files[pkg.modVpath] = pkg.moduleText;
    }
    return files;
  }

  _mapVpathToUri(vpath, fallbackUri = null) {
    if (!vpath) return fallbackUri;
    const norm = vpath.replaceAll('\\', '/');
    const mapped = this.vpathToUri.get(norm.toLowerCase());
    if (mapped) return mapped;
    if (norm.startsWith('/__tpkg__/')) {
      const fname = norm.slice('/__tpkg__/'.length).replace(/\.mod\.d\.ts$/, '.d.ts');
      return `tsfg-pkg:///${fname}`;
    }
    if (/^[A-Za-z]:\//.test(norm)) {
      return `file:///${norm}`;
    }
    return `file://${norm.startsWith('/') ? norm : '/' + norm}`;
  }

  _buildBackendPayload(msg) {
    const { method, params } = msg;
    if (method === 'textDocument/didOpen') {
      const { uri, text } = params.textDocument;
      const vpath = uriToVirtualPath(uri);
      this.vpathToUri.set(vpath.toLowerCase(), uri);
      this.documents.set(uri, { uri, vpath, text, diagnostics: [], signatures: {} });
      return {
        kind: 'didOpen',
        uri,
        req: { action: 'diagnostics', file: vpath, files: this._buildFilesMap() },
      };
    }

    if (method === 'textDocument/didChange') {
      const uri = params.textDocument.uri;
      const prev = this.documents.get(uri);
      const vpath = prev?.vpath ?? uriToVirtualPath(uri);
      this.vpathToUri.set(vpath.toLowerCase(), uri);
      const text = applyIncrementalChanges(prev?.text ?? '', params.contentChanges ?? []);
      const prevSignatures = prev?.signatures && Object.keys(prev.signatures).length > 0 ? prev.signatures : undefined;
      this.documents.set(uri, { uri, vpath, text, diagnostics: [], signatures: prev?.signatures ?? {} });
      return {
        kind: 'didChange',
        uri,
        req: {
          action: 'diagnostics',
          file: vpath,
          files: this._buildFilesMap(),
          ...(prevSignatures ? { prevSignatures } : {}),
        },
      };
    }

    if (method === 'textDocument/hover') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: null } };
      return {
        kind: 'hover',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'hover',
          file: doc.vpath,
          files: this._buildFilesMap(),
          line: params.position.line,
          character: params.position.character,
        },
      };
    }

    if (method === 'textDocument/definition') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: null } };
      return {
        kind: 'definition',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'definition',
          file: doc.vpath,
          files: this._buildFilesMap(),
          line: params.position.line,
          character: params.position.character,
        },
      };
    }

    if (method === 'textDocument/completion') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: { isIncomplete: false, items: [] } } };
      return {
        kind: 'completion',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'completion',
          file: doc.vpath,
          files: this._buildFilesMap(),
          line: params.position?.line ?? 0,
          character: params.position?.character ?? 0,
        },
      };
    }

    if (method === 'textDocument/documentSymbol') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: [] } };
      return {
        kind: 'documentSymbol',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'documentSymbol',
          file: doc.vpath,
          files: this._buildFilesMap(),
        },
      };
    }

    if (method === 'textDocument/signatureHelp') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: null } };
      return {
        kind: 'signatureHelp',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'signatureHelp',
          file: doc.vpath,
          files: this._buildFilesMap(),
          line: params.position.line,
          character: params.position.character,
        },
      };
    }

    if (method === 'textDocument/references') {
      const doc = this.documents.get(params.textDocument.uri);
      if (!doc) return { kind: 'immediate', reply: { id: msg.id, jsonrpc: '2.0', result: [] } };
      return {
        kind: 'references',
        id: msg.id,
        uri: doc.uri,
        req: {
          action: 'references',
          file: doc.vpath,
          files: this._buildFilesMap(),
          line: params.position.line,
          character: params.position.character,
        },
      };
    }

    return null;
  }

  _formatBackendReply(plan, resp) {
    if (plan.kind === 'didOpen' || plan.kind === 'didChange') {
      const diagnostics = (resp?.diagnostics ?? []).map((d) => ({
        code: d.code,
        ...(d.ruleId ? { ruleId: d.ruleId } : {}),
        message: d.message,
        range: d.range,
        severity: d.severity ?? 1,
        source: d.source ?? 'tsfg-lsp',
      }));
      const doc = this.documents.get(plan.uri);
      if (doc) {
        doc.diagnostics = diagnostics;
        if (resp?.signatures && Object.keys(resp.signatures).length > 0) {
          doc.signatures = resp.signatures;
        }
      }
      return {
        jsonrpc: '2.0',
        method: 'textDocument/publishDiagnostics',
        params: { uri: plan.uri, diagnostics },
      };
    }

    if (plan.kind === 'hover') {
      const h = resp?.hover;
      if (!h) return { id: plan.id, jsonrpc: '2.0', result: null };
      return {
        id: plan.id,
        jsonrpc: '2.0',
        result: {
          contents: { kind: 'markdown', value: h.contents },
          ...(h.range ? { range: h.range } : {}),
        },
      };
    }

    if (plan.kind === 'definition') {
      const d = resp?.definition;
      if (!d) return { id: plan.id, jsonrpc: '2.0', result: null };
      return {
        id: plan.id,
        jsonrpc: '2.0',
        result: {
          uri: this._mapVpathToUri(d.file, plan.uri),
          range: d.range,
        },
      };
    }

    if (plan.kind === 'completion') {
      return {
        id: plan.id,
        jsonrpc: '2.0',
        result: {
          isIncomplete: false,
          items: resp?.completions ?? [],
        },
      };
    }

    if (plan.kind === 'documentSymbol') {
      return {
        id: plan.id,
        jsonrpc: '2.0',
        result: resp?.symbols ?? [],
      };
    }

    if (plan.kind === 'signatureHelp') {
      return {
        id: plan.id,
        jsonrpc: '2.0',
        result: resp?.signatureHelp ?? null,
      };
    }

    if (plan.kind === 'references') {
      const refs = (resp?.references ?? []).map((r) => ({
        uri: this._mapVpathToUri(r.file, plan.uri),
        range: r.range,
      }));
      return { id: plan.id, jsonrpc: '2.0', result: refs };
    }

    return { id: plan.id, jsonrpc: '2.0', result: null };
  }

  _handleLifecycleMessage(msg) {
    const { id, method, params } = msg;
    if (method === 'initialize') {
      this.initialized = true;
      this._ensureBridge();
      return {
        handled: true,
        reply: {
          id,
          jsonrpc: '2.0',
          result: {
            capabilities: {
              codeLensProvider: { resolveProvider: false },
              completionProvider: { triggerCharacters: ['@', '.', '<'] },
              definitionProvider: true,
              documentSymbolProvider: true,
              hoverProvider: true,
              referencesProvider: true,
              signatureHelpProvider: { triggerCharacters: ['(', ','] },
              textDocumentSync: 2,
            },
            serverInfo: { name: 'tsfg-lsp', version: '2.0.0' },
          },
        },
      };
    }

    if (method === 'initialized' || method === 'textDocument/didSave') {
      return { handled: true, reply: null };
    }

    if (method === 'textDocument/didClose') {
      const uri = params.textDocument.uri;
      const prev = this.documents.get(uri);
      if (prev) this.vpathToUri.delete(prev.vpath.toLowerCase());
      this.documents.delete(uri);
      return {
        handled: true,
        reply: {
          jsonrpc: '2.0',
          method: 'textDocument/publishDiagnostics',
          params: { uri, diagnostics: [] },
        },
      };
    }

    if (method === 'shutdown') {
      this.shutdownRequested = true;
      return { handled: true, shutdown: true, reply: { id, jsonrpc: '2.0', result: null } };
    }

    if (method === 'exit') {
      return { handled: true, shutdown: true, reply: null };
    }

    return { handled: false };
  }

  /**
   * Synchronous programmatic JSON-RPC handler (preserves 100% API compatibility with existing callers)
   * communicating with the persistent `tsfg-frontend.exe --tsfg-lsp-v1 --serve` child process.
   */
  handleMessage(msg) {
    const life = this._handleLifecycleMessage(msg);
    if (life.handled) {
      if (life.shutdown) this.close();
      return life.reply;
    }

    if (msg.method === 'textDocument/codeLens') {
      const doc = this.documents.get(msg.params?.textDocument?.uri);
      if (!doc) return { id: msg.id, jsonrpc: '2.0', result: [] };
      const bridge = this._ensureBridge();
      const files = this._buildFilesMap();
      const symResp = bridge.requestSync({ action: 'documentSymbol', file: doc.vpath, files });
      if (symResp?.status === 'error') {
        return { id: msg.id, jsonrpc: '2.0', result: [] };
      }
      const callables = collectCallableSymbols(symResp?.symbols ?? []);
      const lenses = [];
      for (const sym of callables) {
        const pos = sym.selectionRange?.start ?? sym.range?.start ?? { line: 0, character: 0 };
        const hovResp = bridge.requestSync({
          action: 'hover',
          file: doc.vpath,
          files,
          line: pos.line,
          character: pos.character,
        });
        lenses.push(buildCodeLensItem(doc, sym, hovResp?.hover?.contents ?? ''));
      }
      return { id: msg.id, jsonrpc: '2.0', result: lenses };
    }

    const plan = this._buildBackendPayload(msg);
    if (!plan) {
      return {
        id: msg.id,
        jsonrpc: '2.0',
        error: { code: -32601, message: `Method not found: ${msg.method}` },
      };
    }
    if (plan.kind === 'immediate') return plan.reply;

    const bridge = this._ensureBridge();
    const resp = bridge.requestSync(plan.req);
    if (resp?.status === 'error') {
      if (plan.id !== undefined) {
        return { id: plan.id, jsonrpc: '2.0', error: { code: -32603, message: resp.error ?? 'tsfg-frontend LSP error' } };
      }
      return { jsonrpc: '2.0', method: 'textDocument/publishDiagnostics', params: { uri: plan.uri, diagnostics: [] } };
    }
    return this._formatBackendReply(plan, resp);
  }

  /**
   * Asynchronous non-blocking JSON-RPC handler for stdio LSP servers and async clients.
   */
  handleMessageAsync(msg) {
    const run = async () => {
      const life = this._handleLifecycleMessage(msg);
      if (life.handled) {
        if (life.shutdown) await this.closeAsync();
        return life.reply;
      }

      if (msg.method === 'textDocument/codeLens') {
        const doc = this.documents.get(msg.params?.textDocument?.uri);
        if (!doc) return { id: msg.id, jsonrpc: '2.0', result: [] };
        const bridge = this._ensureBridge();
        const files = this._buildFilesMap();
        const symResp = await bridge.requestAsync({ action: 'documentSymbol', file: doc.vpath, files });
        if (symResp?.status === 'error') {
          return { id: msg.id, jsonrpc: '2.0', result: [] };
        }
        const callables = collectCallableSymbols(symResp?.symbols ?? []);
        const lenses = [];
        for (const sym of callables) {
          const pos = sym.selectionRange?.start ?? sym.range?.start ?? { line: 0, character: 0 };
          const hovResp = await bridge.requestAsync({
            action: 'hover',
            file: doc.vpath,
            files,
            line: pos.line,
            character: pos.character,
          });
          lenses.push(buildCodeLensItem(doc, sym, hovResp?.hover?.contents ?? ''));
        }
        return { id: msg.id, jsonrpc: '2.0', result: lenses };
      }

      const plan = this._buildBackendPayload(msg);
      if (!plan) {
        return {
          id: msg.id,
          jsonrpc: '2.0',
          error: { code: -32601, message: `Method not found: ${msg.method}` },
        };
      }
      if (plan.kind === 'immediate') return plan.reply;

      const bridge = this._ensureBridge();
      const resp = await bridge.requestAsync(plan.req);
      if (resp?.status === 'error') {
        if (plan.id !== undefined) {
          return { id: plan.id, jsonrpc: '2.0', error: { code: -32603, message: resp.error ?? 'tsfg-frontend LSP error' } };
        }
        return { jsonrpc: '2.0', method: 'textDocument/publishDiagnostics', params: { uri: plan.uri, diagnostics: [] } };
      }
      return this._formatBackendReply(plan, resp);
    };
    const next = this._asyncQueue.then(run, run);
    this._asyncQueue = next.then(() => {}, () => {});
    return next;
  }

  close() {
    if (this._bridge) {
      this._bridge.closeSync();
      this._bridge = null;
    }
  }

  async closeAsync() {
    if (this._bridge) {
      const b = this._bridge;
      this._bridge = null;
      await b.closeAsync();
    }
  }
}

/**
 * Analyze a single tsfg document through the official Go TypeScript 7.0.2 frontend
 * (`tsfg-frontend.exe --tsfg-lsp-v1 --serve`).
 */
export function analyzeTsfgDocument(uri, text, prevSignatures = null) {
  const srv = new TsfgLspServer();
  try {
    const vpath = uriToVirtualPath(uri);
    const bridge = srv._ensureBridge();
    const diagResp = bridge.requestSync({
      action: 'diagnostics',
      file: vpath,
      files: { [vpath]: text },
      ...(prevSignatures ? { prevSignatures } : {}),
    });
    const symResp = bridge.requestSync({
      action: 'documentSymbol',
      file: vpath,
      files: { [vpath]: text },
    });
    const symbols = new Map();
    for (const s of symResp?.symbols ?? []) {
      symbols.set(s.name, {
        name: s.name,
        detail: s.detail ?? s.name,
        lspKind: s.kind,
        line: s.selectionRange?.start?.line ?? s.range?.start?.line ?? 0,
        col: s.selectionRange?.start?.character ?? s.range?.start?.character ?? 0,
        uri,
      });
    }
    return {
      diagnostics: diagResp?.diagnostics ?? [],
      signatures: diagResp?.signatures ?? {},
      symbols,
      uri,
    };
  } finally {
    srv.close();
  }
}

/** Encode a JSON-RPC message using standard LSP Content-Length framing. */
export function encodeLspFrame(obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  return Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, 'ascii'), body]);
}

/** Decode all complete LSP frames from a Buffer. */
export function decodeLspFrames(buf) {
  const messages = [];
  let offset = 0;
  while (offset < buf.length) {
    const hdrEnd = buf.indexOf('\r\n\r\n', offset);
    if (hdrEnd < 0) break;
    const hdr = buf.subarray(offset, hdrEnd).toString('ascii');
    const m = hdr.match(/Content-Length:\s*(\d+)/i);
    if (!m) break;
    const len = Number(m[1]);
    const bodyStart = hdrEnd + 4;
    if (bodyStart + len > buf.length) break;
    messages.push(JSON.parse(buf.subarray(bodyStart, bodyStart + len).toString('utf8')));
    offset = bodyStart + len;
  }
  return messages;
}

/** Run `tsfg-lsp` as a live Content-Length framed JSON-RPC 2.0 server over stdio. */
export function startLspStdioServer(opts = {}) {
  const server = new TsfgLspServer(opts);
  let buf = Buffer.alloc(0);
  let processing = Promise.resolve();

  process.stdin.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    const msgs = [];
    while (true) {
      const hdrEnd = buf.indexOf('\r\n\r\n');
      if (hdrEnd < 0) break;
      const m = buf.subarray(0, hdrEnd).toString('ascii').match(/Content-Length:\s*(\d+)/i);
      if (!m) break;
      const len = Number(m[1]);
      if (buf.length < hdrEnd + 4 + len) break;
      msgs.push(JSON.parse(buf.subarray(hdrEnd + 4, hdrEnd + 4 + len).toString('utf8')));
      buf = buf.subarray(hdrEnd + 4 + len);
    }

    for (const msg of msgs) {
      processing = processing.then(async () => {
        const reply = await server.handleMessageAsync(msg);
        if (reply) process.stdout.write(encodeLspFrame(reply));
        if (msg.method === 'exit') {
          await server.closeAsync();
          process.exit(server.shutdownRequested ? 0 : 1);
        }
      });
    }
  });

  let resolveClosed;
  const closed = new Promise((r) => { resolveClosed = r; });

  process.stdin.on('end', () => {
    processing.finally(async () => {
      await server.closeAsync();
      resolveClosed(0);
    });
  });

  server.closed = closed;
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  startLspStdioServer();
}
