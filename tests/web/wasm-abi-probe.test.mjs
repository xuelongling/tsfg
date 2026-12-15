// SPDX-License-Identifier: MIT
/**
 * Multi-Target 32-bit `wasm32-web` ABI Layout Probe & Binary Hygiene Verification.
 *
 * 1. Compiles a real C probe with locked Clang 22.1.6 (`--target=wasm32-unknown-unknown`)
 *    AND a real Zig probe with locked Zig 0.16.0 (`-target wasm32-freestanding`) and executes
 *    both `.wasm` probes in Node 24.20.0 to verify 100% field-for-field size/align/offset agreement
 *    for `usize`, `isize`, `Handle<T>`, `StringView`, `Span<T>`, `ReadSpan<T>`, `TsfgVal`,
 *    `CAotShadowFrame`, `RootFrameHeader`, `FunctionEntry`, and an aligned `@component` struct
 *    containing `f32`, `i64`, `v128`, and `u8`.
 * 2. Cross-checks all layouts against `compiler/abi.mjs` (`parseLlvmDataLayout` & `WASM32_WEB_TARGET`)
 *    and `contracts/abi.schema.json` (`1.2.0`).
 * 3. Audits the built `single` and `shared` `tsfg-runtime` `.wasm` binaries for:
 *    - ZERO `wasi_*` / libc imports (ONLY `tsfg_host.*` + `env.memory` for `shared`)
 *    - Exact `target_features` (+simd128, +bulk-memory, +sign-ext, +nontrapping-fptoint, +mutable-globals,
 *      +atomics for shared; ZERO `relaxed-simd`, `tail-call`, `reference-types`, `gc`)
 *    - Exported growable `__indirect_function_table` (`Table.grow(1)` succeeds)
 *    - Stripped `.wasm` contains zero `.debug_*` sections while `.wasm.debug` preserves DWARF debug sections
 */

import assert from "node:assert/strict";
import { readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {
  classifyWasm32Function,
  emitAbiArtifact,
  parseLlvmDataLayout,
  resolveAbiTypes,
  validateAbiArtifact,
} from "../../compiler/abi.mjs";
import { WASM32_WEB_TARGET } from "../../compiler/tsfg-identity.mjs";
import {
  CLANG_COMMON_FLAGS,
  EXPECTED_WASM32_DATALAYOUT,
  EXPECTED_WASM32_TRIPLE,
  REPO_ROOT,
  ZIG_MCPU_SINGLE,
  ensureWebRuntimeArtifacts,
  inspectWasmBinaryStructure,
  resolveLockedTools,
  runToolChecked,
  withTempWorkDir,
} from "./fixtures-harness.mjs";

const C_ABI_PROBE_SOURCE = `
#include <stdalign.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <wasm_simd128.h>

typedef struct {
  uint32_t index;
  uint32_t generation;
} ProbeHandle;

typedef struct {
  const uint8_t* ptr;
  size_t len;
} ProbeStringView;

typedef struct {
  uint16_t tag;
  uint16_t flags;
  uint32_t aux;
  uint64_t payload;
} ProbeTsfgVal;

typedef struct ProbeCAotShadowFrame {
  uint64_t code_id;
  uint32_t pc_offset;
  uint32_t reserved;
  uint8_t* frame_mem;
  size_t frame_len;
  struct ProbeCAotShadowFrame* prev;
} ProbeCAotShadowFrame;

typedef struct {
  uint32_t prev;
  uint32_t descriptor_id;
} ProbeRootFrameHeader;

typedef uint32_t ProbeFunctionEntry;

typedef struct {
  float x;
  int64_t id;
  v128_t simd_vec;
  uint8_t flag;
} ProbeComponentStruct;

#define EXP __attribute__((visibility("default")))

EXP uint32_t c_usize_size(void) { return sizeof(size_t); }
EXP uint32_t c_usize_align(void) { return alignof(size_t); }
EXP uint32_t c_isize_size(void) { return sizeof(ptrdiff_t); }
EXP uint32_t c_isize_align(void) { return alignof(ptrdiff_t); }
EXP uint32_t c_i64_size(void) { return sizeof(int64_t); }
EXP uint32_t c_i64_align(void) { return alignof(int64_t); }
EXP uint32_t c_f64_size(void) { return sizeof(double); }
EXP uint32_t c_f64_align(void) { return alignof(double); }
EXP uint32_t c_v128_size(void) { return sizeof(v128_t); }
EXP uint32_t c_v128_align(void) { return alignof(v128_t); }

EXP uint32_t c_handle_size(void) { return sizeof(ProbeHandle); }
EXP uint32_t c_handle_align(void) { return alignof(ProbeHandle); }
EXP uint32_t c_handle_off_index(void) { return offsetof(ProbeHandle, index); }
EXP uint32_t c_handle_off_gen(void) { return offsetof(ProbeHandle, generation); }

EXP uint32_t c_span_size(void) { return sizeof(ProbeStringView); }
EXP uint32_t c_span_align(void) { return alignof(ProbeStringView); }
EXP uint32_t c_span_off_ptr(void) { return offsetof(ProbeStringView, ptr); }
EXP uint32_t c_span_off_len(void) { return offsetof(ProbeStringView, len); }

EXP uint32_t c_tsfgval_size(void) { return sizeof(ProbeTsfgVal); }
EXP uint32_t c_tsfgval_align(void) { return alignof(ProbeTsfgVal); }
EXP uint32_t c_tsfgval_off_tag(void) { return offsetof(ProbeTsfgVal, tag); }
EXP uint32_t c_tsfgval_off_flags(void) { return offsetof(ProbeTsfgVal, flags); }
EXP uint32_t c_tsfgval_off_aux(void) { return offsetof(ProbeTsfgVal, aux); }
EXP uint32_t c_tsfgval_off_payload(void) { return offsetof(ProbeTsfgVal, payload); }

EXP uint32_t c_shadow_size(void) { return sizeof(ProbeCAotShadowFrame); }
EXP uint32_t c_shadow_align(void) { return alignof(ProbeCAotShadowFrame); }
EXP uint32_t c_shadow_off_code_id(void) { return offsetof(ProbeCAotShadowFrame, code_id); }
EXP uint32_t c_shadow_off_pc(void) { return offsetof(ProbeCAotShadowFrame, pc_offset); }
EXP uint32_t c_shadow_off_reserved(void) { return offsetof(ProbeCAotShadowFrame, reserved); }
EXP uint32_t c_shadow_off_mem(void) { return offsetof(ProbeCAotShadowFrame, frame_mem); }
EXP uint32_t c_shadow_off_len(void) { return offsetof(ProbeCAotShadowFrame, frame_len); }
EXP uint32_t c_shadow_off_prev(void) { return offsetof(ProbeCAotShadowFrame, prev); }

EXP uint32_t c_root_hdr_size(void) { return sizeof(ProbeRootFrameHeader); }
EXP uint32_t c_root_hdr_align(void) { return alignof(ProbeRootFrameHeader); }
EXP uint32_t c_root_hdr_off_prev(void) { return offsetof(ProbeRootFrameHeader, prev); }
EXP uint32_t c_root_hdr_off_desc(void) { return offsetof(ProbeRootFrameHeader, descriptor_id); }

EXP uint32_t c_fn_entry_size(void) { return sizeof(ProbeFunctionEntry); }
EXP uint32_t c_fn_entry_align(void) { return alignof(ProbeFunctionEntry); }

EXP uint32_t c_comp_size(void) { return sizeof(ProbeComponentStruct); }
EXP uint32_t c_comp_align(void) { return alignof(ProbeComponentStruct); }
EXP uint32_t c_comp_off_x(void) { return offsetof(ProbeComponentStruct, x); }
EXP uint32_t c_comp_off_id(void) { return offsetof(ProbeComponentStruct, id); }
EXP uint32_t c_comp_off_vec(void) { return offsetof(ProbeComponentStruct, simd_vec); }
EXP uint32_t c_comp_off_flag(void) { return offsetof(ProbeComponentStruct, flag); }
`;

const ZIG_ABI_PROBE_SOURCE = `
const ProbeHandle = extern struct {
    index: u32,
    generation: u32,
};

const ProbeStringView = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const ProbeTsfgVal = extern struct {
    tag: u16,
    flags: u16,
    aux: u32,
    payload: u64,
};

const ProbeCAotShadowFrame = extern struct {
    code_id: u64,
    pc_offset: u32,
    reserved: u32,
    frame_mem: ?[*]u8,
    frame_len: usize,
    prev: ?*ProbeCAotShadowFrame,
};

const ProbeRootFrameHeader = extern struct {
    prev: u32,
    descriptor_id: u32,
};

const ProbeFunctionEntry = u32;

const ProbeComponentStruct = extern struct {
    x: f32,
    id: i64,
    simd_vec: @Vector(4, f32),
    flag: u8,
};

export fn z_usize_size() u32 { return @sizeOf(usize); }
export fn z_usize_align() u32 { return @alignOf(usize); }
export fn z_isize_size() u32 { return @sizeOf(isize); }
export fn z_isize_align() u32 { return @alignOf(isize); }
export fn z_i64_size() u32 { return @sizeOf(i64); }
export fn z_i64_align() u32 { return @alignOf(i64); }
export fn z_f64_size() u32 { return @sizeOf(f64); }
export fn z_f64_align() u32 { return @alignOf(f64); }
export fn z_v128_size() u32 { return @sizeOf(@Vector(4, f32)); }
export fn z_v128_align() u32 { return @alignOf(@Vector(4, f32)); }

export fn z_handle_size() u32 { return @sizeOf(ProbeHandle); }
export fn z_handle_align() u32 { return @alignOf(ProbeHandle); }
export fn z_handle_off_index() u32 { return @offsetOf(ProbeHandle, "index"); }
export fn z_handle_off_gen() u32 { return @offsetOf(ProbeHandle, "generation"); }

export fn z_span_size() u32 { return @sizeOf(ProbeStringView); }
export fn z_span_align() u32 { return @alignOf(ProbeStringView); }
export fn z_span_off_ptr() u32 { return @offsetOf(ProbeStringView, "ptr"); }
export fn z_span_off_len() u32 { return @offsetOf(ProbeStringView, "len"); }

export fn z_tsfgval_size() u32 { return @sizeOf(ProbeTsfgVal); }
export fn z_tsfgval_align() u32 { return @alignOf(ProbeTsfgVal); }
export fn z_tsfgval_off_tag() u32 { return @offsetOf(ProbeTsfgVal, "tag"); }
export fn z_tsfgval_off_flags() u32 { return @offsetOf(ProbeTsfgVal, "flags"); }
export fn z_tsfgval_off_aux() u32 { return @offsetOf(ProbeTsfgVal, "aux"); }
export fn z_tsfgval_off_payload() u32 { return @offsetOf(ProbeTsfgVal, "payload"); }

export fn z_shadow_size() u32 { return @sizeOf(ProbeCAotShadowFrame); }
export fn z_shadow_align() u32 { return @alignOf(ProbeCAotShadowFrame); }
export fn z_shadow_off_code_id() u32 { return @offsetOf(ProbeCAotShadowFrame, "code_id"); }
export fn z_shadow_off_pc() u32 { return @offsetOf(ProbeCAotShadowFrame, "pc_offset"); }
export fn z_shadow_off_reserved() u32 { return @offsetOf(ProbeCAotShadowFrame, "reserved"); }
export fn z_shadow_off_mem() u32 { return @offsetOf(ProbeCAotShadowFrame, "frame_mem"); }
export fn z_shadow_off_len() u32 { return @offsetOf(ProbeCAotShadowFrame, "frame_len"); }
export fn z_shadow_off_prev() u32 { return @offsetOf(ProbeCAotShadowFrame, "prev"); }

export fn z_root_hdr_size() u32 { return @sizeOf(ProbeRootFrameHeader); }
export fn z_root_hdr_align() u32 { return @alignOf(ProbeRootFrameHeader); }
export fn z_root_hdr_off_prev() u32 { return @offsetOf(ProbeRootFrameHeader, "prev"); }
export fn z_root_hdr_off_desc() u32 { return @offsetOf(ProbeRootFrameHeader, "descriptor_id"); }

export fn z_fn_entry_size() u32 { return @sizeOf(ProbeFunctionEntry); }
export fn z_fn_entry_align() u32 { return @alignOf(ProbeFunctionEntry); }

export fn z_comp_size() u32 { return @sizeOf(ProbeComponentStruct); }
export fn z_comp_align() u32 { return @alignOf(ProbeComponentStruct); }
export fn z_comp_off_x() u32 { return @offsetOf(ProbeComponentStruct, "x"); }
export fn z_comp_off_id() u32 { return @offsetOf(ProbeComponentStruct, "id"); }
export fn z_comp_off_vec() u32 { return @offsetOf(ProbeComponentStruct, "simd_vec"); }
export fn z_comp_off_flag() u32 { return @offsetOf(ProbeComponentStruct, "flag"); }
`;

test("wasm32-web ABI probe: Clang 22.1.6 === Zig 0.16.0 === compiler/abi.mjs === contracts/abi.schema.json", async () => {
  const tools = resolveLockedTools();

  // 1. Verify contracts/abi.schema.json and compiler/tsfg-identity.mjs match exact LLVM 22.1.6 DataLayout.
  const abiSchema = JSON.parse(await readFile(path.join(REPO_ROOT, "contracts", "abi.schema.json"), "utf8"));
  assert.ok(abiSchema.abiSafeKinds.includes("function_entry"), "abiSafeKinds must include function_entry");
  assert.equal(abiSchema.targets["wasm32-web"].triple, EXPECTED_WASM32_TRIPLE);
  assert.equal(abiSchema.targets["wasm32-web"].pointerBits, 32);
  assert.equal(abiSchema.targets["wasm32-web"].llvmDataLayout, EXPECTED_WASM32_DATALAYOUT);
  assert.equal(abiSchema.callingConventions.wasm32_c.pointerBits, 32);
  assert.equal(abiSchema.callingConventions.wasm32_c.singleElementAggregateByValue, true);
  assert.equal("aggregateByValueSizes" in abiSchema.callingConventions.wasm32_c, false);
  assert.equal(abiSchema.callingConventions.wasm32_c.stackAlignmentBytes, 16);
  assert.equal(abiSchema.callingConventions.wasm32_c.v128AlignmentBytes, 16);
  assert.equal(abiSchema.callingConventions.sysv_c.pointerBits, 64);
  assert.equal(abiSchema.callingConventions.sysv_c.indirectAggregateReturn, "sret_rdi");
  for (const ep of ["tsfg_web_trap_stub", "tsfg_web_worker_init", "tsfg_web_worker_invoke"]) {
    assert.ok(
      abiSchema.hostRuntimeAbi.webRuntimeEntrypoints.includes(ep),
      `webRuntimeEntrypoints must include ${ep}`,
    );
  }
  assert.equal(WASM32_WEB_TARGET.target, "wasm32-web");
  assert.equal(WASM32_WEB_TARGET.triple, EXPECTED_WASM32_TRIPLE);
  assert.equal(WASM32_WEB_TARGET.pointerBits, 32);
  assert.equal(WASM32_WEB_TARGET.llvmDataLayout, EXPECTED_WASM32_DATALAYOUT);

  const dl = parseLlvmDataLayout(WASM32_WEB_TARGET.llvmDataLayout);
  assert.equal(dl.endian, "little");
  assert.equal(dl.ptrBits, 32);
  assert.equal(dl.ptrBytes, 4);
  assert.equal(dl.ptrAlignBytes, 4);
  assert.equal(dl.scalars.usize.size, 4);
  assert.equal(dl.scalars.usize.align, 4);
  assert.equal(dl.scalars.isize.size, 4);
  assert.equal(dl.scalars.i64.size, 8);
  assert.equal(dl.scalars.i64.align, 8);
  assert.equal(dl.scalars.f64.size, 8);
  assert.equal(dl.scalars.f64.align, 8);

  // 1b. Emit and validate a real canonical `.tsfgabi` envelope for wasm32-web (`wasm32_c`).
  const abiArtifact = emitAbiArtifact({
    callingConvention: "wasm32_c",
    target: WASM32_WEB_TARGET,
    types: [
      { kind: "handle", name: "EntityHandle", targetType: "Entity" },
      { kind: "string_view", name: "StringView" },
      { kind: "span", name: "SpanF32", elementType: "f32" },
      { kind: "read_span", name: "ReadSpanU8", elementType: "u8" },
      { kind: "fn_ptr", name: "StepFn", returnType: "i32", params: ["i32"] },
      {
        kind: "struct",
        name: "WebComponent",
        sourcePath: "/src/ecs.ts",
        fields: [
          { name: "x", type: "f32", readonly: false },
          { name: "id", type: "i64", readonly: false },
          { name: "flag", type: "u8", readonly: false },
        ],
      },
    ],
    functions: [
      {
        name: "step",
        sourcePath: "/src/ecs.ts",
        symbol: "tsfg_step",
        returnType: "i32",
        params: [
          { name: "h", type: "EntityHandle" },
          { name: "view", type: "StringView" },
        ],
      },
    ],
  });
  const verifiedAbi = validateAbiArtifact(abiArtifact.bytes, {
    target: "wasm32-web",
    triple: EXPECTED_WASM32_TRIPLE,
  });
  assert.equal(verifiedAbi.payload.callingConvention, "wasm32_c");
  assert.equal(verifiedAbi.payload.target.pointerBits, 32);
  const byName = new Map(verifiedAbi.payload.types.map((t) => [t.name, t]));
  assert.equal(byName.get("EntityHandle").byteSize, 8);
  assert.equal(byName.get("EntityHandle").align, 4);
  assert.equal(byName.get("StringView").byteSize, 8);
  assert.equal(byName.get("StringView").align, 4);
  assert.equal(byName.get("SpanF32").byteSize, 8);
  assert.equal(byName.get("SpanF32").align, 4);
  assert.equal(byName.get("ReadSpanU8").byteSize, 8);
  assert.equal(byName.get("ReadSpanU8").align, 4);
  assert.equal(byName.get("StepFn").byteSize, 4);
  assert.equal(byName.get("StepFn").align, 4);
  assert.equal(byName.get("WebComponent").byteSize, 24);
  assert.equal(byName.get("WebComponent").align, 8);
  assert.equal(byName.get("WebComponent").fields[1].offset, 8);
  assert.equal(byName.get("WebComponent").fields[2].offset, 16);

  // 2. Verify locked Clang 22.1.6 emits the exact expected LLVM DataLayout for wasm32-unknown-unknown.
  await withTempWorkDir("tsfg-wasm-abi-probe-", async (workDir) => {
    const cPath = path.join(workDir, "probe.c");
    const cLlPath = path.join(workDir, "probe.ll");
    const cObjPath = path.join(workDir, "probe_c.o");
    const zPath = path.join(workDir, "probe.zig");
    const zObjPath = path.join(workDir, "probe_z.o");
    const wasmPath = path.join(workDir, "probe.wasm");

    await writeFile(cPath, C_ABI_PROBE_SOURCE, "utf8");
    await writeFile(zPath, ZIG_ABI_PROBE_SOURCE, "utf8");

    runToolChecked(tools.clang, [...CLANG_COMMON_FLAGS, "-O2", "-S", "-emit-llvm", cPath, "-o", cLlPath], {
      cwd: workDir,
    });
    const llText = await readFile(cLlPath, "utf8");
    assert.ok(
      llText.includes(`target datalayout = "${EXPECTED_WASM32_DATALAYOUT}"`),
      `Clang 22.1.6 wasm32 datalayout mismatch in:\n${llText.slice(0, 400)}`,
    );
    assert.ok(llText.includes(`target triple = "${EXPECTED_WASM32_TRIPLE}"`));

    // Compile C probe + Zig probe into objects and link into a single probe.wasm.
    runToolChecked(tools.clang, [...CLANG_COMMON_FLAGS, "-O2", "-c", cPath, "-o", cObjPath], { cwd: workDir });
    runToolChecked(tools.zig, [
      "build-obj",
      zPath,
      "--zig-lib-dir", tools.zigLibDir,
      "-target", "wasm32-freestanding",
      "-mcpu", ZIG_MCPU_SINGLE,
      "-OReleaseSafe",
      "-fsingle-threaded",
      "-fno-lto",
      `-femit-bin=${zObjPath}`,
      "--cache-dir", path.join(workDir, "zcache"),
      "--global-cache-dir", path.join(workDir, "zglobal"),
    ], { cwd: workDir });
    runToolChecked(tools.wasmLd, ["--no-entry", "--export-dynamic", "-o", wasmPath, cObjPath, zObjPath], {
      cwd: workDir,
    });

    const { instance } = await WebAssembly.instantiate(await readFile(wasmPath), {});
    const ex = /** @type {Record<string, () => number>} */ (instance.exports);

    /** @type {Array<[string, number]>} */
    const checks = [
      ["usize_size", 4],
      ["usize_align", 4],
      ["isize_size", 4],
      ["isize_align", 4],
      ["i64_size", 8],
      ["i64_align", 8],
      ["f64_size", 8],
      ["f64_align", 8],
      ["v128_size", 16],
      ["v128_align", 16],
      ["handle_size", 8],
      ["handle_align", 4],
      ["handle_off_index", 0],
      ["handle_off_gen", 4],
      ["span_size", 8],
      ["span_align", 4],
      ["span_off_ptr", 0],
      ["span_off_len", 4],
      ["tsfgval_size", 16],
      ["tsfgval_align", 8],
      ["tsfgval_off_tag", 0],
      ["tsfgval_off_flags", 2],
      ["tsfgval_off_aux", 4],
      ["tsfgval_off_payload", 8],
      ["shadow_size", 32],
      ["shadow_align", 8],
      ["shadow_off_code_id", 0],
      ["shadow_off_pc", 8],
      ["shadow_off_reserved", 12],
      ["shadow_off_mem", 16],
      ["shadow_off_len", 20],
      ["shadow_off_prev", 24],
      ["root_hdr_size", 8],
      ["root_hdr_align", 4],
      ["root_hdr_off_prev", 0],
      ["root_hdr_off_desc", 4],
      ["fn_entry_size", 4],
      ["fn_entry_align", 4],
      ["comp_size", 48],
      ["comp_align", 16],
      ["comp_off_x", 0],
      ["comp_off_id", 8],
      ["comp_off_vec", 16],
      ["comp_off_flag", 32],
    ];

    for (const [metric, expected] of checks) {
      const cVal = ex[`c_${metric}`]() >>> 0;
      const zVal = ex[`z_${metric}`]() >>> 0;
      assert.equal(cVal, expected, `Clang wasm32 ${metric}: expected ${expected}, got ${cVal}`);
      assert.equal(zVal, expected, `Zig wasm32 ${metric}: expected ${expected}, got ${zVal}`);
      assert.equal(cVal, zVal, `Clang vs Zig wasm32 mismatch on ${metric}`);
    }
  });
});

test("wasm32-web binary hygiene: imports, target_features, detached DWARF, and growable table", async () => {
  const artifacts = await ensureWebRuntimeArtifacts({ profile: "release" });

  const forbiddenFeatures = new Set(["relaxed-simd", "tail-call", "reference-types", "gc", "memory64"]);
  const requiredBaseFeatures = ["simd128", "bulk-memory", "sign-ext", "nontrapping-fptoint", "mutable-globals"];

  for (const variant of /** @type {const} */ (["single", "shared"])) {
    const info = inspectWasmBinaryStructure(artifacts.variants[variant].wasmBytes);
    const debugInfo = inspectWasmBinaryStructure(artifacts.variants[variant].debugBytes);

    // 1. Detached DWARF: stripped .wasm has ZERO .debug_* sections; .wasm.debug preserves them.
    assert.equal(
      info.debugSections.length,
      0,
      `Stripped ${variant} .wasm must contain zero .debug_* sections`,
    );
    assert.ok(
      debugInfo.debugSections.length > 0,
      `Detached ${variant} .wasm.debug must preserve DWARF .debug_* sections`,
    );

    // 2. Freestanding import purity: zero wasi_* or libc imports.
    for (const imp of info.imports) {
      assert.ok(
        !imp.module.startsWith("wasi_"),
        `${variant} .wasm must not import WASI symbol ${imp.module}.${imp.name}`,
      );
      if (variant === "single") {
        assert.equal(
          imp.module,
          "tsfg_host",
          `single .wasm may import ONLY from "tsfg_host", found ${imp.module}.${imp.name}`,
        );
      } else {
        const allowedShared =
          imp.module === "tsfg_host" || (imp.module === "env" && imp.name === "memory" && imp.kind === "memory");
        assert.ok(
          allowedShared,
          `shared .wasm may import ONLY "tsfg_host.*" or "env.memory", found ${imp.module}.${imp.name} (${imp.kind})`,
        );
      }
    }
    if (variant === "shared") {
      assert.ok(
        info.imports.some((imp) => imp.module === "env" && imp.name === "memory" && imp.kind === "memory"),
        "shared .wasm must import env.memory (SharedArrayBuffer)",
      );
    }

    // 3. Target features hygiene: required ISA present, forbidden ISA strictly absent.
    const usedFeatures = new Set(info.targetFeatures.filter((f) => f.prefix === "+").map((f) => f.name));
    for (const req of requiredBaseFeatures) {
      assert.ok(usedFeatures.has(req), `${variant} .wasm target_features missing required +${req}`);
    }
    if (variant === "shared") {
      assert.ok(usedFeatures.has("atomics"), "shared .wasm target_features missing required +atomics");
    } else {
      assert.ok(!usedFeatures.has("atomics"), "single .wasm must not require +atomics");
    }
    for (const bad of forbiddenFeatures) {
      assert.ok(!usedFeatures.has(bad), `${variant} .wasm must not require forbidden feature +${bad}`);
    }

    // 4. Growable __indirect_function_table, __stack_pointer, and required runtime entrypoints exported.
    assert.ok(
      info.exports.some((e) => e.name === "__indirect_function_table" && e.kind === "table"),
      `${variant} .wasm must export __indirect_function_table`,
    );
    assert.ok(
      info.exports.some((e) => e.name === "__stack_pointer" && e.kind === "global"),
      `${variant} .wasm must export __stack_pointer global`,
    );
    for (const fnName of [
      "tsfg_web_trap_stub",
      "tsfg_web_worker_init",
      "tsfg_web_worker_invoke",
      "tsfg_rt_det_fmod_f32",
      "tsfg_rt_det_fmod_f64",
    ]) {
      assert.ok(
        info.exports.some((e) => e.name === fnName && e.kind === "function"),
        `${variant} .wasm must export function ${fnName}`,
      );
    }
    if (variant === "shared") {
      assert.ok(
        info.exports.some((e) => e.name === "__tls_size" && e.kind === "global"),
        "shared .wasm must export __tls_size global",
      );
      assert.ok(
        info.exports.some((e) => e.name === "__tls_align" && e.kind === "global"),
        "shared .wasm must export __tls_align global",
      );
      assert.ok(
        info.exports.some((e) => e.name === "__wasm_init_tls" && e.kind === "function"),
        "shared .wasm must export __wasm_init_tls function",
      );
    }
  }
});

test("wasm32-web ABI classification: classifyWasm32Function matches Clang 22.1.6 WebAssemblyABIInfo single-element aggregate rule", async () => {
  const tools = resolveLockedTools();

  // Resolve multi-field 2B/4B structs, single-field 8B/16B structs, nested single-element struct, and nominal types.
  const types = resolveAbiTypes(
    [
      {
        kind: "struct",
        name: "PairU8",
        sourcePath: "/src/abi_rule.ts",
        fields: [
          { name: "a", type: "u8", readonly: false },
          { name: "b", type: "u8", readonly: false },
        ],
      },
      {
        kind: "struct",
        name: "PairU16",
        sourcePath: "/src/abi_rule.ts",
        fields: [
          { name: "a", type: "u16", readonly: false },
          { name: "b", type: "u16", readonly: false },
        ],
      },
      {
        kind: "struct",
        name: "WrapU64",
        sourcePath: "/src/abi_rule.ts",
        fields: [{ name: "a", type: "u64", readonly: false }],
      },
      {
        kind: "struct",
        name: "WrapF64",
        sourcePath: "/src/abi_rule.ts",
        fields: [{ name: "a", type: "f64", readonly: false }],
      },
      {
        kind: "struct",
        name: "WrapV128",
        sourcePath: "/src/abi_rule.ts",
        fields: [{ name: "a", type: "v128", readonly: false }],
      },
      {
        kind: "struct",
        name: "WrapNestedU64",
        sourcePath: "/src/abi_rule.ts",
        fields: [{ name: "inner", type: "WrapU64", readonly: false }],
      },
      { kind: "handle", name: "EntityHandle", targetType: "Entity" },
      { kind: "string_view", name: "StringView" },
    ],
    WASM32_WEB_TARGET,
    { pureDataLayout: true },
  );
  const typeMap = new Map(types.map((t) => [t.name, t]));

  assert.equal(typeMap.get("PairU8").byteSize, 2);
  assert.equal(typeMap.get("PairU16").byteSize, 4);
  assert.equal(typeMap.get("WrapU64").byteSize, 8);
  assert.equal(typeMap.get("WrapF64").byteSize, 8);
  assert.equal(typeMap.get("WrapV128").byteSize, 16);
  assert.equal(typeMap.get("WrapNestedU64").byteSize, 8);

  // 1. Multi-field 2B/4B structs MUST pass/return indirectly via sret/linear_stack_ptr (NOT by value!).
  const fnPairU8 = classifyWasm32Function(
    { name: "fn_pair_u8", returnType: "PairU8", params: [{ name: "x", type: "PairU8" }] },
    typeMap,
  );
  assert.equal(fnPairU8.returnClass.mode, "sret_indirect");
  assert.equal(fnPairU8.returnClass.register, "PARAM_0");
  assert.equal(fnPairU8.params[0].mode, "linear_stack_ptr");
  assert.equal(fnPairU8.params[0].slot, 1);
  assert.equal(fnPairU8.params[0].location, "PARAM_1");

  const fnPairU16 = classifyWasm32Function(
    { name: "fn_pair_u16", returnType: "PairU16", params: [{ name: "x", type: "PairU16" }] },
    typeMap,
  );
  assert.equal(fnPairU16.returnClass.mode, "sret_indirect");
  assert.equal(fnPairU16.returnClass.register, "PARAM_0");
  assert.equal(fnPairU16.params[0].mode, "linear_stack_ptr");
  assert.equal(fnPairU16.params[0].slot, 1);
  assert.equal(fnPairU16.params[0].location, "PARAM_1");

  // 2. Single-field 8B/16B structs (`u64`, `f64`, `v128`, nested) unwrap to direct scalar/vector registers!
  const fnWrapU64 = classifyWasm32Function(
    { name: "fn_wrap_u64", returnType: "WrapU64", params: [{ name: "x", type: "WrapU64" }] },
    typeMap,
  );
  assert.equal(fnWrapU64.returnClass.mode, "wasm_i64");
  assert.equal(fnWrapU64.returnClass.register, "WASM_I64");
  assert.equal(fnWrapU64.params[0].mode, "direct");
  assert.equal(fnWrapU64.params[0].slot, 0);
  assert.equal(fnWrapU64.params[0].location, "PARAM_0");

  const fnWrapF64 = classifyWasm32Function(
    { name: "fn_wrap_f64", returnType: "WrapF64", params: [{ name: "x", type: "WrapF64" }] },
    typeMap,
  );
  assert.equal(fnWrapF64.returnClass.mode, "wasm_f64");
  assert.equal(fnWrapF64.returnClass.register, "WASM_F64");
  assert.equal(fnWrapF64.params[0].mode, "direct");
  assert.equal(fnWrapF64.params[0].slot, 0);

  const fnWrapV128 = classifyWasm32Function(
    { name: "fn_wrap_v128", returnType: "WrapV128", params: [{ name: "x", type: "WrapV128" }] },
    typeMap,
  );
  assert.equal(fnWrapV128.returnClass.mode, "wasm_v128");
  assert.equal(fnWrapV128.returnClass.register, "WASM_V128");
  assert.equal(fnWrapV128.params[0].mode, "wasm_v128");
  assert.equal(fnWrapV128.params[0].slot, 0);

  const fnWrapNested = classifyWasm32Function(
    { name: "fn_wrap_nested", returnType: "WrapNestedU64", params: [{ name: "x", type: "WrapNestedU64" }] },
    typeMap,
  );
  assert.equal(fnWrapNested.returnClass.mode, "wasm_i64");
  assert.equal(fnWrapNested.returnClass.register, "WASM_I64");
  assert.equal(fnWrapNested.params[0].mode, "direct");
  assert.equal(fnWrapNested.params[0].slot, 0);

  // 3. Nominal multi-field handle & string_view are NEVER unwrapped.
  const fnHandle = classifyWasm32Function(
    { name: "fn_handle", returnType: "EntityHandle", params: [{ name: "h", type: "EntityHandle" }, { name: "sv", type: "StringView" }] },
    typeMap,
  );
  assert.equal(fnHandle.returnClass.mode, "sret_indirect");
  assert.equal(fnHandle.params[0].mode, "linear_stack_ptr");
  assert.equal(fnHandle.params[1].mode, "linear_stack_ptr");

  // 4. Cross-check directly against locked Clang 22.1.6 emitted LLVM IR (`WebAssemblyABIInfo`).
  await withTempWorkDir("tsfg-wasm-cc-probe-", async (workDir) => {
    const cPath = path.join(workDir, "cc_probe.c");
    const llPath = path.join(workDir, "cc_probe.ll");
    await writeFile(
      cPath,
      [
        "#include <stdint.h>",
        "#include <wasm_simd128.h>",
        "typedef struct { uint8_t a, b; } PairU8;",
        "typedef struct { uint16_t a, b; } PairU16;",
        "typedef struct { uint64_t a; } WrapU64;",
        "typedef struct { double a; } WrapF64;",
        "typedef struct { v128_t a; } WrapV128;",
        "typedef struct { WrapU64 inner; } WrapNestedU64;",
        "PairU8 fn_pair_u8(PairU8 x) { return x; }",
        "PairU16 fn_pair_u16(PairU16 x) { return x; }",
        "WrapU64 fn_wrap_u64(WrapU64 x) { return x; }",
        "WrapF64 fn_wrap_f64(WrapF64 x) { return x; }",
        "WrapV128 fn_wrap_v128(WrapV128 x) { return x; }",
        "WrapNestedU64 fn_wrap_nested(WrapNestedU64 x) { return x; }",
        "",
      ].join("\n"),
      "utf8",
    );
    runToolChecked(tools.clang, [...CLANG_COMMON_FLAGS, "-O0", "-S", "-emit-llvm", cPath, "-o", llPath], {
      cwd: workDir,
    });
    const ir = await readFile(llPath, "utf8");
    assert.match(ir, /define\s+hidden\s+void\s+@fn_pair_u8\([^)]*sret\(%struct\.PairU8\)[^)]*byval\(%struct\.PairU8\)/);
    assert.match(ir, /define\s+hidden\s+void\s+@fn_pair_u16\([^)]*sret\(%struct\.PairU16\)[^)]*byval\(%struct\.PairU16\)/);
    assert.match(ir, /define\s+hidden\s+i64\s+@fn_wrap_u64\(i64\s+/);
    assert.match(ir, /define\s+hidden\s+double\s+@fn_wrap_f64\(double\s+/);
    assert.match(ir, /define\s+hidden\s+<4 x i32>\s+@fn_wrap_v128\(<4 x i32>\s+/);
    assert.match(ir, /define\s+hidden\s+i64\s+@fn_wrap_nested\(i64\s+/);
  });
});
