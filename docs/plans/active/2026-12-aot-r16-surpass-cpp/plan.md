<!-- SPDX-License-Identifier: MIT -->

# Round 16 Plan: Surpass C++20 `-O2` Across the 22-Workload AOT Suite

## Goal

Drive `tsfg-aot` from Round 15 (`0.746 ms` Best GeoMean on Linux x64, `1.37x` live `clang++ -O2`; `10.502 ms` pre-Wave-1a Win64) past bare-metal `clang++ 22.1.6 -O2 -march=x86-64-v2 -fno-fast-math` on Windows x64 and Linux x64 while upholding all five non-negotiable engineering redlines.

## Five Non-Negotiable Redlines

1. **Zero governed diffs**: zero diff relative to `f864b3fdd2579b908a31e6238bfc18129a369c8e` on `eng/build-inputs.json`, `contracts/*`, `compiler/core-ir/sources.json`, and zero new unregistered `.cpp`/`.h`/`.zig` files.
2. **Zero `LLVMipo`**: zero `#include "llvm/Transforms/IPO/..."` or `LLVMipo` symbol references anywhere under `compiler/core-ir/`.
3. **Immutable Round 11 table**: byte-exact preservation of `docs/benchmarks.md` section from `## Round 11 Cross-Platform 17-Target Verification (\`AMD EPYC 9754\`, Windows x64 + Linux x64 Tier-6 ABI)` to `## Round 12:` (`9,798` UTF-8 bytes, SHA-256 `10559884f5eb31ea70e3b62ca59a125cde7765e3019953b4aabf4b5d946a795e`).
4. **Reserved `FastAotHeader` slots**: offsets `+232` (`rsv2`), `+240` (`rsv3`), `+248` (`rsv4`) remain reserved for Block-0 inline globals; new fields append at `+256`, `+264`, `+272`.
5. **Determinism & safety gates**: Zig unit tests `>= 1,161 / 1,161` (0 leaks); 4-profile parity (`dev-hotreload`, `release-patchable`, `release`, `release-lto`, exact fuel on last 3); `r01-t-fuel` single-step trap parity; `TRAP_OOM=12`; 500-round Moving-GC + `--gc-stress`; `0` FMA instructions and `0` `0x98(%rdi)|0x98(%rcx)` on strict `CompactObj8` alloc paths; `22/22` `Idio <= Orig (+10%)`; `20/20` `--assert-opt-goals`.

## Parallel Tracks

- **Track A (`region-perceus`)**: `RegionArena` (`FastAotHeader +256/+264/+272`), `ext_c8_ids` overflow side-table, Perceus `CompactObj8` in-place reuse, closed-world value-box object inlining, and receiver-owned region mutators.
- **Track B (`cha-tbaa`)**: Closed-world CHA PIC (`CompactObj8`/`CompactObj16` direct `type_id` load, linearly-separable 2-group `icmp ult`, empty-void method merging, `SwitchOp` `default: unreachable`), disjoint TBAA metadata (Perceus-safe), and `richards` state-bit jump threading.
- **Track C (`containers-json`)**: Single-pass SwissTable probing, tombstone-free `clearBucketOnDelete`, zero-alloc in-place compaction, `writeEdgeFast`, typed `Array` fast paths, O(1) `SmallVecLocal`/`arr.sort()` pre-allocation, `ext_c8_ids` integration, SIMD JSON scanning, and `awfy-havlak` specialization.
- **Track D (`win64-tier6`)**: Unlock Tier-6 `useLinuxX64FastIntrinsics()`, `canUseUnboxedAbi()`, and `expandLinuxX64InlineRuntimeFastPaths()` on `windows-x86_64-msvc`, plus strict `fp-contract=off` and `.windows` `FastAotHeader` comptime assertions.
