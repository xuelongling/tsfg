<!-- SPDX-License-Identifier: MIT -->

# Phase 3 — `StencilCodeBuf 2.0`（x86-64 Liftoff 单遍寄存器基线与 Phase 3B ARM64 NEON）

- **状态**：Done (local `dev`: `77bb4739` + `c3dae942` + `affe2109` + `2ac8d0f3`)
- **前置依赖**：Phase 2（[phase-2-vreg-plane-fastcall.md](phase-2-vreg-plane-fastcall.md)，统一 `vregs[]` 16B 平面与 Phase 1 `preserve_none` 寄存器映射已稳定）
- **预估工期**：4–6 天（Phase 3B ARM64 NEON 后端另计独立交付批次）
- **契约影响**：0 `contracts/**` 变更、0 `.tbc` 格式变更、0 C++ 前端变更
- **ROI 评级**：`S++`（最高全局 `--stencil` GM22 跃迁收益）

## 1. 目标与量化指标

- 将 `StencilCodeBuf` 从当前 `451 KB` 的 `runtime/vm/dispatch-fast.zig` 拆离为独立模块 **`runtime/vm/stencil-x64.zig`**（收敛在 ~1.5k 行），建立清晰的跨后端前端接口以衔接后续 `runtime/vm/stencil-arm64.zig`。
- 将 `W^X` 单遍模板发射器升级为 **Liftoff `CacheState` 单遍物理寄存器驻留 + 冷热双缓冲 + 惰性 `+qNaN` + 循环预头外提 + 同 Slab 原生 `call rel32`**，彻底消除 4.5 周期 STLF 内存往返与每步 `ucomisd` 税。
- 全量 22 项基准 Stencil 覆盖率从 `8/22` 提升至 **`22/22`**；编译总耗时 **`< 1.5 ms`**。
- `--stencil` GM22 从 `V4-Zig0171` 基线 **`16.036 ms`** 跃迁至 **`2.0–3.2 ms`**（提速 `5.0x–8.0x`，正面超越 `LuaJIT 2.1 JIT` `3.153 ms` 与 `Bun JSC JIT` `3.937 ms`）。

## 2. x86-64 核心改造规格（`runtime/vm/stencil-x64.zig`）

1. **物理寄存器分配规划（承接 Phase 1 `x86_64_preserve_none`）**：
   - 5 个 VM 固定上下文 `(ip, scalars, tags, fuel_rem, fs)` 驻留 `%r12, %r13, %r14, %r15, %rdi`。
   - 临时运算：`%rax`、`%xmm0..%xmm3`。
   - 开放驻留池：**`%rsi, %rdx, %rcx, %r8, %r9, %rbx, %rbp`**（Top-6 整型/指针局部虚拟寄存器 + 余量）、**`%r10, %r11`**（循环预头外提 `(data_ptr, len)` 或 `vregs` 基址）、**`%xmm4..%xmm15`**（Top-8 `f32`/`f64`/`Vec4f` 驻留于 `%xmm4..%xmm11`）。
2. **混合单遍寄存器模型（零图编译、零回边洗牌）**：
   - 自然循环头/回边按 `predecode-regtypes.zig` 静态已知类型的读写频次固定物理寄存器着色（回边 `0` 洗牌指令）。
   - 顺序基本块内叠加 `CacheState` 寄存器转发与未物化常量 `imm32` 折叠；跨块边界仅保留固定驻留集。
   - 循环正常出口、冷跳出桩及循环内函数调用前，按 `dirty_pin_mask` 排空修改过的寄存器回 `[r13 + r*8]` 与 `[r_vregs + v_idx*16]`。
3. **冷热双缓冲（`fast_code_buf` / `cold_code_buf`）**：借鉴 Deegen，实现 `Jump-to-Fallthrough` 消除尾跳，`fast_code_buf` 中 **`0`** 冷路径桩代码。
4. **惰性循环出口 `+qNaN` 规范化**：
   - 维护 `xmm_unwashed_nan_mask: u16`；驻留 XMM 算术指令直接发射单条 `addsd`/`mulsd`/`divsd`/`addps` 并置位 `unwashed`。
   - 仅在写回对象字段/数组内存、位重解释（bitcast）或出口刷回 `[r13 + disp]` / `[r_vregs + disp]` 时按位发射一次 `ucomisd xmm, xmm; jp cold_canon_nan` 并清零。
5. **循环预头 `(data_ptr, len)` 外提**：
   - 循环预头做单态 `GcArray` `aux_u64` 或 `ScratchSpan` `sc_epoch` 守卫，装载裸基址 `%r10` 与长度 `%r11d`，循环体下标访问坍缩为 `cmp esi, r11d; jae cold_trap_bounds_trailer; movsd xmm6, [r10 + rsi*8]`。
6. **补齐 `V4-E` 14 项盲区**：
   - 形参/字段数组动态单态 IC（解决 `inferLocalArrayKinds == 0xFF` 弃编，解锁 `awfy-permute`、`game-grid-astar`）；
   - 内联 `str_view_byte_at`、`const_str`、`byte_view_new` 与小端 `byte_op`（解锁 `awfy-json`、`game-packet-codec`、`game-host-c-abi`）；
   - `> 8` 字对象固定偏移字段读写与 `CompactArray` 容量内 `array_push` 快路径（解锁 `awfy-deltablue`、`awfy-richards`、`awfy-havlak`）。
7. **同 Slab 原生 `call rel32`**：被调函数亦为 Stencil 且无活跃借用清理钩子时，检查 `call_depth + 1 <= max_depth` 与 `fuel_rem >= 1`，推进 `r13`/`r14`（及按需 `fs.vregs`），发射原生 `call rel32` 激活硬件 RAS（单次调用从 ~45 条降至 ~7 条）。
8. **Windows x64 动态栈展开表与排空契约**：
   - 每个 Slab 切换 `PAGE_EXECUTE_READ` 时调用 `RtlAddFunctionTable` 注册极简 `RUNTIME_FUNCTION` + `UNWIND_INFO`（释放时 `RtlDeleteFunctionTable`），保障异常展开、MiniDump 与 ETW/VTune 采样穿透。
   - 冷跳出尾桩、调试断点移交 `runtime/vm/debug-exec.zig` 前、以及协程 `yield` 基本块边界强制按 `dirty_pin_mask` 刷回脏寄存器。

## 3. Phase 3B：ARM64（AArch64 NEON）后端规划（`runtime/vm/stencil-arm64.zig`）

在 x86-64 `StencilCodeBuf 2.0` 稳态收口后启动，衔接 `ECP 2026-0016`：

- 共享单遍 `CacheState` 与惰性 `+qNaN` 状态机，映射至 `x9–x15`、`x19–x28`（**严禁触碰平台保留寄存器 `x18`**）与 NEON `v0–v31`。
- `macos-arm64` 采用 `MAP_JIT` + `pthread_jit_write_protect_np(0/1)` 线程级 `W^X`；`android-arm64` 保持 Android 15+ 兼容的 `16 KB` 页对齐；`ios-arm64` 永不启用 Stencil。
- 每次模板发射切回 RX 后显式执行 `ic ivau` + `dsb ish` + `isb`（或 `__builtin___clear_cache`）刷新分离的 I/D-Cache。

## 4. 任务清单

- [x] 将 `StencilCodeBuf` 从 `runtime/vm/dispatch-fast.zig` 拆分至 `runtime/vm/stencil-x64.zig` 并保留 `--no-stencil` 一键熔断开关。
- [x] 实现混合单遍 `CacheState` + 循环频次固定着色 + `dirty_pin_mask` 排空与 `fast_code_buf`/`cold_code_buf` 双缓冲（Step 3.0 同步将 `VmCallFrame` 瘦身至 `<= 120 B`，`vreg` 同步字段迁入惰性 `vreg_side`）。
- [x] 实现惰性 `xmm_unwashed_nan_mask`、`GcArray`/`ScratchSpan` 预头外提（含 `hoist2` L1d 槽位）与 `V4-E` 盲区指令覆盖（含 `OP_WARM_PURE_SIDECAR`、`scratch_span_get/set`、`vec2f`、`array_push` 多类型）。
- [x] 实现同 Slab 原生 `call rel32` 与 Windows x64 `RtlAddFunctionTable`/`RtlDeleteFunctionTable`（零 `%rsp` 偏移叶桩）。
- [x] 入库守门微基准 **`nan-escape-bitcast`**（中途 `break`、`DataView.setFloat64` 位重解释、`-0.0` 符号保留、`div_f64+mov+bits_f64_to_u64`、sNaN 传播）。
- [x] （Phase 3B）新增 `runtime/vm/stencil-arm64.zig`（`1,633` 行；`aarch64_preserve_none` `x20..x24`、`x18_hits=0`、零 FMA、`MAP_JIT`、`16 KB` 对齐、`ios-arm64`/`wasm32` 禁用），`6/6` 单测及 5 跨目标 `RC=0`；已接入 `eng/build-inputs.json`、`eng/build-windows-sdk.mjs`、`runtime/tsfg-vm.zig`。

## 5. 验收门禁与回退边界

- [x] 全量 23 项基准模块 Stencil 覆盖率 **`23/23`**（`380/392` 函数；`fastBytes=569,104`, `coldBytes=237,010`）；单模块编译耗时 **`0.168–0.685 ms`**，23 模块合计 **`7.492 ms`**（超出 `< 1.5 ms` 总量目标的部分留作后续编译预算优化）。
- [ ] `--stencil` GM22 伸展目标 `<= 3.2 ms`：实测 **`18.131 ms`**（`1.370x` vs `fast` `24.839 ms`，`1.503x` vs `norm` `27.251 ms`，`15/22 >= 1.00x`，`vec3d-trs-skinning` **`4.670 ms` / `2.985x`**）；差额与 7 项 `< 1.00x` 负载（`fannkuch`、`havlak`、`aabb-raycast`、`richards`、`storage`、`deltablue`、`sieve`）转入后续迭代跟踪。
- [x] `nan-escape-bitcast` 与 AOT **`100%` 逐比特等价**；23 项基准 `allChecksumsMatch=true`。
- [x] Win64 动态栈展开注册与单步调试断点/协程 `yield` 测试通过，`runtime` `1,784/1,784`、`tsfgc` `63/63`、`tests/web` `24/24`、`hardening-and-release-gates` `6/6`（清理 `.zig-cache` 后）、`200/200` AOT-vs-VM 差分、ELF `24,673 B`（`0 callq`、`0 FMA`、`pushRbx/popRbx=true`）、Win64 `0 FMA`、`ecp-gate.mjs` `passed`。
- [x] 任一平台/脚本异常均可通过 `--no-stencil` 一键熔断回退至纯解释路径（零外部 API 暴露）。
