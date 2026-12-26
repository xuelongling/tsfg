// SPDX-License-Identifier: MIT
/**
 * Dual-Workspace Byte-for-Byte Reproducibility (`repro-check`) Suite for `wasm32-web`.
 *
 * Exercises `eng/build-web.mjs` (`buildWeb` + `packageWeb` + `testWebPackage`) and
 * `eng/build-repro.mjs` (`reproCheck`) from two distinct absolute workspaces with fresh
 * unshared compilation caches for:
 *  - `--target wasm32-web --profile release --web-threading auto` (both `single` & `shared` payloads)
 *  - `--target wasm32-web --profile debug --web-threading single` (minigame `single`-only payload)
 *  - Negative security/determinism verification: tampered / non-canonical `.wasm.br` (wrong Brotli
 *    quality AND bit-flipped corrupt stream) rejected cleanly by BOTH `testWebPackage` and `reproCheck`
 *
 * Verifies:
 *  - Byte-identical `.wasm`, `.wasm.br`, `.wasm.debug`, `loaders/*.mjs`, `contract-set.json`,
 *    `artifact-manifest.json`, and outer `tsfg-v<semver>-wasm32-web-<profile>-<buildId16>.tar.zst`
 *  - Exact deterministic Node 24 Brotli re-compression match (`MODE_GENERIC`, `LGWIN=22`, `LGBLOCK=0`,
 *    `QUALITY=11|4`, `SIZE_HINT=wasmBytes.length`) and lossless decompression equivalence
 *  - `single` package contains zero `shared` binaries
 */

import assert from "node:assert/strict";
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import test, { after } from "node:test";
import {
  brotliCompressSync,
  brotliDecompressSync,
  constants as zlibConstants,
  zstdCompressSync,
  zstdDecompressSync,
} from "node:zlib";
import { parseTar } from "../../eng/build-archive-readers.mjs";
import { createTar } from "../../eng/build-archive-writers.mjs";
import { canonicalize } from "../../eng/build-data.mjs";
import { ReproducibilityMismatchError, TestFailureError } from "../../eng/build-errors.mjs";
import { reproCheck } from "../../eng/build-repro.mjs";
import { buildWeb, expectedWebArchiveMembers, packageWeb, testWebPackage } from "../../eng/build-web.mjs";
import { TEST_GIT_EXECUTABLE } from "../r00/test-tools.mjs";
import {
  REPO_ROOT,
  compressDeterministicBrotli,
  createLocalWebRuntimeDescriptor,
  resolveLockedTools,
  runToolChecked,
  sha256Digest,
  withTempWorkDir,
} from "./fixtures-harness.mjs";

if (!process.env.TSFG_GIT) {
  process.env.TSFG_GIT = TEST_GIT_EXECUTABLE;
}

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
 * Re-packages an existing valid `wasm32-web` producer directory with a modified `.wasm.br` member
 * while keeping `artifact-manifest.json`, tar metadata, and `<archive>.checksums.json` internally
 * consistent, so verification specifically exercises the Brotli equivalence & canonicality gates.
 *
 * @param {string} srcPkgDir
 * @param {string} dstPkgDir
 * @param {string} archiveName
 * @param {string} targetMemberPath
 * @param {Buffer | Uint8Array} replacementBytes
 */
async function rewriteWebPackageMember(srcPkgDir, dstPkgDir, archiveName, targetMemberPath, replacementBytes) {
  await mkdir(dstPkgDir, { recursive: true });
  await cp(
    path.join(srcPkgDir, "producer-attestation.json"),
    path.join(dstPkgDir, "producer-attestation.json"),
  );

  const origArchiveBytes = await readFile(path.join(srcPkgDir, archiveName));
  const parsedEntries = parseTar(zstdDecompressSync(origArchiveBytes));
  const origManifestEntry = parsedEntries.find((e) => e.name === "artifact-manifest.json");
  assert.ok(origManifestEntry, "Source package must contain artifact-manifest.json");

  const manifestSuffix = origManifestEntry.bytes[origManifestEntry.bytes.length - 1] === 0x0a ? "\n" : "";
  const manifest = JSON.parse(origManifestEntry.bytes.toString("utf8"));
  const sourceDateEpoch = Number.parseInt(manifest.buildIdentity.source_date_epoch, 10);
  const replacementBuf = Buffer.from(replacementBytes);

  let updatedManifestMember = false;
  for (const member of manifest.members) {
    if (member.path === targetMemberPath) {
      member.sha256 = sha256Digest(replacementBuf);
      if ("byteSize" in member) {
        member.byteSize = String(replacementBuf.length);
      }
      updatedManifestMember = true;
    }
  }
  assert.equal(updatedManifestMember, true, `Manifest missing member ${targetMemberPath}`);

  const newManifestBytes = Buffer.from(`${canonicalize(manifest)}${manifestSuffix}`, "utf8");
  const newTarEntries = parsedEntries.map((entry) => {
    if (entry.name === targetMemberPath) {
      return { path: entry.name, mode: entry.mode, bytes: replacementBuf };
    }
    if (entry.name === "artifact-manifest.json") {
      return { path: entry.name, mode: entry.mode, bytes: newManifestBytes };
    }
    return { path: entry.name, mode: entry.mode, bytes: entry.bytes };
  });

  const newTar = createTar(newTarEntries, sourceDateEpoch);
  const newArchive = zstdCompressSync(newTar, {
    params: {
      [zlibConstants.ZSTD_c_checksumFlag]: 1,
      [zlibConstants.ZSTD_c_compressionLevel]: 19,
      [zlibConstants.ZSTD_c_contentSizeFlag]: 1,
      [zlibConstants.ZSTD_c_nbWorkers]: 0,
    },
  });

  await writeFile(path.join(dstPkgDir, archiveName), newArchive);
  await writeFile(
    path.join(dstPkgDir, `${archiveName}.checksums.json`),
    `${canonicalize({
      archive: { name: archiveName, sha256: sha256Digest(newArchive) },
      artifactManifest: {
        path: "artifact-manifest.json",
        sha256: sha256Digest(newManifestBytes),
      },
      schemaVersion: "1",
    })}\n`,
    "utf8",
  );
}

/**
 * Builds two independent producers (`workspaceA` and `workspaceB` at distinct absolute paths)
 * under `root` and returns all producer paths and results.
 *
 * @param {string} root
 * @param {"debug" | "release"} profile
 * @param {"auto" | "single" | "shared"} webThreading
 */
async function buildDualWorkspaceWebProducers(root, profile, webThreading) {
  const tools = resolveLockedTools();
  const runtime = await createLocalWebRuntimeDescriptor(tools);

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

  return {
    comparatorWorkspace,
    networkCanary,
    pkgOutA,
    pkgOutB,
    pkgResA,
    pkgResB,
    profile,
    runtime,
    webThreading,
  };
}

/**
 * Verifies byte-for-byte reproducibility of a built producer pair via `reproCheck` and
 * independent tar/zstd/Brotli inspection.
 */
async function assertDualWorkspaceReproMatches({
  comparatorWorkspace,
  networkCanary,
  pkgOutA,
  pkgOutB,
  pkgResA,
  pkgResB,
  profile,
  runtime,
  webThreading,
}) {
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
}

/** @type {Promise<{ root: string, pair: Awaited<ReturnType<typeof buildDualWorkspaceWebProducers>> }> | null} */
let sharedDebugSingleFixturePromise = null;

function getDebugSingleFixture() {
  if (!sharedDebugSingleFixturePromise) {
    sharedDebugSingleFixturePromise = (async () => {
      const root = await mkdtemp(path.join(tmpdir(), "tsfg-web-repro-debug-single-"));
      const pair = await buildDualWorkspaceWebProducers(root, "debug", "single");
      return { root, pair };
    })();
  }
  return sharedDebugSingleFixturePromise;
}

after(async () => {
  if (sharedDebugSingleFixturePromise) {
    const fixture = await sharedDebugSingleFixturePromise.catch(() => null);
    if (fixture?.root) {
      await rm(fixture.root, { recursive: true, force: true });
    }
  }
});

test("wasm-repro: release --web-threading auto is byte-for-byte identical across two independent workspaces", async () => {
  await withTempWorkDir("tsfg-web-repro-release-auto-", async (root) => {
    const pair = await buildDualWorkspaceWebProducers(root, "release", "auto");
    await assertDualWorkspaceReproMatches(pair);
  });
});

test("wasm-repro: debug --web-threading single is byte-for-byte identical and excludes shared payload", async () => {
  const { pair } = await getDebugSingleFixture();
  await assertDualWorkspaceReproMatches(pair);
});

test("wasm-repro: tampered or non-canonical .wasm.br is rejected by both testWebPackage and reproCheck", async () => {
  const { pair } = await getDebugSingleFixture();
  const { comparatorWorkspace, networkCanary, pkgOutA, pkgOutB, pkgResA, profile, runtime } = pair;

  await withTempWorkDir("tsfg-web-repro-tamper-br-", async (root) => {
    const archiveBytes = await readFile(path.join(pkgOutA, pkgResA.archive));
    const entries = new Map(parseTar(zstdDecompressSync(archiveBytes)).map((e) => [e.name, e.bytes]));
    const singleWasm = entries.get("bin/tsfg-runtime.single.wasm");
    const canonicalBr = entries.get("bin/tsfg-runtime.single.wasm.br");
    assert.ok(singleWasm && canonicalBr);

    // Tamper 1: Non-canonical Brotli (quality 1 instead of canonical debug quality 4).
    // Losslessly decompresses back to singleWasm, yet differs from canonical Q4 bytes!
    const wrongQualityBr = brotliCompressSync(singleWasm, {
      params: {
        [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_GENERIC,
        [zlibConstants.BROTLI_PARAM_LGWIN]: 22,
        [zlibConstants.BROTLI_PARAM_LGBLOCK]: 0,
        [zlibConstants.BROTLI_PARAM_QUALITY]: 1,
        [zlibConstants.BROTLI_PARAM_SIZE_HINT]: singleWasm.length,
      },
    });
    assert.equal(brotliDecompressSync(wrongQualityBr).equals(singleWasm), true);
    assert.equal(wrongQualityBr.equals(canonicalBr), false, "Q1 Brotli bytes must differ from canonical Q4 bytes");

    const wrongQualityPkgA = path.join(root, "tamper-wrong-q-a");
    const wrongQualityPkgB = path.join(root, "tamper-wrong-q-b");
    await rewriteWebPackageMember(pkgOutA, wrongQualityPkgA, pkgResA.archive, "bin/tsfg-runtime.single.wasm.br", wrongQualityBr);
    await rewriteWebPackageMember(pkgOutB, wrongQualityPkgB, pkgResA.archive, "bin/tsfg-runtime.single.wasm.br", wrongQualityBr);

    await assert.rejects(
      () => testWebPackage(
        new Map([
          ["--target", "wasm32-web"],
          ["--profile", profile],
          ["--package", wrongQualityPkgA],
          ["--web-fixture", "minigame"],
        ]),
        runtime,
        { development: false, dirty: false, publishable: true, root: comparatorWorkspace },
        networkCanary,
      ),
      (err) => err instanceof TestFailureError,
      "testWebPackage must reject non-canonical wrong-quality .wasm.br with TestFailureError",
    );

    await assert.rejects(
      () => reproCheck(
        new Map([
          ["--target", "wasm32-web"],
          ["--profile", profile],
          ["--producer-a", wrongQualityPkgA],
          ["--producer-b", wrongQualityPkgB],
        ]),
        runtime,
        { development: false, dirty: false, publishable: true, root: comparatorWorkspace },
        networkCanary,
      ),
      (err) => err instanceof ReproducibilityMismatchError,
      "reproCheck must reject non-canonical wrong-quality .wasm.br even when both producers match",
    );

    // Tamper 2: Bit-flipped / corrupted .wasm.br stream.
    const bitFlippedBr = Buffer.from(canonicalBr);
    bitFlippedBr[Math.floor(bitFlippedBr.length / 2)] ^= 0xff;

    const flippedPkgA = path.join(root, "tamper-flipped-a");
    const flippedPkgB = path.join(root, "tamper-flipped-b");
    await rewriteWebPackageMember(pkgOutA, flippedPkgA, pkgResA.archive, "bin/tsfg-runtime.single.wasm.br", bitFlippedBr);
    await rewriteWebPackageMember(pkgOutB, flippedPkgB, pkgResA.archive, "bin/tsfg-runtime.single.wasm.br", bitFlippedBr);

    await assert.rejects(
      () => testWebPackage(
        new Map([
          ["--target", "wasm32-web"],
          ["--profile", profile],
          ["--package", flippedPkgA],
          ["--web-fixture", "minigame"],
        ]),
        runtime,
        { development: false, dirty: false, publishable: true, root: comparatorWorkspace },
        networkCanary,
      ),
      (err) => err instanceof TestFailureError,
      "testWebPackage must reject bit-flipped corrupt .wasm.br cleanly with TestFailureError (not uncaught zlib crash)",
    );

    await assert.rejects(
      () => reproCheck(
        new Map([
          ["--target", "wasm32-web"],
          ["--profile", profile],
          ["--producer-a", flippedPkgA],
          ["--producer-b", flippedPkgB],
        ]),
        runtime,
        { development: false, dirty: false, publishable: true, root: comparatorWorkspace },
        networkCanary,
      ),
      (err) => err instanceof ReproducibilityMismatchError,
      "reproCheck must reject bit-flipped corrupt .wasm.br with ReproducibilityMismatchError",
    );
  });
});
