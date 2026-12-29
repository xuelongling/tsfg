<!-- SPDX-License-Identifier: MIT -->

# tsfg 完整方案交付 Roadmap

日期：2026-09-07
状态：Windows 优先的方案已重构；功能、平台与发布结果按证据分别验收。
变更依据：[ECP-0001](proposals/0001-windows-first-development.md)。
自主开发范围与例外：[ECP-0002](proposals/0002-bounded-autonomous-development.md)。
架构来源：[tsfg-architecture.md](tsfg-architecture.md)。

## 1. 第一目标与完成状态

第一目标是在 Windows 本机完成 tsfg 功能开发。当前宿主可作为开发与功能验证环境，报告真实 OS/build、CPU、工具和输入；Windows Server 上的成功不等同于 Windows 11 最低版本认证。Linux、最低 OS VM、跨平台矩阵和首次 Stable 不再是进入功能开发的前置。

三个状态必须分别记录，不能互相推定：

- **Development Ready**：R00 的 Windows 本机工程验收完成，允许继续语言和运行时开发。
- **Windows Functional Complete**：本路线 Windows 范围内语言、双后端、GC、ABI、热更、CPU 游戏计算、选定单 GPU 后端与本地工具全部通过真实项目验收。
- **Certified Release**：承诺平台、版本兼容与发布治理的 R13 验收完成。

完整方案仍包括最终平台与发布能力。现有代码、独立仓库、锁文件、CI 和取证结果保留；没有通过的项目记录待验收或延期，不能通过改写文档变成成功。

## 2. 开发与验收原则

1. 按可运行能力切片推进，每张票有真实输入、正式入口、可观察结果、负例和复跑命令。保留最终架构，初始子集必须明确列出尚未实现项。
2. 依赖具体接口和测试能力，不能把整个 R01、R04、R06、R08 或 R13 的完成作为所有下游的启动门槛。
3. 同一语义在 HIR/Core IR 归一化，VM/AOT 共同消费；不加入 JS fallback 或临时第二套 IR/语言语义。
4. 同仓且未承诺兼容的开发格式允许版本递增后原子更新 producer/consumer；旧缓存和不匹配制品明确拒绝。已发布受支持版本继续执行原兼容与迁移承诺。
5. GC 根、句柄、字节码验证、ABI、并发与代码回收的正确性必须与其功能同批交付；性能优化可以独立，不降低已支持功能的安全要求。
6. 工具按当前能力需要提供。CLI、诊断和查看入口从首条执行链开始；公共包生态与托管服务后置。
7. 本地开发模式允许未提交改动并标记不可发布；固定工具、输入追溯和明确失败继续保留。正式 package/repro/release 的干净身份要求不因开发便利而改变。
8. 测试分层：本机快速相关测试；集成点 Windows clean/debug/release；性能与随机压力按能力；跨平台和 VM 认证归 R13。远端现存 required checks 在显式实施迁移前仍须遵守，不以文档跳过保护。
9. 所有新增任务数据、软件、缓存、日志、下载、工具临时目录和 worktree 置于 E 盘。默认写 C 盘的工具必须先定向配置；本机开发不要求安装 Windows VM。
10. “Source”要求始终是可维护源码、明确来源与许可证、可复跑构建和真实消费者；未实际引入的 upstream 不创建占位 fork。不存在的 Reflection/制品不能用 fixture 或空摘要冒充。

## 3. 分层验收规则

| 类别 | 当前必需证据 | 后置边界 |
|---|---|---|
| 工程 | Windows 真实 build/test/run，锁文件、输入、OS 和退出状态 | 最低 OS、双 VM、Linux 和第三方复现是认证 |
| 语言 | 当前支持矩阵、正反例、稳定诊断和 oracle | 未支持项诊断拒绝，完整语言在 W3 收口 |
| 格式 | 真实 producer/consumer、版本、哈希、损坏拒绝 | 未发布开发格式不承担虚构旧版本兼容窗口 |
| Reflection RF-01 | 功能引入后，同一源码/目标/选项/工具与 schema 在两个独立输出目录重生成，规范 Reflection Digest 相同；相关输入改变后能检出变化 | R00 尚无 Reflection，记不适用；不同目标仅比较声明为目标无关的投影，空 Contract Set 不作替代 |
| 内存与执行 | verifier、生命周期、异常、GC 根、资源限额、并发负例 | 正确性不得留到 R13；长稳规模认证可后置 |
| 性能 | 性能票明确 workload、硬件、构建配置、测量方法、阈值与正确性 oracle | 无性能主张的普通票不强制性能基线 |
| 发布 | 适用平台、独立复现、签名、provenance、Owner、长期证据和回滚 | 仅阻断 Certified Release，不阻断 Development Ready |

## 4. 大任务清单

“主要产出”保留各领域最终责任，不表示全部是该领域启动前置；阶段与后置项按各节验收、依赖和 W0–W7 表执行。W3 收口通用语言/runtime 支持矩阵；ECS/Query/Jobs 与 GPU 的领域语义分别随 W4/W5 收口，W6 必须覆盖整个产品矩阵。

### R00：工程章程与 Windows 本机开发基础

**目标**：在当前 Windows 本机建立可修改、构建、测试和运行的工程基础，达到 Development Ready。

**澄清规范**：[`r00-engineering-charter.md`](./r00-engineering-charter.md)。该规范记录已批准目标；仓库、源码、CI、缓存与制品在通过阶段验收前均不得视为已存在。

**主要产出**：

- 目标平台 / 三元组 / 构建类型 / 支持矩阵与版本策略。
- 跨仓版本规则、兼容窗口、变更提案模板、所有权和发布流程。
- 工具链锁定文件、依赖来源清单、Hermetic build 入口和制品命名规则。
- 独立 Manifest Repository：以完整 commit OID 锁定 `tsfg`、`.agents` 与以后经批准的同级 upstream fork；仓内 contracts/compiler/runtime/tooling 的版本事实由 Product Version、Contract Registry 与 Contract Set 记录。
- 基础 CI：格式、静态检查、许可证检查、单仓测试、多仓组合测试入口。

**阶段验收**：按精确 manifest 在本机全新目录物化工作区；Windows debug/release 的 C/C++ 与 Zig smoke 通过 build/test/package/runtime smoke；开发模式允许未提交改动并标记不可发布；工具与源码来源、错误诊断、E 盘路径和复跑方法可核验。详细条件见工程章程；不要求最低 OS VM、Linux、独立第三 comparator 或 Stable。

**依赖**：无。完成 R00 本机验收后进入 W1。

### R01：规范化语言语义与一致性测试语料

**目标**：把架构描述提升为可执行、可判定的语言契约。

**澄清规范**：[`r01-language-contract.md`](./r01-language-contract.md)。设计问答及文档已收口，可进入 spec；当前契约明确区分沿用基线、必要差异、首批覆盖与后续消费者责任。收口不表示 R01 已实现，待实现能力不计为已支持。

**复用原则**：默认沿用固定 TypeScript 基线及官方前端 fork，不全量自建 parser 或重写 TS 语言规范。R01 通过引用上游规则/测试补齐覆盖，只为 source → 前端 → HIR/Core IR → MLIR 链路中的架构必需差异规定额外语义及 oracle；普通 TS 行为不再逐条提交设计问答。实际接入和实现仍归后续对应里程碑。

**主要产出**：

- 引用固定 TypeScript 基线的词法、语法、名称解析、类型、空值、类、闭包、异常和模块规则，补充泛型特化、数值、值类型等必要差异；不重写整套 TS 规范。
- 分开记录语义来源、实际实现覆盖和架构禁止项的支持/拒绝矩阵。
- trap、溢出、浮点、求值顺序、资源限制和确定性语义。
- fast-math、并行归约与 GPU 的独立数值/确定性契约，包括 NaN、容差、迭代顺序和允许的非确定性；不得借用严格 Execution Equivalence 的结论。
- 内核子语言规范：禁止项、借用、效果、并行与 GPU 限制。
- 关联稳定 Rule ID 的适用正例、负例和 Semantic Oracle 组成的 Conformance Corpus；实际违反条件关联 Diagnostic Code 或 Trap Code，成功规则不虚构错误码。

**阶段验收**：按语言能力切片建立支持/待实现/禁止矩阵。每条本轮支持的 MUST/MUST NOT 都有稳定规则身份、Semantic Oracle 和适用的正反例/边界预期；无非法形式时记录适用性，不虚构负例或错误码。实际诊断和 trap 关联稳定机器码，后端不得自行决定语义；未实现功能显式诊断。Windows Functional Complete 前补齐完整语言范围，不能以初始子集宣布 R01 全部完成。

**依赖**：R00 Development Ready；后续能力的规范先于该能力的前端和执行实现，不等待全部语言规范完成。

### R02a：上游源码治理与可复现集成

**目标**：把外部源码从“参考链接”变成可重放、可审计、可升级的工程输入。

**澄清规范**：[`r02a-source-intake.md`](r02a-source-intake.md)。Q1–Q9 与最终共享理解已确认，grill 已收口，涵盖官方原生源码、fork 特性分支直接修改、逐文件消费审计、JS 禁止路径隔离、生成重演、双路径重建、升级与漏洞响应；不表示实际 intake 已完成。新增 Go 闭包与准入边界见 [ECP-0003](proposals/0003-native-typescript-source-intake.md)。

**主要产出**：

- TypeScript、MLIR/LLVM 及其他实际批准来源的同级 fork、固定 commit、逐文件 intake ledger、SPDX/NOTICE 与本地修改记录。
- fork 特性分支与完整 OID manifest、SBOM、允许/禁止消费清单和漏洞响应流程；不以产品仓内 vendor 副本、snapshot/import 脚本或脱离 Git 历史的 patch queue 作为事实源。
- “构建消费的 fork 源码”与“仅借鉴算法/测试方法”的明确分类；不为只借鉴的方法建立虚假仓库 seam。
- 上游升级分支流程，以及语义、诊断、性能、许可证差异报告模板。

**阶段验收**：按实际消费来源分别锁定源码、重建、审查许可证和记录本地修改。TypeScript intake 完成即可供前端使用；MLIR/LLVM 所需源码在实际消费者使用前准入，R03 Core IR 使用的基础设施部分提前完成，不等到 AOT 才准入。未使用候选不要求 fork；SBOM 发布、全面上游升级运营移至 R13。

**依赖**：R00 Development Ready；与对应 R01 能力规范并行。

### R02b：TypeScript 前端产品化

**澄清规范**：[`r02b-frontend.md`](r02b-frontend.md)。Q1–Q6 及最终共享理解已确认，首批 grill 已收口，涵盖独立拥有的 FrontendSnapshot、明确输入与官方解析、首批 cold compile、快照内标识、失败返回及最小声明环境；可进入 to-spec，不表示实现或整个 R02b 完成。

**目标**：形成只服务 tsfg 的 scanner、parser、AST、类型分析、模块解析和 Language Service 基础，不携带 JS 输出路径。

**主要产出**：

- tsfg Program 输入管线、模块图、诊断合并与增量前端 interface。
- tsfg 额外标量、装饰器、值类型、Span、Handle、Query 等声明和解析/类型接入。
- 对 `.js`、动态对象语义、`any`、运行时泛型等禁止项的结构化诊断。
- 隐藏 TypeScript Program、AST、Checker 和缓存细节的 `FrontendSnapshot` interface；下游不暴露上游类型。

**阶段验收**：本轮语言子集的前端正反例通过；真实 .ts 输入形成独立 FrontendSnapshot，禁止 JS 输入和 emitter/runtime 回退；源码位置正确。增量实现加入时必须与 cold compile 一致；所有语言特性在 W3 补齐，Language Service 在 R12 收口。

**依赖**：对应 R01 子集和 R02a TypeScript intake；不依赖全部上游来源、R04 全格式或完整 Language Service。

### R03：HIR、Core IR 与语义归一化

**目标**：建立字节码和 AOT 唯一共享的语义中枢。

**关键决策与当前状态**：完整交付要求及 Q3–Q13 已固化至 [ADR-0015](adr/0015-mlir-backed-core-ir.md)–[ADR-0022](adr/0022-dynamic-dense-container-boundaries.md)，采用 C++/MLIR 基础设施、明确 Compilation Closure 和泛型包定义、强制静态安全证明、语言异常与请求终止分流、宿主语义契约和固定发布调用上界，以及无损字符串/严格 UTF-8 视图和活跃借用结构稳定规则。当前统一 HIR/Core IR 管线已落地，历史垂直切片清理与模块化重构进度统一追踪于 [docs/plans/](plans/README.md)。

**范围与完成口径**：R03 的设计、spec 和任务总集必须覆盖本节全部职责，不以当前前端仅支持的 i32/bool 子集缩减交付范围。纵向切片只决定实施与联调顺序；每个切片都是正式实现的组成部分，不建设临时 IR、替代执行器或占位分析来凑验收。前序或后续领域的能力缺口列为对应任务的真实依赖，不能把本领域尚未完成的职责移出范围或记为完成。此口径于 2026-09-29 经用户明确纠正。

**实施前复用评估**：拆分对应语言切片时，按 [迁移候选评估](#71-typescriptcompiler-迁移候选评估)审查 V1 回归语料和 V3 局部 CFG/call 转换的适用性。优先减少边界用例和转换算法的重复设计，保持官方前端、HIR/Core IR 与现行语言契约；不等待全部候选完成实验。

**主要产出**：

- 保留源位置、高层类型、收窄、泛型、闭包和异常的 HIR。
- 类型化 SSA Core IR；显式 CFG、值/引用分类、闭包环境、异常边和调用效果。
- 泛型全程序特化、逃逸/借用检查、效果推导和内核合法性分析。
- IR verifier、规范化打印格式、版本化序列化和 pass 管理规则。
- 前端→HIR→Core IR 的 golden、负例、round-trip 与变形测试。

**切片验收**：该切片的语义在进入后端前完成归一化；非法 IR 被拒绝；后端不访问 TypeScript AST。新增 op 带 verifier、正反例和通过正式产品执行链路运行的测试，以独立 Semantic Oracle 判定；golden、round-trip、mock 或临时解释器不能替代执行证据。所需正式执行消费者尚未就绪时，结构验证可以完成，但对应执行验收保持未完成。增量能力加入时检查全量等价。

**完整关闭条件**：全部主要产出及架构分配给 R03 的语义归一化责任均有正式源码与适用验收证据，包括泛型特化、闭包、值/引用分类、逃逸/借用、效果、异常和内核合法性。通用语言职责随 W3 齐备，计算领域职责随 W4/W5 齐备；在这些职责全部完成前，R03 不能因首条执行链通过而关闭。VM/AOT 及领域消费者按既定适用关系提供联合验证，不以两个后端一致代替独立 oracle。

**依赖**：每条实现切片依赖对应 R01 规则、R02b 前端能力及 R04 所需 Core IR 约定；C++/MLIR Core IR 的使用依赖 R02a 对应源码准入。泛型包和完整类型事实需 R02b 的正式投影/适配及 R04/R12 包消费者配合。执行验收依赖对应 R05/R06 正式执行能力，双后端验证联动 R07/R08，计算领域分析与 R10/R11 的实际消费者联调。依赖指具体能力而非整个领域全部关闭，避免循环门槛；热更协议、GPU 格式和其他语言 lowering 不阻断无关切片启动，也不免除 R03 最终适用职责。

### R04：跨仓制品格式、元数据与 ABI 单一事实源

**目标**：按真实 producer/consumer 的需要增量定义制品、元数据和 Windows ABI，保持单一事实源。

**主要产出**：

- `.tbc`、`.tmeta`、`.tsfgabi`、Core IR exchange form 的规范、版本、校验和前后兼容规则。
- FunctionId、TypeId、资源句柄、签名/效果/schema hash 的规范化算法。
- 原生补丁包、模块重载事务和 compiler-service 请求/响应的版本化协议。
- DataLayout 驱动的 size、align、offset；目标 C ABI 的参数／返回分类、调用约定、整数扩展和枚举底层类型模型。
- tsfg 声明与 Zig `extern` 类型/绑定生成器；两端静态断言与运行时握手。
- 独立 contract test kit、二进制 fixtures、fuzzer seed corpus 与旧版本 fixtures。

**阶段验收**：当前格式由真实 writer/reader 通过 fixtures、round-trip、损坏和版本不匹配负例；Windows ABI 与 Zig/C 探针逐字段一致，禁止手写重复布局。Reflection 实现后执行 RF-01；未产生的格式标记待实现。历史兼容仅覆盖已明确支持的版本，多目标探针归 R13。

**联合验收**：调用／根／补丁契约按[执行边界验收](execution-boundary-acceptance.md)的阶段归属定义；ABI 除布局外还验证参数／返回规则与 Zig/C 双向调用。

**依赖**：对应 R01 语义与实际消费者需求；基础格式供 W1，Windows ABI 供 W2，热更协议供 W4，GPU 元数据供 W5，逐项落地。

### R05：类型化字节码、验证器与 Zig 解释器

**目标**：完成稳定、受限、可调试的解释执行路径。

**主要产出**：

- Core IR→寄存器字节码 lowering、常量池、函数签名、异常表、根图和源映射。
- 加载前验证器：类型、CFG、调用、异常区域、资源限额、ABI hash 和能力检查。
- Zig 预解码解释器、紧凑帧、标量专用指令、按有效期管理的字段/调用缓存与保持语义事件的少量 superinstruction。
- 唯一公开执行 interface：verified module + FunctionId + 类型化参数帧 + capability table。
- 指令级、函数级、模块级测试，恶意输入 fuzz 和资源配额测试。

**阶段验收**：未经验证模块不能执行；当前子集的实际源码通过正式入口执行并满足 oracle；损坏字节码、越界和资源限额失败可重放。引用/异常一旦支持，其根图、回收与传播测试同时通过。预解码后的进一步缓存和 superinstruction 作为性能任务，不阻挡基础执行正确性。按[交付顺序](interpreter-execution-design.md#delivery)先测执行数据布局，再选择有限融合；尾调用/寄存器缓存为条件性实验，保持 Fuel、trap、根与调试事件。

**联合验收**：当前 VM 能力同时满足[跨 Tier 调用](execution-boundary-acceptance.md#tier-calls)与[根生命周期](execution-boundary-acceptance.md#gc-lifetime)的适用项，覆盖临时根、控制流传参和异常清理。

**依赖**：对应 Core IR、字节码格式及 R06 当前需要的内存/宿主接口；不等待完整 GC/AOT/模块管理阶段关闭。

### R06：Zig Runtime、GC、句柄与宿主能力

**目标**：完成解释器和 AOT 共同依赖的内存与宿主运行时。

**主要产出**：

- 值平面的 allocator/arena/Span/StringView，以及引用平面的对象模型。
- 增量分代追踪 GC：移动年轻代、不移动老年代、写屏障、解释器根表、AOT stack map/statepoint 接入。
- `Handle<T>` 代数校验、资源表、能力表、受管异常与 ABI 异常隔离。
- 模块加载/卸载、静态状态块、生命周期、并发与故障模型。
- 泄漏、悬垂句柄、移动对象、并发 safepoint、OOM 和长帧暂停测试。

**阶段验收**：每个启用的值/引用/句柄/异常能力具备生命周期、OOM、非法访问和根保活测试；Zig 不持有受管裸指针，异常不越过 ABI。移动 GC 加入时必须验证移动后的根与句柄。AOT 根支持与 R07 联合验收，不作为 R07 启动前置；最终补齐架构规定的 GC 和 runtime 能力。

**联合验收**：按[GC、根与补丁生命周期](execution-boundary-acceptance.md#gc-lifetime)验证地址稳定／重定位、根保留量，以及代码和元数据的共同寿命。

**依赖**：对应 R01 语义与 R04 当前接口；R06 基础接口先供 R05/R07，再联调 AOT GC，消除整阶段循环依赖。

### R07：tsfg MLIR Dialect、优化流水线与 AOT 后端

**目标**：在 Windows 上从同一 Core IR 生成并加载原生制品，保持编译器与 runtime 分离。

**实施前复用评估**：拆分首个对象输出及相关 lowering 票时，按 [迁移候选评估](#71-typescriptcompiler-迁移候选评估)比较 V2 对象输出接线与 V3 局部转换的提取成本、直接使用官方 API 的成本和验证结果。只将有收益且符合现有接口的部分纳入实现，不因候选引入整套第三方前端或 runtime。

**主要产出**：

- `tsfg` dialect 的类型、操作、verifier 和 canonicalization。
- Core IR→tsfg/官方 dialect→LLVM IR lowering；DataLayout、PIC、对象、重定位和调试信息。
- GC statepoint/stack map、热更调用槽、借用和查询操作的 lowering。
- LLD 补丁库链接、目标平台加载所需的对象/导出约定。
- 优化 pass 契约、严格浮点模式、可审计的 pass pipeline 与 miscompile 回归语料。

**阶段验收**：Windows 当前能力切片能生成、链接、加载并调用原生代码，布局符合 R04，lowering/verifier 和 VM/AOT 差分通过。使用引用的 AOT 功能与 R06 一同证明 GC 根正确；runtime 无编译器依赖。其他 OS/CPU 在 R13 扩展；GPU 由 R11 完成。

**联合验收**：与 R06 验证[真实 AOT GC 链路](execution-boundary-acceptance.md#gc-lifetime)，并落实[调用桥接](execution-boundary-acceptance.md#tier-calls)及[目标 ABI](execution-boundary-acceptance.md#target-abi)的当前适用项。

**依赖**：对应 Core IR、Windows ABI、R02a MLIR/LLVM intake、R06 基础接口；不等待 R06 的 AOT 压力验收。

### R08：双后端执行等价与差分验证平台

**目标**：把“解释器与 AOT 共用语义”变成持续、系统性的证据。

**实施前复用评估**：拆分对应 VM/AOT 能力的验证票时，按 [迁移候选评估](#71-typescriptcompiler-迁移候选评估)检查 V1 已适配用例和失败样例，复用其场景并补齐 tsfg Semantic Oracle；不另建第三方 runner，不将上游通过结果当作 tsfg 执行等价证明。

**主要产出**：

- Core IR 级程序生成器、reducer、record/replay 和跨后端 runner。
- 整数、浮点严格模式、trap、控制流、异常、内存和 ABI 的结果比较器。
- 优化级别、目标平台、调试/发布、GC 压力和随机调度测试矩阵。
- fast-math、并行归约、GPU 的单独等价关系和容差/非确定性契约。
- 每个失败样例自动最小化并沉淀为永久回归测试。

**阶段验收**：从首个 AOT 功能起，本轮支持范围的 conformance 在同目标 VM/AOT debug/release 一致；所有差异必须归类或修复。新增双后端 op 必须附差分用例。生成预算、reducer、随机压力逐步加入；跨平台全矩阵在 R13，GPU/并行采用各自关系。

**联合验收**：将[三组执行边界场景](execution-boundary-acceptance.md)纳入当前能力的 oracle／差分覆盖；新增解释器优化按[语义事件](interpreter-execution-design.md#fusion)验证首次失败、此前副作用和预算，按[测量规则](interpreter-execution-design.md#measurement)比较同配置结果。复用适用结果，不重复要求已通过且输入未变的检查。

**依赖**：对应 R05/R07 可运行能力；测试框架和 oracle 随实现进入，W2 初始通过后可启动热更及 CPU 计算，不等待全语言/全目标认证。

### R09：FunctionCell 热更新与编译服务

**目标**：完整实现函数级“旧 native → bytecode → 新 native”切换和安全回收。

**主要产出**：

- 稳定 FunctionId/FunctionCell、闭包间接调用、原子发布与版本可见性协议。
- 签名、效果、闭包捕获布局和静态状态 schema 的兼容检查与拒绝诊断。
- 增量编译、对象链接、补丁打包、平台加载和失败回滚。
- 活动帧跟踪、epoch 回收、旧补丁库卸载和进程退出清理。
- schema 变化时显式模块重载/迁移事务；函数级补丁不得暗中执行数据迁移。
- 并发调用、递归、异常、补丁失败、服务崩溃、重复更新和高频更新测试。

**阶段验收**：Windows 真实代码完成旧 native→bytecode→新 native；旧帧完成后才回收，签名/捕获/状态不匹配明确拒绝；并发、失败、超时、乱序、服务崩溃保留上一可用版本。模块迁移单独实现并有回滚测试，完成前只能拒绝；最终功能验收包含迁移能力，runtime 无编译器依赖。

**联合验收**：三阶段切换满足[跨 Tier 调用](execution-boundary-acceptance.md#tier-calls)和[GC／补丁生命周期](execution-boundary-acceptance.md#gc-lifetime)，包含取得旧入口后延迟执行、并发扫描和发布失败。

**依赖**：FunctionId/补丁格式、当前执行接口、Windows 加载器、对应差分测试；不依赖全部 R08 平台矩阵或完整生态服务。

### R10：ECS 存储、Query、效果图与 CPU Jobs

**目标**：让数据导向计算成为语言和编译器的一等能力，并完成 CPU 高性能执行路径。

**主要产出**：

- `@component` 固定布局、反射、序列化和 `.tmeta` 生成。
- archetype/chunk/连续列存储，结构变更、实体/组件生命周期和句柄规则。
- `Read<T>`/`Write<T>`/Query 借用 interface、静态读写集合和冲突图。
- `tsfg.query`、`tsfg.chunk`、`tsfg.parallel_for` lowering，循环融合、别名/边界分析和向量化。
- Zig work-stealing JobSystem、确定性/非确定性模式、取消、错误与调试检查。
- 解释执行与 AOT 使用同一用户模型和 `.tmeta`，无手工 Job/Burst 旁路；合法 Query/Chunk 内核可采用预编译批量 handler 与经验证的 SIMD 多版本实现。

**阶段验收**：先验证组件布局、存储和串行 Query，再验证完整访问集合和适用的冲突图。并行 Jobs、批量解释内核与 AOT 向量化按各自依赖推进，分别验证取消/异常、竞争负例及对应的代表性 workload 和性能基线。每层通过真实源码调用，保持同一用户模型；最终 Windows 验收包含完整 CPU Jobs 能力。

**联合验收**：批量解释执行满足[批处理与 SIMD 条件](interpreter-execution-design.md#batch)，覆盖别名/依赖、短路、首次失败与此前写入、尾部/对齐和 ISA 分派；语义证明不成立时保持既定标量顺序。

**依赖**：存储可在基础布局/生命周期就绪后开展；串行 Query 依赖当前语言与执行接口；并行依赖效果分析和借用检查；批量 VM 依赖对应内核语义与合法性证明，AOT 向量化另依赖对应后端能力，二者不互设整阶段前置，也不等待所有 R08 场景。

### R11：显式 GPU Kernel 与设备后端

**目标**：在同一 tsfg 内核模型上完成选定 GPU 平台的编译、加载、执行与验证。

**主要产出**：

- GPU 可用类型、地址空间、资源、同步、错误和确定性规范。
- Core IR 内核合法性、host/device seam、GPU dialect lowering 与选定设备后端。
- buffer/资源生命周期、上传下载、pipeline/cache、调度和诊断。
- GPU kernel 与热更的版本规则、在途 kernel/fence 处理和旧设备代码回收。
- CPU reference、设备结果比较、shader/kernel 验证和多设备 CI。
- 不支持能力的静态拒绝与运行时 feature negotiation。

**阶段验收**：在选定的一个 Windows 实际设备后端运行真实 kernel，与 CPU reference 按明确数值关系比较；复制显式，非法引用/异常/借用拒绝；device loss、OOM、缓存损坏、在途热更和回收有测试。该单后端属于 Windows 完整功能范围，缺少设备或后端选择时保持未完成；多设备认证后置 R13。

**依赖**：对应 Core IR/元数据、AOT kernel lowering、CPU Query/Jobs、GPU 数值规范和可用真实设备；仅启动 R11 前确定设备范围，不阻挡 CPU 功能。

### R12：开发者工具、包系统、LSP 与调试体验

**目标**：完成真实项目所需的编译、编辑、诊断、调试、包消费和可观测性闭环。

**主要产出**：

- `tsfgc` CLI/build interface、项目清单、模块解析、增量缓存和预编译包格式。
- `tsfg-lsp`：TypeScript Language Service 与 tsfg 语义、内核、ABI、热更诊断合并。
- `.tbc`/`.tmeta`/Core IR 查看器，源映射，解释器/AOT 统一断点、栈帧和变量模型。
- 热更状态、函数版本、GC、Jobs 和设备执行的 tracing/profiling interface。
- Zig 绑定生成和宿主集成样例；兼容升级、包发布与离线构建流程。

**阶段验收**：CLI/诊断/IR 查看与每条执行链同步可用；增量与 clean build 一致。Windows 非平凡项目通过正式工具完成编辑、编译、运行、调试、热更和本地打包；本地预编译包可脱离原始源码消费并拒绝不兼容。公共包分发、服务托管和生态推广后置。

**依赖**：按工具实际消费的能力分别推进：CLI/诊断从 W1，调试随 VM/AOT，热更观察随 R09，GPU 工具随 R11；基础工具不依赖 R02b–R11 全部关闭。

### R13：系统加固、平台认证与完整发布

**目标**：将所有模块收口为可支持、可升级、可复现的完整产品。

**主要产出**：

- 全平台/架构/配置测试矩阵，长稳、并发、OOM、fuzz、安全、性能和确定性基线。
- 制品签名、SBOM、NOTICE、漏洞响应、崩溃符号、遥测边界和发布/回滚手册。
- 跨版本 `.tbc`/`.tmeta`/`.tsfgabi`/包/热更兼容矩阵和迁移工具。
- 发布 runtime 依赖封闭性审计、可复现构建证明和第三方许可证总审计。
- 完整文档：语言、宿主、ABI、性能、调试、部署、升级与故障排查。
- 分层 CI：PR 快速确定性测试，merge 全平台组合，nightly fuzz/stress/performance/GPU，release 全支持矩阵与长稳认证。

**阶段验收**：Windows Functional Complete 后完成明确承诺的发布目标认证、许可证总审计、长期证据、升级与回滚、签名和发布。保留原最低 Windows/Linux、双 VM 与独立复现的要求，在执行认证时按提案重新核对基线；未通过不得宣称 Certified Release。已支持功能的内存/并发安全与负例持续在 R01–R12 验收。

**依赖**：Windows Functional Complete 及发布范围、设备、凭据等真实前置；不反向阻挡 Windows 功能开发。

## 5. 能力里程碑与依赖

R 编号继续表示责任领域；W 编号表示推进和集成顺序。各 W 完成后持续扩展正式实现，不能以阶段样例替代最终功能。

| 里程碑 | 能力与参与领域 | 前置 | 退出条件 |
|---|---|---|---|
| W0 本机基础 | R00 | 无 | R00 本机验收全部通过，Development Ready |
| W1 首条执行链 | R01 子集、R02a TypeScript/MLIR 基础设施、R02b、R03、R04 基础格式、R05、R06 基础、R12 CLI | W0 | .ts→Core IR→verified bytecode→Zig 真实执行，含分支、调用、诊断与负例 |
| W2 Windows 双后端 | R02a MLIR/LLVM、R04 ABI、R06/R07 联调、R08 | W1 | 同子集 AOT 可加载，VM/AOT 比较通过，Zig ABI 探针通过；尽早验证 statepoint/移动根和热更加载风险 |
| W3 完整语言与 runtime | R01–R08 通用 Windows 语言范围，R12 调试 | W2 | 通用语言支持矩阵无遗留待实现项；泛型、值/引用、闭包、异常、模块、GC 在两后端完整测试；计算领域扩展另在 W4/W5 收口 |
| W4 热更与 CPU 计算 | R09、R10、对应 R03/R04/R08、R12 | W2 中所需能力；完整验收须 W3 | 原生/解释/原生切换与回收、显式迁移、ECS/Query/Jobs/向量化及其正确性和性能证据 |
| W5 单 GPU 与工具收口 | R11、R12 | W4 对应 CPU/元数据能力 | 选定 Windows 设备真实 kernel、错误恢复、调试与本地包消费；设备缺失保持未完成 |
| W6 Windows 功能完成 | R01–R12 功能与适用 Source 约束 | W3、W4、W5 | 非平凡项目从编辑到运行、调试、热更、CPU/GPU 计算、本地打包；无绕行，Windows Functional Complete |
| W7 平台与发布 | R13 | W6 | 完成承诺平台及发布认证，Certified Release |

早期高风险验证可与功能切片并行，但单独记录探索结果，不声称尚未实现的能力已完成。R06 AOT 根与 R07 GC lowering 联合验收，R08 随首个 AOT 切片接入。串行 ECS 可以早于热更完成；基础 CLI 不等待 GPU。

### 5.1 P4 生产力、跨端 GPU Compute v3、ECS v4 与 IDE 生态（`ECP 2026-0020` / `ADR-0031`）

在 W0–W6 核心语义与 `TSFGR05B 3.1.0` 字节码冻结（零新操作码 `0..195`）前提下，P4（归档于 [`plans/archive/2026-12-p4-productivity-gpu-ecosystem/`](plans/archive/2026-12-p4-productivity-gpu-ecosystem/progress.md)）交付了 `D1`–`D6` 六项能力：

- **D1 调试与取证**：`tsfgc dap` 时间旅行（复用分页 CoW `SnapshotRing`、`stepBack`/`reverseContinue`/`hotReloadAndReplay`/`.treplay`）、`tsfgc replay-diff` 二分失同步定位、`TsfgProfilerHooks`（真实 `on_zone_begin`→`on_zone_end` 跨度与 `ns` 对齐 Perfetto JSON）。
- **D2 语言人因与零 GC 容器**：向量/定点链式方法与 swizzle、上下文 `f32`/`fx32` 字面量、零闭包 `using`（含 `ScratchMarkGuard`/`ProfilerZoneGuard`/`ByteWriter`）、`SmallVec`/`FixedMap`/`FixedSet`/`BitSet` 与 `arena.format`。
- **D3 跨版本存档与多语言宿主**：`VersionedCodec<T>`（`TSFGVC01`）、全值域 `tsfgc bindgen`（C/C++/Zig/Rust）、Godot 4 `MultiMesh` 与 UE5 `Mass` 批量列桥接（`include/extras/`）。
- **D4 GPU Compute v3**：单一 `@gpu_kernel` 离线转译 SPIR-V 1.5 / MSL 3.0 / WGSL 1.0 / HLSL SM 6.6（Bindless + 自动 `NonUniform`/`NonUniformResourceIndex` + 只读 HLSL `StructuredBuffer` + WGSL Mega-Buffer 别名解析 + `IndirectDispatchArgs`）、7 函数 `TsfgComputeBackendDesc` 与 `GpuMirrorTable`、4 份单头适配器。验证口径：SPIR-V 1.5 经 `spirv-val --target-env vulkan1.2`，HLSL SM 6.6 经 `dxc -T cs_6_6`，`VulkanBackendVtable` 与 `GpuMirrorTable` 经 Mesa Lavapipe 实时运行；MSL 3.0/WGSL 1.0 为离线源码发射，4 份适配器仅做 `clang-cl /W4 /WX /Zs` 语法检查，无原生 D3D12/Metal/WebGPU/Godot 硬件执行记录。
- **D5 并行 ECS v4 与值协程组合子**：`Accumulate<C>`（10 种数值标量 + `Vec2f/3f/4f` 展开、单调 `local_seq` 与 `DynamicEcsWorld` 归并）、SIMD CoW `SpatialGrid2D/3D` 与 `StaticBVH`、Form B `yield* race`/`all`。
- **D6 团队级 IDE**：`tsfg-frontend --lsp` 跨文件引用/安全重命名/调用层级/语义 Token/DOD 布局提示与重排 QuickFix；`.tmeta 1.6.0` 规范排序 `dodLayouts`；`vscode-tsfg` 只读 Wave 拓扑 Webview。

## 6. 系统级验证门

原 G 编号保留，含义调整为下表。G1 对每个真实格式增量执行，不要求先实现所有未来格式；G2/G3 随能力重复，最终覆盖完整支持矩阵。

| 门 | Windows 开发阶段 | 完整关闭条件 |
|---|---|---|
| G1 契约 | 当前格式读写、版本拒绝、必要 Windows ABI 探针、适用 RF-01 | W6 使用的全部实际格式和元数据已覆盖 |
| G2 语义 | 当前子集源码到验证后字节码执行 | W3 通用语言 corpus 通过；W4/W5 加入领域语义，W6 全部收口 |
| G3 双后端 | 同目标 VM/AOT 当前能力差分 | W3 通用 Windows 语义通过；W4/W5 按各自等价关系补领域验证，W6 收口；多目标认证归 W7 |
| G4 热更 | Windows native→bytecode→native 与旧帧回收 | W4 并发、失败、重载/迁移与回滚通过 |
| G5 游戏计算 | 先 CPU 串行/并行，再单 GPU | W5 正确性、资源故障和声明的性能门槛通过 |
| G6 产品 | W6 非平凡项目端到端 | 分别记录 Windows Functional Complete 与 W7 Certified Release，不互相代替 |

每次验收记录源码/工具/目标/选项、命令、实际结果和失败重放方法；随机测试记录种子，生成物记录相应摘要，性能测试记录基线。诊断测试不强制生成制品，普通功能票不要求无关性能或发布证据。

## 7. 任务与实施流程

- 已批准范围直接实施；只为当前切片未决且影响正确性的问题补充设计。grill、spec、ticket 用来解决具体不确定性，不要求每张普通票重复完整访谈。
- 按 ECP-0002 连续完成范围内的实现、测试、修复和证据闭环；仅在具体权限、产品取舍或工程边界缺口处请求决策。符合全部委托条件的同仓开发契约不逐次等待人类批准；测试失败和已批准选择不自动产生人工门。操作系统权限、工具审批与任务授权分别核验。
- 每张实现票列出：Repository、Status、Blocked by（具体票号）、用户能力、输入与输出、适用规则、负例、验收命令、证据位置和明确非目标。
- 只有当前切片的规范及接口未决才阻断该切片；远期功能可以保留待设计。规划票使用 needs-triage，不作为已批准实现票。
- 同仓开发格式可以原子更新；实际跨仓或受支持版本才要求兼容扩展、迁移与旧路径移除。保留正式接口测试，不依赖未合入 worktree 的隐式路径。
- 本机测试通过不代表 CI/protection 已改变。执行门禁调整有单独实施票；远端写入、权限与发布按具体授权处理。
- 完成记录区分：本次实现已验收、待实施、延期认证、不适用。未完成不得勾选；原票迁移用 wontfix 加 successor 链接保留历史。
- 新功能仍用正式模块和可维护源码。原 smoke 仅为工程探针，不充当语言、Runtime 或 Reflection 实现。

### 7.1 TypeScriptCompiler 迁移候选评估

2026-09-14 用户批准将选择性复用评估纳入后续规划。此项补充实施选择，不改变现有架构、R/W 依赖或阶段验收；不成为当前 R02a TypeScript intake 的前置。官方 Go TypeScript 前端、共同 Core IR、Zig Runtime 与单一公开控制面保持不变。

参考项目为 [ASDAlexander77/TypeScriptCompiler](https://github.com/ASDAlexander77/TypeScriptCompiler/tree/29b33118d0a6ba79b2c9df7b7942a19a14861fa6)，静态考察固定提交 `29b33118d0a6ba79b2c9df7b7942a19a14861fa6`。在其他检出中缺少原本地研究记录时，依据本节候选和固定上游源码重新核查适用部分，不以资料缺失阻断无关实现。尚无提取后的构建、兼容性、性能或完整来源链验证结论。

| 候选与归属 | 启动条件和实验范围 | 止损与后续处理 |
| --- | --- | --- |
| V1：回归语料，R03 对应语言切片 / R08 | 当前切片语义已确定；选少量函数、闭包、泛型或 finally 场景，按支持范围拆分，以现行语言契约重写预期和断言，接入已有测试入口。20–30 个仅是可选批次预算，不是阶段门槛。 | 需要未实现语义的用例留待相应切片，不扩大当前语言承诺。已有等价覆盖或改编成本高于自有用例时不迁入；原始 `done.` 标记不替代 oracle。 |
| V2：对象输出接线，R07 | 当前目标所需 LLVM/MLIR SDK 和来源条件具备后，对比 `obj.cpp` 调用顺序的局部提取与官方 API 直接实现；验证最小 MLIR/Core IR→Windows 对象→当前 Zig ABI 探针。 | 默认实验投入上限为两个工作日；超出预算或依赖扩至整套前端/runtime 时停止提取，记录结论并继续官方 API 路线。手写 MLIR 只算探索，不算 source→AOT 验收。 |
| V3：局部 CFG/call lowering，R03/R07 | 当前切片确有相应转换需求和可验证接口；一次选择一个转换，适配 HIR/Core IR 或 tsfg/官方 dialect，以当前语义正反例验证。 | 需要携带整套第三方 dialect、类型系统或 runtime 才能工作时停止扩大移植，转为算法参考或本地实现。异常转换只随支持异常的切片评估。 |

拆分上述相关 spec/ticket 时须记录一次简短适用性决定：采用小实验、沿用已有评估、暂缓到具体能力，或不采用，并写明依据。选择实验时在该票中写明范围、预算、真实入口与退出条件；记录固定来源、适配差异、实际命令和结果后再决定迁入哪些部分。无需为每张普通票重复调研或新建通用评估系统。

实际复制或改编代码/测试前，按既有 Source Intake 规则核对文件来源、许可和实际输入；仅借鉴算法时保留 attribution，不创建无消费者的 fork。候选不自动授权升级固定工具链、替换前端/IR/runtime 或修改语言语义；若确有架构变更需要，单独提出具体取舍并在获批后更新相应架构决策。实验不适用或失败不阻断既有实现路线，也不能降低原定正确性与验收要求。

## 8. 仓库与协作

产品自研 contracts/compiler/runtime/tooling 留在一个 tsfg 仓。Manifest Repository 和 Agent Infrastructure Repository 继续独立；经批准且实际消费的 upstream 保持同级 fork、完整 OID、来源与许可证记录。名称、锁文件及既有历史不因阶段调整重建。

并行工作围绕当前里程碑的独立能力，给每个工作者明确写入范围；用 fixtures 或显式集成分支联调。同仓原子更改无需为协作而制造额外发布。未来源码接入按实际需要审批，纯参考方法不建立虚假依赖。

## 9. 认证与资源决策

本机可直接验证 Windows 功能；Linux/WSL 是辅助或后置目标，不是 Windows 开发前置。原 Windows 11 24H2、SDK 26100、Debian 12/glibc 2.36/kernel 6.1 与 x86-64-v2 记录为后置认证基线；在 W7 开始时核对支持状态，变更走 ECP，不能冒称当前宿主已证明最低版本。

GPU 选择只阻断对应 R11 工作；签名、发行、长期兼容、设备矩阵、第三方许可证不确定项只阻断各自工作。已进入源码的来源/许可证不明仍阻断合入。开发基础不要求新的云资源、镜像或发行证书。

首次 Stable 的不可变身份、Owner 与 default 提交点规则继续保留；R00 不再要求首次 Stable。版本文件和既有 tag/snapshot 不随文档重构改写，正式产品版本在 W7 按真实状态确定。

## 10. 迁移与下一步

1. 保留旧规范与验收历史，应用 ECP-0001。
2. 本地任务：R00 原 17/18 的认证发布工作迁往 R13；原 19 拆为本机验收与未来发布收口；旧 Linux/矩阵成果继续可用，不要求重做。
3. 执行新的开发流程对齐票，清点实际 CLI、缓存、路径与 CI 默认门禁。文档不自动解除现有 required checks。
4. 执行 R00 本机验收，逐项链接证据；全部通过后记录 Development Ready。
5. 从 W1 的真实源码执行切片进入 R01–R12，按能力推进至 W6，再开展 W7。
