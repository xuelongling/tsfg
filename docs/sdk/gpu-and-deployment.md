<!-- SPDX-License-Identifier: MIT -->

# GPU 计算、部署与完整性校验

## 1. GPU Compute v2 与多 Pass ECS↔Vulkan 桥接

tsfg 的 GPU Compute v2 覆盖从 TypeScript `@gpu_kernel` 到 MLIR SPIR-V 再到 Vulkan 1.3 运行时调度的完整闭环（详见 `runtime/gpu/shared-atomics.zig` 与 `runtime/gpu/ecs-gpu-bridge.zig`）：

### 1.1 3D 工作组、16 KiB `WorkgroupShared` 与 32 位整型原子
- **3D 工作组维度**：`@gpu_kernel({ workgroupSize: [x, y, z] })` 在编译期（`r11-gpu-workgroup-size`）与运行期（`validateWorkgroupDims`）双重校验各维 `>= 1` 且 `x * y * z <= 1024`，发射 SPIR-V `ExecutionMode LocalSize(x, y, z)` 及 `GlobalInvocationId`、`LocalInvocationId`、`WorkgroupId`、`LocalInvocationIndex` 内建变量，调度时通过 `computeDispatchGroups3D` 计算 3D 网格并发起 `vkCmdDispatch(groupCountX, groupCountY, groupCountZ)`。
- **16 KiB 工作组共享内存保证**：`declareWorkgroupShared<T>(count)` 映射为 SPIR-V `StorageClass::Workgroup` 定长数组全局变量，单 Kernel 共享内存静态汇总严格限制在 Vulkan 1.3 最低规范保证的 **`16,384` 字节（16 KiB）**以内（超限静态拒绝 `r11-gpu-shared-limit`）。`gpuWorkgroupBarrier()` 发射 `OpControlBarrier(Workgroup, Workgroup, AcquireRelease | WorkgroupMemory)`，确保工作组内共享内存写入对全部调用可见。
- **9 个 32 位整型原子操作**：`gpuAtomicAdd`、`gpuAtomicSub`、`gpuAtomicMin`、`gpuAtomicMax`、`gpuAtomicAnd`、`gpuAtomicOr`、`gpuAtomicXor`、`gpuAtomicExchange`、`gpuAtomicCompareExchange` 发射对应 SPIR-V `OpAtomic*` 指令，同时支持 `StorageBuffer<i32|u32>` 与 `WorkgroupShared<i32|u32>`；浮点、布尔及只读缓冲目标静态报 `r11-gpu-atomic-type`。

### 1.2 多 Pass ECS↔Vulkan 零胶水批量桥接
`runtime/gpu/ecs-gpu-bridge.zig` 将 `DynamicEcsWorld` 列式存储直接接入多 Pass Vulkan Compute Pipeline：
1. **列锁排序与批量上传**：收集匹配 Archetype 的 SoA `field_buffers`，按 `(comp_id, arch_idx, chunk_idx)` 确定性顺序排序去重获取只读/独占列锁（支持 `read_only`、`read_write`、`write_only` 访问模式，防止死锁与竞态），批量拷贝至设备 `StorageBuffer`。
2. **多 Pass 有序调度与内存栅栏**：单个事务支持最多 `32` 个有序计算 Pass（`MAX_MULTI_PASS_COUNT = 32`），相邻 Pass 之间自动插入显式 `VkBufferMemoryBarrier`（`SHADER_WRITE_BIT -> SHADER_READ_BIT | SHADER_WRITE_BIT`），并允许绑定 ECS SoA 列缓冲或辅助 `GpuBuffer`（如空间哈希直方图桶）。
3. **原子双层回写与故障零损毁回滚**：全部 GPU 回读先暂存至临时宿主缓冲，全部校验通过后再一次性提交至双层列存储（SoA `field_buffers` + 紧凑 AoS 列）并递增 `last_changed_tick` 以通知下游 `Changed<T>` 系统；若发生 `BorrowConflict`、`GpuOutOfMemory` 或 `DeviceLost`，宿主 ECS 原数据保持 100% 零部分写入回滚。

### 1.3 GPU Compute v3（跨平台离线转译、7 函数委托表、Bindless 与 GPU 驻留镜像列）
- **跨目标离线转译**：`tsfg-core-ir --emit=spirv --gpu-targets=spirv,msl,wgsl,hlsl` 从单一 `@gpu_kernel` 产出 SPIR-V 1.5、MSL 3.0、WGSL 1.0（Mega-Buffer 页表回退）与 HLSL SM 6.6，并在 `.tmeta 1.6.0` 中输出 `gpuKernels` 绑定布局。
- **类型化 Bindless 与自动 `NonUniform`**：支持 `u32` 索引的 `BindlessBuffers<T>`、`BindlessTextures2D<F>`、`PushConstants<P>` 与 `IndirectDispatchArgs`（禁止 64 位 BDA 指针 `r11-gpu-forbid-bda`）；线程发散索引自动发射 SPIR-V `OpDecorate NonUniform` 与 HLSL `NonUniformResourceIndex`。只读 `BindlessBuffers<T>`（含局部别名 `const b = chunks[slot]`）输出 HLSL `StructuredBuffer<T>` 与 WGSL `tsfg_page_table`/`tsfg_mega_<T>`；WebGPU 1.0 多纹理 Bindless 在前端/转译期静态拒绝（`r11-gpu-webgpu-no-bindless-textures`）。
- **无内置 RHI 与 4 份单头适配器**：`libtsfg_runtime` 通过 7 函数 `TsfgComputeBackendDesc`（含 `dispatch_indirect`）委托宿主命令缓冲区，零图形 DLL 依赖；`include/extras/` 提供 `tsfg_gpu_{d3d12,metal,webgpu,godot_rd}_adapter.h` 参考适配器（与 `tsfg_godot4_multimesh_bridge.hpp`、`tsfg_ue5_mass_bridge.hpp` 一并随 SDK 发行，仅头文件，不编入 `tsfg_runtime.lib`）。
- **验证口径**：SPIR-V 1.5 与 HLSL SM 6.6 已分别通过 `spirv-val --target-env vulkan1.2` 与 `dxc -T cs_6_6`；内置 `VulkanBackendVtable`、`GpuMirrorTable`（60 帧零中间 PCIe 拷贝）、256 分块 2-Pass `vkCmdDispatchIndirect` 与 `>16` 绑定已在 Mesa Lavapipe 实时运行通过；MSL 3.0 与 WGSL 1.0 为离线源码发射验证，4 份 GPU 单头适配器通过 `clang-cl /W4 /WX /Zs`（C 与 C++20）语法核验，未在本机执行原生 D3D12/Metal/WebGPU/Godot 硬件测试。

## 2. Vulkan 1.3 硬件加速与 Lavapipe 软件回退

tsfg 运行时默认优先加载系统 Vulkan Loader（Windows 下系统目录 `vulkan-1.dll`，Linux 下 `libvulkan.so.1`）并使用本机硬件 GPU 驱动执行 `@gpu_kernel` 计算任务。

在无硬件 Vulkan 1.3 驱动的机器（如无头构建服务器或 CI 容器）上，Windows SDK 可直接切换到内置的 Mesa Lavapipe 软件计算后端（位于 `redist\lavapipe\`）：

```cmd
set SDK=<sdk-dir>
set TSFG_LAVAPIPE_DIR=%SDK%\redist\lavapipe
set TSFG_VK_LOADER=%SDK%\redist\lavapipe\vulkan-1.dll
set TSFG_VK_ICD=%SDK%\redist\lavapipe\lvp_icd.x86_64.json
```

`redist\lavapipe\lvp_icd.x86_64.json` 已配置为相对路径 `"./vulkan_lvp.dll"`，解压到任意目录均可直接生效。

## 3. 应用分发与最小部署清单

打包最终游戏客户端或服务端程序时，**无需随应用分发** `toolchain/`、`tooling/`、`tsfgc`、`tsfg-frontend` 或 `tsfg_core_ir`（`tsfg_core_ir.dll` / `libtsfg_core_ir.so`）。按部署模式仅携带必要运行文件：

| 部署方式 | 需要随应用分发的文件 |
| --- | --- |
| **AOT 独立原生程序** | `tsfgc aot` 生成的 `.exe`/`.dll`（Windows）或 ELF64 可执行文件/`.so`（Linux），已静态链接运行时，仅依赖系统基础库 |
| **C/C++ 宿主静态嵌入** | 仅宿主程序本身（Windows 静态链接 `lib\tsfg_runtime.lib`；Linux 静态链接 `lib/libtsfg_runtime.a`）+ 编译后的 `.tbc` 字节码 |
| **C/C++ 宿主动态嵌入（Windows）** | 宿主程序 + `bin\tsfg_runtime.dll` + 编译后的 `.tbc` 字节码 |
| **独立运行时执行** | `bin\tsfg-runtime.exe`（Linux 为 `bin/tsfg-runtime`）+ 编译后的 `.tbc` 字节码 |
| **可选 GPU 软件回退（Windows）** | 额外附带 `redist\lavapipe\` 中的 3 个文件并设置 `TSFG_VK_LOADER` / `TSFG_VK_ICD` |

`symbols\tsfg_runtime.pdb` 与 AOT 产出的 `.pdb` 仅用于崩溃符号化与调试，可保存在符号服务器而无需随发布包下发。

## 4. 环境变量参考

| 环境变量 | 作用 |
| --- | --- |
| `TSFG_SDK_ROOT` | 指定 SDK 根目录；直接调用原生 `bin\tsfgc.exe` 或 `bin/tsfgc` 时会自动推导为当前可执行文件所属 SDK 目录 |
| `TSFG_TEMP_DIR` | 指定编译与运行期的临时目录（未设置时使用 `TEMP`/`TMP`） |
| `TSFG_FORCE_ISA` | 设为 `x86-64-v2`（或 `x86_64_v2`/`v2`/`baseline`）时强制纯值 AOT `@system` 内核回退至 `x86-64-v2` 基线入口（`<sym>_v2`），用于双 ISA 同机差分校验或现场应急降级 |
| `TSFG_FRONTEND_EXE` / `TSFG_CORE_IR_DLL` | 覆盖 `tsfg-frontend` 可执行文件或 `tsfg_core_ir` 动态库路径 |
| `TSFG_VM_EXE` / `TSFG_RUNTIME_EXE` | 覆盖字节码 VM 或独立运行时可执行文件路径 |
| `TSFG_RUNTIME_LIB` | 覆盖 AOT 链接使用的运行时静态库路径 |
| `TSFG_LLD_LINK` / `TSFG_CLANG_CL` | 覆盖 Windows AOT 链接器或 C 宿主编译器路径 |
| `TSFG_LAVAPIPE_DIR` / `TSFG_VK_LOADER` / `TSFG_VK_ICD` | 配置 Vulkan Loader 与软件 ICD 路径 |

## 5. 发布二进制审计、ISA 静态反汇编核验与来源验签

Windows x64 与 Linux x64 发行包在打包阶段均通过原生与发布治理审计（`tsfgc audit`）：

- **零 Node.js 发行包审计**：校验解压后的 SDK 目录包含 `0` 个 `node` 二进制与 `0` 个产品 `.mjs`/`.cjs` 脚本。
- **Windows PE32+ 导入表封闭性审计**：解析 `tsfg-runtime.exe`、`tsfg-vm.exe`、`tsfg_runtime.dll` 的 PE32+ Import Directory Table，验证对 `tsfg_core_ir`、LLVM、MLIR、Clang、Go、TypeScript 与任何 JS VM 保持零动态依赖。
- **Linux ELF64 依赖闭包与 GLIBC 基线审计**：解析 `tsfg-runtime`、`tsfg-vm`、`libtsfg_runtime.so` 的 `DT_NEEDED` 与 `VERNEED` 节，验证零 `tsfg_core_ir`/LLVM/MLIR/Node/Windows 动态库依赖，且全部 `GLIBC_*` 版本化符号严格控制在 R13 Debian 12 基线内（`<= GLIBC_2.36`）。
- **原生代码段 ISA 静态反汇编审计**：通过锁定 `llvm-objdump` 静态反汇编检查：
  1. `x86-64-v2` 基线运行时与 AOT `<sym>_v2` 入口代码段零非法 `VEX`/`EVEX`（AVX/AVX2/AVX-512）指令泄露；
  2. 多版本 AOT `<sym>_avx2` 入口发射真实 AVX2 `v*` / YMM 向量指令，且零隐式 FMA（`vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`）指令，保证严格 IEEE-754 单步舍入。
- **离线完整性与合规文件**：
  - `sdk-manifest.json` — 记录包内每个文件的精确字节数与 SHA-256 摘要，以及 `zeroNodeAudit`、PE32+/ELF64 导入表与 ISA 审计记录；
  - `sdk-provenance.sig.json` — 针对规范化 `sdk-manifest.json` 生成的 Ed25519 签名与 SPKI 公钥；
  - `spdx-sbom.json`、`LICENSE`、`NOTICE` — SPDX 2.3 软件物料清单与第一方/第三方开源许可声明。

可使用 SDK 自带的原生 `tsfgc audit` 一键验证零 Node.js 布局与 PE32+/ELF64 运行时隔离（传入 `TSFG_LLVM_OBJDUMP` 可同时执行完整 `x86-64-v2` ISA 反汇编审计）：

```cmd
"%SDK%\bin\tsfgc.exe" audit --sdk "%SDK%" --skip-isa
```
