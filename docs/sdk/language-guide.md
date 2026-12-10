<!-- SPDX-License-Identifier: MIT -->

# 语言与类型指南

tsfg 采用 TypeScript 语法与类型系统作为前端输入，面向静态编译与游戏引擎运行时。同一份 `.ts` 源码既可编译为字节码在 VM 中运行（适合快速迭代与热更新），也可直接编译为原生机器码（AOT），二者保持一致的类型、控制流、异常和内存语义。

## 1. IDE 类型提示配置

SDK 在 `stdlib/tsfg-prelude.d.ts` 提供了所有内置数值类型、借用视图、暂存区、SIMD 数学原语、二进制编解码游标、ECS 过滤器、GPU Compute v2 内建函数和编译期装饰器的 TypeScript 声明。使用 `tsfgc init` 会自动生成已配置好的 `tsconfig.json`；手工配置时引入该声明文件即可在编辑器中获得准确补全与类型检查：

```json
{
  "compilerOptions": {
    "strict": true,
    "noEmit": true
  },
  "files": [
    "<sdk-dir>/stdlib/tsfg-prelude.d.ts"
  ],
  "include": [
    "src/**/*.ts"
  ]
}
```

## 2. 内置标量类型与语义

| 类型 | 说明与运行时语义 |
| --- | --- |
| `i8`、`i16`、`i32`、`i64`、`isize` | 有符号定宽整数；加减乘按位宽回绕，除以零、取余零及移位计数超出声明位宽（`< 0` 或 `>= 8/16/32/64`）触发确定性 Trap |
| `u8`、`u16`、`u32`、`u64`、`usize` | 无符号定宽整数；算术按位宽回绕，除以零、取余零及移位计数超出声明位宽（`< 0` 或 `>= 8/16/32/64`）触发确定性 Trap |
| `f16`、`f32`、`f64`、`number` | IEEE-754 浮点数（含 binary16 精确舍入）；`number` 固定等价于 `f64`，禁用 fast-math 与隐式 FMA |
| `bool` / `boolean` | 布尔值；跨越原生 ABI 时固定占 1 字节（`0` 或 `1`） |
| `void` / `undefined` / `null` | 严格空值检查始终开启，禁止隐式空值转换 |

### 显式标量转换函数
tsfg 禁止不同定宽数值之间的隐式混算，需通过内置转换函数显式转换（声明位于 `stdlib/tsfg-prelude.d.ts`）：
- **范围检查转换**（越界、NaN 或 Inf 触发 `r01-t-narrow`）：`toI8`、`toU8`、`toI16`、`toU16`、`toI32`、`toU32`、`toI64`、`toU64`、`toIsize`、`toUsize`、`toF16`、`toF32`、`toF64`（以及等价 `i8Checked`..`f64Checked`）。
- **回绕截断转换**：`wrapI8`、`wrapU8`、`wrapI16`、`wrapU16`、`wrapI32`、`wrapU32`、`wrapI64`、`wrapU64`、`wrapIsize`、`wrapUsize`。
- **等宽位重解释**：`f16ToU16Bits`、`u16BitsToF16`、`f32ToU32Bits`、`u32BitsToF32`、`f64ToU64Bits`、`u64BitsToF64`。
- **内置 `Math` 数学库**：支持常量 `PI`、`E`、`SQRT2`、`LN2`、`LN10`，以及方法 `abs`、`min`、`max`、`floor`、`ceil`、`round`、`trunc`、`sqrt`、`pow`、`sin`、`cos`、`tan`、`atan2`、`log`、`exp`、`imul`、`clz32`、`fround`、`sign`（为保证确定性执行，不包含非确定性的 `Math.random`）。

### 执行预算与控制台输出
- **燃料（Fuel）与调用深度**：默认单次调用上限为 `fuel = 100000`、`maxDepth = 64`。每次函数入口计费 1、每次循环回边/条件检查计费 1，超限时分别触发 `r01-t-fuel` 与 `r01-t-depth` Trap。
- **控制台输出**：支持 `console.log`（写入 `stdout`）、`console.warn` / `console.error` / `console.assert`（写入 `stderr`）。`@system` 与 `@gpu_kernel` 内仍禁止调用宿主 I/O。

## 3. 数组、借用视图、暂存区与字符串

### 密集数组 `T[]` / `Array<T>`
- 同构、连续内存存储，带长度与容量，支持 `push`、`pop`、`shift`、`unshift`、`slice`、`splice`、`sort`（稳定排序，支持自定义比较函数或默认 UTF-16 字典序）、`reverse`、`concat`、`join`、`indexOf`、`lastIndexOf`、`includes`、`map`、`filter`、`reduce`、`forEach`、`find`、`findIndex`、`some`、`every`、`fill` 等常用方法。
- 下标读取 `xs[i]` 在越界时触发确定性 `r01-t-bounds`（`TSFG_TRAP_BOUNDS`）Trap，不存在稀疏数组洞；数组解构中的带默认值绑定（如 `const [p, q = 2] = [1]`）在元素缺失或为 `undefined` 时安全回退到默认值。

### 借用视图 `ReadSpan<T>` / `Span<T>` 与广义边界消除
通过 `readSpan(owner, start, length)` 和 `mutSpan(owner, start, length)` 创建对数组切片的只读或可变借用视图：

```ts
export function sumSlice(data: i32[], start: u32, len: u32): i32 {
  const view: ReadSpan<i32> = readSpan(data, start, len);
  let total: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    total = (total + view[i]) as i32;
  }
  return total;
}
```

借用期间底层容器结构受借用检查保护，防止并发扩容或悬挂视图，且视图不可逃逸其借用作用域。对不可重绑 `const` 借用视图（`ReadSpan<T>`、`Span<T>`、`ReadScratchSpan<T>`、`ScratchSpan<T>`、`StorageReadBuffer<T>`、`StorageBuffer<T>` 或 `Query` 列切片），当循环满足非负有界初值 `initExpr`（预头验证 `0 <= init && bound <= view.length`）、精确单位步长 `+1`、无体内修改归纳变量、条件 `i < bound` 与精确访问 `view[i]`（含循环不变量偏移）时，AOT 后端会消除循环体内重复越界分支并完整保留 `Semantic Fuel` 与 `VM === AOT` 等价性。

### 纪元保护值平面暂存区（`withScratch` / `ScratchArena` / `ScratchSpan<T>`）
热路径需要临时数组缓冲但禁止触发分代 GC 分配时，使用 `withScratch` 在运行时线性值平面暂存区（`ValueArena`）中零堆分配申请定宽标量切片：

```ts
@no_alloc
@no_gc
@no_host_io
export function histogramSum(src: ReadSpan<u32>): u32 {
  return withScratch((arena: ScratchArena): u32 => {
    const counts: ScratchSpan<u32> = arena.allocSpan<u32>(16);
    const snap: ReadScratchSpan<u32> = arena.allocReadSpan<u32>(src);
    for (let i: u32 = 0; i < snap.length; i++) {
      const b: u32 = snap[i] & 15;
      counts[b] = counts[b] + 1;
    }
    let acc: u32 = 0;
    for (let i: u32 = 0; i < counts.length; i++) {
      acc = acc + counts[i] * (i + 1);
    }
    return acc;
  });
}
```

- **语言表面**：
  - `withScratch<R>(body: (arena: ScratchArena) => R): R` — 进入作用域自动记录 `ValueArena` 水位线（`mark`），退出时无论正常返回还是受管异常展开（`throw`）均必定 `O(1)` 回卷释放；在 `@system` 并行 Worker 中自动绑定当前线程独立 `ValueArena`，零锁竞争。
  - `ScratchArena.allocSpan<T>(length: u32): ScratchSpan<T>` — 分配可写零初始化暂存切片。
  - `ScratchArena.allocReadSpan<T>(source: ReadSpan<T> | ReadScratchSpan<T> | ReadonlyArray<T>): ReadScratchSpan<T>` — 从已有只读切片或数组拷贝构造只读暂存切片。
- **元素类型约束（`r01-scratch-managed-elem`）**：`T` 仅允许 14 种定宽数值标量（`bool`、`i8`、`u8`、`i16`、`u16`、`f16`、`i32`、`u32`、`f32`、`i64`、`u64`、`isize`、`usize`、`f64`）。传入 `string`、普通 `class`、数组、闭包、`Map`/`Set` 等受管引用类型时，前端与 Core IR 校验器静态报错 `r01-scratch-managed-elem`。
- **编译期防逃逸（`r03-scratch-escape`）**：`arena` 形参及由此分配的任何 `ScratchSpan<T>` / `ReadScratchSpan<T>` 严禁作为 `withScratch` 回调返回值、严禁赋值给外层词法变量或模块全局槽、严禁存入对象字段或数组元素、严禁被逃逸闭包捕获；违者在编译期与 LSP 均触发 `r03-scratch-escape`。对于返回类型不含暂存视图的环境声明宿主函数（`declare function`，见下节 5.1），允许在 `withScratch` 作用域内直接以非逃逸实参传入 `ScratchSpan<T>` / `ReadScratchSpan<T>`，在 VM 与 AOT 下均可零 GC 分配直读暂存切片数据。
- **效果与运行期纵深防御**：`withScratch`、`allocSpan`/`allocReadSpan` 与 `ScratchSpan` 下标读写均为零 `heap_alloc`、零 `gc_touch`、零 `host_io`，在 `@no_alloc`、`@no_gc` 与 `@system` 中完全合法。运行期越界触发 `r01-t-bounds`，写入 `ReadScratchSpan` 触发 `r01-t-span-readonly`，过期水位/切片触发 `r01-t-span-expired`，暂存区容量溢出触发 `r05-execution-abort-oom`（`TSFG_TRAP_OOM`）。

### 字符串 `string` 与 `StringView`
- `string` 是由运行时 GC 管理的不可变文本类型，保持 TypeScript UTF-16 码元索引与切片语义，支持 `length`、`charAt`、`charCodeAt`、`slice`、`substring`、`indexOf`、`lastIndexOf`、`startsWith`、`endsWith`、`includes`、`repeat`、`padStart`、`padEnd`、`replace`、`replaceAll`、`trim`、`toUpperCase`、`toLowerCase`、`concat`、`split`。
- `StringView` 通过 `stringView(s)`（严格 UTF-8，含孤立代理项触发 `r01-t-invalid-utf8`）或 `stringViewLossy(s)`（孤立代理项替换为 U+FFFD）构造，支持只读属性 `byteLength: u32`、方法 `byteAt(index: u32): u8`（越界触发 `r01-t-bounds`）以及 `stringFromUtf8(v)` / `stringViewToString(v)`。

### 集合类型 `Map<K, V>` 与 `Set<T>`
支持运行时管理的 `Map` 与 `Set`，提供 `get`、`set`、`has`、`delete`、`size`、`clear`、`add` 以及 `keys()`、`values()`、`entries()`，并支持 `for (const [k, v] of map)`、`for (const [k, v] of map.entries())` 与 `for (const v of set)` 等按插入顺序迭代。

## 4. 值平面 SIMD 数学与显式端序二进制编解码

### 4.1 固定布局值平面数学原语（`Vec2f`、`Vec3f`、`Vec4f`、`Quatf`、`Mat4f`）

5 个内置不可变按值数学类型均位于值平面（零 `GenGc` 分配，可直接作为 `@value` / `@component` 字段并在 `@no_alloc`/`@no_gc`/`@system` 热路径使用），与 C / Zig / SPIR-V 保持严格内存布局一致：

| 类型 | 字段 | 内存布局与对齐 |
| --- | --- | --- |
| `Vec2f` | `readonly x: f32; readonly y: f32` | 8 字节 |
| `Vec3f` | `readonly x: f32; readonly y: f32; readonly z: f32` | 12 字节有效载荷，16 字节对齐填充 ABI 布局 |
| `Vec4f` | `readonly x: f32; readonly y: f32; readonly z: f32; readonly w: f32` | 16 字节，16 字节对齐 |
| `Quatf` | `readonly x: f32; readonly y: f32; readonly z: f32; readonly w: f32` | 16 字节，16 字节对齐 |
| `Mat4f` | 列主序 `readonly c0: Vec4f; readonly c1: Vec4f; readonly c2: Vec4f; readonly c3: Vec4f` | 64 字节，16 字节对齐 |

标准前奏提供 **25 个**严格 IEEE-754 零隐式 FMA 纯函数算子（由 VM 与 AOT 共享单一真源实现，固定左结合加括号归约顺序，确保含 `-0.0`、`NaN`、次正规数在内全部输入在 `VM === AOT(x86-64-v2) === AOT(avx2)` 三路逐位一致）：

- **构造器（8 个）**：`vec2f(x, y)`、`vec3f(x, y, z)`、`vec4f(x, y, z, w)`、`quatfIdentity()`、`quatfFromAxisAngle(axis, angleRad)`、`mat4fIdentity()`、`mat4fPerspective(fovYRad, aspect, near, far)`、`mat4fTRS(translation, rotation, scale)`
- **向量算子（11 个）**：`vecAdd(a, b)`、`vecSub(a, b)`、`vecMul(a, b)`、`vecScale(v, s)`、`vecDot(a, b)`、`vecCross(a, b)`、`vecLength(v)`、`vecLengthSq(v)`、`vecNormalize(v)`、`vecLerp(a, b, t)`、`vecClamp(v, min, max)`
- **四元数算子（3 个）**：`quatMul(a, b)`、`quatSlerp(a, b, t)`、`quatRotateVec3(q, v)`
- **矩阵算子（3 个）**：`mat4Mul(a, b)`、`mat4Transpose(m)`、`mat4TransformVec4(m, v)`

> 将 `Vec2f..Mat4f` 传入期望 `unknown`、接口或动态联合的位置会触发 `value_box` 装箱效果，在 `@no_alloc` / `@no_gc` 函数中被静态拦截。

### 4.2 显式端序零分配二进制编解码器（`ByteReader` / `ByteWriter`）

通过 `byteReader(view: ReadSpan<u8> | ReadScratchSpan<u8>): ByteReader` 与 `byteWriter(view: Span<u8> | ScratchSpan<u8>): ByteWriter` 构造栈上值平面游标，零堆分配完成网络协议包、快照与资产文件编解码：

```ts
@no_alloc
@no_gc
@no_host_io
export function encodePacket(dst: ScratchSpan<u8>, magic: u32, pos: Vec2f): u32 {
  const w: ByteWriter = byteWriter(dst);
  w.writeU32LE(magic);
  w.writeF32LE(pos.x);
  w.writeF32LE(pos.y);
  return w.offset;
}
```

- **游标属性与定位**：`readonly offset: u32`、`readonly remaining: u32`、`seek(offset: u32): void`。
- **显式端序读取（18 个）**：`readU8`、`readI8`、`readU16LE`/`readU16BE`、`readI16LE`/`readI16BE`、`readI32LE`/`readI32BE`、`readU32LE`/`readU32BE`、`readI64LE`/`readI64BE`、`readU64LE`/`readU64BE`、`readF32LE`/`readF32BE`、`readF64LE`/`readF64BE`。
- **显式端序写入（18 个）**：`writeU8`、`writeI8`、`writeU16LE`/`writeU16BE`、`writeI16LE`/`writeI16BE`、`writeI32LE`/`writeI32BE`、`writeU32LE`/`writeU32BE`、`writeI64LE`/`writeI64BE`、`writeU64LE`/`writeU64BE`、`writeF32LE`/`writeF32BE`、`writeF64LE`/`writeF64BE`。
- **安全保障**：`ByteReader` / `ByteWriter` 纳入非逃逸借用作用域与活跃借用冲突保护；剩余字节不足或 `seek` 越界时确定性触发 `r01-t-bounds`，且游标位置与底层缓冲保证零部分脏写。

## 5. 类、泛型与函数

- **普通 `class`**：字段集合在声明结束后固定，由分代移动 GC 管理，支持单继承、方法覆写与构造函数。
- **泛型与 `interface`**：`interface`、类型别名、条件类型、映射类型和泛型在编译期完成类型检查与单态化特化，零运行时反射开销。跨原生 ABI 导出的函数必须使用具体类型（不能导出未特化泛型）。
- **闭包**：支持词法作用域捕获；修改外层变量时自动分配受管环境槽。
- **异常与内置 `Error`**：支持 `try` / `catch` / `finally` / `throw` 及内置受管 `Error` 类（`new Error(message?)`，包含 `name: string` 与 `message: string`，支持 `class MyError extends Error` 子类继承与 `instanceof Error` 判断）。严格模式下 `catch (e)` 绑定变量默认为 `unknown`，访问成员前需使用 `instanceof`（如 `if (e instanceof Error) { return e.message; }`）或类型守卫收窄，直接读取未收窄 `unknown` 属性触发 `r01-unknown-narrowing`；不支持未经收窄的 `e as Error` 强制断言。受管异常仅在 tsfg 受管逻辑内部传播，跨越 C/Zig ABI 边界时通过运行时状态接口查询（`tsfg_rt_has_exc` / `tsfg_rt_take_exc`）。

### 5.1 宿主原生 FFI（`declare function`）

tsfg 脚本可通过顶层 `declare function` 直接声明并调用由 C/C++/Zig 宿主注册的原生函数，在 VM（`.tbc`）与 AOT（`--mode hot-dll` / `--mode hot-so`）双后端保持完全一致的调用、异常与 Trap 语义：

```ts
declare function hostAdd(a: i32, b: i32): i32;
declare function hostSubmitBytes(buf: ReadScratchSpan<u8>, len: u32): u32;

export function submitFrame(x: i32, y: i32): u32 {
  const sum: i32 = hostAdd(x, y);
  return withScratch((arena: ScratchArena): u32 => {
    const pkt: ScratchSpan<u8> = arena.allocSpan<u8>(4);
    const w: ByteWriter = byteWriter(pkt);
    w.writeI32LE(sum);
    return hostSubmitBytes(pkt, w.offset);
  });
}
```

- **宿主绑定**：嵌入宿主在执行脚本前调用 `tsfg_rt_register_host_fn(eng, "hostAdd", cb)` 注册 `TsfgHotNativeFn` 回调（详见 [C/C++ 嵌入与 ABI 参考](embedding-c-abi.md)）。VM 经 `OP_CALL_HOST`、AOT 经 `TsfgHostApi.call_host_fn` 路由到同一引擎注册表。
- **支持的参数与返回类型**：支持全部定宽标量、`bool`、`string`、受管数组/对象以及在 `withScratch` 作用域内的非逃逸 `ScratchSpan<T>` / `ReadScratchSpan<T>` 实参（要求 `declare function` 的返回类型本身不是暂存视图类型；宿主侧可通过 `tsfg_rt_scratch_span_len_h` / `tsfg_rt_scratch_span_get_h` 零 GC 分配读取切片内容）。
- **未注册 Fail-Closed 保护**：调用尚未注册（或已注销）的 `declare function` 不会静默返回 `undefined`，而是确定性触发 `r01-t-invalid-handle`（`TSFG_TRAP_INVALID_HANDLE`）Trap。
- **效果约束**：调用 `declare function` 携带 `host_call` 效果，因此在 `@no_host_io`、`@system` 与 `@gpu_kernel` 内会被静态拒绝。

## 6. 编译期标记、ECS v2 与 GPU Compute v2

`stdlib/tsfg-prelude.d.ts` 定义了面向游戏数据布局、并行 ECS 与 GPU 计算的编译期标记与原语：

| 标记 / 类型 | 用途 |
| --- | --- |
| `@value` / `@tsfgValue` | 将类声明为固定内存布局的值类型 |
| `@component` / `@tsfgComponent` | 声明固定布局的 ECS 组件，供列式存储与系统查询使用 |
| `@abi` | 声明跨宿主稳定内存布局的 ABI 数据结构（需配合 `@value` 固定布局值类使用，如 `@value @abi class FrameCfg { dtMs: i32 = 16; }`） |
| `@system` | 声明 ECS 系统函数，配合 `Query<T>` 表达读写依赖与过滤器，支持并行调度及纯值 SoA 内核 `x86-64-v2`/`AVX2` 双 ISA 多版本发射 |
| `@gpu_kernel` | 声明可编译为 SPIR-V 并在 Vulkan 1.3 后端执行的计算内核函数（支持 1D/2D/3D `workgroupSize`） |
| `@no_alloc` / `@no_gc` / `@no_host_io` | 声明业务热路径函数的静态调用图效果门禁，分别禁止传递性堆分配（`heap_alloc`）、GC 触碰/写屏障/受管异常（`gc_touch`）与宿主控制台 I/O（`host_io`） |
| `@must_use` | 标记返回值必须被消费的函数；直接作为表达式语句丢弃返回值时触发 `r01-must-use-ignored`（可用显式 `void expr` 抑制） |
| `assertNever(v, msg?)` | 零开销编译期穷尽守卫（参数类型为 `never`）；遗漏枚举或判别联合分支时编译期报错，运行期若异常触达则触发零分配 `r01-t-narrow` Trap |
| `Handle<T>` | 带 `index` 与 `generation` 的安全代际句柄，避免悬空引用 |

### 6.1 ECS 查询过滤器（`With`/`Without`/`Changed`）与确定性 `CommandBuffer`

`Query<T>` 除 `Read<T>` 与 `Write<T>` 外，支持三种零解构开销过滤器及并行延迟结构变更句柄 `CommandBuffer`：

```ts
@system
@no_alloc
@no_gc
export function updateAgents(
  q: Query<[Read<Position>, Write<Velocity>, With<AgentState>, Without<SleepingTag>, Changed<SimParams>]>,
  cmds: CommandBuffer,
): void {
  for (const [pos, vel] of q) {
    vel.vx = vel.vx + pos.x * 0.01;
    if (vel.vx > 10.0) {
      cmds.spawn(new Position());
    }
  }
}
```

- **拓扑过滤 `With<T>` / `Without<T>`**：仅参与 Archetype 位掩码匹配（`required_mask` / `excluded_mask`），`QueryRow<T>` 自动将其从 `for-of` 解构元组中剔除，不引入读写冲突边；参数类型 `T` 必须带 `@component`，否则静态报 `r10-component-nonvalue`。
- **脏版本过滤 `Changed<T>`**：每个 `DynamicColumn` 维护单调 `last_changed_tick`，仅当 `Write<T>` 系统运行或 `.tmeta` 热调事务修改该列时递增；`Changed<T>` 在 Chunk 入口按 `O(1)` 比较 `last_changed_tick > system_last_seen_tick`，未变更帧跳过未脏 Chunk。
- **多线程确定性 `CommandBuffer`**：`@system` 可选声明第二个上下文参数 `cmds: CommandBuffer`，提供：
  - `cmds.spawn(...components: readonly unknown[]): Handle<unknown>`
  - `cmds.despawn(entity: Handle<unknown>): void`
  - `cmds.addComponent<T>(entity: Handle<unknown>, component: T): void`
  - `cmds.removeComponent<T>(entity: Handle<unknown>): void`
  各并行 Worker 线程无锁写入独立命令缓冲；当前调度 Wave 全部任务完成后，主调度器按确定性四元复合键 `(system_idx, chunk_id, row_idx, local_seq)` 全序归并提交并更新双层列存储，确保 1 线程与多线程执行结果及全部实体 `Handle` 代际 SHA-256 逐位一致。对已失效 `Handle` 的重复变更按确定性规则安全忽略并记入统计。
- **防逃逸约束（`r10-cmdbuf-escape` 与 `r10-query-row-escape`）**：
  - `CommandBuffer` 仅允许作为 `@system` 形参并在直接调用接收者位置使用，任何返回、别名赋值、字段存储、传参或闭包捕获均在编译期与 LSP 报 **`r10-cmdbuf-escape`**。
  - 在 `for (const [a, b] of query)` 循环中，解构出的组件行绑定仅允许直接字段读取（`a.x`）与 `Write<T>` 授权下的直接字段写入（`b.x = nextX`）；任何别名赋值、`return`、闭包捕获、传参或对象展开拷贝（`{ ...a }`）均报 **`r10-query-row-escape`**。

### 6.2 GPU Compute v2（3D 工作组、共享内存与 32 位整型原子）

`@gpu_kernel` 支持 1D/2D/3D 工作组维度、工作组共享内存与 32 位整型确定性原子操作：

```ts
@gpu_kernel({ workgroupSize: [16, 16, 1] })
export function tileHistogram(
  input: StorageReadBuffer<u32>,
  outBuckets: StorageBuffer<u32>,
): void {
  const shared: WorkgroupShared<u32> = declareWorkgroupShared<u32>(256);
  const lid: u32 = gpuLocalInvocationIndex();
  const gid: u32 = gpuGlobalInvocationIdX();
  shared[lid] = 0;
  gpuWorkgroupBarrier();
  if (gid < input.length) {
    const bucket: u32 = input[gid] & 255;
    gpuAtomicAdd(shared, bucket, 1);
  }
  gpuWorkgroupBarrier();
  const localCount: u32 = shared[lid];
  if (localCount > 0) {
    gpuAtomicAdd(outBuckets, lid, localCount);
  }
}
```

- **3D 工作组与坐标内建函数**：
  - 装饰器支持 `@gpu_kernel({ workgroupSize: 256 })` 或 `@gpu_kernel({ workgroupSize: [x, y, z] })`，要求 `x >= 1 && y >= 1 && z >= 1 && x * y * z <= 1024`，违者静态报 **`r11-gpu-workgroup-size`**。
  - 内建索引函数：`gpuGlobalInvocationIdX/Y/Z()`、`gpuLocalInvocationIdX/Y/Z()`、`gpuWorkgroupIdX/Y/Z()`、`gpuLocalInvocationIndex()`（仅限 `@gpu_kernel` 内调用）。
- **工作组共享内存与同步栅栏**：
  - `declareWorkgroupShared<T>(count: u32): WorkgroupShared<T>`：`count` 必须为编译期正整数常量，`T` 限 32 位定宽标量或固定布局 `@value` 结构体；编译器静态汇总单 Kernel 内全部共享内存字节数，超过 Vulkan 1.3 最小保证的 **`16,384` 字节（16 KiB）** 时静态报 **`r11-gpu-shared-limit`**。
  - `gpuWorkgroupBarrier(): void`：发射 SPIR-V `OpControlBarrier(Workgroup, Workgroup, AcquireRelease | WorkgroupMemory)`，同步同一工作组内的所有调用与共享内存可见性。
- **9 个 32 位整型原子操作**：
  - `gpuAtomicAdd`、`gpuAtomicSub`、`gpuAtomicMin`、`gpuAtomicMax`、`gpuAtomicAnd`、`gpuAtomicOr`、`gpuAtomicXor`、`gpuAtomicExchange`、`gpuAtomicCompareExchange`（目标类型为 `StorageBuffer<T>` 或 `WorkgroupShared<T>`，元素类型限定 `i32 | u32`，返回修改前的旧值）。
  - 对 `f32`、`f64`、`bool` 或只读 `StorageReadBuffer` 调用原子操作静态报 **`r11-gpu-atomic-type`**。

### 6.3 静态效果门禁与必检返回值
- **调用图效果闭包**：`@no_alloc`、`@no_gc`、`@no_host_io` 覆盖整条跨模块调用链（含隐式闭包环境分配 `alloc_env`、`Map`/`Set` `for-of` 迭代快照、`arr.sort()` 临时排序缓冲、`@value` 及 `Vec2f..Mat4f` 装箱 `value_box`、新建字符串及写屏障引用赋值），违规时 `tsfgc` 与 `tsfg-lsp` 分别输出 `r03-effect-no-alloc`、`r03-effect-no-gc`、`r03-effect-no-host-io` 及最短违规调用链；LSP `hover` 与函数顶部 CodeLens 直接展示推导效果摘要。
- **必检返回值**：除标注 `@must_use` 的自定义函数外，内置借用视图构造器（`readSpan`、`mutSpan`、`stringView`、`stringViewLossy`）同样受 `r01-must-use-ignored` 保护。

## 7. 语言支持矩阵

为了保证确定性语义、固定布局和零 JS 引擎依赖，语言特性按以下边界分级：

| 分类 | 特性范围 | 说明 |
| --- | --- | --- |
| **完整支持** | 标量（`i8..u64`、`isize`/`usize`、`f16`/`f32`/`f64`/`number`、`bool`）、显式转换与位重解释、内置 `Math` 数学子集、数组与元组、`ReadSpan`/`Span`、纪元暂存区（`withScratch`/`ScratchArena`/`ScratchSpan<T>`/`ReadScratchSpan<T>`）、SIMD 值平面数学（`Vec2f`/`Vec3f`/`Vec4f`/`Quatf`/`Mat4f` 25 个严格 IEEE-754 零 FMA 算子）、显式端序零分配二进制视图（`ByteReader`/`ByteWriter`）、`string` 常用方法、`StringView`、`Map`/`Set` 及 `for-of` 迭代、对象/数组解构（含可选属性、元素默认值与数组剩余解构 `...rest`）、数组/对象展开（`[...a]`、`{ ...o }`）、`switch`（含 fall-through）、可选链（`?.`、`?.()`、`?.[i]`）、空值合并 `??`、非空断言 `!`、闭包与词法捕获、`class` 单继承/多态/`abstract`/访问器、`interface`/联合与判别联合/泛型单态化/类型守卫、`enum`（含 `const enum`）、`try`/`catch`/`finally`/`throw`（含内置 `Error`）、多文件 ES 模块与 `.tpkg` 依赖、ECS（`@component`/`@system`/`Query`/`Read`/`Write`/`With`/`Without`/`Changed`/`CommandBuffer`/`Handle<T>`）、GPU Compute v2（3D `@gpu_kernel`/`WorkgroupShared`/`gpuWorkgroupBarrier`/9 个 `gpuAtomic*`）、效果与守卫（`@value`/`@abi`/`@no_alloc`/`@no_gc`/`@no_host_io`/`@must_use`/`assertNever`） | VM 与 AOT 保持逐位一致语义 |
| **受限支持** | 静态数值混算与隐式转换 | 禁止不同定宽数值之间隐式混算，需使用 `toI32` / `wrapI32` 等显式转换；幂运算 `**` 按 IEEE-754 `f64` 求值并返回 `f64` |
| **受限支持** | 类字段与对象结构 | 对象字段布局在编译期固定，不支持动态增删属性或原型链修改 |
| **显式禁止** | `.js`/`.mjs`/`.cjs` 输入或导入、`any`、`eval`、`new Function`、`Proxy`、`Reflect`、`delete`、`with`、`==`/`!=`、动态 `import()`、`var`、原型链篡改（`__proto__`） | 编译器返回确定性 `r01-*` 拒绝诊断 |
| **未实现** | `async`/`await`、生成器（`function*`/`yield`）、`RegExp`、`BigInt`（`1n`）、`Symbol`、TypedArray（`Int32Array` 等）、`JSON.parse`/`JSON.stringify`、`Promise`、`Date`、`for-in`、`Object.keys`/`Object.entries`、`Array.isArray`、浏览器/Node 宿主 API | 编译期拒绝，不依赖外部 JS 运行时 |
