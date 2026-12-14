<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — 统一零拷贝跨层底座与首版 `.tpkg` / `@interpreted` 混合执行（`S3`、`S4`）

所属专项：[plan.md](../plan.md) | 进度看板：[progress.md](../progress.md) | 权威规格：[docs/spec/live-patching-vm-pgo-and-mixed-tier-execution.md](../../../../spec/live-patching-vm-pgo-and-mixed-tier-execution.md)
状态：planned（前置依赖：Phase 1 `S2`）
涉及仓库：`tcfg`（`dev`）、`typescript`（`dev`）

## 1. 切片 `S3`：`runtime/cross-tier/` 统一槽位、统一模块全局区与零拷贝跳板（`ECP: none`）

- [ ] **引擎级 `CrossTierRegistry` 与 `ModuleGlobalBlock`（`runtime/cross-tier/registry.zig`、`runtime/c-abi/{engine,loader-abi,collections}.zig`、`compiler/core-ir/c-abi/aot-shim-emit.cpp`）**：
  - 将跨层调用基础设施从 `HotReloadRuntime.attached_vm` 下沉为 `TsfgEngine` 一级子系统 `CrossTierRegistry`。
  - 为每个载入 `TsfgEngine` 的模块（静态 AOT `.obj`、动态 `hot-dll`/`hot-so`、`.tbc` `TsfgModule`）分配全局唯一 `[cell_base, cell_base + fn_count)` 槽位区间与独立 `ModuleGlobalBlock`（AOT shim 新增 `tsfg_hot_bind_global_base` 绑定 `g_global_base_offset`，修复多 `hot-dll` 全局槽位 `0..M-1` 冲突与 VM/AOT 全局状态分裂；VM `OP_MAKE_CLOSURE` 写入 `cell_base + local_fn_idx`，修复 VM 闭包传入 AOT `call_indirect` 报 `TRAP_INVALID_HANDLE`）。
  - 统一 `tsfg_rt_alloc_obj` 对 `@value` / tuple / struct 字面量设置 `.value_box` 对象标记，确保跨层值拷贝语义与 VM `OP_NEW_OBJ` / `OP_CLONE_OBJ` 100% 同构。
- [ ] **共享 `GenGc` / `ValueArena` 零拷贝跳板（`runtime/cross-tier/thunks.zig`）**：
  - `aot_to_vm_thunk`（符合 `TsfgHotNativeFn` C-ABI）：在三平面 `VmRegFile` 上直接开帧写入标量与 `*GcObject` 指针（零 UTF-16 字符串复制、零数组/Span/结构体拷贝）；当目标 `VerifiedFunction` 需要词法环境（`param_count == argc + 1`）时将 `env_obj` 置于 `r0`，用户参数置于 `r1..r(argc)`；双向同步 `eng.aot.fuel <-> vm_inst.fuel`，桥接受管异常与跨 Tier 混合 `TsfgTrapInfo` 栈帧。
  - `vm_to_aot_thunk`：按目标 AOT 函数静态环境需求剥离或透传 `env_obj`，以 `LocalRootSliceHook` 锚定栈上 `TsfgVal` 参数切片防年轻代移动 GC 悬空，O(1) 直调原生函数并写回调用方三平面目标寄存器。

## 2. 切片 `S4`：`@interpreted` 语言标记与 `.tpkg` `executionTier` 首版混跑（ECP-0014 `N2`）

- [ ] **Go 前端与标准库前奏（`typescript` + `tcfg/compiler/stdlib/tsfg-prelude.d.ts`）**：
  - 在 `tcfg/compiler/stdlib/tsfg-prelude.d.ts` 与 `typescript/tsc/internal/tsfg/prelude/prelude.go` 同步声明 `interpreted(options?: { readonly reason?: string; readonly allowInHotLoop?: boolean })`。
  - 在 `typescript/tsc/internal/compiler/program.go:2245`（`IsOwnedTsfgFunctionDecorator`）与 `tsc/internal/checker/grammarchecks.go` 放行顶层函数/方法 `@interpreted`（含无参与带配置对象调用形式）。
  - 在 `tsc/internal/tsfg/hir/{diagnostics,effect_guards,module_graph,layout_class,monomorphize}.go` 与 `lsp/` 实现静态门禁：
    - 与 `@gpu_kernel` 共存直接报错 `TSFG-ERR-CONFLICTING-TIER`；
    - 未显式声明 `allowInHotLoop: true` 且被 AOT 层 `@system` 或 `@no_gc` 循环体直接/间接调用时发出 `TSFG-WARN-HOT-TIER-CROSSING`；
    - 写入 `Function.Markers`（`"interpreted"` / `"interpreted:allow_hot_loop"`），经现有 `TSFGHIR2` `SECT_STR_REFS` 无缝序列化。
- [ ] **`.tpkg` 包级 `executionTier`、Caller-Tier 泛型单态化与首版混合打包（`compiler/core-ir/`、`tooling/tsfgc/{pkg-manager,pkg-deps,workspace-build,aot-linker}.zig`）**：
  - 在 `tsfg.project.json` 与 `.tpkg` 支持 `"executionTier": "aot" | "vm"`（默认 `"aot"`；若扩展 `contracts/package.schema.json`，须在 `@ifeuille` 签批 `ECP 2026-0014` 为 `Status: accepted` 后提交契约更新）。
  - 实现 **Caller-Tier Monomorphization**：`"aot"` 包实例化来自 `"vm"` `.tpkg` 包且未带 `@interpreted` 的纯泛型模板时，跟随调用方在 AOT 侧生成原生特化代码；非泛型 `"vm"` 包函数与 `@interpreted` 函数跳过 LLVM 机器码发射，生成 `aot_to_vm_thunk` 原生符号桩并将预验证 `.tbc` + `.tmeta` 聚合嵌入主构建产物，引擎初始化时一次性预解码绑定。

## 3. 验收门禁

1. `typescript`：`go vet ./cmd/tsfg-frontend/... ./internal/tsfg/...` 与 `go test -count=1 -race ./cmd/tsfg-frontend/... ./internal/tsfg/...` 全绿（覆盖 `@interpreted`、`TSFG-ERR-CONFLICTING-TIER`、`TSFG-WARN-HOT-TIER-CROSSING`、`TSFGHIR2` 往返与 LSP Hover/CodeLens）。
2. `tcfg`：新增跨层混跑端到端测试套件（`AOT .tpkg -> VM .tpkg -> AOT .tpkg` 三层交替递归互调，参数覆盖 `@value` 结构体、`Span<f32>`、紧凑 `Array<u8>`、`Handle<T>`、带捕获闭包、WTF-8 字符串与受管异常穿透），在每帧强制触发 `GenGc.collectMinor`（64+ 轮移动 GC）压力下 0 内存错误、0 泄漏，且计算 CRC32 与全 AOT 构建 100% 逐位一致。
3. 所有触达 `.go` 文件 `<= 1,500` LOC、`tcfg` 生产文件 `<= 1,200` LOC，`r00` 策略与契约门禁 0 错误。
