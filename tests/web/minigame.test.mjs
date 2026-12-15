// SPDX-License-Identifier: MIT
/**
 * Normative `wasm32-web` Tier 1 Fixture 3: `--web-fixture minigame`
 *
 * Verifies the `--web-threading single` production package inside a strict WeChat (`WXWebAssembly`)
 * and Douyin (`TTWebAssembly`) minigame sandbox executing `runtime/web/minigame-loader.mjs`
 * ACTUALLY INSIDE a scrubbed V8 `vm.Context` (`codeGeneration: { strings: false, wasm: false }`):
 *  - Static audit of `runtime/web/minigame-loader.mjs` (< 16 KB, zero SAB/Worker/DOM/Node/fetch/eval/Function/dynamic-Wasm refs)
 *  - `.wasm.br` decompresses byte-for-byte identically to `.wasm`; tampered/corrupt `.wasm.br` rejected cleanly
 *  - Instantiates strictly by frozen static package path (`/subpkg/bin/tsfg-runtime.single.wasm.br`)
 *    under both `WXWebAssembly` and `TTWebAssembly`; rejects raw buffers, URLs, query/fragment, encoded traversal, empty basename
 *  - SplitMix64 `fill_entropy` bit-exact parity with `runtime/web/host-imports.mjs`
 *  - Pure-JS non-ASCII UTF-8 (Chinese + emoji + >65 KB) encode/decode with `TextEncoder`/`TextDecoder` stripped
 *  - Executes deterministic SIMD128 ECS wave with bit-exact parity vs `browser-isolated`
 *  - Executes verified `TSFGR05B` v3 bytecode, rejects corrupted `.tbc` while keeping live module intact,
 *    and reports structured VM traps (`getLastTrap` including `frames` array) without leaking stale traps
 *  - Deterministically rejects native patches with `CapabilityDenied` (`-100`) and verifies the
 *    write-once `tsfg_web_init_host_capabilities` latch cannot be flipped to `1`
 */

import assert from "node:assert/strict";
import { cp, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";
import { brotliDecompressSync } from "node:zlib";
import { loadTsfgBrowser } from "../../runtime/web/browser-loader.mjs";
import { createHostImports } from "../../runtime/web/host-imports.mjs";
import {
  REPO_ROOT,
  assertMinigameLoaderSourceClean,
  createBrowserIsolatedEnv,
  createMinigameSandbox,
  encodeDivTbcV3Module,
  encodeMinimalTbcV3Module,
  ensureWebRuntimeArtifacts,
  loadMinigameLoaderInSandbox,
  withTempWorkDir,
} from "./fixtures-harness.mjs";

test("minigame: loader source is tiny, clean, and validates static paths & platform inside scrubbed vm.Context", async () => {
  const loaderPath = path.join(REPO_ROOT, "runtime", "web", "minigame-loader.mjs");
  const source = await readFile(loaderPath, "utf8");
  assert.ok(
    Buffer.byteLength(source, "utf8") < 16384,
    `minigame-loader.mjs should stay lean (< 16 KB), got ${Buffer.byteLength(source, "utf8")} bytes`,
  );
  assertMinigameLoaderSourceClean(source);

  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const sandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
  });

  // Verify the scrubbed vm.Context genuinely blocks forbidden globals, eval/Function, and dynamic Wasm compile.
  for (const forbidden of [
    "SharedArrayBuffer",
    "Atomics",
    "Worker",
    "window",
    "document",
    "process",
    "Buffer",
    "fetch",
  ]) {
    assert.equal(vm.runInContext(`typeof ${forbidden}`, sandbox.vmContext), "undefined");
  }
  assert.throws(() => vm.runInContext("eval('1 + 1')", sandbox.vmContext), /EvalError|disallowed/i);
  assert.throws(() => vm.runInContext("new Function('return 1')", sandbox.vmContext), /EvalError|disallowed/i);
  assert.throws(
    () => vm.runInContext("new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0]))", sandbox.vmContext),
    /MinigameSecurityError/,
  );

  // Execute runtime/web/minigame-loader.mjs ACTUALLY INSIDE sandbox.vmContext.
  const loader = await loadMinigameLoaderInSandbox(sandbox);
  const { WebCapabilityError, detectMinigamePlatform, validateStaticWasmPath } = loader;

  // Path validator rejects raw binary buffers, URLs, query/fragment, control chars, encoded traversal, empty basenames.
  for (const badPath of [
    new Uint8Array([0, 0x61, 0x73, 0x6d]),
    new ArrayBuffer(8),
    "",
    "   ",
    "https://cdn.example.com/app.wasm",
    "file:///tmp/app.wasm",
    "../escape.wasm",
    "/subpkg/app.js",
    "?x=.wasm",
    "#x.wasm",
    "/subpkg/app.wasm?v=1",
    "/subpkg/app.wasm#frag",
    "/subpkg/a\nb.wasm",
    "/subpkg/a\rb.wasm",
    "/subpkg/a\tb.wasm",
    "/subpkg/%2e%2e/x.wasm",
    "/subpkg/%2E%2E/x.wasm",
    "/subpkg/%2f/x.wasm",
    "/subpkg/%5c/x.wasm",
    ".wasm",
    "/.wasm",
    "/subpkg/.wasm",
    ".wasm.br",
    "/subpkg/.wasm.br",
  ]) {
    assert.throws(
      () => validateStaticWasmPath(badPath),
      (err) => err instanceof WebCapabilityError && err.reason === "InvalidStaticWasmPath",
      `validateStaticWasmPath must reject ${JSON.stringify(badPath)}`,
    );
  }
  assert.equal(
    validateStaticWasmPath("/subpkg/bin/tsfg-runtime.single.wasm.br"),
    "/subpkg/bin/tsfg-runtime.single.wasm.br",
  );

  // detectMinigamePlatform rejects invalid platform preference cleanly.
  assert.throws(
    () => detectMinigamePlatform(sandbox.env, "invalid"),
    (err) => err instanceof WebCapabilityError && err.reason === "InvalidMinigamePlatform",
  );
  assert.equal(detectMinigamePlatform(sandbox.env, "auto").platform, "wechat");
  assert.equal(detectMinigamePlatform(sandbox.env, "wechat").platform, "wechat");
});

test("minigame: SplitMix64 fill_entropy matches host-imports.mjs byte-for-byte with identical seed", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const sandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
  });
  const loader = await loadMinigameLoaderInSandbox(sandbox);

  for (const seed of [0xfeedface12345678n, 0n, 1n, 0xffffffffffffffffn]) {
    const hostMem = new WebAssembly.Memory({ initial: 1 });
    const mgMem = new WebAssembly.Memory({ initial: 1 });

    const hostBundle = createHostImports({ memory: hostMem, entropySeed: seed, deterministicClock: true });

    const mgBundle = loader.createMinigameHostImports({
      env: sandbox.env,
      entropySeed: seed,
      deterministicClock: true,
    });
    mgBundle.attachMemory(mgMem);

    let offset = 64;
    for (const chunkLen of [1, 3, 7, 16, 33, 64, 132]) {
      assert.equal(hostBundle.imports.tsfg_host.fill_entropy(offset, chunkLen), 0);
      assert.equal(mgBundle.imports.tsfg_host.fill_entropy(offset, chunkLen), 0);
      const hostSlice = new Uint8Array(hostMem.buffer, offset, chunkLen);
      const mgSlice = new Uint8Array(mgMem.buffer, offset, chunkLen);
      assert.deepEqual(
        Array.from(mgSlice),
        Array.from(hostSlice),
        `SplitMix64 fill_entropy parity mismatch for seed=${seed} chunkLen=${chunkLen}`,
      );
      offset += chunkLen;
    }
  }
});

test("minigame: pure-JS UTF-8 encode/decode handles Chinese, 4-byte emoji, and >65 KB strings with TextEncoder/TextDecoder stripped", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const sandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
    stripTextCoders: true,
  });

  // Confirm TextEncoder & TextDecoder are genuinely absent inside sandbox.vmContext.
  assert.equal(vm.runInContext("typeof TextEncoder", sandbox.vmContext), "undefined");
  assert.equal(vm.runInContext("typeof TextDecoder", sandbox.vmContext), "undefined");

  const loader = await loadMinigameLoaderInSandbox(sandbox);

  // 1. Decode test via log_write + on_trap on Chinese, emoji, and >65 KB UTF-8 payloads.
  const mem = new WebAssembly.Memory({ initial: 4 }); // 256 KiB
  const hostBundle = loader.createMinigameHostImports({
    env: sandbox.env,
    deterministicClock: { startNs: 10n, stepNs: 10n },
    entropySeed: 42n,
  });
  hostBundle.attachMemory(mem);

  const utf8Samples = [
    "你好世界_游戏引擎_🚀🎮🔥✨_αβγ",
    "中文🚀测试_ABCD_".repeat(4500), // > 90 KB UTF-8 (> 65,536 bytes, catches spread stack overflow!)
  ];
  const nodeEncoder = new TextEncoder();
  for (const sample of utf8Samples) {
    const encoded = nodeEncoder.encode(sample);
    assert.ok(encoded.byteLength > 0);
    const basePtr = 1024;
    new Uint8Array(mem.buffer, basePtr, encoded.byteLength).set(encoded);
    hostBundle.imports.tsfg_host.log_write(1, basePtr, encoded.byteLength);
    hostBundle.imports.tsfg_host.on_trap(3, basePtr, encoded.byteLength);
    const lastLog = hostBundle.logs[hostBundle.logs.length - 1];
    assert.equal(lastLog.message, sample, `log_write UTF-8 decode mismatch (byteLen=${encoded.byteLength})`);
    assert.equal(hostBundle.lastTrap.message, sample, `on_trap UTF-8 decode mismatch (byteLen=${encoded.byteLength})`);
  }

  // 2. End-to-end encode test inside real Wasm runtime: export with Chinese + emoji name & >65 KB lookup!
  const mgRt = await loader.loadTsfgMinigame({
    wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
    env: sandbox.env,
    deterministicClock: true,
    entropySeed: 42n,
  });
  try {
    const unicodeFnName = "计算_🚀_fn";
    const tbcUnicode = encodeMinimalTbcV3Module({
      fnName: unicodeFnName,
      mulImm: 3,
      addImm: 11,
      codeVersion: 1,
      moduleLabel: "unicode-export-mod",
    });
    const modHandle = await mgRt.loadModule(tbcUnicode, 0);
    const found = await mgRt.moduleFindExport(modHandle, unicodeFnName);
    assert.equal(found.status, 0, "moduleFindExport must encode Chinese + emoji UTF-8 without TextEncoder");
    assert.equal(found.fnIdx, 0);

    const evalRes = await mgRt.moduleEvalI32(modHandle, found.fnIdx, 5, 2);
    assert.equal(evalRes.status, 0);
    assert.equal(evalRes.value, 5 * 3 + 2 + 11);

    // >65 KB non-ASCII string encode must not throw RangeError / stack overflow.
    const hugeName = "中🚀A".repeat(12000); // > 96 KB UTF-8
    const missing = await mgRt.moduleFindExport(modHandle, hugeName);
    assert.notEqual(missing.status, 0, "Unknown >65 KB export name should cleanly return non-zero status");
  } finally {
    await mgRt.destroy();
  }
});

test("minigame: WXWebAssembly in-sandbox execution, ECS parity, corrupted .tbc rejection, VM traps with frames, and CapabilityDenied", async () => {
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

  // 3. Instantiate single package ACTUALLY INSIDE scrubbed WeChat vm.Context via static .wasm.br path.
  const sandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "WXWebAssembly",
  });
  const loader = await loadMinigameLoaderInSandbox(sandbox);
  const {
    TSFG_CAPABILITY_DENIED,
    TSFG_WEB_ABI_VERSION,
    TSFG_WEB_THREADING_SINGLE,
    WebCapabilityError,
    loadTsfgMinigame,
  } = loader;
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

    // 5b. Corrupted .tbc MUST be rejected while keeping the live v1 module intact!
    const badDigestTbc = new Uint8Array(tbcV2);
    badDigestTbc[20] ^= 0xff; // corrupt SHA-256 digest in header
    const badMagicTbc = new Uint8Array(tbcV2);
    badMagicTbc[0] = 0x58; // corrupt magic
    const truncatedTbc = tbcV2.slice(0, 32);

    for (const corrupt of [badDigestTbc, badMagicTbc, truncatedTbc]) {
      const badPatch = await mgRt.patchBytecode(modHandle, corrupt);
      assert.notEqual(badPatch.status, 0, "Corrupted .tbc must be rejected by patchBytecode");
      const stillV1 = await mgRt.moduleEvalI32(modHandle, 0, 6, 3);
      assert.equal(stillV1.status, 0, "Live module must stay functional after rejected .tbc patch");
      assert.equal(stillV1.value, 6 * 2 + 3 + 5, "Live module must retain v1 behavior after corrupted patch");
    }

    // Valid v2 patch succeeds cleanly after rejected corrupt patches.
    const patchRes = await mgRt.patchBytecode(modHandle, tbcV2);
    assert.equal(patchRes.status, 0, "Tier-1 .tbc hot-reload must succeed in minigame");
    assert.equal(patchRes.tier, "bytecode");
    const modEvalV2 = await mgRt.moduleEvalI32(modHandle, 0, 6, 3);
    assert.equal(modEvalV2.status, 0, "Post-patch moduleEvalI32 must succeed in minigame");
    assert.equal(modEvalV2.value, 6 * 7 + 3 + 19, "Post-patch minigame module must execute tbcV2 (64, distinct from v1=20)");

    // 5c. VM trap reporting (`getLastTrap` including `frames` array) and zero stale trap leakage.
    const divTbc = encodeDivTbcV3Module({ fnName: "div_minigame_fn", moduleLabel: "mg-div-mod" });
    const divMod = await mgRt.loadModule(divTbc, 0);
    const trapCall = await mgRt.moduleEvalI32(divMod, 0, 10, 0);
    assert.notEqual(trapCall.status, 0, "Division by zero must trap");
    const trapInfo = await mgRt.getLastTrap();
    assert.ok(trapInfo !== null, "getLastTrap must return structured trap info");
    assert.equal(trapInfo.trapCode, 3, "div-by-zero must report trapCode 3");
    assert.equal(trapInfo.trapName, "r01-t-divide-zero");
    assert.ok(Array.isArray(trapInfo.frames), "getLastTrap must include decoded frames array");
    assert.equal(trapInfo.frames.length, trapInfo.frameCount);

    const okAfterTrap = await mgRt.moduleEvalI32(divMod, 0, 10, 2);
    assert.equal(okAfterTrap.status, 0, "Subsequent valid VM call after trap must succeed");
    assert.equal(okAfterTrap.value, 5);
    assert.equal(okAfterTrap.trap, null, "Non-trapping call must not carry stale trap object");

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

test("minigame: tampered or corrupted .wasm.br is rejected cleanly with zero dynamic Wasm attempts", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });

  await withTempWorkDir("tsfg-minigame-bad-br-", async (tmpPkg) => {
    await cp(artifacts.singlePackageDir, tmpPkg, { recursive: true });
    const brPath = path.join(tmpPkg, "bin", "tsfg-runtime.single.wasm.br");

    // Case 1: Invalid / truncated Brotli stream.
    await writeFile(brPath, new Uint8Array([0xff, 0x00, 0xde, 0xad, 0xbe, 0xef]));
    const corruptSandbox = createMinigameSandbox({
      packageDir: tmpPkg,
      apiName: "WXWebAssembly",
    });
    const corruptLoader = await loadMinigameLoaderInSandbox(corruptSandbox);
    await assert.rejects(() =>
      corruptLoader.loadTsfgMinigame({
        wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
        env: corruptSandbox.env,
      }),
    );
    assert.equal(corruptSandbox.dynamicCompileAttempts, 0);

    // Case 2: Bit-flipped valid .wasm.br payload.
    const flipped = new Uint8Array(artifacts.variants.single.brBytes);
    flipped[Math.floor(flipped.byteLength / 2)] ^= 0x55;
    await writeFile(brPath, flipped);
    const flippedSandbox = createMinigameSandbox({
      packageDir: tmpPkg,
      apiName: "WXWebAssembly",
    });
    const flippedLoader = await loadMinigameLoaderInSandbox(flippedSandbox);
    await assert.rejects(() =>
      flippedLoader.loadTsfgMinigame({
        wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
        env: flippedSandbox.env,
      }),
    );
    assert.equal(flippedSandbox.dynamicCompileAttempts, 0);
  });
});

test("minigame: TTWebAssembly (Douyin) static-path loading inside vm.Context and raw-bytes rejection", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });
  const ttSandbox = createMinigameSandbox({
    packageDir: artifacts.singlePackageDir,
    apiName: "TTWebAssembly",
  });
  const ttLoader = await loadMinigameLoaderInSandbox(ttSandbox);

  // Reject raw bytes passed to loadTsfgMinigame.
  await assert.rejects(
    () => ttLoader.loadTsfgMinigame({
      wasmPath: artifacts.variants.single.wasmBytes,
      env: ttSandbox.env,
    }),
    (err) => err instanceof ttLoader.WebCapabilityError && err.reason === "InvalidStaticWasmPath",
  );

  const ttRt = await ttLoader.loadTsfgMinigame({
    wasmPath: "/subpkg/bin/tsfg-runtime.single.wasm.br",
    platform: "douyin",
    env: ttSandbox.env,
    deterministicClock: true,
    entropySeed: 99n,
  });
  try {
    assert.equal(ttRt.platform, "douyin");
    assert.equal(ttRt.mode, "single");
    assert.equal(ttRt.threadingMode, ttLoader.TSFG_WEB_THREADING_SINGLE);
    assert.equal(ttRt.dynamicNativeCode, false);
    const wave = await ttRt.runEcsWave(64, 2);
    assert.equal(wave.status, 0);
  } finally {
    await ttRt.destroy();
  }
});
