// SPDX-License-Identifier: MIT
// E7 Comprehensive End-to-End Tests:
//   - `tsfgc init` (minimal, ecs-game, c-host templates, zero-config build/run/aot/C-host, non-empty rejection + --force)
//   - `tsfgc trace` (Perfetto / Chrome Trace Event Format across compile/exec/gc/ecs/gpu + bit-exact .tbc SHA-256 identity)
//   - Full VS Code Extension (`tooling/vscode-tsfg/`) via Mock VS Code Host API:
//     persistent stdio `tsfgc lsp` diagnostics/hover/definition/completion/CodeLens/crash-reconnect,
//     virtual `.tbc`/`.tmeta` providers, `tsfgc service --watch --timings` status bar telemetry,
//     live `.tweak.json` webview updates, DAP descriptor factory, and TextMate grammar validation.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseTsfgcArgs } from '../../tooling/cli/args.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/ts-driver.mjs';
import { ensureTsfgRuntimeLib } from '../../compiler/tsfg-aot-driver.mjs';
import {
  resolveClangClExe,
  resolveLldLinkExe,
  resolveTempDir,
  resolveWindowsSdkPaths,
} from '../../compiler/tsfg-paths.mjs';

const require = createRequire(import.meta.url);
const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC_CLI = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
const WORK_DIR = resolveTempDir('e7-dx-vscode-tests');

function runTsfgc(args, cwd = REPO_ROOT) {
  return spawnSync(process.execPath, [TSFGC_CLI, ...args], {
    cwd,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
}

function sha256Hex(buf) {
  return `sha256:${createHash('sha256').update(buf).digest('hex')}`;
}

function createMockVsCodeHost(workspaceRoot, configMap = {}) {
  class Position {
    constructor(line, character) {
      this.line = line;
      this.character = character;
    }
  }
  class Range {
    constructor(start, end) {
      this.start = start;
      this.end = end;
    }
  }
  class Location {
    constructor(uri, range) {
      this.uri = uri;
      this.range = range;
    }
  }
  class MarkdownString {
    constructor(value = '') {
      this.value = value;
    }
  }
  class Hover {
    constructor(contents, range) {
      this.contents = contents;
      this.range = range;
    }
  }
  class CompletionItem {
    constructor(label, kind = 0) {
      this.label = label;
      this.kind = kind;
    }
  }
  class CodeLens {
    constructor(range, command) {
      this.range = range;
      this.command = command;
    }
  }
  class Diagnostic {
    constructor(range, message, severity = 0) {
      this.range = range;
      this.message = message;
      this.severity = severity;
    }
  }
  class DebugAdapterExecutable {
    constructor(command, args = []) {
      this.command = command;
      this.args = args;
    }
  }
  class EventEmitter {
    constructor() {
      this._listeners = new Set();
      this.event = (listener) => {
        this._listeners.add(listener);
        return { dispose: () => this._listeners.delete(listener) };
      };
    }
    fire(data) {
      for (const fn of [...this._listeners]) fn(data);
    }
    dispose() {
      this._listeners.clear();
    }
  }
  class Uri {
    constructor({ scheme, authority = '', path: p = '', query = '', fsPath = '' }) {
      this.scheme = scheme;
      this.authority = authority;
      this.path = p;
      this.query = query;
      this.fsPath = fsPath;
    }
    toString() {
      if (this.scheme === 'file') {
        return pathToFileURL(this.fsPath).href;
      }
      const q = this.query ? `?${this.query}` : '';
      return `${this.scheme}://${this.authority}${this.path}${q}`;
    }
    static file(fsPath) {
      const abs = path.resolve(fsPath);
      return new Uri({ scheme: 'file', path: '/' + abs.replace(/\\/g, '/'), fsPath: abs });
    }
    static parse(raw) {
      const s = String(raw);
      if (s.startsWith('file://')) {
        const u = new URL(s);
        let p = decodeURIComponent(u.pathname);
        if (/^\/[A-Za-z]:\//.test(p)) p = p.slice(1);
        return new Uri({ scheme: 'file', path: u.pathname, fsPath: path.resolve(p) });
      }
      const u = new URL(s);
      return new Uri({
        scheme: u.protocol.replace(/:$/, ''),
        authority: u.host,
        path: u.pathname,
        query: u.search.replace(/^\?/, ''),
        fsPath: '',
      });
    }
  }

  const state = {
    commands: new Map(),
    contentProviders: new Map(),
    dapFactories: new Map(),
    diagnosticCollections: new Map(),
    hoverProviders: [],
    definitionProviders: [],
    completionProviders: [],
    codeLensProviders: [],
    statusBarItems: [],
    webviewPanels: [],
    shownDocuments: [],
    infoMessages: [],
    errorMessages: [],
    outputLines: [],
  };

  const openDocEmitter = new EventEmitter();
  const changeDocEmitter = new EventEmitter();
  const saveDocEmitter = new EventEmitter();
  const closeDocEmitter = new EventEmitter();

  const vscode = {
    Uri,
    Position,
    Range,
    Location,
    MarkdownString,
    Hover,
    CompletionItem,
    CodeLens,
    Diagnostic,
    DebugAdapterExecutable,
    EventEmitter,
    DiagnosticSeverity: { Error: 0, Warning: 1, Information: 2, Hint: 3 },
    CompletionItemKind: { Text: 0, Method: 1, Function: 2, Constructor: 3, Field: 4, Variable: 5, Class: 6, Interface: 7, Module: 8, Property: 9, Keyword: 13, Constant: 20, Struct: 21 },
    StatusBarAlignment: { Left: 1, Right: 2 },
    ViewColumn: { Active: -1, Beside: 2 },
    workspace: {
      workspaceFolders: [{ uri: Uri.file(workspaceRoot) }],
      textDocuments: [],
      getConfiguration: (section) => ({
        get: (key) => configMap[`${section}.${key}`] ?? configMap[key],
      }),
      onDidOpenTextDocument: openDocEmitter.event,
      onDidChangeTextDocument: changeDocEmitter.event,
      onDidSaveTextDocument: saveDocEmitter.event,
      onDidCloseTextDocument: closeDocEmitter.event,
      registerTextDocumentContentProvider: (scheme, provider) => {
        state.contentProviders.set(scheme, provider);
        return { dispose: () => state.contentProviders.delete(scheme) };
      },
      openTextDocument: async (uri) => {
        const provider = state.contentProviders.get(uri.scheme);
        const text = provider ? await provider.provideTextDocumentContent(uri) : '';
        return {
          uri,
          languageId: uri.scheme === 'tsfg-tbc' ? 'plaintext' : 'markdown',
          version: 1,
          getText: () => text,
        };
      },
    },
    languages: {
      createDiagnosticCollection: (name) => {
        const store = new Map();
        const coll = {
          name,
          set: (uri, diags) => store.set(uri.toString(), diags),
          get: (uri) => store.get(typeof uri === 'string' ? uri : uri.toString()) || [],
          delete: (uri) => store.delete(typeof uri === 'string' ? uri : uri.toString()),
          clear: () => store.clear(),
          dispose: () => store.clear(),
          _store: store,
        };
        state.diagnosticCollections.set(name, coll);
        return coll;
      },
      registerHoverProvider: (sel, provider) => {
        state.hoverProviders.push({ sel, provider });
        return { dispose: () => {} };
      },
      registerDefinitionProvider: (sel, provider) => {
        state.definitionProviders.push({ sel, provider });
        return { dispose: () => {} };
      },
      registerCompletionItemProvider: (sel, provider) => {
        state.completionProviders.push({ sel, provider });
        return { dispose: () => {} };
      },
      registerCodeLensProvider: (sel, provider) => {
        state.codeLensProviders.push({ sel, provider });
        return { dispose: () => {} };
      },
    },
    window: {
      activeTextEditor: null,
      createOutputChannel: (name) => ({
        name,
        appendLine: (line) => state.outputLines.push(line),
        dispose: () => {},
      }),
      createStatusBarItem: (alignment, priority) => {
        const item = {
          alignment,
          priority,
          text: '',
          tooltip: '',
          command: null,
          visible: false,
          show() { this.visible = true; },
          hide() { this.visible = false; },
          dispose() { this.visible = false; },
        };
        state.statusBarItems.push(item);
        return item;
      },
      createWebviewPanel: (viewType, title, column, options) => {
        const msgEmitter = new EventEmitter();
        const disposeEmitter = new EventEmitter();
        const postedMessages = [];
        const panel = {
          viewType,
          title,
          column,
          options,
          revealed: false,
          postedMessages,
          webview: {
            html: '',
            onDidReceiveMessage: msgEmitter.event,
            postMessage: (m) => { postedMessages.push(m); return Promise.resolve(true); },
            _emitMessageFromWebview: (m) => msgEmitter.fire(m),
          },
          onDidDispose: disposeEmitter.event,
          reveal() { this.revealed = true; },
          dispose() { disposeEmitter.fire(); },
        };
        state.webviewPanels.push(panel);
        return panel;
      },
      showTextDocument: async (doc, opts) => {
        state.shownDocuments.push({ doc, opts });
        return { document: doc };
      },
      showInformationMessage: (m) => state.infoMessages.push(m),
      showErrorMessage: (m) => state.errorMessages.push(m),
    },
    commands: {
      registerCommand: (id, handler) => {
        state.commands.set(id, handler);
        return { dispose: () => state.commands.delete(id) };
      },
      executeCommand: (id, ...args) => {
        const fn = state.commands.get(id);
        if (!fn) throw new Error(`command not found: ${id}`);
        return fn(...args);
      },
    },
    debug: {
      registerDebugAdapterDescriptorFactory: (type, factory) => {
        state.dapFactories.set(type, factory);
        return { dispose: () => state.dapFactories.delete(type) };
      },
    },
    _emitters: { openDocEmitter, changeDocEmitter, saveDocEmitter, closeDocEmitter },
  };

  return { vscode, state };
}

test('E7 CLI argument parser validates `tsfgc init` and `tsfgc trace` flags, help, and rejections', () => {
  const initDef = parseTsfgcArgs(['init', 'my-game']);
  assert.equal(initDef.kind, 'init');
  assert.equal(initDef.initOpts.targetDir, 'my-game');
  assert.equal(initDef.initOpts.template, 'minimal');
  assert.equal(initDef.initOpts.force, false);

  const initEcs = parseTsfgcArgs(['init', 'my-ecs', '--template', 'ecs-game', '--force']);
  assert.equal(initEcs.initOpts.template, 'ecs-game');
  assert.equal(initEcs.initOpts.force, true);

  assert.equal(parseTsfgcArgs(['init', '--help']).kind, 'help');
  assert.throws(() => parseTsfgcArgs(['init']), /target directory path required/);
  assert.throws(() => parseTsfgcArgs(['init', 'dir', '--bogus']), /unknown option/);

  const traceVm = parseTsfgcArgs(['trace', 'src/main.ts', '--out', 'out/trace.json']);
  assert.equal(traceVm.kind, 'trace');
  assert.equal(traceVm.traceOpts.tier, 'vm');
  assert.equal(traceVm.traceOpts.entry, 'main');
  assert.equal(traceVm.traceOpts.outPath, path.resolve('out/trace.json'));

  const traceAot = parseTsfgcArgs([
    'trace', 'src/main.ts', '--tier', 'aot', '--entry', 'tick', '--args', '4,5', '--fuel', '50000', '--gpu', '--out', 't.json',
  ]);
  assert.equal(traceAot.traceOpts.tier, 'aot');
  assert.equal(traceAot.traceOpts.entry, 'tick');
  assert.deepEqual(traceAot.traceOpts.args, ['4', '5']);
  assert.equal(traceAot.traceOpts.fuel, 50000);
  assert.equal(traceAot.traceOpts.includeGpu, true);

  assert.equal(parseTsfgcArgs(['trace', '--help']).kind, 'help');
  assert.throws(() => parseTsfgcArgs(['trace', 'src/main.ts']), /--out <trace\.json> is required/);
  assert.throws(() => parseTsfgcArgs(['trace', 'src/main.ts', '--tier', 'jit', '--out', 't.json']), /invalid --tier/);
});

test('E7 `tsfgc init` scaffolds minimal, ecs-game, and c-host projects that pass build/run/aot (+ C host compile), and rejects non-empty dir without --force', async () => {
  await rm(WORK_DIR, { recursive: true, force: true });
  await mkdir(WORK_DIR, { recursive: true });

  const specs = [
    { template: 'minimal', dirName: 'proj-minimal', expectedI32: 55 },
    { template: 'ecs-game', dirName: 'proj-ecs-game', expectedI32: 528 },
    { template: 'c-host', dirName: 'proj-c-host', expectedI32: 42 },
  ];

  for (const spec of specs) {
    const dir = path.join(WORK_DIR, spec.dirName);
    const initRes = runTsfgc(['init', dir, '--template', spec.template]);
    assert.equal(initRes.status, 0, `init ${spec.template} failed:\n${initRes.stderr}\n${initRes.stdout}`);
    const initJson = JSON.parse(initRes.stdout.trim());
    assert.equal(initJson.status, 'ok');
    assert.equal(initJson.template, spec.template);
    assert.ok(existsSync(path.join(dir, 'tsfg.project.json')));
    assert.ok(existsSync(path.join(dir, 'tsconfig.json')));
    assert.ok(existsSync(path.join(dir, 'src', 'main.ts')));
    assert.ok(existsSync(path.join(dir, '.vscode', 'launch.json')));
    assert.ok(existsSync(path.join(dir, '.vscode', 'tasks.json')));

    // Verify tsconfig.json references tsfg-prelude.d.ts
    const tsconfig = JSON.parse(await readFile(path.join(dir, 'tsconfig.json'), 'utf8'));
    assert.ok(
      Array.isArray(tsconfig.files) && tsconfig.files.some((f) => f.endsWith('tsfg-prelude.d.ts')),
      `${spec.template}: tsconfig.json must reference tsfg-prelude.d.ts`,
    );

    // 1. `tsfgc build <dir>`
    const buildRes = runTsfgc(['build', dir, '--clean']);
    assert.equal(buildRes.status, 0, `build ${spec.template} failed:\n${buildRes.stderr}\n${buildRes.stdout}`);
    const buildJson = JSON.parse(buildRes.stdout.trim());
    assert.equal(buildJson.status, 'ok');
    assert.equal(buildJson.usedRealTsPipeline, true);
    assert.ok(existsSync(buildJson.paths.bytecodePath));
    assert.ok(existsSync(buildJson.paths.tmetaPath));
    assert.ok(existsSync(buildJson.paths.tpkgPath));

    // 2. `tsfgc run <dir>/src/main.ts`
    const entryTs = path.join(dir, 'src', 'main.ts');
    const vmRes = runTsfgc(['run', entryTs]);
    assert.equal(vmRes.status, 0, `run ${spec.template} failed:\n${vmRes.stderr}\n${vmRes.stdout}`);
    const vmJson = JSON.parse(vmRes.stdout.trim());
    assert.equal(vmJson.status, 'ok');
    assert.equal(vmJson.i32, spec.expectedI32, `${spec.template}: VM i32 result`);

    // 3. `tsfgc aot <dir>/src/main.ts --run`
    const aotOut = path.join(dir, 'dist', `${spec.template}_aot.exe`);
    const aotRes = runTsfgc(['aot', entryTs, '--mode', 'exe', '--profile', 'release', '--out', aotOut, '--run']);
    assert.equal(aotRes.status, 0, `aot ${spec.template} failed:\n${aotRes.stderr}\n${aotRes.stdout}`);
    const aotJson = JSON.parse(aotRes.stdout.trim());
    assert.equal(aotJson.status, 'ok');
    assert.equal(aotJson.i32, vmJson.i32, `${spec.template}: AOT === VM parity`);

    // 4. For `c-host`, compile & run host/main.c against `include/tsfg_runtime.h` + `tsfg_runtime.lib`!
    if (spec.template === 'c-host') {
      const hostC = path.join(dir, 'host', 'main.c');
      assert.ok(existsSync(hostC));
      const rtLib = await ensureTsfgRuntimeLib();
      const winSdk = resolveWindowsSdkPaths();
      assert.ok(winSdk, 'Windows SDK toolchain closure required for C host compile check');
      const clangCl = resolveClangClExe();
      const lldLink = resolveLldLinkExe();
      const hostObj = path.join(dir, 'dist', 'host_main.obj');
      const hostExe = path.join(dir, 'dist', 'host_main.exe');

      const cc = spawnSync(
        clangCl,
        [
          '/c', '/O2', '/MT',
          '/clang:-march=x86-64-v2', '/clang:-mno-avx', '/clang:-fno-lto',
          `/I${path.join(REPO_ROOT, 'include')}`,
          `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
          hostC, `/Fo${hostObj}`,
        ],
        { encoding: 'utf8', windowsHide: true },
      );
      assert.equal(cc.status, 0, `c-host clang-cl failed:\n${cc.stderr}`);

      const ld = spawnSync(
        lldLink,
        [
          '/MACHINE:X64', '/NODEFAULTLIB', `/OUT:${hostExe}`,
          `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
          hostObj, rtLib, ...(winSdk.builtinsLib ? [winSdk.builtinsLib] : []),
          'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
        ],
        { encoding: 'utf8', windowsHide: true },
      );
      assert.equal(ld.status, 0, `c-host lld-link failed:\n${ld.stderr}`);

      const hostRun = spawnSync(hostExe, [buildJson.paths.bytecodePath, '0'], { encoding: 'utf8', windowsHide: true });
      assert.equal(hostRun.status, 0, `c-host exe failed:\n${hostRun.stderr}`);
      const hostJson = JSON.parse(hostRun.stdout.trim());
      assert.equal(hostJson.status, 'ok');
      assert.equal(hostJson.abiVersion, 1);
      assert.equal(hostJson.evaluated, true);
    }
  }

  // Non-empty directory MUST be rejected deterministically without --force
  const nonEmptyDir = path.join(WORK_DIR, 'proj-minimal');
  const rejectRes = runTsfgc(['init', nonEmptyDir, '--template', 'minimal']);
  assert.equal(rejectRes.status, 2);
  const rejectJson = JSON.parse(rejectRes.stdout.trim());
  assert.equal(rejectJson.status, 'reject');
  assert.equal(rejectJson.code, 'r12-init-dir-not-empty');

  // Re-initializing with --force MUST succeed
  const forceRes = runTsfgc(['init', nonEmptyDir, '--template', 'minimal', '--force']);
  assert.equal(forceRes.status, 0, forceRes.stderr);
  assert.equal(JSON.parse(forceRes.stdout.trim()).status, 'ok');
});

test('E7 `tsfgc trace` emits valid Perfetto/Chrome traceEvents across compile/exec/gc/ecs/(gpu) while preserving bit-exact .tbc SHA-256', async () => {
  const ecsDir = path.join(WORK_DIR, 'proj-ecs-game');
  if (!existsSync(path.join(ecsDir, 'src', 'main.ts'))) {
    const r = runTsfgc(['init', ecsDir, '--template', 'ecs-game', '--force']);
    assert.equal(r.status, 0, r.stderr);
  }
  const entryTs = path.join(ecsDir, 'src', 'main.ts');
  const srcText = await readFile(entryTs, 'utf8');
  const directCompiled = compileTsSourceToR05Bytecode(srcText, {
    filePath: entryTs,
    resolveImports: true,
    entries: ['main'],
  });
  const expectedTbcSha = sha256Hex(directCompiled.bytes);

  // 1. VM tier trace to two distinct `--out` paths -> artifact SHA-256 MUST stay identical!
  const traceA = path.join(WORK_DIR, 'trace-vm-a.json');
  const traceB = path.join(WORK_DIR, 'nested', 'trace-vm-b.json');
  const resA = runTsfgc(['trace', entryTs, '--tier', 'vm', '--out', traceA]);
  assert.equal(resA.status, 0, `trace vm A failed:\n${resA.stderr}\n${resA.stdout}`);
  const resB = runTsfgc(['trace', entryTs, '--tier', 'vm', '--out', traceB]);
  assert.equal(resB.status, 0, `trace vm B failed:\n${resB.stderr}\n${resB.stdout}`);

  const sumA = JSON.parse(resA.stdout.trim());
  const sumB = JSON.parse(resB.stdout.trim());
  assert.equal(sumA.status, 'ok');
  assert.equal(sumA.artifactSha256, expectedTbcSha, 'trace --out A must not alter .tbc SHA-256');
  assert.equal(sumB.artifactSha256, expectedTbcSha, 'trace --out B must not alter .tbc SHA-256');

  const docA = JSON.parse(await readFile(traceA, 'utf8'));
  assert.ok(Array.isArray(docA.traceEvents) && docA.traceEvents.length >= 8);
  for (const ev of docA.traceEvents) {
    assert.equal(ev.ph, 'X', `event ${ev.name} must have ph='X'`);
    assert.equal(typeof ev.ts, 'number');
    assert.ok(ev.ts >= 0);
    assert.equal(typeof ev.dur, 'number');
    assert.ok(ev.dur >= 0);
    assert.ok(Number.isInteger(ev.pid) && ev.pid >= 1);
    assert.ok(Number.isInteger(ev.tid) && ev.tid >= 1);
    assert.equal(typeof ev.cat, 'string');
  }
  const catsA = new Set(docA.traceEvents.map((e) => e.cat));
  for (const reqCat of ['compile', 'exec', 'gc', 'ecs']) {
    assert.ok(catsA.has(reqCat), `VM trace must cover category '${reqCat}', got [${[...catsA]}]`);
  }
  assert.ok(
    docA.traceEvents.some((e) => e.cat === 'ecs' && e.name.includes('integrate')),
    'ECS trace should record scheduled @system integrate wave span',
  );

  // 2. AOT tier trace
  const traceAot = path.join(WORK_DIR, 'trace-aot.json');
  const resAot = runTsfgc(['trace', entryTs, '--tier', 'aot', '--out', traceAot]);
  assert.equal(resAot.status, 0, `trace aot failed:\n${resAot.stderr}\n${resAot.stdout}`);
  const sumAot = JSON.parse(resAot.stdout.trim());
  assert.equal(sumAot.status, 'ok');
  assert.equal(sumAot.artifactSha256, expectedTbcSha, 'AOT trace must preserve identical .tbc SHA-256');
  const docAot = JSON.parse(await readFile(traceAot, 'utf8'));
  const catsAot = new Set(docAot.traceEvents.map((e) => e.cat));
  for (const reqCat of ['compile', 'exec', 'gc', 'ecs']) {
    assert.ok(catsAot.has(reqCat), `AOT trace must cover category '${reqCat}', got [${[...catsAot]}]`);
  }

  // 3. Optional GPU category via `--gpu`
  const traceGpu = path.join(WORK_DIR, 'trace-gpu.json');
  const resGpu = runTsfgc(['trace', entryTs, '--tier', 'vm', '--gpu', '--out', traceGpu]);
  assert.equal(resGpu.status, 0, resGpu.stderr);
  const docGpu = JSON.parse(await readFile(traceGpu, 'utf8'));
  assert.ok(docGpu.traceEvents.some((e) => e.cat === 'gpu'), 'GPU trace span must be emitted when --gpu is enabled');
});

test('E7 VS Code extension packaging & TextMate grammar cover zero npm deps, decorators, scalars, and DAP snippets', async () => {
  const extDir = path.join(REPO_ROOT, 'tooling', 'vscode-tsfg');
  const pkg = JSON.parse(await readFile(path.join(extDir, 'package.json'), 'utf8'));

  assert.equal(pkg.dependencies, undefined, 'tooling/vscode-tsfg must have zero third-party npm runtime dependencies');
  assert.equal(pkg.main, './extension.js');
  assert.ok(pkg.contributes.commands.some((c) => c.command === 'tsfg.inspectBytecode'));
  assert.ok(pkg.contributes.commands.some((c) => c.command === 'tsfg.inspectTmeta'));
  assert.ok(pkg.contributes.commands.some((c) => c.command === 'tsfg.openTweakPanel'));
  assert.ok(pkg.contributes.commands.some((c) => c.command === 'tsfg.startHotReload'));
  assert.ok(pkg.contributes.debuggers[0].configurationSnippets.length >= 2);

  const grammarRel = pkg.contributes.grammars[0].path;
  const grammarPath = path.resolve(extDir, grammarRel);
  assert.ok(existsSync(grammarPath), `grammar file missing: ${grammarPath}`);
  const grammar = JSON.parse(await readFile(grammarPath, 'utf8'));
  assert.equal(grammar.scopeName, 'tsfg.injection');

  const decRe = new RegExp(grammar.repository['tsfg-decorators'].match);
  for (const dec of ['@no_alloc', '@no_gc', '@no_host_io', '@must_use', '@system', '@component', '@gpu_kernel', '@value', '@abi']) {
    assert.ok(decRe.test(dec), `TextMate grammar must highlight decorator ${dec}`);
  }
  const scalarRe = new RegExp(grammar.repository['tsfg-scalar-types'].match);
  for (const ty of ['i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'isize', 'usize', 'f16', 'f32', 'f64', 'Vec2f', 'Vec3f', 'Vec4f', 'Quatf', 'Mat4f']) {
    assert.ok(scalarRe.test(ty), `TextMate grammar must highlight scalar/math type ${ty}`);
  }
  const viewRe = new RegExp(grammar.repository['tsfg-value-views'].match);
  for (const vw of ['ScratchSpan', 'ReadScratchSpan', 'ScratchArena', 'Span', 'ReadSpan', 'Query', 'CommandBuffer']) {
    assert.ok(viewRe.test(vw), `TextMate grammar must highlight view type ${vw}`);
  }
});

test('E7 VS Code extension activation via Mock Host API: live persistent LSP (diagnostics/hover/def/completion/CodeLens/reconnect), .tbc/.tmeta views, status bar telemetry & .tweak.json panel', async () => {
  const wsDir = path.join(WORK_DIR, 'vscode-mock-ws');
  await rm(wsDir, { recursive: true, force: true });
  const initWs = runTsfgc(['init', wsDir, '--template', 'ecs-game']);
  assert.equal(initWs.status, 0, initWs.stderr);
  const buildWs = runTsfgc(['build', wsDir, '--clean']);
  assert.equal(buildWs.status, 0, buildWs.stderr);

  const { vscode, state } = createMockVsCodeHost(wsDir, {
    'tsfg.tsfgcPath': TSFGC_CLI,
    'tsfg.hotReload.tier': 'bytecode',
    'tsfg.hotReload.fastLink': false,
    'tsfg.hotReload.autoStart': false,
    'tsfg.lsp.enableCodeLens': true,
    'tsfg.lsp.maxReconnectAttempts': 3,
    'tsfg.tweak.filePath': 'tweaks/live.tweak.json',
  });

  const ext = require(path.join(REPO_ROOT, 'tooling', 'vscode-tsfg', 'extension.js'));
  const context = { subscriptions: [] };
  const ctrl = ext.activate(context, { vscode });
  // Speed up exponential backoff timer for deterministic crash-recovery testing
  ctrl.lspClient.baseReconnectDelayMs = 40;

  try {
    await ctrl.readyPromise;
    assert.ok(ctrl.lspClient.isRunning, 'persistent tsfgc lsp child process must be running');
    const initialPid = ctrl.lspClient.pid;
    assert.ok(initialPid > 0);
    assert.ok(ctrl.lspClient.serverCapabilities.codeLensProvider, 'tsfg-lsp must advertise codeLensProvider');

    // Verify DAP factory registration
    const dapFactory = state.dapFactories.get('tsfg');
    assert.ok(dapFactory, 'DAP factory must be registered for type tsfg');
    const dapDesc = dapFactory.createDebugAdapterDescriptor();
    assert.ok(dapDesc.args.includes('dap'));

    // 1. Live LSP didOpen -> 0 diagnostics + Hover + Definition + Completion + CodeLens
    const sampleFile = path.join(wsDir, 'src', 'lsp-sample.ts');
    const goodCode = [
      '@no_alloc',
      '@no_gc',
      'export function pureAdd(a: i32, b: i32): i32 {',
      '  return a + b;',
      '}',
      'export function caller(): i32 {',
      '  return pureAdd(10, 32);',
      '}',
      '',
    ].join('\n');
    await writeFile(sampleFile, goodCode, 'utf8');

    const docUri = vscode.Uri.file(sampleFile);
    let docText = goodCode;
    let docVersion = 1;
    const mockDoc = {
      uri: docUri,
      languageId: 'typescript',
      get version() { return docVersion; },
      getText: () => docText,
    };

    const waitNextDiagnostics = () => new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('timeout waiting for LSP publishDiagnostics')), 10000);
      ctrl.lspClient.once('diagnostics', (ev) => {
        clearTimeout(timer);
        resolve(ev);
      });
    });

    const diagGoodPromise = waitNextDiagnostics();
    vscode._emitters.openDocEmitter.fire(mockDoc);
    const diagGood = await diagGoodPromise;
    assert.equal(diagGood.diagnostics.length, 0, JSON.stringify(diagGood.diagnostics));

    const hoverProvider = state.hoverProviders[0].provider;
    const hoverRes = await hoverProvider.provideHover(mockDoc, new vscode.Position(2, 18));
    assert.ok(hoverRes && hoverRes.contents.value.includes('Effects: pure'), `unexpected hover: ${hoverRes?.contents?.value}`);

    const defProvider = state.definitionProviders[0].provider;
    const defRes = await defProvider.provideDefinition(mockDoc, new vscode.Position(6, 11));
    assert.ok(defRes && defRes.range.start.line === 2, `unexpected definition: ${JSON.stringify(defRes)}`);

    const compProvider = state.completionProviders[0].provider;
    const compItems = await compProvider.provideCompletionItems(mockDoc, new vscode.Position(6, 11));
    assert.ok(compItems.some((c) => c.label === 'pureAdd' || c.label === 'ReadSpan'));

    const codeLensProvider = state.codeLensProviders[0].provider;
    const lenses = await codeLensProvider.provideCodeLenses(mockDoc);
    assert.ok(lenses.length >= 2, `expected >= 2 CodeLenses, got ${lenses.length}`);
    const pureLens = lenses.find((l) => l.command?.arguments?.[1] === 'pureAdd');
    assert.ok(pureLens, 'missing CodeLens for pureAdd');
    assert.match(pureLens.command.title, /tsfg effects: pure/i);
    assert.match(pureLens.command.title, /hot-reload: compatible/i);

    // 2. Live LSP didChange -> TS2322 + r01-forbid-any + r09-hot-reload-signature-change + updated CodeLens
    const badCode = [
      'export function pureAdd(a: f64, b: any): i32 {',
      '  return "wrong";',
      '}',
      '',
    ].join('\n');
    docText = badCode;
    docVersion = 2;
    const diagBadPromise = waitNextDiagnostics();
    vscode._emitters.changeDocEmitter.fire({
      document: mockDoc,
      contentChanges: [{ text: badCode }],
    });
    const diagBad = await diagBadPromise;
    const diagCodes = new Set(diagBad.diagnostics.map((d) => String(d.code)));
    assert.ok(diagCodes.has('r01-forbid-any'), `expected r01-forbid-any in ${[...diagCodes]}`);
    assert.ok(diagCodes.has('r09-hot-reload-signature-change'), `expected r09-hot-reload-signature-change in ${[...diagCodes]}`);
    assert.ok(diagCodes.has('TS2322'), `expected TS2322 in ${[...diagCodes]}`);

    const badLenses = await codeLensProvider.provideCodeLenses(mockDoc);
    const badPureLens = badLenses.find((l) => l.command?.arguments?.[1] === 'pureAdd');
    assert.ok(badPureLens, 'expected CodeLens for pureAdd after incompatible change');
    assert.match(badPureLens.command.title, /hot-reload: incompatible/i);

    // Also test didSave notification
    vscode._emitters.saveDocEmitter.fire(mockDoc);

    // 3. Exponential-backoff auto-reconnect on unexpected LSP crash
    const reconnectedPromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('timeout waiting for LSP auto-reconnect')), 10000);
      ctrl.lspClient.once('reconnected', (info) => {
        clearTimeout(timer);
        resolve(info);
      });
    });
    let scheduledInfo = null;
    ctrl.lspClient.once('reconnect-scheduled', (info) => { scheduledInfo = info; });
    ctrl.lspClient._child.kill();
    const reconnected = await reconnectedPromise;
    assert.ok(scheduledInfo && scheduledInfo.attempt === 1 && scheduledInfo.delayMs === 40);
    assert.ok(reconnected.pid > 0 && reconnected.pid !== initialPid);

    // 4. Virtual Read-Only `.tbc` & `.tmeta` Providers
    const mainTs = path.join(wsDir, 'src', 'main.ts');
    const tbcDoc = await vscode.commands.executeCommand('tsfg.inspectBytecode', mainTs, 'main');
    const tbcText = tbcDoc.getText();
    assert.match(tbcText, /TSFGR05B/);
    assert.match(tbcText, /func #\d+ main/);
    assert.match(tbcText, /<-- selected/);

    const tmetaDoc = await vscode.commands.executeCommand('tsfg.inspectTmeta', wsDir);
    const tmetaText = tmetaDoc.getText();
    assert.match(tmetaText, /Position/);
    assert.match(tmetaText, /Velocity/);
    assert.match(tmetaText, /ABI Hash:/);

    // 5. Status Bar Telemetry (`status-telemetry.js`): live `tsfgc service --watch --timings` + 5-stage breakdown updates
    const statusBar = state.statusBarItems[0];
    assert.ok(statusBar && statusBar.visible);
    assert.equal(statusBar.text, 'tsfg: Idle');

    const hotWatchFile = path.join(wsDir, 'src', 'hot-watch.ts');
    await writeFile(hotWatchFile, '// SPDX-License-Identifier: MIT\nexport function tick(x: i32): i32 {\n  return x + 1;\n}\n', 'utf8');
    const liveWatchReady = await vscode.commands.executeCommand('tsfg.startHotReload', hotWatchFile, {
      tier: 'bytecode',
      fastLink: false,
    });
    assert.equal(liveWatchReady.status, 'watching');
    assert.equal(ctrl.telemetry.isWatching, true);
    assert.match(statusBar.text, /tsfg: Watching \(VM\) \| Patch: /);
    assert.match(statusBar.tooltip, /frontendSnapshot:/);

    const liveReloadPromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('timeout waiting for live tsfgc service hot-reload event')), 15000);
      ctrl.telemetry.once('hot-reload', (ev) => {
        clearTimeout(timer);
        resolve(ev);
      });
    });
    await writeFile(hotWatchFile, '// SPDX-License-Identifier: MIT\nexport function tick(x: i32): i32 {\n  return x + 42;\n}\n', 'utf8');
    const liveReloadEvent = await liveReloadPromise;
    assert.equal(liveReloadEvent.status, 'patched');
    assert.ok(ctrl.telemetry.getState().patchCount >= 1);
    assert.match(statusBar.text, /tsfg: Watching \(VM\) \| Patch: \d/);
    assert.match(statusBar.tooltip, /bytecodeEmit:/);

    await vscode.commands.executeCommand('tsfg.stopHotReload');
    assert.equal(ctrl.telemetry.isWatching, false);
    assert.equal(statusBar.text, 'tsfg: Idle');

    ctrl.telemetry.handleTelemetryLine(JSON.stringify({
      event: 'hot-reload',
      status: 'patched',
      applied: [{ fn: 'main', tier: 'native' }],
      timingsMs: { frontendSnapshot: 2.0, hirCoreIr: 3.0, bytecodeEmit: 1.0, mlirLlvmCodegen: 5.0, lldLink: 3.0, total: 14.0 },
    }));
    assert.match(statusBar.text, /Patch: 14ms/);
    assert.match(statusBar.tooltip, /mlirLlvmCodegen:\s+5ms/);
    assert.match(statusBar.tooltip, /lldLink:\s+3ms/);

    // 6. Live `.tweak.json` Webview Panel updates file on disk & posts confirmation back
    const tweakFile = path.join(wsDir, 'tweaks', 'live.tweak.json');
    const panel = await vscode.commands.executeCommand('tsfg.openTweakPanel', tweakFile);
    assert.ok(panel && panel.webview.html.includes('tsfg Live Component Tweaks'));

    panel.webview._emitMessageFromWebview({
      type: 'updateField',
      component: 'Velocity',
      field: 'vx',
      value: 7.5,
    });
    const updatedTweak = JSON.parse(await readFile(tweakFile, 'utf8'));
    assert.equal(updatedTweak.components.Velocity.vx, 7.5);
    assert.ok(panel.postedMessages.some((m) => m.type === 'tweakApplied' && m.data.components.Velocity.vx === 7.5));
  } finally {
    await ext.deactivate();
  }

  assert.equal(ctrl.lspClient.isRunning, false, 'LSP child process must exit cleanly on deactivate');
});
