<!-- SPDX-License-Identifier: MIT -->

# 语言与类型指南

tsfg 采用 TypeScript 语法与类型系统作为前端输入，面向静态编译与游戏引擎运行时。同一份 `.ts` 源码既可编译为字节码在 VM 中运行（适合快速迭代与热更新），也可直接编译为原生机器码（AOT），二者保持一致的类型、控制流、异常和内存语义。

## 1. IDE 类型提示配置

SDK 在 `stdlib/tsfg-prelude.d.ts` 提供了所有内置数值类型、借用视图和编译期装饰器的 TypeScript 声明。在项目的 `tsconfig.json` 中引入该声明文件即可在编辑器中获得准确补全与类型检查：

```json
{
  "compilerOptions": {
    "strict": true,
    "noEmit": true
  },
  "include": [
    "src/**/*.ts",
    "E:/sdk/tsfg-windows-x64-sdk/stdlib/tsfg-prelude.d.ts"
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
- **范围检查转换**（越界、NaN 或 Inf 触发 `r01-t-narrow`）：`toI8`、`toU8`、`toI16`、`toU16`、`toI32`、`toU32`、`toI64`、`toU64`、`toIsize`、`toUsize`、`toF16`、`toF32`、`toF64`（以及等价 `i32Checked`、`checked_<dst>_from_<src>`）。
- **回绕截断转换**：`wrapI8`、`wrapU8`、`wrapI16`、`wrapU16`、`wrapI32`、`wrapU32`、`wrapI64`、`wrapU64`、`wrapIsize`、`wrapUsize`。
- **等宽位重解释**：`f16ToU16Bits`、`u16BitsToF16`、`f32ToU32Bits`、`u32BitsToF32`、`f64ToU64Bits`、`u64BitsToF64`。
- **内置 `Math` 数学库**：支持常量 `PI`、`E`、`SQRT2`、`LN2`、`LN10`，以及方法 `abs`、`min`、`max`、`floor`、`ceil`、`round`、`trunc`、`sqrt`、`pow`、`sin`、`cos`、`tan`、`atan2`、`log`、`exp`、`imul`、`clz32`、`fround`、`sign`（为保证确定性执行，不包含非确定性的 `Math.random`）。

### 执行预算与控制台输出
- **燃料（Fuel）与调用深度**：默认单次调用上限为 `fuel = 100000`、`maxDepth = 64`。每次函数入口计费 1、每次循环回边/条件检查计费 1，超限时分别触发 `r01-t-fuel` 与 `r01-t-depth` Trap。
- **控制台输出**：支持 `console.log`（写入 `stdout`）、`console.warn` / `console.error` / `console.assert`（写入 `stderr`）。`@system` 与 `@gpu_kernel` 内仍禁止调用宿主 I/O。

## 3. 数组、借用视图与字符串

### 密集数组 `T[]` / `Array<T>`
- 同构、连续内存存储，带长度与容量，支持 `push`、`pop`、`shift`、`unshift`、`slice`、`splice`、`sort`（稳定排序，支持自定义比较函数或默认 UTF-16 字典序）、`reverse`、`concat`、`join`、`indexOf`、`lastIndexOf`、`includes`、`map`、`filter`、`reduce`、`forEach`、`find`、`findIndex`、`some`、`every`、`fill` 等常用方法。
- 下标读取 `xs[i]` 在越界时触发确定性 `r01-t-bounds`（`TSFG_TRAP_BOUNDS`）Trap，不存在稀疏数组洞；数组解构中的带默认值绑定（如 `const [p, q = 2] = [1]`）在元素缺失或为 `undefined` 时安全回退到默认值。

### 借用视图 `ReadSpan<T>` / `Span<T>`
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

借用期间底层容器结构受借用检查保护，防止并发扩容或悬挂视图，且视图不可逃逸其借用作用域。对不可重绑 `const` 借用视图（`ReadSpan<T>`、`Span<T>`、`StorageReadBuffer<T>`、`StorageBuffer<T>` 或 `Query` 列切片），当循环满足非负常量初值、精确单位步长 `+1`、无体内修改归纳变量、条件 `i < bound`（`i32` 附带非溢出预头守卫）与精确访问 `view[i]` 时，AOT 后端会消除循环体内重复越界分支并完整保留 `Semantic Fuel` 与 `VM === AOT` 等价性。

### 字符串 `string` 与 `StringView`
- `string` 是由运行时 GC 管理的不可变文本类型，保持 TypeScript UTF-16 码元索引与切片语义，支持 `length`、`charAt`、`charCodeAt`、`slice`、`substring`、`indexOf`、`lastIndexOf`、`startsWith`、`endsWith`、`includes`、`repeat`、`padStart`、`padEnd`、`replace`、`replaceAll`、`trim`、`toUpperCase`、`toLowerCase`、`concat`、`split`。
- `StringView` 通过 `stringView(s)`（严格 UTF-8，含孤立代理项触发 `r01-t-invalid-utf8`）或 `stringViewLossy(s)`（孤立代理项替换为 U+FFFD）构造，支持只读属性 `byteLength: u32`、方法 `byteAt(index: u32): u8`（越界触发 `r01-t-bounds`）以及 `stringFromUtf8(v)` / `stringViewToString(v)`。

### 集合类型 `Map<K, V>` 与 `Set<T>`
支持运行时管理的 `Map` 与 `Set`，提供 `get`、`set`、`has`、`delete`、`size`、`clear`、`add` 以及 `keys()`、`values()`、`entries()`，并支持 `for (const [k, v] of map)`、`for (const [k, v] of map.entries())` 与 `for (const v of set)` 等按插入顺序迭代。

## 4. 类、泛型与函数

- **普通 `class`**：字段集合在声明结束后固定，由分代移动 GC 管理，支持单继承、方法覆写与构造函数。
- **泛型与 `interface`**：`interface`、类型别名、条件类型、映射类型和泛型在编译期完成类型检查与单态化特化，零运行时反射开销。跨原生 ABI 导出的函数必须使用具体类型（不能导出未特化泛型）。
- **闭包**：支持词法作用域捕获；修改外层变量时自动分配受管环境槽。
- **异常与内置 `Error`**：支持 `try` / `catch` / `finally` / `throw` 及内置受管 `Error` 类（`new Error(message?)`，包含 `name: string` 与 `message: string`，支持 `class MyError extends Error` 子类继承与 `instanceof Error` 判断）。严格模式下 `catch (e)` 绑定变量默认为 `unknown`，访问成员前需使用 `instanceof`（如 `if (e instanceof Error) { return e.message; }`）或类型守卫收窄，直接读取未收窄 `unknown` 属性触发 `r01-unknown-narrowing`；不支持未经收窄的 `e as Error` 强制断言。受管异常仅在 tsfg 受管逻辑内部传播，跨越 C/Zig ABI 边界时通过运行时状态接口查询（`tsfg_rt_has_exc` / `tsfg_rt_take_exc`）。

## 5. 编译期标记与 ECS / GPU 声明

`stdlib/tsfg-prelude.d.ts` 定义了以下面向游戏数据布局与并行的编译期标记与辅助类型：

| 标记 / 类型 | 用途 |
| --- | --- |
| `@value` / `@tsfgValue` | 将类声明为固定内存布局的值类型 |
| `@component` / `@tsfgComponent` | 声明固定布局的 ECS 组件，供列式存储与系统查询使用 |
| `@abi` | 声明跨宿主稳定内存布局的 ABI 数据结构（需配合 `@value` 固定布局值类使用，如 `@value @abi class V { ... }`） |
| `@system` | 声明 ECS 系统函数，配合 `Query<[Read<A>, Write<B>]>` 表达读写依赖以支持并行调度 |
| `@gpu_kernel` | 声明可编译为 SPIR-V 并在 Vulkan 1.3 后端执行的计算内核函数 |
| `@no_alloc` / `@no_gc` / `@no_host_io` | 声明业务热路径函数的静态调用图效果门禁，分别禁止传递性堆分配（`heap_alloc`）、GC 触碰/写屏障/受管异常（`gc_touch`）与宿主控制台 I/O（`host_io`） |
| `@must_use` | 标记返回值必须被消费的函数；直接作为表达式语句丢弃返回值时触发 `r01-must-use-ignored`（可用显式 `void expr` 抑制） |
| `assertNever(v, msg?)` | 零开销编译期穷尽守卫（参数类型为 `never`）；遗漏枚举或判别联合分支时编译期报错，运行期若异常触达则触发零分配 `r01-t-narrow` Trap |
| `Handle<T>` | 带 `index` 与 `generation` 的安全代际句柄，避免悬空引用 |

### 静态效果门禁与 `Query` 行视图防逃逸
- **调用图效果闭包**：`@no_alloc`、`@no_gc`、`@no_host_io` 覆盖整条跨模块调用链（含隐式闭包环境分配 `alloc_env`、`Map`/`Set` `for-of` 迭代快照、`arr.sort()` 临时排序缓冲、`@value` 装箱（`value_box`，含传入 `unknown`/接口/联合形参及字段/元素存储）、新建字符串及写屏障引用赋值），违规时 `tsfgc` 与 `tsfg-lsp` 分别输出 `r03-effect-no-alloc`、`r03-effect-no-gc`、`r03-effect-no-host-io` 及最短违规调用链；LSP `hover` 会直接展示函数推导效果摘要。
- **必检返回值**：除标注 `@must_use` 的自定义函数外，内置借用视图构造器（`readSpan`、`mutSpan`、`stringView`、`stringViewLossy`）同样受 `r01-must-use-ignored` 保护。
- **`Query` 行视图非逃逸**：在 `@system` 的 `for (const [a, b] of query)` 循环中，解构出的组件行绑定仅允许直接字段读取（`a.x`）与在 `Write<T>` 授权下的直接字段写入（`b.x = ...`）；任何赋值给外部/局部变量别名、`return` 返回、闭包捕获、作为函数实参传递或对象展开拷贝（`{ ...a }`）均在编译期与 LSP 中报 `r10-query-row-escape`。

## 6. 语言支持矩阵

为了保证确定性语义、固定布局和零 JS 引擎依赖，语言特性按以下边界分级：

| 分类 | 特性范围 | 说明 |
| --- | --- | --- |
| **完整支持** | 标量（`i8..u64`、`isize`/`usize`、`f16`/`f32`/`f64`/`number`、`bool`）、显式转换与位重解释、内置 `Math` 数学子集、数组与元组、`ReadSpan`/`Span`、`string` 常用方法、`StringView`（`byteLength`/`byteAt`/`stringFromUtf8`/`stringViewToString`）、`Map`/`Set` 及 `for-of` 迭代、对象/数组解构（含可选属性、元素默认值与数组剩余解构 `...rest`）、数组/对象展开（`[...a]`、`{ ...o }`）、`switch`（含 fall-through）、可选链（`?.`、`?.()`、`?.[i]`）、空值合并 `??`、非空断言 `!`、闭包与词法捕获、`class` 单继承/多态/`abstract`/访问器、`interface`/联合与判别联合/泛型单态化/类型守卫、`enum`（含 `const enum`）、`try`/`catch`/`finally`/`throw`（含内置 `Error`）、多文件 ES 模块与 `.tpkg` 依赖、`@value`/`@component`/`@system`/`@abi`/`@gpu_kernel`/`@no_alloc`/`@no_gc`/`@no_host_io`/`@must_use`/`assertNever` | VM 与 AOT 保持一致语义 |
| **受限支持** | 静态数值混算与隐式转换 | 禁止不同定宽数值之间隐式混算，需使用 `toI32` / `wrapI32` 等显式转换；幂运算 `**` 按 IEEE-754 `f64` 求值并返回 `f64` |
| **受限支持** | 类字段与对象结构 | 对象字段布局在编译期固定，不支持动态增删属性或原型链修改 |
| **显式禁止** | `.js`/`.mjs`/`.cjs` 输入或导入、`any`、`eval`、`new Function`、`Proxy`、`Reflect`、`delete`、`with`、`==`/`!=`、动态 `import()`、`var`、原型链篡改（`__proto__`） | 编译器返回确定性 `r01-*` 拒绝诊断 |
| **未实现** | `async`/`await`、生成器（`function*`/`yield`）、`RegExp`、`BigInt`（`1n`）、`Symbol`、TypedArray（`Int32Array` 等）、`JSON.parse`/`JSON.stringify`、`Promise`、`Date`、`for-in`、`Object.keys`/`Object.entries`、`Array.isArray`、浏览器/Node 宿主 API | 编译期拒绝，不依赖外部 JS 运行时 |
