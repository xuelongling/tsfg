// SPDX-License-Identifier: MIT
// Read-Only Interactive SVG DAG / Wave Topology Webview Renderer & VS Code Controller.
// Strict CSP with cryptographic nonce, complete HTML/SVG escaping, zero innerHTML DOM sinks.
'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { analyzeStageTopology } = require('./stage-topology-analyzer.js');

function escapeHtml(value) {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function safeJsonForScript(value) {
  return JSON.stringify(value)
    .replace(/&/g, '\\u0026')
    .replace(/</g, '\\u003c')
    .replace(/>/g, '\\u003e')
    .replace(/\u2028/g, '\\u2028')
    .replace(/\u2029/g, '\\u2029');
}

function createCspNonce() {
  return crypto.randomBytes(16).toString('base64');
}

function buildCspHeader(nonce) {
  const safeNonce = String(nonce || '').replace(/[^A-Za-z0-9+/=_-]/g, '');
  return `default-src 'none'; img-src 'none'; style-src 'nonce-${safeNonce}'; script-src 'nonce-${safeNonce}'; base-uri 'none'; form-action 'none';`;
}

function layoutTopologyGraph(topology) {
  const colWidth = 240;
  const colGap = 96;
  const rowHeight = 104;
  const rowGap = 24;
  const padX = 48;
  const padY = 64;

  const waveCount = Math.max(1, topology.waves.length);
  const maxRows = topology.waves.reduce((m, w) => Math.max(m, w.systems.length), 1);
  const width = padX * 2 + waveCount * colWidth + Math.max(0, waveCount - 1) * colGap;
  const height = padY + 40 + maxRows * rowHeight + Math.max(0, maxRows - 1) * rowGap + padY;

  const nodes = new Map();
  const sysByName = new Map(topology.systems.map((s) => [s.name, s]));

  for (const wave of topology.waves) {
    const x = padX + wave.index * (colWidth + colGap);
    for (let r = 0; r < wave.systems.length; r++) {
      const name = wave.systems[r];
      const y = padY + 36 + r * (rowHeight + rowGap);
      nodes.set(name, {
        sys: sysByName.get(name),
        x,
        y,
        w: colWidth,
        h: rowHeight,
        cx: x + colWidth / 2,
        cy: y + rowHeight / 2,
        wave: wave.index,
      });
    }
  }

  return { width, height, colWidth, colGap, padX, padY, nodes };
}

function renderEdgePath(a, b, offsetIndex = 0) {
  if (a.wave === b.wave) {
    const sideX = a.x + a.w + 26 + offsetIndex * 10;
    const ay = a.cy;
    const by = b.cy;
    return `M ${a.x + a.w} ${ay} C ${sideX} ${ay}, ${sideX} ${by}, ${b.x + b.w} ${by}`;
  }
  const left = a.x < b.x ? a : b;
  const right = a.x < b.x ? b : a;
  const sx = left.x + left.w;
  const sy = left.cy + (offsetIndex % 3 - 1) * 6;
  const tx = right.x;
  const ty = right.cy + (offsetIndex % 3 - 1) * 6;
  const mx = (sx + tx) / 2;
  return `M ${sx} ${sy} C ${mx} ${sy}, ${mx} ${ty}, ${tx} ${ty}`;
}

function buildAccessSummary(sys) {
  const parts = [];
  if (sys.reads.length > 0) parts.push(`R:${sys.reads.join(',')}`);
  if (sys.writes.length > 0) parts.push(`W:${sys.writes.join(',')}`);
  if (sys.lookupReads.length > 0) parts.push(`LR:${sys.lookupReads.join(',')}`);
  if (sys.lookupWrites.length > 0) parts.push(`LW:${sys.lookupWrites.join(',')}`);
  if (sys.accumulates.length > 0) {
    parts.push(`ACC:${sys.accumulates.map((a) => `${a.compName}.${a.fieldName}(${a.opKind})`).join(',')}`);
  }
  return parts.length > 0 ? parts.join(' | ') : 'no component accesses';
}

function truncateLabel(text, maxLen = 30) {
  const s = String(text ?? '');
  return s.length > maxLen ? `${s.slice(0, maxLen - 3)}...` : s;
}

function renderTopologySvg(topology) {
  const layout = layoutTopologyGraph(topology);
  const parts = [];
  parts.push(
    `<svg id="topo-svg" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${layout.width} ${layout.height}" width="${layout.width}" height="${layout.height}" role="img" aria-label="tsfg stage wave topology">`,
  );
  parts.push('<defs>');
  parts.push('<marker id="arrow-stage" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#5aa2ff"/></marker>');
  parts.push('<marker id="arrow-ww" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#ff5c72"/></marker>');
  parts.push('<marker id="arrow-wr" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#ffb347"/></marker>');
  parts.push('<marker id="arrow-lw" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#d977ff"/></marker>');
  parts.push('</defs>');

  for (const wave of topology.waves) {
    const wx = layout.padX + wave.index * (layout.colWidth + layout.colGap) - 10;
    const wy = layout.padY - 26;
    const wh = layout.height - layout.padY * 2 + 26;
    parts.push(`<g class="wave-col" data-wave="${wave.index}">`);
    parts.push(`<rect class="wave-bg" x="${wx}" y="${wy}" width="${layout.colWidth + 20}" height="${wh}" rx="10"/>`);
    parts.push(`<text class="wave-title" x="${wx + 12}" y="${wy + 20}">Wave ${wave.index} (${wave.systems.length} parallel)</text>`);
    parts.push('</g>');
  }

  parts.push('<g class="edges-stage">');
  topology.stageEdges.forEach((edge, idx) => {
    const a = layout.nodes.get(edge.from);
    const b = layout.nodes.get(edge.to);
    if (!a || !b) return;
    const d = renderEdgePath(a, b, idx);
    parts.push(
      `<path class="edge edge-stage" data-from="${escapeHtml(edge.from)}" data-to="${escapeHtml(edge.to)}" d="${d}" marker-end="url(#arrow-stage)"><title>${escapeHtml(edge.label)}</title></path>`,
    );
  });
  parts.push('</g>');

  parts.push('<g class="edges-conflict">');
  topology.conflictEdges.forEach((edge, idx) => {
    const a = layout.nodes.get(edge.from);
    const b = layout.nodes.get(edge.to);
    if (!a || !b) return;
    const d = renderEdgePath(a, b, idx + 1);
    const cls = edge.kind === 'write-write'
      ? 'edge-ww'
      : (edge.kind === 'lookup-write' ? 'edge-lw' : 'edge-wr');
    const marker = edge.kind === 'write-write'
      ? 'arrow-ww'
      : (edge.kind === 'lookup-write' ? 'arrow-lw' : 'arrow-wr');
    const tip = `${edge.from} <-> ${edge.to}: ${edge.kind}${edge.components.length ? ' [' + edge.components.join(', ') + ']' : ''}`;
    parts.push(
      `<path class="edge ${cls}" data-kind="${escapeHtml(edge.kind)}" data-from="${escapeHtml(edge.from)}" data-to="${escapeHtml(edge.to)}" d="${d}" marker-end="url(#${marker})"><title>${escapeHtml(tip)}</title></path>`,
    );
  });
  parts.push('</g>');

  parts.push('<g class="edges-accumulate">');
  topology.accumulateEdges.forEach((edge, idx) => {
    const a = layout.nodes.get(edge.from);
    const b = layout.nodes.get(edge.to);
    if (!a || !b) return;
    const d = renderEdgePath(a, b, idx + 2);
    const tip = `conflict-free Accumulate<${edge.component}.${edge.fieldName}> (${edge.opKind}) between ${edge.from} and ${edge.to}`;
    parts.push(
      `<path class="edge edge-acc" data-from="${escapeHtml(edge.from)}" data-to="${escapeHtml(edge.to)}" d="${d}"><title>${escapeHtml(tip)}</title></path>`,
    );
  });
  parts.push('</g>');

  parts.push('<g class="nodes">');
  for (const node of layout.nodes.values()) {
    const sys = node.sys;
    const hasAcc = sys.accumulates.length > 0;
    const nodeCls = hasAcc ? 'sys-node has-acc' : 'sys-node';
    const stageText = sys.stage ? `@stage ${truncateLabel(sys.stage, 22)}` : 'unassigned stage';
    const accessLine = truncateLabel(buildAccessSummary(sys), 34);
    const badge = sys.conflictPeers.length > 0
      ? `${sys.conflictPeers.length} conflict${sys.conflictPeers.length === 1 ? '' : 's'}`
      : (hasAcc ? 'parallel acc' : 'isolated');
    parts.push(`<g class="${nodeCls}" data-system="${escapeHtml(sys.name)}" tabindex="0">`);
    parts.push(`<rect x="${node.x}" y="${node.y}" width="${node.w}" height="${node.h}" rx="8"/>`);
    parts.push(`<text class="node-name" x="${node.x + 12}" y="${node.y + 24}">${escapeHtml(truncateLabel(sys.name, 26))}</text>`);
    parts.push(`<text class="node-stage" x="${node.x + 12}" y="${node.y + 44}">${escapeHtml(stageText)}</text>`);
    parts.push(`<text class="node-access" x="${node.x + 12}" y="${node.y + 66}">${escapeHtml(accessLine)}</text>`);
    parts.push(`<text class="node-badge" x="${node.x + 12}" y="${node.y + 88}">${escapeHtml(badge)}</text>`);
    parts.push('</g>');
  }
  parts.push('</g>');
  parts.push('</svg>');
  return parts.join('\n');
}

/**
 * Render a self-contained read-only HTML document for the `@stage` Wave Topology panel.
 * @param {string} sourceLabel
 * @param {ReturnType<typeof analyzeStageTopology>} topology
 * @param {{ nonce?: string }} [opts]
 */
function renderStageTopologyHtml(sourceLabel, topology, opts = {}) {
  const nonce = opts.nonce || createCspNonce();
  const csp = buildCspHeader(nonce);
  const safeSource = escapeHtml(sourceLabel);
  const safeSchema = escapeHtml(topology.schemaHint);
  const svg = renderTopologySvg(topology);
  const safeData = safeJsonForScript({
    systems: topology.systems,
    conflictEdges: topology.conflictEdges,
    stageEdges: topology.stageEdges,
    accumulateChannels: topology.accumulateChannels,
    cycles: topology.cycles,
  });

  const cycleBanner = topology.summary.hasCycles
    ? `<div class="banner banner-warn">Warning: @stage partial-order cycle detected (${escapeHtml(topology.cycles.map((c) => c.join(' -> ')).join('; '))})</div>`
    : '';

  const accRows = topology.accumulateChannels.length > 0
    ? topology.accumulateChannels.map((ch) =>
      `<li><span class="pill pill-acc">conflict-free</span> ${escapeHtml(ch.component)}.${escapeHtml(ch.fieldName)} (${escapeHtml(ch.opKind)}): ${escapeHtml(ch.systems.join(', '))}</li>`,
    ).join('\n')
    : '<li class="muted">No Accumulate&lt;C&gt; parallel channels in this .tmeta artifact.</li>';

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<meta http-equiv="Content-Security-Policy" content="${escapeHtml(csp)}">
<title>tsfg @stage Wave Topology</title>
<style nonce="${escapeHtml(nonce)}">
  :root { color-scheme: dark; }
  body { margin: 0; font-family: var(--vscode-font-family, system-ui, sans-serif); background: var(--vscode-editor-background, #14171d); color: var(--vscode-foreground, #e5e9f0); }
  header { padding: 12px 16px; border-bottom: 1px solid var(--vscode-panel-border, #2b313c); display: flex; flex-wrap: wrap; gap: 12px; align-items: center; justify-content: space-between; }
  h1 { margin: 0; font-size: 15px; font-weight: 600; }
  .meta { font-size: 12px; opacity: 0.8; }
  .controls { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; font-size: 12px; }
  .stats { display: flex; flex-wrap: wrap; gap: 8px; padding: 10px 16px; border-bottom: 1px solid var(--vscode-panel-border, #2b313c); font-size: 12px; }
  .chip { padding: 2px 8px; border-radius: 999px; background: #222834; border: 1px solid #333c4d; }
  .pill-acc { display: inline-block; padding: 1px 6px; border-radius: 999px; background: #143f35; color: #5ef2c8; border: 1px solid #2b9d81; font-size: 11px; }
  .legend { display: flex; flex-wrap: wrap; gap: 14px; padding: 8px 16px; font-size: 11px; opacity: 0.9; }
  .legend span::before { content: ""; display: inline-block; width: 14px; height: 3px; margin-right: 6px; vertical-align: middle; }
  .lg-stage::before { background: #5aa2ff; }
  .lg-ww::before { background: #ff5c72; }
  .lg-wr::before { background: #ffb347; }
  .lg-lw::before { background: #d977ff; }
  .lg-acc::before { background: #38d9a9; border-top: 2px dashed #38d9a9; height: 0; }
  .banner { margin: 10px 16px; padding: 8px 12px; border-radius: 6px; font-size: 12px; }
  .banner-warn { background: #3f2d14; border: 1px solid #ffb347; color: #ffe0a3; }
  main { padding: 12px 16px; overflow: auto; }
  .svg-wrap { border: 1px solid #2b313c; border-radius: 8px; background: #0f1217; overflow: auto; }
  svg { display: block; transform-origin: 0 0; }
  .wave-bg { fill: #181c24; stroke: #2c3442; stroke-width: 1; }
  .wave-title { fill: #9fb0c8; font-size: 12px; font-weight: 600; }
  .sys-node { cursor: pointer; }
  .sys-node rect { fill: #202633; stroke: #475569; stroke-width: 1.5; }
  .sys-node.has-acc rect { stroke: #38d9a9; }
  .sys-node.selected rect { stroke: #ffffff; stroke-width: 2.5; fill: #293245; }
  .sys-node.dimmed { opacity: 0.35; }
  .node-name { fill: #f1f5f9; font-size: 13px; font-weight: 600; }
  .node-stage { fill: #7db4ff; font-size: 11px; }
  .node-access { fill: #cbd5e1; font-size: 10px; font-family: monospace; }
  .node-badge { fill: #94a3b8; font-size: 10px; }
  .edge { fill: none; stroke-width: 2; }
  .edge.dimmed { opacity: 0.14; }
  .edge-stage { stroke: #5aa2ff; stroke-dasharray: 5 4; }
  .edge-ww { stroke: #ff5c72; }
  .edge-wr { stroke: #ffb347; }
  .edge-lw { stroke: #d977ff; }
  .edge-acc { stroke: #38d9a9; stroke-dasharray: 3 4; stroke-width: 2; }
  .panels { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 12px; margin-top: 12px; }
  .card { border: 1px solid #2b313c; border-radius: 8px; padding: 10px 12px; background: #181c24; font-size: 12px; }
  .card h2 { margin: 0 0 8px 0; font-size: 13px; }
  .muted { opacity: 0.65; }
  ul { margin: 0; padding-left: 18px; }
  li { margin: 4px 0; }
</style>
</head>
<body>
<header>
  <div>
    <h1>tsfg @stage Wave Topology (Read-Only)</h1>
    <div class="meta">${safeSource} | .tmeta ${safeSchema}</div>
  </div>
  <div class="controls">
    <label><input type="checkbox" id="toggle-stage" checked> @stage edges</label>
    <label><input type="checkbox" id="toggle-conflict" checked> Conflict edges</label>
    <label><input type="checkbox" id="toggle-acc" checked> Accumulate&lt;C&gt; channels</label>
    <label>Zoom <input type="range" id="zoom" min="50" max="175" value="100"></label>
    <button type="button" id="reset-sel">Reset</button>
  </div>
</header>
<section class="stats">
  <span class="chip">Systems: ${topology.summary.totalSystems}</span>
  <span class="chip">Waves: ${topology.summary.totalWaves}</span>
  <span class="chip">Max Parallelism: ${topology.summary.maxParallelism}</span>
  <span class="chip">Blocking Conflicts: ${topology.summary.conflictCount}</span>
  <span class="chip">Accumulate Channels (Conflict-Free): ${topology.summary.accumulateChannelCount}</span>
</section>
<div class="legend">
  <span class="lg-stage">@stage order</span>
  <span class="lg-ww">Write/Write</span>
  <span class="lg-wr">Write/Read</span>
  <span class="lg-lw">Lookup&lt;Write&gt;</span>
  <span class="lg-acc">Accumulate&lt;C&gt; (conflict-free parallel)</span>
</div>
${cycleBanner}
<main>
  <div class="svg-wrap">${svg}</div>
  <div class="panels">
    <div class="card">
      <h2>Selected System</h2>
      <div id="inspector" class="muted">Click any system node to inspect its accesses and conflict peers.</div>
    </div>
    <div class="card">
      <h2>Accumulate&lt;C&gt; Parallel Channels</h2>
      <ul>${accRows}</ul>
    </div>
  </div>
</main>
<script nonce="${escapeHtml(nonce)}">
(function () {
  const data = ${safeData};
  const svg = document.getElementById('topo-svg');
  const inspector = document.getElementById('inspector');
  const nodes = Array.from(document.querySelectorAll('.sys-node'));
  const edges = Array.from(document.querySelectorAll('.edge'));
  const sysMap = new Map(data.systems.map((s) => [s.name, s]));

  function setGroupVisible(selector, visible) {
    const el = document.querySelector(selector);
    if (el) el.style.display = visible ? '' : 'none';
  }
  function clearSelection() {
    nodes.forEach((n) => n.classList.remove('selected', 'dimmed'));
    edges.forEach((e) => e.classList.remove('dimmed'));
    inspector.textContent = 'Click any system node to inspect its accesses and conflict peers.';
    inspector.className = 'muted';
  }
  function appendRow(parent, label, value) {
    const row = document.createElement('div');
    const b = document.createElement('strong');
    b.textContent = label + ': ';
    row.appendChild(b);
    row.appendChild(document.createTextNode(value));
    parent.appendChild(row);
  }
  function selectSystem(name) {
    const sys = sysMap.get(name);
    if (!sys) return;
    const related = new Set([name]);
    edges.forEach((e) => {
      const f = e.getAttribute('data-from');
      const t = e.getAttribute('data-to');
      if (f === name || t === name) {
        related.add(f);
        related.add(t);
        e.classList.remove('dimmed');
      } else {
        e.classList.add('dimmed');
      }
    });
    nodes.forEach((n) => {
      const id = n.getAttribute('data-system');
      n.classList.toggle('selected', id === name);
      n.classList.toggle('dimmed', !related.has(id));
    });
    inspector.textContent = '';
    inspector.className = '';
    appendRow(inspector, 'System', sys.name);
    appendRow(inspector, 'Wave', String(sys.wave));
    appendRow(inspector, 'Stage', sys.stage || 'unassigned');
    appendRow(inspector, 'Reads', sys.reads.join(', ') || 'none');
    appendRow(inspector, 'Writes', sys.writes.join(', ') || 'none');
    appendRow(inspector, 'Lookup<Read>', sys.lookupReads.join(', ') || 'none');
    appendRow(inspector, 'Lookup<Write>', sys.lookupWrites.join(', ') || 'none');
    appendRow(
      inspector,
      'Accumulate<C>',
      sys.accumulates.map((a) => a.compName + '.' + a.fieldName + ' (' + a.opKind + ')').join(', ') || 'none',
    );
    appendRow(inspector, 'Conflict Peers', sys.conflictPeers.join(', ') || 'none');
  }

  nodes.forEach((n) => {
    n.addEventListener('click', () => selectSystem(n.getAttribute('data-system')));
    n.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter' || ev.key === ' ') {
        ev.preventDefault();
        selectSystem(n.getAttribute('data-system'));
      }
    });
  });

  document.getElementById('toggle-stage').addEventListener('change', (e) => setGroupVisible('.edges-stage', e.target.checked));
  document.getElementById('toggle-conflict').addEventListener('change', (e) => setGroupVisible('.edges-conflict', e.target.checked));
  document.getElementById('toggle-acc').addEventListener('change', (e) => setGroupVisible('.edges-accumulate', e.target.checked));
  document.getElementById('zoom').addEventListener('input', (e) => {
    const scale = Number(e.target.value) / 100;
    svg.style.transform = 'scale(' + scale + ')';
  });
  document.getElementById('reset-sel').addEventListener('click', clearSelection);
})();
</script>
</body>
</html>`;
}

function findNearestTmetaFile(startPath) {
  if (!startPath) return null;
  const resolved = path.resolve(startPath);
  if (resolved.endsWith('.tmeta') && fs.existsSync(resolved)) return resolved;
  let cur = fs.existsSync(resolved) && fs.statSync(resolved).isDirectory()
    ? resolved
    : path.dirname(resolved);
  for (let i = 0; i < 8; i++) {
    const distDir = path.join(cur, 'dist');
    if (fs.existsSync(distDir) && fs.statSync(distDir).isDirectory()) {
      const candidates = fs.readdirSync(distDir).filter((f) => f.endsWith('.tmeta')).sort();
      if (candidates.length > 0) return path.join(distDir, candidates[0]);
    }
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  return null;
}

class StageTopologyPanelController {
  constructor(vscode) {
    this.vscode = vscode;
    this.panel = null;
    this._disposables = [];
  }

  openFromInput(sourceLabel, rawOrObject) {
    const topology = analyzeStageTopology(rawOrObject);
    const html = renderStageTopologyHtml(sourceLabel, topology);
    if (this.panel) {
      this.panel.webview.html = html;
      if (typeof this.panel.reveal === 'function') this.panel.reveal();
      return { panel: this.panel, topology };
    }
    const viewColumn = this.vscode.ViewColumn?.Beside ?? 2;
    const panel = this.vscode.window.createWebviewPanel(
      'tsfgStageTopology',
      'tsfg @stage Wave Topology',
      viewColumn,
      { enableScripts: true, retainContextWhenHidden: true, localResourceRoots: [] },
    );
    this.panel = panel;
    panel.webview.html = html;
    const disp = panel.onDidDispose(() => {
      this.panel = null;
      this._clearDisposables();
    });
    this._disposables.push(disp);
    return { panel, topology };
  }

  open(targetPath) {
    const tmetaPath = findNearestTmetaFile(targetPath);
    if (!tmetaPath) {
      throw new Error(`tsfg: no .tmeta artifact found near '${targetPath}'`);
    }
    const raw = fs.readFileSync(tmetaPath, 'utf8');
    return this.openFromInput(path.basename(tmetaPath), raw);
  }

  _clearDisposables() {
    for (const d of this._disposables) {
      try { if (d && typeof d.dispose === 'function') d.dispose(); } catch {}
    }
    this._disposables = [];
  }

  dispose() {
    this._clearDisposables();
    if (this.panel) {
      try { if (typeof this.panel.dispose === 'function') this.panel.dispose(); } catch {}
      this.panel = null;
    }
  }
}

module.exports = {
  StageTopologyPanelController,
  buildCspHeader,
  createCspNonce,
  escapeHtml,
  findNearestTmetaFile,
  renderStageTopologyHtml,
  renderTopologySvg,
  safeJsonForScript,
};
