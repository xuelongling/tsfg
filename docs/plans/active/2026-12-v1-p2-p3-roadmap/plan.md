<!-- SPDX-License-Identifier: MIT -->

# tsfg v1.0.0 生产化收口与零拷贝 FFI 演进方案（P2 + P3）

- **专项代号**：`2026-12-v1-p2-p3-roadmap`
- **基线版本**：`tsfg v1.0.0-rc.3`（`tcfg` `dev` `88c6114`，`typescript` `dev` `e1c870e8de`）
- **协同设计**：对应下游宿主 `dong` 方案文档 `docs/developer/design/dong-tsfg-roadmap-p1-p3.md`（Priority 2 与 Priority 3）

## 1. 目标与边界

围绕 `tsfg` 迈向 `v1.0.0` 正式版及下游实时渲染引擎（`dong` 与 Godot 4 集成）的深度嵌入诉求，分两个连续阶段实施：

1. **Phase 1（对应全局 Priority 2 — `v1.0.0` 生产化收口）**：
   - `tsfgc build` 项目清单增量编译、单次前端双产物输出（`--emit tbc,hot-dll|hot-so`）与 `--watch --json-events` 热更事件流；
   - Binary SDK 拆包瘦身（轻量 `tsfg-sdk` vs 可选 `tsfg-aot-toolchain`）、多平台矩阵（`windows-x64`、`linux-x64`、`linux-arm64`、`macos-arm64` + 移动端交叉 `libtsfg_runtime.a`）与原生构建包描述（`tsfgConfig.cmake`、`tsfg.pc`、`zig/tsfg_sdk.zig`、`SHA256SUMS.txt`）；
   - 调试与可观测性闭环：`TSFGR05B` 可选源码行号调试段、`TsfgTrapInfo` 真实 `file/line/column` 与调用栈帧、`tsfg_engine_set_log_callback`、`tsfg_engine_get_stats`。
2. **Phase 2（对应全局 Priority 3 — 零拷贝 FFI 与双向绑定）**：
   - `tsfgc bindgen` 双向扩展（`--exports` 自动生成脚本导出函数的强类型 C/C++ 调用包装 + 扁平值 `struct` 视图传参）；
   - `Array<u8>` 紧凑字节存储，使 `tsfg_rt_byte_array_data` 返回真零拷贝只读连续指针，减少 16× 字节数组内存占用并消除批命令二次拷贝。

### 明确边界
- `tsfg` 保持领域无关与确定性执行模型，不内建 DOM/UI 协议、Godot API 或后台事件循环线程。
- 所有 `docs/**` 产物遵守 `eng/workspace-policy.json`（UTF-8 无 BOM、LF、SPDX MIT、ASCII 小写 kebab-case、无本机绝对路径）。
- 全部日常提交合入并推送 `origin/dev`；`dev -> main` 发布合并由人工执行。

## 2. 阶段规划与门禁

| 阶段 | 执行单 | 关键指标与硬门禁 |
|---|---|---|
| **Phase 1** | [phase-1-p2-build-sdk-diag.md](phases/phase-1-p2-build-sdk-diag.md) | 轻量 SDK `< 30 MB`；`--emit tbc,hot-dll` 单次构建耗时降低 >= 40%；`TsfgTrapInfo` 返回真实 `line > 0`/`column > 0`；`tsfgc audit --sdk` 与 `sdk-acceptance.test.mjs` 100% PASS；`v1.0.0` 发版验收 |
| **Phase 2** | [phase-2-p3-bidi-bindgen-packed-bytes.md](phases/phase-2-p3-bidi-bindgen-packed-bytes.md) | `tsfgc bindgen --exports` 生成 C/C++ 桩编译运行通过（VM === AOT）；`tsfg_rt_byte_array_data` 返回非空连续指针且 0 GC 分配；`dong` 消费验证 100% PASS |

## 3. 核心 C ABI 增量清单

### Phase 1 新增接口（`include/tsfg_runtime.h`）
- `TsfgStackFrame` 与扩展 `TsfgTrapInfo`（向后兼容结构体尾部字段或 `struct_size` 版本化，携带 `file`、`line`、`column` 与栈帧数组）；
- `typedef void (*TsfgLogCallback)(TsfgEngineHandle eng, int32_t level, const uint8_t* msg, uint32_t byte_len, void* user_data);`
- `void tsfg_engine_set_log_callback(TsfgEngineHandle eng, TsfgLogCallback cb, void* user_data);`
- `bool tsfg_engine_get_stats(TsfgEngineHandle eng, TsfgEngineStats* out_stats);`

### Phase 2 行为升级
- `const uint8_t* tsfg_rt_byte_array_data(void* arr_obj, uint32_t* out_len)` 对紧凑 `Array<u8>` 返回直接连续字节指针（原签名不变，`tsfg_rt_array_copy_u8` 保持兼容）；
- `tsfgc bindgen` 新增 `--exports` 标志（C99/C++20 双模式生成 `ScriptExports` 调用器）。

## 4. 风险与缓解

1. **字节码格式兼容**：`TSFGR05B` 新增调试行表段作为尾随可选节并校验节头魔数，确保 v3 历史 `.tbc` 无需重编仍可加载执行。
2. **紧凑 `Array<u8>` 与 GC / 借用安全**：紧凑字节数组仍由 GenGc 托管分配器统一追踪回收，返回给宿主回调的 `const uint8_t*` 指针明确限定在当前同步宿主调用内有效（无 GC 触发点）。
3. **跨平台 SDK 一致性**：拆包后的 `tsfg-sdk` 与 `tsfg-aot-toolchain` 均生成独立 `sdk-manifest.json` 并在 `tsfgc audit --sdk` 中校验零 Node 与目标 ISA 基线。
