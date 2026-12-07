<!-- SPDX-License-Identifier: MIT -->

# tsfg Windows x64 Binary SDK 使用手册

`tsfg-windows-x64-sdk` 是面向 Windows x64（`windows-x86_64-msvc`，CPU 基线 `x86-64-v2`）的自包含二进制发行包，解压后无需仓库检出、无需额外安装 Node.js 或 Visual Studio 即可完成 TypeScript（tsfg 静态子集）字节码执行、AOT 原生可执行文件/DLL 编译、C/C++ 宿主嵌入以及 LSP/DAP 开发调试。

---

## 1. 目录结构

```text
tsfg-windows-x64-sdk/
├── README.md                          # SDK 快速入口说明
├── LICENSE                            # tsfg MIT 许可证
├── NOTICE                             # 第三方组件声明与许可证清单
├── package.json                       # ESM 模块元数据
├── sdk-manifest.json                  # 全文件 SHA-256 清单与 PE32+ 审计结果
├── sdk-provenance.sig.json            # Ed25519 发行来源签名与公钥
├── spdx-sbom.json                     # SPDX 2.3 软件物料清单
├── bin/
│   ├── tsfgc.cmd                      # 统一开发 CLI（自动使用内置 Node.js）
│   ├── tsfg-frontend.exe              # Go/TypeScript 静态子集前端（静态链接）
│   ├── tsfg-core-ir.exe               # C++ MLIR/LLVM Core IR 编译器（静态链接）
│   ├── tsfg-runtime.exe               # 零编译器依赖原生运行时 CLI
│   ├── tsfg-vm.exe                    # R05 字节码解释器 CLI
│   └── tsfg_runtime.dll               # 统一运行时动态库（C-ABI）
├── lib/
│   ├── tsfg_runtime.lib               # 统一运行时静态库（C-ABI，含 GC/VM/热更/ECS/Vulkan）
│   ├── tsfg_runtime.dll.lib           # tsfg_runtime.dll 对应的 MSVC 导入库
│   └── tsfg_common_engine.lib         # 通用执行引擎静态库
├── symbols/
│   └── tsfg_runtime.pdb               # tsfg_runtime.dll 分离调试符号
├── include/
│   └── tsfg_runtime.h                 # 公开 C/C++ 宿主与 AOT ABI 头文件
├── stdlib/
│   └── tsfg-prelude.d.ts              # 内置数值类型、Span/ReadSpan、ECS/GPU 装饰器声明
├── toolchain/                         # 自包含便携编译与链接工具链
│   ├── node/                          # 便携 Node.js 运行时（供 tsfgc / LSP / DAP 使用）
│   ├── llvm/                          # 静态 clang-cl.exe、lld-link.exe、clang builtins 与内置头文件
│   ├── msvc/                          # MSVC C/C++ 头文件与核心静态库（libcmt / libvcruntime / libcpmt）
│   └── winsdk/                        # Windows SDK UCRT/UM/Shared 头文件与核心导入库
├── redist/
│   └── lavapipe/                      # 可选 Mesa Lavapipe Vulkan 1.3 软件计算回退 ICD
│       ├── vulkan-1.dll
│       ├── vulkan_lvp.dll
│       └── lvp_icd.x86_64.json        # 使用相对路径 ./vulkan_lvp.dll
├── docs/                              # 架构、语言契约、AOT、诊断与发布回滚文档
├── examples/
│   ├── hello/hello.ts                 # TypeScript 最小示例（VM & AOT 通用）
│   └── c-host/main.c                  # C 宿主嵌入示例（支持静态库与动态库链接）
├── compiler/                          # 编译器驱动与 ABI/绑定生成器
├── tooling/                           # tsfgc、tsfg-lsp、tsfg-dap、compiler-service、vscode-tsfg
├── contracts/                         # 契约注册表与格式定义
└── eng/                               # 工程元数据与共享模块
```

---

## 2. 快速开始

将 SDK 解压到任意不含中文或特殊字符的路径（推荐 E 盘，如 `E:\sdk\tsfg-windows-x64-sdk`），随后可在任意工作目录直接调用 `bin\tsfgc.cmd`。

### 2.1 查看版本与帮助

```cmd
set SDK=E:\sdk\tsfg-windows-x64-sdk
"%SDK%\bin\tsfgc.cmd" version
"%SDK%\bin\tsfgc.cmd" help
"%SDK%\bin\tsfg-runtime.exe" --info
```

### 2.2 解释执行 TypeScript（Bytecode VM）

```cmd
"%SDK%\bin\tsfgc.cmd" run "%SDK%\examples\hello\hello.ts" --entry main --args 6,4
```

预期输出 JSON：

```json
{"status":"ok","i32":30,...}
```

### 2.3 编译并运行原生 AOT 可执行文件 / DLL

```cmd
:: 编译为独立 Windows x64 .exe + 分离 .pdb 并直接运行
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --args 6,4 --run

:: 仅编译输出原生 .exe 与 .pdb
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --out .\out\hello.exe

:: 编译为原生 .dll + .pdb（导出 C-ABI 与热更函数表）
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode dll --profile release --out .\out\hello.dll
```

### 2.4 项目级构建与产物检查

```cmd
:: 构建 tsfg.project.json（产出 .tbc / .tmeta / .tsfgabi / .tpkg / Zig 与 TS 绑定，可选 --aot）
"%SDK%\bin\tsfgc.cmd" build .\my-project --out .\dist --aot --mode exe --profile release

:: 检查字节码、元数据、ABI 或本地包
"%SDK%\bin\tsfgc.cmd" inspect .\dist\my_project.tbc
"%SDK%\bin\tsfgc.cmd" inspect .\dist\my_project.tmeta
"%SDK%\bin\tsfgc.cmd" inspect .\dist\my_project.tsfgabi
"%SDK%\bin\tsfgc.cmd" inspect .\dist\my_project.tpkg
```

### 2.5 编辑器与调试集成（LSP / DAP / 热重载服务）

```cmd
:: 启动 JSON-RPC 2.0 Language Server（stdio）
"%SDK%\bin\tsfgc.cmd" lsp

:: 启动 Debug Adapter Protocol 服务（stdio）
"%SDK%\bin\tsfgc.cmd" dap

:: 启动增量编译与文件监听热重载服务
"%SDK%\bin\tsfgc.cmd" service --watch .\src\game.ts --tier bytecode
```

VS Code 扩展源码位于 `tooling\vscode-tsfg\`。

---

## 3. C/C++ 宿主嵌入指南

SDK 同时提供**静态库**（`lib\tsfg_runtime.lib`）与**动态库**（`bin\tsfg_runtime.dll` + `lib\tsfg_runtime.dll.lib`），对外接口全部声明在 `include\tsfg_runtime.h`。

### 3.1 使用内置工具链静态链接

```cmd
set SDK=E:\sdk\tsfg-windows-x64-sdk
set CLANG=%SDK%\toolchain\llvm\bin\clang-cl.exe
set LLD=%SDK%\toolchain\llvm\bin\lld-link.exe

"%CLANG%" /c /O2 /MT ^
  /I"%SDK%\include" ^
  /I"%SDK%\toolchain\msvc\include" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\ucrt" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\um" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\shared" ^
  "%SDK%\examples\c-host\main.c" /Fo.\host_static.obj

"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\host_static.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\host_static.obj ^
  "%SDK%\lib\tsfg_runtime.lib" ^
  "%SDK%\toolchain\llvm\lib\clang\22\lib\windows\clang_rt.builtins-x86_64.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib

.\host_static.exe
```

### 3.2 动态链接 `tsfg_runtime.dll`

```cmd
"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\host_dynamic.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\host_static.obj ^
  "%SDK%\lib\tsfg_runtime.dll.lib" ^
  "%SDK%\toolchain\llvm\lib\clang\22\lib\windows\clang_rt.builtins-x86_64.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib

copy /Y "%SDK%\bin\tsfg_runtime.dll" .\
.\host_dynamic.exe
```

---

## 4. `tsfg_runtime.h` C-ABI 接口概览

完整声明见 `include\tsfg_runtime.h`（当前 `TSFG_RUNTIME_ABI_VERSION = 1`）：

| 模块 | 核心 API | 用途 |
| --- | --- | --- |
| **引擎与模块生命周期** | `tsfg_runtime_abi_version`、`tsfg_engine_create`、`tsfg_engine_destroy`、`tsfg_engine_enable_profiling`、`tsfg_engine_eval_i32`、`tsfg_engine_load_module`、`tsfg_engine_unload_module`、`tsfg_module_eval_i32` | 创建/销毁运行时引擎，执行一次性或持久化字节码模块 |
| **执行预算、Trap 与异常** | `tsfg_rt_reset_call`、`tsfg_rt_enter_nested_budget`、`tsfg_rt_leave_nested_budget`、`tsfg_rt_get_fuel`、`tsfg_rt_fuel_step`、`tsfg_rt_set_trap`、`tsfg_rt_get_trap`、`tsfg_rt_throw`、`tsfg_rt_has_exc`、`tsfg_rt_take_exc` | 燃料步数限制、嵌套深度预算、确定性 Trap 与受管异常 |
| **GC 阴影栈与受管堆** | `tsfg_rt_push_shadow_frame`、`tsfg_rt_pop_shadow_frame`、`tsfg_rt_gc_safepoint`、`tsfg_rt_alloc_obj`、`tsfg_rt_obj_*` | 分代移动 GC 根注册、安全点与受管对象字段读写 |
| **容器与字符串** | `tsfg_rt_alloc_array`、`tsfg_rt_array_*`、`tsfg_rt_alloc_span`、`tsfg_rt_span_*`、`tsfg_rt_alloc_string_u16`、`tsfg_rt_string_*`、`tsfg_rt_alloc_map`、`tsfg_rt_map_*`、`tsfg_rt_alloc_set`、`tsfg_rt_set_*` | 密集数组、借用 `Span`/`ReadSpan`、规范 WTF-8 字符串、严格 UTF-8 视图及 Map/Set |
| **闭包与全局槽** | `tsfg_rt_alloc_env`、`tsfg_rt_alloc_closure`、`tsfg_rt_global_get`、`tsfg_rt_global_set` | 词法闭包环境分配与模块全局状态访问 |
| **定宽整数检查** | `tsfg_rt_div_i32`、`tsfg_rt_rem_i32`、`tsfg_rt_div_i64`、`tsfg_rt_rem_i64`、`tsfg_rt_shift_check` | 除零、取余零与移位越界精确 Trap |
| **热更新与宿主函数表** | `tsfg_rt_register_hot_native`、`tsfg_rt_register_dynamic_hot_fn`、`tsfg_rt_call_hot`、`tsfg_rt_call_hot_local`、`TsfgHostApi` | FunctionCell 函数级原生热更与共享宿主补丁 DLL 桥接 |

---

## 5. Vulkan GPU 计算与 Lavapipe 软件回退

运行时默认优先加载系统 `C:\Windows\System32\vulkan-1.dll` 及硬件 GPU 驱动。在无硬件 Vulkan 1.3 驱动或 CI 环境下，可直接使用包内 `redist\lavapipe\` 作为软件计算后端：

```cmd
set TSFG_LAVAPIPE_DIR=%SDK%\redist\lavapipe
set TSFG_VK_LOADER=%SDK%\redist\lavapipe\vulkan-1.dll
set TSFG_VK_ICD=%SDK%\redist\lavapipe\lvp_icd.x86_64.json
```

---

## 6. 环境变量参考

| 环境变量 | 说明 |
| --- | --- |
| `TSFG_SDK_ROOT` | 指定 SDK 根目录；`bin\tsfgc.cmd` 默认自动设置为自身所在 SDK 根目录 |
| `TSFG_TEMP_DIR` | 指定编译与运行期临时目录（未设置时回退到 `TEMP`/`TMP`） |
| `TSFG_LOCKED_NODE` | 覆盖 `tsfgc.cmd` 使用的 Node.js 可执行文件路径 |
| `TSFG_FRONTEND_EXE` / `TSFG_CORE_IR_EXE` / `TSFG_VM_EXE` / `TSFG_RUNTIME_EXE` | 显式覆盖对应原生二进制路径 |
| `TSFG_RUNTIME_LIB` / `TSFG_COMMON_ENGINE_LIB` | 显式覆盖 AOT 链接使用的静态库路径 |
| `TSFG_CLANG_CL` / `TSFG_LLD_LINK` | 显式覆盖 AOT 编译与链接器路径 |
| `TSFG_LAVAPIPE_DIR` / `TSFG_VK_LOADER` / `TSFG_VK_ICD` | 指定 Vulkan Loader 与 Lavapipe ICD 路径 |

---

## 7. 完整性校验与参考文档

- **文件清单与哈希校验**：`sdk-manifest.json` 记录了包内每个文件的精确字节数与 `sha256`，以及 `tsfg-runtime.exe`、`tsfg-vm.exe`、`tsfg_runtime.dll` 的 PE32+ 导入表零编译器依赖审计结果。
- **来源签名验证**：`sdk-provenance.sig.json` 携带针对规范化 `sdk-manifest.json` 的 Ed25519 签名与 SPKI 公钥。
- **软件物料清单**：`spdx-sbom.json` 遵循 SPDX 2.3 格式，配合根目录 `LICENSE` 与 `NOTICE` 完整披露第一方与第三方许可。
- **延伸阅读（位于 `docs/` 目录）**：
  - `docs/tsfg-architecture.md` — 整体架构方案
  - `docs/r01-language-contract.md` — tsfg 语言契约与语义规则
  - `docs/core-aot-compiler.md` — Core IR 与 AOT 编译器设计
  - `docs/frontend-diagnostics-v1.md` — 前端诊断协议
  - `docs/query-tmeta.md` — ECS Query 与 `.tmeta` 元数据规范
  - `docs/r13-release-and-rollback-runbook.md` — 发布与回滚手册
  - `docs/adr/` — 架构决策记录（ADR）
