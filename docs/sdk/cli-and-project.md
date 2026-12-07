<!-- SPDX-License-Identifier: MIT -->

# 命令行与项目构建指南

SDK 提供统一的开发者 CLI `bin\tsfgc.cmd` 以及独立的生产运行时 CLI `bin\tsfg-runtime.exe`。

## 1. `tsfgc` 命令行参考

```cmd
bin\tsfgc.cmd <command> [options]
```

### 1.1 `tsfgc run` — 解释执行单个 `.ts` 文件

```cmd
bin\tsfgc.cmd run <file.ts> [--entry <fn>] [--args a,b] [--fuel N] [--profile-trace <path>] [--breakpoint-pc N]
```

| 参数 | 说明 |
| --- | --- |
| `--entry <fn>` | 指定入口导出函数名，默认为 `main` |
| `--args a,b` | 逗号分隔的实参列表（支持类型前缀，见下节） |
| `--fuel N` | 指定最大执行燃料步数，超限时触发燃料 Trap |
| `--profile-trace <path>` | 输出 Chrome Trace 兼容的 JSON 性能采样文件 |
| `--breakpoint-pc N` | 在指定字节码 PC 位置触发断点并返回调试状态 |

**`--args` 参数语法**：
- 裸整数默认解析为 `i32`（如 `6,4`、`-12`）
- 显式类型前缀：`i64:100`、`u32:42`、`f32:1.5`、`f64:3.14`、`string:hello`
- 关键字：`true`、`false`、`null`、`undefined`

### 1.2 `tsfgc aot` — 编译为原生可执行文件或动态库

```cmd
bin\tsfgc.cmd aot <file.ts> [--entry <fn>] [--entries a,b] [--mode exe|dll] [--out <path>] [--profile debug|release] [--run] [--args a,b]
```

| 参数 | 说明 |
| --- | --- |
| `--mode exe\|dll` | 生成独立可执行文件（`.exe`）或共享动态库（`.dll`），默认 `exe` |
| `--profile debug\|release` | `debug` 使用 `/Od`；`release` 使用 `/O2` 并保留安全检查与分离 `.pdb` 符号（默认 `release`） |
| `--out <path>` | 指定输出 `.exe` 或 `.dll` 路径，同目录自动生成配套 `.pdb` 符号文件 |
| `--entries a,b` | 在 `dll` 模式下同时导出多个入口函数 |
| `--run` | 在 `exe` 模式下编译完成后立即执行，并配合 `--args` 传递参数 |

### 1.3 `tsfgc build` — 构建项目与 `.tpkg` 包

```cmd
bin\tsfgc.cmd build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release]
```

读取 `<project-dir>\tsfg.project.json`，默认启用基于内容哈希的增量编译缓存，输出：
- `.tbc` — 经验证的字节码模块
- `.tmeta` — ABI、反射、ECS 组件与系统查询元数据
- `.tsfgabi` — 稳定 ABI 契约描述
- `.tpkg` — 自包含预编译包（内含 `.tbc`、`.tmeta`、`.tsfgabi`、`.d.ts` 及预验证泛型模板；下游项目可在无原始 `.ts` 源码的情况下直接依赖）
- Zig `extern` 绑定文件与 `.d.ts` 声明
- 当指定 `--aot` 时，额外生成原生 `.exe`/`.dll` 与 `.pdb`

### 1.4 `tsfgc inspect` — 检查编译产物

```cmd
bin\tsfgc.cmd inspect <artifact.tbc | .tmeta | .tsfgabi | .tpkg>
```

以 JSON 格式打印字节码函数表与指令统计、组件/系统元数据、ABI 摘要或 `.tpkg` 导出清单。

### 1.5 `tsfgc lsp` / `tsfgc dap` / `tsfgc service`

```cmd
:: 启动 JSON-RPC 2.0 Language Server（stdio）
bin\tsfgc.cmd lsp

:: 启动 Debug Adapter Protocol 调试服务（stdio）
bin\tsfgc.cmd dap

:: 启动文件监听热重载编译服务
bin\tsfgc.cmd service --watch .\src\game.ts --tier bytecode
```

- `--tier bytecode` 监听保存事件并增量重编译为热更新字节码；`--tier native` 生成原生热更补丁。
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
| `dependencies` | 否 | 依赖的预编译 `.tpkg` 本地包列表 |
| `components` / `systems` | 否 | 可选覆盖项；省略时编译器自动从源码的 `@component`/`@system` 声明提取 |

## 3. 独立运行时 `tsfg-runtime.exe` 用法

`bin\tsfg-runtime.exe` 零编译器依赖，适合直接部署到运行环境执行已编译的 `.tbc` 字节码：

```cmd
:: 查看运行时 ABI 版本与子系统信息
bin\tsfg-runtime.exe --info
bin\tsfg-runtime.exe --version

:: 校验字节码合法性
bin\tsfg-runtime.exe --verify .\dist\my_game.tbc

:: 直接运行指定索引函数（可选 --init-fns、--args、--frames、--profile-trace）
bin\tsfg-runtime.exe --run .\dist\my_game.tbc 0 --args 6,4

:: 启动持久化 JSON-RPC 宿主会话（支持热更新、回滚、断点与 Schema 迁移事务）
bin\tsfg-runtime.exe --serve .\dist\my_game.tbc
```
