<!-- SPDX-License-Identifier: MIT -->

# tsfg.compiler-service 1.1.0

`tsfg.compiler-service` defines the versioned request/response protocol between
a host/runtime coordinator and the incremental hot-reload service
(`tooling/tsfgc/watch/hot-reload-service.zig` and
`runtime/hot-reload/serve-rpc.zig`) for single-transaction batch patching,
transactional module reload and ECS schema migration, ABI inspection, and
service health.

## Envelope & Rules

- Canonical JCS JSON envelope + single LF (`\n`), max 8 MiB.
- Fields: `family` (`"tsfg.compiler-service"`), `version` (`1`), `schemaHash`,
  `payload`, `payloadHash` (`sha256("tsfg.compiler-service.v1\0" + exact payload
  UTF-8 bytes)`).
- Message directions: `"request"` | `"response"`.
- Operations (1.1.0):
  - Core compiler-service operations: `"compile_patch"`,
    `"compile_module_reload"`, `"inspect_abi"`, `"health"`.
  - Atomic batch hot-reload operations (`ECP 2026-0013`):
    `"patch_batch_stage"`, `"patch_batch_native"`,
    `"commit_pending_hot_reload"`, `"discard_pending_hot_reload"`.
  - Transactional module schema migration operations: `"migrate_begin"`,
    `"migrate_stage"`, `"migrate_commit"`, `"migrate_rollback"`.
- Requests carry `requestId`, `operation`, `epoch`, `target`, `triple`,
  `contractSetId`, `inputDigest`, and bounded `options`.
- Responses carry `requestId`, `operation`, `epoch`, `status` (`"ok"` |
  `"rejected"` | `"error"`), `diagnosticCode` (empty when `"ok"`, stable
  `r04-*` / `r09-*` code otherwise), `artifactFamily`, `artifactDigest`, and
  `elapsedMs`.
- Rejects stale/out-of-order epochs, mismatched `contractSetId`, unknown
  operations, missing error codes on failure, or corrupted digests.

## Batch Hot-Reload Transaction Guarantees (1.1.0)

1. **Directory-Tree Sliding Debounce**: `workspace-watcher.zig` aggregates
   multi-file writes over a sliding quiet period (default `80 ms`) and expands
   changed callees across the transitive reverse-import graph before issuing
   a single batch RPC.
2. **Single Verify / Single Open**: `patch_batch_stage` verifies each `.tbc`
   payload once per batch (sharing a reference-counted `OwnedBcModule`) and
   `patch_batch_native` opens each `hot-dll`/`hot-so` once per batch (sharing a
   reference-counted `NativePatchHandle`).
3. **All-or-Nothing Staging & Quiescent Commit**: Any contract mismatch,
   missing symbol, or non-migratable `@component` change discards the entire
   staged batch with zero mutations to live `FunctionCell` slots. Validated
   batches commit atomically at the host's frame-end quiescent barrier via
   `commit_pending_hot_reload` / `tsfg_engine_commit_pending_hot_reload`.
