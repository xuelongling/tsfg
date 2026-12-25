<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — `tsfg-vm` Wave V1–V4 执行单与门禁清单（已完结归档）

- **所属专项**：[plan.md](../plan.md)
- **实时台账**：[progress.md](../progress.md)
- **最终合入**：Wave V1–V4 `dev` `6b90263e`，Review-Fix `dev` `76faa4cc`（`bf18737d` + `53ff26f9`，红线锚点 `f864b3fdd2579b908a31e6238bfc18129a369c8e`）

## 1. Wave V1：门禁基线 + `OP_COLD_SIDECAR` + P0 对象紧凑化 + P1 调用链瘦身

- [x] 建立专项方案、进度台账与执行单，并在 `docs/plans/README.md` 登记。
- [x] 实现 8 门禁自动化校验脚本 `.swarm/verify-vm-gates.mjs`（支持 `--wt`、`--env`、`--out-dir`、`--run-tests`、`--stencil`、`--baseline-goals`、`--require-zero-poly`、`--require-l1i-budget`）。
- [x] 完成 Windows x64 CPU-0 基线与全量 22 基准 VM `opt-goals` 快照（`totalUnmet = 80`，`poly = 65`，`cold = 15`，`arr = 0`，`37,728 B`）。
- [x] `OP_COLD_SIDECAR = 212` 释放 60+ `u8` 热槽位。
- [x] `VmCompactClassDesc`、`OP_NEW_COMPACT8_FAST`、`OP_CLONE_COMPACT8_FAST`、`OP_FIELD_{GET,SET}_COMPACT_{SCALAR,REF}`、内联 Nursery、`readObjTypeIdFast` 双态加固与 `patch-manager` 门控（`hot_dispatch_hook == null and code_version_epoch == 1 and total_hot_patches == 0`）。
- [x] `bc-peephole-inline.cpp` 封闭世界单态 `method_call` 内联（50 个微方法）、`CALL_FLAG_OVERLAP_OK` bit 30、预计算 `global_ic_idx`、`was_overlapped` 退栈去清零与 `OP_CALL_INTRA_SCALAR_FAST`。

## 2. Wave V2：P2 自包含超级指令 & 严格零 FMA 浮点融合 + P3 债务削减

- [x] 修复 `CompactObj8` + `super_field_get_ic_arith` / `super_field_inc_ic` 快路径、零 `pushq` `OP_FIELD_{GET,SET}_COMPACT_*` 与 `.macro_field_ic` 字段写传播。
- [x] 拆分高频整数/分支/变步长循环超级指令与全部 18 种 `CmpKind`（含 `u32` 与 NaN 精确浮点 `le`/`ge`）：`133..164`、`183..195`。
- [x] 新增严格零 FMA 浮点融合超级指令（`@setFloatMode(.strict)` + 单次末端 `+qNaN` 规范化）。
- [x] `runtime/tsfg-vm-cli.zig` 接入 `--gc-stress` 与 `physical_instructions = fuel *| 256`；消除冷回退使 `VM_COLD_DISPATCH_FALLBACK: 15 -> 1`、`VM_POLYMORPHIC_REG_WEB: 65 -> 41`。

## 3. Wave V3 & V3.5：P4 定型容器直访 + L1i 达标 + `0/0/0/0` 清零

- [x] 定型数组 `_SS`/交换（`13..18`、`88..94`）、`OP_WARM_PURE_SIDECAR = 19`、`ScratchSpan` 快读/写、`Op.set_has` / `Op.map_get` 内联 `id29` SwissTable 首桶探测与流敏感 `Vec2f` 标量化。
- [x] 微构造器内联、`<192` 类型池分离、参数窄化、`field_get` CSE 与未钉住分量 Web 分裂，实现全量 22 基准 **`opt-goals: 0/0/0/0`**。
- [x] 零 `TypedVal` `ret_raw`/`ret_tag` 返回、`call_ready_ref_mask`、`entry_tags_u64`、内联 `Op.call_host`、`can_elide_active_frame` 不动点与外提 `execCallIntraScalarFast`，将 `DISPATCH_TABLE.run` 收口至 **`30,224 B <= 32,768 B`（`181` handlers，`0` `callq`，`0` 栈溢出）**。

## 4. Wave V4：可选 Tier-0.5 直接运行时 x86-64 SSE2 `W^X` Stencil 发射器（严格 `--stencil` opt-in）

- [x] 默认 `enable_stencil = false`（零 `StencilSlab`、零 `VirtualAlloc`/`VirtualProtect`/`mmap`/`mprotect`）；支持 `--stencil` / `TSFG_VM_STENCIL=1`。
- [x] 通过 `StencilCodeBuf` 直接在运行期发射 x86-64 SSE2 指令（非 `callconv(.naked)` `memcpy` 模板），统一 `callconv(.x86_64_sysv)` 5-GPR 契约，仅使用易失 `%rax,%r9..%r11` 与 `%xmm0..%xmm1`（零 `%xmm6..%xmm15` 破坏、零 `.rodata %rip`、零 FMA、严格 `+qNaN` 规范化）。
- [x] 256 B 16 槽跳板岛 + 15 B 冷尾桩 PC 物化 + 两阶段 `W^X`（Win64 `VirtualProtect` + `FlushInstructionCache` / POSIX `std.c.mprotect` 与 `std.os.linux.mprotect`，`RW -> RX`）。
- [x] 可重入 `prev_stencil_fs`/`stencil_depth` 三道 `code_version_epoch` OSR 关口（Gates A/B/C）与 `stencil_depth == 0 and call_frames.sp == 0` 退役页无悬垂回收。
- [x] 修复 V3.5B `Op.int_wrap (104)`、`active_stencil_fs` 绑定、`OP_WARM_PURE_SIDECAR (19)`、`Op.unreachable_trap` 与 `Op.strict_eq` `ValTag` 序缺陷（`7fed6ca8`），达成 **`tsfg-vm-fast --stencil` `GM21 = 16.595 ms` 反超 `LuaJIT 2.1 -joff` (`18.007 ms`) `1.085x`**。

## 5. Review-Fix 闭环与最终八门禁验收结论（`bf18737d` + `53ff26f9` -> `76faa4cc`）

- [x] `swarm/fix-bc` (`bf18737d`)：修复 BB `field_get` CSE `dst != a`、void/构造器内联早返 `0xFFFF`、虚方法内联 `GUARD_VTABLE_TYPE_ID`/`OP_CALL_VTABLE`/`OP_FUEL(1)`、`isStrictInt32OrU32Expr`、`stripGenericTypeKey`、`runPassScalarizeVec2f` 双向不动点与常量入口可读性检查、`isNamedLocal[512]` 与 `tooling/debugger/` 同步。
- [x] `swarm/fix-vm` (`53ff26f9`)：修复 POSIX `mprotect`、`CompactObj8` `shape` 与跨模块 `fs.compact_descs`、`guard_fn_id` 回退构造器 `computeCtorMustInit` 交集、`execCallIntraScalarFast` 引用扫描、tag-safe `OP_INT_WRAP`、`execSwissFirstBucket` 复用 `core/collection-ops.zig`、打包 `pc_offsets` 精确 `phys_ops`、内联 `GuardFnMode.vtable_type_id`、移除 22 条非内联桥接操作码、可重入 `prev_stencil_fs`/`stencil_depth`，以及 `OP_FIELD_SET_COMPACT_SCALAR` `.f64` `ucomisd`（`66 0F 2E C0`）编码。

| 门禁 | 终态结果（Wave V4 -> Review-Fix） |
| :--- | :--- |
| Gate 1（受管文件 + 未登记源文件 + 仓库策略 + 红线） | **PASS**（0 diff、0 新未登记源文件、策略与红线 `5/5`） |
| Gate 2（Zig 单元测试 `--run-tests`） | **PASS**（`runtime 1,313/1,313 -> 1,397/1,397` + `tsfgc 51/51`，0 泄漏；POSIX ELF64 构建通过） |
| Gate 3（跨层 22/22 Checksum + `vec3d-trs-skinning`） | **PASS**（`23/23` 6 档 `checksum` + `fuelConsumed` + `instructions` 全一致，含 `vec3d-trs-skinning` `1023377803` / `4,003,149`） |
| Gate 4（单步 `r01-t-fuel`） | **PASS**（`7/7` × 5 档 `SourceSpan` 严格一致） |
| Gate 5（严格零 FMA） | **PASS**（`tsfg_runtime.lib` 与 VM fast/safe 均为 `0` 条 FMA） |
| Gate 6（500 轮 `--gc-stress`） | **PASS**（纯解释 `fast` 与 `fast --stencil` 双模式 `4×500r` + `awfy-havlak 2r`，`10/10`） |
| Gate 7 & E2E | `devtools 15/15`、`sdk-acceptance 4/4`（**`200/200` AOT-vs-VM 差分一致，`0` DIFF / `0` ERR**）、`hot-reload 7/8`（仅既有 `regressions-a` 链接项） |
| Gate 8（`opt-goals` & L1i 体积） | **PASS**（`0/0/0/0` + `181` handlers / **`31,968 B <= 32,768 B`**，余量 `800 B`、`0` `callq`、`0` 栈溢出） |
| CPU-0 复测 `GM22 / GM21` | 纯解释 `fast` `19.188 / 20.802 ms`；opt-in **`fast --stencil` `16.772 / 17.966 ms`**（快于 `luajit-interp` `18.052 ms`） |
