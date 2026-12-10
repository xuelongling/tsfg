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

编译产物分为三类：

| 产物 | 内容 | 消费者 |
|---|---|---|
| `.tbc` | 类型化字节码、常量、栈图、异常表、调试映射 | Zig 解释器 |
| `.tmeta` | ABI、反射、组件、查询、读写集合、热更签名 | Zig Runtime 与工具链 |
| 原生对象 | 平台机器码、重定位、调试信息 | Zig 宿主与代码加载器 |

发布运行时只包含纯 Zig Runtime、解释器、字节码验证器、GC、函数注册表、任务调度器和 ABI 桥（`tsfg_runtime`、`tsfg-runtime`、`tsfg-vm`，零 `tsfg_core_ir`/LLVM/MLIR/Go 依赖）。开发者工具链收敛为原生 Zig 0.16 主控 CLI（`bin/tsfgc(.exe)`）、常驻增量 Go TypeScript 7.0.2 前端（`bin/tsfg-frontend(.exe)`，`--serve-native` / `--lsp`）、进程内 C-ABI 编译中后端动态库 `libtsfg_core_ir`（`include/tsfg_core_ir.h`，消费 `TSFGHIR2` 二进制 HIR 并内存直出 `.tbc`/`.tmeta`/AOT `.obj` 与原生入口桩/SPIR-V）与 `lld-link`/`ld.lld` 链接器，发行版 Binary SDK 零 Node.js、零产品 `.mjs`；取舍与边界见 [ADR-0023](adr/0023-zig-master-cli-and-native-compiler-convergence.md) 与 [ECP 2026-0012](proposals/2026-0012-zig-master-cli-and-native-frontend-convergence.md)。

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

## 字节码与解释器

tsfg Bytecode 是稳定、类型化、寄存器式指令集，包含函数签名、寄存器类型、控制流边界、异常表、GC 根图和源映射。验证器在加载前检查类型、跳转、调用签名、资源上限和 ABI 哈希。

Zig 解释器采用：

- 验证后生成内部预解码指令与紧凑寄存器帧，按实际访问测量执行数据与低频元数据分离；
- 按标量类型区分的算术、比较、加载和存储指令；
- 字段访问、密封类调用和原生调用缓存，按模块版本、执行上下文及实际有效期发布和失效；
- 少量高频序列的 superinstruction，保留原求值顺序、Semantic Fuel、首次 trap、严格浮点与根状态；
- 函数级采样计数，不在运行时执行 LLVM 编译。

按[解释器执行优化与验收](interpreter-execution-design.md)推进紧凑执行数据和有限融合；尾调用分发、寄存器缓存及原地 quickening 仅在工具链可用、语义检查和实测收益成立时采用。R10 对满足合法性与失败顺序条件的 Query/Chunk 增加批量解释执行，与 AOT 向量化按各自依赖推进；优化不作为基础执行正确性的前置。

`eval_bytecode` 接受已经验证的模块、`FunctionId`、类型化参数帧和能力表。它不接受源码，不解析 TypeScript，不访问未授权宿主函数。指令数、内存、递归深度和宿主能力均由调用方限定。

## 函数级热更新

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

切换协议固定为：

1. 编译器生成新字节码，并验证函数签名、闭包捕获布局和效果集合。
2. Runtime 原子发布字节码版本；面向原生调用方的入口保持既定调用约定，并通过适配进入解释器。
3. 旧原生栈帧继续执行；新调用进入解释器。
4. 编译服务从同一 Core IR 生成并链接新原生补丁库。
5. Runtime 装入补丁库，解析入口并原子地更新函数槽。
6. epoch 回收器在旧入口调用、活动帧及相关元数据使用均结束后，注销元数据并卸载旧补丁库。

入口所需的函数身份、闭包环境、执行上下文与版本可见性，以及四种 VM/Native 调用方向，按 [跨 Tier 调用联合验收](execution-boundary-acceptance.md#tier-calls)验证；FunctionCell 的具体槽结构由实现选择。

闭包保存 `FunctionId`，不保存代码地址。静态状态保存于独立、带 schema hash 的状态块。函数签名、捕获布局或状态 schema 变化时，函数级补丁直接拒绝；数据迁移属于模块重载，不伪装成函数热更。

可替换函数的 Published Call Contract 是固定保守调用上界，与当前实现的推导摘要分开。新实现满足上界时，效果收窄保持契约及 hash 不变；超界扩展须重分析调用方并协调更新。调用方及内核/并行安全分析采用发布上界，签名/效果的 exact-match seam 仍比较契约身份，不依赖实现暂时收窄而静默放宽安全条件；取舍见 [ADR-0018](adr/0018-fixed-published-call-contracts.md)。

## 高性能游戏计算框架

计算框架直接使用 TypeScript 语法、类型系统和编译器效果分析：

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

- `@component` 生成固定布局、反射、序列化和 Zig ABI 元数据。
- 世界存储采用 archetype chunk；每种组件在 chunk 中占一个连续列。
- `Read<T>` 与 `Write<T>` 形成静态访问集合；编译器据此生成冲突图和调度描述。
- 系统按 chunk 自动拆分；Zig JobSystem 对无冲突 chunk 并行执行。
- Query 直接产生借用视图，不创建对象、不复制组件、不执行虚调用。
- 内核禁止受管分配、GC 引用、异常、`await`、锁和逃逸借用。
- Core IR 将查询循环变为 `tsfg.parallel_for`；MLIR 完成循环融合、别名分析、边界消除、向量化和目标指令选择。
- 调试构建启用越界、生命周期、并发读写和句柄代数检查；发布构建移除已经静态证明的检查。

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
| `tsfgc` (`tooling/tsfgc/`) | 原生 Zig 0.16 统一主控 CLI：通过 `TSFGIPC1` 驱动 `tsfg-frontend`，同进程经 `include/tsfg_core_ir.h` 调用 `libtsfg_core_ir`，内嵌 `runtime/` 字节码校验与 VM 执行、直接调用 `lld-link`/`ld.lld`、原生 `dap`/`service`/`pkg`/`bench`/`trace`/`audit` |
| `tsfg-frontend` (`typescript/tsc/`) | 官方 Go TypeScript 7.0.2 增量前端（`ParseCache`、`OverlayFS`、多核确定性 `checkerPool`、`--serve-native` 发射 `TSFGHIR2`、`--lsp` 标准 JSON-RPC 2.0 语言服务） |
| `libtsfg_core_ir` (`compiler/core-ir/`) | C++20/MLIR/LLVM 统一中后端 C-ABI 库（`include/tsfg_core_ir.h`）：解码 `TSFGHIR2` / `tsfg.hir.v1`，复用 `TsfgCoreIrContext`，内存直出 `.tbc`、`.tmeta`、AOT `.obj`（含原生 LLVM 入口桩）与 SPIR-V |
| `tsfg-vm` (`runtime/`) | 纯 Zig 独立字节码解释器与加载前验证器（零编译器依赖） |
| `tsfg-runtime` (`runtime/`) | 纯 Zig 游戏宿主运行时：GC、FunctionCell、模块加载、句柄、异常、ECS/JobSystem、Vulkan Compute v2 与 `include/tsfg_runtime.h` C-ABI（零编译器依赖） |
| `tsfg-abi` | `.tsfgabi`、Zig/TypeScript 绑定和布局断言 |

## 必须保持的工程不变量

- 同一 Core IR 函数在解释器与 AOT 下通过差分测试得到相同结果。
- ABI 布局由目标 DataLayout 计算，不由手写常量推断。
- 热更函数只通过 `FunctionCell` 发布入口；代码地址不进入持久数据。
- 计算内核的读写集合完整进入 `.tmeta`，调度器不猜测访问关系。
- 所有字节码在执行前完成验证；`eval_bytecode` 不绕过验证器。
- 任何 JS 语义回退均为编译错误，不加载备用 JS 引擎。
- 发布运行时不依赖 TypeScript、Mojo、MLIR、LLVM、scriptc 或 JS VM。

## 结论

tsfg 是复用官方 TypeScript 前端、对必要游戏计算语义进行客制化的静态工具链，不是嵌入 JS/TS 运行时，也不是从零重写 parser。TypeScript 负责源码与编辑器体验，tsfg Core IR 统一解释器和原生语义，MLIR/LLVM 负责优化与机器码，Zig 负责宿主、运行时和任务系统。固定布局值平面解决 Zig 互操作，受管引用平面隔离 GC，FunctionCell 解决函数热更新，编译器内建 Query/Job 语义解决高性能游戏计算。

## 参考基础设施

- [TypeScript Compiler API](https://github.com/microsoft/TypeScript/wiki/Using-the-Compiler-API)
- [scriptc：编译流程](https://scriptc.dev/how-it-works)；[限制](https://scriptc.dev/limitations)；[FFI](https://scriptc.dev/ffi)
- [Mojo 开源仓库与许可证](https://github.com/modular/modular)
- [MLIR Dialect Conversion](https://mlir.llvm.org/docs/DialectConversion/)；[Data Layout](https://mlir.llvm.org/docs/DataLayout/)；[LLVM IR Target](https://mlir.llvm.org/docs/TargetLLVMIR/)
- [LLVM](https://llvm.org/docs/)；[LLD](https://lld.llvm.org/)；[GC Statepoints](https://llvm.org/docs/Statepoints.html)
- [Zig 语言文档](https://ziglang.org/documentation/master/)
