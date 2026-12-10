// SPDX-License-Identifier: MIT
// Virtual Read-Only `.tbc` Bytecode Disassembly & `.tmeta` Layout Document Providers,
// plus Self-Contained Live `.tweak.json` Webview Panel Controller (Zero External Dependencies).
'use strict';

const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { resolveTsfgcSpawn } = require('./lsp-client.js');

const TBC_SCHEME = 'tsfg-tbc';
const TMETA_SCHEME = 'tsfg-tmeta';

function runTsfgcSync(tsfgcPath, args, opts = {}) {
  const spec = resolveTsfgcSpawn(tsfgcPath, args);
  return spawnSync(spec.command, spec.args, {
    cwd: opts.cwd || process.cwd(),
    env: opts.env || process.env,
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
}

function resolveTempRoot() {
  return process.env.TSFG_TEMP_DIR || process.env.TEMP || process.env.TMP || os.tmpdir();
}

function escapeHtml(text) {
  return String(text ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function extractTargetPathFromUri(uri) {
  if (uri && typeof uri.query === 'string' && uri.query.length > 0) {
    const params = new URLSearchParams(uri.query);
    const qPath = params.get('path');
    if (qPath) return qPath;
  }
  if (uri && typeof uri.fsPath === 'string' && uri.fsPath.length > 0) {
    return uri.fsPath;
  }
  if (uri && typeof uri.path === 'string' && uri.path.length > 0) {
    return decodeURIComponent(uri.path);
  }
  return '';
}

function extractFocusFnFromUri(uri) {
  if (uri && typeof uri.query === 'string' && uri.query.length > 0) {
    const params = new URLSearchParams(uri.query);
    return params.get('fn') || null;
  }
  return null;
}

/**
 * Format parsed `tsfgc inspect <file.tbc>` JSON into a clean read-only disassembly view.
 * @param {any} info
 * @param {string} sourceLabel
 * @param {string | null} [focusFn]
 */
function formatTbcDisassembly(info, sourceLabel, focusFn = null) {
  const lines = [
    `; tsfg Bytecode Disassembly (${sourceLabel})`,
    `; Format: ${info.magic} v${info.formatVersion} | Size: ${info.totalBytes} bytes | CodeVersion: ${info.codeVersion}`,
    `; ModuleID:     ${info.moduleIdHex}`,
    `; ABI Hash:     ${info.abiHashHex}`,
    `; Schema Hash:  ${info.staticSchemaHashHex}`,
    `; Globals: ${info.globalCount} | Strings: ${info.strCount} | Types: ${(info.typeTable || []).length} | Functions: ${(info.functions || []).length}`,
    '',
  ];

  if (Array.isArray(info.typeTable) && info.typeTable.length > 0) {
    lines.push('; --- Type Table ---');
    for (const td of info.typeTable) {
      lines.push(`;   type #${td.numericTypeId} kind=${td.kind} scalarFields=${td.scalarFields} refFields=${td.refFields} vtable=[${(td.vtableFnIndices || []).join(', ')}]`);
    }
    lines.push('');
  }

  for (let i = 0; i < (info.functions || []).length; i++) {
    const fn = info.functions[i];
    const fnName = fn.name || `fn_${i}`;
    const focusMark = focusFn && fnName === focusFn ? '  ; <-- selected' : '';
    const exportTag = fn.isExported ? 'export ' : '';
    lines.push(`${exportTag}func #${i} ${fnName}(params=${fn.paramCount}, regs=${fn.regCount}, refMask=${fn.refRegMask})${focusMark} {`);
    if (Array.isArray(fn.handlers) && fn.handlers.length > 0) {
      for (const h of fn.handlers) {
        lines.push(`  ; try [${h.tryStart}..${h.tryEnd}) -> handler pc=${h.handlerPc}${h.isFinally ? ' (finally)' : ''}`);
      }
    }
    for (const ins of fn.instructions || []) {
      const pc = String(ins.pc).padStart(4, '0');
      const op = String(ins.op).padEnd(20, ' ');
      const span = ins.span ? ` ; [${ins.span.start}..${ins.span.end}]` : '';
      lines.push(`  ${pc}: ${op} dst=r${ins.dst} a=r${ins.a} b=r${ins.b} imm=${ins.imm32}${span}`);
    }
    lines.push('}');
    lines.push('');
  }

  return lines.join('\n');
}

/**
 * Format `.tmeta` inspection JSON + raw `.tmeta` layout payload into a readable layout summary.
 * @param {any} inspectInfo
 * @param {any} rawPayload
 * @param {string} sourceLabel
 */
function formatTmetaLayout(inspectInfo, rawPayload, sourceLabel) {
  const lines = [
    `# tsfg .tmeta Reflection & ECS Layout (${sourceLabel})`,
    `Target:           ${inspectInfo.target || rawPayload?.target?.target || 'windows-x86_64-msvc'}`,
    `ABI Hash:         ${inspectInfo.abiHash || rawPayload?.abiHash || 'n/a'}`,
    `ReflectionDigest: ${inspectInfo.reflectionDigest || rawPayload?.reflectionDigest || 'n/a'}`,
    `ReflectionMode:   ${rawPayload?.reflectionMode || 'full'}`,
    '',
  ];

  const types = Array.isArray(rawPayload?.types) ? rawPayload.types : [];
  if (types.length > 0) {
    lines.push('## Component Layouts');
    for (const comp of types) {
      lines.push(`- ${comp.name} (size=${comp.size ?? '?'}B, align=${comp.align ?? '?'}B, stride=${comp.stride ?? comp.size ?? '?'}B)`);
      for (const f of comp.fields || []) {
        lines.push(`    +${String(f.offset ?? 0).padStart(3, ' ')}B  ${f.name}: ${f.type} (${f.size ?? '?'}B, align ${f.align ?? '?'}B)`);
      }
    }
    lines.push('');
  } else if (Array.isArray(inspectInfo.components) && inspectInfo.components.length > 0) {
    lines.push('## Components');
    for (const name of inspectInfo.components) {
      lines.push(`- ${name}`);
    }
    lines.push('');
  }

  const queries = inspectInfo.queries || rawPayload?.queries || [];
  if (Array.isArray(queries) && queries.length > 0) {
    lines.push('## ECS Queries & Conflict Waves');
    for (const q of queries) {
      lines.push(`- ${JSON.stringify(q)}`);
    }
    lines.push('');
  } else {
    lines.push('## ECS Queries & Conflict Waves');
    lines.push('- (none)');
    lines.push('');
  }

  return lines.join('\n');
}

function findNearestProjectRoot(startPath) {
  let cur = fs.existsSync(startPath) && fs.statSync(startPath).isDirectory()
    ? path.resolve(startPath)
    : path.dirname(path.resolve(startPath));
  for (let i = 0; i < 8; i++) {
    if (fs.existsSync(path.join(cur, 'tsfg.project.json'))) return cur;
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  return null;
}

function findDistArtifact(projectRoot, ext) {
  const distDir = path.join(projectRoot, 'dist');
  if (!fs.existsSync(distDir)) return null;
  const files = fs.readdirSync(distDir).filter((f) => f.endsWith(ext)).sort();
  return files.length > 0 ? path.join(distDir, files[0]) : null;
}

class TsfgDisasmContentProvider {
  constructor(vscode, options = {}) {
    this.vscode = vscode;
    this.tsfgcPath = options.tsfgcPath || 'tsfgc';
    this.env = options.env || process.env;
    this._onDidChange = new vscode.EventEmitter();
    this.onDidChange = this._onDidChange.event;
  }

  refresh(uri) {
    this._onDidChange.fire(uri);
  }

  buildUri(targetPath, focusFn = null) {
    const abs = path.resolve(targetPath);
    const base = path.basename(abs).replace(/\.ts$/i, '.tbc');
    const qs = new URLSearchParams({ path: abs });
    if (focusFn) qs.set('fn', focusFn);
    return this.vscode.Uri.parse(`${TBC_SCHEME}://inspect/${encodeURIComponent(base)}?${qs.toString()}`);
  }

  provideTextDocumentContent(uri) {
    const targetPath = extractTargetPathFromUri(uri);
    const focusFn = extractFocusFnFromUri(uri);
    if (!targetPath || !fs.existsSync(targetPath)) {
      return `; tsfg Bytecode Inspector: file not found '${targetPath}'\n`;
    }

    let tbcPath = targetPath;
    let tempFile = null;
    try {
      if (!targetPath.endsWith('.tbc')) {
        const tmpDir = path.join(resolveTempRoot(), 'tsfg-vscode-disasm');
        fs.mkdirSync(tmpDir, { recursive: true });
        tempFile = path.join(tmpDir, `disasm_${process.pid}_${Date.now()}.tbc`);
        const comp = runTsfgcSync(
          this.tsfgcPath,
          ['--ts', targetPath, '--emit', 'r05-bytecode', '--out', tempFile],
          { cwd: path.dirname(targetPath), env: this.env },
        );
        if (comp.status !== 0 || !fs.existsSync(tempFile)) {
          return `; tsfg Bytecode Inspector failed to compile '${targetPath}':\n; ${(comp.stderr || comp.stdout || '').trim()}\n`;
        }
        tbcPath = tempFile;
      }

      const insp = runTsfgcSync(this.tsfgcPath, ['inspect', tbcPath], {
        cwd: path.dirname(targetPath),
        env: this.env,
      });
      if (insp.status !== 0) {
        return `; tsfg Bytecode Inspector failed for '${tbcPath}':\n; ${(insp.stderr || insp.stdout || '').trim()}\n`;
      }
      const parsed = JSON.parse(insp.stdout);
      return formatTbcDisassembly(parsed, path.basename(targetPath), focusFn);
    } finally {
      if (tempFile && fs.existsSync(tempFile)) {
        try { fs.unlinkSync(tempFile); } catch {}
      }
    }
  }

  dispose() {
    this._onDidChange.dispose();
  }
}

class TsfgTmetaContentProvider {
  constructor(vscode, options = {}) {
    this.vscode = vscode;
    this.tsfgcPath = options.tsfgcPath || 'tsfgc';
    this.env = options.env || process.env;
    this._onDidChange = new vscode.EventEmitter();
    this.onDidChange = this._onDidChange.event;
  }

  refresh(uri) {
    this._onDidChange.fire(uri);
  }

  buildUri(targetPath) {
    const abs = path.resolve(targetPath);
    const base = path.basename(abs).endsWith('.tmeta') ? path.basename(abs) : `${path.basename(abs)}.tmeta`;
    const qs = new URLSearchParams({ path: abs });
    return this.vscode.Uri.parse(`${TMETA_SCHEME}://inspect/${encodeURIComponent(base)}?${qs.toString()}`);
  }

  provideTextDocumentContent(uri) {
    const targetPath = extractTargetPathFromUri(uri);
    if (!targetPath || !fs.existsSync(targetPath)) {
      return `# tsfg .tmeta Inspector: path not found '${targetPath}'\n`;
    }

    let tmetaPath = targetPath;
    if (!targetPath.endsWith('.tmeta')) {
      const projRoot = findNearestProjectRoot(targetPath);
      if (!projRoot) {
        return `# tsfg .tmeta Inspector: no tsfg.project.json found above '${targetPath}'\n`;
      }
      tmetaPath = findDistArtifact(projRoot, '.tmeta');
      if (!tmetaPath) {
        const built = runTsfgcSync(this.tsfgcPath, ['build', projRoot], { cwd: projRoot, env: this.env });
        if (built.status !== 0) {
          return `# tsfg .tmeta Inspector failed to build project '${projRoot}':\n${(built.stderr || built.stdout || '').trim()}\n`;
        }
        tmetaPath = findDistArtifact(projRoot, '.tmeta');
      }
      if (!tmetaPath || !fs.existsSync(tmetaPath)) {
        return `# tsfg .tmeta Inspector: no .tmeta artifact found in '${projRoot}/dist'\n`;
      }
    }

    const insp = runTsfgcSync(this.tsfgcPath, ['inspect', tmetaPath], {
      cwd: path.dirname(tmetaPath),
      env: this.env,
    });
    if (insp.status !== 0) {
      return `# tsfg .tmeta Inspector failed for '${tmetaPath}':\n${(insp.stderr || insp.stdout || '').trim()}\n`;
    }
    const inspectInfo = JSON.parse(insp.stdout);
    let rawPayload = null;
    try {
      const parsedRaw = JSON.parse(fs.readFileSync(tmetaPath, 'utf8'));
      rawPayload = parsedRaw.payload || parsedRaw;
    } catch {
      rawPayload = null;
    }
    return formatTmetaLayout(inspectInfo, rawPayload, path.basename(tmetaPath));
  }

  dispose() {
    this._onDidChange.dispose();
  }
}

function renderTweakPanelHtml(filePath, data) {
  const safePath = escapeHtml(filePath);
  const safeJson = JSON.stringify(data || { components: {} }).replace(/</g, '\\u003c');
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>tsfg Live Component Tweaks</title>
<style>
  body { font-family: var(--vscode-font-family, sans-serif); padding: 12px; color: var(--vscode-foreground, #ddd); background: var(--vscode-editor-background, #1e1e1e); }
  h2 { margin-top: 0; font-size: 16px; }
  .path { font-size: 12px; opacity: 0.8; margin-bottom: 12px; }
  .card { border: 1px solid var(--vscode-panel-border, #444); border-radius: 6px; padding: 10px; margin-bottom: 10px; }
  .row { display: flex; align-items: center; gap: 8px; margin: 6px 0; }
  .row label { min-width: 120px; font-weight: 600; }
  input[type="range"] { flex: 1; }
  input[type="number"] { width: 90px; }
</style>
</head>
<body>
  <h2>tsfg Live Component Tweaks</h2>
  <div class="path" id="file-path">${safePath}</div>
  <div id="controls"></div>
  <script>
    const vscode = typeof acquireVsCodeApi === 'function' ? acquireVsCodeApi() : { postMessage: () => {} };
    let state = ${safeJson};
    function render() {
      const root = document.getElementById('controls');
      root.innerHTML = '';
      const comps = state && state.components ? state.components : {};
      for (const [compName, fields] of Object.entries(comps)) {
        const card = document.createElement('div');
        card.className = 'card';
        const title = document.createElement('strong');
        title.textContent = compName;
        card.appendChild(title);
        for (const [fieldName, value] of Object.entries(fields || {})) {
          const row = document.createElement('div');
          row.className = 'row';
          const lbl = document.createElement('label');
          lbl.textContent = fieldName;
          row.appendChild(lbl);
          if (typeof value === 'boolean') {
            const cb = document.createElement('input');
            cb.type = 'checkbox';
            cb.checked = value;
            cb.addEventListener('change', () => {
              vscode.postMessage({ type: 'updateField', component: compName, field: fieldName, value: cb.checked });
            });
            row.appendChild(cb);
          } else {
            const numVal = Number(value) || 0;
            const range = document.createElement('input');
            range.type = 'range';
            range.min = String(Math.min(-100, numVal - 50));
            range.max = String(Math.max(100, numVal + 50));
            range.step = '0.1';
            range.value = String(numVal);
            const num = document.createElement('input');
            num.type = 'number';
            num.step = '0.1';
            num.value = String(numVal);
            const commit = (v) => {
              const parsed = Number(v);
              if (!Number.isFinite(parsed)) return;
              range.value = String(parsed);
              num.value = String(parsed);
              vscode.postMessage({ type: 'updateField', component: compName, field: fieldName, value: parsed });
            };
            range.addEventListener('input', () => commit(range.value));
            num.addEventListener('change', () => commit(num.value));
            row.appendChild(range);
            row.appendChild(num);
          }
          card.appendChild(row);
        }
        root.appendChild(card);
      }
    }
    window.addEventListener('message', (event) => {
      const msg = event.data;
      if (msg && (msg.type === 'state' || msg.type === 'tweakApplied')) {
        state = msg.data;
        render();
      }
    });
    render();
  </script>
</body>
</html>`;
}

class TweakPanelController {
  constructor(vscode, options = {}) {
    this.vscode = vscode;
    this.defaultRelativePath = options.defaultRelativePath || 'tweaks/live.tweak.json';
    this.panel = null;
    this.tweakFilePath = null;
    this.currentData = { components: {} };
    this._panelDisposables = [];
  }

  _readOrInitTweakFile(filePath) {
    const abs = path.resolve(filePath);
    if (fs.existsSync(abs)) {
      const raw = fs.readFileSync(abs, 'utf8').trim();
      if (raw) {
        return JSON.parse(raw);
      }
    }
    const initial = { components: {} };
    fs.mkdirSync(path.dirname(abs), { recursive: true });
    fs.writeFileSync(abs, JSON.stringify(initial, null, 2) + '\n', 'utf8');
    return initial;
  }

  _writeTweakFile(filePath, data) {
    const abs = path.resolve(filePath);
    fs.mkdirSync(path.dirname(abs), { recursive: true });
    fs.writeFileSync(abs, JSON.stringify(data, null, 2) + '\n', 'utf8');
  }

  /**
   * Validate and persist a tweak update message into the active `.tweak.json` file.
   * @param {{ type: string, component?: string, field?: string, value?: any, index?: number, entityId?: number, data?: any }} msg
   */
  applyMessage(msg) {
    if (!this.tweakFilePath) {
      throw new Error('tsfg tweak panel has no active .tweak.json file');
    }
    if (!msg || typeof msg !== 'object') return this.currentData;

    if (msg.type === 'reload') {
      this.currentData = this._readOrInitTweakFile(this.tweakFilePath);
      if (this.panel?.webview?.postMessage) {
        this.panel.webview.postMessage({ type: 'state', filePath: this.tweakFilePath, data: this.currentData });
      }
      return this.currentData;
    }

    if (msg.type === 'updateField') {
      const comp = String(msg.component || '').trim();
      const field = String(msg.field || '').trim();
      if (!comp || !field) throw new TypeError('r09-tweak-invalid: component and field are required');
      if (typeof msg.value !== 'number' && typeof msg.value !== 'boolean') {
        throw new TypeError(`r09-tweak-type-range: unsupported value type for ${comp}.${field}`);
      }
      if (typeof msg.value === 'number' && !Number.isFinite(msg.value)) {
        throw new TypeError(`r09-tweak-type-range: non-finite number for ${comp}.${field}`);
      }
      if (!this.currentData || typeof this.currentData !== 'object' || Array.isArray(this.currentData)) {
        this.currentData = { components: {} };
      }
      if (!this.currentData.components || typeof this.currentData.components !== 'object') {
        this.currentData.components = {};
      }
      if (!this.currentData.components[comp] || typeof this.currentData.components[comp] !== 'object') {
        this.currentData.components[comp] = {};
      }
      this.currentData.components[comp][field] = msg.value;
      this._writeTweakFile(this.tweakFilePath, this.currentData);
      if (this.panel?.webview?.postMessage) {
        this.panel.webview.postMessage({ type: 'tweakApplied', filePath: this.tweakFilePath, data: this.currentData });
      }
      return this.currentData;
    }

    if (msg.type === 'updateTweakEntry') {
      if (!Array.isArray(this.currentData.tweaks)) this.currentData.tweaks = [];
      const idx = Number.isInteger(msg.index) ? msg.index : this.currentData.tweaks.length;
      const entry = {
        component: String(msg.component || ''),
        entityId: Number(msg.entityId ?? 0),
        field: String(msg.field || ''),
        value: msg.value,
      };
      if (!entry.component || !entry.field) {
        throw new TypeError('r09-tweak-invalid: tweak entry requires component and field');
      }
      this.currentData.tweaks[idx] = entry;
      this._writeTweakFile(this.tweakFilePath, this.currentData);
      if (this.panel?.webview?.postMessage) {
        this.panel.webview.postMessage({ type: 'tweakApplied', filePath: this.tweakFilePath, data: this.currentData });
      }
      return this.currentData;
    }

    if (msg.type === 'replaceJson' && msg.data && typeof msg.data === 'object') {
      this.currentData = msg.data;
      this._writeTweakFile(this.tweakFilePath, this.currentData);
      if (this.panel?.webview?.postMessage) {
        this.panel.webview.postMessage({ type: 'tweakApplied', filePath: this.tweakFilePath, data: this.currentData });
      }
      return this.currentData;
    }

    return this.currentData;
  }

  open(tweakFilePath) {
    const absPath = path.resolve(tweakFilePath);
    this.tweakFilePath = absPath;
    this.currentData = this._readOrInitTweakFile(absPath);

    if (this.panel) {
      this.panel.webview.html = renderTweakPanelHtml(absPath, this.currentData);
      if (typeof this.panel.reveal === 'function') this.panel.reveal();
      return this.panel;
    }

    const viewColumn = this.vscode.ViewColumn?.Beside ?? 2;
    const panel = this.vscode.window.createWebviewPanel(
      'tsfgTweakPanel',
      'tsfg Live Component Tweaks',
      viewColumn,
      { enableScripts: true, retainContextWhenHidden: true },
    );
    this.panel = panel;
    panel.webview.html = renderTweakPanelHtml(absPath, this.currentData);

    const msgDisp = panel.webview.onDidReceiveMessage((msg) => {
      try {
        this.applyMessage(msg);
      } catch (err) {
        if (panel.webview.postMessage) {
          panel.webview.postMessage({ type: 'error', message: String(err?.message ?? err) });
        }
      }
    });
    const disposeDisp = panel.onDidDispose(() => {
      this.panel = null;
      this._clearPanelDisposables();
    });
    this._panelDisposables.push(msgDisp, disposeDisp);
    return panel;
  }

  _clearPanelDisposables() {
    for (const d of this._panelDisposables) {
      try { if (d && typeof d.dispose === 'function') d.dispose(); } catch {}
    }
    this._panelDisposables = [];
  }

  dispose() {
    this._clearPanelDisposables();
    if (this.panel) {
      try { if (typeof this.panel.dispose === 'function') this.panel.dispose(); } catch {}
      this.panel = null;
    }
  }
}

module.exports = {
  TBC_SCHEME,
  TMETA_SCHEME,
  TsfgDisasmContentProvider,
  TsfgTmetaContentProvider,
  TweakPanelController,
  formatTbcDisassembly,
  formatTmetaLayout,
  renderTweakPanelHtml,
};
