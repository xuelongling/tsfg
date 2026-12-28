<!-- SPDX-License-Identifier: MIT -->

# tsfg.tmeta 1.6.0 (`.tmeta`)

`tsfg.tmeta` is the unified canonical metadata envelope consumed by the Zig
Runtime, ECS/Query scheduler, hot-reload controller, ECS schema migrator, and
developer tooling.

## Envelope & Integrity

- Canonical JCS JSON envelope + single LF (`\n`), max 8 MiB.
- Fields: `family` (`"tsfg.tmeta"`), `version` (`1`), `schemaHash`, `payload`,
  `payloadHash` (`sha256("tsfg.tmeta.v1\0" + exact payload UTF-8 bytes)`).

## Sections

1. **Target & Identity**: `target`, `triple`, `llvmDataLayout`, `abiHash`,
   `inputIdentity`, `contractSetId`.
2. **Components & Full Field Reflection (`components`, `types`, 1.1.0)**:
   - DataLayout-driven reflection entries for `@component`, `@value`, `struct`,
     and `@abi` types emitted by
     `compiler/core-ir/unified/bytecode/bc-encode-tbc.cpp` and projected into
     canonical envelopes by `tooling/tsfgc/pkg-tmeta-policy.zig`.
   - Each type record carries `id`, `name`, `kind`, `isComponent`,
     `componentId` (when `isComponent` is true), `isAbi`, `numericTypeId`,
     `size`, `stride`, `align`, `layoutHash`, `schemaHash`, and ordered
     `fields[]` entries (`name`, `type`, `offset`, `size`, `align`,
     `fieldIndex`, `readonly`, optional constant `defaultVal`).
   - Deterministic `reflectionDigest` (`sha256("tsfg.reflection.v1\0" +
     canonical reflection projection)`) satisfies Roadmap **RF-01** (identical
     digest across two independent build output directories; sensitive to any
     relevant source, type, field default, layout, query, or contract change).
   - Field diffs classify component evolution as `unchanged`, `added`,
     `removed`, `reordered`, `widened` (lossless widening across `i8`/`i16`/
     `i32`/`u8`/`u16`/`u32`/`f32` to wider integer or floating types), or
     `incompatible_type` (fail-closed rejection before ECS column migration).
3. **Query Access Sets (`queries`)**: Static `Read<T>` / `Write<T>` access sets,
   conflict graph edges, and exact binding to `tsfg.query-tmeta` v2 digests.
4. **Hot-Reload Published Call Contracts (`functions`)**: Stable `FunctionId`,
   `signatureHash`, `effectHash` (fixed published upper bound per ADR-0018),
   `captureLayoutHash`, and `staticSchemaHash`. Contains no raw code addresses.
5. **Multi-Target Function Entry & ISA Kernel Models (`1.2.0` / `1.3.0`)**:
   - Supports `windows-x86_64-msvc`, `linux-x86_64-gnu`, `wasm32-web`,
     `linux-aarch64-gnu`, `macos-arm64`, `android-arm64`, `ios-arm64`, and
     `ios-arm64-sim`.
   - `aarch64` uses 64-bit `code_pointer` function entries and the single-ISA
     `arm64_neon` 128-bit NEON kernel model (`_neon` suffix, `cpuidDispatch:
     false`, `fmaAllowed: false`), mirroring `wasm_simd128` rather than x86-64
     `_v2`/`_avx2` runtime multi-versioning.
6. **Coroutines Reflection & `fixed_blob` Field Kind (`1.4.0`, ECP 2026-0017)**:
   - Optional `coroutines[]` reflection section records each lowered stackless
     coroutine (`coroLayoutHash`, `isValueCoroutine`, `stateCount`, `stepFnId`,
     and `suspendPoints[]` with `stateId` in `1..65531`, `anchorKey`, and
     `liveSlots[]` containing `{ name, slotOffset, type }`). When present,
     `coroutines` is included canonically inside `payload` and in the RF-01
     `reflectionDigest` projection.
   - Reserved coroutine state constants: `0` (Created), `1..65531` (Suspended),
     `65532` (Running / re-entrancy guard), `65533` (Cancelled), `65534`
     (Completed), `65535` (Faulted).
   - `tooling/tsfgc/pkg-tmeta-coroutines.zig` validates uniqueness/bounds and
     classifies quiescent hot-reload transitions as `tier1_inplace`,
     `tier2_migrate`, or `tier3_incompatible`.
   - `fixed_blob` classifies ECS SoA byte-slab columns backing
     `FixedArray<T, N>` fields exceeding `32` scalar leaves and unboxed
     `@value` tagged-union payloads (`1 <= N <= 65536`).
7. **Function-Level Semantic Hashes & Unboxed Entrypoints (`functionHashes`, `1.5.0`, ECP 2026-0019)**:
   - Optional `functionHashes[]` reflection section records normalized 64-bit
     `semanticHash` digests and optional `__tsfg_ub_*` bridge descriptors per
     R05 bytecode payload function: required `fnIndex` (unique non-negative
     integer), `name` (non-empty string), and `semanticHash` (16 lowercase hex
     chars, `^[0-9a-f]{16}$`); optional `unboxedSymbol` (non-empty string),
     `scalarArgCount` (non-negative integer), `vregArgCount` (non-negative
     integer), and `vregRetSlots` (`0`, `1`, or `4`).
   - Ordered canonically by `fnIndex` ascending. When present and non-empty,
     `functionHashes` is included in `payload` and in the RF-01
     `reflectionDigest` projection (`{abiHash,components,[coroutines],[functionHashes],functions,queries,target,types}`).
   - `compiler/protocols.mjs`, `runtime/protocols.zig`, and
     `tooling/tsfgc/pkg-tmeta-policy.zig` validate all fields fail-closed while
     leaving `tsfg.r05-bytecode` `3.1.0`, `tsfg.hir` `0.15.0`, and `tsfg.abi`
     `1.4.0` unchanged.
8. **GPU Compute v3, Deterministic `Accumulate<C>`, and DOD Layouts (`1.6.0`, ECP 2026-0020)**:
   - Optional `gpuKernels[]` records `KernelLayoutSpec` entries sorted by
     `name` ascending: `name` (unique non-empty string), `workgroupSize`
     (3-element positive integer array `[x, y, z]`), `pushConstantBytes`
     (`0..128`), `usesSubgroups` (boolean), `indirectDispatch` (boolean),
     `webgpuMegaBuffer` (boolean), and `bindings[]` sorted by `binding`
     ascending (`binding`, `name`, `kind`, `access`, `isBindless`,
     `nonUniformIndex`). Supported binding kinds are `storage_buffer`,
     `uniform_buffer`, `sampled_texture_2d`, `storage_texture_2d`, `sampler`,
     `bindless_buffer_array`, and `bindless_texture_2d_array`; access modes are
     `readonly`, `writeonly`, and `readwrite`. Raw 64-bit BDA pointer bindings
     are forbidden.
   - Optional `accumulateQueries[]` records deterministic `Accumulate<C>`
     system parameters sorted by `(systemName, compName, fieldName, opKind)`:
     non-empty `systemName`, `compName`, `fieldName`, and `opKind` in
     `{add, and, max, min, mul, or, sub, xor}`.
   - Optional `dodLayouts[]` records DataLayout reflection for IDE Inlay Hints
     and `@stage` topology sorted by unique `typeName` ascending: `typeName`,
     `kind` in `{abi_struct, component, coroutine, struct, value}`, `byteSize`
     (non-negative integer), `alignment` (positive power-of-two integer),
     `paddingBytes` (non-negative integer `<= byteSize`), and `soaCols`
     (non-negative integer).
   - Empty optional arrays are omitted canonically. When present and non-empty,
     these sections enter `payload` and the RF-01 `reflectionDigest`
     projection (`{abiHash,[accumulateQueries],components,[coroutines],[dodLayouts],[functionHashes],functions,[gpuKernels],queries,target,types}`).
   - `tooling/tsfgc/pkg-tmeta-policy.zig` normalizes legacy Core IR
     `tsfg.unified-tmeta` `gpuKernels` entries (scalar `workgroupSize` and
     `addressSpace` tags) into canonical `1.6.0` form while validating
     canonical envelopes fail-closed across JS and Zig.
