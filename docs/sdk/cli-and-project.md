<!-- SPDX-License-Identifier: MIT -->

# 命令行与项目构建指南

SDK 提供统一的开发者 CLI `bin\tsfgc.cmd` 以及独立的生产运行时 CLI `bin\tsfg-runtime.exe`。

## 1. `tsfgc` 命令行参考

```cmd
bin\tsfgc.cmd <command> [options]
```

### 1.1 `tsfgc run` — 解释执行单个 `.ts` 文件或预编译 `.tbc` 字节码

```cmd
bin\tsfgc.cmd run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]
```

| 参数 | 说明 |
| --- | --- |
| `--entry <fn>` | 指定入口导出函数名（或 `.tbc` 函数序号），默认为 `main` |
| `--args a,b` | 逗号分隔的实参列表（支持类型前缀并校验形参类型，见下节） |
| `--fuel N` | 指定最大执行燃料步数（默认 `100000`），超限时触发 `r01-t-fuel` Trap |
| `--profile-trace <path>` | 输出 Chrome Trace 兼容的 JSON 性能采样文件（成功与 Trap 路径均落盘） |
| `--breakpoint-pc N` | 在指定字节码 PC 位置触发断点并返回调试状态 |

**`--args` 参数语法与类型校验**：
- 裸整数（如 `6,4`、`-12`）自动按目标形参整数类型检查范围并绑定；裸小数仅可绑定到浮点形参。
- 显式类型前缀：`i8:`、`i16:`、`i32:`、`i64:`、`isize:`、`u8:`、`u16:`、`u32:`、`u64:`、`usize:`、`f16:`、`f32:`、`f64:`、`bool:`、`string:`。
- 关键字：`true`、`false`、`null`、`undefined`。
- 若显式前缀与入口函数静态形参类型不匹配或整数字面量越界，CLI 返回 `{"status":"reject","code":"r05-arg-type-mismatch",...}` 并以退出码 `2` 结束，不做静默截断。

**结果 JSON 字段、状态码与退出码**：
- 退出码：`0` 表示执行成功（`status: "ok"`）；`2` 表示用法错误、编译拒绝、参数类型不匹配、运行期 Trap 或未捕获异常。
- 若脚本调用 `console.log(...)`，输出行会先写入 `stdout`，最后一行仍为完整结果 JSON 对象；`console.warn`/`console.error`/`console.assert(false)` 写入 `stderr`。
- 结果字段按 `tag`（见 `include\tsfg_runtime.h` 中 `TsfgValTag`）解释：`i32`/`u32` 为 32 位整数视图，`i64Str`/`u64Str` 为无损十进制 64 位整数字符串（避免 JSON 超过 $2^{53}$ 的精度损失），`f32Bits`/`f64Bits` 为 IEEE-754 十六进制位模式，`bool` 为布尔值，`str` 为字符串内容，`fuelConsumed` 为本次请求消耗的燃料步数。
- Trap 时 VM 与 AOT 统一输出 `status: "trap"`、`code: "r01-t-*"`（对照表见 `contracts\traps.json`）与 `fuelConsumed`。

| `status` | 常见 `code` | 退出码 | 含义 |
| --- | --- | --- | --- |
| `ok` | `""` | `0` | 入口函数正常返回 |
| `trap` | `r01-t-*`（见 `contracts\traps.json`） | `2` | 触发确定性运行时 Trap（除零、越界、燃料耗尽、移位越界、非法 UTF-8 等） |
| `managed_exception` | `r01-e-uncaught` | `2` | 抛出未捕获的受管异常 |
| `reject` | `r05-arg-type-mismatch` | `2` | CLI 参数与入口函数静态形参类型不匹配或整数字面量越界 |
| `invalid_request` | `r05-request-arity` / `r05-request-function` | `2` | 实参数量不匹配或入口函数不存在 |
| `execution_abort` | `r05-execution-abort-budget` / `r05-execution-abort-oom` | `2` | 超出物理指令硬上限或受管堆内存上限 |

**临时目录与环境变量**：
- 编译器与随包一致性工具按优先级读取 `TSFG_TEMP_DIR` -> `TEMP` -> `TMP` -> 系统默认临时目录。若默认 `%TEMP%` 不可写或受沙箱限制，可显式设置 `TSFG_TEMP_DIR=<可写目录>`。

### 1.2 `tsfgc aot` — 编译为原生可执行文件或动态库

```cmd
bin\tsfgc.cmd aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]
```

| 参数 | 说明 |
| --- | --- |
| `--mode exe\|dll\|so` | 生成独立可执行文件（`.exe`）或共享动态库（`.dll`/`.so`），默认 `exe` |
| `--profile debug\|release` | `debug` 使用 `/Od`；`release` 使用 `/O2` 并保留安全检查与分离 `.pdb` 符号（默认 `release`） |
| `--out <path>` | 指定输出 `.exe` 或 `.dll` 路径，标准模式同目录自动生成配套 `.pdb` 符号文件 |
| `--entries a,b` | 在 `dll`/`so` 模式下同时导出多个入口函数 |
| `--fast-dev` | 仅限开发态快速原生链接（`--opt=O0` + `/DEBUG:NONE`，无 `.pdb`），禁止与 `--profile release`、`tsfgc build` 或发布打包混用 |
| `--emit-only-fn-ids a,b` | 冻结全模块 `fn_id`/闭包/全局槽序号，仅重编指定函数（兄弟函数经 `tsfg_rt_call_hot` 调用），用于极速原生热更补丁 |
| `--timings` / `--report <path>` | 在 CLI 终端 JSON 或侧车报告中输出五段单调时钟耗时 `timingsMs`（`frontendSnapshot`、`hirCoreIr`、`bytecodeEmit`、`mlirLlvmCodegen`、`lldLink`、`total`），不写入任何编译产物字节流 |
| `--run` | 在 `exe` 模式下编译完成后立即执行，并配合 `--args` 传递参数 |

### 1.3 `tsfgc build` — 构建项目与 `.tpkg` 包

```cmd
bin\tsfgc.cmd build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--timings] [--report <path>]
```

读取 `<project-dir>\tsfg.project.json`，默认启用基于内容哈希的增量编译缓存，输出：
- `.tbc` — 经验证的字节码模块
- `.tmeta` — ABI、反射、ECS 组件与系统查询元数据；开启 `--strip-reflection`（或 `--reflection stripped`）时，在保持 `tsfg.tmeta` v1.0.0 契约、导出函数名、`@abi` 字段名、物理布局与 `queries` 冲突图不变的前提下，将非 `@abi` 内部字段归一化为 `f0..fN`、非导出函数归一化为 `fn_<ordinal>` 并保持双目录 RF-01 逐字节一致
- `.tsfgabi` — 稳定 ABI 契约描述
- `.tpkg` — 自包含预编译包（内含 `.tbc`、`.tmeta`、`.tsfgabi`、`.d.ts`、导出函数已验证效果契约及预验证泛型模板；下游项目可在无原始 `.ts` 源码的情况下直接依赖并校验跨包效果门禁）
- Zig `extern` 绑定文件与 `.d.ts` 声明
- 当指定 `--aot` 时，额外生成原生 `.exe`/`.dll` 与 `.pdb`（正式项目构建显式拒绝 `--fast-dev`）
- 指定 `--timings` / `--report <path>` 时仅在终端 JSON 或侧车报告输出 `timingsMs`，不影响产物 SHA-256 确定性

### 1.4 `tsfgc inspect` — 检查编译产物

```cmd
bin\tsfgc.cmd inspect <artifact.tbc | .tmeta | .tsfgabi | .tpkg | .d.ts>
```

以 JSON 格式打印字节码函数表与指令统计、组件/系统元数据、ABI 摘要、`.tpkg` 导出清单或 `.d.ts` 导出摘要。

### 1.5 `tsfgc lsp` / `tsfgc dap` / `tsfgc service`

```cmd
:: 启动 JSON-RPC 2.0 Language Server（stdio）
bin\tsfgc.cmd lsp

:: 启动 Debug Adapter Protocol 调试服务（stdio）
bin\tsfgc.cmd dap

:: 启动文件监听热重载与实时参数热调服务
bin\tsfgc.cmd service --watch .\src\game.ts --tier three_phase --fast-link --tweak-file .\params.json --tmeta .\dist\game.tmeta
```

- `--tier bytecode` 监听保存事件并增量重编译为热更新字节码；`--tier native` / `--tier three_phase` 生成原生热更补丁，配合 `--fast-link` 启用局部 `--emit-only-fn-ids` 与快速开发链接，`--timings` 在响应中附带五段耗时。
- `--tweak-file <params.json>` 与 `--tmeta <file.tmeta>` 监听参数文件变更，经 `tsfg-runtime.exe --serve` 的 `tweak_components` 事务原子刷新 ECS 组件双层存储（SoA 列缓冲 + AoS 镜像），在任何校验或借用冲突失败时零字节回滚并返回 `r09-tweak-*` / `r01-t-borrow-conflict` / `r01-t-invalid-handle`。
- VS Code 扩展位于 SDK 的 `tooling\vscode-tsfg\` 目录，可直接在 VS Code 中加载并连接 `tsfgc lsp` 与 `tsfgc dap`。

### 1.6 `tsfgc version` / `tsfgc help`

```cmd
bin\tsfgc.cmd version
bin\tsfgc.cmd help
```

## 2. `tsfg.project.json` 配置格式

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

## 3. 独立运行时 `tsfg-runtime.exe` 用法

`bin\tsfg-runtime.exe` 零编译器依赖，适合直接部署到运行环境执行已编译的 `.tbc` 字节码：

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

> 底层解释器 `bin\tsfg-vm.exe` 从 `stdin` 读取 `.tbc` 二进制流（如 `type .\dist\my_game.tbc | bin\tsfg-vm.exe --run 0`），运行 `bin\tsfg-vm.exe --help` 查看完整选项。
>
> 如需离线自检随包一致性语料，可执行：
> ```cmd
> "%SDK%\toolchain\node\node.exe" "%SDK%\tooling\conformance\run-conformance.mjs"
> ```
