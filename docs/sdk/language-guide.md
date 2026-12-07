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
| `i8`、`i16`、`i32`、`i64`、`isize` | 有符号定宽整数；加减乘按位宽回绕，除以零、取余零及越界移位触发确定性 Trap |
| `u8`、`u16`、`u32`、`u64`、`usize` | 无符号定宽整数；算术按位宽回绕，除以零、取余零及越界移位触发确定性 Trap |
| `f16`、`f32`、`f64`、`number` | IEEE-754 浮点数；`number` 固定等价于 `f64`，禁用 fast-math 与隐式 FMA |
| `bool` / `boolean` | 布尔值；跨越原生 ABI 时固定占 1 字节（`0` 或 `1`） |
| `void` / `undefined` / `null` | 严格空值检查始终开启，禁止隐式空值转换 |

### 显式标量转换函数
tsfg 禁止不同定宽数值之间的隐式混算，需通过内置转换函数显式转换（声明位于 `stdlib/tsfg-prelude.d.ts`）：
- **范围检查转换**（越界、NaN 或 Inf 触发 `r01-t-narrow`）：`toI8`、`toU8`、`toI16`、`toU16`、`toI32`、`toU32`、`toI64`、`toU64`、`toIsize`、`toUsize`、`toF16`、`toF32`、`toF64`（以及等价 `i32Checked`、`checked_<dst>_from_<src>`）。
- **回绕截断转换**：`wrapI8`、`wrapU8`、`wrapI16`、`wrapU16`、`wrapI32`、`wrapU32`、`wrapI64`、`wrapU64`、`wrapIsize`、`wrapUsize`。
- **等宽位重解释**：`f16ToU16Bits`、`u16BitsToF16`、`f32ToU32Bits`、`u32BitsToF32`、`f64ToU64Bits`、`u64BitsToF64`。

### 执行预算与控制台输出
- **燃料（Fuel）与调用深度**：默认单次调用上限为 `fuel = 100000`、`maxDepth = 64`。每次函数入口计费 1、每次循环回边/条件检查计费 1，超限时分别触发 `r01-t-fuel` 与 `r01-t-depth` Trap。
- **控制台输出**：支持 `console.log`（写入 `stdout`）、`console.warn` / `console.error` / `console.assert`（写入 `stderr`）。`@system` 与 `@gpu_kernel` 内仍禁止调用宿主 I/O。

## 3. 数组、借用视图与字符串

### 密集数组 `T[]` / `Array<T>`
- 同构、连续内存存储，带长度与容量。
- 下标读取在越界时触发确定性 `TSFG_TRAP_BOUNDS` Trap，不存在稀疏数组洞。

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

借用期间底层容器结构受借用检查保护，防止并发扩容或悬挂视图，且视图不可逃逸其借用作用域。

### 字符串 `string` 与 `StringView`
- `string` 是由运行时 GC 管理的不可变文本类型，保持 TypeScript UTF-16 码元索引与切片语义，支持 `length`、`charCodeAt`、`slice`、`substring`、`indexOf`、`lastIndexOf`、`startsWith`、`endsWith`、`includes`、`repeat`、`trim`、`toUpperCase`、`toLowerCase`、`concat`、`split`。
- `StringView` 用于向原生宿主暴露零拷贝严格 UTF-8 字节视图；当字符串含孤立代理项时，严格视图转换返回错误码或触发 `TSFG_TRAP_INVALID_UTF8`。

### 集合类型 `Map<K, V>` 与 `Set<T>`
支持运行时管理的 `Map` 与 `Set`，提供 `get`、`set`、`has`、`delete`、`size`、`clear` 及 `add` 操作。

## 4. 类、泛型与函数

- **普通 `class`**：字段集合在声明结束后固定，由分代移动 GC 管理，支持单继承、方法覆写与构造函数。
- **泛型与 `interface`**：`interface`、类型别名、条件类型、映射类型和泛型在编译期完成类型检查与单态化特化，零运行时反射开销。跨原生 ABI 导出的函数必须使用具体类型（不能导出未特化泛型）。
- **闭包**：支持词法作用域捕获；修改外层变量时自动分配受管环境槽。
- **异常**：支持 `try` / `catch` / `finally` / `throw`。受管异常仅在 tsfg 受管逻辑内部传播，跨越 C/Zig ABI 边界时通过运行时状态接口查询（`tsfg_rt_has_exc` / `tsfg_rt_take_exc`）。

## 5. 编译期标记与 ECS / GPU 声明

`stdlib/tsfg-prelude.d.ts` 定义了以下面向游戏数据布局与并行的编译期标记与辅助类型：

| 标记 / 类型 | 用途 |
| --- | --- |
| `@value` / `@tsfgValue` | 将类声明为固定内存布局的值类型 |
| `@component` / `@tsfgComponent` | 声明固定布局的 ECS 组件，供列式存储与系统查询使用 |
| `@abi` | 声明跨宿主稳定内存布局的 ABI 数据结构 |
| `@system` | 声明 ECS 系统函数，配合 `Query<[Read<A>, Write<B>]>` 表达读写依赖以支持并行调度 |
| `@gpu_kernel` | 声明可编译为 SPIR-V 并在 Vulkan 1.3 后端执行的计算内核函数 |
| `Handle<T>` | 带 `index` 与 `generation` 的安全代际句柄，避免悬空引用 |

## 6. 不支持的动态 JavaScript 特性

为了保证确定性语义、固定布局和零 JS 引擎依赖，编译器会显式拒绝以下用法：

- `.js`、`.mjs`、`.cjs` 源文件或模块导入
- `any` 类型（包括 `: any` 与 `as any`）
- `eval(...)` 与 `new Function(...)`
- `new Proxy(...)`、运行时动态增删对象属性或修改原型链
- 依赖 ECMAScript 浏览器/Node 宿主 API（如 DOM、`require`、`process`）
