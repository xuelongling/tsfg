// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 2: `--web-fixture browser-unisolated`
 *
 * Loads the EXACT same default `auto` production package as `browser-isolated`,
 * with `crossOriginIsolated = false` and `SharedArrayBuffer` / `Atomics` removed:
 *  - Verifies automatic zero-config fallback to `single` (`tsfg_web_threading_mode() === 1`)
 *  - Verifies bit-exact ECS wave parity against `browser-isolated` (`shared` multi-worker mode)
 *  - Verifies genuine `TSFGR05B` v3 VM execution, GC, and Tier-1 `.tbc` bytecode hot-reload
 *  - Verifies strict CSP (`cspBlocksDynamicWasm = true`) keeps `.tbc` hot-reload working while
 *    failing closed with `CapabilityDenied` (`-100`) on native side-module patches
 */

import assert from "node:assert/strict";
import test from "node:test";
import {
  TSFG_CAPABILITY_DENIED,
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  TSFG_WEB_THREADING_SINGLE,
  WebCapabilityError,
  loadTsfgBrowser,
} from "../../runtime/web/browser-loader.mjs";
import {
  createBrowserIsolatedEnv,
  createBrowserUnisolatedEnv,
  encodeMinimalTbcV3Module,
  ensureWebRuntimeArtifacts,
} from "./fixtures-harness.mjs";

test("browser-unisolated: auto package falls back to single and matches browser-isolated bit-for-bit", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const autoSources = {
    shared: artifacts.variants.shared.wasmBytes,
    single: artifacts.variants.single.wasmBytes,
  };

  // Run reference `browser-isolated` (shared) against the exact same `auto` package.
  const isolatedRt = await loadTsfgBrowser({
    mode: "auto",
    sources: autoSources,
    env: createBrowserIsolatedEnv(),
    useDedicatedEngineWorker: true,
    workerCount: 2,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0x12345678n,
  });

  // Run `browser-unisolated` (no COOP/COEP, no SharedArrayBuffer) against the exact same `auto` package.
  const unisolatedRt = await loadTsfgBrowser({
    mode: "auto",
    sources: autoSources,
    env: createBrowserUnisolatedEnv(),
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0x12345678n,
  });

  try {
    assert.equal(isolatedRt.activeMode, "shared");
    assert.equal(isolatedRt.threadingMode, TSFG_WEB_THREADING_SHARED);

    assert.equal(unisolatedRt.requestedMode, "auto");
    assert.equal(unisolatedRt.activeMode, "single");
    assert.equal(unisolatedRt.fallbackUsed, true);
    assert.equal(unisolatedRt.abiVersion, TSFG_WEB_ABI_VERSION);
    assert.equal(unisolatedRt.threadingMode, TSFG_WEB_THREADING_SINGLE);
    assert.equal(unisolatedRt.dedicatedEngineWorker, false);

    // 1. Bit-exact ECS wave parity across multiple entity counts & iteration counts.
    for (const [entities, iterations] of [[64, 3], [256, 4], [512, 2]]) {
      const isoWave = await isolatedRt.runEcsWave(entities, iterations);
      const uniWave = await unisolatedRt.runEcsWave(entities, iterations);
      assert.equal(isoWave.status, 0);
      assert.equal(uniWave.status, 0);
      assert.equal(
        uniWave.hashHex,
        isoWave.hashHex,
        `Deterministic fallback ECS hash mismatch for (${entities}, ${iterations}): single=${uniWave.hashHex} vs shared=${isoWave.hashHex}`,
      );
    }

    // 2. Identical TSFGR05B v3 VM execution and Tier-1 bytecode patching.
    const tbcV1 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 4, addImm: 7, codeVersion: 1 });
    const tbcV2 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 6, addImm: 11, codeVersion: 2 });

    const isoEval = await isolatedRt.evalI32(tbcV1, 0, 9, 5);
    const uniEval = await unisolatedRt.evalI32(tbcV1, 0, 9, 5);
    assert.equal(uniEval.status, 0);
    assert.equal(uniEval.value, isoEval.value);
    assert.equal(uniEval.value, 9 * 4 + 5 + 7);

    const modHandle = await unisolatedRt.loadModule(tbcV1, 0);
    const modEvalV1 = await unisolatedRt.moduleEvalI32(modHandle, 0, 9, 5);
    assert.equal(modEvalV1.status, 0);
    assert.equal(modEvalV1.value, 9 * 4 + 5 + 7);
    const patchRes = await unisolatedRt.patchBytecode(modHandle, tbcV2);
    assert.equal(patchRes.status, 0);
    assert.equal(patchRes.tier, "bytecode");
    const modEvalV2 = await unisolatedRt.moduleEvalI32(modHandle, 0, 9, 5);
    assert.equal(modEvalV2.status, 0);
    assert.equal(modEvalV2.value, 9 * 6 + 5 + 11, "Post-patch moduleEvalI32 must execute tbcV2 (70, distinct from v1=48)");

    const gcRes = await unisolatedRt.gcCollect();
    assert.equal(typeof gcRes.reclaimed, "number");
  } finally {
    await isolatedRt.destroy();
    await unisolatedRt.destroy();
  }
});

test("browser-unisolated: strict CSP disables dynamic native patches while preserving bytecode hot-reload", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const cspEnv = createBrowserUnisolatedEnv({ cspBlocksDynamicWasm: true });

  const rt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: artifacts.variants.shared.wasmBytes,
    singleWasm: artifacts.variants.single.wasmBytes,
    env: cspEnv,
    deterministicClock: true,
    entropySeed: 77n,
  });

  try {
    assert.equal(rt.activeMode, "single");
    assert.equal(rt.fallbackUsed, true);
    assert.equal(rt.dynamicNativeCode, false);

    // Bytecode Tier-1 hot-reload remains allowed under strict CSP.
    const tbcV1 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 2, addImm: 3, codeVersion: 1 });
    const tbcV2 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 2, addImm: 9, codeVersion: 2 });
    const modHandle = await rt.loadModule(tbcV1, 0);
    const beforePatch = await rt.moduleEvalI32(modHandle, 0, 10, 1);
    assert.equal(beforePatch.status, 0);
    assert.equal(beforePatch.value, 10 * 2 + 1 + 3);
    const bcPatch = await rt.patchBytecode(modHandle, tbcV2);
    assert.equal(bcPatch.status, 0);
    const afterPatch = await rt.moduleEvalI32(modHandle, 0, 10, 1);
    assert.equal(afterPatch.status, 0);
    assert.equal(afterPatch.value, 10 * 2 + 1 + 9, "Strict-CSP post-patch moduleEvalI32 must execute tbcV2 (30, distinct from v1=24)");

    // Native side-module patching fails closed with CapabilityDenied (-100).
    const prep = await rt.prepareNativePatch(new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]));
    assert.equal(prep.ok, false);
    assert.equal(prep.code, TSFG_CAPABILITY_DENIED);
    assert.equal(prep.reason, "CapabilityDenied");

    await assert.rejects(
      () => rt.applyNativePatch(1, new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]), "tsfg_patch_fn"),
      (err) => {
        assert.ok(err instanceof WebCapabilityError);
        assert.equal(err.reason, "CapabilityDenied");
        assert.equal(err.code, TSFG_CAPABILITY_DENIED);
        return true;
      },
    );
  } finally {
    await rt.destroy();
  }
});
