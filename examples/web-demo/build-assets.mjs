// SPDX-License-Identifier: MIT
/**
 * Builds `wasm32-web` demo payloads (`single` + `shared` runtimes, deterministic `.wasm.br`,
 * and `dylink.0` native hot-patch side modules) into `examples/web-demo/out/`.
 *
 * Uses locked tools from `TSFG_TOOLS_DIR` when present, or falls back to local Zig 0.16
 * (`zig build-obj`, `zig cc`, `zig wasm-ld`) with zero external build dependencies.
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readFile, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { brotliCompressSync, constants as zlibConstants } from "node:zlib";

const DEMO_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(DEMO_DIR, "../..");
const OUT_DIR = path.join(DEMO_DIR, "out");
const WORK_DIR = path.join(OUT_DIR, ".work");

const WASM_INITIAL_MEMORY_BYTES = 2 * 1024 * 1024;
const WASM_SHARED_MAX_MEMORY_BYTES = 64 * 1024 * 1024;

const ZIG_MCPU_SINGLE =
  "mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals";
const ZIG_MCPU_SHARED = `${ZIG_MCPU_SINGLE}+atomics`;

const PATCH_SPECS = Object.freeze([
  { id: "v1", exportName: "tsfg_patch_fn", multiplier: 10, offset: 1, label: "x * 10 + 1" },
  { id: "v2", exportName: "tsfg_patch_fn", multiplier: 20, offset: 2, label: "x * 20 + 2" },
  { id: "v3", exportName: "tsfg_patch_fn", multiplier: 30, offset: 3, label: "x * 30 + 3" },
]);

function sha256Hex(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function compressDeterministicBrotli(wasmBytes) {
  return new Uint8Array(
    brotliCompressSync(wasmBytes, {
      params: {
        [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_GENERIC,
        [zlibConstants.BROTLI_PARAM_LGWIN]: 22,
        [zlibConstants.BROTLI_PARAM_LGBLOCK]: 0,
        [zlibConstants.BROTLI_PARAM_QUALITY]: 11,
        [zlibConstants.BROTLI_PARAM_SIZE_HINT]: wasmBytes.byteLength,
      },
    }),
  );
}

function runChecked(exe, args, opts = {}) {
  const res = spawnSync(exe, args, {
    cwd: opts.cwd ?? REPO_ROOT,
    env: opts.env ?? process.env,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`Failed spawning ${exe}: ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(
      `Command failed (exit ${res.status}): ${exe} ${args.join(" ")}\n${res.stderr || ""}\n${res.stdout || ""}`,
    );
  }
  return res;
}

function probeZigExecutable() {
  const exeSuffix = process.platform === "win32" ? ".exe" : "";
  const candidates = [];
  if (process.env.ZIG_EXE) candidates.push(process.env.ZIG_EXE);
  if (process.env.TSFG_TOOLS_DIR) {
    candidates.push(path.join(process.env.TSFG_TOOLS_DIR, "zig", `zig${exeSuffix}`));
  }
  candidates.push(
    path.join(os.homedir(), ".cache", "tsfg-tools", "zig", `zig${exeSuffix}`),
    path.join(os.homedir(), ".zvm", "0.16.0", `zig${exeSuffix}`),
    path.join(os.homedir(), ".zvm", "bin", `zig${exeSuffix}`),
    `zig${exeSuffix}`,
  );

  for (const cand of candidates) {
    if (path.isAbsolute(cand) && !existsSync(cand)) continue;
    const probe = spawnSync(cand, ["env"], { encoding: "utf8" });
    if (probe.status === 0 && probe.stdout) {
      const exeMatch = /\.zig_exe\s*=\s*"([^"]+)"/.exec(probe.stdout);
      const libMatch = /\.lib_dir\s*=\s*"([^"]+)"/.exec(probe.stdout);
      const verMatch = /\.version\s*=\s*"([^"]+)"/.exec(probe.stdout);
      const resolvedExe = exeMatch ? exeMatch[1].replace(/\\\\/g, "\\") : cand;
      const libDir = libMatch ? libMatch[1].replace(/\\\\/g, "\\") : path.join(path.dirname(resolvedExe), "lib");
      return {
        zig: resolvedExe,
        zigLibDir: libDir,
        zigVersion: verMatch ? verMatch[1] : "unknown",
      };
    }
  }
  throw new Error(
    "Could not locate Zig 0.16 executable. Set ZIG_EXE or TSFG_TOOLS_DIR, or install Zig 0.16 in PATH.",
  );
}

function resolveToolChain() {
  const zigInfo = probeZigExecutable();
  const exeSuffix = process.platform === "win32" ? ".exe" : "";
  const toolsDir = process.env.TSFG_TOOLS_DIR || path.join(os.homedir(), ".cache", "tsfg-tools");
  const lockedClang = path.join(toolsDir, "llvm", "bin", `clang${exeSuffix}`);
  const lockedWasmLd = path.join(toolsDir, "llvm", "bin", `wasm-ld${exeSuffix}`);

  return {
    ...zigInfo,
    clang: existsSync(lockedClang) ? lockedClang : null,
    wasmLd: existsSync(lockedWasmLd) ? lockedWasmLd : null,
  };
}

function runWasmLd(tools, ldArgs, cwd) {
  if (tools.wasmLd) {
    runChecked(tools.wasmLd, ldArgs, { cwd });
  } else {
    runChecked(tools.zig, ["wasm-ld", ...ldArgs], { cwd });
  }
}

function compileCObjectToWasm(tools, cPath, objPath, threading, cwd) {
  if (tools.clang) {
    const clangFlags = [
      "--target=wasm32-unknown-unknown",
      "-O2",
      "-fPIC",
      "-fvisibility=hidden",
      "-nostdlib",
      "-msimd128",
      "-mbulk-memory",
      "-msign-ext",
      "-mnontrapping-fptoint",
      "-mmutable-globals",
      "-mno-relaxed-simd",
      "-mno-reference-types",
      ...(threading === "shared" ? ["-matomics"] : []),
      "-c",
      cPath,
      "-o",
      objPath,
    ];
    runChecked(tools.clang, clangFlags, { cwd });
    return;
  }

  const mcpu = threading === "shared" ? ZIG_MCPU_SHARED : ZIG_MCPU_SINGLE;
  runChecked(
    tools.zig,
    [
      "cc",
      "-target",
      "wasm32-freestanding",
      `-mcpu=${mcpu}`,
      "-O2",
      "-fPIC",
      "-fvisibility=hidden",
      "-nostdlib",
      "-c",
      cPath,
      "-o",
      objPath,
    ],
    { cwd },
  );
}

async function computeRuntimeFingerprint() {
  const entry = path.join(REPO_ROOT, "runtime", "web-exports.zig");
  const host = path.join(REPO_ROOT, "runtime", "web-host.zig");
  const s1 = await stat(entry);
  const s2 = await stat(host);
  return `${s1.mtimeMs}:${s1.size}:${s2.mtimeMs}:${s2.size}:v1`;
}

async function buildRuntimeVariant(tools, variant, zigEnv, jobs, force = false) {
  const objPath = path.join(WORK_DIR, `tsfg-runtime.${variant}.o`);
  const wasmPath = path.join(OUT_DIR, `tsfg-runtime.${variant}.wasm`);
  const brPath = path.join(OUT_DIR, `tsfg-runtime.${variant}.wasm.br`);
  const zigEntry = path.join(REPO_ROOT, "runtime", "web-exports.zig");
  const mcpu = variant === "shared" ? ZIG_MCPU_SHARED : ZIG_MCPU_SINGLE;

  if (!force && existsSync(wasmPath) && existsSync(brPath)) {
    const wasmBytes = new Uint8Array(await readFile(wasmPath));
    const brBytes = new Uint8Array(await readFile(brPath));
    if (wasmBytes.byteLength > 8 && wasmBytes[0] === 0x00 && wasmBytes[1] === 0x61) {
      console.log(`[web-demo] reusing existing ${path.basename(wasmPath)} (${wasmBytes.byteLength} B)`);
      return {
        file: path.basename(wasmPath),
        brotliFile: path.basename(brPath),
        rawBytes: wasmBytes.byteLength,
        brotliBytes: brBytes.byteLength,
        sha256: `sha256:${sha256Hex(wasmBytes)}`,
        brotliSha256: `sha256:${sha256Hex(brBytes)}`,
      };
    }
  }

  const started = Date.now();
  console.log(`[web-demo] compiling runtime (${variant}) with Zig ${tools.zigVersion}...`);
  runChecked(
    tools.zig,
    [
      "build-obj",
      `-j${jobs}`,
      zigEntry,
      "--zig-lib-dir",
      tools.zigLibDir,
      "-target",
      "wasm32-freestanding",
      "-mcpu",
      mcpu,
      "-OReleaseSafe",
      variant === "single" ? "-fsingle-threaded" : "-fno-single-threaded",
      "-fcompiler-rt",
      "-fno-lto",
      "-fno-incremental",
      `-femit-bin=${objPath}`,
      "--cache-dir",
      path.join(WORK_DIR, "zig-cache"),
      "--global-cache-dir",
      path.join(WORK_DIR, "zig-global"),
    ],
    { cwd: REPO_ROOT, env: zigEnv },
  );

  const ldArgs = [
    "--threads=1",
    "--no-entry",
    "--export-dynamic",
    "--export-table",
    "--growable-table",
    "--gc-sections",
    "--strip-debug",
    "--export=__stack_pointer",
    `--initial-memory=${WASM_INITIAL_MEMORY_BYTES}`,
    ...(variant === "shared"
      ? [
          "--import-memory",
          "--export-memory",
          "--shared-memory",
          "--export-if-defined=__tls_size",
          "--export-if-defined=__tls_align",
          "--export-if-defined=__wasm_init_tls",
          `--max-memory=${WASM_SHARED_MAX_MEMORY_BYTES}`,
        ]
      : []),
    "-o",
    wasmPath,
    objPath,
  ];
  runWasmLd(tools, ldArgs, WORK_DIR);

  const wasmBytes = new Uint8Array(await readFile(wasmPath));
  const brBytes = compressDeterministicBrotli(wasmBytes);
  await writeFile(brPath, brBytes);

  const elapsed = ((Date.now() - started) / 1000).toFixed(1);
  console.log(
    `[web-demo] ${variant}: ${wasmBytes.byteLength} B raw -> ${brBytes.byteLength} B brotli (${elapsed}s)`,
  );

  return {
    file: path.basename(wasmPath),
    brotliFile: path.basename(brPath),
    rawBytes: wasmBytes.byteLength,
    brotliBytes: brBytes.byteLength,
    sha256: `sha256:${sha256Hex(wasmBytes)}`,
    brotliSha256: `sha256:${sha256Hex(brBytes)}`,
  };
}

async function buildDylinkPatch(tools, spec, variant, zigEnv) {
  const cPath = path.join(WORK_DIR, `patch-${spec.id}.${variant}.c`);
  const objPath = path.join(WORK_DIR, `patch-${spec.id}.${variant}.o`);
  const wasmPath = path.join(OUT_DIR, `patch-${spec.id}.${variant}.wasm`);

  const cSource = [
    "/* SPDX-License-Identifier: MIT */",
    "typedef int i32;",
    "typedef unsigned int u32;",
    `__attribute__((visibility("default"))) i32 ${spec.exportName}(i32 x) {`,
    `  return (i32)((u32)x * (u32)(${spec.multiplier | 0}) + (u32)(${spec.offset | 0}));`,
    "}",
    "",
  ].join("\n");
  await writeFile(cPath, cSource, "utf8");

  compileCObjectToWasm(tools, cPath, objPath, variant, WORK_DIR);

  const ldArgs = [
    "--threads=1",
    "--experimental-pic",
    "-shared",
    "--export-dynamic",
    "--strip-debug",
    ...(variant === "shared"
      ? ["--shared-memory", `--max-memory=${WASM_SHARED_MAX_MEMORY_BYTES}`]
      : []),
    "-o",
    wasmPath,
    objPath,
  ];
  runWasmLd(tools, ldArgs, WORK_DIR);

  const wasmBytes = new Uint8Array(await readFile(wasmPath));
  return {
    id: spec.id,
    variant,
    file: path.basename(wasmPath),
    exportName: spec.exportName,
    multiplier: spec.multiplier,
    offset: spec.offset,
    label: spec.label,
    bytes: wasmBytes.byteLength,
    sha256: `sha256:${sha256Hex(wasmBytes)}`,
  };
}

export async function ensureDemoAssets(opts = {}) {
  const force = Boolean(opts.force);
  const manifestPath = path.join(OUT_DIR, "manifest.json");
  const fingerprint = await computeRuntimeFingerprint();

  if (!force && existsSync(manifestPath)) {
    try {
      const existing = JSON.parse(await readFile(manifestPath, "utf8"));
      const allExist =
        existing.fingerprint === fingerprint &&
        existsSync(path.join(OUT_DIR, existing.runtimes.single.file)) &&
        existsSync(path.join(OUT_DIR, existing.runtimes.shared.file)) &&
        existing.patches.every((p) => existsSync(path.join(OUT_DIR, p.file)));
      if (allExist) {
        return existing;
      }
    } catch {
      // Rebuild on corrupt manifest.
    }
  }

  await mkdir(path.join(WORK_DIR, "tmp"), { recursive: true });
  const tools = resolveToolChain();
  const jobs = String(Math.min(8, Math.max(1, os.availableParallelism())));
  const zigEnv = {
    ...process.env,
    ZIG_LOCAL_CACHE_DIR: path.join(WORK_DIR, "zig-cache"),
    ZIG_GLOBAL_CACHE_DIR: path.join(WORK_DIR, "zig-global"),
    TEMP: path.join(WORK_DIR, "tmp"),
    TMP: path.join(WORK_DIR, "tmp"),
  };

  const single = await buildRuntimeVariant(tools, "single", zigEnv, jobs, force);
  const shared = await buildRuntimeVariant(tools, "shared", zigEnv, jobs, force);

  const patches = [];
  for (const spec of PATCH_SPECS) {
    for (const variant of ["single", "shared"]) {
      patches.push(await buildDylinkPatch(tools, spec, variant, zigEnv));
    }
  }

  const manifest = {
    schemaVersion: 1,
    builtAt: new Date().toISOString(),
    fingerprint,
    toolchain: {
      zigVersion: tools.zigVersion,
      linker: tools.wasmLd ? "locked-wasm-ld" : "zig-wasm-ld",
      cc: tools.clang ? "locked-clang" : "zig-cc",
      nodeVersion: process.version,
    },
    runtimes: { single, shared },
    patches,
  };
  await writeFile(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, "utf8");
  return manifest;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const force = process.argv.includes("--force");
  ensureDemoAssets({ force })
    .then((manifest) => {
      console.log("[web-demo] assets ready:", manifest.runtimes.single.file, manifest.runtimes.shared.file);
    })
    .catch((err) => {
      console.error(err);
      process.exitCode = 1;
    });
}
