// SPDX-License-Identifier: MIT
// Persistent stdio Content-Length JSON-RPC 2.0 LSP Client.
// Launch order: native `tsfgc lsp` (SDK `bin/tsfgc(.exe)`) -> native `tsfg-frontend --lsp`
// -> legacy Node `tooling/tsfgc.mjs lsp` relay (retained until the N8 SDK cutover).
// Zero third-party npm dependencies; handles document sync, live DiagnosticCollection,
// Hover/Definition/Completion/CodeLens providers, and exponential-backoff reconnect on crash.
'use strict';

const { spawn } = require('node:child_process');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');

/**
 * Resolve how to invoke `tsfgc` cleanly with direct stdio pipes (avoiding cmd.exe wrapper
 * buffering/quoting issues when sibling `tooling/tsfgc.mjs` is present).
 * @param {string} tsfgcPath
 * @param {string[]} subArgs
 * @param {string} [extensionDir]
 */
function resolveTsfgcSpawn(tsfgcPath, subArgs, extensionDir = __dirname) {
  const raw = typeof tsfgcPath === 'string' && tsfgcPath.trim() ? tsfgcPath.trim() : 'tsfgc';
  const ext = path.extname(raw).toLowerCase();

  if (ext === '.mjs' || ext === '.cjs' || ext === '.js') {
    return { command: process.execPath, args: [path.resolve(raw), ...subArgs] };
  }

  if (ext === '.cmd' || ext === '.bat') {
    const absCmd = path.resolve(raw);
    const rootGuess = path.resolve(path.dirname(absCmd), '..');
    const tsfgcMjs = path.join(rootGuess, 'tooling', 'tsfgc.mjs');
    if (fs.existsSync(tsfgcMjs)) {
      const portableNode = path.join(rootGuess, 'toolchain', 'node', 'node.exe');
      const nodeBin = fs.existsSync(portableNode) ? portableNode : process.execPath;
      return { command: nodeBin, args: [tsfgcMjs, ...subArgs] };
    }
    if (process.platform === 'win32') {
      return { command: process.env.ComSpec || 'cmd.exe', args: ['/d', '/s', '/c', absCmd, ...subArgs] };
    }
  }

  if (raw === 'tsfgc') {
    const localMjs = path.resolve(extensionDir, '..', 'tsfgc.mjs');
    if (fs.existsSync(localMjs)) {
      return { command: process.execPath, args: [localMjs, ...subArgs] };
    }
  }

  return { command: raw, args: [...subArgs] };
}

const LEGACY_SCRIPT_EXTENSIONS = new Set(['.mjs', '.cjs', '.js', '.cmd', '.bat']);

function nativeExecutableName(base, platform) {
  return platform === 'win32' ? `${base}.exe` : base;
}

function trimmedSetting(value) {
  return typeof value === 'string' ? value.trim() : '';
}

/**
 * Resolve the stdio language server process for the extension.
 *
 * Resolution order:
 *   1. Explicit `tsfg.tsfgcPath` (native executable -> `tsfgc lsp`; `.mjs`/`.cmd` -> legacy relay).
 *   2. Explicit `tsfg.frontendPath` -> `tsfg-frontend --lsp`.
 *   3. SDK `bin/tsfgc(.exe)` -> `tsfgc lsp`.
 *   4. SDK `bin/tsfg-frontend(.exe)` -> `tsfg-frontend --lsp`.
 *   5. `TSFG_FRONTEND_EXE` environment override -> `tsfg-frontend --lsp`.
 *   6. Legacy Node relay (`tooling/tsfgc.mjs lsp` -> `tooling/lsp/tsfg-lsp.mjs`).
 *
 * @param {{
 *   tsfgcPath?: string,
 *   frontendPath?: string,
 *   sdkRoot?: string,
 *   extensionDir?: string,
 *   env?: NodeJS.ProcessEnv,
 *   platform?: NodeJS.Platform,
 *   exists?: (p: string) => boolean,
 * }} [options]
 * @returns {{ command: string, args: string[], mode: 'tsfgc-native' | 'frontend-native' | 'legacy-node' }}
 */
function resolveLspSpawn(options = {}) {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const extensionDir = options.extensionDir ?? __dirname;
  const sdkRoot = options.sdkRoot ?? path.resolve(extensionDir, '..', '..');
  const exists = options.exists ?? fs.existsSync;

  const configuredTsfgc = trimmedSetting(options.tsfgcPath);
  if (configuredTsfgc && configuredTsfgc !== 'tsfgc') {
    if (LEGACY_SCRIPT_EXTENSIONS.has(path.extname(configuredTsfgc).toLowerCase())) {
      return { ...resolveTsfgcSpawn(configuredTsfgc, ['lsp'], extensionDir), mode: 'legacy-node' };
    }
    return { command: configuredTsfgc, args: ['lsp'], mode: 'tsfgc-native' };
  }

  const configuredFrontend = trimmedSetting(options.frontendPath);
  if (configuredFrontend) {
    return { command: configuredFrontend, args: ['--lsp'], mode: 'frontend-native' };
  }

  const sdkTsfgc = path.join(sdkRoot, 'bin', nativeExecutableName('tsfgc', platform));
  if (exists(sdkTsfgc)) {
    return { command: sdkTsfgc, args: ['lsp'], mode: 'tsfgc-native' };
  }

  const sdkFrontend = path.join(sdkRoot, 'bin', nativeExecutableName('tsfg-frontend', platform));
  if (exists(sdkFrontend)) {
    return { command: sdkFrontend, args: ['--lsp'], mode: 'frontend-native' };
  }

  const envFrontend = trimmedSetting(env.TSFG_FRONTEND_EXE);
  if (envFrontend && exists(envFrontend)) {
    return { command: envFrontend, args: ['--lsp'], mode: 'frontend-native' };
  }

  return { ...resolveTsfgcSpawn('tsfgc', ['lsp'], extensionDir), mode: 'legacy-node' };
}

/**
 * Encode a JSON-RPC 2.0 object into an LSP Content-Length framed Buffer.
 * @param {object} payload
 * @returns {Buffer}
 */
function encodeJsonRpcFrame(payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, 'ascii');
  return Buffer.concat([header, body]);
}

/**
 * Stateful incremental Content-Length framed JSON-RPC 2.0 stream reader.
 */
class JsonRpcFrameReader {
  constructor() {
    this._buffer = Buffer.alloc(0);
  }

  /**
   * Append incoming bytes and extract all complete JSON-RPC messages.
   * @param {Buffer|Uint8Array|string} chunk
   * @returns {any[]}
   */
  push(chunk) {
    const part = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    this._buffer = this._buffer.length === 0 ? part : Buffer.concat([this._buffer, part]);
    const messages = [];

    while (this._buffer.length > 0) {
      const hdrEnd = this._buffer.indexOf('\r\n\r\n');
      if (hdrEnd < 0) break;
      const hdrText = this._buffer.subarray(0, hdrEnd).toString('ascii');
      const match = hdrText.match(/Content-Length:\s*(\d+)/i);
      if (!match) {
        // Discard malformed header preamble up to delimiter
        this._buffer = this._buffer.subarray(hdrEnd + 4);
        continue;
      }
      const contentLen = Number.parseInt(match[1], 10);
      const bodyStart = hdrEnd + 4;
      if (this._buffer.length < bodyStart + contentLen) break;
      const bodySlice = this._buffer.subarray(bodyStart, bodyStart + contentLen).toString('utf8');
      this._buffer = this._buffer.subarray(bodyStart + contentLen);
      messages.push(JSON.parse(bodySlice));
    }

    return messages;
  }

  reset() {
    this._buffer = Buffer.alloc(0);
  }
}

function toVsCodeRange(vscode, range) {
  const sLine = Number(range?.start?.line ?? 0);
  const sChar = Number(range?.start?.character ?? 0);
  const eLine = Number(range?.end?.line ?? sLine);
  const eChar = Number(range?.end?.character ?? sChar);
  return new vscode.Range(
    new vscode.Position(sLine, sChar),
    new vscode.Position(eLine, eChar),
  );
}

function toVsCodeSeverity(vscode, lspSeverity) {
  const sev = vscode.DiagnosticSeverity || { Error: 0, Warning: 1, Information: 2, Hint: 3 };
  switch (lspSeverity) {
    case 1: return sev.Error;
    case 2: return sev.Warning;
    case 3: return sev.Information;
    case 4: return sev.Hint;
    default: return sev.Error;
  }
}

function toVsCodeCompletionKind(vscode, lspKind) {
  const ck = vscode.CompletionItemKind || {};
  const map = {
    1: ck.Text ?? 0,
    2: ck.Method ?? 1,
    3: ck.Function ?? 2,
    4: ck.Constructor ?? 3,
    5: ck.Field ?? 4,
    6: ck.Variable ?? 5,
    7: ck.Class ?? 6,
    8: ck.Interface ?? 7,
    9: ck.Module ?? 8,
    10: ck.Property ?? 9,
    14: ck.Keyword ?? 13,
    21: ck.Constant ?? 20,
    22: ck.Struct ?? 21,
  };
  return map[lspKind] ?? ck.Text ?? 0;
}

class TsfgLspClient extends EventEmitter {
  /**
   * @param {any} vscode
   * @param {{
   *   tsfgcPath?: string,
   *   frontendPath?: string,
   *   sdkRoot?: string,
   *   workspaceRoot?: string,
   *   enableCodeLens?: boolean,
   *   maxReconnectAttempts?: number,
   *   baseReconnectDelayMs?: number,
   *   maxReconnectDelayMs?: number,
   *   requestTimeoutMs?: number,
   *   outputChannel?: any,
   *   env?: NodeJS.ProcessEnv,
   * }} [options]
   */
  constructor(vscode, options = {}) {
    super();
    this.vscode = vscode;
    this.tsfgcPath = options.tsfgcPath || 'tsfgc';
    this.frontendPath = options.frontendPath || '';
    this.sdkRoot = options.sdkRoot;
    this.launch = null;
    this.workspaceRoot = options.workspaceRoot || process.cwd();
    this.enableCodeLens = options.enableCodeLens !== false;
    this.enableInlayHints = options.enableInlayHints !== false;
    this.enableQuickFixes = options.enableQuickFixes !== false;
    this.maxReconnectAttempts = options.maxReconnectAttempts ?? 5;
    this.baseReconnectDelayMs = options.baseReconnectDelayMs ?? 250;
    this.maxReconnectDelayMs = options.maxReconnectDelayMs ?? 8000;
    this.requestTimeoutMs = options.requestTimeoutMs ?? 15000;
    this.outputChannel = options.outputChannel || null;
    this.env = options.env || process.env;

    this.diagnostics = vscode.languages.createDiagnosticCollection('tsfg');
    this._codeLensEmitter = new vscode.EventEmitter();
    this.onDidChangeCodeLenses = this._codeLensEmitter.event;

    this._child = null;
    this._reader = new JsonRpcFrameReader();
    this._nextId = 1;
    this._pending = new Map();
    this._openDocuments = new Map();
    this._lastDiagnostics = new Map();
    this._callHierarchyRawItems = new WeakMap();
    this._disposables = [];
    this._reconnectTimer = null;
    this._reconnectAttempts = 0;
    this._startPromise = null;
    this._ready = false;
    this._stopping = false;
    this._disposed = false;
    this.serverCapabilities = null;
    this.serverInfo = null;
  }

  get isRunning() {
    return Boolean(this._child && this._child.exitCode === null && !this._child.killed);
  }

  get pid() {
    return this._child?.pid ?? 0;
  }

  get reconnectAttempts() {
    return this._reconnectAttempts;
  }

  _log(msg) {
    if (this.outputChannel && typeof this.outputChannel.appendLine === 'function') {
      this.outputChannel.appendLine(`[tsfg-lsp] ${msg}`);
    }
  }

  /**
   * Spawn persistent `tsfgc lsp`, complete LSP `initialize`/`initialized`, and sync open documents.
   */
  async start() {
    if (this._disposed) throw new Error('tsfg-lsp client has been disposed');
    if (this._ready && this.isRunning) return this.serverCapabilities;
    if (this._startPromise) return this._startPromise;

    this._stopping = false;
    this._startPromise = this._startInternal();
    try {
      return await this._startPromise;
    } finally {
      this._startPromise = null;
    }
  }

  async _startInternal() {
    this._reader.reset();
    const spec = resolveLspSpawn({
      tsfgcPath: this.tsfgcPath,
      frontendPath: this.frontendPath,
      sdkRoot: this.sdkRoot,
      env: this.env,
    });
    this.launch = spec;
    this._log(`spawning [${spec.mode}] ${spec.command} ${spec.args.join(' ')}`);

    const child = spawn(spec.command, spec.args, {
      cwd: this.workspaceRoot,
      env: this.env,
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true,
    });
    this._child = child;

    child.stdout.on('data', (chunk) => {
      try {
        const messages = this._reader.push(chunk);
        for (const msg of messages) {
          this._handleIncomingMessage(msg);
        }
      } catch (err) {
        this._log(`frame decode error: ${err?.message ?? err}`);
      }
    });

    child.stderr.on('data', (chunk) => {
      const text = chunk.toString('utf8').trim();
      if (text) this._log(`stderr: ${text}`);
    });

    child.on('error', (err) => {
      this._log(`process error: ${err?.message ?? err}`);
      this._handleChildClosed(child, -1);
    });

    child.on('exit', (code, signal) => {
      this._log(`process exited (code=${code}, signal=${signal})`);
      this._handleChildClosed(child, code);
    });

    const initResult = await this.sendRequest('initialize', {
      processId: process.pid,
      rootUri: this.vscode.Uri.file(this.workspaceRoot).toString(),
      capabilities: {
        textDocument: {
          synchronization: { didSave: true },
          hover: { contentFormat: ['markdown', 'plaintext'] },
          completion: { completionItem: { snippetSupport: false } },
          definition: { linkSupport: false },
          references: {},
          rename: { prepareSupport: true },
          callHierarchy: {},
          semanticTokens: {
            requests: { full: true },
            tokenTypes: [
              'namespace', 'type', 'class', 'enum', 'interface', 'struct',
              'typeParameter', 'parameter', 'variable', 'property', 'enumMember',
              'function', 'method', 'decorator',
            ],
            tokenModifiers: ['declaration', 'readonly', 'static', 'modification', 'defaultLibrary'],
            formats: ['relative'],
          },
          inlayHint: {},
          codeAction: {
            codeActionLiteralSupport: {
              codeActionKind: { valueSet: ['quickfix'] },
            },
          },
          codeLens: {},
          publishDiagnostics: {},
        },
      },
      clientInfo: { name: 'tsfg-vscode', version: '1.1.0' },
    });

    this.serverCapabilities = initResult?.capabilities ?? {};
    this.serverInfo = initResult?.serverInfo ?? null;
    this._ready = true;
    this._reconnectAttempts = 0;

    this.sendNotification('initialized', {});

    for (const docState of this._openDocuments.values()) {
      this.sendNotification('textDocument/didOpen', {
        textDocument: {
          uri: docState.uri,
          languageId: docState.languageId,
          version: docState.version,
          text: docState.text,
        },
      });
    }

    this.emit('ready', { pid: this.pid, capabilities: this.serverCapabilities, serverInfo: this.serverInfo });
    return this.serverCapabilities;
  }

  _handleChildClosed(closedChild, exitCode) {
    if (this._child !== closedChild) return;
    this._child = null;
    this._ready = false;

    for (const [id, entry] of this._pending.entries()) {
      clearTimeout(entry.timer);
      entry.reject(new Error(`tsfg-lsp exited unexpectedly (code=${exitCode}) while awaiting request #${id}`));
    }
    this._pending.clear();
    this.emit('exit', { code: exitCode });

    if (this._stopping || this._disposed) return;
    if (this._reconnectAttempts >= this.maxReconnectAttempts) {
      this._log(`max reconnect attempts (${this.maxReconnectAttempts}) reached`);
      this.emit('reconnect-exhausted', { attempts: this._reconnectAttempts });
      return;
    }

    this._reconnectAttempts += 1;
    const delayMs = Math.min(
      this.maxReconnectDelayMs,
      this.baseReconnectDelayMs * Math.pow(2, this._reconnectAttempts - 1),
    );
    this._log(`scheduling reconnect #${this._reconnectAttempts} in ${delayMs}ms`);
    this.emit('reconnect-scheduled', { attempt: this._reconnectAttempts, delayMs });

    if (this._reconnectTimer) clearTimeout(this._reconnectTimer);
    this._reconnectTimer = setTimeout(() => {
      this._reconnectTimer = null;
      if (this._stopping || this._disposed) return;
      this.start()
        .then(() => {
          this.emit('reconnected', { pid: this.pid });
        })
        .catch((err) => {
          this._log(`reconnect failed: ${err?.message ?? err}`);
        });
    }, delayMs);
    if (typeof this._reconnectTimer.unref === 'function') this._reconnectTimer.unref();
  }

  _handleIncomingMessage(msg) {
    if (Object.prototype.hasOwnProperty.call(msg, 'id') && !msg.method) {
      const pending = this._pending.get(msg.id);
      if (!pending) return;
      this._pending.delete(msg.id);
      clearTimeout(pending.timer);
      if (msg.error) {
        const err = new Error(msg.error.message || `LSP error ${msg.error.code}`);
        err.code = msg.error.code;
        pending.reject(err);
      } else {
        pending.resolve(msg.result);
      }
      return;
    }

    if (msg.method === 'textDocument/publishDiagnostics' && msg.params) {
      this._applyPublishedDiagnostics(msg.params.uri, msg.params.diagnostics || []);
    }
  }

  _applyPublishedDiagnostics(uriString, lspDiagnostics) {
    const uri = this.vscode.Uri.parse(uriString);
    const mapped = lspDiagnostics.map((d) => {
      const diag = new this.vscode.Diagnostic(
        toVsCodeRange(this.vscode, d.range),
        String(d.message ?? ''),
        toVsCodeSeverity(this.vscode, d.severity),
      );
      if (d.code !== undefined) diag.code = d.code;
      diag.source = d.source || 'tsfg-lsp';
      return diag;
    });
    this._lastDiagnostics.set(uriString, mapped);
    this.diagnostics.set(uri, mapped);
    this._codeLensEmitter.fire();
    this.emit('diagnostics', { uri: uriString, diagnostics: mapped });
  }

  getDiagnosticsForUri(uriString) {
    return this._lastDiagnostics.get(uriString) || [];
  }

  sendNotification(method, params) {
    if (!this._child || !this._child.stdin || !this._child.stdin.writable) return false;
    this._child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', method, params }));
    return true;
  }

  sendRequest(method, params) {
    if (!this._child || !this._child.stdin || !this._child.stdin.writable) {
      return Promise.reject(new Error(`tsfg-lsp is not running (cannot send ${method})`));
    }
    const id = this._nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this._pending.delete(id);
        reject(new Error(`tsfg-lsp request timeout (${method}, id=${id})`));
      }, this.requestTimeoutMs);
      if (typeof timer.unref === 'function') timer.unref();
      this._pending.set(id, { resolve, reject, timer });
      this._child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', id, method, params }));
    });
  }

  async ensureStarted() {
    if (!this._ready || !this.isRunning) {
      await this.start();
    }
  }

  _isSupportedDoc(doc) {
    if (!doc) return false;
    if (doc.languageId === 'typescript' || doc.languageId === 'typescriptreact') return true;
    const fsPath = doc.uri?.fsPath || doc.uri?.toString?.() || '';
    return fsPath.endsWith('.ts') || fsPath.endsWith('.tsx');
  }

  async didOpen(doc) {
    if (!this._isSupportedDoc(doc)) return;
    const uri = doc.uri.toString();
    const state = {
      uri,
      languageId: doc.languageId || 'typescript',
      version: doc.version ?? 1,
      text: doc.getText(),
    };
    this._openDocuments.set(uri, state);
    if (!this._ready || !this.isRunning) return;
    this.sendNotification('textDocument/didOpen', { textDocument: state });
  }

  async didChange(event) {
    const doc = event?.document;
    if (!this._isSupportedDoc(doc)) return;
    const uri = doc.uri.toString();
    const fullText = doc.getText();
    const version = doc.version ?? ((this._openDocuments.get(uri)?.version ?? 0) + 1);
    this._openDocuments.set(uri, {
      uri,
      languageId: doc.languageId || 'typescript',
      version,
      text: fullText,
    });
    if (!this._ready || !this.isRunning) return;
    const rawChanges = Array.isArray(event.contentChanges) && event.contentChanges.length > 0
      ? event.contentChanges.map((ch) => (ch.range
          ? {
              range: {
                start: { line: ch.range.start.line, character: ch.range.start.character },
                end: { line: ch.range.end.line, character: ch.range.end.character },
              },
              text: ch.text,
            }
          : { text: ch.text }))
      : [{ text: fullText }];

    this.sendNotification('textDocument/didChange', {
      textDocument: { uri, version },
      contentChanges: rawChanges,
    });
  }

  async didSave(doc) {
    if (!this._isSupportedDoc(doc)) return;
    const uri = doc.uri.toString();
    const text = doc.getText();
    const prev = this._openDocuments.get(uri);
    this._openDocuments.set(uri, {
      uri,
      languageId: doc.languageId || 'typescript',
      version: doc.version ?? prev?.version ?? 1,
      text,
    });
    if (!this._ready || !this.isRunning) return;
    this.sendNotification('textDocument/didSave', {
      textDocument: { uri },
      text,
    });
  }

  async didClose(doc) {
    if (!this._isSupportedDoc(doc)) return;
    const uri = doc.uri.toString();
    this._openDocuments.delete(uri);
    this._lastDiagnostics.delete(uri);
    this.diagnostics.delete(doc.uri);
    if (!this._ready || !this.isRunning) return;
    this.sendNotification('textDocument/didClose', {
      textDocument: { uri },
    });
  }

  async provideHover(doc, position) {
    if (!this._isSupportedDoc(doc)) return null;
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/hover', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
    });
    if (!res || !res.contents) return null;
    const value = typeof res.contents === 'string' ? res.contents : String(res.contents.value ?? '');
    const md = new this.vscode.MarkdownString(value);
    const range = res.range ? toVsCodeRange(this.vscode, res.range) : undefined;
    return new this.vscode.Hover(md, range);
  }

  async provideDefinition(doc, position) {
    if (!this._isSupportedDoc(doc)) return null;
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/definition', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
    });
    if (!res) return null;
    const loc = Array.isArray(res) ? res[0] : res;
    if (!loc || !loc.uri) return null;
    return new this.vscode.Location(this.vscode.Uri.parse(loc.uri), toVsCodeRange(this.vscode, loc.range));
  }

  async provideCompletionItems(doc, position) {
    if (!this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/completion', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
    });
    const items = Array.isArray(res) ? res : (Array.isArray(res?.items) ? res.items : []);
    return items.map((item) => {
      const ci = new this.vscode.CompletionItem(
        String(item.label ?? ''),
        toVsCodeCompletionKind(this.vscode, item.kind),
      );
      if (item.detail) ci.detail = item.detail;
      if (item.documentation) ci.documentation = item.documentation;
      return ci;
    });
  }

  async provideCodeLenses(doc) {
    if (!this.enableCodeLens || !this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/codeLens', {
      textDocument: { uri: doc.uri.toString() },
    });
    if (!Array.isArray(res)) return [];
    return res.map((lens) => {
      const range = toVsCodeRange(this.vscode, lens.range);
      const command = lens.command
        ? {
            title: String(lens.command.title ?? ''),
            command: String(lens.command.command ?? ''),
            arguments: Array.isArray(lens.command.arguments) ? lens.command.arguments : [],
          }
        : undefined;
      return new this.vscode.CodeLens(range, command);
    });
  }

  async provideReferences(doc, position, context = {}) {
    if (!this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/references', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
      context: { includeDeclaration: context.includeDeclaration !== false },
    });
    if (!Array.isArray(res)) return [];
    return res.map((loc) => new this.vscode.Location(
      this.vscode.Uri.parse(loc.uri),
      toVsCodeRange(this.vscode, loc.range),
    ));
  }

  async prepareRename(doc, position) {
    if (!this._isSupportedDoc(doc)) return null;
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/prepareRename', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
    });
    if (!res) return null;
    return {
      range: toVsCodeRange(this.vscode, res.range),
      placeholder: String(res.placeholder ?? ''),
    };
  }

  _toWorkspaceEdit(rawEdit) {
    if (!rawEdit) return undefined;
    if (typeof this.vscode.WorkspaceEdit !== 'function') return rawEdit;
    const edit = new this.vscode.WorkspaceEdit();
    if (rawEdit.changes && typeof rawEdit.changes === 'object') {
      for (const [uriStr, edits] of Object.entries(rawEdit.changes)) {
        const targetUri = this.vscode.Uri.parse(uriStr);
        for (const e of edits || []) {
          edit.replace(targetUri, toVsCodeRange(this.vscode, e.range), String(e.newText ?? ''));
        }
      }
    }
    if (Array.isArray(rawEdit.documentChanges)) {
      for (const dc of rawEdit.documentChanges) {
        if (!dc || !dc.textDocument || !dc.textDocument.uri || !Array.isArray(dc.edits)) continue;
        const targetUri = this.vscode.Uri.parse(dc.textDocument.uri);
        for (const e of dc.edits) {
          edit.replace(targetUri, toVsCodeRange(this.vscode, e.range), String(e.newText ?? ''));
        }
      }
    }
    return edit;
  }

  _toLspCallHierarchyItem(item) {
    if (item && typeof item === 'object' && this._callHierarchyRawItems.has(item)) {
      return this._callHierarchyRawItems.get(item);
    }
    if (!item || typeof item !== 'object') return item;
    const isVsUri = item.uri && typeof item.uri !== 'string' && typeof item.uri.toString === 'function';
    if (!isVsUri) return item;
    const toLspRange = (r) => ({
      start: { line: r?.start?.line ?? 0, character: r?.start?.character ?? 0 },
      end: { line: r?.end?.line ?? 0, character: r?.end?.character ?? 0 },
    });
    return {
      name: String(item.name ?? ''),
      kind: Number(item.kind ?? 11) + 1,
      detail: item.detail ? String(item.detail) : undefined,
      uri: item.uri.toString(),
      range: toLspRange(item.range),
      selectionRange: toLspRange(item.selectionRange || item.range),
    };
  }

  async provideRenameEdits(doc, position, newName) {
    if (!this._isSupportedDoc(doc)) return null;
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/rename', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
      newName: String(newName),
    });
    if (!res || (!res.changes && !Array.isArray(res.documentChanges))) return null;
    return this._toWorkspaceEdit(res);
  }

  async provideInlayHints(doc, range) {
    if (!this.enableInlayHints || !this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const params = { textDocument: { uri: doc.uri.toString() } };
    if (range) {
      params.range = {
        start: { line: range.start.line, character: range.start.character },
        end: { line: range.end.line, character: range.end.character },
      };
    }
    const res = await this.sendRequest('textDocument/inlayHint', params);
    if (!Array.isArray(res)) return [];
    return res.map((h) => {
      const pos = new this.vscode.Position(Number(h.position?.line ?? 0), Number(h.position?.character ?? 0));
      if (typeof this.vscode.InlayHint === 'function') {
        const hint = new this.vscode.InlayHint(pos, String(h.label ?? ''), h.kind);
        hint.paddingLeft = Boolean(h.paddingLeft);
        return hint;
      }
      return { position: pos, label: String(h.label ?? ''), kind: h.kind, paddingLeft: Boolean(h.paddingLeft) };
    });
  }

  async provideCodeActions(doc, range, context = {}) {
    if (!this.enableQuickFixes || !this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/codeAction', {
      textDocument: { uri: doc.uri.toString() },
      range: range
        ? {
            start: { line: range.start.line, character: range.start.character },
            end: { line: range.end.line, character: range.end.character },
          }
        : undefined,
      context: context.only ? { only: context.only } : {},
    });
    if (!Array.isArray(res)) return [];
    return res.map((a) => {
      const title = String(a?.title ?? '');
      const rawKind = typeof a?.kind === 'string' && a.kind.length > 0 ? a.kind : undefined;
      let kind = rawKind;
      if (rawKind && this.vscode.CodeActionKind) {
        if (rawKind === 'quickfix' && this.vscode.CodeActionKind.QuickFix) {
          kind = this.vscode.CodeActionKind.QuickFix;
        } else if (typeof this.vscode.CodeActionKind === 'function') {
          kind = new this.vscode.CodeActionKind(rawKind);
        }
      }
      const action = typeof this.vscode.CodeAction === 'function'
        ? new this.vscode.CodeAction(title, kind)
        : { title, kind };
      if (a?.edit) action.edit = this._toWorkspaceEdit(a.edit);
      if (a?.isPreferred !== undefined) action.isPreferred = Boolean(a.isPreferred);
      if (a?.command) {
        action.command = {
          title: String(a.command.title ?? ''),
          command: String(a.command.command ?? ''),
          arguments: Array.isArray(a.command.arguments) ? a.command.arguments : [],
        };
      }
      if (Array.isArray(a?.diagnostics) && typeof this.vscode.Diagnostic === 'function') {
        action.diagnostics = a.diagnostics.map((d) => {
          const diag = new this.vscode.Diagnostic(
            toVsCodeRange(this.vscode, d.range),
            String(d.message ?? ''),
            toVsCodeSeverity(this.vscode, d.severity),
          );
          if (d.code !== undefined) diag.code = d.code;
          if (d.source) diag.source = d.source;
          return diag;
        });
      }
      return action;
    });
  }

  async provideDocumentSemanticTokens(doc) {
    if (!this._isSupportedDoc(doc)) return null;
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/semanticTokens/full', {
      textDocument: { uri: doc.uri.toString() },
    });
    if (!res || !Array.isArray(res.data)) return null;
    const data = Uint32Array.from(res.data);
    if (typeof this.vscode.SemanticTokens === 'function') {
      return res.resultId !== undefined
        ? new this.vscode.SemanticTokens(data, String(res.resultId))
        : new this.vscode.SemanticTokens(data);
    }
    return { data, resultId: res.resultId };
  }

  async prepareCallHierarchy(doc, position) {
    if (!this._isSupportedDoc(doc)) return [];
    await this.ensureStarted();
    const res = await this.sendRequest('textDocument/prepareCallHierarchy', {
      textDocument: { uri: doc.uri.toString() },
      position: { line: position.line, character: position.character },
    });
    if (!Array.isArray(res)) return [];
    return res.map((raw) => {
      const uri = this.vscode.Uri.parse(raw.uri);
      const range = toVsCodeRange(this.vscode, raw.range);
      const selRange = toVsCodeRange(this.vscode, raw.selectionRange || raw.range);
      const kind = Math.max(0, Number(raw.kind ?? 12) - 1);
      const name = String(raw.name ?? '');
      const detail = raw.detail ? String(raw.detail) : '';
      const item = typeof this.vscode.CallHierarchyItem === 'function'
        ? new this.vscode.CallHierarchyItem(kind, name, detail, uri, range, selRange)
        : { kind, name, detail, uri, range, selectionRange: selRange };
      this._callHierarchyRawItems.set(item, raw);
      return item;
    });
  }

  async provideCallHierarchyIncomingCalls(item) {
    await this.ensureStarted();
    const res = await this.sendRequest('callHierarchy/incomingCalls', { item: this._toLspCallHierarchyItem(item) });
    return Array.isArray(res) ? res : [];
  }

  async provideCallHierarchyOutgoingCalls(item) {
    await this.ensureStarted();
    const res = await this.sendRequest('callHierarchy/outgoingCalls', { item: this._toLspCallHierarchyItem(item) });
    return Array.isArray(res) ? res : [];
  }

  /**
   * Register all workspace document listeners and language feature providers on VS Code.
   * @param {any} context
   */
  registerWithVsCode(context) {
    const selector = [{ language: 'typescript' }, { language: 'typescriptreact' }];
    const regs = [
      this.diagnostics,
      this._codeLensEmitter,
      this.vscode.workspace.onDidOpenTextDocument((doc) => { this.didOpen(doc).catch(() => {}); }),
      this.vscode.workspace.onDidChangeTextDocument((ev) => { this.didChange(ev).catch(() => {}); }),
      this.vscode.workspace.onDidSaveTextDocument((doc) => { this.didSave(doc).catch(() => {}); }),
      this.vscode.workspace.onDidCloseTextDocument((doc) => { this.didClose(doc).catch(() => {}); }),
      this.vscode.languages.registerHoverProvider(selector, {
        provideHover: (doc, pos) => this.provideHover(doc, pos),
      }),
      this.vscode.languages.registerDefinitionProvider(selector, {
        provideDefinition: (doc, pos) => this.provideDefinition(doc, pos),
      }),
      this.vscode.languages.registerCompletionItemProvider(
        selector,
        { provideCompletionItems: (doc, pos) => this.provideCompletionItems(doc, pos) },
        '@',
        '.',
        '<',
      ),
      this.vscode.languages.registerCodeLensProvider(selector, {
        onDidChangeCodeLenses: this.onDidChangeCodeLenses,
        provideCodeLenses: (doc) => this.provideCodeLenses(doc),
      }),
    ];

    if (typeof this.vscode.languages.registerReferenceProvider === 'function') {
      regs.push(this.vscode.languages.registerReferenceProvider(selector, {
        provideReferences: (doc, pos, ctx) => this.provideReferences(doc, pos, ctx),
      }));
    }
    if (typeof this.vscode.languages.registerRenameProvider === 'function') {
      regs.push(this.vscode.languages.registerRenameProvider(selector, {
        prepareRename: (doc, pos) => this.prepareRename(doc, pos),
        provideRenameEdits: (doc, pos, newName) => this.provideRenameEdits(doc, pos, newName),
      }));
    }
    if (typeof this.vscode.languages.registerInlayHintsProvider === 'function') {
      regs.push(this.vscode.languages.registerInlayHintsProvider(selector, {
        provideInlayHints: (doc, range) => this.provideInlayHints(doc, range),
      }));
    }
    if (typeof this.vscode.languages.registerCodeActionsProvider === 'function') {
      regs.push(this.vscode.languages.registerCodeActionsProvider(selector, {
        provideCodeActions: (doc, range, ctx) => this.provideCodeActions(doc, range, ctx),
      }));
    }
    if (typeof this.vscode.languages.registerCallHierarchyProvider === 'function') {
      regs.push(this.vscode.languages.registerCallHierarchyProvider(selector, {
        prepareCallHierarchy: (doc, pos) => this.prepareCallHierarchy(doc, pos),
        provideCallHierarchyIncomingCalls: (item) => this.provideCallHierarchyIncomingCalls(item),
        provideCallHierarchyOutgoingCalls: (item) => this.provideCallHierarchyOutgoingCalls(item),
      }));
    }
    if (typeof this.vscode.languages.registerDocumentSemanticTokensProvider === 'function' && typeof this.vscode.SemanticTokensLegend === 'function') {
      const legend = new this.vscode.SemanticTokensLegend(
        [
          'namespace', 'type', 'class', 'enum', 'interface', 'struct',
          'typeParameter', 'parameter', 'variable', 'property', 'enumMember',
          'function', 'method', 'decorator',
        ],
        ['declaration', 'readonly', 'static', 'modification', 'defaultLibrary'],
      );
      regs.push(this.vscode.languages.registerDocumentSemanticTokensProvider(selector, {
        provideDocumentSemanticTokens: (doc) => this.provideDocumentSemanticTokens(doc),
      }, legend));
    }

    for (const d of regs) {
      this._disposables.push(d);
      if (context && Array.isArray(context.subscriptions)) {
        context.subscriptions.push(d);
      }
    }

    for (const doc of this.vscode.workspace.textDocuments || []) {
      if (this._isSupportedDoc(doc)) {
        this._openDocuments.set(doc.uri.toString(), {
          uri: doc.uri.toString(),
          languageId: doc.languageId || 'typescript',
          version: doc.version ?? 1,
          text: doc.getText(),
        });
      }
    }

    return regs;
  }

  async stop() {
    this._stopping = true;
    this._ready = false;
    if (this._reconnectTimer) {
      clearTimeout(this._reconnectTimer);
      this._reconnectTimer = null;
    }

    const child = this._child;
    if (!child) return;

    const exitPromise = new Promise((resolve) => {
      if (child.exitCode !== null || child.signalCode !== null) {
        resolve();
        return;
      }
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        clearTimeout(killTimer);
        resolve();
      };
      child.once('exit', finish);
      child.once('close', finish);
      const killTimer = setTimeout(() => {
        try { child.kill(); } catch {}
        finish();
      }, 1500);
      if (typeof killTimer.unref === 'function') killTimer.unref();
    });

    try {
      if (child.stdin && child.stdin.writable) {
        const shutTimer = new Promise((r) => setTimeout(r, 800));
        await Promise.race([
          this.sendRequest('shutdown', {}).catch(() => {}),
          shutTimer,
        ]);
        this.sendNotification('exit', {});
        child.stdin.end();
      }
    } catch {}

    await exitPromise;
    this._child = null;
    for (const entry of this._pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error('tsfg-lsp stopped'));
    }
    this._pending.clear();
  }

  async restart() {
    this._reconnectAttempts = 0;
    await this.stop();
    if (!this._disposed) {
      await this.start();
    }
  }

  async dispose() {
    this._disposed = true;
    await this.stop();
    this.diagnostics.clear();
    for (const d of this._disposables) {
      try { if (d && typeof d.dispose === 'function') d.dispose(); } catch {}
    }
    this._disposables = [];
  }
}

module.exports = {
  JsonRpcFrameReader,
  TsfgLspClient,
  encodeJsonRpcFrame,
  resolveLspSpawn,
  resolveTsfgcSpawn,
};
