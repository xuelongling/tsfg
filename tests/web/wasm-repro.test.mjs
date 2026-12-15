// SPDX-License-Identifier: MIT
/**
 * Dual-Workspace Byte-for-Byte Reproducibility (`repro-check`) Suite for `wasm32-web`.
 *
 * Exercises `eng/build-web.mjs` (`buildWeb` + `packageWeb`) and `eng/build-repro.mjs` (`reproCheck`)
 * from two distinct absolute workspaces with fresh unshared compilation caches for:
 *  - `--target wasm32-web --profile release --web-threading auto` (both `single` & `shared` payloads)
 *  - `--target wasm32-web --profile debug --web-threading single` (minigame `single`-only payload)
 *
 * Verifies:
 *  - Byte-identical `.wasm`, `.wasm.br`, `.wasm.debug`, `loaders/*.mjs`, `contract-set.json`,
 *    `artifact-manifest.json`, and outer `tsfg-v<semver>-wasm32-web-<profile>-<buildId16>.tar.zst`
 *  - Exact deterministic Node 24 Brotli re-compression match (`MODE_GENERIC`, `LGWIN=22`, `LGBLOCK=0`,
 *    `QUALITY=11|4`, `SIZE_HINT=wasmBytes.length`) and lossless decompression equivalence
 *  - `single` package contains zero `shared` binaries
 */

import assert from "node:assert/strict";
import { cp, mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import { brotliDecompressSync, zstdDecompressSync } from "node:zlib";
import { parseTar } from "../../eng/build-archive-readers.mjs";
import { reproCheck } from "../../eng/build-repro.mjs";
import { buildWeb, expectedWebArchiveMembers, packageWeb } from "../../eng/build-web.mjs";
import {
  REPO_ROOT,
  compressDeterministicBrotli,
  createLocalWebRuntimeDescriptor,
  resolveLockedTools,
  runToolChecked,
  sha256Digest,
  withTempWorkDir,
} from "./fixtures-harness.mjs";

const FIXED_GIT_EPOCH = "1765756800 +0000";

/**
 * Materializes a clean, self-contained Git workspace containing all declared `eng/build-inputs.json`
 * entries plus `version.json`, `contracts/`, and `eng/toolchains.lock.json`, committed at a fixed
 * UTC timestamp so two distinct absolute workspaces share the exact same `Build Input Set` and
 * `source_date_epoch`.
 *
 * @param {string} destRoot
 */
async function materializeCleanGitWorkspace(destRoot) {
  await mkdir(destRoot, { recursive: true });
  const buildInputs = JSON.parse(await readFile(path.join(REPO_ROOT, "eng", "build-inputs.json"), "utf8"));
  const pathsToCopy = new Set(buildInputs.entries.map((e) => e.path));
  for (const required of [
    "version.json",
    "contracts/registry.json",
    "eng/build-inputs.json",
    "eng/toolchains.lock.json",
  ]) {
    pathsToCopy.add(required);
  }
  const registry = JSON.parse(await readFile(path.join(REPO_ROOT, "contracts", "registry.json"), "utf8"));
  for (const contract of Object.values(registry)) {
    pathsToCopy.add(contract.schema);
  }

  for (const rel of pathsToCopy) {
    const src = path.join(REPO_ROOT, ...rel.split("/"));
    const dst = path.join(destRoot, ...rel.split("/"));
    await mkdir(path.dirname(dst), { recursive: true });
    await cp(src, dst);
  }

  const gitEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: "tsfg-repro",
    GIT_AUTHOR_EMAIL: "repro@tsfg.local",
    GIT_AUTHOR_DATE: FIXED_GIT_EPOCH,
    GIT_COMMITTER_NAME: "tsfg-repro",
    GIT_COMMITTER_EMAIL: "repro@tsfg.local",
    GIT_COMMITTER_DATE: FIXED_GIT_EPOCH,
  };
  runToolChecked("git", ["init", "--quiet"], { cwd: destRoot, env: gitEnv });
  runToolChecked("git", ["add", "."], { cwd: destRoot, env: gitEnv });
  runToolChecked("git", ["commit", "--quiet", "-m", "clean repro baseline"], { cwd: destRoot, env: gitEnv });
}

/**
 * Runs two independent producers (`workspaceA` and `workspaceB` at distinct absolute paths)
 * and verifies byte-for-byte reproducibility via `reproCheck`.
 *
 * @param {"debug" | "release"} profile
 * @param {"auto" | "single" | "shared"} webThreading
 */
async function verifyDualWorkspaceWebRepro(profile, webThreading) {
  const tools = resolveLockedTools();
  const runtime = await createLocalWebRuntimeDescriptor(tools);

  await withTempWorkDir(`tsfg-web-repro-${profile}-${webThreading}-`, async (root) => {
    const workspaceA = path.join(root, "ws-alpha");
    const workspaceB = path.join(root, "nested-dir", "ws-beta-longer-path");
    const comparatorWorkspace = path.join(root, "ws-comparator");

    await materializeCleanGitWorkspace(workspaceA);
    await materializeCleanGitWorkspace(workspaceB);
    await materializeCleanGitWorkspace(comparatorWorkspace);

    const buildOutA = path.join(root, "out-a", "build");
    const pkgOutA = path.join(root, "out-a", "pkg");
    const buildOutB = path.join(root, "out-b", "build");
    const pkgOutB = path.join(root, "out-b", "pkg");

    const networkCanary = { isolated: true, canaryBlocked: true, mode: "local-test" };

    // Producer A
    const wsStateA = { development: false, dirty: false, publishable: true, root: workspaceA };
    await buildWeb(
      new Map([
        ["--target", "wasm32-web"],
        ["--profile", profile],
        ["--web-threading", webThreading],
        ["--out", buildOutA],
      ]),
      runtime,
      wsStateA,
      networkCanary,
    );
    const pkgResA = await packageWeb(
      new Map([
        ["--target", "wasm32-web"],
        ["--profile", profile],
        ["--web-threading", webThreading],
        ["--input", buildOutA],
        ["--out", pkgOutA],
      ]),
      runtime,
      wsStateA,
      networkCanary,
    );

    // Producer B (distinct absolute workspace & output root, empty caches)
    const wsStateB = { development: false, dirty: false, publishable: true, root: workspaceB };
    await buildWeb(
      new Map([
        ["--target", "wasm32-web"],
        ["--profile", profile],
        ["--web-threading", webThreading],
        ["--out", buildOutB],
      ]),
      runtime,
      wsStateB,
      networkCanary,
    );
    const pkgResB = await packageWeb(
      new Map([
        ["--target", "wasm32-web"],
        ["--profile", profile],
        ["--web-threading", webThreading],
        ["--input", buildOutB],
        ["--out", pkgOutB],
      ]),
      runtime,
      wsStateB,
      networkCanary,
    );

    assert.equal(pkgResA.archive, pkgResB.archive, "Archive filenames must match across producers");
    assert.match(
      pkgResA.archive,
      new RegExp(`^tsfg-v[0-9]+\\.[0-9]+\\.[0-9]+-wasm32-web-${profile}-[0-9a-f]{16}\\.tar\\.zst$`),
    );

    // Build-free comparator job (`reproCheck`) compares every archive member byte-for-byte.
    const reproRes = await reproCheck(
      new Map([
        ["--target", "wasm32-web"],
        ["--profile", profile],
        ["--producer-a", pkgOutA],
        ["--producer-b", pkgOutB],
      ]),
      runtime,
      { development: false, dirty: false, publishable: true, root: comparatorWorkspace },
      networkCanary,
    );
    assert.equal(reproRes.reproducible, true, "reproCheck must confirm byte-for-byte reproducibility");

    // Independent archive inspection: verify members, Brotli determinism, and zero shared bloat in single.
    const archiveBytesA = await readFile(path.join(pkgOutA, pkgResA.archive));
    const archiveBytesB = await readFile(path.join(pkgOutB, pkgResB.archive));
    assert.equal(
      archiveBytesA.equals(archiveBytesB),
      true,
      `Outer .tar.zst archives differ between Producer A and Producer B (${profile}/${webThreading})`,
    );

    const entries = parseTar(zstdDecompressSync(archiveBytesA));
    const entryNames = entries.map((e) => e.name);
    assert.deepEqual(entryNames, expectedWebArchiveMembers(webThreading));

    const entryMap = new Map(entries.map((e) => [e.name, e.bytes]));
    if (webThreading === "single") {
      assert.equal(entryMap.has("bin/tsfg-runtime.shared.wasm"), false, "single archive must not ship shared .wasm");
      assert.equal(entryMap.has("bin/tsfg-runtime.shared.wasm.br"), false, "single archive must not ship shared .wasm.br");
    }

    const expectedVariants = webThreading === "auto" ? ["single", "shared"] : [webThreading];
    for (const v of expectedVariants) {
      const wasmBytes = entryMap.get(`bin/tsfg-runtime.${v}.wasm`);
      const brBytes = entryMap.get(`bin/tsfg-runtime.${v}.wasm.br`);
      const debugBytes = entryMap.get(`symbols/tsfg-runtime.${v}.wasm.debug`);
      assert.ok(wasmBytes && wasmBytes.length > 0, `Missing bin/tsfg-runtime.${v}.wasm`);
      assert.ok(brBytes && brBytes.length > 0, `Missing bin/tsfg-runtime.${v}.wasm.br`);
      assert.ok(debugBytes && debugBytes.length > 0, `Missing symbols/tsfg-runtime.${v}.wasm.debug`);

      // Lossless decompression matches stripped .wasm byte-for-byte.
      const inflated = brotliDecompressSync(brBytes);
      assert.equal(inflated.equals(wasmBytes), true, `${v} .wasm.br decompression must match .wasm`);

      // Deterministic re-compression with locked Node 24 Brotli params matches byte-for-byte.
      const recompressed = compressDeterministicBrotli(wasmBytes, profile);
      assert.equal(
        sha256Digest(recompressed),
        sha256Digest(brBytes),
        `${v} .wasm.br must match locked Node 24 Brotli output byte-for-byte`,
      );
    }
  });
}

test("wasm-repro: release --web-threading auto is byte-for-byte identical across two independent workspaces", async () => {
  await verifyDualWorkspaceWebRepro("release", "auto");
});

test("wasm-repro: debug --web-threading single is byte-for-byte identical and excludes shared payload", async () => {
  await verifyDualWorkspaceWebRepro("debug", "single");
});
