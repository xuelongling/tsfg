// SPDX-License-Identifier: MIT
// Unified cross-language specialty benchmark orchestrator for tests/bench/native-extra/.
// Covers:
//   1. vec3d-trs-skinning
//   2. ecs-100k-soa
//   3. host-vec4-pingpong
//   4. spatial-grid-100k
//   5. snapshot-cow-100k
//
// Usage:
//   node tests/bench/native-extra/run-cross-specialty.mjs
//     [--only suite1,suite2] [--repeats M] [--warmup W] [--iters N]
//     [--pin-cpu core] [--out-json path] [--build-dir dir] [--smoke] [--env path]

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { probeEnvironment, REPO_ROOT } from "../env-probe.mjs";
import { wrapPinnedCommand } from "../shims/pin-cpu.mjs";
import {
  compileTsfgAotTarget, compileTsfgBytecode,
  runTsfgAotTarget, runTsfgVmTarget,
} from "../shims/harness-tsfg.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const SHIMS_DIR = path.resolve(THIS_DIR, "../shims");
const HARNESS_NODE = path.join(SHIMS_DIR, "harness-node.mjs");
const HARNESS_QJS = path.join(SHIMS_DIR, "harness-qjs.js");
const HARNESS_LUAJIT = path.join(SHIMS_DIR, "harness-luajit.lua");
const RUNTIME_ROOT_ZIG = path.join(REPO_ROOT, "runtime", "tsfg-runtime.zig");
const DEFAULT_BUILD_DIR = process.platform === "win32"
  ? "E:\\tsfg-build\\tmp\\bench-specialty"
  : path.join(REPO_ROOT, "out", "bench-specialty");

const ALL_SUITES = [
  "vec3d-trs-skinning",
  "ecs-100k-soa",
  "host-vec4-pingpong",
  "spatial-grid-100k",
  "snapshot-cow-100k",
];

function parseCli(argv) {
  const opts = {
    only: [...ALL_SUITES],
    repeats: 3,
    warmup: 2,
    iters: 7,
    minMs: 0,
    maxSampleMs: 30000,
    timeoutMs: 180000,
    pinCpu: "",
    outJson: "",
    buildDir: DEFAULT_BUILD_DIR,
    envPath: "",
    smoke: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--only" && i + 1 < argv.length) {
      opts.only = argv[++i].split(",").map((s) => s.trim()).filter(Boolean);
    } else if (a === "--repeats" && i + 1 < argv.length) opts.repeats = Math.max(1, Number.parseInt(argv[++i], 10) || 1);
    else if (a === "--warmup" && i + 1 < argv.length) opts.warmup = Math.max(0, Number.parseInt(argv[++i], 10) || 0);
    else if (a === "--iters" && i + 1 < argv.length) opts.iters = Math.max(1, Number.parseInt(argv[++i], 10) || 1);
    else if (a === "--min-ms" && i + 1 < argv.length) opts.minMs = Math.max(0, Number.parseFloat(argv[++i]) || 0);
    else if (a === "--pin-cpu" && i + 1 < argv.length) opts.pinCpu = argv[++i];
    else if (a === "--out-json" && i + 1 < argv.length) opts.outJson = path.resolve(argv[++i]);
    else if (a === "--build-dir" && i + 1 < argv.length) opts.buildDir = path.resolve(argv[++i]);
    else if (a === "--env" && i + 1 < argv.length) opts.envPath = argv[++i];
    else if (a === "--smoke") {
      opts.smoke = true;
      opts.repeats = 1;
      opts.warmup = 0;
      opts.iters = 1;
      opts.minMs = 0;
      opts.pinCpu = "";
    } else if (a === "--help" || a === "-h") {
      process.stdout.write(
        "Usage: node tests/bench/native-extra/run-cross-specialty.mjs [--only s1,s2] [--repeats M] [--warmup W] [--iters N] [--pin-cpu core] [--out-json file] [--build-dir dir] [--smoke]\n",
      );
      process.exit(0);
    }
  }
  return opts;
}

function parseLastJsonLine(stdout) {
  const lines = (stdout ?? "").split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith("{") && lines[i].endsWith("}")) {
      try { return JSON.parse(lines[i]); } catch { /* skip */ }
    }
  }
  return null;
}

function runCmd(cmd, args, opts = {}) {
  const pinned = wrapPinnedCommand(cmd, args, opts.pinCpu, opts.envInfo);
  const res = spawnSync(pinned.cmd, pinned.args, {
    encoding: "utf8",
    timeout: opts.timeoutMs ?? 180000,
    maxBuffer: 32 * 1024 * 1024,
    cwd: opts.cwd,
    env: opts.env ? { ...process.env, ...opts.env } : process.env,
  });
  return {
    ok: !res.error && res.status === 0,
    status: res.status ?? -1,
    stdout: res.stdout ?? "",
    stderr: res.stderr ?? "",
    error: res.error ? String(res.error) : "",
  };
}

function medianMsFromSamplesNs(samplesNs) {
  if (!Array.isArray(samplesNs) || samplesNs.length === 0) return null;
  const sorted = samplesNs.map((ns) => ns / 1e6).sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return Number((sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2).toFixed(4));
}

function compileCpp(envInfo, srcPath, outExe, isO3) {
  mkdirSync(path.dirname(outExe), { recursive: true });
  const flags = isO3
    ? ["-std=c++20", "-O3", "-march=native"]
    : ["-std=c++20", "-O2", "-march=x86-64-v2", "-fno-fast-math"];
  const libs = process.platform === "win32" ? [] : ["-lm", "-ldl"];
  const res = runCmd(envInfo.tools.clangxx, [...flags, srcPath, "-o", outExe, ...libs]);
  if (!res.ok || !existsSync(outExe)) {
    throw new Error(`clang++ failed (${path.basename(srcPath)}): ${res.stderr || res.stdout}`);
  }
  return outExe;
}

function compileSharedC(envInfo, srcPath, outLib) {
  mkdirSync(path.dirname(outLib), { recursive: true });
  const target = process.platform === "win32"
    ? "x86_64-windows-msvc"
    : `${process.arch === "arm64" ? "aarch64" : "x86_64"}-linux-gnu`;
  const args = [
    "cc", "-std=c11", "-O2", "-fno-fast-math", "-ffp-contract=off",
    "-shared", "-target", target, srcPath, "-o", outLib,
  ];
  const res = runCmd(envInfo.tools.zig, args);
  if (!res.ok || !existsSync(outLib)) {
    throw new Error(`zig cc shared failed (${path.basename(srcPath)}): ${res.stderr || res.stdout}`);
  }
  return outLib;
}

function compileZigWithRt(envInfo, rootZig, outExe, buildDir) {
  mkdirSync(path.dirname(outExe), { recursive: true });
  const cacheDir = path.join(path.dirname(buildDir), "zig-cache");
  const target = process.platform === "win32"
    ? "x86_64-windows-msvc"
    : `${process.arch === "arm64" ? "aarch64" : "x86_64"}-linux-gnu`;
  const args = [
    "build-exe", "-O", "ReleaseFast",
    "-target", target,
    "-mcpu=x86_64_v2",
    "--cache-dir", cacheDir,
    "--dep", "rt",
    `-Mroot=${rootZig}`,
    `-Mrt=${RUNTIME_ROOT_ZIG}`,
    `-femit-bin=${outExe}`,
  ];
  if (process.platform !== "win32") args.push("-lc");
  const res = runCmd(envInfo.tools.zig, args, { env: envInfo.tsfgEnv, timeoutMs: 300000 });
  if (!res.ok || !existsSync(outExe)) {
    throw new Error(`zig build-exe failed (${path.basename(rootZig)}): ${res.stderr || res.stdout}`);
  }
  return outExe;
}

function probeNodeApiHeader() {
  const candidates = process.platform === "win32"
    ? [
        path.join(path.dirname(process.execPath), "include", "node", "node_api.h"),
        "E:\\env\\node-v24.18.0-win-x64\\include\\node\\node_api.h",
        "E:\\env\\node\\include\\node\\node_api.h",
        "E:\\env\\node-v22.16.0-win-x64\\include\\node\\node_api.h",
      ]
    : [
        path.join(path.dirname(process.execPath), "..", "include", "node", "node_api.h"),
        "/usr/include/node/node_api.h",
      ];
  return candidates.find((p) => existsSync(p)) ?? null;
}

function runJson(cmd, args, opts) {
  const res = runCmd(cmd, args, opts);
  if (!res.ok) throw new Error(`${path.basename(cmd)} failed (${res.status}): ${res.stderr || res.stdout}`);
  const parsed = parseLastJsonLine(res.stdout);
  if (!parsed || parsed.status !== "ok") throw new Error(`Invalid JSON from ${path.basename(cmd)}: ${res.stdout}`);
  return parsed;
}

function runStandardSuiteTarget(envInfo, label, cmd, args, opts, extraEnv = null) {
  const samplesNs = [];
  let checksum = null;
  for (let r = 0; r < opts.repeats; r++) {
    const parsed = runJson(cmd, args, { pinCpu: opts.pinCpu, envInfo, env: extraEnv, timeoutMs: opts.timeoutMs });
    if (checksum === null) checksum = parsed.checksum | 0;
    else if ((parsed.checksum | 0) !== checksum) throw new Error(`${label} repeat checksum drift`);
    if (Array.isArray(parsed.samplesNs)) samplesNs.push(...parsed.samplesNs);
  }
  return { status: "ok", checksum, medianMs: medianMsFromSamplesNs(samplesNs), repeats: opts.repeats };
}

function runQjsInlineModule(envInfo, modulePath, exprJs, opts) {
  const modUrl = modulePath.replace(/\\/g, "/");
  const script = path.join(opts.buildDir, `qjs-eval-${path.basename(modulePath, ".mjs")}.js`);
  const code = [
    'import * as std from "std";',
    'import * as os from "os";',
    `import(${JSON.stringify(modUrl)}).then((m) => {`,
    "  const nowMs = () => os.now();",
    `  const res = ${exprJs};`,
    '  std.out.puts(JSON.stringify(res) + "\\n");',
    "  std.out.flush();",
    "  std.exit(0);",
    "}, (err) => { std.err.puts(String(err) + '\\n'); std.exit(2); });",
    "",
  ].join("\n");
  mkdirSync(opts.buildDir, { recursive: true });
  writeFileSync(script, code, "utf8");
  return runJson(envInfo.tools.qjs, ["--std", "-m", script], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
}

function exeExt() { return process.platform === "win32" ? ".exe" : ""; }
function dllExt() { return process.platform === "win32" ? ".dll" : ".so"; }

function safeRun(targetMap, key, fn) {
  try {
    targetMap[key] = fn();
  } catch (err) {
    targetMap[key] = { status: "error", error: String(err?.message ?? err) };
  }
}

function runVec3dTrs(envInfo, opts) {
  const results = {};
  const expected = 1023377803;
  const srcTs = path.join(THIS_DIR, "vec3d-trs-skinning.ts");
  const srcCpp = path.join(THIS_DIR, "vec3d-trs-ref.cpp");
  const srcMjs = path.join(THIS_DIR, "vec3d-trs-idiom.mjs");
  const srcLua = path.join(THIS_DIR, "vec3d-trs-skinning.lua");
  const inner = 64;
  const flags = ["--warmup", String(opts.warmup), "--iters", String(opts.iters), "--inner", String(inner), "--min-ms", String(opts.minMs), "--max-sample-ms", String(opts.maxSampleMs)];
  const buildSub = path.join(opts.buildDir, "vec3d-trs");

  safeRun(results, "cpp-o2-v2", () => {
    const exe = compileCpp(envInfo, srcCpp, path.join(buildSub, `vec3d-trs.o2${exeExt()}`), false);
    return runStandardSuiteTarget(envInfo, "cpp-o2-v2", exe, flags, opts);
  });
  safeRun(results, "cpp-o3-native", () => {
    const exe = compileCpp(envInfo, srcCpp, path.join(buildSub, `vec3d-trs.o3${exeExt()}`), true);
    return runStandardSuiteTarget(envInfo, "cpp-o3-native", exe, flags, opts);
  });
  if (envInfo.tools.node) {
    safeRun(results, "v8-jit", () => runStandardSuiteTarget(envInfo, "v8-jit", envInfo.tools.node, [HARNESS_NODE, srcMjs, ...flags], opts));
    safeRun(results, "v8-jitless", () => runStandardSuiteTarget(envInfo, "v8-jitless", envInfo.tools.node, ["--jitless", HARNESS_NODE, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.bun) {
    safeRun(results, "jsc-jit", () => runStandardSuiteTarget(envInfo, "jsc-jit", envInfo.tools.bun, [HARNESS_NODE, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.qjs) {
    safeRun(results, "quickjs", () => runStandardSuiteTarget(envInfo, "quickjs", envInfo.tools.qjs, ["--std", "-m", HARNESS_QJS, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.luajit) {
    safeRun(results, "luajit-jit", () => runStandardSuiteTarget(envInfo, "luajit-jit", envInfo.tools.luajit, [HARNESS_LUAJIT, srcLua, ...flags], opts));
    safeRun(results, "luajit-interp", () => runStandardSuiteTarget(envInfo, "luajit-interp", envInfo.tools.luajit, ["-joff", HARNESS_LUAJIT, srcLua, ...flags], opts));
  }
  if (envInfo.tools.tsfgc) {
    let bcArt = null;
    safeRun(results, "tsfg-vm-fast", () => {
      bcArt = compileTsfgBytecode(envInfo, srcTs, buildSub, "vec3d-trs-skinning");
      const r = runTsfgVmTarget(envInfo, "tsfg-vm-fast", bcArt, { warmup: opts.warmup, iters: opts.iters, inner, fuel: 500000000, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs, timeoutMs: opts.timeoutMs, pinCpu: opts.pinCpu });
      return { status: "ok", checksum: r.checksum, medianMs: medianMsFromSamplesNs(r.samplesNs), gcAllocs: r.gcAllocs };
    });
    if (bcArt && envInfo.targets["tsfg-vm-stencil"]?.available) {
      safeRun(results, "tsfg-vm-stencil", () => {
        const r = runTsfgVmTarget(envInfo, "tsfg-vm-stencil", bcArt, { warmup: opts.warmup, iters: opts.iters, inner, fuel: 500000000, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs, timeoutMs: opts.timeoutMs, pinCpu: opts.pinCpu });
        return { status: "ok", checksum: r.checksum, medianMs: medianMsFromSamplesNs(r.samplesNs), gcAllocs: r.gcAllocs };
      });
    }
    for (const tid of ["tsfg-aot-v2", "tsfg-aot-avx2"]) {
      if (!envInfo.targets[tid]?.available) continue;
      safeRun(results, tid, () => {
        const aot = compileTsfgAotTarget(envInfo, tid, srcTs, buildSub, "vec3d-trs-skinning");
        const r = runTsfgAotTarget(envInfo, tid, aot, { warmup: opts.warmup, iters: opts.iters, inner, fuel: 500000000, minMs: opts.minMs, maxSampleMs: opts.maxSampleMs, timeoutMs: opts.timeoutMs, pinCpu: opts.pinCpu });
        return { status: "ok", checksum: r.checksum, medianMs: medianMsFromSamplesNs(r.samplesNs), gcAllocs: r.gcAllocs };
      });
    }
  }

  for (const [k, v] of Object.entries(results)) {
    if (v.status === "ok") {
      v.matchesCanonical = v.checksum === expected;
      if (v.checksum !== expected) v.note = `delta-vs-${expected} (likely f64 intermediate / contraction)`;
    }
  }
  return { expectedChecksum: expected, results };
}

function runEcs100kSoa(envInfo, opts) {
  const results = {};
  const srcCpp = path.join(THIS_DIR, "ecs_ref.cpp");
  const srcMjs = path.join(THIS_DIR, "ecs-100k-soa.mjs");
  const srcLua = path.join(THIS_DIR, "ecs_ref.lua");
  const srcTblLua = path.join(THIS_DIR, "ecs_tbl.lua");
  const srcSystemsTs = path.join(THIS_DIR, "systems.ts");
  const srcHarnessZig = path.join(THIS_DIR, "s10_harness.zig");
  const inner = 60;
  const flags = ["--warmup", String(opts.warmup), "--iters", String(opts.iters), "--inner", String(inner), "--min-ms", String(opts.minMs), "--max-sample-ms", String(opts.maxSampleMs)];
  const buildSub = path.join(opts.buildDir, "ecs-100k");

  safeRun(results, "cpp-o2-v2", () => {
    const exe = compileCpp(envInfo, srcCpp, path.join(buildSub, `ecs-ref.o2${exeExt()}`), false);
    return runStandardSuiteTarget(envInfo, "cpp-o2-v2", exe, flags, opts);
  });
  safeRun(results, "cpp-o3-native", () => {
    const exe = compileCpp(envInfo, srcCpp, path.join(buildSub, `ecs-ref.o3${exeExt()}`), true);
    return runStandardSuiteTarget(envInfo, "cpp-o3-native", exe, flags, opts);
  });
  if (envInfo.tools.node) {
    safeRun(results, "v8-jit", () => runStandardSuiteTarget(envInfo, "v8-jit", envInfo.tools.node, [HARNESS_NODE, srcMjs, ...flags], opts));
    safeRun(results, "v8-jitless", () => runStandardSuiteTarget(envInfo, "v8-jitless", envInfo.tools.node, ["--jitless", HARNESS_NODE, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.bun) {
    safeRun(results, "jsc-jit", () => runStandardSuiteTarget(envInfo, "jsc-jit", envInfo.tools.bun, [HARNESS_NODE, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.qjs) {
    safeRun(results, "quickjs", () => runStandardSuiteTarget(envInfo, "quickjs", envInfo.tools.qjs, ["--std", "-m", HARNESS_QJS, srcMjs, ...flags], opts));
  }
  if (envInfo.tools.luajit) {
    safeRun(results, "luajit-jit", () => runStandardSuiteTarget(envInfo, "luajit-jit", envInfo.tools.luajit, [HARNESS_LUAJIT, srcLua, ...flags], opts));
    safeRun(results, "luajit-interp", () => runStandardSuiteTarget(envInfo, "luajit-interp", envInfo.tools.luajit, ["-joff", HARNESS_LUAJIT, srcLua, ...flags], opts));
    safeRun(results, "luajit-tbl-f64-jit", () => runStandardSuiteTarget(envInfo, "luajit-tbl-f64-jit", envInfo.tools.luajit, [HARNESS_LUAJIT, srcTblLua, ...flags], opts));
  }
  if (envInfo.tools.tsfgc && envInfo.tools.zig) {
    safeRun(results, "tsfg-s10-harness", () => {
      mkdirSync(buildSub, { recursive: true });
      const tbcPath = path.join(buildSub, "systems.tbc");
      const dllPath = path.join(buildSub, `systems${dllExt()}`);
      const tbcRes = runCmd(envInfo.tools.tsfgc, ["--ts", srcSystemsTs, "--emit", "r05-bytecode", "--entry", "main", "--out", tbcPath], { env: envInfo.tsfgEnv });
      if (!tbcRes.ok) throw new Error(`systems.tbc compile failed: ${tbcRes.stderr || tbcRes.stdout}`);
      const dllRes = runCmd(envInfo.tools.tsfgc, ["aot", srcSystemsTs, "--mode", "dll", "--profile", "release", "--out", dllPath], { env: envInfo.tsfgEnv, timeoutMs: 240000 });
      if (!dllRes.ok) throw new Error(`systems.dll compile failed: ${dllRes.stderr || dllRes.stdout}`);
      const harnessExe = compileZigWithRt(envInfo, srcHarnessZig, path.join(buildSub, `s10-harness${exeExt()}`), buildSub);
      const parsed = runJson(harnessExe, [tbcPath, dllPath, "100000", String(inner)], { pinCpu: opts.pinCpu, envInfo, env: envInfo.tsfgEnv, timeoutMs: opts.timeoutMs });
      return {
        status: "ok",
        checksum: parsed.checksumAotV2,
        checksumVmVcol: parsed.checksumVmVcol,
        checksumAotV2: parsed.checksumAotV2,
        checksumAotAvx2: parsed.checksumAotAvx2,
        sha256VmVcol: parsed.sha256VmVcol,
        sha256AotV2: parsed.sha256AotV2,
        sha256AotAvx2: parsed.sha256AotAvx2,
        vmVcolMs: parsed.vmVcolMs,
        aotV2Ms: parsed.aotV2Ms,
        aotAvx2Ms: parsed.aotAvx2Ms,
        checkedDivOk: parsed.checkedDivOk,
        branchingFallbackOk: parsed.branchingFallbackOk,
      };
    });
  }
  const canonical = results["tsfg-s10-harness"]?.checksumAotV2 ?? results["cpp-o2-v2"]?.checksum ?? null;
  for (const [k, v] of Object.entries(results)) {
    if (v.status === "ok" && canonical !== null && typeof v.checksum === "number") {
      v.matchesCanonical = v.checksum === canonical;
      if (v.checksum !== canonical) {
        v.note = k === "luajit-tbl-f64-jit"
          ? "pure-f64-table-delta"
          : `delta-vs-${canonical} (FMA / f64 intermediate on entity-0 triplet)`;
      }
    }
  }
  return { expectedChecksum: canonical, results };
}

function runHostVec4Pingpong(envInfo, opts) {
  const results = {};
  const buildSub = path.join(opts.buildDir, "host-vec4");
  const dllPath = path.join(buildSub, `vec4_host${dllExt()}`);
  const dllSrc = path.join(THIS_DIR, "vec4-host-dll.c");
  const cppSrc = path.join(THIS_DIR, "host-vec4-pingpong-ref.cpp");
  const luaSrc = path.join(THIS_DIR, "host-vec4-pingpong.lua");
  const bunSrc = path.join(THIS_DIR, "host-vec4-pingpong-bun.mjs");
  const nodeSrc = path.join(THIS_DIR, "host-vec4-pingpong-node.mjs");
  const zigSrc = path.join(THIS_DIR, "cross-tier-vec-pingpong.zig");
  const calls = 100000;
  const flags = ["--warmup", String(opts.warmup), "--iters", String(opts.iters), "--inner", String(calls), "--min-ms", String(opts.minMs), "--max-sample-ms", String(opts.maxSampleMs)];

  const nodeApiHeader = probeNodeApiHeader();
  compileSharedC(envInfo, dllSrc, dllPath);
  const dllEnv = { VEC4_HOST_DLL: dllPath };

  const attachPerCall = (r, mechanism) => {
    if (r.status === "ok" && typeof r.medianMs === "number") {
      r.totalMs = r.medianMs;
      r.nsPerCall = Number(((r.medianMs * 1e6) / calls).toFixed(3));
      r.mechanism = mechanism;
    }
    return r;
  };

  safeRun(results, "cpp-o2-v2", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `host-vec4.o2${exeExt()}`), false);
    return attachPerCall(runStandardSuiteTarget(envInfo, "cpp-o2-v2", exe, flags, opts, dllEnv), "direct-dll-fnptr");
  });
  safeRun(results, "cpp-o3-native", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `host-vec4.o3${exeExt()}`), true);
    return attachPerCall(runStandardSuiteTarget(envInfo, "cpp-o3-native", exe, flags, opts, dllEnv), "direct-dll-fnptr");
  });
  if (envInfo.tools.luajit) {
    safeRun(results, "luajit-jit", () => attachPerCall(runStandardSuiteTarget(envInfo, "luajit-jit", envInfo.tools.luajit, [HARNESS_LUAJIT, luaSrc, ...flags], opts, dllEnv), "luajit-ffi-dlopen"));
    safeRun(results, "luajit-interp", () => attachPerCall(runStandardSuiteTarget(envInfo, "luajit-interp", envInfo.tools.luajit, ["-joff", HARNESS_LUAJIT, luaSrc, ...flags], opts, dllEnv), "luajit-ffi-dlopen"));
  }
  if (envInfo.tools.bun) {
    safeRun(results, "jsc-jit", () => attachPerCall(runStandardSuiteTarget(envInfo, "jsc-jit", envInfo.tools.bun, [HARNESS_NODE, bunSrc, ...flags], opts, dllEnv), "bun-ffi-dlopen"));
  }
  if (envInfo.tools.node) {
    const mech = nodeApiHeader ? "napi-addon-available-unwired" : "js-callback-fallback (node_api.h unavailable)";
    safeRun(results, "v8-jit", () => attachPerCall(runStandardSuiteTarget(envInfo, "v8-jit", envInfo.tools.node, [HARNESS_NODE, nodeSrc, ...flags], opts), mech));
    safeRun(results, "v8-jitless", () => attachPerCall(runStandardSuiteTarget(envInfo, "v8-jitless", envInfo.tools.node, ["--jitless", HARNESS_NODE, nodeSrc, ...flags], opts), mech));
  }
  if (envInfo.tools.zig) {
    safeRun(results, "tsfg-cross-tier", () => {
      const exe = compileZigWithRt(envInfo, zigSrc, path.join(buildSub, `cross-tier-vec-pingpong${exeExt()}`), buildSub);
      const res = runCmd(exe, [], { pinCpu: opts.pinCpu, envInfo, env: envInfo.tsfgEnv, timeoutMs: opts.timeoutMs });
      if (!res.ok) throw new Error(`cross-tier-vec-pingpong failed: ${res.stderr || res.stdout}`);
      const parsed = parseLastJsonLine(res.stdout);
      if (!parsed) throw new Error(`cross-tier-vec-pingpong invalid JSON: ${res.stdout}`);
      return {
        status: "ok",
        mechanism: "tsfg-unboxed-vm-aot-pingpong",
        calls: parsed.calls,
        totalCallNs: parsed.totalCallNs,
        directAotFnNs: parsed.directAotFnNs,
        bridgeOverheadNs: parsed.bridgeOverheadNs,
        fullAotFrameMs: parsed.fullAotFrameMs,
        hybrid95_5FrameMs: parsed.hybrid95_5FrameMs,
        hybridToAotRatio: parsed.hybridToAotRatio,
        sink: parsed.sink,
      };
    });
  }
  const canonical = results["cpp-o2-v2"]?.checksum ?? null;
  for (const v of Object.values(results)) {
    if (v.status === "ok" && canonical !== null && typeof v.checksum === "number") {
      v.matchesCanonical = v.checksum === canonical;
    }
  }
  return { nodeApiHeader, expectedChecksum: canonical, results };
}

function runSpatialGrid100k(envInfo, opts) {
  const results = {};
  const buildSub = path.join(opts.buildDir, "spatial-grid");
  const cppSrc = path.join(THIS_DIR, "spatial-grid-ref.cpp");
  const mjsSrc = path.join(THIS_DIR, "spatial-grid-ref.mjs");
  const luaSrc = path.join(THIS_DIR, "spatial-grid-ref.lua");
  const zigSrc = path.join(THIS_DIR, "spatial-grid-bench.zig");
  const splitFlags = opts.smoke ? ["--smoke"] : ["--warmup", String(opts.warmup), "--iters", String(opts.iters)];

  if (envInfo.tools.zig) {
    safeRun(results, "tsfg-runtime-releasefast", () => {
      const exe = compileZigWithRt(envInfo, zigSrc, path.join(buildSub, `spatial-grid-bench${exeExt()}`), buildSub);
      return runJson(exe, splitFlags, { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
    });
  }
  safeRun(results, "cpp-o2-v2", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `spatial-grid.o2${exeExt()}`), false);
    return runJson(exe, splitFlags, { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
  });
  safeRun(results, "cpp-o3-native", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `spatial-grid.o3${exeExt()}`), true);
    return runJson(exe, splitFlags, { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
  });
  if (envInfo.tools.node) {
    safeRun(results, "v8-jit", () => runJson(envInfo.tools.node, [mjsSrc, ...splitFlags], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
    safeRun(results, "v8-jitless", () => runJson(envInfo.tools.node, ["--jitless", mjsSrc, ...splitFlags], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  if (envInfo.tools.bun) {
    safeRun(results, "jsc-jit", () => runJson(envInfo.tools.bun, [mjsSrc, ...splitFlags], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  if (envInfo.tools.qjs) {
    safeRun(results, "quickjs", () => runQjsInlineModule(envInfo, mjsSrc, `m.runSpatialGrid(${opts.smoke ? 0 : opts.warmup}, ${opts.smoke ? 1 : opts.iters}, nowMs)`, opts));
  }
  if (envInfo.tools.luajit) {
    safeRun(results, "luajit-jit", () => runJson(envInfo.tools.luajit, [luaSrc, ...splitFlags], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
    safeRun(results, "luajit-interp", () => runJson(envInfo.tools.luajit, ["-joff", luaSrc, ...splitFlags], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  const canonical = results["tsfg-runtime-releasefast"]?.totalHits ?? results["cpp-o2-v2"]?.totalHits ?? null;
  for (const v of Object.values(results)) {
    if (v.status === "ok" && canonical !== null) {
      v.matchesCanonical = v.totalHits === canonical;
    }
  }
  return { expectedTotalHits: canonical, results };
}

function runSnapshotCow100k(envInfo, opts) {
  const results = {};
  const buildSub = path.join(opts.buildDir, "snapshot-cow");
  const cppSrc = path.join(THIS_DIR, "snapshot-cow-ref.cpp");
  const mjsSrc = path.join(THIS_DIR, "snapshot-cow-ref.mjs");
  const luaSrc = path.join(THIS_DIR, "snapshot-cow-ref.lua");
  const zigSrc = path.join(THIS_DIR, "snapshot-cow-bench.zig");
  const frames = 600;

  if (envInfo.tools.zig) {
    safeRun(results, "tsfg-runtime-releasefast", () => {
      const exe = compileZigWithRt(envInfo, zigSrc, path.join(buildSub, `snapshot-cow-bench${exeExt()}`), buildSub);
      return runJson(exe, ["--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
    });
  }
  safeRun(results, "cpp-o2-v2", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `snapshot-cow.o2${exeExt()}`), false);
    return runJson(exe, ["--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
  });
  safeRun(results, "cpp-o3-native", () => {
    const exe = compileCpp(envInfo, cppSrc, path.join(buildSub, `snapshot-cow.o3${exeExt()}`), true);
    return runJson(exe, ["--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs });
  });
  if (envInfo.tools.node) {
    safeRun(results, "v8-jit", () => runJson(envInfo.tools.node, [mjsSrc, "--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
    safeRun(results, "v8-jitless", () => runJson(envInfo.tools.node, ["--jitless", mjsSrc, "--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  if (envInfo.tools.bun) {
    safeRun(results, "jsc-jit", () => runJson(envInfo.tools.bun, [mjsSrc, "--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  if (envInfo.tools.qjs) {
    safeRun(results, "quickjs", () => runQjsInlineModule(envInfo, mjsSrc, `m.runSnapshotCow(${frames}, nowMs)`, opts));
  }
  if (envInfo.tools.luajit) {
    safeRun(results, "luajit-jit", () => runJson(envInfo.tools.luajit, [luaSrc, "--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
    safeRun(results, "luajit-interp", () => runJson(envInfo.tools.luajit, ["-joff", luaSrc, "--frames", String(frames)], { pinCpu: opts.pinCpu, envInfo, timeoutMs: opts.timeoutMs }));
  }
  const canonical = results["tsfg-runtime-releasefast"]?.checksum ?? results["cpp-o2-v2"]?.checksum ?? null;
  for (const v of Object.values(results)) {
    if (v.status === "ok" && canonical !== null && typeof v.checksum === "number") {
      v.matchesCanonical = v.checksum === canonical;
    }
  }
  return { expectedChecksum: canonical, results };
}

function main() {
  const opts = parseCli(process.argv.slice(2));
  const envInfo = probeEnvironment({ envPath: opts.envPath || undefined });
  mkdirSync(opts.buildDir, { recursive: true });

  const runners = {
    "vec3d-trs-skinning": runVec3dTrs,
    "ecs-100k-soa": runEcs100kSoa,
    "host-vec4-pingpong": runHostVec4Pingpong,
    "spatial-grid-100k": runSpatialGrid100k,
    "snapshot-cow-100k": runSnapshotCow100k,
  };

  const report = {
    schemaVersion: "1",
    generatedAt: new Date().toISOString(),
    mode: opts.smoke ? "smoke" : "bench",
    pinCpu: opts.pinCpu || null,
    buildDir: opts.buildDir,
    nodeApiHeader: probeNodeApiHeader(),
    suites: {},
  };

  for (const suite of opts.only) {
    const fn = runners[suite];
    if (!fn) throw new Error(`Unknown specialty suite: '${suite}'`);
    process.stderr.write(`[specialty] running ${suite} (${report.mode})...\n`);
    report.suites[suite] = fn(envInfo, opts);
  }

  const text = `${JSON.stringify(report, null, 2)}\n`;
  if (opts.outJson) {
    mkdirSync(path.dirname(opts.outJson), { recursive: true });
    writeFileSync(opts.outJson, text, "utf8");
  }
  process.stdout.write(text);
}

main();
