<!-- SPDX-License-Identifier: MIT -->

# tsfg.tmeta 1.1.0 (`.tmeta`)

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
