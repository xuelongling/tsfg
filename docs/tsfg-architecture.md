<!-- SPDX-License-Identifier: MIT -->

# tsfg（TypeScript for Game）整体架构方案

## 阶段与状态

本文件描述最终功能边界，不表示能力已存在，也不要求先把全部生态设施建齐。依据 [ECP-0001](proposals/0001-windows-first-development.md) 与 [Roadmap](tsfg-roadmap.md)，当前第一目标是 Windows 本机功能开发：先 R00 Development Ready，再按 W1–W6 完成 Windows 全部功能，最后 W7/R13 认证平台与正式发布。开发验收直接使用当前 Windows 宿主，不要求安装 Windows 虚拟机。

语言、HIR/Core IR、字节码、ABI、运行时与工具按真实能力联合切片。先建立可执行子集，但最终必须补齐下述完整语言、VM/AOT、GC、热更/迁移、CPU 计算、一个真实 Windows GPU 后端、本地编辑/调试/包消费；不能以演示替代完整功能。CLI 和诊断从首条链路提供。最低 OS、Linux、多设备及公共分发生态不阻断 Windows 开发。

未发布且未承诺兼容的同仓开发格式可以版本化原子更新，并显式拒绝旧缓存/格式；已发布受支持版本仍履行兼容承诺。两次 Reflection Digest 一致性从真实 Reflection producer/consumer 实现时按 Roadmap RF-01 验收，不能由 R00 空 Contract Set 代替。GC 根、ABI、verifier、借用/效果、并发和代码回收必须随对应能力验收，不后置到发布阶段。

## 远景与目标

tsfg 是面向游戏引擎的静态语言、编译器和运行时。源码采用 TypeScript 语法与类型工具，宿主采用 Zig；同一份源码同时生成解释器字节码和原生机器码。tsfg 不是 JavaScript 实现，也不承诺 ECMAScript 运行时兼容。

tsfg 的核心目标：

- TypeScript 与 Zig 共享固定内存布局；AOT 调用零封送、零复制。
- 函数级热更新按“旧原生代码 → 字节码解释执行 → 新原生代码”切换。
- 解释器和 AOT 共用类型、控制流、异常和内存语义。
- 数据导向容器、查询、并行调度和向量化属于语言与编译器，不形成 Unity 式的多套 API。
- `eval_bytecode` 只执行已经验证的 tsfg 字节码，不在运行时编译源码。
- 编译器可复用 TypeScript、Mojo、MLIR、LLVM 及相关开源实现中的代码；R00 只规定载体为同级 upstream fork、Integration Manifest 完整 commit OID、逐文件审计与 fork 特性分支，不批准任何具体来源或迁入内容，也不依赖对方产品运行时。

## 明确边界

tsfg 不支持以下内容：

- `.js`、`.mjs`、`.cjs`、JS 字节码和 JS 包。
- `any`、`eval`、`Function(string)`、原型链修改、`Proxy`、动态属性增删。
- JS 数组、JS 对象字典、隐式装箱、隐式数值类型变化、宽松相等。
- 将 GC 对象裸指针交给 Zig。
- 运行时携带 TypeScript 前端、MLIR 或 LLVM。
- 正在执行的栈帧迁移；旧栈帧执行结束，新调用进入新函数版本。
- 把 MLIR 字节码当作游戏运行时字节码。

## 总体结构

```mermaid
flowchart TD
    S[".ts 源码与 .d.ts 声明"] --> F["TypeScript 前端 + tsfg 语义检查"]
    F --> H["tsfg HIR"]
    H --> C["tsfg Core IR（MLIR 承载）"]
    C --> B["tsfg Bytecode"]
    C --> M["AOT lowering：tsfg / 官方 dialect"]
    B --> V["Zig 解释器"]
    M --> L["MLIR/LLVM 原生对象"]
    V --> R["Zig Runtime"]
    L --> R
```

编译产物分为五类：

| 产物 | 内容 | 消费者 |
|---|---|---|
| `.tbc` | `TSFGR05B` v3 类型化寄存器字节码、常量、精确 `refRegMask`、异常表、PGO Guard/宏与 `vcol_*` 列算子、`TSFGDBG1` 调试映射 | Zig 解释器与离线 PGO 重写器 |
| `.tmeta` | ABI、完整 `@component` 字段反射（偏移/尺寸/默认值/`schemaHash`）、查询读写冲突图与热更发布契约 | Zig Runtime、ECS 迁移器与工具链 |
| 原生对象 / 补丁库 | 三档 AOT（`dev-hotreload` / `release-patchable` 64B `PatchRedirectTable` / `release-lto`）机器码、双 ISA 入口与栈图 | Zig 宿主与代码加载器 |
| `.tpkg` / `.tprof` | 内容寻址预编译包（支持 `"executionTier": "aot" \| "vm"` 与 Caller-Tier 泛型单态化）及 `TSFGTPRF` v1 情景采样档案 | `tsfgc` 混合构建与 `optimize-tbc` |
| `.tpak` | `Ed25519.verifyStrict` 离线签名的 `W^X` 生产热更归档（Manifest + `TSFGR05B` 字节码 + `.tmeta` + 开放平台可选原生段） | `runtime/hot-reload/tpak-loader.zig` |

发布运行时只包含纯 Zig Runtime、三平面分栈解释器、统一零拷贝跨层底座、字节码验证器、GC、批次热重载与 `.tpak` 挂载器、函数注册表、ECS/宿主委托调度器、外部 Vulkan 1.3 桥接与 ABI 桥（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`，零 `tsfg_core_ir`/LLVM/MLIR/Go/静态 Vulkan/外部密码库依赖）。开发者工具链收敛为原生 Zig 0.17.1 主控 CLI（`bin/tsfgc(.exe)`）、常驻增量 Go TypeScript 7.0.2 前端（`bin/tsfg-frontend(.exe)`，`--serve-native` / `--lsp`）、进程内 C-ABI 编译中后端动态库 `libtsfg_core_ir`（`include/tsfg_core_ir.h`，消费 `TSFGHIR2` 二进制 HIR 并内存直出 `.tbc`/`.tmeta`/三档 AOT `.obj` 与原生入口桩/SPIR-V）与 `lld-link`/`ld.lld` 链接器，发行版 Binary SDK 零 Node.js、零产品 `.mjs`；取舍与边界见 [ADR-0023](adr/0023-zig-master-cli-and-native-compiler-convergence.md)、[ADR-0024](adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md) 与 [ADR-0025](adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)。

## 语言模型

### TypeScript 前端

以官方 TypeScript parser 及前端源码的 fork 为基础，默认沿用固定 TypeScript 7.0.2 基线的词法、语法、类型检查与语言行为；只对本架构及 [R01 语言契约](r01-language-contract.md)列出的必要差异客制化，不全量自建替代前端。支持矩阵表示实际 lowering/执行覆盖，不是逐项重新设计 TS 规则的许可。

普通 TS 声明、类型和已有 API 优先，其余必要的编译期意图才采用少量 Compile-time Marker，注释主要用于文档。以下 `@value/@component/@abi/@system` 表达架构意图，具体位置与参数随真实消费者确定，不据此预建通用机制或函数位置扩展。

R02a 已选择官方 7.0.2 原生 Go 前端源码作为首个 intake，所需 Go 工具纳入锁定闭包；这不使工程 TypeScript 依赖成为产品前端，也不将 Go 放入游戏发布运行时。具体 base 身份、来源审计和源码重建要求见 [R02a 规范](r02a-source-intake.md)；接口出口与实际构建仍须验收，不假定旧 Compiler API 或未来公开 API 可直接使用。

语言基线升级须复核差异，它不等于工程工具依赖或实际源码 intake 的身份。前端按 R02a 接入官方 scanner、parser、AST、类型检查、控制流收窄、模块解析、诊断和 Language Service 代码，具体 commit、配置与接口路线须验证其符合语言基线；tsfg 再实施必要差异检查并生成 tsfg HIR，不产生 JavaScript。source → 官方前端 → HIR → Core IR → AOT lowering 是跨阶段方向：R01 负责规范与语料，R02a/R02b 负责源码与前端，R03 用 MLIR 基础设施承载自有 Core IR 语义，R07 负责向后端 dialect/LLVM 及机器码降低。

R02b 的 `FrontendSnapshot` 采用独立拥有、不可变的产品数据，仅投影当前消费者需要的源码结构、符号、类型和诊断事实；下游不依赖上游会话存活，也不暴露上游内部对象。它不是完整 TypeScript AST 副本或 HIR；取舍见 [ADR-0014](adr/0014-owned-frontend-snapshot.md)，阶段决定见 [R02b 规范](r02b-frontend.md)。

输入规则固定为：

- 只接收 `.ts`、`.d.ts` 和预编译 tsfg 包。
- 第三方包必须提供符合 tsfg 子集的 TypeScript 源码或 tsfg 编译产物。
- `.d.ts` 只描述编译期类型和原生接口，不代表 JS 实现。
- `interface`、条件类型、映射类型和泛型只参与编译期分析，不产生运行时对象。

### 类型与语义

| 类别 | tsfg 语义 |
|---|---|
| `i8…i64`、`u8…u64`、`isize`、`usize` | 定宽整数；算术按位宽回绕，除零和非法移位触发 trap |
| `f16`、`f32`、`f64` | IEEE 浮点；`number` 固定等价于 `f64` |
| `bool` | ABI 中固定为 `u8`，仅接受 `0` 和 `1` |
| `T[]` / `Array<T>` | 连续、同构、带长度与容量的密集向量；普通下标读取返回 T，缺失/越界在原生访问前语义 trap，不采用 JS 稀疏数组语义（[Q12 决定](adr/0021-checked-native-array-index-read.md)；详见 [R01 契约](r01-language-contract.md)） |
| `ReadSpan<T>` / `Span<T>` | 借用视图；活跃期间所借容器结构保持稳定，返回和捕获受逃逸检查约束 |
| `string` | 不可变受管文本，沿用 TS 码元语义，内部 canonical WTF-8 保值；StringView 另为严格 UTF-8 字节借用 |
| `@value class` | 固定布局值类型 |
| `@component class` | 固定布局 ECS 组件 |
| 普通 `class` | 由 tsfg GC 管理的密封引用类型，字段固定、支持规定的单继承与覆写；源码赋值兼容性沿用 TS，不从运行时对象身份推导统一名义赋值限制 |
| 联合类型 | 编译期联合或显式带标签联合；不生成隐式动态值 |
| 泛型 | 全程序特化；原生 ABI 不暴露未特化泛型 |

严格空值检查始终开启。字段集合在类型定义结束后固定。异常只存在于受管逻辑层，不穿越 Zig ABI，也不进入计算内核。异步函数不进入计算内核。

值类型与组件保留明确身份及固定布局语义，普通 class 的结构化类型检查不使 GC 对象变成值类型。联合的标签/布局要求不自动要求所有源码联合手写判别字段。

2026-09-30 R03 Q10 已确认：普通 String 保留既定 TS UTF-16 码元值域及操作，内部 canonical WTF-8 不改变孤立代理码元或进行 Unicode 文本归一化；StringView 使用严格 UTF-8 和字节长度，不能严格输出时显式失败，有损转换由调用方明确选取。源编码、字符串逻辑语义及视图借用分开验证；编码一致不保证 GC 保活、地址稳定或任意 String 自动零复制跨界。取舍见 [ADR-0019](adr/0019-lossless-strings-strict-utf8-views.md)。

R03 Q11 已确认活跃 Span Borrow 保持所借容器长度/容量及缓冲区稳定，任何别名不得结构变更、释放或转移；借用按真实最后使用点结束。串行已有元素写入仍可对视图可见，ReadSpan 不表示全局冻结；跨调用与别名安全须静态证明，不新增动态兜底，不由此要求全部普通索引边界静态可证。取舍见 [ADR-0020](adr/0020-stable-container-during-span-borrow.md)。

## 内存模型与 Zig ABI

tsfg 将内存分为两个平面：

1. **值平面**：值类型、组件、Span 和原生容器。数据位于 Zig 分配器、ECS chunk 或显式 arena 中，无 GC、无装箱。
2. **引用平面**：普通类、闭包环境和字符串。运行时采用增量分代追踪 GC；年轻代移动，老年代不移动。AOT 使用 LLVM statepoint/stack map，解释器使用寄存器根表。

Zig 与 tsfg 之间只暴露 ABI 安全类型：定宽标量、`extern struct`、显式标签联合、Span、StringView、资源句柄和固定签名函数指针。引用对象通过 `Handle<T> { index: u32, generation: u32 }` 传递；Zig 不持有受管裸指针。

根的活动状态、跨 safepoint 地址保障及动态补丁元数据的注册／回收，按 [GC、根与补丁生命周期联合验收](execution-boundary-acceptance.md#gc-lifetime)随对应能力验证。

### ABI 单一事实源

tsfg 源码中的 `@abi` 声明生成规范化 `.tsfgabi`；既有 Zig API 由 Zig comptime 导出同一格式。绑定生成器分别生成 tsfg 声明和 Zig `extern` 类型，并在两端生成：

- `size`、`align`、字段 offset 断言；
- 调用约定、整数符号、枚举底层类型断言；
- ABI 哈希与目标三元组校验。

原生边界采用目标平台 C ABI。非热更函数生成直接调用；热更函数经过稳定函数槽，多一次间接分支。这里的“零损耗”严格指 AOT 边界无序列化、无布局转换、无复制；解释器调用原生函数仍包含 VM 到 Native 的必要切换。

DataLayout 的布局规则与目标调用约定分别定义；参数／返回值分类、间接传递语义及 Zig/C 双向调用按 [目标平台 ABI 联合验收](execution-boundary-acceptance.md#target-abi)验证。

## 统一 IR 与后端

### tsfg HIR

HIR 保留 TypeScript 源位置、泛型、空值收窄、闭包、异常和高层容器语义，负责产出清晰诊断。

### tsfg Core IR

Core IR 是类型化 SSA 表示，完成泛型特化、闭包显式化、值/引用分类、逃逸分析、借用检查、效果分析和异常边转换。字节码与原生后端都从 Core IR 降低，禁止两套语义实现。

2026-09-30 用户确认 R03 中端采用 C++，用 MLIR 基础设施承载自有 Core IR，HIR 保留独立高层职责；R02a 的 MLIR/LLVM 源码准入须在 R03 实际使用前完成。框架承载方式不改变 R03 与 R07 的语义阶段，现有 LLVM 工具归档也不证明源码已接入；取舍见 [ADR-0015](adr/0015-mlir-backed-core-ir.md)。

全程序特化以明确 Compilation Closure 为范围，覆盖初始化及宿主导出/回调、热更和内核入口。泛型包保留可继续特化的类型化定义，执行 Core IR 只含具体实例；强制借用/效果安全边界无法证明时明确拒绝相关操作，分析未实现不能冒充证明失败。语言异常沿用 TS 的 catch/finally；语义 trap 和 Execution Abort 终止请求时不运行用户 finally，Runtime 负责自身必要资源清理。

借用/效果分析对可分析 tsfg 实现推导真实摘要；不可分析原生调用由正式绑定提供版本化且绑定具体实现身份的 Host Semantic Contract，以实现审查及真实测试建立可信输入。ABI 签名、源码注释或宿主能力授权不单独构成语义证明；缺失/不匹配时按适用静态边界拒绝，普通受管调用保留保守分析及能力约束。

R03 必须完整交付其语义归一化职责；分步接入语言能力只决定实施顺序，不缩减阶段范围。各切片直接建设正式 HIR/Core IR 和分析流水线，执行验收接入正式产品后端，不另建临时解释器代替尚未就绪的消费者；缺少相应证据时保持未完成，完整关闭口径见 Roadmap R03。

### MLIR/LLVM 路径

R07 将已完成语义归一化的 Core IR 降低为适合后端的 tsfg/官方 dialect，并继续向 LLVM 和机器码降低。Core IR 采用 MLIR 承载不表示已经完成该后端阶段。tsfg 的领域操作保留：

- `tsfg.handle`、`tsfg.safepoint`：受管引用与 GC；
- `tsfg.call_hot`：热更函数调用；
- `tsfg.borrow`：Span 与借用范围；
- `tsfg.query`、`tsfg.chunk`、`tsfg.parallel_for`：数据导向查询和并行执行。

普通计算降低到 MLIR 官方 `func`、`arith`、`math`、`cf`、`scf`、`memref`、`affine`、`vector`、`gpu` 和 `LLVM` dialect。数据布局由 MLIR DataLayout 与 LLVM target DataLayout 驱动。CPU 路径输出 LLVM IR 和位置无关对象；编译服务通过 LLD 生成平台补丁库。显式 GPU kernel 经 GPU dialect 输出对应设备后端。Zig Runtime 通过平台加载器装入补丁库，不链接 LLVM。

生成 Zig 源码不作为主后端。Zig 只承载 Runtime、调度器、绑定和平台集成，避免把 Zig 前端加入热更编译链。

## 字节码、三平面解释器与首版混合执行

tsfg Bytecode（`TSFGR05B` v3）是稳定、类型化、寄存器式指令集，包含函数签名、精确 `refRegMask`、控制流边界、异常表、PGO Guard/宏与 `vcol_*` 列向量算子（`174..195`）及升序 `TSFGDBG1` 源映射。验证器在加载前检查类型、跳转、调用签名、3 色 DFS 燃料无环性、资源上限和 ABI 哈希，并拒绝任何磁盘上的内部预解码超级指令（`200..212`）。

Zig 解释器（[ADR-0025](adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)、[ADR-0029](adr/0029-zig-0-17-1-runtime-baseline.md)、[ADR-0030](adr/0030-hybrid-aot-semantic-hash-and-unboxed-bridge.md)）采用：

- **三平面 SoA 寄存器文件与 `VecStore` 逃逸回收（`runtime/vm/reg-file.zig`、`runtime/gc/major-mark.zig`）**：维护 `vals` + `tags` + 16B 对齐 `vregs[]`（承载 `Vec2f..Mat4f` 第三向量平面，逃逸槽位由 Major-GC `beginGcMark`/`sweepUnmarkedPinned` 回收），结合 `may_hold_ref` 512 位静态位图实现纯标量帧 O(1) GC 根扫描跳过与移动 GC 零 UAF；
- **冷热解耦、daScript `SimNode` 风格宏融合与零 JIT `Tile-SIMD 2.0`**：热分发循环（Linux `x86_64_v2` ELF `DISPATCH_TABLE*.run` `182` 项 / `25,734 B <= 32,768 B`、`0` `callq`、`54` 双间接尾跳）配合 `dispatch-macro.zig`（3D 变换链融合、`<= 18` 指令被调扁平化、`field_get` CSE）与参数化 `64-Row` L1d `tile-simd-match.zig` + `dispatch-tile-simd.zig`（纯解释 `0` `PROT_EXEC` 即可在 `HPC-9` 数据并行子集对齐 `tsfg-aot-v2` 与 `clang++ -O2`）；
- **默认零 `PROT_EXEC` 与严格 opt-in Tier-0.5 `W^X` Stencil 3.0**：默认 `enable_stencil = false`（满足 iOS/主机/小游戏/Wasm 零 JIT 约束）；桌面 x64/ARM64 显式传入 `--stencil` / `TSFG_VM_STENCIL=1` 时启用两阶段 `W^X`（`RW -> RX`，零 `RWX`）模块化发射器（`stencil-x64*.zig` 9 子模块 + `stencil-arm64*.zig` 2 子模块，支持硬件 `call rel32`/`ret` RAS 快帧、8-Span 提升、内联 Nursery 与热度门控延迟编译）；
- **零默认开销 `.tprof`（`TSFGTPRF` v1）采样与离线字节码 PGO（`tsfgc optimize-tbc`）**：在零运行期 JIT（100% `W^X`）前提下，执行带 `guard_fn_id`/`guard_shape` 的单态小函数内联（失配即时回退 `unfused_stream` 并带 8 次抗抖动熔断）、映射至 64 条预置严格非 FMA `W^X` 宏指令（`176..183`）与局部寄存器紧缩；
- **`DynamicChunk` 双 ISA 零 FMA 列向量算子（`runtime/vm/dispatch-simd.zig`）**：`ecs_chunk_len`（`184`）与 11 条 `vcol_*` 算子（`185..195`）直接在 16 B 对齐 `field_buffers` 上通过 `isa_dispatch.activeIsa()` 分派 `x86-64-v2`（4 路）与 `avx2`（8 路），严守非 FMA 两步舍入、Canonical Quiet NaN、首行除零 Trap 顺序与 `N + 1` Semantic Fuel；
- **引擎级统一零拷贝跨层底座与 `fnSemanticHash` 无装箱桥（`runtime/cross-tier/`）**：为静态 AOT、动态补丁库与 `.tbc` 模块分配全局不重叠 `cell_base` 与每模块隔离/跨层共享的 `ModuleGlobalBlock`，依托共享 `GenGc` + `ValueArena` 提供零拷贝 `aotToVmThunk` / `vmToAotThunk` 及 `--hybrid-aot` 无装箱直调桥 `callAotUnboxedFromVm`（`25.127 ns`/call、`0` 装箱）；配合 `tsfg.package` 1.1.0 `"executionTier": "aot" | "vm"`、Caller-Tier 泛型单态化与 `@interpreted` 装饰器支持混合打包。

`eval_bytecode` 接受已经验证的模块、`FunctionId`、类型化参数帧和能力表。它不接受源码，不解析 TypeScript，不访问未授权宿主函数。指令数、内存、递归深度和宿主能力均由调用方限定。

## 批次热更新、三档 AOT 与签名 `.tpak` 生产热更

每个热更函数拥有稳定 `FunctionId` 和 `FunctionCell`：

```text
FunctionCell = {
  entry,
  tier: bytecode | native,
  code_version,
  signature_hash,
  effect_hash
}
```

开发期与生产期采用分层切换协议（[ADR-0024](adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)）：

1. **开发期目录树防抖与 `BatchReloadTx` 帧末静止点提交**：`tooling/tsfgc/watch/workspace-watcher.zig` 递归监听工作区目录树并以默认 `80 ms` 滑动静默窗口聚合批量写盘，沿 `reverse-import-graph.zig` 扩展受波及调用方，通过单次 `patch_batch_stage` / `patch_batch_native` RPC 仅校验一次 `.tbc`（共享引用计数 `OwnedBcModule`）或仅打开一次补丁库（共享 `NativePatchHandle`）。全量契约与 `.tmeta` 组件迁移预检通过后暂存 `pending_batch`（任一冲突 All-or-Nothing 丢弃，线上零改动），由宿主在帧末静止点调用 `tsfg_engine_commit_pending_hot_reload` 原子翻页，并由 epoch 回收器在旧租约归零后释放退役补丁库。
2. **`.tmeta` 1.6.0 驱动的 `DynamicEcsWorld` 双层 `SoA+AoS` 原地扩列**：`bc-encode-tbc.cpp` 与 `pkg-tmeta-policy.zig` 输出完整 `@component` 字段反射；`runtime/ecs/schema-migrate.zig` 在静止点以 OOM 安全两阶段交换同步迁移 16 B 对齐 SoA `field_buffers` 与 64 行紧凑 AoS `data`（存在活跃借用即返回 `ActiveChunkBorrow`），保持 `EntityHandle` 100% 存活且 `countSoaPackedMismatches == 0`。
3. **三档 AOT 配置与零锁 `PatchRedirectTable`**：`dev-hotreload` 保留全函数 `tsfg_rt_call_hot`；商业默认档 `release-patchable` 消除纯标量阴影帧、启用 post-`SROA` LLVM 模块内联器内联内部辅助函数，仅在 `@system` 与模块导出边界生成 64 B 对齐扁平 `PatchRedirectTable`（单次指针加载，稳态相对 `release-lto` 损耗 `<= 1.5%`）；`release-lto` 执行全量 `InternalLinkage` 内联与 DCE，零重定向表。
4. **签名 `.tpak` 冷态挂载、双槽熔断回滚与纯软件确定性数学**：`tsfgc keygen/pack-patch/verify-patch` 离线生成并签发 `"TPAK"` 归档（`tsfg.patch-package` `1.0.0`，`--platform ios|console` 硬禁原生段）；`runtime/hot-reload/tpak-loader.zig` 仅在引擎静止且 ECS 实体为 0 的冷态按“头与 `W^X` → `Ed25519.verifyStrict` → `base_build_hash`/单调 `patch_epoch` → SHA-256 → `verifyAndPredecode` → 槽位绑定”顺序 fail-closed 挂载，经编译期静态 `W^X` 跳板接入 `aotToVmThunk` 并维护 `active_tpak` / `last_known_good_tpak` 双槽回滚；`runtime/core/numeric-ops.zig` 的 13 个纯软件确定性超越函数保障跨端 10,000+ 帧 `0 ULP` 锁步一致。

入口所需的函数身份、闭包环境、执行上下文与版本可见性，以及四种 VM/Native 调用方向，按 [跨 Tier 调用联合验收](execution-boundary-acceptance.md#tier-calls)验证；闭包保存引擎级 `FunctionId`（`cell_base + local_idx`），不保存代码地址；静态状态保存于每模块独立 `ModuleGlobalBlock`。可替换函数的 Published Call Contract 保持固定保守上界（[ADR-0018](adr/0018-fixed-published-call-contracts.md)）。

## 高性能游戏计算框架与宿主资源委托

计算框架直接使用 TypeScript 语法、类型系统和编译器效果分析。P4（`ECP 2026-0020` / `ADR-0031`，详见 [`plans/archive/2026-12-p4-productivity-gpu-ecosystem/`](plans/archive/2026-12-p4-productivity-gpu-ecosystem/progress.md)）在保持 `TSFGR05B 3.1.0` 零新操作码（`0..195`）前提下引入 `Accumulate<C>` 确定性 4 元组归并（10 标量 + `Vec2f/3f/4f` 展开）、SIMD CoW `SpatialGrid2D/3D` + `StaticBVH`、Form B `yield* race`/`all`、`.tmeta 1.6.0` `dodLayouts`/`gpuKernels`/`accumulateQueries`、以及 GPU Compute v3（SPIR-V 1.5 / MSL 3.0 / WGSL 1.0 Mega-Buffer / HLSL SM 6.6 离线转译，7 函数 `TsfgComputeBackendDesc` 与 `GpuMirrorTable`，零内置 RHI 与图形 DLL 导入；验证边界：Vulkan/Lavapipe 实时执行、`spirv-val`/`dxc` 校验、MSL/WGSL 离线源码发射、4 份单头适配器 `clang-cl /W4 /WX /Zs` 语法核验，无原生 D3D12/Metal/WebGPU/Godot 硬件运行记录）。

```ts
@component
export class Position {
  x: f32 = 0;
  y: f32 = 0;
}

@component
export class Velocity {
  x: f32 = 0;
  y: f32 = 0;
}

@system
export function integrate(
  q: Query<[Write<Position>, Read<Velocity>]>,
  dt: f32,
): void {
  for (const [p, v] of q) {
    p.x += v.x * dt;
    p.y += v.y * dt;
  }
}
```

其执行模型如下：

- `@component` 生成固定布局、完整字段反射、序列化和 Zig ABI 元数据。
- 世界存储采用 archetype chunk（`CHUNK_CAP = 64`）；每种组件在 chunk 中维护 16 B 对齐 SoA `field_buffers` 与紧凑 AoS 双层列。
- `Read<T>` 与 `Write<T>` 形成静态访问集合；编译器据此生成冲突图和调度描述。
- 系统按 chunk 自动拆分；默认由内置 `WorkStealingJobSystem` 并行执行，亦可通过 `TsfgAllocatorDesc` 与 `TsfgJobDispatcherDesc`（`tsfg_engine_set_job_dispatcher`，上限 256 槽）无缝委托给宿主引擎线程池与分配器，每槽通过 RAII `WorkerTlsGuard` 绑定独立 `ValueArena` 并按 `CommandKey(system_idx, chunk_id, row_idx, local_seq)` 确定性重放。
- GPU 计算支持独立 Vulkan 1.3 设备与外部借用模式（`TsfgExternalVulkanDesc`、`tsfg_engine_bind_external_vulkan`、`tsfg_gpu_import_external_buffer`）：借用模式下显式追踪所有权位、绝不改写 `VK_ICD_FILENAMES`、绝不销毁宿主句柄，并支持零拷贝宿主 `VkBuffer` 与宿主 `VkCommandBuffer` 录制。
- Query 直接产生借用视图，不创建对象、不复制组件、不执行虚调用；内核禁止受管分配、GC 引用、异常、`await`、锁和逃逸借用。
- Core IR 将查询循环降级为 `tsfg.parallel_for`（AOT 双 ISA 向量化）或 `vcol_*` 双 ISA 列向量字节码（VM 端）；调试构建启用越界、生命周期、并发读写和句柄代数检查，发布构建移除已经静态证明的检查。

因此，用户只编写组件、查询和普通函数；不存在 `NativeArray`、Job struct、手工 `Schedule/Complete` 和独立 Burst 标记。解释执行保持相同 API；原生后端将满足内核约束的代码编译为无 GC、无装箱的机器码。

## 开源基础设施复用规则

tsfg 不嵌入其他语言运行时，也不把外部编译器当作黑盒子调用。经 R02a 批准的来源保留在与产品仓同级的 upstream fork 中，由 Integration Manifest 锁定完整 commit OID，tsfg 专用修改直接提交到 fork 特性分支；逐文件记录来源、base OID、许可证、本地修改和对应测试。产品构建可以消费这些锁定源码，但产品仓不保存 fork 副本。

| 来源 | 候选复用范围 | 明确排除 |
|---|---|---|
| TypeScript | scanner、parser、AST、类型检查、控制流收窄、模块解析、Language Service、source map；分析/诊断必需的共享 printer 和包级构建依赖 | 产品入口可达的 JS emitter、JS 运行时假设、`allowJs` 路径 |
| scriptc | TS 到类型化 IR 的降低结构、静态子集诊断、IR 序列化与差分测试方法 | QuickJS 动态岛、Node API、JS 兼容层、仅 `f64` 的数值模型、其运行时内存模型 |
| Mojo | ownership/borrow 分析、值类型 passability、泛型特化、SIMD 抽象、MLIR dialect 组织、CPU/GPU lowering 与诊断实现 | Mojo 语法前端、Python 兼容层、MAX 及其运行时 |
| MLIR | ODS、类型与操作接口、PassManager、PatternRewriter、Dialect Conversion、DataLayout、官方 dialect 与 LLVM IR 转换 | MLIR 字节码运行时 |
| LLVM | 优化器、目标代码生成、对象文件、调试信息、ORC/JITLink、statepoint、stack map | 将 LLVM 装入发布运行时 |
| Hermes / QuickJS | 字节码验证、GC 根图、解释器测试与模糊测试方法 | ECMAScript 语义、对象模型、JSI、JS 标准库 |
| WAMR / Porffor | 预解码、tier 切换、代码缓存、AOT 差分测试实现 | Wasm 作为 tsfg 语义层、JS 前端与 JS 运行时 |

本表是候选参考范围，不是全部引入清单。只为当前实际编译消费的批准来源建立同级 fork；仅参考算法/测试方法的来源记录 attribution，不建立虚假源码依赖。任何来源是否可迁入仍需在实际 intake 时审查，不能从本表推定许可证允许或源码可用。

R02a 已确认：fork 新建 tsfg 特性分支后直接修改必要源码，不强制只加 wrapper，也不另立脱离 Git 历史的补丁队列。TypeScript 内部包级耦合不自动等于产品支持 JS；必要共享代码可以参与编译器构建，但必须以消费/产物检查和负例证明产品入口不能启用 JS 输入、输出或运行时回退，不能只依赖调用者选择 noEmit。无法证明隔离时作最小拆分；规则详见 [R02a 规范](r02a-source-intake.md)。

所有迁入代码保留各自许可证和 NOTICE；按文件记录和检查来源。许可证不清晰的文件不进入 tsfg。新增实现必须有可维护源码、真实构建输入和消费者，不以生成物、合成 fixture 或不可审计黑盒替代。

## 工具与模块边界

| 模块 | 职责 |
|---|---|
| `tsfgc` (`tooling/tsfgc/`) | 原生 Zig 0.17.1 统一主控 CLI：通过 `TSFGIPC1` 驱动 `tsfg-frontend`，同进程经 `include/tsfg_core_ir.h` 调用 `libtsfg_core_ir`，内嵌 `runtime/` 字节码校验与三平面 VM 执行、三档 AOT 直驱 `lld-link`/`ld.lld`、混合层级 `.tpkg` 构建、目录树防抖 `BatchReloadTx` 监听、离线字节码 PGO `optimize-tbc`、Ed25519 `.tpak` 签发 `keygen`/`pack-patch`/`verify-patch`、原生时间旅行 `dap` / `replay-diff` / `lsp` / `bindgen`（C/C++/Zig/Rust）/`bench`/`trace`/`audit` |
| `tsfg-frontend` (`typescript/tsc/`) | 官方 Go TypeScript 7.0.2 增量前端（`ParseCache`、`OverlayFS`、多核确定性 `checkerPool`、`@interpreted` 与热循环跨层诊断、`--serve-native` 发射 `TSFGHIR2`、`--lsp` 标准 JSON-RPC 2.0 含引用/重命名/调用层级/语义 Token/DOD 提示与 QuickFix） |
| `libtsfg_core_ir` (`compiler/core-ir/`) | C++20/MLIR/LLVM 统一中后端 C-ABI 库（`include/tsfg_core_ir.h`）：解码 `TSFGHIR2` / `tsfg.hir.v1`，复用 `TsfgCoreIrContext`，内存直出 `.tbc` v3（分池寄存器 + `vcol_*`，`0..195` 冻结）、`.tmeta` 1.6.0（含 `@component`、`dodLayouts`、`gpuKernels`、`accumulateQueries`）、三档 AOT `.obj`（含 `PatchRedirectTable` 与伴生 `.tbc` 桩）与 SPIR-V 1.5 / MSL 3.0 / WGSL 1.0 / HLSL SM 6.6 |
| `tsfg-vm` (`runtime/`) | 纯 Zig 独立三平面字节码解释器（含 `.tprof` 采样、64 宏与 `vcol_*` SIMD）与加载前验证器（零编译器依赖、零运行期 JIT） |
| `tsfg-runtime` (`runtime/`) | 纯 Zig 游戏宿主运行时：分代移动 GC、引擎级 `runtime/cross-tier/` 零拷贝底座、`BatchReloadTx` 与 Ed25519 `.tpak` 冷态加载器、ECS v4（`Accumulate<C>`、SIMD CoW 空间索引、双层 `SoA+AoS` 原地迁移与宿主作业委托）、7 函数 GPU HAL 委托与内置 Vulkan 1.3/Lavapipe 自检后端、`TsfgProfilerHooks` 与 `include/tsfg_runtime.h` C-ABI（零编译器/静态 Vulkan/内置 RHI/外部密码库依赖） |
| `tsfg-abi` | `.tsfgabi` 1.4.0、Zig/TypeScript/C/C++/Rust 绑定和布局断言 |

## 必须保持的工程不变量

- 同一 Core IR 函数在解释器（未融合/融合/PGO/`vcol_*`）、三档 AOT（`x86-64-v2`/`avx2`）及 `.tpak` 字节码热修下通过差分测试得到逐位一致结果（零隐式 FMA、Canonical Quiet NaN、纯软件确定性超越数学）。
- ABI 布局由目标 DataLayout 计算，不由手写常量推断。
- 热更函数只通过 `FunctionCell` 或 64 B 对齐 `PatchRedirectTable` 发布入口；代码地址不进入持久数据。
- 计算内核的读写集合与 `@component` 字段布局完整进入 `.tmeta` 1.6.0，调度器与 ECS 迁移器不猜测访问与布局关系。
- 所有字节码与 `.tpak` 归档在执行前完成 `Ed25519.verifyStrict`/SHA-256/`verifyAndPredecode` 静态验证；默认解释档位（`enable_stencil = false`）严禁申请任何 `PROT_EXEC` 动态机器码页，桌面端显式 `--stencil` / `TSFG_VM_STENCIL=1` 档位严格执行两阶段 `W^X`（`RW -> RX`，全程零 `RWX`）。
- 任何 JS 语义回退均为编译错误，不加载备用 JS 引擎。
- 发布运行时不依赖 TypeScript、Mojo、MLIR、LLVM、scriptc、静态 Vulkan Loader、外部密码库或 JS VM。

## 结论

tsfg 是复用官方 TypeScript 前端、对必要游戏计算语义进行客制化的静态工具链，不是嵌入 JS/TS 运行时，也不是从零重写 parser。TypeScript 负责源码与编辑器体验，tsfg Core IR 统一解释器和原生语义，MLIR/LLVM 负责优化与机器码，Zig 负责宿主、运行时和任务系统。固定布局值平面解决 Zig 互操作，受管引用平面隔离 GC，FunctionCell 解决函数热更新，编译器内建 Query/Job 语义解决高性能游戏计算。

## 参考基础设施

- [TypeScript Compiler API](https://github.com/microsoft/TypeScript/wiki/Using-the-Compiler-API)
- [scriptc：编译流程](https://scriptc.dev/how-it-works)；[限制](https://scriptc.dev/limitations)；[FFI](https://scriptc.dev/ffi)
- [Mojo 开源仓库与许可证](https://github.com/modular/modular)
- [MLIR Dialect Conversion](https://mlir.llvm.org/docs/DialectConversion/)；[Data Layout](https://mlir.llvm.org/docs/DataLayout/)；[LLVM IR Target](https://mlir.llvm.org/docs/TargetLLVMIR/)
- [LLVM](https://llvm.org/docs/)；[LLD](https://lld.llvm.org/)；[GC Statepoints](https://llvm.org/docs/Statepoints.html)
- [Zig 语言文档](https://ziglang.org/documentation/master/)
