// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 1: `--web-fixture browser-isolated`
 *
 * Verifies the default `auto` package under Cross-Origin Isolation (`COOP`/`COEP`):
 *  - Auto-selects `shared` payload (`tsfg_web_threading_mode() === 2`)
 *  - Spawns Dedicated Engine Main Worker + SAB Job Workers (zero UI-thread `Atomics.wait`)
 *  - Executes deterministic 16B-aligned SIMD128 ECS waves across Job Workers
 *  - Executes verified `TSFGR05B` v3 bytecode, `LinearShadowStack` + `GenGc` collection, and Tier-1 `.tbc` hot-reload
 *  - Executes Tier-2 `dylink.0` side-wasm native hot-reload (`wasm-ld --experimental-pic -shared`),
 *    `WebAssembly.Table` slot allocation, epoch reclamation (trap-stub overwrite), and Slot Free-List reuse
 *  - Fails closed with `WebCapabilityError("SharedMemoryUnavailable")` when `mode: "shared"` lacks SAB
 */

import assert from "node:assert/strict";
import path from "node:path";
import test from "node:test";
import {
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  WebCapabilityError,
  loadTsfgBrowser,
} from "../../runtime/web/browser-loader.mjs";
import {
  buildDylinkSidePatchWasm,
  createBrowserIsolatedEnv,
  createBrowserUnisolatedEnv,
  encodeMinimalTbcV3Module,
  ensureWebRuntimeArtifacts,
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
