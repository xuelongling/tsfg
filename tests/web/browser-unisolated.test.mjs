// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 2: `--web-fixture browser-unisolated`
 *
 * Loads the EXACT same default `auto` production package as `browser-isolated`,
 * with `crossOriginIsolated = false` and `SharedArrayBuffer` / `Atomics` removed:
 *  - Verifies automatic zero-config fallback to `single` (`tsfg_web_threading_mode() === 1`)
 *  - Verifies explicit `mode: "single"` selects `single` directly without fallback even when SAB exists
 *  - Verifies bit-exact ECS wave parity against `browser-isolated` (`shared` multi-worker mode)
 *  - Verifies genuine `TSFGR05B` v3 VM execution, GC, Tier-1 `.tbc` bytecode hot-reload, corrupted `.tbc`
 *    rejection (keeping live modules intact), and VM fuel-exhaustion / div-by-zero trap reporting without
 *    leaking stale traps into subsequent non-trap calls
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
  encodeDivTbcV3Module,
  encodeLoopTbcV3Module,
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

test("browser-unisolated: explicit mode='single' selects single directly without fallback even when SAB is available", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });

  const rt = await loadTsfgBrowser({
    mode: "single",
    singleWasm: artifacts.variants.single.wasmBytes,
    sharedWasm: artifacts.variants.shared.wasmBytes,
    env: createBrowserIsolatedEnv(),
    deterministicClock: { startNs: 500n, stepNs: 100n },
    entropySeed: 0x9988n,
  });

  try {
    assert.equal(rt.requestedMode, "single");
    assert.equal(rt.activeMode, "single");
    assert.equal(rt.fallbackUsed, false);
    assert.equal(rt.abiVersion, TSFG_WEB_ABI_VERSION);
    assert.equal(rt.threadingMode, TSFG_WEB_THREADING_SINGLE);
    assert.equal(rt.dedicatedEngineWorker, false);

    const wave = await rt.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
    assert.ok(wave.hashHex && wave.hashHex.length >= 16);

    const tbc = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 3, addImm: 4, codeVersion: 1 });
    const evalRes = await rt.evalI32(tbc, 0, 8, 2);
    assert.equal(evalRes.status, 0);
    assert.equal(evalRes.value, 8 * 3 + 2 + 4);
  } finally {
    await rt.destroy();
  }
});

test("browser-unisolated: corrupted .tbc rejection, VM div-by-zero & fuel-exhaustion traps, and zero stale trap leakage", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });

  const rt = await loadTsfgBrowser({
    mode: "single",
    singleWasm: artifacts.variants.single.wasmBytes,
    env: createBrowserUnisolatedEnv(),
    deterministicClock: true,
    entropySeed: 0x5566n,
  });

  try {
    // 1. Load a valid module, verify corrupted .tbc is rejected cleanly without disturbing live state.
    const tbcValid = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 3, addImm: 5, codeVersion: 1 });
    const modHandle = await rt.loadModule(tbcValid, 0);
    const liveOk = await rt.moduleEvalI32(modHandle, 0, 4, 2);
    assert.equal(liveOk.status, 0);
    assert.equal(liveOk.value, 4 * 3 + 2 + 5);

    const badDigest = new Uint8Array(tbcValid);
    badDigest[18] ^= 0xff;
    const badMagic = new Uint8Array(tbcValid);
    badMagic[0] = 0x58;
    const truncated = tbcValid.slice(0, 24);

    for (const corrupt of [badDigest, badMagic, truncated]) {
      const badEval = await rt.evalI32(corrupt, 0, 1, 1);
      assert.notEqual(badEval.status, 0, "evalI32 must reject corrupted .tbc");
      assert.equal(badEval.trap, null, "Verification failure must not fabricate a VM trap");

      await assert.rejects(() => rt.loadModule(corrupt, 0), "loadModule must reject corrupted .tbc");

      const badPatch = await rt.patchBytecode(modHandle, corrupt);
      assert.notEqual(badPatch.status, 0, "patchBytecode must reject corrupted .tbc");

      const stillOk = await rt.moduleEvalI32(modHandle, 0, 4, 2);
      assert.equal(stillOk.status, 0);
      assert.equal(stillOk.value, 4 * 3 + 2 + 5, "Live module must stay intact after corrupted patch");
    }

    // 2. Div-by-zero trap (`r01-t-divide-zero`, trapCode = 3) + verify next non-trap call does NOT leak stale trap!
    const divTbc = encodeDivTbcV3Module({ fnName: "div_test_fn", moduleLabel: "uni-div-mod" });
    const divMod = await rt.loadModule(divTbc, 0);

    const divTrapRes = await rt.moduleEvalI32(divMod, 0, 42, 0);
    assert.notEqual(divTrapRes.status, 0, "Division by zero must return non-zero trap status");
    const divTrap = await rt.getLastTrap();
    assert.ok(divTrap !== null, "getLastTrap must report div-by-zero trap");
    assert.equal(divTrap.trapCode, 3);
    assert.equal(divTrap.trapName, "r01-t-divide-zero");

    // Non-trap error immediately after a trap MUST NOT leak the stale div-by-zero trap!
    const badAfterTrap = await rt.evalI32(badDigest, 0, 1, 1);
    assert.notEqual(badAfterTrap.status, 0);
    assert.equal(badAfterTrap.trap, null, "Non-trap verification error must not leak stale trap");

    // Successful non-trap call resets trap state cleanly!
    const divOkRes = await rt.moduleEvalI32(divMod, 0, 42, 6);
    assert.equal(divOkRes.status, 0);
    assert.equal(divOkRes.value, 7);
    assert.equal(divOkRes.trap, null, "Successful call after trap must have trap === null");
    assert.equal(await rt.getLastTrap(), null, "getLastTrap must not leak stale trap after successful call");

    // 3. Fuel-exhaustion trap (`r01-t-fuel`, trapCode = 1) + recovery after raising budget!
    const loopTbc = encodeLoopTbcV3Module({ fnName: "loop_fuel_fn", moduleLabel: "uni-fuel-mod" });
    await rt.setCallBudget(5, 64);
    const fuelTrapRes = await rt.evalI32(loopTbc, 0, 100, 0);
    assert.notEqual(fuelTrapRes.status, 0, "Exceeding fuel budget must trap");
    const fuelTrap = await rt.getLastTrap();
    assert.ok(fuelTrap !== null, "getLastTrap must report fuel-exhaustion trap");
    assert.equal(fuelTrap.trapCode, 1);
    assert.equal(fuelTrap.trapName, "r01-t-fuel");

    await rt.setCallBudget(10_000, 64);
    const fuelOkRes = await rt.evalI32(loopTbc, 0, 12, 0);
    assert.equal(fuelOkRes.status, 0, "Loop within fuel budget must succeed");
    assert.equal(fuelOkRes.value, 12);
    assert.equal(fuelOkRes.trap, null, "Successful call after fuel trap must not leak stale trap");
    assert.equal(await rt.getLastTrap(), null, "getLastTrap must clear after successful call");
  } finally {
    await rt.destroy();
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
