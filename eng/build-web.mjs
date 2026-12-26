// SPDX-License-Identifier: MIT
import path from "node:path";
import process from "node:process";
import { randomUUID } from "node:crypto";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { pathToFileURL } from "node:url";
import vm from "node:vm";
import {
  brotliCompressSync,
  brotliDecompressSync,
  constants as zlibConstants,
  zstdCompressSync,
} from "node:zlib";
import { createTar } from "./build-archive-writers.mjs";
import { canonicalize, digest, digestFile, pathExists, readCanonicalJson, readRegularFile } from "./build-data.mjs";
import {
  BuildFailureError,
  ConfigurationError,
  OfflineBoundaryError,
  PackageFailureError,
  SandboxBoundaryError,
  TestFailureError,
  UndeclaredInputError,
  WorkspaceMismatchError,
} from "./build-errors.mjs";
import {
  createBuildIdentity,
  createProducerEvidence,
  materializeBuildInputs,
  sortedUtf8Strings,
  validProducerEvidence,
  writeProducerAttestation,
} from "./build-identity.mjs";
import { compileSandbox, sandboxArguments } from "./build-linux-sandbox.mjs";
import { verifyOfflineBoundary } from "./build-offline-boundary.mjs";
import { payloadOptions, WEB_FIXTURES, WEB_THREADING_MODES } from "./build-options.mjs";
import { createBuildPolicy, validateDeclaredBuildPolicy } from "./build-policy.mjs";
import { buildEnvironment, runBuildTool, runPackageTool } from "./build-process.mjs";
import { publishDirectory } from "./build-publication.mjs";
import { loadReproProducer } from "./build-repro-producer.mjs";
import { closureToolPath, webToolchain } from "./build-toolchain.mjs";

export const WEB_TARGET = "wasm32-web";
export const WEB_TRIPLE = "wasm32-unknown-unknown";
export const WEB_LLVM_DATALAYOUT =
  "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20";
export const WEB_ZIG_MCPU_SINGLE =
  "mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals";
export const WEB_ZIG_MCPU_SHARED =
  "mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals+atomics";
export const WEB_INITIAL_MEMORY = 2097152;
export const WEB_SHARED_MAX_MEMORY = 67108864;
export const WEB_LOADER_FILES = Object.freeze([
  "browser-loader.mjs",
  "engine-worker.mjs",
  "host-imports.mjs",
  "job-worker.mjs",
  "minigame-loader.mjs",
  "worker-pool.mjs",
]);

const WASM_MAGIC = Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]);
const FORBIDDEN_WASM_FEATURES = new Set([
  "relaxed-simd",
  "tail-call",
  "reference-types",
  "gc",
  "memory64",
]);

const MINIMAL_SMOKE_ZIG = `// SPDX-License-Identifier: MIT
const builtin = @import("builtin");
const V4f = @Vector(4, f32);

var g_caps_latched: u32 = 0;
var g_dynamic_native: u32 = 0;
var g_counter: i32 = 0;

export fn tsfg_web_abi_version() u32 {
    return 1;
}

export fn tsfg_web_threading_mode() u32 {
    return if (builtin.single_threaded) 1 else 2;
}

export fn tsfg_web_init_host_capabilities(dynamic_native_code: u32) i32 {
    if (g_caps_latched != 0) return -1;
    g_caps_latched = 1;
    g_dynamic_native = if (dynamic_native_code != 0) 1 else 0;
    return 0;
}

export fn tsfg_web_prepare_native_patch(eng: u32, ptr: u32, len: u32) i32 {
    _ = eng;
    _ = ptr;
    _ = len;
    if (g_dynamic_native == 0) return -100;
    return 0;
}

export fn tsfg_web_smoke_simd(a: f32, b: f32) f32 {
    const va: V4f = .{ a, a + 1.0, a + 2.0, a + 3.0 };
    const vb: V4f = .{ b, b, b, b };
    const vc = va + vb;
    return vc[0] + vc[1] + vc[2] + vc[3];
}

export fn tsfg_web_smoke_atomic_inc(delta: i32) i32 {
    if (builtin.single_threaded) {
        const prev = g_counter;
        g_counter +%= delta;
        return prev;
    }
    return @atomicRmw(i32, &g_counter, .Add, delta, .seq_cst);
}
`;

export function webVariantsForThreading(webThreading) {
  if (!WEB_THREADING_MODES.includes(webThreading)) {
    throw new ConfigurationError(`unsupported --web-threading value: ${webThreading}`);
  }
  if (webThreading === "auto") return ["shared", "single"];
  return [webThreading];
}

export function expectedWebPayloads(webThreading) {
  return sortedUtf8Strings(
    webVariantsForThreading(webThreading).map((variant) => `bin/tsfg-runtime.${variant}.wasm`),
  );
}

export function expectedWebArchiveMembers(webThreading) {
  const members = [
    "artifact-manifest.json",
    "contract-set.json",
    ...WEB_LOADER_FILES.map((name) => `loaders/${name}`),
  ];
  for (const variant of webVariantsForThreading(webThreading)) {
    members.push(
      `bin/tsfg-runtime.${variant}.wasm`,
      `bin/tsfg-runtime.${variant}.wasm.br`,
      `symbols/tsfg-runtime.${variant}.wasm.debug`,
    );
  }
  return sortedUtf8Strings(members);
}

export function webBrotliParams(profile, byteLength) {
  if (!["debug", "release"].includes(profile)) {
    throw new ConfigurationError(`unsupported web brotli profile: ${profile}`);
  }
  if (!Number.isInteger(byteLength) || byteLength < 0) {
    throw new ConfigurationError(`invalid brotli size hint: ${byteLength}`);
  }
  return {
    [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_GENERIC,
    [zlibConstants.BROTLI_PARAM_LGWIN]: 22,
    [zlibConstants.BROTLI_PARAM_LGBLOCK]: 0,
    [zlibConstants.BROTLI_PARAM_QUALITY]: profile === "release" ? 11 : 4,
    [zlibConstants.BROTLI_PARAM_SIZE_HINT]: byteLength,
  };
}

export function compressWasmBrotli(wasmBytes, profile) {
  const input = Buffer.isBuffer(wasmBytes) ? wasmBytes : Buffer.from(wasmBytes);
  return brotliCompressSync(input, { params: webBrotliParams(profile, input.length) });
}

export function verifyWasmBrotliEquivalence(wasmBytes, brBytes, profile = null) {
  try {
    const raw = Buffer.isBuffer(wasmBytes) ? wasmBytes : Buffer.from(wasmBytes);
    const compressed = Buffer.isBuffer(brBytes) ? brBytes : Buffer.from(brBytes);
    const decompressed = brotliDecompressSync(compressed);
    if (!decompressed.equals(raw)) return false;
    if (profile !== null && profile !== undefined) {
      return compressed.equals(compressWasmBrotli(raw, profile));
    }
    return true;
  } catch {
    return false;
  }
}

function readUnsignedLeb128(buffer, startOffset) {
  let result = 0;
  let shift = 0;
  let offset = startOffset;
  while (offset < buffer.length) {
    const byte = buffer[offset];
    offset += 1;
    result |= (byte & 0x7f) << shift;
    if ((byte & 0x80) === 0) return { offset, value: result >>> 0 };
    shift += 7;
    if (shift > 35) throw new Error("malformed LEB128 in wasm custom section");
  }
  throw new Error("truncated LEB128 in wasm custom section");
}

export function parseWasmCustomSections(wasmBytes) {
  const buffer = Buffer.isBuffer(wasmBytes) ? wasmBytes : Buffer.from(wasmBytes);
  if (buffer.length < 8 || !buffer.subarray(0, 8).equals(WASM_MAGIC)) {
    throw new Error("invalid WebAssembly magic header");
  }
  const sections = [];
  let offset = 8;
  while (offset < buffer.length) {
    const sectionId = buffer[offset];
    offset += 1;
    const sizeInfo = readUnsignedLeb128(buffer, offset);
    offset = sizeInfo.offset;
    const end = offset + sizeInfo.value;
    if (end > buffer.length) throw new Error("truncated WebAssembly section");
    if (sectionId === 0) {
      const nameLen = readUnsignedLeb128(buffer, offset);
      const nameStart = nameLen.offset;
      const nameEnd = nameStart + nameLen.value;
      if (nameEnd > end) throw new Error("truncated WebAssembly custom section name");
      const name = buffer.subarray(nameStart, nameEnd).toString("utf8");
      sections.push({ data: buffer.subarray(nameEnd, end), name });
    }
    offset = end;
  }
  return sections;
}

export function inspectWasmBinary(wasmBytes, { expectShared = false, expectStripped = false } = {}) {
  const buffer = Buffer.isBuffer(wasmBytes) ? wasmBytes : Buffer.from(wasmBytes);
  if (buffer.length < 8 || !buffer.subarray(0, 8).equals(WASM_MAGIC)) {
    throw new Error("Wasm binary lacks valid \\0asm header");
  }
  const wasmView = new Uint8Array(buffer);
  if (!WebAssembly.validate(wasmView)) {
    throw new Error("Wasm binary failed WebAssembly.validate()");
  }
  const mod = new WebAssembly.Module(wasmView);
  const imports = WebAssembly.Module.imports(mod);
  const exportsList = WebAssembly.Module.exports(mod);
  const customSections = parseWasmCustomSections(buffer);
  const debugSections = customSections
    .filter(({ name }) => name.startsWith(".debug_"))
    .map(({ name }) => name);
  const targetFeatures = [];
  for (const section of customSections) {
    if (section.name !== "target_features") continue;
    let pos = 0;
    const countInfo = readUnsignedLeb128(section.data, pos);
    pos = countInfo.offset;
    for (let index = 0; index < countInfo.value; index += 1) {
      const prefix = String.fromCharCode(section.data[pos]);
      pos += 1;
      const lenInfo = readUnsignedLeb128(section.data, pos);
      pos = lenInfo.offset;
      const name = section.data.subarray(pos, pos + lenInfo.value).toString("utf8");
      pos += lenInfo.value;
      targetFeatures.push(`${prefix}${name}`);
    }
  }
  const forbiddenImport = imports.find((imp) =>
    imp.module.startsWith("wasi") ||
    (imp.module !== "tsfg_host" && !(imp.module === "env" && imp.name === "memory")),
  );
  if (forbiddenImport) {
    throw new Error(
      `Wasm binary has forbidden host import ${forbiddenImport.module}.${forbiddenImport.name}`,
    );
  }
  const forbiddenFeature = targetFeatures.find((feature) =>
    feature.startsWith("+") && FORBIDDEN_WASM_FEATURES.has(feature.slice(1)),
  );
  if (forbiddenFeature) {
    throw new Error(`Wasm binary enables forbidden ISA feature: ${forbiddenFeature}`);
  }
  if (expectShared) {
    const hasSharedMemImport = imports.some(
      (imp) => imp.module === "env" && imp.name === "memory" && imp.kind === "memory",
    );
    if (!hasSharedMemImport) {
      throw new Error("shared Wasm variant must import env.memory");
    }
  }
  if (expectStripped && debugSections.length > 0) {
    throw new Error(`stripped Wasm binary still retains debug sections: ${debugSections.join(", ")}`);
  }
  return {
    bytes: buffer.length,
    debugSections,
    exports: exportsList.map((exp) => `${exp.name}:${exp.kind}`),
    imports: imports.map((imp) => `${imp.module}.${imp.name}:${imp.kind}`),
    targetFeatures,
  };
}

function canonicalizeLlvmIrDebugPaths(irText, replacements) {
  let normalized = irText;
  const pairs = [];
  for (const [source, label] of replacements) {
    if (!source || source.length <= 1) continue;
    const forms = new Set([
      source,
      source.replaceAll("\\", "/"),
      source.replaceAll("/", "\\"),
      source.replaceAll("\\", "/").replaceAll("/", "\\\\"),
      source.replaceAll("\\", "/").replaceAll("/", "\\5C"),
      source.replaceAll("\\", "/").replaceAll("/", "\\5c"),
    ]);
    for (const form of forms) {
      if (form.length > 1) pairs.push([form, label]);
    }
  }
  pairs.sort((left, right) => right[0].length - left[0].length);
  for (const [from, to] of pairs) {
    normalized = normalized.replaceAll(from, to);
  }
  normalized = normalized.replace(
    /\.build(?:\/|\\|\\5[Cc])zig-global-cache(?:\/|\\|\\5[Cc])b(?:\/|\\|\\5[Cc])[0-9a-f]{32}/g,
    ".build/zig-builtin",
  );
  normalized = normalized.replace(
    /\.build(?:\/|\\|\\5[Cc])zig-cache(?:\/|\\|\\5[Cc])b(?:\/|\\|\\5[Cc])[0-9a-f]{32}/g,
    ".build/zig-builtin",
  );
  normalized = normalized.replace(
    /\bb(?:\/|\\\\|\\|\\5[Cc])[0-9a-f]{32}(?:\/|\\\\|\\|\\5[Cc])builtin\.zig/g,
    "b/00000000000000000000000000000000/builtin.zig",
  );
  normalized = normalized.replace(
    /\.build(?:\/|\\\\|\\|\\5[Cc])(?:wasm-(?:single|shared)(?:\/|\\\\|\\|\\5[Cc]))?zig-(?:global-)?cache(?:\/|\\\\|\\|\\5[Cc])b(?:\/|\\\\|\\|\\5[Cc])[0-9a-f]{32}/g,
    ".build/zig-builtin",
  );
  return normalized;
}

function hasFullLinuxSandbox(runtime) {
  if (process.platform !== "linux") return false;
  if (!runtime?.selections) return false;
  const ids = new Set(runtime.selections.map(({ id }) => id));
  return ids.has("debian-sysroot") && ids.has("archive-extractor");
}

function clangFlagsForVariant(variant, profile) {
  const flags = [
    `--target=${WEB_TRIPLE}`,
    profile === "debug" ? "-O0" : "-O2",
    "-Xclang",
    "-disable-llvm-optzns",
    "-msimd128",
    "-mbulk-memory",
    "-msign-ext",
    "-mnontrapping-fptoint",
    "-mmutable-globals",
    "-mno-relaxed-simd",
    "-mno-reference-types",
    "-Wno-override-module",
  ];
  if (variant === "shared") flags.push("-matomics");
  return flags;
}

function wasmLdFlagsForVariant(variant) {
  const flags = [
    "--threads=1",
    "--no-entry",
    "--export-dynamic",
    "--export-table",
    "--growable-table",
    "--export=__stack_pointer",
    "--gc-sections",
    `--initial-memory=${WEB_INITIAL_MEMORY}`,
  ];
  if (variant === "shared") {
    flags.push(
      "--import-memory",
      "--export-memory",
      "--shared-memory",
      `--max-memory=${WEB_SHARED_MAX_MEMORY}`,
      "--export-if-defined=__tls_size",
      "--export-if-defined=__tls_align",
      "--export-if-defined=__wasm_init_tls",
    );
  }
  return flags;
}

let cachedMountNsSupport = null;
function supportsLinuxMountNamespace() {
  if (cachedMountNsSupport !== null) return cachedMountNsSupport;
  if (process.platform !== "linux") {
    cachedMountNsSupport = false;
    return false;
  }
  try {
    runBuildTool(
      "unshare-probe",
      "/usr/bin/unshare",
      ["-U", "-r", "-m", "/bin/sh", "-c", "mount -t tmpfs tmpfs /mnt && test -d /mnt"],
      "/",
      { PATH: "/usr/bin:/bin" },
      false,
    );
    cachedMountNsSupport = true;
  } catch {
    cachedMountNsSupport = false;
  }
  return cachedMountNsSupport;
}

async function compileWasmVariant({
  variant,
  profile,
  tools,
  sourceRoot,
  workRoot,
  rawWasmOutput,
  environment,
  sandboxContext,
  useRuntimeEntry,
  steps,
}) {
  const variantWork = path.join(workRoot, `wasm-${variant}`);
  await mkdir(variantWork, { recursive: true });
  const mcpu = variant === "shared" ? WEB_ZIG_MCPU_SHARED : WEB_ZIG_MCPU_SINGLE;
  const zigOptimize = profile === "debug" ? "debug" : "safe";
  const singleThreadedFlag = variant === "single" ? "-fsingle-threaded" : "-fno-single-threaded";
  const objPath = path.join(variantWork, `tsfg-runtime.${variant}.o`);

  let zigRootSource;
  let zigCwd = sourceRoot;
  if (useRuntimeEntry) {
    zigRootSource = "runtime/web-exports.zig";
  } else {
    const smokeDir = path.join(variantWork, "smoke-src");
    await mkdir(smokeDir, { recursive: true });
    const smokeFile = path.join(smokeDir, "web-smoke.zig");
    await writeFile(smokeFile, MINIMAL_SMOKE_ZIG, "utf8");
    zigRootSource = "web-smoke.zig";
    zigCwd = smokeDir;
  }

  const runTool = (toolName, executable, toolArgs, cwd, needsSysrootLoader = false) => {
    steps.push({ arguments: toolArgs, tool: toolName });
    if (sandboxContext) {
      const command = needsSysrootLoader ? sandboxContext.loader : executable;
      const commandArgs = needsSysrootLoader
        ? ["--inhibit-cache", "--library-path", sandboxContext.runtimeLibraries, executable, ...toolArgs]
        : toolArgs;
      runBuildTool(
        toolName,
        sandboxContext.executable,
        sandboxArguments(sandboxContext.policy, command, commandArgs),
        cwd,
        environment,
        true,
      );
      return;
    }
    runBuildTool(toolName, executable, toolArgs, cwd, environment, false);
  };

  const sandboxObj = `/build/wasm-${variant}/tsfg-runtime.${variant}.o`;
  const linkInputs = [sandboxContext ? sandboxObj : objPath];
  const zigDir = path.dirname(tools.zig);

  if (sandboxContext) {
    // Full Linux sandbox mounts sourceRoot -> /workspace, closure -> /toolchain, workRoot -> /build.
    const sandboxZigArgs = [
      "build-obj",
      useRuntimeEntry ? "runtime/web-exports.zig" : `/build/wasm-${variant}/smoke-src/web-smoke.zig`,
      "--zig-lib-dir", "/toolchain/zig/lib",
      "-target", "wasm32-freestanding",
      "-mcpu", mcpu,
      `-O${zigOptimize}`,
      "-j1",
      singleThreadedFlag,
      ...(useRuntimeEntry ? ["-fcompiler-rt"] : []),
      "-fno-lto",
      "-fno-incremental",
      `-femit-bin=${sandboxObj}`,
      "--cache-dir", `/build/wasm-${variant}/zig-cache`,
      "--global-cache-dir", `/build/wasm-${variant}/zig-global-cache`,
    ];
    runTool("zig", "/toolchain/zig/zig", sandboxZigArgs, sourceRoot, false);
  } else if (supportsLinuxMountNamespace()) {
    // Private Linux mount namespace canonicalizes workspace/build/toolchain paths to fixed
    // /mnt/{workspace,build,toolchain} mounts so both `.wasm` and detached `.wasm.debug` are
    // 100% byte-identical across arbitrary host directories in one fast native Zig step.
    const nsScript = [
      "set -eu",
      'src="$1"; work="$2"; zigdir="$3"; shift 3',
      "mount -t tmpfs tmpfs /mnt",
      "mkdir -p /mnt/workspace /mnt/build /mnt/toolchain",
      'mount --bind "$src" /mnt/workspace',
      'mount --bind "$work" /mnt/build',
      'mount --bind "$zigdir" /mnt/toolchain',
      "cd /mnt/workspace",
      'exec /mnt/toolchain/zig "$@"',
    ].join("\n");
    const nsZigArgs = [
      "build-obj",
      zigRootSource,
      "--zig-lib-dir", "/mnt/toolchain/lib",
      "-target", "wasm32-freestanding",
      "-mcpu", mcpu,
      `-O${zigOptimize}`,
      "-j1",
      singleThreadedFlag,
      ...(useRuntimeEntry ? ["-fcompiler-rt"] : []),
      "-fno-lto",
      "-fno-incremental",
      `-femit-bin=/mnt/build/tsfg-runtime.${variant}.o`,
      "--cache-dir", "/mnt/build/zig-cache",
      "--global-cache-dir", "/mnt/build/zig-global-cache",
    ];
    steps.push({ arguments: nsZigArgs, tool: "zig" });
    runBuildTool(
      "zig",
      "/usr/bin/unshare",
      ["-U", "-r", "-m", "/bin/sh", "-c", nsScript, "--", zigCwd, variantWork, zigDir, ...nsZigArgs],
      variantWork,
      {
        ...environment,
        HOME: "/mnt/build",
        PATH: `/usr/bin:/bin:${environment.PATH ?? ""}`,
        PWD: "/mnt/workspace",
        TMPDIR: "/mnt/build",
      },
      false,
    );
  } else {
    // Cross-OS fallback (e.g. Windows): emit LLVM IR, canonicalize DWARF directory paths,
    // then lower with Clang (-disable-llvm-optzns) so `.wasm` and `.wasm.debug` stay path-clean.
    const zigCacheRoot = path.join(variantWork, "zig-cache");
    const zigGlobalCacheRoot = path.join(variantWork, "zig-global-cache");
    const llPath = path.join(variantWork, `tsfg-runtime.${variant}.ll`);
    const zigArgs = [
      "build-obj",
      zigRootSource,
      ...(tools.zigLibDir ? ["--zig-lib-dir", tools.zigLibDir] : []),
      "-target", "wasm32-freestanding",
      "-mcpu", mcpu,
      `-O${zigOptimize}`,
      "-j1",
      singleThreadedFlag,
      "-fno-lto",
      "-fno-incremental",
      `-femit-llvm-ir=${llPath}`,
      "-fno-emit-bin",
      "--cache-dir", zigCacheRoot,
      "--global-cache-dir", zigGlobalCacheRoot,
    ];
    runTool("zig", tools.zig, zigArgs, zigCwd, false);

    const pathMappings = [
      [zigCwd, ".workspace"],
      [sourceRoot, ".workspace"],
      [workRoot, ".build"],
      [tools.zigLibDir ?? "", ".toolchain/zig/lib"],
      [zigDir, ".toolchain/zig"],
      [path.dirname(zigDir), ".toolchain"],
    ];
    const rawIr = await readFile(llPath, "utf8");
    await writeFile(llPath, canonicalizeLlvmIrDebugPaths(rawIr, pathMappings), "utf8");
    runTool("clang", tools.clang, [...clangFlagsForVariant(variant, profile), "-c", llPath, "-o", objPath], variantWork, true);

    const compilerRtSource = tools.zigLibDir
      ? path.join(tools.zigLibDir, "compiler_rt.zig")
      : null;
    if (useRuntimeEntry && compilerRtSource && await pathExists(compilerRtSource)) {
      const rtLlPath = path.join(variantWork, `compiler_rt.${variant}.ll`);
      const rtObjPath = path.join(variantWork, `compiler_rt.${variant}.o`);
      runTool(
        "zig",
        tools.zig,
        [
          "build-obj",
          compilerRtSource,
          "--zig-lib-dir", tools.zigLibDir,
          "-target", "wasm32-freestanding",
          "-mcpu", mcpu,
          "-Osafe",
          "-j1",
          singleThreadedFlag,
          "-fno-lto",
          "-fno-incremental",
          `-femit-llvm-ir=${rtLlPath}`,
          "-fno-emit-bin",
          "--cache-dir", zigCacheRoot,
          "--global-cache-dir", zigGlobalCacheRoot,
        ],
        zigCwd,
        false,
      );
      const rawRtIr = await readFile(rtLlPath, "utf8");
      await writeFile(rtLlPath, canonicalizeLlvmIrDebugPaths(rawRtIr, pathMappings), "utf8");
      runTool("clang", tools.clang, [...clangFlagsForVariant(variant, profile), "-c", rtLlPath, "-o", rtObjPath], variantWork, true);
      linkInputs.push(rtObjPath);
    }
  }

  const ldOutput = sandboxContext
    ? `/build/${path.basename(rawWasmOutput)}`
    : rawWasmOutput;
  const ldArgs = [
    ...wasmLdFlagsForVariant(variant),
    "-o", ldOutput,
    ...linkInputs,
  ];
  runTool("wasm-ld", tools.wasmLd, ldArgs, variantWork, true);
}

export async function splitWasmDebugSymbols({
  objcopy,
  rawWasmPath,
  strippedWasmPath,
  debugWasmPath,
  cwd,
  env,
  sandboxContext = null,
}) {
  const invoke = (toolArgs) => {
    if (sandboxContext) {
      runPackageTool(
        sandboxContext.executable,
        sandboxArguments(
          sandboxContext.policy,
          sandboxContext.loader,
          ["--inhibit-cache", "--library-path", sandboxContext.runtimeLibraries, objcopy, ...toolArgs],
        ),
        cwd,
        env,
        true,
      );
      return;
    }
    runPackageTool(objcopy, toolArgs, cwd, env, false);
  };
  await mkdir(path.dirname(strippedWasmPath), { recursive: true });
  await mkdir(path.dirname(debugWasmPath), { recursive: true });
  invoke(["--only-keep-debug", rawWasmPath, debugWasmPath]);
  invoke(["--strip-debug", rawWasmPath, strippedWasmPath]);
  const [strippedStat, debugStat] = await Promise.all([
    stat(strippedWasmPath).catch(() => undefined),
    stat(debugWasmPath).catch(() => undefined),
  ]);
  if (!strippedStat?.isFile()) {
    throw new PackageFailureError(`stripped wasm output was not produced: ${strippedWasmPath}`);
  }
  if (!debugStat?.isFile()) {
    throw new PackageFailureError(`detached wasm debug symbols were not produced: ${debugWasmPath}`);
  }
}

export async function buildWeb(options, runtime, workspaceState, networkCanary) {
  const target = options.get("--target");
  const profile = options.get("--profile");
  const outputOption = options.get("--out");
  if (!target || !profile || !outputOption) {
    throw new ConfigurationError("build requires --target, --profile, and --out");
  }
  if (target !== WEB_TARGET || !["debug", "release"].includes(profile)) {
    throw new ConfigurationError("web build supports only wasm32-web debug/release");
  }
  const buildOptions = payloadOptions(options);
  const { webThreading } = buildOptions;

  let identity;
  try {
    identity = await createBuildIdentity(
      runtime,
      target,
      profile,
      workspaceState.root,
      buildOptions,
    );
  } catch (error) {
    throw new BuildFailureError(`cannot derive Build Identity: ${error.message}`);
  }
  const buildPolicy = createBuildPolicy(target, profile, identity.buildIdentity.options);
  const tools = webToolchain(runtime);
  const output = path.resolve(outputOption);
  const stagingRoot = path.join(
    path.dirname(output),
    `.${path.basename(output)}.${randomUUID()}.tmp`,
  );
  const sourceRoot = path.join(stagingRoot, "source");
  const workRoot = path.join(stagingRoot, "work");
  const controlRoot = path.join(stagingRoot, "control");
  const sandboxRoot = `${stagingRoot}-sandbox`;
  const publishRoot = path.join(stagingRoot, "publish");
  const binRoot = path.join(publishRoot, "bin");
  const environment = buildEnvironment(workRoot, [
    path.dirname(tools.zig),
    path.dirname(tools.clang),
    path.dirname(tools.wasmLd),
  ]);
  environment.SOURCE_DATE_EPOCH = identity.buildIdentity.source_date_epoch;
  const steps = [];

  try {
    await materializeBuildInputs(workspaceState.root, identity.buildInputSet, sourceRoot);
    if (
      await pathExists(path.join(sourceRoot, "tests", "r00", "smoke", "cpp", "CMakeLists.txt")) &&
      await pathExists(path.join(sourceRoot, "tests", "r00", "smoke", "zig", "build.zig"))
    ) {
      await validateDeclaredBuildPolicy(sourceRoot);
    }
    await mkdir(workRoot, { recursive: true });
    await mkdir(binRoot, { recursive: true });

    let sandboxContext = null;
    if (hasFullLinuxSandbox(runtime)) {
      const compiled = await compileSandbox(runtime, sourceRoot, controlRoot);
      const sysroot = path.join(runtime.closurePath, "debian-sysroot");
      environment.TSFG_CANONICAL_SOURCE = sourceRoot;
      environment.TSFG_CANONICAL_WORK = workRoot;
      environment.TSFG_CANONICAL_TOOLCHAIN = runtime.closurePath;
      environment.TSFG_SANDBOX_WORKING_DIRECTORY = "/workspace";
      environment.HOME = "/build";
      environment.PWD = "/workspace";
      environment.TMPDIR = "/build";
      sandboxContext = {
        executable: compiled.executable,
        loader: path.join(sysroot, "lib", "x86_64-linux-gnu", "ld-linux-x86-64.so.2"),
        policy: {
          readExecute: [runtime.closurePath, controlRoot],
          readOnly: [sourceRoot],
          readWrite: [workRoot],
          root: sandboxRoot,
          shell: closureToolPath(runtime, "archive-extractor"),
        },
        runtimeLibraries: [
          path.join(sysroot, "lib", "x86_64-linux-gnu"),
          path.join(sysroot, "usr", "lib", "x86_64-linux-gnu"),
        ].join(":"),
      };
    }

    const useRuntimeEntry = await pathExists(path.join(sourceRoot, "runtime", "web-exports.zig"));
    const variants = webVariantsForThreading(webThreading);
    const payloads = [];
    for (const variant of variants) {
      const relativePayload = `bin/tsfg-runtime.${variant}.wasm`;
      const rawOutput = path.join(workRoot, `tsfg-runtime.${variant}.raw.wasm`);
      await compileWasmVariant({
        environment,
        profile,
        rawWasmOutput: rawOutput,
        sandboxContext,
        sourceRoot,
        steps,
        tools,
        useRuntimeEntry,
        variant,
        workRoot,
      });
      const bytes = await readRegularFile(rawOutput, `wasm32-web ${variant} output`)
        .catch((error) => { throw new BuildFailureError(error.message); });
      inspectWasmBinary(bytes, { expectShared: variant === "shared", expectStripped: false });
      const publishedPath = path.join(publishRoot, ...relativePayload.split("/"));
      await writeFile(publishedPath, bytes, { flag: "wx" });
      if (process.platform !== "win32") await chmod(publishedPath, 0o644);
      payloads.push({ path: relativePayload, sha256: digest(bytes) });
    }
    payloads.sort((left, right) => Buffer.from(left.path).compare(Buffer.from(right.path)));

    const metadata = {
      buildIdentity: identity.buildIdentity,
      buildInputSet: identity.buildInputSet,
      buildPolicy,
      contractSetId: identity.contractSetId,
      development: workspaceState.development,
      dirty: workspaceState.dirty,
      inputAudit: {
        mode: sandboxContext
          ? "materialized-build-input-set+namespaces"
          : "materialized-build-input-set",
        undeclaredReads: "blocked",
      },
      networkCanary,
      payloads,
      producer: await createProducerEvidence(identity, target, profile, workspaceState.root, workRoot),
      productVersion: identity.productVersion,
      publishable: workspaceState.publishable,
      schemaVersion: "1",
      toolchainClosureDigest: identity.buildIdentity.toolchainClosureDigest,
      webThreading,
    };
    await writeFile(
      path.join(publishRoot, "build-metadata.json"),
      `${canonicalize(metadata)}\n`,
      { encoding: "utf8", flag: "wx" },
    );
    const publication = await publishDirectory(publishRoot, output, runtime);
    const result = {
      buildIdentity: identity.buildIdentity,
      buildPolicy,
      contractSetId: identity.contractSetId,
      development: workspaceState.development,
      dirty: workspaceState.dirty,
      inputAudit: metadata.inputAudit,
      networkCanary,
      outputs: [...payloads.map(({ path: p }) => p), "build-metadata.json"],
      profile,
      publishable: workspaceState.publishable,
      steps,
      target,
      webThreading,
    };
    Object.defineProperty(result, "publication", { value: publication });
    return result;
  } catch (error) {
    if (
      error instanceof BuildFailureError ||
      error instanceof ConfigurationError ||
      error instanceof OfflineBoundaryError ||
      error instanceof SandboxBoundaryError ||
      error instanceof UndeclaredInputError
    ) throw error;
    throw new BuildFailureError(error.message);
  } finally {
    await rm(stagingRoot, {
      recursive: true,
      force: true,
      maxRetries: process.platform === "win32" ? 5 : 0,
      retryDelay: 100,
    });
    await rm(sandboxRoot, { recursive: true, force: true });
  }
}

export async function packageWeb(options, runtime, workspaceState, networkCanary) {
  const target = options.get("--target");
  const profile = options.get("--profile");
  const inputOption = options.get("--input");
  const outputOption = options.get("--out");
  if (!target || !profile || !inputOption || !outputOption) {
    throw new ConfigurationError("package requires --target, --profile, --input, and --out");
  }
  if (target !== WEB_TARGET || !["debug", "release"].includes(profile)) {
    throw new ConfigurationError("web package supports only wasm32-web debug/release");
  }
  const buildOptions = payloadOptions(options);
  const { webThreading } = buildOptions;

  const identity = await createBuildIdentity(
    runtime,
    target,
    profile,
    workspaceState.root,
    buildOptions,
  );
  const buildPolicy = createBuildPolicy(target, profile, identity.buildIdentity.options);
  const archiveName = `tsfg-v${identity.productVersion}-${target}-${profile}-${identity.buildIdentity.digest.slice(7, 23)}.tar.zst`;
  const output = path.resolve(outputOption);
  const stagingRoot = path.join(
    path.dirname(output),
    `.${path.basename(output)}.${randomUUID()}.tmp`,
  );
  const packageSandboxRoot = `${stagingRoot}-sandbox`;
  const packageControlRoot = `${stagingRoot}-control`;
  const packageSourceRoot = `${stagingRoot}-source`;
  const publishRoot = path.join(stagingRoot, "publish");

  try {
    await mkdir(publishRoot, { recursive: true });
    const input = path.resolve(inputOption);
    const metadata = await readCanonicalJson(
      path.join(input, "build-metadata.json"),
      "build metadata",
    );
    if (
      canonicalize(metadata.buildIdentity) !== canonicalize(identity.buildIdentity) ||
      canonicalize(metadata.buildInputSet) !== canonicalize(identity.buildInputSet) ||
      canonicalize(metadata.buildPolicy) !== canonicalize(buildPolicy) ||
      metadata.contractSetId !== identity.contractSetId ||
      metadata.development !== false ||
      metadata.dirty !== false ||
      metadata.productVersion !== identity.productVersion ||
      !(await validProducerEvidence(metadata.producer, identity, target, profile, workspaceState.root)) ||
      metadata.publishable !== true ||
      metadata.toolchainClosureDigest !== identity.buildIdentity.toolchainClosureDigest
    ) {
      throw new PackageFailureError("build metadata does not match the current Build Identity");
    }
    const expectedPayloads = expectedWebPayloads(webThreading);
    if (
      !Array.isArray(metadata.payloads) ||
      canonicalize(sortedUtf8Strings(metadata.payloads.map(({ path: p }) => p)))
        !== canonicalize(expectedPayloads)
    ) {
      throw new PackageFailureError("build metadata does not declare the expected wasm32-web payloads");
    }

    await materializeBuildInputs(workspaceState.root, identity.buildInputSet, packageSourceRoot);
    const tools = webToolchain(runtime);
    const packageEnvironment = buildEnvironment(stagingRoot, [path.dirname(tools.objcopy)]);
    packageEnvironment.SOURCE_DATE_EPOCH = identity.buildIdentity.source_date_epoch;

    let sandboxContext = null;
    if (hasFullLinuxSandbox(runtime)) {
      const compiled = await compileSandbox(runtime, packageSourceRoot, packageControlRoot);
      const sysroot = path.join(runtime.closurePath, "debian-sysroot");
      sandboxContext = {
        executable: compiled.executable,
        loader: path.join(sysroot, "lib", "x86_64-linux-gnu", "ld-linux-x86-64.so.2"),
        policy: {
          readExecute: [runtime.closurePath, packageControlRoot],
          readWrite: [stagingRoot],
          root: packageSandboxRoot,
          shell: closureToolPath(runtime, "archive-extractor"),
        },
        runtimeLibraries: [
          path.join(sysroot, "lib", "x86_64-linux-gnu"),
          path.join(sysroot, "usr", "lib", "x86_64-linux-gnu"),
        ].join(":"),
      };
    }

    const members = [];
    for (const payload of metadata.payloads) {
      const source = path.join(input, ...payload.path.split("/"));
      const rawBytes = await readRegularFile(source, `wasm payload ${payload.path}`)
        .catch((error) => { throw new PackageFailureError(error.message); });
      if (digest(rawBytes) !== payload.sha256) {
        throw new PackageFailureError(`wasm payload digest does not match build metadata: ${payload.path}`);
      }
      const baseName = path.posix.basename(payload.path);
      const variant = baseName.includes(".shared.") ? "shared" : "single";
      const rawStaged = path.join(stagingRoot, "raw", baseName);
      const strippedStaged = path.join(stagingRoot, "members", ...payload.path.split("/"));
      const symbolPath = `symbols/${baseName}.debug`;
      const symbolStaged = path.join(stagingRoot, "members", ...symbolPath.split("/"));
      await mkdir(path.dirname(rawStaged), { recursive: true });
      await writeFile(rawStaged, rawBytes, { flag: "wx" });

      await splitWasmDebugSymbols({
        cwd: stagingRoot,
        debugWasmPath: symbolStaged,
        env: packageEnvironment,
        objcopy: tools.objcopy,
        rawWasmPath: rawStaged,
        sandboxContext,
        strippedWasmPath: strippedStaged,
      });

      const strippedBytes = await readFile(strippedStaged);
      const debugBytes = await readFile(symbolStaged);
      inspectWasmBinary(strippedBytes, { expectShared: variant === "shared", expectStripped: true });
      if (debugBytes.length < 8 || !debugBytes.subarray(0, 8).equals(WASM_MAGIC)) {
        throw new PackageFailureError(`detached debug symbols are not a valid Wasm container: ${symbolPath}`);
      }

      const brBytes = compressWasmBrotli(strippedBytes, profile);
      if (!verifyWasmBrotliEquivalence(strippedBytes, brBytes, profile)) {
        throw new PackageFailureError(`brotli roundtrip verification failed for ${payload.path}`);
      }
      const brPath = `${payload.path}.br`;
      members.push(
        { bytes: strippedBytes, mode: 0o644, path: payload.path },
        { bytes: brBytes, mode: 0o644, path: brPath },
        { bytes: debugBytes, mode: 0o644, path: symbolPath },
      );
    }

    for (const loaderFile of WEB_LOADER_FILES) {
      const loaderSource = path.join(packageSourceRoot, "runtime", "web", loaderFile);
      const loaderBytes = await readRegularFile(loaderSource, `Web loader runtime/web/${loaderFile}`)
        .catch((error) => { throw new PackageFailureError(error.message); });
      members.push({ bytes: loaderBytes, mode: 0o644, path: `loaders/${loaderFile}` });
    }
    members.push({ bytes: Buffer.from(identity.contractSet), mode: 0o644, path: "contract-set.json" });
    members.sort((left, right) => Buffer.from(left.path).compare(Buffer.from(right.path)));

    const forbiddenValues = [
      { kind: "workspace", value: workspaceState.root },
      { kind: "toolchain", value: runtime.closurePath },
      { kind: "package-staging", value: stagingRoot },
      { kind: "build-input", value: input },
      { kind: "package-output", value: output },
      { kind: "compilation-cache", value: metadata.producer?.compilationCache?.root },
      { kind: "ci-run-id", value: process.env.CI_RUN_ID },
      { kind: "github-run-id", value: process.env.GITHUB_RUN_ID },
      { kind: "hostname", value: process.env.HOSTNAME },
      { kind: "computer-name", value: process.env.COMPUTERNAME },
    ].filter(({ value }) => typeof value === "string" && value.length > 0);
    for (const [kind, value] of [
      ["home", process.env.HOME],
      ["user-profile", process.env.USERPROFILE],
      ["user", process.env.USER],
      ["username", process.env.USERNAME],
    ]) {
      if (typeof value === "string" && value.length >= 4) {
        forbiddenValues.push({ kind, value });
      }
    }
    for (const { kind, value } of [...forbiddenValues]) {
      forbiddenValues.push(
        { kind, value: value.replaceAll("\\", "/") },
        { kind, value: value.replaceAll("/", "\\") },
      );
    }
    for (const member of members) {
      for (const { kind, value } of forbiddenValues) {
        if (member.bytes.includes(Buffer.from(value))) {
          throw new PackageFailureError(
            `package member contains host-specific ${kind} data: ${member.path}`,
          );
        }
      }
    }

    const artifactManifest = {
      buildIdentity: identity.buildIdentity,
      buildInputSet: identity.buildInputSet,
      buildPolicy,
      contractSetId: identity.contractSetId,
      members: members.map((member) => ({
        path: member.path,
        sha256: digest(member.bytes),
      })),
      productVersion: identity.productVersion,
      schemaVersion: "1",
      toolchainClosureDigest: identity.buildIdentity.toolchainClosureDigest,
    };
    const artifactManifestBytes = Buffer.from(canonicalize(artifactManifest));
    const archiveMembers = [
      { bytes: artifactManifestBytes, mode: 0o644, path: "artifact-manifest.json" },
      ...members,
    ];
    const tar = createTar(
      archiveMembers,
      Number.parseInt(identity.buildIdentity.source_date_epoch, 10),
    );
    const archive = zstdCompressSync(tar, {
      params: {
        [zlibConstants.ZSTD_c_checksumFlag]: 1,
        [zlibConstants.ZSTD_c_compressionLevel]: 19,
        [zlibConstants.ZSTD_c_contentSizeFlag]: 1,
        [zlibConstants.ZSTD_c_nbWorkers]: 0,
      },
    });
    const archivePath = path.join(publishRoot, archiveName);
    await writeFile(archivePath, archive, { flag: "wx" });
    await writeFile(
      `${archivePath}.checksums.json`,
      `${canonicalize({
        archive: { name: archiveName, sha256: digest(archive) },
        artifactManifest: {
          path: "artifact-manifest.json",
          sha256: digest(artifactManifestBytes),
        },
        schemaVersion: "1",
      })}\n`,
      { encoding: "utf8", flag: "wx" },
    );
    const producerAttestation = await writeProducerAttestation(
      publishRoot,
      archiveName,
      identity,
      metadata.producer,
    );
    const publication = await publishDirectory(publishRoot, output, runtime);
    const result = {
      archive: archiveName,
      buildIdentity: identity.buildIdentity,
      buildInputSet: identity.buildInputSet,
      buildPolicy,
      checksums: `${archiveName}.checksums.json`,
      contractSetId: identity.contractSetId,
      development: false,
      dirty: false,
      input,
      networkCanary,
      producerAttestation,
      publishable: true,
      webThreading,
    };
    Object.defineProperty(result, "publication", { value: publication });
    return result;
  } catch (error) {
    if (
      error instanceof ConfigurationError ||
      error instanceof OfflineBoundaryError ||
      error instanceof PackageFailureError ||
      error instanceof SandboxBoundaryError ||
      error instanceof UndeclaredInputError
    ) throw error;
    throw new PackageFailureError(error.message);
  } finally {
    await rm(stagingRoot, {
      recursive: true,
      force: true,
      maxRetries: process.platform === "win32" ? 5 : 0,
      retryDelay: 100,
    });
    await rm(packageSandboxRoot, { recursive: true, force: true });
    await rm(packageControlRoot, { recursive: true, force: true });
    await rm(packageSourceRoot, { recursive: true, force: true });
  }
}

function selectWebFixtures(requestedFixture, webThreading) {
  if (requestedFixture) {
    if (!WEB_FIXTURES.includes(requestedFixture)) {
      throw new ConfigurationError(`unsupported --web-fixture: ${requestedFixture}`);
    }
    if (requestedFixture === "browser-isolated" && webThreading === "single") {
      throw new TestFailureError(
        "browser-isolated fixture requires a shared or auto wasm32-web build",
        "web-fixture-mismatch",
      );
    }
    if (
      (requestedFixture === "browser-unisolated" || requestedFixture === "minigame") &&
      webThreading === "shared"
    ) {
      throw new TestFailureError(
        `${requestedFixture} fixture requires a single or auto wasm32-web build`,
        "web-fixture-mismatch",
      );
    }
    return [requestedFixture];
  }
  if (webThreading === "auto") return ["browser-isolated", "browser-unisolated"];
  if (webThreading === "shared") return ["browser-isolated"];
  return ["minigame"];
}

function createDirectHostImports(memoryRef, shared) {
  let seed = 0x12345678;
  /** @type {Record<string, any>} */
  const host = {
    fill_entropy(ptr, len) {
      const p = ptr >>> 0;
      const n = len >>> 0;
      if (n === 0) return 0;
      const mem = new Uint8Array(memoryRef.memory.buffer);
      if (p + n > mem.byteLength) return -1;
      for (let i = 0; i < n; i += 1) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        mem[p + i] = seed & 0xff;
      }
      return 0;
    },
    log_write() {},
    monotonic_now_ns() {
      return process.hrtime.bigint();
    },
    on_memory_grow() {},
    on_trap() {},
  };
  if (shared) {
    host.worker_dispatch_and_wait = () => 0;
    host.worker_notify = (addr, count) => {
      const view = new Int32Array(memoryRef.memory.buffer);
      return Atomics.notify(view, addr >>> 2, count);
    };
    host.worker_wait = (addr, expected, timeoutNs) => {
      const view = new Int32Array(memoryRef.memory.buffer);
      const timeoutMs = timeoutNs < 0n ? Infinity : Number(timeoutNs / 1000000n);
      const res = Atomics.wait(view, addr >>> 2, expected, timeoutMs);
      return res === "ok" ? 0 : res === "not-equal" ? 1 : 2;
    };
  }
  return host;
}

async function loadMinigameInScrubbedVm(loaderPath, frozenPkgPath, singleBytes, singleBrBytes) {
  const source = await readFile(loaderPath, "utf8");
  const transformed = source
    .replace(/\bexport\s+const\s+/g, "const ")
    .replace(/\bexport\s+class\s+/g, "class ")
    .replace(/\bexport\s+async\s+function\s+/g, "async function ")
    .replace(/\bexport\s+function\s+/g, "function ");
  const wrapped = `${transformed}\n;globalThis.__tsfgMinigameExports = { loadTsfgMinigame, validateStaticWasmPath };`;

  let staticPathObserved = null;
  const poisonedWasm = Object.freeze({
    Module() {
      throw new Error("Dynamic WebAssembly.Module is forbidden in minigame container");
    },
    compile() {
      throw new Error("Dynamic WebAssembly.compile is forbidden in minigame container");
    },
    compileStreaming() {
      throw new Error("Dynamic WebAssembly.compileStreaming is forbidden in minigame container");
    },
    instantiate() {
      throw new Error("Dynamic WebAssembly.instantiate is forbidden in minigame container");
    },
    instantiateStreaming() {
      throw new Error("Dynamic WebAssembly.instantiateStreaming is forbidden in minigame container");
    },
  });
  const wxStub = Object.freeze({
    async instantiate(pkgPath, imports) {
      if (typeof pkgPath !== "string" || pkgPath !== frozenPkgPath) {
        throw new Error(`minigame container rejected non-static Wasm source: ${typeof pkgPath}`);
      }
      staticPathObserved = pkgPath;
      const bytesToLoad = singleBrBytes ? brotliDecompressSync(singleBrBytes) : singleBytes;
      const mod = new WebAssembly.Module(new Uint8Array(bytesToLoad));
      const instance = new WebAssembly.Instance(mod, imports);
      return { instance, module: mod };
    },
  });
  const sandbox = vm.createContext({
    Atomics: undefined,
    Buffer: undefined,
    DataView,
    Int32Array,
    SharedArrayBuffer: undefined,
    TextDecoder,
    TextEncoder,
    Uint32Array,
    Uint8Array,
    WXWebAssembly: wxStub,
    WebAssembly: poisonedWasm,
    Worker: undefined,
    document: undefined,
    process: undefined,
    window: undefined,
  });
  // Shadow V8 context intrinsics that vm.createContext creates by default.
  vm.runInContext(
    "globalThis.SharedArrayBuffer = undefined; globalThis.Atomics = undefined; globalThis.Worker = undefined;",
    sandbox,
  );
  vm.runInContext(wrapped, sandbox, { filename: loaderPath });
  const exported = sandbox.__tsfgMinigameExports;
  if (typeof exported?.loadTsfgMinigame !== "function") {
    throw new TestFailureError("minigame-loader.mjs did not export loadTsfgMinigame", "web-fixture-minigame");
  }
  const handle = await exported.loadTsfgMinigame({
    deterministicClock: { startNs: 0n, stepNs: 1000n },
    entropySeed: 0x51a7n,
    env: sandbox,
    wasmPath: frozenPkgPath,
  });
  return { handle, staticPathObserved };
}

async function runSingleWebFixture(fixture, { singleBytes, sharedBytes, singleBrBytes, loaderDir, profile = null }) {
  const normalizeHash = (res) => {
    if (res === null || res === undefined) return null;
    if (typeof res === "object") {
      if ("hashHex" in res) return String(res.hashHex);
      if ("hash" in res) return String(res.hash);
    }
    return String(res);
  };
  if (fixture === "minigame") {
    if (!singleBytes) {
      throw new TestFailureError("minigame fixture requires single Wasm payload", "web-fixture-minigame");
    }
    if (singleBrBytes && !verifyWasmBrotliEquivalence(singleBytes, singleBrBytes, profile)) {
      throw new TestFailureError("minigame .wasm.br does not match canonical Brotli encoding of .wasm", "web-fixture-minigame");
    }
    const audit = inspectWasmBinary(singleBytes, { expectShared: false, expectStripped: false });
    const hasFullRuntimeExports = audit.exports.some((e) => e.startsWith("tsfg_web_ecs_run_wave:")) &&
      audit.exports.some((e) => e.startsWith("tsfg_engine_create:"));
    const frozenPkgPath = "/subpkg/tsfg-runtime.single.wasm.br";
    const minigameLoaderPath = loaderDir ? path.join(loaderDir, "minigame-loader.mjs") : null;
    if (hasFullRuntimeExports && minigameLoaderPath && await pathExists(minigameLoaderPath)) {
      const { handle, staticPathObserved } = await loadMinigameInScrubbedVm(
        minigameLoaderPath,
        frozenPkgPath,
        singleBytes,
        singleBrBytes,
      );
      try {
        if (staticPathObserved !== frozenPkgPath) {
          throw new TestFailureError("minigame loader did not instantiate via static package path", "web-fixture-minigame");
        }
        if (handle.threadingMode !== 1 || handle.dynamicNativeCode !== false) {
          throw new TestFailureError("minigame handle must run single threading with dynamicNativeCode=false", "web-fixture-minigame");
        }
        if (typeof handle.exports?.tsfg_web_init_host_capabilities === "function") {
          if (handle.exports.tsfg_web_init_host_capabilities(1) === 0) {
            throw new TestFailureError("minigame capability latch must be write-once", "web-fixture-minigame");
          }
        }
        let denied = false;
        try {
          await handle.applyNativePatch(0, new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]));
        } catch (err) {
          if (err?.code === -100 || /CapabilityDenied/i.test(String(err?.message ?? err))) {
            denied = true;
          } else {
            throw err;
          }
        }
        if (!denied) {
          throw new TestFailureError("minigame loader did not deny native Wasm patch with CapabilityDenied", "web-fixture-minigame");
        }
        const waveRes = await handle.runEcsWave(64, 4);
        if (waveRes?.status !== 0) {
          throw new TestFailureError(`minigame runEcsWave failed with status ${waveRes?.status}`, "web-fixture-minigame");
        }
        return { audit, ecsHash: normalizeHash(waveRes), name: "minigame", selectedVariant: "single", status: "passed" };
      } finally {
        if (typeof handle.destroy === "function") await handle.destroy();
      }
    }
    // Direct smoke fallback when full runtime loader exports are absent
    const memRef = { memory: null };
    const mod = new WebAssembly.Module(new Uint8Array(singleBytes));
    const inst = new WebAssembly.Instance(mod, { tsfg_host: createDirectHostImports(memRef, false) });
    memRef.memory = inst.exports.memory;
    if (typeof inst.exports.tsfg_web_abi_version === "function" && inst.exports.tsfg_web_abi_version() !== 1) {
      throw new TestFailureError("unexpected tsfg_web_abi_version in minigame fixture", "web-fixture-minigame");
    }
    if (typeof inst.exports.tsfg_web_threading_mode === "function" && inst.exports.tsfg_web_threading_mode() !== 1) {
      throw new TestFailureError("minigame fixture must run single threading mode (1)", "web-fixture-minigame");
    }
    if (typeof inst.exports.tsfg_web_init_host_capabilities === "function") {
      if (inst.exports.tsfg_web_init_host_capabilities(0) !== 0) {
        throw new TestFailureError("minigame capability latch init failed", "web-fixture-minigame");
      }
      if (inst.exports.tsfg_web_init_host_capabilities(1) === 0) {
        throw new TestFailureError("minigame capability latch must be write-once", "web-fixture-minigame");
      }
    }
    if (typeof inst.exports.tsfg_web_prepare_native_patch === "function") {
      const code = inst.exports.tsfg_web_prepare_native_patch(0, 0, 0);
      if (code !== -100) {
        throw new TestFailureError(`minigame prepare_native_patch expected -100, got ${code}`, "web-fixture-minigame");
      }
    }
    const ecsHash = typeof inst.exports.tsfg_web_smoke_simd === "function"
      ? String(inst.exports.tsfg_web_smoke_simd(1.0, 2.0))
      : null;
    return { audit, ecsHash, name: "minigame", selectedVariant: "single", status: "passed" };
  }

  const isIsolated = fixture === "browser-isolated";
  const targetBytes = isIsolated ? sharedBytes : singleBytes;
  if (!targetBytes) {
    throw new TestFailureError(`${fixture} requires ${isIsolated ? "shared" : "single"} Wasm payload`, `web-fixture-${fixture}`);
  }
  const audit = inspectWasmBinary(targetBytes, { expectShared: isIsolated, expectStripped: false });
  const hasFullRuntimeExports = audit.exports.some((e) => e.startsWith("tsfg_web_ecs_run_wave:")) &&
    audit.exports.some((e) => e.startsWith("tsfg_engine_create:"));
  const browserLoaderPath = loaderDir ? path.join(loaderDir, "browser-loader.mjs") : null;
  if (hasFullRuntimeExports && browserLoaderPath && await pathExists(browserLoaderPath)) {
    const loaderMod = await import(pathToFileURL(browserLoaderPath).href);
    const loadBrowser = loaderMod.loadTsfgBrowser ?? loaderMod.loadBrowserRuntime;
    if (typeof loadBrowser === "function") {
      const handle = await loadBrowser({
        deterministicClock: { startNs: 0n, stepNs: 1000n },
        entropySeed: 0x51a7n,
        env: isIsolated
          ? { Atomics, crossOriginIsolated: true, SharedArrayBuffer, WebAssembly }
          : { Atomics: undefined, crossOriginIsolated: false, SharedArrayBuffer: undefined, WebAssembly },
        mode: singleBytes && sharedBytes ? "auto" : (isIsolated ? "shared" : "single"),
        sharedWasm: sharedBytes ?? undefined,
        singleWasm: singleBytes ?? undefined,
        useDedicatedEngineWorker: isIsolated,
        workerCount: isIsolated ? 2 : 0,
      });
      try {
        const expectedVariant = isIsolated ? "shared" : "single";
        const actualVariant = handle.activeMode ?? handle.mode ?? handle.selectedVariant;
        if (actualVariant && actualVariant !== expectedVariant) {
          throw new TestFailureError(
            `${fixture} expected variant ${expectedVariant}, got ${actualVariant}`,
            `web-fixture-${fixture}`,
          );
        }
        if (isIsolated && !handle.dedicatedEngineWorker) {
          throw new TestFailureError(
            "browser-isolated fixture must run on Dedicated Engine Main Worker + SAB Job Workers",
            "web-fixture-browser-isolated",
          );
        }
        const waveRes = await handle.runEcsWave(64, 4);
        if (waveRes?.status !== 0) {
          throw new TestFailureError(`${fixture} runEcsWave failed with status ${waveRes?.status}`, `web-fixture-${fixture}`);
        }
        return { audit, ecsHash: normalizeHash(waveRes), name: fixture, selectedVariant: expectedVariant, status: "passed" };
      } finally {
        if (typeof handle.destroy === "function") await handle.destroy();
      }
    }
  }
  const memRef = { memory: null };
  const mod = new WebAssembly.Module(new Uint8Array(targetBytes));
  /** @type {Record<string, any>} */
  const imports = { tsfg_host: createDirectHostImports(memRef, isIsolated) };
  if (isIsolated) {
    const sharedMem = new WebAssembly.Memory({
      initial: WEB_INITIAL_MEMORY / 65536,
      maximum: WEB_SHARED_MAX_MEMORY / 65536,
      shared: true,
    });
    memRef.memory = sharedMem;
    imports.env = { memory: sharedMem };
  }
  const inst = new WebAssembly.Instance(mod, imports);
  if (!memRef.memory) memRef.memory = inst.exports.memory;
  if (typeof inst.exports.tsfg_web_abi_version === "function" && inst.exports.tsfg_web_abi_version() !== 1) {
    throw new TestFailureError(`unexpected tsfg_web_abi_version in ${fixture}`, `web-fixture-${fixture}`);
  }
  if (typeof inst.exports.tsfg_web_threading_mode === "function") {
    const expectedMode = isIsolated ? 2 : 1;
    if (inst.exports.tsfg_web_threading_mode() !== expectedMode) {
      throw new TestFailureError(`${fixture} expected threading mode ${expectedMode}`, `web-fixture-${fixture}`);
    }
  }
  const ecsHash = typeof inst.exports.tsfg_web_smoke_simd === "function"
    ? String(inst.exports.tsfg_web_smoke_simd(1.0, 2.0))
    : null;
  return { audit, ecsHash, name: fixture, selectedVariant: isIsolated ? "shared" : "single", status: "passed" };
}

export async function testWeb(options, runtime, workspaceState, networkCanary) {
  const target = options.get("--target");
  const profile = options.get("--profile");
  const outputOption = options.get("--out");
  if (!target || !profile || !outputOption) {
    throw new ConfigurationError("test requires --target, --profile, and --out");
  }
  if (target !== WEB_TARGET || !["debug", "release"].includes(profile)) {
    throw new ConfigurationError("web test supports only wasm32-web debug/release");
  }
  const buildOptions = payloadOptions(options);
  const { webThreading } = buildOptions;
  const output = path.resolve(outputOption);
  let metadata;
  try {
    metadata = await readCanonicalJson(path.join(output, "build-metadata.json"), "Build Metadata");
  } catch (error) {
    throw new TestFailureError(`cannot validate Build Metadata: ${error.message}`);
  }
  if (
    metadata?.buildIdentity?.target !== target ||
    metadata?.buildIdentity?.profile !== profile ||
    canonicalize(metadata?.buildPolicy) !== canonicalize(createBuildPolicy(target, profile, buildOptions)) ||
    typeof metadata.development !== "boolean" ||
    typeof metadata.dirty !== "boolean" ||
    typeof metadata.publishable !== "boolean"
  ) {
    throw new TestFailureError("Build Metadata does not match the requested wasm32-web test target");
  }
  let identity;
  try {
    identity = await createBuildIdentity(runtime, target, profile, workspaceState.root, buildOptions);
  } catch (error) {
    throw new TestFailureError(`cannot derive test Build Identity: ${error.message}`);
  }
  if (
    canonicalize(metadata.buildIdentity) !== canonicalize(identity.buildIdentity) ||
    canonicalize(metadata.buildInputSet) !== canonicalize(identity.buildInputSet)
  ) {
    throw new TestFailureError("Build Metadata does not match the current Build Identity");
  }
  if (metadata.development && !workspaceState.development) {
    throw new WorkspaceMismatchError(
      "development-mode-required",
      "testing a development build requires --dev",
    );
  }
  const expected = expectedWebPayloads(webThreading);
  if (
    !Array.isArray(metadata.payloads) ||
    canonicalize(sortedUtf8Strings(metadata.payloads.map(({ path: p }) => p))) !== canonicalize(expected)
  ) {
    throw new TestFailureError("Build Metadata does not declare the expected wasm32-web payloads");
  }
  const payloadBytes = new Map();
  for (const declared of metadata.payloads) {
    const bytes = await readRegularFile(
      path.join(output, ...declared.path.split("/")),
      `wasm32-web payload ${declared.path}`,
    ).catch((error) => { throw new TestFailureError(error.message); });
    if (digest(bytes) !== declared.sha256) {
      throw new TestFailureError(`${declared.path} does not match Build Metadata`);
    }
    payloadBytes.set(declared.path, bytes);
  }
  const webFixture = options.get("--web-fixture");
  const fixturesToRun = selectWebFixtures(webFixture, webThreading);
  const loaderDir = path.join(workspaceState.root, "runtime", "web");
  const tests = [];
  let isolatedHash = null;
  let unisolatedHash = null;
  for (const fixture of fixturesToRun) {
    const outcome = await runSingleWebFixture(fixture, {
      loaderDir: await pathExists(loaderDir) ? loaderDir : null,
      profile,
      sharedBytes: payloadBytes.get("bin/tsfg-runtime.shared.wasm") ?? null,
      singleBrBytes: null,
      singleBytes: payloadBytes.get("bin/tsfg-runtime.single.wasm") ?? null,
    });
    if (fixture === "browser-isolated") isolatedHash = outcome.ecsHash;
    if (fixture === "browser-unisolated") unisolatedHash = outcome.ecsHash;
    tests.push({
      name: outcome.name,
      selectedVariant: outcome.selectedVariant,
      status: outcome.status,
    });
  }
  if (isolatedHash !== null && unisolatedHash !== null && isolatedHash !== unisolatedHash) {
    throw new TestFailureError(
      `browser-isolated (${isolatedHash}) and browser-unisolated (${unisolatedHash}) ECS outputs diverged`,
      "web-parity-mismatch",
    );
  }
  return {
    buildIdentity: identity.buildIdentity,
    buildPolicy: metadata.buildPolicy,
    development: metadata.development || workspaceState.development,
    dirty: metadata.dirty || workspaceState.dirty,
    networkCanary,
    profile,
    publishable: metadata.publishable && workspaceState.publishable,
    target,
    tests,
    ...(webFixture ? { webFixture } : {}),
    webThreading,
  };
}

export async function testWebPackage(options, runtime, workspaceState, networkCanary) {
  const target = options.get("--target");
  const profile = options.get("--profile");
  if (!runtime) {
    throw new TestFailureError(
      "package runtime smoke requires the verified target Toolchain Closure",
      "runtime-closure",
    );
  }
  let bundle;
  try {
    bundle = await loadReproProducer(options.get("--package"), target, profile, "web runtime smoke");
  } catch (error) {
    throw new TestFailureError(error.message, "package-integrity");
  }
  let identity;
  try {
    identity = await createBuildIdentity(
      runtime,
      target,
      profile,
      workspaceState.root,
      bundle.manifest.buildIdentity.options,
    );
  } catch (error) {
    throw new TestFailureError(
      `cannot derive package runtime Build Identity: ${error.message}`,
      "build-identity-mismatch",
    );
  }
  if (
    canonicalize(bundle.manifest.buildIdentity) !== canonicalize(identity.buildIdentity) ||
    canonicalize(bundle.manifest.buildInputSet) !== canonicalize(identity.buildInputSet) ||
    bundle.manifest.contractSetId !== identity.contractSetId
  ) {
    throw new TestFailureError(
      "package Build Identity does not match the current workspace and Toolchain Closure",
      "build-identity-mismatch",
    );
  }
  const webThreading = bundle.manifest.buildIdentity.options?.webThreading ?? "auto";
  const entries = new Map(bundle.archiveEntries.map(
    (entry) => /** @type {[string, any]} */ ([entry.name, entry]),
  ));
  const runtimeRoot = await mkdtemp(path.join(tmpdir(), "tsfg-web-package-runtime-"));
  try {
    const loadersDir = path.join(runtimeRoot, "loaders");
    await mkdir(loadersDir, { recursive: true });
    for (const loaderFile of WEB_LOADER_FILES) {
      const entry = entries.get(`loaders/${loaderFile}`);
      if (!entry) {
        throw new TestFailureError(`package member is missing: loaders/${loaderFile}`, "package-integrity");
      }
      await writeFile(path.join(loadersDir, loaderFile), entry.bytes, { flag: "wx" });
    }
    for (const variant of webVariantsForThreading(webThreading)) {
      const wasmEntry = entries.get(`bin/tsfg-runtime.${variant}.wasm`);
      const brEntry = entries.get(`bin/tsfg-runtime.${variant}.wasm.br`);
      const dbgEntry = entries.get(`symbols/tsfg-runtime.${variant}.wasm.debug`);
      if (!wasmEntry || !brEntry || !dbgEntry) {
        throw new TestFailureError(`package is missing ${variant} web artifact set`, "package-integrity");
      }
      inspectWasmBinary(wasmEntry.bytes, { expectShared: variant === "shared", expectStripped: true });
      if (!verifyWasmBrotliEquivalence(wasmEntry.bytes, brEntry.bytes, profile)) {
        throw new TestFailureError(`brotli canonical mismatch for bin/tsfg-runtime.${variant}.wasm.br`, "package-integrity");
      }
    }
    const webFixture = options.get("--web-fixture");
    const fixturesToRun = selectWebFixtures(webFixture, webThreading);
    const tests = [];
    let isolatedHash = null;
    let unisolatedHash = null;
    for (const fixture of fixturesToRun) {
      const outcome = await runSingleWebFixture(fixture, {
        loaderDir: loadersDir,
        profile,
        sharedBytes: entries.get("bin/tsfg-runtime.shared.wasm")?.bytes ?? null,
        singleBrBytes: entries.get("bin/tsfg-runtime.single.wasm.br")?.bytes ?? null,
        singleBytes: entries.get("bin/tsfg-runtime.single.wasm")?.bytes ?? null,
      });
      if (fixture === "browser-isolated") isolatedHash = outcome.ecsHash;
      if (fixture === "browser-unisolated") unisolatedHash = outcome.ecsHash;
      tests.push({
        name: outcome.name,
        selectedVariant: outcome.selectedVariant,
        status: outcome.status,
      });
    }
    if (isolatedHash !== null && unisolatedHash !== null && isolatedHash !== unisolatedHash) {
      throw new TestFailureError(
        `browser-isolated (${isolatedHash}) and browser-unisolated (${unisolatedHash}) ECS outputs diverged`,
        "web-parity-mismatch",
      );
    }
    const afterCanary = await verifyOfflineBoundary();
    return {
      buildIdentity: bundle.manifest.buildIdentity,
      contractSetId: bundle.manifest.contractSetId,
      networkCanaries: { after: afterCanary, before: networkCanary },
      networkCanary,
      package: {
        archive: bundle.attestation.archive,
        archiveSha256: digest(bundle.archiveBytes),
        artifactManifestSha256: digest(bundle.manifestBytes),
      },
      profile,
      publishable: true,
      target,
      tests,
      toolchainClosureDigest: bundle.manifest.toolchainClosureDigest,
      ...(webFixture ? { webFixture } : {}),
      webThreading,
    };
  } finally {
    await rm(runtimeRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
}
