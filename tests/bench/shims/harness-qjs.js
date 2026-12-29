// SPDX-License-Identifier: MIT
// High-precision benchmark runner for QuickJS (`qjs --std -m`).
// Usage: qjs --std -m harness-qjs.js <bench-module.mjs> --warmup <W> --iters <N> --inner <K> [--min-ms <M>]

import * as std from "std";
import * as os from "os";

let blackholeSink = 0;

function nowNs() {
  return os.now() * 1e6;
}

function readPeakRssKb() {
  try {
    const f = std.open("/proc/self/status", "r");
    if (!f) return 0;
    let line;
    let rss = 0;
    while ((line = f.getline()) !== null) {
      if (line.indexOf("VmHWM:") === 0) {
        const parts = line.trim().split(/\s+/);
        if (parts.length >= 2) rss = Number.parseInt(parts[1], 10) || 0;
        break;
      }
    }
    f.close();
    return rss;
  } catch {
    return 0;
  }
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
    } else if (a.indexOf("--") !== 0 && !modulePath) {
      modulePath = a;
    }
  }
  if (!modulePath) {
    std.err.puts("harness-qjs: missing benchmark module path\n");
    std.exit(2);
  }
  return {
    modulePath,
    warmup: Number.isFinite(warmup) && warmup >= 0 ? warmup : 3,
    iters: Number.isFinite(iters) && iters >= 1 ? iters : 15,
    inner: Number.isFinite(inner) && inner >= 1 ? (inner | 0) : 1,
    minMs: Number.isFinite(minMs) && minMs > 0 ? minMs : 0,
    maxSampleMs: Number.isFinite(maxSampleMs) && maxSampleMs > 0 ? maxSampleMs : 0,
  };
}

const opts = parseCli(scriptArgs.slice(1));
const loadT0 = nowNs();

import(opts.modulePath.replace(/\\/g, "/")).then((mod) => {
  const loadT1 = nowNs();
  const moduleLoadNs = Math.max(0, Math.round(loadT1 - loadT0));
  const entry = typeof mod.main === "function" ? mod.main : mod.default;
  if (typeof entry !== "function") {
    std.err.puts(`harness-qjs: module '${opts.modulePath}' does not export function main(inner)\n`);
    std.exit(2);
  }

  // Cold first iteration
  const coldT0 = nowNs();
  const expectedChecksum = entry(opts.inner) | 0;
  const coldT1 = nowNs();
  blackholeSink ^= expectedChecksum;
  const firstIterNs = Math.max(0, Number((coldT1 - coldT0).toFixed(2)));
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
    samplesNs = [firstIterNs];
  } else {
    let estIterNs = firstIterNs;
    for (let w = 0; w < effWarmup; w++) {
      const wt0 = nowNs();
      const c = entry(opts.inner) | 0;
      const wt1 = nowNs();
      blackholeSink ^= c;
      if (c !== expectedChecksum) {
        std.err.puts(`CHECKSUM_MISMATCH during warmup: expected=${expectedChecksum} got=${c}\n`);
        std.exit(3);
      }
      estIterNs = Math.max(0, wt1 - wt0);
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
          std.err.puts(`CHECKSUM_MISMATCH during iter ${i}: expected=${expectedChecksum} got=${c}\n`);
          std.exit(3);
        }
      }
      const t1 = nowNs();
      samplesNs[i] = Number((Math.max(0, t1 - t0) / batch).toFixed(2));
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
  std.out.puts(`${JSON.stringify(payload)}\n`);
  std.out.flush();
  std.exit(0);
}, (err) => {
  std.err.puts(`harness-qjs: failed to load '${opts.modulePath}': ${String(err)}\n`);
  std.exit(2);
});
