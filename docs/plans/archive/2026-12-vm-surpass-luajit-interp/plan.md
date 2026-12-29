<!-- SPDX-License-Identifier: MIT -->

# tsfg-vm 解释执行引擎深度优化与超越 LuaJIT `-joff` 方案

- **专项代号**：`2026-12-vm-surpass-luajit-interp`（**已完结归档，Wave V1–V4 合入 `dev` `6b90263e`，Review-Fix 合入 `dev` `76faa4cc`**）
- **目标基线**：`dev` `8ecdff3c46cf28438114a0a60bdb8ca48206b794`（受管红线锚点 `f864b3fdd2579b908a31e6238bfc18129a369c8e`）
- **核心模块**：`runtime/vm/`、`runtime/gen-gc.zig`、`runtime/gc/nursery.zig`、`runtime/tsfg-bytecode.zig`、`runtime/tsfg-vm-cli.zig`、`compiler/core-ir/unified/bytecode/`

## 1. 目标与刚性边界

在完成 `tsfg-aot` 跨平台原生编译攻坚之后，本专项聚焦纯 Zig 字节码解释器 **`tsfg-vm`** 的吞吐率跃升，分 Wave V1–V3 完成纯软件解释器全链路升级，并预留严格可选的 Wave V4（`--stencil`）直接运行时 x86-64 SSE2 `W^X` Stencil 发射器（`StencilCodeBuf`）基线层。

### 量化目标
1. **纯解释器赛道反超 `LuaJIT 2.1 -joff`**：在不引入任何动态机器码生成的前提下，将 `tsfg-vm-fast` 全量 22 项几何均值大幅压降，在参考 Xeon 8481C 上由 `14.17–14.32 ms` 降至 `8.40–9.20 ms`（整体反超 `LuaJIT -joff` `13.64 ms` 达 `1.48x+`）；在当前 Windows x64 CPU-0 基线上同步追踪 `tsfg-vm-fast`、`tsfg-vm-norm` 与 `luajit-interp`（21 项子集）及 `quickjs` / `v8-jitless`（22 项全集）倍率。
2. **VM 优化债务清零**：将全套件 `VM_POLYMORPHIC_REG_WEB` 债务彻底清零（参考基线 20 快照 `22 -> 0`，本专项门禁同步覆盖全量 22 基准快照）。
3. **热分发表 L1i 体积收口**：`DISPATCH_TABLE` 全部专用 `HotHandler.run` 累计 `.text` 控制在 **`<= 32,768 B`（32 KiB）** 以内。

### 刚性工程红线
- **受管契约零改动**：`eng/build-inputs.json`、`contracts/*`、`compiler/core-ir/sources.json` 相对 `f864b3fdd2579b908a31e6238bfc18129a369c8e` 保持 `0` diff；严禁新增未登记的 `.zig`/`.cpp`/`.h`/`.hpp`/`.mjs` 源文件。
- **磁盘 `.tbc 0.12.0` 100% 向后兼容**：所有内部特化操作码与紧凑对象描述符均在加载预解码阶段（`predecode.zig` / `predecode-regtypes.zig`）于内存生成，不改变磁盘字节码编码。
- **默认纯解释语义与沙盒兼容**：默认 `tsfg-vm-norm` 与 `tsfg-vm-fast` 保持 100% 纯字节码解释执行（零 `PROT_EXEC` 申请、`W^X` 兼容）。第九章 Tier-0.5 Stencil 严格受 **`--stencil` 显式 opt-in** 控制。
- **确定性与数值精确**：保持单步 `r01-t-fuel` 精确燃料陷阱与相同 `SourceSpan` 锚点、严格 IEEE-754 零 FMA（`0` 条 `vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`）与规范化 `+qNaN`（`0x7ff8_0000_0000_0000` / `0x7fc0_0000`）、`dev-hotreload` 热补丁兼容性及 500 轮 Moving-GC 零悬垂引用。

## 2. 五大结构性损耗根因

1. **`Inst8.op: u8` 256 槽位满载**：磁盘/融合 `Op`（`210` 个）与 `predecode-regtypes.zig` 内部特化操作码（`46` 个）合计 `256`，可用空闲槽位为 `0`。
2. **胖 `GcObject` 分平面对象与冷路径分配**：`Op.new_obj` 未入驻热分发表，单节点含 `112 B` 头 + 动态 tag/payload 双倍槽 + edges 指针（二叉树节点 `168 B`，对比 `CompactObj8` `24 B` 膨胀 `7.0x`）；字段读写存在长度检查、tag 解码与二次解引用。
3. **调用双栈帧记账、退栈冗余清零与类方法零内联**：`popCalleeFrame` 对非重叠帧重复执行 `clearFrameRefsOnExit`；`call_direct` / `call_vtable` 额外读取 `side16_base` 并维护重型帧同步；`bc-peephole-inline.cpp` 硬编码排除了所有类方法（`callee.kind != "function"`）。
4. **`side16_base` 双流取指与零 FMA 浮点融合空白**：多数融合超级指令需额外访问 `side16_base[pc]`；缺少 `f32`/`f64` 严格乘加/乘减与浮点比较燃料跳转 `_SS` 指令，每条单独浮点运算均重复执行 NaN 位模式规范化。
5. **`VM_POLYMORPHIC_REG_WEB` 债务与容器非内联**：前置 `const_undef` 初始化与跨循环异构寄存器复用阻断 `_SS` 晋升；`Op.set_has` 停留在冷路径，`execMapGetFast` 走外部调用并产生 `TypedVal <-> TsfgVal` 双向转换。

## 3. 波次路线图（Wave V1–V4）

| 波次 | 范围 | 核心交付 | 目标定位 |
| :--- | :--- | :--- | :--- |
| **Wave V1** | 门禁基线 + `OP_COLD_SIDECAR` + P0 + P1 | 8 门禁校验器、干净 CPU-0 基线与 22 基准 `opt-goals` 快照；`OP_COLD_SIDECAR = 212` 释放 60+ 槽位；`VmCompactClassDesc` + `OP_NEW_COMPACT8_FAST` + `OP_FIELD_{GET,SET}_COMPACT_{SCALAR,REF}` + 内联 Nursery 游标 + `readObjTypeIdFast` 双态加固 + `patch-manager` 门控；`bc-peephole-inline.cpp` CHA 单态微方法内联 + `CALL_FLAG_OVERLAP_OK` 入驻 `imm32` + 预计算 `global_ic_idx` + 跳过非重叠帧 `clearFrameRefsOnExit` + `OP_CALL_INTRA_SCALAR_FAST` | 解锁槽位、压缩对象与调用开销，冲击纯解释器反超 `LuaJIT -joff` |
| **Wave V2** | P2 + P3 | 整数与控制流超级指令全面去 `side16`（`OP_{ADD,SUB,MUL}_I32_IMM_SS`、`OP_BR_IF_{LT,LE,EQ,NE}_I32_FAST`、`OP_FOR_INC_STRIDE_LT_I32_SS`）；6 条严格零 FMA 浮点融合超级指令（`OP_FMUL_{FADD,FSUB}_{F64,F32}_SS`、`OP_FUEL_BR_IF_{LT,GT}_F64_SS`，`@setFloatMode(.strict)` + 末端单次 `+qNaN` 规范化）；支配性 `const_undef` 消除 + SSA Web Fission 清零 `VM_POLYMORPHIC_REG_WEB` | 消除双流取指与浮点逐指令 NaN 检查，清零多态寄存器债务 |
| **Wave V3** | P4 + L1i 收口 + GC 压测 CLI | 定型数组 `OP_ARRAY_{GET,SET}_{I32,F64}_IC_SS`、`OP_ARRAY_GET_PACKED_REF_IC`、`OP_ARRAY_SWAP_I32_IC`；`Op.set_has` 入热表 + `Map/Set` 内联 `id29` 惰性哈希快失配与 SwissTable 首控制组 `h2` 探测；热分发表 L1i 紧凑重排确保 `HotHandler.run` 累计 `.text <= 32,768 B`；在 `runtime/tsfg-vm-cli.zig` 接入 `--gc-stress` / `--gc-stress-interval` 以跑通 500 轮 Moving-GC 压测门禁 | 补齐容器与数组短板，闭环全部 8 项强制门禁 |
| **Wave V4（可选）** | 第九章 Tier-0.5 Stencil（严格 `--stencil` opt-in） | 显式 `callconv(.x86_64_sysv)` 统一 5-GPR 契约、运行期直接发射 x86-64 SSE2 指令（`StencilCodeBuf`，替代原设计草稿中的 `callconv(.naked)` 模板拷贝）、`disp8/disp32` 双变体、函数冷尾桩 PC 物化、每页 `256 B` 跳板岛、严格 `W^X`（Win64 `VirtualProtect` / POSIX `std.c.mprotect` 与 `std.os.linux.mprotect`，`RW -> RX`，权限拒绝静默回退解释器）、可重入 `prev_stencil_fs`/`stencil_depth` 三层 `code_version_epoch` OSR 降级与退役页无悬垂回收 | 可选加速档位；默认 `tsfg-vm-norm` 与 `tsfg-vm-fast` 保持 100% 纯字节码解释器 |

## 4. 八项强制工程验收门禁（§8.2）

1. **受管文件与策略门禁**：`eng/build-inputs.json`、`contracts`、`compiler/core-ir/sources.json` 相对 `f864b3fdd2579b908a31e6238bfc18129a369c8e` 零 diff，零新增未登记 `.zig`/`.cpp`/`.h`/`.hpp`/`.mjs` 文件，仓库策略检查与红线脚本全过。
2. **全量 Zig 单元测试门禁**：`runtime`（含新增 `CompactObj8` VM 分配/晋升/多态 IC/浮点 NaN 融合单测）与 `tooling/tsfgc` `zig build test` 100% 通过且零泄漏。
3. **跨层 22/22 Checksum 一致性**：`tsfg-vm --unfused`、`tsfg-vm-norm`、`tsfg-vm-nofuel`、`tsfg-vm-fast`（以及启用时的 `--stencil`）在全部 22 项基准上 Checksum 100% 一致，且 `unfused` 与 `norm` 的 `fuelConsumed` 严格相等。
4. **单步燃料精确性门禁（`r01-t-fuel`）**：覆盖代表性基准 `clbg-binary-trees`、`awfy-cd`、`awfy-deltablue`、`awfy-sieve`、`awfy-towers`、`game-aabb-raycast`、`awfy-mandelbrot`，验证 `exactFuel` 正常返回、`exactFuel - 1` 精确触发 `r01-t-fuel` 且 `SourceSpan` 锚点与 `--unfused` 完全一致。
5. **严格 IEEE-754 零 FMA 与 `+qNaN` 位精确门禁**：`llvm-objdump -d` 检查 `tsfg-vm` 二进制中 `0` 条 `vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*` 指令，单测覆盖 `-0.0`、`Inf` 与非规范 NaN 输入均规范化为 `+qNaN`。
6. **500 轮 Moving-GC 极限压力门禁**：通过 `--gc-stress` 在每次慢路径强制触发 Minor Moving-GC 与周期性 Major GC，连续运行 500 轮 `clbg-binary-trees`、`awfy-cd`、`awfy-havlak`、`awfy-json`、`awfy-storage` 零崩溃、零校验和漂移。
7. **`dev-hotreload` 热补丁回归门禁**：`tests/hot-reload/*.test.mjs` 全量通过，确保热更新会话平滑走动态对象路径且 `code_version_epoch` 失效回退无异常。
8. **优化债务与 L1i 体积门禁**：全量 22 基准 VM `opt-goals` 快照中 `VM_POLYMORPHIC_REG_WEB` 降至 `0` 且无新增债务项；符号表审计 `DISPATCH_TABLE` 全部专用 `HotHandler.run` 累计 `.text <= 32,768 B`。

## 5. 文档约定与政策合规

- 本目录下全部文档遵守 `eng/workspace-policy.json`：无 BOM UTF-8、LF 换行、首行 `<!-- SPDX-License-Identifier: MIT -->`、ASCII 小写 kebab-case 路径，不包含本机绝对路径或机密信息。
- 分阶段执行单见 [phase-1-vm-wave-v1-v4.md](phases/phase-1-vm-wave-v1-v4.md)，实时进度与基准台账见 [progress.md](progress.md)。
