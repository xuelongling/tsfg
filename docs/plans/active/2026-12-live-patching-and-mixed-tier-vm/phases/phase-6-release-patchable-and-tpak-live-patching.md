<!-- SPDX-License-Identifier: MIT -->

# Phase 6 — 三档 AOT 配置、`PatchRedirectTable` 与签名 `.tpak` 商业线上热更（`S11`、`S12`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：in-progress（`S11` 已完成并通过全量验收；紧随落地 `S12`）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S11`：三档 AOT 构建配置与零锁 `PatchRedirectTable`（ECP-0013 `M4`，**Done**）

- [x] **中后端三档代码生成与 post-`SROA` 内联解锁（`include/tsfg_core_ir.h`、`compiler/core-ir/unified/aot/{aot-patch-redirect.{h,cpp},aot-loop-simd.{h,cpp},aot-dialect.h,aot-module-ctx.h,aot-control-exc.cpp,aot-shadow-frame.cpp,aot-llvm-emit.cpp}`、`compiler/core-ir/c-abi/{core-ir-context,aot-shim-emit}.cpp`、`tooling/tsfgc/{aot-profile,aot-linker,workspace-manifest,workspace-build,workspace-cache,args,args-subcommands}.zig`）**：
  - 贯通 `--profile` / `--aot-profile` = `dev-hotreload | release-patchable | release-lto`（兼容 `debug`/`release`）及 `tsfg.project.json` `"aotProfile"` 字段与 `.tsfg-cache/` 区分盐值（`aot-profile.zig` 173 LOC）。
  - 新建 `compiler/core-ir/unified/aot/aot-patch-redirect.{h,cpp}`（94 / 827 LOC，同步注册至 `sources.json` 与 `eng/build-inputs.json` 358 项）：
    - **`dev-hotreload`**：保留 `tsfg_rt_call_hot` 开发期逐函数秒级热更边界，零 `PatchRedirectTable`；
    - **`release-patchable`**：对纯标量无 GC 函数消除 1,600B 阴影帧，在 `SROA`/`Mem2Reg` 后运行自底向上多轮 LLVM 模块内联器（内联全部非导出内部辅助函数，并对 `tsfg_rt_get_trap`/`tsfg_rt_has_exc` 标注 `ReadOnly`/`NoUnwind`/`WillReturn` 触发死检查消除），同时在 `@system` 与导出边界生成 64B 对齐平铺 `tsfg_patch_redirect_table` / `tsfg_patch_redirect_descriptors`（导出 `*_ptr`/`*_len`/`set`/`reset_all`/`tsfg_aot_profile_id`，单次指针加载尾调，零锁零哈希）；
    - **`release-lto`**：非导出辅助函数标记 `InternalLinkage` 执行全量内联与死内部函数 DCE，零 `PatchRedirectTable` 符号。

## 2. 切片 `S12`：`tsfgc pack-patch`、`.tpak` `Ed25519` 冷态挂载与熔断回滚及契约/ADR 收口（ECP-0013 `M4`）

- [ ] **`.tpak` 打包与离线签名 CLI（`tooling/tsfgc/cmd-tpak.zig`）**：
  - 实现 `tsfgc pack-patch --base-tmeta <shipped.tmeta> --signing-key <ed25519.key> [--platform pc|android|ios|console] -o <patch.tpak>`（及 `tsfgc tpak keygen|verify`）：
    - 封装 `TpakHeader (64 B, "TPAK")`、`SignatureBlock (64 B Ed25519)`、`PatchManifest`（`base_abi_hash`、最低 `TSFG_RUNTIME_ABI_VERSION`、单调 `patch_seq`、模块拓扑表、`slot_id -> fn_id` 路由表与各段 SHA-256）、`BytecodeSection`（经 Phase 5 PGO + `vcol_*` 优化的 `TSFGR05B`）与 `MetadataSection`（`.tmeta`）；
    - `--platform ios|console` 硬禁止写入 `SignedNativeSection`。
- [ ] **冷态 fail-closed 挂载与双槽熔断回滚（`runtime/hot-reload/tpak-loader.zig`、`runtime/c-abi/hot-reload-abi.zig`、`include/tsfg_runtime.h`）**：
  - 实现 `tsfg_engine_mount_patch_package(eng, tpak_bytes, tpak_len, ed25519_pubkey)` 与 `tsfg_engine_rollback_patch_package(eng)`：
    1. 严格限制在 `DynamicEcsWorld` 存活实体创建前（启动/登录大厅冷态）调用；
    2. 按 **"头与偏移边界检查 -> Zig 标准库 `std.crypto.sign.Ed25519.Signature.verifyStrict` 验签 -> `base_abi_hash` 精确匹配与 `patch_seq` 防降级校验 -> 各段 SHA-256 校验 -> 全量 `verifyAndPredecode` 静态验证"** 顺序执行，任一步失败 100% 拒绝且零状态残留；
    3. 验证通过后将 `PatchManifest` 中被热修入口在 `PatchRedirectTable` 中的函数指针原子改写至 Phase 2 `aot_to_vm_thunk`（开放平台附带已验签原生段时指向对应原生符号）；
    4. 维护 `active_tpak` 与 `last_known_good_tpak` 双槽及崩溃哨兵：新补丁首次进世界若触发未捕获 `TsfgTrapCode`，可一键原子回退至 `last_known_good_tpak` 或纯净底包 AOT。
  - 收敛严格确定性超越数学函数（`sin/cos/atan2/pow/sqrt`）至 `runtime/core/numeric-ops.zig` 纯软件确定性实现，为 iOS（`.tpak` 字节码态）与 PC/Android（AOT 原生态）跨端帧同步兜底。
- [ ] **契约注册表、SDK 审计与 ADR 归档（`contracts/`、`runtime/identity.zig`、`docs/adr/`、`docs/*/README.md`）**：
  - 分两个独立提交/PR 分别引用已批 `ECP 2026-0013` 与 `ECP 2026-0014`（遵守 `ecp-gate.mjs` 单 PR 单 `ECP:` 引用规则），完成 `contracts/registry.json` RFC 8785 JCS 哈希与 `CURRENT_CONTRACT_SET_ID` 同步、新增双 ADR、重打并审计轻量 Linux/Windows SDK（`< 30 MB`，`tsfgc audit --sdk` 0 违规），刷新 `docs/tsfg-architecture.md` 与 `compiler/runtime/tooling` `README.md` 代码地图后将本专项 `git mv` 归档至 `docs/plans/archive/`。

## 3. 验收门禁

1. [x] **稳态损耗门禁**（`tests/aot/s11-aot-profiles.test.mjs` `4/4` pass）：
   - S11.1 LLVM IR 与元数据审计：严格无 FMA / 无 fast-math，`release-patchable` 全部内部辅助函数内联且 `tsfg_hot_runSim` 仅单条 64B `PatchRedirectTable` 加载尾调，`release-lto` 完成内部化与死函数消除；
   - S11.2 实时 C-ABI `PatchRedirectTable` 64B 对齐校验、越界 `-1`、原子切槽（`41.5 -> 777.5`）与 `reset_all` 回滚（`777.5 -> 41.5`）全绿；
   - S11.3 工作区 `tsfg.project.json` `aotProfile` 解析与 `.tsfg-cache/` 键隔离全绿；
   - S11.4 独立可执行文件三档 `f32Bits`/`fuelConsumed` 逐位一致；同进程 `hot-so` 7 轮交替稳态基准：`release-patchable` `250,111 ns/iter` vs `release-lto` `253,768 ns/iter`（差值 **`-1.441% <= 1.5%`**），较 `dev-hotreload` `8,396,672 ns/iter` 提速 **`33.57x`**；全部 S11 生产文件 `<= 1,075` LOC。
2. [ ] **密码学防篡改与 Fuzz 门禁**：篡改 `.tpak` 头、签名、Manifest、字节码或 `.tmeta` 任意 1 字节，100% 被 `Ed25519.verifyStrict` / SHA-256 拦截；250+ 轮对抗性 `.tpak` 变异 Fuzz 0 崩溃、0 内存泄漏；旧 `patch_seq` 降级包 100% 被拦截。
3. [ ] **10,000 帧线上热修逐位等价门禁**：对 `release-patchable` 底包挂载纯字节码 `.tpak`（覆盖核心数学与 `@system` 热修逻辑）运行 `10,000` 帧，最终 `DynamicEcsWorld` 序列化快照与同源码重新全量编译的 `release-lto` 原生实例 **100% 逐字节一致**；注入热修 Trap 验证 `tsfg_engine_rollback_patch_package` 原子恢复至上一良态版本。
4. [ ] 全量门禁：`go test`、`runtime/` 与 `tooling/tsfgc/` `zig build test`、6 平台运行时矩阵、`tsfgc audit --sdk`、`tests/r00/{workspace-policy-cli,contract-compatibility-cli,ecp-gate}.test.mjs` 100% 全绿。
