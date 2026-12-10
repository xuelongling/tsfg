<!-- SPDX-License-Identifier: MIT -->

# Phase 1（阶段 A）：Go 前端原生增量引擎、单通守护与直连 LSP（N1、N2、N3）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/zig-cli-and-native-frontend-convergence.md](../../../../spec/zig-cli-and-native-frontend-convergence.md)
状态：pending（`ECP: none`，待 `E1–E10` 收口后启动）
涉及仓库：`typescript`（`dev` 主力）、`tcfg`（`dev`，仅 `N3` VS Code 客户端与联调测试）

## 1. 切片 N1：`ParseCache`、前奏单例 AST、`OverlayFS` 与确定性多核 `checkerPool`

- **Owner / 仓库**：`ts-frontend` / `typescript` (`dev`)
- **行数与 DAG 护栏**：所有 `.go` 文件严格 `<= 1,500` LOC；新建独立包 `tsc/internal/tsfg/cache/`，仅依赖 `prelude`、`schema` 及上游 `internal/{ast,parser,compiler,checker,vfs,tspath}`，严禁反向依赖 `hir` 或 `lsp`。
- **执行清单**：
  - [ ] `tsc/internal/tsfg/cache/prelude_cache.go`：进程级懒初始化并冻结 `/stdlib/tsfg.d.ts`（含 Windows 盘符根前缀映射）只读 `*ast.SourceFile`，跨请求零拷贝共享。
  - [ ] `tsc/internal/tsfg/cache/parse_cache.go` 与 `overlay_fs.go`：按 `(normalizedPath, contentSha256, scriptTarget)` 缓存不可变 `*ast.SourceFile`（有界 LRU `4,096` 文件 / `256 MiB`）；实现 `磁盘根目录 (mtimeNs, size) 快筛 + 内存脏文档覆盖表` 双层 `OverlayFS`。
  - [ ] `tsc/internal/tsfg/cache/checker_pool.go` 与 `internal/tsfg/hir/session.go`：支持多核并行解析/绑定与有界 `checkerPool`（`min(GOMAXPROCS, 4)`），在 `finalize.go` / `diagnostics.go` 归并出口统一按规范化路径与符号全名确定性排序。
  - [ ] 验收：`go test -count=1 -race ./internal/tsfg/cache/... ./internal/tsfg/hir/...`；100 轮随机文件增删改序列验证「热缓存多核编译」与「冷无缓存单线程编译」产出的 `tsfg.hir.v1` JSON 与诊断 100% 逐字节一致。

## 2. 切片 N2：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护

- **Owner / 仓库**：`ts-frontend` / `typescript` (`dev`)
- **执行清单**：
  - [ ] `tsc/internal/tsfg/daemon/unified_intake.go`：支持直接输入 `{ projectRoot, rootFile, overlays[], packageDts[] }`，在单次前端调用内复用 `cache` AST 完成模块图扫描（100% 保留 `r01-forbid-js-file`、`r01-forbid-js-import`、`r05-module-escape`、`r05-module-not-found`）与 HIR 生成。
  - [ ] `tsc/internal/tsfg/daemon/{framing.go,server.go}` 与 `cmd/tsfg-frontend/frontend_command.go`：实现 16 字节定长头 `TSFGIPC1` 协议与 `--serve-native` 守护循环（支持 stdio 与本地命名管道 / Unix Domain Socket，单帧上限 `128 MiB` 超限流式丢弃防 OOM）。
  - [ ] 验收：单模块二次增量请求前端耗时 `< 5 ms`；并发/超长损坏帧/优雅 EOF 退出测试 100% 通过且零残留 goroutine。

## 3. 切片 N3：原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连

- **Owner / 仓库**：`ts-frontend`（`typescript` `dev`）+ `dx-lsp`（`tcfg` `feat/n3-native-lsp` → `dev`）
- **执行清单**：
  - [ ] `tsc/internal/tsfg/lsp/{stdio_rpc.go,workspace.go,code_lens.go}`：原生实现 `Content-Length` stdio JSON-RPC 2.0 LSP 协议，直接在 Go 进程内维护 `OverlayFS` 增量 `didOpen`/`didChange`（UTF-16 Range 增量补丁）/`didClose`、`tsfg.project.json` `.tpkg` 虚拟声明加载及全部 8 类 LSP 请求（含函数效果与热更兼容性 `codeLens`）；保持旧 `--tsfg-lsp-v1` 在过渡期向后兼容。
  - [ ] `tcfg/tooling/vscode-tsfg/lsp-client.js` 与 `tests/devtools/`：VS Code 扩展支持直连原生 `--lsp` stdio 流；新增 `> 16 MiB` 多模块+多 `.tpkg` 大工作区增量编辑与悬停/补全压测（单次响应 `< 25 ms`）。
  - [ ] 验收：`go test -count=1 -race ./internal/tsfg/lsp/...` 与 `tcfg` `tests/devtools/vscode-extension-and-cli-dx.test.mjs` 全绿，双仓分别推送 `origin/dev` 并回收 `n3-native-lsp` 工作树。
