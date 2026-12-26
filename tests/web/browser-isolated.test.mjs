// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 1: `--web-fixture browser-isolated`
 *
 * Verifies the default `auto` package under Cross-Origin Isolation (`COOP`/`COEP`):
 *  - Auto-selects `shared` payload (`tsfg_web_threading_mode() === 2`)
 *  - Spawns Dedicated Engine Main Worker + SAB Job Workers (zero UI-thread `Atomics.wait`)
 *  - Supports `shared` loading via `Response` and precompiled `WebAssembly.Module` without explicit `options.memory`
 *  - Executes deterministic 16B-aligned SIMD128 ECS waves across Job Workers with 3-container bit-exact parity
 *    across edge entity counts `[0, 1, 3, 17, 65, 256]`
 *  - Executes verified `TSFGR05B` v3 bytecode, `LinearShadowStack` + `GenGc` collection, and Tier-1 `.tbc` hot-reload
 *  - Executes Tier-2 `dylink.0` side-wasm native hot-reload (`wasm-ld --experimental-pic -shared`),
 *    `.data`/`.bss` zero-init + self-ref GOT + zero linear-memory leak across repeated reclaim cycles,
 *    and native -> bytecode (`patchBytecode`) -> `reclaimEpoch` -> native slot reuse
 *  - Importing `browser-loader.mjs` inside a user `node:worker_threads` Worker does not hijack `parentPort`
 *  - Fails closed with `WebCapabilityError("SharedMemoryUnavailable")` when `mode: "shared"` lacks SAB
 */

import assert from "node:assert/strict";
import path from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import { Worker } from "node:worker_threads";
import {
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  WebCapabilityError,
  loadTsfgBrowser,
} from "../../runtime/web/browser-loader.mjs";
import {
  REPO_ROOT,
  buildDylinkSidePatchWasm,
  buildDylinkStatefulSidePatchWasm,
  createBrowserIsolatedEnv,
  createBrowserUnisolatedEnv,
  createMinigameSandbox,
  encodeMinimalTbcV3Module,
  ensureWebRuntimeArtifacts,
  loadMinigameLoaderInSandbox,
  resolveLockedTools,
  withTempWorkDir,
} from "./fixtures-harness.mjs";

test("browser-isolated: auto package selects shared mode on Dedicated Engine Main Worker + Job Workers", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const env = createBrowserIsolatedEnv();

  const rt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: artifacts.variants.shared.wasmBytes,
    singleWasm: artifacts.variants.single.wasmBytes,
    env,
    useDedicatedEngineWorker: true,
    workerCount: 2,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0x51a7beefn,
  });

  try {
    assert.equal(rt.requestedMode, "auto");
    assert.equal(rt.activeMode, "shared");
    assert.equal(rt.fallbackUsed, false);
    assert.equal(rt.abiVersion, TSFG_WEB_ABI_VERSION);
    assert.equal(rt.threadingMode, TSFG_WEB_THREADING_SHARED);
    assert.equal(rt.dynamicNativeCode, true);
    assert.equal(rt.dedicatedEngineWorker, true);

    // 1. Deterministic SIMD128 ECS wave executed across SAB Job Workers.
    const waveA = await rt.runEcsWave(256, 4);
    const waveB = await rt.runEcsWave(256, 4);
    assert.equal(waveA.status, 0, "ECS wave in browser-isolated must succeed");
    assert.equal(waveB.status, 0);
    assert.ok(waveA.hashHex && waveA.hashHex.length >= 16, "ECS wave must return non-empty digest");
    assert.equal(waveA.hashHex, waveB.hashHex, "Repeated shared ECS waves must be bit-identical");

    // 2. Verified TSFGR05B v3 bytecode execution + Tier-1 native -> bytecode hot-reload.
    const tbcV1 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 3, addImm: 10, codeVersion: 1 });
    const tbcV2 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 5, addImm: 42, codeVersion: 2 });

    const eval1 = await rt.evalI32(tbcV1, 0, 7, 4);
    assert.equal(eval1.status, 0);
    assert.equal(eval1.value, 7 * 3 + 4 + 10);

    const modHandle = await rt.loadModule(tbcV1, 0);
    assert.ok(modHandle > 0, "loadModule must return a non-zero module handle");
    const mEval1 = await rt.moduleEvalI32(modHandle, 0, 7, 4);
    assert.equal(mEval1.status, 0);
    assert.equal(mEval1.value, 35);

    const patchBcRes = await rt.patchBytecode(modHandle, tbcV2);
    assert.equal(patchBcRes.status, 0, "Tier-1 .tbc bytecode patch must succeed in browser-isolated");
    assert.equal(patchBcRes.tier, "bytecode");

    const mEval2 = await rt.moduleEvalI32(modHandle, 0, 7, 4);
    assert.equal(mEval2.status, 0, "Post-patch moduleEvalI32 must succeed");
    assert.equal(mEval2.value, 7 * 5 + 4 + 42, "Post-patch module must execute tbcV2 (81, distinct from v1=35)");

    // 3. GC collection & runtime stats.
    const gcRes = await rt.gcCollect();
    assert.equal(typeof gcRes.reclaimed, "number");
    const stats = await rt.getStats();
    assert.ok(stats !== null, "getStats must return structured telemetry");
    assert.ok(stats.loadedModuleCount >= 1);
  } finally {
    await rt.destroy();
  }
});

test("browser-isolated: shared loading via Response and precompiled WebAssembly.Module without explicit options.memory", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const env = createBrowserIsolatedEnv();

  // 1. Response source (direct mode, no options.memory -> maxPages must match 1024, zero LinkError).
  const respDirect = new Response(artifacts.variants.shared.wasmBytes, {
    status: 200,
    headers: { "content-type": "application/wasm" },
  });
  const rtRespDirect = await loadTsfgBrowser({
    mode: "shared",
    sharedWasm: respDirect,
    env,
    useDedicatedEngineWorker: false,
    workerCount: 2,
    deterministicClock: true,
    entropySeed: 0x1111n,
  });
  try {
    assert.equal(rtRespDirect.activeMode, "shared");
    assert.equal(rtRespDirect.threadingMode, TSFG_WEB_THREADING_SHARED);
    const wave = await rtRespDirect.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
  } finally {
    await rtRespDirect.destroy();
  }

  // 2. Response source with Dedicated Engine Worker (resolved before spawning worker).
  const respWorker = new Response(artifacts.variants.shared.wasmBytes, {
    status: 200,
    headers: { "content-type": "application/wasm" },
  });
  const rtRespWorker = await loadTsfgBrowser({
    mode: "shared",
    sharedWasm: respWorker,
    env,
    useDedicatedEngineWorker: true,
    workerCount: 2,
    deterministicClock: true,
    entropySeed: 0x1111n,
  });
  try {
    assert.equal(rtRespWorker.activeMode, "shared");
    assert.equal(rtRespWorker.dedicatedEngineWorker, true);
    const wave = await rtRespWorker.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
  } finally {
    await rtRespWorker.destroy();
  }

  // 3. Precompiled WebAssembly.Module without explicit options.memory (defaults minPages=32, maxPages=1024).
  const precompiledMod = new WebAssembly.Module(artifacts.variants.shared.wasmBytes);
  const rtMod = await loadTsfgBrowser({
    mode: "shared",
    sharedWasm: precompiledMod,
    env,
    useDedicatedEngineWorker: false,
    workerCount: 2,
    deterministicClock: true,
    entropySeed: 0x2222n,
  });
  try {
    assert.equal(rtMod.activeMode, "shared");
    assert.equal(rtMod.threadingMode, TSFG_WEB_THREADING_SHARED);
    const wave = await rtMod.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
  } finally {
    await rtMod.destroy();
  }

  // 4. Non-ok HTTP Response fails cleanly.
  const badResp = new Response("not found", { status: 404, statusText: "Not Found" });
  await assert.rejects(() =>
    loadTsfgBrowser({
      mode: "shared",
      sharedWasm: badResp,
      env,
      useDedicatedEngineWorker: false,
    }),
  );
});

test("browser-isolated: direct shared execution verifies LinearShadowStack GC and dylink.0 Tier-2 native hot-reload + slot reuse", async () => {
  const tools = resolveLockedTools();
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release", tools });
  const env = createBrowserIsolatedEnv();

  await withTempWorkDir("tsfg-dylink-isolated-", async (workDir) => {
    const patchV1 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "v1"),
      exportName: "tsfg_patch_fn",
      multiplier: 10,
      offset: 1,
      shared: true,
      tools,
    });
    const patchV2 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "v2"),
      exportName: "tsfg_patch_fn",
      multiplier: 20,
      offset: 2,
      shared: true,
      tools,
    });
    const patchV3 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "v3"),
      exportName: "tsfg_patch_fn",
      multiplier: 30,
      offset: 3,
      shared: true,
      tools,
    });
    const patchFn2 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "fn2"),
      exportName: "tsfg_patch_fn2",
      multiplier: 100,
      offset: 9,
      shared: true,
      tools,
    });

    const rt = await loadTsfgBrowser({
      mode: "auto",
      sharedWasm: artifacts.variants.shared.wasmBytes,
      singleWasm: artifacts.variants.single.wasmBytes,
      env,
      useDedicatedEngineWorker: false,
      workerCount: 2,
      deterministicClock: true,
      entropySeed: 0x51a7beefn,
    });

    try {
      assert.equal(rt.activeMode, "shared");
      assert.equal(rt.threadingMode, TSFG_WEB_THREADING_SHARED);
      assert.equal(rt.dynamicNativeCode, true);
      assert.ok(
        rt.exports.__indirect_function_table instanceof WebAssembly.Table,
        "shared Wasm runtime must export growable __indirect_function_table",
      );

      // 1. Verify LinearShadowStack push/pop + GC cycle in linear memory.
      if (
        typeof rt.exports.tsfg_web_gc_shadow_push === "function" &&
        typeof rt.exports.tsfg_web_gc_shadow_pop === "function"
      ) {
        const framePtr = rt.exports.tsfg_web_alloc(16, 4) >>> 0;
        assert.ok(framePtr > 0, "tsfg_web_alloc must allocate LinearShadowStack frame");
        try {
          const dv = rt.memoryView ? rt.memoryView.dv() : new DataView(rt.exports.memory.buffer);
          dv.setUint32(framePtr, 0, true); // prev = 0
          dv.setUint32(framePtr + 4, 1, true); // descriptor_id = 1
          dv.setUint32(framePtr + 8, 0, true); // slot[0] = null
          rt.exports.tsfg_web_gc_shadow_push(framePtr);
          const gcDuringFrame = await rt.gcCollect();
          assert.equal(typeof gcDuringFrame.reclaimed, "number");
          rt.exports.tsfg_web_gc_shadow_pop();
        } finally {
          rt.exports.tsfg_web_free(framePtr, 16, 4);
        }
      }

      // 2. Tier-2 dylink.0 patch v1 -> install into __indirect_function_table and invoke slot.
      const res1 = await rt.applyNativePatch(1, patchV1.wasmBytes, "tsfg_patch_fn");
      assert.equal(res1.status, 0);
      assert.equal(res1.tier, "native");
      assert.ok(res1.tableSlot > 0, "Allocated table slot must be positive");
      const fn1 = rt.exports.__indirect_function_table.get(res1.tableSlot);
      assert.equal(typeof fn1, "function");
      assert.equal(fn1(4), 41, "dylink.0 patch v1 must execute (4 * 10 + 1 = 41)");

      // 3. Patch v2 replaces fnId=1, retiring v1's slot; reclaimEpoch overwrites v1 slot with trap stub.
      const res2 = await rt.applyNativePatch(1, patchV2.wasmBytes, "tsfg_patch_fn");
      assert.equal(res2.status, 0);
      assert.notEqual(res2.tableSlot, res1.tableSlot, "Active patch v2 must occupy a distinct slot before reclaim");
      const fn2 = rt.exports.__indirect_function_table.get(res2.tableSlot);
      assert.equal(fn2(4), 82, "dylink.0 patch v2 must execute (4 * 20 + 2 = 82)");

      const reclaim1 = await rt.reclaimEpoch();
      assert.ok(reclaim1.reclaimedSlots.includes(res1.tableSlot), "v1 slot must be reclaimed after epoch drain");
      const deadSlotFn = rt.exports.__indirect_function_table.get(res1.tableSlot);
      assert.throws(() => deadSlotFn(), /unreachable|trap/i, "Reclaimed slot must trap if invoked");

      // 4. Patch v3 must reuse the reclaimed slot from Slot Free-List (no unbounded table growth).
      const res3 = await rt.applyNativePatch(1, patchV3.wasmBytes, "tsfg_patch_fn");
      assert.equal(res3.status, 0);
      assert.equal(res3.tableSlot, res1.tableSlot, "Slot Free-List must reuse reclaimed table slot");
      const fn3 = rt.exports.__indirect_function_table.get(res3.tableSlot);
      assert.equal(fn3(4), 123, "dylink.0 patch v3 must execute (4 * 30 + 3 = 123)");

      // 5. Regression check (2-function slot isolation): patching fnId=2 after fnId=1 reused
      //    the reclaimed slot MUST allocate a distinct slot and NEVER clobber live fnId=1 v3!
      const resOther = await rt.applyNativePatch(2, patchFn2.wasmBytes, "tsfg_patch_fn2");
      assert.equal(resOther.status, 0);
      assert.notEqual(resOther.tableSlot, res3.tableSlot, "fnId=2 must NOT collide with live fnId=1 v3 slot");
      assert.notEqual(resOther.tableSlot, res2.tableSlot, "fnId=2 must NOT collide with retired-unreclaimed fnId=1 v2 slot");
      const otherFn = rt.exports.__indirect_function_table.get(resOther.tableSlot);
      assert.equal(otherFn(4), 409, "dylink.0 fnId=2 must execute (4 * 100 + 9 = 409)");
      const fn3StillAlive = rt.exports.__indirect_function_table.get(res3.tableSlot);
      assert.equal(fn3StillAlive(4), 123, "Live fnId=1 v3 slot must remain intact after fnId=2 allocation");
    } finally {
      await rt.destroy();
    }
  });
});

test("browser-isolated: applyNativePatch(1, v1) -> patchBytecode(1, tbc) -> reclaimEpoch -> applyNativePatch(2, v2) reclaims & reuses slot cleanly", async () => {
  const tools = resolveLockedTools();
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release", tools });
  const env = createBrowserIsolatedEnv();

  await withTempWorkDir("tsfg-downgrade-reclaim-", async (workDir) => {
    const patchV1 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "v1"),
      exportName: "tsfg_patch_v1",
      multiplier: 7,
      offset: 5,
      shared: true,
      tools,
    });
    const patchV2 = await buildDylinkSidePatchWasm({
      workDir: path.join(workDir, "v2"),
      exportName: "tsfg_patch_v2",
      multiplier: 11,
      offset: 3,
      shared: true,
      tools,
    });
    const tbcDowngrade = encodeMinimalTbcV3Module({
      fnName: "compute",
      mulImm: 9,
      addImm: 1,
      codeVersion: 2,
      moduleLabel: "downgrade-bc",
    });

    const rt = await loadTsfgBrowser({
      mode: "shared",
      sharedWasm: artifacts.variants.shared.wasmBytes,
      env,
      useDedicatedEngineWorker: false,
      workerCount: 2,
      deterministicClock: true,
      entropySeed: 0x3333n,
    });

    try {
      // 1. Install native patch v1 on fnId=1.
      const res1 = await rt.applyNativePatch(1, patchV1.wasmBytes, "tsfg_patch_v1");
      assert.equal(res1.status, 0);
      assert.ok(res1.tableSlot > 0);
      assert.equal(rt.exports.__indirect_function_table.get(res1.tableSlot)(4), 4 * 7 + 5);

      // 2. Downgrade fnId=1 from native -> bytecode via patchBytecode.
      const bcRes = await rt.patchBytecode(1, tbcDowngrade);
      assert.equal(bcRes.status, 0, "patchBytecode downgrade from native -> bytecode must succeed");
      assert.equal(bcRes.tier, "bytecode");

      // 3. Reclaim epoch: v1's table slot MUST be reclaimed & overwritten with trap stub!
      const reclaim = await rt.reclaimEpoch();
      assert.ok(
        reclaim.reclaimedSlots.includes(res1.tableSlot),
        `patchBytecode downgrade must retire v1 slot (${res1.tableSlot}) for reclaimEpoch; got ${JSON.stringify(reclaim.reclaimedSlots)}`,
      );
      const deadFn = rt.exports.__indirect_function_table.get(res1.tableSlot);
      assert.throws(() => deadFn(), /unreachable|trap/i, "Reclaimed downgraded slot must trap");

      // 4. Apply native patch v2 on fnId=2: MUST NOT crash with 'slot already active', and MUST reuse v1's slot!
      const res2 = await rt.applyNativePatch(2, patchV2.wasmBytes, "tsfg_patch_v2");
      assert.equal(res2.status, 0);
      assert.equal(res2.tableSlot, res1.tableSlot, "Reclaimed slot from native->bytecode downgrade must be reused cleanly");
      assert.equal(rt.exports.__indirect_function_table.get(res2.tableSlot)(4), 4 * 11 + 3);
    } finally {
      await rt.destroy();
    }
  });
});

test("browser-isolated: dylink.0 side module with .data/.bss zero-initializes .bss and frees linear memory across repeated reclaim cycles", async () => {
  const tools = resolveLockedTools();
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release", tools });
  const env = createBrowserIsolatedEnv();

  await withTempWorkDir("tsfg-dylink-bss-leak-", async (workDir) => {
    // 16384 x u32 = 64 KiB .bss per side-module instance!
    // Across 45 patch+reclaim cycles, leaking linear memory would consume >2.8 MiB (> initial 2 MiB!).
    const statefulV1 = await buildDylinkStatefulSidePatchWasm({
      workDir: path.join(workDir, "stateful_a"),
      exportName: "tsfg_stateful_patch",
      initDataVal: 100,
      bssWords: 16384,
      shared: true,
      tools,
    });
    const statefulV2 = await buildDylinkStatefulSidePatchWasm({
      workDir: path.join(workDir, "stateful_b"),
      exportName: "tsfg_stateful_patch",
      initDataVal: 200,
      bssWords: 16384,
      shared: true,
      tools,
    });

    const rt = await loadTsfgBrowser({
      mode: "shared",
      sharedWasm: artifacts.variants.shared.wasmBytes,
      env,
      useDedicatedEngineWorker: false,
      workerCount: 2,
      deterministicClock: true,
      entropySeed: 0x4444n,
    });

    try {
      let bytesAfterWarmup = 0;
      const totalCycles = 45;
      for (let cycle = 0; cycle < totalCycles; cycle += 1) {
        const useA = (cycle % 2) === 0;
        const patch = useA ? statefulV1 : statefulV2;
        const baseVal = useA ? 100 : 200;

        const res = await rt.applyNativePatch(1, patch.wasmBytes, "tsfg_stateful_patch");
        assert.equal(res.status, 0);
        const fn = rt.exports.__indirect_function_table.get(res.tableSlot);

        // First call verifies ALL 64 KiB of .bss is zero-initialized (returns -999999 on dirty slab!),
        // dirties .bss, runs self-ref GOT helper_scale(5) = 16, and increments .data g_data_val.
        const out1 = fn(5);
        assert.equal(
          out1,
          baseVal + (5 * 3 + 1),
          `cycle ${cycle}: .bss must be zero-initialized and .data/GOT.func relocated (got ${out1})`,
        );
        const out2 = fn(5);
        assert.equal(out2, (baseVal + 1) + (5 * 3 + 1), `cycle ${cycle}: .data state must persist across calls`);

        // Reclaim previous cycle's retired side module (freeing its 64 KiB memoryBase + table slot).
        await rt.reclaimEpoch();

        if (cycle === 5) {
          bytesAfterWarmup = rt.exports.memory.buffer.byteLength;
        }
      }

      const bytesAfterAll = rt.exports.memory.buffer.byteLength;
      assert.equal(
        bytesAfterAll,
        bytesAfterWarmup,
        `Linear memory leaked across ${totalCycles} dylink.0 .bss patch/reclaim cycles: warmup=${bytesAfterWarmup}, end=${bytesAfterAll}`,
      );
    } finally {
      await rt.destroy();
    }
  });
});

test("browser-isolated: importing browser-loader.mjs inside a user node:worker_threads Worker does NOT hijack parentPort", async () => {
  const loaderUrl = pathToFileURL(path.join(REPO_ROOT, "runtime", "web", "browser-loader.mjs")).href;

  const workerCode = `
    import { parentPort } from "node:worker_threads";
    import * as loader from ${JSON.stringify(loaderUrl)};

    parentPort.on("message", (msg) => {
      if (msg && msg.kind === "user-ping") {
        parentPort.postMessage({
          kind: "user-pong",
          seq: msg.seq,
          hasLoadTsfgBrowser: typeof loader.loadTsfgBrowser === "function",
        });
      }
    });
    parentPort.postMessage({ kind: "user-ready" });
  `;

  const worker = new Worker(workerCode, { eval: true });
  try {
    /** @type {any[]} */
    const received = [];
    const result = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("Timed out waiting for user Worker parentPort messages")), 10_000);
      worker.on("error", (err) => {
        clearTimeout(timer);
        reject(err);
      });
      worker.on("message", (msg) => {
        received.push(msg);
        if (msg?.kind === "user-ready") {
          worker.postMessage({ kind: "user-ping", seq: 1 });
        } else if (msg?.kind === "user-pong" && msg.seq === 1) {
          worker.postMessage({ kind: "user-ping", seq: 2 });
        } else if (msg?.kind === "user-pong" && msg.seq === 2) {
          clearTimeout(timer);
          resolve(received);
        }
      });
    });

    assert.equal(result.length, 3, `Expected exactly 3 user messages on parentPort, got ${JSON.stringify(result)}`);
    assert.deepEqual(result[0], { kind: "user-ready" });
    assert.deepEqual(result[1], { kind: "user-pong", seq: 1, hasLoadTsfgBrowser: true });
    assert.deepEqual(result[2], { kind: "user-pong", seq: 2, hasLoadTsfgBrowser: true });
  } finally {
    await worker.terminate();
  }
});

test("browser-isolated vs browser-unisolated vs minigame: bit-exact ECS parity across edge entity counts [0, 1, 3, 17, 65, 256]", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const clockOpts = { startNs: 1000n, stepNs: 500n };
  const seed = 0xabcdef0123456789n;

  const isoRt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: artifacts.variants.shared.wasmBytes,
    singleWasm: artifacts.variants.single.wasmBytes,
    env: createBrowserIsolatedEnv(),
    useDedicatedEngineWorker: true,
    workerCount: 2,
    deterministicClock: clockOpts,
    entropySeed: seed,
  });

  const uniRt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: artifacts.variants.shared.wasmBytes,
    singleWasm: artifacts.variants.single.wasmBytes,
    env: createBrowserUnisolatedEnv(),
    deterministicClock: clockOpts,
    entropySeed: seed,
  });

  const mgSandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
  });
  const mgLoader = await loadMinigameLoaderInSandbox(mgSandbox);
  const mgRt = await mgLoader.loadTsfgMinigame({
    wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
    env: mgSandbox.env,
    deterministicClock: clockOpts,
    entropySeed: seed,
  });

  try {
    for (const entityCount of [0, 1, 3, 17, 65, 256]) {
      const isoWave = await isoRt.runEcsWave(entityCount, 3);
      const uniWave = await uniRt.runEcsWave(entityCount, 3);
      const mgWave = await mgRt.runEcsWave(entityCount, 3);
      assert.equal(isoWave.status, 0, `browser-isolated ECS wave failed for count=${entityCount}`);
      assert.equal(uniWave.status, 0, `browser-unisolated ECS wave failed for count=${entityCount}`);
      assert.equal(mgWave.status, 0, `minigame ECS wave failed for count=${entityCount}`);
      assert.equal(
        uniWave.hashHex,
        isoWave.hashHex,
        `ECS parity mismatch (isolated vs unisolated) for count=${entityCount}: iso=${isoWave.hashHex} uni=${uniWave.hashHex}`,
      );
      assert.equal(
        mgWave.hashHex,
        isoWave.hashHex,
        `ECS parity mismatch (isolated vs minigame) for count=${entityCount}: iso=${isoWave.hashHex} mg=${mgWave.hashHex}`,
      );
    }
  } finally {
    await isoRt.destroy();
    await uniRt.destroy();
    await mgRt.destroy();
  }
});

test("browser-isolated: explicit mode='shared' fails closed when SharedArrayBuffer is unavailable", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const unisolatedEnv = createBrowserUnisolatedEnv();

  await assert.rejects(
    () => loadTsfgBrowser({
      mode: "shared",
      sharedWasm: artifacts.variants.shared.wasmBytes,
      singleWasm: artifacts.variants.single.wasmBytes,
      env: unisolatedEnv,
    }),
    (err) => {
      assert.ok(err instanceof WebCapabilityError);
      assert.equal(err.reason, "SharedMemoryUnavailable");
      return true;
    },
  );
});
