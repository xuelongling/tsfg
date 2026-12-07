<!-- SPDX-License-Identifier: MIT -->

# 快速开始

`tsfg-windows-x64-sdk` 是面向 Windows x64（CPU 基线 `x86-64-v2`）的自包含发行包。解压后即可使用，无需在宿主机安装 Node.js、LLVM 或 Visual Studio。

## 1. 目录结构

```text
tsfg-windows-x64-sdk/
├── README.md                    # 发行包概览
├── LICENSE / NOTICE             # 许可证与第三方声明
├── sdk-manifest.json            # 全文件 SHA-256 校验清单
├── sdk-provenance.sig.json      # Ed25519 来源签名与公钥
├── spdx-sbom.json               # SPDX 2.3 物料清单
├── bin/
│   ├── tsfgc.cmd                # 开发者命令行入口
│   ├── tsfg-frontend.exe        # TypeScript 静态子集前端
│   ├── tsfg-core-ir.exe         # Core IR 与本地代码生成编译器
│   ├── tsfg-runtime.exe         # 独立原生运行时
│   ├── tsfg-vm.exe              # 字节码解释器
│   └── tsfg_runtime.dll         # 运行时动态库（C-ABI）
├── lib/
│   ├── tsfg_runtime.lib         # 运行时静态库（C-ABI）
│   ├── tsfg_runtime.dll.lib     # tsfg_runtime.dll 导入库
│   └── tsfg_common_engine.lib   # 通用执行引擎静态库
├── symbols/
│   └── tsfg_runtime.pdb         # tsfg_runtime.dll 调试符号
├── include/
│   └── tsfg_runtime.h           # 公开 C/C++ 头文件
├── stdlib/
│   └── tsfg-prelude.d.ts        # 内置类型与装饰器声明
├── toolchain/                   # 便携 Node.js、Clang/LLD、MSVC 与 Windows SDK 头文件/库
├── redist/lavapipe/             # 可选 Vulkan 1.3 软件计算回退驱动
├── docs/                        # 本套用户手册
└── examples/                    # 可直接运行的 TypeScript 与 C 宿主示例
```

## 2. 环境准备

将压缩包解压到不含空格或非 ASCII 字符的目录（例如 `E:\sdk\tsfg-windows-x64-sdk`）。以下示例均以 `SDK` 变量指代解压目录：

```cmd
set SDK=E:\sdk\tsfg-windows-x64-sdk
```

验证安装是否正常：

```cmd
"%SDK%\bin\tsfgc.cmd" version
"%SDK%\bin\tsfg-runtime.exe" --info
```

## 3. 运行第一个 TypeScript 程序（字节码模式）

使用 SDK 自带的 `examples\hello\hello.ts`：

```ts
export function main(a: i32, b: i32): i32 {
  return (a + b) * 3;
}
```

直接通过字节码虚拟机执行：

```cmd
"%SDK%\bin\tsfgc.cmd" run "%SDK%\examples\hello\hello.ts" --entry main --args 6,4
```

输出 JSON 结果中的 `"i32": 30` 即为返回值。

## 4. 编译为原生 Windows x64 程序（AOT 模式）

同一份 `.ts` 源码可直接编译为原生 `.exe` 或 `.dll`（附带分离的 `.pdb` 调试符号）：

```cmd
:: 编译为独立 .exe 并立即运行
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --args 6,4 --run

:: 输出原生 .exe 与 .pdb 到指定位置
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --out .\out\hello.exe

:: 输出原生 .dll 与 .pdb
"%SDK%\bin\tsfgc.cmd" aot "%SDK%\examples\hello\hello.ts" --entry main --mode dll --profile release --out .\out\hello.dll
```

## 5. 构建包含多文件的项目

在任意工作目录新建 `my-game\tsfg.project.json` 与 `my-game\game.ts`：

```json
{
  "name": "my_game",
  "version": "1.0.0",
  "entries": ["game.ts"],
  "entryFunction": "tick"
}
```

```ts
@component
export class Position {
  x: f32 = 0;
  y: f32 = 0;
}

export function tick(step: i32): i32 {
  return step * 2;
}
```

执行项目构建（同时生成 `.tbc`、`.tmeta`、`.tsfgabi`、`.tpkg`、Zig 绑定与可选原生 AOT 产物）：

```cmd
"%SDK%\bin\tsfgc.cmd" build .\my-game --out .\my-game\dist --aot --mode exe --profile release
```

## 6. 在 C 程序中嵌入 tsfg 运行时

使用 SDK 内置的 `clang-cl` 和 `lld-link` 编译自带的 `examples\c-host\main.c` 并静态链接 `lib\tsfg_runtime.lib`：

```cmd
set CLANG=%SDK%\toolchain\llvm\bin\clang-cl.exe
set LLD=%SDK%\toolchain\llvm\bin\lld-link.exe

"%CLANG%" /c /O2 /MT ^
  /I"%SDK%\include" ^
  /I"%SDK%\toolchain\msvc\include" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\ucrt" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\um" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\shared" ^
  "%SDK%\examples\c-host\main.c" /Fo.\c_host.obj

"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\c_host.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\c_host.obj ^
  "%SDK%\lib\tsfg_runtime.lib" ^
  "%SDK%\toolchain\llvm\lib\clang\22\lib\windows\clang_rt.builtins-x86_64.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib

.\c_host.exe
```

预期输出：

```json
{"status":"ok","abiVersion":1,"fuel":100000}
```

## 下一步

- 阅读 [语言与类型指南](language-guide.md) 了解 tsfg 的定宽数值、借用视图与 ECS/GPU 标记。
- 阅读 [命令行与项目构建](cli-and-project.md) 掌握完整命令行选项与 IDE 集成。
- 阅读 [C/C++ 嵌入与 ABI 参考](embedding-c-abi.md) 查看动态链接与完整 C-ABI 文档。
