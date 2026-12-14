<!-- SPDX-License-Identifier: MIT -->

# Phase 6 — 三档 AOT 配置、`PatchRedirectTable` 与签名 `.tpak` 商业线上热更（`S11`、`S12`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：planned（前置依赖：Phase 2 `S3`、Phase 3 `S6`、Phase 5 `S10` + `ECP 2026-0013` & `ECP 2026-0014` `Status: accepted`）
涉及仓库：`tcfg`（`dev`）

## 1. 切片 `S11`：三档 AOT 构建配置与零锁 `PatchRedirectTable`（ECP-0013 `M4`）

- [ ] **中后端三档代码生成与 post-`SROA` 内联解锁（`include/tsfg_core_ir.h`、`compiler/core-ir/unified/aot/{aot-loop-simd,aot-shadow-frame,aot-llvm-emit}.cpp`、`tooling/tsfgc/{args-subcommands,aot-linker,workspace-build}.zig`）**：
  - 贯通 `--profile=dev-hotreload | release-patchable | release-lto`（保持 `debug` -> `dev-hotreload`、`release` -> `release-patchable` 兼容映射）：
    - **`dev-hotreload`**：全函数经由 `CrossTierRegistry` / `FunctionCell` 间接调用，保留任意内部/导出函数粒度开发期秒级热更；
    - **`release-patchable`**：模块内部非导出函数生成直接静态 `func::CallOp`，并在 `aot-loop-simd.cpp` 的 `SROA`/`Mem2Reg` 消除入口 `llvm.alloca` 之后运行 LLVM `ModuleInlinerPass`（解除当前 `TsfgFuncInlinerInterface` 对循环体内调用的内联封锁），同时在 `@system` 核函数与模块导出入口生成 64B 对齐的静态指针数组 **`PatchRedirectTable`**（单次内存指针加载 `table[slot_id](...)`，零 `AutoHashMap` 查找、零 `SpinLock` 租约）；
    - **`release-lto`**：全程序直接静态调用，非导出符号标记 `InternalLinkage` 执行跨函数内联、死代码消除与 LLD LTO，零跳板表开销。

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

1. **稳态损耗门禁**：`flagship-swarm-sim` 在 `release-patchable`（未挂载 `.tpak`）下的稳态单帧耗时相比 `release-lto` 损耗 **`<= 1.5%`**，且显著快于全间接 `dev-hotreload`。
2. **密码学防篡改与 Fuzz 门禁**：篡改 `.tpak` 头、签名、Manifest、字节码或 `.tmeta` 任意 1 字节，100% 被 `Ed25519.verifyStrict` / SHA-256 拦截；250+ 轮对抗性 `.tpak` 变异 Fuzz 0 崩溃、0 内存泄漏；旧 `patch_seq` 降级包 100% 被拦截。
3. **10,000 帧线上热修逐位等价门禁**：对 `release-patchable` 底包挂载纯字节码 `.tpak`（覆盖核心数学与 `@system` 热修逻辑）运行 `10,000` 帧，最终 `DynamicEcsWorld` 序列化快照与同源码重新全量编译的 `release-lto` 原生实例 **100% 逐字节一致**；注入热修 Trap 验证 `tsfg_engine_rollback_patch_package` 原子恢复至上一良态版本。
4. 全量门禁：`go test`、`runtime/` 与 `tooling/tsfgc/` `zig build test`、6 平台运行时矩阵、`tsfgc audit --sdk`、`tests/r00/{workspace-policy-cli,contract-compatibility-cli,ecp-gate}.test.mjs` 100% 全绿。
