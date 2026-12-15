// SPDX-License-Identifier: MIT
/**
 * tsfg Web Host Imports (`tsfg_web_host_v1`), Linear Memory Marshalling,
 * `WebAssembly.Table` Slot Manager, `dylink.0` Side-Module Loader, and
 * Direct Runtime Handle shared by Browser Loader and Engine Main Worker.
 *
 * Zero external dependencies. Standard ES Module (Browser + Node 24).
 */

export const TSFG_WEB_ABI_VERSION = 1;
export const TSFG_WEB_THREADING_SINGLE = 1;
export const TSFG_WEB_THREADING_SHARED = 2;
export const TSFG_CAPABILITY_DENIED = -100;
export const TSFG_LOAD_AUTO_INIT = 1;

/**
 * Unified R01/R06 Runtime Trap Names (matches `include/tsfg_runtime.h`).
 * @type {Readonly<Record<number, string>>}
 */
export const TSFG_TRAP_NAMES = Object.freeze({
  0: "none",
  1: "r01-t-fuel",
  2: "r01-t-depth",
  3: "r01-t-divide-zero",
  4: "r01-t-bounds",
  5: "r01-t-borrow-conflict",
  6: "r01-t-span-expired",
  7: "r01-t-span-readonly",
  8: "r01-t-span-escape",
  9: "r01-t-undefined-numeric",
  10: "r01-t-tdz",
  11: "r01-t-narrow",
  12: "r05-execution-abort-oom",
  13: "r01-t-invalid-handle",
  14: "r01-t-remainder-zero",
  15: "r01-t-shift-count",
  16: "r01-t-invalid-utf8",
});

/**
 * SharedArrayBuffer Int32 control-block slot layout for Engine Main Worker <-> Job Workers.
 * Fits in a single 64-byte cache line (16 x Int32).
 */
export const JOB_CONTROL_SLOTS = Object.freeze({
  GENERATION: 0,
  TASK_COUNT: 1,
  NEXT_TASK: 2,
  CB_TABLE_IDX: 3,
  CTX_PTR: 4,
  REMAINING: 5,
  STATUS: 6,
  WORKERS_READY: 7,
  TASKS_EXECUTED: 8,
  ACTIVE_WORKER_MASK: 9,
  SHUTDOWN: 10,
  WORKERS_LEFT: 11,
  ABORTED: 12,
});

export const JOB_CONTROL_BYTE_LENGTH = 64;

/**
 * Typed error raised when a requested Web capability is unavailable or denied by policy.
 */
export class WebCapabilityError extends Error {
  /**
   * @param {string} reason
   * @param {string} [message]
   * @param {number} [code]
   */
  constructor(reason, message, code = TSFG_CAPABILITY_DENIED) {
    super(message || reason);
    this.name = "WebCapabilityError";
    this.reason = reason;
    this.code = code;
  }
}

/**
 * Structured error representing a deterministic tsfg runtime trap.
 */
export class WebRuntimeTrapError extends Error {
  /**
   * @param {{ trapCode: number, trapName: string, message: string, timestampNs?: bigint }} trap
   */
  constructor(trap) {
    super(trap.message || trap.trapName || `tsfg trap ${trap.trapCode}`);
    this.name = "WebRuntimeTrapError";
    this.trap = trap;
    this.code = trap.trapCode;
  }
}

/**
 * Minimal valid empty WebAssembly module (8 bytes) used for CSP dynamic-compile probing.
 */
export const MINIMAL_VALID_WASM = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
]);

const HAS_SHARED_ARRAY_BUFFER = typeof SharedArrayBuffer !== "undefined";
const TEXT_DECODER = typeof TextDecoder !== "undefined" ? new TextDecoder("utf-8") : null;
const TEXT_ENCODER = typeof TextEncoder !== "undefined" ? new TextEncoder() : null;

/**
 * @param {ArrayBufferLike} buf
 * @returns {boolean}
 */
function isSharedBuffer(buf) {
  return HAS_SHARED_ARRAY_BUFFER && buf instanceof SharedArrayBuffer;
}

/**
 * Pure-JS fallback UTF-8 encoder for minimal runtimes without TextEncoder.
 * @param {string} str
 * @returns {Uint8Array}
 */
export function encodeUtf8(str) {
  if (TEXT_ENCODER) return TEXT_ENCODER.encode(str);
  /** @type {number[]} */
  const out = [];
  for (let i = 0; i < str.length; i += 1) {
    let cp = str.charCodeAt(i);
    if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < str.length) {
      const next = str.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        cp = 0x10000 + ((cp - 0xd800) << 10) + (next - 0xdc00);
        i += 1;
      }
    }
    if (cp < 0x80) {
      out.push(cp);
    } else if (cp < 0x800) {
      out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    } else if (cp < 0x10000) {
      out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    } else {
      out.push(
        0xf0 | (cp >> 18),
        0x80 | ((cp >> 12) & 0x3f),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f),
      );
    }
  }
  return new Uint8Array(out);
}

/**
 * Pure-JS fallback UTF-8 decoder (also safe for SharedArrayBuffer copies).
 * @param {Uint8Array} bytes
 * @returns {string}
 */
function decodeUtf8Bytes(bytes) {
  if (bytes.byteLength === 0) return "";
  if (TEXT_DECODER) {
    const view = isSharedBuffer(bytes.buffer) ? bytes.slice() : bytes;
    return TEXT_DECODER.decode(view);
  }
  let out = "";
  let i = 0;
  while (i < bytes.length) {
    const b0 = bytes[i++];
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
    } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
      const b1 = bytes[i++];
      out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f));
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      const b3 = bytes[i++];
      const cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
      const off = cp - 0x10000;
      out += String.fromCharCode(0xd800 + (off >> 10), 0xdc00 + (off & 0x3ff));
    } else {
      out += "\ufffd";
    }
  }
  return out;
}

/**
 * Manages cached typed-array views over a `WebAssembly.Memory` buffer and refreshes
 * them automatically whenever `memory.grow` detaches an ArrayBuffer or expands a SAB.
 */
export class LinearMemoryView {
  /**
   * @param {WebAssembly.Memory | null} [memory]
   * @param {((oldPages: number, newPages: number) => void) | null} [onGrow]
   */
  constructor(memory = null, onGrow = null) {
    /** @type {WebAssembly.Memory | null} */
    this._memory = memory;
    /** @type {ArrayBufferLike | null} */
    this._buffer = null;
    this._byteLength = 0;
    /** @type {Uint8Array | null} */
    this._u8 = null;
    /** @type {Int32Array | null} */
    this._i32 = null;
    /** @type {Uint32Array | null} */
    this._u32 = null;
    /** @type {DataView | null} */
    this._dv = null;
    this._onGrow = onGrow;
    this.growCount = 0;
    this.lastOldPages = 0;
    this.lastNewPages = 0;
    if (memory) {
      this._rebuild();
    }
  }

  /**
   * @param {WebAssembly.Memory} memory
   */
  attachMemory(memory) {
    this._memory = memory;
    this._rebuild();
  }

  /**
   * @returns {WebAssembly.Memory | null}
   */
  get memory() {
    return this._memory;
  }

  /**
   * @returns {boolean}
   */
  get isShared() {
    if (!this._memory) return false;
    return isSharedBuffer(this._memory.buffer);
  }

  /**
   * @returns {number}
   */
  get byteLength() {
    this._ensureFresh();
    return this._byteLength;
  }

  _rebuild() {
    if (!this._memory) {
      throw new Error("WebAssembly.Memory is not attached");
    }
    const buf = this._memory.buffer;
    this._buffer = buf;
    this._byteLength = buf.byteLength;
    this._u8 = new Uint8Array(buf);
    this._i32 = new Int32Array(buf);
    this._u32 = new Uint32Array(buf);
    this._dv = new DataView(buf);
  }

  _ensureFresh() {
    if (!this._memory) {
      throw new Error("WebAssembly.Memory is not attached");
    }
    const buf = this._memory.buffer;
    if (buf !== this._buffer || buf.byteLength !== this._byteLength) {
      this._rebuild();
    }
  }

  /**
   * Invoked by `tsfg_host.on_memory_grow(oldPages, newPages)`.
   * @param {number} oldPages
   * @param {number} newPages
   */
  refresh(oldPages, newPages) {
    this.growCount += 1;
    this.lastOldPages = oldPages >>> 0;
    this.lastNewPages = newPages >>> 0;
    if (this._memory) {
      this._rebuild();
    }
    if (typeof this._onGrow === "function") {
      this._onGrow(this.lastOldPages, this.lastNewPages);
    }
  }

  /** @returns {Uint8Array} */
  u8() {
    this._ensureFresh();
    return /** @type {Uint8Array} */ (this._u8);
  }

  /** @returns {Int32Array} */
  i32() {
    this._ensureFresh();
    return /** @type {Int32Array} */ (this._i32);
  }

  /** @returns {Uint32Array} */
  u32() {
    this._ensureFresh();
    return /** @type {Uint32Array} */ (this._u32);
  }

  /** @returns {DataView} */
  dv() {
    this._ensureFresh();
    return /** @type {DataView} */ (this._dv);
  }
}

/**
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @returns {Uint8Array}
 */
function resolveU8(memoryOrView) {
  if (memoryOrView instanceof LinearMemoryView) return memoryOrView.u8();
  return new Uint8Array(memoryOrView.buffer);
}

/**
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @returns {DataView}
 */
function resolveDv(memoryOrView) {
  if (memoryOrView instanceof LinearMemoryView) return memoryOrView.dv();
  return new DataView(memoryOrView.buffer);
}

/**
 * Decodes a UTF-8 byte slice from Wasm linear memory (SharedArrayBuffer-safe).
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number} ptr
 * @param {number} len
 * @returns {string}
 */
export function readUtf8(memoryOrView, ptr, len) {
  const p = ptr >>> 0;
  const n = len >>> 0;
  if (n === 0) return "";
  const u8 = resolveU8(memoryOrView);
  if (p + n > u8.byteLength) {
    throw new RangeError(`readUtf8 out of bounds: [${p}, ${p + n}) > ${u8.byteLength}`);
  }
  return decodeUtf8Bytes(u8.subarray(p, p + n));
}

/**
 * Reads a NUL-terminated UTF-8 C string from Wasm linear memory.
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number} ptr
 * @param {number} [maxBytes]
 * @returns {string}
 */
export function readCString(memoryOrView, ptr, maxBytes = 4096) {
  const p = ptr >>> 0;
  if (p === 0) return "";
  const u8 = resolveU8(memoryOrView);
  const limit = Math.min(u8.byteLength, p + maxBytes);
  let end = p;
  while (end < limit && u8[end] !== 0) end += 1;
  return decodeUtf8Bytes(u8.subarray(p, end));
}

/**
 * Normalizes a string, ArrayBuffer, ArrayBufferView (DataView, Int32Array, Uint8Array, etc.),
 * or array-like byte sequence into a `Uint8Array` view.
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView | ArrayLike<number> | string} data
 * @returns {Uint8Array}
 */
export function toUint8Array(data) {
  if (typeof data === "string") return encodeUtf8(data);
  if (data instanceof Uint8Array) return data;
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  if (ArrayBuffer.isView(data)) {
    return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  }
  return new Uint8Array(data);
}

/**
 * Copies bytes into Wasm linear memory at `ptr`.
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number} ptr
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView | ArrayLike<number>} bytes
 * @returns {number}
 */
export function writeBytes(memoryOrView, ptr, bytes) {
  const src = toUint8Array(bytes);
  const p = ptr >>> 0;
  const u8 = resolveU8(memoryOrView);
  if (p + src.byteLength > u8.byteLength) {
    throw new RangeError(`writeBytes out of bounds: [${p}, ${p + src.byteLength}) > ${u8.byteLength}`);
  }
  u8.set(src, p);
  return src.byteLength;
}

/**
 * Allocates linear memory via `tsfg_web_alloc` and copies `bytes` into it.
 * @param {Record<string, any>} exports
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView | string} data
 * @param {number} [align]
 * @returns {{ ptr: number, len: number, align: number, free: () => void }}
 */
export function allocAndWriteBytes(exports, memoryOrView, data, align = 8) {
  const bytes = toUint8Array(data);
  const len = bytes.byteLength;
  const allocSize = len > 0 ? len : 1;
  const ptr = exports.tsfg_web_alloc(allocSize >>> 0, align >>> 0) >>> 0;
  if (ptr === 0) {
    throw new Error(`tsfg_web_alloc(${allocSize}, ${align}) returned null`);
  }
  if (len > 0) {
    try {
      writeBytes(memoryOrView, ptr, bytes);
    } catch (err) {
      exports.tsfg_web_free(ptr >>> 0, allocSize >>> 0, align >>> 0);
      throw err;
    }
  }
  let freed = false;
  return {
    ptr,
    len,
    align,
    free() {
      if (!freed) {
        freed = true;
        exports.tsfg_web_free(ptr >>> 0, allocSize >>> 0, align >>> 0);
      }
    },
  };
}

/**
 * Allocates a NUL-terminated UTF-8 C string in linear memory.
 * @param {Record<string, any>} exports
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {string} str
 * @returns {{ ptr: number, len: number, align: number, free: () => void }}
 */
export function allocAndWriteCString(exports, memoryOrView, str) {
  const encoded = encodeUtf8(str);
  const buf = new Uint8Array(encoded.byteLength + 1);
  buf.set(encoded, 0);
  buf[encoded.byteLength] = 0;
  return allocAndWriteBytes(exports, memoryOrView, buf, 1);
}

/**
 * Allocates a temporary linear-memory buffer (either zero-initialized of `size` bytes
 * or populated from `Uint8Array`/`ArrayBuffer`/`ArrayBufferView`), runs `fn(ptr, len)`,
 * and guarantees `tsfg_web_free` in `finally`.
 *
 * Overloads:
 * - `withTempBuffer(exports, mem, bytes, fn)`
 * - `withTempBuffer(exports, mem, size, align, fn)`
 *
 * @template T
 * @param {Record<string, any>} exports
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number | Uint8Array | ArrayBuffer | ArrayBufferView} sizeOrBytes
 * @param {number | ((ptr: number, len: number) => T)} alignOrFn
 * @param {((ptr: number, len: number) => T)} [maybeFn]
 * @returns {T}
 */
export function withTempBuffer(exports, memoryOrView, sizeOrBytes, alignOrFn, maybeFn) {
  if (typeof sizeOrBytes === "number") {
    const size = sizeOrBytes >>> 0;
    const align = typeof alignOrFn === "number" ? (alignOrFn >>> 0) : 8;
    const fn = typeof alignOrFn === "function" ? alignOrFn : maybeFn;
    if (typeof fn !== "function") {
      throw new TypeError("withTempBuffer requires a callback function");
    }
    const allocSize = size > 0 ? size : 1;
    const ptr = exports.tsfg_web_alloc(allocSize >>> 0, align >>> 0) >>> 0;
    if (ptr === 0) {
      throw new Error(`tsfg_web_alloc(${allocSize}, ${align}) returned null`);
    }
    try {
      if (size > 0) {
        const u8 = resolveU8(memoryOrView);
        if (ptr + size > u8.byteLength) {
          throw new RangeError(`withTempBuffer out of bounds: [${ptr}, ${ptr + size}) > ${u8.byteLength}`);
        }
        u8.fill(0, ptr, ptr + size);
      }
      return fn(ptr, size);
    } finally {
      exports.tsfg_web_free(ptr >>> 0, allocSize >>> 0, align >>> 0);
    }
  }

  const fn = /** @type {(ptr: number, len: number) => T} */ (
    typeof alignOrFn === "function" ? alignOrFn : maybeFn
  );
  const align = typeof alignOrFn === "number" ? alignOrFn : 8;
  if (typeof fn !== "function") {
    throw new TypeError("withTempBuffer requires a callback function");
  }
  const alloc = allocAndWriteBytes(exports, memoryOrView, sizeOrBytes, align);
  try {
    return fn(alloc.ptr, alloc.len);
  } finally {
    alloc.free();
  }
}

/**
 * Decodes `TsfgEngineStats` (48 bytes, identical across 32/64-bit).
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number} ptr
 */
export function readEngineStats(memoryOrView, ptr) {
  const p = ptr >>> 0;
  const dv = resolveDv(memoryOrView);
  return {
    gcAllocCount: dv.getBigUint64(p + 0, true),
    gcHeapBytes: dv.getBigUint64(p + 8, true),
    gcCollectionCount: dv.getBigUint64(p + 16, true),
    scratchPeakBytes: dv.getBigUint64(p + 24, true),
    loadedModuleCount: dv.getUint32(p + 32, true),
    totalFuelConsumed: dv.getBigUint64(p + 40, true),
  };
}

/**
 * Size in bytes of wasm32 `TsfgTrapInfo` (4-byte pointers, 4-byte aligned).
 */
export const WASM32_TRAP_INFO_SIZE = 484;
export const WASM32_ENGINE_STATS_SIZE = 48;

/**
 * Decodes wasm32 `TsfgTrapInfo` (484 bytes, align 4).
 * @param {LinearMemoryView | WebAssembly.Memory} memoryOrView
 * @param {number} ptr
 */
export function readTrapInfo32(memoryOrView, ptr) {
  const p = ptr >>> 0;
  const dv = resolveDv(memoryOrView);
  const trapCode = dv.getInt32(p + 0, true);
  const pc = dv.getUint32(p + 4, true);
  const line = dv.getUint32(p + 8, true);
  const column = dv.getUint32(p + 12, true);
  const trapNamePtr = dv.getUint32(p + 16, true);
  const fnNamePtr = dv.getUint32(p + 20, true);
  const message = readCString(memoryOrView, p + 24, 256);
  const filePtr = dv.getUint32(p + 280, true);
  const frameCount = Math.min(dv.getUint32(p + 284, true), 8);
  /** @type {Array<{ functionName: string, file: string, line: number, column: number, pc: number }>} */
  const frames = [];
  for (let i = 0; i < frameCount; i += 1) {
    const fp = p + 292 + i * 24;
    frames.push({
      functionName: readCString(memoryOrView, dv.getUint32(fp + 0, true), 256),
      file: readCString(memoryOrView, dv.getUint32(fp + 4, true), 512),
      line: dv.getUint32(fp + 8, true),
      column: dv.getUint32(fp + 12, true),
      pc: dv.getUint32(fp + 16, true),
    });
  }
  return {
    trapCode,
    pc,
    line,
    column,
    trapName: trapNamePtr ? readCString(memoryOrView, trapNamePtr, 128) : (TSFG_TRAP_NAMES[trapCode] || "unknown-trap"),
    functionName: readCString(memoryOrView, fnNamePtr, 256),
    message,
    file: readCString(memoryOrView, filePtr, 512),
    frameCount,
    frames,
  };
}

/**
 * Deterministic SplitMix64 PRNG for replay/test entropy injection.
 * @param {bigint | number} seed
 */
function createDeterministicPrng(seed) {
  let state = BigInt.asUintN(64, BigInt(seed));
  return function nextByte() {
    state = BigInt.asUintN(64, state + 0x9e3779b97f4a7c15n);
    let z = state;
    z = BigInt.asUintN(64, (z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n);
    z = BigInt.asUintN(64, (z ^ (z >> 27n)) * 0x94d049bb133111ebn);
    z = z ^ (z >> 31n);
    return Number(z & 0xffn);
  };
}

/**
 * Converts a non-negative floating-point duration scaled by `scaleNum` (e.g. `1_000` or `1_000_000`)
 * to nanoseconds (`bigint`) without `Number.MAX_SAFE_INTEGER` precision loss.
 * @param {number} delta
 * @param {number} scaleNum
 * @param {bigint} scaleBig
 * @returns {bigint}
 */
function scaledDeltaToNs(delta, scaleNum, scaleBig) {
  const clamped = delta > 0 ? delta : 0;
  const whole = Math.trunc(clamped);
  const frac = clamped - whole;
  return BigInt(whole) * scaleBig + BigInt(Math.trunc(frac * scaleNum));
}

/**
 * Default monotonic nanosecond clock adapter (Node -> WeChat -> Douyin -> Browser -> Date fallback).
 * Subtracts initial `t0` for WeChat/Douyin `getPerformance()` to avoid iOS epoch-microsecond
 * `Number.MAX_SAFE_INTEGER` precision loss, and handles WeChat platform units vs Douyin ms.
 * @param {Record<string, any>} [env]
 * @returns {() => bigint}
 */
export function createMonotonicClock(env = globalThis) {
  if (typeof env.process !== "undefined" && env.process?.hrtime && typeof env.process.hrtime.bigint === "function") {
    const hr = env.process.hrtime;
    return () => hr.bigint();
  }
  if (env.wx && typeof env.wx.getPerformance === "function") {
    const perf = env.wx.getPerformance();
    if (perf && typeof perf.now === "function") {
      let wxPlatform = "";
      try {
        wxPlatform = String(
          env.wx.getDeviceInfo?.()?.platform ||
          env.wx.getSystemInfoSync?.()?.platform ||
          "",
        ).toLowerCase();
      } catch {
        wxPlatform = "";
      }
      const isMs = wxPlatform === "devtools";
      const scaleNum = isMs ? 1_000_000 : 1_000;
      const scaleBig = isMs ? 1_000_000n : 1_000n;
      const t0 = perf.now();
      return () => scaledDeltaToNs(perf.now() - t0, scaleNum, scaleBig);
    }
  }
  if (env.tt && typeof env.tt.getPerformance === "function") {
    const perf = env.tt.getPerformance();
    if (perf && typeof perf.now === "function") {
      const t0 = perf.now();
      return () => scaledDeltaToNs(perf.now() - t0, 1_000_000, 1_000_000n);
    }
  }
  if (env.performance && typeof env.performance.now === "function") {
    const perf = env.performance;
    return () => scaledDeltaToNs(perf.now(), 1_000_000, 1_000_000n);
  }
  return () => BigInt(Date.now()) * 1_000_000n;
}

const DEFAULT_MAX_LOG_ENTRIES = 1024;
const DEFAULT_MAX_TRAP_ENTRIES = 1024;

/**
 * Creates the `tsfg_web_host_v1` (`"tsfg_host"`) Wasm import object and mutable host state.
 *
 * @param {object} [options]
 * @param {"single" | "shared"} [options.threading]
 * @param {WebAssembly.Memory | null} [options.memory]
 * @param {Record<string, any>} [options.env]
 * @param {Record<string, any>} [options.envImports]
 * @param {() => bigint} [options.monotonicNowNs]
 * @param {boolean | { startNs?: bigint | number, stepNs?: bigint | number }} [options.deterministicClock]
 * @param {bigint | number} [options.entropySeed]
 * @param {(dst: Uint8Array) => number} [options.fillEntropy]
 * @param {(level: number, message: string, timestampNs: bigint) => void} [options.onLog]
 * @param {(trap: { trapCode: number, trapName: string, message: string, timestampNs: bigint }) => void} [options.onTrap]
 * @param {(oldPages: number, newPages: number) => void} [options.onMemoryGrow]
 * @param {(taskCount: number, cbTableIdx: number, ctxPtr: number) => number} [options.dispatchAndWait]
 * @param {number} [options.maxLogEntries]
 * @param {number} [options.maxTrapEntries]
 */
export function createHostImports(options = {}) {
  const threading = options.threading === "shared" ? "shared" : "single";
  const env = options.env || globalThis;
  const memoryView = new LinearMemoryView(options.memory || null, options.onMemoryGrow || null);
  const maxLogEntries = options.maxLogEntries !== undefined
    ? Math.max(1, options.maxLogEntries | 0)
    : DEFAULT_MAX_LOG_ENTRIES;
  const maxTrapEntries = options.maxTrapEntries !== undefined
    ? Math.max(1, options.maxTrapEntries | 0)
    : DEFAULT_MAX_TRAP_ENTRIES;

  /** @type {() => bigint} */
  let clockFn;
  if (typeof options.monotonicNowNs === "function") {
    const customClock = options.monotonicNowNs;
    clockFn = () => BigInt(customClock());
  } else if (options.deterministicClock) {
    const cfg = typeof options.deterministicClock === "object" ? options.deterministicClock : {};
    let current = BigInt(cfg.startNs ?? 0n);
    const step = BigInt(cfg.stepNs ?? 1000n);
    clockFn = () => {
      const v = current;
      current += step;
      return v;
    };
  } else {
    clockFn = createMonotonicClock(env);
  }

  const prngNextByte = options.entropySeed !== undefined
    ? createDeterministicPrng(options.entropySeed)
    : null;
  /** @type {bigint | null} */
  let fallbackEntropyState = null;

  /** @type {Array<{ level: number, message: string, timestampNs: bigint }>} */
  const logs = [];
  /** @type {Array<{ trapCode: number, trapName: string, message: string, timestampNs: bigint }>} */
  const traps = [];
  /** @type {{ trapCode: number, trapName: string, message: string, timestampNs: bigint } | null} */
  let lastTrap = null;
  let trapSeq = 0;
  /** @type {WebAssembly.Instance | null} */
  let boundInstance = null;
  /** @type {((taskCount: number, cbTableIdx: number, ctxPtr: number) => number) | null} */
  let dispatchHandler = typeof options.dispatchAndWait === "function" ? options.dispatchAndWait : null;

  /**
   * Inline deterministic fallback when `shared` runs with 0 external workers.
   * @param {number} taskCount
   * @param {number} cbTableIdx
   * @param {number} ctxPtr
   * @returns {number}
   */
  function inlineDispatch(taskCount, cbTableIdx, ctxPtr) {
    if (taskCount === 0) return 0;
    const exports = /** @type {Record<string, any> | undefined} */ (boundInstance?.exports);
    if (!exports) return -1;
    if (typeof exports.tsfg_web_worker_invoke === "function") {
      for (let i = 0; i < taskCount; i += 1) {
        const rc = exports.tsfg_web_worker_invoke(cbTableIdx, i, ctxPtr, 0) | 0;
        if (rc !== 0) return rc;
      }
      return 0;
    }
    const table = /** @type {WebAssembly.Table | undefined} */ (exports.__indirect_function_table);
    if (!table) return -1;
    const fn = table.get(cbTableIdx);
    if (typeof fn !== "function") return -1;
    const arity = fn.length;
    for (let i = 0; i < taskCount; i += 1) {
      const ret = arity >= 3 ? fn(i, ctxPtr, 0) : arity === 2 ? fn(i, ctxPtr) : arity === 1 ? fn(i) : fn();
      if (typeof ret === "number" && (ret | 0) !== 0) return ret | 0;
    }
    return 0;
  }

  /** @type {Record<string, Function>} */
  const tsfgHost = {
    monotonic_now_ns() {
      return clockFn();
    },

    /**
     * @param {number} ptr
     * @param {number} len
     * @returns {number}
     */
    fill_entropy(ptr, len) {
      const p = ptr >>> 0;
      const n = len >>> 0;
      if (n === 0) return 0;
      let u8 = memoryView.u8();
      if (p + n > u8.byteLength) return -1;

      if (typeof options.fillEntropy === "function") {
        const tmp = new Uint8Array(n);
        const rc = options.fillEntropy(tmp) | 0;
        if (rc !== 0) return rc;
        // Re-read view after user callback in case linear memory grew/detached.
        u8 = memoryView.u8();
        if (p + n > u8.byteLength) return -1;
        u8.set(tmp, p);
        return 0;
      }

      if (prngNextByte) {
        for (let i = 0; i < n; i += 1) {
          u8[p + i] = prngNextByte();
        }
        return 0;
      }

      const cryptoApi = env.crypto;
      if (cryptoApi && typeof cryptoApi.getRandomValues === "function") {
        const chunkLen = Math.min(n, 65536);
        const tmp = new Uint8Array(chunkLen);
        let offset = 0;
        while (offset < n) {
          const take = Math.min(chunkLen, n - offset);
          const slice = take === chunkLen ? tmp : tmp.subarray(0, take);
          cryptoApi.getRandomValues(slice);
          u8.set(slice, p + offset);
          offset += take;
        }
        return 0;
      }

      // Lazily-initialized stateful PRNG advancing across calls + mixing clock when crypto is absent.
      const tick = clockFn();
      if (fallbackEntropyState === null) {
        fallbackEntropyState = BigInt.asUintN(64, tick ^ 0x243f6a8885a308d3n);
      } else {
        fallbackEntropyState = BigInt.asUintN(64, fallbackEntropyState ^ (tick * 0x9e3779b97f4a7c15n));
      }
      for (let i = 0; i < n; i += 1) {
        fallbackEntropyState = BigInt.asUintN(64, fallbackEntropyState + 0x9e3779b97f4a7c15n);
        let z = fallbackEntropyState;
        z = BigInt.asUintN(64, (z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n);
        z = BigInt.asUintN(64, (z ^ (z >> 27n)) * 0x94d049bb133111ebn);
        z = z ^ (z >> 31n);
        u8[p + i] = Number(z & 0xffn);
      }
      return 0;
    },

    /**
     * @param {number} oldPages
     * @param {number} newPages
     */
    on_memory_grow(oldPages, newPages) {
      memoryView.refresh(oldPages >>> 0, newPages >>> 0);
    },

    /**
     * @param {number} level
     * @param {number} ptr
     * @param {number} len
     */
    log_write(level, ptr, len) {
      const msg = len > 0 ? readUtf8(memoryView, ptr >>> 0, len >>> 0) : "";
      const timestampNs = clockFn();
      const entry = { level: level | 0, message: msg, timestampNs };
      if (logs.length >= maxLogEntries) {
        logs.splice(0, logs.length - maxLogEntries + 1);
      }
      logs.push(entry);
      if (typeof options.onLog === "function") {
        options.onLog(entry.level, entry.message, entry.timestampNs);
      }
    },

    /**
     * @param {number} trapCode
     * @param {number} msgPtr
     * @param {number} msgLen
     */
    on_trap(trapCode, msgPtr, msgLen) {
      const code = trapCode | 0;
      const msg = msgLen > 0 ? readUtf8(memoryView, msgPtr >>> 0, msgLen >>> 0) : "";
      const timestampNs = clockFn();
      const record = {
        trapCode: code,
        trapName: TSFG_TRAP_NAMES[code] || "unknown-trap",
        message: msg,
        timestampNs,
      };
      trapSeq += 1;
      lastTrap = record;
      if (traps.length >= maxTrapEntries) {
        traps.splice(0, traps.length - maxTrapEntries + 1);
      }
      traps.push(record);
      if (typeof options.onTrap === "function") {
        options.onTrap(record);
      }
    },
  };

  if (threading === "shared") {
    tsfgHost.worker_dispatch_and_wait = function worker_dispatch_and_wait(taskCount, cbTableIdx, ctxPtr) {
      const count = taskCount >>> 0;
      const cbIdx = cbTableIdx >>> 0;
      const ctx = ctxPtr >>> 0;
      if (count === 0) return 0;
      if (dispatchHandler) {
        return dispatchHandler(count, cbIdx, ctx) | 0;
      }
      return inlineDispatch(count, cbIdx, ctx) | 0;
    };

    tsfgHost.worker_notify = function worker_notify(addr, count) {
      const byteAddr = addr >>> 0;
      if ((byteAddr & 3) !== 0 || !memoryView.isShared || typeof Atomics === "undefined") {
        return -1;
      }
      const i32 = memoryView.i32();
      const idx = byteAddr >>> 2;
      if (idx >= i32.length) return -1;
      return Atomics.notify(i32, idx, count >>> 0) | 0;
    };

    tsfgHost.worker_wait = function worker_wait(addr, expected, timeoutNs) {
      const byteAddr = addr >>> 0;
      if ((byteAddr & 3) !== 0 || !memoryView.isShared || typeof Atomics === "undefined") {
        return -1;
      }
      const i32 = memoryView.i32();
      const idx = byteAddr >>> 2;
      if (idx >= i32.length) return -1;
      const tNs = typeof timeoutNs === "bigint" ? timeoutNs : BigInt(timeoutNs);
      const timeoutMs = tNs < 0n ? undefined : Number(tNs) / 1e6;
      try {
        const res = Atomics.wait(i32, idx, expected | 0, timeoutMs);
        if (res === "ok") return 0;
        if (res === "not-equal") return 1;
        if (res === "timed-out") return 2;
        return -1;
      } catch {
        return -1;
      }
    };
  }

  /** @type {Record<string, Record<string, any>>} */
  const imports = {
    tsfg_host: tsfgHost,
  };

  if (options.memory || options.envImports) {
    imports.env = {
      ...(options.envImports || {}),
      ...(options.memory ? { memory: options.memory } : {}),
    };
  }

  const hostState = {
    threading,
    memoryView,
    logs,
    traps,
    get lastTrap() {
      return lastTrap;
    },
    get trapSeq() {
      return trapSeq;
    },
    clearLastTrap() {
      lastTrap = null;
    },
    clearTraps() {
      lastTrap = null;
      traps.length = 0;
    },
    /**
     * @param {WebAssembly.Instance} instance
     */
    attachInstance(instance) {
      boundInstance = instance;
      const exports = /** @type {Record<string, any>} */ (instance.exports);
      if (!memoryView.memory && exports.memory instanceof WebAssembly.Memory) {
        memoryView.attachMemory(exports.memory);
      }
    },
    /**
     * @param {((taskCount: number, cbTableIdx: number, ctxPtr: number) => number) | null} fn
     */
    setDispatchHandler(fn) {
      dispatchHandler = fn;
    },
  };

  return { imports, hostState };
}

/**
 * Reads an unsigned 32-bit LEB128 integer from `bytes` starting at `cursor.pos`.
 * Enforces `shift < 35` so malformed overlong encodings fail loudly instead of wrapping.
 * @param {Uint8Array} bytes
 * @param {{ pos: number }} cursor
 * @returns {number}
 */
function readUleb128(bytes, cursor) {
  let result = 0;
  let shift = 0;
  while (cursor.pos < bytes.length && shift < 35) {
    const byte = bytes[cursor.pos++];
    result |= (byte & 0x7f) << shift;
    if ((byte & 0x80) === 0) return result >>> 0;
    shift += 7;
  }
  throw new RangeError("Malformed or overlong ULEB128 in Wasm binary");
}

/**
 * Reads a length-prefixed UTF-8 name in Wasm binary format.
 * @param {Uint8Array} bytes
 * @param {{ pos: number }} cursor
 * @returns {string}
 */
function readWasmName(bytes, cursor) {
  const len = readUleb128(bytes, cursor);
  if (cursor.pos + len > bytes.length) {
    throw new RangeError("Truncated Wasm name string");
  }
  const slice = bytes.subarray(cursor.pos, cursor.pos + len);
  cursor.pos += len;
  return decodeUtf8Bytes(slice);
}

/**
 * Inspects a Wasm binary's Import section for an imported memory (e.g. `env.memory`)
 * to determine exact `{ initial, maximum, shared }` limits before instantiation.
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView} wasmBytes
 * @returns {{ module: string, name: string, initial: number, maximum: number | undefined, shared: boolean } | null}
 */
export function inspectWasmMemoryImport(wasmBytes) {
  const bytes = toUint8Array(wasmBytes);
  if (bytes.byteLength < 8) return null;
  if (bytes[0] !== 0x00 || bytes[1] !== 0x61 || bytes[2] !== 0x73 || bytes[3] !== 0x6d) {
    return null;
  }
  try {
    const cursor = { pos: 8 };
    while (cursor.pos < bytes.byteLength) {
      const sectionId = bytes[cursor.pos++];
      const sectionLen = readUleb128(bytes, cursor);
      const sectionEnd = cursor.pos + sectionLen;
      if (sectionEnd > bytes.byteLength) return null;
      if (sectionId === 2) {
        const count = readUleb128(bytes, cursor);
        for (let i = 0; i < count && cursor.pos < sectionEnd; i += 1) {
          const modName = readWasmName(bytes, cursor);
          const fieldName = readWasmName(bytes, cursor);
          const kind = bytes[cursor.pos++];
          if (kind === 0) {
            readUleb128(bytes, cursor);
          } else if (kind === 1) {
            cursor.pos += 1; // elemtype
            const flags = bytes[cursor.pos++];
            readUleb128(bytes, cursor);
            if ((flags & 0x01) !== 0) readUleb128(bytes, cursor);
          } else if (kind === 2) {
            const flags = bytes[cursor.pos++];
            const hasMax = (flags & 0x01) !== 0;
            const shared = (flags & 0x02) !== 0;
            const initial = readUleb128(bytes, cursor);
            const maximum = hasMax ? readUleb128(bytes, cursor) : undefined;
            return { module: modName, name: fieldName, initial, maximum, shared };
          } else if (kind === 3) {
            cursor.pos += 2; // valtype + mutability
          } else if (kind === 4) {
            cursor.pos += 1; // attribute
            readUleb128(bytes, cursor);
          } else {
            break;
          }
        }
        return null;
      }
      cursor.pos = sectionEnd;
    }
  } catch {
    return null;
  }
  return null;
}

/**
 * Parses the standard WebAssembly `dylink.0` custom section (if present).
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView} wasmBytes
 * @returns {{ present: boolean, memorySize: number, memoryAlign: number, tableSize: number, tableAlign: number, needed: string[] }}
 */
export function parseDylink0Section(wasmBytes) {
  const bytes = toUint8Array(wasmBytes);
  const result = {
    present: false,
    memorySize: 0,
    memoryAlign: 4,
    tableSize: 0,
    tableAlign: 0,
    needed: /** @type {string[]} */ ([]),
  };
  if (bytes.byteLength < 8) return result;
  if (bytes[0] !== 0x00 || bytes[1] !== 0x61 || bytes[2] !== 0x73 || bytes[3] !== 0x6d) {
    return result;
  }
  const cursor = { pos: 8 };
  while (cursor.pos < bytes.byteLength) {
    const sectionId = bytes[cursor.pos++];
    const sectionLen = readUleb128(bytes, cursor);
    const sectionEnd = Math.min(bytes.byteLength, cursor.pos + sectionLen);
    if (sectionId === 0) {
      const name = readWasmName(bytes, cursor);
      if (name === "dylink.0") {
        result.present = true;
        while (cursor.pos < sectionEnd) {
          const subType = bytes[cursor.pos++];
          const subLen = readUleb128(bytes, cursor);
          const subEnd = Math.min(sectionEnd, cursor.pos + subLen);
          if (subType === 1) {
            result.memorySize = readUleb128(bytes, cursor);
            result.memoryAlign = readUleb128(bytes, cursor);
            result.tableSize = readUleb128(bytes, cursor);
            result.tableAlign = readUleb128(bytes, cursor);
          } else if (subType === 2) {
            const neededCount = readUleb128(bytes, cursor);
            for (let i = 0; i < neededCount && cursor.pos < subEnd; i += 1) {
              result.needed.push(readWasmName(bytes, cursor));
            }
          }
          cursor.pos = subEnd;
        }
        return result;
      }
    }
    cursor.pos = sectionEnd;
  }
  return result;
}

/**
 * @typedef {{
 *   memoryBase: number,
 *   memorySize: number,
 *   memoryAlign: number,
 *   tableBase: number,
 *   tableSize: number,
 *   ownedSlots: number[],
 *   freeMemory?: ((ptr: number, size: number, align: number) => void) | null,
 *   released?: boolean,
 * }} SideModuleResources
 */

/**
 * Manages `__indirect_function_table` (`WebAssembly.Table`) slot allocation,
 * `table.grow`, trap-stub overwrite on epoch reclaim, side-module resource cleanup,
 * and Slot Free-List reuse.
 * Strictly gated by an unforgeable `dynamicNativeCode` capability latched at construction.
 */
export class WebTableSlotManager {
  #dynamicNativeCode;
  /** @type {WebAssembly.Table | null} */
  #table;
  /** @type {Function | null} */
  #trapStub;
  /** @type {(() => number) | null} */
  #runtimeAllocSlot;
  /** @type {((slot: number) => number) | null} */
  #runtimeFreeSlot;
  /** @type {((ptr: number, size: number, align: number) => void) | null} */
  #runtimeFreeMemory;
  /** @type {number[]} */
  #freeList = [];
  #runtimeFreeCount = 0;
  /** @type {Map<number, { epoch: number, instance: WebAssembly.Instance | null, exportName: string | null, sideResources: SideModuleResources | null }>} */
  #activeSlots = new Map();
  /** @type {Array<{ slot: number, retiredEpoch: number, instance: WebAssembly.Instance | null, sideResources: SideModuleResources | null }>} */
  #retired = [];
  #currentEpoch = 1;
  #maxSlots;

  /**
   * @param {object} options
   * @param {WebAssembly.Table | null} [options.table]
   * @param {boolean} options.dynamicNativeCode
   * @param {Function | null} [options.trapStub]
   * @param {(() => number) | null} [options.runtimeAllocSlot]
   * @param {((slot: number) => number) | null} [options.runtimeFreeSlot]
   * @param {((ptr: number, size: number, align: number) => void) | null} [options.runtimeFreeMemory]
   * @param {number} [options.maxSlots]
   */
  constructor(options) {
    this.#dynamicNativeCode = Boolean(options.dynamicNativeCode);
    this.#table = options.table || null;
    this.#trapStub = typeof options.trapStub === "function" ? options.trapStub : null;
    this.#runtimeAllocSlot = typeof options.runtimeAllocSlot === "function" ? options.runtimeAllocSlot : null;
    this.#runtimeFreeSlot = typeof options.runtimeFreeSlot === "function" ? options.runtimeFreeSlot : null;
    this.#runtimeFreeMemory = typeof options.runtimeFreeMemory === "function" ? options.runtimeFreeMemory : null;
    this.#maxSlots = options.maxSlots ?? 65536;
  }

  get dynamicNativeCode() {
    return this.#dynamicNativeCode;
  }

  get table() {
    return this.#table;
  }

  get currentEpoch() {
    return this.#currentEpoch;
  }

  get freeListSize() {
    return this.#runtimeAllocSlot ? this.#runtimeFreeCount : this.#freeList.length;
  }

  get activeCount() {
    return this.#activeSlots.size;
  }

  get retiredCount() {
    return this.#retired.length;
  }

  get tableLength() {
    return this.#table ? this.#table.length : 0;
  }

  /**
   * @returns {number[]}
   */
  getFreeSlotsSnapshot() {
    return this.#freeList.slice();
  }

  /**
   * Ensures `dynamicNativeCode` capability is latched true; fails closed otherwise.
   */
  assertDynamicNativeCode() {
    if (!this.#dynamicNativeCode) {
      throw new WebCapabilityError(
        "CapabilityDenied",
        "Dynamic native Wasm patching is denied by host capability policy",
        TSFG_CAPABILITY_DENIED,
      );
    }
  }

  /**
   * Ensures table has at least `minLength` entries via `table.grow`.
   * @param {number} minLength
   */
  #ensureTableCapacity(minLength) {
    if (!this.#table) {
      throw new Error("WebAssembly.Table (__indirect_function_table) is not available");
    }
    if (minLength > this.#maxSlots) {
      throw new RangeError(`WebAssembly.Table growth ${minLength} exceeds maxSlots ${this.#maxSlots}`);
    }
    if (this.#table.length < minLength) {
      this.#table.grow(minLength - this.#table.length);
    }
  }

  /**
   * Returns a single non-zero slot to the single active Slot Free-List.
   * @param {number} slot
   */
  #returnSlotToFreeList(slot) {
    const idx = slot >>> 0;
    if (idx === 0) return;
    if (this.#runtimeAllocSlot) {
      if (this.#runtimeFreeSlot) {
        const rc = this.#runtimeFreeSlot(idx) | 0;
        if (rc === 0) {
          this.#runtimeFreeCount += 1;
        }
      } else {
        this.#runtimeFreeCount += 1;
      }
    } else if (!this.#freeList.includes(idx)) {
      this.#freeList.push(idx);
    }
  }

  /**
   * Releases linear memory, `__table_base` slots, and owned `GOT.func` slots belonging to a
   * `dylink.0` side module. Idempotent.
   * @param {SideModuleResources | null | undefined} res
   */
  releaseSideResources(res) {
    if (!res || res.released) return;
    res.released = true;

    if (res.memoryBase > 0 && res.memorySize > 0) {
      const freeMem = typeof res.freeMemory === "function" ? res.freeMemory : this.#runtimeFreeMemory;
      if (freeMem) {
        freeMem(res.memoryBase >>> 0, res.memorySize >>> 0, (res.memoryAlign || 16) >>> 0);
      }
    }

    const tblBase = res.tableBase >>> 0;
    const tblSize = res.tableSize >>> 0;
    if (tblSize > 0) {
      for (let i = 0; i < tblSize; i += 1) {
        const s = (tblBase + i) >>> 0;
        if (this.#table && s < this.#table.length) {
          this.#table.set(s, this.#trapStub);
        }
        if (s > 0) {
          this.#activeSlots.delete(s);
          this.#returnSlotToFreeList(s);
        }
      }
    }

    if (Array.isArray(res.ownedSlots)) {
      for (const rawSlot of res.ownedSlots) {
        const s = rawSlot >>> 0;
        if (s === 0) continue;
        this.#activeSlots.delete(s);
        if (this.#table && s < this.#table.length) {
          this.#table.set(s, this.#trapStub);
        }
        this.#returnSlotToFreeList(s);
      }
    }
  }

  /**
   * Immediately overwrites and returns an active slot (used during instantiation rollback
   * before the slot was ever published to runtime callers).
   * @param {number} slot
   */
  releaseSlotImmediate(slot) {
    const idx = slot >>> 0;
    if (idx === 0) return;
    this.#activeSlots.delete(idx);
    if (this.#table && idx < this.#table.length) {
      this.#table.set(idx, this.#trapStub);
    }
    this.#returnSlotToFreeList(idx);
  }

  /**
   * Allocates a table slot (reusing from Slot Free-List first, otherwise growing the table)
   * and optionally binds a Wasm function into it.
   *
   * When `#runtimeAllocSlot` is wired, Zig's unified slot pool is the single source of truth
   * (no parallel JS `#freeList` duplication); standalone mode uses `#freeList`.
   *
   * @param {Function | null} [wasmFn]
   * @param {{ instance?: WebAssembly.Instance | null, exportName?: string | null, sideResources?: SideModuleResources | null }} [meta]
   * @returns {number}
   */
  allocateSlot(wasmFn = null, meta = {}) {
    this.assertDynamicNativeCode();
    if (!this.#table) {
      throw new Error("WebAssembly.Table (__indirect_function_table) is not available");
    }

    /** @type {number} */
    let slot;
    let poppedFromRuntime = false;
    let poppedFromFreeList = false;

    if (this.#runtimeAllocSlot) {
      const rtSlot = this.#runtimeAllocSlot() >>> 0;
      if (rtSlot !== 0xffffffff) {
        slot = rtSlot;
        poppedFromRuntime = true;
        if (this.#runtimeFreeCount > 0) {
          this.#runtimeFreeCount -= 1;
        }
      } else {
        if (this.#table.length + 1 > this.#maxSlots) {
          throw new RangeError(`WebAssembly.Table reached maxSlots ${this.#maxSlots}`);
        }
        slot = this.#table.grow(1);
      }
    } else if (this.#freeList.length > 0) {
      slot = /** @type {number} */ (this.#freeList.pop());
      poppedFromFreeList = true;
    } else {
      if (this.#table.length + 1 > this.#maxSlots) {
        throw new RangeError(`WebAssembly.Table reached maxSlots ${this.#maxSlots}`);
      }
      slot = this.#table.grow(1);
    }

    if (this.#activeSlots.has(slot)) {
      throw new Error(`WebTableSlotManager invariant violation: slot ${slot} is already active`);
    }

    try {
      this.#ensureTableCapacity(slot + 1);
      if (wasmFn !== null) {
        this.#table.set(slot, wasmFn);
      }
    } catch (err) {
      // Return popped or newly grown slot cleanly so failed grow/set never leaks a slot.
      if (poppedFromFreeList) {
        if (!this.#freeList.includes(slot)) {
          this.#freeList.push(slot);
        }
      } else if (poppedFromRuntime || slot > 0) {
        this.#returnSlotToFreeList(slot);
      }
      throw err;
    }

    this.#activeSlots.set(slot, {
      epoch: this.#currentEpoch,
      instance: meta.instance || null,
      exportName: meta.exportName || null,
      sideResources: meta.sideResources || null,
    });
    return slot;
  }

  /**
   * Reserves `count` contiguous table slots for a `dylink.0` side module's `__table_base`,
   * honoring `alignPow2` (`1 << alignPow2`) table alignment.
   * @param {number} count
   * @param {number} [alignPow2]
   * @returns {number}
   */
  allocateRange(count, alignPow2 = 0) {
    this.assertDynamicNativeCode();
    if (!this.#table) {
      throw new Error("WebAssembly.Table (__indirect_function_table) is not available");
    }
    const n = count >>> 0;
    if (n === 0) return this.#table.length;
    const alignShift = Math.min(alignPow2 >>> 0, 16);
    const alignment = alignShift > 0 ? (1 << alignShift) : 1;
    const curLen = this.#table.length;
    const rem = curLen % alignment;
    const pad = rem === 0 ? 0 : (alignment - rem);
    const totalGrow = pad + n;
    if (curLen + totalGrow > this.#maxSlots) {
      throw new RangeError(
        `WebAssembly.Table range growth (${totalGrow} = pad ${pad} + ${n}) exceeds maxSlots ${this.#maxSlots}`,
      );
    }
    const rawBase = this.#table.grow(totalGrow);
    for (let i = 0; i < pad; i += 1) {
      this.#table.set(rawBase + i, this.#trapStub);
    }
    return rawBase + pad;
  }

  /**
   * Marks an allocated slot as retired at the current epoch (to be overwritten with trap stub,
   * have side-module resources freed, and be returned to Slot Free-List once `reclaimEpoch` runs).
   * Rejects reserved slot `0` and deduplicates repeated retire calls for the same slot.
   *
   * @param {number} slot
   * @param {WebAssembly.Instance | null} [instance]
   * @param {SideModuleResources | null} [sideResources]
   */
  retireSlot(slot, instance = null, sideResources = null) {
    const idx = slot >>> 0;
    if (idx === 0) {
      throw new RangeError("WebTableSlotManager cannot retire reserved table slot 0");
    }
    const prev = this.#activeSlots.get(idx);
    this.#activeSlots.delete(idx);

    const existing = this.#retired.find((entry) => entry.slot === idx);
    if (existing) {
      if (!existing.instance && (instance || prev?.instance)) {
        existing.instance = instance || prev?.instance || null;
      }
      if (!existing.sideResources && (sideResources || prev?.sideResources)) {
        existing.sideResources = sideResources || prev?.sideResources || null;
      }
      return;
    }

    this.#retired.push({
      slot: idx,
      retiredEpoch: this.#currentEpoch,
      instance: instance || prev?.instance || null,
      sideResources: sideResources || prev?.sideResources || null,
    });
  }

  /**
   * Advances epoch, overwrites every retired slot (`retiredEpoch <= safeEpoch`) with
   * the trap stub (or `null` funcref), frees associated `dylink.0` linear memory & side
   * table slots, releases old JS `WebAssembly.Instance` references, and returns the
   * reclaimed slots to the single active Slot Free-List for reuse.
   *
   * @param {number} [safeEpoch]
   * @returns {{ reclaimedCount: number, reclaimedSlots: number[], freeListSize: number, currentEpoch: number }}
   */
  reclaimEpoch(safeEpoch = this.#currentEpoch) {
    /** @type {number[]} */
    const reclaimedSlots = [];
    /** @type {typeof this.#retired} */
    const remaining = [];

    for (const entry of this.#retired) {
      if (entry.retiredEpoch <= safeEpoch) {
        if (this.#table && entry.slot < this.#table.length) {
          this.#table.set(entry.slot, this.#trapStub);
        }
        this.releaseSideResources(entry.sideResources);
        entry.sideResources = null;
        entry.instance = null;
        this.#returnSlotToFreeList(entry.slot);
        reclaimedSlots.push(entry.slot);
      } else {
        remaining.push(entry);
      }
    }
    this.#retired = remaining;
    this.#currentEpoch = Math.max(this.#currentEpoch, safeEpoch) + 1;

    return {
      reclaimedCount: reclaimedSlots.length,
      reclaimedSlots,
      freeListSize: this.freeListSize,
      currentEpoch: this.#currentEpoch,
    };
  }

  /**
   * Releases all retired and active slots and their side-module resources on engine teardown.
   */
  releaseAll() {
    for (const entry of this.#retired) {
      if (this.#table && entry.slot < this.#table.length) {
        this.#table.set(entry.slot, this.#trapStub);
      }
      this.releaseSideResources(entry.sideResources);
      entry.sideResources = null;
      entry.instance = null;
      this.#returnSlotToFreeList(entry.slot);
    }
    this.#retired = [];

    for (const [slot, meta] of this.#activeSlots.entries()) {
      if (this.#table && slot < this.#table.length) {
        this.#table.set(slot, this.#trapStub);
      }
      this.releaseSideResources(meta.sideResources);
      meta.sideResources = null;
      meta.instance = null;
      this.#returnSlotToFreeList(slot);
    }
    this.#activeSlots.clear();
  }
}

/**
 * Instantiates a Wasm `dylink.0` PIC side module sharing the main module's linear memory
 * and `__indirect_function_table`. Strictly gated by `slotManager.dynamicNativeCode === true`.
 *
 * Guarantees:
 * - Fail-closed when `dylink.memorySize > 0` without `tsfg_web_alloc`, when `dylink.tableSize > 0`
 *   without `__indirect_function_table`, or when `env.__stack_pointer` is imported without a valid global.
 * - Zero-fills `[memoryBase, memoryBase + allocatedMemSize)` immediately after allocation for `.bss`.
 * - Respects `dylink.tableAlign` (`1 << dylink.tableAlign`).
 * - Resolves self-referential `GOT.mem.<sym>` and `GOT.func.<sym>` placeholders from `sideExports`
 *   BEFORE calling `__wasm_apply_data_relocs` / `__wasm_call_ctors`, and caches `mainExports` `GOT.func` slots.
 * - Rolls back all allocated linear memory, table ranges, and GOT slots on any instantiation/relocation error.
 *
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView} patchBytes
 * @param {object} options
 * @param {WebTableSlotManager} options.slotManager
 * @param {WebAssembly.Memory} options.memory
 * @param {Record<string, any>} [options.mainExports]
 * @param {Record<string, any>} [options.hostImports]
 * @param {Map<string, number>} [options.gotFuncCache]
 * @param {number} [options.stackPointer]
 */
export async function instantiateDylinkSideModule(patchBytes, options) {
  const { slotManager, memory, mainExports = {}, hostImports = {}, gotFuncCache = null } = options;
  if (!slotManager || !(slotManager instanceof WebTableSlotManager)) {
    throw new TypeError("instantiateDylinkSideModule requires a WebTableSlotManager instance");
  }
  // Fail closed BEFORE touching WebAssembly.compile / WebAssembly.instantiate!
  slotManager.assertDynamicNativeCode();

  const bytes = toUint8Array(patchBytes);
  const dylink = parseDylink0Section(bytes);

  if (dylink.memorySize > 0 && typeof mainExports.tsfg_web_alloc !== "function") {
    throw new Error(
      `dylink.0 side module requires memorySize=${dylink.memorySize} but mainExports.tsfg_web_alloc is missing`,
    );
  }
  if (dylink.tableSize > 0 && !slotManager.table) {
    throw new Error(
      `dylink.0 side module requires tableSize=${dylink.tableSize} but __indirect_function_table is missing`,
    );
  }

  const sideModule = await WebAssembly.compile(bytes);
  const requiredImports = WebAssembly.Module.imports(sideModule);

  const needsStackPointer = requiredImports.some(
    (imp) => imp.module === "env" && imp.name === "__stack_pointer",
  );
  /** @type {WebAssembly.Global | null} */
  let stackGlobal = null;
  if (mainExports.__stack_pointer instanceof WebAssembly.Global) {
    stackGlobal = mainExports.__stack_pointer;
  } else if (typeof options.stackPointer === "number" && (options.stackPointer >>> 0) > 0) {
    stackGlobal = new WebAssembly.Global({ value: "i32", mutable: true }, options.stackPointer | 0);
  } else if (needsStackPointer) {
    throw new Error(
      "dylink.0 side module imports env.__stack_pointer but neither mainExports.__stack_pointer nor a non-zero options.stackPointer is available",
    );
  }

  const freeMemoryFn = typeof mainExports.tsfg_web_free === "function"
    ? (ptr, size, align) => mainExports.tsfg_web_free(ptr >>> 0, size >>> 0, align >>> 0)
    : null;

  let memoryBase = 0;
  let allocatedMemSize = 0;
  let allocatedMemAlign = 16;
  let tableBase = 0;
  let allocatedTableSize = 0;
  /** @type {number[]} */
  const ownedSlots = [];
  /** @type {Array<{ name: string, slot: number }>} */
  const newlyCachedGotFuncSlots = [];

  try {
    if (dylink.memorySize > 0) {
      allocatedMemAlign = Math.max(1, 1 << Math.min(dylink.memoryAlign >>> 0, 16));
      allocatedMemSize = dylink.memorySize >>> 0;
      memoryBase = mainExports.tsfg_web_alloc(allocatedMemSize, allocatedMemAlign >>> 0) >>> 0;
      if (memoryBase === 0) {
        throw new Error(`tsfg_web_alloc failed for dylink.0 memorySize=${allocatedMemSize}`);
      }
      // Guarantee clean zero-filled .bss before data segments are initialized by instantiation.
      const memU8 = new Uint8Array(memory.buffer);
      if (memoryBase + allocatedMemSize > memU8.byteLength) {
        throw new RangeError(
          `dylink.0 linear memory allocation [${memoryBase}, ${memoryBase + allocatedMemSize}) exceeds memory size ${memU8.byteLength}`,
        );
      }
      memU8.fill(0, memoryBase, memoryBase + allocatedMemSize);
    }

    if (dylink.tableSize > 0) {
      tableBase = slotManager.allocateRange(dylink.tableSize, dylink.tableAlign);
      allocatedTableSize = dylink.tableSize >>> 0;
    }

    /** @type {Record<string, Record<string, any>>} */
    const sideImports = {};
    /** @type {Array<{ name: string, global: WebAssembly.Global }>} */
    const pendingGotMem = [];
    /** @type {Array<{ name: string, global: WebAssembly.Global }>} */
    const pendingGotFunc = [];

    for (const imp of requiredImports) {
      if (!sideImports[imp.module]) {
        sideImports[imp.module] = {};
      }
      if (imp.module === "env") {
        if (imp.name === "memory") {
          sideImports.env.memory = memory;
        } else if (imp.name === "__indirect_function_table") {
          sideImports.env.__indirect_function_table = slotManager.table;
        } else if (imp.name === "__memory_base") {
          sideImports.env.__memory_base = imp.kind === "global"
            ? new WebAssembly.Global({ value: "i32", mutable: false }, memoryBase | 0)
            : memoryBase;
        } else if (imp.name === "__table_base") {
          sideImports.env.__table_base = imp.kind === "global"
            ? new WebAssembly.Global({ value: "i32", mutable: false }, tableBase | 0)
            : tableBase;
        } else if (imp.name === "__stack_pointer") {
          sideImports.env.__stack_pointer = stackGlobal;
        } else if (imp.name in mainExports) {
          sideImports.env[imp.name] = mainExports[imp.name];
        } else if (hostImports.env && imp.name in hostImports.env) {
          sideImports.env[imp.name] = hostImports.env[imp.name];
        }
      } else if (imp.module === "tsfg_host" && hostImports.tsfg_host) {
        sideImports.tsfg_host[imp.name] = hostImports.tsfg_host[imp.name];
      } else if (imp.module === "GOT.mem") {
        if (imp.name in mainExports) {
          const exp = mainExports[imp.name];
          const addr = typeof exp?.value === "number"
            ? exp.value
            : typeof exp === "number"
              ? exp
              : null;
          if (addr === null) {
            throw new Error(`dylink.0 GOT.mem.${imp.name} export on main module is not numeric`);
          }
          sideImports["GOT.mem"][imp.name] = new WebAssembly.Global({ value: "i32", mutable: true }, addr | 0);
        } else {
          // Placeholder for self-referential data symbol resolved from `sideExports` after instantiation.
          const g = new WebAssembly.Global({ value: "i32", mutable: true }, 0);
          sideImports["GOT.mem"][imp.name] = g;
          pendingGotMem.push({ name: imp.name, global: g });
        }
      } else if (imp.module === "GOT.func") {
        if (typeof mainExports[imp.name] === "function") {
          let slot = gotFuncCache ? gotFuncCache.get(imp.name) : undefined;
          if (slot === undefined) {
            slot = slotManager.allocateSlot(mainExports[imp.name], { exportName: imp.name });
            if (gotFuncCache) {
              gotFuncCache.set(imp.name, slot);
              newlyCachedGotFuncSlots.push({ name: imp.name, slot });
            } else {
              ownedSlots.push(slot);
            }
          }
          sideImports["GOT.func"][imp.name] = new WebAssembly.Global({ value: "i32", mutable: true }, slot | 0);
        } else {
          // Placeholder for self-referential function symbol resolved from `sideExports` after instantiation.
          const g = new WebAssembly.Global({ value: "i32", mutable: true }, 0);
          sideImports["GOT.func"][imp.name] = g;
          pendingGotFunc.push({ name: imp.name, global: g });
        }
      } else if (hostImports[imp.module] && imp.name in hostImports[imp.module]) {
        sideImports[imp.module][imp.name] = hostImports[imp.module][imp.name];
      }
    }

    const instance = await WebAssembly.instantiate(sideModule, sideImports);
    const sideExports = /** @type {Record<string, any>} */ (instance.exports);

    // Resolve self-referential GOT.mem and GOT.func BEFORE running relocs/ctors.
    for (const { name, global } of pendingGotMem) {
      if (!(name in sideExports)) {
        throw new Error(`Unresolved dylink.0 GOT.mem symbol "${name}"`);
      }
      const exp = sideExports[name];
      const relOffset = typeof exp?.value === "number"
        ? (exp.value >>> 0)
        : typeof exp === "number"
          ? (exp >>> 0)
          : null;
      if (relOffset === null) {
        throw new Error(`dylink.0 self-referential GOT.mem.${name} is not a numeric offset`);
      }
      global.value = ((memoryBase + relOffset) >>> 0) | 0;
    }

    for (const { name, global } of pendingGotFunc) {
      const fn = sideExports[name];
      if (typeof fn !== "function") {
        throw new Error(`Unresolved dylink.0 GOT.func symbol "${name}"`);
      }
      const slot = slotManager.allocateSlot(fn, { instance, exportName: name });
      ownedSlots.push(slot);
      global.value = slot | 0;
    }

    if (typeof sideExports.__wasm_apply_data_relocs === "function") {
      sideExports.__wasm_apply_data_relocs();
    }
    if (typeof sideExports.__wasm_call_ctors === "function") {
      sideExports.__wasm_call_ctors();
    }

    /** @type {SideModuleResources} */
    const sideResources = {
      memoryBase,
      memorySize: allocatedMemSize,
      memoryAlign: allocatedMemAlign,
      tableBase,
      tableSize: allocatedTableSize,
      ownedSlots: ownedSlots.slice(),
      freeMemory: freeMemoryFn,
      released: false,
    };

    return {
      instance,
      module: sideModule,
      exports: sideExports,
      dylink,
      memoryBase,
      memorySize: allocatedMemSize,
      memoryAlign: allocatedMemAlign,
      tableBase,
      tableSize: allocatedTableSize,
      ownedSlots: sideResources.ownedSlots,
      sideResources,
    };
  } catch (err) {
    // Roll back every resource allocated during this failed side-module instantiation.
    slotManager.releaseSideResources({
      memoryBase,
      memorySize: allocatedMemSize,
      memoryAlign: allocatedMemAlign,
      tableBase,
      tableSize: allocatedTableSize,
      ownedSlots,
      freeMemory: freeMemoryFn,
      released: false,
    });
    for (const { name, slot } of newlyCachedGotFuncSlots) {
      if (gotFuncCache && gotFuncCache.get(name) === slot) {
        gotFuncCache.delete(name);
      }
      slotManager.releaseSlotImmediate(slot);
    }
    throw err;
  }
}

/**
 * Formats a `Uint8Array` as lowercase hexadecimal string.
 * @param {Uint8Array} bytes
 * @returns {string}
 */
function bytesToHex(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i += 1) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

/**
 * Creates a unified high-level async runtime handle over an instantiated `tsfg-runtime` Wasm
 * instance. Used directly by `browser-loader.mjs` (in `single` / in-thread mode) and inside
 * `engine-worker.mjs` (in Dedicated Engine Main Worker `shared` mode).
 *
 * @param {object} params
 * @param {WebAssembly.Instance} params.instance
 * @param {WebAssembly.Module | null} [params.module]
 * @param {ReturnType<typeof createHostImports>["hostState"]} params.hostState
 * @param {Record<string, any>} params.imports
 * @param {"single" | "shared"} params.activeMode
 * @param {"auto" | "single" | "shared"} [params.requestedMode]
 * @param {boolean} [params.fallbackUsed]
 * @param {boolean} params.dynamicNativeCode
 * @param {number} [params.maxHeapBytes]
 * @param {number} [params.arenaBytes]
 * @param {number} [params.workerThreads]
 * @param {(() => Promise<void> | void) | null} [params.onDestroy]
 * @param {(() => Promise<void> | void) | null} [params.onAfterDestroy]
 */
export function createDirectRuntimeHandle(params) {
  const {
    instance,
    module = null,
    hostState,
    imports,
    activeMode,
    requestedMode = activeMode,
    fallbackUsed = false,
    dynamicNativeCode,
    maxHeapBytes = 16 * 1024 * 1024,
    arenaBytes = 65536,
    workerThreads = activeMode === "shared" ? 2 : 1,
    onDestroy = null,
    onAfterDestroy = null,
  } = params;

  hostState.attachInstance(instance);
  const exports = /** @type {Record<string, any>} */ (instance.exports);
  const memoryView = hostState.memoryView;

  // Verify ABI version if exported.
  const abiVersion = typeof exports.tsfg_web_abi_version === "function"
    ? (exports.tsfg_web_abi_version() >>> 0)
    : TSFG_WEB_ABI_VERSION;
  if (abiVersion !== TSFG_WEB_ABI_VERSION) {
    throw new WebCapabilityError(
      "AbiVersionMismatch",
      `Unsupported tsfg_web_abi_version=${abiVersion} (expected ${TSFG_WEB_ABI_VERSION})`,
    );
  }

  // Verify Wasm threading mode matches host activeMode.
  const expectedThreadingMode = activeMode === "shared"
    ? TSFG_WEB_THREADING_SHARED
    : TSFG_WEB_THREADING_SINGLE;
  const threadingMode = typeof exports.tsfg_web_threading_mode === "function"
    ? (exports.tsfg_web_threading_mode() >>> 0)
    : expectedThreadingMode;
  if (threadingMode !== expectedThreadingMode) {
    throw new WebCapabilityError(
      "ThreadingModeMismatch",
      `Wasm module tsfg_web_threading_mode()=${threadingMode} does not match activeMode="${activeMode}" (expected ${expectedThreadingMode})`,
    );
  }

  // Latch host capabilities exactly once at startup.
  if (typeof exports.tsfg_web_init_host_capabilities === "function") {
    const capRc = exports.tsfg_web_init_host_capabilities(dynamicNativeCode ? 1 : 0) | 0;
    if (capRc !== 0) {
      throw new WebCapabilityError(
        "CapabilityInitFailed",
        `tsfg_web_init_host_capabilities(${dynamicNativeCode ? 1 : 0}) failed with code ${capRc}`,
        capRc,
      );
    }
  }

  const table = exports.__indirect_function_table instanceof WebAssembly.Table
    ? exports.__indirect_function_table
    : null;
  const trapStub = typeof exports.tsfg_web_trap_stub === "function"
    ? exports.tsfg_web_trap_stub
    : null;

  const slotManager = new WebTableSlotManager({
    table,
    dynamicNativeCode,
    trapStub,
    runtimeAllocSlot: typeof exports.tsfg_web_table_alloc_slot === "function"
      ? () => exports.tsfg_web_table_alloc_slot() >>> 0
      : null,
    runtimeFreeSlot: typeof exports.tsfg_web_table_free_slot === "function"
      ? (slot) => exports.tsfg_web_table_free_slot(slot >>> 0) | 0
      : null,
    runtimeFreeMemory: typeof exports.tsfg_web_free === "function"
      ? (ptr, size, align) => exports.tsfg_web_free(ptr >>> 0, size >>> 0, align >>> 0)
      : null,
  });

  let engineHandle = 0;
  if (typeof exports.tsfg_engine_create === "function") {
    engineHandle = exports.tsfg_engine_create(
      maxHeapBytes >>> 0,
      arenaBytes >>> 0,
      workerThreads >>> 0,
    ) >>> 0;
    if (engineHandle === 0) {
      throw new Error(
        `tsfg_engine_create(${maxHeapBytes >>> 0}, ${arenaBytes >>> 0}, ${workerThreads >>> 0}) returned null (out of memory)`,
      );
    }
  }

  /** @type {Map<number, { slot: number, instance: WebAssembly.Instance, exportName: string, sideResources: SideModuleResources | null }>} */
  const activeNativePatches = new Map();
  /** @type {Map<string, number>} */
  const gotFuncCache = new Map();
  let destroyed = false;

  function ensureAlive() {
    if (destroyed) {
      throw new Error("tsfg Web runtime handle has already been destroyed");
    }
  }

  return {
    mode: activeMode,
    activeMode,
    requestedMode,
    fallbackUsed,
    abiVersion,
    threadingMode,
    get dynamicNativeCode() {
      return slotManager.dynamicNativeCode;
    },
    get engineHandle() {
      return engineHandle;
    },
    get instance() {
      return instance;
    },
    get module() {
      return module;
    },
    get exports() {
      return exports;
    },
    get memoryView() {
      return memoryView;
    },
    get slotManager() {
      return slotManager;
    },
    get hostState() {
      return hostState;
    },

    /**
     * Evaluates a one-shot `.tbc` bytecode function returning `i32`.
     * @param {Uint8Array | ArrayBuffer | ArrayBufferView} bytecode
     * @param {number} [fnIdx]
     * @param {number} [arg0]
     * @param {number} [arg1]
     */
    async evalI32(bytecode, fnIdx = 0, arg0 = 0, arg1 = 0) {
      ensureAlive();
      const bc = allocAndWriteBytes(exports, memoryView, bytecode, 8);
      try {
        return withTempBuffer(exports, memoryView, 4, 4, (outPtr) => {
          hostState.clearLastTrap();
          const beforeTrapSeq = hostState.trapSeq;
          const status = exports.tsfg_engine_eval_i32(
            engineHandle,
            bc.ptr,
            bc.len,
            fnIdx >>> 0,
            arg0 | 0,
            arg1 | 0,
            outPtr,
          ) | 0;
          const value = memoryView.dv().getInt32(outPtr, true);
          return {
            status,
            value,
            trap: status !== 0 && hostState.trapSeq !== beforeTrapSeq ? hostState.lastTrap : null,
          };
        });
      } finally {
        bc.free();
      }
    },

    /**
     * Loads a persistent `.tbc` module into the engine.
     * @param {Uint8Array | ArrayBuffer | ArrayBufferView} bytecode
     * @param {number} [flags]
     */
    async loadModule(bytecode, flags = 0) {
      ensureAlive();
      const bc = allocAndWriteBytes(exports, memoryView, bytecode, 8);
      try {
        const modHandle = (typeof exports.tsfg_engine_load_module_ex === "function"
          ? exports.tsfg_engine_load_module_ex(engineHandle, bc.ptr, bc.len, flags >>> 0)
          : exports.tsfg_engine_load_module(engineHandle, bc.ptr, bc.len)) >>> 0;
        if (modHandle === 0) {
          throw new Error("tsfg_engine_load_module_ex failed to load bytecode module");
        }
        return modHandle;
      } finally {
        bc.free();
      }
    },

    /**
     * Unloads a persistent module handle.
     * @param {number} modHandle
     */
    async unloadModule(modHandle) {
      ensureAlive();
      if (typeof exports.tsfg_engine_unload_module === "function") {
        exports.tsfg_engine_unload_module(engineHandle, modHandle >>> 0);
      }
    },

    /**
     * Evaluates a function on a loaded persistent module handle.
     * @param {number} modHandle
     * @param {number} [fnIdx]
     * @param {number} [arg0]
     * @param {number} [arg1]
     */
    async moduleEvalI32(modHandle, fnIdx = 0, arg0 = 0, arg1 = 0) {
      ensureAlive();
      return withTempBuffer(exports, memoryView, 4, 4, (outPtr) => {
        hostState.clearLastTrap();
        const beforeTrapSeq = hostState.trapSeq;
        const status = exports.tsfg_module_eval_i32(
          modHandle >>> 0,
          fnIdx >>> 0,
          arg0 | 0,
          arg1 | 0,
          outPtr,
        ) | 0;
        const value = memoryView.dv().getInt32(outPtr, true);
        return {
          status,
          value,
          trap: status !== 0 && hostState.trapSeq !== beforeTrapSeq ? hostState.lastTrap : null,
        };
      });
    },

    /**
     * Looks up a function export index by name on a loaded module handle.
     * @param {number} modHandle
     * @param {string} exportName
     */
    async moduleFindExport(modHandle, exportName) {
      ensureAlive();
      const nameBuf = allocAndWriteCString(exports, memoryView, exportName);
      try {
        return withTempBuffer(exports, memoryView, 4, 4, (outIdxPtr) => {
          const status = exports.tsfg_module_find_export(
            modHandle >>> 0,
            nameBuf.ptr,
            outIdxPtr,
          ) | 0;
          const fnIdx = memoryView.dv().getUint32(outIdxPtr, true);
          return { status, fnIdx };
        });
      } finally {
        nameBuf.free();
      }
    },

    /**
     * Sets fuel and call depth budget for subsequent evaluations.
     * @param {bigint | number} fuel
     * @param {number} maxDepth
     */
    async setCallBudget(fuel, maxDepth) {
      ensureAlive();
      if (typeof exports.tsfg_engine_set_call_budget === "function") {
        exports.tsfg_engine_set_call_budget(engineHandle, BigInt(fuel), maxDepth >>> 0);
      }
    },

    /**
     * Tier-1 `native -> bytecode` hot-reload (pure data bytes, zero dynamic Wasm compile).
     * Retires any active native table slot & side-module resources for `modId` in lockstep with Zig.
     * @param {number} modId
     * @param {Uint8Array | ArrayBuffer | ArrayBufferView} tbcBytes
     */
    async patchBytecode(modId, tbcBytes) {
      ensureAlive();
      const id = modId >>> 0;
      const bc = allocAndWriteBytes(exports, memoryView, tbcBytes, 8);
      try {
        const status = exports.tsfg_web_patch_bytecode(
          engineHandle,
          id,
          bc.ptr,
          bc.len,
        ) | 0;
        if (status === 0) {
          const prev = activeNativePatches.get(id);
          if (prev) {
            activeNativePatches.delete(id);
            slotManager.retireSlot(prev.slot, prev.instance, prev.sideResources);
          }
        }
        return { status, modId: id, tier: "bytecode" };
      } finally {
        bc.free();
      }
    },

    /**
     * Non-throwing probe matching `preparePatch` capability check.
     * @param {Uint8Array | ArrayBuffer | ArrayBufferView} patchBytes
     */
    async prepareNativePatch(patchBytes) {
      ensureAlive();
      if (!slotManager.dynamicNativeCode) {
        if (typeof exports.tsfg_web_prepare_native_patch === "function") {
          const rc = exports.tsfg_web_prepare_native_patch(engineHandle, 0, 0) | 0;
          return {
            ok: false,
            status: rc < 0 ? rc : TSFG_CAPABILITY_DENIED,
            code: TSFG_CAPABILITY_DENIED,
            reason: "CapabilityDenied",
          };
        }
        return {
          ok: false,
          status: TSFG_CAPABILITY_DENIED,
          code: TSFG_CAPABILITY_DENIED,
          reason: "CapabilityDenied",
        };
      }
      if (typeof exports.tsfg_web_prepare_native_patch === "function") {
        const buf = allocAndWriteBytes(exports, memoryView, patchBytes, 8);
        try {
          const rc = exports.tsfg_web_prepare_native_patch(engineHandle, buf.ptr, buf.len) | 0;
          if (rc < 0) {
            return {
              ok: false,
              status: rc,
              code: rc,
              reason: rc === TSFG_CAPABILITY_DENIED ? "CapabilityDenied" : "PrepareNativePatchFailed",
            };
          }
        } finally {
          buf.free();
        }
      }
      return { ok: true, status: 0, code: 0, reason: "ok" };
    },

    /**
     * Tier-2 `bytecode -> new native` hot-reload via `dylink.0` side-module instantiation
     * and `__indirect_function_table` slot allocation. Fails closed with `WebCapabilityError`
     * (`code: -100`, `reason: "CapabilityDenied"`) when `dynamicNativeCode` is false.
     *
     * Note on `shared` multi-worker tables: dynamic side-module slots exist in the Engine Main
     * Worker's `__indirect_function_table` and are NOT propagated to Job Workers (WebAssembly
     * tables are per-instance); parallel waves must only dispatch static runtime callbacks.
     *
     * @param {number} fnId
     * @param {Uint8Array | ArrayBuffer | ArrayBufferView} patchBytes
     * @param {string} [exportName]
     */
    async applyNativePatch(fnId, patchBytes, exportName) {
      ensureAlive();
      slotManager.assertDynamicNativeCode();

      const prep = await this.prepareNativePatch(patchBytes);
      if (!prep.ok) {
        throw new WebCapabilityError(
          prep.reason,
          `tsfg_web_prepare_native_patch rejected patch with code ${prep.status}`,
          prep.code,
        );
      }

      const mem = memoryView.memory;
      if (!mem) {
        throw new Error("Linear memory is not attached");
      }

      const side = await instantiateDylinkSideModule(patchBytes, {
        slotManager,
        memory: mem,
        mainExports: exports,
        hostImports: imports,
        gotFuncCache,
      });

      const resolvedName = exportName || Object.keys(side.exports).find(
        (k) => typeof side.exports[k] === "function" && !k.startsWith("__wasm_"),
      );
      if (!resolvedName || typeof side.exports[resolvedName] !== "function") {
        slotManager.releaseSideResources(side.sideResources);
        throw new Error(`dylink.0 side module does not export function "${exportName || "<any>"}"`);
      }

      const patchFn = side.exports[resolvedName];
      /** @type {number} */
      let slot;
      try {
        slot = slotManager.allocateSlot(patchFn, {
          instance: side.instance,
          exportName: resolvedName,
          sideResources: side.sideResources,
        });
      } catch (err) {
        slotManager.releaseSideResources(side.sideResources);
        throw err;
      }

      if (typeof exports.tsfg_web_commit_native_patch === "function") {
        const commitRc = exports.tsfg_web_commit_native_patch(
          engineHandle,
          fnId >>> 0,
          slot >>> 0,
        ) | 0;
        if (commitRc !== 0) {
          slotManager.releaseSideResources(side.sideResources);
          slotManager.releaseSlotImmediate(slot);
          throw new WebCapabilityError(
            commitRc === TSFG_CAPABILITY_DENIED ? "CapabilityDenied" : "CommitNativePatchFailed",
            `tsfg_web_commit_native_patch failed with code ${commitRc}`,
            commitRc,
          );
        }
      }

      const id = fnId >>> 0;
      const previous = activeNativePatches.get(id);
      if (previous) {
        slotManager.retireSlot(previous.slot, previous.instance, previous.sideResources);
      }
      activeNativePatches.set(id, {
        slot,
        instance: side.instance,
        exportName: resolvedName,
        sideResources: side.sideResources,
      });

      return {
        status: 0,
        fnId: id,
        tableSlot: slot,
        exportName: resolvedName,
        epoch: slotManager.currentEpoch,
        tier: "native",
      };
    },

    /**
     * Reclaims quiescent hot-reload epochs: overwrites retired table slots with trap stub,
     * frees retired side-module linear memory & side slots, drops old side-module references,
     * and returns slots to Slot Free-List.
     */
    async reclaimEpoch() {
      ensureAlive();
      const runtimeReclaimed = typeof exports.tsfg_web_reclaim_epoch === "function"
        ? (exports.tsfg_web_reclaim_epoch(engineHandle) >>> 0)
        : 0;
      const tableResult = slotManager.reclaimEpoch();
      return {
        runtimeReclaimed,
        ...tableResult,
      };
    },

    /**
     * Runs a deterministic SIMD128 ECS wave (parallel via Job Workers in `shared`,
     * deterministic ascending chunk order in `single`) and returns bit-exact hash digest.
     *
     * @param {number} entityCount
     * @param {number} [iterations]
     */
    async runEcsWave(entityCount, iterations = 1) {
      ensureAlive();
      return withTempBuffer(exports, memoryView, 32, 8, (outHashPtr) => {
        const status = exports.tsfg_web_ecs_run_wave(
          engineHandle,
          entityCount >>> 0,
          iterations >>> 0,
          outHashPtr,
        ) | 0;
        const dv = memoryView.dv();
        const u8 = memoryView.u8();
        const hashU64 = dv.getBigUint64(outHashPtr, true);
        const full32 = u8.slice(outHashPtr, outHashPtr + 32);
        let hasUpper24 = false;
        for (let i = 8; i < 32; i += 1) {
          if (full32[i] !== 0) {
            hasUpper24 = true;
            break;
          }
        }
        const hashBytes = hasUpper24 ? full32 : full32.slice(0, 8);
        const hashHex = hasUpper24
          ? bytesToHex(full32)
          : hashU64.toString(16).padStart(16, "0");
        return {
          status,
          hash: hashHex,
          hashHex,
          hashU64,
          hashBytes,
        };
      });
    },

    /**
     * Triggers generational GC collection (`LinearShadowStack` + VM roots).
     */
    async gcCollect() {
      ensureAlive();
      const reclaimed = typeof exports.tsfg_web_gc_collect === "function"
        ? (exports.tsfg_web_gc_collect(engineHandle) >>> 0)
        : 0;
      return { reclaimed };
    },

    /**
     * Reads `TsfgEngineStats` from the runtime engine.
     */
    async getStats() {
      ensureAlive();
      if (typeof exports.tsfg_engine_get_stats !== "function") {
        return null;
      }
      return withTempBuffer(exports, memoryView, WASM32_ENGINE_STATS_SIZE, 8, (statsPtr) => {
        const ok = Boolean(exports.tsfg_engine_get_stats(engineHandle, statsPtr));
        if (!ok) return null;
        return readEngineStats(memoryView, statsPtr);
      });
    },

    /**
     * Reads structured `TsfgTrapInfo` from the runtime engine (or last host trap record).
     */
    async getLastTrap() {
      ensureAlive();
      if (typeof exports.tsfg_engine_get_last_trap_info === "function") {
        const info = withTempBuffer(exports, memoryView, WASM32_TRAP_INFO_SIZE, 4, (trapPtr) => {
          const ok = Boolean(exports.tsfg_engine_get_last_trap_info(engineHandle, trapPtr));
          if (!ok) return null;
          return readTrapInfo32(memoryView, trapPtr);
        });
        if (info) return info;
      }
      return hostState.lastTrap;
    },

    /**
     * Returns captured host log entries.
     */
    async getLogs() {
      return hostState.logs.slice();
    },

    /**
     * Destroys the engine and releases worker, side-module, table, and TLS resources.
     */
    async destroy() {
      if (destroyed) return;
      destroyed = true;
      try {
        if (onDestroy) {
          await onDestroy();
        }
      } finally {
        for (const entry of activeNativePatches.values()) {
          slotManager.retireSlot(entry.slot, entry.instance, entry.sideResources);
        }
        activeNativePatches.clear();
        for (const slot of gotFuncCache.values()) {
          if (slot > 0) {
            slotManager.releaseSlotImmediate(slot);
          }
        }
        gotFuncCache.clear();
        slotManager.releaseAll();
        if (engineHandle && typeof exports.tsfg_engine_destroy === "function") {
          exports.tsfg_engine_destroy(engineHandle);
        }
        if (onAfterDestroy) {
          await onAfterDestroy();
        }
      }
    },
  };
}
