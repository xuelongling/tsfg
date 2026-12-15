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

export const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
export const DEFAULT_TOOLS_DIR = path.join(homedir(), ".cache", "tsfg-tools");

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
  const tools = {
    root,
    node: path.join(root, "node", "bin", "node"),
    zig: path.join(root, "zig", "zig"),
    zigLibDir: path.join(root, "zig", "lib"),
    clang: path.join(root, "llvm", "bin", "clang"),
    wasmLd: path.join(root, "llvm", "bin", "wasm-ld"),
    objcopy: path.join(root, "llvm", "bin", "llvm-objcopy"),
    readobj: path.join(root, "llvm", "bin", "llvm-readobj"),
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

/**
 * Builds a synthetic locked runtime descriptor pointing `eng/build-web.mjs` at the verified
 * local toolchain cache (`TSFG_TOOLS_DIR` or `~/.cache/tsfg-tools`, no Debian sysroot / busybox needed).
 */
export async function createLocalWebRuntimeDescriptor(tools = resolveLockedTools()) {
  const lock = JSON.parse(await readFile(path.join(REPO_ROOT, "eng", "toolchains.lock.json"), "utf8"));
  const hostPlatform = process.platform === "win32" ? "windows-x86_64-msvc" : "linux-x86_64-gnu";
  const selectedIds = ["llvm", "node", "zig"];
  const selections = selectedIds.map((id) => {
    const tool = lock.tools[id];
    const artifact = tool.artifacts.find((a) => a.platform === hostPlatform);
    if (!artifact) {
      throw new Error(`Missing ${id} artifact for ${hostPlatform} in eng/toolchains.lock.json`);
    }
    return { id, tool, artifact };
  });

  // Compute deterministic closure digest using eng/build-toolchain.mjs semantics.
  const { toolchainClosureDigest } = await import("../../eng/build-toolchain.mjs");
  const lockDigest = toolchainClosureDigest(lock, selections, hostPlatform);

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
  hash.update(`v1:${profile}:${toolsRoot}\0`);
  const dirs = [
    path.join(REPO_ROOT, "runtime"),
  ];
  /** @type {string[]} */
  const files = [];
  while (dirs.length > 0) {
    const dir = dirs.pop();
    const entries = await readdir(dir, { withFileTypes: true });
    for (const ent of entries) {
      if (ent.name === ".zig-cache" || ent.name === "zig-out") continue;
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) dirs.push(full);
      else if (ent.isFile() && ent.name.endsWith(".zig")) {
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
 * across `node --test` subprocesses so Zig compiles once per `.zig` source revision).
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
        for (const loaderName of [
          "browser-loader.mjs",
          "engine-worker.mjs",
          "host-imports.mjs",
          "job-worker.mjs",
          "minigame-loader.mjs",
        ]) {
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

    const zigOptimize = profile === "debug" ? "Debug" : "ReleaseSafe";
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
        "--no-entry",
        "--export-dynamic",
        "--export-table",
        "--growable-table",
        `--initial-memory=${WASM_INITIAL_MEMORY_BYTES}`,
        ...(variant === "shared"
          ? [
              "--import-memory",
              "--export-memory",
              "--shared-memory",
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
      for (const loaderName of [
        "browser-loader.mjs",
        "engine-worker.mjs",
        "host-imports.mjs",
        "job-worker.mjs",
        "minigame-loader.mjs",
      ]) {
        const src = path.join(REPO_ROOT, "runtime", "web", loaderName);
        if (existsSync(src)) {
          await cp(src, path.join(pkgDir, "loaders", loaderName));
        }
      }
      out[`${pkgKind}PackageDir`] = pkgDir;
    }

    await writeFile(readyMarker, `${JSON.stringify({ profile, sourceTag })}\n`, "utf8");
    return out;
  })();

  runtimeBuildCache.set(cacheKey, promise);
  return promise;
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
  const codeVersion = BigInt(spec.codeVersion ?? 1);
  const moduleLabel = spec.moduleLabel ?? "web-fixture-mod";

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
  pushU64(codeVersion); // code_version (8)
  pushU16(0); // global_count
  pushU16(0); // required_capabilities.len
  pushU16(0); // const_pool_f64.len
  pushU16(0); // const_pool_str.len (v2+)
  pushU16(0); // type_table.len (v3+)
  pushU16(1); // functions.len = 1

  // Function 0: (r0 = a0, r1 = a1, r2 = mulImm, r3 = prod, r4 = sum, r5 = addImm, r6 = out)
  const nameBytes = Buffer.from(fnName, "utf8");
  chunks.push(hash32(`tsfg.fn:${moduleLabel}:${fnName}`)); // function_id (32)
  pushU16(2); // param_count
  pushU16(7); // reg_count
  pushU64(0n); // ref_reg_mask (pure scalar)
  pushU8(1); // is_exported = true (v3+)
  pushU16(nameBytes.length); // name.len
  chunks.push(nameBytes);
  chunks.push(hash32("sig:(i32,i32)->i32")); // sig_hash (32)
  chunks.push(hash32("effect:pure")); // effect_hash (32)
  chunks.push(Buffer.alloc(32)); // capture_layout_hash (32)
  pushU16(0); // handlers.len

  // 7 instructions (20 bytes each):
  //   0: fuel (op=1, a=1 entry)
  //   1: const_i32 r2, mulImm
  //   2: mul_i32 r3, r0, r2
  //   3: add_i32 r4, r3, r1
  //   4: const_i32 r5, addImm
  //   5: add_i32 r6, r4, r5
  //   6: ret r6
  const ops = [
    { op: 1, dst: 0, a: 1, b: 0, imm32: 0 },
    { op: 2, dst: 2, a: 0, b: 0, imm32: mulImm },
    { op: 12, dst: 3, a: 0, b: 2, imm32: 0 },
    { op: 10, dst: 4, a: 3, b: 1, imm32: 0 },
    { op: 2, dst: 5, a: 0, b: 0, imm32: addImm },
    { op: 10, dst: 6, a: 4, b: 5, imm32: 0 },
    { op: 36, dst: 0, a: 6, b: 0, imm32: 0 },
  ];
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
 */
export function createMinigameSandbox({
  packageDir,
  apiName = "WXWebAssembly",
  mountPrefix = "/subpkg/",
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

  // Real V8 `vm.Context` proving guest code inside the minigame sandbox cannot touch forbidden globals
  // or V8's built-in SharedArrayBuffer / Atomics / dynamic WebAssembly intrinsics.
  const vmContext = vm.createContext({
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
    console,
    TextDecoder,
    TextEncoder,
    Uint8Array,
    Int32Array,
    DataView,
    ArrayBuffer,
    BigInt,
    Error,
    TypeError,
    Object,
    Promise,
  });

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
 * Static audit enforcing that `runtime/web/minigame-loader.mjs` remains small and contains
 * zero references to forbidden browser/Node/SAB/dynamic-Wasm APIs.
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
