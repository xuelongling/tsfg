<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — 统一零拷贝跨层底座与首版 `.tpkg` / `@interpreted` 混合执行（`S3`、`S4`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：done（`S3` + `S4` 双仓全量完成并通过所有单测、E2E 与 R00 门禁验收）
涉及仓库：`tcfg`（`dev`）、`typescript`（`dev`，`34c2fa539f9c73b92f3bc8afa3f442e7a985566e`）

## 1. 切片 `S3`：`runtime/cross-tier/` 统一槽位、统一模块全局区与零拷贝跳板（`ECP: none`，**Done**）

- [x] **引擎级 `CrossTierRegistry` 与 `ModuleGlobalBlock`（`runtime/cross-tier/{module-globals,registry}.zig`、`runtime/c-abi/{engine,loader-abi,collections}.zig`、`runtime/vm/{interpreter,dispatch-objects}.zig`、`compiler/core-ir/c-abi/aot-shim-emit.cpp`）**：
  - 将跨层调用基础设施从 `HotReloadRuntime.attached_vm` 下沉为 `TsfgEngine` 一级子系统 `cross_tier: CrossTierRegistry`（`runtime/cross-tier/registry.zig` 441 LOC）。
  - 新建 `runtime/cross-tier/module-globals.zig`（305 LOC）：以 `(block_idx << 16) | local_slot` 编码为每个载入 `TsfgEngine` 的静态 AOT、动态 `hot-dll`/`hot-so` 与 `.tbc` 模块分配隔离的 GC 根托管 `ModuleGlobalBlock` 与单调不重叠 `cell_base`（`0x2000_0000+` AOT、`0x3000_0000+` VM、`0x1000_0000+` 动态槽位），同逻辑模块 AOT 与伴生 VM 共享唯一 `ModuleGlobalBlock` 与 `cell_base`；AOT shim 发射 `tsfg_hot_bind_global_base`、`tsfg_rt_global_get`/`set` 偏移跳板与伴生字节码导出 `tsfg_hot_companion_bytecode_ptr`/`len`；VM `OP_MAKE_CLOSURE` / `OP_CALL_INDIRECT` 接入引擎级 `cell_id` 解析，根治多 `hot-dll` 全局槽位 0 冲突与 VM 闭包跨层 `TRAP_INVALID_HANDLE`。
  - 统一 `tsfg_rt_alloc_obj` 解码 `VALUE_BOX_TYPE_ID_FLAG`（bit 63）设置 `.value_box` 对象标记，`compiler/core-ir/unified/aot/aot-object-alloc.cpp`（299 LOC）对 `@value` / struct / tuple 分配与克隆打标，确保跨层值语义与 VM `OP_NEW_OBJ` / `OP_CLONE_OBJ` 100% 同构。
- [x] **共享 `GenGc` / `ValueArena` 零拷贝跳板（`runtime/cross-tier/thunks.zig`，521 LOC）**：
  - `aotToVmThunk` / `invokeCrossTierCellFromAot`：在三平面 `VmRegFile` 上直接传递标量与 `*GcObject` 指针（零字符串/数组/Span/结构体拷贝），自动处理词法环境 `env_obj <-> r0` 对齐、共享语义燃料 `eng.aot.fuel <-> vm_inst.fuel`、合并调用深度上限与双向异常/Trap 传播。
  - `vmToAotThunk` / `vmToVmThunk`：以 `LocalRootSliceHook` / `RootedArgs` 锚定栈上参数与返回值防移动 GC 悬空，直调目标函数并写回三平面目标寄存器。

## 2. 切片 `S4`：`@interpreted` 语言标记与 `.tpkg` `executionTier` 首版混跑（ECP-0014 `N2`，**Done**）

- [x] **Go 前端与标准库前奏（`typescript` `34c2fa539f9c73b92f3bc8afa3f442e7a985566e` + `compiler/stdlib/tsfg-prelude.d.ts`）**：
  - 在 `compiler/stdlib/tsfg-prelude.d.ts`（435 LOC）与 `typescript/tsc/internal/tsfg/prelude/prelude.go` 同步声明 `interpreted(options?: { readonly reason?: string; readonly allowInHotLoop?: boolean })`。
  - 在 `typescript` 前端实现 `@interpreted` 装饰器白名单、`Function.Markers`（`["interpreted"]` / `["interpreted", "interpreted:allow_hot_loop"]`）经 `TSFGHIR2` `SECT_STR_REFS` 无损往返、`TSFG-ERR-CONFLICTING-TIER` 与 `TSFG-WARN-HOT-TIER-CROSSING` 编译期诊断及 LSP Hover/CodeLens/Completion 支持。
- [x] **`.tpkg` 包级 `executionTier`、Caller-Tier 泛型单态化与首版混合打包（`compiler/core-ir/`、`tooling/tsfgc/{pkg-manager,workspace-manifest,workspace-cache,workspace-build,aot-linker}.zig`）**：
  - 在 `tsfg.project.json` 与 `.tpkg` 支持 `"executionTier": "aot" | "vm"`（非法值报错 `r12-execution-tier-invalid`），`sealTpkgFullAlloc` / `loadAndVerifyTpkg` / `inspectTpkgAlloc` 完整封包校验；`"vm"` 包在 `--aot` 工作区下仅产出 `.tbc` + `.tpkg` 且不强制生成原生产物。
  - 在 Core IR (`isFunctionVmTier`) 实现 **Caller-Tier Monomorphization**：`"aot"` 包实例化来自 `"vm"` `.tpkg` 且无 `@interpreted` 的泛型模板在 AOT 原生编译；`@interpreted` 函数（含嵌套闭包与 `@interpreted` 泛型）及 `"vm"` 包非泛型函数跳过原生函数体发射，改为薄 AOT 跨层桩 (`TsfgCallHotOp`) + 内嵌伴生 `.tbc` 字节码并在引擎加载时自动绑定。
  - 同步将 `compiler/core-ir/unified/aot/aot-object-alloc.cpp` 与 `runtime/cross-tier/{module-globals,registry,thunks}.zig` 注册至 `eng/build-inputs.json`（344 项）。

## 3. 验收门禁（Phase 2 全量通过）

1. [x] **`typescript` 前端验证**（`34c2fa539f9c73b92f3bc8afa3f442e7a985566e`）：`go vet` 与 `go test -p 1 -count=1 -race ./internal/tsfg/... ./cmd/tsfg-frontend/...` 11/11 包全绿，且 `tsfg-frontend` 已重建同步。
2. [x] **`tcfg` 跨层与混合打包全量验证**：
   - Core IR CMake `-j1`：`39/39` 编译通过（含 `aot-object-alloc.cpp.o`），`libtsfg_core_ir.so` 与 `tsfg-core-ir` 已同步。
   - `runtime/` `zig build test -j1`：**`460/460` pass**（`17/17` steps，其中 `test-cross-tier` `84/84` pass，含 64 轮移动 GC `AOT -> VM -> AOT` 全类型零拷贝压测、多模块 `ModuleGlobalBlock` 隔离与共享、跨层闭包与双向异常/`r01-t-fuel` 穿透）。
   - `tooling/tsfgc/` `zig build test -j1`：**`29/29` pass**（含 `tests-mixed-tier.zig` 5 项单测），ReleaseSafe `tsfgc` 构建通过。
   - `node --test tests/cross-tier/mixed-tier-e2e.test.mjs`：**`3/3` pass**（E2E 1 `@interpreted` 混合 AOT exe 与纯 VM 逐位一致及 `TSFG-ERR-CONFLICTING-TIER` 拦截；E2E 2 `executionTier:vm` + `executionTier:aot` `.tpkg` 工作区、Caller-Tier 泛型单态化与 `r12-execution-tier-invalid` 拦截；E2E 3 单 `TsfgEngine` 双 `hot-so` 全局槽位 0 隔离 + 内嵌伴生 VM C 宿主实测）。
3. [x] **文件行数与源策略门禁**：全部 `tcfg` 触达生产文件 `<= 1,095` LOC（最大 `interpreter.zig` 1,095、`aot-expr-ops.cpp` 1,094），测试文件 `<= 1,170` LOC；`eng/build-source-policy.mjs`、`eng/ecp-gate.mjs` 与 `r00` 策略套件 0 错误。
