<!-- SPDX-License-Identifier: MIT -->

# 快速开始

`tsfg-windows-x64-sdk`（Windows x64）与 `tsfg-linux-x64-sdk`（Linux x64）是纯原生、零 Node.js 依赖的自包含发行包（CPU 基线 `x86-64-v2`，在支持 AVX2 与 OS YMM 状态的处理器上自动对纯值 `@system` SoA 内核启用零 FMA 的 `AVX2` 路径）。解压后即可使用，无需在宿主机额外安装 Node.js、LLVM 或 Visual Studio。

## 1. 目录结构

以 Windows x64 SDK 为例：

```text
tsfg-windows-x64-sdk/
├── README.md                    # 发行包概览
├── LICENSE / NOTICE             # 许可证与第三方声明
├── sdk-manifest.json            # 全文件 SHA-256 校验清单
├── sdk-provenance.sig.json      # Ed25519 来源签名与公钥
├── spdx-sbom.json               # SPDX 2.3 物料清单
├── bin/
│   ├── tsfgc.exe                # 原生 Zig 0.16 主控 CLI（Linux SDK 为 bin/tsfgc）
│   ├── tsfg-frontend.exe        # Go TypeScript 7.0.2 增量前端（--serve-native / --lsp）
│   ├── tsfg_core_ir.dll         # C++20/MLIR/LLVM 统一编译后端 C-ABI 动态库（Linux 为 bin/libtsfg_core_ir.so）
│   ├── tsfg-runtime.exe         # 纯 Zig 独立原生运行时（零编译器依赖）
│   ├── tsfg-vm.exe              # 纯 Zig 字节码解释器（加载期预解码 + 超级指令，零编译器依赖）
│   └── tsfg_runtime.dll         # 纯 Zig 运行时动态库（C-ABI，零编译器依赖）
├── lib/
│   ├── tsfg_runtime.lib         # 运行时静态库（Linux SDK 为 lib/libtsfg_runtime.a）
│   └── tsfg_runtime.dll.lib     # tsfg_runtime.dll 导入库
├── symbols/
│   └── tsfg_runtime.pdb         # tsfg_runtime.dll 调试符号
├── include/
│   ├── tsfg_runtime.h           # 游戏宿主公开 C/C++ 头文件（ABI v1）
│   └── tsfg_core_ir.h           # 编译器工具链嵌入 C-ABI 头文件（ABI v1）
├── stdlib/
│   └── tsfg-prelude.d.ts        # 内置标量、暂存区、SIMD 数学、ECS 与 GPU 声明
├── toolchain/                   # Clang/LLD（lld-link/clang-cl）、MSVC 与 Windows SDK 头文件/库（无 Node.js）
├── contracts/                   # 注册契约 Schema 与规范
├── tooling/
│   └── vscode-tsfg/             # VS Code 扩展（直连 tsfgc lsp / tsfg-frontend --lsp / tsfgc dap）
├── redist/lavapipe/             # 可选 Vulkan 1.3 软件计算回退驱动
├── docs/                        # 本套用户手册
└── examples/
    ├── hello/                   # 最小单文件 TypeScript 示例
    ├── c-host/                  # 最小 C 宿主嵌入示例
    └── flagship-swarm-sim/      # 10 万实体端到端群落物理与弹幕仿真实战工程
```

## 2. 环境准备

将压缩包解压到不含空格或非 ASCII 字符的目录，以下示例均以 `SDK` 环境变量指代解压后的根目录：

```cmd
set SDK=<sdk-dir>
```

验证安装是否正常：

```cmd
"%SDK%\bin\tsfgc.exe" version
"%SDK%\bin\tsfg-runtime.exe" --info
```

## 3. 使用 `tsfgc init` 一键初始化工程

无需手工拼接配置，使用 `tsfgc init` 可直接生成开箱即用的工程目录（自动写入 `tsfg.project.json`、关联 `stdlib/tsfg-prelude.d.ts` 的 `tsconfig.json`、源码模板与 `.vscode/{launch.json,tasks.json}`）：

```cmd
:: 最小零分配计算模板（默认）
"%SDK%\bin\tsfgc.exe" init .\my-minimal --template minimal

:: ECS 游戏逻辑与实时热调模板（含 src/components.ts、src/main.ts、tweaks/live.tweak.json）
"%SDK%\bin\tsfgc.exe" init .\my-ecs-game --template ecs-game

:: C 原生宿主嵌入模板（含 @abi 导出与 host/main.c）
"%SDK%\bin\tsfgc.exe" init .\my-c-host --template c-host
```

若目标目录非空，`tsfgc init` 会返回结构化诊断 `r12-init-dir-not-empty` 拒绝覆盖；显式传入 `--force` 可覆盖已有目录。

生成后可直接构建并运行：

```cmd
"%SDK%\bin\tsfgc.exe" build .\my-ecs-game --out .\my-ecs-game\dist --timings
"%SDK%\bin\tsfgc.exe" run .\my-ecs-game\src\main.ts --entry main
```

## 4. 运行与编译单文件程序（VM 与 AOT）

使用 SDK 自带的 `examples\hello\hello.ts`：

```ts
export function main(a: i32, b: i32): i32 {
  return (a + b) * 3;
}
```

通过字节码虚拟机执行（默认启用加载期预解码与超级指令融合；传入 `--unfused` 可切回未融合视图）：

```cmd
"%SDK%\bin\tsfgc.exe" run "%SDK%\examples\hello\hello.ts" --entry main --args 6,4
```

输出 JSON 结果中的 `"i32": 30` 即为返回值。

同一份 `.ts` 源码可直接编译为原生 `.exe` 或 `.dll`（附带分离 `.pdb` 调试符号）：

```cmd
:: 编译为独立 .exe 并立即运行
"%SDK%\bin\tsfgc.exe" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --args 6,4 --run

:: 输出原生 .exe 与 .pdb 到指定位置
"%SDK%\bin\tsfgc.exe" aot "%SDK%\examples\hello\hello.ts" --entry main --mode exe --profile release --out .\out\hello.exe

:: 输出原生 .dll 与 .pdb
"%SDK%\bin\tsfgc.exe" aot "%SDK%\examples\hello\hello.ts" --entry main --mode dll --profile release --out .\out\hello.dll
```

## 5. 运行标准性能基准（`tsfgc bench`）与火焰图追踪（`tsfgc trace`）

### 5.1 `tsfgc bench` 标准化基准与双后端等价验证

`tsfgc bench` 内置 5 组工作负载（`scalar-loop`、`poly-dispatch`、`zero-gc-span`、`ecs-soa-integrate`、`binary-codec`），自动对账 `VM(fused) === VM(unfused) === AOT` 逐位一致性，并输出吞吐加速比、预解码展开内存、GC 分配计数与五段编译耗时：

```cmd
:: 运行全部 5 组内置基准并输出表格摘要
"%SDK%\bin\tsfgc.exe" bench

:: 按名称筛选并输出机器可读 JSON 报告
"%SDK%\bin\tsfgc.exe" bench scalar-loop,ecs-soa-integrate --json --report .\bench-report.json

:: 对自定义 .ts 文件或目录执行基准测试
"%SDK%\bin\tsfgc.exe" bench .\my-ecs-game\src\main.ts --iters 10 --warmup 2
```

### 5.2 `tsfgc trace` 导出 Perfetto / Chrome Tracing 时间轴

`tsfgc trace` 串联编译器五段计时器与运行时采样器，导出可在 Perfetto UI 或 `chrome://tracing` 直接打开的 Chrome Trace Event JSON（覆盖 `compile`、`exec`、`gc`、`ecs` 与可选 `gpu` 事件域，且完全不改变编译产物字节流）：

```cmd
:: 采集 VM 路径火焰图（含编译五阶段、执行、GC、ECS 调度分析）
"%SDK%\bin\tsfgc.exe" trace .\my-ecs-game\src\main.ts --tier vm --entry main --out .\trace-vm.json

:: 采集 AOT 路径火焰图并强制记录 GPU Kernel 区间
"%SDK%\bin\tsfgc.exe" trace "%SDK%\examples\flagship-swarm-sim\src\main.ts" --tier aot --entry runZeroGcTileSimulation --args 256,10 --gpu --out .\trace-aot.json
```

## 6. 体验 10 万实体实战标杆工程（`examples/flagship-swarm-sim/`）

`examples/flagship-swarm-sim/` 在同一套多模块工程中完整演练了 tsfg 的全部核心能力：
- `src/components.ts`：`@value @component` 定义 `Position`、`Velocity`、`SpatialCell`、`AgentState`、`ProjectileTag`、`SleepingTag`、`SimParams`；
- `src/spatial-grid.ts`：`Vec2f` 空间栅格映射与 `withScratch` + `ScratchSpan<u32>` 帧内零 GC 前缀和计数桶；
- `src/systems-cpu.ts`：`@system @no_alloc @no_gc`、`Query<[Read<Position>, Write<Velocity>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>` 与多线程确定性 `CommandBuffer` 弹体生成/回收；
- `src/kernels-gpu.ts`：`@gpu_kernel({ workgroupSize: [256, 1, 1] })`、`declareWorkgroupShared<u32>(256)`、`gpuWorkgroupBarrier()` 与 `gpuAtomicAdd` 两阶段 Vulkan GPU 计算内核；
- `src/codec-snapshot.ts`：零 GC `ByteWriter` / `ByteReader` 288 字节小端快照编解码与 FNV-1a/CRC32 帧指纹；
- `host/host-main.c` 与 `tweaks/live.tweak.json`：链接 `include/tsfg_runtime.h` 的 C11 原生宿主（支持 `--entities`、`--frames`、`--threads`、`--verify-determinism`、`--gpu`）与热调数据包。

快速运行命令：

```cmd
:: 构建标杆项目并校验 tsfg.project.json 中的严格 effectPolicies
"%SDK%\bin\tsfgc.exe" build "%SDK%\examples\flagship-swarm-sim" --out .\swarm-dist --timings

:: 在 Zig VM 上运行零 GC 分块仿真入口
"%SDK%\bin\tsfgc.exe" run "%SDK%\examples\flagship-swarm-sim\src\main.ts" --entry runZeroGcTileSimulation --args 256,10

:: 编译并运行原生 AOT 可执行程序
"%SDK%\bin\tsfgc.exe" aot "%SDK%\examples\flagship-swarm-sim\src\main.ts" --entry runSwarmSimulation --args 4096,20 --run
```

## 7. 在 C 程序中嵌入 tsfg 运行时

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

## 8. 启用升级版 VS Code 扩展工作流

SDK 在 `tooling\vscode-tsfg\` 目录提供零外部 npm 依赖的完整 VS Code 扩展（v1.1.0）。在 VS Code 中加载该扩展目录，并在工作区设置中将 `tsfg.tsfgcPath` 指向 `"%SDK%\bin\tsfgc.exe"`（Linux 下指向 `"$SDK/bin/tsfgc"`；也可按需设置 `tsfg.frontendPath` 直连 `tsfg-frontend --lsp`）即可启用：

1. **持久双向 LSP 与效果 CodeLens**：自动启动 `tsfgc lsp`，提供实时语义诊断、Hover 效果卡片、定义跳转、补全与函数顶部推导效果/热更兼容性 CodeLens（崩溃时按指数退避自动重连）。
2. **热更五段耗时状态栏**：执行 `tsfg: Start Live Hot-Reload Watcher`（`Ctrl+Alt+R`）启动 `tsfgc service --watch --timings`，底部状态栏实时显示运行 Tier 与最新热补丁耗时。
3. **只读虚拟 `.tbc` / `.tmeta` 检视与 `.tweak.json` 实时调参面板**：在编辑器按 `Ctrl+Alt+B` 查看当前 `.ts` 对应的 `.tbc` 反汇编、按 `Ctrl+Alt+M` 查看 `.tmeta` 组件与 Query 冲突图布局、按 `Ctrl+Alt+T` 打开 `.tweak.json` 参数面板即时推送双层列热调。
4. **F5 统一调试**：结合 `tsfgc init` 生成的 `.vscode/launch.json` 与 `tsfgc dap`，一键断点单步调试 TypeScript 源码。

## 下一步

- 阅读 [语言与类型指南](language-guide.md) 掌握 `withScratch`、`Vec2f..Mat4f`、`ByteReader`/`ByteWriter`、ECS 过滤器/`CommandBuffer` 与 GPU Compute v2。
- 阅读 [命令行与项目构建](cli-and-project.md) 掌握全部 CLI 选项、`TSFG_FORCE_ISA` 与 VS Code 扩展配置。
- 阅读 [C/C++ 嵌入与 ABI 参考](embedding-c-abi.md) 查看动态链接与完整 C-ABI 函数参考。
