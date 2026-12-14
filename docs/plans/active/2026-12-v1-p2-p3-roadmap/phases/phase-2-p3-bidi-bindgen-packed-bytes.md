<!-- SPDX-License-Identifier: MIT -->

# Phase 2 — P3 双向 `tsfgc bindgen` 与紧凑字节数组零拷贝

## 任务清单

### 2.1 双向 `tsfgc bindgen`（`--exports` + 值结构视图）
- [x] **导出函数解析**（`tooling/tsfgc/bindgen.zig`）：解析输入 `.ts`/`.d.ts`（支持多 `--input` 与 `--exports-prefix`）中的 `export function name(p1: T1, ...): RetT`，支持标量、`bool`、`string`、`Vec2f`、`void` 与扁平标量/字符串 `export interface`/`type` 结构体。
- [x] **C++20 `ScriptExports` 代码生成**：
  - 生成 `bind(TsfgEngineHandle eng, TsfgModuleHandle mod)` / `bindAll` 一次性缓存全部导出 `fn_id`（兼容 VM `.tbc` 与 AOT `hot-dll`/`hot-so`）；
  - 为每个导出生成强类型成员函数，内部自动管理 `tsfg::ScopedShadowFrame`、`tsfg_rt_alloc_string_utf8`、`tsfg_rt_alloc_obj`、`tsfg_module_call` 与结果解包。
- [x] **C99 导出调用包装生成**：生成 `<Prefix>ScriptExports` 句柄结构与 `<prefix>_bind_exports` / `<prefix>_call_<fn>` 函数，零全局可变状态、多引擎隔离。
- [x] **回归单测**（`tests/bindgen-exports.test.mjs`）：覆盖 C++20 与 C11 双向互调（宿主打入 `ScriptExports` + 脚本回调 `HostBindings` + 值结构体 + 64 轮移动 GC 压力 + 多引擎隔离），验证 VM === AOT 与 0 内存泄漏。

### 2.2 紧凑 `Array<u8>` 存储与真零拷贝 `tsfg_rt_byte_array_data`
- [x] **运行时紧凑字节数组后端**（`runtime/core/` + `runtime/c-abi/collections.zig`）：
  - 当 `tsfg_rt_alloc_byte_array` / `OP_ARRAY_NEW(imm32=1)` 分配 `Array<u8>` 时，底层分配连续 `[]u8` 缓冲区（1B/元素、0 GC edges、`ARRAY_FLAG_PACKED_U8`），而非 24B/元素的通用数组槽；
  - `tsfg_rt_array_len` / `get` / `set` / `push` / `pop` / `resize` 与 `Span<u8>` / `ByteWriter` 透明分派至紧凑字节存储，保持语言语义 100% 一致；
  - `tsfg_rt_byte_array_data(void* arr_obj, uint32_t* out_len)` 直接返回只读连续 `const uint8_t*` 与长度，`tsfg_rt_array_copy_u8` 走单次 `@memcpy`。
- [x] **编译器与 `bindgen` 联动**：
  - Core IR 编译器在 `Array<u8>` 字面量与 `slice`/`concat`/`map`/`filter`/`splice` 构造点传递紧凑 `u8` 数组标记（VM `OP_ARRAY_NEW(imm32=1)` + AOT `tsfg_rt_alloc_byte_array` / `TsfgHostApi` slot 100 一致）；
  - `bindgen.zig` 的 `u8[]` 参数在 `tsfg_rt_byte_array_data` 返回非空指针时走零拷贝只读 `ByteSlice`，零 `malloc` / 零 `std::vector` 拷贝（`tests/packed-byte-array.test.mjs` 验证 VM === AOT 与 1 MiB >= 10× 内存节省）。

### 2.3 下游 `dong` 与 Godot 4 消费验证
- [ ] `dong` 升级接入双向 `bindgen`（替换 `script_engine.cpp` 手写 `TsfgVal args[]`）与零拷贝 `u8[]` 批命令；
- [ ] 验证 `dong-core`（`-Dbackend=none`）静态链接新 `tsfg_runtime` 后可被 Godot 4 GDExtension 无冲突加载。

## 验收标准

1. `tcfg/runtime` 与 `tcfg/tooling/tsfgc` 全部 Zig 单测 PASS。
2. `tests/bindgen.test.mjs`、`tests/bindgen-exports.test.mjs`、`tests/host-embedding-rc3.test.mjs` 及全量 Node 回归 suite 100% PASS。
3. 基准测试确认 `Array<u8>` 1 MiB 缓冲区内存占用降低 >= 10×，且 `tsfg_rt_byte_array_data` 返回非空指针、`dong_host_flush_cmds` 热路径 0 堆分配。
4. `eng/build-workspace-policy.mjs --check` 与 `eng/build-source-policy.mjs --check` 0 错误。
