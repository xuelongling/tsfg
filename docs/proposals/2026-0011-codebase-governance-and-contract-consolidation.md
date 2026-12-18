<!-- SPDX-License-Identifier: MIT -->

# ECP 2026-0011: Codebase Governance and Contract Consolidation

Status: accepted
Owner: @ifeuille
Affected boundaries: contract-schema, compatibility-window

## Context

During R03 and early R04 development, `tcfg` accumulated 49 unregistered legacy slice schemas and development manifests under `contracts/` (`*-candidate.schema.json`, `*-development.json`, and superseded `v9`/`v10`/`v11`/`v2`/`v3` snapshots) alongside stale `producer`, `consumer`, and `fixtures` metadata in `contracts/registry.json` pointing to retired R03 files (`compiler/frontend.mjs`, `compiler/hir.mjs`, `compiler/core-ir/bytecode.cpp`, `runtime/root.zig`, and `tests/r03/*`). With the unified product pipeline (`typescript` Go TS 7.0.2 frontend -> `tsfg-core-ir` unified MLIR/Bytecode/SPIR-V -> modular Zig `runtime/build.zig` + `tsfg_runtime`) now fully retired off R03 and modularized under 1,200 LOC per file, `contracts/` and `contracts/registry.json` require formal consolidation.

## Goals

1. Remove all 49 unregistered legacy R03 candidate, development, and superseded version snapshot files from `contracts/` that have zero active producers, consumers, or test references.
2. Refresh `contracts/registry.json` metadata (`producer`, `consumer`, and `fixtures` pointers) for `tsfg.bytecode`, `tsfg.frontend-snapshot`, and `tsfg.hir` so every registered contract entry references live unified product modules and active test suites.
3. Preserve every registered contract family schema (`contracts/*.schema.json`), spec (`contracts/*.md`), `semver`, and `schemaHash` verbatim, together with active data contracts (`contracts/conversion-entries.json`, `contracts/host-counter-semantic-v1.json`, `contracts/traps.json`) and product contracts (`contracts/package.{md,schema.json}`, `contracts/tsfg-bytecode.{md,schema.json}`).
4. Synchronize `eng/build-inputs.json` and the Windows/Linux SDK packagers (`eng/build-windows-sdk.mjs`, `eng/build-linux-sdk.mjs`) with the consolidated contract set and modularized `compiler/`, `runtime/`, and `tooling/` trees.

## Non-goals

1. Changing any registered contract family's wire format, JSON Schema content, `semver`, or `schemaHash`.
2. Adding or removing any of the 9 registered contract families in `contracts/registry.json`.
3. Altering `eng/toolchains.lock.json`, `eng/build-inputs.json` schema structure, or any public C-ABI symbol signatures in `include/tsfg_runtime.h`.

## Affected contracts

1. `contracts/registry.json`: update stale `producer`, `consumer`, and `fixtures` references on `tsfg.bytecode`, `tsfg.frontend-snapshot`, and `tsfg.hir` while keeping all 9 `familyId`, `semver`, `schema`, `schemaHash`, `schemaHashAlgorithm`, `compatibility`, `spec`, `owner`, `deprecated`, and `supportWindow` fields unchanged.
2. Unregistered legacy artifacts deleted from `contracts/`: 49 obsolete `*-candidate.schema.json`, `*-development.json`, `common-program-*`, `array-generic-facts*`, `typed-array-hir*`, `exception-*`, `optional-property-*`, and `system-query-facts.schema.json` files with zero live consumers.
3. Preserved untouched: all 9 registered `.md`/`.schema.json` pairs, `contracts/package.{md,schema.json}`, `contracts/tsfg-bytecode.{md,schema.json}`, `contracts/conversion-entries.json`, `contracts/host-counter-semantic-v1.json`, and `contracts/traps.json`.

## Alternatives

1. Leave all 49 obsolete candidate and development schemas in `contracts/` and keep stale `tests/r03/*` paths in `contracts/registry.json`. Rejected because dead schemas pollute `eng/build-inputs.json`, ship inside portable SDK bundles, and mislead agents and developers auditing authoritative contracts.
2. Delete the `tsfg.bytecode`, `tsfg.frontend-snapshot`, and `tsfg.hir` families from `contracts/registry.json`. Rejected because `contractSetId()` and `tests/r00/contract-compatibility-cli.test.mjs` bind all 9 registered contract families and updating only their live `producer`/`consumer`/`fixtures` references preserves full compatibility.

## Compatibility

All 9 registered contract families keep identical `semver` and `schemaHash` values, so `contractSetId()`, `.tpkg` package envelopes, `.tmeta` artifacts, `.tsfgabi` artifacts, and `TSFGR05B` bytecode verification remain 100% backward and forward compatible with existing builds and SDK consumers. Removing unregistered legacy R03 candidate schemas breaks zero active producers or consumers.

## Migration and rollback

Migration executes in a single atomic follow-up commit on `dev` immediately following acceptance of this ECP: delete the 49 unregistered legacy files from `contracts/`, refresh `contracts/registry.json` in canonical JCS form, and update `eng/build-inputs.json` plus `eng/build-{windows,linux}-sdk.mjs`. Rollback is a single `git revert` of the follow-up consolidation commit; because no registered schema hashes or wire encodings change, rollback restores prior files without invalidating any built artifacts.

## Security and licensing

All retained contract files, documentation, and updated engineering scripts preserve MIT licensing (`SPDX-License-Identifier: MIT`), UTF-8 encoding without BOM, LF line endings, and ASCII lowercase kebab-case paths verified by `eng/workspace-policy.json` and `tests/r00/workspace-policy-cli.test.mjs`. Removing 49 obsolete schemas reduces the shipped SDK surface and eliminates unmaintained JSON inputs from the Build Input Set.

## Verification evidence

1. `node --experimental-test-module-mocks --test tests/r00/ecp-gate.test.mjs tests/r00/contract-compatibility-cli.test.mjs tests/r00/workspace-policy-cli.test.mjs tests/r00/package-cli.test.mjs tests/r00/product-topology.test.mjs` and `tests/r01/*.test.mjs`.
2. `pnpm run typecheck`, `pnpm run test:product` (132+ tests including `tests/abi/contract-kit.test.mjs` and `tests/release/hardening-and-release-gates.test.mjs`), `pnpm run test:ts-official`, and `pnpm run sdk:windows`.
3. Direct `eng/ecp-gate.mjs` execution against the base-to-head commit range referencing `ECP: docs/proposals/2026-0011-codebase-governance-and-contract-consolidation.md`.

## Decision

Accepted for Phase 4A of the 2026-12 codebase governance effort. Proceed with deleting the 49 unregistered legacy contract files, refreshing live `producer`/`consumer`/`fixtures` metadata in `contracts/registry.json`, and synchronizing `eng/build-inputs.json` and the Windows/Linux SDK packagers.
