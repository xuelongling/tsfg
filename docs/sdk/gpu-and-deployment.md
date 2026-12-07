<!-- SPDX-License-Identifier: MIT -->

# GPU 计算、部署与完整性校验

## 1. Vulkan 1.3 GPU 计算与 Lavapipe 软件回退

tsfg 运行时默认优先加载系统 `C:\Windows\System32\vulkan-1.dll` 并使用本机硬件 GPU 驱动执行 `@gpu_kernel` 计算任务。

在没有硬件 Vulkan 1.3 驱动的机器（例如无头构建服务器或 CI 容器）上，可直接切换到 SDK 内置的 Mesa Lavapipe 软件计算后端（位于 `redist\lavapipe\`）：

```cmd
set SDK=E:\sdk\tsfg-windows-x64-sdk
set TSFG_LAVAPIPE_DIR=%SDK%\redist\lavapipe
set TSFG_VK_LOADER=%SDK%\redist\lavapipe\vulkan-1.dll
set TSFG_VK_ICD=%SDK%\redist\lavapipe\lvp_icd.x86_64.json
```

`redist\lavapipe\lvp_icd.x86_64.json` 已配置为相对路径 `"./vulkan_lvp.dll"`，解压到任意盘符均可直接生效。

## 2. 应用分发与最小部署清单

打包最终游戏客户端或服务端程序时，**无需随应用分发** `toolchain\`、`compiler\`、`tooling\`、`tsfg-frontend.exe` 或 `tsfg-core-ir.exe`。按部署模式仅携带必要运行文件：

| 部署方式 | 需要随应用分发的文件 |
| --- | --- |
| **AOT 独立原生程序** | `tsfgc aot` 生成的 `.exe` / `.dll`（已静态链接运行时，仅依赖 Windows 系统 DLL） |
| **C/C++ 宿主静态嵌入** | 仅宿主程序本身（已静态链接 `lib\tsfg_runtime.lib`）+ 编译后的 `.tbc` 字节码 |
| **C/C++ 宿主动态嵌入** | 宿主程序 + `bin\tsfg_runtime.dll` + 编译后的 `.tbc` 字节码 |
| **独立运行时执行** | `bin\tsfg-runtime.exe` + 编译后的 `.tbc` 字节码 |
| **可选 GPU 软件回退** | 额外附带 `redist\lavapipe\` 中的 3 个文件并设置 `TSFG_VK_LOADER` / `TSFG_VK_ICD` |

`symbols\tsfg_runtime.pdb` 与 AOT 产出的 `.pdb` 仅用于崩溃符号化与调试，可保存在符号服务器而无需随发布包下发。

## 3. 环境变量参考

| 环境变量 | 作用 |
| --- | --- |
| `TSFG_SDK_ROOT` | 指定 SDK 根目录；直接调用 `bin\tsfgc.cmd` 时会自动推导为当前 SDK 目录 |
| `TSFG_TEMP_DIR` | 指定编译与运行期的临时目录（未设置时使用 `TEMP`/`TMP`） |
| `TSFG_LOCKED_NODE` | 覆盖 `tsfgc.cmd` 使用的 Node.js 路径（默认优先使用 `toolchain\node\node.exe`） |
| `TSFG_FRONTEND_EXE` / `TSFG_CORE_IR_EXE` | 覆盖前端或 Core IR 编译器可执行文件路径 |
| `TSFG_VM_EXE` / `TSFG_RUNTIME_EXE` | 覆盖字节码 VM 或独立运行时可执行文件路径 |
| `TSFG_RUNTIME_LIB` / `TSFG_COMMON_ENGINE_LIB` | 覆盖 AOT 链接使用的运行时静态库路径 |
| `TSFG_CLANG_CL` / `TSFG_LLD_LINK` | 覆盖 AOT 编译与链接器路径 |
| `TSFG_LAVAPIPE_DIR` / `TSFG_VK_LOADER` / `TSFG_VK_ICD` | 配置 Vulkan Loader 与软件 ICD 路径 |

## 4. 校验 SDK 完整性与来源签名

SDK 根目录包含三个可离线验证的完整性与合规文件：

- **`sdk-manifest.json`**：记录包内每个文件的精确字节数与 SHA-256 摘要，以及发货运行时二进制（`tsfg-runtime.exe`、`tsfg-vm.exe`、`tsfg_runtime.dll`）的 PE32+ 导入表审计记录。
- **`sdk-provenance.sig.json`**：针对规范化 `sdk-manifest.json` 生成的 Ed25519 签名与 SPKI 公钥。
- **`spdx-sbom.json`**、**`LICENSE`**、**`NOTICE`**：SPDX 2.3 软件物料清单与第一方/第三方开源许可声明。

可使用包内便携 Node.js 一键验证 Ed25519 签名与全部文件 SHA-256：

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
