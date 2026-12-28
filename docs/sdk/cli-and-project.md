<!-- SPDX-License-Identifier: MIT -->

# 命令行与项目构建指南

SDK 提供纯原生 Zig 0.17.1 开发者主控 CLI `bin\tsfgc.exe`（Linux x64 SDK 为 `bin/tsfgc`）以及零编译器依赖的独立生产运行时 CLI `bin\tsfg-runtime.exe`（Linux x64 SDK 为 `bin/tsfg-runtime`）。`tsfgc` 在同一进程内调用 `libtsfg_core_ir` C-ABI 与 Zig 字节码校验器/解释器，并通过 `TSFGIPC1` 二进制帧守护与 `tsfg-frontend --serve-native` 通信，全程不依赖 Node.js。

## 1. `tsfgc` 命令行参考

```cmd
bin\tsfgc.exe <command> [options]
```

### 1.1 `tsfgc init` — 初始化标准项目脚手架

```cmd
bin\tsfgc.exe init <target-dir> [--template minimal|ecs-game|c-host] [--force]
```

| 参数 | 说明 |
| --- | --- |
| `<target-dir>` | 目标工程目录路径（若目录已存在且非空，未传 `--force` 时返回 `r12-init-dir-not-empty` 拒绝） |
| `--template <name>` | 项目模板：`minimal`（默认，零分配计算入口）、`ecs-game`（含 `@component`/`@system` 与 `tweaks/live.tweak.json`）、`c-host`（含 `@value @abi` 导出与 `host/main.c`） |
| `--force` | 允许在非空目录覆盖生成脚手架文件 |

每套模板自动生成 `tsfg.project.json`、关联 SDK `stdlib/tsfg-prelude.d.ts` 的 `tsconfig.json`、源码文件以及 `.vscode/{launch.json,tasks.json}`，生成后可直接执行 `tsfgc build`、`tsfgc run`、`tsfgc aot`、`tsfgc trace` 与 VS Code F5 调试。非法模板名返回 `r12-init-invalid-template`，目标路径为非目录文件返回 `r12-init-target-not-dir`。

### 1.2 `tsfgc run` — 解释执行单个 `.ts` 文件或预编译 `.tbc` 字节码

```cmd
bin\tsfgc.exe run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]
```

| 参数 | 说明 |
| --- | --- |
| `--entry <fn>` | 指定入口导出函数名（或 `.tbc` 函数序号），默认为 `main` |
| `--args a,b` | 逗号分隔的实参列表（支持类型前缀并校验形参类型，见下节） |
| `--fuel N` | 指定最大执行燃料步数（默认 `100000`），超限时触发 `r01-t-fuel` Trap |
| `--unfused` | 关闭加载期超级指令融合，在预解码未融合指令视图上执行（用于差分对账与底层诊断；磁盘 `.tbc` 不变） |
| `--profile-trace <path>` | 输出 Chrome Trace 兼容的 JSON 性能采样文件（成功与 Trap 路径均落盘） |
| `--breakpoint-pc N` | 在指定字节码 PC 位置触发断点并返回调试状态（挂载 `DebugHook` 时自动切回未融合指令视图以保证单步零偏差） |

**`--args` 参数语法与类型校验**：
- 裸整数（如 `6,4`、`-12`）自动按目标形参整数类型检查范围并绑定；裸小数仅可绑定到浮点形参。
- 显式类型前缀：`i8:`、`i16:`、`i32:`、`i64:`、`isize:`、`u8:`、`u16:`、`u32:`、`u64:`、`usize:`、`f16:`、`f32:`、`f64:`、`bool:`、`string:`。
- 关键字：`true`、`false`、`null`、`undefined`。
- 若显式前缀与入口函数静态形参类型不匹配或整数字面量越界，CLI 返回 `{"status":"reject","code":"r05-arg-type-mismatch"}` 并以退出码 `2` 结束，不做静默截断。

**结果 JSON 字段、状态码与退出码**：
- 退出码：`0` 表示执行成功（`status: "ok"`）；`2` 表示用法错误、编译拒绝、参数类型不匹配、运行期 Trap 或未捕获异常。
- 若脚本调用 `console.log(msg)`，输出行会先写入 `stdout`，最后一行仍为完整结果 JSON 对象；`console.warn`/`console.error`/`console.assert(false)` 写入 `stderr`。
- 结果字段按 `tag`（见 `include\tsfg_runtime.h` 中 `TsfgValTag`）解释：`i32`/`u32` 为 32 位整数视图，`i64Str`/`u64Str` 为无损十进制 64 位整数字符串（避免 JSON 超过 $2^{53}$ 的精度损失），`f32Bits`/`f64Bits` 为 IEEE-754 十六进制位模式，`bool` 为布尔值，`str` 为字符串内容，`fuelConsumed` 为本次请求消耗的燃料步数。
- Trap 时 VM 与 AOT 统一输出 `status: "trap"`、`code: "r01-t-*"`（对照表见 `contracts\traps.json`）与 `fuelConsumed`。

| `status` | 常见 `code` | 退出码 | 含义 |
| --- | --- | --- | --- |
| `ok` | `""` | `0` | 入口函数正常返回 |
| `trap` | `r01-t-*`（见 `contracts\traps.json`） | `2` | 触发确定性运行时 Trap（除零、越界、燃料耗尽、移位越界、非法 UTF-8 等） |
| `managed_exception` | `r01-e-uncaught` | `2` | 抛出未捕获的受管异常 |
| `reject` | `r05-arg-type-mismatch` | `2` | CLI 参数与入口函数静态形参类型不匹配或整数字面量越界 |
| `invalid_request` | `r05-request-arity` / `r05-request-function` | `2` | 实参数量不匹配或入口函数不存在 |
| `execution_abort` | `r05-execution-abort-budget` / `r05-execution-abort-oom` | `2` | 超出物理指令硬上限或受管堆/暂存区内存上限 |

### 1.3 `tsfgc aot` — 编译为原生可执行文件或动态库

```cmd
bin\tsfgc.exe aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so|hot-dll|hot-so|obj] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]
```

| 参数 | 说明 |
| --- | --- |
| `--target <triple>` | 目标平台：`windows-x86_64-msvc`（默认）或 `linux-x86_64-gnu` |
| `--mode exe\|dll\|so\|hot-dll\|hot-so\|obj` | 输出形态（默认 `exe`）：`exe` 生成独立可执行文件；`dll`/`so` 生成自带独立私有运行时（静态链接 `tsfg_runtime`）的共享动态库；`hot-dll`（Windows）/`hot-so`（Linux）生成**宿主共享运行时动态模块**（不内置私有运行时，导出 `tsfg_hot_bind_host_api` 绑定宿主的共享 `TsfgEngineHandle`，与宿主共用 GC 堆、全局槽、宿主 FFI 注册表与热更分派）；`obj` 仅输出未链接目标文件 |
| `--profile debug\|release` | `debug` 使用 `/Od`；`release` 使用 `-O2` 严格 IEEE-754 循环/向量化优化管线（含 `noalias`、广义边界消除、零隐式 FMA）并保留安全检查与分离 `.pdb` 符号（默认 `release`） |
| `--out <path>` | 指定输出 `.exe`、`.dll` 或 `.so` 路径，Windows 标准模式同目录自动生成配套 `.pdb` 符号文件 |
| `--entries a,b` | 在 `dll`/`so` 模式下同时导出多个入口函数 |
| `--fast-dev` | 仅限开发态快速原生链接（`--opt=O0` + `/DEBUG:NONE`，无 `.pdb`），禁止与 `--profile release`、`tsfgc build` 或发布打包混用 |
| `--emit-only-fn-ids a,b` | 冻结全模块 `fn_id`/闭包/全局槽序号，仅重编指定函数（兄弟函数经 `tsfg_rt_call_hot` 调用），用于极速原生热更补丁 |
| `--timings` / `--report <path>` | 在 CLI 终端 JSON 或侧车报告中输出五段单调时钟耗时 `timingsMs`（`frontendSnapshot`、`hirCoreIr`、`bytecodeEmit`、`mlirLlvmCodegen`、`lldLink`、`total`），不写入任何编译产物字节流 |
| `--run` | 在 `exe` 模式下编译完成后立即执行，并配合 `--args` 传递参数 |

- `--mode dll` / `--mode so` 与 `--mode hot-dll` / `--mode hot-so` 的选型差异：
  - **`dll` / `so`（独立私有运行时）**：静态链接独立 `tsfg_runtime` 实例，适合外部进程通过纯 C 导出函数直接调用、无需共享 `TsfgEngineHandle` 的场景。
  - **`hot-dll` / `hot-so`（共享宿主运行时，推荐嵌入游戏引擎使用）**：不链接私有运行时，模块导出 `tsfg_hot_bind_host_api(const TsfgHostApi*)`、`tsfg_hot_bind_cell_map`、`tsfg_hot_export_<export>` 以及 `tsfg_hot_module_fn_count` / `tsfg_hot_module_get_fn`；宿主加载动态库后先绑定宿主 `TsfgHostApi`，随后直接与宿主 `TsfgEngineHandle` 共享堆对象、ECS 状态、通过 `tsfg_rt_register_host_fn` 注册的 `declare function` 原生 FFI 以及热更新分派表。

**双 ISA 自动多版本与 `TSFG_FORCE_ISA=x86-64-v2`**：
- 在 `release` 模式下，纯值 `@system` SoA 内核同时发射 `<sym>_v2`（`x86-64-v2` 基线，无 AVX/AVX2/AVX-512）与 `<sym>_avx2`（`+avx2,-fma,-fma4,-avx512f`，零隐式 FMA）两套入口。
- 运行时启动时经 CPUID Leaf 7 `AVX2` 与 OS `XGETBV` YMM 状态探测自动择优分派，缺失硬件或 OS 支持时默认 fail-closed 回退至 `x86-64-v2`。
- 设置环境变量 `TSFG_FORCE_ISA=x86-64-v2`（亦接受 `x86_64_v2`、`v2`、`baseline`）可强制锁定 `<sym>_v2` 基线入口，便于在支持 AVX2 的开发机上同机执行 `VM === AOT(x86-64-v2) === AOT(avx2)` 三路逐位差分校验。

### 1.4 `tsfgc build` — 构建项目与 `.tpkg` 包

```cmd
bin\tsfgc.exe build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll|so|hot-dll|hot-so] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--timings] [--report <path>]
```

读取 `<project-dir>\tsfg.project.json`，默认启用基于内容哈希的增量编译缓存，输出：
- `.tbc` — 经验证的字节码模块
- `.tmeta` — ABI、反射、ECS 组件与系统查询元数据；开启 `--strip-reflection`（或 `--reflection stripped`）时，在保持 `tsfg.tmeta` v1.0.0 契约、导出函数名、`@abi` 字段名、物理布局与 `queries` 冲突图不变的前提下，将非 `@abi` 内部字段归一化为 `f0..fN`、非导出函数归一化为 `fn_<ordinal>` 并保持双目录 RF-01 逐字节一致
- `.tsfgabi` — 稳定 ABI 契约描述
- `.tpkg` — 自包含预编译包（内含 `.tbc`、`.tmeta`、`.tsfgabi`、`.d.ts`、规范排序的包实现模块 `sourceModules`/`entryModule`、导出函数已验证效果契约及预验证泛型模板；下游项目在 `tsfg.project.json` 声明 `dependencies` 后，无论 `tsfgc build`、`tsfgc run` 还是 `tsfgc aot --mode hot-dll` 均可直接链接调用跨包函数与类，且保持旧版 v1 `.tpkg` 向后兼容验证）
- Zig `extern` 绑定文件与 `.d.ts` 声明
- 当指定 `--aot` 时，额外生成原生 `.exe`/`.dll`/`.so`（支持 `--mode hot-dll`/`hot-so` 宿主共享模块）与 `.pdb`（正式项目构建显式拒绝 `--fast-dev`）
- 指定 `--timings` / `--report <path>` 时仅在终端 JSON 或侧车报告输出 `timingsMs`，不影响产物 SHA-256 确定性

### 1.5 `tsfgc bench` — 标准化性能基准与双后端等价验证

```cmd
bin\tsfgc.exe bench [filter|file.ts|dir] [--json] [--report <path>] [--iters N] [--warmup W]
```

| 参数 | 说明 |
| --- | --- |
| `filter\|file.ts\|dir` | 可选；省略时运行全部 5 组内置标准基准，支持逗号分隔 ID/分类过滤（如 `scalar-loop,ecs-soa-integrate`）或指向自定义 `.ts` 文件/目录 |
| `--json` | 以结构化 JSON 格式输出基准报告（默认打印人类可读汇总表） |
| `--report <path>` | 将完整 JSON 基准报告写入指定文件 |
| `--iters N` | 覆盖每个工作负载的正式测量迭代次数（正整数） |
| `--warmup W` | 覆盖预热轮次（非负整数，默认 `1`） |

内置 5 组标准基准工作负载：`scalar-loop`（标量数值密集循环）、`poly-dispatch`（多态类与闭包调用）、`zero-gc-span`（零 GC 借用视图批处理）、`ecs-soa-integrate`（ECS 10 万行 SoA 积分）、`binary-codec`（显式 LE/BE 二进制编解码）。每个工作负载自动执行三路逐位等价校验 **`VM(fused) === VM(unfused) === AOT`**（全部一致返回退出码 `0`，出现任何偏差返回 `status: "equivalence_mismatch"` 与退出码 `2`），并汇报吞吐耗时、融合/AOT 加速比、加载期预解码内存占用（`rawTbcBytes`、`hotUnfusedBytes`、`hotFusedBytes`、`coldSideTableBytes`、`fusedSuperinstructions`、`fusionBreakdown`）、GC 分配计数与五段编译耗时。

### 1.6 `tsfgc trace` — 统一 Perfetto / Chrome Tracing 火焰图导出

```cmd
bin\tsfgc.exe trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] --out <trace.json>
```

| 参数 | 说明 |
| --- | --- |
| `<entry.ts>` | 待追踪的 TypeScript 入口文件 |
| `--tier vm\|aot` | 执行层级：`vm`（默认，通过 Zig 解释器与 `runtime/tsfg-profiler.zig` 采集）或 `aot`（原生执行并记录 QPC 耗时与 GC 摘要） |
| `--entry <fn>` / `--args a,b` / `--fuel N` | 指定入口导出函数、参数列表与燃料预算（默认 `main`、`100000`） |
| `--gpu` | 即使源码不含 `@gpu_kernel` 也显式记录 GPU 追踪轨（源码包含 `@gpu_kernel` 时自动采集 SPIR-V 与核函数区间） |
| `--out <trace.json>` | 必填；输出的 Chrome Trace Event Format JSON 路径（含 `ph: "X"` 完整时间跨度事件，可直接导入 Perfetto UI 或 `chrome://tracing`） |

`tsfgc trace` 统一汇总 `compile`（五段编译）、`exec`（VM/AOT 执行帧）、`gc`（Young/Old 回收统计）、`ecs`（调度分析与 Wave Worker 区间）与 `gpu` 事件域，且开启追踪完全不改变 `.tbc` / `.tmeta` / `.tpkg` 产物的 SHA-256 字节。

### 1.7 `tsfgc inspect` — 检查编译产物

```cmd
bin\tsfgc.exe inspect <artifact.tbc | .tmeta | .tsfgabi | .tpkg | .d.ts>
```

以 JSON 格式打印字节码函数表与指令统计、组件/系统元数据、ABI 摘要、`.tpkg` 导出清单或 `.d.ts` 导出摘要。

### 1.8 `tsfgc check` / `tsfgc pkg` / `tsfgc lsp` / `tsfgc dap` / `tsfgc service` / `tsfgc audit`

```cmd
:: 仅执行静态类型、借用、效果与 Core IR 校验（不落盘运行）
bin\tsfgc.exe check .\src\main.ts

:: 预编译包打包与完整性校验（.tpkg）
bin\tsfgc.exe pkg verify .\dist\my_pkg.tpkg

:: 启动原生 JSON-RPC 2.0 Language Server（stdio，拉起并监管 tsfg-frontend --lsp）
bin\tsfgc.exe lsp

:: 启动原生进程内 Zig VM Debug Adapter Protocol 调试服务（stdio）
bin\tsfgc.exe dap

:: 启动原生三阶段文件监听热重载与实时参数热调服务
bin\tsfgc.exe service --watch .\src\game.ts --tier three_phase --fast-link --timings --tweak-file .\tweaks\live.tweak.json --tmeta .\dist\game.tmeta

:: 审计发行版 SDK（零 Node.js、PE32+/ELF64 运行时隔离与 x86-64-v2 ISA 边界；无 llvm-objdump 时可加 --skip-isa）
bin\tsfgc.exe audit --sdk "%SDK%" --skip-isa
```

- `--tier bytecode` 监听保存事件并增量重编译为热更新字节码；`--tier native` / `--tier three_phase` 生成原生热更补丁，配合 `--fast-link` 启用局部 `--emit-only-fn-ids` 与快速开发链接，`--timings` 在响应中附带五段耗时。
- `--tweak-file <params.json>` 与 `--tmeta <file.tmeta>` 监听参数文件变更，经 `tsfg-runtime.exe --serve` 的 `tweak_components` 事务原子刷新 ECS 组件双层存储（SoA 列缓冲 + AoS 镜像）并递增 `last_changed_tick` 以唤醒 `Changed<T>` 系统；在任何校验或借用冲突失败时零字节回滚并返回 `r09-tweak-*` / `r01-t-borrow-conflict` / `r01-t-invalid-handle`。

### 1.9 `tsfgc version` / `tsfgc help`

```cmd
bin\tsfgc.exe version
bin\tsfgc.exe help
```

**临时目录环境变量**：编译器与随包一致性工具按优先级读取 `TSFG_TEMP_DIR` -> `TEMP` -> `TMP` -> 系统默认临时目录。若默认 `%TEMP%` 不可写或受沙箱限制，可显式设置 `TSFG_TEMP_DIR=<writable-dir>`。

## 2. VS Code 扩展完整工作流（`tooling/vscode-tsfg/`）

SDK 随包附带零外部 npm 运行期依赖的 VS Code 扩展（`tooling/vscode-tsfg/`，v1.1.0，要求 VS Code `^1.90.0`），提供端到端 IDE 开发体验：

- **持久双向 LSP 客户端（`lsp-client.js`）**：按顺序优先拉起 `bin/tsfgc(.exe) lsp` 或原生 `tsfg-frontend --lsp`（消除历史 `8 MiB` 缓冲上限），实现标准 stdio `Content-Length` 帧 JSON-RPC 2.0 协议，完整支持 `initialize`、`didOpen`/`didChange`/`didSave`/`didClose`、实时 `DiagnosticCollection` 诊断渲染、`HoverProvider`（显示函数推导效果卡片）、`DefinitionProvider`、`CompletionItemProvider` 与进程异常退出后的指数退避自动重连。
- **函数效果与热更兼容性 CodeLens**：在每个函数定义上方直接展示推导出的静态效果摘要（如 `no_alloc`、`no_gc`、`no_host_io`）与热更新兼容状态，可由 `tsfg.lsp.enableCodeLens` 开关控制。
- **热更五段耗时实时状态栏（`status-telemetry.js` → `tsfgc service --watch --timings`）**：在底部状态栏持续显示当前执行 Tier（`VM` / `AOT` / `VM/AOT`）、监听状态及最近一次热更补丁的五段耗时明细（`frontendSnapshot`、`hirCoreIr`、`bytecodeEmit`、`mlirLlvmCodegen`、`lldLink`、`total`）。
- **只读虚拟 `.tbc` / `.tmeta` 反汇编预览与 `.tweak.json` 实时调参面板（`disasm-tweak-panel.js`）**：通过 `TextDocumentContentProvider` 一键以只读虚拟文档预览当前 `.ts` 对应的 `.tbc` 字节码反汇编和 `.tmeta` 组件/Query 布局，并通过内置 Webview 参数面板实时编辑 `.tweak.json` 触发热调。
- **TextMate 语法注入与统一 DAP 调试**：`syntaxes/tsfg.tm-language.json` 高亮 tsfg 装饰器与定宽标量/视图类型；内置 `tsfg` DAP 调试配置代码片段连接 `tsfgc dap`。

| 命令 ID | 默认快捷键 | 功能 |
| --- | --- | --- |
| `tsfg.inspectBytecode` | `Ctrl+Alt+B` | 打开当前 `.ts` 对应的只读 `.tbc` 字节码反汇编虚拟视图 |
| `tsfg.inspectTmeta` | `Ctrl+Alt+M` | 打开当前 `.ts` 对应的只读 `.tmeta` 组件与 Query 布局虚拟视图 |
| `tsfg.openTweakPanel` | `Ctrl+Alt+T` | 打开 `.tweak.json` 可视化实时调参面板 |
| `tsfg.startHotReload` | `Ctrl+Alt+R` | 启动 `tsfgc service --watch --timings` 热更监听与状态栏遥测 |
| `tsfg.stopHotReload` | — | 停止热更监听服务 |
| `tsfg.restartLanguageServer` | — | 手动重启持久 `tsfgc lsp` 进程 |
| `tsfg.initProject` | — | 交互式调用 `tsfgc init` 初始化新项目 |
| `tsfg.captureTrace` | — | 调用 `tsfgc trace` 采集 Perfetto / Chrome Trace 火焰图 |

常用扩展配置项：`tsfg.tsfgcPath`、`tsfg.frontendPath`（可选，直连 `tsfg-frontend --lsp`）、`tsfg.hotReload.tier`（`three_phase` 默认）、`tsfg.hotReload.fastLink`、`tsfg.hotReload.autoStart`、`tsfg.lsp.enableCodeLens`、`tsfg.lsp.maxReconnectAttempts`、`tsfg.tweak.filePath`（默认 `tweaks/live.tweak.json`）。

## 3. `tsfg.project.json` 配置格式

```json
{
  "name": "combat_rules",
  "version": "1.0.0",
  "entries": [
    "src/main.ts",
    "src/damage.ts"
  ],
  "entryFile": "src/main.ts",
  "entryFunction": "tick",
  "reflection": "full",
  "effectPolicies": [
    {
      "entry": "tick",
      "forbid": ["heap_alloc", "gc_touch", "host_io"]
    }
  ],
  "dependencies": [
    {
      "name": "math_pkg",
      "path": "../math_pkg/dist/math_pkg.tpkg"
    }
  ]
}
```

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `name` | 是 | 项目与输出包名 |
| `version` | 是 | 项目语义化版本号 |
| `entries` | 是 | 参与编译的 `.ts` 源文件相对路径列表 |
| `entryFile` | 否 | 指定主入口文件（默认取 `entries` 第一项） |
| `entryFunction` | 否 | 指定默认导出入口函数 |
| `dependencies` | 否 | 依赖的预编译 `.tpkg` 本地包列表（使用 `path` 指定包路径，同时兼容旧字段名 `packagePath`） |
| `components` / `systems` | 否 | 可选覆盖项；省略时编译器自动从源码的 `@component`/`@system` 声明提取 |
| `reflection` | 否 | `.tmeta` 反射模式：`"full"`（默认）或 `"stripped"`（发行裁剪非 `@abi` 内部符号名） |
| `effectPolicies` | 否 | 项目入口效果策略数组 `[{ "entry": "<fn>", "forbid": ["heap_alloc"\|"gc_touch"\|"host_io"] }]`，按最短违规调用链静态拦截 |

## 4. 独立运行时 `tsfg-runtime.exe` 用法

`bin\tsfg-runtime.exe`（Linux 下为 `bin/tsfg-runtime`）零编译器依赖，适合直接部署到运行环境执行已编译的 `.tbc` 字节码：

```cmd
:: 查看运行时 ABI 版本与子系统信息
bin\tsfg-runtime.exe --info
bin\tsfg-runtime.exe --version

:: 校验字节码合法性
bin\tsfg-runtime.exe --verify .\dist\my_game.tbc

:: 直接运行指定函数（支持导出函数名或数字序号；可选 --init-fns、--args、--frames、--profile-trace）
bin\tsfg-runtime.exe --run .\dist\my_game.tbc main --args 6,4
bin\tsfg-runtime.exe --run .\dist\my_game.tbc 0 --args 6,4

:: 启动持久化 JSON-RPC 宿主会话（支持热更新、回滚、断点、Schema 迁移事务与 --tmeta 实时参数热调）
bin\tsfg-runtime.exe --serve .\dist\my_game.tbc --tmeta .\dist\my_game.tmeta
```

> 底层解释器 `bin\tsfg-vm.exe` 从 `stdin` 读取 `.tbc` 二进制流（如 `type .\dist\my_game.tbc | bin\tsfg-vm.exe --run 0`，支持 `--unfused`、`--bench <fnIdx> <iters> --warmup <W>`、`--verify-only` 与 `--profile-trace`），运行 `bin\tsfg-vm.exe --help` 查看完整选项。
>
> 如需对解压后的 SDK 目录执行离线完整性、零 Node.js 与运行时依赖隔离自检，可执行（设置 `TSFG_LLVM_OBJDUMP` 时可省略 `--skip-isa` 执行完整 ISA 审计）：
> ```cmd
> "%SDK%\bin\tsfgc.exe" audit --sdk "%SDK%" --skip-isa
> ```
