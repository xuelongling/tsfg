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
  const p = /** @type {string} */ (wasmPath).trim();
  if (!p || /[\0\\]|\.\.|^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(p) || !/\.wasm(?:\.br)?$/i.test(p)) deny("InvalidStaticWasmPath", `Invalid path: "${wasmPath}"`);
  return p;
}

/** @param {Record<string, any>} [env] @param {"auto"|"wechat"|"douyin"} [pref] */
export function detectMinigamePlatform(env = globalThis, pref = "auto") {
  const h = env || globalThis;
  if (pref !== "douyin" && typeof h.WXWebAssembly?.instantiate === "function") return { platform: "wechat", wasmApi: h.WXWebAssembly, runtimeApi: h.wx || null };
  if (pref !== "wechat" && typeof h.TTWebAssembly?.instantiate === "function") return { platform: "douyin", wasmApi: h.TTWebAssembly, runtimeApi: h.tt || null };
  deny("MinigameRuntimeUnavailable", "WXWebAssembly/TTWebAssembly unavailable");
}

const enc = (s) => typeof TextEncoder !== "undefined" ? new TextEncoder().encode(s) : Uint8Array.from(s, (c) => c.charCodeAt(0) & 255);
const dec = (b) => !b.byteLength ? "" : typeof TextDecoder !== "undefined" ? new TextDecoder("utf-8").decode(b) : String.fromCharCode(...b);
const prng = (seed) => {
  let s = BigInt.asUintN(64, BigInt(seed));
  return () => {
    s = BigInt.asUintN(64, s + 0x9e3779b97f4a7c15n);
    const z = BigInt.asUintN(64, (s ^ (s >> 30n)) * 0xbf58476d1ce4e5b9n);
    return Number((BigInt.asUintN(64, (z ^ (z >> 27n)) * 0x94d049bb133111ebn) ^ (z >> 31n)) & 0xffn);
  };
};

/** @param {Record<string, any>} [o] */
export function createMinigameHostImports(o = {}) {
  const env = o.env || globalThis, rt = o.runtimeApi || env.wx || env.tt || null, logs = [];
  let mem = null, buf = null, mu8 = null, mdv = null, growCount = 0, lastTrap = null;
  const sync = () => { if (!mem) throw new Error("No memory"); if (mem.buffer !== buf) { buf = mem.buffer; mu8 = new Uint8Array(buf); mdv = new DataView(buf); } };
  const u8 = () => (sync(), mu8), dv = () => (sync(), mdv);
  let now = () => BigInt(Date.now()) * 1000000n;
  if (typeof o.monotonicNowNs === "function") now = () => BigInt(o.monotonicNowNs());
  else if (o.deterministicClock) {
    const c = typeof o.deterministicClock === "object" ? o.deterministicClock : {};
    let cur = BigInt(c.startNs ?? 0n), st = BigInt(c.stepNs ?? 1000n);
    now = () => (cur += st) - st;
  } else if (rt?.getPerformance?.()?.now) { const p = rt.getPerformance(); now = () => BigInt(Math.trunc(p.now() * 1000)); }
  else if (env.performance?.now) now = () => BigInt(Math.trunc(env.performance.now() * 1e6));
  const rng = o.entropySeed !== undefined ? prng(o.entropySeed) : null;
  const str = (p, n) => u(n) ? dec(u8().subarray(u(p), u(p) + u(n))) : "";
  const imports = {
    tsfg_host: {
      monotonic_now_ns: () => now(),
      fill_entropy(ptr, len) {
        const p = u(ptr), n = u(len); if (!n) return 0;
        const m = u8(); if (p + n > m.byteLength) return -1;
        if (rng || !env.crypto?.getRandomValues) { const g = rng || prng(now()); for (let i = 0; i < n; i++) m[p + i] = g(); return 0; }
        for (let k = 0; k < n; k += 65536) env.crypto.getRandomValues(m.subarray(p + k, p + Math.min(n, k + 65536)));
        return 0;
      },
      on_memory_grow(a, b) { growCount++; buf = null; if (mem) sync(); o.onMemoryGrow?.(u(a), u(b)); },
      log_write(l, p, n) { const e = { level: l | 0, message: str(p, n), timestampNs: now() }; logs.push(e); o.onLog?.(e.level, e.message, e.timestampNs); },
      on_trap(c, p, n) { lastTrap = { trapCode: c | 0, trapName: tname(c | 0), message: str(p, n), timestampNs: now() }; o.onTrap?.(lastTrap); },
    },
  };
  return { imports, u8, dv, logs, attachMemory(m) { mem = m; buf = null; sync(); }, get lastTrap() { return lastTrap; }, get growCount() { return growCount; } };
}

/** @param {Record<string, any>} opts */
export async function loadTsfgMinigame(opts) {
  if (!opts || typeof opts !== "object") deny("InvalidStaticWasmPath", "Missing options");
  const wasmPath = validateStaticWasmPath(opts.wasmPath), env = opts.env || globalThis;
  const { platform, wasmApi, runtimeApi } = detectMinigamePlatform(env, opts.platform ?? "auto");
  const g = createMinigameHostImports({ ...opts, env, runtimeApi });
  const raw = await wasmApi.instantiate(wasmPath, g.imports), ex = (raw?.instance || raw)?.exports;
  if (!ex?.memory?.buffer) throw new Error("No memory");
  g.attachMemory(ex.memory);

  const w = (k) => ex["tsfg_web_" + k], e = (k) => ex["tsfg_engine_" + k];
  const abiVersion = w("abi_version") ? u(w("abi_version")()) : 1;
  if (abiVersion !== 1) deny("AbiVersionMismatch", `ABI ${abiVersion}`);
  const threadingMode = w("threading_mode") ? u(w("threading_mode")()) : 1;
  if (threadingMode !== 1) deny("SingleThreadRequired", "Single required");
  if (w("init_host_capabilities")) { const rc = w("init_host_capabilities")(0) | 0; if (rc) deny("CapabilityInitFailed", `Latch ${rc}`, rc); }

  const eng = e("create") ? u(e("create")(u(opts.maxHeapBytes ?? 16777216), u(opts.arenaBytes ?? 65536), 1)) : 0;
  let dead = false;
  const chk = () => { if (dead) throw new Error("Destroyed"); };
  const alloc = (sz, al, fn) => {
    const s = sz || 1, p = u(w("alloc")(s, al)); if (!p) throw new Error("OOM");
    if (sz) g.u8().fill(0, p, p + sz);
    try { return fn(p); } finally { w("free")(p, s, al); }
  };
  const withB = (d, al, fn) => { const s = d instanceof Uint8Array ? d : new Uint8Array(d); return alloc(s.byteLength, al, (p) => (s.byteLength && g.u8().set(s, p), fn(p, s.byteLength))); };
  const cstr = (p, mx) => { const a = u(p); if (!a) return ""; const m = g.u8(), lim = Math.min(m.byteLength, a + mx); let i = a; while (i < lim && m[i]) i++; return dec(m.subarray(a, i)); };
  const i32 = (fn) => alloc(4, 4, (op) => { const status = fn(op) | 0; return { status, value: g.dv().getInt32(op, true), trap: status ? g.lastTrap : null }; });
  const u32 = (o) => g.dv().getUint32(o, true), u64 = (o) => g.dv().getBigUint64(o, true), w0 = (k) => (chk(), w(k) ? u(w(k)(eng)) : 0);
  const prep = () => (chk(), w("prepare_native_patch") ? (w("prepare_native_patch")(eng, 0, 0) | 0) : -100);

  return Object.freeze({
    platform, mode: "single", activeMode: "single", wasmPath, abiVersion, threadingMode, dynamicNativeCode: false, exports: ex,
    evalI32: async (bc, f = 0, a = 0, b = 0) => (chk(), withB(bc, 8, (p, n) => i32((op) => e("eval_i32")(eng, p, n, u(f), a | 0, b | 0, op)))),
    loadModule: async (bc, f = 0) => (chk(), withB(bc, 8, (p, n) => { const m = u(e("load_module_ex")?.(eng, p, n, u(f)) ?? e("load_module")(eng, p, n)); if (!m) throw new Error("loadModule"); return m; })),
    unloadModule: async (m) => { chk(); e("unload_module")?.(eng, u(m)); },
    moduleEvalI32: async (m, f = 0, a = 0, b = 0) => (chk(), i32((op) => ex.tsfg_module_eval_i32(u(m), u(f), a | 0, b | 0, op))),
    moduleFindExport: async (m, s) => (chk(), withB(Uint8Array.from([...enc(s), 0]), 1, (np) => alloc(4, 4, (op) => ({ status: ex.tsfg_module_find_export(u(m), np, op) | 0, fnIdx: u32(op) })))),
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
      const c = g.dv().getInt32(p, true);
      return { trapCode: c, pc: u32(p + 4), line: u32(p + 8), column: u32(p + 12), trapName: cstr(u32(p + 16), 128) || tname(c), functionName: cstr(u32(p + 20), 256), message: cstr(p + 24, 256), file: cstr(u32(p + 280), 512), frameCount: Math.min(u32(p + 284), 8) };
    }) || g.lastTrap : g.lastTrap),
    getLogs: async () => g.logs.slice(),
    destroy: async () => { if (!dead) { dead = true; if (eng) e("destroy")?.(eng); } },
  });
}
export const createMinigameRuntime = loadTsfgMinigame;
