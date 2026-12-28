// SPDX-License-Identifier: MIT
// Hardware, OS, and cross-language runtime environment probe for `tests/bench`.
// Reads optional `<workspace>/.scratch/bench-env.json` (or `TSFG_BENCH_ENV` / `--env`)
// with automatic repo-relative and PATH fallback discovery. Zero hardcoded machine paths.

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureWin32PinLauncher } from "./shims/pin-cpu.mjs";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
export const REPO_ROOT = path.resolve(THIS_DIR, "../..");
export const WORKSPACE_ROOT = path.resolve(REPO_ROOT, "..");
export const DEFAULT_SCRATCH_TOOLS = path.join(WORKSPACE_ROOT, ".scratch", "bench-tools");
export const DEFAULT_ENV_MANIFEST = path.join(WORKSPACE_ROOT, ".scratch", "bench-env.json");

export const TARGET_CATALOG = [
  // G1: Pure interpreters (no runtime machine code generation)
  { id: "tsfg-vm-norm", group: "G1", required: true, label: "tsfg-vm (ReleaseSafe + Fused + Fuel)" },
  { id: "tsfg-vm-unfused", group: "G1", required: true, label: "tsfg-vm (ReleaseSafe + Unfused + Fuel)" },
  { id: "tsfg-vm-pgo", group: "G1", required: true, label: "tsfg-vm (ReleaseSafe + PGO + Fuel)" },
  { id: "tsfg-vm-nofuel", group: "G1", required: false, label: "tsfg-vm (ReleaseSafe + Fused + No-Fuel)" },
  { id: "tsfg-vm-fast", group: "G1", required: true, label: "tsfg-vm (ReleaseFast + Fused)" },
  { id: "tsfg-vm-stencil", group: "G1", required: false, label: "tsfg-vm (ReleaseFast + Fused + --stencil)" },
  { id: "quickjs", group: "G1", required: true, label: "QuickJS (qjs)" },
  { id: "v8-jitless", group: "G1", required: true, label: "Node.js V8 Ignition (--jitless)" },
  { id: "luajit-interp", group: "G1", required: false, label: "LuaJIT Interpreter (-joff)" },
  // G2: Mainstream JITs
  { id: "v8-jit", group: "G2", required: true, label: "Node.js V8 JIT" },
  { id: "ts-v8-jit", group: "G2", required: true, label: "TypeScript (tsc) -> Node.js V8 JIT" },
  { id: "jsc-jit", group: "G2", required: false, label: "Bun JavaScriptCore JIT" },
  { id: "luajit-jit", group: "G2", required: true, label: "LuaJIT Trace-JIT" },
  // G3: Native AOT
  { id: "tsfg-aot-v2", group: "G3", required: true, label: "tsfg-aot (release x86-64-v2)" },
  { id: "tsfg-aot-avx2", group: "G3", required: true, label: "tsfg-aot (release-lto avx2)" },
  { id: "tsfg-aot-avx2-fastmath", group: "G3", required: false, label: "tsfg-aot (release-lto avx2 @fast_math)" },
  { id: "cpp-o2-v2", group: "G3", required: true, label: "C++20 clang++ -O2 -march=x86-64-v2" },
  { id: "cpp-o3-native", group: "G3", required: true, label: "C++20 clang++ -O3 -march=native" },
];

export const TARGET_GROUPS = {
  all: TARGET_CATALOG.map((t) => t.id),
  vm: ["tsfg-vm-norm", "tsfg-vm-unfused", "tsfg-vm-pgo", "tsfg-vm-nofuel", "tsfg-vm-fast", "tsfg-vm-stencil"],
  "vm-core": ["tsfg-vm-norm", "tsfg-vm-fast", "tsfg-vm-stencil"],
  aot: ["tsfg-aot-v2", "tsfg-aot-avx2", "tsfg-aot-avx2-fastmath"],
  cpp: ["cpp-o2-v2", "cpp-o3-native"],
  js: ["quickjs", "v8-jitless", "v8-jit", "ts-v8-jit", "jsc-jit"],
  lua: ["luajit-interp", "luajit-jit"],
  ext: [
    "quickjs", "v8-jitless", "luajit-interp", "v8-jit", "ts-v8-jit",
    "jsc-jit", "luajit-jit", "cpp-o2-v2", "cpp-o3-native",
  ],
};
TARGET_GROUPS["non-vm"] = [...TARGET_GROUPS.aot, ...TARGET_GROUPS.ext];
TARGET_GROUPS["non-aot"] = [...TARGET_GROUPS.vm, ...TARGET_GROUPS.ext];

const CATALOG_ORDER = new Map(TARGET_CATALOG.map((t, idx) => [t.id, idx]));

export function expandTargetSelection(spec) {
  if (!spec || typeof spec !== "string" || !spec.trim()) {
    return [...TARGET_GROUPS.all];
  }
  const tokens = spec.split(",").map((s) => s.trim()).filter(Boolean);
  const includes = [];
  const excludes = [];
  for (const tok of tokens) {
    if (tok.startsWith("-") && tok.length > 1) excludes.push(tok.slice(1));
    else includes.push(tok);
  }
  const selected = new Set();
  const baseIncludes = includes.length > 0 ? includes : (excludes.length > 0 ? ["all"] : []);
  for (const tok of baseIncludes) {
    const group = TARGET_GROUPS[tok];
    if (group) {
      for (const id of group) selected.add(id);
    } else {
      selected.add(tok);
    }
  }
  for (const tok of excludes) {
    const group = TARGET_GROUPS[tok];
    if (group) {
      for (const id of group) selected.delete(id);
    } else {
      selected.delete(tok);
    }
  }
  const known = [];
  const unknown = [];
  for (const id of selected) {
    if (CATALOG_ORDER.has(id)) known.push(id);
    else unknown.push(id);
  }
  known.sort((a, b) => CATALOG_ORDER.get(a) - CATALOG_ORDER.get(b));
  return [...known, ...unknown];
}

function runCapture(cmd, args, extraEnv = null, input = undefined) {
  if (!cmd) return { ok: false, stdout: "", stderr: "", status: -1 };
  const isNodeJsScript = typeof cmd === "string" && (cmd.endsWith(".js") || /[\\/]bin[\\/]tsc$/i.test(cmd));
  const execCmd = isNodeJsScript ? process.execPath : cmd;
  const execArgs = isNodeJsScript ? [cmd, ...args] : args;
  const res = spawnSync(execCmd, execArgs, {
    encoding: "utf8",
    input,
    timeout: 15000,
    env: extraEnv ? { ...process.env, ...extraEnv } : process.env,
  });
  return {
    ok: !res.error && res.status === 0,
    stdout: (res.stdout ?? "").trim(),
    stderr: (res.stderr ?? "").trim(),
    status: res.status ?? -1,
  };
}

function whichExe(name) {
  const res = process.platform === "win32"
    ? runCapture("where.exe", [name])
    : runCapture("which", [name]);
  if (res.ok && res.stdout) return res.stdout.split(/\r?\n/)[0].trim();
  return null;
}

function firstExisting(candidates) {
  for (const c of candidates) {
    if (!c || typeof c !== "string") continue;
    if (path.isAbsolute(c)) {
      if (existsSync(c)) return c;
    } else {
      const found = whichExe(c);
      if (found) return found;
    }
  }
  return null;
}

function readJsonSafe(filePath) {
  if (!filePath || !existsSync(filePath)) return null;
  try {
    return JSON.parse(readFileSync(filePath, "utf8"));
  } catch {
    return null;
  }
}

function pickManifestPath(manifest, keys) {
  if (!manifest || typeof manifest !== "object") return null;
  for (const keyPath of keys) {
    let cur = manifest;
    for (const part of keyPath.split(".")) {
      if (cur && typeof cur === "object" && part in cur) {
        cur = cur[part];
      } else {
        cur = null;
        break;
      }
    }
    if (typeof cur === "string" && cur.length > 0) return cur;
    if (cur && typeof cur === "object" && typeof cur.path === "string") return cur.path;
    if (cur && typeof cur === "object" && typeof cur.bin === "string") return cur.bin;
    if (cur && typeof cur === "object" && typeof cur.exe === "string") return cur.exe;
  }
  return null;
}

function readCpuInfo() {
  const cpus = os.cpus();
  const model = cpus[0]?.model ?? "unknown";
  let flags = [];
  let governor = "unknown";
  try {
    const info = readFileSync("/proc/cpuinfo", "utf8");
    const m = /^flags\s*:\s*(.+)$/m.exec(info);
    if (m) {
      const all = m[1].trim().split(/\s+/);
      const interesting = ["sse4_2", "avx", "avx2", "fma", "bmi2", "avx512f", "popcnt"];
      flags = interesting.filter((f) => all.includes(f));
    }
  } catch {
    // ignore non-Linux
  }
  try {
    governor = readFileSync("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", "utf8").trim();
  } catch {
    governor = "unavailable";
  }
  let glibc = "unknown";
  if (process.platform !== "win32") {
    const ldd = runCapture("ldd", ["--version"]);
    if (ldd.ok && ldd.stdout) {
      glibc = ldd.stdout.split(/\r?\n/)[0].trim();
    }
  }
  return {
    arch: os.arch(),
    platform: os.platform(),
    kernel: os.release(),
    cpuModel: model,
    logicalCores: cpus.length,
    totalMemMb: Math.round(os.totalmem() / (1024 * 1024)),
    cpuFlags: flags,
    scalingGovernor: governor,
    glibc,
  };
}

function firstLine(str) {
  if (!str) return "";
  return str.split(/\r?\n/).map((l) => l.trim()).find(Boolean) ?? "";
}

export function probeEnvironment(options = {}) {
  const manifestPath = options.envPath || process.env.TSFG_BENCH_ENV || DEFAULT_ENV_MANIFEST;
  const manifest = readJsonSafe(manifestPath);
  const scratch = DEFAULT_SCRATCH_TOOLS;
  const targetSet = options.onlyTargets
    ? new Set(Array.isArray(options.onlyTargets) ? options.onlyTargets : options.onlyTargets)
    : null;
  const wantAny = (ids) => !targetSet || targetSet.size === 0 || ids.some((id) => targetSet.has(id));
  const needTsfgVm = wantAny(TARGET_GROUPS.vm);
  const needTsfgAot = wantAny(TARGET_GROUPS.aot);
  const needAvx2Probe = wantAny(["tsfg-aot-avx2", "tsfg-aot-avx2-fastmath"]);
  const needTsfgc = needTsfgVm || needTsfgAot;
  const needQjs = wantAny(["quickjs"]);
  const needNode = wantAny(["v8-jit", "ts-v8-jit", "v8-jitless"]);
  const needNodeJitless = wantAny(["v8-jitless"]);
  const needTsc = wantAny(TARGET_GROUPS.js);
  const needLuajit = wantAny(TARGET_GROUPS.lua);
  const needLuajitInterp = wantAny(["luajit-interp"]);
  const needBun = wantAny(["jsc-jit"]);
  const needClangVer = wantAny(TARGET_GROUPS.cpp);

  const tsfgSdkRoot = firstExisting([
    pickManifestPath(manifest, ["tsfgSdkRoot", "tsfg.sdkRoot", "paths.tsfgSdkRoot", "tools.tsfgSdk.root", "sdk.root"]),
    process.env.TSFG_SDK_ROOT,
    path.join(scratch, "tsfg-sdk", "tsfg-sdk-linux-x64"),
    path.join(scratch, "tsfg-sdk"),
  ]);

  const tsfgAotToolchainDir = firstExisting([
    pickManifestPath(manifest, [
      "tsfgAotToolchainDir",
      "tsfg.aotToolchainDir",
      "paths.tsfgAotToolchainDir",
      "tools.tsfgAotToolchain.root",
      "aotToolchain.root",
    ]),
    process.env.TSFG_AOT_TOOLCHAIN_DIR,
    path.join(scratch, "tsfg-aot-toolchain", "tsfg-aot-toolchain-linux-x64"),
    path.join(scratch, "tsfg-aot-toolchain"),
  ]);

  const tsfgcBin = firstExisting([
    pickManifestPath(manifest, ["tsfgc", "tools.tsfgc", "binaries.tsfgc", "tsfg.tsfgc"]),
    path.join(scratch, "tsfg-build", "tsfgc-release-safe", "tsfgc"),
    path.join(scratch, "tsfg-build", "tsfgc-release-safe", "bin", "tsfgc"),
    tsfgSdkRoot ? path.join(tsfgSdkRoot, "bin", "tsfgc") : null,
    path.join(REPO_ROOT, "tooling", "tsfgc", "zig-out", "bin", "tsfgc"),
    "tsfgc",
  ]);

  const tsfgVmSafeBin = firstExisting([
    pickManifestPath(manifest, [
      "tsfgVmSafe",
      "tsfgVm",
      "tools.tsfgVmSafe",
      "tools.tsfgVm",
      "binaries.tsfgVmSafe",
      "binaries.tsfgVm",
      "tsfg.vmSafe",
      "tsfg.tsfgVmSafe",
    ]),
    path.join(scratch, "tsfg-build", "runtime-release-safe", "tsfg-vm"),
    path.join(scratch, "tsfg-build", "runtime-release-safe", "bin", "tsfg-vm"),
    tsfgSdkRoot ? path.join(tsfgSdkRoot, "bin", "tsfg-vm") : null,
    path.join(REPO_ROOT, "runtime", "zig-out", "bin", "tsfg-vm"),
    "tsfg-vm",
  ]);

  const tsfgVmFastBin = firstExisting([
    pickManifestPath(manifest, [
      "tsfgVmFast",
      "tools.tsfgVmFast",
      "binaries.tsfgVmFast",
      "tsfg.vmFast",
      "tsfg.tsfgVmFast",
    ]),
    path.join(scratch, "tsfg-build", "runtime-release-fast", "tsfg-vm"),
    path.join(scratch, "tsfg-build", "runtime-release-fast", "bin", "tsfg-vm"),
  ]);

  const tsfgRuntimeLib = firstExisting([
    pickManifestPath(manifest, ["tsfgRuntimeLib", "tsfg.runtimeLib", "tsfg.aotRuntimeLib", "tools.tsfgRuntimeLib", "tools.runtimeAotCompat"]),
    process.env.TSFG_RUNTIME_LIB,
    path.join(scratch, "tsfg-build", "runtime-aot-compat", "libtsfg_runtime.a"),
    tsfgSdkRoot ? path.join(tsfgSdkRoot, "lib", "libtsfg_runtime.a") : null,
    path.join(scratch, "tsfg-build", "runtime-release-safe", "libtsfg_runtime.a"),
  ]);

  const zigBin = firstExisting([
    pickManifestPath(manifest, ["zig", "tools.zig", "binaries.zig"]),
    path.join(scratch, "zig-0.17.1", "zig"),
    path.join(scratch, "zig-0.16.0", "zig"),
    "zig",
  ]);

  const qjsBin = firstExisting([
    pickManifestPath(manifest, ["qjs", "quickjs", "tools.qjs", "tools.quickjs", "binaries.qjs", "binaries.quickjs"]),
    path.join(scratch, "quickjs", "qjs"),
    "qjs",
  ]);

  const luajitBin = firstExisting([
    pickManifestPath(manifest, ["luajit", "tools.luajit", "binaries.luajit"]),
    "luajit",
  ]);

  const nodeBin = firstExisting([
    pickManifestPath(manifest, ["node", "tools.node", "binaries.node"]),
    process.execPath,
    "node",
  ]);

  const tscBin = firstExisting([
    pickManifestPath(manifest, ["tsc", "tools.tsc", "binaries.tsc"]),
    path.join(scratch, "tsc", "node_modules", ".bin", "tsc"),
    path.join(REPO_ROOT, "node_modules", ".bin", "tsc"),
    "tsc",
  ]);

  const bunBin = firstExisting([
    pickManifestPath(manifest, ["bun", "tools.bun", "binaries.bun"]),
    path.join(scratch, "bun", "bun"),
    "bun",
  ]);

  const clangxxBin = firstExisting([
    pickManifestPath(manifest, ["clangxx", "clang++", "tools.clangxx", "tools.clang++", "binaries.clangxx"]),
    "clang++",
    "g++",
  ]);

  const tsfgCoreIrLib = firstExisting([
    process.env.TSFG_CORE_IR_LIB,
    pickManifestPath(manifest, ["coreIrRebuild.outputSharedLib", "tsfgCoreIrLib", "tsfg.coreIrLib"]),
  ]);

  const tasksetBin = process.platform === "win32" ? null : whichExe("taskset");
  const perfBin = process.platform === "win32" ? null : whichExe("perf");
  const winPinLauncher = process.platform === "win32"
    ? ensureWin32PinLauncher({ zig: zigBin, clangxx: clangxxBin })
    : null;

  // Environment variables needed when spawning tsfgc / tsfg-vm
  const tsfgEnv = {};
  if (tsfgSdkRoot) tsfgEnv.TSFG_SDK_ROOT = tsfgSdkRoot;
  if (tsfgAotToolchainDir) tsfgEnv.TSFG_AOT_TOOLCHAIN_DIR = tsfgAotToolchainDir;
  if (tsfgRuntimeLib) tsfgEnv.TSFG_RUNTIME_LIB = tsfgRuntimeLib;
  if (tsfgCoreIrLib) tsfgEnv.TSFG_CORE_IR_LIB = tsfgCoreIrLib;
  if (zigBin) tsfgEnv.TSFG_LOCKED_ZIG = zigBin;
  const ldLibParts = [];
  if (tsfgSdkRoot && existsSync(path.join(tsfgSdkRoot, "bin"))) {
    ldLibParts.push(path.join(tsfgSdkRoot, "bin"));
  }
  if (tsfgSdkRoot && existsSync(path.join(tsfgSdkRoot, "lib"))) {
    ldLibParts.push(path.join(tsfgSdkRoot, "lib"));
  }
  if (process.env.LD_LIBRARY_PATH) ldLibParts.push(process.env.LD_LIBRARY_PATH);
  if (ldLibParts.length > 0) {
    if (process.platform === "win32") {
      const winPathParts = ldLibParts.filter((p) => p !== process.env.LD_LIBRARY_PATH);
      if (process.env.PATH) winPathParts.push(process.env.PATH);
      tsfgEnv.PATH = winPathParts.join(";");
    } else {
      tsfgEnv.LD_LIBRARY_PATH = ldLibParts.join(":");
    }
  }

  // Probe versions & feature capabilities (skipping probes for unselected target groups)
  const tsfgcVerRaw = (needTsfgc && tsfgcBin) ? firstLine(runCapture(tsfgcBin, ["version"], tsfgEnv).stdout) : "";
  let tsfgcVer = tsfgcVerRaw;
  if (tsfgcVerRaw.startsWith("{")) {
    try {
      const parsedVer = JSON.parse(tsfgcVerRaw);
      tsfgcVer = `${parsedVer.name ?? "tsfgc"} ${parsedVer.version ?? "1.0.0"} (${parsedVer.target ?? "host"})`;
    } catch {
      tsfgcVer = tsfgcVerRaw;
    }
  }
  const vmProbeBin = tsfgVmSafeBin || tsfgVmFastBin;
  const vmHelp = (needTsfgVm && vmProbeBin) ? runCapture(vmProbeBin, ["--help"], tsfgEnv) : { stdout: "", stderr: "" };
  const vmHelpText = `${vmHelp.stdout}\n${vmHelp.stderr}`;
  const vmSupportsNoFuel = /--no-fuel/.test(vmHelpText);
  const vmSupportsStencil = /--stencil/.test(vmHelpText);
  const vmSupportsPinCpu = /--pin-cpu/.test(vmHelpText);

  const isCurrentNode = nodeBin && path.resolve(nodeBin) === path.resolve(process.execPath);
  const nodeVer = (needNode && nodeBin)
    ? (isCurrentNode ? process.version : firstLine(runCapture(nodeBin, ["--version"]).stdout))
    : "";
  const nodeJitlessOk = (needNodeJitless && nodeBin)
    ? runCapture(nodeBin, ["--jitless", "-e", "process.exit(0)"]).ok
    : false;
  const tscVer = (needTsc && tscBin) ? firstLine(runCapture(tscBin, ["--version"]).stdout) : "";
  const qjsVer = (needQjs && qjsBin)
    ? firstLine(runCapture(qjsBin, ["--std", "-e", "print('QuickJS')"]).stdout) || "QuickJS"
    : "";
  const luajitVer = (needLuajit && luajitBin) ? firstLine(runCapture(luajitBin, ["-v"]).stdout) : "";
  const luajitInterpOk = (needLuajitInterp && luajitBin)
    ? runCapture(luajitBin, ["-joff", "-e", "os.exit(0)"]).ok
    : false;
  const bunVer = (needBun && bunBin) ? firstLine(runCapture(bunBin, ["--version"]).stdout) : "";
  const clangVer = (needClangVer && clangxxBin) ? firstLine(runCapture(clangxxBin, ["--version"]).stdout) : "";
  const zigVer = (!targetSet && zigBin) ? firstLine(runCapture(zigBin, ["version"]).stdout) : "";

  const host = readCpuInfo();
  if (host.cpuFlags.length === 0 && clangxxBin && needAvx2Probe) {
    const macroProbe = runCapture(clangxxBin, ["-dM", "-E", "-march=native", "-x", "c", "-"], null, "");
    if (macroProbe.ok && macroProbe.stdout) {
      const macroMap = [
        ["__SSE4_2__", "sse4_2"],
        ["__AVX__", "avx"],
        ["__AVX2__", "avx2"],
        ["__FMA__", "fma"],
        ["__BMI2__", "bmi2"],
        ["__AVX512F__", "avx512f"],
        ["__POPCNT__", "popcnt"],
      ];
      for (const [def, flag] of macroMap) {
        if (new RegExp(`#define\\s+${def}\\s+1\\b`).test(macroProbe.stdout)) host.cpuFlags.push(flag);
      }
    }
  }
  const hasAvx2 = host.cpuFlags.includes("avx2");
  const canAot = Boolean(tsfgcBin && tsfgSdkRoot && tsfgAotToolchainDir);

  const targets = {
    "tsfg-vm-norm": {
      available: Boolean(tsfgcBin && tsfgVmSafeBin),
      binary: tsfgVmSafeBin,
      version: tsfgcVer || "tsfg-vm (ReleaseSafe)",
    },
    "tsfg-vm-unfused": {
      available: Boolean(tsfgcBin && tsfgVmSafeBin),
      binary: tsfgVmSafeBin,
      version: tsfgcVer || "tsfg-vm (ReleaseSafe --unfused)",
    },
    "tsfg-vm-pgo": {
      available: Boolean(tsfgcBin && tsfgVmSafeBin),
      binary: tsfgVmSafeBin,
      version: tsfgcVer || "tsfg-vm (ReleaseSafe PGO)",
    },
    "tsfg-vm-nofuel": {
      available: Boolean(tsfgcBin && tsfgVmSafeBin),
      nativeFlag: vmSupportsNoFuel,
      binary: tsfgVmSafeBin,
      version: vmSupportsNoFuel
        ? `${tsfgcVer || "tsfg-vm"} (--no-fuel)`
        : `${tsfgcVer || "tsfg-vm"} (pending Phase 2 --no-fuel; using max-fuel proxy)`,
    },
    "tsfg-vm-fast": {
      available: Boolean(tsfgcBin && tsfgVmFastBin),
      nativeFlag: vmSupportsNoFuel,
      binary: tsfgVmFastBin,
      version: tsfgVmFastBin ? `${tsfgcVer || "tsfg-vm"} (ReleaseFast)` : "unavailable",
    },
    "tsfg-vm-stencil": {
      available: Boolean(tsfgcBin && tsfgVmFastBin && vmSupportsStencil),
      nativeFlag: vmSupportsNoFuel && vmSupportsStencil,
      binary: tsfgVmFastBin,
      version: tsfgVmFastBin && vmSupportsStencil ? `${tsfgcVer || "tsfg-vm"} (ReleaseFast --stencil)` : "unavailable",
    },
    quickjs: {
      available: Boolean(qjsBin && tscBin),
      binary: qjsBin,
      version: qjsVer || "unavailable",
    },
    "v8-jitless": {
      available: Boolean(nodeBin && tscBin && nodeJitlessOk),
      binary: nodeBin,
      version: nodeJitlessOk ? `${nodeVer} (--jitless)` : "unavailable",
    },
    "luajit-interp": {
      available: Boolean(luajitBin && luajitInterpOk),
      binary: luajitBin,
      version: luajitInterpOk ? `${luajitVer} (-joff)` : "unavailable",
    },
    "v8-jit": {
      available: Boolean(nodeBin && tscBin),
      binary: nodeBin,
      version: nodeVer || "unavailable",
    },
    "ts-v8-jit": {
      available: Boolean(nodeBin && tscBin),
      binary: tscBin,
      version: tscVer && nodeVer ? `${tscVer} + Node ${nodeVer}` : "unavailable",
    },
    "jsc-jit": {
      available: Boolean(bunBin && tscBin),
      binary: bunBin,
      version: bunVer ? `Bun ${bunVer}` : "unavailable (bun not installed)",
    },
    "luajit-jit": {
      available: Boolean(luajitBin),
      binary: luajitBin,
      version: luajitVer || "unavailable",
    },
    "tsfg-aot-v2": {
      available: canAot,
      binary: tsfgcBin,
      version: canAot ? `${tsfgcVer} (release x86-64-v2)` : "unavailable",
    },
    "tsfg-aot-avx2-fastmath": {
      available: Boolean(canAot && hasAvx2),
      binary: tsfgcBin,
      version: canAot && hasAvx2 ? `${tsfgcVer} (release-lto avx2 @fast_math)` : "unavailable",
    },
    "tsfg-aot-avx2": {
      available: Boolean(canAot && hasAvx2),
      binary: tsfgcBin,
      version: canAot
        ? (hasAvx2 ? `${tsfgcVer} (release-lto avx2)` : "unavailable (CPU lacks AVX2)")
        : "unavailable",
    },
    "cpp-o2-v2": {
      available: Boolean(clangxxBin),
      binary: clangxxBin,
      version: clangVer ? `${clangVer} (-O2 -march=x86-64-v2)` : "unavailable",
    },
    "cpp-o3-native": {
      available: Boolean(clangxxBin),
      binary: clangxxBin,
      version: clangVer ? `${clangVer} (-O3 -march=native)` : "unavailable",
    },
  };

  const missingRequired = TARGET_CATALOG
    .filter((t) => t.required && !targets[t.id]?.available)
    .map((t) => t.id);

  return {
    schemaVersion: "1",
    probedAt: new Date().toISOString(),
    manifestLoaded: Boolean(manifest),
    host,
    tools: {
      tsfgSdkRoot,
      tsfgAotToolchainDir,
      tsfgc: tsfgcBin,
      tsfgVmSafe: tsfgVmSafeBin,
      tsfgVmFast: tsfgVmFastBin,
      tsfgRuntimeLib,
      zig: zigBin,
      zigVersion: zigVer,
      qjs: qjsBin,
      luajit: luajitBin,
      node: nodeBin,
      tsc: tscBin,
      bun: bunBin,
      clangxx: clangxxBin,
      taskset: tasksetBin,
      winPinLauncher,
      perf: perfBin,
    },
    tsfgEnv,
    capabilities: {
      vmSupportsNoFuel,
      vmSupportsStencil,
      vmSupportsPinCpu,
      hasAvx2,
      hasTaskset: Boolean(tasksetBin),
      hasPinCpu: Boolean(tasksetBin || winPinLauncher),
      hasPerf: Boolean(perfBin),
    },
    targets,
    missingRequired,
  };
}

function isMainModule() {
  if (!process.argv[1]) return false;
  return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
}

if (isMainModule()) {
  const argv = process.argv.slice(2);
  let envPath = "";
  let outPath = "";
  let asJson = false;
  let strict = false;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--env" && i + 1 < argv.length) envPath = argv[++i];
    else if (argv[i] === "--out" && i + 1 < argv.length) outPath = argv[++i];
    else if (argv[i] === "--json") asJson = true;
    else if (argv[i] === "--strict") strict = true;
  }
  const info = probeEnvironment({ envPath: envPath || undefined });
  if (outPath) {
    mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });
    writeFileSync(path.resolve(outPath), `${JSON.stringify(info, null, 2)}\n`, "utf8");
  }
  if (asJson) {
    process.stdout.write(`${JSON.stringify(info, null, 2)}\n`);
  } else {
    process.stdout.write(`Host: ${info.host.cpuModel} (${info.host.logicalCores} logical cores, ${info.host.totalMemMb} MiB)\n`);
    process.stdout.write(`OS:   ${info.host.platform} ${info.host.arch} kernel ${info.host.kernel} | ${info.host.glibc}\n`);
    process.stdout.write(`CPU:  flags=[${info.host.cpuFlags.join(", ")}] governor=${info.host.scalingGovernor}\n`);
    process.stdout.write(`Targets:\n`);
    for (const meta of TARGET_CATALOG) {
      const t = info.targets[meta.id];
      const mark = t.available ? "OK  " : (meta.required ? "MISS" : "OPT ");
      process.stdout.write(`  [${mark}] ${meta.id.padEnd(16)} ${t.version}\n`);
    }
    if (info.missingRequired.length > 0) {
      process.stdout.write(`Missing required targets: ${info.missingRequired.join(", ")}\n`);
    }
  }
  if (strict && info.missingRequired.length > 0) {
    process.exit(2);
  }
}
