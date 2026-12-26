<!-- SPDX-License-Identifier: MIT -->

# tsfg 全栈产品演进与认证收口专项方案（E1–E10）

状态：archived（Phase 0–4 / E1–E10 全量验收通过并归档，2026-12-10）
权威规格：[docs/spec/full-product-evolution.md](../../../spec/full-product-evolution.md)
进度看板：[progress.md](progress.md)
覆盖仓库：`tcfg`（集成与远端审计分支 `dev`，立项基线 `19da2bbb7f`，E10 终验合并 `efb4a6e64f`）、`typescript`（活跃开发分支 `dev`，立项基线 `d8b44ab1cf`，终态 `b2026b0044`）

## 1. 专项目标与双仓边界

本专项全量采纳并落地 `tsfg` 五大演进方向的十个正交工程切片（`E1`–`E10`），贯穿值平面语言生产力、AOT/VM 极限性能、高阶 ECS/GPU 数据导向计算、CLI/VS Code 开发者体验与 10 万实体实战标杆工程，直至 R13 对抗性加固与双平台 SDK 发布审计闭环：

- **`tcfg` 仓（`dev`）**：承载 C++ MLIR/LLVM 中后端 `compiler/core-ir/`、AOT 链接驱动 `compiler/aot/`、模块化 Zig 运行时 `runtime/`（由 `runtime/build.zig` 统一构建）、标准库前奏 `compiler/stdlib/tsfg-prelude.{d.ts,mjs}`、深模块工具链 `tooling/`（含 `vscode-tsfg/` 与 `fuzz/`）、标杆示例 `examples/flagship-swarm-sim/` 及全套验收门禁 `tests/`。
- **`typescript` 仓（`dev`）**：承载官方 Go TypeScript 7.0.2 前端 `tsc/cmd/tsfg-frontend/`（薄 CLI `< 100` LOC）与严格单向无环包 DAG `tsc/internal/tsfg/{prelude,types,schema,compat,borrow,hir,lsp,modulegraph}`。
- **不可变边界**：`llvm-project` 100% 只读零修改；`contracts/registry.json` 9 个注册契约族（26 个文件）Schema、`semver` 与 `schemaHash` 零破坏变更（`ECP: none`）；双仓各自独立工作树与独立提交，严禁跨仓混合提交。

## 2. 切片全表与阶段归属

| 切片 | 名称 | 归属仓库与新建/触达内聚模块 | 前置依赖 | 阶段执行单 |
| :--- | :--- | :--- | :--- | :--- |
| `E1` | TypeScript 语言层纪元暂存区（`withScratch` / `ScratchSpan<T>`） | `typescript`：`internal/tsfg/{prelude,borrow/scratch_escape.go,hir/vec_scratch_calls.go}`<br>`tcfg`：`compiler/stdlib/`、`compiler/core-ir/unified/{verify-scratch-vec.cpp,bytecode/bc-lower-vec-scratch.cpp,aot/aot-vec-scratch.cpp}`、`runtime/vm/dispatch-scratch-vec.zig`、`tests/{core-ir,vm,aot,diff}/` | Phase 0 | [phase-1-value-plane-and-vm-aot-perf.md](phases/phase-1-value-plane-and-vm-aot-perf.md) |
| `E2` | 值平面 SIMD 游戏数学原语（`Vec2f..Mat4f`）与 `ByteReader`/`ByteWriter` | `typescript`：`internal/tsfg/{prelude,compat/builtins_vec_binary.go,hir/vec_scratch_calls.go}`<br>`tcfg`：`compiler/stdlib/`、`runtime/core/{vec-math,binary-codec}.zig`、`runtime/c-abi/vec-binary-abi.zig`、`include/tsfg_runtime.h`、`compiler/core-ir/unified/{bytecode,aot}/`、`tests/diff/` | Phase 0 | [phase-1-value-plane-and-vm-aot-perf.md](phases/phase-1-value-plane-and-vm-aot-perf.md) |
| `E3` | AOT 别名证明（`noalias`）、严格循环向量化管线与 `AVX2` 多版本分派 | `tcfg`：`compiler/core-ir/unified/aot/{aot-loop-simd.h,aot-loop-simd.cpp,aot-bounds-elision.cpp,aot-llvm-emit.cpp}`、`runtime/tsfg-platform.zig`、`runtime/ecs/isa-dispatch.zig`、`tests/{aot,diff,ecs}/` | Phase 0（与 `E2` 联调） | [phase-1-value-plane-and-vm-aot-perf.md](phases/phase-1-value-plane-and-vm-aot-perf.md) |
| `E4` | Zig VM 加载期预解码、超级指令融合与 `tsfgc bench` 基准套件 | `tcfg`：`runtime/vm/{predecode.zig,superinstructions.zig,interpreter.zig}`、`tooling/cli/{args.mjs,commands.mjs,cmd-bench.mjs}`、`tests/{vm,diff,devtools}/` | Phase 0 | [phase-1-value-plane-and-vm-aot-perf.md](phases/phase-1-value-plane-and-vm-aot-perf.md) |
| `E5` | ECS `With/Without/Changed` 查询过滤与多线程确定性 `CommandBuffer` | `typescript`：`internal/tsfg/{prelude,hir/ecs_gpu_v2.go}`<br>`tcfg`：`compiler/{stdlib,ecs-query-compiler.mjs}`、`runtime/ecs/{query-filters.zig,command-buffer.zig,archetype-storage.zig,query-engine.zig}`、`tests/ecs/` | `E1`、`E2` | [phase-2-ecs-and-gpu-compute-v2.md](phases/phase-2-ecs-and-gpu-compute-v2.md) |
| `E6` | GPU Compute v2（3D/Shared/Atomics）与 ECS↔Vulkan 批量桥接管线 | `typescript`：`internal/tsfg/{prelude,hir/ecs_gpu_v2.go}`<br>`tcfg`：`compiler/{stdlib,gpu-kernel-compiler.mjs}`、`compiler/core-ir/unified/spirv/spirv-shared-atomics.{h,cpp}`、`runtime/gpu/{shared-atomics.zig,ecs-gpu-bridge.zig}`、`tests/gpu/` | `E1`、`E2` | [phase-2-ecs-and-gpu-compute-v2.md](phases/phase-2-ecs-and-gpu-compute-v2.md) |
| `E7` | `tsfgc init / trace` 火焰图导出与 VS Code 扩展完整产品化 | `tcfg`：`tooling/cli/cmd-init-trace.mjs`、`runtime/tsfg-profiler.zig`、`tooling/vscode-tsfg/{package.json,extension.js,lsp-client.js,status-telemetry.js,disasm-tweak-panel.js,syntaxes/}`、`tests/devtools/` | `E4` | [phase-3-dx-tooling-and-flagship-showcase.md](phases/phase-3-dx-tooling-and-flagship-showcase.md) |
| `E8` | 10 万实体端到端实战仿真标杆工程 `examples/flagship-swarm-sim/` | `tcfg`：`examples/flagship-swarm-sim/{tsfg.project.json,tsconfig.json,README.md,src/*.ts,host/host_main.c,tweaks/}`、`tests/acceptance/flagship-swarm-sim.test.mjs` | `E1`–`E7` | [phase-3-dx-tooling-and-flagship-showcase.md](phases/phase-3-dx-tooling-and-flagship-showcase.md) |
| `E9` | PowerShell 5.1/`pwsh` 门禁兼容与对抗性 Fuzz / 并发长稳压力套件 | `tcfg`：`tests/r00/windows-check.test.mjs`、`tooling/fuzz/adversarial-runner.mjs`、`tests/release/r13-adversarial-fuzz.test.mjs` | Phase 0（终验联调 `E4`/`E5`） | [phase-4-r13-hardening-and-certification.md](phases/phase-4-r13-hardening-and-certification.md) |
| `E10` | Linux/Windows 双 SDK 对齐、二进制 ISA/依赖闭包审计、文档刷新与归档 | `tcfg`：`eng/{build-inputs.json,build-windows-sdk.mjs,build-linux-sdk.mjs}`、`tooling/release/release-audit.mjs`、`docs/sdk/*.md`、`docs/r13-release-and-rollback-runbook.md`、`{compiler,runtime,tooling}/README.md` | `E1`–`E9` | [phase-4-r13-hardening-and-certification.md](phases/phase-4-r13-hardening-and-certification.md) |

## 3. 架构红线与工程质量门禁（强制）

1. **单文件 LOC 硬红线**：`tcfg` 所有生产文件 `<= 1,200` LOC、测试文件 `<= 1,500` LOC；`typescript` 所有 `.go` 生产与测试文件 `<= 1,500` LOC，严守 `tsc/internal/tsfg/` 单向无环包 DAG。高水位存量文件一律通过独立子文件扩展，禁止突破上限。
2. **文件策略与契约零破坏**：遵守 `eng/workspace-policy.json`——无 BOM UTF-8、LF (`\n`) 换行、首行 SPDX 头（`tcfg` 为 `MIT`，`typescript` 为 `Apache-2.0`）、ASCII 小写 kebab-case 路径、受版本管理文档零本机盘符绝对路径；`contracts/registry.json` 零破坏（`ECP: none`）。
3. **语义与双后端按位等价**：保持双内存平面绝对隔离（零 `ValueArena`→`GcObject*` 混装）、零运行期编译器/LLVM/MLIR/JS-VM 依赖、零正则 AST 旁路扫描；所有 VM 超级指令与 AOT 循环向量化/多版本分派均保持严格 IEEE-754（无隐式 FMA）、`Semantic Fuel` 与首个 `Trap Code` 按位一致。
4. **构建输入集与双端 Prelude 同步**：`typescript` `prelude.go` 与 `tcfg` `compiler/stdlib/tsfg-prelude.{d.ts,mjs}` 同步通过 `tests/devtools/module-graph-and-prelude-parity.test.mjs`；`tcfg` 新增生产文件同提交更新 `eng/build-inputs.json`、`eng/build-{windows,linux}-sdk.mjs` 及对应 CMake/Zig 构建图。
5. **逐项交付 `dev` 与工作树及时回收**：每个切片独立通过验证与审查后立即合入并推送对应仓库 `origin/dev`，更新 [`progress.md`](progress.md) commit OID 并回收已退役工作树与临时产物；`dev -> main` 留待人工发布。

## 4. 分阶段推进路线与全量验收定义（Definition of Done）

| 阶段 | 执行单 | 核心里程碑产出 |
| :--- | :--- | :--- |
| Phase 0 | 本目录立项 | 锁定 [`docs/spec/full-product-evolution.md`](../../../spec/full-product-evolution.md) 与 `docs/plans/active/2026-12-full-product-evolution/` 全套执行单，推送 `tcfg` `origin/dev` |
| Phase 1 | [phase-1-value-plane-and-vm-aot-perf.md](phases/phase-1-value-plane-and-vm-aot-perf.md) | 落地 `E1`（`ScratchSpan` 语言层）、`E2`（`Vec2f..Mat4f` + `ByteReader`/`ByteWriter`）、`E3`（AOT `noalias`/循环向量化/`AVX2` 分派）、`E4`（VM 预解码/超级指令/`tsfgc bench`） |
| Phase 2 | [phase-2-ecs-and-gpu-compute-v2.md](phases/phase-2-ecs-and-gpu-compute-v2.md) | 落地 `E5`（ECS `With/Without/Changed` + 并行确定性 `CommandBuffer`）与 `E6`（GPU 3D/Shared/Atomics + ECS↔Vulkan 批量桥接） |
| Phase 3 | [phase-3-dx-tooling-and-flagship-showcase.md](phases/phase-3-dx-tooling-and-flagship-showcase.md) | 落地 `E7`（`tsfgc init/trace` + VS Code 扩展完整化）与 `E8`（10 万实体实战工程 `examples/flagship-swarm-sim/`） |
| Phase 4 | [phase-4-r13-hardening-and-certification.md](phases/phase-4-r13-hardening-and-certification.md) | 落地 `E9`（R00 零 skip + 对抗性 Fuzz/长稳压力）与 `E10`（双平台 SDK 对齐、二进制 ISA/闭包审计、文档刷新与 `git mv` 归档） |

**专项完结全量验收命令（DoD）**：

1. `typescript/tsc`：`go test -count=1 ./cmd/tsfg-frontend/... ./internal/tsfg/...`
2. `tcfg/runtime`：`zig build test`
3. `tcfg`：`pnpm run verify`（含 R00 全绿 `0 skip` 与 `tsc --noEmit` `0 err`）
4. `tcfg`：`pnpm run test:all`、`pnpm run test:acceptance:aot-diff-all` 及 `node tooling/tsfgc.mjs bench --json`
5. `tcfg`：`node --test tests/acceptance/flagship-swarm-sim.test.mjs tests/release/r13-adversarial-fuzz.test.mjs`
6. `tcfg`：`pnpm run test:linux-cross`、`pnpm run sdk:windows`、`pnpm run sdk:linux`
7. 治理终审：双仓单文件 LOC 全部达标、`E1`/`E2`/`E8` 热路径 `0` GC 分配增量、`VM === AOT(v2) === AOT(avx2)` 逐位一致、RF-01 双目录逐字节重现、PE32+/ELF64 零编译器依赖且 ISA 指令集边界审计通过。
