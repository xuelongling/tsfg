// SPDX-License-Identifier: MIT

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { expandTargetSelection, probeEnvironment, TARGET_CATALOG, TARGET_GROUPS } from "./env-probe.mjs";
import { mergeBenchmarkReports, withCpuLock } from "./run-cross-bench.mjs";
import { ensureWin32PinLauncher, wrapPinnedCommand } from "./shims/pin-cpu.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const RUN_SCRIPT = path.join(THIS_DIR, "run-cross-bench.mjs");
const PIN_MODULE_URL = new URL("./shims/pin-cpu.mjs", import.meta.url).href;

test("expandTargetSelection expands groups, exclusions, deduplicates, and preserves catalog order", () => {
  assert.deepEqual(expandTargetSelection("vm"), TARGET_GROUPS.vm);
  assert.deepEqual(expandTargetSelection("vm-core"), ["tsfg-vm-norm", "tsfg-vm-fast", "tsfg-vm-stencil"]);
  assert.deepEqual(expandTargetSelection("aot"), TARGET_GROUPS.aot);
  assert.deepEqual(expandTargetSelection("ext"), TARGET_GROUPS.ext);
  assert.deepEqual(
    expandTargetSelection("non-vm"),
    TARGET_CATALOG.map((t) => t.id).filter((id) => !TARGET_GROUPS.vm.includes(id)),
  );
  assert.deepEqual(
    expandTargetSelection("non-aot"),
    TARGET_CATALOG.map((t) => t.id).filter((id) => !TARGET_GROUPS.aot.includes(id)),
  );
  assert.deepEqual(expandTargetSelection("vm,-tsfg-vm-pgo,tsfg-vm-norm"), [
    "tsfg-vm-norm",
    "tsfg-vm-unfused",
    "tsfg-vm-nofuel",
    "tsfg-vm-fast",
    "tsfg-vm-stencil",
  ]);
  const minusOnly = expandTargetSelection("-vm,-aot");
  assert.deepEqual(minusOnly, TARGET_GROUPS.ext);
  const mixed = expandTargetSelection("cpp-o2-v2,tsfg-vm-norm,custom-foo,tsfg-vm-fast");
  assert.deepEqual(mixed, ["tsfg-vm-norm", "tsfg-vm-fast", "cpp-o2-v2", "custom-foo"]);
  assert.deepEqual(expandTargetSelection(""), TARGET_CATALOG.map((t) => t.id));
});

test("CPU affinity launcher pins children, preserves stdio/args/exit codes, and unpins parent", { skip: process.platform !== "win32" }, () => {
  const envInfo = probeEnvironment({ onlyTargets: ["tsfg-vm-norm"] });
  const launcher = envInfo.tools.winPinLauncher || ensureWin32PinLauncher(envInfo.tools);
  assert.ok(launcher && existsSync(launcher), "pin-cpu-win32.exe must compile and exist on Windows");

  const qRes = spawnSync(launcher, ["--cpu", "0", "--", launcher, "--query-current"], { encoding: "utf8" });
  assert.equal(qRes.status, 0, qRes.stderr);
  const qJson = JSON.parse(qRes.stdout.trim());
  assert.equal(qJson.status, "ok");
  assert.equal(qJson.processMask, "0x1");
  assert.equal(qJson.currentCpu, 0);

  const wrapped = wrapPinnedCommand(
    process.execPath,
    [
      "-e",
      "const fs = require('node:fs'); const data = fs.readFileSync(0, 'utf8'); console.log(JSON.stringify({ data, args: process.argv.slice(1) })); process.exit(42);",
      "hello world",
      "--flag",
      "value with spaces",
    ],
    "0",
    { tools: { winPinLauncher: launcher }, capabilities: {} },
  );
  const pRes = spawnSync(wrapped.cmd, wrapped.args, { encoding: "utf8", input: "pipe-payload-123" });
  assert.equal(pRes.status, 42, pRes.stderr);
  const pJson = JSON.parse(pRes.stdout.trim());
  assert.equal(pJson.data, "pipe-payload-123");
  assert.deepEqual(pJson.args, ["hello world", "--flag", "value with spaces"]);

  const unpinScript = `
    import { spawnSync } from "node:child_process";
    import { unpinCurrentProcess } from ${JSON.stringify(PIN_MODULE_URL)};
    const launcher = process.argv[1];
    const before = JSON.parse(spawnSync(launcher, ["--query-current"], { encoding: "utf8" }).stdout.trim());
    const unpin = unpinCurrentProcess({ tools: { winPinLauncher: launcher } });
    const after = JSON.parse(spawnSync(launcher, ["--query-current"], { encoding: "utf8" }).stdout.trim());
    console.log(JSON.stringify({ before, unpin, after }));
  `;
  const uRes = spawnSync(launcher, ["--cpu", "0", "--", process.execPath, "--input-type=module", "-e", unpinScript, launcher], {
    encoding: "utf8",
  });
  assert.equal(uRes.status, 0, uRes.stderr);
  const uJson = JSON.parse(uRes.stdout.trim());
  assert.equal(uJson.before.processMask, "0x1");
  assert.equal(uJson.after.processMask, uJson.before.systemMask);
  if (os.cpus().length > 1) {
    assert.equal(uJson.unpin.restored, true);
    assert.notEqual(uJson.after.processMask, "0x1");
  }
});

function makeSyntheticReport(activeTargets, benchSpecs) {
  const envTargets = {};
  for (const tid of activeTargets) {
    envTargets[tid] = { available: true, version: `${tid}-test` };
  }
  return {
    schemaVersion: "1",
    generatedAt: "2026-12-28T00:00:00.000Z",
    allChecksumsMatch: true,
    anyFailure: false,
    anyTimeout: false,
    config: { suite: "awfy", filter: "", activeTargets, repeats: 3, warmup: 2, iters: 9, minMs: 120, maxSampleMs: 2500 },
    environment: {
      host: {
        cpuModel: "Test CPU",
        logicalCores: 16,
        cpuFlags: ["avx2"],
        scalingGovernor: "unavailable",
        platform: process.platform,
        arch: process.arch,
        kernel: "test",
        glibc: "unknown",
      },
      capabilities: {},
      targets: envTargets,
    },
    benchmarks: benchSpecs,
  };
}

function makeTargetResult(checksum, medianMs) {
  return {
    status: "ok",
    checksum,
    repeats: 3,
    compileLoadMs: 1.0,
    firstIterMs: medianMs,
    coldTotalMs: medianMs + 1.0,
    count: 3,
    medianMs,
    p95Ms: medianMs,
    meanMs: medianMs,
    minMs: medianMs,
    maxMs: medianMs,
    stddevMs: 0,
    ci95Ms: 0,
    covPct: 0,
    peakRssKb: 0,
    gcAllocs: 0,
    gcCollections: 0,
    instructions: 1000,
    fuelConsumed: 1000,
    mopsPerSec: 10.0,
    fusedOps: 0,
    predecodeBytes: 0,
  };
}

test("deep target-column --merge combines disjoint columns and fails closed on CHECKSUM_MISMATCH", () => {
  const tmpDir = mkdtempSync(path.join(os.tmpdir(), "tsfg-bench-merge-"));
  try {
    const vmReport = makeSyntheticReport(["tsfg-vm-norm", "tsfg-vm-fast"], [
      {
        id: "awfy-sieve",
        suite: "awfy",
        category: "awfy-micro",
        inner: 1,
        fuel: 50000000,
        isVariant: false,
        canonicalChecksum: 669,
        checksumStatus: "OK",
        mismatchedTargets: [],
        results: {
          "tsfg-vm-norm": makeTargetResult(669, 4.0),
          "tsfg-vm-fast": makeTargetResult(669, 3.0),
        },
      },
      {
        id: "awfy-list",
        suite: "awfy",
        category: "awfy-micro",
        inner: 1,
        fuel: 50000000,
        isVariant: false,
        canonicalChecksum: 10,
        checksumStatus: "OK",
        mismatchedTargets: [],
        results: {
          "tsfg-vm-norm": makeTargetResult(10, 2.0),
          "tsfg-vm-fast": makeTargetResult(10, 1.5),
        },
      },
    ]);
    const extReport = makeSyntheticReport(["quickjs", "cpp-o2-v2"], [
      {
        id: "awfy-sieve",
        suite: "awfy",
        category: "awfy-micro",
        inner: 1,
        fuel: 50000000,
        isVariant: false,
        canonicalChecksum: 669,
        checksumStatus: "OK",
        mismatchedTargets: [],
        results: {
          quickjs: makeTargetResult(669, 8.0),
          "cpp-o2-v2": makeTargetResult(669, 0.5),
        },
      },
      {
        id: "awfy-list",
        suite: "awfy",
        category: "awfy-micro",
        inner: 1,
        fuel: 50000000,
        isVariant: false,
        canonicalChecksum: 10,
        checksumStatus: "OK",
        mismatchedTargets: [],
        results: {
          quickjs: makeTargetResult(10, 6.0),
          "cpp-o2-v2": makeTargetResult(10, 0.25),
        },
      },
    ]);

    const vmPath = path.join(tmpDir, "vm.json");
    const extPath = path.join(tmpDir, "ext.json");
    const mergedDir = path.join(tmpDir, "merged");
    writeFileSync(vmPath, JSON.stringify(vmReport), "utf8");
    writeFileSync(extPath, JSON.stringify(extReport), "utf8");

    const okRes = spawnSync(process.execPath, [RUN_SCRIPT, "--merge", `${vmPath},${extPath}`, "--out-dir", mergedDir], {
      encoding: "utf8",
    });
    assert.equal(okRes.status, 0, okRes.stderr);

    const merged = JSON.parse(readFileSync(path.join(mergedDir, "baseline-report.json"), "utf8"));
    assert.equal(merged.allChecksumsMatch, true);
    assert.deepEqual(merged.config.activeTargets, ["tsfg-vm-norm", "tsfg-vm-fast", "quickjs", "cpp-o2-v2"]);
    assert.equal(merged.benchmarks.length, 2);
    assert.equal(merged.benchmarks[0].results.quickjs.medianMs, 8.0);
    assert.equal(merged.benchmarks[0].results["tsfg-vm-norm"].medianMs, 4.0);

    const t1 = readFileSync(path.join(mergedDir, "table-1-vm-baseline.md"), "utf8");
    const t2 = readFileSync(path.join(mergedDir, "table-2-aot-baseline.md"), "utf8");
    assert.match(t1, /`awfy-sieve`.*0\.50x.*8\.00x/);
    assert.match(t2, /`awfy-sieve`.*0\.500/);

    const directMerge = mergeBenchmarkReports([extReport, vmReport], { restrictToBenchmarkIds: ["awfy-list"] });
    assert.equal(directMerge.benchmarks.length, 1);
    assert.equal(directMerge.benchmarks[0].id, "awfy-list");

    const badExt = structuredClone(extReport);
    badExt.benchmarks[0].results["cpp-o2-v2"].checksum = 99999;
    const badPath = path.join(tmpDir, "bad-ext.json");
    writeFileSync(badPath, JSON.stringify(badExt), "utf8");

    const badRes = spawnSync(process.execPath, [RUN_SCRIPT, "--merge", `${vmPath},${badPath}`, "--out-dir", path.join(tmpDir, "bad")], {
      encoding: "utf8",
    });
    assert.equal(badRes.status, 3, badRes.stderr);
    assert.match(badRes.stderr, /CHECKSUM_MISMATCH/);
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("withCpuLock recovers stale dead-PID locks and serializes live holders", async () => {
  const tmpDir = mkdtempSync(path.join(os.tmpdir(), "tsfg-bench-lock-"));
  const lockPath = path.join(tmpDir, "cpu0.lock");
  try {
    const deadChild = spawnSync(process.execPath, ["-e", "process.exit(0)"]);
    assert.equal(deadChild.status, 0);
    assert.ok(deadChild.pid > 0);
    writeFileSync(lockPath, JSON.stringify({ pid: deadChild.pid, startedAt: "2026-01-01T00:00:00.000Z" }), "utf8");

    let staleRan = false;
    await withCpuLock(lockPath, 5000, { test: "stale" }, async () => {
      staleRan = true;
      const cur = JSON.parse(readFileSync(lockPath, "utf8"));
      assert.equal(cur.pid, process.pid);
    });
    assert.equal(staleRan, true);
    assert.equal(existsSync(lockPath), false);

    const runScriptUrl = new URL("./run-cross-bench.mjs", import.meta.url).href;
    const holderCode = `
      import { withCpuLock } from ${JSON.stringify(runScriptUrl)};
      await withCpuLock(process.argv[1], 5000, { test: "holder" }, async () => {
        console.log("HELD");
        await new Promise((r) => setTimeout(r, 600));
      });
    `;
    const holder = spawn(process.execPath, ["--input-type=module", "-e", holderCode, lockPath], {
      stdio: ["ignore", "pipe", "pipe"],
    });
    await new Promise((resolve, reject) => {
      let buf = "";
      holder.stdout.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        if (buf.includes("HELD")) resolve();
      });
      holder.once("error", reject);
      holder.once("exit", (code) => {
        if (!buf.includes("HELD")) reject(new Error(`holder exited early (${code})`));
      });
    });

    const t0 = Date.now();
    await withCpuLock(lockPath, 5000, { test: "waiter" }, async () => {
      assert.equal(JSON.parse(readFileSync(lockPath, "utf8")).pid, process.pid);
    });
    const waitedMs = Date.now() - t0;
    const holderExit = await new Promise((resolve) => holder.once("exit", resolve));
    assert.equal(holderExit, 0);
    assert.ok(waitedMs >= 350, `expected lock serialization delay >= 350ms, got ${waitedMs}ms`);
    assert.equal(existsSync(lockPath), false);
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
});
