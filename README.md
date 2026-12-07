<!-- SPDX-License-Identifier: MIT -->

# tsfg

## Current priority: Windows-host development

The plan is Windows-first: R00 **Development Ready**, W1–W6 **Windows
Functional Complete**, and standalone **Windows x64 Product SDK** delivery,
followed by external-matrix R13/W7 **Certified Release**. See the
[roadmap](docs/tsfg-roadmap.md),
[engineering charter](docs/r00-engineering-charter.md), and
[approved scope change](docs/proposals/0001-windows-first-development.md).

## Windows x64 Product Toolchain & Runtime (`tsfgc` / `tsfg-runtime`)

`tcfg` ships a unified Windows x64 (`windows-x86_64-msvc`, baseline `x86-64-v2`) toolchain and zero-compiler-dependency Zig runtime:

- **Single Unified TypeScript Pipeline**: Single-file and multi-file `.ts` modules compile through the Go TypeScript frontend (`tsfg-frontend.exe`), HIR, and C++ MLIR Core IR (`tsfg-core-ir.exe`) into BOTH verified `TSFGR05B` bytecode (`tsfg-vm.exe`) and native Windows x64 AOT executables/DLLs with detached `.pdb` symbols (`clang-cl` + `lld-link`).
- **Unified Embeddable Runtime**: `runtime/tsfg-runtime.zig` (`tsfg-runtime.exe`, `tsfg_runtime.lib`, `tsfg_runtime.dll` + `tsfg_runtime.dll.lib`, `include/tsfg_runtime.h`) integrates the moving generational GC (`r06`), persistent multi-frame register VM (`r05`), 3-phase hot-reload `FunctionCell` (`r09`), dynamic `@component` ECS + persistent work-stealing thread pool (`r10`), hardware-first Vulkan 1.3 compute backend with Lavapipe fallback (`r11`), and Win32 `QueryPerformanceCounter` Chrome Trace profiler.
- **Developer CLI (`bin/tsfgc.cmd` / `tooling/tsfgc.mjs`)**:
  - `tsfgc build <project-dir> [--aot] [--mode exe|dll] [--profile debug|release]` — builds `.tbc`, `.tsfgabi`, `.tmeta`, `.tpkg`, Zig/TS bindings, and optional native `.exe`/`.dll` + `.pdb`
  - `tsfgc run <file.ts> [--entry fn] [--args a,b] [--breakpoint-pc N] [--profile-trace out.json]`
  - `tsfgc aot <file.ts> [--entry fn] [--mode exe|dll] [--profile debug|release] [--run]`
  - `tsfgc inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg>`
  - `tsfgc lsp` / `tsfgc dap` — live stdio JSON-RPC 2.0 Language Server (`tsfg-lsp`) and Debug Adapter Protocol (`tsfg-dap`) with VS Code extension in `tooling/vscode-tsfg/`.
- **Standalone Windows x64 SDK Packager**: `npm run sdk:windows` (`eng/build-windows-sdk.mjs`) packages a self-contained portable Windows x64 SDK `.zip` containing native tools, static & dynamic runtime libraries, C headers, portable Node.js + Clang/LLD + MSVC/WinSDK AOT toolchain, Mesa Lavapipe Vulkan fallback, user-facing SDK documentation & examples ([SDK User Docs](docs/sdk/README.md)), PE32+ zero-compiler-dependency audit, full-repo SPDX 2.3 SBOM, `NOTICE`, SHA-256 manifest, and Ed25519 provenance signature.

For the implemented Windows-host check driver, see
[Windows development checks](docs/windows-development.md). It provides focused
or full control-plane checks, explicit development build/test, and clean
debug/release integration without starting a VM or performing a release.

## R00 Hermetic Build Entry and smoke profiles

`prefetch` is the only operation that may use the network. It downloads the
target's complete content-locked tool closure from
`eng/toolchains.lock.json`, verifies both archive and unpacked-tree identities,
binds the authoritative `pnpm-lock.yaml` digest into the target projection, and
atomically activates the completed cache.

On Windows (commands below use **cmd.exe**, from an E-drive product checkout):

All new software, downloads, data, outputs, caches, logs and temporary files
must stay on E:. Create the E-drive cache/temp directories first, use reviewed
bootstrap tools already placed on E:, and set these variables before launching
any tool. Verify child-tool cache locations too; these variables alone are not
proof that every tool avoids C:. Stop and configure any remaining C-drive
write before running it.

```text
set TSFG_CACHE_DIR=E:\tsfg-cache
set TEMP=E:\tsfg-temp
set TMP=E:\tsfg-temp
set TSFG_BOOTSTRAP_NODE=E:\absolute\path\to\reviewed-bootstrap-node.exe
set TSFG_BOOTSTRAP_NODE_SHA256=<full-lowercase-sha256>
set TSFG_BOOTSTRAP_GIT=E:\absolute\path\to\reviewed-git.exe
set TSFG_BOOTSTRAP_GIT_SHA256=<full-lowercase-sha256>
eng\tsfg-build.cmd prefetch --report out\prefetch-report.json
eng\tsfg-build.cmd verify-workspace ^
  --workspace <repo-workspace> ^
  --manifest-url https://github.com/xuelongling/manifests.git ^
  --manifest-revision <complete-manifest-commit-oid> ^
  --manifest bootstrap/r00.xml ^
  --report out\workspace-report.json
eng\tsfg-build.cmd build ^
  --target windows-x86_64-msvc ^
  --profile release ^
  --workspace . ^
  --out out\windows-release ^
  --report out\windows-release-build-report.json
```

Optional Linux / later certification reference (not a Windows development gate):

```text
export TSFG_BOOTSTRAP_NODE=/absolute/path/to/reviewed-bootstrap-node
export TSFG_BOOTSTRAP_NODE_SHA256=<full-lowercase-sha256>
export TSFG_BOOTSTRAP_GIT=/absolute/path/to/reviewed-git
export TSFG_BOOTSTRAP_GIT_SHA256=<full-lowercase-sha256>
eng/tsfg-build prefetch --report out/prefetch-report.json
eng/tsfg-build verify-workspace \
  --workspace <repo-workspace> \
  --manifest-url https://github.com/xuelongling/manifests.git \
  --manifest-revision <complete-manifest-commit-oid> \
  --manifest bootstrap/r00.xml \
  --report out/workspace-report.json
eng/tsfg-build build \
  --target linux-x86_64-gnu \
  --profile debug \
  --out out/linux-debug \
  --report out/build-report.json
eng/tsfg-build test \
  --target linux-x86_64-gnu \
  --profile debug \
  --out out/linux-debug \
  --report out/test-report.json
eng/tsfg-build test \
  --target linux-x86_64-gnu \
  --compatibility-baseline /absolute/path/to/baseline-artifact.json \
  --compatibility-candidate /absolute/path/to/candidate-artifact.json \
  --report out/compatibility-report.json
eng/tsfg-build package \
  --target linux-x86_64-gnu \
  --profile debug \
  --input out/linux-debug \
  --out out/linux-package \
  --report out/package-report.json
eng/tsfg-build test \
  --target linux-x86_64-gnu \
  --profile debug \
  --workspace /absolute/path/to/clean-candidate-checkout \
  --package out/linux-package \
  --report out/package-runtime-report.json
eng/tsfg-build repro-check \
  --target linux-x86_64-gnu \
  --profile debug \
  --producer-a /absolute/path/to/producer-a-package \
  --producer-b /different/absolute/path/to/producer-b-package \
  --workspace /absolute/path/to/clean-comparator-checkout \
  --report out/repro-report.json
```

Both Tier 1 targets accept `--profile debug` and `--profile release` on
`build`, `test`, and `package`. Debug maps to C/C++ `-O0` (or `/Od`) and Zig
Debug; release maps to C/C++ `-O2` (or `/O2`) and Zig ReleaseSafe. Both retain
assertions, safety checks, and full debug information. Packages contain
detached `.debug` or PDB symbols. The Build Report, build metadata, and package
Artifact Manifest carry the same canonical build-policy evidence.

Every normative payload is compiled for `x86-64-v2` with generic tuning. LTO,
PGO, fast-math, native tuning, and static higher-SIMD injection are rejected
from ambient build flags and declared smoke build descriptions. The optional
payload setting `--simd-dispatch runtime-detected|baseline-only` is part of
Build Identity and defaults to `runtime-detected`. In that mode the C++ smoke
can select its isolated AVX2 implementation only after CPUID and OS state
checks. `test --cpu-fixture x86-64-v2` forces and verifies the safe baseline
fallback without changing Build Identity.

The compatibility form of `test` accepts two canonical, test-only synthetic
artifacts and executes baseline/baseline, candidate/baseline,
baseline/candidate, and candidate/candidate producer/consumer combinations.
Only serialized payloads cross the seam. The report binds both artifact
digests and product commit OIDs, derives the product Contract Set from the
empty registry, and records every combination and version gate. Synthetic
families remain outside `contracts/registry.json`, the Build Input Set, and
release packages. Product SemVer and synthetic Contract SemVer are reported
separately and never substitute for one another.

The bootstrap Node is an explicit acquisition prerequisite: its absolute path
and complete SHA-256 must be supplied for `prefetch`. Windows offline commands
also require an absolute Bootstrap Git path and complete SHA-256. The launchers
never select either bootstrap executable from `PATH`.

After prefetch, both launchers execute the cached Node binary by absolute path;
the launcher verifies its pinned executable digest before first execution, and
the control plane then re-verifies the complete closure. They never fall back
to a `node` or `pnpm` found on `PATH`. Set
`TSFG_CACHE_DIR` before both operations to use a cache outside the repository.
`verify-workspace` is offline and read-only apart from its Build Report. It
checks the manifest repository identity and selected manifest, the exact
project set/paths/HEADs/remotes/clean state, and every manifest-managed Agent
Activation Surface link and pinned content identity.

The Linux closure contains the pinned archive extractor, CMake, Ninja,
LLVM/Clang/LLD, Debian sysroot, and Zig in addition to the Node.js control
plane. `build` invokes those tools only by verified closure paths under a
sanitized environment. It builds private C++ and Zig smoke programs according
to the selected safe profile. `test` executes both artifacts and checks their
fixed observable output. `package` validates
the build's identity and payload digests, splits debug symbols with the locked
LLVM tools, and emits a deterministic `tar.zst`, an Artifact Manifest, and an
external checksums file. It also emits `producer-attestation.json` as an
external sidecar. The attestation records the producer's absolute workspace,
fresh private compilation-state root, build execution identity, and complete
Toolchain Closure object verification; none of those host-specific fields
enter the archive or checksums.

The `test --package` form verifies that complete package bundle, binds its
Build Identity to the selected candidate workspace and verified Toolchain
Closure, extracts the packaged C++ and Zig payloads, and runs them through the
target host's native runtime. Its report records observed OS, architecture,
kernel/build and libc facts plus network canaries before and after execution.
Windows additionally records and applies the locked process-level WFP
isolation policy. Minimum-OS acceptance and virtual-network isolation remain
external R13 certification checks; missing or mismatched evidence must fail
closed for that certification. They do not gate Windows-host Development Ready.
Running a package on the current host does not certify a different minimum OS.

`repro-check` is the build-free third comparator. R00 can run both fresh producer
workspaces and the comparator workspace on the same Windows host in separate
E-drive directories; independent VM/job certification is deferred to R13. The
command's existing producer/cache/identity checks remain mandatory. It requires two package
directories from different absolute workspaces and build executions, verifies
that neither producer shared or warmed incremental state, independently
recomputes Build Input Set, Build Identity, Contract Set, member, Artifact
Manifest, archive, and external checksum digests, and then compares their
canonical Reproducibility Sets byte for byte. Signatures, trusted timestamps,
Build Reports, logs, and external attestations are classified sidecars and are
excluded; unclassified bundle files fail closed. A difference returns exit 23
and reports the first payload member and byte offset that can localize it.
Neither smoke exposes a product API or establishes a C/Zig ABI.

For dirty local development, use the explicit `--dev` option on `build` and
`test`; outputs are non-publishable. Normal clean build identity checks remain,
and `package` / `repro-check` still require clean workspaces. Development mode
does not permit undeclared tools, inputs or network access.

Linux result-producing commands require a loopback-only network namespace and
refuse to start while any non-loopback route remains. The build creates a
static sandbox runner with the locked Zig compiler. The runner creates fresh
user, mount, and network namespaces for build, test, and package subprocesses,
then pivots into a tmpfs root exposing only the materialized Build Input Set,
the verified Toolchain Closure, and explicit working/output roots. Its ptrace
supervisor audits path syscalls, fails even ignored undeclared reads or writes
to read-only roots, and owns statuses 123, 124, and 125 for network boundary,
undeclared-input, and setup failures. Colliding child statuses are remapped, so
stable report categories never depend on tool cooperation or human stderr.

Build Reports are versioned canonical JSON, written through a same-directory
temporary file and atomic rename. Human diagnostics go only to stderr. This
slice uses exit 2 for usage/configuration, 10 for workspace mismatch, and 11
for lock/cache integrity failure, 12 for offline or sandbox input-boundary
failure, 20 for build failure, 21 for test/compatibility failure, and 22 for
package failure.
It uses 23 for a reproducibility mismatch. It emits no telemetry.

## Engineering Change Proposals

Changes to an engineering boundary use the two-stage ECP process documented in
[`docs/proposals/README.md`](docs/proposals/README.md). Submit and merge the
proposal first. After it is accepted, implementation pull requests identify the
base-commit proposal with an exact line in the pull request body:

```text
ECP: docs/proposals/2026-0001-example.md
```

The independent `ECP Governance / trusted base ECP gate` required check
classifies governed changes with the gate from the pull request base commit,
validates the preceding accepted proposal in both base and head, and archives
`ecp-report.json` for 90 days. It never checks out or executes candidate code.
Ordinary implementation changes and patch-level tool updates do not need a
proposal; use `ECP: none` in their pull request body.
