<!-- SPDX-License-Identifier: MIT -->

# Phase 3 / Wave P4-3: `VersionedCodec<T>`, Full-Domain `bindgen` & Render Bridge

- **Parent Plan**: [../plan.md](../plan.md)
- **Tracker**: [../progress.md](../progress.md)
- **Contract Gate**: `ECP: none` (`0` diff under `contracts/**`, `TSFGR05B 3.1.0` opcodes `0..195` frozen)
- **Status**: Merged & verified (awaiting final audit)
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

- **Merged Commits (`ECP: none`, `0` `contracts/**` diff, `0` new disk opcodes in `TSFGR05B 3.1.0`)**:
  - `typescript` `dev`: `dd584e126aa6f7959da82ea50b68ee7753a19673` (`--no-ff` merge of `feat/p4-3a` @ `76c65e7b73eb13cf79ff0f1e5be36377c640570e`).
  - `tcfg` `dev`:
    - `1eb16985` (`--no-ff` merge of `feat/p4-3a` @ `a67aa5f212e887fc2de7496356dbb45ff73a1360`: `VersionedCodec<T>` `TSFGVC01` codec in Core IR & prelude).
    - `d81c3bc0` (`--no-ff` merge of `feat/p4-3b` @ `231d624a7306d49432164aafae93b0504ae35807`: full value-plane `bindgen` + Zig `0.17.1` & Rust `1.100.1` emitters).
    - `5b3f15b8` (`--no-ff` merge of `feat/p4-3c` @ `06f7cd569784e8b37ec4e58f1dd2b2f74adc8ae6`: zero-copy `tsfg_ecs_iter_component_columns_ro` & Godot 4 / UE5 C++20 bulk bridges).
- **Canonical Build & Full SDK Sync**:
  - Registered 8 new files in canonical single-line sorted RFC 8785 JCS `eng/build-inputs.json` (`482` entries, `109,793 B`, LF-only): `compiler/core-ir/unified/schema-codec-versioned{,-decode}.cpp`, `compiler/core-ir/unified/schema-codec-versioned{,-internal}.h`, `include/extras/tsfg_{godot4_multimesh,ue5_mass}_bridge.hpp`, and `tooling/tsfgc/bindgen-{rust,zig}.zig`.
  - Incrementally rebuilt `core-ir-unified` (`LLVMipo` refs `0`), `runtime` (`ReleaseSafe` + `ReleaseFast`), and `tooling/tsfgc`; synced canonical outputs, `<mlir-sdk>/bin/`, and `<sdk-root>/{bin,lib,include,include/extras,stdlib}` with `llvm-strip --strip-debug` on `<sdk-root>/lib/tsfg_runtime.lib` (`21,326,374 B` -> `5,702,124 B`); `SYNC_PAIRS=25 HASH_MISMATCH=0`.
  - Win64 PE baseline checks (`runtime-release-fast`): `tsfg-vm.exe` (`620,660` lines) `fma=0, avx=0`; `tsfg_runtime.dll` (`758,479` lines) `fma=0, avx=0`; `<sdk-root>/bin/tsfg_runtime.dll` imports `ntdll.dll` and `KERNEL32.dll` only.
  - Reclaimed worktrees `wt-p4-3a-ts`, `wt-p4-3a`, `wt-p4-3b`, `wt-p4-3c`, merged branches `feat/p4-3{a,b,c}`, and temporary staging directories `wt-p4-3a-{out,coreir,test}`.
- **Acceptance & Regression Gates**:
  - `tests/abi/p4-3-versioned-codec-and-bindgen-4lang.test.mjs`: `3/3` passed:
    1. `VersionedCodec<T>` (`TSFGVC01`): `V1 -> V2 -> V3`, direct `V1 -> V3`, `V3 -> V3` fast path, add/remove/reorder, `i8/i16 -> i32/i64`, `u16 -> u32/u64`, `f32 -> f64`, `fx32 -> fx64`, nested `@value` struct, `FixedArray`/`SmallVec`/`BitSet` grow+shrink, `@value` tagged union, and corrupt/truncated `r01-t-bounds` traps (`VM === Stencil === AOT`, `105.65s`).
    2. Full-domain `tsfgc bindgen --exports --compartment` (incl. `328 B` string-bearing `InputPoint`, empty-variant `Miss` union, `Handle<Entity>` contract generation, `Vec3f`/`Quatf`/`Mat4f`/`Fx32`/`FixedArray`/`SmallVec`/`BitSet`/`ReadSpan`/`Span`/`u8[]`) compiled strictly (`clang -std=c11 -Wall -Wextra -Werror`, `clang++ -std=c++20 -Wall -Wextra -Werror`, `zig 0.17.1`, `rustc 1.100.1 -D warnings` + negative `ReadSpan<'a, f32>` borrow-escape reject) and executed `500` `gc_stress` rounds per tier (`VM` + `AOT` on separate `TsfgEngineHandle` instances + `Compartment` `compStep`, `30.32s`).
    3. Standalone C++20 compile & `100,000`-entity ingest for `include/extras/tsfg_godot4_multimesh_bridge.hpp` and `include/extras/tsfg_ue5_mass_bridge.hpp` (`1` bulk submit each, `6.22s`).
  - `tests/devtools/module-graph-and-prelude-parity.test.mjs`: `3/3` passed (`1.92s`).
  - `tests/bindgen.test.mjs tests/bindgen-exports.test.mjs`: `3/3` passed (`11.09s`).
  - `runtime` `zig build test --summary all`: `17/17` steps succeeded, `2,104/2,104` executed + 2 cached suites (`0` fail, `0` leaks).
  - `tooling/tsfgc` `zig build test --summary all`: `4/4` steps succeeded, `75/75` passed (`0` fail, `0` leaks).
  - `tests/acceptance/surface/run-aot-diff.mjs`: `200/200 MATCH` (`DIFF 0 / AOT_ERR 0 / VM_ERR 0 / SKIP_REJECT 0`, `84.5s`).
  - `eng/ecp-gate.mjs` (`7a56a3bd..HEAD`, `ECP: none`): `status: "passed"`, `0` `contracts/**` diff.
- **Follow-Up Findings Logged (Out of P4-3 Scope)**:
  - Calling an AOT `hot-dll` on the same `TsfgEngineHandle` after running a VM tier + `tsfg_compartment_destroy` faults (`0xC0000005`, even with `gc_stress=0`); using a separate `TsfgEngineHandle` per tier passes cleanly.
  - Un-narrowed union field access (`v2.evt.dmg` without binding `const e2 = v2.evt` on `HealV2(amt: u32) | HitV2(dmg: i32)`) yields `TSFG_TAG_U32` (`11`) in AOT vs `TSFG_TAG_I32` (`3`) in VM, causing strict `!== 321` mismatch (reproduced on plain object literals independent of `VersionedCodec`).
