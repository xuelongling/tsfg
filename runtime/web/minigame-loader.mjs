// SPDX-License-Identifier: MIT
/** tsfg Minigame Loader (WeChat WXWebAssembly & Douyin TTWebAssembly). */
export const TSFG_WEB_ABI_VERSION = 1, TSFG_WEB_THREADING_SINGLE = 1, TSFG_CAPABILITY_DENIED = -100;

const TSUF = "fuel,depth,divide-zero,bounds,borrow-conflict,span-expired,span-readonly,span-escape,undefined-numeric,tdz,narrow,oom,invalid-handle,remainder-zero,shift-count,invalid-utf8".split(",");
const tname = (c) => !c ? "none" : c === 12 ? "r05-execution-abort-oom" : c >= 1 && c <= 16 ? `r01-t-${TSUF[c - 1]}` : "unknown-trap";
const u = (x) => x >>> 0;

export class WebCapabilityError extends Error {
  /** @param {string} reason @param {string} [msg] @param {number} [code] */
  constructor(reason, msg, code = TSFG_CAPABILITY_DENIED) {
    super(msg || reason);
    this.name = "WebCapabilityError";
    this.reason = reason;
    this.code = code;
  }
}

const deny = (r, m, c = -100) => { throw new WebCapabilityError(r, m, c); };

/** @param {unknown} wasmPath @returns {string} */
export function validateStaticWasmPath(wasmPath) {
  if (typeof wasmPath !== "string") deny("InvalidStaticWasmPath", "Static path required");
  const p = /** @type {string} */ (wasmPath).trim(), base = p.slice(p.lastIndexOf("/") + 1);
  if (!p || /[\0\\\r\n\t?#]|\.\.|%2e|%2f|%5c|^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(p) || !base || /^\.wasm(?:\.br)?$/i.test(base) || !/\.wasm(?:\.br)?$/i.test(base)) {
    deny("InvalidStaticWasmPath", `Invalid path: "${wasmPath}"`);
  }
  return p;
}

/** @param {Record<string, any>} [env] @param {"auto"|"wechat"|"douyin"} [pref] */
export function detectMinigamePlatform(env = globalThis, pref = "auto") {
  if (pref !== "auto" && pref !== "wechat" && pref !== "douyin") deny("InvalidMinigamePlatform", `Invalid platform: "${String(pref)}"`);
  const h = env || globalThis;
  if (pref !== "douyin" && typeof h.WXWebAssembly?.instantiate === "function") return { platform: "wechat", wasmApi: h.WXWebAssembly, runtimeApi: h.wx || null };
  if (pref !== "wechat" && typeof h.TTWebAssembly?.instantiate === "function") return { platform: "douyin", wasmApi: h.TTWebAssembly, runtimeApi: h.tt || null };
  deny("MinigameRuntimeUnavailable", "WXWebAssembly/TTWebAssembly unavailable");
}

function makeCodecs(env) {
  const TE = env && "TextEncoder" in env ? env.TextEncoder : (typeof TextEncoder !== "undefined" ? TextEncoder : null);
  const TD = env && "TextDecoder" in env ? env.TextDecoder : (typeof TextDecoder !== "undefined" ? TextDecoder : null);
  const te = typeof TE === "function" ? new TE() : null, td = typeof TD === "function" ? new TD("utf-8") : null;
  const enc = (str) => {
    if (te) return te.encode(str);
    const out = [];
    for (let i = 0; i < str.length; i++) {
      let cp = str.charCodeAt(i);
      if (cp >= 0xd800 && cp <= 0xdbff) {
        const lo = i + 1 < str.length ? str.charCodeAt(i + 1) : 0;
        if (lo >= 0xdc00 && lo <= 0xdfff) { cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00); i++; } else cp = 0xfffd;
      } else if (cp >= 0xdc00 && cp <= 0xdfff) cp = 0xfffd;
      if (cp < 0x80) out.push(cp);
      else if (cp < 0x800) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 63));
      else if (cp < 0x10000) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
      else out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    }
    return new Uint8Array(out);
  };
  const dec = (b) => {
    if (!b.byteLength) return "";
    if (td) return td.decode(b);
    let res = ""; const ch = [];
    for (let i = 0; i < b.length;) {
      const b0 = b[i++];
      if (b0 < 0x80) ch.push(b0);
      else if (b0 >= 0xc2 && b0 <= 0xdf && i < b.length && (b[i] & 0xc0) === 0x80) {
        ch.push(((b0 & 31) << 6) | (b[i++] & 63));
      } else if (b0 >= 0xe0 && b0 <= 0xef && i + 1 < b.length && (b[i] & 0xc0) === 0x80 && (b[i + 1] & 0xc0) === 0x80 && !(b0 === 0xe0 && b[i] < 0xa0) && !(b0 === 0xed && b[i] >= 0xa0)) {
        ch.push(((b0 & 15) << 12) | ((b[i++] & 63) << 6) | (b[i++] & 63));
      } else if (b0 >= 0xf0 && b0 <= 0xf4 && i + 2 < b.length && (b[i] & 0xc0) === 0x80 && (b[i + 1] & 0xc0) === 0x80 && (b[i + 2] & 0xc0) === 0x80 && !(b0 === 0xf0 && b[i] < 0x90) && !(b0 === 0xf4 && b[i] >= 0x90)) {
        const o = (((b0 & 7) << 18) | ((b[i++] & 63) << 12) | ((b[i++] & 63) << 6) | (b[i++] & 63)) - 0x10000;
        ch.push(0xd800 + (o >> 10), 0xdc00 + (o & 1023));
      } else ch.push(0xfffd);
      if (ch.length >= 4096) { res += String.fromCharCode.apply(null, ch); ch.length = 0; }
    }
    return ch.length ? res + String.fromCharCode.apply(null, ch) : res;
  };
  return { enc, dec };
}

const toU8 = (d) => d instanceof Uint8Array ? d : ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : new Uint8Array(d);
const sm64 = (st) => {
  const s = BigInt.asUintN(64, st + 0x9e3779b97f4a7c15n);
  let z = BigInt.asUintN(64, (s ^ (s >> 30n)) * 0xbf58476d1ce4e5b9n);
  z = BigInt.asUintN(64, (z ^ (z >> 27n)) * 0x94d049bb133111ebn);
  return { s, b: Number((z ^ (z >> 31n)) & 0xffn) };
};
const prng = (seed) => { let s = BigInt.asUintN(64, BigInt(seed)); return () => { const r = sm64(s); s = r.s; return r.b; }; };
const scaleNs = (delta, sN, sB) => { const d = delta > 0 ? delta : 0, w = Math.trunc(d); return BigInt(w) * sB + BigInt(Math.trunc((d - w) * sN)); };

/** @param {Record<string, any>} [o] */
export function createMinigameHostImports(o = {}) {
  const env = o.env || globalThis, rt = o.runtimeApi || env.wx || env.tt || null, logs = [];
  const maxLogs = o.maxLogEntries !== undefined ? Math.max(1, o.maxLogEntries | 0) : 1024;
  const { enc, dec } = makeCodecs(env);
  let mem = null, buf = null, mu8 = null, mdv = null, growCount = 0, lastTrap = null, trapSeq = 0, fb = null;
  const sync = () => { if (!mem) throw new Error("No memory"); if (mem.buffer !== buf) { buf = mem.buffer; mu8 = new Uint8Array(buf); mdv = new DataView(buf); } };
  const u8 = () => (sync(), mu8), dv = () => (sync(), mdv);

  let now = () => BigInt(Date.now()) * 1000000n;
  if (typeof o.monotonicNowNs === "function") now = () => BigInt(o.monotonicNowNs());
  else if (o.deterministicClock) {
    const c = typeof o.deterministicClock === "object" ? o.deterministicClock : {};
    let cur = BigInt(c.startNs ?? 0n), st = BigInt(c.stepNs ?? 1000n);
    now = () => (cur += st) - st;
  } else {
    const perf = typeof rt?.getPerformance === "function" ? rt.getPerformance() : null;
    if (perf && typeof perf.now === "function") {
      const isDy = o.platform === "douyin" || (!env.wx && Boolean(env.tt) && rt === env.tt);
      let isMs = isDy;
      if (!isDy) { try { if (String(rt.getDeviceInfo?.()?.platform || rt.getSystemInfoSync?.()?.platform || "").toLowerCase() === "devtools") isMs = true; } catch {} }
      const sN = isMs ? 1000000 : 1000, sB = isMs ? 1000000n : 1000n, t0 = perf.now();
      now = () => scaleNs(perf.now() - t0, sN, sB);
    } else if (typeof env.performance?.now === "function") { const p = env.performance; now = () => scaleNs(p.now(), 1000000, 1000000n); }
  }

  const rng = o.entropySeed !== undefined ? prng(o.entropySeed) : null;
  const str = (p, n) => u(n) ? dec(u8().subarray(u(p), u(p) + u(n))) : "";
  const imports = {
    tsfg_host: {
      monotonic_now_ns: () => now(),
      fill_entropy(ptr, len) {
        const p = u(ptr), n = u(len); if (!n) return 0;
        let m = u8(); if (p + n > m.byteLength) return -1;
        if (typeof o.fillEntropy === "function") {
          const tmp = new Uint8Array(n), rc = o.fillEntropy(tmp) | 0;
          if (rc) return rc;
          m = u8(); if (p + n > m.byteLength) return -1;
          m.set(tmp, p); return 0;
        }
        if (rng) { for (let i = 0; i < n; i++) m[p + i] = rng(); return 0; }
        if (typeof env.crypto?.getRandomValues === "function") {
          for (let k = 0; k < n; k += 65536) env.crypto.getRandomValues(m.subarray(p + k, p + Math.min(n, k + 65536)));
          return 0;
        }
        const tk = now();
        fb = fb === null ? BigInt.asUintN(64, tk ^ 0x243f6a8885a308d3n) : BigInt.asUintN(64, fb ^ (tk * 0x9e3779b97f4a7c15n));
        for (let i = 0; i < n; i++) { const r = sm64(fb); fb = r.s; m[p + i] = r.b; }
        return 0;
      },
      on_memory_grow(a, b) { growCount++; buf = null; if (mem) sync(); o.onMemoryGrow?.(u(a), u(b)); },
      log_write(l, p, n) { const e = { level: l | 0, message: str(p, n), timestampNs: now() }; if (logs.length >= maxLogs) logs.splice(0, logs.length - maxLogs + 1); logs.push(e); o.onLog?.(e.level, e.message, e.timestampNs); },
      on_trap(c, p, n) { trapSeq++; lastTrap = { trapCode: c | 0, trapName: tname(c | 0), message: str(p, n), timestampNs: now() }; o.onTrap?.(lastTrap); },
    },
  };
  return {
    imports, enc, dec, u8, dv, logs,
    attachMemory(m) { mem = m; buf = null; sync(); },
    clearLastTrap() { lastTrap = null; },
    get trapSeq() { return trapSeq; },
    get lastTrap() { return lastTrap; },
    get growCount() { return growCount; },
  };
}

/** @param {Record<string, any>} opts */
export async function loadTsfgMinigame(opts) {
  if (!opts || typeof opts !== "object") deny("InvalidStaticWasmPath", "Missing options");
  const wasmPath = validateStaticWasmPath(opts.wasmPath), env = opts.env || globalThis;
  const { platform, wasmApi, runtimeApi } = detectMinigamePlatform(env, opts.platform ?? "auto");
  const g = createMinigameHostImports({ ...opts, env, runtimeApi, platform });
  const raw = await wasmApi.instantiate(wasmPath, g.imports), ex = (raw?.instance || raw)?.exports;
  if (!ex?.memory?.buffer) throw new Error("No memory");
  g.attachMemory(ex.memory);

  const w = (k) => ex["tsfg_web_" + k], e = (k) => ex["tsfg_engine_" + k];
  const abiVersion = w("abi_version") ? u(w("abi_version")()) : 1;
  if (abiVersion !== 1) deny("AbiVersionMismatch", `ABI ${abiVersion}`);
  const threadingMode = w("threading_mode") ? u(w("threading_mode")()) : 1;
  if (threadingMode !== 1) deny("SingleThreadRequired", "Single required");
  if (w("init_host_capabilities")) { const rc = w("init_host_capabilities")(0) | 0; if (rc) deny("CapabilityInitFailed", `Latch ${rc}`, rc); }

  let eng = 0;
  if (e("create")) {
    eng = u(e("create")(u(opts.maxHeapBytes ?? 16777216), u(opts.arenaBytes ?? 65536), 1));
    if (!eng) throw new Error("tsfg_engine_create returned null (OOM)");
  }
  let dead = false;
  const chk = () => { if (dead) throw new Error("Destroyed"); };
  const alloc = (sz, al, fn, zero = true) => {
    const s = sz || 1, p = u(w("alloc")(s, al)); if (!p) throw new Error("OOM");
    try {
      if (zero && sz) { const m = g.u8(); if (p + sz > m.byteLength) throw new RangeError("Alloc OOB"); m.fill(0, p, p + sz); }
      return fn(p);
    } finally { w("free")(p, s, al); }
  };
  const withB = (d, al, fn) => {
    const s = toU8(d);
    return alloc(s.byteLength, al, (p) => {
      if (s.byteLength) { const m = g.u8(); if (p + s.byteLength > m.byteLength) throw new RangeError("Write OOB"); m.set(s, p); }
      return fn(p, s.byteLength);
    }, false);
  };
  const cstr = (p, mx) => { const a = u(p); if (!a) return ""; const m = g.u8(), lim = Math.min(m.byteLength, a + mx); let i = a; while (i < lim && m[i]) i++; return g.dec(m.subarray(a, i)); };
  const encCstr = (s) => { const b = g.enc(s), out = new Uint8Array(b.byteLength + 1); out.set(b, 0); return out; };
  const i32 = (fn) => alloc(4, 4, (op) => { g.clearLastTrap(); const seq = g.trapSeq, status = fn(op) | 0; return { status, value: g.dv().getInt32(op, true), trap: status && g.trapSeq !== seq ? g.lastTrap : null }; });
  const u32 = (o) => g.dv().getUint32(o, true), u64 = (o) => g.dv().getBigUint64(o, true), w0 = (k) => (chk(), w(k) ? u(w(k)(eng)) : 0);
  const prep = () => (chk(), w("prepare_native_patch") ? (w("prepare_native_patch")(eng, 0, 0) | 0) : -100);

  return Object.freeze({
    platform, mode: "single", activeMode: "single", wasmPath, abiVersion, threadingMode, dynamicNativeCode: false, exports: ex,
    evalI32: async (bc, f = 0, a = 0, b = 0) => (chk(), withB(bc, 8, (p, n) => i32((op) => e("eval_i32")(eng, p, n, u(f), a | 0, b | 0, op)))),
    loadModule: async (bc, f = 0) => (chk(), withB(bc, 8, (p, n) => { const m = u(e("load_module_ex")?.(eng, p, n, u(f)) ?? e("load_module")(eng, p, n)); if (!m) throw new Error("loadModule"); return m; })),
    unloadModule: async (m) => { chk(); e("unload_module")?.(eng, u(m)); },
    moduleEvalI32: async (m, f = 0, a = 0, b = 0) => (chk(), i32((op) => ex.tsfg_module_eval_i32(u(m), u(f), a | 0, b | 0, op))),
    moduleFindExport: async (m, s) => (chk(), withB(encCstr(s), 1, (np) => alloc(4, 4, (op) => ({ status: ex.tsfg_module_find_export(u(m), np, op) | 0, fnIdx: u32(op) })))),
    setCallBudget: async (f, d) => { chk(); e("set_call_budget")?.(eng, BigInt(f), u(d)); },
    patchBytecode: async (id, bc) => (chk(), withB(bc, 8, (p, n) => ({ status: w("patch_bytecode")(eng, u(id), p, n) | 0, modId: u(id), tier: "bytecode" }))),
    prepareNativePatch: async () => { const rc = prep(); return { ok: false, status: rc < 0 ? rc : -100, code: -100, reason: "CapabilityDenied" }; },
    applyNativePatch: async () => { prep(); deny("CapabilityDenied", "Native patching forbidden"); },
    reclaimEpoch: async () => ({ runtimeReclaimed: w0("reclaim_epoch") }),
    gcCollect: async () => ({ reclaimed: w0("gc_collect") }),
    runEcsWave: async (ents, it = 1) => (chk(), alloc(32, 8, (op) => {
      const status = w("ecs_run_wave")(eng, u(ents), u(it), op) | 0, hashU64 = u64(op), full = g.u8().slice(op, op + 32), up = full.subarray(8).some(Boolean);
      const h = up ? [...full].map((x) => x.toString(16).padStart(2, "0")).join("") : hashU64.toString(16).padStart(16, "0");
      return { status, hash: h, hashHex: h, hashU64, hashBytes: up ? full : full.slice(0, 8) };
    })),
    getStats: async () => (chk(), e("get_stats") ? alloc(48, 8, (p) => e("get_stats")(eng, p) ? { gcAllocCount: u64(p), gcHeapBytes: u64(p + 8), gcCollectionCount: u64(p + 16), scratchPeakBytes: u64(p + 24), loadedModuleCount: u32(p + 32), totalFuelConsumed: u64(p + 40) } : null) : null),
    getLastTrap: async () => (chk(), e("get_last_trap_info") ? alloc(484, 4, (p) => {
      if (!e("get_last_trap_info")(eng, p)) return null;
      const c = g.dv().getInt32(p, true), fc = Math.min(u32(p + 284), 8), frames = [];
      for (let i = 0; i < fc; i++) { const fp = p + 292 + i * 24; frames.push({ functionName: cstr(u32(fp), 256), file: cstr(u32(fp + 4), 512), line: u32(fp + 8), column: u32(fp + 12), pc: u32(fp + 16) }); }
      return { trapCode: c, pc: u32(p + 4), line: u32(p + 8), column: u32(p + 12), trapName: cstr(u32(p + 16), 128) || tname(c), functionName: cstr(u32(p + 20), 256), message: cstr(p + 24, 256), file: cstr(u32(p + 280), 512), frameCount: fc, frames };
    }) || g.lastTrap : g.lastTrap),
    getLogs: async () => g.logs.slice(),
    destroy: async () => { if (!dead) { dead = true; if (eng) e("destroy")?.(eng); } },
  });
}
export const createMinigameRuntime = loadTsfgMinigame;
