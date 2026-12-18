<!-- SPDX-License-Identifier: MIT -->

# tsfg 原生前端增量引擎、C-ABI 合流与 Zig 主控 CLI 技术规格（阶段 A + B）

状态：implemented & archived（`N1`–`N8` 全量验收落地双仓 `origin/dev`；[`ECP 2026-0012`](../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md) `Status: accepted`，决策见 [`ADR-0023`](../adr/0023-zig-master-cli-and-native-compiler-convergence.md)）
日期：2026-12-10
涉及仓库：`tcfg`（自研主产品仓，分支 `dev`）、`typescript`（官方 Go TypeScript 7.0.2 前端 fork，分支 `dev`）
关联基线：[`docs/tsfg-architecture.md`](../tsfg-architecture.md)、[`docs/r01-language-contract.md`](../r01-language-contract.md)、[`docs/r00-engineering-charter.md`](../r00-engineering-charter.md)、[`docs/r02b-frontend.md`](../r02b-frontend.md)、[`docs/proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md`](../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)
专项台账：[`docs/plans/archive/2026-12-zig-cli-frontend-convergence/plan.md`](../plans/archive/2026-12-zig-cli-frontend-convergence/plan.md)

---

## 1. 背景、目标架构与治理红线

### 1.1 现状瓶颈量化总结

在当前统一生产链路中，语言前端（`typescript/` Go TS 7.0.2，`65,506` LOC 自研 Go 代码）与中后端（`tcfg/compiler/core-ir/`，`20,506` LOC C++20/MLIR/LLVM）通过 `24,102` LOC 的 Node.js 胶水层（`compiler/*.mjs` 与 `tooling/**/*.mjs`）串联，存在四项结构性开销：

1. **四进程拉起与三重 JSON 编解码**：单次 `tsfgc` 编译依次经历 `node` → `tsfg-frontend --tsfg-module-graph-v1` → `tsfg-frontend --tsfg-hir-v1` → `tsfg-core-ir --tsfg-unified-v1`，全量源码与 `tsfg.hir.v1` 经历三次 JSON 文本序列化/反序列化并通过磁盘临时文件落盘 `.tmeta`（两函数极小模块冷编译实测 `175.9–185.4 ms`）。
2. **上游增量与多核基础设施闲置**：`tsc/internal/tsfg/hir/session.go` 与 `tsc/internal/tsfg/lsp/server.go` 每次调用均从零构建 `vfstest.FromMap`、传入空解析缓存并锁定 `SingleThreaded: core.TSTrue`，重复词法/语法解析内置 `tsfg.d.ts` 前奏与未修改模块，未接入同仓 `tsc/internal/project/` 现成的 `ParseCache`、`SnapshotFS` 与多核 `checkerPool`。
3. **Node LSP 中转带宽硬顶**：`tooling/lsp/tsfg-lsp.mjs` 采用固定 `8 MiB` `SharedArrayBuffer` Worker 桥，每次编辑、悬停与补全均打包重传全工作区文档与 `.tpkg` 声明 Map。
4. **双运行时与双版本 TS 税**：产品工具链迫使发行版 Binary SDK 捆绑便携版 `toolchain/node/`（`~70–90 MiB`），并在工程侧同时维护 `npm typescript@5.9.2` 与 Go TypeScript `7.0.2`。

### 1.2 目标合流架构（阶段 A + 阶段 B + Zig 主控 CLI）

保留官方 `typescript-go` 7.0.2 作为唯一类型语义与容错语法分析核心，新增原生 **Zig 0.16 主控 CLI（`tooling/tsfgc/` → `bin/tsfgc`）** 作为全产品统一入口，直接打通常驻增量 Go 前端与进程内 C-ABI `libtsfg_core_ir` 中后端：

```mermaid
flowchart TD
    IDE["VS Code / LSP & DAP 客户端"]
    USER["开发者 / CI 构建命令"]

    subgraph TCFG_CLI ["tcfg/tooling/tsfgc/ — Zig 0.16 主控 CLI (bin/tsfgc)"]
        DISP["命令分发与项目图管理<br/>(init / check / build / run / aot / pkg / bench / trace / audit)"]
        FE_CLI["常驻前端二进制帧客户端<br/>(frontend_client.zig)"]
        CORE_BR["Core IR C-ABI 零拷贝桥<br/>(core_ir_bridge.zig)"]
        AOT_LD["原生 LLD 链接驱动<br/>(aot_linker.zig)"]
        HOT_SVC["原生三阶段热更服务<br/>(watch/hot_reload_service.zig)"]
        DAP_SVC["原生字节码 DAP 调试服务<br/>(dap/dap_server.zig)"]
    end

    subgraph GO_FE ["typescript/tsc/ — Go TS 7.0.2 增量前端 (bin/tsfg-frontend)"]
        CACHE["ParseCache + Prelude 单例 AST<br/>+ OverlayFS + 多核 CheckerPool"]
        DAEMON["--serve-native 二进制帧守护<br/>(模块图 + TSFGHIR2 单次产出)"]
        LSP_STDIO["--lsp 原生 JSON-RPC 2.0 服务<br/>(无 8MiB 限制，增量文档同步)"]
        CACHE --> DAEMON
        CACHE --> LSP_STDIO
    end

    subgraph CPP_CORE ["tcfg/compiler/core-ir/ — C-ABI 库 (libtsfg_core_ir)"]
        BIN_DEC["TSFGHIR2 二进制解码器"]
        CTX["可复用 TsfgCoreIrContext<br/>(MLIRContext + LLVM Targets)"]
        EMIT["内存直出 TSFGR05B / .tmeta /<br/>AOT .obj (含原生入口桩) / SPIR-V"]
        BIN_DEC --> CTX --> EMIT
    end

    subgraph ZIG_RT ["tcfg/runtime/ — 纯净游戏运行时 (零编译器依赖)"]
        VM_LIB["共享 bytecode/verifier + vm/ + profiler"]
        RT_BIN["tsfg_runtime.dll/.so + tsfg-runtime + tsfg-vm"]
    end

    USER --> DISP
    IDE -->|"stdio Content-Length"| LSP_STDIO
    IDE -->|"stdio Content-Length"| DAP_SVC
    DISP --> FE_CLI
    DISP --> CORE_BR
    DISP --> AOT_LD
    DISP --> HOT_SVC
    FE_CLI <-->|"TSFGIPC1 二进制管道 + TSFGHIR2"| DAEMON
    CORE_BR ==>|"同进程 C-ABI 调用"| BIN_DEC
    DISP ==>|"Zig 编译期模块复用"| VM_LIB
    DAP_SVC ==>|"直挂 DebugHook"| VM_LIB
    HOT_SVC -->|"JSON-RPC / .tpatch"| RT_BIN
    AOT_LD -->|"链接 tsfg_runtime.lib/.a"| RT_BIN
```

### 1.3 强制架构红线与治理不变量

1. **发布运行时零污染铁律**：
   - `runtime/` 构建产出的 `tsfg_runtime`（静态库与动态库）、`tsfg-runtime` 与 `tsfg-vm` **严禁**链接 `libtsfg_core_ir`、LLVM、MLIR 或 Go 运行时。
   - 仅开发者编译工具 `tooling/tsfgc/` 链接 `libtsfg_core_ir`；`release-audit` 对 PE32+ 导入表与 ELF64 `DT_NEEDED` 执行静态阻断校验。
2. **顶层目录拓扑零变更与双仓物理隔离**：
   - 不新增或删除 `tcfg` 顶层目录：Zig 主控 CLI 归属 `tooling/tsfgc/`，Core IR C-ABI 头文件归属 `include/tsfg_core_ir.h`，C-ABI 实现归属 `compiler/core-ir/c-abi/`。
   - `tcfg` 与 `typescript` 独立分支、独立工作树、独立提交并同步各自 `origin/dev`；`llvm-project` 保持 100% 只读。
3. **单文件 LOC 硬红线**：
   - `tcfg` 全部生产源码（`.zig`、`.cpp`、`.h`、`.mjs`）严格 `<= 1,200` LOC，测试文件 `<= 1,500` LOC；
   - `typescript` 全部 `.go` 生产与测试文件严格 `<= 1,500` LOC，严守 `tsc/internal/tsfg/` 单向无环包 DAG。
4. **确定性与双后端逐位等价**：
   - 启用 `ParseCache`、`OverlayFS` 与多核 `checkerPool` 后的增量编译输出，与冷启动单线程无缓存编译产出的 `TSFGHIR2`、`TSFGR05B` v3 字节码、`.tmeta`、AOT `.obj` 及诊断列表必须 **100% 逐字节 / 逐字段一致**。
   - 保持双内存平面隔离与 `VM(fused/unfused) === AOT(x86-64-v2) === AOT(avx2)` 按位执行等价。
5. **ECP 分阶段准入**：
   - 阶段 A（`N1`–`N3`）与阶段 B1（`N4`–`N5`）保持现有注册契约与工具链锁文件不变（`ECP: none`）；
   - 阶段 B2 最终切流（`N8`：SDK 剔除 `toolchain/node/`、退役 `.mjs` 产品驱动、更新 `contracts/registry.json` 与新增 `ADR-0023`）必须在 [`ECP 2026-0012`](../proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md) 获人工签批 `Status: accepted` 并进入 `dev` 基线后方可合入。

---

## 2. 切片拓扑、模块划分与前置依赖（`N1`–`N8`）

| 切片 | 所属阶段 | 切片名称 | 精确归属仓库与新建/修改模块（严控单文件 LOC） | 前置依赖 | ECP 要求 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `N1` | 阶段 A | Go 前端 `ParseCache`、`OverlayFS` 与多核确定性 `checkerPool` | **`typescript`**：新建 `tsc/internal/tsfg/cache/{prelude_cache.go,parse_cache.go,overlay_fs.go,checker_pool.go,cache_test.go}`；窄钩接入 `internal/tsfg/hir/session.go` | `E1–E10` 收口 | `ECP: none` |
| `N2` | 阶段 A | 模块图+HIR 单通合流与 `--serve-native` 常驻守护 | **`typescript`**：新建 `tsc/internal/tsfg/daemon/{framing.go,unified_intake.go,server.go,daemon_test.go}`；扩展 `cmd/tsfg-frontend/frontend_command.go` | `N1` | `ECP: none` |
| `N3` | 阶段 A | 原生 Go `--lsp` 标准 JSON-RPC 2.0 服务与 VS Code 直连 | **`typescript`**：新建 `tsc/internal/tsfg/lsp/{stdio_rpc.go,workspace.go,code_lens.go,stdio_rpc_test.go}`<br>**`tcfg`**：`tooling/vscode-tsfg/lsp-client.js`、`tests/devtools/` | `N1`、`N2` | `ECP: none` |
| `N4` | 阶段 B1 | `TSFGHIR2` 紧凑确定性二进制 HIR 编解码与双向对账 | **`typescript`**：新建 `tsc/internal/tsfg/binhir/{spec.go,writer.go,encode_types.go,encode_code.go,binhir_test.go}`<br>**`tcfg`**：新建 `compiler/core-ir/unified/binhir/{binhir-format.h,binhir-decode.h,binhir-decode.cpp}`、`tests/core-ir/binhir-parity.test.mjs` | `N2` | `ECP: none` |
| `N5` | 阶段 B1 | `libtsfg_core_ir` C-ABI 库化、上下文复用与原生 AOT 入口桩发射 | **`tcfg`**：新建 `include/tsfg_core_ir.h`、`compiler/core-ir/c-abi/{core-ir-context.h,core-ir-context.cpp,core-ir-c-abi.cpp,aot-entry-emit.h,aot-entry-emit.cpp}`；更新 `compiler/core-ir/{CMakeLists.txt,sources.json}` | `N4` | `ECP: none` |
| `N6` | 阶段 B2 | Zig 主控 CLI（`tooling/tsfgc/`）核心编译、AOT 链接、包管理与基准套件 | **`tcfg`**：新建 `tooling/tsfgc/{build.zig,main.zig,args.zig,paths.zig,frontend_client.zig,core_ir_bridge.zig,aot_linker.zig,pkg_manager.zig,cmd_compile_run.zig,cmd_init_bench_trace.zig}` | `N2`、`N5` | `ECP: none`（并行建设期） |
| `N7` | 阶段 B2 | Zig 主控 CLI 原生 DAP 调试器与三阶段热更编译服务 | **`tcfg`**：新建 `tooling/tsfgc/dap/{dap_protocol.zig,dap_server.zig,vm_inspector.zig}`、`tooling/tsfgc/watch/{hot_reload_service.zig,hir_contract_diff.zig,module_tx.zig,tweak_rpc.zig}` | `N6` | `ECP: none`（并行建设期） |
| `N8` | 阶段 B2 | 双平台零 Node.js SDK 切流、`.mjs` 驱动退役、契约注册表刷新与 `ADR-0023` | **`tcfg`**：新建 `tooling/tsfgc/cmd_release_audit.zig`、`docs/adr/0023-zig-master-cli-and-native-compiler-convergence.md`；更新 `contracts/{hir.md,hir.schema.json,registry.json}`、`eng/{build-inputs.json,build-windows-sdk.mjs,build-linux-sdk.mjs}`、`docs/sdk/*.md`；退役被替代的 `compiler/*.mjs` 与 `tooling/**/*.mjs` 产品胶水 | `N3`、`N6`、`N7` + `ECP 2026-0012` `accepted` | `ECP: docs/proposals/2026-0012-...md` |

---

## 3. 分阶段核心技术契约

### 3.1 阶段 A：Go 前端原生增量引擎、单通守护与直连 LSP（`N1`–`N3`）

#### 3.1.1 `N1`：`ParseCache`、内置前奏单例与确定性多核检查
1. **内置 `tsfg.d.ts` 单例不可变 AST（`prelude_cache.go`）**：
   - 进程启动首次编译时解析一次 `/stdlib/tsfg.d.ts`（及 Windows 盘符映射别名路径），按 `(preludeVersionHash, pathPrefix)` 冻结只读 `*ast.SourceFile`；后续所有编译与 LSP 会话零拷贝复用该语法树节点，彻底省去每次请求对千行标准库前奏的重复扫描与解析。
2. **内容寻址 `ParseCache` 与增量 `OverlayFS`（`parse_cache.go`、`overlay_fs.go`）**：
   - 以 `(normalizedVirtualPath, sha256(utf8Bytes), scriptTarget)` 为键维护有界 LRU `*ast.SourceFile` 缓存（默认上限 `4,096` 个文件或 `256 MiB` AST 估算权重，超出按 LRU 淘汰）。
   - 支持基于磁盘真实工作区根目录 + 内存脏文档覆盖表的双层 `OverlayFS`：未在编辑器打开或未脏改的模块直接按磁盘 `(mtimeNs, size)` 快速命中缓存 SHA-256 与 `*ast.SourceFile`，无需调用方跨进程传输全量文件内容。
3. **多核 `checkerPool` 与确定性归并（`checker_pool.go`）**：
   - 解除 `SingleThreaded: core.TSTrue` 硬编码，允许 `compiler.NewProgram` 并行完成文件加载与符号绑定（`binder`），并在多模块项目中启用受控 `checkerPool`（默认 `min(GOMAXPROCS, 4)`）。
   - 所有跨文件收集的诊断（`schema.Diagnostic`）、单态化实例编号（`nextTypeID` / `monoFnCache`）、导出表与全局变量槽统一在归并阶段按规范化虚拟路径与符号全名排序编号，确保多线程与单线程产出逐字节一致的 HIR 与哈希。

#### 3.1.2 `N2`：模块图+HIR 单通合流与 `--serve-native` 二进制帧守护
1. **单通磁盘/覆盖输入（消除 `--tsfg-module-graph-v1` 预拉起）**：
   - 编译请求可直接指定 `{ projectRoot, rootFile, overlays[], packageDts[] }`：前端在同一进程内用已缓存 AST 扫描传递相对 `.ts` 导入图（完整保留 `r01-forbid-js-file`、`r01-forbid-js-import`、`r05-module-escape`、`r05-module-not-found` 诊断码），随即直接构建 `compiler.Program` 并降级为 HIR，单次调用完成全部前端工作。
2. **`--serve-native` 持久二进制帧协议（`framing.go`）**：
   - 采用固定 16 字节小端帧头，支持 stdio 管道或本地命名管道（Windows `\\.\pipe\tsfg-fe-<uid>` / Linux Unix Domain Socket），单帧上限 `128 MiB`（超限立即流式丢弃并返回结构化 `r01-d-input` 错误帧，零无界内存膨胀）：

```text
Offset  Size  Field         Description
0       8     magic         ASCII "TSFGIPC1"
8       2     op            1=CompileHirBin, 2=CompileHirJson, 3=InvalidatePaths, 4=Ping, 5=Shutdown
10      2     flags         bit0=EmitTimings, bit1=IncludeModuleGraph, bit2=StrictColdVerify
12      4     payload_len   uint32 LE byte length of frame payload
```

#### 3.1.3 `N3`：原生 Go `--lsp` 标准 JSON-RPC 2.0 语言服务器
- `tsfg-frontend --lsp` 直接在 Go 进程内解析与发射标准 LSP `Content-Length: <N>\r\n\r\n<JSON-RPC 2.0>` 消息流，原生处理：
  - 生命周期与增量文档同步：`initialize`、`initialized`、`shutdown`、`exit`、`workspace/didChangeWatchedFiles`、`textDocument/didOpen`、`didChange`（UTF-16 增量 Range 应用至 `OverlayFS`）、`didSave`、`didClose`；
  - `.tpkg` 预编译包声明自动发现：扫描工作区 `tsfg.project.json` 依赖包的 `.d.ts` 并注入虚拟 `/__tpkg__/` 声明空间；
  - 语言特性：`publishDiagnostics`（合并 TS 7 + `tsfg` 借用/效果/内核/热更 ABI 签名差异诊断）、`hover`（含推导效果摘要）、`definition`、`completion`、`signatureHelp`、`documentSymbol`、`references` 与 `codeLens`（函数效果与热更兼容性标注）。
- `tooling/vscode-tsfg/lsp-client.js` 直接拉起 `tsfgc lsp`（或 `tsfg-frontend --lsp`），彻底移除 `tooling/lsp/tsfg-lsp.mjs` 的 `8 MiB` `SharedArrayBuffer` 限制。

---

### 3.2 阶段 B1：`TSFGHIR2` 二进制 HIR 与 `libtsfg_core_ir` C-ABI 进程内后端（`N4`–`N5`）

#### 3.2.1 `N4`：`TSFGHIR2` 紧凑确定性二进制格式
为彻底消除 `tsfg.hir.v1` 大型文本 JSON 的序列化与 `llvm::json` 解析开销，定义小端、4 字节对齐、零指针的扁平索引二进制格式 `TSFGHIR2`：

1. **文件头（64 字节固定大小）**：
   - `0..8`：`magic` = `"TSFGHIR2"`
   - `8..10`：`version_major` = `2` (`u16`)，`10..12`：`version_minor` = `0` (`u16`)
   - `12..16`：`section_count` (`u32`)
   - `16..24`：`total_byte_len` (`u64`)
   - `24..56`：`payload_sha256`（自字节 `64` 至末尾所有节区的 SHA-256 摘要，`[32]u8`）
   - `56..64`：`flags` (`u64`，状态位：`0=Ok`、`1=HasErrorDiagnostics`)
2. **节区目录与扁平索引表（Section Directory）**：
   - `SECT_STRINGS (1)`：去重排序 UTF-8 字符串池（`u32 count` + `u32 offsets[count+1]` + 连续 UTF-8 字节流）；所有标识符、路径、类型规范名、整数字面量十进制串与浮点位模式均以 `StrId (u32)` 引用；
   - `SECT_SPANS (2)`：定长源位置表（`{ file_str: u32, start: u32, end: u32, start_line: u32, start_col: u32, end_line: u32, end_col: u32 }`，28 字节/项）；
   - `SECT_DIAGS (3)`：结构化诊断表（`code_str`、`rule_str`、`phase_u8`、`severity_u8`、`message_str`、`span_id`）；
   - `SECT_TYPES (4)`：`TypeDecl` 扁平表（类/值类/`@component`/接口/枚举/结构体字面量的布局标记、基类、字段表切片与虚表槽切片）；
   - `SECT_GLOBALS (5)` & `SECT_MODULES (6)`：模块初始化顺序与全局槽元数据；
   - `SECT_FUNCTIONS (7)`：特化后函数表（函数名/友好键、标记位掩码、效果位掩码、捕获环境槽表切片、参数表切片、根语句块切片）；
   - `SECT_STMTS (8)` & `SECT_EXPRS (9)`：前序线性化扁平语句与表达式节点数组（以定长标签联合记录与子范围 `[first_child, child_count)` 表示树结构，解码期单次 `std::vector` 预分配零碎片构建 `unified::HirProgram`）。
3. **双向等价守卫**：
   - 提供 `binhir -> HirProgram` 与 `json -> HirProgram` 内存结构规范化比对器：在同一输入下，两条路径解码得到的 `unified::HirProgram` 及其生成的 `.tbc` / `.tmeta` / `.obj` / `.spv` 必须逐字节一致。

#### 3.2.2 `N5`：`include/tsfg_core_ir.h` C-ABI 与原生 AOT 入口发射
将 `compiler/core-ir/` 同时编译为动态/静态库 `tsfg_core_ir`（保留薄包装 `tsfg-core-ir.exe` 供独立调试），对外暴露严格版本化 C-ABI：

```c
// SPDX-License-Identifier: MIT
#ifndef TSFG_CORE_IR_H
#define TSFG_CORE_IR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TSFG_CORE_IR_ABI_VERSION 1u

typedef struct TsfgCoreIrContext TsfgCoreIrContext;

typedef enum TsfgCoreIrEmitFlags {
    TSFG_EMIT_BYTECODE       = 1u << 0,
    TSFG_EMIT_TMETA          = 1u << 1,
    TSFG_EMIT_AOT_OBJ        = 1u << 2,
    TSFG_EMIT_AOT_ENTRY_OBJ  = 1u << 3,
    TSFG_EMIT_SPIRV          = 1u << 4,
    TSFG_EMIT_DIRECT_CALLS   = 1u << 5,
    TSFG_EMIT_RELEASE_O2     = 1u << 6,
} TsfgCoreIrEmitFlags;

typedef struct TsfgCoreIrCompileOptions {
    uint32_t abi_version;          // Must equal TSFG_CORE_IR_ABI_VERSION
    uint32_t emit_flags;           // Bitmask of TsfgCoreIrEmitFlags
    uint32_t bytecode_version;     // Default 3 (TSFGR05B v3)
    uint32_t code_version;         // Hot-reload generation counter
    const char* target_triple;     // e.g. "x86_64-pc-windows-msvc" or "x86_64-unknown-linux-gnu"
    const char* module_id;         // Optional module identity string
    const char* entry_export_name; // Optional entry symbol for TSFG_EMIT_AOT_ENTRY_OBJ
    const char* emit_only_fn_ids;  // Optional comma-separated fn IDs for incremental hot patch
} TsfgCoreIrCompileOptions;

typedef struct TsfgCoreIrByteSlice {
    const uint8_t* ptr;
    size_t len;
} TsfgCoreIrByteSlice;

typedef struct TsfgCoreIrResult TsfgCoreIrResult;

TsfgCoreIrContext* tsfg_core_ir_context_create(void);
void tsfg_core_ir_context_destroy(TsfgCoreIrContext* ctx);

int32_t tsfg_core_ir_compile_hir_bin(
    TsfgCoreIrContext* ctx,
    const uint8_t* hir_bin_ptr,
    size_t hir_bin_len,
    const TsfgCoreIrCompileOptions* opts,
    TsfgCoreIrResult** out_result
);

int32_t tsfg_core_ir_compile_hir_json(
    TsfgCoreIrContext* ctx,
    const uint8_t* hir_json_ptr,
    size_t hir_json_len,
    const TsfgCoreIrCompileOptions* opts,
    TsfgCoreIrResult** out_result
);

TsfgCoreIrByteSlice tsfg_core_ir_result_bytecode(const TsfgCoreIrResult* res);
TsfgCoreIrByteSlice tsfg_core_ir_result_tmeta(const TsfgCoreIrResult* res);
TsfgCoreIrByteSlice tsfg_core_ir_result_aot_obj(const TsfgCoreIrResult* res);
TsfgCoreIrByteSlice tsfg_core_ir_result_aot_entry_obj(const TsfgCoreIrResult* res);
TsfgCoreIrByteSlice tsfg_core_ir_result_spirv(const TsfgCoreIrResult* res);
TsfgCoreIrByteSlice tsfg_core_ir_result_error_utf8(const TsfgCoreIrResult* res);
void tsfg_core_ir_result_destroy(TsfgCoreIrResult* res);

#ifdef __cplusplus
}
#endif
#endif
```

- **消除临时 C 桩与 `clang-cl` 进程拉起（`aot-entry-emit.cpp`）**：
  原 `compiler/aot/c-entry-stub.mjs` 通过拼装临时 `.c` 源码再拉起 `clang-cl.exe` 编译 AOT 主程序 `main` 入口桩。新模块直接在 `libtsfg_core_ir` 内使用 LLVM IR Builder 生成调用 `tsfg_rt_*` C-ABI 的目标平台 `.obj` 字节流（`TSFG_EMIT_AOT_ENTRY_OBJ`），使 AOT 编译只需 `libtsfg_core_ir` 内存发射 + 单次 `lld-link` / `ld.lld` 链接，彻底免除 AOT 用户侧对 `clang-cl` C 前端及系统 C 头文件的编译期调用（仅需链接静态/动态运行时库与最小 CRT 导入库）。

---

### 3.3 阶段 B2：Zig 主控 CLI 合流与零 Node.js 二进制 SDK（`N6`–`N8`）

#### 3.3.1 `N6` & `N7`：`tooling/tsfgc/` Zig 主控 CLI 模块架构
由 `tooling/tsfgc/build.zig` 构建单一原生可执行程序 `tsfgc.exe`（Windows）与 `tsfgc`（Linux），按职责拆分为全部 `<= 1,200` LOC 的深模块：

| 模块路径 | 核心职责 |
| :--- | :--- |
| `tooling/tsfgc/main.zig` / `args.zig` / `paths.zig` | CLI 参数解析、退出码契约、相对于可执行文件目录的自包含 SDK 路径发现（`bin/`、`lib/`、`include/`、`stdlib/`、`toolchain/llvm/`），零硬编码盘符 |
| `tooling/tsfgc/frontend_client.zig` | 自动拉起或连接常驻 `tsfg-frontend --serve-native` 守护进程（单次批处理支持自动优雅回收，watch/hot-reload/bench 会话跨轮复用连接），发送路径/覆盖表并接收 `TSFGHIR2` 二进制缓冲 |
| `tooling/tsfgc/core_ir_bridge.zig` | `@cImport("tsfg_core_ir.h")` 绑定封装，持有进程生命周期复用的 `*TsfgCoreIrContext`，零磁盘临时文件获取 `.tbc`、`.tmeta`、AOT `.obj`、入口 `.obj` 与 `.spv` |
| `tooling/tsfgc/cmd_compile_run.zig` | `tsfgc check`、`tsfgc build`、`tsfgc run`：在同一进程内将内存 `.tbc` 直接送入复用的 `runtime/bytecode/verifier.zig` 与 `runtime/vm/interpreter.zig` 执行（连 `tsfg-vm.exe` 子进程拉起也一并省去！），完整保留 CLI `--args` 静态类型与位宽范围校验（`r05-arg-type-mismatch`） |
| `tooling/tsfgc/aot_linker.zig` | `tsfgc aot`：将内存产出的模块 `.obj` 与入口 `.obj` 直接交由锁定 `lld-link.exe`（Windows PE32+ + 独立 `.pdb`）或 `ld.lld`（Linux ELF64 + 独立 `.debug`）与 `tsfg_runtime` 链接 |
| `tooling/tsfgc/pkg_manager.zig` | `tsfgc pkg`：`tsfg.project.json` 依赖拓扑解析、增量构建缓存、泛型模板特化归档、确定性 `.tpkg` 打包与契约哈希校验 |
| `tooling/tsfgc/cmd_init_bench_trace.zig` | `tsfgc init`（项目脚手架）、`tsfgc bench`（内置 5 套标准基准 + 五段编译耗时 JSON 报告）、`tsfgc trace`（Perfetto / Chrome Tracing JSON 导出） |
| `tooling/tsfgc/dap/{dap_protocol.zig,dap_server.zig,vm_inspector.zig}` | `tsfgc dap`：原生 stdio JSON-RPC DAP 服务器，直接驱动进程内 Zig VM `DebugHook` 实现断点、单步（自动回退未融合指令视图）、调用栈、寄存器/受管对象检视与 `.tbc` 反汇编 |
| `tooling/tsfgc/watch/{hot_reload_service.zig,hir_contract_diff.zig,module_tx.zig,tweak_rpc.zig}` | `tsfgc watch`：文件监听、Published Call Contract 静态效果与捕获布局兼容性比对、三阶段无阻塞热更（阶段 1/2 毫秒级内存产出 `.tbc` 投递解释器 → 阶段 3 后台线程调用 `libtsfg_core_ir` `--emit-only-fn-ids` + `lld` 生成 `.dll`/`.so` 补丁并原子升级 `FunctionCell`）及 `.tmeta` 双层列实时热调 |
| `tooling/tsfgc/cmd_release_audit.zig` | `tsfgc audit`：SPDX 许可证闭包核查、SBOM 生成、PE32+/ELF64 导入符号与 `x86-64-v2`/`AVX2` ISA 边界静态审计 |

#### 3.3.2 `N8`：零 Node.js 二进制 SDK 最终布局
切流完成后，Windows x64（与对称的 Linux x64）独立发行版 SDK 目录收敛为纯原生形态：

```text
tsfg-sdk-<platform>-x64/
├── bin/
│   ├── tsfgc(.exe)              # Zig 0.16 主控 CLI（唯一用户命令入口，取代 tsfgc.cmd + node.exe）
│   ├── tsfg-frontend(.exe)      # Go 1.26 TS 7.0.2 增量前端与原生 --lsp / --serve-native
│   ├── tsfg_core_ir(.dll/.so)   # C++20/MLIR/LLVM 统一编译后端 C-ABI 动态库
│   ├── tsfg-runtime(.exe)       # 纯 Zig 游戏宿主运行时可执行程序（零编译器依赖）
│   ├── tsfg-vm(.exe)            # 纯 Zig 独立字节码执行器（零编译器依赖）
│   └── tsfg_runtime(.dll/.so)   # 纯 Zig 游戏宿主动态库（零编译器依赖）
├── lib/
│   └── tsfg_runtime(.lib/.a / .dll.lib)
├── symbols/
│   └── detached .pdb / .debug symbols
├── include/
│   ├── tsfg_runtime.h           # 游戏宿主唯一公开 C-ABI
│   └── tsfg_core_ir.h           # 编译器工具链嵌入 C-ABI
├── stdlib/
│   └── tsfg-prelude.d.ts
├── toolchain/
│   ├── llvm/                    # 仅保留 lld-link / ld.lld 与必要目标运行时库（彻底移除 toolchain/node/！）
│   └── msvc/ + winsdk/ (或 linux sysroot)
├── redist/lavapipe/             # 可选 Vulkan 1.3 软件计算回退驱动
├── contracts/                   # 注册契约 Schema 与规范
├── docs/                        # 用户侧 SDK 文档
└── examples/                    # hello、c-host、flagship-swarm-sim
```

---

## 4. 量化验收指标与全量门禁（Definition of Done）

| 验收维度 | 现状基线 | 目标验收门槛 | 验证方式 |
| :--- | :--- | :--- | :--- |
| 单模块热增量编译（`.ts` → `.tbc` + `.tmeta`） | `~176–185 ms`（4 进程 + 3x JSON） | **`< 15 ms`**（提速 `>= 12x`） | `tsfgc bench --compiler-incremental` |
| 单模块冷启动编译并执行（`tsfgc run hello.ts`） | `~210+ ms`（Node + Go + C++ + Zig 4 进程） | **`< 85 ms`**（`tsfgc` 进程内直跑 `libtsfg_core_ir` + Zig VM） | 冷进程端到端计时 |
| 大工程 LSP 增量诊断 + Hover（`> 16 MiB` 工作区） | `> 8 MiB` 即触发 `SharedArrayBuffer` 溢出报错 | **100% 成功且单次响应 `< 25 ms`** | `go test ./internal/tsfg/lsp/...` 大工作区压测 |
| 冷启动 vs 热增量缓存产物确定性 | 无缓存 | **`TSFGHIR2` / `.tbc` / `.tmeta` / `.obj` SHA-256 100% 一致** | 100 轮随机编辑序列冷热双路差分 |
| 二进制 SDK 中 Node.js / `.mjs` 残留 | 捆绑 `toolchain/node/`（`~70–90 MiB`）+ `44+` `.mjs` 文件 | **`0` 个 `node` 二进制、`0` 个产品 `.mjs` 脚本，SDK 体积缩减 `>= 70 MiB`** | `tsfgc audit --sdk <unpacked-dir>` |
| 运行时与编译器依赖隔离 | PE/ELF 静态审计通过 | `tsfg_runtime*` / `tsfg-vm*` **零 `tsfg_core_ir` / LLVM / MLIR / Go 导入** | PE32+ / ELF64 导入表审计 |
| 对抗性安全鲁棒性 | `.tbc` 240 轮变异 `0` 崩溃 | **新增 `TSFGHIR2` 与 `TSFGIPC1` 250+ 轮变异 Fuzz `0` 崩溃 / `0` UB** | 对抗性 Fuzz 门禁套件 |
| 单文件 LOC 与仓库策略 | 达标 | `tcfg` 生产 `<= 1,200` LOC、`typescript` `.go` `<= 1,500` LOC、SPDX/LF/ECP 100% 通过 | `workspace-policy` + `ecp-gate` + RF-01 双路径重现 |
