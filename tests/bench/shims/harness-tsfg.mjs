// SPDX-License-Identifier: MIT
// Unified tsfg VM & AOT benchmark adapter supporting:
//   - tsfg-vm-norm (ReleaseSafe + Fused + Fuel)
//   - tsfg-vm-unfused (ReleaseSafe + --unfused + Fuel)
//   - tsfg-vm-pgo (tsfgc run --emit-profile + tsfgc optimize-tbc + ReleaseSafe VM)
//   - tsfg-vm-nofuel (ReleaseSafe + Fused + --no-fuel when supported, else max-fuel proxy)
//   - tsfg-vm-fast (ReleaseFast + Fused)
//   - tsfg-aot-v2 (tsfgc aot --profile release --isa x86-64-v2)
//   - tsfg-aot-avx2 (tsfgc aot --profile release-lto --isa avx2)

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { probeEnvironment } from "./../env-probe.mjs";

const MAX_FUEL_PROXY = 100000000000;

function nowNs() {
  return process.hrtime.bigint();
}

function parseLastJsonLine(stdout) {
  const lines = (stdout ?? "").split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (line.startsWith("{") && line.endsWith("}")) {
      try {
        return JSON.parse(line);
      } catch {
        // continue searching upwards
      }
    }
  }
  return null;
}

function wrapPinCpu(cmd, args, pinCpu, envInfo, forwardFlag = false) {
  if (pinCpu !== undefined && pinCpu !== null && pinCpu !== "") {
    if (envInfo.capabilities.hasTaskset) {
      return { cmd: envInfo.tools.taskset, args: ["-c", String(pinCpu), cmd, ...args] };
    }
    if (forwardFlag && envInfo.capabilities.vmSupportsPinCpu) {
      return { cmd, args: [...args, "--pin-cpu", String(pinCpu)] };
    }
  }
  return { cmd, args };
}

function makeTimeoutError(msg) {
  const err = new Error(msg);
  err.code = "ETIMEDOUT";
  return err;
}

function computeAdaptiveBudget(firstIterNs, warmup, iters, maxSampleMs) {
  const firstIterMs = firstIterNs / 1e6;
  if (!(maxSampleMs > 0) || firstIterMs * (warmup + iters) <= maxSampleMs) {
    return { effWarmup: warmup, effIters: iters, reuseCold: false };
  }
  if (firstIterMs >= maxSampleMs) {
    return { effWarmup: 0, effIters: 1, reuseCold: true };
  }
  const effWarmup = firstIterMs >= 2000 ? Math.min(warmup, 1) : warmup;
  const effIters = Math.max(1, Math.min(iters, Math.floor(maxSampleMs / firstIterMs)));
  return { effWarmup, effIters, reuseCold: false };
}

function runTool(cmd, args, opts = {}) {
  const timeoutMs = opts.timeoutMs ?? 120000;
  const res = spawnSync(cmd, args, {
    encoding: opts.binaryInput ? undefined : "utf8",
    input: opts.input,
    timeout: timeoutMs,
    maxBuffer: 32 * 1024 * 1024,
    env: opts.env ? { ...process.env, ...opts.env } : process.env,
  });
  const stdout = Buffer.isBuffer(res.stdout) ? res.stdout.toString("utf8") : (res.stdout ?? "");
  const stderr = Buffer.isBuffer(res.stderr) ? res.stderr.toString("utf8") : (res.stderr ?? "");
  const timedOut = Boolean(res.error && res.error.code === "ETIMEDOUT");
  return {
    ok: !res.error && res.status === 0,
    status: res.status ?? -1,
    timedOut,
    timeoutMs,
    stdout,
    stderr,
    error: res.error ? String(res.error) : "",
  };
}

function inspectTbcMetadata(envInfo, tbcPath, entryName = "main") {
  const res = runTool(envInfo.tools.tsfgc, ["inspect", tbcPath], { env: envInfo.tsfgEnv });
  if (!res.ok) {
    throw new Error(`tsfgc inspect failed for '${tbcPath}': ${res.stderr || res.stdout}`);
  }
  const meta = parseLastJsonLine(res.stdout);
  if (!meta || !Array.isArray(meta.functions)) {
    throw new Error(`tsfgc inspect returned unexpected JSON for '${tbcPath}'`);
  }
  let fnIdx = -1;
  const initFns = [];
  for (let i = 0; i < meta.functions.length; i++) {
    const f = meta.functions[i];
    const idx = typeof f.index === "number" ? f.index : i;
    const name = typeof f.name === "string" ? f.name : "";
    if (name === entryName && (f.exported || fnIdx === -1)) {
      fnIdx = idx;
    }
    if (name === "$moduleInit" || name.endsWith("::$moduleInit")) {
      const opCount = typeof f.opCount === "number" ? f.opCount : (typeof f.instructions === "number" ? f.instructions : 99);
      if (opCount > 2) initFns.push(idx);
    }
  }
  if (fnIdx < 0) {
    throw new Error(`tsfgc inspect could not find exported function '${entryName}' in '${tbcPath}'`);
  }
  return { fnIdx, initFns, rawMeta: meta };
}

export function compileTsfgBytecode(envInfo, tsFile, buildDir, id, entryName = "main") {
  mkdirSync(buildDir, { recursive: true });
  const tbcPath = path.join(buildDir, `${id}.tbc`);

  const t0 = nowNs();
  const comp = runTool(
    envInfo.tools.tsfgc,
    ["--ts", tsFile, "--emit", "r05-bytecode", "--entry", entryName, "--out", tbcPath],
    { env: envInfo.tsfgEnv },
  );
  const compileNs = Number(nowNs() - t0);
  if (!comp.ok || !existsSync(tbcPath)) {
    throw new Error(`tsfgc bytecode compile failed for '${tsFile}': ${comp.stderr || comp.stdout}`);
  }

  const tbcBytes = readFileSync(tbcPath);
  const v0 = nowNs();
  const verify = runTool(envInfo.tools.tsfgVmSafe, ["--verify-only"], {
    env: envInfo.tsfgEnv,
    input: tbcBytes,
    binaryInput: true,
  });
  const verifyLoadNs = Number(nowNs() - v0);
  if (!verify.ok) {
    throw new Error(`tsfg-vm --verify-only failed for '${tbcPath}': ${verify.stderr || verify.stdout}`);
  }
  const verifyJson = parseLastJsonLine(verify.stdout) ?? {};
  const { fnIdx, initFns } = inspectTbcMetadata(envInfo, tbcPath, entryName);

  return {
    tbcPath,
    tbcBytes,
    fnIdx,
    initFns,
    compileMs: compileNs / 1e6,
    verifyLoadMs: verifyLoadNs / 1e6,
    compileLoadMs: (compileNs + verifyLoadNs) / 1e6,
    rawTbcBytes: statSync(tbcPath).size,
    predecodeBytes: verifyJson.predecodeBytes ?? 0,
    fusedSuperinstructions: verifyJson.fusedSuperinstructions ?? 0,
  };
}

export function compileTsfgPgoArtifact(envInfo, baseArtifact, buildDir, id, inner, fuel, entryName = "main") {
  mkdirSync(buildDir, { recursive: true });
  const profPath = path.join(buildDir, `${id}.tprof`);
  const optTbcPath = path.join(buildDir, `${id}.pgo.tbc`);

  const t0 = nowNs();
  const profRun = runTool(
    envInfo.tools.tsfgc,
    [
      "run",
      baseArtifact.tbcPath,
      "--entry",
      entryName,
      "--args",
      String(inner),
      "--fuel",
      String(fuel),
      "--emit-profile",
      profPath,
      "--json",
    ],
    { env: envInfo.tsfgEnv },
  );
  if (!profRun.ok || !existsSync(profPath)) {
    throw new Error(`tsfgc run --emit-profile failed for '${id}': ${profRun.stderr || profRun.stdout}`);
  }

  const optRun = runTool(
    envInfo.tools.tsfgc,
    ["optimize-tbc", baseArtifact.tbcPath, "--profile", profPath, "-o", optTbcPath, "--json"],
    { env: envInfo.tsfgEnv },
  );
  const pgoBuildNs = Number(nowNs() - t0);
  if (!optRun.ok || !existsSync(optTbcPath)) {
    throw new Error(`tsfgc optimize-tbc failed for '${id}': ${optRun.stderr || optRun.stdout}`);
  }

  const tbcBytes = readFileSync(optTbcPath);
  const v0 = nowNs();
  const verify = runTool(envInfo.tools.tsfgVmSafe, ["--verify-only"], {
    env: envInfo.tsfgEnv,
    input: tbcBytes,
    binaryInput: true,
  });
  const verifyLoadNs = Number(nowNs() - v0);
  const verifyJson = verify.ok ? (parseLastJsonLine(verify.stdout) ?? {}) : {};
  const { fnIdx, initFns } = inspectTbcMetadata(envInfo, optTbcPath, entryName);

  return {
    tbcPath: optTbcPath,
    tbcBytes,
    fnIdx,
    initFns,
    compileMs: baseArtifact.compileMs + pgoBuildNs / 1e6,
    verifyLoadMs: verifyLoadNs / 1e6,
    compileLoadMs: baseArtifact.compileMs + (pgoBuildNs + verifyLoadNs) / 1e6,
    rawTbcBytes: statSync(optTbcPath).size,
    predecodeBytes: verifyJson.predecodeBytes ?? 0,
    fusedSuperinstructions: verifyJson.fusedSuperinstructions ?? 0,
  };
}

function invokeTsfgVmBench(envInfo, vmBin, artifact, opts) {
  const args = ["--bench", String(artifact.fnIdx), String(opts.iters)];
  if (opts.unfused) args.push("--unfused");
  if (opts.stencil) args.push("--stencil");
  if (opts.noFuel && envInfo.capabilities.vmSupportsNoFuel) {
    args.push("--no-fuel");
  } else {
    args.push("--fuel", String(opts.fuel));
  }
  if (opts.warmup > 0) args.push("--warmup", String(opts.warmup));
  if (artifact.initFns.length > 0) args.push("--init-fns", artifact.initFns.join(","));
  args.push("--args", String(opts.inner));

  const pinned = wrapPinCpu(vmBin, args, opts.pinCpu, envInfo, true);
  const res = runTool(pinned.cmd, pinned.args, {
    env: envInfo.tsfgEnv,
    input: artifact.tbcBytes,
    binaryInput: true,
    timeoutMs: opts.timeoutMs ?? 120000,
  });
  if (res.timedOut) {
    throw makeTimeoutError(`tsfg-vm timed out after ${res.timeoutMs}ms`);
  }
  if (!res.ok) {
    throw new Error(`tsfg-vm failed (status=${res.status}): ${res.stderr || res.stdout}`);
  }
  const parsed = parseLastJsonLine(res.stdout);
  if (!parsed || parsed.status !== "ok") {
    throw new Error(`tsfg-vm returned non-ok status: ${res.stdout || res.stderr}`);
  }
  return parsed;
}

export function runTsfgVmTarget(envInfo, targetId, artifact, opts) {
  const isUnfused = targetId === "tsfg-vm-unfused";
  const isStencil = targetId === "tsfg-vm-stencil";
  const isNoFuel = targetId === "tsfg-vm-nofuel" || targetId === "tsfg-vm-fast" || isStencil;
  const vmBin = (targetId === "tsfg-vm-fast" || isStencil) ? envInfo.tools.tsfgVmFast : envInfo.tools.tsfgVmSafe;
  const fuel = isNoFuel ? MAX_FUEL_PROXY : (opts.fuel ?? 50000000);
  const timeoutMs = opts.timeoutMs ?? 120000;

  // 1. Cold first iteration
  const cold = invokeTsfgVmBench(envInfo, vmBin, artifact, {
    iters: 1,
    warmup: 0,
    inner: opts.inner,
    fuel,
    unfused: isUnfused,
    stencil: isStencil,
    noFuel: isNoFuel,
    pinCpu: opts.pinCpu,
    timeoutMs,
  });
  const checksum = cold.i32 | 0;
  const firstIterNs = Math.max(1, Number(cold.elapsedNs ?? 0));

  // 2. Adaptive budget for multi-second workloads
  const rawWarmup = opts.warmup ?? 3;
  const rawIters = Math.max(1, opts.iters ?? 15);
  const maxSampleMs = opts.maxSampleMs ?? 25000;
  const { effWarmup, effIters, reuseCold } = computeAdaptiveBudget(firstIterNs, rawWarmup, rawIters, maxSampleMs);

  const samplesNs = [];
  let lastSteady = cold;
  let gcDivisor = 1;

  if (reuseCold) {
    samplesNs.push(Number(firstIterNs.toFixed(2)));
  } else {
    const minMs = opts.minMs ?? 200;
    let batchIters = effIters;
    if (minMs > 0 && firstIterNs * effIters < minMs * 1e6) {
      const needed = Math.ceil((minMs * 1e6) / Math.max(firstIterNs, 1000));
      batchIters = Math.min(200000, Math.max(effIters, needed));
    }

    const sampleChunks = firstIterNs <= 5e7 ? Math.min(5, effIters) : 1;
    const perChunkIters = Math.max(1, Math.ceil(batchIters / sampleChunks));
    gcDivisor = perChunkIters;

    for (let s = 0; s < sampleChunks; s++) {
      const steady = invokeTsfgVmBench(envInfo, vmBin, artifact, {
        iters: perChunkIters,
        warmup: effWarmup,
        inner: opts.inner,
        fuel,
        unfused: isUnfused,
        stencil: isStencil,
        noFuel: isNoFuel,
        pinCpu: opts.pinCpu,
        timeoutMs,
      });
      const steadyChecksum = steady.i32 | 0;
      if (steadyChecksum !== checksum) {
        throw new Error(`CHECKSUM_MISMATCH inside ${targetId}: cold=${checksum} steady=${steadyChecksum}`);
      }
      const perIterNs = Number(steady.elapsedNs ?? 0) / perChunkIters;
      samplesNs.push(Number(perIterNs.toFixed(2)));
      lastSteady = steady;
    }
  }

  const instructions = Number(lastSteady.instructions ?? 0);
  const medianChunkNs = samplesNs[Math.floor(samplesNs.length / 2)] || firstIterNs;
  const mopsPerSec = instructions > 0 && medianChunkNs > 0
    ? Number(((instructions / (medianChunkNs / 1e9)) / 1e6).toFixed(2))
    : 0;

  const gcAllocsPerIter = Math.round(Number(lastSteady.gcAllocDelta ?? lastSteady.gcAllocCount ?? 0) / gcDivisor);
  const gcCollectionsTotal = Number(lastSteady.gcMinorCollections ?? 0) + Number(lastSteady.gcMajorCollections ?? 0);
  const gcCollectionsPerIter = Number((gcCollectionsTotal / gcDivisor).toFixed(3));

  return {
    status: "ok",
    targetId,
    checksum,
    compileLoadMs: Number(artifact.compileLoadMs.toFixed(3)),
    firstIterNs,
    samplesNs,
    itersPerSample: gcDivisor,
    instructions,
    fuelConsumed: Number(lastSteady.fuelConsumed ?? 0),
    mopsPerSec,
    fusedOps: Number(lastSteady.fusedOps ?? artifact.fusedSuperinstructions ?? 0),
    predecodeBytes: Number(lastSteady.predecodeBytes ?? artifact.predecodeBytes ?? 0),
    gcAllocs: gcAllocsPerIter,
    gcCollections: gcCollectionsPerIter,
    peakRssKb: 0,
    note: isNoFuel && !envInfo.capabilities.vmSupportsNoFuel ? "nofuel-flag-pending-phase2" : undefined,
  };
}

export function compileTsfgAotTarget(envInfo, targetId, tsFile, buildDir, id, entryName = "main") {
  mkdirSync(buildDir, { recursive: true });
  const isFastMath = targetId === "tsfg-aot-avx2-fastmath";
  const isAvx2 = targetId === "tsfg-aot-avx2" || isFastMath;
  const suffix = isFastMath ? "avx2-fastmath" : (isAvx2 ? "avx2" : "v2");
  const exeExt = process.platform === "win32" ? ".exe" : "";
  const exePath = path.join(buildDir, `${id}.${suffix}.aot${exeExt}`);
  const profile = isAvx2 ? "release-lto" : "release";
  const isa = isAvx2 ? "avx2" : "x86-64-v2";
  let srcToCompile = tsFile;
  if (isFastMath) {
    const rawSrc = readFileSync(tsFile, "utf8");
    const fmSrc = rawSrc.replace(/^(export\s+function\s+|function\s+)/gm, "@fast_math\n$1");
    srcToCompile = path.join(buildDir, `${id}.fastmath.ts`);
    writeFileSync(srcToCompile, fmSrc, "utf8");
  }

  const t0 = nowNs();
  const comp = runTool(
    envInfo.tools.tsfgc,
    ["aot", srcToCompile, "--entry", entryName, "--mode", "exe", "--profile", profile, "--isa", isa, "--out", exePath],
    { env: envInfo.tsfgEnv, timeoutMs: 180000 },
  );
  const compileNs = Number(nowNs() - t0);
  if (comp.timedOut) {
    throw makeTimeoutError(`tsfgc aot (${targetId}) compile timed out after ${comp.timeoutMs}ms`);
  }
  if (!comp.ok || !existsSync(exePath)) {
    throw new Error(`tsfgc aot (${targetId}) failed for '${tsFile}': ${comp.stderr || comp.stdout}`);
  }
  return {
    exePath,
    compileMs: compileNs / 1e6,
    compileLoadMs: compileNs / 1e6,
    binaryBytes: statSync(exePath).size,
  };
}

function invokeTsfgAotExe(envInfo, exePath, opts) {
  const args = [
    "--entry",
    opts.entryName ?? "main",
    "--args",
    String(opts.inner),
    "--fuel",
    String(opts.fuel),
    "--bench-iters",
    String(opts.iters),
    "--bench-warmup",
    String(opts.warmup),
  ];
  const pinned = wrapPinCpu(exePath, args, opts.pinCpu, envInfo);
  const res = runTool(pinned.cmd, pinned.args, {
    env: envInfo.tsfgEnv,
    timeoutMs: opts.timeoutMs ?? 120000,
  });
  if (res.timedOut) {
    throw makeTimeoutError(`tsfg-aot exe '${path.basename(exePath)}' timed out after ${res.timeoutMs}ms`);
  }
  if (!res.ok) {
    throw new Error(`tsfg-aot exe '${exePath}' failed (status=${res.status}): ${res.stderr || res.stdout}`);
  }
  const parsed = parseLastJsonLine(res.stdout);
  if (!parsed || parsed.status !== "ok") {
    throw new Error(`tsfg-aot exe returned non-ok status: ${res.stdout || res.stderr}`);
  }
  return parsed;
}

export function runTsfgAotTarget(envInfo, targetId, artifact, opts) {
  const fuel = opts.fuel ?? 50000000;
  const timeoutMs = opts.timeoutMs ?? 120000;
  const cold = invokeTsfgAotExe(envInfo, artifact.exePath, {
    entryName: opts.entryName ?? "main",
    inner: opts.inner,
    fuel,
    iters: 1,
    warmup: 0,
    pinCpu: opts.pinCpu,
    timeoutMs,
  });
  const checksum = (typeof cold.i32 === "number" ? cold.i32 : Number(cold.value ?? 0)) | 0;
  const firstIterNs = Math.max(1, Number(cold.elapsedNs ?? 0));

  const rawWarmup = opts.warmup ?? 3;
  const rawIters = Math.max(1, opts.iters ?? 15);
  const maxSampleMs = opts.maxSampleMs ?? 25000;
  const { effWarmup, effIters, reuseCold } = computeAdaptiveBudget(firstIterNs, rawWarmup, rawIters, maxSampleMs);

  const samplesNs = [];
  let lastSteady = cold;
  let perChunkIters = 1;

  if (reuseCold) {
    samplesNs.push(Number(firstIterNs.toFixed(2)));
  } else {
    const minMs = opts.minMs ?? 200;
    let batchIters = effIters;
    if (minMs > 0 && firstIterNs * effIters < minMs * 1e6) {
      const needed = Math.ceil((minMs * 1e6) / Math.max(firstIterNs, 500));
      batchIters = Math.min(500000, Math.max(effIters, needed));
    }

    const sampleChunks = firstIterNs <= 5e7 ? Math.min(5, effIters) : 1;
    perChunkIters = Math.max(1, Math.ceil(batchIters / sampleChunks));

    for (let s = 0; s < sampleChunks; s++) {
      const steady = invokeTsfgAotExe(envInfo, artifact.exePath, {
        entryName: opts.entryName ?? "main",
        inner: opts.inner,
        fuel,
        iters: perChunkIters,
        warmup: effWarmup,
        pinCpu: opts.pinCpu,
        timeoutMs,
      });
      const steadyChecksum = (typeof steady.i32 === "number" ? steady.i32 : Number(steady.value ?? 0)) | 0;
      if (steadyChecksum !== checksum) {
        throw new Error(`CHECKSUM_MISMATCH inside ${targetId}: cold=${checksum} steady=${steadyChecksum}`);
      }
      samplesNs.push(Number((Number(steady.elapsedNs ?? 0) / perChunkIters).toFixed(2)));
      lastSteady = steady;
    }
  }

  return {
    status: "ok",
    targetId,
    checksum,
    compileLoadMs: Number(artifact.compileLoadMs.toFixed(3)),
    firstIterNs,
    samplesNs,
    itersPerSample: perChunkIters,
    fuelConsumed: Number(lastSteady.fuelConsumed ?? 0),
    gcAllocs: Math.round(Number(lastSteady.gcAllocDelta ?? 0)),
    gcCollections: 0,
    peakRssKb: 0,
  };
}

function isMainModule() {
  if (!process.argv[1]) return false;
  return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
}

if (isMainModule()) {
  const argv = process.argv.slice(2);
  let tsFile = "";
  let target = "tsfg-vm-norm";
  let warmup = 3;
  let iters = 15;
  let inner = 1;
  let fuel = 50000000;
  let minMs = 200;
  let maxSampleMs = 25000;
  let timeoutMs = 120000;
  let outDir = path.resolve("out/bench/build");
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--target" && i + 1 < argv.length) target = argv[++i];
    else if (argv[i] === "--warmup" && i + 1 < argv.length) warmup = Number.parseInt(argv[++i], 10);
    else if (argv[i] === "--iters" && i + 1 < argv.length) iters = Number.parseInt(argv[++i], 10);
    else if (argv[i] === "--inner" && i + 1 < argv.length) inner = Number.parseInt(argv[++i], 10);
    else if (argv[i] === "--fuel" && i + 1 < argv.length) fuel = Number.parseInt(argv[++i], 10);
    else if (argv[i] === "--min-ms" && i + 1 < argv.length) minMs = Number.parseFloat(argv[++i]);
    else if (argv[i] === "--max-sample-ms" && i + 1 < argv.length) maxSampleMs = Number.parseFloat(argv[++i]);
    else if (argv[i] === "--timeout-ms" && i + 1 < argv.length) timeoutMs = Number.parseInt(argv[++i], 10);
    else if (argv[i] === "--build-dir" && i + 1 < argv.length) outDir = path.resolve(argv[++i]);
    else if (!argv[i].startsWith("--") && !tsFile) tsFile = path.resolve(argv[i]);
  }
  if (!tsFile) {
    process.stderr.write("Usage: node harness-tsfg.mjs <file.ts> --target <id> --warmup W --iters N --inner K\n");
    process.exit(2);
  }
  const envInfo = probeEnvironment();
  const id = path.basename(tsFile, ".ts");
  let res;
  if (target.startsWith("tsfg-aot")) {
    const art = compileTsfgAotTarget(envInfo, target, tsFile, outDir, id);
    res = runTsfgAotTarget(envInfo, target, art, { warmup, iters, inner, fuel, minMs, maxSampleMs, timeoutMs });
  } else {
    let art = compileTsfgBytecode(envInfo, tsFile, outDir, id);
    if (target === "tsfg-vm-pgo") {
      art = compileTsfgPgoArtifact(envInfo, art, outDir, id, inner, fuel);
    }
    res = runTsfgVmTarget(envInfo, target, art, { warmup, iters, inner, fuel, minMs, maxSampleMs, timeoutMs });
  }
  process.stdout.write(`${JSON.stringify(res)}\n`);
}
