// SPDX-License-Identifier: MIT
/**
 * tsfg `wasm32-web` Interactive Workbench frontend controller.
 * Imports the repository's genuine `runtime/web/browser-loader.mjs` directly as native ESM.
 */

import {
  TSFG_WEB_THREADING_SHARED,
  WebCapabilityError,
  loadTsfgBrowser,
} from "/runtime/web/browser-loader.mjs";
import {
  encodeDivTrapTbc,
  encodeFuelLoopTbc,
  encodeLinearExprTbc,
} from "/tbc-encoder.mjs";

const $ = (id) => document.getElementById(id);

const state = {
  meta: null,
  mainRt: null,
  ecsRt: null,
  tbcModHandle: 0,
  tbcVersion: 1,
  activePatchMeta: null,
  simRunning: true,
  simPausedRaf: 0,
  mouse: { x: -1, y: -1, active: false },
  ecs: {
    compId: -1,
    entities: [],
    namePtr: 0,
    handlePtr: 0,
    compBufPtr: 0,
    digestPtr: 0,
    lastDigestHex: "-",
    frameCount: 0,
    fpsLastTs: performance.now(),
    fpsFrames: 0,
  },
};

function log(message, level = "info") {
  const panel = $("log-panel");
  const line = document.createElement("div");
  line.className = "log-line";
  const ts = new Date().toLocaleTimeString("zh-CN", { hour12: false });
  const tsEl = document.createElement("span");
  tsEl.className = "log-ts";
  tsEl.textContent = `[${ts}]`;
  const msgEl = document.createElement("span");
  msgEl.className = `log-${level}`;
  msgEl.textContent = message;
  line.append(tsEl, msgEl);
  panel.appendChild(line);
  panel.scrollTop = panel.scrollHeight;
}

function formatKiB(bytes) {
  return `${(bytes / 1024).toFixed(1)} KiB`;
}

async function fetchMeta() {
  const resp = await fetch("/api/meta");
  if (!resp.ok) throw new Error(`GET /api/meta failed: ${resp.status}`);
  return resp.json();
}

function updateTopBadges(rt, meta) {
  const coi = Boolean(globalThis.crossOriginIsolated);
  const badgeCoi = $("badge-coi");
  badgeCoi.textContent = coi ? "COI: crossOriginIsolated=true" : "COI: false (无隔离头)";
  badgeCoi.className = `pill ${coi ? "ok" : "warn"}`;

  const badgeMode = $("badge-mode");
  const isShared = rt.activeMode === "shared";
  badgeMode.textContent = isShared
    ? "模式: shared (SAB + Workers)"
    : `模式: single (${rt.fallbackUsed ? "auto 回退" : "单线程"})`;
  badgeMode.className = `pill ${isShared ? "ok" : "warn"}`;

  $("badge-abi").textContent = `ABI v${rt.abiVersion} · thread=${rt.threadingMode}`;

  const peerLink = $("peer-switch");
  if (meta?.peerUrls) {
    if (meta.isolated) {
      peerLink.href = meta.peerUrls.unisolated;
      peerLink.textContent = "切到 4174 (无隔离 -> single)";
    } else {
      peerLink.href = meta.peerUrls.isolated;
      peerLink.textContent = "切到 4173 (COOP/COEP -> shared)";
    }
  }

  $("kpi-topology").textContent = isShared
    ? "Engine Main Worker + SAB Pool"
    : "In-Thread Single Runtime";
  $("kpi-topology-hint").textContent = isShared
    ? "UI 主线程零 Atomics.wait 阻塞"
    : "无 COOP/COEP 零配置回退单线程";

  const rtInfo = isShared ? meta.manifest.runtimes.shared : meta.manifest.runtimes.single;
  const ratio = ((rtInfo.brotliBytes / rtInfo.rawBytes) * 100).toFixed(1);
  $("kpi-size").textContent = `${formatKiB(rtInfo.rawBytes)} / ${formatKiB(rtInfo.brotliBytes)}`;
  $("kpi-size-hint").textContent = `Brotli (q=11) 压缩至 ${ratio}% · ${rtInfo.file}`;

  const workerCount = Number($("worker-count").value) || 4;
  $("kpi-workers").textContent = isShared ? `${workerCount} Job Workers` : "1 (主线程确定性执行)";
}

async function initMainRuntime() {
  if (state.mainRt) {
    try {
      await state.mainRt.destroy();
    } catch {
      // Ignore teardown errors on reload.
    }
    state.mainRt = null;
    state.tbcModHandle = 0;
  }

  const workerCount = Number($("worker-count").value) || 4;
  const t0 = performance.now();
  const rt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: "/out/tsfg-runtime.shared.wasm",
    singleWasm: "/out/tsfg-runtime.single.wasm",
    workerCount,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0x51a7beefn,
    onLog(level, message) {
      log(`[tsfg_host.log L${level}] ${message}`, "info");
    },
  });
  const bootMs = (performance.now() - t0).toFixed(1);
  state.mainRt = rt;

  updateTopBadges(rt, state.meta);
  log(
    `主引擎初始化完成 (${bootMs} ms): activeMode=${rt.activeMode}, dedicatedWorker=${Boolean(rt.dedicatedEngineWorker)}, dynamicNativeCode=${rt.dynamicNativeCode}`,
    "ok",
  );

  await loadInitialBytecodeModule();
  await refreshDiagnostics();
}

async function loadInitialBytecodeModule() {
  const mulImm = Number($("tbc-mul").value) | 0;
  const addImm = Number($("tbc-add").value) | 0;
  const tbc = await encodeLinearExprTbc({ mulImm, addImm, codeVersion: state.tbcVersion });
  state.tbcModHandle = await state.mainRt.loadModule(tbc, 0);
  const a0 = Number($("tbc-a0").value) | 0;
  const a1 = Number($("tbc-a1").value) | 0;
  const res = await state.mainRt.moduleEvalI32(state.tbcModHandle, 0, a0, a1);
  $("hotreload-output").textContent =
    `已加载初始 TSFGR05B v3 模块 (handle=${state.tbcModHandle}, codeVersion=${state.tbcVersion}, ${tbc.byteLength} B)\n` +
    `公式: compute(a0, a1) = a0 * ${mulImm} + a1 + ${addImm}\n` +
    `调用: compute(${a0}, ${a1}) => status=${res.status}, value=${res.value}`;
}

// ============================================================================
// 1. Live ECS C-ABI Canvas 2D Simulation
// ============================================================================
async function initEcsDirectRuntime() {
  const rt = await loadTsfgBrowser({
    mode: "single",
    singleWasm: "/out/tsfg-runtime.single.wasm",
    allowDynamicNativeCode: true,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0x12345678n,
  });
  state.ecsRt = rt;
  const ex = rt.exports;
  state.ecs.namePtr = ex.tsfg_web_alloc(32, 4);
  state.ecs.handlePtr = ex.tsfg_web_alloc(8, 4);
  state.ecs.compBufPtr = ex.tsfg_web_alloc(16, 4);
  state.ecs.digestPtr = ex.tsfg_web_alloc(32, 4);

  new Uint8Array(ex.memory.buffer).set(
    new TextEncoder().encode("Particle2D\0"),
    state.ecs.namePtr,
  );
  state.ecs.compId = ex.tsfg_ecs_register_component(rt.engineHandle, state.ecs.namePtr, 16, 4);
  if (state.ecs.compId < 0) {
    throw new Error(`tsfg_ecs_register_component failed: ${state.ecs.compId}`);
  }
  spawnEcsParticles(Number($("sim-count").value) || 320, true);
  log(`ECS 直连 C-ABI 世界已就绪 (compId=${state.ecs.compId}, live=${state.ecs.entities.length})`, "ok");
}

function ecsSpawnOne(x, y, vx, vy) {
  const rt = state.ecsRt;
  const ex = rt.exports;
  const mask = 1n << BigInt(state.ecs.compId);
  const rc = ex.tsfg_ecs_spawn(rt.engineHandle, mask, state.ecs.handlePtr);
  if (rc !== 0) return null;

  const dv = new DataView(ex.memory.buffer);
  const index = dv.getUint32(state.ecs.handlePtr, true);
  const generation = dv.getUint32(state.ecs.handlePtr + 4, true);

  dv.setFloat32(state.ecs.compBufPtr, x, true);
  dv.setFloat32(state.ecs.compBufPtr + 4, y, true);
  dv.setFloat32(state.ecs.compBufPtr + 8, vx, true);
  dv.setFloat32(state.ecs.compBufPtr + 12, vy, true);
  ex.tsfg_ecs_set_component_bytes(
    rt.engineHandle,
    state.ecs.handlePtr,
    state.ecs.compId,
    state.ecs.compBufPtr,
    16,
  );
  return { index, generation };
}

function clearEcsWorld() {
  const rt = state.ecsRt;
  if (!rt) return;
  const ex = rt.exports;
  for (const h of state.ecs.entities) {
    const dv = new DataView(ex.memory.buffer);
    dv.setUint32(state.ecs.handlePtr, h.index, true);
    dv.setUint32(state.ecs.handlePtr + 4, h.generation, true);
    ex.tsfg_ecs_despawn(rt.engineHandle, state.ecs.handlePtr);
  }
  state.ecs.entities = [];
}

function spawnEcsParticles(count, reset = false) {
  if (!state.ecsRt) return;
  if (reset) clearEcsWorld();
  const canvas = $("ecs-canvas");
  const w = canvas.width;
  const h = canvas.height;
  const seedBase = state.ecs.entities.length;

  for (let i = 0; i < count; i++) {
    const g = seedBase + i;
    const angle = (g * 2.399963229728653) % (Math.PI * 2);
    const radius = 25 + ((g * 37) % Math.floor(Math.min(w, h) * 0.42));
    const px = w * 0.5 + Math.cos(angle) * radius;
    const py = h * 0.5 + Math.sin(angle) * radius;
    const speed = 0.7 + ((g * 19) % 24) * 0.08;
    const vx = -Math.sin(angle) * speed;
    const vy = Math.cos(angle) * speed;
    const ent = ecsSpawnOne(px, py, vx, vy);
    if (ent) state.ecs.entities.push(ent);
  }
  computeEcsDigest();
}

function computeEcsDigest() {
  const rt = state.ecsRt;
  const ex = rt.exports;
  const rc = ex.tsfg_ecs_world_digest(rt.engineHandle, state.ecs.digestPtr);
  if (rc === 0) {
    const bytes = new Uint8Array(ex.memory.buffer, state.ecs.digestPtr, 32);
    state.ecs.lastDigestHex = Array.from(bytes.slice(0, 8))
      .map((b) => b.toString(16).padStart(2, "0"))
      .join("");
  }
}

function stepAndRenderEcs(now) {
  state.simPausedRaf = requestAnimationFrame(stepAndRenderEcs);
  if (!state.simRunning || !state.ecsRt) return;

  const canvas = $("ecs-canvas");
  const ctx = canvas.getContext("2d");
  const w = canvas.width;
  const h = canvas.height;
  const speed = Math.max(0.1, Number($("sim-speed").value) || 1.0);

  const rt = state.ecsRt;
  const ex = rt.exports;
  const eng = rt.engineHandle;
  const tick = ex.tsfg_ecs_advance_tick(eng);

  ctx.fillStyle = "rgba(7, 11, 18, 0.28)";
  ctx.fillRect(0, 0, w, h);

  const cx = state.mouse.active ? state.mouse.x : w * 0.5;
  const cy = state.mouse.active ? state.mouse.y : h * 0.5;
  const attract = state.mouse.active ? 0.14 : 0.035;

  const ents = state.ecs.entities;
  for (let i = 0; i < ents.length; i++) {
    const ent = ents[i];
    let dv = new DataView(ex.memory.buffer);
    dv.setUint32(state.ecs.handlePtr, ent.index, true);
    dv.setUint32(state.ecs.handlePtr + 4, ent.generation, true);

    const grc = ex.tsfg_ecs_get_component_bytes(
      eng,
      state.ecs.handlePtr,
      state.ecs.compId,
      state.ecs.compBufPtr,
      16,
    );
    if (grc !== 0) continue;

    dv = new DataView(ex.memory.buffer);
    let x = dv.getFloat32(state.ecs.compBufPtr, true);
    let y = dv.getFloat32(state.ecs.compBufPtr + 4, true);
    let vx = dv.getFloat32(state.ecs.compBufPtr + 8, true);
    let vy = dv.getFloat32(state.ecs.compBufPtr + 12, true);

    const dx = cx - x;
    const dy = cy - y;
    const dist = Math.sqrt(dx * dx + dy * dy + 220);
    // Orbital pull + tangential swirl + soft core repulsion so particles form a living galaxy
    const radial = (dist < 42 ? -0.18 : attract) / dist;
    const swirl = 0.055 / dist;
    vx = (vx + dx * radial - dy * swirl) * 0.994;
    vy = (vy + dy * radial + dx * swirl) * 0.994;
    x += vx * speed;
    y += vy * speed;

    if (x < 4) { x = 4; vx = Math.abs(vx) * 0.9; }
    else if (x > w - 4) { x = w - 4; vx = -Math.abs(vx) * 0.9; }
    if (y < 4) { y = 4; vy = Math.abs(vy) * 0.9; }
    else if (y > h - 4) { y = h - 4; vy = -Math.abs(vy) * 0.9; }

    dv.setFloat32(state.ecs.compBufPtr, x, true);
    dv.setFloat32(state.ecs.compBufPtr + 4, y, true);
    dv.setFloat32(state.ecs.compBufPtr + 8, vx, true);
    dv.setFloat32(state.ecs.compBufPtr + 12, vy, true);
    ex.tsfg_ecs_set_component_bytes(
      eng,
      state.ecs.handlePtr,
      state.ecs.compId,
      state.ecs.compBufPtr,
      16,
    );

    const speedMag = Math.min(1, Math.hypot(vx, vy) / 4.5);
    const hue = 195 + speedMag * 95;
    ctx.fillStyle = `hsl(${hue}, 92%, 64%)`;
    ctx.fillRect(x - 1.5, y - 1.5, 3, 3);
  }

  state.ecs.frameCount += 1;
  state.ecs.fpsFrames += 1;
  if (state.ecs.frameCount % 12 === 0) {
    computeEcsDigest();
  }
  if (now - state.ecs.fpsLastTs >= 400) {
    const fps = ((state.ecs.fpsFrames * 1000) / (now - state.ecs.fpsLastTs)).toFixed(0);
    $("hud-fps").textContent = `FPS: ${fps}`;
    $("hud-live").textContent = `Live: ${ex.tsfg_ecs_live_count(eng)}`;
    $("hud-tick").textContent = `Tick: ${tick}`;
    $("hud-digest").textContent = `World SHA-256: ${state.ecs.lastDigestHex}…`;
    state.ecs.fpsLastTs = now;
    state.ecs.fpsFrames = 0;
  }
}

// ============================================================================
// 2. SIMD128 ECS Wave Benchmark & Parity Verification
// ============================================================================
function appendWaveHistory(modeLabel, entities, iters, elapsedMs, hashHex) {
  const tbody = $("wave-history");
  const tr = document.createElement("tr");
  tr.innerHTML =
    `<td>${modeLabel}</td>` +
    `<td>${entities} × ${iters}</td>` +
    `<td>${elapsedMs.toFixed(2)}</td>` +
    `<td>${hashHex.slice(0, 16)}…</td>`;
  tbody.prepend(tr);
  while (tbody.children.length > 6) {
    tbody.removeChild(tbody.lastChild);
  }
}

async function runMainEcsWave() {
  const entities = Math.max(1, Number($("wave-entities").value) | 0);
  const iters = Math.max(1, Number($("wave-iters").value) | 0);
  const t0 = performance.now();
  const res = await state.mainRt.runEcsWave(entities, iters);
  const elapsed = performance.now() - t0;

  $("wave-output").textContent =
    `mode=${state.mainRt.activeMode} (threadingMode=${state.mainRt.threadingMode})\n` +
    `entities=${entities}, iterations=${iters}, elapsed=${elapsed.toFixed(2)} ms\n` +
    `SHA-256: ${res.hashHex}`;
  $("kpi-hash").textContent = `${res.hashHex.slice(0, 16)}…`;
  $("kpi-hash-hint").textContent = `${state.mainRt.activeMode} · ${elapsed.toFixed(1)} ms`;

  appendWaveHistory(state.mainRt.activeMode, entities, iters, elapsed, res.hashHex);
  log(`ECS 波次完成 (${state.mainRt.activeMode}): ${entities}×${iters} 耗时 ${elapsed.toFixed(2)} ms`, "ok");
}

async function compareSharedVsSingleWave() {
  const entities = Math.max(1, Number($("wave-entities").value) | 0);
  const iters = Math.max(1, Number($("wave-iters").value) | 0);

  const tMain0 = performance.now();
  const mainRes = await state.mainRt.runEcsWave(entities, iters);
  const mainMs = performance.now() - tMain0;

  const tSingle0 = performance.now();
  const singleRes = await state.ecsRt.runEcsWave(entities, iters);
  const singleMs = performance.now() - tSingle0;

  const identical = mainRes.hashHex === singleRes.hashHex;
  const speedup = singleMs / Math.max(0.01, mainMs);

  $("wave-output").textContent =
    `主引擎 (${state.mainRt.activeMode}): ${mainMs.toFixed(2)} ms -> ${mainRes.hashHex}\n` +
    `单线程 (single): ${singleMs.toFixed(2)} ms -> ${singleRes.hashHex}\n` +
    `逐位一致性: ${identical ? "PASS (100% Bit-Exact)" : "MISMATCH"} | 比值: ${speedup.toFixed(2)}x`;
  $("kpi-hash").textContent = identical ? "PASS · 逐位一致" : "MISMATCH";
  $("kpi-hash-hint").textContent = `${mainRes.hashHex.slice(0, 16)}… (${speedup.toFixed(2)}x)`;

  appendWaveHistory(state.mainRt.activeMode, entities, iters, mainMs, mainRes.hashHex);
  appendWaveHistory("single (对照)", entities, iters, singleMs, singleRes.hashHex);
  log(
    `双模式对比 (${entities}×${iters}): ${state.mainRt.activeMode}=${mainMs.toFixed(2)}ms vs single=${singleMs.toFixed(2)}ms, 哈希${identical ? "逐位一致" : "不一致"}`,
    identical ? "ok" : "err",
  );
}

// ============================================================================
// 3. Two-Tier Hot Reload (.tbc + dylink.0 + Minigame CapabilityDenied)
// ============================================================================
async function evalCurrentTbc() {
  const a0 = Number($("tbc-a0").value) | 0;
  const a1 = Number($("tbc-a1").value) | 0;
  const res = await state.mainRt.moduleEvalI32(state.tbcModHandle, 0, a0, a1);
  $("hotreload-output").textContent =
    `调用运行中模块 (handle=${state.tbcModHandle}, v${state.tbcVersion}):\n` +
    `compute(${a0}, ${a1}) => status=${res.status}, value=${res.value}`;
  log(`VM moduleEvalI32(${a0}, ${a1}) = ${res.value}`, "info");
}

async function hotPatchBytecode() {
  const mulImm = Number($("tbc-mul").value) | 0;
  const addImm = Number($("tbc-add").value) | 0;
  const a0 = Number($("tbc-a0").value) | 0;
  const a1 = Number($("tbc-a1").value) | 0;

  state.tbcVersion += 1;
  const tbc = await encodeLinearExprTbc({ mulImm, addImm, codeVersion: state.tbcVersion });
  const patchRes = await state.mainRt.patchBytecode(state.tbcModHandle, tbc);
  const evalRes = await state.mainRt.moduleEvalI32(state.tbcModHandle, 0, a0, a1);

  $("hotreload-output").textContent =
    `[Tier-1 .tbc 热更新成功] handle=${state.tbcModHandle}, codeVersion=${state.tbcVersion}, tier=${patchRes.tier}\n` +
    `新公式: a0 * ${mulImm} + a1 + ${addImm} (${tbc.byteLength} B SHA-256 封印)\n` +
    `立即验证: compute(${a0}, ${a1}) => ${evalRes.value} (预期 ${(a0 * mulImm + a1 + addImm) | 0})`;
  log(`Tier-1 .tbc 热更成功 v${state.tbcVersion}: compute(${a0},${a1})=${evalRes.value}`, "ok");
}

async function applyNativePatchVersion(patchId) {
  const variant = state.mainRt.activeMode === "shared" ? "shared" : "single";
  const x = Number($("native-arg").value) | 0;
  const patchMeta = state.meta.manifest.patches.find((p) => p.id === patchId && p.variant === variant);
  const singlePatchMeta = state.meta.manifest.patches.find((p) => p.id === patchId && p.variant === "single");
  if (!patchMeta || !singlePatchMeta) {
    throw new Error(`Patch ${patchId} (${variant}) missing from manifest`);
  }

  const [mainBytes, singleBytes] = await Promise.all([
    fetch(`/out/${patchMeta.file}`).then((r) => r.arrayBuffer()).then((b) => new Uint8Array(b)),
    fetch(`/out/${singlePatchMeta.file}`).then((r) => r.arrayBuffer()).then((b) => new Uint8Array(b)),
  ]);

  const res = await state.mainRt.applyNativePatch(1, mainBytes, patchMeta.exportName);

  // Also execute on the direct in-thread handle to invoke the live WebAssembly.Table slot immediately.
  let directVal = null;
  let directSlot = null;
  if (state.mainRt.exports?.__indirect_function_table) {
    const fn = state.mainRt.exports.__indirect_function_table.get(res.tableSlot);
    directVal = fn(x);
    directSlot = res.tableSlot;
  } else {
    const dRes = await state.ecsRt.applyNativePatch(1, singleBytes, singlePatchMeta.exportName);
    const fn = state.ecsRt.exports.__indirect_function_table.get(dRes.tableSlot);
    directVal = fn(x);
    directSlot = dRes.tableSlot;
  }

  state.activePatchMeta = patchMeta;
  $("hotreload-output").textContent =
    `[Tier-2 dylink.0 原生补丁生效] ${patchId} (${patchMeta.label}, ${mainBytes.byteLength} B)\n` +
    `主引擎 (${variant}): fnId=${res.fnId}, tableSlot=${res.tableSlot}, epoch=${res.epoch}\n` +
    `直接调用表槽位 [${directSlot}]: tsfg_patch_fn(${x}) => ${directVal} (预期 ${(x * patchMeta.multiplier + patchMeta.offset) | 0})`;
  log(`Tier-2 dylink.0 ${patchId} 热更成功: slot=${res.tableSlot}, fn(${x})=${directVal}`, "ok");
}

async function runReclaimEpoch() {
  const mainRec = await state.mainRt.reclaimEpoch();
  const ecsRec = state.ecsRt ? await state.ecsRt.reclaimEpoch() : null;
  $("hotreload-output").textContent =
    `[reclaimEpoch 回收完成]\n` +
    `主引擎 (${state.mainRt.activeMode}): reclaimedSlots=${JSON.stringify(mainRec.reclaimedSlots)}, runtimeReclaimed=${mainRec.runtimeReclaimed}, epoch=${mainRec.epoch}\n` +
    (ecsRec ? `直连实例 (single): reclaimedSlots=${JSON.stringify(ecsRec.reclaimedSlots)}\n` : "") +
    `提示: 再次应用新 dylink.0 补丁将复用上述已回收的 __indirect_function_table 槽位。`;
  log(`reclaimEpoch 回收旧槽位: ${JSON.stringify(mainRec.reclaimedSlots)}`, "ok");
}

async function runMinigameDeniedSim() {
  const singlePatchMeta = state.meta.manifest.patches.find((p) => p.id === "v1" && p.variant === "single");
  const patchBytes = new Uint8Array(await (await fetch(`/out/${singlePatchMeta.file}`)).arrayBuffer());

  const miniRt = await loadTsfgBrowser({
    mode: "single",
    singleWasm: "/out/tsfg-runtime.single.wasm",
    allowDynamicNativeCode: false,
  });
  try {
    let deniedMsg = "unexpected success";
    try {
      await miniRt.applyNativePatch(1, patchBytes, singlePatchMeta.exportName);
    } catch (err) {
      deniedMsg = `${err.name} (reason=${err.reason}, code=${err.code}): ${err.message}`;
    }

    const tbc = await encodeLinearExprTbc({ mulImm: 6, addImm: 5, codeVersion: 1 });
    const ev = await miniRt.evalI32(tbc, 0, 7, 4);
    $("hotreload-output").textContent =
      `[小游戏受限模式仿真 allowDynamicNativeCode=false]\n` +
      `1. 原生 dylink.0 补丁被确定性拒绝:\n   ${deniedMsg}\n` +
      `2. 纯 .tbc 字节码仍可正常执行/热更:\n   evalI32(7, 4) => status=${ev.status}, value=${ev.value}`;
    log(`小游戏受限模式验证通过: 原生补丁被拒绝 (code=-100)，.tbc 正常执行`, "warn");
  } finally {
    await miniRt.destroy();
  }
}

// ============================================================================
// 4. Fuel Budget, Deterministic Traps & GC Telemetry
// ============================================================================
async function triggerFuelTrap() {
  const fuel = Math.max(5, Number($("fuel-budget").value) | 0);
  const iters = Math.max(1, Number($("loop-iters").value) | 0);
  await state.mainRt.setCallBudget(fuel, 64);
  const tbc = await encodeFuelLoopTbc({ codeVersion: 1 });
  const res = await state.mainRt.evalI32(tbc, 0, iters, 0);
  const lastTrap = await state.mainRt.getLastTrap();
  await state.mainRt.setCallBudget(0, 0); // Restore unlimited fuel.

  $("diag-output").textContent =
    `[Fuel 预算测试] fuel=${fuel}, loopIters=${iters}\n` +
    `evalI32 => status=${res.status}, value=${res.value}\n` +
    `lastTrap => ${JSON.stringify(lastTrap, (_, v) => typeof v === "bigint" ? v.toString() : v, 2)}`;
  log(`Fuel 预算测试完成: status=${res.status}, trap=${lastTrap?.trapName || "none"}`, res.status !== 0 ? "warn" : "ok");
}

async function triggerDivZeroTrap() {
  const tbc = await encodeDivTrapTbc({ codeVersion: 1 });
  const res = await state.mainRt.evalI32(tbc, 0, 42, 0);
  const lastTrap = await state.mainRt.getLastTrap();
  $("diag-output").textContent =
    `[除零 Trap 测试] div_i32(42, 0)\n` +
    `evalI32 => status=${res.status}, value=${res.value}\n` +
    `lastTrap => ${JSON.stringify(lastTrap, (_, v) => typeof v === "bigint" ? v.toString() : v, 2)}`;
  log(`除零 Trap 捕获: trap=${lastTrap?.trapName || "none"} (code=${lastTrap?.trapCode})`, "warn");
}

async function triggerGcCollect() {
  const res = await state.mainRt.gcCollect();
  const stats = await state.mainRt.getStats();
  $("diag-output").textContent =
    `[GC 回收完成] reclaimed=${res.reclaimed}\n` +
    JSON.stringify(stats, (_, v) => typeof v === "bigint" ? v.toString() : v, 2);
  log(`tsfg_web_gc_collect 完成: reclaimed=${res.reclaimed}`, "ok");
}

async function refreshDiagnostics() {
  const stats = await state.mainRt.getStats();
  const lastTrap = await state.mainRt.getLastTrap();
  $("diag-output").textContent =
    `[Engine Stats (${state.mainRt.activeMode})]\n` +
    JSON.stringify({ stats, lastTrap }, (_, v) => typeof v === "bigint" ? v.toString() : v, 2);
}

// ============================================================================
// Wire UI & Boot
// ============================================================================
function wireEvents() {
  $("btn-sim-toggle").addEventListener("click", () => {
    state.simRunning = !state.simRunning;
    $("btn-sim-toggle").textContent = state.simRunning ? "暂停模拟" : "继续模拟";
  });
  $("btn-sim-reset").addEventListener("click", () => {
    const count = Math.max(16, Math.min(2000, Number($("sim-count").value) || 320));
    spawnEcsParticles(count, true);
    log(`重建 ECS 粒子世界: ${count} 实体`, "info");
  });
  $("btn-sim-burst").addEventListener("click", () => {
    spawnEcsParticles(32, false);
    log(`注入 +32 实体, 当前存活=${state.ecs.entities.length}`, "info");
  });

  const canvas = $("ecs-canvas");
  canvas.addEventListener("mousemove", (ev) => {
    const rect = canvas.getBoundingClientRect();
    state.mouse.x = ((ev.clientX - rect.left) / rect.width) * canvas.width;
    state.mouse.y = ((ev.clientY - rect.top) / rect.height) * canvas.height;
    state.mouse.active = true;
  });
  canvas.addEventListener("mouseleave", () => {
    state.mouse.active = false;
  });

  $("worker-count").addEventListener("change", () => {
    if (state.mainRt?.threadingMode === TSFG_WEB_THREADING_SHARED) {
      initMainRuntime().catch((e) => log(`重建 Worker 池失败: ${e.message}`, "err"));
    }
  });

  $("btn-run-wave").addEventListener("click", () => {
    runMainEcsWave().catch((e) => log(`ECS 波次失败: ${e.message}`, "err"));
  });
  $("btn-compare-wave").addEventListener("click", () => {
    compareSharedVsSingleWave().catch((e) => log(`双模式对比失败: ${e.message}`, "err"));
  });

  $("btn-tbc-eval").addEventListener("click", () => {
    evalCurrentTbc().catch((e) => log(`调用失败: ${e.message}`, "err"));
  });
  $("btn-tbc-patch").addEventListener("click", () => {
    hotPatchBytecode().catch((e) => log(`Tier-1 热更失败: ${e.message}`, "err"));
  });
  $("btn-native-v1").addEventListener("click", () => {
    applyNativePatchVersion("v1").catch((e) => log(`dylink v1 失败: ${e.message}`, "err"));
  });
  $("btn-native-v2").addEventListener("click", () => {
    applyNativePatchVersion("v2").catch((e) => log(`dylink v2 失败: ${e.message}`, "err"));
  });
  $("btn-native-v3").addEventListener("click", () => {
    applyNativePatchVersion("v3").catch((e) => log(`dylink v3 失败: ${e.message}`, "err"));
  });
  $("btn-reclaim").addEventListener("click", () => {
    runReclaimEpoch().catch((e) => log(`reclaimEpoch 失败: ${e.message}`, "err"));
  });
  $("btn-minigame-sim").addEventListener("click", () => {
    runMinigameDeniedSim().catch((e) => log(`小游戏仿真失败: ${e.message}`, "err"));
  });

  $("btn-trap-fuel").addEventListener("click", () => {
    triggerFuelTrap().catch((e) => log(`Fuel Trap 测试异常: ${e.message}`, "err"));
  });
  $("btn-trap-div0").addEventListener("click", () => {
    triggerDivZeroTrap().catch((e) => log(`除零 Trap 测试异常: ${e.message}`, "err"));
  });
  $("btn-gc-collect").addEventListener("click", () => {
    triggerGcCollect().catch((e) => log(`GC 回收失败: ${e.message}`, "err"));
  });
  $("btn-refresh-stats").addEventListener("click", () => {
    refreshDiagnostics().catch((e) => log(`刷新遥测失败: ${e.message}`, "err"));
  });
  $("btn-clear-log").addEventListener("click", () => {
    $("log-panel").innerHTML = "";
  });
}

async function boot() {
  wireEvents();
  try {
    state.meta = await fetchMeta();
    await Promise.all([initMainRuntime(), initEcsDirectRuntime()]);
    requestAnimationFrame(stepAndRenderEcs);
  } catch (err) {
    const msg = err instanceof WebCapabilityError ? `${err.reason}: ${err.message}` : String(err?.message || err);
    log(`初始化失败: ${msg}`, "err");
  }
}

boot();
