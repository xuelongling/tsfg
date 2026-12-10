<!-- SPDX-License-Identifier: MIT -->

# tsfg 原生增量前端、C-ABI 合流与 Zig 主控 CLI 专项方案（N1–N8）

状态：planned（Phase 0 立项与 `ECP 2026-0012` / 权威规格已就绪；待 `E1–E10` 收口后进入 Phase 1 实施）
权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../spec/zig-cli-and-native-frontend-convergence.md)
变更提案：[docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md](../../../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)
进度看板：[progress.md](progress.md)
覆盖仓库：`tcfg`（集成与远端审计分支 `dev`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，活跃开发分支 `dev`）

## 1. 专项目标与双仓边界

本专项在保留官方 `typescript-go` 7.0.2 类型与容错语法分析核心的前提下，合并落地**阶段 A（Go 前端原生增量引擎与直连 LSP）**与**阶段 B（`TSFGHIR2` 二进制 HIR、`libtsfg_core_ir` C-ABI 库化及新增 Zig 0.16 主控 CLI `tooling/tsfgc/` 合流）**，彻底消除多进程冷拉起、三重 JSON 文本序列化、`8 MiB` Node LSP 桥上限、发行版 SDK `node.exe` 捆绑（`~70–90 MiB`）及工程双版本 TypeScript 依赖：

- **`typescript` 仓（`dev`）**：在 `tsc/internal/tsfg/` 单向无环包 DAG 下扩展 `cache/`（`ParseCache` + `tsfg.d.ts` 单例 AST + `OverlayFS` + 多核确定性 `checkerPool`）、`daemon/`（模块图+HIR 单通合流与 `--serve-native` 二进制帧守护）、`lsp/`（`--lsp` 原生标准 JSON-RPC 2.0 stdio 服务）与 `binhir/`（`TSFGHIR2` 确定性编码器）。
- **`tcfg` 仓（`dev`）**：在 `include/tsfg_core_ir.h` 与 `compiler/core-ir/` 下交付 `TSFGHIR2` 解码器及可复用上下文 `libtsfg_core_ir` C-ABI 库（含原生 LLVM IR AOT 入口桩发射，消除临时 `.c` + `clang-cl` 调用）；在 `tooling/tsfgc/` 下交付全功能 Zig 0.16 主控 CLI（`bin/tsfgc.exe` / `bin/tsfgc`），最终完成无 Node.js 双平台 Binary SDK 切流。
- **不可变边界**：`runtime/` 游戏发布产物（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`）100% 保持零 `libtsfg_core_ir`/LLVM/MLIR/Go 依赖；`llvm-project` 100% 只读；`tcfg` 顶层目录集合零增删；语言规则与 `VM === AOT` 按位等价零变更。

## 2. 切片全表与阶段归属（`N1`–`N8`）

| 切片 | 名称 | 归属仓库与新建/触达内聚模块 | 前置依赖 | ECP 要求 | 阶段执行单 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `N1` | Go 前端 `ParseCache`、`OverlayFS` 与确定性多核 `checkerPool` | `typescript`：`internal/tsfg/cache/{prelude_cache,parse_cache,overlay_fs,checker_pool,cache_test}.go`、`internal/tsfg/hir/session.go` | `E1–E10` 收口 | `ECP: none` | [phase-1-stage-a-go-incremental-and-native-lsp.md](phases/phase-1-stage-a-go-incremental-and-native-lsp.md) |
| `N2` | 模块图+HIR 单通合流与 `--serve-native` 二进制帧守护 | `typescript`：`internal/tsfg/daemon/{framing,unified_intake,server,daemon_test}.go`、`cmd/tsfg-frontend/frontend_command.go` | `N1` | `ECP: none` | [phase-1-stage-a-go-incremental-and-native-lsp.md](phases/phase-1-stage-a-go-incremental-and-native-lsp.md) |
| `N3` | 原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连 | `typescript`：`internal/tsfg/lsp/{stdio_rpc,workspace,code_lens,stdio_rpc_test}.go`<br>`tcfg`：`tooling/vscode-tsfg/lsp-client.js`、`tests/devtools/` | `N1`、`N2` | `ECP: none` | [phase-1-stage-a-go-incremental-and-native-lsp.md](phases/phase-1-stage-a-go-incremental-and-native-lsp.md) |
| `N4` | `TSFGHIR2` 二进制 HIR 编解码器与 JSON 双向逐位对账 | `typescript`：`internal/tsfg/binhir/{spec,writer,encode_types,encode_code,binhir_test}.go`<br>`tcfg`：`compiler/core-ir/unified/binhir/{binhir-format.h,binhir-decode.h,binhir-decode.cpp}`、`tests/core-ir/` | `N2` | `ECP: none` | [phase-2-stage-b1-binary-hir-and-core-ir-c-abi.md](phases/phase-2-stage-b1-binary-hir-and-core-ir-c-abi.md) |
| `N5` | `libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩发射 | `tcfg`：`include/tsfg_core_ir.h`、`compiler/core-ir/c-abi/{core-ir-context.h,core-ir-context.cpp,core-ir-c-abi.cpp,aot-entry-emit.h,aot-entry-emit.cpp}`、`compiler/core-ir/{CMakeLists.txt,sources.json}` | `N4` | `ECP: none` | [phase-2-stage-b1-binary-hir-and-core-ir-c-abi.md](phases/phase-2-stage-b1-binary-hir-and-core-ir-c-abi.md) |
| `N6` | Zig 主控 CLI（`tooling/tsfgc/`）核心编译、同进程 VM、AOT 链接与包/基准套件 | `tcfg`：`tooling/tsfgc/{build.zig,main.zig,args.zig,paths.zig,frontend_client.zig,core_ir_bridge.zig,aot_linker.zig,pkg_manager.zig,cmd_compile_run.zig,cmd_init_bench_trace.zig}` | `N2`、`N5` | `ECP: none` | [phase-3-stage-b2-zig-master-cli-and-node-retirement.md](phases/phase-3-stage-b2-zig-master-cli-and-node-retirement.md) |
| `N7` | Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务 | `tcfg`：`tooling/tsfgc/dap/{dap_protocol,dap_server,vm_inspector}.zig`、`tooling/tsfgc/watch/{hot_reload_service,hir_contract_diff,module_tx,tweak_rpc}.zig` | `N6` | `ECP: none` | [phase-3-stage-b2-zig-master-cli-and-node-retirement.md](phases/phase-3-stage-b2-zig-master-cli-and-node-retirement.md) |
| `N8` | 双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约刷新与 `ADR-0023` | `tcfg`：`tooling/tsfgc/cmd_release_audit.zig`、`docs/adr/0023-*.md`、`contracts/{hir.md,hir.schema.json,registry.json}`、`eng/{build-inputs.json,build-windows-sdk.mjs,build-linux-sdk.mjs}`、`docs/sdk/*.md` | `N3`、`N6`、`N7` + `ECP 2026-0012` 获批 | `ECP: docs/proposals/2026-0012-...md` | [phase-3-stage-b2-zig-master-cli-and-node-retirement.md](phases/phase-3-stage-b2-zig-master-cli-and-node-retirement.md) |

## 3. 架构红线与工程质量门禁（强制）

1. **单文件 LOC 硬上限**：`tcfg` 所有生产源码 `<= 1,200` LOC、测试文件 `<= 1,500` LOC；`typescript` 所有 `.go` 生产与测试源码 `<= 1,500` LOC，禁止向高水位存量文件堆砌逻辑。
2. **文件策略与 ECP 纪律**：全部新增文件遵守 `eng/workspace-policy.json`（无 BOM UTF-8、LF 换行、首行 SPDX 标识、小写 kebab-case 路径、受管文档零本机盘符绝对路径）。`N8` 触及 `contracts/`、`ADR-0023` 与 SDK 工具链裁剪前，必须确认 `ECP 2026-0012` 已由人工 Owner 在基线提交中变更为 `Status: accepted`。
3. **冷热确定性与双后端逐位等价**：热增量缓存编译与冷启动无缓存编译产出的 `TSFGHIR2`、`TSFGR05B` v3 字节码、`.tmeta`、AOT `.obj` 和诊断列表必须 100% 逐字节一致；保持 `VM(fused/unfused) === AOT(v2) === AOT(avx2)` 按位一致。
4. **逐项交付 `dev` 与工作树及时回收**：每个切片独立验收后立即合入并推送对应仓 `origin/dev`，更新 [`progress.md`](progress.md) commit OID 并立即执行 `git worktree remove` 回收临时工作树。

## 4. 完结全量验收定义（Definition of Done）

1. `typescript/tsc`：`go vet ./cmd/tsfg-frontend/... ./internal/tsfg/...` 与 `go test -count=1 -race ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿（含 `> 16 MiB` 大工作区 LSP 压测与 100 轮冷热增量确定性差分）。
2. `tcfg`：`zig build test`（覆盖 `runtime/` 与 `tooling/tsfgc/`）、`TSFGHIR2`/`TSFGIPC1` 250+ 轮变异 Fuzz `0` 崩溃、全量 R01 一致性语料 + 官方 TS 非 JS 语料 + `flagship-swarm-sim` 10 万实体标杆全绿。
3. 性能与瘦身指标：单模块热增量编译 `< 15 ms`（较 `~180 ms` 现状提速 `>= 12x`），冷启动 `tsfgc run hello.ts` `< 85 ms`，Windows x64 与 Linux x64 Binary SDK 净减 `>= 70 MiB` 且解压目录含 `0` 个 `node` 二进制与 `0` 个产品 `.mjs` 脚本。
4. 发布认证门禁：`eng/ecp-gate.mjs` 通过、PE32+/ELF64 运行时零编译器依赖审计通过、RF-01 双目录逐字节重现通过，刷新架构与子系统 `README.md` 后 `git mv` 归档。
