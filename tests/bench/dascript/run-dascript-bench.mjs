// SPDX-License-Identifier: MIT
// Cross-language benchmark runner for daScript v0.6.5 (`daslang.exe`).
// Default engine mode is pure SimNode interpreter (`dascript-interp`), with `-no-module-cache`
// to avoid writing `.cache/` artifacts into the repository.

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { probeEnvironment, WORKSPACE_ROOT } from "../env-probe.mjs";
import { unpinCurrentProcess, wrapPinnedCommand } from "../shims/pin-cpu.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_DASLANG = path.join(
  WORKSPACE_ROOT,
  ".scratch",
  "bench-tools",
  "dascript-src",
  "bin",
  process.platform === "win32" ? "daslang.exe" : "daslang",
);

export const DASCRIPT_BENCHMARKS = [
  // HPC-9
  { id: "awfy-sieve", group: "hpc9", inner: 10, expectedChecksum: 6690 },
  { id: "game-packet-codec", group: "hpc9", inner: 100, expectedChecksum: 1033396843 },
  { id: "game-aabb-raycast", group: "hpc9", inner: 4, expectedChecksum: -2001084677 },
  { id: "clbg-fannkuch-redux", group: "hpc9", inner: 9, expectedChecksum: 8629030 },
  { id: "clbg-spectral-norm", group: "hpc9", inner: 150, expectedChecksum: 127422287 },
  { id: "awfy-nbody", group: "hpc9", inner: 250000, expectedChecksum: -169085989 },
  { id: "awfy-mandelbrot", group: "hpc9", inner: 500, expectedChecksum: 191 },
  { id: "awfy-bounce", group: "hpc9", inner: 10, expectedChecksum: 13310 },
  { id: "game-ecs-boids", group: "hpc9", inner: 5, expectedChecksum: -1705226659 },
  // +2 HPC-11 & P4 spatial-grid-100k
  {
    id: "vec3d-trs-skinning",
    group: "hpc11",
    inner: 64,
    expectedChecksum: -73418614,
    referenceChecksum: 1023377803,
    checksumNote: "daScript native dag_vecMath v_mat44_mul/v_madd FMA causes 1-LSB drift vs strict scalar non-FMA 1023377803 (steps 1,2,8,16 match bit-for-bit; step 32 differs by 1 LSB)",
  },
  { id: "ecs-100k-soa", group: "hpc11", inner: 60, expectedChecksum: -1063894641 },
  { id: "spatial-grid-100k", group: "specialty", inner: 1000, expectedChecksum: 661683 },
  // OOP / recursion / string / grid / ABI
  { id: "awfy-queens", group: "oop", inner: 10, expectedChecksum: 10 },
  { id: "awfy-permute", group: "oop", inner: 10, expectedChecksum: 86600 },
  { id: "awfy-towers", group: "oop", inner: 10, expectedChecksum: 81910 },
  { id: "awfy-list", group: "oop", inner: 10, expectedChecksum: 100 },
  { id: "awfy-storage", group: "oop", inner: 1, expectedChecksum: 5461 },
  { id: "clbg-binary-trees", group: "oop", inner: 6, expectedChecksum: 4398 },
  { id: "game-grid-astar", group: "oop", inner: 16, expectedChecksum: 1952325420 },
  { id: "awfy-deltablue", group: "oop", inner: 100, expectedChecksum: 227449 },
  { id: "awfy-richards", group: "oop", inner: 1, expectedChecksum: 729923 },
  { id: "awfy-json", group: "oop", inner: 1, expectedChecksum: 2022701561 },
  { id: "game-host-c-abi", group: "oop", inner: 1, expectedChecksum: -357437796 },
  // Remaining 3 workloads (AWFY macro + snapshot-cow-100k specialty)
  { id: "awfy-cd", group: "oop", inner: 2, expectedChecksum: 42 },
  { id: "awfy-havlak", group: "oop", inner: 1, expectedChecksum: 16055213 },
  { id: "snapshot-cow-100k", group: "specialty", inner: 600, expectedChecksum: -3702784 },
];

function parseCli(argv) {
  const opts = {
    daslang: process.env.DASLANG_BIN || DEFAULT_DASLANG,
    only: "",
    mode: "interp",
    repeats: 3,
    warmup: 1,
    iters: 1,
    pinCpu: "",
    outJson: "",
    smoke: false,
    timeoutMs: 120000,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--daslang" && i + 1 < argv.length) opts.daslang = path.resolve(argv[++i]);
    else if (a === "--only" && i + 1 < argv.length) opts.only = argv[++i];
    else if (a === "--mode" && i + 1 < argv.length) opts.mode = argv[++i];
    else if (a === "--repeats" && i + 1 < argv.length) opts.repeats = Number.parseInt(argv[++i], 10);
    else if (a === "--warmup" && i + 1 < argv.length) opts.warmup = Number.parseInt(argv[++i], 10);
    else if (a === "--iters" && i + 1 < argv.length) opts.iters = Number.parseInt(argv[++i], 10);
    else if (a === "--pin-cpu" && i + 1 < argv.length) opts.pinCpu = argv[++i];
    else if (a === "--out-json" && i + 1 < argv.length) opts.outJson = path.resolve(argv[++i]);
    else if (a === "--timeout-ms" && i + 1 < argv.length) opts.timeoutMs = Number.parseInt(argv[++i], 10);
    else if (a === "--smoke") {
      opts.smoke = true;
      opts.repeats = 1;
      opts.warmup = 0;
      opts.iters = 1;
    } else if (a === "--help" || a === "-h") {
      process.stdout.write(
        "Usage: node tests/bench/dascript/run-dascript-bench.mjs [--smoke] [--only id1,id2]\n" +
          "  [--mode interp] [--repeats M] [--warmup W] [--iters N] [--pin-cpu core]\n" +
          "  [--daslang path] [--out-json path] [--timeout-ms MS]\n",
      );
      process.exit(0);
    }
  }
  return opts;
}

function median(values) {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function parseLastJsonLine(stdout) {
  const lines = (stdout ?? "").split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (line.startsWith("{") && line.endsWith("}")) {
      try {
        return JSON.parse(line);
      } catch {
        // continue
      }
    }
  }
  return null;
}

function main() {
  const opts = parseCli(process.argv.slice(2));
  if (!existsSync(opts.daslang)) {
    process.stderr.write(`Error: daslang binary not found at ${opts.daslang}\n`);
    process.exit(1);
  }
  if (opts.mode !== "interp") {
    process.stderr.write(`Error: unsupported --mode ${opts.mode} (this build targets pure SimNode interpreter 'interp'; LLVM JIT/AOT disabled)\n`);
    process.exit(1);
  }

  const envInfo = probeEnvironment({ onlyTargets: ["cpp-o2-v2"] });
  if (process.platform === "win32") {
    unpinCurrentProcess(envInfo);
  }

  const verRes = spawnSync(opts.daslang, ["--version"], { encoding: "utf8", timeout: 10000 });
  const versionLine = `${verRes.stdout ?? ""}\n${verRes.stderr ?? ""}`.split(/\r?\n/).map((s) => s.trim()).find(Boolean) || "unknown";

  const filterSet = opts.only
    ? new Set(opts.only.split(",").map((s) => s.trim()).filter(Boolean))
    : null;
  const selected = DASCRIPT_BENCHMARKS.filter((b) => !filterSet || filterSet.has(b.id));
  if (selected.length === 0) {
    process.stderr.write(`Error: no benchmarks matched --only ${opts.only}\n`);
    process.exit(1);
  }

  const results = [];
  let mismatchCount = 0;

  for (const bench of selected) {
    const scriptPath = path.join(THIS_DIR, `${bench.id}.das`);
    if (!existsSync(scriptPath)) {
      results.push({ id: bench.id, status: "missing", scriptPath });
      mismatchCount += 1;
      continue;
    }

    const baseArgs = [
      "-no-module-cache",
      scriptPath,
      "--",
      String(bench.inner),
      String(opts.warmup),
      String(opts.iters),
    ];
    const samplesMs = [];
    const extraMetricSamples = new Map();
    let checksum = null;
    let failed = null;

    for (let r = 0; r < opts.repeats; r++) {
      const wrapped = wrapPinnedCommand(opts.daslang, baseArgs, opts.smoke ? "" : opts.pinCpu, envInfo);
      const res = spawnSync(wrapped.cmd, wrapped.args, {
        encoding: "utf8",
        timeout: opts.timeoutMs,
      });
      if (res.error || res.status !== 0) {
        failed = (res.stderr || res.stdout || res.error?.message || `exit ${res.status}`).trim();
        break;
      }
      const parsed = parseLastJsonLine(res.stdout);
      if (!parsed || typeof parsed.checksum !== "number") {
        failed = `invalid JSON output: ${(res.stdout || "").trim()}`;
        break;
      }
      checksum = parsed.checksum;
      const perIterMs = parsed.elapsedMs / Math.max(1, opts.iters);
      samplesMs.push(perIterMs);
      for (const k of ["fullCopyTotalMs", "fullCopyUsPerFrame", "cow4096PageTotalMs", "cow4096PageUsPerFrame"]) {
        if (typeof parsed[k] === "number") {
          if (!extraMetricSamples.has(k)) extraMetricSamples.set(k, []);
          extraMetricSamples.get(k).push(parsed[k]);
        }
      }
    }

    if (failed) {
      results.push({ id: bench.id, group: bench.group, inner: bench.inner, status: "error", error: failed });
      mismatchCount += 1;
      process.stdout.write(`[FAIL] ${bench.id}: ${failed}\n`);
      continue;
    }

    const checksumOk = checksum === bench.expectedChecksum;
    if (!checksumOk) mismatchCount += 1;

    const entry = {
      id: bench.id,
      engine: "dascript-interp",
      group: bench.group,
      inner: bench.inner,
      iters: opts.iters,
      warmup: opts.warmup,
      repeats: opts.repeats,
      medianMs: Number(median(samplesMs).toFixed(4)),
      samplesMs: samplesMs.map((v) => Number(v.toFixed(4))),
      checksum,
      expectedChecksum: bench.expectedChecksum,
      checksumOk,
      ...(bench.referenceChecksum !== undefined ? { referenceChecksum: bench.referenceChecksum } : {}),
      ...(bench.checksumNote ? { checksumNote: bench.checksumNote } : {}),
    };
    for (const [k, vals] of extraMetricSamples.entries()) {
      entry[k] = Number(median(vals).toFixed(4));
    }
    results.push(entry);
    const mark = checksumOk ? "OK  " : "CHK!";
    process.stdout.write(
      `[${mark}] ${bench.id.padEnd(20)} inner=${String(bench.inner).padEnd(6)} chk=${String(checksum).padEnd(12)} medianMs=${entry.medianMs.toFixed(3)}\n`,
    );
  }

  const report = {
    schemaVersion: "1",
    generatedAt: new Date().toISOString(),
    engine: "dascript-interp",
    runtimeNotes: "Pure SimNode interpreter (default daScript v0.6.5 execution mode; built with -DDAS_LLVM_DISABLED=ON, -DDAS_TOOLS_DISABLED=OFF, Release AVX2).",
    daslangBin: opts.daslang,
    daslangVersion: versionLine,
    mode: opts.mode,
    pinnedCpu: opts.smoke ? null : (opts.pinCpu || null),
    smoke: opts.smoke,
    host: envInfo.host,
    total: results.length,
    ok: mismatchCount === 0,
    mismatchCount,
    results,
  };

  if (opts.outJson) {
    mkdirSync(path.dirname(opts.outJson), { recursive: true });
    writeFileSync(opts.outJson, `${JSON.stringify(report, null, 2)}\n`, "utf8");
  }

  if (mismatchCount > 0) {
    process.stderr.write(`Completed with ${mismatchCount} failure(s)/checksum mismatch(es).\n`);
    process.exit(3);
  }
}

main();
