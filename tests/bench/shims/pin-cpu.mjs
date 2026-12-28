// SPDX-License-Identifier: MIT
// Cross-platform per-process CPU affinity launcher and unpin helper for `tests/bench`.
// Keeps artifact compilation running on all logical cores while pinning only timed child runs.

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, renameSync, rmSync, statSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(THIS_DIR, "../../..");
const WORKSPACE_ROOT = path.resolve(REPO_ROOT, "..");
const WIN32_SRC = path.join(THIS_DIR, "pin-cpu-win32.c");

function resolveCacheDir(customCacheDir = "") {
  if (customCacheDir) return path.resolve(customCacheDir);
  if (process.env.TSFG_PIN_CPU_CACHE_DIR) return path.resolve(process.env.TSFG_PIN_CPU_CACHE_DIR);
  const scratchRoot = path.join(WORKSPACE_ROOT, ".scratch");
  if (existsSync(scratchRoot)) return path.join(scratchRoot, "bench-tools");
  return path.join(os.tmpdir(), "tsfg-bench-tools");
}

function tryRemoveFile(filePath) {
  try {
    if (existsSync(filePath)) rmSync(filePath, { force: true });
  } catch {
    // best-effort temp cleanup
  }
}

function parseLastJsonLine(stdout) {
  const lines = (stdout ?? "").split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (line.startsWith("{") && line.endsWith("}")) {
      try {
        return JSON.parse(line);
      } catch {
        // continue scanning upwards
      }
    }
  }
  return null;
}

export function ensureWin32PinLauncher(tools = {}, customCacheDir = "") {
  if (process.platform !== "win32") return null;
  if (!existsSync(WIN32_SRC)) return null;

  const cacheDir = resolveCacheDir(customCacheDir);
  const exePath = path.join(cacheDir, "pin-cpu-win32.exe");
  const srcMtimeMs = statSync(WIN32_SRC).mtimeMs;
  if (existsSync(exePath) && statSync(exePath).mtimeMs >= srcMtimeMs) {
    return exePath;
  }

  mkdirSync(cacheDir, { recursive: true });
  const tmpExe = path.join(cacheDir, `pin-cpu-win32.${process.pid}.${Date.now()}.exe`);
  const zigTarget = process.arch === "arm64" ? "aarch64-windows-gnu" : "x86_64-windows-gnu";
  const candidates = [];
  if (tools.zig) {
    candidates.push({
      cmd: tools.zig,
      args: ["cc", "-O2", "-target", zigTarget, "-municode", WIN32_SRC, "-o", tmpExe],
    });
  }
  if (tools.clangxx) {
    candidates.push({
      cmd: tools.clangxx,
      args: ["-O2", "-x", "c", WIN32_SRC, "-o", tmpExe],
    });
  }
  candidates.push({
    cmd: "clang",
    args: ["-O2", "-x", "c", WIN32_SRC, "-o", tmpExe],
  });

  for (const cand of candidates) {
    tryRemoveFile(tmpExe);
    const res = spawnSync(cand.cmd, cand.args, {
      encoding: "utf8",
      timeout: 60000,
    });
    if (res.error || res.status !== 0 || !existsSync(tmpExe)) {
      continue;
    }
    try {
      renameSync(tmpExe, exePath);
      return exePath;
    } catch (err) {
      if ((err?.code === "EEXIST" || err?.code === "EPERM") && existsSync(exePath)) {
        tryRemoveFile(tmpExe);
        return exePath;
      }
      tryRemoveFile(tmpExe);
    }
  }
  tryRemoveFile(tmpExe);
  return existsSync(exePath) ? exePath : null;
}

export function unpinCurrentProcess(envInfo) {
  if (process.platform !== "win32") return null;
  const launcher = envInfo?.tools?.winPinLauncher;
  if (!launcher || !existsSync(launcher)) return null;
  const res = spawnSync(launcher, ["--unpin-pid", String(process.pid)], {
    encoding: "utf8",
    timeout: 10000,
  });
  if (res.error || res.status !== 0) return null;
  return parseLastJsonLine(res.stdout);
}

export function wrapPinnedCommand(cmd, args, pinCpu, envInfo, opts = {}) {
  if (pinCpu === undefined || pinCpu === null) return { cmd, args };
  const spec = String(pinCpu).trim();
  if (!spec) return { cmd, args };
  if (opts.preferNativeVmFlag && envInfo?.capabilities?.vmSupportsPinCpu && /^\d+$/.test(spec)) {
    return { cmd, args: [...args, "--pin-cpu", spec] };
  }
  if (envInfo?.capabilities?.hasTaskset && envInfo?.tools?.taskset) {
    return { cmd: envInfo.tools.taskset, args: ["-c", spec, cmd, ...args] };
  }
  if (process.platform === "win32" && envInfo?.tools?.winPinLauncher) {
    return { cmd: envInfo.tools.winPinLauncher, args: ["--cpu", spec, "--", cmd, ...args] };
  }
  return { cmd, args };
}
