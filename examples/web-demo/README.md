<!-- SPDX-License-Identifier: MIT -->

# tsfg `wasm32-web` Interactive Workbench Demo

零打包工具、零 npm 依赖的浏览器交互工作台，直接加载仓库内 [`runtime/web/browser-loader.mjs`](../../runtime/web/browser-loader.mjs) 与编译出的 `wasm32-web` 双变体运行时（`single` / `shared`）。

## 快速启动

在 `tcfg` 仓库根目录执行：

```bash
node examples/web-demo/server.mjs
```

首次启动会自动编译 `single` 与 `shared` 运行时（已剥离调试段并生成 RFC 7932 确定性 `.wasm.br`）以及 `dylink.0` 原生热补丁到 `examples/web-demo/out/`（已由 `.gitignore` 的 `out/` 规则忽略），随后同时监听两个端口：

- **`http://127.0.0.1:4173/`**（附带 `COOP: same-origin` + `COEP: require-corp`）：`mode: "auto"` 自动命中 **`shared` 多线程模式**（Dedicated Engine Main Worker + SharedArrayBuffer Job Workers）。
- **`http://127.0.0.1:4174/`**（无隔离响应头）：同一页面自动回退到 **`single` 单线程模式**。

如需单独重编 Wasm 产物：

```bash
node examples/web-demo/build-assets.mjs --force
```

## 页面演练模块

1. **实时 ECS C-ABI 粒子场（Canvas 2D）**：直连 Wasm 导出的 `tsfg_ecs_*` 线性内存组件读写，60fps 渲染粒子并实时计算 `tsfg_ecs_world_digest` 世界摘要。
2. **SIMD128 ECS 波次压测与双模式一致性**：可调实体数、迭代步数与 Job Worker 数，支持一键对比 `shared` 与 `single` 的耗时与 SHA-256 逐位一致性。
3. **两级热更新演练**：
   - **Tier-1 `.tbc` 字节码热更**：浏览器端使用 Web Crypto 即时封装 SHA-256 封印的 `TSFGR05B v3` 模块并热替换。
   - **Tier-2 `dylink.0` 原生补丁热更**：切换 v1/v2/v3 原生 Wasm 补丁、验证 `__indirect_function_table` 槽位分配与 `reclaimEpoch` 槽位回收复用。
   - **小游戏受限模式模拟**：以 `allowDynamicNativeCode: false` 启动，演示原生补丁确定性拒绝（`CapabilityDenied / -100`）而 `.tbc` 仍正常执行。
4. **Fuel 预算、确定性 Trap 与 GC 诊断**：一键触发 `r01-t-fuel`、`r01-t-divide-zero`、`tsfg_web_gc_collect` 与 `getStats` 遥测。
