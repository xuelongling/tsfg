<!-- SPDX-License-Identifier: MIT -->

# tsfg.module-reload 1.1.0

`tsfg.module-reload` defines the explicit, transactional module reload,
multi-module DAG coordination, and ECS/static-state schema migration protocol.
Function-level hot-patching (`tsfg.native-patch`) never performs silent data
migration; any change to a module's static state or `@component` schema MUST
execute through an explicit reload transaction.

## Transaction Lifecycle & Rules

- Canonical JCS JSON envelope + single LF (`\n`), max 4 MiB.
- Fields: `family` (`"tsfg.module-reload"`), `version` (`1`), `schemaHash`,
  `payload`, `payloadHash` (`sha256("tsfg.module-reload.v1\0" + exact payload
  UTF-8 bytes)`).
- States: `begin` → `validate` → `stage` → `commit` | `rollback`.
- Payload binds: `transactionId`, `moduleId`, `phase`, `fromEpoch`, `toEpoch`
  (`toEpoch == fromEpoch + 1`), `previousSchemaHash`, `nextSchemaHash`,
  `migrationMode` (`"none"` | `"explicit_transform"` | `"reset_state"`),
  `migrationHookFunctionId` (required when `migrationMode == "explicit_transform"`),
  `affectedGlobals[]`, `patchDigest`, `abiHash`, and `rollbackPolicy`
  (`"restore_previous_snapshot"`).
- Rejects schema changes with `migrationMode == "none"`, missing migration hook
  for `explicit_transform`, non-sequential epochs, or malformed rollback state.

## Multi-Module DAG & Dual-Layer ECS `SoA+AoS` Migration (1.1.0, ECP 2026-0013)

1. **Callee-First Multi-Module Topological Plan**: When an interface, effect
   set, capture layout, or `@component` schema changes,
   `tooling/tsfgc/watch/reverse-import-graph.zig` expands affected callers and
   orders compilation and commit hooks in callee-first topological order.
2. **In-Place Dual-Layer `DynamicColumn` Schema Migration
   (`runtime/ecs/schema-migrate.zig`)**:
   - Consumes complete `.tmeta` 1.1.0 component field descriptors at the
     frame-end quiescent commit barrier.
   - Fails closed with `ActiveChunkBorrow` before any allocation if any target
     `DynamicChunk` (`CHUNK_CAP = 64`) holds active borrows, or if any field
     evolution is classified as `incompatible_type`.
   - Performs an OOM-safe two-phase swap across both 16-byte-aligned SoA
     `field_buffers` and packed 64-row AoS `data` (including empty chunks with
     `len == 0`), preserving `EntityHandle` identities, filling newly added
     fields from `.tmeta` `defaultVal` (or zero), applying lossless numeric
     widening, rebinding `field_specs`, and maintaining
     `countSoaPackedMismatches == 0`.
