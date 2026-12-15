// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 3: `--web-fixture minigame`
 *
 * Verifies the `--web-threading single` production package inside a strict WeChat (`WXWebAssembly`)
 * and Douyin (`TTWebAssembly`) minigame sandbox:
 *  - Static audit of `runtime/web/minigame-loader.mjs` (< 16 KB, zero SAB/Worker/DOM/Node/dynamic-Wasm refs)
 *  - `.wasm.br` decompresses byte-for-byte identically to `.wasm`
 *  - Instantiates strictly by frozen static package path (`/subpkg/bin/tsfg-runtime.single.wasm.br`)
 *    under both `WXWebAssembly` and `TTWebAssembly`; rejects raw `Uint8Array`/`ArrayBuffer`/URLs/`..`
 *  - Prohibits `SharedArrayBuffer`, `Atomics`, `Worker`, `window`, `document`, `process`, `Buffer`,
 *    and dynamic `WebAssembly.Module`/`instantiate` (zero dynamic compile calls triggered)
 *  - Executes deterministic SIMD128 ECS wave with bit-exact parity vs `browser-isolated` & `browser-unisolated`
 *  - Executes verified `TSFGR05B` v3 bytecode and Tier-1 `native -> bytecode` hot-reload purely on data bytes
 *  - Deterministically rejects native patches with `CapabilityDenied` (`-100`) and verifies the
 *    write-once `tsfg_web_init_host_capabilities` latch cannot be flipped to `1`
 */

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";
import { brotliDecompressSync } from "node:zlib";
import { loadTsfgBrowser } from "../../runtime/web/browser-loader.mjs";
import {
  TSFG_CAPABILITY_DENIED,
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SINGLE,
  WebCapabilityError,
  loadTsfgMinigame,
  validateStaticWasmPath,
} from "../../runtime/web/minigame-loader.mjs";
import {
  REPO_ROOT,
  assertMinigameLoaderSourceClean,
  createBrowserIsolatedEnv,
  createMinigameSandbox,
  encodeMinimalTbcV3Module,
  ensureWebRuntimeArtifacts,
} from "./fixtures-harness.mjs";

test("minigame: loader source is tiny and references zero forbidden browser/Node/SAB/dynamic-Wasm APIs", async () => {
  const loaderPath = path.join(REPO_ROOT, "runtime", "web", "minigame-loader.mjs");
  const source = await readFile(loaderPath, "utf8");
  assert.ok(
    Buffer.byteLength(source, "utf8") < 16384,
    `minigame-loader.mjs should stay lean (< 16 KB), got ${Buffer.byteLength(source, "utf8")} bytes`,
  );
  assertMinigameLoaderSourceClean(source);

  // Path validator rejects raw binary buffers, URLs, traversal, and non-wasm extensions.
  for (const badPath of [
    new Uint8Array([0, 0x61, 0x73, 0x6d]),
    new ArrayBuffer(8),
    "",
    "   ",
    "https://cdn.example.com/app.wasm",
    "file:///tmp/app.wasm",
    "../escape.wasm",
    "/subpkg/app.js",
  ]) {
    assert.throws(
      () => validateStaticWasmPath(badPath),
      (err) => err instanceof WebCapabilityError && err.reason === "InvalidStaticWasmPath",
      `validateStaticWasmPath must reject ${String(badPath)}`,
    );
  }
  assert.equal(
    validateStaticWasmPath("/subpkg/bin/tsfg-runtime.single.wasm.br"),
    "/subpkg/bin/tsfg-runtime.single.wasm.br",
  );
});

test("minigame: WXWebAssembly static-path .wasm.br execution, ECS bit-exact parity, .tbc hot-reload, and CapabilityDenied gate", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });

  // 1. Verify .wasm.br decompresses byte-for-byte identically to .wasm.
  const decompressed = new Uint8Array(brotliDecompressSync(artifacts.variants.single.brBytes));
  assert.equal(
    Buffer.from(decompressed).equals(Buffer.from(artifacts.variants.single.wasmBytes)),
    true,
    "single .wasm.br must decompress byte-for-byte identically to single .wasm",
  );
  assert.ok(
    artifacts.variants.single.brBytes.byteLength < artifacts.variants.single.wasmBytes.byteLength,
    "Brotli Q11 .wasm.br must compress smaller than raw stripped .wasm",
  );

  // 2. Obtain reference shared browser-isolated ECS wave digest for cross-container bit-exact parity.
  const isoRt = await loadTsfgBrowser({
    mode: "auto",
    sharedWasm: artifacts.variants.shared.wasmBytes,
    singleWasm: artifacts.variants.single.wasmBytes,
    env: createBrowserIsolatedEnv(),
    useDedicatedEngineWorker: true,
    workerCount: 2,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0xfeedface1234n,
  });
  let isoWaveHash;
  try {
    const isoWave = await isoRt.runEcsWave(256, 4);
    assert.equal(isoWave.status, 0);
    isoWaveHash = isoWave.hashHex;
  } finally {
    await isoRt.destroy();
  }

  // 3. Instantiate single package in strict WeChat minigame sandbox via static .wasm.br path.
  const sandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
  });

  // Verify the scrubbed vm.Context genuinely blocks forbidden globals and dynamic Wasm compile.
  assert.equal(vm.runInContext("typeof SharedArrayBuffer", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof Atomics", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof Worker", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof window", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof document", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof process", sandbox.vmContext), "undefined");
  assert.throws(
    () => vm.runInContext("new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0]))", sandbox.vmContext),
    /MinigameSecurityError/,
  );
  const attemptsBeforeLoader = sandbox.dynamicCompileAttempts;

  const mgRt = await loadTsfgMinigame({
    wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
    env: sandbox.env,
    deterministicClock: { startNs: 1000n, stepNs: 500n },
    entropySeed: 0xfeedface1234n,
  });

  try {
    assert.equal(mgRt.platform, "wechat");
    assert.equal(mgRt.mode, "single");
    assert.equal(mgRt.abiVersion, TSFG_WEB_ABI_VERSION);
    assert.equal(mgRt.threadingMode, TSFG_WEB_THREADING_SINGLE);
    assert.equal(mgRt.dynamicNativeCode, false);
    assert.equal(sandbox.instantiations.length, 1);
    assert.equal(sandbox.instantiations[0].decompressedFromBr, true);
    assert.equal(
      sandbox.dynamicCompileAttempts,
      attemptsBeforeLoader,
      "minigame loader must perform ZERO dynamic WebAssembly compile calls",
    );

    // 4. Bit-exact ECS wave parity with shared browser-isolated fixture.
    const mgWave = await mgRt.runEcsWave(256, 4);
    assert.equal(mgWave.status, 0);
    assert.equal(
      mgWave.hashHex,
      isoWaveHash,
      `Minigame ECS hash must match browser-isolated bit-for-bit: mg=${mgWave.hashHex} vs iso=${isoWaveHash}`,
    );

    // 5. Pure data-only TSFGR05B v3 bytecode execution & Tier-1 hot-reload (no dynamic Wasm!).
    const tbcV1 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 2, addImm: 5, codeVersion: 1 });
    const tbcV2 = encodeMinimalTbcV3Module({ fnName: "compute", mulImm: 7, addImm: 19, codeVersion: 2 });

    const eval1 = await mgRt.evalI32(tbcV1, 0, 6, 3);
    assert.equal(eval1.status, 0);
    assert.equal(eval1.value, 6 * 2 + 3 + 5);

    const modHandle = await mgRt.loadModule(tbcV1, 0);
    const modEvalV1 = await mgRt.moduleEvalI32(modHandle, 0, 6, 3);
    assert.equal(modEvalV1.status, 0);
    assert.equal(modEvalV1.value, 6 * 2 + 3 + 5);
    const patchRes = await mgRt.patchBytecode(modHandle, tbcV2);
    assert.equal(patchRes.status, 0, "Tier-1 .tbc hot-reload must succeed in minigame");
    assert.equal(patchRes.tier, "bytecode");
    const modEvalV2 = await mgRt.moduleEvalI32(modHandle, 0, 6, 3);
    assert.equal(modEvalV2.status, 0, "Post-patch moduleEvalI32 must succeed in minigame");
    assert.equal(modEvalV2.value, 6 * 7 + 3 + 19, "Post-patch minigame module must execute tbcV2 (64, distinct from v1=20)");

    // 6. Native patch preparation & application MUST fail closed with CapabilityDenied (-100).
    const prep = await mgRt.prepareNativePatch();
    assert.equal(prep.ok, false);
    assert.equal(prep.code, TSFG_CAPABILITY_DENIED);
    assert.equal(prep.reason, "CapabilityDenied");

    await assert.rejects(
      () => mgRt.applyNativePatch(),
      (err) => {
        assert.ok(err instanceof WebCapabilityError);
        assert.equal(err.reason, "CapabilityDenied");
        assert.equal(err.code, TSFG_CAPABILITY_DENIED);
        return true;
      },
    );

    // 7. Unforgeable write-once latch: second tsfg_web_init_host_capabilities(1) call fails closed!
    if (typeof mgRt.exports.tsfg_web_init_host_capabilities === "function") {
      const secondInitRc = mgRt.exports.tsfg_web_init_host_capabilities(1) | 0;
      assert.notEqual(secondInitRc, 0, "Second tsfg_web_init_host_capabilities(1) must fail closed");
      const prepAfterForgery = await mgRt.prepareNativePatch();
      assert.equal(prepAfterForgery.ok, false);
      assert.equal(prepAfterForgery.code, TSFG_CAPABILITY_DENIED);
    }

    assert.equal(
      sandbox.dynamicCompileAttempts,
      attemptsBeforeLoader,
      "Full minigame lifecycle must trigger ZERO dynamic WebAssembly compile attempts",
    );
  } finally {
    await mgRt.destroy();
  }
});

test("minigame: TTWebAssembly (Douyin) static-path loading and raw-bytes rejection", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const ttSandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "TTWebAssembly",
  });

  // Reject raw bytes passed to loadTsfgMinigame.
  await assert.rejects(
    () => loadTsfgMinigame({
      wasmPath: artifacts.variants.single.wasmBytes,
      env: ttSandbox.env,
    }),
    (err) => err instanceof WebCapabilityError && err.reason === "InvalidStaticWasmPath",
  );

  const ttRt = await loadTsfgMinigame({
    wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
    platform: "douyin",
    env: ttSandbox.env,
    deterministicClock: true,
    entropySeed: 99n,
  });
  try {
    assert.equal(ttRt.platform, "douyin");
    assert.equal(ttRt.mode, "single");
    assert.equal(ttRt.threadingMode, TSFG_WEB_THREADING_SINGLE);
    assert.equal(ttRt.dynamicNativeCode, false);
    const wave = await ttRt.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
  } finally {
    await ttRt.destroy();
  }
});
