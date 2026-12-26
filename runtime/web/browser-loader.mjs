// SPDX-License-Identifier: MIT
/**
 * tsfg Standard Browser Web Host Loader (`auto` / `shared` / `single`).
 *
 * - Automatically detects `crossOriginIsolated && SharedArrayBuffer && Atomics` in `auto` mode
 *   and seamlessly falls back to `single` when cross-origin isolation is unavailable.
 * - Fails closed with `WebCapabilityError("SharedMemoryUnavailable")` in explicit `shared` mode.
 * - Supports Dedicated Engine Main Worker execution (isolating `Atomics.wait` off UI main thread)
 *   as well as direct in-thread / Worker / custom `instantiateWasm` execution.
 * - Never imports `engine-worker.mjs`, so importing `browser-loader.mjs` inside a user Worker or
 *   Node `worker_threads.Worker` has zero side effects.
 * - Latches `tsfg_web_init_host_capabilities(dynamicNativeCode ? 1 : 0)` exactly once at startup.
 *
 * Zero external dependencies. Standard ES Module (Browser + Node 24).
 */

import {
  MINIMAL_VALID_WASM,
  TSFG_CAPABILITY_DENIED,
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  TSFG_WEB_THREADING_SINGLE,
  WebCapabilityError,
  WebRuntimeTrapError,
  WebTableSlotManager,
  createDirectRuntimeHandle,
  createHostImports,
  inspectWasmMemoryImport,
} from "./host-imports.mjs";
import {
  createJobWorkerPool,
  freeMainThreadTls,
  initMainThreadTls,
  spawnIsomorphicWorker,
} from "./worker-pool.mjs";

export {
  TSFG_CAPABILITY_DENIED,
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  TSFG_WEB_THREADING_SINGLE,
  WebCapabilityError,
  WebRuntimeTrapError,
  WebTableSlotManager,
};

const DEFAULT_SHARED_MIN_PAGES = 32;
const DEFAULT_SHARED_MAX_PAGES = 1024;
const DEFAULT_DESTROY_TIMEOUT_MS = 1500;

/**
 * Resolves the `WebAssembly` namespace from `env`, respecting explicit scrubbing
 * (`"WebAssembly" in env` with `undefined`) instead of escaping to `globalThis`.
 * @param {Record<string, any>} env
 */
function resolveWasmApi(env) {
  if (!env || typeof env !== "object") return null;
  if ("WebAssembly" in env) return env.WebAssembly || null;
  return typeof WebAssembly !== "undefined" ? WebAssembly : null;
}

/**
 * Resolves a string or URL Wasm source against `env.location?.href` when relative.
 * @param {string | URL} source
 * @param {Record<string, any>} env
 * @returns {string}
 */
function resolveUrlAgainstEnv(source, env) {
  if (source instanceof URL) return source.href;
  const baseHref = typeof env?.location?.href === "string" && env.location.href
    ? env.location.href
    : null;
  if (baseHref) {
    try {
      return new URL(source, baseHref).href;
    } catch {
      return source;
    }
  }
  return source;
}

/**
 * Checks whether the host environment supports `SharedArrayBuffer` + `Atomics` under
 * Cross-Origin Isolation (`COOP`/`COEP`).
 *
 * @param {Record<string, any>} [env]
 * @returns {boolean}
 */
export function canUseSharedMemory(env = globalThis) {
  if (!env || typeof env !== "object") return false;
  return (
    env.crossOriginIsolated === true &&
    typeof env.SharedArrayBuffer !== "undefined" &&
    typeof env.Atomics !== "undefined"
  );
}

/**
 * Probes whether dynamic Wasm module compilation is permitted (respects CSP `wasm-unsafe-eval`,
 * scrubbed `env.WebAssembly`, and test fixture overrides).
 *
 * @param {Record<string, any>} [env]
 * @returns {boolean}
 */
export function canCompileDynamicWasm(env = globalThis) {
  if (!env || typeof env !== "object") return false;
  if (env.cspBlocksDynamicWasm === true) return false;
  const wasmApi = resolveWasmApi(env);
  if (!wasmApi || typeof wasmApi.Module !== "function") return false;
  try {
    // eslint-disable-next-line no-new
    new wasmApi.Module(MINIMAL_VALID_WASM);
    return true;
  } catch {
    return false;
  }
}

/**
 * Resolves `--web-threading` selection (`auto` / `shared` / `single`) against `env`.
 *
 * @param {"auto" | "shared" | "single"} [mode]
 * @param {Record<string, any>} [env]
 * @returns {{ requestedMode: "auto" | "shared" | "single", activeMode: "shared" | "single", fallbackUsed: boolean, sharedMemoryAvailable: boolean }}
 */
export function resolveWebThreadingMode(mode = "auto", env = globalThis) {
  if (mode !== "auto" && mode !== "shared" && mode !== "single") {
    throw new WebCapabilityError(
      "InvalidThreadingMode",
      `Unsupported browser threading mode "${String(mode)}" (expected "auto", "shared", or "single")`,
    );
  }
  const sharedMemoryAvailable = canUseSharedMemory(env);
  if (mode === "single") {
    return {
      requestedMode: "single",
      activeMode: "single",
      fallbackUsed: false,
      sharedMemoryAvailable,
    };
  }
  if (mode === "shared") {
    if (!sharedMemoryAvailable) {
      throw new WebCapabilityError(
        "SharedMemoryUnavailable",
        "Shared threading mode requires crossOriginIsolated === true, SharedArrayBuffer, and Atomics",
      );
    }
    return {
      requestedMode: "shared",
      activeMode: "shared",
      fallbackUsed: false,
      sharedMemoryAvailable: true,
    };
  }
  // mode === "auto"
  if (sharedMemoryAvailable) {
    return {
      requestedMode: "auto",
      activeMode: "shared",
      fallbackUsed: false,
      sharedMemoryAvailable: true,
    };
  }
  return {
    requestedMode: "auto",
    activeMode: "single",
    fallbackUsed: true,
    sharedMemoryAvailable: false,
  };
}

/**
 * Normalizes a bytes-like Wasm source into `Uint8Array`, or returns `null` if it is a URL/Module/Response.
 * @param {any} source
 * @returns {Uint8Array | null}
 */
function toBytesSync(source) {
  if (source instanceof Uint8Array) return source;
  if (source instanceof ArrayBuffer) return new Uint8Array(source);
  if (ArrayBuffer.isView(source)) {
    return new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
  }
  return null;
}

/**
 * Checks whether `value` looks like a `Response` or `Promise<Response>`.
 * @param {any} value
 * @returns {boolean}
 */
function isResponseLike(value) {
  if (!value || typeof value !== "object") return false;
  if (typeof Response !== "undefined" && value instanceof Response) return true;
  return typeof value.arrayBuffer === "function" && typeof value.ok === "boolean";
}

/**
 * Resolves a fetchable URL or `Response` / `Promise<Response>` into raw Wasm bytes,
 * checking `resp.ok === false` before reading the body.
 * @param {any} source
 * @param {Record<string, any>} env
 * @returns {Promise<Uint8Array>}
 */
async function resolveResponseOrUrlToBytes(source, env) {
  const fetchFn = typeof env.fetch === "function"
    ? env.fetch.bind(env)
    : (typeof fetch === "function" ? fetch : null);

  let resp;
  let label = "";
  if (typeof source === "string" || source instanceof URL) {
    if (!fetchFn) {
      throw new Error(`Cannot fetch Wasm URL "${String(source)}" because fetch() is unavailable`);
    }
    const resolvedUrl = resolveUrlAgainstEnv(source, env);
    label = resolvedUrl;
    resp = await fetchFn(resolvedUrl);
  } else {
    resp = await source;
    label = resp?.url || "<Response>";
  }
  if (resp && resp.ok === false) {
    throw new Error(`Failed to fetch Wasm module (HTTP ${resp.status ?? "error"}): ${label}`);
  }
  return new Uint8Array(await resp.arrayBuffer());
}

/**
 * Constructs a shared `WebAssembly.Memory` matching either inspected binary import limits
 * or the normative default `--initial-memory=2097152 --max-memory=67108864` (32..1024 pages).
 * Clamps caller `memoryMaximumPages` via `Math.min(inspected.maximum, options.memoryMaximumPages)`.
 *
 * @param {Uint8Array | null} rawBytes
 * @param {Record<string, any>} options
 * @param {any} wasmApi
 * @returns {WebAssembly.Memory}
 */
function createSharedMemory(rawBytes, options, wasmApi) {
  if (options.memory instanceof wasmApi.Memory) {
    return options.memory;
  }
  const inspected = rawBytes ? inspectWasmMemoryImport(rawBytes) : null;
  const minPages = inspected ? inspected.initial : DEFAULT_SHARED_MIN_PAGES;
  let maxPages;
  if (inspected?.maximum !== undefined) {
    maxPages = options.memoryMaximumPages !== undefined
      ? Math.min(inspected.maximum, options.memoryMaximumPages >>> 0)
      : inspected.maximum;
  } else if (options.memoryMaximumPages !== undefined) {
    maxPages = Math.max(minPages, options.memoryMaximumPages >>> 0);
  } else {
    maxPages = Math.max(minPages, DEFAULT_SHARED_MAX_PAGES);
  }
  if (maxPages < minPages) {
    maxPages = minPages;
  }
  const initialPages = Math.max(
    minPages,
    Math.min(options.memoryInitialPages ?? minPages, maxPages),
  );
  return new wasmApi.Memory({
    initial: initialPages,
    maximum: maxPages,
    shared: true,
  });
}

/**
 * Instantiates a Wasm source using custom hook, streaming (`Content-Type: application/wasm` only),
 * raw bytes, or precompiled Module. Uses `wasmApi` consistently and never re-consumes a Response.
 *
 * @param {any} source
 * @param {Record<string, any>} imports
 * @param {object} options
 * @param {"shared" | "single"} options.activeMode
 * @param {WebAssembly.Memory | null} [options.memory]
 * @param {Function} [options.instantiateWasm]
 * @param {Record<string, any>} [options.env]
 * @returns {Promise<{ instance: WebAssembly.Instance, module: WebAssembly.Module | null }>}
 */
async function instantiateBrowserSource(source, imports, options) {
  const { activeMode, memory = null, instantiateWasm, env = globalThis } = options;

  if (typeof instantiateWasm === "function") {
    const res = await instantiateWasm(source, imports, { activeMode, memory });
    if (res && res.instance) {
      return { instance: res.instance, module: res.module || null };
    }
    return { instance: res, module: null };
  }

  const wasmApi = resolveWasmApi(env);
  if (!wasmApi || typeof wasmApi.instantiate !== "function") {
    throw new Error("WebAssembly API is unavailable in host environment");
  }

  if (typeof wasmApi.Module === "function" && source instanceof wasmApi.Module) {
    const instance = await wasmApi.instantiate(source, imports);
    return { instance, module: source };
  }

  const rawBytes = toBytesSync(source);
  if (rawBytes) {
    const res = await wasmApi.instantiate(rawBytes, imports);
    return { instance: res.instance, module: res.module };
  }

  const fetchFn = typeof env.fetch === "function"
    ? env.fetch.bind(env)
    : (typeof fetch === "function" ? fetch : null);

  /** @type {Promise<Response> | Response} */
  let responseOrPromise;
  let sourceLabel = "";
  if (typeof source === "string" || source instanceof URL) {
    if (!fetchFn) {
      throw new Error(`Cannot fetch Wasm URL "${String(source)}" because fetch() is unavailable`);
    }
    const resolvedUrl = resolveUrlAgainstEnv(source, env);
    sourceLabel = resolvedUrl;
    responseOrPromise = fetchFn(resolvedUrl);
  } else if (isResponseLike(source) || typeof source?.then === "function") {
    responseOrPromise = source;
    sourceLabel = "<Response>";
  } else {
    throw new TypeError("Unsupported Wasm source: expected URL, string, Response, Uint8Array, ArrayBuffer, or WebAssembly.Module");
  }

  const resp = await responseOrPromise;
  if (resp && resp.ok === false) {
    throw new Error(`Failed to fetch Wasm module (HTTP ${resp.status ?? "error"}): ${resp.url || sourceLabel}`);
  }

  const contentType = typeof resp?.headers?.get === "function"
    ? String(resp.headers.get("content-type") || "").trim().toLowerCase()
    : "";

  if (
    typeof wasmApi.instantiateStreaming === "function" &&
    contentType.startsWith("application/wasm")
  ) {
    const streamed = await wasmApi.instantiateStreaming(Promise.resolve(resp), imports);
    return { instance: streamed.instance, module: streamed.module };
  }

  const bytes = new Uint8Array(await resp.arrayBuffer());
  const instantiated = await wasmApi.instantiate(bytes, imports);
  return { instance: instantiated.instance, module: instantiated.module };
}

/**
 * Rehydrates an RPC error payload into `WebCapabilityError`, `WebRuntimeTrapError`, or `Error`,
 * preserving `trap`, `code`, and `stack`.
 * @param {any} errObj
 * @returns {Error}
 */
function deserializeRpcError(errObj) {
  if (errObj && errObj.name === "WebCapabilityError") {
    const err = new WebCapabilityError(
      errObj.reason || "CapabilityDenied",
      errObj.message || errObj.reason || "CapabilityDenied",
      errObj.code ?? TSFG_CAPABILITY_DENIED,
    );
    if (errObj.stack) err.stack = errObj.stack;
    return err;
  }
  if (errObj && errObj.name === "WebRuntimeTrapError" && errObj.trap) {
    const err = new WebRuntimeTrapError(errObj.trap);
    if (errObj.stack) err.stack = errObj.stack;
    return err;
  }
  const err = new Error(errObj?.message || "engine-worker RPC failed");
  if (errObj?.name) err.name = errObj.name;
  if (errObj?.code !== undefined) /** @type {any} */ (err).code = errObj.code;
  if (errObj?.trap !== undefined) /** @type {any} */ (err).trap = errObj.trap;
  if (errObj?.stack) err.stack = errObj.stack;
  return err;
}

/**
 * Spawns `engine-worker.mjs` and exposes the identical high-level async runtime handle
 * over structured-clone RPC so browser UI main threads never call `Atomics.wait`.
 *
 * Resolves `Response`/Promise sources and relative URLs against `env.location?.href`
 * BEFORE spawning the worker, tracks worker crash/exit state to reject pending & future RPCs,
 * forwards `onMemoryGrow`, and bounds `destroy()` shutdown with a timeout before `terminate()`.
 *
 * @param {object} config
 */
async function createDedicatedEngineWorkerHandle(config) {
  const {
    source,
    env = globalThis,
    requestedMode,
    dynamicNativeCode,
    memory,
    memoryInitialPages,
    memoryMaximumPages,
    workerCount,
    workerStackBytes,
    dispatchTimeoutMs,
    destroyTimeoutMs = DEFAULT_DESTROY_TIMEOUT_MS,
    maxHeapBytes,
    arenaBytes,
    entropySeed,
    deterministicClock,
    onLog,
    onTrap,
    onMemoryGrow,
    engineWorkerUrl = new URL("./engine-worker.mjs", import.meta.url),
    jobWorkerUrl = new URL("./job-worker.mjs", import.meta.url),
  } = config;

  const wasmApi = resolveWasmApi(env);

  // Prepare and validate transferable/cloneable Wasm payload BEFORE spawning engine-worker.
  /** @type {Record<string, any>} */
  const initPayload = {
    requestedMode,
    dynamicNativeCode,
    memory,
    memoryInitialPages,
    memoryMaximumPages,
    workerCount,
    workerStackBytes,
    dispatchTimeoutMs,
    maxHeapBytes,
    arenaBytes,
    entropySeed,
    deterministicClock,
    jobWorkerUrl: jobWorkerUrl instanceof URL ? jobWorkerUrl.href : String(jobWorkerUrl),
  };

  if (wasmApi && typeof wasmApi.Module === "function" && source instanceof wasmApi.Module) {
    initPayload.wasmModule = source;
  } else {
    const raw = toBytesSync(source);
    if (raw) {
      initPayload.wasmBytes = raw;
    } else if (isResponseLike(source) || typeof source?.then === "function") {
      initPayload.wasmBytes = await resolveResponseOrUrlToBytes(source, env);
    } else if (typeof source === "string" || source instanceof URL) {
      const resolvedUrl = resolveUrlAgainstEnv(source, env);
      const hasCustomEnvFetch =
        typeof env.fetch === "function" &&
        (typeof fetch === "undefined" || env.fetch !== fetch);
      if (hasCustomEnvFetch) {
        initPayload.wasmBytes = await resolveResponseOrUrlToBytes(resolvedUrl, env);
      } else {
        initPayload.wasmUrl = resolvedUrl;
      }
    } else {
      throw new TypeError("Unsupported shared Wasm source for Dedicated Engine Main Worker");
    }
  }

  const worker = await spawnIsomorphicWorker(engineWorkerUrl, {
    tsfgWorkerRole: "engine",
  });

  let nextRpcId = 1;
  /** @type {Map<number, { resolve: (v: any) => void, reject: (e: any) => void }>} */
  const pending = new Map();
  let destroyed = false;
  /** @type {Error | null} */
  let workerError = null;

  /**
   * @param {Error} err
   */
  function failAllPending(err) {
    if (!workerError) {
      workerError = err;
    }
    for (const waiter of pending.values()) {
      waiter.reject(err);
    }
    pending.clear();
  }

  worker.onMessage((msg) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "event") {
      if (msg.event === "log" && typeof onLog === "function") {
        onLog(msg.data.level, msg.data.message, msg.data.timestampNs);
      } else if (msg.event === "trap" && typeof onTrap === "function") {
        onTrap(msg.data);
      } else if (msg.event === "memoryGrow" && typeof onMemoryGrow === "function") {
        onMemoryGrow(msg.data.oldPages, msg.data.newPages);
      }
      return;
    }
    if (typeof msg.id === "number") {
      const waiter = pending.get(msg.id);
      if (!waiter) return;
      pending.delete(msg.id);
      if (msg.ok) {
        waiter.resolve(msg.result);
      } else {
        waiter.reject(deserializeRpcError(msg.error));
      }
    }
  });

  worker.onError((err) => {
    failAllPending(err);
  });

  worker.onExit((code) => {
    if (!destroyed) {
      failAllPending(new Error(`engine-worker exited unexpectedly with code ${code}`));
    } else if (pending.size > 0) {
      failAllPending(new Error(`engine-worker exited during shutdown with code ${code}`));
    }
  });

  /**
   * @param {string} cmd
   * @param {Record<string, any>} [payload]
   */
  function callRpc(cmd, payload = {}) {
    if (workerError) {
      return Promise.reject(workerError);
    }
    if (destroyed && cmd !== "destroy") {
      return Promise.reject(new Error("tsfg browser worker runtime handle has already been destroyed"));
    }
    const id = nextRpcId++;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      try {
        worker.postMessage({ id, cmd, payload });
      } catch (err) {
        pending.delete(id);
        reject(err);
      }
    });
  }

  let initInfo;
  try {
    initInfo = await callRpc("init", initPayload);
  } catch (err) {
    destroyed = true;
    await worker.terminate();
    throw err;
  }

  const shutdownTimeoutMs =
    typeof destroyTimeoutMs === "number" && Number.isFinite(destroyTimeoutMs) && destroyTimeoutMs > 0
      ? destroyTimeoutMs
      : DEFAULT_DESTROY_TIMEOUT_MS;

  return {
    mode: /** @type {"shared"} */ ("shared"),
    activeMode: /** @type {"shared"} */ ("shared"),
    requestedMode,
    fallbackUsed: false,
    dedicatedEngineWorker: true,
    abiVersion: initInfo.abiVersion,
    threadingMode: initInfo.threadingMode,
    dynamicNativeCode: Boolean(initInfo.dynamicNativeCode),
    workerCount: initInfo.workerCount,

    async evalI32(bytecode, fnIdx = 0, arg0 = 0, arg1 = 0) {
      return callRpc("evalI32", { bytecode, fnIdx, arg0, arg1 });
    },
    async loadModule(bytecode, flags = 0) {
      const res = await callRpc("loadModule", { bytecode, flags });
      return res.modHandle;
    },
    async unloadModule(modHandle) {
      await callRpc("unloadModule", { modHandle });
    },
    async moduleEvalI32(modHandle, fnIdx = 0, arg0 = 0, arg1 = 0) {
      return callRpc("moduleEvalI32", { modHandle, fnIdx, arg0, arg1 });
    },
    async moduleFindExport(modHandle, exportName) {
      return callRpc("moduleFindExport", { modHandle, exportName });
    },
    async setCallBudget(fuel, maxDepth) {
      await callRpc("setCallBudget", { fuel: BigInt(fuel), maxDepth });
    },
    async patchBytecode(modId, tbcBytes) {
      return callRpc("patchBytecode", { modId, bytecode: tbcBytes });
    },
    async prepareNativePatch(patchBytes) {
      return callRpc("prepareNativePatch", { patchBytes });
    },
    async applyNativePatch(fnId, patchBytes, exportName) {
      return callRpc("applyNativePatch", { fnId, patchBytes, exportName });
    },
    async reclaimEpoch() {
      return callRpc("reclaimEpoch", {});
    },
    async runEcsWave(entityCount, iterations = 1) {
      return callRpc("runEcsWave", { entityCount, iterations });
    },
    async gcCollect() {
      return callRpc("gcCollect", {});
    },
    async getStats() {
      return callRpc("getStats", {});
    },
    async getLastTrap() {
      return callRpc("getLastTrap", {});
    },
    async getLogs() {
      return callRpc("getLogs", {});
    },
    async destroy() {
      if (destroyed) return;
      destroyed = true;
      try {
        if (!workerError) {
          let timer = null;
          try {
            await Promise.race([
              callRpc("destroy", {}),
              new Promise((_, reject) => {
                timer = setTimeout(
                  () => reject(new Error(`engine-worker destroy timed out after ${shutdownTimeoutMs}ms`)),
                  shutdownTimeoutMs,
                );
                if (timer && typeof timer.unref === "function") {
                  timer.unref();
                }
              }),
            ]);
          } catch {
            // Worker crashed, exited, or hung during graceful shutdown; fall through to terminate().
          } finally {
            if (timer !== null) {
              clearTimeout(timer);
            }
          }
        }
      } finally {
        for (const waiter of pending.values()) {
          waiter.reject(new Error("tsfg browser worker runtime handle has been destroyed"));
        }
        pending.clear();
        await worker.terminate();
      }
    },
  };
}

/**
 * Loads and initializes the tsfg Web runtime for standard browsers (and Node 24 browser fixtures).
 *
 * @param {object} options
 * @param {"auto" | "shared" | "single"} [options.mode]
 * @param {any} [options.sharedWasm]
 * @param {any} [options.singleWasm]
 * @param {any} [options.wasm]
 * @param {{ shared?: any, single?: any }} [options.sources]
 * @param {Record<string, any>} [options.env]
 * @param {boolean} [options.allowDynamicNativeCode]
 * @param {boolean} [options.useDedicatedEngineWorker]
 * @param {number} [options.workerCount]
 * @param {number} [options.workerStackBytes]
 * @param {number} [options.dispatchTimeoutMs]
 * @param {number} [options.destroyTimeoutMs]
 * @param {WebAssembly.Memory} [options.memory]
 * @param {number} [options.memoryInitialPages]
 * @param {number} [options.memoryMaximumPages]
 * @param {number} [options.maxHeapBytes]
 * @param {number} [options.arenaBytes]
 * @param {() => bigint} [options.monotonicNowNs]
 * @param {boolean | { startNs?: bigint | number, stepNs?: bigint | number }} [options.deterministicClock]
 * @param {bigint | number} [options.entropySeed]
 * @param {(dst: Uint8Array) => number} [options.fillEntropy]
 * @param {(level: number, message: string, timestampNs: bigint) => void} [options.onLog]
 * @param {(trap: { trapCode: number, trapName: string, message: string, timestampNs: bigint }) => void} [options.onTrap]
 * @param {(oldPages: number, newPages: number) => void} [options.onMemoryGrow]
 * @param {Function} [options.instantiateWasm]
 * @param {string | URL} [options.engineWorkerUrl]
 * @param {string | URL} [options.jobWorkerUrl]
 */
export async function loadTsfgBrowser(options = {}) {
  const env = options.env || globalThis;
  const resolution = resolveWebThreadingMode(options.mode ?? "auto", env);
  const { requestedMode, activeMode, fallbackUsed } = resolution;

  const source = activeMode === "shared"
    ? (options.sharedWasm ?? options.sources?.shared ?? options.wasm)
    : (options.singleWasm ?? options.sources?.single ?? options.wasm);

  if (source === undefined || source === null) {
    throw new TypeError(
      `Missing ${activeMode} Wasm payload for browser loader (provide ${activeMode}Wasm or sources.${activeMode})`,
    );
  }

  // Respect explicit allowDynamicNativeCode=false and CSP dynamic Wasm restrictions.
  const dynamicNativeCode = options.allowDynamicNativeCode === false
    ? false
    : canCompileDynamicWasm(env);

  const isBrowserUiMainThread =
    typeof env.window !== "undefined" && typeof env.document !== "undefined";

  const useDedicatedWorker = activeMode === "shared" && (
    options.useDedicatedEngineWorker !== undefined
      ? Boolean(options.useDedicatedEngineWorker)
      : (!options.instantiateWasm && (isBrowserUiMainThread || options.workerCount !== 0))
  );

  if (useDedicatedWorker) {
    return createDedicatedEngineWorkerHandle({
      source,
      env,
      requestedMode,
      dynamicNativeCode,
      memory: options.memory,
      memoryInitialPages: options.memoryInitialPages,
      memoryMaximumPages: options.memoryMaximumPages,
      workerCount: options.workerCount ?? 2,
      workerStackBytes: options.workerStackBytes ?? 65536,
      dispatchTimeoutMs: options.dispatchTimeoutMs,
      destroyTimeoutMs: options.destroyTimeoutMs,
      maxHeapBytes: options.maxHeapBytes,
      arenaBytes: options.arenaBytes,
      entropySeed: options.entropySeed,
      deterministicClock: options.deterministicClock,
      onLog: options.onLog,
      onTrap: options.onTrap,
      onMemoryGrow: options.onMemoryGrow,
      engineWorkerUrl: options.engineWorkerUrl,
      jobWorkerUrl: options.jobWorkerUrl,
    });
  }

  const wasmApi = resolveWasmApi(env);
  if (!options.instantiateWasm && (!wasmApi || typeof wasmApi.instantiate !== "function")) {
    throw new Error("WebAssembly API is unavailable in host environment");
  }

  let effectiveSource = source;
  /** @type {WebAssembly.Memory | null} */
  let sharedMemory = null;
  if (activeMode === "shared") {
    if (wasmApi && typeof wasmApi.Memory === "function" && options.memory instanceof wasmApi.Memory) {
      sharedMemory = options.memory;
    } else if (options.instantiateWasm && options.memory) {
      sharedMemory = options.memory;
    } else {
      let rawBytes = toBytesSync(source);
      const isPrecompiledModule = Boolean(
        wasmApi && typeof wasmApi.Module === "function" && source instanceof wasmApi.Module,
      );
      if (
        !rawBytes &&
        !isPrecompiledModule &&
        !options.instantiateWasm &&
        (typeof source === "string" || source instanceof URL || isResponseLike(source) || typeof source?.then === "function")
      ) {
        // Resolve URL / Response to bytes BEFORE constructing sharedMemory so inspectWasmMemoryImport
        // sees the exact declared initial/maximum pages and avoids LinkError.
        rawBytes = await resolveResponseOrUrlToBytes(source, env);
        effectiveSource = rawBytes;
      }
      sharedMemory = createSharedMemory(rawBytes, options, wasmApi || WebAssembly);
    }
  }

  const { imports, hostState } = createHostImports({
    threading: activeMode,
    memory: sharedMemory,
    env,
    monotonicNowNs: options.monotonicNowNs,
    deterministicClock: options.deterministicClock,
    entropySeed: options.entropySeed,
    fillEntropy: options.fillEntropy,
    onLog: options.onLog,
    onTrap: options.onTrap,
    onMemoryGrow: options.onMemoryGrow,
  });

  const { instance, module } = await instantiateBrowserSource(effectiveSource, imports, {
    activeMode,
    memory: sharedMemory,
    instantiateWasm: options.instantiateWasm,
    env,
  });

  /** @type {ReturnType<typeof initMainThreadTls>} */
  let mainTls = null;
  if (activeMode === "shared") {
    mainTls = initMainThreadTls(instance.exports, sharedMemory || instance.exports.memory || null);
  }

  /** @type {Awaited<ReturnType<typeof createJobWorkerPool>> | null} */
  let jobPool = null;
  /** @type {ReturnType<typeof createDirectRuntimeHandle> | null} */
  let handle = null;

  try {
    handle = createDirectRuntimeHandle({
      instance,
      module,
      hostState,
      imports,
      activeMode,
      requestedMode,
      fallbackUsed,
      dynamicNativeCode,
      maxHeapBytes: options.maxHeapBytes,
      arenaBytes: options.arenaBytes,
      workerThreads: activeMode === "shared" ? Math.max(1, options.workerCount ?? 2) : 1,
      async onDestroy() {
        if (jobPool) {
          await jobPool.shutdown();
          jobPool = null;
        }
      },
      onAfterDestroy() {
        freeMainThreadTls(instance.exports, mainTls);
        mainTls = null;
      },
    });

    // If running `shared` directly inside a Worker/Node context (not browser UI main thread),
    // optionally spin up Job Workers when a compiled module and shared memory are available.
    const requestedWorkers = options.workerCount ?? 0;
    if (
      activeMode === "shared" &&
      !isBrowserUiMainThread &&
      !options.instantiateWasm &&
      requestedWorkers > 0 &&
      wasmApi &&
      typeof wasmApi.Module === "function" &&
      module instanceof wasmApi.Module &&
      sharedMemory instanceof wasmApi.Memory
    ) {
      jobPool = await createJobWorkerPool({
        wasmModule: module,
        memory: sharedMemory,
        exports: handle.exports,
        workerCount: requestedWorkers,
        jobWorkerUrl: options.jobWorkerUrl,
        workerStackBytes: options.workerStackBytes ?? 65536,
        dispatchTimeoutMs: options.dispatchTimeoutMs,
        entropySeed: options.entropySeed,
        deterministicClock: options.deterministicClock,
      });
      hostState.setDispatchHandler(jobPool.dispatchAndWait);
    }
  } catch (err) {
    if (handle) {
      try {
        await handle.destroy();
      } catch {
        // Preserve original startup error after cleanup.
      }
    } else {
      freeMainThreadTls(instance.exports, mainTls);
      mainTls = null;
    }
    throw err;
  }

  return Object.assign(handle, {
    dedicatedEngineWorker: false,
    workerCount: jobPool ? jobPool.workerCount : 0,
  });
}

export const createBrowserRuntime = loadTsfgBrowser;
