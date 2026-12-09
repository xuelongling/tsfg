// SPDX-License-Identifier: MIT
// Official tsfg Standard Language Declarations (Windows x64 Product SDK Prelude).
// Declares fixed-width numerics, explicit checked/wrapping/bitcast conversions,
// dense arrays, Span/ReadSpan borrows, String/StringView, Map/Set, Handle<T>,
// console, Math, Number, ECS Query/Component markers, and GPU Compute resource views.

type i8 = number;
type i16 = number;
type i32 = number;
type i64 = number;
type isize = number;
type u8 = number;
type u16 = number;
type u32 = number;
type u64 = number;
type usize = number;
type f16 = number;
type f32 = number;
type f64 = number;
type bool = boolean;

// Explicit checked scalar conversions (traps r01-t-narrow on overflow / NaN / Inf)
declare function toI8(v: number): i8;
declare function toU8(v: number): u8;
declare function toI16(v: number): i16;
declare function toU16(v: number): u16;
declare function toI32(v: number): i32;
declare function toU32(v: number): u32;
declare function toI64(v: number): i64;
declare function toU64(v: number): u64;
declare function toIsize(v: number): isize;
declare function toUsize(v: number): usize;
declare function toF16(v: number): f16;
declare function toF32(v: number): f32;
declare function toF64(v: number): f64;
declare function i8Checked(v: number): i8;
declare function u8Checked(v: number): u8;
declare function i16Checked(v: number): i16;
declare function u16Checked(v: number): u16;
declare function i32Checked(v: number): i32;
declare function u32Checked(v: number): u32;
declare function i64Checked(v: number): i64;
declare function u64Checked(v: number): u64;
declare function isizeChecked(v: number): isize;
declare function usizeChecked(v: number): usize;
declare function f16Checked(v: number): f16;
declare function f32Checked(v: number): f32;
declare function f64Checked(v: number): f64;

// Explicit wrapping integer conversions (two's complement truncation)
declare function wrapI8(v: number): i8;
declare function wrapU8(v: number): u8;
declare function wrapI16(v: number): i16;
declare function wrapU16(v: number): u16;
declare function wrapI32(v: number): i32;
declare function wrapU32(v: number): u32;
declare function wrapI64(v: number): i64;
declare function wrapU64(v: number): u64;
declare function wrapIsize(v: number): isize;
declare function wrapUsize(v: number): usize;

// Explicit equal-width scalar bit reinterpretations
declare function f16ToU16Bits(v: f16): u16;
declare function u16BitsToF16(v: u16): f16;
declare function f32ToU32Bits(v: f32): u32;
declare function u32BitsToF32(v: u32): f32;
declare function f64ToU64Bits(v: f64): u64;
declare function u64BitsToF64(v: u64): f64;

// StringView zero-copy UTF-8 view helpers
interface StringView {
  readonly byteLength: u32;
  byteAt(index: u32): u8;
}
declare function stringView(s: string): StringView;
declare function stringViewLossy(s: string): StringView;
declare function stringFromUtf8(v: StringView): string;
declare function stringViewToString(v: StringView): string;

// Built-in managed Error class (declaration-merging compatible with TS lib.d.ts)
interface Error {
  name: string;
  message: string;
}
interface ErrorConstructor {
  new (message?: string): Error;
}
declare var Error: ErrorConstructor;

// Deterministic built-in Math subset (5 constants + 19 methods; excludes non-deterministic Math.random)
interface Math {
  readonly PI: f64;
  readonly E: f64;
  readonly SQRT2: f64;
  readonly LN2: f64;
  readonly LN10: f64;
  abs(x: number): number;
  min(...values: number[]): number;
  max(...values: number[]): number;
  floor(x: number): number;
  ceil(x: number): number;
  round(x: number): number;
  trunc(x: number): number;
  sqrt(x: number): number;
  pow(x: number, y: number): number;
  sin(x: number): number;
  cos(x: number): number;
  tan(x: number): number;
  atan2(y: number, x: number): number;
  log(x: number): number;
  exp(x: number): number;
  imul(a: number, b: number): i32;
  clz32(x: number): i32;
  fround(x: number): f32;
  sign(x: number): number;
}
declare var Math: Math;

// Built-in Number constants and predicates
interface NumberConstructor {
  readonly NaN: f64;
  readonly POSITIVE_INFINITY: f64;
  readonly NEGATIVE_INFINITY: f64;
  readonly MAX_SAFE_INTEGER: f64;
  readonly MIN_SAFE_INTEGER: f64;
  isNaN(x: unknown): boolean;
  isFinite(x: unknown): boolean;
  isInteger(x: unknown): boolean;
}
declare var Number: NumberConstructor;

declare var Infinity: f64;
declare var NaN: f64;
declare function isNaN(x: number): boolean;
declare function isFinite(x: number): boolean;

// Built-in host console diagnostics
interface Console {
  log(...args: unknown[]): void;
  warn(...args: unknown[]): void;
  error(...args: unknown[]): void;
  assert(cond?: boolean, ...args: unknown[]): void;
}
declare var console: Console;

// Non-escaping array borrow views
interface ReadSpan<T> {
  readonly [n: number]: T;
  readonly length: u32;
}

interface Span<T> {
  [n: number]: T;
  readonly length: u32;
  readonly __tsfgWritable: true;
}

declare function readSpan<T>(owner: readonly T[], start: u32, length: u32): ReadSpan<T>;
declare function mutSpan<T>(owner: T[], start: u32, length: u32): Span<T>;

// Generational handle
interface Handle<T> {
  readonly index: u32;
  readonly generation: u32;
  readonly __tsfgHandleTarget?: T;
}

// ECS Query & Component access markers
interface Read<T> {
  readonly __tsfgEcsRead?: T;
}

interface Write<T> {
  readonly __tsfgEcsWrite?: T;
}

type DeepReadonly<T> =
  T extends number | string | boolean | bigint | symbol | void | null | undefined | Handle<unknown> | StringView ? T :
  T extends (...args: infer A) => infer R ? (...args: A) => DeepReadonly<R> :
  T extends readonly unknown[] ? { readonly [P in keyof T]: DeepReadonly<T[P]> } :
  T extends ReadonlyMap<infer K, infer V> ? ReadonlyMap<DeepReadonly<K>, DeepReadonly<V>> :
  T extends ReadonlySet<infer V> ? ReadonlySet<DeepReadonly<V>> :
  T extends ReadSpan<infer V> ? ReadSpan<DeepReadonly<V>> :
  T extends StorageReadBuffer<infer V> ? StorageReadBuffer<DeepReadonly<V>> :
  { readonly [P in keyof T]: DeepReadonly<T[P]> };

type UnwrapAccess<A> = A extends Read<infer T> ? DeepReadonly<T> : A extends Write<infer T> ? T : A;
type QueryRow<T extends readonly unknown[]> = { [K in keyof T]: UnwrapAccess<T[K]> };

interface Query<T extends readonly unknown[]> {
  [Symbol.iterator](): Iterator<QueryRow<T>>;
}

// GPU Compute Kernel resource views
interface StorageReadBuffer<T> {
  readonly [index: number]: T;
  readonly length: u32;
}

interface StorageBuffer<T> {
  [index: number]: T;
  readonly length: u32;
  readonly __tsfgWritable: true;
}

interface UniformBuffer<T> {
  readonly value: T;
}

declare function gpuGlobalInvocationIdX(): u32;
declare function gpuGlobalInvocationIdY(): u32;
declare function gpuGlobalInvocationIdZ(): u32;

// Compile-time class & function markers
declare function value<C>(target: C, context?: unknown): void;
declare function tsfgValue<C>(target: C, context?: unknown): void;
declare function component<C>(target: C, context?: unknown): void;
declare function tsfgComponent<C>(target: C, context?: unknown): void;
declare function abi<C>(target: C, context?: unknown): void;
declare function system<F>(target: F, context?: unknown): void;
declare function gpu_kernel(optionsOrTarget?: unknown, context?: unknown): void;
declare function gpu_kernel(options: { readonly workgroupSize?: u32 }): (target: unknown, context?: unknown) => void;
declare function no_alloc<F>(target: F, context?: unknown): void;
declare function no_gc<F>(target: F, context?: unknown): void;
declare function no_host_io<F>(target: F, context?: unknown): void;
declare function must_use<F>(target: F, context?: unknown): void;
declare function assertNever(value: never, message?: string): never;
