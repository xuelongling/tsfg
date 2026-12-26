// SPDX-License-Identifier: MIT
/**
 * Shared Node 24.20.0 offline test harness for `wasm32-web` three-fixture verification,
 * multi-target 32-bit ABI probes, `TSFGR05B` v3 bytecode generation, `dylink.0` side-module
 * compilation, and strict minigame sandbox enforcement.
 */

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { cp, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";
import {
  brotliCompressSync,
  brotliDecompressSync,
  constants as zlibConstants,
} from "node:zlib";
import { resolveLockedClosureDir } from "../../compiler/tsfg-paths.mjs";

export const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
export const DEFAULT_TOOLS_DIR = resolveLockedClosureDir() ?? path.join(homedir(), ".cache", "tsfg-tools");

export const EXPECTED_WASM32_DATALAYOUT =
  "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";
export const EXPECTED_WASM32_TRIPLE = "wasm32-unknown-unknown";

export const ZIG_MCPU_SINGLE =
  "mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals";
export const ZIG_MCPU_SHARED = `${ZIG_MCPU_SINGLE}+atomics`;

export const WASM_INITIAL_MEMORY_BYTES = 2 * 1024 * 1024;
export const WASM_SHARED_MAX_MEMORY_BYTES = 64 * 1024 * 1024;

export const CLANG_COMMON_FLAGS = Object.freeze([
  `--target=${EXPECTED_WASM32_TRIPLE}`,
  "-msimd128",
  "-mbulk-memory",
  "-msign-ext",
  "-mnontrapping-fptoint",
  "-mmutable-globals",
  "-mno-relaxed-simd",
  "-mno-reference-types",
]);

/**
 * Resolves the locked toolchain binaries under `TSFG_TOOLS_DIR || path.join(homedir(), ".cache", "tsfg-tools")`.
 */
export function resolveLockedTools(toolsDir = process.env.TSFG_TOOLS_DIR || DEFAULT_TOOLS_DIR) {
  const root = path.resolve(toolsDir);
  const isWin = process.platform === "win32";
  const exe = isWin ? ".exe" : "";
  const tools = {
    root,
    node: isWin ? path.join(root, "node", "node.exe") : path.join(root, "node", "bin", "node"),
    zig: path.join(root, "zig", `zig${exe}`),
    zigLibDir: path.join(root, "zig", "lib"),
    clang: path.join(root, "llvm", "bin", `clang${exe}`),
    wasmLd: path.join(root, "llvm", "bin", `wasm-ld${exe}`),
    objcopy: path.join(root, "llvm", "bin", `llvm-objcopy${exe}`),
    readobj: path.join(root, "llvm", "bin", `llvm-readobj${exe}`),
  };
  for (const [name, binPath] of Object.entries(tools)) {
    if (name === "root" || name === "zigLibDir" || name === "readobj") continue;
    if (!existsSync(binPath)) {
      throw new Error(`Locked tool "${name}" missing at ${binPath} (set TSFG_TOOLS_DIR if cached elsewhere)`);
    }
  }
  return Object.freeze(tools);
}

/**
 * Runs a locked tool synchronously and fails loudly with stderr on non-zero exit.
 * @param {string} exe
 * @param {string[]} args
 * @param {{ cwd?: string, env?: Record<string, string | undefined>, input?: Buffer | string }} [opts]
 */
export function runToolChecked(exe, args, opts = {}) {
  const res = spawnSync(exe, args, {
    cwd: opts.cwd ?? REPO_ROOT,
    env: opts.env ?? process.env,
    input: opts.input,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`Failed spawning ${exe}: ${res.error.message}`);
  }
  if (res.status !== 0) {
    const stderr = res.stderr ? res.stderr.toString("utf8") : "";
    const stdout = res.stdout ? res.stdout.toString("utf8") : "";
    throw new Error(
      `Command failed (exit ${res.status}): ${exe} ${args.join(" ")}\nSTDERR:\n${stderr}\nSTDOUT:\n${stdout}`,
    );
  }
  return res;
}

/**
 * Computes canonical `sha256:<hex>` digest over bytes or UTF-8 string.
 * @param {Uint8Array | string} data
 */
export function sha256Digest(data) {
  return `sha256:${createHash("sha256").update(data).digest("hex")}`;
}

/**
 * Fixed RFC 7932 Brotli parameters from `docs/tsfg-web-platform.md` §7.2.
 * @param {"debug" | "release"} profile
 * @param {number} byteLength
 */
export function deterministicBrotliParams(profile, byteLength) {
  return {
    [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_GENERIC,
    [zlibConstants.BROTLI_PARAM_LGWIN]: 22,
    [zlibConstants.BROTLI_PARAM_LGBLOCK]: 0,
    [zlibConstants.BROTLI_PARAM_QUALITY]: profile === "release" ? 11 : 4,
    [zlibConstants.BROTLI_PARAM_SIZE_HINT]: byteLength,
  };
}

/**
 * Compresses stripped `.wasm` bytes deterministically with Node 24's embedded Brotli encoder.
 * @param {Uint8Array} wasmBytes
 * @param {"debug" | "release"} [profile]
 */
export function compressDeterministicBrotli(wasmBytes, profile = "release") {
  return brotliCompressSync(wasmBytes, {
    params: deterministicBrotliParams(profile, wasmBytes.byteLength),
  });
}

export const WEB_LOADER_NAMES = Object.freeze([
  "browser-loader.mjs",
  "engine-worker.mjs",
  "host-imports.mjs",
  "job-worker.mjs",
  "minigame-loader.mjs",
  "worker-pool.mjs",
]);

const WEB_ARTIFACT_BUILD_FLAGS_VERSION = "v2:j1:threads1:gc-sections:sp:tls";

/**
 * Builds a synthetic locked runtime descriptor pointing `eng/build-web.mjs` at the verified
 * local toolchain cache (`TSFG_TOOLS_DIR` or `~/.cache/tsfg-tools`, no Debian sysroot / busybox needed).
 */
export async function createLocalWebRuntimeDescriptor(tools = resolveLockedTools()) {
  const lock = JSON.parse(await readFile(path.join(REPO_ROOT, "eng", "toolchains.lock.json"), "utf8"));
  const hostPlatform = process.platform === "win32" ? "windows-x86_64-msvc" : "linux-x86_64-gnu";

  // Compute canonical `wasm32-web` closure digest aligned with `eng/build-toolchain.mjs`.
  const { selectToolchain, toolchainClosureDigest } = await import("../../eng/build-toolchain.mjs");
  const selections = selectToolchain(lock, "wasm32-web", hostPlatform);
  const lockDigest = toolchainClosureDigest(lock, selections, "wasm32-web");

  return {
    closurePath: tools.root,
    lock,
    lockDigest,
    platform: hostPlatform,
    selections,
    webTools: {
      clang: tools.clang,
      node: tools.node,
      objcopy: tools.objcopy,
      wasmLd: tools.wasmLd,
      zig: tools.zig,
      zigLibDir: tools.zigLibDir,
    },
  };
}

/**
 * Parses LEB128 unsigned integer from a Wasm binary buffer.
 * @param {Uint8Array} bytes
 * @param {number} offset
 */
function readUleb128(bytes, offset) {
  let result = 0;
  let shift = 0;
  let pos = offset;
  while (pos < bytes.length) {
    const byte = bytes[pos++];
    result |= (byte & 0x7f) << shift;
    if ((byte & 0x80) === 0) break;
    shift += 7;
  }
  return { value: result >>> 0, offset: pos };
}

/**
 * Parses all Wasm custom sections (`sectionId === 0`) and decodes `target_features` + `dylink.0`.
 * @param {Uint8Array} wasmBytes
 */
export function inspectWasmBinaryStructure(wasmBytes) {
  const bytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  assert.ok(bytes.length >= 8, "Wasm binary must be at least 8 bytes");
  assert.equal(bytes[0], 0x00, "Wasm magic byte 0");
  assert.equal(bytes[1], 0x61, "Wasm magic byte 1");
  assert.equal(bytes[2], 0x73, "Wasm magic byte 2");
  assert.equal(bytes[3], 0x6d, "Wasm magic byte 3");

  const decoder = new TextDecoder("utf-8");
  /** @type {Array<{ name: string, byteLength: number, payload: Uint8Array }>} */
  const customSections = [];
  /** @type {Array<{ prefix: string, name: string }>} */
  const targetFeatures = [];

  let pos = 8;
  while (pos < bytes.length) {
    const sectionId = bytes[pos++];
    const sizeInfo = readUleb128(bytes, pos);
    pos = sizeInfo.offset;
    const sectionEnd = pos + sizeInfo.value;
    if (sectionId === 0) {
      const nameLen = readUleb128(bytes, pos);
      const nameStart = nameLen.offset;
      const nameEnd = nameStart + nameLen.value;
      const name = decoder.decode(bytes.subarray(nameStart, nameEnd));
      const payload = bytes.subarray(nameEnd, sectionEnd);
      customSections.push({ name, byteLength: payload.byteLength, payload });

      if (name === "target_features") {
        let fpos = 0;
        const countInfo = readUleb128(payload, fpos);
        fpos = countInfo.offset;
        for (let i = 0; i < countInfo.value && fpos < payload.length; i += 1) {
          const prefixByte = payload[fpos++];
          const prefix = String.fromCharCode(prefixByte);
          const fLen = readUleb128(payload, fpos);
          fpos = fLen.offset;
          const fname = decoder.decode(payload.subarray(fpos, fpos + fLen.value));
          fpos += fLen.value;
          targetFeatures.push({ prefix, name: fname });
        }
      }
    }
    pos = sectionEnd;
  }

  const mod = new WebAssembly.Module(bytes);
  const imports = WebAssembly.Module.imports(mod);
  const exports = WebAssembly.Module.exports(mod);
  const debugSections = customSections.filter((s) => s.name.startsWith(".debug"));
  const hasDylink0 = customSections.some((s) => s.name === "dylink.0");

  return {
    customSections,
    debugSections,
    exports,
    hasDylink0,
    imports,
    module: mod,
    targetFeatures,
  };
}

/** @type {Map<string, Promise<any>>} */
const runtimeBuildCache = new Map();

async function computeRuntimeSourceDigest(profile, toolsRoot) {
  const hash = createHash("sha256");
  hash.update(`${WEB_ARTIFACT_BUILD_FLAGS_VERSION}:${profile}:${toolsRoot}\0`);
  const dirs = [
    path.join(REPO_ROOT, "runtime"),
  ];
  /** @type {string[]} */
  const files = [
    path.join(REPO_ROOT, "tests", "web", "fixtures-harness.mjs"),
  ];
  while (dirs.length > 0) {
    const dir = dirs.pop();
    const entries = await readdir(dir, { withFileTypes: true });
    for (const ent of entries) {
      if (ent.name === ".zig-cache" || ent.name === "zig-out") continue;
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) dirs.push(full);
      else if (ent.isFile() && (ent.name.endsWith(".zig") || ent.name.endsWith(".mjs"))) {
        files.push(full);
      }
    }
  }
  files.sort();
  for (const full of files) {
    hash.update(path.relative(REPO_ROOT, full));
    hash.update("\0");
    hash.update(await readFile(full));
    hash.update("\0");
  }
  return hash.digest("hex").slice(0, 16);
}

/**
 * Compiles `runtime/web-exports.zig` into verified stripped `single` and `shared` `.wasm`,
 * `.wasm.debug`, and deterministic `.wasm.br` artifacts (content-addressed disk cache shared
 * across `node --test` subprocesses so Zig compiles once per source + build-flag revision).
 *
 * @param {{ profile?: "debug" | "release", tools?: ReturnType<typeof resolveLockedTools> }} [opts]
 */
export function ensureWebRuntimeArtifacts(opts = {}) {
  const profile = opts.profile ?? "release";
  const tools = opts.tools ?? resolveLockedTools();
  const cacheKey = `${profile}:${tools.root}`;
  if (runtimeBuildCache.has(cacheKey)) {
    return runtimeBuildCache.get(cacheKey);
  }

  const promise = (async () => {
    const sourceTag = await computeRuntimeSourceDigest(profile, tools.root);
    const workDir = process.env.TSFG_WEB_ARTIFACTS_DIR
      ? path.resolve(process.env.TSFG_WEB_ARTIFACTS_DIR)
      : path.join(tmpdir(), `tsfg-web-artifacts-cache-${profile}-${sourceTag}`);
    const readyMarker = path.join(workDir, ".ready.json");

    if (existsSync(readyMarker)) {
      for (const pkgKind of /** @type {const} */ (["auto", "single"])) {
        const loadersDir = path.join(workDir, `pkg-${pkgKind}`, "loaders");
        await mkdir(loadersDir, { recursive: true });
        for (const loaderName of WEB_LOADER_NAMES) {
          const src = path.join(REPO_ROOT, "runtime", "web", loaderName);
          if (existsSync(src)) {
            await cp(src, path.join(loadersDir, loaderName));
          }
        }
      }
      const out = {
        profile,
        workDir,
        autoPackageDir: path.join(workDir, "pkg-auto"),
        singlePackageDir: path.join(workDir, "pkg-single"),
        /** @type {Record<"single" | "shared", { wasmPath: string, brPath: string, debugPath: string, wasmBytes: Uint8Array, brBytes: Uint8Array, debugBytes: Uint8Array }>} */
        variants: /** @type {any} */ ({}),
      };
      for (const variant of /** @type {const} */ (["single", "shared"])) {
        const wasmPath = path.join(workDir, `tsfg-runtime.${variant}.wasm`);
        const debugPath = path.join(workDir, `tsfg-runtime.${variant}.wasm.debug`);
        const brPath = path.join(workDir, `tsfg-runtime.${variant}.wasm.br`);
        out.variants[variant] = {
          wasmPath,
          brPath,
          debugPath,
          wasmBytes: new Uint8Array(await readFile(wasmPath)),
          brBytes: new Uint8Array(await readFile(brPath)),
          debugBytes: new Uint8Array(await readFile(debugPath)),
        };
      }
      return out;
    }

    await mkdir(workDir, { recursive: true });

    const zigEntry = path.join(REPO_ROOT, "runtime", "web-exports.zig");
    assert.ok(
      existsSync(zigEntry),
      `runtime/web-exports.zig must exist before running Web runtime fixtures (${zigEntry})`,
    );

    const zigOptimize = profile === "debug" ? "debug" : "safe";
    const zigCache = path.join(workDir, "zig-local-cache");
    const zigGlobal = path.join(workDir, "zig-global-cache");
    await mkdir(zigCache, { recursive: true });
    await mkdir(zigGlobal, { recursive: true });

    const out = {
      profile,
      workDir,
      /** @type {Record<"single" | "shared", { wasmPath: string, brPath: string, debugPath: string, wasmBytes: Uint8Array, brBytes: Uint8Array, debugBytes: Uint8Array }>} */
      variants: /** @type {any} */ ({}),
    };

    for (const variant of /** @type {const} */ (["single", "shared"])) {
      const mcpu = variant === "shared" ? ZIG_MCPU_SHARED : ZIG_MCPU_SINGLE;
      const objPath = path.join(workDir, `tsfg-runtime.${variant}.o`);
      const rawWasmPath = path.join(workDir, `tsfg-runtime.${variant}.raw.wasm`);
      const wasmPath = path.join(workDir, `tsfg-runtime.${variant}.wasm`);
      const debugPath = path.join(workDir, `tsfg-runtime.${variant}.wasm.debug`);
      const brPath = path.join(workDir, `tsfg-runtime.${variant}.wasm.br`);

      const zigArgs = [
        "build-obj",
        "-j1",
        zigEntry,
        "--zig-lib-dir", tools.zigLibDir,
        "-target", "wasm32-freestanding",
        "-mcpu", mcpu,
        `-O${zigOptimize}`,
        variant === "single" ? "-fsingle-threaded" : "-fno-single-threaded",
        "-fcompiler-rt",
        "-fno-lto",
        "-fno-incremental",
        `-femit-bin=${objPath}`,
        "--cache-dir", zigCache,
        "--global-cache-dir", zigGlobal,
      ];
      runToolChecked(tools.zig, zigArgs, { cwd: REPO_ROOT });

      const ldArgs = [
        "--threads=1",
        "--no-entry",
        "--export-dynamic",
        "--export-table",
        "--growable-table",
        "--gc-sections",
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
        "-o", rawWasmPath,
        objPath,
      ];
      runToolChecked(tools.wasmLd, ldArgs, { cwd: workDir });

      runToolChecked(tools.objcopy, ["--only-keep-debug", rawWasmPath, debugPath], { cwd: workDir });
      runToolChecked(tools.objcopy, ["--strip-debug", rawWasmPath, wasmPath], { cwd: workDir });

      const wasmBytes = new Uint8Array(await readFile(wasmPath));
      const debugBytes = new Uint8Array(await readFile(debugPath));
      const brBytes = new Uint8Array(compressDeterministicBrotli(wasmBytes, profile));
      await writeFile(brPath, brBytes);

      out.variants[variant] = {
        wasmPath,
        brPath,
        debugPath,
        wasmBytes,
        brBytes,
        debugBytes,
      };
    }

    // Also materialize frozen package directories simulating `auto` and `single` distributions.
    for (const pkgKind of /** @type {const} */ (["auto", "single"])) {
      const pkgDir = path.join(workDir, `pkg-${pkgKind}`);
      await mkdir(path.join(pkgDir, "bin"), { recursive: true });
      await mkdir(path.join(pkgDir, "symbols"), { recursive: true });
      await mkdir(path.join(pkgDir, "loaders"), { recursive: true });

      const pkgVariants = pkgKind === "auto" ? ["single", "shared"] : ["single"];
      for (const v of pkgVariants) {
        await writeFile(path.join(pkgDir, "bin", `tsfg-runtime.${v}.wasm`), out.variants[v].wasmBytes);
        await writeFile(path.join(pkgDir, "bin", `tsfg-runtime.${v}.wasm.br`), out.variants[v].brBytes);
        await writeFile(path.join(pkgDir, "symbols", `tsfg-runtime.${v}.wasm.debug`), out.variants[v].debugBytes);
      }
      for (const loaderName of WEB_LOADER_NAMES) {
        const src = path.join(REPO_ROOT, "runtime", "web", loaderName);
        if (existsSync(src)) {
          await cp(src, path.join(pkgDir, "loaders", loaderName));
        }
      }
      out[`${pkgKind}PackageDir`] = pkgDir;
    }

    await writeFile(
      readyMarker,
      `${JSON.stringify({ buildFlagsVersion: WEB_ARTIFACT_BUILD_FLAGS_VERSION, profile, sourceTag })}\n`,
      "utf8",
    );
    return out;
  })();

  runtimeBuildCache.set(cacheKey, promise);
  return promise;
}

/**
 * Internal helper that seals a single-function `TSFGR05B` v3 binary bytecode module.
 *
 * @param {object} spec
 * @param {string} spec.moduleLabel
 * @param {number | bigint} spec.codeVersion
 * @param {string} spec.fnName
 * @param {number} spec.paramCount
 * @param {number} spec.regCount
 * @param {Array<{ op: number, dst: number, a: number, b: number, imm32: number }>} spec.ops
 */
function sealTbcV3SingleFnModule({
  moduleLabel,
  codeVersion,
  fnName,
  paramCount,
  regCount,
  ops,
}) {
  /** @type {Buffer[]} */
  const chunks = [];
  const pushU8 = (v) => { const b = Buffer.alloc(1); b.writeUInt8(v & 0xff, 0); chunks.push(b); };
  const pushU16 = (v) => { const b = Buffer.alloc(2); b.writeUInt16LE(v & 0xffff, 0); chunks.push(b); };
  const pushU32 = (v) => { const b = Buffer.alloc(4); b.writeUInt32LE(v >>> 0, 0); chunks.push(b); };
  const pushI32 = (v) => { const b = Buffer.alloc(4); b.writeInt32LE(v | 0, 0); chunks.push(b); };
  const pushU64 = (v) => { const b = Buffer.alloc(8); b.writeBigUInt64LE(BigInt(v), 0); chunks.push(b); };
  const hash32 = (tag) => createHash("sha256").update(tag, "utf8").digest();

  // Header metadata inside hashed payload:
  chunks.push(hash32(`tsfg.module:${moduleLabel}`)); // module_id (32)
  chunks.push(Buffer.alloc(32)); // abi_hash (32, zero = default)
  chunks.push(Buffer.alloc(32)); // static_schema_hash (32)
  pushU64(BigInt(codeVersion)); // code_version (8)
  pushU16(0); // global_count
  pushU16(0); // required_capabilities.len
  pushU16(0); // const_pool_f64.len
  pushU16(0); // const_pool_str.len (v2+)
  pushU16(0); // type_table.len (v3+)
  pushU16(1); // functions.len = 1

  const nameBytes = Buffer.from(fnName, "utf8");
  chunks.push(hash32(`tsfg.fn:${moduleLabel}:${fnName}`)); // function_id (32)
  pushU16(paramCount); // param_count
  pushU16(regCount); // reg_count
  pushU64(0n); // ref_reg_mask (pure scalar)
  pushU8(1); // is_exported = true (v3+)
  pushU16(nameBytes.length); // name.len
  chunks.push(nameBytes);
  chunks.push(hash32("sig:(i32,i32)->i32")); // sig_hash (32)
  chunks.push(hash32("effect:pure")); // effect_hash (32)
  chunks.push(Buffer.alloc(32)); // capture_layout_hash (32)
  pushU16(0); // handlers.len

  pushU32(ops.length);
  for (const ins of ops) {
    pushU8(ins.op);
    pushU8(0); // reserved
    pushU16(ins.dst);
    pushU16(ins.a);
    pushU16(ins.b);
    pushI32(ins.imm32);
    pushU32(0); // span start
    pushU32(0); // span end
  }

  const payload = Buffer.concat(chunks);
  const digest = createHash("sha256").update(payload).digest();
  const header = Buffer.alloc(48);
  header.write("TSFGR05B", 0, "ascii");
  header.writeUInt32LE(3, 8); // VERSION_V3
  header.writeUInt32LE(48 + payload.length, 12);
  digest.copy(header, 16);

  return new Uint8Array(Buffer.concat([header, payload]));
}

/**
 * Encodes a genuine, SHA-256-sealed `TSFGR05B` v3 binary bytecode module with a single exported
 * function `fn(a0: i32, a1: i32) -> i32` computing `(a0 * mulImm) + a1 + addImm`.
 * Matches `runtime/bytecode/encoder.zig` & `runtime/tsfg-bytecode.zig` wire format bit-for-bit.
 *
 * @param {object} [spec]
 * @param {string} [spec.fnName]
 * @param {number} [spec.mulImm]
 * @param {number} [spec.addImm]
 * @param {number} [spec.codeVersion]
 * @param {string} [spec.moduleLabel]
 */
export function encodeMinimalTbcV3Module(spec = {}) {
  const fnName = spec.fnName ?? "compute";
  const mulImm = (spec.mulImm ?? 1) | 0;
  const addImm = (spec.addImm ?? 0) | 0;
  const codeVersion = spec.codeVersion ?? 1;
  const moduleLabel = spec.moduleLabel ?? "web-fixture-mod";

  // 7 instructions:
  //   0: fuel (op=1, a=1 entry)
  //   1: const_i32 r2, mulImm
  //   2: mul_i32 r3, r0, r2
  //   3: add_i32 r4, r3, r1
  //   4: const_i32 r5, addImm
  //   5: add_i32 r6, r4, r5
  //   6: ret r6
  return sealTbcV3SingleFnModule({
    moduleLabel,
    codeVersion,
    fnName,
    paramCount: 2,
    regCount: 7,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 },
      { op: 2, dst: 2, a: 0, b: 0, imm32: mulImm },
      { op: 12, dst: 3, a: 0, b: 2, imm32: 0 },
      { op: 10, dst: 4, a: 3, b: 1, imm32: 0 },
      { op: 2, dst: 5, a: 0, b: 0, imm32: addImm },
      { op: 10, dst: 6, a: 4, b: 5, imm32: 0 },
      { op: 36, dst: 0, a: 6, b: 0, imm32: 0 },
    ],
  });
}

/**
 * Encodes a verified `TSFGR05B` v3 module computing `a0 / a1` (`div_i32`).
 * Passing `a1 === 0` deterministically traps with `r01-t-divide-zero` (trapCode = 3).
 *
 * @param {object} [spec]
 * @param {string} [spec.fnName]
 * @param {number} [spec.codeVersion]
 * @param {string} [spec.moduleLabel]
 */
export function encodeDivTbcV3Module(spec = {}) {
  return sealTbcV3SingleFnModule({
    moduleLabel: spec.moduleLabel ?? "web-div-trap-mod",
    codeVersion: spec.codeVersion ?? 1,
    fnName: spec.fnName ?? "div_i32_fn",
    paramCount: 2,
    regCount: 3,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 }, // fuel entry
      { op: 13, dst: 2, a: 0, b: 1, imm32: 0 }, // div_i32 r2, r0, r1
      { op: 36, dst: 0, a: 2, b: 0, imm32: 0 }, // ret r2
    ],
  });
}

/**
 * Encodes a verified `TSFGR05B` v3 module with a fuel-metered loop running `a0` iterations.
 * Calling with `a0` exceeding the configured call fuel budget traps with `r01-t-fuel` (trapCode = 1).
 *
 * @param {object} [spec]
 * @param {string} [spec.fnName]
 * @param {number} [spec.codeVersion]
 * @param {string} [spec.moduleLabel]
 */
export function encodeLoopTbcV3Module(spec = {}) {
  return sealTbcV3SingleFnModule({
    moduleLabel: spec.moduleLabel ?? "web-fuel-loop-mod",
    codeVersion: spec.codeVersion ?? 1,
    fnName: spec.fnName ?? "loop_count_fn",
    paramCount: 2,
    regCount: 5,
    ops: [
      { op: 1, dst: 0, a: 1, b: 0, imm32: 0 }, // 0: fuel entry
      { op: 2, dst: 2, a: 0, b: 0, imm32: 0 }, // 1: r2 = 0 (counter)
      { op: 2, dst: 3, a: 0, b: 0, imm32: 1 }, // 2: r3 = 1 (step)
      { op: 1, dst: 0, a: 2, b: 0, imm32: 0 }, // 3: fuel loop header
      { op: 22, dst: 4, a: 2, b: 0, imm32: 0 }, // 4: r4 = (r2 < r0)
      { op: 35, dst: 0, a: 4, b: 0, imm32: 7 }, // 5: cond_br r4 -> 7
      { op: 36, dst: 0, a: 2, b: 0, imm32: 0 }, // 6: ret r2
      { op: 10, dst: 2, a: 2, b: 3, imm32: 0 }, // 7: r2 = r2 + 1
      { op: 34, dst: 0, a: 0, b: 0, imm32: 3 }, // 8: br -> 3
    ],
  });
}

/**
 * Compiles a genuine `dylink.0` Wasm side-module (`wasm-ld --experimental-pic -shared`)
 * exporting `int32_t <exportName>(int32_t x) { return x * multiplier + offset; }`.
 * Uses `compiler/aot/link-wasm.mjs` when available, or locked Clang 22.1.6 + `wasm-ld`.
 *
 * @param {object} opts
 * @param {string} opts.workDir
 * @param {string} opts.exportName
 * @param {number} opts.multiplier
 * @param {number} opts.offset
 * @param {boolean} [opts.shared]
 * @param {ReturnType<typeof resolveLockedTools>} [opts.tools]
 */
export async function buildDylinkSidePatchWasm({
  workDir,
  exportName,
  multiplier,
  offset,
  shared = true,
  tools = resolveLockedTools(),
}) {
  await mkdir(workDir, { recursive: true });
  const cPath = path.join(workDir, `${exportName}.c`);
  const objPath = path.join(workDir, `${exportName}.o`);
  const wasmPath = path.join(workDir, `${exportName}.wasm`);

  const cSource = [
    "#include <stdint.h>",
    `__attribute__((visibility("default"))) int32_t ${exportName}(int32_t x) {`,
    `  return (int32_t)((uint32_t)x * (uint32_t)(${multiplier | 0}) + (uint32_t)(${offset | 0}));`,
    "}",
    "",
  ].join("\n");
  await writeFile(cPath, cSource, "utf8");

  const { compileIrOrCToWasmObj, linkWasmModule } = await import("../../compiler/aot/link-wasm.mjs");
  const threading = shared ? "shared" : "single";
  compileIrOrCToWasmObj(cPath, objPath, {
    clang: tools.clang,
    mode: "dylink",
    pic: true,
    profile: "release",
    threading,
  });
  linkWasmModule([objPath], wasmPath, {
    maxMemoryBytes: WASM_SHARED_MAX_MEMORY_BYTES,
    mode: "dylink",
    threading,
    wasmLd: tools.wasmLd,
  });

  const wasmBytes = new Uint8Array(await readFile(wasmPath));
  const inspected = inspectWasmBinaryStructure(wasmBytes);
  assert.equal(inspected.hasDylink0, true, `${exportName}.wasm must contain a dylink.0 custom section`);
  return { wasmPath, wasmBytes, inspected };
}

/**
 * Compiles a stateful `dylink.0` side module with initialized `.data`, large zero-initialized
 * `.bss`, and a self-referential function pointer relocated through `GOT.func` / `__wasm_apply_data_relocs`.
 *
 * On first call, the exported function verifies every word in `.bss` is 0 (returning `-999999`
 * if `.bss` was NOT zero-filled), dirties `.bss` with non-zero values so stale reused slabs
 * are detected on subsequent reloads, and returns `initDataVal + (x * 3 + 1)` while incrementing
 * `.data` state.
 *
 * @param {object} opts
 * @param {string} opts.workDir
 * @param {string} opts.exportName
 * @param {number} [opts.initDataVal]
 * @param {number} [opts.bssWords]
 * @param {boolean} [opts.shared]
 * @param {ReturnType<typeof resolveLockedTools>} [opts.tools]
 */
export async function buildDylinkStatefulSidePatchWasm({
  workDir,
  exportName,
  initDataVal = 100,
  bssWords = 16384,
  shared = true,
  tools = resolveLockedTools(),
}) {
  await mkdir(workDir, { recursive: true });
  const cPath = path.join(workDir, `${exportName}.c`);
  const objPath = path.join(workDir, `${exportName}.o`);
  const wasmPath = path.join(workDir, `${exportName}.wasm`);

  const cSource = [
    "#include <stdint.h>",
    `static int32_t g_data_val = ${initDataVal | 0};`,
    `static uint32_t g_bss_buf[${bssWords >>> 0}];`,
    "static uint32_t g_initialized = 0;",
    "static int32_t helper_scale(int32_t v) { return (int32_t)((uint32_t)v * 3u + 1u); }",
    "typedef int32_t (*helper_fn_t)(int32_t);",
    "static helper_fn_t g_fn_ptr = helper_scale;",
    `__attribute__((visibility("default"))) int32_t ${exportName}(int32_t x) {`,
    "  if (g_initialized == 0u) {",
    "    uint32_t bss_sum = 0u;",
    `    for (uint32_t i = 0u; i < ${bssWords >>> 0}u; i++) {`,
    "      bss_sum |= g_bss_buf[i];",
    "      g_bss_buf[i] = 0xa5a50000u ^ (i + 1u);",
    "    }",
    "    if (bss_sum != 0u) return -999999;",
    "    g_initialized = 1u;",
    "  }",
    "  int32_t out = g_data_val + g_fn_ptr(x);",
    "  g_data_val += 1;",
    "  return out;",
    "}",
    "",
  ].join("\n");
  await writeFile(cPath, cSource, "utf8");

  const { compileIrOrCToWasmObj, linkWasmModule } = await import("../../compiler/aot/link-wasm.mjs");
  const threading = shared ? "shared" : "single";
  compileIrOrCToWasmObj(cPath, objPath, {
    clang: tools.clang,
    mode: "dylink",
    pic: true,
    profile: "release",
    threading,
  });
  linkWasmModule([objPath], wasmPath, {
    maxMemoryBytes: WASM_SHARED_MAX_MEMORY_BYTES,
    mode: "dylink",
    threading,
    wasmLd: tools.wasmLd,
  });

  const wasmBytes = new Uint8Array(await readFile(wasmPath));
  const inspected = inspectWasmBinaryStructure(wasmBytes);
  assert.equal(inspected.hasDylink0, true, `${exportName}.wasm must contain a dylink.0 custom section`);
  return { wasmPath, wasmBytes, inspected };
}

/**
 * Browser-isolated environment descriptor (`COOP`/`COEP` active: `SharedArrayBuffer` + `Atomics`).
 */
export function createBrowserIsolatedEnv(extra = {}) {
  return {
    Atomics,
    SharedArrayBuffer,
    WebAssembly,
    crossOriginIsolated: true,
    crypto: globalThis.crypto,
    cspBlocksDynamicWasm: false,
    performance: globalThis.performance,
    ...extra,
  };
}

/**
 * Browser-unisolated environment descriptor (no `COOP`/`COEP`: `SharedArrayBuffer` absent).
 */
export function createBrowserUnisolatedEnv(extra = {}) {
  return {
    Atomics: undefined,
    SharedArrayBuffer: undefined,
    WebAssembly,
    crossOriginIsolated: false,
    crypto: globalThis.crypto,
    cspBlocksDynamicWasm: false,
    performance: globalThis.performance,
    ...extra,
  };
}

/**
 * Constructs a strict minigame container environment simulating WeChat (`WXWebAssembly`)
 * or Douyin (`TTWebAssembly`):
 * - Removes `SharedArrayBuffer`, `Atomics`, `Worker`, `window`, `document`, `process`, `Buffer`, `fetch`.
 * - Disables dynamic string/Wasm code generation (`eval`, `new Function`, `WebAssembly.Module`)
 *   at the V8 `vm.Context` level via `{ codeGeneration: { strings: false, wasm: false } }`.
 * - Poisons dynamic `WebAssembly.Module`, `WebAssembly.compile`, `WebAssembly.instantiate`,
 *   `WebAssembly.instantiateStreaming`, and `WebAssembly.compileStreaming` so ANY dynamic
 *   Wasm compilation attempt fails immediately.
 * - Exposes ONLY `<apiName>.instantiate(staticPkgPath, imports)` reading frozen package-relative
 *   `.wasm` / `.wasm.br` paths (verifying `.wasm.br` decompresses identically to `.wasm`).
 *
 * @param {object} opts
 * @param {string} opts.packageDir
 * @param {"WXWebAssembly" | "TTWebAssembly"} [opts.apiName]
 * @param {string} [opts.mountPrefix]
 * @param {boolean} [opts.stripTextCoders]
 */
export function createMinigameSandbox({
  packageDir,
  apiName = "WXWebAssembly",
  mountPrefix = "/subpkg/",
  stripTextCoders = false,
}) {
  const frozenRoot = path.resolve(packageDir);
  /** @type {Array<{ staticPath: string, resolvedPath: string, decompressedFromBr: boolean, wasmBytesLen: number, brBytesLen: number }>} */
  const instantiations = [];
  let dynamicCompileAttempts = 0;

  const forbidDynamicCompile = (methodName) => () => {
    dynamicCompileAttempts += 1;
    const err = new Error(
      `MinigameSecurityError: dynamic WebAssembly.${methodName} is forbidden in minigame containers`,
    );
    err.name = "MinigameSecurityError";
    throw err;
  };

  const forbiddenWebAssembly = Object.freeze({
    Module: new Proxy(function ForbiddenWasmModule() {}, {
      construct: forbidDynamicCompile("Module"),
      apply: forbidDynamicCompile("Module"),
    }),
    compile: forbidDynamicCompile("compile"),
    compileStreaming: forbidDynamicCompile("compileStreaming"),
    instantiate: forbidDynamicCompile("instantiate"),
    instantiateStreaming: forbidDynamicCompile("instantiateStreaming"),
    validate: forbidDynamicCompile("validate"),
  });

  const staticInstantiate = async (staticPkgPath, imports) => {
    if (typeof staticPkgPath !== "string") {
      throw new TypeError(
        `${apiName}.instantiate strictly requires a static package path string (bytes forbidden)`,
      );
    }
    const normalized = staticPkgPath.startsWith(mountPrefix)
      ? staticPkgPath.slice(mountPrefix.length)
      : staticPkgPath.replace(/^\/+/, "");
    if (!normalized || normalized.includes("..") || normalized.includes("\\")) {
      throw new Error(`Invalid minigame package path: ${staticPkgPath}`);
    }
    const resolved = path.resolve(frozenRoot, normalized);
    if (!resolved.startsWith(frozenRoot + path.sep)) {
      throw new Error(`Path escapes frozen minigame package root: ${staticPkgPath}`);
    }

    let wasmBytes;
    let brBytesLen = 0;
    let decompressedFromBr = false;
    if (resolved.endsWith(".wasm.br")) {
      const brBytes = new Uint8Array(await readFile(resolved));
      brBytesLen = brBytes.byteLength;
      wasmBytes = new Uint8Array(brotliDecompressSync(brBytes));
      decompressedFromBr = true;

      // Cross-verify companion `.wasm` byte equality when present in package.
      const companionWasmPath = resolved.slice(0, -3);
      if (existsSync(companionWasmPath)) {
        const companionBytes = new Uint8Array(await readFile(companionWasmPath));
        assert.equal(
          Buffer.from(wasmBytes).equals(Buffer.from(companionBytes)),
          true,
          `Decompressed ${staticPkgPath} must match companion .wasm byte-for-byte`,
        );
      }
    } else if (resolved.endsWith(".wasm")) {
      wasmBytes = new Uint8Array(await readFile(resolved));
    } else {
      throw new Error(`Unsupported minigame Wasm asset extension: ${staticPkgPath}`);
    }

    // Internal native container instantiation (unavailable to JS guest code).
    const compiled = await WebAssembly.instantiate(wasmBytes, imports);
    instantiations.push({
      staticPath: staticPkgPath,
      resolvedPath: resolved,
      decompressedFromBr,
      wasmBytesLen: wasmBytes.byteLength,
      brBytesLen,
    });
    return compiled;
  };

  let perfMicros = 1000;
  const runtimeApi = Object.freeze({
    getPerformance: () => ({
      now: () => {
        perfMicros += 500;
        return perfMicros;
      },
    }),
  });

  // Strictly scrubbed global/env object with null prototype (no DOM, no Node, no SAB, no dynamic Wasm).
  const env = Object.create(null);
  env[apiName] = Object.freeze({ instantiate: staticInstantiate });
  env[apiName === "WXWebAssembly" ? "wx" : "tt"] = runtimeApi;
  env.WebAssembly = forbiddenWebAssembly;
  env.SharedArrayBuffer = undefined;
  env.Atomics = undefined;
  env.Worker = undefined;
  env.window = undefined;
  env.document = undefined;
  env.process = undefined;
  env.Buffer = undefined;
  env.fetch = undefined;
  env.crossOriginIsolated = false;
  if (stripTextCoders) {
    env.TextEncoder = undefined;
    env.TextDecoder = undefined;
  }

  // Real V8 `vm.Context` proving guest code inside the minigame sandbox cannot touch forbidden globals,
  // `eval`/`new Function`, or V8's built-in SharedArrayBuffer / Atomics / dynamic WebAssembly intrinsics.
  const vmContext = vm.createContext(
    {
      [apiName]: env[apiName],
      [apiName === "WXWebAssembly" ? "wx" : "tt"]: runtimeApi,
      WebAssembly: forbiddenWebAssembly,
      SharedArrayBuffer: undefined,
      Atomics: undefined,
      Worker: undefined,
      window: undefined,
      document: undefined,
      process: undefined,
      Buffer: undefined,
      fetch: undefined,
      console,
      TextDecoder: stripTextCoders ? undefined : TextDecoder,
      TextEncoder: stripTextCoders ? undefined : TextEncoder,
    },
    {
      codeGeneration: {
        strings: false,
        wasm: false,
      },
    },
  );

  return {
    apiName,
    env,
    instantiations,
    vmContext,
    get dynamicCompileAttempts() {
      return dynamicCompileAttempts;
    },
  };
}

/**
 * Transforms a standalone zero-import ES module (such as `runtime/web/minigame-loader.mjs`)
 * into a strict-mode IIFE returning its named exports so it can be executed directly inside
 * a scrubbed `vm.Context` via `vm.Script` without leaking outer Node globals.
 *
 * @param {string} sourceText
 */
function wrapStandaloneEsmForVmScript(sourceText) {
  const strippedComments = sourceText
    .replace(/\/\*[\s\S]*?\*\//g, "")
    .replace(/\/\/[^\n]*/g, "");
  assert.doesNotMatch(
    strippedComments,
    /(?:^|\n)\s*import\s+(?:[\w*{]|["'])/,
    "minigame-loader.mjs must be standalone with zero ES imports",
  );

  /** @type {Array<[string, string]>} */
  const exportsList = [];
  let out = "";
  let i = 0;
  const n = sourceText.length;

  const skipWs = () => {
    while (i < n && /\s/.test(sourceText[i])) i += 1;
  };
  const readIdent = () => {
    const m = /^[A-Za-z_$][\w$]*/.exec(sourceText.slice(i));
    if (!m) return null;
    i += m[0].length;
    return m[0];
  };

  while (i < n) {
    const atLineStart = i === 0 || sourceText[i - 1] === "\n";
    if (atLineStart && sourceText.startsWith("export", i) && /[\s{]/.test(sourceText[i + 6] ?? "")) {
      const startPos = i;
      i += 6;
      skipWs();

      if (sourceText[i] === "{") {
        const close = sourceText.indexOf("}", i);
        assert.notEqual(close, -1, "Unterminated export { ... } clause");
        const body = sourceText.slice(i + 1, close);
        for (const part of body.split(",")) {
          const trimmed = part.trim();
          if (!trimmed) continue;
          const m = /^([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?$/.exec(trimmed);
          assert.ok(m, `Unsupported export specifier: ${trimmed}`);
          exportsList.push([m[2] ?? m[1], m[1]]);
        }
        i = close + 1;
        skipWs();
        if (sourceText[i] === ";") i += 1;
        continue;
      }

      const declMatch = /^(async\s+function|function|class)\s+([A-Za-z_$][\w$]*)/.exec(sourceText.slice(i));
      if (declMatch) {
        exportsList.push([declMatch[2], declMatch[2]]);
        out += sourceText.slice(i, i + declMatch[0].length);
        i += declMatch[0].length;
        continue;
      }

      const varMatch = /^(const|let|var)\s+/.exec(sourceText.slice(i));
      if (varMatch) {
        out += varMatch[0];
        i += varMatch[0].length;
        // Scan declarator list up to top-level `;` collecting all bound identifiers.
        let depth = 0;
        let expectBinding = true;
        const stmtStart = i;
        while (i < n) {
          const ch = sourceText[i];
          const next = sourceText[i + 1];
          if (ch === "/" && next === "/") {
            while (i < n && sourceText[i] !== "\n") i += 1;
            continue;
          }
          if (ch === "/" && next === "*") {
            i += 2;
            while (i < n && !(sourceText[i] === "*" && sourceText[i + 1] === "/")) i += 1;
            i += 2;
            continue;
          }
          if (ch === "'" || ch === '"' || ch === "`") {
            const quote = ch;
            i += 1;
            while (i < n && sourceText[i] !== quote) {
              if (sourceText[i] === "\\") i += 2;
              else i += 1;
            }
            i += 1;
            continue;
          }
          if (ch === "(" || ch === "[" || ch === "{") {
            depth += 1;
            i += 1;
            continue;
          }
          if (ch === ")" || ch === "]" || ch === "}") {
            depth -= 1;
            i += 1;
            continue;
          }
          if (depth === 0) {
            if (expectBinding) {
              skipWs();
              const ident = readIdent();
              if (ident) {
                exportsList.push([ident, ident]);
                expectBinding = false;
                continue;
              }
            }
            if (ch === ",") {
              expectBinding = true;
              i += 1;
              continue;
            }
            if (ch === ";") {
              i += 1;
              break;
            }
          }
          i += 1;
        }
        out += sourceText.slice(stmtStart, i);
        continue;
      }

      // Fallback if not a recognized top-level export line.
      out += sourceText.slice(startPos, i);
      continue;
    }

    out += sourceText[i];
    i += 1;
  }

  const returnObj = exportsList.map(([expName, localName]) => `${expName}: ${localName}`).join(", ");
  return `"use strict";\n(function() {\n${out}\nreturn { ${returnObj} };\n})();\n`;
}

/**
 * Loads and executes `runtime/web/minigame-loader.mjs` ACTUALLY INSIDE `sandbox.vmContext`
 * via `vm.Script`, ensuring any accidental access to ambient Node/browser globals fails immediately.
 *
 * @param {ReturnType<typeof createMinigameSandbox>} sandbox
 * @param {{ loaderPath?: string }} [opts]
 */
export async function loadMinigameLoaderInSandbox(sandbox, opts = {}) {
  const loaderPath = opts.loaderPath ?? path.join(REPO_ROOT, "runtime", "web", "minigame-loader.mjs");
  const sourceText = await readFile(loaderPath, "utf8");
  const wrapped = wrapStandaloneEsmForVmScript(sourceText);
  const script = new vm.Script(wrapped, { filename: path.basename(loaderPath) });
  return script.runInContext(sandbox.vmContext);
}

/**
 * Static audit enforcing that `runtime/web/minigame-loader.mjs` remains small and contains
 * zero references to forbidden browser/Node/SAB/dynamic-Wasm/dynamic-code APIs.
 * @param {string} sourceText
 */
export function assertMinigameLoaderSourceClean(sourceText) {
  const strippedComments = sourceText
    .replace(/\/\*[\s\S]*?\*\//g, "")
    .replace(/\/\/[^\n]*/g, "");
  const forbiddenPatterns = [
    [/\bSharedArrayBuffer\b/, "SharedArrayBuffer"],
    [/\bAtomics\b/, "Atomics"],
    [/\bWorker\b/, "Worker"],
    [/\bwindow\b/, "window"],
    [/\bdocument\b/, "document"],
    [/\bprocess\b/, "process"],
    [/\bBuffer\b/, "Buffer"],
    [/\bfetch\b/, "fetch"],
    [/\beval\b/, "eval"],
    [/\bFunction\b/, "Function"],
    [/\bnode:/, "node:* built-in import"],
    [/\bWebAssembly\s*\.\s*(?:Module|instantiate|compile|instantiateStreaming|compileStreaming)\b/, "dynamic WebAssembly compile/instantiate"],
  ];
  for (const [pattern, label] of forbiddenPatterns) {
    assert.doesNotMatch(
      strippedComments,
      pattern,
      `minigame-loader.mjs must not reference forbidden API: ${label}`,
    );
  }
}

/**
 * Helper to create and track a temporary directory cleaned up safely after a test.
 * @param {string} prefix
 */
export async function withTempWorkDir(prefix, fn) {
  const dir = await mkdtemp(path.join(tmpdir(), prefix));
  try {
    return await fn(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}
