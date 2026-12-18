<!-- SPDX-License-Identifier: MIT -->

# Progress — `v1.0.0-rc.3` Host Embedding, AOT Loader & Bindgen

## Status Summary

- **Status**: Archived (`tsfg v1.0.0-rc.3` Phase 1 verified, pushed to `origin/dev`, tagged `v1.0.0-rc.3`, and published to GitHub Releases; Phase 2 handed off to `dong` `feature/tsfg`; `dev -> main` reserved for human release).
- **Active Branch**: `dev` (in `tcfg` and `typescript`)
- **Contract Status**: C ABI, `TsfgHotModuleDesc` (32B), `TsfgHostApi` slot 98 (`scratch_write_op`, `struct_size = 800`, `abi_version = 1`), `BYTE_OP_WRITE_UTF8 = 39` / `BYTE_OP_RESET = 40`, and VM opcode `scratch_write = 173` locked and verified.

## Cross-Repository Commit Tracking

| Repository | Branch | Commit OID | Status |
| :--- | :--- | :--- | :--- |
| `typescript` | `dev` | `e1c870e8deecaef93c8db58e3250372bebb7ccdd` | Pushed to `origin/dev` |
| `tcfg` (code) | `dev` | `ea6968dd915ff367ee41481cff5ed82135838f12` | Committed & pushed to `origin/dev` (followed by archive commit & tag `v1.0.0-rc.3`) |
| `dong` | `feature/tsfg` | `PENDING` | Ready for Phase 2 handoff |

## Phase Checklist

- [x] Phase 1 (`phases/phase-1.md`): Runtime C APIs, AOT `tsfg_hot_module_desc`, `ScratchByteWriter`/`scratchWrite*`, `tsfgc bindgen`, SDK build, full acceptance & `v1.0.0-rc.3` release
- [ ] Phase 2 (`phases/phase-2.md`): `dong` RC3 SDK upgrade & boilerplate removal (Stage 2 handoff)

## `v1.0.0-rc.3` Windows x64 Binary SDK Artifact Summary

- `tcfg` code baseline: `ea6968dd915ff367ee41481cff5ed82135838f12`
- `asset`: `tsfg-windows-x64-sdk.zip` (`198,434,589` bytes)
- `archive_sha256`: `72eb9d1fb818dccf4004487e2fd16689b24252596b81520d813adc037de0b89c`
- `manifest_sha256` (canonical `sdkDigest`): `ce7800d89ed63f6c0f88b5a3fb0e3eb4c447286ee30893797e88d754cf1429c1`
- `manifest_file_sha256` (raw `sdk-manifest.json`): `69d2228056049ce685a5bbf9b16c1f8ec237deecb37214b7a617d2432c8c42fa`
- `contractSetId`: `sha256:0cfb1964bb8cab18d8b7e366babf726dacfb15d4372654de945adc92b9dc7391`
- `fileCount`: `3267` manifest entries (`3269` total files, `690,746,778` bytes unpacked; includes `include/tsfg_val_helpers.h` and `bin/tsfgc.exe bindgen`)

## Verification Log

- **Go Frontend (`typescript/tsc`)**: `go test -count=1 ./internal/tsfg/... ./cmd/tsfg-frontend/...` — **11/11 packages PASS**; `tsfg-frontend.exe` verified fresh and exporting `ScratchByteWriter` + `scratchWriteUtf8`.
- **Zig Runtime & CLI (`tcfg/runtime`, `tcfg/tooling/tsfgc`)**: `zig build test` — **PASS** (`exit 0`).
- **Typecheck (`tcfg`)**: `npm run typecheck` (`tsc --noEmit`) — **PASS** (`exit 0`).
- **Workspace Policy Audit (`eng/workspace-policy.json`)**: **0 issues** (UTF-8 no BOM, LF, SPDX MIT headers, lowercase portable paths) + `R13 Full-Repo SPDX License Header Audit` PASS.
- **RC2 / RC3 / Bindgen / Prelude Parity Suites**: **10/10 PASS** (`host-embedding-rc2.test.mjs` 3/3, `host-embedding-rc3.test.mjs` 2/2, `bindgen.test.mjs` 2/2, `module-graph-and-prelude-parity.test.mjs` 3/3).
- **Full Product Node Regression Suite**: **185/185 PASS** (after fixing `R05_OP_NAMES` opcode `173: 'scratch_write'` in `tooling/debugger/tbc-disasm.mjs` and cleaning local `.zig-cache`; verified `devtools-and-game-e2e.test.mjs` 8/8, `full-ts-zig-vm.test.mjs` 8/8, `hardening-and-release-gates.test.mjs` + `sdk-feedback-regression.test.mjs` 11/11).
- **Zero-Node SDK Audit (`tsfgc.exe audit --sdk`)**: **PASS** (`ok: true`, `auditedBinaries: 3`, `isaChecked: 3`, `nodeBinaries: 0`, `mjsScripts: 0`, `violations: []`).
- **Unpacked SDK Acceptance (`sdk-acceptance.test.mjs`)**: **4/4 PASS** (`108/108` cases, `391/391` surface probes, `67/67` deep areas, `200/200` AOT vs VM differential match).
