// SPDX-License-Identifier: MIT
// Same-source compatibility prelude injected by the benchmark harness when
// compiling strict tsfg `.ts` benchmarks with standard `tsc` for Node V8,
// V8 --jitless, Bun JSC, and QuickJS. Never imported directly by `.ts` suites.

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

// Explicit checked scalar conversions
function toI8(v: number): i8 { return ((Math.trunc(v) << 24) >> 24); }
function toU8(v: number): u8 { return (Math.trunc(v) & 0xff); }
function toI16(v: number): i16 { return ((Math.trunc(v) << 16) >> 16); }
function toU16(v: number): u16 { return (Math.trunc(v) & 0xffff); }
function toI32(v: number): i32 { return (Math.trunc(v) | 0); }
function toU32(v: number): u32 { return (Math.trunc(v) >>> 0); }
function toI64(v: number): i64 { return Math.trunc(v); }
function toU64(v: number): u64 { return Math.trunc(v); }
function toIsize(v: number): isize { return Math.trunc(v); }
function toUsize(v: number): usize { return Math.trunc(v); }
function toF16(v: number): f16 { return Math.fround(v); }
function toF32(v: number): f32 { return Math.fround(v); }
function toF64(v: number): f64 { return +v; }

const i8Checked = toI8;
const u8Checked = toU8;
const i16Checked = toI16;
const u16Checked = toU16;
const i32Checked = toI32;
const u32Checked = toU32;
const i64Checked = toI64;
const u64Checked = toU64;
const isizeChecked = toIsize;
const usizeChecked = toUsize;
const f16Checked = toF16;
const f32Checked = toF32;
const f64Checked = toF64;

// Explicit wrapping integer conversions
function wrapI8(v: number): i8 { return ((v << 24) >> 24); }
function wrapU8(v: number): u8 { return (v & 0xff); }
function wrapI16(v: number): i16 { return ((v << 16) >> 16); }
function wrapU16(v: number): u16 { return (v & 0xffff); }
function wrapI32(v: number): i32 { return (v | 0); }
function wrapU32(v: number): u32 { return (v >>> 0); }
function wrapI64(v: number): i64 { return Math.trunc(v); }
function wrapU64(v: number): u64 { return Math.trunc(v); }
function wrapIsize(v: number): isize { return Math.trunc(v); }
function wrapUsize(v: number): usize { return Math.trunc(v); }

// Bit reinterpretations
const _tsfgBitBuf = new ArrayBuffer(8);
const _tsfgBitView = new DataView(_tsfgBitBuf);

function f32ToU32Bits(v: f32): u32 {
  _tsfgBitView.setFloat32(0, v, true);
  return _tsfgBitView.getUint32(0, true);
}
function u32BitsToF32(bits: u32): f32 {
  _tsfgBitView.setUint32(0, bits >>> 0, true);
  return _tsfgBitView.getFloat32(0, true);
}
function f64ToU64Bits(v: f64): u64 {
  _tsfgBitView.setFloat64(0, v, true);
  const lo = _tsfgBitView.getUint32(0, true);
  const hi = _tsfgBitView.getUint32(4, true);
  return hi * 4294967296 + lo;
}
function u64BitsToF64(bits: u64): f64 {
  const lo = bits >>> 0;
  const hi = Math.floor(bits / 4294967296) >>> 0;
  _tsfgBitView.setUint32(0, lo, true);
  _tsfgBitView.setUint32(4, hi, true);
  return _tsfgBitView.getFloat64(0, true);
}

// Borrowed span views (zero-overhead direct pass-through for full-array spans)
type ReadSpan<T> = readonly T[];
type Span<T> = T[];
type ReadScratchSpan<T> = readonly T[];
type ScratchSpan<T> = T[];

function readSpan<T>(owner: readonly T[], start: u32, length: u32): ReadSpan<T> {
  if (start === 0 && length === owner.length) return owner;
  return owner.slice(start, start + length);
}

function mutSpan<T>(owner: T[], start: u32, length: u32): Span<T> {
  if (start === 0 && length === owner.length) return owner;
  return new Proxy(owner, {
    get(target, prop) {
      if (prop === "length") return length;
      if (typeof prop === "string") {
        const idx = Number(prop);
        if (Number.isInteger(idx) && idx >= 0 && idx < length) {
          return target[start + idx];
        }
      }
      return (target as unknown as Record<PropertyKey, unknown>)[prop];
    },
    set(target, prop, val) {
      if (typeof prop === "string") {
        const idx = Number(prop);
        if (Number.isInteger(idx) && idx >= 0 && idx < length) {
          target[start + idx] = val as T;
          return true;
        }
      }
      (target as unknown as Record<PropertyKey, unknown>)[prop] = val;
      return true;
    },
  });
}

// Scratch arena compatibility
interface ScratchArena {
  allocSpan<T>(length: u32): ScratchSpan<T>;
  allocReadSpan<T>(source: ReadSpan<T> | ReadScratchSpan<T> | ReadonlyArray<T>): ReadScratchSpan<T>;
}

const _tsfgScratchArena: ScratchArena = {
  allocSpan<T>(length: u32): ScratchSpan<T> {
    return new Array<number>(length).fill(0) as unknown as ScratchSpan<T>;
  },
  allocReadSpan<T>(source: ReadSpan<T> | ReadScratchSpan<T> | ReadonlyArray<T>): ReadScratchSpan<T> {
    return Array.from(source);
  },
};

function withScratch<R>(body: (arena: ScratchArena) => R): R {
  return body(_tsfgScratchArena);
}

// StringView UTF-8 codec (pure JS, no TextEncoder dependency for QuickJS parity)
interface StringView {
  readonly byteLength: u32;
  byteAt(index: u32): u8;
}

function _encodeUtf8Bytes(s: string): u8[] {
  const out: u8[] = [];
  for (let i = 0; i < s.length; i++) {
    let cp = s.charCodeAt(i);
    if (cp < 0x80) {
      out.push(cp);
    } else if (cp < 0x800) {
      out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    } else if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < s.length) {
      const lo = s.charCodeAt(++i);
      cp = 0x10000 + (((cp - 0xd800) << 10) | (lo - 0xdc00));
      out.push(
        0xf0 | (cp >> 18),
        0x80 | ((cp >> 12) & 0x3f),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f),
      );
    } else {
      out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    }
  }
  return out;
}

function stringView(s: string): StringView {
  const bytes = _encodeUtf8Bytes(s);
  return {
    byteLength: bytes.length,
    byteAt(index: u32): u8 { return bytes[index]; },
  };
}
const stringViewLossy = stringView;

function stringFromUtf8(v: StringView): string {
  let out = "";
  let i = 0;
  const n = v.byteLength;
  while (i < n) {
    const b0 = v.byteAt(i++);
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
    } else if ((b0 & 0xe0) === 0xc0 && i < n) {
      const b1 = v.byteAt(i++);
      out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < n) {
      const b1 = v.byteAt(i++);
      const b2 = v.byteAt(i++);
      out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f));
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < n) {
      const b1 = v.byteAt(i++);
      const b2 = v.byteAt(i++);
      const b3 = v.byteAt(i++);
      const cp = (((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f)) - 0x10000;
      out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
    }
  }
  return out;
}
const stringViewToString = stringFromUtf8;

// Value-plane SIMD vector compatibility
interface Vec2f { readonly x: f32; readonly y: f32; }
interface Vec3f { readonly x: f32; readonly y: f32; readonly z: f32; }
interface Vec4f { readonly x: f32; readonly y: f32; readonly z: f32; readonly w: f32; }

function vec2f(x: f32, y: f32): Vec2f { return { x: Math.fround(x), y: Math.fround(y) }; }
function vec3f(x: f32, y: f32, z: f32): Vec3f {
  return { x: Math.fround(x), y: Math.fround(y), z: Math.fround(z) };
}
function vec4f(x: f32, y: f32, z: f32, w: f32): Vec4f {
  return { x: Math.fround(x), y: Math.fround(y), z: Math.fround(z), w: Math.fround(w) };
}
function vecAdd<V extends Vec2f | Vec3f | Vec4f>(a: V, b: V): V {
  const aa = a as Vec4f;
  const bb = b as Vec4f;
  if (aa.w !== undefined) return vec4f(aa.x + bb.x, aa.y + bb.y, aa.z + bb.z, aa.w + bb.w) as V;
  if (aa.z !== undefined) return vec3f(aa.x + bb.x, aa.y + bb.y, aa.z + bb.z) as V;
  return vec2f(aa.x + bb.x, aa.y + bb.y) as V;
}
function vecSub<V extends Vec2f | Vec3f | Vec4f>(a: V, b: V): V {
  const aa = a as Vec4f;
  const bb = b as Vec4f;
  if (aa.w !== undefined) return vec4f(aa.x - bb.x, aa.y - bb.y, aa.z - bb.z, aa.w - bb.w) as V;
  if (aa.z !== undefined) return vec3f(aa.x - bb.x, aa.y - bb.y, aa.z - bb.z) as V;
  return vec2f(aa.x - bb.x, aa.y - bb.y) as V;
}
function vecScale<V extends Vec2f | Vec3f | Vec4f>(v: V, s: f32): V {
  const vv = v as Vec4f;
  const sf = Math.fround(s);
  if (vv.w !== undefined) return vec4f(vv.x * sf, vv.y * sf, vv.z * sf, vv.w * sf) as V;
  if (vv.z !== undefined) return vec3f(vv.x * sf, vv.y * sf, vv.z * sf) as V;
  return vec2f(vv.x * sf, vv.y * sf) as V;
}
function vecDot<V extends Vec2f | Vec3f | Vec4f>(a: V, b: V): f32 {
  const aa = a as Vec4f;
  const bb = b as Vec4f;
  let s = Math.fround(Math.fround(aa.x * bb.x) + Math.fround(aa.y * bb.y));
  if (aa.z !== undefined) s = Math.fround(s + Math.fround(aa.z * bb.z));
  if (aa.w !== undefined) s = Math.fround(s + Math.fround(aa.w * bb.w));
  return s;
}
function vecLengthSq<V extends Vec2f | Vec3f | Vec4f>(v: V): f32 { return vecDot(v, v); }
function vecLength<V extends Vec2f | Vec3f | Vec4f>(v: V): f32 { return Math.fround(Math.sqrt(vecDot(v, v))); }

// ByteReader / ByteWriter compatibility
class _CompatByteReader {
  private _buf: ReadSpan<u8>;
  private _off: u32 = 0;
  constructor(view: ReadSpan<u8>) { this._buf = view; }
  get offset(): u32 { return this._off; }
  get remaining(): u32 { return this._buf.length - this._off; }
  seek(off: u32): void { this._off = off; }
  readU8(): u8 { return this._buf[this._off++] & 0xff; }
  readI8(): i8 { return (this.readU8() << 24) >> 24; }
  readU16LE(): u16 { const a = this.readU8(); return a | (this.readU8() << 8); }
  readU16BE(): u16 { const a = this.readU8(); return (a << 8) | this.readU8(); }
  readI16LE(): i16 { return (this.readU16LE() << 16) >> 16; }
  readI16BE(): i16 { return (this.readU16BE() << 16) >> 16; }
  readU32LE(): u32 {
    const b0 = this.readU8(), b1 = this.readU8(), b2 = this.readU8(), b3 = this.readU8();
    return (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) >>> 0;
  }
  readU32BE(): u32 {
    const b0 = this.readU8(), b1 = this.readU8(), b2 = this.readU8(), b3 = this.readU8();
    return ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) >>> 0;
  }
  readI32LE(): i32 { return this.readU32LE() | 0; }
  readI32BE(): i32 { return this.readU32BE() | 0; }
  readF32LE(): f32 { return u32BitsToF32(this.readU32LE()); }
  readF32BE(): f32 { return u32BitsToF32(this.readU32BE()); }
}

class _CompatByteWriter {
  private _buf: Span<u8>;
  private _off: u32 = 0;
  constructor(view: Span<u8>) { this._buf = view; }
  get offset(): u32 { return this._off; }
  get remaining(): u32 { return this._buf.length - this._off; }
  seek(off: u32): void { this._off = off; }
  reset(): void { this._off = 0; }
  writeU8(v: u8): void { this._buf[this._off++] = v & 0xff; }
  writeI8(v: i8): void { this.writeU8(v & 0xff); }
  writeU16LE(v: u16): void { this.writeU8(v & 0xff); this.writeU8((v >>> 8) & 0xff); }
  writeU16BE(v: u16): void { this.writeU8((v >>> 8) & 0xff); this.writeU8(v & 0xff); }
  writeI16LE(v: i16): void { this.writeU16LE(v & 0xffff); }
  writeI16BE(v: i16): void { this.writeU16BE(v & 0xffff); }
  writeU32LE(v: u32): void {
    this.writeU8(v & 0xff); this.writeU8((v >>> 8) & 0xff);
    this.writeU8((v >>> 16) & 0xff); this.writeU8((v >>> 24) & 0xff);
  }
  writeU32BE(v: u32): void {
    this.writeU8((v >>> 24) & 0xff); this.writeU8((v >>> 16) & 0xff);
    this.writeU8((v >>> 8) & 0xff); this.writeU8(v & 0xff);
  }
  writeI32LE(v: i32): void { this.writeU32LE(v >>> 0); }
  writeI32BE(v: i32): void { this.writeU32BE(v >>> 0); }
  writeF32LE(v: f32): void { this.writeU32LE(f32ToU32Bits(v)); }
  writeF32BE(v: f32): void { this.writeU32BE(f32ToU32Bits(v)); }
  writeUtf8(s: string): u32 {
    const bytes = _encodeUtf8Bytes(s);
    for (let i = 0; i < bytes.length; i++) this.writeU8(bytes[i]);
    return bytes.length;
  }
}

type ByteReader = _CompatByteReader;
type ByteWriter = _CompatByteWriter;
function byteReader(view: ReadSpan<u8>): ByteReader { return new _CompatByteReader(view); }
function byteWriter(view: Span<u8>): ByteWriter { return new _CompatByteWriter(view); }

// Compile-time marker stubs (zero runtime effect)
function value<C>(_target: C, _ctx?: unknown): void {}
function tsfgValue<C>(_target: C, _ctx?: unknown): void {}
function component<C>(_target: C, _ctx?: unknown): void {}
function tsfgComponent<C>(_target: C, _ctx?: unknown): void {}
function abi<C>(_target: C, _ctx?: unknown): void {}
function system<F>(_target: F, _ctx?: unknown): void {}
function no_alloc<F>(_target: F, _ctx?: unknown): void {}
function no_gc<F>(_target: F, _ctx?: unknown): void {}
function no_host_io<F>(_target: F, _ctx?: unknown): void {}
function must_use<F>(_target: F, _ctx?: unknown): void {}
function assertNever(_value: never, message?: string): never {
  throw new Error(message ?? "assertNever reached");
}
