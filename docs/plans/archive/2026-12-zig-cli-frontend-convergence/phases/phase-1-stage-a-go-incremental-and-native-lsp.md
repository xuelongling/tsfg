<!-- SPDX-License-Identifier: MIT -->

# Phase 1（阶段 A）：Go 前端原生增量引擎、单通守护与直连 LSP（N1、N2、N3）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：**done（`ECP: none`，`typescript` `origin/dev` `a7ad43c469` 与 `tcfg` `origin/dev` `3c6eee1` 已双仓验收并合入推送）**
涉及仓库：`typescript`（`dev` 主力，提交 `94b4c15dbb`、`831e788319`、`a7ad43c469`）、`tcfg`（`dev`，`N3` VS Code 客户端与联调测试提交 `3c6eee1`）

## 1. 切片 N1：`ParseCache`、前奏单例 AST、`OverlayFS` 与确定性多核 `checkerPool`

- **Owner / 仓库**：`ts-frontend` / `typescript` (`dev`，`94b4c15dbb` + `a7ad43c469`)
- **行数与 DAG 护栏**：所有 `.go` 文件严格 `<= 1,077` LOC（上限 `1,500`）；新建独立包 `tsc/internal/tsfg/cache/`，保持 12 包严格无环 DAG。
- **执行清单**：
  - [x] `tsc/internal/tsfg/cache/prelude_cache.go`：进程级懒初始化并冻结 `/stdlib/tsfg.d.ts`（含 Windows 盘符根前缀映射）只读 `*ast.SourceFile`，跨请求零拷贝共享。
  - [x] `tsc/internal/tsfg/cache/parse_cache.go` 与 `overlay_fs.go`：按 `(normalizedPath, contentSha256, scriptTarget)` 缓存不可变 `*ast.SourceFile`（有界 LRU `4,096` 文件 / `256 MiB`）；实现 `磁盘根目录 (mtimeNs, size) 快筛 + 内存脏文档覆盖表` 双层 `OverlayFS`，外部 JSON 默认不信任调用方 `SHA256`（`TrustInputSHA256` 门控防缓存投毒）。
  - [x] `tsc/internal/tsfg/cache/checker_pool.go` 与 `internal/tsfg/hir/session.go`：支持多核并行解析/绑定与有界 `checkerPool`（`min(GOMAXPROCS, 4)`），归并出口确定性排序。
  - [x] 验收：`go vet` + `go test -count=1 -race ./cmd/tsfg-frontend/... ./internal/tsfg/...` 12/12 包全绿；100 轮随机文件增删改冷热多核逐字节一致性与防缓存投毒回归全绿（`@verifier` #25 签收）。

## 2. 切片 N2：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护

- **Owner / 仓库**：`ts-frontend` / `typescript` (`dev`，`94b4c15dbb` + `a7ad43c469`)
- **执行清单**：
  - [x] `tsc/internal/tsfg/daemon/unified_intake.go`：单次前端调用内复用 `cache` AST 完成模块图扫描（完整保留 `r01-forbid-js-file`、`r01-forbid-js-import`、`r05-module-escape`、`r05-module-not-found`）与 HIR 生成。
  - [x] `tsc/internal/tsfg/daemon/{framing.go,server.go,listen_windows.go,listen_unix.go}` 与 `cmd/tsfg-frontend/frontend_command.go`：实现 16 字节定长头 `TSFGIPC1` 协议与 `--serve-native` 守护循环（stdio + `--listen=` 管道/套接字，`128 MiB` 超限流式丢弃）。
  - [x] 验收：单模块二次增量 `TSFGIPC1` 往返实测中位数 **`1.285 ms`**（门槛 `< 5 ms`）；400 轮对抗性 `TSFGIPC1` 变异 Fuzz 零 panic、`go test -race` 全绿（`@verifier` #25 签收）。

## 3. 切片 N3：原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连

- **Owner / 仓库**：`ts-frontend`（`typescript` `dev` `831e788319` + `a7ad43c469`）+ `integrator`（`tcfg` `dev` `3c6eee1`）
- **执行清单**：
  - [x] `tsc/internal/tsfg/lsp/{stdio_rpc.go,workspace.go,code_lens.go,stdio_rpc_test.go}`：原生实现 `Content-Length` stdio JSON-RPC 2.0 LSP 协议（`128 MiB` 帧上限、UTF-16 增量 Range 编辑、`tsfg.project.json` `.tpkg` 自动加载、全部 8 类能力与效果/热更 `codeLens`）；保留旧 `--tsfg-lsp-v1` 兼容。
  - [x] `tcfg/tooling/vscode-tsfg/{lsp-client.js,extension.js,package.json,README.md}` 与 `tests/devtools/native-lsp-launch.test.mjs`：VS Code 扩展优先直连 `bin/tsfgc(.exe) lsp` 或 `tsfg-frontend --lsp`（支持 `tsfg.frontendPath` 配置，过渡期保留旧中继回退）。
  - [x] 验收：`> 16 MiB` 工作区增量 `didChange+publishDiagnostics` 中位数 **`1.453 ms`**、Hover **`< 0.5 ms`**（门槛 `< 25 ms`）；`tcfg` `tests/devtools/native-lsp-launch.test.mjs` 3/3 与 `vscode-extension-and-cli-dx.test.mjs` 扩展激活 1/1 全绿，双仓已推送 `origin/dev`（`@verifier` #25 签收）。
