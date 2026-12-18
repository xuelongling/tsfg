<!-- SPDX-License-Identifier: MIT -->

# `tsfg.r05-bytecode` 3.1.0 (`TSFGR05B`) Verified Bytecode & `.tprof` Profile Contract

`tsfg.r05-bytecode` defines the binary register-VM module format (`TSFGR05B`,
format versions `1`, `2`, and `3`) emitted by
`compiler/core-ir/unified/bytecode/bc-encode-tbc.cpp:emitUnifiedBytecode`,
optionally PGO-rewritten offline by `tooling/tsfgc/cmd-optimize-tbc.zig`, and
statically verified before execution by
`runtime/tsfg-bytecode.zig:verifyAndPredecode`, together with the companion
deterministic `.tprof` (`TSFGTPRF` v1) bytecode PGO profile artifact.

## `TSFGR05B` Binary Framing

- Bytes `0..8`: ASCII magic `TSFGR05B`
- Bytes `8..12`: Little-endian `u32` format version (`1`, `2`, or `3`; v2 adds
  lossless UTF-16 string pool; v3 adds value-plane `ScratchSpan`/`Vec`/`Byte`,
  accurate `refRegMask`, PGO guards/macros, and `vcol_*` SIMD column opcodes)
- Bytes `12..16`: Little-endian `u32` total byte size (exact match enforced,
  trailing bytes rejected)
- Bytes `16..48`: 32-byte SHA-256 digest of payload bytes `[48..totalBytes)`
- Bytes `48..`: Module identity (`module_id`, `abi_hash`, `static_schema_hash`,
  `code_version`), globals/capabilities/f64/UTF-16 string pools, verified
  functions (entry fuel at `pc = 0`, 3-color DFS fuel-stripped CFG acyclicity,
  valid jump targets, exception handler table, 20-byte fixed disk instructions,
  and strictly ascending `TSFGDBG1` debug line tables). Internal predecoded
  superinstructions (`200..212`) are strictly rejected on disk.

## Three-Plane SoA Register File & Budget Hoisting (ECP 2026-0014 `N1`)

- `FnCompiler` separates scalar and managed-reference temporary register banks
  and emits an accurate fixed-point `refRegMask` (`0` for pure-scalar frames).
- `runtime/vm/predecode.zig` derives per-function `may_hold_ref` (512-bit
  static bitset), `is_pure_scalar_frame`, and per-basic-block `block_phys_cost`.
- `VmRegFile` (`runtime/vm/reg-file.zig`) stores three contiguous planes:
  `scalars: []align(16) u64` (8 B/slot), `refs: []?*GcObject` (8 B/slot), and
  `tags: []ValTag` (1 B/slot). Pure-scalar frames skip `GenGc` root scanning in
  O(1); hot loops elide per-instruction `ColdSideTable.origPcAt` lookups and
  check `phys_ops` per basic block, deoptimizing seamlessly to `unfused_stream`
  for exact `instructions_executed`, `r01-t-fuel`, and `TSFGDBG1` parity.

## PGO Guards, `W^X` Macro Bank & `vcol_*` SIMD Opcodes (`174..195`)

1. **PGO Monomorphic Guards (`174..175`)**:
   - `174` (`guard_fn_id`): `dst=deopt_pc`, `a=reg`, `b=GuardFnMode` (`0`
     `closure_fn_id`, `1` `val_tag`, `2` `vtable_type_id`), `imm32=expected`.
   - `175` (`guard_shape`): `dst=deopt_pc`, `a=obj_reg`, `b=min_fields`,
     `imm32=expected_type_id`.
   - Guard misses immediately deoptimize to `unfused_stream` at the exact
     original PC; repeated misses past the anti-thrash threshold (default `8`)
     latch a sticky cold bit to prevent thrashing.
2. **64 Pre-Baked `W^X` Macro Opcodes (`176..183`, `sub = imm32 & 7`)**:
   - `176` `macro_arith_i32`, `177` `macro_arith_f32`, `178` `macro_arith_f64`,
     `179` `macro_vec_math`, `180` `macro_branch_loop`, `181` `macro_field_ic`,
     `182` `macro_array_span`, `183` `macro_soa_ecs`.
   - All floating-point macros execute in `@setFloatMode(.strict)` with
     two-step non-FMA rounding and Canonical Quiet NaN normalization.
3. **ECS Chunk Length & Dual-ISA `vcol_*` Column SIMD (`184..195`)**:
   - `184` (`ecs_chunk_len`): `dst=out_reg`, `a=chunk_ctx_reg`, `b=0`,
     `imm32=0`.
   - `185` `vcol_add_f32`, `186` `vcol_sub_f32`, `187` `vcol_mul_f32`,
     `188` `vcol_div_f32`, `189` `vcol_mul_add_f32`, `190` `vcol_scale_add_f32`,
     `191` `vcol_add_i32`, `192` `vcol_sub_i32`, `193` `vcol_mul_i32`,
     `194` `vcol_div_i32`, `195` `vcol_add_f64`.
   - Encoding (`185..195`): `dst = (dst_col[5:0] | dst_field[11:6] |
     defer_fuel[12])`, `a = chunk_ctx_reg`, `b = scalar_reg_or_0xFFFF`,
     `imm32 = (a_col[5:0] | a_field[11:6] | b_col[21:16] | b_field[27:22])`.
   - Invariants: operates on 16-byte-aligned `DynamicColumn.field_buffers`
     (`x86-64-v2` 4-wide / `avx2` 8-wide via `isa_dispatch.activeIsa()`),
     traps `r01-t-borrow-conflict` on read-only columns, enforces strict
     non-FMA two-step rounding + Canonical Quiet NaN (`0x7fc00000` /
     `0x7ff8000000000000`), preserves exact first-trap row order on integer
     division, and debits exact `N + 1` Semantic Fuel per chunk.

## `.tprof` (`TSFGTPRF` v1) Deterministic PGO Profile Format

- Fixed 116-byte header (`runtime/vm/profiler-pgo.zig`, max `16 MiB`):
  - `magic` (`"TSFGTPRF"`, 8B), `version` (`u32 = 1`), `flags` (`u32 = 0`),
    `total_bytes` (`u32`), `module_sha256` (32B), `module_id` (32B),
    `payload_sha256` (32B).
- Sorted canonical payload: `total_samples` (`u64`), `fn_count` (`u32`),
  ascending `fn_idx` records with ascending `pc` samples (`hot_pc=0`,
  `branch=1`, `call_target=2`, `field_shape=3`, `operand_tag=4`, `ecs_col=5`).
- Fail-closed decoder rejects truncated, corrupted, trailing-garbage, or
  module-fingerprint-mismatched profiles.
