<!-- SPDX-License-Identifier: MIT -->

# Phase 3 / Wave P4-3: `VersionedCodec<T>`, Full-Domain `bindgen` & Render Bridge

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Pending
- **ROI Tier**: S+

## 1. Objectives & Deliverables

1. **Cross-Version Persistent Save Codec (`VersionedCodec<T>`)**:
   - Complement same-version raw `BinaryCodec<T>` with `VersionedCodec.encode<T>` / `VersionedCodec.decode<T>`.
   - Header embeds compact `schemaHash` and `(fieldId, wireKind)` micro-table.
   - When decoding an older `schemaHash`, reuse `.tmeta` evolution rules: direct read for matching name/type, lossless widening (e.g. `i16 -> i32`, `f32 -> f64`), `.tmeta` `defaultVal` backfill for added fields, and safe byte-width skip for removed fields.
2. **Full Value-Domain `tsfgc bindgen` + `--lang zig` / `--lang rust`**:
   - Expand `bindgen` (including `--exports`) to cover `Vec3f..Mat4f`, `Quatf`, `FixedArray<T, N>`, unboxed `@value` tagged unions (explicit `tag` enum + aligned `union` + `_Static_assert` offset checks in C/C++), `Handle<T>`, and `TsfgCompartmentHandle` sandboxed wrappers.
   - Add `--lang zig` generating idiomatic `extern struct` bindings.
   - Add `--lang rust` generating `#[repr(C)]` safe wrappers enforcing synchronous call-boundary lifetimes on borrowed `ReadSpan` slices.
3. **Engine Batched Transform Bridge (Godot 4 Stage B & Unreal 5)**:
   - Expose read-only contiguous 16 B-aligned Archetype `DynamicColumn` view iteration in runtime C headers so Godot 4 GDExtension (`MultiMesh`) and Unreal 5 (`InstancedStaticMesh`) submit tens of thousands of `Mat4f` / `Transform` columns in one batch per frame with zero per-entity script calls.

## 2. Red-Line Boundaries

- Zero external IDL dependencies (no Protobuf / FlatBuffers); `.ts` + `.tmeta` remain single source of truth.
- Zero GC allocations or background threads in column-view iteration.
- `0` diff under `contracts/**`; `0` new bytecode opcodes.

## 3. Acceptance Gates

- Construct a V1 -> V2 -> V3 save-file corpus (added, removed, reordered fields, `i16 -> i32` widening, nested `FixedArray`); `VersionedCodec.decode` restores 100% of fields losslessly with exact defaults.
- C99, C++20, Zig (`zig 0.17.1`), and Rust (`rustc 1.100.1` / `cargo 1.100.1`) generated `bindgen` host harnesses pass 500 `--gc-stress` rounds with zero dangling pointers.
- Batched transform column view smoke tests (including downstream `dong` compatibility check where applicable) pass with zero per-entity transform callbacks.
- `eng/ecp-gate.mjs` passes cleanly.

## 4. Verification Log

_Pending execution._
