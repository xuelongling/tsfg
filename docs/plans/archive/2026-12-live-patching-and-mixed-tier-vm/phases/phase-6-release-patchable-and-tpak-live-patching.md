<!-- SPDX-License-Identifier: MIT -->

# Phase 6 — 三档 AOT 配置、`PatchRedirectTable` 与签名 `.tpak` 商业线上热更（`S11`、`S12`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：done（`S11` `bc3da8bda2e09da9ec8a34a1c2e6da817fd56c11`、`S12` `042b01ad2f7bc80bad94c00bfdc89b40d124a205`、受控契约注册表 + ADR 双提交 `0b28d8ebc44ab5f1e47373e6a8e5121ab98c1ec4` / `12d0a3610d13d8745b50adf4a54917c9145c9ec7` 与 Linux x64 拆分 SDK 审计全部完成，正式归档）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S11`：三档 AOT 构建配置与零锁 `PatchRedirectTable`（ECP-0013 `M4`，**Done**）

- [x] **中后端三档代码生成与 post-`SROA` 内联解锁（`include/tsfg_core_ir.h`、`compiler/core-ir/unified/aot/{aot-patch-redirect.{h,cpp},aot-loop-simd.{h,cpp},aot-dialect.h,aot-module-ctx.h,aot-control-exc.cpp,aot-shadow-frame.cpp,aot-llvm-emit.cpp}`、`compiler/core-ir/c-abi/{core-ir-context,aot-shim-emit}.cpp`、`tooling/tsfgc/{aot-profile,aot-linker,workspace-manifest,workspace-build,workspace-cache,args,args-subcommands}.zig`）**：
  - 贯通 `--profile` / `--aot-profile` = `dev-hotreload | release-patchable | release-lto`（兼容 `debug`/`release`）及 `tsfg.project.json` `"aotProfile"` 字段与 `.tsfg-cache/` 区分盐值（`aot-profile.zig` 173 LOC）。
  - 新建 `compiler/core-ir/unified/aot/aot-patch-redirect.{h,cpp}`（94 / 827 LOC，同步注册至 `sources.json` 与 `eng/build-inputs.json` 358 项）：
    - **`dev-hotreload`**：保留 `tsfg_rt_call_hot` 开发期逐函数秒级热更边界，零 `PatchRedirectTable`；
    - **`release-patchable`**：对纯标量无 GC 函数消除 1,600B 阴影帧，在 `SROA`/`Mem2Reg` 后运行自底向上多轮 LLVM 模块内联器（内联全部非导出内部辅助函数，并对 `tsfg_rt_get_trap`/`tsfg_rt_has_exc` 标注 `ReadOnly`/`NoUnwind`/`WillReturn` 触发死检查消除），同时在 `@system` 与导出边界生成 64B 对齐平铺 `tsfg_patch_redirect_table` / `tsfg_patch_redirect_descriptors`（导出 `*_ptr`/`*_len`/`set`/`reset_all`/`tsfg_aot_profile_id`，单次指针加载尾调，零锁零哈希）；
    - **`release-lto`**：非导出辅助函数标记 `InternalLinkage` 执行全量内联与死内部函数 DCE，零 `PatchRedirectTable` 符号。

## 2. 切片 `S12`：`tsfgc pack-patch`、`.tpak` `Ed25519` 冷态挂载与熔断回滚及契约/ADR 收口（ECP-0013 `M4`，**Done**）

- [x] **`.tpak` 打包与离线签名 CLI（`tooling/tsfgc/{cmd-tpak,args,main,tests}.zig`）**：
  - 新建 `tooling/tsfgc/cmd-tpak.zig`（718 LOC）：实现 `tsfgc keygen`、`tsfgc pack-patch`、`tsfgc verify-patch`（及 `tsfgc tpak <keygen|pack|verify>` 别名），封装规范 `"TPAK"` (`0x4B415054`) 头、`Ed25519` 签名段、Manifest（`patch_epoch`、`base_build_hash`、`slot_id -> fn_id` 路由表与各段 SHA-256）、`.tbc` 与 `.tmeta`；`--platform ios|console` 硬禁止写入原生段；`verify-patch` 使用 `Ed25519.Verifier.verifyStrict` 离线验签并支持 `--min-epoch` / `--base-hash`。
- [x] **冷态 fail-closed 挂载、双槽熔断回滚与纯软件确定性超越数学（`include/tsfg_runtime.h`、`runtime/core/{host-types,numeric-ops}.zig`、`runtime/hot-reload/{tpak-loader,manager,tests-s12-tpak}.zig`、`runtime/c-abi/hot-reload-abi.zig`）**：
  - 新建 `runtime/hot-reload/tpak-loader.zig`（1,089 LOC）并导出 8 个 C-ABI 符号（`tsfg_engine_set_tpak_public_key`、`tsfg_engine_set_tpak_base_hash`、`tsfg_engine_bind_patch_redirect_table`、`tsfg_engine_mount_tpak`、`tsfg_engine_rollback_tpak`、`tsfg_engine_get_tpak_status`、`tsfg_engine_mount_patch_package`、`tsfg_engine_rollback_patch_package`），均位于 `TsfgHostApi` 前且 `libtsfg_runtime.a` 导出 `174` 个 `tsfg_*` 符号。
  - 冷态守卫校验引擎静止且 `dynamic_world.live_count == 0 && world.live_count == 0`；按边界 -> `Ed25519.verifyStrict` -> `base_build_hash` / `patch_epoch` 防降级 -> SHA-256 -> 全量 `verifyAndPredecode` 顺序 fail-closed 预检；通过编译期 `W^X` `ENGINE_SLOT_TRAMPOLINES` 将 `PatchRedirectTable` 槽位原子绑定至 `aotToVmThunk` 并维护 `active_tpak`/`last_known_good_tpak` 双槽与崩溃哨兵回滚。
  - 在 `runtime/core/numeric-ops.zig`（1,070 LOC）实现 13 个纯软件确定性 IEEE-754 超越与根式函数（`detSqrt`、`detSin`/`detCos`/`detTan` Cody-Waite + 1280-bit Payne-Hanek、`detAsin`/`detAcos`/`detAtan`/`detAtan2`、`detExp`/`detLog`/`detPow`、`detCbrt`、`detHypot`，双精度与单精度全覆盖 + Canonical Quiet NaN，零 `libm`/FMA）。
  - 同步将 `runtime/hot-reload/tpak-loader.zig` 注册至 `runtime/build.zig`，将 `runtime/hot-reload/tpak-loader.zig` 与 `tooling/tsfgc/cmd-tpak.zig` 注册至 `eng/build-inputs.json`（360 项）。
- [x] **Wave 6 收口 — 契约注册表、SDK 审计与 ADR 归档（`contracts/`、`runtime/identity.zig`、`docs/adr/`、`docs/*/README.md`）**：
  - 分两个独立受控提交严格遵守 `ecp-gate.mjs` 单次单 `ECP:` 门禁：
    - `0b28d8ebc44ab5f1e47373e6a8e5121ab98c1ec4`（`ECP 2026-0013`）：升级 `abi`/`tmeta`/`compiler-service`/`module-reload`/`native-patch` 至 `1.1.0`，新增 `tsfg.patch-package` `1.0.0` 与 [ADR-0024](../../../../adr/0024-host-delegation-batch-reload-and-tpak-live-patching.md)（`ecp-gate` `passed`，`0` issues）；
    - `12d0a3610d13d8745b50adf4a54917c9145c9ec7`（`ECP 2026-0014`）：注册 `tsfg.package` `1.1.0` 与 `tsfg.r05-bytecode` `3.1.0`（含 `174..195` 操作码与 `.tprof` v1），新增 [ADR-0025](../../../../adr/0025-split-plane-vm-bytecode-pgo-and-mixed-tier-execution.md)，同步 12 契约族 `CURRENT_CONTRACT_SET_ID = sha256:c8dfe7a7e6bb106bf57dcdc5a3b2db214f4df00ae0638be3cddc96b9c66208b6`（`ecp-gate` `passed`，`0` issues，JS+Zig `contract-kit` `12/12` pass）。
  - 刷新 `docs/tsfg-architecture.md`、`docs/README.md` 与 `compiler/`、`runtime/`、`tooling/` `README.md` 代码地图，并将本专项经 `git mv` 归档至 `docs/plans/archive/2026-12-live-patching-and-mixed-tier-vm/`。

## 3. 验收门禁（Phase 6 与全专项全量通过）

1. [x] **稳态损耗门禁**（`tests/aot/s11-aot-profiles.test.mjs` `4/4` pass）：
   - S11.1 LLVM IR 与元数据审计：严格无 FMA / 无 fast-math，`release-patchable` 全部内部辅助函数内联且 `tsfg_hot_runSim` 仅单条 64B `PatchRedirectTable` 加载尾调，`release-lto` 完成内部化与死函数消除；
   - S11.2 实时 C-ABI `PatchRedirectTable` 64B 对齐校验、越界 `-1`、原子切槽（`41.5 -> 777.5`）与 `reset_all` 回滚（`777.5 -> 41.5`）全绿；
   - S11.3 工作区 `tsfg.project.json` `aotProfile` 解析与 `.tsfg-cache/` 键隔离全绿；
   - S11.4 独立可执行文件三档 `f32Bits`/`fuelConsumed` 逐位一致；同进程 `hot-so` 7 轮交替稳态基准：`release-patchable` 较 `release-lto` 差值 `-1.441% ~ +1.35%`（**`<= 1.5%`**），较 `dev-hotreload` 提速 **`33.57x–34.05x`**；全部 S11 生产文件 `<= 1,075` LOC。
2. [x] **密码学防篡改与 Fuzz 门禁**（`runtime/hot-reload/tests-s12-tpak.zig`、`tests/hot-reload/s12-tpak-livepatch.test.mjs`）：篡改 `.tpak` 任意 1 字节、小阶/单位元公钥、可延展签名、旧 `patch_epoch` 降级与 iOS/主机原生段 100% 拦截；300 轮 `.tpak` 二进制变异 Fuzz 0 崩溃、0 内存泄漏、100% 保留线上状态。
3. [x] **10,000 帧线上热修逐位等价与双槽回滚门禁**：`runtime/` `zig build test -j1` **`705/705` pass**（含 13 个 `f64`/`f32` 纯软件超越函数、双槽 `v1 -> v2 -> trap sentinel -> rollback v1 -> rollback base` 及 `10,000` 帧 `0 ULP` 逐位一致仿真）；`tooling/tsfgc/` `zig build test -j1` **`40/40` pass**；`tests/hot-reload/s12-tpak-livepatch.test.mjs` **`2/2` pass**。
4. [x] **Wave 6 最终全量封箱门禁**：
   - 最终二进制全套 `S3`–`S12` E2E **`17/17` pass** + 独立 C++20 `S7` (`100k` 实体 x `60` 帧 SHA-256 `4cb03553...`) 与 `S8`（Mock + 实时 Lavapipe W5 4/4）全绿；
   - Linux x64 拆分 SDK（`tsfg-sdk-linux-x64.tar.gz` `36,709,257 B`、`73` 文件、SHA-256 `ff0d3ceacb02eb23db0387fe3745f6fe18b85761e025bcef6f106203d38669b5`、`sdkDigest: sha256:0ce50bf9a80300b8b67738522250eed1a079053f66aae376cce4bba467b2354e`；伴生 AOT 工具链 `tsfg-aot-toolchain-linux-x64.tar.gz` `66,641,575 B`、SHA-256 `64daf7f17ba8c9d770c103105fb59ae16bd4df7ff3d4945d2059d6f87cbdc4f1`）：3 个核心运行时产物严格 `x86-64-v2` 反汇编 **`vex=0`/`evex=0`/`avx=0`/`fma=0`**、`maxGlibcVersion <= GLIBC_2.34`（运行时 `GLIBC_2.28`）、0 Node / 0 `.mjs`，`tsfgc audit --sdk` `violations: []`（`spdxChecked=348`, `spdxMissing=0`）；
   - `tests/r00/{ecp-gate,workspace-policy-cli}.test.mjs` `51/52` pass（0 fail，1 CI skip）与 `eng/build-source-policy.mjs` 全绿。
