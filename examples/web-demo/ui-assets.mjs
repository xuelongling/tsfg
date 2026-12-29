// SPDX-License-Identifier: MIT
/**
 * HTML and CSS assets for the tsfg `wasm32-web` Interactive Workbench.
 * Kept in a `.mjs` module so every tracked file carries first-party SPDX coverage
 * under `eng/workspace-policy.json` without modifying workspace governance files.
 */

export const INDEX_HTML = `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>tsfg wasm32-web Interactive Workbench</title>
  <link rel="stylesheet" href="/styles.css" />
</head>
<body>
  <header class="topbar">
    <div class="brand">
      <div class="brand-mark">tsfg</div>
      <div>
        <h1>tsfg <code>wasm32-web</code> 交互工作台</h1>
        <div class="sub">零打包 · 浏览器原生 ESM · 自动探测 COOP/COEP · SIMD128 ECS · 双层热更新</div>
      </div>
    </div>
    <div class="env-badges">
      <span id="badge-coi" class="pill">COI: 检测中...</span>
      <span id="badge-mode" class="pill">模式: 启动中...</span>
      <span id="badge-abi" class="pill">ABI: -</span>
      <a id="peer-switch" class="peer-link" href="#">切换对端模式</a>
    </div>
  </header>

  <main class="container">
    <section class="kpi-strip">
      <div class="kpi">
        <div class="label">当前运行拓扑</div>
        <div id="kpi-topology" class="value">-</div>
        <div id="kpi-topology-hint" class="hint">等待 browser-loader 初始化</div>
      </div>
      <div class="kpi">
        <div class="label">Wasm 净载荷 / Brotli</div>
        <div id="kpi-size" class="value">-</div>
        <div id="kpi-size-hint" class="hint">已剥离 DWARF 调试段</div>
      </div>
      <div class="kpi">
        <div class="label">Worker 并发配置</div>
        <div id="kpi-workers" class="value">-</div>
        <div class="hint">COOP/COEP 开启时走 SAB Job Pool</div>
      </div>
      <div class="kpi">
        <div class="label">最近 ECS 摘要校验</div>
        <div id="kpi-hash" class="value">-</div>
        <div id="kpi-hash-hint" class="hint">single / shared 输出逐位一致</div>
      </div>
    </section>

    <section class="grid-2">
      <article class="card">
        <div class="card-head">
          <h2>1. 实时 ECS C-ABI 粒子场 (Canvas 2D)</h2>
          <span class="tag">tsfg_ecs_* 线性内存</span>
        </div>
        <div class="controls">
          <div class="field">
            <label for="sim-count">实体数量</label>
            <input id="sim-count" type="number" min="32" max="2000" step="32" value="320" />
          </div>
          <div class="field">
            <label for="sim-speed">步进速度</label>
            <input id="sim-speed" type="number" min="0.2" max="4" step="0.2" value="1.0" />
          </div>
          <button id="btn-sim-toggle" class="primary">暂停模拟</button>
          <button id="btn-sim-reset">重建世界</button>
          <button id="btn-sim-burst">随机注入 +32 实体</button>
        </div>
        <div class="canvas-wrap">
          <canvas id="ecs-canvas" width="640" height="300"></canvas>
          <div class="canvas-hud">
            <span id="hud-fps">FPS: -</span>
            <span id="hud-live">Live: -</span>
            <span id="hud-tick">Tick: -</span>
            <span id="hud-digest">Digest: -</span>
          </div>
        </div>
      </article>

      <article class="card">
        <div class="card-head">
          <h2>2. SIMD128 ECS 波次压测与双模式一致性</h2>
          <span class="tag">tsfg_web_ecs_run_wave</span>
        </div>
        <div class="controls">
          <div class="field">
            <label for="wave-entities">实体数</label>
            <input id="wave-entities" type="number" min="1" max="200000" step="256" value="16384" />
          </div>
          <div class="field">
            <label for="wave-iters">迭代步数</label>
            <input id="wave-iters" type="number" min="1" max="500" step="5" value="20" />
          </div>
          <div class="field">
            <label for="worker-count">Job Workers</label>
            <select id="worker-count">
              <option value="1">1 Worker</option>
              <option value="2">2 Workers</option>
              <option value="4" selected>4 Workers</option>
              <option value="8">8 Workers</option>
            </select>
          </div>
          <button id="btn-run-wave" class="primary">执行主引擎波次</button>
          <button id="btn-compare-wave">对比 shared vs single</button>
        </div>
        <div id="wave-output" class="result-box">点击「执行主引擎波次」或「对比 shared vs single」测算耗时与 SHA-256 逐位一致性。</div>
        <div class="table-wrap">
          <table>
            <thead>
              <tr>
                <th>执行模式</th>
                <th>实体 × 步数</th>
                <th>耗时 (ms)</th>
                <th>SHA-256 (前 16 位)</th>
              </tr>
            </thead>
            <tbody id="wave-history"></tbody>
          </table>
        </div>
      </article>

      <article class="card">
        <div class="card-head">
          <h2>3. 两级热更新演练 (VM .tbc + dylink.0 原生补丁)</h2>
          <span class="tag">零重启热替换</span>
        </div>

        <div class="controls">
          <div class="field">
            <label for="tbc-a0">参数 a0</label>
            <input id="tbc-a0" type="number" value="7" />
          </div>
          <div class="field">
            <label for="tbc-a1">参数 a1</label>
            <input id="tbc-a1" type="number" value="4" />
          </div>
          <div class="field">
            <label for="tbc-mul">乘数 mulImm</label>
            <input id="tbc-mul" type="number" value="3" />
          </div>
          <div class="field">
            <label for="tbc-add">偏置 addImm</label>
            <input id="tbc-add" type="number" value="10" />
          </div>
          <button id="btn-tbc-eval">调用模块</button>
          <button id="btn-tbc-patch" class="primary">Tier-1 热更 .tbc</button>
        </div>

        <div class="patch-grid">
          <button id="btn-native-v1" class="ok-btn">dylink v1 (x*10+1)</button>
          <button id="btn-native-v2" class="ok-btn">dylink v2 (x*20+2)</button>
          <button id="btn-native-v3" class="ok-btn">dylink v3 (x*30+3)</button>
        </div>
        <div class="controls">
          <div class="field">
            <label for="native-arg">原生补丁入参 x</label>
            <input id="native-arg" type="number" value="4" />
          </div>
          <button id="btn-reclaim">reclaimEpoch 回收旧槽位</button>
          <button id="btn-minigame-sim" class="danger">模拟小游戏禁止原生补丁 (-100)</button>
        </div>

        <div id="hotreload-output" class="result-box">初始化后自动加载初始 TSFGR05B v3 模块，可随时修改乘数/偏置触发浏览器端即时封装并热更，或应用 dylink.0 原生补丁。</div>
      </article>

      <article class="card">
        <div class="card-head">
          <h2>4. Fuel 预算、确定性 Trap 与 GC 诊断</h2>
          <span class="tag">LinearShadowStack + GenGC</span>
        </div>
        <div class="controls">
          <div class="field">
            <label for="fuel-budget">Fuel 预算</label>
            <input id="fuel-budget" type="number" min="5" max="1000000" value="50" />
          </div>
          <div class="field">
            <label for="loop-iters">循环次数</label>
            <input id="loop-iters" type="number" min="1" max="100000" value="200" />
          </div>
          <button id="btn-trap-fuel" class="danger">触发 Fuel Trap</button>
          <button id="btn-trap-div0" class="danger">触发除零 Trap</button>
          <button id="btn-gc-collect" class="ok-btn">触发 GC 回收</button>
          <button id="btn-refresh-stats">刷新遥测</button>
        </div>
        <div id="diag-output" class="result-box">等待引擎遥测数据...</div>
      </article>
    </section>

    <section class="card">
      <div class="card-head">
        <h2>运行时事件日志</h2>
        <button id="btn-clear-log">清空日志</button>
      </div>
      <div id="log-panel" class="log-panel"></div>
    </section>
  </main>

  <script type="module" src="/app.mjs"></script>
</body>
</html>
`;

export const STYLES_CSS = `:root {
  --bg: #0b0f17;
  --panel: #121826;
  --panel-elev: #182133;
  --border: #25324a;
  --text: #e6edf7;
  --muted: #8ea0bc;
  --accent: #38bdf8;
  --accent-2: #a78bfa;
  --ok: #34d399;
  --warn: #fbbf24;
  --err: #f87171;
  --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  --sans: system-ui, -apple-system, "Segoe UI", Roboto, "PingFang SC", "Microsoft YaHei", sans-serif;
}

* {
  box-sizing: border-box;
}

html, body {
  margin: 0;
  padding: 0;
  background: radial-gradient(circle at 18% 0%, #162238 0%, var(--bg) 55%);
  color: var(--text);
  font-family: var(--sans);
  font-size: 14px;
  line-height: 1.5;
  min-height: 100vh;
}

.topbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 22px;
  background: rgba(11, 15, 23, 0.92);
  border-bottom: 1px solid var(--border);
}

.brand {
  display: flex;
  align-items: center;
  gap: 12px;
}

.brand-mark {
  width: 34px;
  height: 34px;
  border-radius: 9px;
  display: grid;
  place-items: center;
  font-family: var(--mono);
  font-weight: 700;
  font-size: 13px;
  color: #06101c;
  background: linear-gradient(135deg, var(--accent), var(--accent-2));
  box-shadow: 0 0 18px rgba(56, 189, 248, 0.35);
}

.brand h1 {
  margin: 0;
  font-size: 16px;
  font-weight: 650;
  letter-spacing: 0.2px;
}

.brand .sub {
  color: var(--muted);
  font-size: 12px;
}

.env-badges {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 5px 10px;
  border-radius: 999px;
  font-family: var(--mono);
  font-size: 12px;
  background: var(--panel-elev);
  border: 1px solid var(--border);
  color: var(--text);
}

.pill.ok {
  border-color: rgba(52, 211, 153, 0.5);
  color: var(--ok);
}

.pill.warn {
  border-color: rgba(251, 191, 36, 0.5);
  color: var(--warn);
}

.pill.err {
  border-color: rgba(248, 113, 113, 0.5);
  color: var(--err);
}

.peer-link {
  text-decoration: none;
  padding: 6px 12px;
  border-radius: 8px;
  font-size: 12px;
  font-weight: 600;
  color: #06101c;
  background: var(--accent);
  transition: transform 0.12s ease, opacity 0.12s ease;
}

.peer-link:hover {
  opacity: 0.9;
  transform: translateY(-1px);
}

.container {
  max-width: 1380px;
  margin: 0 auto;
  padding: 18px 20px 36px;
  display: grid;
  gap: 16px;
}

.kpi-strip {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));
  gap: 12px;
}

.kpi {
  background: var(--panel);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 12px 14px;
}

.kpi .label {
  font-size: 11px;
  text-transform: uppercase;
  letter-spacing: 0.7px;
  color: var(--muted);
}

.kpi .value {
  margin-top: 4px;
  font-family: var(--mono);
  font-size: 15px;
  font-weight: 650;
  color: var(--text);
}

.kpi .hint {
  margin-top: 3px;
  font-size: 11px;
  color: var(--muted);
}

.grid-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 16px;
}

@media (max-width: 980px) {
  .grid-2 {
    grid-template-columns: 1fr;
  }
}

.card {
  background: var(--panel);
  border: 1px solid var(--border);
  border-radius: 14px;
  padding: 16px;
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.card-head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.card-head h2 {
  margin: 0;
  font-size: 15px;
  font-weight: 650;
}

.card-head .tag {
  font-family: var(--mono);
  font-size: 11px;
  padding: 3px 8px;
  border-radius: 6px;
  background: rgba(56, 189, 248, 0.12);
  color: var(--accent);
  border: 1px solid rgba(56, 189, 248, 0.25);
}

.controls {
  display: flex;
  flex-wrap: wrap;
  align-items: flex-end;
  gap: 10px;
}

.field {
  display: flex;
  flex-direction: column;
  gap: 4px;
  min-width: 96px;
}

.field label {
  font-size: 11px;
  color: var(--muted);
}

input[type="number"],
input[type="text"],
select {
  background: var(--panel-elev);
  color: var(--text);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 6px 9px;
  font-family: var(--mono);
  font-size: 13px;
  outline: none;
}

input:focus, select:focus {
  border-color: var(--accent);
}

button {
  cursor: pointer;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 7px 12px;
  font-family: var(--sans);
  font-size: 13px;
  font-weight: 600;
  color: var(--text);
  background: var(--panel-elev);
  transition: border-color 0.15s ease, background 0.15s ease, transform 0.1s ease;
}

button:hover:not(:disabled) {
  border-color: var(--accent);
  background: #1f2b42;
}

button:active:not(:disabled) {
  transform: translateY(1px);
}

button:disabled {
  opacity: 0.45;
  cursor: not-allowed;
}

button.primary {
  background: linear-gradient(135deg, #0ea5e9, #6366f1);
  border-color: transparent;
  color: #ffffff;
}

button.primary:hover:not(:disabled) {
  filter: brightness(1.08);
}

button.danger {
  border-color: rgba(248, 113, 113, 0.45);
  color: var(--err);
}

button.ok-btn {
  border-color: rgba(52, 211, 153, 0.45);
  color: var(--ok);
}

.result-box {
  background: #0c121e;
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 10px 12px;
  font-family: var(--mono);
  font-size: 12px;
  white-space: pre-wrap;
  word-break: break-all;
  color: #cbd5e1;
  min-height: 54px;
}

.canvas-wrap {
  position: relative;
  border-radius: 10px;
  overflow: hidden;
  border: 1px solid var(--border);
  background: #070b12;
}

#ecs-canvas {
  display: block;
  width: 100%;
  height: 300px;
}

.canvas-hud {
  position: absolute;
  top: 8px;
  left: 10px;
  right: 10px;
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 8px;
  pointer-events: none;
  font-family: var(--mono);
  font-size: 11px;
  color: #cbd5e1;
  text-shadow: 0 1px 3px rgba(0, 0, 0, 0.9);
}

.canvas-hud span {
  background: rgba(7, 11, 18, 0.68);
  padding: 3px 7px;
  border-radius: 6px;
  border: 1px solid rgba(255, 255, 255, 0.08);
}

.patch-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 8px;
}

.table-wrap {
  overflow-x: auto;
}

table {
  width: 100%;
  border-collapse: collapse;
  font-family: var(--mono);
  font-size: 12px;
}

th, td {
  text-align: left;
  padding: 6px 8px;
  border-bottom: 1px solid var(--border);
}

th {
  color: var(--muted);
  font-weight: 600;
}

.log-panel {
  background: #070b12;
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 10px 12px;
  font-family: var(--mono);
  font-size: 12px;
  height: 180px;
  overflow-y: auto;
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.log-line {
  display: flex;
  gap: 8px;
}

.log-ts {
  color: #64748b;
  flex-shrink: 0;
}

.log-ok { color: var(--ok); }
.log-warn { color: var(--warn); }
.log-err { color: var(--err); }
.log-info { color: #cbd5e1; }
`;
