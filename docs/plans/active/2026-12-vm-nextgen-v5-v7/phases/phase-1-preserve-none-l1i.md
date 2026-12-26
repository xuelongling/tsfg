<!-- SPDX-License-Identifier: MIT -->

# Phase 1 — `preserve_none` 尾调用切换、L1i 冷尾物理剥离与防 `cmov` 门禁

- **状态**：Done（本地 `dev`：`80a4138ce33eb72235fcd21f19dcb3df1901f7e7` + `4ce142e09a15065743c4b119abe860e3d88e933c`；`e1270af1` 经 `p1-verifier` 审验通过后合入）
- **前置依赖**：Phase 0（[`2026-12-zig-0-17-1-upgrade`](../../../archive/2026-12-zig-0-17-1-upgrade/plan.md)，HEAD `619fe054f7db531cfa8941030979632deb949494`）
- **预估工期**：1.5–2 天
- **契约影响**：0 `contracts/**` 变更、0 `.tbc` 格式变更、仅改动 `runtime/vm/dispatch*.zig` 与相关审计脚本
- **ROI 评级**：`S-Gate`（后续全部阶段的 L1i 容量与寄存器分配前提）

## 1. 目标与量化指标

- 将 `DISPATCH_TABLE*.run` 181 个热处理器累计 `.text` 从 `V4-Zig0171` 基线 **`30,613 B`** 压降至 **`<= 22,528 B`（`22 KiB`）**，锁出 `>= 10 KiB` L1i 安全缓冲供 Phases 2/4/6 使用。
- 将 `TAIL_CC` 切换至 Zig `0.17.1` 原生 `preserve_none`（释放 `6+` 个物理 GPR 与全部被调用者保存开销），并在**同一提交原子同步** `StencilCodeBuf` 基址寄存器映射。
- 消除双臂条件分支尾调用的 `cmov`/`csel` 尾合并，保护 CPU TAGE/ITTAGE 间接分支预测命中率。
- 目标收益：`tsfg-vm-fast` GM22 从 **`18.525 ms`** 降至 **`15.8–16.8 ms`**（`+10%–15%` 相对 Zig `0.17.1` 基线；相对 V4 `19.188 ms` 约 `+15%–22%`）。

## 2. 底层 ABI 约束与关键设计

1. **Zig `0.17.1` 精确调用约定标签**：
   - x86-64（Linux + Windows x64）：`.{ .x86_64_preserve_none = .{} }`
   - ARM64（Linux / macOS / iOS / Windows ARM64）：`.{ .aarch64_preserve_none = .{} }`
   - Wasm32 维持 `TAIL_DISPATCH_SUPPORTED = false` 回退路径不变。
2. **`StencilCodeBuf` 寄存器映射原子重绑（头号安全铁律）**：
   - `x86_64_sysv` 参数顺序为 `%rdi, %rsi, %rdx, %rcx, %r8`。
   - `x86_64_preserve_none` 前 5 个整数参数变为 **`%r12, %r13, %r14, %r15, %rdi`**（仅保留 `%rsp` 与 `%rbp`）。
   - 切换 `runtime/vm/dispatch-fast.zig:59` `TAIL_CC` 时，**同一提交**把 `StencilCodeBuf` 内硬编码的 `(ip, vals, tags, fuel_rem, fs)` 映射从 `%rdi..%r8` 同步改为 `%r12..%r15, %rdi`，并正确处理 **`%r12`/`%r13` ModRM 基址编码所需的 SIB `0x24` 字节与 `REX.B` 位**。
   - 在 C/Win64 进入解释器的顶层入口蹦床保留标准 ABI 保存恢复。
3. **LLVM 22 `preserve_none + musttail` 两大缺陷规避红线**：
   - 规避 **LLVM Issue `#232957`**：`TAIL_CC` 热处理器整数/指针参数总数硬性限制 **`<= 8`**（当前 `5`，Phase 6 加 `r0` 也仅 `6`，`fp0` 走 `%xmm0` 独立浮点通道），避免第 12 参数被跳转目标 `%rax` 静默覆盖。
   - 规避 **LLVM Issue `#239045`**：构建 `runtime` 绝不开启 `-fstack-clash-protection`，避免入口块借用 `%r11` 覆盖第 11 参数。
   - **ARM64 附加红线**：`aarch64_preserve_none` 下 `d8–d15` 转为 caller-saved；macOS/iOS/Windows ARM64 严禁触碰保留寄存器 `x18`；尾调用链严禁栈传递参数。
4. **Windows x64 SEH 与 XMM 核查**：验证 Zig `0.17.1` 在 `x86_64-windows` 下对 `preserve_none` 的 XMM 参数与 SEH 展开信息生成行为；顶层蹦床按标准 Win64 ABI 隔离保护。

## 3. 任务清单

- [x] **冷路径物理剥离**：审计 `runtime/vm/dispatch-fast.zig`、`dispatch-fast-helpers.zig`，抽离冷分支（`execGuardFnIdSlowTail`、`execCloneCompactLongCold`、`execMacroArithI32SlowTail`、`execSuperSubMulImmCold`、`execSuperBrIfLtI32Cold`、`execSuperBrIfCmpCold`、`execSuperBrIfEqImmCold`、`execSuperForIncImmCold`、`execSuperForIncLtCold`、`execArraySwapSlowTail`、`execArrayIcColdTail` 等），并保留全部基准热路径（`global_set` ref、`guard_fn_id(vtable_type_id)`、`array_push` ref `k==12`、`SCRATCH_SET_EXTRA_FUSED_IDX`、`is_u32` 循环、`OP_NEW_COMPACT8_FAST` `ab<=64`）。`DISPATCH_TABLE*.run` 降至 **`22,377 B`**（`180` 项，低于 `22,528 B` `151 B`）。
- [x] **切换 `TAIL_CC` 并原子同步 `StencilCodeBuf`**：实证 Zig `0.17.1` / LLVM `22.1.8` `x86_64_preserve_none` 双端（Win64 & Linux）参数为 `ip=%r12, vals=%r13, tags=%r14, fuel_rem=%r15, fs=%rdi`、返回值 `%rax`、Win64 调用方完整保存 `%xmm6..%xmm15` 与 GPR；同步升级 ModRM/SIB（`%r12` `0x24`、`%r13+0` `mod=01 disp8=0`）并新增 Zig 单元测试。`StencilCodeBuf` 内 `callconv(.c)` 调用数为 `0`。
- [x] **双臂防 `cmov` 尾合并修复**：重写 `dispatchCondBranch` 为真正分臂（消除 `cmovaq`、二次 `ucomisd`、eager `pcFromIp8` 与 `jbe +2`），并覆盖全部 `OP_COND_BR`、`OP_BR_IF_*`（含 `I32`/`U32`/`F32`/`F64`）、`OP_FUEL_BR_IF_*`、`OP_BR_IF_NULL_FAST`/`NOT_NULL_FAST`。Linux ELF 与 Win64 COFF 均实测 **`31` 个双间接尾跳转处理器**。
- [x] **静态二进制审计**：
  1. `runtime-linux-x64-fast/bin/tsfg-vm`：`COUNT=180 TOTAL=22377 CALLQ=0 DUAL_JMP=31`；
  2. `runtime-release-fast`（COFF `5effecd3e8523b6f688ead596cb9124d/tsfg-vm_zcu.obj`）：`COUNT=180 CALLQ=0 DUAL_JMP=31`。
- [x] **回归与性能复测**：记录 `V5-P1` 基准对比 `V4-Zig0171` 并更新 `progress.md`（`vm-norm` **`18.470 ms`** `-11.44%`，`vm-fast` **`18.347 ms`** `-0.96%`，`--stencil` **`16.116 ms`** `+0.50%`，`0` 失配）。

## 4. 验收门禁与回退边界

- [x] `DISPATCH_TABLE*.run` `.text <= 22,528 B`（`22,377 B`）且双臂防 `cmov` 审计 `PASS`（`31` 处理器，`0` `callq`）。
- [x] `runtime` 单测 **`1,658/1,658`**、`tooling/tsfgc` 单测 **`62/62`**（`80a4138c`）、`wasm32-freestanding` ReleaseFast 编译 `exit 0`。
- [x] `200/200` AOT-vs-VM 差分（`diff=0`）、`tests/web` `24/24`（`80a4138c`）、`workspace-policy-cli` `25/25` `1` skip（`80a4138c`）、**`500/500`** 轮 `--gc-stress`（normal + `--stencil`）零失败。
- [x] `--stencil` 全套功能测试无段错误且双端基准相对 `V4-Zig0171` 达到持平或超越（`vm-norm -11.44%`, `vm-fast -0.96%`, `--stencil +0.50%`；`vm-fast` 较前代 V4 `19.188 ms` 提升 `-4.38%`）。
- [x] Win64 `preserve_none` 探针确认 XMM/SEH 保存恢复正常，保留 `TAIL_CC = preserve_none`（A/B 实测比 `x86_64_sysv` 快 `2%–9%`）。

## 5. R8 终态关键修复记录（`4ce142e0`）

1. 初次合并提交 `80a4138c`（`21,989 B`）虽满足 L1i 体积门禁，但在 CPU-0 独占基准中暴露 `vm-fast` GM22 退化至 `25.464 ms`（`+37.46%`）。
2. 逐项隔离定位并修复：`dispatchCondBranch` 双臂拆分消除 `cmovaq` 与二次 `ucomisd`（`mandelbrot 374.15 -> 262.93 ms`、`aabb-raycast 43.30 -> 34.63 ms`、`grid-astar 100.73 -> 89.76 ms`）；恢复 `Op.global_set` ref 内联与 `Op.guard_fn_id(vtable_type_id)` 内联（`richards 48.43 -> 37.91 ms`、`storage 2.04 -> 1.75 ms`）；恢复 `Op.array_push` `k==12` 与 `SCRATCH_SET_EXTRA_FUSED_IDX`。
3. 剥离 `Op.macro_arith_f32`/`f64`/`i32`、`Op.guard_shape`、`Op.str_char_code_at`、`OP_CLONE_COMPACT8_FAST`、`Op.super_for_inc_*`（非 `_SS`）、`Op.super_br_if_*`（非 `_SS`）及冷子分支，在补齐 8 个 `OP_BR_IF_*_I32_FAST` / `OP_FUEL_BR_IF_*_I32_FAST` 双臂 `dispatchCondBranch` 后总表仍控制在 **`22,377 B`**（余量 `151 B`）。
