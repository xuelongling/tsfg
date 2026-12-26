<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0017: P0–P1 Language Evolution — Stackless Coroutines, ECS v3, Value-Plane Closure, Rollback Math, and UGC Compartments

Status: accepted
Owner: @xuelongling
Affected boundaries: compatibility-window, contract-schema, durable-decision

## Context

`tsfg` (`dev` baseline `7c4c3604a4fd74e5536399de1021462ec66498cf`, Go frontend `d1019ecd3955e07a7079476cf9bb83328fbf2286`) has completed fixed-width scalars, explicit conversions, `withScratch` epoch arenas, `ReadSpan`/`Span` borrow safety (ADR-0020), 25 zero-FMA SIMD math operators (`Vec2f`..`Mat4f`), `ByteReader`/`ByteWriter`, flat Archetype ECS v2, Vulkan 1.3 SPIR-V compute, `FunctionCell` hot-reload, Ed25519-signed `.tpak` live patches, 9-target runtime builds, and `tsfg-vm` / `tsfg-aot` performance convergence.

Commercial game gameplay, deterministic rollback netcode, and sandboxed UGC/Mod hosting still encounter four structural gaps:

1. **Cross-frame temporal logic**: `function*`/`yield` and `async/await` are rejected, forcing skills, AI sequences, and scripted cutscenes into manual integer `switch` state machines.
2. **World topology and decoupled events**: ECS v2 provides linear `Query` iteration without conflict-tracked `O(1)` random `Handle<Entity>` lookups, entity relationship pairs (`ChildOf`/`PrefabOf`), double-buffered value-plane event buses, global singleton resources (`Res`/`ResMut`), or explicit stage ordering.
3. **Value-plane completeness and deterministic testing**: `@component`/`@value` records lack inline fixed arrays (`FixedArray<T, N>`), unboxed `@value` tagged unions, zero-reflection static codecs (`JsonCodec`/`BinaryCodec`), TypedArray views, and a first-class dual-tier test runner (`tsfgc test`).
4. **Determinism monetization and multi-tenant isolation**: Bit-exact `VM === AOT` execution and request termination (ADR-0017) are not yet packaged into paged CoW rollback snapshots, cross-platform deterministic transcendental/fixed-point math with inline PRNGs, `@net_sync` delta bit-packing, or per-compartment isolated `GenGc` sandboxes with capability allow-lists.

## Goals

1. **Stackless Frame-Driven Coroutines (Core IR Lowering, Zero New Opcodes)**:
   - Support standard TypeScript generator syntax (`function*`, `yield`, `yield*`) with built-in value tokens (`YieldWait`, `CoroStep<Y, R>`, `Coroutine<Y, R, N>`, `waitNextTick`, `waitTicks`, `waitFixedSeconds`, `waitSignal`, `waitTicksOrSignal`) in both managed heap form (with automatic `CompactObj8` 15-slot overflow fallback) and zero-GC `@coroutine @component` value-plane ECS form.
   - Lower coroutines uniformly in Core IR (`compiler/core-ir/unified/coro-lower.{h,cpp}`) to fixed-layout frame records (8 B header + `ref_slots[R]` + alignment-sorted `val_slots`) and synchronous `__coro_step_<fn>` functions reusing existing `TSFGR05B` opcodes `0..195` with zero changes to `contracts/tsfg-bytecode.schema.json`.
   - Enforce compile-time borrow, scratch-arena, ECS escape, GPU prohibition, value-plane purity, non-recursive `yield*` DAG, and `Map`/`Set` iteration allocation rules alongside wrap-safe `tickIfReady`, re-entrancy locking (`STATE_RUNNING = 65532` -> `TSFG_TRAP_BORROW_CONFLICT`), reverse-order `yield*` cancellation, `ownEnvLocal` closure-environment persistence, and three-tier `.tmeta` hot-reload recovery at quiescent frame boundaries.
2. **Topology & Event-Driven ECS v3**:
   - Add `Lookup<Read<T>>`/`Lookup<Write<T>>` with scheduler conflict edges and `12 B` paged `EntityRecord` lookup (`4,096` entities/page with per-page `dir_cow_epoch`), `Pair<Rel, Target>` with `@hierarchy_propagate(ChildOf)` depth bucketing, zero-allocation double-buffered `EventWriter<E>`/`EventReader<E>`, `@on_add`/`@on_remove` observers, `Res<T>`/`ResMut<T>`, `@stage` topological scheduling (`Stage.PreUpdate..Stage.ExportRender`), and `.tprefab` aligned bulk chunk loading.
3. **Value-Plane Closure & `tsfgc test`**:
   - Add `FixedArray<T, N>` (`1 <= N <= 65536`, scalar-flattened for `<= 32` leaves and `ComponentFieldKind.fixed_blob` above `32` leaves), unboxed `@value` tagged unions (separate `discriminant` column + `fixed_blob` payload, padding-insensitive equality), static monomorphized `JsonCodec`/`BinaryCodec`, controlled TypedArray views (`Uint8ArrayView`, `Int32ArrayView`, `Float32ArrayView`), and `tsfgc test` (`@test`, `@test_dual_tier`, `@max_fuel`, `@max_alloc_bytes`, `@property_test`).
4. **Rollback Netcode, Cross-Platform Math & UGC Compartments**:
   - Add chunk-granular CoW `world.snapshot()`/`restore()`/`stateHash()` guarded by `@rollback_safe` (`r10-rollback-global-mutation`), `runtime/core/det-math.zig` strict zero-FMA deterministic transcendentals, Q16.16 `fx32` / Q32.32 `fx64` / `Vec2fx` / `Vec3fx`, value-plane `Pcg32` / `Xoroshiro128Plus`, and `@net_sync` / `@net_bits` / `@net_quantize` bit-delta codecs.
   - Add `TsfgCompartmentHandle` and `TsfgCompartmentPolicy` with a physically independent `GenGc` per compartment, per-frame fuel and call-depth limits, host/ECS capability allow-lists (`r05-verify-cap-denied`), ADR-0017 trap containment (no user `catch`/`finally` on traps), uncommitted buffer discard, and `O(1)` heap teardown on fault or unload.
5. **Additive Contract Evolution (3 Families Only)**:
   - Bump `tsfg.tmeta` (`1.3.0` -> `1.4.0`), `tsfg.hir` (`0.14.0` -> `0.15.0`), and `tsfg.abi` (`1.3.0` -> `1.4.0`) atomically in `contracts/` and `contracts/registry.json`, leaving `tsfg.r05-bytecode` at `3.1.0` and all other eight registered families untouched.

## Non-goals

1. **Implicit event loops, Promises, or background threads**: All coroutines, timers, and event queues advance exclusively via explicit host or ECS frame stepping without microtask queues or OS background polling threads.
2. **Stackful fibers or platform unwind changes**: V1 coroutines are strictly stackless Core IR state machines; arbitrary deep ordinary-call suspension, custom stack switching, and Asyncify-style transforms are excluded.
3. **Coroutines inside GPU compute kernels**: Declaring, yielding from, or resuming coroutines inside `@gpu_kernel` functions is statically rejected (`r03-coro-gpu-forbidden`).
4. **New `TSFGR05B` opcodes, new trap codes, or `libLLVMipo`**: Existing opcodes `0..195` and existing 17 trap codes (`0..16`) cover all P0–P1 features without introducing `libLLVMipo`.
5. **Dynamic runtime `any` reflection**: `JsonCodec` and `BinaryCodec` operate strictly via compile-time monomorphization over statically typed schemas.

## Affected contracts

1. **`contracts/tmeta.schema.json` & `contracts/tmeta.md` (`tsfg.tmeta` `1.3.0` -> `1.4.0`)**:
   - Adds optional `coroutines` reflection section (`suspendPoints[]`: `stateId`, `anchorKey`, `liveSlots[]` with `{ name, type, slotOffset }`, `coroLayoutHash`, `stepFnId`, `isValueCoroutine`, `stateCount`) and `fixed_blob` field classification metadata while preserving all existing envelope fields, RF-01 canonical `reflectionDigest` determinism, and target/ISA models.
2. **`contracts/hir.schema.json` & `contracts/hir.md` (`tsfg.hir` `0.14.0` -> `0.15.0`)**:
   - Adds representation support for coroutines (`function*`, `yield`, `yield*`, `@coroutine`), `FixedArray<T, N>`, unboxed `@value` tagged unions, `JsonCodec`/`BinaryCodec`/TypedArray views, ECS v3 (`Lookup`, `Pair`, `EventWriter`, `EventReader`, `Res`, `ResMut`, `@stage`, `@on_add`, `@on_remove`, `@hierarchy_propagate`), netcode annotations (`@net_sync`, `@net_bits`, `@net_quantize`, `@rollback_safe`), and test annotations (`@test`, `@test_dual_tier`, `@max_fuel`, `@max_alloc_bytes`, `@property_test`) in both canonical JSON `tsfg.hir.v1` and binary `TSFGHIR2` framing.
3. **`contracts/abi.schema.json` & `contracts/abi.md` (`tsfg.abi` `1.3.0` -> `1.4.0`)**:
   - Adds `TsfgCompartmentHandle` and `struct_size`-versioned `TsfgCompartmentPolicy` compartment ABI descriptors and additive compartment host entrypoints while keeping `TSFG_RUNTIME_ABI_VERSION == 1`, `TSFG_HOST_API_ABI_VERSION == 1`, and existing `TsfgHostApi` binary compatibility intact.
4. **`contracts/registry.json`, mirrors, and ADR-0028**:
   - Updates RFC 8785 JCS `schemaHash`, `semver`, and `Contract Set ID` atomically across `contracts/registry.json`, `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `runtime/protocols.zig`, `compiler/protocols.mjs`, `runtime/abi.zig`, `compiler/abi.mjs`, `tooling/tsfgc/pkg-tmeta-policy.zig`, `tooling/tsfgc/pkg-tmeta-coroutines.zig`, `tests/r00/contract-compatibility-fixtures.mjs`, and `tests/fixtures/r04/valid.{tmeta,tsfgabi}`, documented by `docs/adr/0028-stackless-coroutines-ecs-v3-rollback-and-compartments.md`.
   - Leaves `tsfg.r05-bytecode` (`3.1.0`), `tsfg.bytecode`, `tsfg.compiler-service`, `tsfg.core-ir-exchange`, `tsfg.frontend-snapshot`, `tsfg.module-reload`, `tsfg.native-patch`, `tsfg.package`, and `tsfg.patch-package` byte-identical.

## Alternatives

1. **JS-style `Promise` + microtask `async/await`**:
   - Rejected because per-step Promise/continuation allocations cause unpredictable GC pauses and decouple execution from fixed-timestep deterministic game ticks.
2. **Stackful fibers (Lua-style coroutines or OS/WASM stack switching)**:
   - Rejected because reserving multi-KB stacks per coroutine bloats 100k-entity AI memory to hundreds of MB, conflicts with platform unwind tables and WASM portability, and cannot sit inline inside ECS SoA columns.
3. **Adding coroutine-specific opcodes to `TSFGR05B`**:
   - Rejected because `contracts/tsfg-bytecode.md` allocates disk opcodes through `195` (`196..212` are memory-only superinstructions). Lowering coroutines to standard frame structs plus synchronous `__coro_step_<fn>` functions in Core IR reuses existing `OP_NEW_OBJ`/`OP_NEW_OBJ_DYN`, `OP_FIELD_GET`/`OP_FIELD_SET`, `OP_ECS_COL_GET`/`OP_ECS_COL_SET`, `OP_CALL_HOT`, and binary branch trees with zero verifier or opcode disruption.
4. **Sharing the host `GenGc` nursery across untrusted UGC compartments**:
   - Rejected because per-mod byte accounting slows the main game's bump-pointer fast path and prevents `O(1)` memory reclamation on mod fault or unload. Giving each `TsfgCompartment` its own `GenGc` keeps host GC overhead at zero and enables instant teardown.

## Compatibility

1. **Exact-match contract families advance atomically**: `tsfg.tmeta` (`1.4.0`), `tsfg.hir` (`0.15.0`), and `tsfg.abi` (`1.4.0`) remain exact-match development formats; producers, consumers, `runtime/identity.zig`, `compiler/tsfg-identity.mjs`, `tests/r00/contract-compatibility-fixtures.mjs`, and `tests/fixtures/r04/valid.{tmeta,tsfgabi}` advance together to the new `Contract Set ID`.
2. **Bytecode and trap compatibility preserved**: `tsfg.r05-bytecode` stays `3.1.0`, `TSFGR05B` opcodes `0..195` and `contracts/traps.json` codes `0..16` stay unchanged, and `TsfgHostApi` stays source- and binary-compatible via additive `struct_size`-versioned descriptors.
3. **Optional reflection section and RF-01 preservation**: The `coroutines` section in `tsfg.tmeta` is optional for programs without coroutines and included deterministically in canonical serialization and `reflectionDigest` when present.
4. **Existing performance baselines preserved**: All `tsfg-vm` L1i/dispatch budgets and `docs/benchmarks.md` Round 11 (`9,798 B`) measurements remain unmodified during Wave 0 governance and contract updates.

## Migration and rollback

1. **Phased Delivery**:
   - **Wave 0 (Governance, Contracts & Frontend Surface)**: Commit `ECP 2026-0017` and active plan files (Commit 0A), then land `1.4.0`/`0.15.0` contract schemas, `ADR-0028`, `compiler/stdlib/tsfg-prelude.d.ts` parity with `typescript/tsc/internal/tsfg/prelude/prelude.go`, `unified-hir.{h,cpp}` + `binhir-{format.h,decode.cpp}` ingestion, `pkg-tmeta-coroutines.zig`, and refreshed `tests/fixtures/r04/valid.*` (Commit 0B).
   - **Wave 1 (Stackless Coroutines)**: Implement `compiler/core-ir/unified/coro-lower.{h,cpp}`, static verification rules, VM/AOT lowering (zero new opcodes), `CompactObj8` overflow fallback, `ownEnvLocal` capture persistence, `yield*` reverse cancellation, and 3-tier `.tmeta` hot-reload migration.
   - **Wave 2 (ECS v3 & Value-Plane Closure)**: Implement `Lookup`, `Pair`/`ChildOf` depth propagation, double-buffered events, observers, `Res`/`ResMut`, `@stage`, `.tprefab`, `FixedArray<T, N>` + `fixed_blob`, unboxed `@value` tagged unions, `JsonCodec`/`BinaryCodec`, TypedArray views, and `tsfgc test`.
   - **Wave 3 (Rollback Math & UGC Compartments)**: Implement paged CoW `world.snapshot/restore/stateHash` + `@rollback_safe`, `runtime/core/det-math.zig`, `fx32`/`fx64`/`Vec2fx`/`Vec3fx`, `Pcg32`/`Xoroshiro128Plus`, `@net_sync` delta bit-packing, and `TsfgCompartmentHandle` / per-compartment `GenGc` isolation.
2. **Rollback**:
   - Because `tsfg.r05-bytecode` and the other eight contract families are unchanged and all new runtime ABI structs are additive, reverting Wave 0–3 commits on `dev` cleanly restores the `7c4c3604a4fd74e5536399de1021462ec66498cf` baseline without affecting existing `TSFGR05B` bytecode, `.tpak`, or toolchain closure caches.

## Security and licensing

1. **Zero new third-party dependencies**: All compiler, runtime, CLI, and tooling additions are first-party MIT code built exclusively with locked `zig 0.16.0`, `llvm 22.1.6`, and `node 24.20.0`.
2. **Compartment fail-closed containment**: `TsfgCompartment` enforces host/ECS capability allow-lists at bytecode load time (`r05-verify-cap-denied`), isolates GC heaps per compartment, blocks cross-compartment bare GC pointers, skips user `catch`/`finally` handlers on semantic traps (ADR-0017), discards uncommitted thread-local `CommandBuffer`/`EventWriter` slabs on fault, and reclaims faulted compartment memory in `O(1)`.
3. **Strict binary decoding & parser bounds**: `TSFGHIR2` extensions retain 4-byte alignment, non-overlapping section verification, pre-order single-ownership cycle checks, UTF-8 validation, and SHA-256 integrity checks.
4. **Repository policy compliance**: All added and modified files use UTF-8 without BOM, LF line endings, line-1 MIT SPDX headers, ASCII lowercase kebab-case paths, and stay within the 1,200-line file ceiling.

## Verification evidence

Implementation pull requests referencing this ECP must supply green automated evidence for:

1. **Wave 0 Governance & Contracts**: `node eng/ecp-gate.mjs` passes against this preceding accepted commit; `eng/contract-set.mjs:verifiedContractSet()` validates all 12 families; `pnpm run typecheck`, `tests/r00/*.test.mjs`, `tests/abi/contract-kit.test.mjs`, `tests/abi/protocols-and-rf01.test.mjs`, and `tests/devtools/module-graph-and-prelude-parity.test.mjs` pass; `tsfg_core_ir` + `tsfg-core-ir` build cleanly with the locked MSVC/LLVM closure; `runtime` and `tooling/tsfgc` `zig build test` pass including `pkg-tmeta-coroutines.zig` tests.
2. **Wave 1 Coroutines**: Dual-tier (`VM === AOT`) tests cover managed and value-plane coroutines, `CompactObj8` >15-slot overflow fallback, `ownEnvLocal` loop closure captures, wrap-safe `tickIfReady` across `u32` wraparound, `yield*` reverse cancellation, re-entrancy trap `5`, faulted resume trap `13`, semantic fuel/depth parity, all coroutine compile-time diagnostics, and Tier 1/2/3 `.tmeta` hot-reload recovery.
3. **Wave 2 ECS v3 & Value-Plane**: Conflict-graph scheduling, 100k-entity paged `EntityRecord` + `.tprefab` loading, `ChildOf` depth propagation, deterministic single- vs multi-threaded event order, `FixedArray<T, N>` scalar/blob SoA storage, unboxed tagged-union padding-free equality, `JsonCodec`/`BinaryCodec` round-trips, and `tsfgc test --dual-tier` property fuzzing pass.
4. **Wave 3 Rollback Math & Compartments**: Paged CoW snapshot/restore timings and `@rollback_safe` compile-time rejection, cross-platform `det-math.zig` bit-exact checks, `fx32`/`fx64`/`Pcg32` determinism, `@net_sync` delta compression round-trips, and multi-compartment fault isolation (OOM, fuel timeout, bounds trap, denied host/ECS caps) with zero host heap leaks pass.

## Decision

Accepted by owner `@xuelongling` on 2026-12-26 onto the `dev` baseline (`7c4c3604a4fd74e5536399de1021462ec66498cf`, Go frontend `d1019ecd3955e07a7079476cf9bb83328fbf2286`). Authorized for phased implementation across Wave 0 (contracts `tsfg.tmeta` `1.4.0`, `tsfg.hir` `0.15.0`, `tsfg.abi` `1.4.0`, `ADR-0028`, prelude parity, Unified HIR/BinHIR ingestion), Wave 1 (Core IR stackless coroutines with zero new opcodes), Wave 2 (ECS v3, value-plane closure, and `tsfgc test`), and Wave 3 (rollback netcode, deterministic math, and UGC compartments).
