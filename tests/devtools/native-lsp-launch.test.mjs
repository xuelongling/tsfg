// SPDX-License-Identifier: MIT
// N3 native language server launch tests:
//   - `resolveLspSpawn` launch order across SDK layouts (`tsfgc lsp` -> `tsfg-frontend --lsp` -> legacy relay).
//   - Direct stdio Content-Length JSON-RPC 2.0 session against `tsfg-frontend --lsp`
//     (initialize, didOpen/didChange diagnostics, hover, shutdown/exit).
//   - VS Code `TsfgLspClient` driving `tsfg-frontend --lsp` through the `tsfg.frontendPath` setting.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { resolveFrontendExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const require = createRequire(import.meta.url);
const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const EXTENSION_DIR = path.join(REPO_ROOT, 'tooling', 'vscode-tsfg');
const { JsonRpcFrameReader, TsfgLspClient, encodeJsonRpcFrame, resolveLspSpawn } = require(
  path.join(EXTENSION_DIR, 'lsp-client.js'),
);
const WORK_DIR = resolveTempDir('n3-native-lsp-tests');
const FRONTEND_EXE = resolveFrontendExe();

const GOOD_SOURCE = [
  'export function add(a: i32, b: i32): i32 {',
  '  return a + b;',
  '}',
  '',
].join('\n');

const BAD_SOURCE = [
  'export function add(a: i32, b: i32): i32 {',
  '  return "not-an-i32";',
  '}',
  '',
].join('\n');

async function touch(filePath) {
  await mkdir(path.dirname(filePath), { recursive: true });
  await writeFile(filePath, '', 'utf8');
}

async function freshDir(name) {
  const dir = path.join(WORK_DIR, name);
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });
  return dir;
}

class StdioLspSession {
  constructor(command, args, cwd) {
    this.child = spawn(command, args, { cwd, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
    this.reader = new JsonRpcFrameReader();
    this.nextId = 1;
    this.pending = new Map();
    this.notifications = [];
    this.waiters = [];
    this.stderr = '';
    this.exit = new Promise((resolve) => {
      this.child.once('exit', (code, signal) => resolve({ code, signal }));
      this.child.once('error', (error) => resolve({ code: -1, signal: null, error }));
    });
    this.exit.then((status) => {
      for (const entry of this.pending.values()) {
        entry.reject(new Error(`language server exited (code=${status.code}); stderr=${this.stderr}`));
      }
      this.pending.clear();
    });
    this.child.stderr.on('data', (chunk) => { this.stderr += chunk.toString('utf8'); });
    this.child.stdout.on('data', (chunk) => {
      for (const message of this.reader.push(chunk)) this.dispatch(message);
    });
  }

  dispatch(message) {
    if (Object.prototype.hasOwnProperty.call(message, 'id') && !message.method) {
      const entry = this.pending.get(message.id);
      if (!entry) return;
      this.pending.delete(message.id);
      if (message.error) entry.reject(new Error(`${message.error.code}: ${message.error.message}`));
      else entry.resolve(message.result);
      return;
    }
    this.notifications.push(message);
    for (const waiter of [...this.waiters]) {
      if (waiter.match(message)) {
        this.waiters.splice(this.waiters.indexOf(waiter), 1);
        waiter.resolve(message);
      }
    }
  }

  request(method, params, timeoutMs = 20000) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`timeout waiting for ${method}; stderr=${this.stderr}`));
      }, timeoutMs);
      this.pending.set(id, {
        resolve: (value) => { clearTimeout(timer); resolve(value); },
        reject: (error) => { clearTimeout(timer); reject(error); },
      });
      this.child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', id, method, params }));
    });
  }

  notify(method, params) {
    this.child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', method, params }));
  }

  waitNotification(match, timeoutMs = 20000) {
    return new Promise((resolve, reject) => {
      const waiter = { match, resolve: (message) => { clearTimeout(timer); resolve(message); } };
      const timer = setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(waiter), 1);
        reject(new Error(`timeout waiting for notification; stderr=${this.stderr}`));
      }, timeoutMs);
      this.waiters.push(waiter);
    });
  }

  kill() {
    if (this.child.exitCode === null && this.child.signalCode === null) this.child.kill();
  }
}

/**
 * Detect whether the resolved `tsfg-frontend` binary implements the N3 `--lsp` stdio server.
 * Binaries that predate N3 reject `--lsp` with a usage error and exit before answering `initialize`.
 */
async function probeNativeLsp() {
  if (!FRONTEND_EXE || !existsSync(FRONTEND_EXE)) {
    return { supported: false, reason: 'tsfg-frontend executable not found' };
  }
  const probeDir = await freshDir('probe');
  const session = new StdioLspSession(FRONTEND_EXE, ['--lsp'], probeDir);
  try {
    const outcome = await Promise.race([
      session.request('initialize', {
        processId: process.pid,
        rootUri: pathToFileURL(probeDir).href,
        capabilities: {},
      }).then((result) => ({ answered: true, result })),
      session.exit.then((status) => ({ answered: false, status })),
    ]);
    if (outcome.answered) return { supported: true };
    return {
      supported: false,
      reason: `tsfg-frontend --lsp exited before initialize (code=${outcome.status.code}): ${session.stderr.trim()}`,
    };
  } catch (error) {
    return { supported: false, reason: String(error?.message ?? error) };
  } finally {
    session.kill();
    await session.exit;
  }
}

function createMinimalVsCode() {
  class Position { constructor(line, character) { this.line = line; this.character = character; } }
  class Range { constructor(start, end) { this.start = start; this.end = end; } }
  class Diagnostic {
    constructor(range, message, severity) { this.range = range; this.message = message; this.severity = severity; }
  }
  class MarkdownString { constructor(value = '') { this.value = value; } }
  class Hover { constructor(contents, range) { this.contents = contents; this.range = range; } }
  class EventEmitter {
    constructor() {
      this.listeners = new Set();
      this.event = (listener) => {
        this.listeners.add(listener);
        return { dispose: () => this.listeners.delete(listener) };
      };
    }
    fire(data) { for (const listener of [...this.listeners]) listener(data); }
    dispose() { this.listeners.clear(); }
  }
  const toUri = (href) => ({ href, fsPath: href.startsWith('file:') ? new URL(href).pathname : href, toString: () => href });
  return {
    Position,
    Range,
    Diagnostic,
    DiagnosticSeverity: { Error: 0, Warning: 1, Information: 2, Hint: 3 },
    MarkdownString,
    Hover,
    EventEmitter,
    Uri: {
      file: (fsPath) => toUri(pathToFileURL(fsPath).href),
      parse: (href) => toUri(href),
    },
    languages: {
      createDiagnosticCollection: () => {
        const entries = new Map();
        return {
          set: (uri, diagnostics) => entries.set(uri.toString(), diagnostics),
          delete: (uri) => entries.delete(uri.toString()),
          clear: () => entries.clear(),
          dispose: () => entries.clear(),
        };
      },
    },
  };
}

test('N3 resolveLspSpawn prefers native tsfgc, then tsfg-frontend --lsp, then the legacy relay', async () => {
  const winSdk = await freshDir('sdk-win');
  const linuxSdk = await freshDir('sdk-linux');
  const emptySdk = await freshDir('sdk-empty');
  const env = {};

  await touch(path.join(winSdk, 'bin', 'tsfg-frontend.exe'));
  const winFrontend = resolveLspSpawn({ sdkRoot: winSdk, platform: 'win32', env, extensionDir: EXTENSION_DIR });
  assert.deepEqual(winFrontend, {
    command: path.join(winSdk, 'bin', 'tsfg-frontend.exe'),
    args: ['--lsp'],
    mode: 'frontend-native',
  });

  await touch(path.join(winSdk, 'bin', 'tsfgc.exe'));
  const winTsfgc = resolveLspSpawn({ sdkRoot: winSdk, platform: 'win32', env, extensionDir: EXTENSION_DIR });
  assert.deepEqual(winTsfgc, { command: path.join(winSdk, 'bin', 'tsfgc.exe'), args: ['lsp'], mode: 'tsfgc-native' });

  await touch(path.join(linuxSdk, 'bin', 'tsfg-frontend'));
  const linuxFrontend = resolveLspSpawn({ sdkRoot: linuxSdk, platform: 'linux', env, extensionDir: EXTENSION_DIR });
  assert.equal(linuxFrontend.command, path.join(linuxSdk, 'bin', 'tsfg-frontend'));
  assert.equal(linuxFrontend.mode, 'frontend-native');
  await touch(path.join(linuxSdk, 'bin', 'tsfgc'));
  const linuxTsfgc = resolveLspSpawn({ sdkRoot: linuxSdk, platform: 'linux', env, extensionDir: EXTENSION_DIR });
  assert.deepEqual(linuxTsfgc, { command: path.join(linuxSdk, 'bin', 'tsfgc'), args: ['lsp'], mode: 'tsfgc-native' });

  const explicitFrontend = path.join(emptySdk, 'custom', 'tsfg-frontend.exe');
  const fromSetting = resolveLspSpawn({
    sdkRoot: winSdk, platform: 'win32', env, extensionDir: EXTENSION_DIR, frontendPath: explicitFrontend,
  });
  assert.deepEqual(fromSetting, { command: explicitFrontend, args: ['--lsp'], mode: 'frontend-native' });

  const explicitNative = path.join(emptySdk, 'custom', 'tsfgc.exe');
  const fromTsfgcSetting = resolveLspSpawn({
    sdkRoot: winSdk, platform: 'win32', env, extensionDir: EXTENSION_DIR, tsfgcPath: explicitNative,
    frontendPath: explicitFrontend,
  });
  assert.deepEqual(fromTsfgcSetting, { command: explicitNative, args: ['lsp'], mode: 'tsfgc-native' });

  const legacyMjs = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
  const fromLegacySetting = resolveLspSpawn({
    sdkRoot: winSdk, platform: 'win32', env, extensionDir: EXTENSION_DIR, tsfgcPath: legacyMjs,
  });
  assert.equal(fromLegacySetting.mode, 'legacy-node');
  assert.deepEqual(fromLegacySetting.args, [path.resolve(legacyMjs), 'lsp']);

  const envFrontend = path.join(emptySdk, 'env', 'tsfg-frontend.exe');
  await touch(envFrontend);
  const fromEnv = resolveLspSpawn({
    sdkRoot: emptySdk, platform: 'win32', env: { TSFG_FRONTEND_EXE: envFrontend }, extensionDir: EXTENSION_DIR,
  });
  assert.deepEqual(fromEnv, { command: envFrontend, args: ['--lsp'], mode: 'frontend-native' });

  const legacy = resolveLspSpawn({ sdkRoot: emptySdk, platform: 'win32', env, extensionDir: EXTENSION_DIR });
  assert.equal(legacy.mode, 'legacy-node');
  assert.equal(legacy.command, process.execPath);
  assert.deepEqual(legacy.args, [path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs'), 'lsp']);
});

test('N3 tsfg-frontend --lsp serves standard Content-Length JSON-RPC 2.0 over stdio', async (t) => {
  const probe = await probeNativeLsp();
  if (!probe.supported) {
    t.skip(`native --lsp unavailable: ${probe.reason}`);
    return;
  }
  const wsDir = await freshDir('direct-ws');
  const sourcePath = path.join(wsDir, 'src', 'main.ts');
  await mkdir(path.dirname(sourcePath), { recursive: true });
  await writeFile(sourcePath, GOOD_SOURCE, 'utf8');
  const uri = pathToFileURL(sourcePath).href;

  const session = new StdioLspSession(FRONTEND_EXE, ['--lsp'], wsDir);
  try {
    const init = await session.request('initialize', {
      processId: process.pid,
      rootUri: pathToFileURL(wsDir).href,
      capabilities: { textDocument: { hover: { contentFormat: ['markdown', 'plaintext'] } } },
    });
    assert.ok(init?.capabilities, 'initialize must return server capabilities');
    assert.ok(init.capabilities.hoverProvider, 'native LSP must advertise hoverProvider');
    assert.ok(init.capabilities.textDocumentSync !== undefined, 'native LSP must advertise textDocumentSync');
    session.notify('initialized', {});

    const forUri = (message) => message.method === 'textDocument/publishDiagnostics' && message.params?.uri === uri;
    const cleanOpen = session.waitNotification(forUri);
    session.notify('textDocument/didOpen', {
      textDocument: { uri, languageId: 'typescript', version: 1, text: GOOD_SOURCE },
    });
    assert.deepEqual((await cleanOpen).params.diagnostics, []);

    const broken = session.waitNotification(forUri);
    session.notify('textDocument/didChange', {
      textDocument: { uri, version: 2 },
      contentChanges: [{ text: BAD_SOURCE }],
    });
    const brokenDiagnostics = (await broken).params.diagnostics;
    assert.ok(brokenDiagnostics.length >= 1, 'type error must publish at least one diagnostic');
    assert.equal(brokenDiagnostics[0].range.start.line, 1);

    const fixed = session.waitNotification(forUri);
    session.notify('textDocument/didChange', {
      textDocument: { uri, version: 3 },
      contentChanges: [{ range: { start: { line: 1, character: 9 }, end: { line: 1, character: 21 } }, text: 'a + b' }],
    });
    assert.deepEqual((await fixed).params.diagnostics, []);

    const hover = await session.request('textDocument/hover', {
      textDocument: { uri },
      position: { line: 0, character: 17 },
    });
    assert.ok(hover?.contents, 'hover over an exported function must return contents');

    const shutdown = await session.request('shutdown', null);
    assert.equal(shutdown, null);
    session.notify('exit', null);
    const status = await session.exit;
    assert.equal(status.code, 0, `tsfg-frontend --lsp must exit cleanly after shutdown/exit; stderr=${session.stderr}`);
  } finally {
    session.kill();
    await session.exit;
  }
});

test('N3 VS Code TsfgLspClient drives tsfg-frontend --lsp via tsfg.frontendPath', async (t) => {
  const probe = await probeNativeLsp();
  if (!probe.supported) {
    t.skip(`native --lsp unavailable: ${probe.reason}`);
    return;
  }
  const wsDir = await freshDir('client-ws');
  const sourcePath = path.join(wsDir, 'src', 'main.ts');
  await mkdir(path.dirname(sourcePath), { recursive: true });
  await writeFile(sourcePath, GOOD_SOURCE, 'utf8');

  const vscode = createMinimalVsCode();
  const client = new TsfgLspClient(vscode, {
    frontendPath: FRONTEND_EXE,
    sdkRoot: wsDir,
    workspaceRoot: wsDir,
    maxReconnectAttempts: 0,
    env: process.env,
  });
  try {
    const capabilities = await client.start();
    assert.equal(client.launch.mode, 'frontend-native');
    assert.deepEqual(client.launch.args, ['--lsp']);
    assert.ok(capabilities.hoverProvider, 'native LSP must advertise hoverProvider');

    let text = BAD_SOURCE;
    let version = 1;
    const doc = {
      uri: vscode.Uri.file(sourcePath),
      languageId: 'typescript',
      get version() { return version; },
      getText: () => text,
    };
    const nextDiagnostics = () => new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('timeout waiting for publishDiagnostics')), 20000);
      client.once('diagnostics', (event) => { clearTimeout(timer); resolve(event); });
    });

    const broken = nextDiagnostics();
    await client.didOpen(doc);
    assert.ok((await broken).diagnostics.length >= 1, 'type error must surface in the DiagnosticCollection');

    const fixed = nextDiagnostics();
    text = GOOD_SOURCE;
    version = 2;
    await client.didChange({ document: doc, contentChanges: [{ text: GOOD_SOURCE }] });
    assert.equal((await fixed).diagnostics.length, 0);

    const hover = await client.provideHover(doc, new vscode.Position(0, 17));
    assert.ok(hover && hover.contents.value.length > 0, 'hover must return non-empty markdown');
  } finally {
    await client.dispose();
  }
  assert.equal(client.isRunning, false);
});
