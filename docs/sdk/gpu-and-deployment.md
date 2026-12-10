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

打包最终游戏客户端或服务端程序时，**无需随应用分发** `toolchain/`、`compiler/`、`tooling/`、`tsfg-frontend` 或 `tsfg-core-ir`。按部署模式仅携带必要运行文件：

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
| `TSFG_SDK_ROOT` | 指定 SDK 根目录；直接调用 `bin\tsfgc.cmd` 或 `bin/tsfgc` 时会自动推导为当前 SDK 目录 |
| `TSFG_TEMP_DIR` | 指定编译与运行期的临时目录（未设置时使用 `TEMP`/`TMP`） |
| `TSFG_FORCE_ISA` | 设为 `x86-64-v2`（或 `x86_64_v2`/`v2`/`baseline`）时强制纯值 AOT `@system` 内核回退至 `x86-64-v2` 基线入口（`<sym>_v2`），用于双 ISA 同机差分校验或现场应急降级 |
| `TSFG_LOCKED_NODE` | 覆盖 `tsfgc` 使用的 Node.js 路径（Windows SDK 默认优先使用 `toolchain\node\node.exe`） |
| `TSFG_FRONTEND_EXE` / `TSFG_CORE_IR_EXE` | 覆盖前端或 Core IR 编译器可执行文件路径 |
| `TSFG_VM_EXE` / `TSFG_RUNTIME_EXE` | 覆盖字节码 VM 或独立运行时可执行文件路径 |
| `TSFG_RUNTIME_LIB` | 覆盖 AOT 链接使用的运行时静态库路径 |
| `TSFG_CLANG_CL` / `TSFG_LLD_LINK` | 覆盖 Windows AOT 编译与链接器路径 |
| `TSFG_LAVAPIPE_DIR` / `TSFG_VK_LOADER` / `TSFG_VK_ICD` | 配置 Vulkan Loader 与软件 ICD 路径 |
| `TSFG_FUZZ_SEED` / `TSFG_FUZZ_ITERS` | 可选；固定对抗性 Fuzz 套件（`tooling/fuzz/adversarial-runner.mjs`）的确定性随机种子与迭代轮次 |

## 5. 发布二进制审计、ISA 静态反汇编核验与来源验签

Windows x64 与 Linux x64 发行包在打包阶段均通过 E9/E10 机器审计（`tooling/release/release-audit.mjs` 与 `tooling/release/isa-and-elf-audit.mjs`）：

- **Windows PE32+ 导入表封闭性审计**：解析 `tsfg-runtime.exe`、`tsfg-vm.exe`、`tsfg_runtime.dll` 的 PE32+ Import Directory Table，验证对 LLVM、MLIR、Clang、TypeScript 与任何 JS VM 保持零动态依赖。
- **Linux ELF64 依赖闭包与 GLIBC 基线审计**：解析 `tsfg-runtime`、`tsfg-vm`、`libtsfg_runtime.so` 的 `DT_NEEDED` 与 `VERNEED` 节，验证零编译器/LLVM/MLIR/Node/Windows 动态库依赖，且全部 `GLIBC_*` 版本化符号严格控制在 R13 Debian 12 基线内（`<= GLIBC_2.36`）。
- **原生代码段 ISA 静态反汇编审计**：通过锁定 `llvm-objdump` 静态反汇编检查：
  1. `x86-64-v2` 基线运行时与 AOT `<sym>_v2` 入口代码段零非法 `VEX`/`EVEX`（AVX/AVX2/AVX-512）指令泄露；
  2. 多版本 AOT `<sym>_avx2` 入口发射真实 AVX2 `v*` / YMM 向量指令，且零隐式 FMA（`vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`）指令，保证严格 IEEE-754 单步舍入。
- **离线完整性与合规文件**：
  - `sdk-manifest.json` — 记录包内每个文件的精确字节数与 SHA-256 摘要，以及 PE32+/ELF64 导入表与 ISA 审计记录；
  - `sdk-provenance.sig.json` — 针对规范化 `sdk-manifest.json` 生成的 Ed25519 签名与 SPKI 公钥；
  - `spdx-sbom.json`、`LICENSE`、`NOTICE` — SPDX 2.3 软件物料清单与第一方/第三方开源许可声明。

可使用便携 Node.js 一键验证 Ed25519 签名与全部文件 SHA-256：

```cmd
"%SDK%\toolchain\node\node.exe" --input-type=module -e ^
  "import { readFileSync } from 'node:fs'; import { createHash, verify } from 'node:crypto'; import path from 'node:path'; ^
   const root = process.env.SDK; ^
   const raw = readFileSync(path.join(root, 'sdk-manifest.json'), 'utf8').trim(); ^
   const sig = JSON.parse(readFileSync(path.join(root, 'sdk-provenance.sig.json'), 'utf8')); ^
   if (!verify(null, Buffer.from(raw, 'utf8'), sig.publicKeyPem, Buffer.from(sig.signatureBase64, 'base64'))) throw new Error('Ed25519 signature invalid'); ^
   const manifest = JSON.parse(raw); ^
   for (const f of manifest.files) { ^
     const h = 'sha256:' + createHash('sha256').update(readFileSync(path.join(root, f.path))).digest('hex'); ^
     if (h !== f.sha256) throw new Error('Hash mismatch: ' + f.path); ^
   } ^
   console.log('Verified', manifest.files.length, 'files and Ed25519 signature OK');"
```
