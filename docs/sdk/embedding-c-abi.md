<!-- SPDX-License-Identifier: MIT -->

# C/C++ 嵌入与 ABI 参考

tsfg 运行时可通过标准 C-ABI 嵌入任意 C、C++ 或 Zig 宿主程序，运行时本身不依赖任何编译器、LLVM/MLIR 或 Node.js 组件。

SDK 提供以下游戏运行时链接形态，共用同一份公开头文件 `include/tsfg_runtime.h`（`TSFG_RUNTIME_ABI_VERSION = 1u`）：
- **Windows x64 静态链接**：`lib\tsfg_runtime.lib`（单一自包含静态库，部署宿主程序时无需附带额外 DLL）
- **Windows x64 动态链接**：`lib\tsfg_runtime.dll.lib`（链接期导入库）+ `bin\tsfg_runtime.dll`（运行期动态库）+ `symbols\tsfg_runtime.pdb`（调试符号）
- **Linux x64 静态/动态链接**：`lib/libtsfg_runtime.a` 与 `lib/libtsfg_runtime.so`（基于 `x86-64-v2` 与 `GLIBC <= 2.36` 基线构建，搭配 `-lpthread -lm -ldl` 链接）

> **编译器嵌入 C-ABI（与游戏运行时物理隔离）**：SDK 同时在 `include/tsfg_core_ir.h` 与 `bin/tsfg_core_ir.dll`（Linux 为 `bin/libtsfg_core_ir.so`）提供面向开发工具链的进程内编译后端 C-ABI（`TSFG_CORE_IR_ABI_VERSION = 1u`，支持 `TSFGHIR2` 二进制 HIR 与复用 `TsfgCoreIrContext`）。该动态库仅供 `tsfgc` 或自定义编辑器工具使用，**严禁**链接入最终游戏发布运行时。

## 1. 宿主示例

- 最小引擎初始化示例见 `examples/c-host/main.c`；
- 100,000 实体多线程确定性 `CommandBuffer` + 零 GC `ValueArena` + 二进制快照指纹 + `--gpu` 完整 C11 宿主实战见 `examples/flagship-swarm-sim/host/host-main.c`。

`examples/c-host/main.c` 核心代码：

```c
#include <stdio.h>
#include "tsfg_runtime.h"

int main(void) {
  uint32_t abi = tsfg_runtime_abi_version();
  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);
  if (!eng) {
    fprintf(stderr, "tsfg_engine_create failed\n");
    return 1;
  }
  tsfg_rt_reset_call(eng, 100000u, 64u);
  uint64_t fuel = tsfg_rt_get_fuel(eng);
  tsfg_engine_destroy(eng);
  printf("{\"status\":\"ok\",\"abiVersion\":%u,\"fuel\":%llu}\n", abi, (unsigned long long)fuel);
  return 0;
}
```

## 2. 编译与链接命令

### 2.1 Windows x64 使用 SDK 内置工具链（静态链接）

```cmd
set SDK=<sdk-dir>
set CLANG=%SDK%\toolchain\llvm\bin\clang-cl.exe
set LLD=%SDK%\toolchain\llvm\bin\lld-link.exe

"%CLANG%" /c /O2 /MT ^
  /I"%SDK%\include" ^
  /I"%SDK%\toolchain\msvc\include" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\ucrt" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\um" ^
  /I"%SDK%\toolchain\winsdk\Include\10.0.26100.0\shared" ^
  "%SDK%\examples\c-host\main.c" /Fo.\host.obj

"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\host_static.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\host.obj ^
  "%SDK%\lib\tsfg_runtime.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib
```

> `lib\tsfg_runtime.lib` 已内嵌所需编译器内建函数（`bundle_compiler_rt = true`），链接时无需额外附加 `clang_rt.builtins-x86_64.lib`。

### 2.2 Windows x64 动态链接 `tsfg_runtime.dll`

将链接命令中的 `tsfg_runtime.lib` 替换为 `tsfg_runtime.dll.lib`，并在运行目录放置 `bin\tsfg_runtime.dll`：

```cmd
"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\host_dynamic.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\host.obj ^
  "%SDK%\lib\tsfg_runtime.dll.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib

copy /Y "%SDK%\bin\tsfg_runtime.dll" .\
.\host_dynamic.exe
```

### 2.3 使用宿主机 Visual Studio（`cl.exe`）或 Linux `cc` 链接

```cmd
:: Windows Visual Studio x64 Native Tools（tsfg_runtime.lib 自包含，无需额外 clang_rt.builtins 库）
cl /O2 /MT /I"%SDK%\include" main.c "%SDK%\lib\tsfg_runtime.lib" kernel32.lib ntdll.lib /Fe:host.exe
```

```sh
# Linux x64 (Debian 12 / GLIBC <= 2.36)
cc -O2 -I"$SDK/include" host-main.c "$SDK/lib/libtsfg_runtime.a" -lpthread -lm -ldl -o host_linux
```

## 3. 核心数据结构与 `ABI v1` 尾部稳定契约

定义于 `include/tsfg_runtime.h`（`TSFG_RUNTIME_ABI_VERSION = 1u`，`TSFG_HOST_API_ABI_VERSION = 1u`）：

- **`TsfgEngineHandle` / `TsfgModuleHandle` / `TsfgEcsCmdQueueHandle`**：不透明引擎实例句柄、持久化字节码模块句柄与 ECS 波次命令队列句柄。
- **`TsfgResourceHandle`**：8 字节代际安全句柄 `{ uint32_t index; uint32_t generation; }`，用于 ECS 实体与受管资源引用，防 ABA 悬垂访问。
- **`TsfgVal`**：16 字节统一值表示 `{ uint16_t tag; uint16_t flags; uint32_t aux; uint64_t payload; }`，完整 `TsfgValTag` 枚举如下：
  - 基础与引用平面标签（`0..15`）：`TSFG_TAG_UNDEFINED` (0)、`TSFG_TAG_NULL` (1)、`TSFG_TAG_BOOL` (2)、`TSFG_TAG_I32` (3)、`TSFG_TAG_F64` (4)、`TSFG_TAG_REF` (5)、`TSFG_TAG_CLOSURE` (6)、`TSFG_TAG_ARRAY` (7)、`TSFG_TAG_SPAN` (8)、`TSFG_TAG_STRING` (9)、`TSFG_TAG_I64` (10)、`TSFG_TAG_U32` (11)、`TSFG_TAG_U64` (12)、`TSFG_TAG_F32` (13)、`TSFG_TAG_MAP` (14)、`TSFG_TAG_SET` (15)。
  - 值平面暂存区、SIMD 数学与二进制游标标签（`16..23`）：`TSFG_TAG_SCRATCH_SPAN` (16)、`TSFG_TAG_VEC2F` (17)、`TSFG_TAG_VEC3F` (18)、`TSFG_TAG_VEC4F` (19)、`TSFG_TAG_QUATF` (20)、`TSFG_TAG_MAT4F` (21)、`TSFG_TAG_BYTE_READER` (22)、`TSFG_TAG_BYTE_WRITER` (23)。
- **`TsfgTrapCode`**：确定性 Trap 枚举（机器可读对照表见 `contracts/traps.json`）：

| 值 | C 枚举名 | 规范 Trap 码（VM / AOT） | 含义 |
| --- | --- | --- | --- |
| 0 | `TSFG_TRAP_NONE` | `""` | 无错误 |
| 1 | `TSFG_TRAP_FUEL` | `r01-t-fuel` | 语义燃料耗尽 |
| 2 | `TSFG_TRAP_DEPTH` | `r01-t-depth` | 活动调用栈深度超限 |
| 3 | `TSFG_TRAP_DIVIDE_ZERO` | `r01-t-divide-zero` | 整数除以零 |
| 4 | `TSFG_TRAP_BOUNDS` | `r01-t-bounds` | 数组 / Span / ScratchSpan / ByteCursor / 字符串下标越界 |
| 5 | `TSFG_TRAP_BORROW_CONFLICT` | `r01-t-borrow-conflict` | 活跃 Span 借用期间发生结构变更冲突 |
| 6 | `TSFG_TRAP_SPAN_EXPIRED` | `r01-t-span-expired` | 访问已失效 Span 或已回卷 `TsfgScratchSpan` / `TsfgArenaMark` |
| 7 | `TSFG_TRAP_SPAN_READONLY` | `r01-t-span-readonly` | 写入只读 `ReadSpan` 或 `ReadScratchSpan` |
| 8 | `TSFG_TRAP_SPAN_ESCAPE` | `r01-t-span-escape` | 非逃逸 Span 试图逃逸词法作用域 |
| 9 | `TSFG_TRAP_UNDEF_NUMERIC` | `r01-t-undefined-numeric-use` | 对 `undefined` 进行数值运算 |
| 10 | `TSFG_TRAP_TDZ` | `r01-t-tdz` | 暂时性死区 / 未初始化访问 |
| 11 | `TSFG_TRAP_NARROW` | `r01-t-narrow` | 范围检查窄化溢出或非空断言失败 |
| 12 | `TSFG_TRAP_OOM` | `r05-execution-abort-oom` | 受管堆或值平面暂存区内存预算耗尽 |
| 13 | `TSFG_TRAP_INVALID_HANDLE` | `r01-t-invalid-handle` | 非法或类型不匹配的受管句柄 / 向量或暂存区句柄 |
| 14 | `TSFG_TRAP_REMAINDER_ZERO` | `r01-t-remainder-zero` | 整数取余零 |
| 15 | `TSFG_TRAP_SHIFT_COUNT` | `r01-t-shift-count` | 移位计数为负或大于等于位宽 |
| 16 | `TSFG_TRAP_INVALID_UTF8` | `r01-t-invalid-utf8` | 含孤立代理项无法转为严格 UTF-8 视图 |

- **`TsfgStringView`**：`{ const uint8_t* ptr; size_t len; }`，表示严格 UTF-8 字节视图。
- **`TsfgArenaMark`**：24 字节值平面暂存区水位线句柄 `{ size_t offset; uint32_t slot_count; uint32_t reserved; uint64_t mark_gen; }`，支持 `O(1)` 嵌套作用域回卷与过期检测。
- **`TsfgScratchSpan`**：24 字节受纪元保护的值平面暂存切片描述符 `{ uint32_t slot_index; uint32_t len; uint64_t born_gen; uint16_t elem_tag; uint16_t is_mut; uint32_t reserved; }`，与 GC `*GcObject` 指针完全隔离，仅允许定宽标量 `elem_tag`。
- **`TsfgEcsCmdReplayStats`**：10 个 `uint64_t` 字段（`recorded`、`replayed`、`spawned`、`despawned`、`added_components`、`updated_components`、`removed_components`、`rejected_stale`、`rejected_invalid`、`replay_tick`），汇总一次确定性波次重放结果。
- **`TsfgAotShadowFrame`**：移动 GC 阴影栈帧节点，用于向运行时注册原生栈上的受管对象指针。
- **`TsfgHostApi` 与 `ABI v1` 尾部稳定保证**：版本化宿主函数指针表（`abi_version = TSFG_HOST_API_ABI_VERSION (1u)`、`struct_size = sizeof(TsfgHostApi)`，当前共 `98` 个函数槽位、`792` 字节），用于向热更新补丁与 `--mode hot-dll` / `--mode hot-so` 模块注入宿主运行时回调（`tsfg_hot_bind_host_api`）。所有后续演进新增的函数指针（`arena_*`、`span_is_mutable`/`span_get_unchecked`/`span_set_unchecked`、`scratch_mark_gen`..`scratch_span_set_h`、`vec_op`、`vec_field_get`、`byte_view_new`、`byte_view_release`、`byte_op`，以及索引 `#97` / 偏移 `784` 字节的 `call_host_fn`）**严格追加在结构体末尾**，绝不重排、修改或删除任何既有槽位偏移；补丁侧通过校验 `abi_version == 1` 与 `struct_size` 保持与既有 `ABI v1` 宿主和补丁的二进制向后兼容。

## 4. `tsfg_runtime.h` 函数分组参考

### 4.1 引擎与模块生命周期
- `uint32_t tsfg_runtime_abi_version(void)` — 返回运行时 ABI 版本号（`1`）。
- `TsfgEngineHandle tsfg_engine_create(size_t max_heap_bytes, size_t arena_bytes, uint32_t worker_threads)` — 创建运行时引擎、分代 GC 堆、值平面暂存区与工作线程池。
- `void tsfg_engine_destroy(TsfgEngineHandle engine)` — 释放引擎及其全部资源。
- `void tsfg_engine_enable_profiling(TsfgEngineHandle engine, uint8_t enabled)` — 启用或关闭性能采样。
- `int32_t tsfg_engine_export_profile_json(TsfgEngineHandle engine, char** out_json_ptr, size_t* out_json_len)` / `void tsfg_engine_free_buffer(TsfgEngineHandle engine, void* ptr, size_t len)` — 将当前引擎采集的性能采样记录导出为以 NUL 结尾的 Chrome Trace Event Format JSON 缓冲区（`*out_json_len` 为不含末尾 NUL 的有效字节长度）；宿主消费完毕后必须成对调用 `tsfg_engine_free_buffer(engine, ptr, len)` 释放内存。
- `int32_t tsfg_engine_eval_i32(engine, bytecode_ptr, bytecode_len, fn_idx, arg0, arg1, out_val)` — 一次性校验并执行字节码函数，执行后自动回收临时模块。
- `TsfgModuleHandle tsfg_engine_load_module(engine, bytecode_ptr, bytecode_len)` / `tsfg_engine_unload_module` — 加载或卸载持久化字节码模块，加载时自动挂载宿主的 `hot_dispatch_hook` 与 `host_fn_hook`，使 VM 模块可直接回调宿主注册的热函数闭包与 `declare function` 原生 FFI。
- `int32_t tsfg_module_eval_i32(TsfgModuleHandle mod, uint32_t fn_idx, int32_t arg0, int32_t arg1, int32_t* out_val)` — 按函数序号调用持久化模块；严格遵守 `tsfg_rt_reset_call` 设定的燃料上限与调用深度上限，并在返回前将剩余燃料、精确 `TsfgTrapCode` 与受管异常同步回引擎状态。
- `int32_t tsfg_module_find_export(TsfgModuleHandle mod, const char* export_name, uint32_t* out_fn_idx)` — 按导出函数名解析持久化模块内的函数序号（返回 `0` 成功、`-1` 参数非法、`-2` 未找到导出）。
- `int32_t tsfg_module_call(TsfgModuleHandle mod, const char* export_name, const TsfgVal* args, uint32_t argc, TsfgVal* out_val)` — 按导出函数名执行持久化模块并支持任意类型 `TsfgVal[]` 实参（`i32`、`f64`、`string`、`bool`、`closure` 等）；遵守 `tsfg_rt_reset_call` 预算并将剩余燃料、Trap 与受管异常同步回引擎（返回 `0` 正常、`1` 受管异常、`2` 运行期 Trap、`3` 执行中止、`4` 参数个数/请求错误、`-1` 参数非法、`-2` 导出不存在）。

### 4.2 燃料预算、Trap 与受管异常
- `tsfg_rt_reset_call(eng, fuel, max_depth)` — 在单次调用前重置燃料上限、调用深度上限、Trap 与异常状态。
- `tsfg_rt_enter_nested_budget` / `tsfg_rt_leave_nested_budget` — 为嵌套脚本调用设置局部燃料与深度上限。
- `tsfg_rt_get_fuel` / `tsfg_rt_fuel_step` — 读取剩余燃料或扣减执行步数。
- `tsfg_rt_set_trap` / `tsfg_rt_get_trap` — 设置或读取当前 `TsfgTrapCode`。
- `tsfg_rt_throw` / `tsfg_rt_has_exc` / `tsfg_rt_take_exc` — 抛出、查询或消费当前受管异常值。

### 4.3 GC 阴影栈与受管堆对象
- `tsfg_rt_push_shadow_frame` / `tsfg_rt_pop_shadow_frame` / `tsfg_rt_gc_safepoint` — 注册/弹出原生阴影栈帧并触发安全点。
- `tsfg_rt_gc_alloc_count(eng)` — 返回当前引擎累计 `GenGc` 分配计数（便于宿主与验收测试断言热循环期间 `gcAllocDelta == 0`）。
- `tsfg_rt_alloc_obj`、`tsfg_rt_obj_type_id`、`tsfg_rt_obj_get_scalar`、`tsfg_rt_obj_set_scalar`、`tsfg_rt_obj_get_ref`、`tsfg_rt_obj_set_ref` — 分配并读写受管对象的标量与引用字段（写引用字段自动维护写屏障）。

### 4.4 数组、Span、字符串与集合
- **数组**：`tsfg_rt_alloc_array`、`tsfg_rt_array_len`、`tsfg_rt_array_get`、`tsfg_rt_array_set`、`tsfg_rt_array_push`、`tsfg_rt_array_pop`、`tsfg_rt_array_resize`
- **借用 Span**：`tsfg_rt_alloc_span`、`tsfg_rt_span_release`、`tsfg_rt_span_len`、`tsfg_rt_span_get`、`tsfg_rt_span_set`，以及供静态边界消除循环使用的快速路径辅助函数 `tsfg_rt_span_is_mutable`、`tsfg_rt_span_get_unchecked`、`tsfg_rt_span_set_unchecked`
- **字符串与控制台**：`tsfg_rt_alloc_string_u16`、`tsfg_rt_string_len`、`tsfg_rt_string_char_code_at`、`tsfg_rt_string_concat`、`tsfg_rt_string_slice`、`tsfg_rt_string_to_case`、`tsfg_rt_string_to_strict_view`、`tsfg_rt_string_to_lossy_view`、`tsfg_rt_string_copy_utf8_lossy`、`tsfg_rt_string_view_byte_len`、`tsfg_rt_string_view_byte_at`、`tsfg_rt_val_to_string`、`tsfg_rt_val_to_string_parts`、`tsfg_rt_console_write`
  - `size_t tsfg_rt_string_copy_utf8_lossy(void* str, uint8_t* out_buf, size_t out_cap)` — 零 `GenGc` 分配、永不触发 Trap 的宽容 UTF-8 拷贝辅助函数；遇孤立 UTF-16 代理项自动替换为 U+FFFD（`0xEF 0xBF 0xBD`），返回完整 UTF-8 字节总长度（可传 `out_buf = NULL, out_cap = 0` 查询所需容量），并在 `out_buf != NULL` 时最多写入 `out_cap` 字节（若 `out_cap > total` 则自动追加 NUL 终止符）。
- **数值辅助与 Map / Set**：`tsfg_rt_round_f16`、`tsfg_rt_f16_to_u16_bits`、`tsfg_rt_u16_bits_to_f16`、`tsfg_rt_alloc_map`、`tsfg_rt_map_get/set/has/delete/size/clear/entries`、`tsfg_rt_alloc_set`、`tsfg_rt_set_add/has/delete/size/clear/values`
- **闭包与全局槽**：`tsfg_rt_alloc_env`、`tsfg_rt_alloc_closure`、`tsfg_rt_global_get`、`tsfg_rt_global_set`

### 4.5 安全整数运算与热更新分发
- **定宽检查**：`tsfg_rt_div_i32`、`tsfg_rt_rem_i32`、`tsfg_rt_div_i64`、`tsfg_rt_rem_i64`、`tsfg_rt_shift_check`
- **热更新分发**：`tsfg_rt_register_hot_native`、`tsfg_rt_register_dynamic_hot_fn`、`tsfg_rt_call_hot`、`tsfg_rt_call_hot_local`
- **按名宿主原生 FFI 注册表（`declare function` 统一 VM / AOT 分发）**：
  - `int32_t tsfg_rt_register_host_fn(TsfgEngineHandle eng, const char* name, TsfgHotNativeFn fn_ptr)` — 将 C/C++ 宿主函数按精确 UTF-8 名称注册到引擎（传入 `fn_ptr == NULL` 取消注册；返回 `0` 成功，负值错误）；VM（`.tbc` `OP_CALL_HOST`）与 AOT（`--mode hot-dll` / `--mode hot-so` 经 `TsfgHostApi.call_host_fn`）共享同一注册表。
  - `int32_t tsfg_rt_call_host_fn(TsfgEngineHandle eng, const uint8_t* name_ptr, size_t name_len, const TsfgVal* args, uint32_t argc, TsfgVal* out_val)` — 按名分派已注册的宿主原生函数并执行调用深度检查、Trap 与受管异常传播（返回 `0` 正常、`1` 抛出受管异常或对应 `TsfgTrapCode`；调用未注册函数时确定性设置并返回 `TSFG_TRAP_INVALID_HANDLE`）。

### 4.6 值平面暂存区、SIMD 数学与二进制游标（`runtime/c-abi/vec-binary-abi.zig`）
所有接口零 `GenGc` 分配，自动路由至当前线程/Worker 绑定的 `ValueArena`：
- **低层水位线与描述符 API**：`tsfg_rt_arena_mark`、`tsfg_rt_arena_rewind`、`tsfg_rt_arena_reset`、`tsfg_rt_arena_used_bytes`、`tsfg_rt_arena_peak_bytes`、`tsfg_rt_arena_alloc_span`、`tsfg_rt_arena_span_get`、`tsfg_rt_arena_span_set`。
- **语言层 `withScratch` 纪元句柄 API**：
  - `uint64_t tsfg_rt_scratch_mark_gen(TsfgEngineHandle eng)` / `int32_t tsfg_rt_scratch_rewind_gen(TsfgEngineHandle eng, uint64_t mark_gen)` — 轻量 64 位纪元标记与回卷（即使受管异常正在展开期间仍允许安全回卷）。
  - `uint64_t tsfg_rt_scratch_alloc_span_h(eng, elem_kind, len, is_mut)` / `uint64_t tsfg_rt_scratch_alloc_read_span_h(eng, elem_kind, src)` — 分配或拷贝构造纪元保护暂存切片句柄（`elem_kind` 对应 14 种定宽标量 `0..13`）。
  - `uint32_t tsfg_rt_scratch_span_len_h(eng, span_h)` / `void tsfg_rt_scratch_span_get_h(eng, span_h, idx, out_val)` / `void tsfg_rt_scratch_span_set_h(eng, span_h, idx, val)` — 长度查询与带纪元/越界/只读校验的元素读写。
- **值平面 SIMD 数学与二进制游标 API**：
  - `void tsfg_rt_vec_op(eng, op_code, args, argc, out_val)` — 分派 25 个 `Vec2f..Mat4f` 严格 IEEE-754 零 FMA 运算（`op_code` `0..24`）。
  - `void tsfg_rt_vec_field_get(eng, vec_kind, field_idx, vec_val, out_val)` — 读取向量标量分量或 `Mat4f` 列向量 `c0..c3`。
  - `void tsfg_rt_byte_view_new(eng, view, is_writer, out_val)` / `void tsfg_rt_byte_view_release(eng, cursor)` / `void tsfg_rt_byte_op(eng, op_code, cursor, arg, out_val)` — 创建、释放并执行 `ByteReader` / `ByteWriter` 显式端序操作（`op_code` `0..38`，越界零脏写触发 `TSFG_TRAP_BOUNDS`）。

### 4.7 动态 ECS 世界与确定性 `CommandBuffer`（`runtime/c-abi/ecs-abi.zig`）
用于原生宿主直接操作 `DynamicEcsWorld`、脏版本时钟与多线程无锁 `WaveCommandQueue`：
- **世界状态、组件与脏版本时钟**：
  - `uint64_t tsfg_ecs_change_tick(TsfgEngineHandle eng)` / `uint64_t tsfg_ecs_advance_tick(TsfgEngineHandle eng)` — 查询或单调推进世界脏版本时钟。
  - `size_t tsfg_ecs_live_count(TsfgEngineHandle eng)` — 返回当前存活实体数量。
  - `int32_t tsfg_ecs_register_component(eng, name, stride, alignment)` — 注册固定布局组件类型，成功返回非负 `comp_id`（失败返回负错误码）。
  - `int32_t tsfg_ecs_spawn(eng, mask, out_handle)` / `int32_t tsfg_ecs_despawn(eng, entity)` — 按组件位掩码直接生成或销毁实体（过期句柄返回 `-3`）。
  - `int32_t tsfg_ecs_set_component_bytes(eng, entity, comp_id, bytes, len)` / `int32_t tsfg_ecs_get_component_bytes(eng, entity, comp_id, out_bytes, len)` — 读写实体组件原始字节（自动维护双层存储与 `last_changed_tick`；返回 `0` 成功、`-1` 空引擎、`-2` 参数错误、`-3` 过期实体、`-4` 输出缓冲长度不足）。
  - `int32_t tsfg_ecs_world_digest(eng, uint8_t out_sha256[32])` — 计算确定性 32 字节 SHA-256 世界状态快照指纹（用于跨线程/跨后端一致性验证）。
- **多线程确定性 `CommandBuffer` 队列**：
  - `TsfgEcsCmdQueueHandle tsfg_ecs_cmd_queue_create(eng, worker_count)` / `void tsfg_ecs_cmd_queue_destroy(eng, queue)` — 创建与销毁每 Worker 独立分段命令队列。
  - `int32_t tsfg_ecs_cmd_spawn(queue, worker_idx, sys_idx, chunk_id, row_idx, local_seq, comp_ids, payloads, payload_lens, comp_count, out_placeholder)` — 在 `worker_idx` 队列无锁记录实体生成（单条命令最多 `64` 个组件），返回确定性占位句柄。
  - `int32_t tsfg_ecs_cmd_despawn(queue, worker_idx, sys_idx, chunk_id, row_idx, local_seq, entity)` — 记录实体销毁命令。
  - `int32_t tsfg_ecs_cmd_add_component(queue, worker_idx, sys_idx, chunk_id, row_idx, local_seq, entity, comp_id, bytes, len)` — 记录添加/覆盖组件命令。
  - `int32_t tsfg_ecs_cmd_remove_component(queue, worker_idx, sys_idx, chunk_id, row_idx, local_seq, entity, comp_id)` — 记录移除组件命令。
  - `int32_t tsfg_ecs_cmd_replay(eng, queue, TsfgEcsCmdReplayStats* out_stats)` — 在波次屏障处按 `(sys_idx, chunk_id, row_idx, local_seq)` 全序归并重放全部命令，刷新双层列存储并填充统计结构。

## 5. 内存与生命周期注意事项

1. **GC 移动安全**：tsfg 使用分代移动 GC。原生代码若跨分配或 `tsfg_rt_gc_safepoint` 持有受管对象指针，必须将其放入已注册的 `TsfgAotShadowFrame` 中，禁止在原生堆或全局变量里裸存未注册的 GC 指针。
2. **错误检查顺序**：调用脚本入口或运行时操作后，优先检查 `tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE`，再检查 `tsfg_rt_has_exc(eng)`。
3. **Span 与游标释放**：通过 `tsfg_rt_alloc_span` 创建的借用视图在使用完毕后必须成对调用 `tsfg_rt_span_release`；通过 `tsfg_rt_byte_view_new` 创建的二进制游标使用完毕后必须成对调用 `tsfg_rt_byte_view_release`。
4. **值平面隔离**：`TsfgScratchSpan` 及 `TSFG_TAG_SCRATCH_SPAN..TSFG_TAG_BYTE_WRITER` 属于值平面，严禁将其伪装为 `TSFG_TAG_SPAN` 或传入期望 `*GcObject` 的 `tsfg_rt_span_get` / `tsfg_rt_span_set`。
