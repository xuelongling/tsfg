<!-- SPDX-License-Identifier: MIT -->

# Phase 5 — 语义哈希 `--hybrid-aot` 混跑与无装箱 `__tsfg_ub_*` 跨层直调桥

- **状态**：Done（local `dev`：`b5c13049` + `e0a8ad4e` + `6bb60b21` [`5cd12c9a`] + `e46c19c6` [`9f6af42a`]）
- **前置依赖**：Phase 2（[phase-2-vreg-plane-fastcall.md](phase-2-vreg-plane-fastcall.md)，统一 `vregs[]` 16B 向量平面定型）
- **预估工期**：6–8 天
- **契约影响**：**1 次独立受控契约治理窗口**（先合入 `Status: accepted` 的新 ECP 文档扩展 `.tmeta` `fnSemanticHash` 与 `__tsfg_ub_*` 导出描述符，再合入实现；`TSFGR05B` 字节码格式保持 0 改动）
- **ROI 评级**：`S`（商业游戏生产热更终局架构，整帧逼近 `1.00x` 原生 AOT）

## 1. 目标与量化指标

- 借鉴 Unity HybridCLR DHE 与 `daScript` `SimFunction::aotFunction`，在现有 `HotPatchSlot`（`runtime/vm/types.zig`）与 `HotValVmBridge`（`runtime/hot-reload/cross-tier.zig`）底座上补齐**函数级差分混合执行闭环**。
- 真实热重载 / Mod 场景（95%+ 未改底层 ECS/物理/编解码函数 + 5% 热改逻辑函数）：未改函数继续直跑原生 AOT（`0.750 ms` 级），整帧实测收敛至 **`0.78–1.05 ms`**（目标守门 **`<= 1.15x` 全量原生 AOT**）。
- 无装箱跨层直调桥 `__tsfg_ub_*` 单次往返开销压至 **`~2 ns`**，跨层调用 `TsfgVal` 临时装箱分配计数 **`= 0`**。

## 2. 治理与跨子系统设计

1. **前置契约 ECP（两步合入）**：
   - 检查 `docs/proposals/` 下一个可用编号（当前最新为 `2026-0018`），新建并先合入 `Status: accepted` 的 ECP 提案覆盖 `.tmeta` `fnSemanticHash` 与 `__tsfg_ub_*` 导出符号契约变更；随后 PR 在描述单列 `ECP:` 行且不修改已接受 ECP 原文。
   - **严禁触碰 `TSFGR05B` 磁盘字节码格式与 `16B TsfgVal` 布局**。
2. **函数级归一化语义摘要（`fnSemanticHash`）**：
   - 在 `compiler/core-ir/` 对归一化 `HirFunction`（含其依赖的固定布局 `@value`/`@component` `layoutHash`）输出只读 64 位 `fnSemanticHash`（~200 行，零优化 Pass 改动），写入 `.tmeta` 与 AOT 符号描述符表。
3. **启动与热更自动分层绑定（`--hybrid-aot`）**：
   - 宿主静态链接（iOS/主机发行包）或动态加载上一次 AOT 模块后加载新版字节码 / `.tpak` 时，逐函数比对 `fnSemanticHash`：
     - 哈希未变函数保持 `FunctionCell` 指向原生 AOT 机器码（`1.00x` 原生速度）；
     - 哈希变化函数精准切换至 VM / `--stencil` / Tile-SIMD 执行。
4. **跨层无装箱 `__tsfg_ub_*` 直调桥**（`runtime/cross-tier/thunks.zig`、`aot-entry-emit.cpp`）：
   - 在现有 `HotValVmBridge` 旁路 `TsfgVal[64]` 装箱慢路径，为已知签名导出函数生成或复用签名分类轻量寄存器桥。
   - VM / `StencilCodeBuf` 直接传递 `&scalars[arg_base]` 与 16B 对齐 `&vregs[v_arg_base]` 定宽标量与向量指针直调原生 AOT 函数（严格区分同字节宽度的整型与浮点结构体 ABI，汲取 HybridCLR `MethodBridge` 踩坑经验）。

## 3. 任务清单

- [x] 起草并先合入扩展 `.tmeta` `fnSemanticHash` 的契约治理 ECP 文档（`Status: accepted`，`b5c13049fb540fccd2f09f9bfae4a4891645ef87`；`tsfg.tmeta` `1.4.0 -> 1.5.0` 与 `ADR-0030`，`e0a8ad4efeca2c4ddd7a231b29fb79b05f48225f`）。
- [x] 在 `compiler/core-ir/` 实现只读 64 位 `fnSemanticHash` 计算并写入 `.tmeta` 与 `tsfg_aot_fn_meta_table`（`5cd12c9a8c489cd7ee7bd39cebf09357707c1af3`，merge `6bb60b2122d34da86613a12997b67cdb43f1f7cb`）。
- [x] 实现 `TsfgUnboxedNativeFn` 与 `TsfgAotFnMetaEntry`（`48 B` 64 位 / `40 B` `wasm32`）零装箱直调桥（支持标量、`Vec2f` 内联、`Vec3f..Mat4f` `vregs[]` 16B 对齐槽、`CompactObj8` 与热宿主 `hot-dll` ABI 降级，`5cd12c9a` + `9f6af42a`）。
- [x] 扩展 `runtime/hot-reload/cross-tier.zig`、`runtime/c-abi/loader-abi.zig`、`runtime/vm/call-frames.zig`、`runtime/vm/stencil-x64.zig` 与 `tooling/tsfgc/cmd-compile-run.zig` 支持 `--hybrid-aot`/`--hybrid-lib`/`--hybrid-tmeta`/`--hybrid-base` 与 `--stencil` 实时差分分流（`9f6af42afbdb8736c7058457f10da3f29caa1e16`，merge `e46c19c66d6c7dcf690b508cbc697344bbb8ff8c`）。
- [x] 入库守门微基准 `tests/bench/native-extra/cross-tier-vec-pingpong.zig`（排除出 `eng/build-inputs.json`，`100,000` 次往返 `Vec3f`/`Quatf`/`CompactObj8*`）。
- [x] 完成 `95%` 未改 + `5%` 热改整帧集成基准与独立审验（`#676`）。

## 4. 验收门禁与实测结果

- [x] `eng/ecp-gate.mjs`：窗口 1（`6dd9c593..b5c13049`）与窗口 2（`b5c13049..e46c19c6`）均 `status="passed"`、`issues=[]`。
- [x] `95% 未改 + 5% 热改` 集成基准：`fullAotFrameMs = 98.9399 ms`、`hybrid95_5FrameMs = 105.4149 ms`、**`hybridToAotRatio = 1.0654x`**（`<= 1.15x`），`hybridAotKept = 19`、`hybridVmRouted = 1`、`hybridUnboxedCount = 19`，`vecStoreAllocsHybrid = 0`。
- [x] `cross-tier-vec-pingpong`：`bridgeOverheadNs = 8.113 ns`（`totalCallNs = 18.589 ns`、`directAotFnNs = 10.476 ns`，`9f6af42a` 自测 `8.432 ns`），`tsfgValBoxings = 0`，`vecStoreAllocsSteady = 0`，`vecStoreAllocsGc = 0`，`gcRelocations = 2`。
- [x] `fnSemanticHash` / 槽布局不匹配自动安全回退 VM 或 boxed 桥（单测与 `hot-dll` 实机 `passMat` 已覆盖）。
- [x] 全量门禁：`runtime` `1,852/1,852`、`tooling/tsfgc` `64/64`、`contract-compatibility-cli` `14/14`、`protocols-and-rf01` `6/6`、`tests/web/*.test.mjs` `24/24`、`hardening-and-release-gates` `6/6`、`workspace-policy-cli` `38/39`（`1` skip）；SDK 实机 `--hybrid-lib --hybrid-tmeta` 冒烟（`tsfg-runtime.exe` / `--stencil` / `tsfgc.exe`）全通过（`status="ok"`, `i32=60`, `aotKept=2`, `vmRouted=2`, `unboxedCount=1`）。
- [x] `TsfgUnboxedNativeFn` 与 `TsfgAotFnMetaEntry` ABI：
  - `TsfgUnboxedNativeFn`: `callconv(.c) i32 (eng: *anyopaque, scalars_base: ?[*]const u64, vregs_base: ?[*]const [4]f32, out_scalar: ?*u64, out_vreg: ?*align(16) [4]f32)`（`0` 成功，非 `0` 匹配 `TsfgEngine` trap/异常/fuel；`vregRetSlots in {0, 1, 4}`；`Vec2f` 内联 `64-bit`）。
  - `TsfgAotFnMetaEntry`: `semantic_hash@0`, `fn_index@8`, `scalar_arg_count@12`, `vreg_arg_count@14`, `vreg_ret_slots@16`, `flags@17`, `name@24`, `boxed_fn@32`, `unboxed_fn@40`（64 位 `48 B` / `wasm32` `40 B`）。
- [x] SDK 重打包：`<TSFG_BUILD_ROOT>/sdk/tsfg-sdk-windows-x64`（`74` 文件 / `109,730,745 B`，`sdkDigest: sha256:fbede49070717e48fdcd7212e9e61d96218ab100391d97fcbcce496d1dbf9c61`），`<TSFG_BUILD_ROOT>/sdk/tsfg-aot-toolchain-windows-x64`（`3,198` 文件 / `463,844,017 B`）；`mlir-sdk/bin`、`core-ir-unified/bin`、`runtime`、`runtime-release-fast`、`runtime-linux-x64-fast`、`tsfgc` 全部 `HASH_MISMATCH=0`。
