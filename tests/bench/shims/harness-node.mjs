// SPDX-License-Identifier: MIT
// High-precision benchmark runner for Node.js (V8 JIT, V8 --jitless) and Bun (JSC JIT).
// Usage: node [flags] harness-node.mjs <bench-module.mjs> --warmup <W> --iters <N> --inner <K> [--min-ms <M>]

import { readFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

let blackholeSink = 0;

function readPeakRssKb() {
  try {
    const status = readFileSync("/proc/self/status", "utf8");
    const m = /^VmHWM:\s+(\d+)\s+kB/m.exec(status);
    if (m) return Number(m[1]);
  } catch {
    // Non-Linux fallback
  }
  return Math.round(process.memoryUsage().rss / 1024);
}

function nowNs() {
  return process.hrtime.bigint();
}

function parseCli(argv) {
  let modulePath = "";
  let warmup = 3;
  let iters = 15;
  let inner = 1;
  let minMs = 0;
  let maxSampleMs = 0;

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--warmup" && i + 1 < argv.length) {
      warmup = Number.parseInt(argv[++i], 10);
    } else if (a === "--iters" && i + 1 < argv.length) {
      iters = Number.parseInt(argv[++i], 10);
    } else if (a === "--inner" && i + 1 < argv.length) {
      inner = Number.parseInt(argv[++i], 10);
    } else if (a === "--min-ms" && i + 1 < argv.length) {
      minMs = Number.parseFloat(argv[++i]);
    } else if (a === "--max-sample-ms" && i + 1 < argv.length) {
      maxSampleMs = Number.parseFloat(argv[++i]);
    } else if (!a.startsWith("--") && !modulePath) {
      modulePath = a;
    }
  }
  if (!modulePath) {
    process.stderr.write("harness-node: missing benchmark module path\n");
    process.exit(2);
  }
  return {
    modulePath: path.resolve(modulePath),
    warmup: Number.isFinite(warmup) && warmup >= 0 ? warmup : 3,
    iters: Number.isFinite(iters) && iters >= 1 ? iters : 15,
    inner: Number.isFinite(inner) && inner >= 1 ? (inner | 0) : 1,
    minMs: Number.isFinite(minMs) && minMs > 0 ? minMs : 0,
    maxSampleMs: Number.isFinite(maxSampleMs) && maxSampleMs > 0 ? maxSampleMs : 0,
  };
}

const opts = parseCli(process.argv.slice(2));

const loadT0 = nowNs();
const mod = await import(pathToFileURL(opts.modulePath).href);
const loadT1 = nowNs();
const moduleLoadNs = Number(loadT1 - loadT0);

const entry = typeof mod.main === "function" ? mod.main : mod.default;
if (typeof entry !== "function") {
  process.stderr.write(`harness-node: module '${opts.modulePath}' does not export function main(inner)\n`);
  process.exit(2);
}

// Cold first iteration
const coldT0 = nowNs();
const expectedChecksum = entry(opts.inner) | 0;
const coldT1 = nowNs();
blackholeSink ^= expectedChecksum;
const firstIterNs = Number(coldT1 - coldT0);
const firstIterMs = firstIterNs / 1e6;

// Adaptive budget for multi-second workloads
let effWarmup = opts.warmup;
let effIters = opts.iters;
let reuseCold = false;
if (opts.maxSampleMs > 0 && firstIterMs * (opts.warmup + opts.iters) > opts.maxSampleMs) {
  if (firstIterMs >= opts.maxSampleMs) {
    reuseCold = true;
    effWarmup = 0;
    effIters = 1;
  } else {
    effWarmup = firstIterMs >= 2000 ? Math.min(opts.warmup, 1) : opts.warmup;
    effIters = Math.max(1, Math.min(opts.iters, Math.floor(opts.maxSampleMs / firstIterMs)));
  }
}

let samplesNs;
let batch = 1;
if (reuseCold) {
  samplesNs = [Number(firstIterNs.toFixed(2))];
} else {
  let estIterNs = firstIterNs;
  for (let w = 0; w < effWarmup; w++) {
    const wt0 = nowNs();
    const c = entry(opts.inner) | 0;
    const wt1 = nowNs();
    blackholeSink ^= c;
    if (c !== expectedChecksum) {
      process.stderr.write(`CHECKSUM_MISMATCH during warmup: expected=${expectedChecksum} got=${c}\n`);
      process.exit(3);
    }
    estIterNs = Number(wt1 - wt0);
  }

  if (opts.minMs > 0) {
    const targetNs = opts.minMs * 1e6;
    const safeIter = Math.max(estIterNs, 50);
    if (safeIter * effIters < targetNs) {
      batch = Math.min(200000, Math.max(1, Math.ceil(targetNs / (safeIter * effIters))));
    }
  }

  samplesNs = new Array(effIters);
  for (let i = 0; i < effIters; i++) {
    const t0 = nowNs();
    for (let b = 0; b < batch; b++) {
      const c = entry(opts.inner) | 0;
      blackholeSink ^= c;
      if (c !== expectedChecksum) {
        process.stderr.write(`CHECKSUM_MISMATCH during iter ${i}: expected=${expectedChecksum} got=${c}\n`);
        process.exit(3);
      }
    }
    const t1 = nowNs();
    samplesNs[i] = Number((Number(t1 - t0) / batch).toFixed(2));
  }
}

const peakRssKb = readPeakRssKb();
const payload = {
  status: "ok",
  checksum: expectedChecksum,
  moduleLoadNs,
  firstIterNs,
  batch,
  samplesNs,
  peakRssKb,
  sink: blackholeSink & 0,
};
process.stdout.write(`${JSON.stringify(payload)}\n`);
