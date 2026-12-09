<!-- SPDX-License-Identifier: MIT -->

# C/C++ 嵌入与 ABI 参考

tsfg 运行时可通过标准 C-ABI 嵌入任意 C、C++ 或 Zig 宿主程序，运行时本身不依赖任何编译器、LLVM/MLIR 或 Node.js 组件。

SDK 提供两种链接形态，共用同一份头文件 `include\tsfg_runtime.h`：
- **静态链接**：`lib\tsfg_runtime.lib`（单一自包含静态库，部署宿主程序时无需附带额外 DLL）
- **动态链接**：`lib\tsfg_runtime.dll.lib`（链接期导入库）+ `bin\tsfg_runtime.dll`（运行期动态库）+ `symbols\tsfg_runtime.pdb`（调试符号）

## 1. 宿主最小示例

参见 `examples\c-host\main.c`：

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

### 2.1 使用 SDK 内置工具链（静态链接）

```cmd
set SDK=E:\sdk\tsfg-windows-x64-sdk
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
  "%SDK%\toolchain\llvm\lib\clang\22\lib\windows\clang_rt.builtins-x86_64.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib
```

### 2.2 动态链接 `tsfg_runtime.dll`

将链接命令中的 `tsfg_runtime.lib` 替换为 `tsfg_runtime.dll.lib`，并在运行目录放置 `bin\tsfg_runtime.dll`：

```cmd
"%LLD%" /MACHINE:X64 /NODEFAULTLIB /OUT:.\host_dynamic.exe ^
  /LIBPATH:"%SDK%\toolchain\msvc\lib\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\ucrt\x64" ^
  /LIBPATH:"%SDK%\toolchain\winsdk\Lib\10.0.26100.0\um\x64" ^
  .\host.obj ^
  "%SDK%\lib\tsfg_runtime.dll.lib" ^
  "%SDK%\toolchain\llvm\lib\clang\22\lib\windows\clang_rt.builtins-x86_64.lib" ^
  libcmt.lib libvcruntime.lib libucrt.lib kernel32.lib ntdll.lib

copy /Y "%SDK%\bin\tsfg_runtime.dll" .\
.\host_dynamic.exe
```

### 2.3 使用宿主机 Visual Studio（`cl.exe`）链接

若宿主项目使用 Visual Studio x64 Native Tools 命令行，可直接添加头文件目录 `%SDK%\include` 并链接 `%SDK%\lib\tsfg_runtime.lib`（或 `%SDK%\lib\tsfg_runtime.dll.lib`）以及 `kernel32.lib`、`ntdll.lib`：

```cmd
cl /O2 /MT /I"%SDK%\include" main.c "%SDK%\lib\tsfg_runtime.lib" kernel32.lib ntdll.lib /Fe:host.exe
```

## 3. 核心数据结构

定义于 `include\tsfg_runtime.h`（`TSFG_RUNTIME_ABI_VERSION = 1`）：

- **`TsfgEngineHandle` / `TsfgModuleHandle`**：不透明引擎实例句柄与持久化模块句柄。
- **`TsfgVal`**：16 字节统一值表示，包含 `tag`（`TsfgValTag`：`UNDEFINED`、`NULL`、`BOOL`、`I32`、`F64`、`REF`、`CLOSURE`、`ARRAY`、`SPAN`、`STRING`、`I64`、`U32`、`U64`、`F32`、`MAP`、`SET`）、`flags`、`aux` 与 64 位 `payload`。
- **`TsfgTrapCode`**：确定性 Trap 枚举（机器可读对照表见 `contracts\traps.json`）：

| 值 | C 枚举名 | 规范 Trap 码（VM / AOT） | 含义 |
| --- | --- | --- | --- |
| 0 | `TSFG_TRAP_NONE` | `""` | 无错误 |
| 1 | `TSFG_TRAP_FUEL` | `r01-t-fuel` | 语义燃料耗尽 |
| 2 | `TSFG_TRAP_DEPTH` | `r01-t-depth` | 活动调用栈深度超限 |
| 3 | `TSFG_TRAP_DIVIDE_ZERO` | `r01-t-divide-zero` | 整数除以零 |
| 4 | `TSFG_TRAP_BOUNDS` | `r01-t-bounds` | 数组 / Span / 字符串下标越界 |
| 5 | `TSFG_TRAP_BORROW_CONFLICT` | `r01-t-borrow-conflict` | 活跃 Span 借用期间发生结构变更冲突 |
| 6 | `TSFG_TRAP_SPAN_EXPIRED` | `r01-t-span-expired` | 访问已失效 Span |
| 7 | `TSFG_TRAP_SPAN_READONLY` | `r01-t-span-readonly` | 写入只读 `ReadSpan` |
| 8 | `TSFG_TRAP_SPAN_ESCAPE` | `r01-t-span-escape` | 非逃逸 Span 试图逃逸词法作用域 |
| 9 | `TSFG_TRAP_UNDEF_NUMERIC` | `r01-t-undefined-numeric-use` | 对 `undefined` 进行数值运算 |
| 10 | `TSFG_TRAP_TDZ` | `r01-t-tdz` | 暂时性死区 / 未初始化访问 |
| 11 | `TSFG_TRAP_NARROW` | `r01-t-narrow` | 范围检查窄化溢出或非空断言失败 |
| 12 | `TSFG_TRAP_OOM` | `r05-execution-abort-oom` | 受管堆或内存预算耗尽 |
| 13 | `TSFG_TRAP_INVALID_HANDLE` | `r01-t-invalid-handle` | 非法或类型不匹配的受管句柄 |
| 14 | `TSFG_TRAP_REMAINDER_ZERO` | `r01-t-remainder-zero` | 整数取余零 |
| 15 | `TSFG_TRAP_SHIFT_COUNT` | `r01-t-shift-count` | 移位计数为负或大于等于位宽 |
| 16 | `TSFG_TRAP_INVALID_UTF8` | `r01-t-invalid-utf8` | 含孤立代理项无法转为严格 UTF-8 视图 |
- **`TsfgStringView`**：`{ const uint8_t* ptr; size_t len; }`，表示严格 UTF-8 字节视图。
- **`TsfgArenaMark`**：24 字节值平面暂存区水位线句柄（`{ size_t offset; uint32_t slot_count; uint32_t reserved; uint64_t mark_gen; }`），支持 `O(1)` 嵌套作用域回卷与过期检测。
- **`TsfgScratchSpan`**：24 字节受纪元保护的值平面暂存切片描述符（`{ uint32_t slot_index; uint32_t len; uint64_t born_gen; uint16_t elem_tag; uint16_t is_mut; uint32_t reserved; }`），与 GC `*GcObject` 指针完全隔离，仅允许定宽标量 `elem_tag`。
- **`TsfgAotShadowFrame`**：移动 GC 阴影栈帧节点，用于向运行时注册原生栈上的受管对象指针。
- **`TsfgHostApi`**：版本化宿主函数指针表（`TSFG_HOST_API_ABI_VERSION = 1`），用于向热更新补丁 DLL 注入运行时回调；新增指针统一追加至结构体末尾，调用方通过 `struct_size` 保持向后兼容。

## 4. `tsfg_runtime.h` 函数分组参考

### 4.1 引擎与模块生命周期
- `uint32_t tsfg_runtime_abi_version(void)` — 返回运行时 ABI 版本号。
- `TsfgEngineHandle tsfg_engine_create(size_t max_heap_bytes, size_t arena_bytes, uint32_t worker_threads)` — 创建运行时引擎、分代 GC 堆与工作线程池。
- `void tsfg_engine_destroy(TsfgEngineHandle engine)` — 释放引擎及其全部资源。
- `void tsfg_engine_enable_profiling(TsfgEngineHandle engine, uint8_t enabled)` — 启用或关闭性能采样。
- `int32_t tsfg_engine_eval_i32(engine, bytecode_ptr, bytecode_len, fn_idx, arg0, arg1, out_val)` — 一次性校验并执行字节码函数，执行后自动回收临时模块。
- `TsfgModuleHandle tsfg_engine_load_module(engine, bytecode_ptr, bytecode_len)` / `tsfg_engine_unload_module` / `tsfg_module_eval_i32` — 加载持久化字节码模块以供高频重复调用。

### 4.2 燃料预算、Trap 与受管异常
- `tsfg_rt_reset_call(eng, fuel, max_depth)` — 在单次调用前重置燃料上限、调用深度上限、Trap 与异常状态。
- `tsfg_rt_enter_nested_budget` / `tsfg_rt_leave_nested_budget` — 为嵌套脚本调用设置局部燃料与深度上限。
- `tsfg_rt_get_fuel` / `tsfg_rt_fuel_step` — 读取剩余燃料或扣减执行步数。
- `tsfg_rt_set_trap` / `tsfg_rt_get_trap` — 设置或读取当前 `TsfgTrapCode`。
- `tsfg_rt_throw` / `tsfg_rt_has_exc` / `tsfg_rt_take_exc` — 抛出、查询或消费当前受管异常值。

### 4.3 GC 阴影栈与受管堆对象
- `tsfg_rt_push_shadow_frame` / `tsfg_rt_pop_shadow_frame` / `tsfg_rt_gc_safepoint` — 注册/弹出原生阴影栈帧并触发安全点。
- `tsfg_rt_alloc_obj`、`tsfg_rt_obj_type_id`、`tsfg_rt_obj_get_scalar`、`tsfg_rt_obj_set_scalar`、`tsfg_rt_obj_get_ref`、`tsfg_rt_obj_set_ref` — 分配并读写受管对象的标量与引用字段（写引用字段自动维护写屏障）。

### 4.4 数组、Span、字符串与集合
- **数组**：`tsfg_rt_alloc_array`、`tsfg_rt_array_len`、`tsfg_rt_array_get`、`tsfg_rt_array_set`、`tsfg_rt_array_push`、`tsfg_rt_array_pop`、`tsfg_rt_array_resize`
- **借用 Span**：`tsfg_rt_alloc_span`、`tsfg_rt_span_release`、`tsfg_rt_span_len`、`tsfg_rt_span_get`、`tsfg_rt_span_set`，以及供静态边界消除循环使用的版本化 C-ABI 快速路径辅助函数 `tsfg_rt_span_is_mutable(eng, span_obj)`（校验存活并返回是否可写）、`tsfg_rt_span_get_unchecked(eng, span_obj, idx)` 与 `tsfg_rt_span_set_unchecked(eng, span_obj, idx, val)`（仅限循环前置块已验证存活、可写性与 `idx < len` 的场景调用，且已追加至 `TsfgHostApi` 末尾保持 `ABI_VERSION = 1` 向后兼容）
- **字符串与控制台**：`tsfg_rt_alloc_string_u16`、`tsfg_rt_string_len`、`tsfg_rt_string_char_code_at`、`tsfg_rt_string_concat`、`tsfg_rt_string_slice`、`tsfg_rt_string_to_case`、`tsfg_rt_string_to_strict_view`、`tsfg_rt_val_to_string`、`tsfg_rt_val_to_string_parts`、`tsfg_rt_console_write`
- **Map / Set**：`tsfg_rt_alloc_map`、`tsfg_rt_map_get/set/has/delete/size/clear`、`tsfg_rt_alloc_set`、`tsfg_rt_set_add/has/delete/size/clear`
- **闭包与全局槽**：`tsfg_rt_alloc_env`、`tsfg_rt_alloc_closure`、`tsfg_rt_global_get`、`tsfg_rt_global_set`

### 4.5 安全整数运算与热更新分发
- **定宽检查**：`tsfg_rt_div_i32`、`tsfg_rt_rem_i32`、`tsfg_rt_div_i64`、`tsfg_rt_rem_i64`、`tsfg_rt_shift_check`
- **热更新分发**：`tsfg_rt_register_hot_native`、`tsfg_rt_register_dynamic_hot_fn`、`tsfg_rt_call_hot`、`tsfg_rt_call_hot_local`

### 4.6 纪元保护值平面暂存区（Value-Plane Scratch Arena）
- `tsfg_rt_arena_mark(eng)` / `tsfg_rt_arena_rewind(eng, mark)` / `tsfg_rt_arena_reset(eng)` — 记录水位线、按 `O(1)` 回卷子作用域或整帧重置暂存区（过期 `mark` 触发 `TSFG_TRAP_SPAN_EXPIRED`）。
- `tsfg_rt_arena_used_bytes(eng)` / `tsfg_rt_arena_peak_bytes(eng)` — 查询当前已用字节与历史峰值水位。
- `tsfg_rt_arena_alloc_span(eng, elem_tag, len, is_mut)` / `tsfg_rt_arena_span_get(eng, span, idx)` / `tsfg_rt_arena_span_set(eng, span, idx, val)` — 零 `GenGc` 分配并读写定宽标量切片：子作用域回卷后父作用域视图仍有效，子视图即便槽位被复用仍稳定触发 `TSFG_TRAP_SPAN_EXPIRED`；受管引用 `elem_tag`/值触发 `TSFG_TRAP_INVALID_HANDLE`；写入只读切片触发 `TSFG_TRAP_SPAN_READONLY`；越界触发 `TSFG_TRAP_BOUNDS`；字节或槽位耗尽触发 `TSFG_TRAP_OOM`。

## 5. 内存与生命周期注意事项

1. **GC 移动安全**：tsfg 使用分代移动 GC。原生代码若跨分配或 `tsfg_rt_gc_safepoint` 持有受管对象指针，必须将其放入已注册的 `TsfgAotShadowFrame` 中，禁止在原生堆或全局变量里裸存未注册的 GC 指针。
2. **错误检查顺序**：调用脚本入口或运行时操作后，优先检查 `tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE`，再检查 `tsfg_rt_has_exc(eng)`。
3. **Span 释放**：通过 `tsfg_rt_alloc_span` 创建的借用视图在使用完毕后必须成对调用 `tsfg_rt_span_release`，以解除底层数组的借用锁定。
4. **值平面暂存区隔离**：`TsfgScratchSpan` 属于值平面线性暂存区，严禁将其地址伪装为 `TSFG_TAG_SPAN` 或传入期望 `*GcObject` 的 `tsfg_rt_span_get` / `tsfg_rt_span_set`。
