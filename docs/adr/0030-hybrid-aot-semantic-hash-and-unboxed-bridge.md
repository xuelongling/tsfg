---
status: accepted
---

<!-- SPDX-License-Identifier: MIT -->

# 函数级归一化语义哈希混合 AOT 调度与无装箱跨层直调桥

Owner `@xuelongling` 于 2026-12-27 接受 [ECP 2026-0019](../proposals/2026-0019-hybrid-aot-fn-semantic-hash.md)（基线 `tcfg@6dd9c5934cad10f4eb00f94c1be8d82cefe81c94`），固化四项长期架构决策：

1. **可选 `functionHashes` 反射节仅扩展 `tsfg.tmeta`（`1.4.0 -> 1.5.0`），保持其余 11 个契约族不变**：
   - `contracts/tmeta.schema.json` 在 `optionalPayload` 中新增 `"functionHashes"`（`["coroutines","functionHashes"]`），新增 `functionHashLayout` 与 `limits.maxFunctionHashes = 65536`，并在 `reflectionDigestAlgorithm` 中纳入 `[functionHashes]`。
   - 每条记录包含必填字段 `fnIndex`（非负整数，模块内唯一，对齐 R05 字节码函数索引）、`name`（非空字符串）与 `semanticHash`（16 位小写十六进制字符串 `^[0-9a-f]{16}$`，编码 64 位归一化语义摘要），以及可选无装箱桥描述字段 `unboxedSymbol`（`__tsfg_ub_*` 符号名）、`scalarArgCount`（非负整数）、`vregArgCount`（非负整数）和 `vregRetSlots`（仅允许 `0`、`1`、`4`）。
   - `tsfg.r05-bytecode`（`3.1.0`）、`tsfg.hir`（`0.15.0`）、`tsfg.abi`（`1.4.0`）、磁盘 `TSFGR05B` 字节码编码、`include/tsfg_runtime.h` 装箱 C-ABI 与 16B `TsfgVal` 布局保持逐字节不变。

2. **归一化 `HirFunction` 64 位 `fnSemanticHash` 与传递性 `layoutHash` 依赖**：
   - `compiler/core-ir/` 对归一化后的 `HirFunction`（签名、归一化指令/操作数、字面量及所引用固定布局 `@value`/`@component` 的传递性 `layoutHash`）执行只读 64 位摘要计算，写入 `.tmeta` `functionHashes` 与 AOT 符号描述符表。
   - 哈希缺失、格式非法、重复 `fnIndex` 或与已加载 AOT 符号不匹配时一律 fail-closed，退回装箱适配或解释执行路径。

3. **逐函数差分 `--hybrid-aot` 调度**：
   - 启动或加载新版验证字节码模块 / 签名 `.tpak` 时，逐函数比对 `semanticHash`：未改函数在 `FunctionCell` 中保持指向原生 AOT 机器码，仅被修改的函数精准路由至 VM、`--stencil` 或 Tile-SIMD 执行。
   - 在禁止 `PROT_EXEC` 的平台（如 iOS 与主机）上，仅绑定预编译静态 AOT 函数与零 JIT VM / Tile-SIMD 执行路径。

4. **复用 `__tsfg_ub_*` 命名的无装箱跨层直调桥**：
   - `aot-entry-emit.cpp` 与 `runtime/cross-tier/thunks.zig` 沿用既有内部 `__tsfg_ub_*` 符号约定，旁路 `HotValVmBridge` 的 `TsfgVal[64]` 装箱慢路径，直接传递 `&scalars[arg_base]` 与 16B 对齐 `&vregs[v_arg_base]` 指针。
   - 桥接分发严格区分整型与浮点返回值以及 `vregRetSlots`（`0`/`1`/`4` 个 16B 向量槽），保留装箱 `TsfgHotNativeFn` 作为动态签名与失配兜底路径。

边界约束：本次契约窗口仅原子更新 `contracts/tmeta.schema.json`、`contracts/tmeta.md`、`contracts/registry.json` 与对应 JS/Zig/`tsfgc` 镜像及黄金夹具，保持其余 11 个注册契约族与 `contracts/traps.json` 逐字节不变。
