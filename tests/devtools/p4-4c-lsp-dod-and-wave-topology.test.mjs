// SPDX-License-Identifier: MIT
// Wave P4-4.1 Subtrack C E2E Tests:
//   1. Real `tsfg-frontend --lsp` JSON-RPC 2.0 stdio session verifying cross-file references
//      (includeDeclaration), safe cross-file rename (positive + negative rejections),
//      call hierarchy incoming/outgoing, semantic tokens legend/encoding, DOD layout inlay
//      hints, and field-reorder QuickFix (> 8 B wasted padding -> post-edit reduction).
//   2. VS Code extension wiring (`tsfg.showStageTopology`, LSP provider wrappers).
//   3. Pure Wave Topology Analyzer + Read-Only SVG Webview HTML renderer across `.tmeta`
//      1.4.0 / 1.5.0 / 1.6.0 (`Accumulate<C>` conflict-free channels, conflict edges,
//      `@stage` partial-order waves, cycle safety, strict CSP nonce, XSS escaping).
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { resolveCoreIrExe, resolveFrontendExe, resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const require = createRequire(import.meta.url);
const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const EXT_DIR = path.join(REPO_ROOT, 'tooling', 'vscode-tsfg');
const { JsonRpcFrameReader, encodeJsonRpcFrame } = require(path.join(EXT_DIR, 'lsp-client.js'));
const { analyzeStageTopology } = require(path.join(EXT_DIR, 'stage-topology-analyzer.js'));
const { renderStageTopologyHtml } = require(path.join(EXT_DIR, 'stage-topology-panel.js'));

const WORK_DIR = resolveTempDir('p4-4c-ide-lsp-tests');
const FRONTEND_EXE = resolveFrontendExe();

class StdioLspClient {
  constructor(exe, cwd) {
    this.child = spawn(exe, ['--lsp'], { cwd, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
    this.reader = new JsonRpcFrameReader();
    this.nextId = 1;
    this.pending = new Map();
    this.stderr = '';
    this.exit = new Promise((resolve) => {
      this.child.once('exit', (code, signal) => resolve({ code, signal }));
      this.child.once('error', (error) => resolve({ code: -1, signal: null, error }));
    });
    this.child.stderr.on('data', (c) => { this.stderr += c.toString('utf8'); });
    this.child.stdout.on('data', (c) => {
      for (const msg of this.reader.push(c)) {
        if (Object.prototype.hasOwnProperty.call(msg, 'id') && !msg.method) {
          const entry = this.pending.get(msg.id);
          if (!entry) continue;
          this.pending.delete(msg.id);
          if (msg.error) entry.reject(Object.assign(new Error(msg.error.message), { code: msg.error.code }));
          else entry.resolve(msg.result);
        }
      }
    });
  }

  request(method, params, timeoutMs = 20000) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`timeout waiting for ${method}; stderr=${this.stderr}`));
      }, timeoutMs);
      this.pending.set(id, {
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', id, method, params }));
    });
  }

  notify(method, params) {
    this.child.stdin.write(encodeJsonRpcFrame({ jsonrpc: '2.0', method, params }));
  }

  async close() {
    try {
      await this.request('shutdown', {});
      this.notify('exit', {});
    } catch {}
    if (this.child.exitCode === null && this.child.signalCode === null) {
      await Promise.race([this.exit, new Promise((r) => setTimeout(r, 1500))]);
      if (this.child.exitCode === null && this.child.signalCode === null) this.child.kill();
    }
    await this.exit;
  }
}

function applyTextEdits(orig, edits) {
  const lineStarts = [0];
  for (let i = 0; i < orig.length; i++) {
    if (orig[i] === '\n') lineStarts.push(i + 1);
  }
  const offsetOf = (pos) => (lineStarts[pos.line] ?? orig.length) + pos.character;
  const sorted = [...edits].sort((a, b) =>
    (b.range.start.line - a.range.start.line) || (b.range.start.character - a.range.start.character),
  );
  let text = orig;
  for (const e of sorted) {
    const s = offsetOf(e.range.start);
    const en = offsetOf(e.range.end);
    text = text.slice(0, s) + e.newText + text.slice(en);
  }
  return text;
}

test('P4-4.1C real tsfg-frontend --lsp stdio: references, safe rename, call hierarchy, semantic tokens, DOD inlay hints & reorder QuickFix', async (t) => {
  assert.ok(FRONTEND_EXE && existsSync(FRONTEND_EXE), `tsfg-frontend executable missing: ${FRONTEND_EXE}`);
  const wsDir = path.join(WORK_DIR, 'lsp-e2e-ws');
  await rm(wsDir, { recursive: true, force: true });
  await mkdir(wsDir, { recursive: true });

  const libPath = path.join(wsDir, 'lib.ts');
  const mainPath = path.join(wsDir, 'main.ts');
  const diskPath = path.join(wsDir, 'disk-user.ts');

  const libSrc = [
    'export function leafOp(v: i32): i32 {',
    '  return v + 1;',
    '}',
    'export function scoreHero(x: i32): i32 {',
    '  return leafOp(x) * 2;',
    '}',
    '',
  ].join('\n');

  const mainSrc = [
    'import { scoreHero } from "./lib";',
    '@component',
    'export class PackedVec {',
    '  x: f64 = 0;',
    '  y: f64 = 0;',
    '  z: f64 = 0;',
    '}',
    '@component',
    'export class PaddedBag {',
    '  a: u8 = 0;',
    '  b: f64 = 0;',
    '  c: u8 = 0;',
    '  d: u64 = 0;',
    '}',
    '@value',
    'export class NestedWrap {',
    '  v: PackedVec = new PackedVec();',
    '  flag: bool = false;',
    '}',
    '@abi',
    'export class NetHdr {',
    '  readonly magic: u32 = 1;',
    '  seq: u16 = 0;',
    '}',
    '@coroutine',
    'export class WalkCoro {',
    '  step: u8 = 0;',
    '  elapsed: f64 = 0;',
    '}',
    '@system',
    '@stage(Stage.Update)',
    'export function stepWorld(q: Query<[Read<PackedVec>, Write<PaddedBag>]>): void {',
    '  const k: i32 = scoreHero(10);',
    '  let acc: i32 = k;',
    '  for (const [p, b] of q) {',
    '    acc = acc + toI32(p.x);',
    '    b.a = toU8(acc);',
    '  }',
    '}',
    '@gpu_kernel',
    'export function noopGpu(): void {}',
    '',
  ].join('\n');

  const diskSrc = [
    'import { scoreHero as heroAlias } from "./lib";',
    'export function computeBonus(n: i32): i32 {',
    '  return heroAlias(n) + 5;',
    '}',
    '',
  ].join('\n');

  await writeFile(libPath, libSrc, 'utf8');
  await writeFile(mainPath, mainSrc, 'utf8');
  await writeFile(diskPath, diskSrc, 'utf8');

  const libUri = pathToFileURL(libPath).href;
  const mainUri = pathToFileURL(mainPath).href;
  const diskUri = pathToFileURL(diskPath).href;

  const client = new StdioLspClient(FRONTEND_EXE, wsDir);
  try {
    const init = await client.request('initialize', { rootUri: pathToFileURL(wsDir).href });
    const caps = init.capabilities;
    assert.equal(caps.callHierarchyProvider, true);
    assert.equal(caps.inlayHintProvider, true);
    assert.equal(caps.referencesProvider, true);
    assert.equal(caps.renameProvider?.prepareProvider, true);
    assert.ok(caps.codeActionProvider?.codeActionKinds?.includes('quickfix'));
    assert.ok(caps.semanticTokensProvider?.legend?.tokenTypes?.includes('decorator'));
    assert.ok(caps.semanticTokensProvider?.legend?.tokenModifiers?.includes('readonly'));
    assert.ok(caps.semanticTokensProvider?.legend?.tokenModifiers?.includes('modification'));
    client.notify('initialized', {});

    client.notify('textDocument/didOpen', { textDocument: { uri: libUri, languageId: 'typescript', version: 1, text: libSrc } });
    client.notify('textDocument/didOpen', { textDocument: { uri: mainUri, languageId: 'typescript', version: 1, text: mainSrc } });

    // 1. Cross-file references (includeDeclaration=true vs false), including unopened disk-user.ts.
    const refsWith = await client.request('textDocument/references', {
      textDocument: { uri: libUri },
      position: { line: 3, character: 17 },
      context: { includeDeclaration: true },
    });
    const refsWithout = await client.request('textDocument/references', {
      textDocument: { uri: libUri },
      position: { line: 3, character: 17 },
      context: { includeDeclaration: false },
    });
    assert.equal(refsWith.length, refsWithout.length + 1);
    const refFiles = new Set(refsWith.map((r) => r.uri.toLowerCase()));
    assert.ok(refFiles.has(libUri.toLowerCase()));
    assert.ok(refFiles.has(mainUri.toLowerCase()));
    assert.ok(refFiles.has(diskUri.toLowerCase()));

    // 2. Safe rename (positive multi-file + negative rejections).
    const prep = await client.request('textDocument/prepareRename', {
      textDocument: { uri: libUri },
      position: { line: 3, character: 17 },
    });
    assert.equal(prep.placeholder, 'scoreHero');
    const renameEdit = await client.request('textDocument/rename', {
      textDocument: { uri: libUri },
      position: { line: 3, character: 17 },
      newName: 'evalHero',
    });
    assert.equal(Object.keys(renameEdit.changes).length, 3);
    const updatedDisk = applyTextEdits(diskSrc, renameEdit.changes[diskUri] || renameEdit.changes[Object.keys(renameEdit.changes).find((k) => k.toLowerCase() === diskUri.toLowerCase())]);
    assert.match(updatedDisk, /evalHero as heroAlias/);

    await assert.rejects(
      client.request('textDocument/rename', { textDocument: { uri: libUri }, position: { line: 3, character: 17 }, newName: '9bad' }),
      /invalid identifier/i,
    );
    await assert.rejects(
      client.request('textDocument/rename', { textDocument: { uri: libUri }, position: { line: 3, character: 17 }, newName: 'class' }),
      /reserved keyword/i,
    );
    await assert.rejects(
      client.request('textDocument/rename', { textDocument: { uri: libUri }, position: { line: 3, character: 17 }, newName: 'leafOp' }),
      /already declared/i,
    );
    await assert.rejects(
      client.request('textDocument/prepareRename', { textDocument: { uri: mainUri }, position: { line: 35, character: 18 } }),
      /prelude/i,
    );

    // 3. Call hierarchy incoming & outgoing.
    const chItems = await client.request('textDocument/prepareCallHierarchy', {
      textDocument: { uri: libUri },
      position: { line: 3, character: 17 },
    });
    assert.equal(chItems.length, 1);
    const incoming = await client.request('callHierarchy/incomingCalls', { item: chItems[0] });
    const outgoing = await client.request('callHierarchy/outgoingCalls', { item: chItems[0] });
    assert.deepEqual(incoming.map((c) => c.from.name).sort(), ['computeBonus', 'stepWorld']);
    assert.deepEqual(outgoing.map((c) => c.to.name), ['leafOp']);

    // 4. Semantic tokens full.
    const sem = await client.request('textDocument/semanticTokens/full', { textDocument: { uri: mainUri } });
    assert.ok(Array.isArray(sem.data) && sem.data.length > 0 && sem.data.length % 5 === 0);
    const decIdx = caps.semanticTokensProvider.legend.tokenTypes.indexOf('decorator');
    let decCount = 0;
    for (let i = 0; i < sem.data.length; i += 5) {
      if (sem.data[i + 3] === decIdx) decCount++;
    }
    assert.ok(decCount >= 7, `expected >= 7 decorator semantic tokens, got ${decCount}`);

    // 5. DOD inlay hints on @component / @value / @abi / @coroutine.
    const hints = await client.request('textDocument/inlayHint', { textDocument: { uri: mainUri } });
    const hintText = hints.map((h) => h.label);
    assert.ok(hintText.includes('24 B | align 8 | padding 0 B | 2.6 rows/64B-cacheline | SoA 3 cols'), JSON.stringify(hintText));
    assert.ok(hintText.includes('32 B | align 8 | padding 14 B | 2.0 rows/64B-cacheline | SoA 4 cols'), JSON.stringify(hintText));
    assert.ok(hintText.includes('32 B | align 8 | padding 7 B | 2.0 rows/64B-cacheline'), JSON.stringify(hintText)); // NestedWrap: PackedVec(24,8) + bool(1,1)

    // 6. Field-reorder QuickFix on PaddedBag (> 8 B wasted padding) -> post-edit drops 14 B -> 6 B!
    const actions = await client.request('textDocument/codeAction', {
      textDocument: { uri: mainUri },
      range: { start: { line: 0, character: 0 }, end: { line: 40, character: 0 } },
      context: { only: ['quickfix'] },
    });
    assert.equal(actions.length, 1);
    assert.equal(actions[0].kind, 'quickfix');
    assert.match(actions[0].title, /14 B -> 6 B/);

    const reordered = applyTextEdits(mainSrc, actions[0].edit.changes[mainUri]);
    client.notify('textDocument/didChange', {
      textDocument: { uri: mainUri, version: 2 },
      contentChanges: [{ text: reordered }],
    });
    const postHints = await client.request('textDocument/inlayHint', { textDocument: { uri: mainUri } });
    assert.ok(postHints.some((h) => h.label === '24 B | align 8 | padding 6 B | 2.6 rows/64B-cacheline | SoA 4 cols'), JSON.stringify(postHints));
    const postActions = await client.request('textDocument/codeAction', {
      textDocument: { uri: mainUri },
      range: { start: { line: 0, character: 0 }, end: { line: 40, character: 0 } },
    });
    assert.equal(postActions.length, 0);
  } finally {
    await client.close();
  }
});

test('P4-4.1C Wave Topology analyzer handles .tmeta 1.6.0 Accumulate<C>, conflicts, Lookup<Write>, @stage partial-order, 1.4/1.5 compat, and cycles', async () => {
  const tmeta16 = {
    family: 'tsfg.tmeta',
    version: 1,
    payload: JSON.stringify({
      target: { target: 'windows-x86_64-msvc' },
      stages: [
        { name: 'Input', systems: ['sampleInput'] },
        { name: 'Combat', systems: ['meleeDmg', 'poisonDmg', 'applyShield'], after: ['Input'] },
        { name: 'Render', systems: ['renderHud'], after: ['Combat'] },
      ],
      queries: [
        { name: 'sampleInput', reads: [], writes: ['InputState'] },
        { name: 'meleeDmg', reads: ['Transform'], writes: [], lookupReads: ['Armor'] },
        { name: 'poisonDmg', reads: ['Transform'], writes: [] },
        { name: 'applyShield', reads: [], writes: ['Transform'], lookupWrites: ['Health'] },
        { name: 'renderHud', reads: ['Health', 'Transform'], writes: [] },
      ],
      accumulateQueries: [
        { systemName: 'meleeDmg', compName: 'Health', fieldName: 'hp', opKind: 'sub' },
        { systemName: 'poisonDmg', compName: 'Health', fieldName: 'hp', opKind: 'sub' },
      ],
      dodLayouts: [
        { typeName: 'Health', kind: 'component', byteSize: 16, alignment: 8, paddingBytes: 0, soaCols: 2 },
      ],
    }),
  };

  const topo = analyzeStageTopology(tmeta16);
  assert.equal(topo.schemaHint, '1.6.0');
  assert.equal(topo.summary.hasCycles, false);
  assert.equal(topo.summary.accumulateChannelCount, 1);
  assert.equal(topo.accumulateChannels[0].conflictFree, true);
  assert.deepEqual(topo.accumulateChannels[0].systems, ['meleeDmg', 'poisonDmg']);

  const byName = new Map(topo.systems.map((s) => [s.name, s]));
  // meleeDmg & poisonDmg share Read<Transform> and Accumulate<Health.hp> -> MUST run in the SAME wave!
  assert.equal(byName.get('meleeDmg').wave, byName.get('poisonDmg').wave);
  // Input runs before Combat; Combat runs before Render.
  assert.ok(byName.get('sampleInput').wave < byName.get('meleeDmg').wave);
  assert.ok(byName.get('applyShield').wave < byName.get('renderHud').wave);
  // applyShield conflicts with meleeDmg (Write/Read Transform) and renderHud (Lookup<Write> Health + Write/Read Transform).
  assert.ok(topo.conflictEdges.some((e) => e.kind === 'write-read' && e.components.includes('Transform')));
  assert.ok(topo.conflictEdges.some((e) => e.kind === 'lookup-write' && e.components.includes('Health')));
  // Zero blocking conflict between meleeDmg and poisonDmg!
  assert.equal(
    topo.conflictEdges.some((e) =>
      (e.from === 'meleeDmg' && e.to === 'poisonDmg') || (e.from === 'poisonDmg' && e.to === 'meleeDmg'),
    ),
    false,
  );

  // Backward compatibility with real repo fixture (`valid.tmeta`), plus 1.4.0 & 1.5.0 hints.
  const validFixture = await readFile(path.join(REPO_ROOT, 'tests', 'fixtures', 'r04', 'valid.tmeta'), 'utf8');
  const fixTopo = analyzeStageTopology(validFixture);
  assert.equal(fixTopo.summary.totalSystems, 1);
  assert.equal(fixTopo.waves.length, 1);
  assert.equal(analyzeStageTopology({ queries: [], coroutines: [] }).schemaHint, '1.4.0');
  assert.equal(analyzeStageTopology({ queries: [], functionHashes: [] }).schemaHint, '1.5.0');

  // Write/Write conflict separates two writers into distinct waves.
  const wwTopo = analyzeStageTopology({
    queries: [
      { name: 'sysA', reads: [], writes: ['Velocity'] },
      { name: 'sysB', reads: [], writes: ['Velocity'] },
    ],
  });
  assert.equal(wwTopo.conflictEdges[0].kind, 'write-write');
  assert.equal(wwTopo.summary.totalWaves, 2);

  // Cycle detection terminates cleanly.
  const cycTopo = analyzeStageTopology({
    queries: [
      { name: 'a', reads: [], writes: [], after: ['b'] },
      { name: 'b', reads: [], writes: [], after: ['a'] },
    ],
  });
  assert.equal(cycTopo.summary.hasCycles, true);
});

test('P4-4.1C Wave Topology Webview HTML enforces strict CSP nonce, zero innerHTML, and complete XSS escaping', () => {
  const malicious = {
    queries: [
      {
        name: '<script>alert(1)</script>',
        stage: '" onmouseover="evil()',
        reads: ['Comp<img src=x onerror=alert(2)>'],
        writes: ["Bad'&\"Name"],
      },
      {
        name: 'peerSys',
        reads: [],
        writes: ["Bad'&\"Name"],
      },
    ],
    accumulateQueries: [
      { systemName: '<script>alert(1)</script>', compName: '<b>HP</b>', fieldName: 'val', opKind: 'add' },
      { systemName: 'peerSys', compName: '<b>HP</b>', fieldName: 'val', opKind: 'add' },
    ],
  };

  const topo = analyzeStageTopology(malicious);
  const nonce = 'testNonce123456==';
  const html = renderStageTopologyHtml('<img src=x onerror=evil()>', topo, { nonce });

  assert.match(html, /Content-Security-Policy" content="default-src &#39;none&#39;; img-src &#39;none&#39;; style-src &#39;nonce-testNonce123456==&#39;; script-src &#39;nonce-testNonce123456==&#39;; base-uri &#39;none&#39;; form-action &#39;none&#39;;"/);
  assert.match(html, /<style nonce="testNonce123456==">/);
  assert.match(html, /<script nonce="testNonce123456==">/);
  assert.equal(html.includes('<script>alert(1)</script>'), false);
  assert.equal(html.includes('<img src=x onerror=evil()>'), false);
  assert.equal(html.includes('<img src=x onerror=alert(2)>'), false);
  assert.equal(html.includes('" onmouseover="evil()'), false);
  assert.equal(html.includes('innerHTML'), false);
  assert.ok(html.includes('&lt;script&gt;alert(1)&lt;/script&gt;'));
  assert.ok(html.includes('\\u003cscript\\u003ealert(1)\\u003c/script\\u003e'));
});

test('P4-4.1C VS Code package.json and extension wiring expose tsfg.showStageTopology and P4 LSP toggles', async () => {
  const pkg = JSON.parse(await readFile(path.join(EXT_DIR, 'package.json'), 'utf8'));
  assert.ok(pkg.activationEvents.includes('onCommand:tsfg.showStageTopology'));
  assert.ok(pkg.contributes.commands.some((c) => c.command === 'tsfg.showStageTopology'));
  assert.ok(pkg.contributes.configuration.properties['tsfg.lsp.enableInlayHints']);
  assert.ok(pkg.contributes.configuration.properties['tsfg.lsp.enableQuickFixes']);

  const ext = require(path.join(EXT_DIR, 'extension.js'));
  const commands = new Map();
  const panels = [];
  const noopDisp = { dispose() {} };
  const mockVscode = {
    Uri: { file: (p) => ({ fsPath: p, toString: () => pathToFileURL(p).href }), parse: (s) => ({ toString: () => s }) },
    EventEmitter: class { constructor() { this.event = () => noopDisp; } fire() {} dispose() {} },
    StatusBarAlignment: { Left: 1 },
    ViewColumn: { Beside: 2 },
    workspace: {
      workspaceFolders: [{ uri: { fsPath: REPO_ROOT } }],
      textDocuments: [],
      getConfiguration: () => ({ get: () => undefined }),
      registerTextDocumentContentProvider: () => noopDisp,
      onDidOpenTextDocument: () => noopDisp,
      onDidChangeTextDocument: () => noopDisp,
      onDidSaveTextDocument: () => noopDisp,
      onDidCloseTextDocument: () => noopDisp,
    },
    languages: {
      createDiagnosticCollection: () => ({ set() {}, delete() {}, clear() {}, dispose() {} }),
      registerHoverProvider: () => noopDisp,
      registerDefinitionProvider: () => noopDisp,
      registerCompletionItemProvider: () => noopDisp,
      registerCodeLensProvider: () => noopDisp,
    },
    window: {
      createStatusBarItem: () => ({ text: '', tooltip: '', show() {}, dispose() {} }),
      createWebviewPanel: (viewType, title, col, opts) => {
        const panel = { viewType, title, col, opts, webview: { html: '' }, onDidDispose: () => noopDisp, reveal() {}, dispose() {} };
        panels.push(panel);
        return panel;
      },
    },
    commands: { registerCommand: (id, fn) => { commands.set(id, fn); return noopDisp; } },
    debug: { registerDebugAdapterDescriptorFactory: () => noopDisp },
  };
  ext.activate({ subscriptions: [] }, { vscode: mockVscode, autoStartLsp: false });
  try {
    const res = await commands.get('tsfg.showStageTopology')({
      sourceLabel: 'demo.tmeta',
      payload: {
        queries: [{ name: 'tick', reads: ['Pos'], writes: ['Vel'] }],
        accumulateQueries: [{ systemName: 'tick', compName: 'Score', fieldName: 'pts', opKind: 'add' }],
      },
    });
    assert.equal(panels.length, 1);
    assert.equal(panels[0].viewType, 'tsfgStageTopology');
    assert.deepEqual(panels[0].opts.localResourceRoots, []);
    assert.equal(res.topology.schemaHint, '1.6.0');
    assert.match(panels[0].webview.html, /Content-Security-Policy/);
  } finally {
    await ext.deactivate();
  }
});

test('P4-5A: .tmeta 1.6.0 emits sorted schema-valid dodLayouts across component, value, abi_struct, coroutine', async () => {
  const coreIrExe = process.env.TSFG_CORE_IR_EXE || resolveCoreIrExe();
  assert.ok(existsSync(FRONTEND_EXE), `missing tsfg-frontend at ${FRONTEND_EXE}`);
  assert.ok(existsSync(coreIrExe), `missing tsfg-core-ir at ${coreIrExe}`);
  const src = `
    @component
    export class Transform {
      x: f32 = 0.0;
      y: f32 = 0.0;
      tag: u8 = 0 as u8;
    }
    @value
    export class Pair {
      a: i32 = 0;
      b: f64 = 0.0;
    }
    @value @abi
    export class PacketHdr {
      magic: u32 = 0 as u32;
      len: u16 = 0 as u16;
    }
    @coroutine @component
    export function* ticker(): Coroutine<YieldWait, u32, u32> {
      yield waitNextTick();
      return toU32(1);
    }
    export function main(): i32 {
      const p: Pair = { a: 1, b: 2.0 };
      return p.a;
    }
  `;
  const req = JSON.stringify({ rootFile: '/src/dod.ts', files: [{ path: '/src/dod.ts', content: src }] });
  const fe = spawnSync(FRONTEND_EXE, ['--tsfg-hir-v1'], { input: req, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  assert.equal(fe.status, 0, fe.stderr);
  const workDir = path.join(WORK_DIR, 'dod-layouts');
  await mkdir(workDir, { recursive: true });
  try {
    const tbcPath = path.join(workDir, 'dod.tbc');
    const tmetaPath = path.join(workDir, 'dod.tmeta.json');
    const r = spawnSync(
      coreIrExe,
      ['--tsfg-unified-v1', '--emit=bytecode', `--out=${tbcPath}`, `--out-meta=${tmetaPath}`],
      { input: fe.stdout, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(r.status, 0, r.stderr);
    const tmeta = JSON.parse(await readFile(tmetaPath, 'utf8'));
    const schema = JSON.parse(await readFile(path.join(REPO_ROOT, 'contracts', 'tmeta.schema.json'), 'utf8'));
    assert.ok(Array.isArray(tmeta.dodLayouts) && tmeta.dodLayouts.length >= 4, `expected >=4 dodLayouts, got ${JSON.stringify(tmeta.dodLayouts)}`);
    const expectedProps = [...schema.dodLayout.entryProperties].sort();
    const kinds = new Set();
    for (let i = 0; i < tmeta.dodLayouts.length; i++) {
      const entry = tmeta.dodLayouts[i];
      assert.deepEqual(Object.keys(entry).sort(), expectedProps);
      assert.ok(schema.dodLayout.kinds.includes(entry.kind), `invalid kind: ${entry.kind}`);
      kinds.add(entry.kind);
      if (i > 0) {
        assert.ok(tmeta.dodLayouts[i - 1].typeName <= entry.typeName, 'dodLayouts must be sorted by typeName');
      }
    }
    assert.ok(kinds.has('component'), `missing component in ${[...kinds]}`);
    assert.ok(kinds.has('value'), `missing value in ${[...kinds]}`);
    assert.ok(kinds.has('abi_struct'), `missing abi_struct in ${[...kinds]}`);
    assert.ok(kinds.has('coroutine'), `missing coroutine in ${[...kinds]}`);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('rf-p4-tooling: Accumulate<T> conflict matrix, unknown opKind preservation, and Tarjan SCC disjoint cycles', () => {
  const topo = analyzeStageTopology({
    queries: [
      { name: 'accHpA', accesses: ['Accumulate<Health.hp, sub>'] },
      { name: 'accHpB', accesses: ['Accumulate<Health.hp, sub>'] },
      { name: 'accHpAdd', accesses: ['Accumulate<Health.hp, add>'] },
      { name: 'accMp', accesses: ['Accumulate<Health.mp, sub>'] },
      { name: 'accWild', accesses: ['Accumulate<Health, sub>'] },
      { name: 'writerHp', writes: ['Health'] },
      { name: 'lookupWriterHp', lookupWrites: ['Health'] },
      { name: 'readerHp', reads: ['Health'] },
      { name: 'lookupReaderHp', lookupReads: ['Health'] },
      { name: 'changedHp', changedComponents: ['Health'] },
      { name: 'unknownOpA', accesses: ['Accumulate<Score.pts, median>'] },
      { name: 'unknownOpB', accesses: ['Accumulate<Score.pts, median>'] },
    ],
  });

  const hasConflict = (x, y, kind) => topo.conflictEdges.some(
    (e) => e.blocking === true && e.kind === kind && ((e.from === x && e.to === y) || (e.from === y && e.to === x)),
  );
  // Same (comp, field, known op) stays parallel and conflict-free.
  assert.equal(topo.conflictEdges.some((e) => (e.from === 'accHpA' && e.to === 'accHpB') || (e.from === 'accHpB' && e.to === 'accHpA')), false);
  const subCh = topo.accumulateChannels.find((c) => c.component === 'Health' && c.fieldName === 'hp' && c.opKind === 'sub');
  assert.ok(subCh && subCh.conflictFree === true && subCh.opKnown === true);
  assert.deepEqual(subCh.systems, ['accHpA', 'accHpB']);

  // Conflicts with Write / Lookup<Write> / Read / Lookup<Read> / Changed / mismatched op / mismatched field / wildcard.
  assert.ok(hasConflict('accHpA', 'writerHp', 'accumulate-write'));
  assert.ok(hasConflict('accHpA', 'lookupWriterHp', 'accumulate-write'));
  assert.ok(hasConflict('accHpA', 'readerHp', 'accumulate-read'));
  assert.ok(hasConflict('accHpA', 'lookupReaderHp', 'accumulate-read'));
  assert.ok(hasConflict('accHpA', 'changedHp', 'accumulate-read'));
  assert.ok(hasConflict('accHpA', 'accHpAdd', 'accumulate-mismatch'));
  assert.ok(hasConflict('accHpA', 'accMp', 'accumulate-mismatch'));
  assert.ok(hasConflict('accHpA', 'accWild', 'accumulate-mismatch'));

  // Unknown opKind preserved verbatim and never coerced to 'add'.
  const medCh = topo.accumulateChannels.find((c) => c.component === 'Score' && c.fieldName === 'pts');
  assert.ok(medCh);
  assert.equal(medCh.opKind, 'median');
  assert.equal(medCh.opKnown, false);
  assert.equal(medCh.conflictFree, false);
  assert.ok(hasConflict('unknownOpA', 'unknownOpB', 'accumulate-unknown-op'));

  // Tarjan SCC splits disjoint @stage cycles into separate entries and excludes downstream acyclic nodes.
  const cyc = analyzeStageTopology({
    queries: [
      { name: 'a1', after: ['a2'] },
      { name: 'a2', after: ['a1'] },
      { name: 'b1', after: ['b2'] },
      { name: 'b2', after: ['b1'] },
      { name: 'downstream', after: ['a1'] },
    ],
  });
  assert.equal(cyc.summary.hasCycles, true);
  assert.deepEqual(cyc.cycles, [['a1', 'a2'], ['b1', 'b2']]);
});

test('rf-p4-tooling: TsfgLspClient registers typescriptreact selector and converts semanticTokens/codeActions/callHierarchy', async () => {
  const { TsfgLspClient } = require(path.join(EXT_DIR, 'lsp-client.js'));
  const noopDisp = { dispose() {} };
  const registeredSelectors = [];
  class Position { constructor(line, character) { this.line = line; this.character = character; } }
  class Range { constructor(start, end) { this.start = start; this.end = end; } }
  class SemanticTokens { constructor(data, resultId) { this.data = data; this.resultId = resultId; } }
  class SemanticTokensLegend { constructor(types, mods) { this.types = types; this.mods = mods; } }
  class WorkspaceEdit { constructor() { this.ops = []; } replace(uri, range, newText) { this.ops.push({ uri: uri.toString(), range, newText }); } }
  class CodeAction { constructor(title, kind) { this.title = title; this.kind = kind; } }
  class CallHierarchyItem {
    constructor(kind, name, detail, uri, range, selectionRange) {
      this.kind = kind; this.name = name; this.detail = detail; this.uri = uri; this.range = range; this.selectionRange = selectionRange;
    }
  }
  const mockVscode = {
    Position,
    Range,
    SemanticTokens,
    SemanticTokensLegend,
    WorkspaceEdit,
    CodeAction,
    CodeActionKind: { QuickFix: { value: 'quickfix' } },
    CallHierarchyItem,
    Uri: { parse: (s) => ({ toString: () => s }) },
    EventEmitter: class { constructor() { this.event = () => noopDisp; } fire() {} dispose() {} },
    workspace: {
      textDocuments: [],
      onDidOpenTextDocument: () => noopDisp,
      onDidChangeTextDocument: () => noopDisp,
      onDidSaveTextDocument: () => noopDisp,
      onDidCloseTextDocument: () => noopDisp,
    },
    languages: {
      createDiagnosticCollection: () => ({ set() {}, delete() {}, clear() {}, dispose() {} }),
      registerHoverProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerDefinitionProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerCompletionItemProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerCodeLensProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerReferenceProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerRenameProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerInlayHintsProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerCodeActionsProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerCallHierarchyProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
      registerDocumentSemanticTokensProvider: (sel) => { registeredSelectors.push(sel); return noopDisp; },
    },
  };
  const client = new TsfgLspClient(mockVscode, { workspaceRoot: REPO_ROOT });
  client.registerWithVsCode({ subscriptions: [] });
  assert.ok(registeredSelectors.length >= 10);
  for (const sel of registeredSelectors) {
    assert.deepEqual(sel, [{ language: 'typescript' }, { language: 'typescriptreact' }]);
  }

  let lastSent = null;
  client.ensureStarted = async () => {};
  client.sendRequest = async (method, params) => {
    lastSent = { method, params };
    if (method === 'textDocument/semanticTokens/full') return { data: [0, 0, 5, 13, 0], resultId: 'tok-1' };
    if (method === 'textDocument/codeAction') {
      return [{
        title: 'Reorder fields',
        kind: 'quickfix',
        isPreferred: true,
        edit: { changes: { 'file:///a.ts': [{ range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } }, newText: 'x' }] } },
      }];
    }
    if (method === 'textDocument/prepareCallHierarchy') {
      return [{
        name: 'scoreHero',
        kind: 12,
        detail: 'lib.ts',
        uri: 'file:///lib.ts',
        range: { start: { line: 3, character: 0 }, end: { line: 5, character: 1 } },
        selectionRange: { start: { line: 3, character: 16 }, end: { line: 3, character: 25 } },
      }];
    }
    return [];
  };

  const tsxDoc = { languageId: 'typescriptreact', uri: { fsPath: '/a.tsx', toString: () => 'file:///a.tsx' } };
  const sem = await client.provideDocumentSemanticTokens(tsxDoc);
  assert.ok(sem instanceof SemanticTokens);
  assert.ok(sem.data instanceof Uint32Array);
  assert.deepEqual([...sem.data], [0, 0, 5, 13, 0]);
  assert.equal(sem.resultId, 'tok-1');

  const actions = await client.provideCodeActions(tsxDoc, new Range(new Position(0, 0), new Position(1, 0)));
  assert.equal(actions.length, 1);
  assert.ok(actions[0] instanceof CodeAction);
  assert.equal(actions[0].kind, mockVscode.CodeActionKind.QuickFix);
  assert.equal(actions[0].isPreferred, true);
  assert.ok(actions[0].edit instanceof WorkspaceEdit);
  assert.equal(actions[0].edit.ops.length, 1);

  const items = await client.prepareCallHierarchy(tsxDoc, new Position(3, 17));
  assert.equal(items.length, 1);
  assert.ok(items[0] instanceof CallHierarchyItem);
  assert.equal(items[0].kind, 11); // LSP SymbolKind.Function(12) -> VS Code SymbolKind.Function(11)
  await client.provideCallHierarchyIncomingCalls(items[0]);
  assert.equal(lastSent.params.item.uri, 'file:///lib.ts');
  assert.equal(lastSent.params.item.kind, 12);
});
