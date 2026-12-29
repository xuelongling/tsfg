// SPDX-License-Identifier: MIT
// Cross-language dual-baseline benchmark orchestrator & report generator for `tsfg`.
// Emits:
//   - out/bench/baseline-report.json       (complete raw metrics + checksum oracle)
//   - out/bench/table-1-vm-baseline.md     (Table I: tsfg-vm Interpreter Baseline)
//   - out/bench/table-2-aot-baseline.md    (Table II: tsfg-aot Native AOT Baseline)
//   - out/bench/baseline-report.md         (combined executive report)

import { spawnSync } from "node:child_process";
import {
  closeSync, copyFileSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { expandTargetSelection, probeEnvironment, REPO_ROOT, TARGET_CATALOG } from "./env-probe.mjs";
import { unpinCurrentProcess, wrapPinnedCommand } from "./shims/pin-cpu.mjs";
import {
  compileTsfgAotTarget, compileTsfgBytecode, compileTsfgPgoArtifact,
  runTsfgAotTarget, runTsfgVmTarget,
} from "./shims/harness-tsfg.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const SUITES_DIR = path.join(THIS_DIR, "suites");
const SHIMS_DIR = path.join(THIS_DIR, "shims");
const TS_COMPAT_PATH = path.join(SHIMS_DIR, "ts-compat.ts");
const HARNESS_NODE = path.join(SHIMS_DIR, "harness-node.mjs");
const HARNESS_QJS = path.join(SHIMS_DIR, "harness-qjs.js");
const HARNESS_LUAJIT = path.join(SHIMS_DIR, "harness-luajit.lua");

const JS_TARGETS = new Set(["v8-jit", "ts-v8-jit", "v8-jitless", "quickjs", "jsc-jit"]);
const CPP_TARGETS = new Set(["cpp-o2-v2", "cpp-o3-native"]);
const LUA_TARGETS = new Set(["luajit-jit", "luajit-interp"]);

const DEFAULT_BENCH_META = {
  "awfy-deltablue": { suite: "awfy", category: "awfy-macro", defaultInner: 100, fuel: 200000000 },
  "awfy-richards": { suite: "awfy", category: "awfy-macro", defaultInner: 1, fuel: 200000000 },
  "awfy-json": { suite: "awfy", category: "awfy-macro", defaultInner: 1, fuel: 200000000 },
  "awfy-cd": { suite: "awfy", category: "awfy-macro", defaultInner: 100, fuel: 200000000 },
  "awfy-havlak": { suite: "awfy", category: "awfy-macro", defaultInner: 1, fuel: 200000000 },
  "awfy-bounce": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-list": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-mandelbrot": { suite: "awfy", category: "awfy-micro", defaultInner: 500, fuel: 200000000 },
  "awfy-nbody": { suite: "awfy", category: "awfy-micro", defaultInner: 250000, fuel: 200000000 },
  "awfy-permute": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-queens": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-sieve": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-storage": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "awfy-towers": { suite: "awfy", category: "awfy-micro", defaultInner: 1, fuel: 50000000 },
  "clbg-spectral-norm": { suite: "clbg", category: "clbg", defaultInner: 500, fuel: 200000000 },
  "clbg-fannkuch-redux": { suite: "clbg", category: "clbg", defaultInner: 9, fuel: 200000000 },
  "clbg-binary-trees": { suite: "clbg", category: "clbg", defaultInner: 12, fuel: 200000000 },
  "game-ecs-boids": { suite: "game", category: "game", defaultInner: 50, fuel: 200000000 },
  "game-grid-astar": { suite: "game", category: "game", defaultInner: 10, fuel: 200000000 },
  "game-aabb-raycast": { suite: "game", category: "game", defaultInner: 50, fuel: 200000000 },
  "game-packet-codec": { suite: "game", category: "game", defaultInner: 100, fuel: 200000000 },
  "game-host-c-abi": { suite: "game", category: "game", defaultInner: 50000, fuel: 200000000 },
};

const TSFG_DECORATOR_LINE_RE =
  /^\s*@(?:no_gc|no_alloc|no_host_io|value|tsfgValue|component|tsfgComponent|abi|system|must_use|interpreted|gpu_kernel|fast_math)(?:\([^)]*\))?\s*$/;

const REPORT_CATEGORIES = [
  { label: "GeoMean (AWFY Micro)", pred: (b) => b.category === "awfy-micro" },
  { label: "GeoMean (AWFY Macro)", pred: (b) => b.category === "awfy-macro" },
  { label: "GeoMean (CLBG)", pred: (b) => b.category === "clbg" },
  { label: "GeoMean (Game)", pred: (b) => b.category === "game" },
  { label: "**GeoMean (Overall)**", pred: (b) => !b.isVariant },
];

const CATALOG_ORDER = new Map(TARGET_CATALOG.map((t, idx) => [t.id, idx]));

function parseCli(argv) {
  const opts = {
    suite: "all", suitesDir: SUITES_DIR, filter: "", targets: "", merge: "", baselineCache: "",
    repeats: 3, warmup: 3, iters: 15, minMs: 200, maxSampleMs: 25000, timeoutMs: 120000,
    innerOverride: null, pinCpu: "", cpuLock: "", noCpuLock: false, lockWaitMs: 1800000,
    perfStat: false, envPath: "",
    outDir: path.join(REPO_ROOT, "out", "bench"), jsonOut: "", mdOut: "",
    clean: false, reuseBuild: false, strictTargets: false, allowTimeouts: false, includeNativeExtra: false,
    preferIdiomaticJs: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--suite" && i + 1 < argv.length) opts.suite = argv[++i];
    else if (a === "--suites-dir" && i + 1 < argv.length) opts.suitesDir = path.resolve(argv[++i]);
    else if (a === "--filter" && i + 1 < argv.length) opts.filter = argv[++i];
    else if (a === "--targets" && i + 1 < argv.length) opts.targets = argv[++i];
    else if (a === "--merge" && i + 1 < argv.length) opts.merge = argv[++i];
    else if (a === "--baseline-cache" && i + 1 < argv.length) opts.baselineCache = argv[++i];
    else if (a === "--repeats" && i + 1 < argv.length) opts.repeats = Number.parseInt(argv[++i], 10);
    else if (a === "--warmup" && i + 1 < argv.length) opts.warmup = Number.parseInt(argv[++i], 10);
    else if (a === "--iters" && i + 1 < argv.length) opts.iters = Number.parseInt(argv[++i], 10);
    else if (a === "--min-ms" && i + 1 < argv.length) opts.minMs = Number.parseFloat(argv[++i]);
    else if (a === "--max-sample-ms" && i + 1 < argv.length) opts.maxSampleMs = Number.parseFloat(argv[++i]);
    else if (a === "--timeout-ms" && i + 1 < argv.length) opts.timeoutMs = Number.parseInt(argv[++i], 10);
    else if (a === "--inner" && i + 1 < argv.length) opts.innerOverride = Number.parseInt(argv[++i], 10);
    else if (a === "--pin-cpu" && i + 1 < argv.length) opts.pinCpu = argv[++i];
    else if (a === "--cpu-lock" && i + 1 < argv.length) opts.cpuLock = path.resolve(argv[++i]);
    else if (a === "--no-cpu-lock") opts.noCpuLock = true;
    else if (a === "--lock-wait-ms" && i + 1 < argv.length) opts.lockWaitMs = Number.parseInt(argv[++i], 10);
    else if (a === "--perf-stat") opts.perfStat = true;
    else if (a === "--env" && i + 1 < argv.length) opts.envPath = argv[++i];
    else if (a === "--out-dir" && i + 1 < argv.length) opts.outDir = path.resolve(argv[++i]);
    else if (a === "--json-out" && i + 1 < argv.length) opts.jsonOut = path.resolve(argv[++i]);
    else if (a === "--md-out" && i + 1 < argv.length) opts.mdOut = path.resolve(argv[++i]);
    else if (a === "--clean") opts.clean = true;
    else if (a === "--reuse-build") opts.reuseBuild = true;
    else if (a === "--strict-targets") opts.strictTargets = true;
    else if (a === "--allow-timeouts") opts.allowTimeouts = true;
    else if (a === "--include-native-extra") opts.includeNativeExtra = true;
    else if (a === "--prefer-idiomatic-js") opts.preferIdiomaticJs = true;
    else if (a === "--help" || a === "-h") {
      process.stdout.write(
        "Usage: node tests/bench/run-cross-bench.mjs [--suite all|awfy|clbg|game] [--filter id1,id2]\n" +
          "  [--targets t1,t2|group|-excl] [--merge a.json,b.json,...] [--baseline-cache base.json[,...]]\n" +
          "  [--repeats M] [--warmup W] [--iters N] [--min-ms MS] [--max-sample-ms MS] [--timeout-ms MS]\n" +
          "  [--allow-timeouts] [--inner K] [--pin-cpu core] [--cpu-lock file | --no-cpu-lock] [--lock-wait-ms MS]\n" +
          "  [--prefer-idiomatic-js] [--reuse-build] [--clean] [--perf-stat] [--env path] [--out-dir dir] [--suites-dir dir]\n",
      );
      process.exit(0);
    }
  }
  opts.jsonOut = opts.jsonOut || path.join(opts.outDir, "baseline-report.json");
  opts.mdOut = opts.mdOut || path.join(opts.outDir, "baseline-report.md");
  opts.repeats = Math.max(1, Number.isFinite(opts.repeats) ? opts.repeats : 3);
  opts.warmup = Math.max(0, Number.isFinite(opts.warmup) ? opts.warmup : 3);
  opts.iters = Math.max(1, Number.isFinite(opts.iters) ? opts.iters : 15);
  opts.minMs = Number.isFinite(opts.minMs) && opts.minMs >= 0 ? opts.minMs : 200;
  opts.maxSampleMs = Number.isFinite(opts.maxSampleMs) && opts.maxSampleMs >= 0 ? opts.maxSampleMs : 25000;
  opts.timeoutMs = Number.isFinite(opts.timeoutMs) && opts.timeoutMs >= 1000 ? opts.timeoutMs : 120000;
  opts.lockWaitMs = Number.isFinite(opts.lockWaitMs) && opts.lockWaitMs >= 0 ? opts.lockWaitMs : 1800000;
  return opts;
}

function parseHeaderMetadata(tsFile, fallbackSuite) {
  const stem = path.basename(tsFile, ".ts");
  const defaults = DEFAULT_BENCH_META[stem] ?? {
    suite: fallbackSuite, category: fallbackSuite, defaultInner: 1, fuel: 100000000,
  };
  const head = readFileSync(tsFile, "utf8").split(/\r?\n/).slice(0, 24);
  const meta = { id: stem, ...defaults, expectedChecksum: null };
  for (const line of head) {
    const m = /^\/\/\s*@bench-([a-z-]+)\s*:\s*(.+)$/.exec(line.trim());
    if (!m) continue;
    const [, key, rawVal] = m;
    const val = rawVal.trim();
    if (key === "id" && val) meta.id = val;
    else if (key === "suite" && val) meta.suite = val;
    else if (key === "category" && val) meta.category = val;
    else if (key === "default-inner") {
      const n = Number.parseInt(val, 10);
      if (Number.isFinite(n) && n >= 1) meta.defaultInner = n;
    } else if (key === "fuel") {
      const n = Number.parseInt(val, 10);
      if (Number.isFinite(n) && n >= 1000) meta.fuel = n;
    } else if (key === "expected-checksum") {
      const n = Number.parseInt(val, 10);
      if (Number.isFinite(n)) meta.expectedChecksum = n | 0;
    }
  }
  return meta;
}

function discoverBenchmarks(opts) {
  const suites = opts.suite === "all" ? ["awfy", "clbg", "game"] : opts.suite.split(",").map((s) => s.trim());
  const filters = opts.filter ? opts.filter.split(",").map((s) => s.trim()).filter(Boolean) : [];
  const found = [];

  for (const suiteName of suites) {
    const dir = path.join(opts.suitesDir, suiteName);
    if (!existsSync(dir)) continue;
    for (const f of readdirSync(dir).filter((name) => name.endsWith(".ts")).sort()) {
      const tsPath = path.join(dir, f);
      const meta = parseHeaderMetadata(tsPath, suiteName);
      if (filters.length > 0 && !filters.some((tok) => meta.id.includes(tok))) continue;
      const stem = path.basename(f, ".ts");
      const cppPath = path.join(dir, `${stem}.cpp`);
      const luaPath = path.join(dir, `${stem}.lua`);
      const typedJsPath = path.join(dir, `${stem}-typed.js`);
      found.push({
        ...meta,
        tsPath,
        cppPath: existsSync(cppPath) ? cppPath : null,
        luaPath: existsSync(luaPath) ? luaPath : null,
        typedJsPath: existsSync(typedJsPath) ? typedJsPath : null,
        inner: opts.innerOverride ?? meta.defaultInner,
        isVariant: false,
      });
    }
  }
  if (opts.includeNativeExtra) {
    const extraDir = path.join(THIS_DIR, "native-extra");
    if (existsSync(extraDir)) {
      for (const f of readdirSync(extraDir).filter((name) => name.endsWith(".ts")).sort()) {
        const tsPath = path.join(extraDir, f);
        const rawHead = readFileSync(tsPath, "utf8").slice(0, 512);
        if (!rawHead.includes("@bench-id:")) continue;
        const meta = parseHeaderMetadata(tsPath, "game");
        if (filters.length > 0 && !filters.some((tok) => meta.id.includes(tok))) continue;
        const stem = path.basename(f, ".ts");
        const cppAlt = path.join(extraDir, `${stem.replace(/-/g, "_")}_ref.cpp`);
        const cppPath = existsSync(path.join(extraDir, `${stem}.cpp`))
          ? path.join(extraDir, `${stem}.cpp`)
          : (existsSync(cppAlt) ? cppAlt : null);
        found.push({
          ...meta,
          tsPath,
          cppPath,
          luaPath: null,
          typedJsPath: null,
          inner: opts.innerOverride ?? meta.defaultInner,
          isVariant: true,
        });
      }
    }
  }
  return found;
}

function nowNs() { return process.hrtime.bigint(); }

function parseLastJsonLine(stdout) {
  const lines = (stdout ?? "").split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith("{") && lines[i].endsWith("}")) {
      try { return JSON.parse(lines[i]); } catch { /* continue */ }
    }
  }
  return null;
}

function runSubprocess(cmd, args, opts = {}) {
  const pinned = wrapPinnedCommand(cmd, args, opts.pinCpu, opts.envInfo);
  const timeoutMs = opts.timeoutMs ?? 120000;
  const res = spawnSync(pinned.cmd, pinned.args, {
    encoding: "utf8",
    timeout: timeoutMs,
    maxBuffer: 32 * 1024 * 1024,
    env: opts.env ? { ...process.env, ...opts.env } : process.env,
  });
  return {
    ok: !res.error && res.status === 0,
    status: res.status ?? -1,
    timedOut: Boolean(res.error && res.error.code === "ETIMEDOUT"),
    timeoutMs,
    stdout: res.stdout ?? "",
    stderr: res.stderr ?? "",
  };
}

function compileTsToMjs(envInfo, bench, buildDir) {
  const tsDir = path.join(buildDir, "ts-compat");
  const jsDir = path.join(buildDir, "js-out");
  mkdirSync(tsDir, { recursive: true });
  mkdirSync(jsDir, { recursive: true });

  const compatSrc = readFileSync(TS_COMPAT_PATH, "utf8");
  const cleaned = readFileSync(bench.tsPath, "utf8")
    .split(/\r?\n/)
    .map((line, idx) => ((idx === 0 && line.startsWith("// SPDX-License-Identifier:")) || TSFG_DECORATOR_LINE_RE.test(line) ? "" : line))
    .join("\n");
  const combinedPath = path.join(tsDir, `${bench.id}.ts`);
  writeFileSync(combinedPath, `${compatSrc}\n${cleaned}\n`, "utf8");

  const t0 = nowNs();
  const isTscJs = typeof envInfo.tools.tsc === "string" &&
    (envInfo.tools.tsc.endsWith(".js") || /[\\/]bin[\\/]tsc$/i.test(envInfo.tools.tsc));
  const tscCmd = isTscJs ? envInfo.tools.node : envInfo.tools.tsc;
  const tscBaseArgs = isTscJs ? [envInfo.tools.tsc] : [];
  const res = runSubprocess(tscCmd, [
    ...tscBaseArgs,
    "--target", "ES2022", "--module", "ESNext", "--moduleResolution", "Bundler",
    "--strict", "--skipLibCheck", "--outDir", jsDir, combinedPath,
  ]);
  const tscCompileMs = Number(nowNs() - t0) / 1e6;
  const emittedJs = path.join(jsDir, `${bench.id}.js`);
  const emittedMjs = path.join(jsDir, `${bench.id}.mjs`);
  if (!res.ok || !existsSync(emittedJs)) {
    throw new Error(`tsc compile failed for '${bench.id}':\n${res.stdout}\n${res.stderr}`);
  }
  copyFileSync(emittedJs, emittedMjs);
  return { mjsPath: emittedMjs, tscCompileMs };
}

function compileCppBinary(envInfo, bench, targetId, buildDir) {
  const cppDir = path.join(buildDir, "cpp");
  mkdirSync(cppDir, { recursive: true });
  const isO3 = targetId === "cpp-o3-native";
  const exeExt = process.platform === "win32" ? ".exe" : "";
  const exePath = path.join(cppDir, `${bench.id}.${isO3 ? "o3" : "o2"}${exeExt}`);
  const flags = isO3
    ? ["-std=c++20", "-O3", "-march=native"]
    : ["-std=c++20", "-O2", "-march=x86-64-v2", "-fno-fast-math"];
  const linkLibs = process.platform === "win32" ? [] : ["-lm"];
  const t0 = nowNs();
  const res = runSubprocess(envInfo.tools.clangxx, [...flags, bench.cppPath, "-o", exePath, ...linkLibs]);
  const compileMs = Number(nowNs() - t0) / 1e6;
  if (!res.ok || !existsSync(exePath)) {
    throw new Error(`clang++ (${targetId}) compile failed for '${bench.id}':\n${res.stderr}`);
  }
  return { exePath, compileMs };
}

function computeStats(samplesNs) {
  if (!samplesNs || samplesNs.length === 0) {
    return { count: 0, medianMs: 0, p95Ms: 0, meanMs: 0, minMs: 0, maxMs: 0, stddevMs: 0, ci95Ms: 0, covPct: 0 };
  }
  const s = samplesNs.map((ns) => ns / 1e6).sort((a, b) => a - b);
  const n = s.length;
  const mid = Math.floor(n / 2);
  const medianMs = n % 2 === 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
  const p95Ms = s[Math.min(n - 1, Math.floor(0.95 * (n - 1)))];
  const meanMs = s.reduce((acc, v) => acc + v, 0) / n;
  const variance = n > 1 ? s.reduce((acc, v) => acc + (v - meanMs) ** 2, 0) / (n - 1) : 0;
  const stddevMs = Math.sqrt(variance);
  const ci95Ms = n > 1 ? 1.96 * (stddevMs / Math.sqrt(n)) : 0;
  return {
    count: n,
    medianMs: Number(medianMs.toFixed(4)),
    p95Ms: Number(p95Ms.toFixed(4)),
    meanMs: Number(meanMs.toFixed(4)),
    minMs: Number(s[0].toFixed(4)),
    maxMs: Number(s[n - 1].toFixed(4)),
    stddevMs: Number(stddevMs.toFixed(4)),
    ci95Ms: Number(ci95Ms.toFixed(4)),
    covPct: Number((meanMs > 0 ? (stddevMs / meanMs) * 100 : 0).toFixed(2)),
  };
}

function runPerfStatOptional(envInfo, cmd, args, stdinBytes = null) {
  if (!envInfo.capabilities.hasPerf) return null;
  const res = spawnSync(
    envInfo.tools.perf,
    ["stat", "-x", ",", "-e", "cycles,instructions,branches,branch-misses,L1-dcache-load-misses", "--", cmd, ...args],
    { encoding: stdinBytes ? undefined : "utf8", input: stdinBytes ?? undefined, timeout: 60000, env: { ...process.env, ...envInfo.tsfgEnv } },
  );
  if (res.error || res.status !== 0) return null;
  const stderr = Buffer.isBuffer(res.stderr) ? res.stderr.toString("utf8") : (res.stderr ?? "");
  const counters = {};
  for (const line of stderr.split(/\r?\n/)) {
    const parts = line.split(",");
    if (parts.length < 3) continue;
    const val = Number.parseInt(parts[0].trim(), 10);
    if (Number.isFinite(val) && parts[2].trim()) counters[parts[2].trim()] = val;
  }
  return Object.keys(counters).length > 0 ? counters : null;
}

function runJsonHarness(cmd, args, targetId, compileLoadOverride, opts, envInfo) {
  const res = runSubprocess(cmd, args, { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
  if (res.timedOut) {
    const err = new Error(`${targetId} timed out after ${res.timeoutMs}ms`);
    err.code = "ETIMEDOUT";
    throw err;
  }
  if (!res.ok) throw new Error(`${targetId} failed: ${res.stderr || res.stdout}`);
  const parsed = parseLastJsonLine(res.stdout);
  if (!parsed || parsed.status !== "ok") throw new Error(`${targetId} invalid JSON: ${res.stdout}`);
  const loadMs = (parsed.moduleLoadNs ?? 0) / 1e6;
  const compileLoadMs = compileLoadOverride !== null ? compileLoadOverride(loadMs) : loadMs;
  return { ...parsed, compileLoadMs: Number(compileLoadMs.toFixed(3)) };
}

function executeTargetSingleRepeat(envInfo, bench, targetId, artifacts, opts) {
  const flags = [
    "--warmup", String(opts.warmup), "--iters", String(opts.iters),
    "--inner", String(bench.inner), "--min-ms", String(opts.minMs),
    "--max-sample-ms", String(opts.maxSampleMs),
  ];
  if (targetId.startsWith("tsfg-vm-")) {
    const art = targetId === "tsfg-vm-pgo" ? artifacts.tsfgPgo : artifacts.tsfgBc;
    return runTsfgVmTarget(envInfo, targetId, art, {
      warmup: opts.warmup, iters: opts.iters, inner: bench.inner,
      fuel: bench.fuel, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs,
      timeoutMs: opts.timeoutMs, pinCpu: opts.pinCpu,
    });
  }
  if (targetId.startsWith("tsfg-aot-")) {
    return runTsfgAotTarget(envInfo, targetId, artifacts[targetId], {
      warmup: opts.warmup, iters: opts.iters, inner: bench.inner,
      fuel: bench.fuel, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs,
      timeoutMs: opts.timeoutMs, pinCpu: opts.pinCpu,
    });
  }
  if (CPP_TARGETS.has(targetId)) {
    const art = artifacts[targetId];
    return runJsonHarness(art.exePath, flags, targetId, () => art.compileMs, opts, envInfo);
  }
  if (targetId === "v8-jit" || targetId === "ts-v8-jit" || targetId === "v8-jitless") {
    const art = artifacts.js;
    const nArgs = targetId === "v8-jitless"
      ? ["--jitless", HARNESS_NODE, art.mjsPath, ...flags]
      : [HARNESS_NODE, art.mjsPath, ...flags];
    const calc = targetId === "ts-v8-jit" ? (lm) => art.tscCompileMs + lm : null;
    return runJsonHarness(envInfo.tools.node, nArgs, targetId, calc, opts, envInfo);
  }
  if (targetId === "jsc-jit") {
    return runJsonHarness(envInfo.tools.bun, [HARNESS_NODE, artifacts.js.mjsPath, ...flags], targetId, null, opts, envInfo);
  }
  if (targetId === "quickjs") {
    return runJsonHarness(envInfo.tools.qjs, ["--std", "-m", HARNESS_QJS, artifacts.js.mjsPath, ...flags], targetId, null, opts, envInfo);
  }
  if (LUA_TARGETS.has(targetId)) {
    const lArgs = targetId === "luajit-interp"
      ? ["-joff", HARNESS_LUAJIT, bench.luaPath, ...flags]
      : [HARNESS_LUAJIT, bench.luaPath, ...flags];
    return runJsonHarness(envInfo.tools.luajit, lArgs, targetId, null, opts, envInfo);
  }
  throw new Error(`Unknown target '${targetId}'`);
}

function aggregateRepeats(targetId, runs) {
  const allSamplesNs = [];
  const firstItersNs = [];
  const compileLoadsMs = [];
  let peakRssKb = 0, gcAllocs = 0, gcCollections = 0, instructions = 0, fuelConsumed = 0;
  let fusedOps = 0, predecodeBytes = 0, note = undefined;

  const checksum = runs[0].checksum | 0;
  for (const r of runs) {
    if ((r.checksum | 0) !== checksum) {
      throw new Error(`CHECKSUM_MISMATCH across repeats in ${targetId}: ${checksum} vs ${r.checksum}`);
    }
    if (Array.isArray(r.samplesNs)) allSamplesNs.push(...r.samplesNs);
    if (typeof r.firstIterNs === "number") firstItersNs.push(r.firstIterNs);
    if (typeof r.compileLoadMs === "number") compileLoadsMs.push(r.compileLoadMs);
    peakRssKb = Math.max(peakRssKb, Number(r.peakRssKb ?? 0));
    gcAllocs = Number(r.gcAllocs ?? gcAllocs);
    gcCollections = Number(r.gcCollections ?? gcCollections);
    instructions = Number(r.instructions ?? instructions);
    fuelConsumed = Number(r.fuelConsumed ?? fuelConsumed);
    fusedOps = Number(r.fusedOps ?? fusedOps);
    predecodeBytes = Number(r.predecodeBytes ?? predecodeBytes);
    if (r.note) note = r.note;
  }

  const stats = computeStats(allSamplesNs);
  const firstStats = computeStats(firstItersNs);
  const compileLoadMs = compileLoadsMs.length > 0
    ? Number((compileLoadsMs.reduce((a, b) => a + b, 0) / compileLoadsMs.length).toFixed(3))
    : 0;
  const firstIterMs = Number(firstStats.medianMs.toFixed(4));
  const mopsPerSec = instructions > 0 && stats.medianMs > 0
    ? Number(((instructions / (stats.medianMs / 1000)) / 1e6).toFixed(2))
    : 0;

  return {
    status: "ok", checksum, repeats: runs.length, compileLoadMs, firstIterMs,
    coldTotalMs: Number((compileLoadMs + firstIterMs).toFixed(4)),
    ...stats, peakRssKb, gcAllocs, gcCollections, instructions, fuelConsumed,
    mopsPerSec, fusedOps, predecodeBytes, ...(note ? { note } : {}),
  };
}

function geoMean(vals) {
  const pos = vals.filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0);
  if (pos.length === 0) return null;
  return Math.exp(pos.reduce((acc, v) => acc + Math.log(v), 0) / pos.length);
}

function fmtMs(v) {
  if (v === null || v === undefined || !Number.isFinite(v)) return "—";
  if (v < 0.01) return v.toFixed(4);
  if (v < 1) return v.toFixed(3);
  if (v < 100) return v.toFixed(2);
  return v.toFixed(1);
}
function fmtRatio(a, b) {
  return Number.isFinite(a) && Number.isFinite(b) && a > 0 && b > 0 ? `${(a / b).toFixed(2)}x` : "—";
}
function fmtPct(delta, base) {
  return Number.isFinite(delta) && Number.isFinite(base) && base > 0 ? `${((delta / base) * 100).toFixed(1)}%` : "—";
}

function renderTableI(report) {
  const vmCols = [
    "tsfg-vm-norm", "tsfg-vm-unfused", "tsfg-vm-pgo", "tsfg-vm-nofuel", "tsfg-vm-fast",
    "quickjs", "v8-jitless", "luajit-interp", "v8-jit", "ts-v8-jit", "jsc-jit", "luajit-jit",
    "tsfg-aot-v2", "cpp-o2-v2",
  ];
  const ratioRefs = ["quickjs", "v8-jitless", "luajit-interp", "v8-jit", "luajit-jit", "tsfg-aot-v2", "cpp-o2-v2"];
  const lines = [
    "<!-- SPDX-License-Identifier: MIT -->", "",
    "# Table I — `tsfg-vm` Interpreter Cross-Language Baseline Matrix", "",
    `Generated: \`${report.generatedAt}\` | Repeats: \`${report.config.repeats}\` | Steady Iters: \`${report.config.iters}\` (min \`${report.config.minMs} ms\`)`, "",
    "## I-A. Steady-State Median Latency (ms, lower is better)", "",
    `| Benchmark | Inner | Checksum | ${vmCols.join(" | ")} |`,
    `| :--- | ---: | ---: | ${vmCols.map(() => "---:").join(" | ")} |`,
  ];

  for (const b of report.benchmarks) {
    const cells = vmCols.map((tid) => {
      const r = b.results[tid];
      if (!r || r.status === "skipped") return "—";
      if (r.status === "timeout") return "TIMEOUT";
      return r.status === "ok" ? fmtMs(r.medianMs) : "ERR";
    });
    lines.push(`| \`${b.id}\` | ${b.inner} | \`${b.canonicalChecksum ?? "ERR"}\` | ${cells.join(" | ")} |`);
  }
  for (const cat of REPORT_CATEGORIES) {
    const subset = report.benchmarks.filter(cat.pred);
    if (subset.length === 0) continue;
    const gmCells = vmCols.map((tid) => fmtMs(geoMean(subset.map((b) => (b.results[tid]?.status === "ok" ? b.results[tid].medianMs : null)))));
    lines.push(`| ${cat.label} | — | — | ${gmCells.join(" | ")} |`);
  }

  lines.push(
    "", "## I-B. `tsfg-vm-norm` Relative Slowdown Ratio (`tsfg-vm-norm / ref`; `<1.00x` = `tsfg-vm` faster)", "",
    `| Benchmark | ${ratioRefs.map((r) => `vs \`${r}\``).join(" | ")} |`,
    `| :--- | ${ratioRefs.map(() => "---:").join(" | ")} |`,
  );
  for (const b of report.benchmarks.filter((x) => !x.isVariant)) {
    const norm = b.results["tsfg-vm-norm"]?.medianMs;
    lines.push(`| \`${b.id}\` | ${ratioRefs.map((rid) => fmtRatio(norm, b.results[rid]?.medianMs)).join(" | ")} |`);
  }
  for (const cat of REPORT_CATEGORIES) {
    const subset = report.benchmarks.filter((b) => !b.isVariant && cat.pred(b));
    if (subset.length === 0) continue;
    const cells = ratioRefs.map((rid) => {
      const gm = geoMean(subset.map((b) => {
        const a = b.results["tsfg-vm-norm"]?.medianMs;
        const r = b.results[rid]?.medianMs;
        return a > 0 && r > 0 ? a / r : null;
      }));
      return gm ? `${gm.toFixed(2)}x` : "—";
    });
    lines.push(`| ${cat.label} | ${cells.join(" | ")} |`);
  }

  lines.push(
    "", "## I-C. `tsfg-vm` Internal Overhead Attribution", "",
    "| Benchmark | Unfused->Fused | Fused->PGO | Fuel Overhead | Safe->Fast Overhead | Throughput (Mops/s) | GC Allocs |",
    "| :--- | ---: | ---: | ---: | ---: | ---: | ---: |",
  );
  for (const b of report.benchmarks.filter((x) => !x.isVariant)) {
    const norm = b.results["tsfg-vm-norm"];
    const unf = b.results["tsfg-vm-unfused"];
    const pgo = b.results["tsfg-vm-pgo"];
    const nof = b.results["tsfg-vm-nofuel"];
    const fast = b.results["tsfg-vm-fast"];
    const fuelPct = nof?.note === "nofuel-flag-pending-phase2"
      ? "pending P2"
      : fmtPct((norm?.medianMs ?? 0) - (nof?.medianMs ?? 0), norm?.medianMs);
    const safePct = fmtPct((norm?.medianMs ?? 0) - (fast?.medianMs ?? 0), norm?.medianMs);
    lines.push(
      `| \`${b.id}\` | ${fmtRatio(unf?.medianMs, norm?.medianMs)} | ${fmtRatio(norm?.medianMs, pgo?.medianMs)} | ${fuelPct} | ${safePct} | ${norm?.mopsPerSec ? norm.mopsPerSec.toFixed(1) : "—"} | ${norm?.status === "ok" ? (norm.gcAllocs ?? 0) : "—"} |`,
    );
  }
  return `${lines.join("\n")}\n`;
}

function renderTableII(report) {
  const aotCols = ["tsfg-aot-v2", "tsfg-aot-avx2", "tsfg-aot-avx2-fastmath", "cpp-o2-v2", "cpp-o3-native", "v8-jit", "ts-v8-jit", "jsc-jit", "luajit-jit"];
  const coldCols = ["tsfg-aot-v2", "tsfg-aot-avx2", "ts-v8-jit", "v8-jit", "jsc-jit", "luajit-jit", "cpp-o2-v2"];
  const ratioPairs = [["tsfg-aot-v2", "cpp-o2-v2"], ["tsfg-aot-avx2", "cpp-o3-native"], ["tsfg-aot-v2", "v8-jit"]];
  const lines = [
    "<!-- SPDX-License-Identifier: MIT -->", "",
    "# Table II — `tsfg-aot` Native AOT Cross-Language Baseline Matrix", "",
    `Generated: \`${report.generatedAt}\` | Anchor: \`cpp-o2-v2 = 1.00x\` | Repeats: \`${report.config.repeats}\``, "",
    "## II-A. Steady-State Median / P95 / ±95% CI (ms) & Ratio vs `cpp-o2-v2`", "",
    `| Benchmark | ${aotCols.map((c) => `\`${c}\` (ms)`).join(" | ")} | aot-v2 / cpp-o2 | aot-avx2 / cpp-o3 | aot-v2 / v8-jit |`,
    `| :--- | ${aotCols.map(() => "---:").join(" | ")} | ---: | ---: | ---: |`,
  ];

  for (const b of report.benchmarks) {
    const cells = aotCols.map((tid) => {
      const r = b.results[tid];
      if (!r || r.status === "skipped") return "—";
      if (r.status === "timeout") return "TIMEOUT";
      if (r.status !== "ok") return "ERR";
      return `${fmtMs(r.medianMs)} (p95 ${fmtMs(r.p95Ms)}, ±${fmtMs(r.ci95Ms)})`;
    });
    const rCells = ratioPairs.map(([a, c]) => fmtRatio(b.results[a]?.medianMs, b.results[c]?.medianMs));
    lines.push(`| \`${b.id}\` | ${cells.join(" | ")} | ${rCells.join(" | ")} |`);
  }
  for (const cat of REPORT_CATEGORIES) {
    const subset = report.benchmarks.filter((b) => !b.isVariant && cat.pred(b));
    if (subset.length === 0) continue;
    const gmCells = aotCols.map((tid) => fmtMs(geoMean(subset.map((b) => (b.results[tid]?.status === "ok" ? b.results[tid].medianMs : null)))));
    const rCells = ratioPairs.map(([a, c]) => {
      const gm = geoMean(subset.map((b) => {
        const av = b.results[a]?.medianMs;
        const cv = b.results[c]?.medianMs;
        return av > 0 && cv > 0 ? av / cv : null;
      }));
      return gm ? `${gm.toFixed(2)}x` : "—";
    });
    lines.push(`| ${cat.label} | ${gmCells.join(" | ")} | ${rCells.join(" | ")} |`);
  }

  lines.push(
    "", "## II-B. Cold Compile/Load + First Iteration Latency (ms: `compile+load / iter1 = total`)", "",
    `| Benchmark | ${coldCols.map((c) => `\`${c}\``).join(" | ")} |`,
    `| :--- | ${coldCols.map(() => "---:").join(" | ")} |`,
  );
  for (const b of report.benchmarks) {
    const cells = coldCols.map((tid) => {
      const r = b.results[tid];
      if (r?.status === "timeout") return "TIMEOUT";
      return r?.status === "ok" ? `${fmtMs(r.compileLoadMs)} / ${fmtMs(r.firstIterMs)} = **${fmtMs(r.coldTotalMs)}**` : "—";
    });
    lines.push(`| \`${b.id}\` | ${cells.join(" | ")} |`);
  }
  return `${lines.join("\n")}\n`;
}

function renderCombinedReport(report, table1Md, table2Md) {
  const h = report.environment?.host ?? {};
  const flags = Array.isArray(h.cpuFlags) ? h.cpuFlags.join(", ") : "";
  const targetMeta = report.environment?.targets ?? {};
  const header = [
    "<!-- SPDX-License-Identifier: MIT -->", "",
    "# `tsfg` Cross-Language Dual Baseline Benchmark Report", "",
    `- **Generated**: \`${report.generatedAt}\``,
    `- **Host CPU**: \`${h.cpuModel ?? "unknown"}\` (${h.logicalCores ?? "?"} logical cores, flags: \`${flags}\`, governor: \`${h.scalingGovernor ?? "unknown"}\`)`,
    `- **OS / glibc**: \`${h.platform ?? "unknown"} ${h.arch ?? "unknown"} ${h.kernel ?? "unknown"}\` / \`${h.glibc ?? "unknown"}\``,
    `- **Checksum Oracle**: **${report.allChecksumsMatch ? "PASS (100% identical across all runtimes)" : "FAIL (CHECKSUM_MISMATCH detected)"}**`,
    `- **Benchmarks Executed**: \`${report.benchmarks.length}\``, "",
    "## Tool Versions", "",
    "| Target | Group | Status | Version |",
    "| :--- | :---: | :---: | :--- |",
    ...TARGET_CATALOG.map((meta) => {
      const t = targetMeta[meta.id];
      return `| \`${meta.id}\` | ${meta.group} | ${t?.available ? "OK" : "SKIP"} | \`${t?.version ?? "unknown"}\` |`;
    }),
    "", "---", "",
  ];
  const stripSpdx = (md) => md.replace(/^<!-- SPDX-License-Identifier: MIT -->\n\n/, "");
  return `${header.join("\n")}\n${stripSpdx(table1Md)}\n---\n\n${stripSpdx(table2Md)}`;
}

function fileMtimeMs(filePath) {
  if (!filePath || !existsSync(filePath)) return null;
  try {
    return statSync(filePath).mtimeMs;
  } catch {
    return null;
  }
}

function tryLoadCachedArtifact(metaPath, requiredFiles, inputFiles) {
  if (!existsSync(metaPath)) return null;
  const outputMtimes = [fileMtimeMs(metaPath)];
  for (const rf of requiredFiles) {
    const mt = fileMtimeMs(rf);
    if (mt === null) return null;
    outputMtimes.push(mt);
  }
  const minOut = Math.min(...outputMtimes);
  const inputMtimes = inputFiles.filter(Boolean).map(fileMtimeMs).filter((v) => v !== null);
  const maxIn = inputMtimes.length > 0 ? Math.max(...inputMtimes) : 0;
  if (!(minOut >= maxIn)) return null;
  try {
    return JSON.parse(readFileSync(metaPath, "utf8"));
  } catch {
    return null;
  }
}

function writeArtifactMeta(metaPath, artifact) {
  try {
    const serializable = {};
    for (const [k, v] of Object.entries(artifact)) {
      if (k === "tbcBytes") continue;
      serializable[k] = v;
    }
    mkdirSync(path.dirname(metaPath), { recursive: true });
    writeFileSync(metaPath, `${JSON.stringify(serializable)}\n`, "utf8");
  } catch {
    // non-fatal sidecar cache write
  }
}

function buildArtifactsForBench(envInfo, bench, activeTargets, buildDir, reuseBuild = false, preferIdiomaticJs = false) {
  const artifacts = {};
  const needTsfgVm = activeTargets.some((t) => t.startsWith("tsfg-vm-"));
  const needJs = activeTargets.some((t) => JS_TARGETS.has(t));
  const tsfgDir = path.join(buildDir, "tsfg");
  const exeExt = process.platform === "win32" ? ".exe" : "";

  if (needTsfgVm) {
    const bcPath = path.join(tsfgDir, `${bench.id}.tbc`);
    const bcMetaPath = `${bcPath}.benchmeta.json`;
    const bcInputs = [bench.tsPath, envInfo.tools.tsfgc, envInfo.tools.tsfgVmSafe];
    const cachedBc = reuseBuild ? tryLoadCachedArtifact(bcMetaPath, [bcPath], bcInputs) : null;
    if (cachedBc && cachedBc.tbcPath) {
      artifacts.tsfgBc = { ...cachedBc, tbcBytes: readFileSync(cachedBc.tbcPath) };
    } else {
      try {
        artifacts.tsfgBc = compileTsfgBytecode(envInfo, bench.tsPath, tsfgDir, bench.id);
        writeArtifactMeta(bcMetaPath, artifacts.tsfgBc);
      } catch (err) { artifacts.tsfgBcErr = String(err.message || err); }
    }
    if (activeTargets.includes("tsfg-vm-pgo") && artifacts.tsfgBc) {
      const pgoPath = path.join(tsfgDir, `${bench.id}.pgo.tbc`);
      const pgoMetaPath = `${pgoPath}.benchmeta.json`;
      const pgoInputs = [artifacts.tsfgBc.tbcPath, envInfo.tools.tsfgc, envInfo.tools.tsfgVmSafe];
      const cachedPgo = reuseBuild ? tryLoadCachedArtifact(pgoMetaPath, [pgoPath], pgoInputs) : null;
      if (cachedPgo && cachedPgo.tbcPath && cachedPgo.inner === bench.inner && cachedPgo.fuel === bench.fuel) {
        artifacts.tsfgPgo = { ...cachedPgo, tbcBytes: readFileSync(cachedPgo.tbcPath) };
      } else {
        try {
          artifacts.tsfgPgo = compileTsfgPgoArtifact(envInfo, artifacts.tsfgBc, tsfgDir, bench.id, bench.inner, bench.fuel);
          writeArtifactMeta(pgoMetaPath, { ...artifacts.tsfgPgo, inner: bench.inner, fuel: bench.fuel });
        } catch (err) { artifacts.tsfgPgoErr = String(err.message || err); }
      }
    }
  }
  for (const aotTid of ["tsfg-aot-v2", "tsfg-aot-avx2", "tsfg-aot-avx2-fastmath"]) {
    if (!activeTargets.includes(aotTid)) continue;
    const suffix = aotTid === "tsfg-aot-avx2-fastmath" ? "avx2-fastmath" : (aotTid === "tsfg-aot-avx2" ? "avx2" : "v2");
    const aotExe = path.join(tsfgDir, `${bench.id}.${suffix}.aot${exeExt}`);
    const aotMetaPath = `${aotExe}.benchmeta.json`;
    const aotInputs = [bench.tsPath, envInfo.tools.tsfgc, envInfo.tools.tsfgRuntimeLib, envInfo.tools.tsfgCoreIrLib];
    const cachedAot = reuseBuild ? tryLoadCachedArtifact(aotMetaPath, [aotExe], aotInputs) : null;
    if (cachedAot && cachedAot.exePath) {
      artifacts[aotTid] = cachedAot;
    } else {
      try {
        artifacts[aotTid] = compileTsfgAotTarget(envInfo, aotTid, bench.tsPath, tsfgDir, bench.id);
        writeArtifactMeta(aotMetaPath, artifacts[aotTid]);
      } catch (err) { artifacts[`${aotTid}Err`] = String(err.message || err); }
    }
  }
  if (needJs) {
    if (preferIdiomaticJs && bench.typedJsPath) {
      const idiomaticMjs = path.join(buildDir, "js-out", `${bench.id}.idiomatic.mjs`);
      mkdirSync(path.dirname(idiomaticMjs), { recursive: true });
      copyFileSync(bench.typedJsPath, idiomaticMjs);
      artifacts.js = { mjsPath: idiomaticMjs, tscCompileMs: 0 };
    } else {
      const jsPath = path.join(buildDir, "js-out", `${bench.id}.mjs`);
      const jsMetaPath = `${jsPath}.benchmeta.json`;
      const jsInputs = [bench.tsPath, TS_COMPAT_PATH, envInfo.tools.tsc];
      const cachedJs = reuseBuild ? tryLoadCachedArtifact(jsMetaPath, [jsPath], jsInputs) : null;
      if (cachedJs && cachedJs.mjsPath) {
        artifacts.js = cachedJs;
      } else {
        try {
          artifacts.js = compileTsToMjs(envInfo, bench, buildDir);
          writeArtifactMeta(jsMetaPath, artifacts.js);
        } catch (err) { artifacts.jsErr = String(err.message || err); }
      }
    }
  }
  for (const cppTid of CPP_TARGETS) {
    if (!activeTargets.includes(cppTid) || !bench.cppPath) continue;
    const isO3 = cppTid === "cpp-o3-native";
    const cppExe = path.join(buildDir, "cpp", `${bench.id}.${isO3 ? "o3" : "o2"}${exeExt}`);
    const cppMetaPath = `${cppExe}.benchmeta.json`;
    const cppInputs = [bench.cppPath, path.join(SHIMS_DIR, "harness-cpp.hpp"), envInfo.tools.clangxx];
    const cachedCpp = reuseBuild ? tryLoadCachedArtifact(cppMetaPath, [cppExe], cppInputs) : null;
    if (cachedCpp && cachedCpp.exePath) {
      artifacts[cppTid] = cachedCpp;
    } else {
      try {
        artifacts[cppTid] = compileCppBinary(envInfo, bench, cppTid, buildDir);
        writeArtifactMeta(cppMetaPath, artifacts[cppTid]);
      } catch (err) { artifacts[`${cppTid}Err`] = String(err.message || err); }
    }
  }
  return artifacts;
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === "EPERM";
  }
}

function sleepSync(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

export async function withCpuLock(lockPath, waitMs, metadata, fn) {
  if (!lockPath) return fn();
  const resolved = path.resolve(lockPath);
  mkdirSync(path.dirname(resolved), { recursive: true });
  const deadline = Date.now() + Math.max(0, waitMs ?? 1800000);
  let loggedWait = false;
  let acquired = false;

  while (!acquired) {
    try {
      const fd = openSync(resolved, "wx");
      try {
        const payload = `${JSON.stringify({ pid: process.pid, startedAt: new Date().toISOString(), ...(metadata ?? {}) })}\n`;
        writeFileSync(fd, payload, "utf8");
      } finally {
        closeSync(fd);
      }
      acquired = true;
    } catch (err) {
      if (err?.code !== "EEXIST") throw err;
      let holder = null;
      try {
        holder = JSON.parse(readFileSync(resolved, "utf8"));
      } catch {
        if (!existsSync(resolved)) continue;
      }
      if (Number.isInteger(holder?.pid) && !isPidAlive(holder.pid)) {
        try {
          rmSync(resolved, { force: true });
        } catch {
          // another waiter may have removed it
        }
        continue;
      }
      if (Date.now() >= deadline) {
        throw new Error(`Timed out waiting for CPU lock '${resolved}' held by PID ${holder?.pid ?? "unknown"}`);
      }
      if (!loggedWait) {
        process.stderr.write(`[cpu-lock] Waiting for '${resolved}' (holder PID=${holder?.pid ?? "unknown"})...\n`);
        loggedWait = true;
      }
      sleepSync(200);
    }
  }

  const releaseLock = () => {
    try {
      if (!existsSync(resolved)) return;
      const cur = JSON.parse(readFileSync(resolved, "utf8"));
      if (!Number.isInteger(cur?.pid) || cur.pid === process.pid) {
        rmSync(resolved, { force: true });
      }
    } catch {
      // ignore if concurrently cleaned up
    }
  };
  const onSigInt = () => { releaseLock(); process.exit(130); };
  const onSigTerm = () => { releaseLock(); process.exit(143); };
  process.once("SIGINT", onSigInt);
  process.once("SIGTERM", onSigTerm);
  try {
    return await fn();
  } finally {
    process.removeListener("SIGINT", onSigInt);
    process.removeListener("SIGTERM", onSigTerm);
    releaseLock();
  }
}

function getArtifactError(tid, bench, artifacts) {
  if (CPP_TARGETS.has(tid) && !bench.cppPath) return { skip: "no .cpp implementation" };
  if (LUA_TARGETS.has(tid) && !bench.luaPath) return { skip: "no .lua implementation" };
  if (tid === "tsfg-vm-pgo" && (artifacts.tsfgBcErr || artifacts.tsfgPgoErr)) return { err: artifacts.tsfgPgoErr || artifacts.tsfgBcErr };
  if (tid.startsWith("tsfg-vm-") && artifacts.tsfgBcErr) return { err: artifacts.tsfgBcErr };
  if (tid.startsWith("tsfg-aot-") && artifacts[`${tid}Err`]) return { err: artifacts[`${tid}Err`] };
  if (JS_TARGETS.has(tid) && artifacts.jsErr) return { err: artifacts.jsErr };
  if (CPP_TARGETS.has(tid) && artifacts[`${tid}Err`]) return { err: artifacts[`${tid}Err`] };
  return null;
}

function verifyChecksums(benchId, expected, activeTargets, results) {
  const checksumByTarget = {};
  let canonical = expected;
  for (const tid of activeTargets) {
    if (tid === "tsfg-aot-avx2-fastmath") continue;
    const r = results[tid];
    if (r?.status === "ok") {
      checksumByTarget[tid] = r.checksum;
      if (canonical === null) canonical = r.checksum;
    }
  }
  const mismatchedTargets = Object.entries(checksumByTarget)
    .filter(([, cs]) => cs !== canonical)
    .map(([tid, cs]) => ({ targetId: tid, got: cs, expected: canonical }));
  if (mismatchedTargets.length > 0) {
    process.stderr.write(`  [FAIL] CHECKSUM_MISMATCH for ${benchId} (expected=${canonical}):\n`);
    for (const m of mismatchedTargets) {
      process.stderr.write(`         ${m.targetId}: got=${m.got} expected=${m.expected}\n`);
    }
  }
  return { canonicalChecksum: canonical, checksumStatus: mismatchedTargets.length === 0 ? "OK" : "CHECKSUM_MISMATCH", mismatchedTargets };
}

function emitReportOutputs(report, opts) {
  mkdirSync(opts.outDir, { recursive: true });
  writeFileSync(opts.jsonOut, `${JSON.stringify(report, null, 2)}\n`, "utf8");
  const table1Md = renderTableI(report);
  const table2Md = renderTableII(report);
  writeFileSync(path.join(opts.outDir, "table-1-vm-baseline.md"), table1Md, "utf8");
  writeFileSync(path.join(opts.outDir, "table-2-aot-baseline.md"), table2Md, "utf8");
  writeFileSync(opts.mdOut, renderCombinedReport(report, table1Md, table2Md), "utf8");

  process.stderr.write(
    `\nWrote JSON:     ${opts.jsonOut}\nWrote Table I:  ${path.join(opts.outDir, "table-1-vm-baseline.md")}\nWrote Table II: ${path.join(opts.outDir, "table-2-aot-baseline.md")}\nWrote Report:   ${opts.mdOut}\n`,
  );
  if (!report.allChecksumsMatch) { process.stderr.write("FATAL: CHECKSUM_MISMATCH detected across runtimes.\n"); process.exit(3); }
  if (report.anyFailure) { process.stderr.write("ERROR: One or more benchmark target runs failed.\n"); process.exit(2); }
  if (report.anyTimeout && !opts.allowTimeouts) {
    process.stderr.write("ERROR: One or more benchmark target runs timed out (pass --allow-timeouts to accept TIMEOUT cells).\n");
    process.exit(2);
  }
}

function orderTargetsCanonical(ids) {
  const known = [];
  const unknown = [];
  for (const id of ids) {
    if (CATALOG_ORDER.has(id)) known.push(id);
    else unknown.push(id);
  }
  known.sort((a, b) => CATALOG_ORDER.get(a) - CATALOG_ORDER.get(b));
  return [...known, ...unknown];
}

export function mergeBenchmarkReports(reports, options = {}) {
  const restrictSet = options.restrictToBenchmarkIds ? new Set(options.restrictToBenchmarkIds) : null;
  const expectedChecksums = options.expectedChecksums ?? null;
  const byId = new Map();
  const activeSet = new Set();
  const mergedEnvTargets = {};
  let baseHost = null;
  let baseCaps = null;
  let baseConfig = null;

  for (const parsed of reports) {
    if (!parsed || typeof parsed !== "object") continue;
    if (parsed.environment?.host) baseHost = parsed.environment.host;
    if (parsed.environment?.capabilities) baseCaps = parsed.environment.capabilities;
    for (const [tid, meta] of Object.entries(parsed.environment?.targets ?? {})) {
      if (!mergedEnvTargets[tid] || meta?.available === true || !mergedEnvTargets[tid]?.available) {
        mergedEnvTargets[tid] = meta;
      }
    }
    if (parsed.config) baseConfig = parsed.config;
    for (const tid of parsed.config?.activeTargets ?? []) activeSet.add(tid);
    for (const b of parsed.benchmarks ?? []) {
      if (!b || typeof b.id !== "string") continue;
      if (restrictSet && !restrictSet.has(b.id)) continue;
      const prev = byId.get(b.id);
      const mergedResults = { ...(prev?.results ?? {}), ...(b.results ?? {}) };
      for (const tid of Object.keys(mergedResults)) activeSet.add(tid);
      const mergedPerf = { ...(prev?.perfCounters ?? {}), ...(b.perfCounters ?? {}) };
      const expected = (expectedChecksums && expectedChecksums.has(b.id))
        ? expectedChecksums.get(b.id)
        : (prev?.canonicalChecksum ?? b.canonicalChecksum ?? null);
      const entry = {
        ...(prev ?? {}),
        ...b,
        canonicalChecksum: expected,
        results: mergedResults,
      };
      if (Object.keys(mergedPerf).length > 0) entry.perfCounters = mergedPerf;
      else delete entry.perfCounters;
      byId.set(b.id, entry);
    }
  }

  const activeTargets = orderTargetsCanonical(activeSet);
  const mergedBenchmarks = [];
  let allChecksumsMatch = true;
  let anyFailure = false;
  let anyTimeout = false;

  for (const entry of byId.values()) {
    const oracle = verifyChecksums(entry.id, entry.canonicalChecksum ?? null, activeTargets, entry.results);
    if (oracle.checksumStatus !== "OK") allChecksumsMatch = false;
    for (const r of Object.values(entry.results ?? {})) {
      if (r?.status === "error") anyFailure = true;
      if (r?.status === "timeout") anyTimeout = true;
    }
    mergedBenchmarks.push({ ...entry, ...oracle });
  }

  const resolvedEnv = (baseHost || baseCaps || Object.keys(mergedEnvTargets).length > 0)
    ? { host: baseHost ?? {}, capabilities: baseCaps ?? {}, targets: mergedEnvTargets }
    : (() => {
      const e = probeEnvironment({ envPath: options.envPath || undefined });
      return { host: e.host, capabilities: e.capabilities, targets: e.targets };
    })();

  return {
    schemaVersion: "1",
    generatedAt: new Date().toISOString(),
    allChecksumsMatch,
    anyFailure,
    anyTimeout,
    config: {
      ...(baseConfig ?? {}),
      suite: options.suite ?? baseConfig?.suite ?? "merged",
      filter: options.filter ?? "",
      activeTargets,
      ...(options.mergedInputs ? { mergedInputs: options.mergedInputs } : {}),
      allowTimeouts: Boolean(options.allowTimeouts ?? baseConfig?.allowTimeouts),
    },
    environment: resolvedEnv,
    benchmarks: mergedBenchmarks,
  };
}

function loadReportFiles(csvPaths, flagName) {
  const inputPaths = csvPaths.split(",").map((s) => s.trim()).filter(Boolean).map((p) => path.resolve(p));
  if (inputPaths.length === 0) {
    process.stderr.write(`run-cross-bench ${flagName}: at least one JSON file path is required\n`);
    process.exit(2);
  }
  const reports = [];
  for (const fp of inputPaths) {
    if (!existsSync(fp)) {
      process.stderr.write(`run-cross-bench ${flagName}: input file not found '${fp}'\n`);
      process.exit(2);
    }
    reports.push(JSON.parse(readFileSync(fp, "utf8")));
  }
  return { inputPaths, reports };
}

function runMergeReports(opts) {
  const { inputPaths, reports } = loadReportFiles(opts.merge, "--merge");
  const report = mergeBenchmarkReports(reports, {
    suite: "merged",
    mergedInputs: inputPaths.map((p) => path.basename(p)),
    allowTimeouts: opts.allowTimeouts,
    envPath: opts.envPath,
  });
  emitReportOutputs(report, opts);
}

async function main() {
  const opts = parseCli(process.argv.slice(2));
  if (opts.merge) {
    runMergeReports(opts);
    return;
  }
  const requested = opts.targets ? expandTargetSelection(opts.targets) : TARGET_CATALOG.map((t) => t.id);
  const probeOpts = { envPath: opts.envPath || undefined };
  if (!opts.strictTargets && opts.targets) probeOpts.onlyTargets = requested;
  const envInfo = probeEnvironment(probeOpts);

  const unpinRes = unpinCurrentProcess(envInfo);
  if (unpinRes?.restored) {
    process.stderr.write(
      `[pin-cpu] Restored full multi-core affinity (${unpinRes.prevMask} -> ${unpinRes.newMask}) for compilation; timed runs remain pinned to --pin-cpu ${opts.pinCpu || "none"}.\n`,
    );
  }

  if (opts.strictTargets && envInfo.missingRequired.length > 0) {
    process.stderr.write(`Missing required benchmark targets: ${envInfo.missingRequired.join(", ")}\n`);
    process.exit(2);
  }
  const activeTargets = requested.filter((tid) => envInfo.targets[tid]?.available);
  if (activeTargets.length === 0) {
    process.stderr.write("No available benchmark targets matched selection.\n");
    process.exit(2);
  }
  const benchmarks = discoverBenchmarks(opts);
  if (benchmarks.length === 0) {
    process.stderr.write(`No benchmarks discovered under ${opts.suitesDir} for suite='${opts.suite}' filter='${opts.filter}'.\n`);
    process.exit(2);
  }

  const buildDir = path.join(opts.outDir, "build");
  if (opts.clean && existsSync(buildDir)) rmSync(buildDir, { recursive: true, force: true });
  mkdirSync(buildDir, { recursive: true });
  const reuseBuild = opts.reuseBuild && !opts.clean;

  // Phase 1: Unpinned multi-core artifact compilation
  const artifactsByBench = benchmarks.map((bench) => {
    process.stderr.write(`[build] ${bench.id} (targets=${activeTargets.join(",")})\n`);
    return buildArtifactsForBench(envInfo, bench, activeTargets, buildDir, reuseBuild, opts.preferIdiomaticJs);
  });

  // Phase 2: Exclusive CPU-locked, single-core pinned measurement
  const lockPath = opts.noCpuLock
    ? ""
    : (opts.cpuLock || (opts.pinCpu
      ? path.join(os.tmpdir(), `tsfg-bench-cpu-${String(opts.pinCpu).replace(/[^a-zA-Z0-9_-]/g, "_")}.lock`)
      : ""));
  const benchReports = [];
  let allChecksumsMatch = true;
  let anyFailure = false;
  let anyTimeout = false;

  await withCpuLock(
    lockPath,
    opts.lockWaitMs,
    { pinCpu: opts.pinCpu || null, targets: activeTargets, benches: benchmarks.length },
    async () => {
      for (let bi = 0; bi < benchmarks.length; bi++) {
        const bench = benchmarks[bi];
        const artifacts = artifactsByBench[bi];
        process.stderr.write(`\n[bench] ${bench.id} (suite=${bench.suite}, inner=${bench.inner})\n`);
        const results = {};

        for (const tid of activeTargets) {
          const check = getArtifactError(tid, bench, artifacts);
          if (check?.skip) { results[tid] = { status: "skipped", reason: check.skip }; continue; }
          if (check?.err) { results[tid] = { status: "error", error: check.err }; anyFailure = true; continue; }
          try {
            const runs = [];
            for (let rep = 0; rep < opts.repeats; rep++) {
              runs.push(executeTargetSingleRepeat(envInfo, bench, tid, artifacts, opts));
            }
            results[tid] = aggregateRepeats(tid, runs);
            process.stderr.write(`  ${tid.padEnd(16)} median=${fmtMs(results[tid].medianMs).padStart(8)} ms  checksum=${results[tid].checksum}\n`);
          } catch (err) {
            if (err && err.code === "ETIMEDOUT") {
              results[tid] = { status: "timeout", error: String(err.message || err) };
              anyTimeout = true;
              process.stderr.write(`  ${tid.padEnd(16)} TIMEOUT: ${results[tid].error}\n`);
            } else {
              results[tid] = { status: "error", error: String(err.message || err) };
              anyFailure = true;
              process.stderr.write(`  ${tid.padEnd(16)} ERROR: ${results[tid].error}\n`);
            }
          }
        }

        let perfCounters = undefined;
        if (opts.perfStat) {
          perfCounters = {};
          if (artifacts.tsfgBc && results["tsfg-vm-norm"]?.status === "ok") {
            const vmArgs = ["--bench", String(artifacts.tsfgBc.fnIdx), "3", "--warmup", "1", "--fuel", String(bench.fuel), "--args", String(bench.inner)];
            if (artifacts.tsfgBc.initFns.length > 0) vmArgs.push("--init-fns", artifacts.tsfgBc.initFns.join(","));
            const c = runPerfStatOptional(envInfo, envInfo.tools.tsfgVmSafe, vmArgs, artifacts.tsfgBc.tbcBytes);
            if (c) perfCounters["tsfg-vm-norm"] = c;
          }
          if (artifacts["tsfg-aot-v2"] && results["tsfg-aot-v2"]?.status === "ok") {
            const c = runPerfStatOptional(envInfo, artifacts["tsfg-aot-v2"].exePath, [
              "--entry", "main", "--args", String(bench.inner), "--fuel", String(bench.fuel), "--bench-iters", "5", "--bench-warmup", "1",
            ]);
            if (c) perfCounters["tsfg-aot-v2"] = c;
          }
        }

        const oracle = verifyChecksums(bench.id, bench.expectedChecksum, activeTargets, results);
        if (oracle.checksumStatus !== "OK") allChecksumsMatch = false;

        benchReports.push({
          id: bench.id, suite: bench.suite, category: bench.category, inner: bench.inner, fuel: bench.fuel,
          isVariant: false, ...oracle, results,
          ...(perfCounters && Object.keys(perfCounters).length > 0 ? { perfCounters } : {}),
        });

        // Optional JS TypedArray SoA comparative variant (e.g. game-ecs-boids-typed.js)
        if (bench.typedJsPath && !opts.preferIdiomaticJs) {
          const jsActive = activeTargets.filter((t) => JS_TARGETS.has(t) && t !== "ts-v8-jit");
          if (jsActive.length > 0) {
            const varId = `${bench.id}-typed`;
            process.stderr.write(`\n[bench-variant] ${varId} (inner=${bench.inner})\n`);
            const varMjs = path.join(buildDir, "js-out", `${varId}.mjs`);
            mkdirSync(path.dirname(varMjs), { recursive: true });
            copyFileSync(bench.typedJsPath, varMjs);
            const varArtifacts = { js: { mjsPath: varMjs, tscCompileMs: 0 } };
            const varResults = {};
            for (const tid of jsActive) {
              try {
                const runs = [];
                for (let rep = 0; rep < opts.repeats; rep++) {
                  runs.push(executeTargetSingleRepeat(envInfo, bench, tid, varArtifacts, opts));
                }
                varResults[tid] = aggregateRepeats(tid, runs);
                process.stderr.write(`  ${tid.padEnd(16)} median=${fmtMs(varResults[tid].medianMs).padStart(8)} ms  checksum=${varResults[tid].checksum}\n`);
              } catch (err) {
                if (err && err.code === "ETIMEDOUT") {
                  varResults[tid] = { status: "timeout", error: String(err.message || err) };
                  anyTimeout = true;
                } else {
                  varResults[tid] = { status: "error", error: String(err.message || err) };
                  anyFailure = true;
                }
              }
            }
            const varOracle = verifyChecksums(varId, oracle.canonicalChecksum, jsActive, varResults);
            if (varOracle.checksumStatus !== "OK") allChecksumsMatch = false;
            benchReports.push({
              id: varId, suite: bench.suite, category: bench.category, inner: bench.inner, fuel: bench.fuel,
              isVariant: true, ...varOracle, results: varResults,
            });
          }
        }
      }
    },
  );

  const freshReport = {
    schemaVersion: "1", generatedAt: new Date().toISOString(), allChecksumsMatch, anyFailure, anyTimeout,
    config: {
      suite: opts.suite, filter: opts.filter, activeTargets, repeats: opts.repeats,
      warmup: opts.warmup, iters: opts.iters, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs,
      timeoutMs: opts.timeoutMs, allowTimeouts: opts.allowTimeouts, pinCpu: opts.pinCpu || null,
      ...(opts.preferIdiomaticJs ? { preferIdiomaticJs: true } : {}),
    },
    environment: { host: envInfo.host, capabilities: envInfo.capabilities, targets: envInfo.targets },
    benchmarks: benchReports,
  };

  let finalReport = freshReport;
  if (opts.baselineCache) {
    const { inputPaths, reports: cachedReports } = loadReportFiles(opts.baselineCache, "--baseline-cache");
    const expectedChecksums = new Map(
      benchmarks.filter((b) => b.expectedChecksum !== null).map((b) => [b.id, b.expectedChecksum]),
    );
    finalReport = mergeBenchmarkReports([...cachedReports, freshReport], {
      restrictToBenchmarkIds: benchReports.map((b) => b.id),
      expectedChecksums,
      suite: opts.suite,
      filter: opts.filter,
      mergedInputs: [...inputPaths.map((p) => path.basename(p)), "fresh"],
      allowTimeouts: opts.allowTimeouts,
      envPath: opts.envPath,
    });
  }

  emitReportOutputs(finalReport, opts);
}

function isMainModule() {
  if (!process.argv[1]) return false;
  return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
}

if (isMainModule()) {
  main().catch((err) => {
    process.stderr.write(`run-cross-bench fatal error: ${err?.stack || err}\n`);
    process.exit(2);
  });
}
