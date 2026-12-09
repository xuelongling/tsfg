<!-- SPDX-License-Identifier: MIT -->

# Phase 2：包/目录分层与构建基础设施加固

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md)
状态：pending
涉及仓库：`typescript`（`r03-unified`）、`tcfg`（`dev`）

## 目标

在不改变 `tcfg` 顶层目录拓扑（遵守 `eng/ecp-gate.mjs` 的 `repository-topology` 边界）的前提下，建立前端与运行时清晰的子包/子目录边界、结构化类型表示与完整依赖驱动的 Zig 构建图。

## 2.1 `typescript` 前端包分层与结构化 `TsfgType`

1. 将 `tsc/cmd/tsfg-frontend/` 收缩为 <100 行的薄 CLI 适配层（仅参数解析与 stdin/stdout 传输）。
2. 核心实现迁入 `tsc/internal/tsfg/` 并建立单向依赖子包与 `tsc/internal/tsfg/README.md` 模块地图：
   - `types/`：结构化 `TsfgType` AST、规范化序列化与解析（替代全前端手写字符串切分）；
   - `prelude/`：`tsfg-prelude` 声明加载；
   - `compat/`：定宽数值规则、类型兼容性、变体与 `as` 转换合法性；
   - `hir/`：HIR Schema、单态化、类/闭包布局、语句/表达式降级、校验器；
   - `borrow/`：`Span` / `ReadSpan` 借用分析与容器变更冲突检查；
   - `lsp/`：`--tsfg-lsp-v1` 语言服务与热更签名比对。

## 2.2 `tcfg/runtime` 引入 `build.zig` 与子目录分层

1. 新增 `runtime/build.zig` 统一声明 `tsfg_runtime`（`.lib` / `.dll` / `.exe`）、`tsfg-vm`（`.exe`）与全套 Zig 单元测试目标，替代 `compiler/tsfg-aot-driver.mjs` 中仅检查单文件 `mtime` 的增量编译逻辑。
2. 将 `runtime/` 内部按子域归整为 `core/`、`vm/`、`gc/`、`hot_reload/`、`ecs/`、`gpu/`、`protocol/`、`tests/`，同步刷新 `runtime/README.md`。

## 2.3 单一真源与模块图收敛

1. 确立 `tsfg-prelude.d.ts` 单一权威源文件，建立自动同步校验，消除双份手工拷贝漂移。
2. 用 Go TS 前端原生模块解析结果替代 `compiler/ts-driver.mjs` 中的正则 `import/export` 扫盘。

## 验收门禁与证据

- `typescript`：`go test ./cmd/tsfg-frontend/... ./internal/tsfg/... ./internal/checker/...`
- `tcfg`：`zig build test`（在 `tcfg/runtime`）+ `pnpm run verify` + `pnpm run test:product`
- 提交 OID 与实测证据将在本阶段完成后回填。
