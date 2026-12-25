<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — `tsfg-vm` Wave V1–V4 执行单与门禁清单

- **所属专项**：[plan.md](../plan.md)
- **实时台账**：[progress.md](../progress.md)
- **目标基线**：`dev` `8ecdff3c46cf28438114a0a60bdb8ca48206b794`（红线锚点 `f864b3fdd2579b908a31e6238bfc18129a369c8e`）

## 1. Wave V1：门禁基线 + `OP_COLD_SIDECAR` + P0 对象紧凑化 + P1 调用链瘦身

### 1.1 门禁与基线设施
- [x] 建立 `docs/plans/active/2026-12-vm-surpass-luajit-interp/` 专项方案、进度与执行单，并在 `docs/plans/README.md` 登记。
- [x] 实现 8 门禁自动化校验脚本 `.swarm/verify-vm-gates.mjs`（支持 `--wt`、`--env`、`--out-dir`、`--run-tests`、`--stencil`、`--gates`）。
- [x] 完成 Windows x64 CPU-0 干净基线测量（22 基准全集 `fast = 27.442 ms`，21 基准 LuaJIT 子集 `fast = 29.982 ms` vs `luajit-interp = 18.189 ms`，`1.65x`）。
- [x] 采集全部 22 基准 VM `opt-goals` 快照（`totalUnmet = 80`，`VM_POLYMORPHIC_REG_WEB = 65`，`VM_COLD_DISPATCH_FALLBACK = 15`，`DYNAMIC_ARRAY_KIND_SWITCH = 0`）及 `tsfg_runtime.lib` 热处理器体积审计（`123` 个，`37,728 B`）。

### 1.2 前置槽位解耦（`OP_COLD_SIDECAR`）
- [x] 在 `runtime/vm/predecode-regtypes.zig` 定义 `OP_COLD_SIDECAR = 212`。
- [x] 在 `runtime/vm/predecode.zig` 将非 `isHotDedicatedOpcode` 的低频操作码在 `inst8_stream[pc].op` 统一折叠为 `212`，同时保留 `side16_base[pc].op` 原始枚举值，释放 60+ `u8` 热槽位。

### 1.3 P0：VM 接入 `CompactObj8` 与内联 Nursery
- [x] 在 `predecode.zig` 为封闭/单继承且全字段静态定型的类生成 `VmCompactClassDesc`（`alloc_bytes = @max(16, 8 + (num_scalars + num_edges) * 8)`）。
- [x] 在 `dispatch-fast.zig` / `dispatch-fast-helpers.zig` 全量将直读 `obj.type_id` / `obj.kind` 的路径切换至 `readObjTypeIdFast` 双态辅助函数。
- [x] 在 `patch-manager.zig` 会话未启用热更新（`hot_dispatch_hook == null and code_version_epoch == 1 and total_hot_patches == 0`）时门控开启 `OP_NEW_COMPACT8_FAST`。
- [x] 新增 `OP_NEW_COMPACT8_FAST`、`OP_FIELD_{GET,SET}_COMPACT_{SCALAR,REF}` 5-GPR 零栈帧叶处理器与 `LoopFrameState` 内联 Nursery 游标（`nursery_cur` / `eff_nursery_limit` + 慢路径回刷）。

### 1.4 P1：CHA 微方法内联与极简调用帧
- [x] 扩展 `compiler/core-ir/unified/bytecode/bc-peephole-inline.cpp` 支持封闭世界单态 `method_call` 内联（循环内 `stmts <= 8, nonLeafExprs <= 28, totalNodes <= 64`，循环外 `stmts <= 5, nonLeafExprs <= 16, totalNodes <= 36`），严格校验非联合接收者与具体后代继承解析，保留 `OP_ASSERT_NON_NULL` 与入口 `OP_FUEL(1)`，避免 `OP_GUARD_FN_ID` 回退污染目标寄存器静态标量类型。
- [x] 将 `CALL_FLAG_OVERLAP_OK` 编入 `call_direct`/`call_method` 的 `Inst8.imm32` bit 30；在预解码期将 `global_ic_idx` 预写入 `call_vtable` 的 `Inst8.imm32`，消除热路径 `side16_base` 访问。
- [x] 在 `VmCallFrame` 增加 `was_overlapped` 标记；`popCalleeFrame` 对非重叠帧跳过 `clearFrameRefsOnExit`。
- [x] 新增纯标量叶函数超轻量帧处理器 `OP_CALL_INTRA_SCALAR_FAST`。

## 2. Wave V2：P2 自包含超级指令 & 严格零 FMA 浮点融合 + P3 清零多态债务

- [ ] 修复 `CompactObj8` + `super_field_get_ic_arith` (`210`) / `super_field_inc_ic` (`211`) 慢路径回退陷阱（在 `superinstructions.zig` 跳过或于 `execSuperField*Leaf` 原生支持 `CompactObj8`），并将 `OP_FIELD_{GET,SET}_COMPACT_*` 改为 16 位 tag 位掩码 + 32 位 `hi32` 检查以消除 `pushq/popq`。
- [ ] 在 `inferAndBuildCompactClasses` 中补充传播 `.macro_field_ic`（`.field_add_{i32,f32}_store`）字段写入。
- [ ] 拆分高频整数/分支/变步长循环超级指令消除 `side16_base` 访问：`OP_{ADD,SUB,MUL}_I32_IMM_SS`、`OP_BR_IF_{LT,LE,EQ,NE}_I32_FAST`、`OP_FOR_INC_STRIDE_LT_I32_SS`。
- [ ] 新增 6 条严格零 FMA 浮点融合超级指令（`@setFloatMode(.strict)` + 末端单次 `storeStrictF64/F32` `+qNaN` 规范化）：`OP_FMUL_{FADD,FSUB}_{F64,F32}_SS`、`OP_FUEL_BR_IF_{LT,GT}_F64_SS`。
- [ ] 在 `bc-peephole-inline.cpp` 与 `predecode-regtypes.zig` 实施支配性 `const_undef` 消除、未打补丁 `direct_fn_unpatched` 标量返回类型传播与 SSA Web Fission，将全量 22 基准 `VM_POLYMORPHIC_REG_WEB` 清零（`65 -> 0`）。

## 3. Wave V3：P4 定型容器直访 + L1i 体积收口 + GC 压测 CLI

- [ ] 新增定型数组叶处理器：`OP_ARRAY_{GET,SET}_{I32,F64}_IC_SS`、`OP_ARRAY_GET_PACKED_REF_IC`、`OP_ARRAY_SWAP_I32_IC`。
- [ ] 将 `Op.set_has` 纳入 `isHotDedicatedOpcode`，在 `OP_MAP_GET` / `OP_SET_HAS` 内联 `CompactObj8` `id29` 惰性哈希快失配与 SwissTable 首控制组 `h2` 探测。
- [ ] 下沉低频 `macro_*` 包装器并优化热叶内联，将 `DISPATCH_TABLE` 全部 `HotHandler.run` 累计 `.text` 从基线 `37,728 B` 压降至 **`<= 32,768 B`**。
- [ ] 在 `runtime/tsfg-vm-cli.zig` 接入 `--gc-stress` 与 `--gc-stress-interval`（映射 `rt.gc.gc_stress_mode` 与 `RequestLimits.gc_stress_interval`），并修正默认 `physical_instructions` 倍乘上限（解决 `game-aabb-raycast` `fuel *| 64` 提前触发 `r05-execution-abort-budget`）。
- [ ] 排查并修复基线 `tests/hot-reload/ts-live-hot-reload-regressions-b.test.mjs:520` 的 `patch_native` DLL 链接失败（`clearTest` / `tsfg_hot_fn_3`）。

## 4. Wave V4（可选）：Tier-0.5 Copy-and-Patch Stencil（严格 `--stencil` opt-in）

> 本波次完全独立且严格受 `--stencil` 标志控制。默认 `tsfg-vm-norm` 与 `tsfg-vm-fast` 保持 100% 纯字节码解释执行，不申请任何 `PROT_EXEC` 内存页。

- [ ] 统一入口/冷出口桥为 `callconv(.x86_64_sysv)` 锁定跨平台 5-GPR 寄存器契约。
- [ ] 对中型多步模板采用 `callconv(.naked)` 内联汇编与链接期全局标签定界（`+qNaN` 使用立即数 `movabsq`，消除 `.rodata %rip` 相对寻址）。
- [ ] 为高频短标量模板实现 `disp8/disp32` 双变体与两遍线性回填（七类重定位孔位）。
- [ ] 采用“热直落区 + 冷尾桩 PC 物化 + 每页 `256 B` 跳板岛”布局突破 `±2 GiB` ASLR 跨度。
- [ ] 实施严格 `W^X`（`RW -> RX`）页生命周期，受限沙盒自动静默回退纯解释器。
- [ ] 实现三道 `code_version_epoch` OSR 回退关口（入口/慢路径拦截、返回期降级、武装 `phys_limit = 0` 循环安全点打断）及无悬垂退役页回收队列。

## 5. 验收门禁映射（`verify-vm-gates.mjs`）

| 门禁 | 校验项 | 终态通过条件 |
| :--- | :--- | :--- |
| Gate 1 | 受管文件 + 未登记源文件 + 仓库策略 + 红线 | 0 diff、0 新未登记源文件、策略与红线 100% PASS |
| Gate 2 | Zig 单元测试（`--run-tests`） | `runtime` 与 `tooling/tsfgc` 全部通过且零泄漏 |
| Gate 3 | 跨层 22/22 Checksum | `unfused`/`norm`/`nofuel`/`fast`（及 `--stencil`）22/22 一致且燃料一致 |
| Gate 4 | 单步 `r01-t-fuel` | 7/7 代表基准 `exactFuel` 成功、`exactFuel - 1` 触发 `r01-t-fuel` 且 `SourceSpan` 严格一致 |
| Gate 5 | 严格零 FMA | `llvm-objdump -d` 确认 `tsfg-vm` `0` 条 FMA 指令 |
| Gate 6 | 500 轮 `--gc-stress` | 5 基准连续 500 轮零崩溃、零 Checksum 漂移 |
| Gate 7 | `tests/hot-reload/*` | 全部 8 个热重载测试文件通过 |
| Gate 8 | `opt-goals` & L1i 体积 | 22 基准 `VM_POLYMORPHIC_REG_WEB == 0` 且 `HotHandler.run <= 32,768 B` |
