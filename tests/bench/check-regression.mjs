// SPDX-License-Identifier: MIT
// Regression & speedup comparator between two `baseline-report.json` runs.
// Enforces 100% checksum identity and flags statistically significant regressions.
// Usage: node tests/bench/check-regression.mjs --baseline <base.json> --candidate <cand.json>
//          [--targets tsfg-vm-norm,tsfg-aot-v2] [--threshold-pct 5] [--md-out <diff.md>]

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";


// Round-6 anti-feature-regression gate: `--orig <orig.json> --idiomatic <idio.json> --assert-idiomatic-le-orig`
if (process.argv.includes("--assert-idiomatic-le-orig")) {
  const { readFileSync: readFs } = await import("node:fs");
  const idxOrig = process.argv.indexOf("--orig");
  const idxIdio = process.argv.indexOf("--idiomatic");
  const idxTol = process.argv.indexOf("--idiomatic-tolerance-pct");
  const tolPct = idxTol > 0 && idxTol + 1 < process.argv.length ? Number.parseFloat(process.argv[idxTol + 1]) : 10.0;
  const idxTargets = process.argv.indexOf("--targets");
  const filterTargets = idxTargets > 0 && idxTargets + 1 < process.argv.length ? new Set(process.argv[idxTargets + 1].split(",").map((s) => s.trim()).filter(Boolean)) : null;
  if (idxOrig > 0 && idxIdio > 0 && idxOrig + 1 < process.argv.length && idxIdio + 1 < process.argv.length) {
    const origJson = JSON.parse(readFs(process.argv[idxOrig + 1], "utf8"));
    const idioJson = JSON.parse(readFs(process.argv[idxIdio + 1], "utf8"));
    const origById = new Map((origJson.benchmarks ?? []).map((b) => [b.id, b]));
    const violations = [];
    for (const ib of idioJson.benchmarks ?? []) {
      const ob = origById.get(ib.id);
      if (!ob) continue;
      for (const [tid, ires] of Object.entries(ib.results ?? {})) {
        if (filterTargets && !filterTargets.has(tid)) continue;
        const ores = ob.results?.[tid];
        if (!ires || !ores || ires.status !== "ok" || ores.status !== "ok") continue;
        if (!(ores.medianMs > 0) || !(ires.medianMs > 0)) continue;
        const limitMs = ores.medianMs * (1 + tolPct / 100);
        if (ires.medianMs > limitMs) {
          violations.push(`${ib.id} [${tid}]: idiomatic=${ires.medianMs.toFixed(3)}ms > orig=${ores.medianMs.toFixed(3)}ms (+${tolPct}% limit=${limitMs.toFixed(3)}ms)`);
        }
      }
    }
    if (violations.length > 0) {
      process.stderr.write(`[check-regression] FAIL Idio <= Orig (+${tolPct}%):\n  ` + violations.join("\n  ") + "\n");
      process.exit(1);
    }
    process.stdout.write(`[check-regression] PASS Idio <= Orig (+${tolPct}% tolerance) across shared benchmarks.\n`);
    process.exit(0);
  }
}

function parseCli(argv) {
  const opts = {
    baseline: "",
    candidate: "",
    targets: ["tsfg-vm-norm", "tsfg-vm-fast", "tsfg-aot-v2", "tsfg-aot-avx2"],
    thresholdPct: 5.0,
    mdOut: "",
    jsonOut: "",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--baseline" && i + 1 < argv.length) opts.baseline = path.resolve(argv[++i]);
    else if (a === "--candidate" && i + 1 < argv.length) opts.candidate = path.resolve(argv[++i]);
    else if (a === "--targets" && i + 1 < argv.length) {
      opts.targets = argv[++i].split(",").map((s) => s.trim()).filter(Boolean);
    } else if (a === "--threshold-pct" && i + 1 < argv.length) {
      opts.thresholdPct = Number.parseFloat(argv[++i]);
    } else if (a === "--md-out" && i + 1 < argv.length) {
      opts.mdOut = path.resolve(argv[++i]);
    } else if (a === "--json-out" && i + 1 < argv.length) {
      opts.jsonOut = path.resolve(argv[++i]);
    } else if (a === "--help" || a === "-h") {
      process.stdout.write(
        "Usage: node tests/bench/check-regression.mjs --baseline <base.json> --candidate <cand.json> [--targets t1,t2] [--threshold-pct 5] [--md-out diff.md]\n",
      );
      process.exit(0);
    }
  }
  if (!opts.baseline || !opts.candidate) {
    process.stderr.write("check-regression: --baseline and --candidate are required\n");
    process.exit(2);
  }
  return opts;
}

function geoMean(vals) {
  const pos = vals.filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0);
  if (pos.length === 0) return null;
  return Math.exp(pos.reduce((s, v) => s + Math.log(v), 0) / pos.length);
}

function ciOverlaps(a, b) {
  const aLo = a.medianMs - (a.ci95Ms ?? 0);
  const aHi = a.medianMs + (a.ci95Ms ?? 0);
  const bLo = b.medianMs - (b.ci95Ms ?? 0);
  const bHi = b.medianMs + (b.ci95Ms ?? 0);
  return !(aHi < bLo || bHi < aLo);
}

function main() {
  const opts = parseCli(process.argv.slice(2));
  const base = JSON.parse(readFileSync(opts.baseline, "utf8"));
  const cand = JSON.parse(readFileSync(opts.candidate, "utf8"));

  const baseById = new Map((base.benchmarks ?? []).map((b) => [b.id, b]));
  const rows = [];
  const checksumFailures = [];
  const regressions = [];

  for (const cb of cand.benchmarks ?? []) {
    const bb = baseById.get(cb.id);
    if (!bb) continue;

    if (bb.canonicalChecksum !== cb.canonicalChecksum) {
      checksumFailures.push({
        benchmark: cb.id,
        baseline: bb.canonicalChecksum,
        candidate: cb.canonicalChecksum,
      });
    }

    for (const tid of opts.targets) {
      const br = bb.results?.[tid];
      const cr = cb.results?.[tid];
      if (!br || !cr || br.status !== "ok" || cr.status !== "ok") continue;
      if (br.checksum !== cr.checksum) {
        checksumFailures.push({
          benchmark: cb.id,
          target: tid,
          baseline: br.checksum,
          candidate: cr.checksum,
        });
      }
      const speedup = br.medianMs > 0 && cr.medianMs > 0 ? br.medianMs / cr.medianMs : 1.0;
      const changePct = br.medianMs > 0 ? ((cr.medianMs - br.medianMs) / br.medianMs) * 100 : 0;
      const overlaps = ciOverlaps(br, cr);
      const isRegression = changePct > opts.thresholdPct && !overlaps;
      if (isRegression) {
        regressions.push({ benchmark: cb.id, target: tid, baseMs: br.medianMs, candMs: cr.medianMs, changePct });
      }
      rows.push({
        benchmark: cb.id,
        target: tid,
        baseMs: br.medianMs,
        candMs: cr.medianMs,
        speedup: Number(speedup.toFixed(3)),
        changePct: Number(changePct.toFixed(2)),
        significant: !overlaps,
        status: isRegression ? "REGRESSION" : (changePct < -opts.thresholdPct && !overlaps ? "IMPROVED" : "OK"),
      });
    }
  }

  const targetSummaries = {};
  for (const tid of opts.targets) {
    const sub = rows.filter((r) => r.target === tid);
    const gmSpeedup = geoMean(sub.map((r) => r.speedup));
    targetSummaries[tid] = {
      comparedCount: sub.length,
      geoMeanSpeedup: gmSpeedup ? Number(gmSpeedup.toFixed(3)) : null,
      regressions: sub.filter((r) => r.status === "REGRESSION").length,
      improvements: sub.filter((r) => r.status === "IMPROVED").length,
    };
  }

  const mdLines = [
    "<!-- SPDX-License-Identifier: MIT -->",
    "",
    "# Cross-Language Benchmark Regression Report",
    "",
    `- **Threshold**: \`+${opts.thresholdPct}%\` (statistically non-overlapping 95% CI)`,
    `- **Checksum Failures**: \`${checksumFailures.length}\``,
    `- **Regressions**: \`${regressions.length}\``,
    "",
    "## Target Geometric Mean Summary",
    "",
    "| Target | Benchmarks | GeoMean Speedup (base/cand) | Improvements | Regressions |",
    "| :--- | ---: | ---: | ---: | ---: |",
    ...opts.targets.map((tid) => {
      const s = targetSummaries[tid];
      return `| \`${tid}\` | ${s.comparedCount} | ${s.geoMeanSpeedup ? `${s.geoMeanSpeedup.toFixed(2)}x` : "—"} | ${s.improvements} | ${s.regressions} |`;
    }),
    "",
    "## Per-Benchmark Delta",
    "",
    "| Benchmark | Target | Baseline (ms) | Candidate (ms) | Speedup | Delta (%) | Status |",
    "| :--- | :--- | ---: | ---: | ---: | ---: | :---: |",
    ...rows.map(
      (r) =>
        `| \`${r.benchmark}\` | \`${r.target}\` | ${r.baseMs.toFixed(3)} | ${r.candMs.toFixed(3)} | ${r.speedup.toFixed(2)}x | ${r.changePct >= 0 ? "+" : ""}${r.changePct.toFixed(1)}% | ${r.status} |`,
    ),
    "",
  ];
  const md = mdLines.join("\n");
  const summaryJson = {
    schemaVersion: "1",
    thresholdPct: opts.thresholdPct,
    checksumFailures,
    regressions,
    targetSummaries,
    rows,
  };

  if (opts.mdOut) {
    mkdirSync(path.dirname(opts.mdOut), { recursive: true });
    writeFileSync(opts.mdOut, md, "utf8");
  }
  if (opts.jsonOut) {
    mkdirSync(path.dirname(opts.jsonOut), { recursive: true });
    writeFileSync(opts.jsonOut, `${JSON.stringify(summaryJson, null, 2)}\n`, "utf8");
  }
  process.stdout.write(md);

  if (checksumFailures.length > 0) {
    process.stderr.write(`FATAL: ${checksumFailures.length} checksum mismatch(es) against baseline.\n`);
    process.exit(3);
  }
  if (regressions.length > 0) {
    process.stderr.write(`FAIL: ${regressions.length} statistically significant regression(s) > ${opts.thresholdPct}%.\n`);
    process.exit(1);
  }
}

main();
