<!-- SPDX-License-Identifier: MIT -->

# tsfg Web 平台（浏览器与小游戏）整体架构与实施方案

状态：**已由 [ECP 2026-0015](proposals/2026-0015-wasm32-web-tier1.md) 与 [ADR-0026](adr/0026-wasm32-web-platform.md) 批准并完成 Tier 1 CPU 全链路实现（GPU/WebGPU 留待 R11）**
上位事实来源：[`tsfg-architecture.md`](./tsfg-architecture.md)、[`tsfg-roadmap.md`](./tsfg-roadmap.md)、[`r00-engineering-charter.md`](./r00-engineering-charter.md)、[`ECP 2026-0015`](proposals/2026-0015-wasm32-web-tier1.md)、[`ADR-0026`](adr/0026-wasm32-web-platform.md)

## 1. 目标、已定决策与明确边界

本文定义 `tsfg` 支持 Web 平台的统一技术方案。Web 平台不是独立方言或裁剪版运行时，而是与桌面原生平台同级的 **Tier 1 目标**。

### 1.1 已确定的五项核心工程边界

1. **平台等级为 Tier 1**：Web 目标进入 Tier 1 支持矩阵。每次产品 PR 必须通过 Web 目标的离线构建、容器仿真测试、契约兼容性矩阵与双独立构建 `repro-check` 逐字节一致性校验。
2. **同时覆盖标准浏览器与小游戏容器**：同一套编译器前端、Core IR 与 Zig Runtime 必须同时支持现代桌面/移动浏览器，以及微信小游戏（`WXWebAssembly`）、抖音小游戏（`TTWebAssembly`）等受限容器。
3. **内置多线程与单线程确定性回退**：支持基于 `SharedArrayBuffer` + Web Workers 的并行 ECS 调度；在未开启跨源隔离（无 `COOP/COEP`）的浏览器环境或不支持共享内存的小游戏容器中，必须确定性回退至单线程调度，保持业务语义一致。
4. **交付边界仅限运行时与编译产物**：Web 端只运行 `tsfg-runtime`、`tsfg-vm`、`tsfg-jobs`、`tsfg-abi`、业务 `.tbc`/`.tmeta`/AOT `.wasm`（及 `.wasm.br`）与极薄宿主适配器；编译器 `tsfgc`、`tsfg-compiler-service` 与 `tsfg-lsp` 仍运行于桌面构建机或开发主机，不在浏览器或小游戏内运行。
5. **当前聚焦 CPU 全链路，GPU 留待 R11**：优先闭环 CPU 编译、解释器、`wasm32` AOT、`simd128` 向量化、分代 GC、函数级热更新与 ECS CPU Jobs；显式 GPU Kernel（WebGPU/WGSL）归入 R11 统一实施，但在 R01/R04 中提前预留前向兼容契约。

### 1.2 明确排除项（Non-goals）

遵循 [`tsfg-architecture.md`](./tsfg-architecture.md) 的边界，Web 平台明确禁止以下做法：

- **禁止转译为 JavaScript 执行**：不输出承载业务语义的 `.js` 代码，不使用 JS 对象字典、JS 稀疏数组或隐式装箱。
- **禁止使用 WasmGC 托管 tsfg 引用平面**：不使用浏览器 `structref`/`arrayref` 替代 `tsfg` 自管分代 GC，确保引用句柄代数校验、`eval_bytecode` 内存配额以及解释器/AOT 内存行为跨平台严格一致。
- **禁止将 Wasm 当作语义中间层**：唯一语义中枢仍是 `tsfg Core IR`；`wasm32` 仅是与 `x86_64` 平行的后端目标指令集。
- **禁止引入 Emscripten 进入工具链闭包**：不依赖 Emscripten 的 Python 包装器、Closure Compiler 或黑盒 POSIX JS 胶水，直接由锁定的 Zig 与 Clang/LLD (`wasm-ld`) 产出确定性 `.wasm`。

---

## 2. 总体架构与目标变体模型

### 2.1 编译与运行拓扑

```mermaid
flowchart TD
    SRC[".ts 源码与 .d.ts 声明"] --> FE["TypeScript 前端 + tsfg 语义检查"]
    FE --> HIR["tsfg HIR"]
    HIR --> CIR["tsfg Core IR (wasm32 DataLayout)"]
    CIR --> TBC[".tbc 字节码 + .tmeta 元数据"]
    CIR --> MLIR["tsfg MLIR Dialect -> LLVM IR (wasm32)"]
    MLIR --> LLD["LLD wasm-ld + llvm-objcopy + Brotli"]
    LLD --> WASM_T["shared 载荷 (.shared.wasm / .wasm.br)"]
    LLD --> WASM_S["single 载荷 (.single.wasm / .wasm.br)"]
    LLD --> DBG["外置调试符号 (.wasm.debug)"]
    TBC --> RT["Zig Runtime + tsfg-vm + tsfg-jobs (wasm32-freestanding)"]
    WASM_T --> BROWSER_ISO["跨源隔离浏览器 (Dedicated Main Worker + Job Workers)"]
    WASM_S --> BROWSER_FALLBACK["非隔离浏览器自动回退路径 (单线程确定性调度)"]
    WASM_S --> MINIGAME["微信 / 抖音小游戏 (静态分包 .wasm.br + 单线程确定性调度)"]
    RT --> WASM_T
    RT --> WASM_S
```

### 2.2 规范 Target ID 与面向生产的打包变体模型（`--web-threading`）

WebAssembly 二进制规范规定：启用共享内存的模块必须在 Wasm 导入/内存段中静态声明 `shared` 标志，实例化时**必须**传入由 `SharedArrayBuffer` 构造的 `WebAssembly.Memory({ shared: true })`。在未配置 `COOP/COEP` 响应头的网页或不支持 `SharedArrayBuffer` 的小游戏容器中，携带 `shared` 内存声明的 `.wasm` 会直接实例化失败。

为兼顾**浏览器生产部署的零配置开箱回退**与**小游戏生产发布的极致包体控制**，`wasm32-web` 采用**单一 Target ID + 三态 `--web-threading` 构建选项**（纳入 `Build Identity`）：

| 构建选项 | 适用生产场景 | 包内 Wasm 载荷 | 运行时装载行为 |
|---|---|---|---|
| `--web-threading auto`（**默认**） | **标准 Web 浏览器生产发布** | 同时产出 `shared` 与 `single` 两套 `.wasm` / `.wasm.br` 及对应外置 `.wasm.debug`（前端至 Core IR、`.tbc`/`.tmeta` 仅编译一次） | Browser Loader 自动检测 `crossOriginIsolated && typeof SharedArrayBuffer !== "undefined"`：命中则装载 `shared` 启用多线程，未配置隔离头或内嵌受限 `iframe` 时自动无缝回退装载 `single`，**单次构建包即可直接部署至任意 CDN** |
| `--web-threading single` | **微信 / 抖音小游戏生产发布**或纯单线程渠道 | 仅编译并封装 `single` 载荷（`.wasm` / `.wasm.br` + 外置 `.wasm.debug`），彻底剔除 `shared` 载荷与线程同步桩 | 直接以单线程确定性调度运行，杜绝任何无用二进制进入小游戏分包配额 |
| `--web-threading shared` | 强制跨源隔离的受控宿主或多线程专项验证 | 仅产出 `shared` 载荷 | 缺失 `SharedArrayBuffer` 时立即确定性报错（fail closed） |

三种选项共享完全相同的 32 位 `DataLayout`、`.tsfgabi`、`.tmeta` 与 `.tbc` 格式，不分裂 Contract Set。

---

## 3. 运行基线、指令集、32 位内存布局与 ABI（对接 R01 / R04）

### 3.1 Tier 1 最低容器基线与 Wasm ISA 基线

对标桌面平台的 OS 与 `x86-64-v2` 最低基线，`wasm32-web` 的 Tier 1 最低宿主运行基线固定如下：

| 容器类别 | 最低运行基线 | 关键硬件/引擎前提 |
|---|---|---|
| **桌面与 Android 浏览器** | Chromium ≥ 113（Chrome / Edge）、Firefox ≥ 115 ESR、桌面 Safari ≥ 16.4 | 原生支持 Wasm `simd128`、`bulk-memory`；开启 `COOP/COEP` 时支持 `SharedArrayBuffer` + `OffscreenCanvas` |
| **iOS / iPadOS 浏览器** | **iOS / iPadOS 16.4+**（Safari / WKWebView） | WebKit / JavaScriptCore 自 16.4 起完整支持定宽 Wasm `simd128`；低于 iOS 16.4 的旧设备不进入支持承诺，不维护无 SIMD 的纯标量降级分支 |
| **微信 / 抖音小游戏** | Android V8 内核宿主；iOS 运行于 **iOS 16.4+** 系统环境，微信基础库 ≥ 3.0（或 ≥ 2.32 稳定线）及同等能力抖音小游戏基础库 | 支持 `WXWebAssembly` / `TTWebAssembly` 加载静态分包 `.wasm` / `.wasm.br` 且具备 `simd128` 指令支持 |

在此基线之上，`wasm32-web` 的指令集特性严格收敛如下：

- **必选基础特性**：WebAssembly Core 1.0 + `simd128`（定宽 128 位向量）+ `bulk-memory` + `sign-ext` + `nontrapping-fptoint` + `mutable-globals`。
- **`shared` 载荷附加特性**：`atomics` + `shared-memory` + `tls`。
- **明确不纳入硬基线的特性**：
  - **`relaxed-simd`（严格模式禁用）**：其 FMA、舍入与车道选择语义依赖底层宿主是 x86 还是 ARM，会破坏跨设备按位一致的 `Execution Equivalence`；仅允许在 R01/R08 显式声明的 `fast-math` 模式下可选启用。
  - **`tail-call` 与 `wasm-gc` / 复杂 `reference-types`（不依赖）**：避免移动端存量 JSC/小游戏宿主兼容性风险；`tsfg-vm` 解释器在 `wasm32-web` 下统一编译为单函数预解码寄存器分发循环，保证小游戏 iOS/Android 真机 100% 装载通过。
  - **`Memory64 (wasm64)`（不采用）**：`wasm64` 在浏览器中存在显著的寻址边界检查损耗并使指针体积翻倍，且单标签页/小游戏进程实际可用物理内存远低于 4GB（小游戏通常限制在 1GB～1.5GB 以内），采用 32 位寻址空间（`wasm32`）具备最优的缓存密度与吞吐性能。

### 3.2 32 位 DataLayout 与双平面 ABI 对齐

`wasm32-web` 采用标准 32 位小端线性内存布局（指针 32 位，`i64` 64 位对齐，`v128` 128 位对齐，栈帧 16 字节对齐）。与 64 位桌面目标的关键 ABI 类型对比如下：

| 类型 | `windows-x86_64-msvc` / `linux-x86_64-gnu` | `wasm32-web` | 跨平台契约约束 |
|---|---|---|---|
| `i8…i64`、`u8…u64`、`f16`、`f32`、`f64`、`bool` | 定宽标量 | 定宽标量（大小完全一致） | 二进制与算术语义 100% 相同 |
| `usize` / `isize` | 8 字节（64-bit） | 4 字节（32-bit） | **禁止**在跨平台持久化存档、网络协议或平台无关 schema 中直接序列化 `usize`/`isize` |
| `Handle<T> { index: u32, generation: u32 }` | 8 字节，对齐 4 | 8 字节，对齐 4 | **跨 32/64 位完全一致**，受管对象跨越 ABI 的唯一合法表示 |
| `StringView { ptr, len }` | 16 字节，对齐 8 | 8 字节，对齐 4 | 仅存在于进程内 Zig ↔ tsfg ABI 边界，布局由目标 `DataLayout` 生成 |
| `Span<T>` / `ReadSpan<T>` | 16 字节，对齐 8 | 8 字节，对齐 4 | 同上，两端编译期生成 `size`/`align`/`offset` 静态断言 |
| 函数槽入口（`FunctionEntry`） | 64 位代码地址 | 32 位 `__indirect_function_table` 索引 | 在 `.tmeta` 与 Runtime 内部抽象为目标字长的不透明槽位值 |

这要求 **R04** 在冻结 `.tsfgabi` 与 `.tmeta` 时，必须把 `wasm32-web` 与两个 `x86_64` 目标同时纳入多目标 ABI 探针套件，彻底杜绝任何手写 64 位偏移常量。

---

## 4. 运行时核心机制：GC 根扫描、最小宿主接口与确定性（对接 R05 / R06 / R07）

### 4.1 AOT GC 根扫描：线性内存显式 `ShadowStack`

在 `x86_64` 原生平台上，AOT 代码可通过 LLVM statepoint 与 `.llvm_stackmaps` 直接按返回地址扫描硬件栈帧。但在 WebAssembly 中，**Wasm 虚拟机调用栈与局部变量（Locals / Operand Stack）位于沙箱隔离区，线性内存既不能取地址也无法回溯读取**。

为此，R06（Zig Runtime GC）与 R07（MLIR/LLVM AOT）在 safepoint 根枚举边界上进行目标解耦：

1. **双策略 Lowering Seam**：
   - `x86_64` 目标：`tsfg.safepoint` 降级为 LLVM statepoint / stack map。
   - `wasm32-web` 目标：`tsfg.safepoint` 降级为**线性内存显式根帧（`LinearShadowStack`）**。
2. **紧凑 `RootFrame` 布局**：
   ```text
   RootFrameHeader = extern struct {
     prev: u32,          // 上一帧在线性内存中的偏移指针
     descriptor_id: u32, // 指向只读数据段的静态槽位布局描述符
   };
   // 紧随其后为 N 个活跃引用平面对象指针/槽位：slots: [N]u32
   ```
   每个线程（`single` 模式下为单一全局变量）维护一个 `gc_shadow_top: u32`。包含跨 safepoint 存活受管引用的 AOT 函数在入口将 `RootFrame` 压入线性内存栈，在跨 safepoint 前更新活跃槽位，在出口（含异常展开路径）弹出。
3. **热路径零开销保证**：
   - `tsfg` 严格区分**值平面**与**引用平面**：所有值类型方法、不触发受管分配的叶子函数，以及**全部 `@system` ECS 计算内核**（内核静态禁止 GC 引用与受管分配）均**不生成 `RootFrame` 序言与尾声**，计算密集循环保持零额外指令开销。
   - 年轻代移动回收时，GC 统一遍历 `tsfg-vm` 解释器寄存器根表与 AOT `gc_shadow_top` 链表并原地修正线性内存槽位，双后端 GC 保活与代数失效语义完全等价。

### 4.2 最小化 Freestanding 宿主导入契约（`tsfg_web_host_v1`）

`tsfg-runtime` 在 `wasm32-web` 下基于 `wasm32-freestanding` 构建，不依赖完整 POSIX 文件系统或 WASI libc，仅通过单一命名空间 `tsfg_host` 导入最小宿主能力（其余业务宿主 API 走标准的 `@abi` 绑定生成与 Capability Table）：

| 导入分类 | 核心原语职责 | 浏览器实现 | 小游戏实现 | Node 24 离线沙箱实现 |
|---|---|---|---|---|
| **时钟与计时** | 单调纳秒时钟（仅用于性能 profiling，禁止隐式渗入确定性逻辑内核） | `performance.now()` | `wx.getPerformance().now()` | `process.hrtime.bigint()` |
| **熵源与随机** | 初始化显式随机种子（确定性回放模式下由宿主注入固定种子） | `crypto.getRandomValues` | 容器安全随机或宿主种子 | 固定测试种子 / `node:crypto` |
| **内存增长通知** | `memory.grow` 后的宿主视图刷新回调（用于在非 SAB 下刷新 JS `Uint8Array` 缓存视图） | 刷新 ` WebAssembly.Memory.buffer` 视图 | 刷新 `WXWebAssembly.Memory` 视图 | 刷新 Node `Buffer` 视图 |
| **诊断与 Trap** | 结构化 panic/trap 码、栈回溯符号摘要与日志字节流输出 | `console` / 错误回调 | `console` / 小游戏日志管理器 | 写入测试捕获管道供断言校验 |
| **线程同步钩子** | 仅 `shared` 变体导入：Worker 唤醒通知与非主线程等待原语 | `Worker.postMessage` + `Atomics` | 不导入（使用 `single` 变体） | `node:worker_threads` + `Atomics` |

该设计使**同一个 `.wasm` 载荷无需重新编译即可在 Node 24 离线测试器与目标前端容器间直接运行**，彻底消除“测试跑一套二进制、线上跑另一套二进制”的漂移风险。

### 4.3 算术、浮点与 Trap 执行等价

- **整数 Trap**：除零、有符号溢出除法（`INT_MIN / -1`）及越界移位在 Core IR 中显式规范化，确保 `tsfg-vm` 与 Wasm `i32.div_s`/`i64.div_s` 触发相同类别的确定性 trap，而非静默饱和截断。
- **浮点按位一致**：Wasm 基础浮点算术遵循严格 IEEE-754；在涉及可能产生不同 payload NaN 的运算边界，按 R01 严格模式规范执行 canonical NaN 归一化，保证解释器、`wasm32` AOT 与 `x86_64` AOT 严格模式结果逐位一致。

---

## 5. 浏览器与小游戏双容器运行与热更新方案（对接 R09）

### 5.1 容器能力差异与适配策略

| 能力维度 | 跨源隔离浏览器（`COOP/COEP`） | 普通浏览器（无 `COOP/COEP`） | 微信 / 抖音小游戏容器 |
|---|---|---|---|
| **推荐装载变体** | `threaded`（自动探测命中） | `single`（自动探测回退） | `single`（构建期静态选定） |
| **Wasm 加载方式** | `WebAssembly.instantiateStreaming` | `WebAssembly.instantiateStreaming` | `WXWebAssembly.instantiate("/subpkg/app.wasm.br", imports)`（**仅接受包内静态文件路径**） |
| **动态字节流编译 Wasm** | 支持（除非被页面严格 CSP 禁用） | 支持（除非被页面严格 CSP 禁用） | **禁止**（不支持传入 `ArrayBuffer`/`Uint8Array` 编译新 Wasm） |
| **包体与分包限制** | 常规网络缓存与流式编译 | 常规网络缓存与流式编译 | 主包通常 ≤ 4MB，总包 ≤ 20～30MB；支持代码分包与 `.wasm.br` 原生 Brotli 解压装载 |
| **函数级热更新上限** | `native → bytecode → new native` | `native → bytecode → new native`（CSP 禁止时停留在 `bytecode`） | **开发期/合规热修：`native → bytecode`**；线上发布默认关闭动态热更 |

### 5.2 小游戏包体预算与分包加载规范

针对小游戏严苛的包体约束，`wasm32-web` 采取三项针对性设计：

1. **零臃肿胶水与纯 Zig Runtime**：不携带任何 JS VM、C++ 标准库异常栈展开（`tsfg` 受管异常不跨越 C/Zig ABI，无需链接重型 `libcxxabi`/Itanium C++ EH）或 POSIX 模拟层，将核心 `tsfg-runtime` + `tsfg-vm` + `tsfg-jobs` 基础体积控制在数百 KB 量级。
2. **DWARF 符号彻底外置**：`release` 构建虽保留边界检查与句柄代数校验，但全部 `.debug_*` 段均通过 `llvm-objcopy` 剥离至包外独立 `.wasm.debug`，主 `.wasm` 仅保留轻量 `build_id` 与函数索引表，配合线上崩溃上报做离线符号还原。
3. **主包引导 + 分包装载**：极薄的 `tsfg-minigame-loader`（数 KB JS）置于小游戏主包，大型 `.wasm.br` 与业务 `.tbc`/`.tmeta` 资源置于小游戏独立分包，分包下载就绪后调用 `WXWebAssembly.instantiate` 初始化。

### 5.3 分级函数热更新（`FunctionCell` Web 协议）

在 `wasm32-web` 中，`FunctionCell.entry` 存储 `__indirect_function_table`（`WebAssembly.Table`）的 `u32` 函数槽位索引：

1. **第一级：`native → bytecode`（浏览器与小游戏通用）**
   - 编译器对变更函数生成新 `.tbc` 并完成签名、闭包捕获布局与效果哈希校验。
   - Runtime 通过字节码验证器 `verify()` 加载新模块，将目标 `FunctionCell` 标记为 `tier = bytecode`，并将其 `entry` 原子更新为统一解释器跳板槽位（trampoline）。
   - **关键价值**：该路径只传输和解析纯数据态 `.tbc` 字节流，**不调用任何动态 Wasm 编译 API**。即使在微信开发者工具、真机扫码预览或禁止动态 Wasm 的 CSP 页面中，也能获得毫秒级函数热更新体验。
2. **第二级：`bytecode → new native`（仅限允许动态编译 Wasm 的标准浏览器环境）**
   - `tsfg-compiler-service` 调用 `wasm-ld --experimental-pic -shared` 生成符合 Wasm `dylink.0` 约定的轻量补丁 `.wasm`（side module），共享主模块的 `WebAssembly.Memory` 与 `WebAssembly.Table`。
   - 宿主 Loader 调用 `WebAssembly.instantiate(patchBytes, sharedImports)`，从 Runtime 维护的 **Table 槽位空闲链表（Slot Free-List）** 中分配（必要时 `table.grow`）槽位写入新导出函数，原子更新 `FunctionCell.entry` 与 `tier = native`。
   - **Epoch 卸载与槽位回收**：由于标准 `WebAssembly.Table` 容量只增不减，当 epoch 回收器确认旧补丁版本已无活动栈帧后，Runtime 将旧槽位覆写为统一 trap 桩函数并归还至 Slot Free-List 供后续热更复用，同时宿主释放对旧 `WebAssembly.Instance` 的 JS 引用交由浏览器引擎回收机器码内存。
3. **容器能力门禁**：宿主初始化时向 Runtime 注入不可伪造的 `host_capabilities.dynamic_native_code` 布尔标志。小游戏 Loader 固定传入 `false`；若收到 side-wasm 补丁安装请求，`preparePatch` 确定性返回 `CapabilityDenied` 并保持当前已验证的 `bytecode` 或既有 `native` 版本稳定运行。

---

## 6. CPU 游戏计算：线程拓扑、确定性回退与 SIMD128（对接 R10）

### 6.1 隔离浏览器的 Engine Main Worker 线程拓扑

浏览器平台有一条硬性限制：**UI 主线程严禁调用 `Atomics.wait`**（调用即抛出 `TypeError`）。若将 Zig 游戏主循环放在浏览器 UI 主线程，则主线程无法同步等待 Worker 线程池完成当前帧的 ECS chunk 并行任务，只能退化为高延迟的异步跨帧回调或消耗电量的自旋忙等。

因此，`wasm32-web` 的 `shared` 多线程模式采用 **Engine Main Worker 架构**：

```mermaid
flowchart LR
    UI["浏览器 UI 主线程 (DOM 输入采集 / WebAudio 桥接 / Canvas 挂载)"]
    MW["Dedicated Engine Main Worker (Zig 宿主主循环 + tsfg-runtime 主调度器)"]
    JW1["Job Worker 1 (tsfg-jobs 工作窃取线程)"]
    JW2["Job Worker N (tsfg-jobs 工作窃取线程)"]
    SAB["共享 WebAssembly.Memory (SharedArrayBuffer: ECS Archetype Chunks + GC 堆)"]

    UI <-->|"轻量环形队列 / postMessage + OffscreenCanvas"| MW
    MW <-->|"Atomics.wait / notify (微秒级帧内屏障)"| JW1
    MW <-->|"Atomics.wait / notify (微秒级帧内屏障)"| JW2
    MW --- SAB
    JW1 --- SAB
    JW2 --- SAB
```

- **Dedicated Engine Main Worker** 承载完整的帧推进与 `tsfg-runtime` 主线程，拥有合法的 `Atomics.wait` 阻塞权限，可在单帧预算（如 16.6ms）内零自旋唤醒并汇合所有子 `Job Worker`，并直接通过 `OffscreenCanvas` 驱动渲染管线。
- **UI 主线程** 保持极简，仅负责捕获鼠标/键盘/触控/手柄事件写入共享无锁输入缓冲，以及处理浏览器要求必须在主线程触发的用户手势激活（如 AudioContext resume、Fullscreen）。

### 6.2 单线程确定性回退（Single-Threaded Deterministic Fallback）

当运行在非隔离浏览器（无 `SharedArrayBuffer`）或小游戏容器时，装载 `single` 变体并启用单线程确定性调度器：

1. **用户代码与 `.tmeta` 零改动**：`@component`、`@system`、`Query<[Write<A>, Read<B>]>` 与编译产出的静态读写冲突图完全不变。
2. **固定拓扑与分块顺序**：单线程调度器按编译期生成的系统依赖 DAG 确定性拓扑序依次执行每个 `@system`，系统内部对匹配的 archetype 与 `chunk_id` 按严格升序逐块调用同一个向量化内核函数。
3. **跨模式结果一致性契约**：
   - 对于满足静态无读写冲突检查的常规组件更新系统，`shared` 多线程模式与 `single` 单线程回退模式的输出世界状态**逐位一致**。
   - 对于涉及跨 chunk 聚合的并行归约（Parallel Reduction），提供固定分块二元归约树协议：无论由 1 个线程顺序执行还是由 N 个 Worker 并行窃取，均按固定的 `(chunk_id, lane)` 树形顺序合并中间结果，消除线程数变化或回退带来的数值漂移。

### 6.3 `simd128` 向量化对齐

- Archetype chunk 内的每个组件列起始地址在 `wasm32-web` 下按 **16 字节（128-bit）强制对齐**。
- Core IR 的 `tsfg.query` / `tsfg.parallel_for` 经 MLIR `vector` dialect 降级为 LLVM `<4 x float>`、`<4 x i32>` 等 128 位向量操作，直出 Wasm `v128` 指令。由于 `single` 与 `shared` 变体均将 `simd128` 作为硬基线，**即便在小游戏或无 `SharedArrayBuffer` 的单线程回退模式下，ECS 内核依然享有完整的 4 路 `f32`/`i32` SIMD 硬件加速**。

### 6.4 面向 R11（WebGPU）的前向预留

当前阶段不实现 GPU 后端，但在 R01 与 R04 中固化三条不产生返工的前向约束：

1. 内核子语言规范中，双精度浮点 `f64` 在 GPU target 上定义为需显式声明的可选设备能力（WebGPU/WGSL 无 `f64` 支持），避免通用数学内核默认隐式升格到 `f64`（注意 TypeScript `number` 为 `f64`，因此 `@component` 与内核文档应引导显式使用 `f32`/`i32` 等定宽类型）。
2. 内核借用与 `Span` 访问禁止暴露裸整数地址算术，保持与 WGSL 结构化 storage buffer 寻址模型兼容。
3. Host ABI 能力表预留不透明设备队列与 buffer 句柄命名空间，不与 CPU 值平面内存布局耦合。

---

## 7. Hermetic Build、工具链闭包与 Tier 1 验证体系（对接 R00 / R08 / R13）

### 7.1 工具链闭包评估（零膨胀复用）

审查 [`eng/toolchains.lock.json`](../eng/toolchains.lock.json) 中 R00 已锁定的工具链版本：

| 已锁定工具 | 版本 | 在 `wasm32-web` 中的职责 | 是否需新增外部工具 |
|---|---|---|---|
| **Zig** | `0.16.0` | 编译 `tsfg-runtime`、`tsfg-vm`、`tsfg-jobs` 至 `wasm32-freestanding`（含 `simd128` / `atomics`） | **否**（原生内置） |
| **LLVM / Clang / LLD** | `22.1.6` | `wasm32` LLVM IR 代码生成、`wasm-ld` 静态/动态补丁链接、`llvm-objcopy` 分离 `.wasm.debug` | **否**（`lld` 与 `llvm-objcopy` 已在锁定包内） |
| **Node.js** | `24.20.0 LTS` | 驱动 `tsfg-build` 控制面，并利用内置 **V8 Wasm 引擎** 在离线沙箱内执行 Tier 1 测试与差分验证 | **否**（原生内置 V8 Wasm + `simd128` + `worker_threads`） |

> **关于 C/C++ Sysroot 的约束**：编译器（TypeScript 前端、MLIR、LLVM）仅运行在 Windows/Linux 构建宿主上，不编译到 `wasm32`；进入 `wasm32-web` 发布 payload 的运行时完全由 Zig 编写（`wasm32-freestanding`），业务 AOT 代码由 MLIR/LLVM 直接生成目标对象并交由 `wasm-ld` 链接，因此**初期无需引入 `wasi-sdk` 或额外 C++ sysroot**。若未来确有第三方纯 C 模块需进入 Web 运行时 payload，必须先通过 `toolchain-major-minor` ECP 将内容锁定的最小 sysroot 纳入 `toolchains.lock.json`。

### 7.2 打包、符号分离、确定性 `.wasm.br` 与逐字节可复现（Reproducibility Set）

- **构建配置映射**：
  - `debug`：Zig `Debug` + LLVM `-O0`，保留完整断言、越界/代数/并发读写检查与分离 DWARF。
  - `release`：Zig `ReleaseSafe` + LLVM `-O2`，保留边界与句柄代数安全检查，禁止 LTO、PGO、`fast-math` 与 `relaxed-simd`；使用 `llvm-objcopy` 剥离 `.debug_*` 段生成外部 `<module>.wasm.debug`，写入确定性关联摘要。
- **确定性 `.wasm.br` 纳入核心 `Reproducibility Set`**：
  - 每次 `tsfg-build package --target wasm32-web` 对所有已剥离 `.debug_*` 段的净载荷 `.wasm` 同步生成对应的 `.wasm.br`（直接服务微信/抖音小游戏分包装载与 Web CDN `Content-Encoding: br` 静态预压缩部署），并将其纳入包内 `artifact-manifest.json` 与 `Reproducibility Set`。
  - 压缩实现统一调用已锁定的 `Node.js 24.20.0` 内置 `node:zlib.brotliCompressSync`（绑定闭包内固定原生 Brotli 版本，无外部系统命令依赖），编码参数固定写入构建策略元数据：
    - `BROTLI_PARAM_MODE = BROTLI_MODE_GENERIC (0)`
    - `BROTLI_PARAM_LGWIN = 22`（4MB 标准滑动窗口，保证浏览器与小游戏原生解压器 100% 兼容）
    - `BROTLI_PARAM_LGBLOCK = 0`
    - `BROTLI_PARAM_QUALITY`：`release` 固定为 `11`（极限压缩率，保障小游戏分包配额），`debug` 固定为 `4`
    - `BROTLI_PARAM_SIZE_HINT`：精确等于输入净载荷 `.wasm` 的字节长度
  - RFC 7932 裸 Brotli 字节流不含时间戳、路径或 OS 头字段，跨 Windows 与 Linux 构建宿主产出 100% 逐字节一致的 `.wasm.br`。
- **包格式与成员清单**：
  - 归档命名遵循 R00 统一规范：`tsfg-v<product-semver>-wasm32-web-<profile>-<build-id前16位>.tar.zst`（`Build Identity` 包含 `--web-threading` 的规范值 `auto`、`single` 或 `shared`）。
  - 包内规范成员包括：对应变体的 `.wasm` 与 `.wasm.br`、外置 `.wasm.debug`、零外部依赖的 `browser` / `minigame` 宿主加载器以及 `artifact-manifest.json`。
- **`repro-check`**：与 Windows/Linux 完全一致，由两个不同绝对工作区、空增量状态的独立 producer 构建，第三个 build-free job 对含 `.wasm`、`.wasm.br` 与 `.wasm.debug` 在内的全部未签名 payload 逐字节比对。

### 7.3 离线 PR 门禁（三态容器仿真 Fixture）与外部真实容器认证

`tsfg` 的 PR 构建测试运行在无外部网络的隔离沙箱中（Linux loopback-only network namespace + `ptrace` 路径审计，Windows WFP 进程阻断）。利用已锁定的 Node.js 24 V8 运行时，`tsfg-build test --target wasm32-web` 在离线沙箱内强制执行以下**三态容器仿真测试（`--web-fixture`）**：

1. **`--web-fixture browser-isolated`**：
   - 针对默认 `auto`（或 `shared`）包，通过 Browser Loader 自动命中 `shared` 载荷，使用 `SharedArrayBuffer` 与 `node:worker_threads` 启动 Engine Main Worker + 多 Job Workers，验证并发 ECS 调度、并发 safepoint GC 以及 `dylink.0` side-wasm 原生热更新全流程。
2. **`--web-fixture browser-unisolated`**：
   - 针对**同一个默认 `auto` 生产包**，在沙箱全局环境中移除/禁用 `SharedArrayBuffer`，验证 Browser Loader 零配置回退装载 `single` 载荷，并校验单线程确定性调度与 `browser-isolated` 的输出逐位一致性。
3. **`--web-fixture minigame`**：
   - 针对 `--web-threading single` 小游戏生产包，在沙箱中解压校验包内 `.wasm.br` 与 `.wasm` 逐字节等价，并模拟 `WXWebAssembly` / `TTWebAssembly` 的严格受限环境：**封禁 `SharedArrayBuffer`、封禁传入 `ArrayBuffer`/`Uint8Array` 动态编译 `WebAssembly.Module`/`instantiate`、封禁一切 DOM/Node 全局对象访问**，仅允许传入包内冻结静态路径完成实例化，验证静态 AOT 执行、纯 `.tbc` 字节码热切换以及对原生补丁包的确定性 `CapabilityDenied` 拒绝。

**阶段关闭与 Stable 晋升外部容器证据**（对标 R00 的 Debian 12 / Windows 11 断网 VM runtime smoke）：

- hosted CI 的 Node 24 V8 离线测试负责每次 PR 的快速确定性门禁，但不能替代真实浏览器与小游戏宿主认证；
- 在里程碑关闭与每次 Stable Integration 晋升前，必须在外部隔离验证环境中对构建产出的同一 package 执行：**锁定版本的无头浏览器引擎矩阵（Chromium / WebKit ≥ 16.4 / Gecko）测试**与**微信/抖音小游戏基础库运行时 smoke 测试**，并将容器版本、硬件/OS 信息与通过摘要归档至 Release Evidence。

---

## 8. 工程治理准入（ECP）与分阶段推进路线

### 8.1 ECP 治理与 R00 衔接策略

根据 [`docs/proposals/README.md`](./proposals/README.md) 与 [`eng/ecp-gate.mjs`](../eng/ecp-gate.mjs) 的自动分类规则，正式将 `wasm32-web` 写入支持矩阵会触碰受控工程边界：

- **推进节奏**：**不打断当前 R00（`0.1.0`）既有 Windows/Linux 基线的验收与首次晋升闭环**。在 R00 关闭（或 R01/R04 启动前）立即提交专门的 proposal-only PR：
  - 提案涵盖边界：`tier-1`（更新 `r00-engineering-charter.md` §6 与 `eng/toolchains.lock.json` 的 `targets.wasm32-web`）、`release-security`（若更新 §13 外部浏览器/小游戏认证证据条款）及 `durable-decision`（新增 Web Tier 1 基线、三态 `--web-threading` 与 `.wasm.br` 可复现打包 ADR）。
- 待该 ECP 状态变更为 `accepted` 并合入 base 后，再提交带 `ECP: docs/proposals/<file>.md` 标记的实现 PR 接入 `tsfg-build`。

### 8.2 与 Roadmap（R01–R13）的协同实施表

| 阶段 | Web 平台必须同步交付的内容 | 阶段验收增量标准 |
|---|---|---|
| **R00 后置 ECP + 构建底座** | 合入 `wasm32-web` Tier 1 ECP；`tsfg-build` 支持 `--target wasm32-web --web-threading auto\|single\|shared` 的 smoke 构建、`.wasm.debug` 分离、确定性 `.wasm.br` 生成、Node 24 三态 fixture 测试与 `repro-check` | Linux/Windows 宿主均可离线交叉产出含 `.wasm.br` 在内逐字节一致的 `wasm32-web` 包；`minigame` fixture 阻断任何动态 Wasm 编译依赖 |
| **R01（语言语义）** | 固化 32 位 `usize` 边界、严格模式禁用 `relaxed-simd`、canonical NaN 规则、并行归约确定性树协议及内核 `f64` 设备能力解耦 | Conformance corpus 覆盖 32 位地址与边界溢出正负例 |
| **R04（格式与 ABI）** | `.tsfgabi`/`.tmeta` 接入 `wasm32` DataLayout；`FunctionEntry` 抽象为槽位值；多目标 ABI 探针同时跑 `x86_64` 与 `wasm32` | Zig `wasm32-freestanding` 与 Clang `--target=wasm32` 结构体布局探针 100% 逐字段吻合 |
| **R05 / R06（VM 与 Runtime）** | `tsfg-runtime` + `tsfg-vm` 编译至 `wasm32-freestanding`；实现 `tsfg_web_host_v1`、线性内存分代 GC 与 `LinearShadowStack` 根扫描接口；提供 `browser` 与 `minigame` 薄 Loader | G2 语义闭环在 Node 24 三态 fixture（含 `minigame` `.wasm.br` 解压装载）全量通过 |
| **R07 / R08（AOT 与双后端等价）** | MLIR/LLVM `wasm32` (`simd128`) 代码生成、`RootFrame` 自动插桩与叶子/内核函数零开销优化；接入 R08 跨后端/跨平台差分平台 | 同一 Core IR 在 `wasm32` VM、`wasm32` AOT 与 `x86_64` AOT 严格模式下全矩阵零未归类差异 |
| **R09（FunctionCell 热更新）** | 实现基于 `WebAssembly.Table` 槽位空闲链表的 `native → bytecode`（浏览器+小游戏）与 `dylink.0` `bytecode → new native`（浏览器）切换与回收 | `browser-isolated` 完成原生回切压力测试；`minigame` 完成纯 `.tbc` 热更与原生补丁安全拒绝测试 |
| **R10（ECS 与 CPU Jobs）** | 实现 Dedicated Engine Main Worker + SAB 工作窃取线程池、单线程确定性回退调度器以及 16 字节对齐列 `simd128` 向量化 | `browser-isolated` 与 `browser-unisolated` / `minigame` 输出逐位一致，且达到 Web CPU 帧预算门槛 |
| **R11（显式 GPU Kernel）** | 评估并接入离线 WGSL 生成链与 WebGPU 设备后端（对不支持 WebGPU 的小游戏宿主执行静态/运行时 feature negotiation） | WebGPU 真实设备 conformance 与错误恢复通过 |
| **R12 / R13（工具链与平台认证）** | Source map / `.wasm.debug` 浏览器与小游戏崩溃符号还原工具、分包体积审计、全浏览器引擎（含 iOS 16.4+ WebKit）与小游戏真机长稳认证 | G6 产品闭环在 Windows、Linux、标准浏览器与目标小游戏容器全绿关闭 |

---

## 9. 已收敛生产决策汇总与下一步执行入口

### 9.1 已锁定的关键工程决策

1. **平台等级与硬件/OS 基线**：`wasm32-web` 定为 **Tier 1**，最低容器基线锁定为 **iOS / iPadOS 16.4+**、Chromium ≥ 113、Firefox ≥ 115 ESR 及支持 `simd128` 与 `.wasm.br` 的主流微信/抖音小游戏基础库；全线启用定宽 `simd128`，不维护纯标量无 SIMD 降级分支，严格模式禁用非确定性 `relaxed-simd`。
2. **面向生产的打包形态**：采用 `--web-threading auto|single|shared`（默认 `auto`）。浏览器生产发布直接使用默认的 `auto` 单包即可获得跨源隔离多线程与非隔离单线程的自动探测回退；小游戏生产发布使用 `single` 获得无多余线程桩的精简分包。
3. **确定性 Brotli 纳入核心产物**：`.wasm.br` 由锁定的 Node 24 内置 Brotli 编码器按固定参数直接生成，进入 `tsfg-build package` 的 `Reproducibility Set` 与 `repro-check` 逐字节校验。
4. **交付与阶段重心**：仅交付运行时与编译产物（编译器保持桌面宿主运行）；当前聚焦 CPU 全链路闭环，WebGPU/WGSL 留待 R11 收口。

### 9.2 下一步执行动作

1. 完成当前 R00 既有 Windows/Linux 基线验收收口。
2. 按 §8.1 起草并提交 `wasm32-web` Tier 1 的 **Proposal-only ECP PR**（关联 `tier-1`、`release-security`、`durable-decision` 边界）。
3. 在 R01（语言语义）与 R04（跨仓制品格式与 ABI）的 **grill with docs / to spec** 阶段，将本文 §3 与 §4 的 32 位 DataLayout、`LinearShadowStack` 根协议及确定性归约规则直接作为强制输入条款。
