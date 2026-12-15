// SPDX-License-Identifier: MIT
/**
 * tsfg Standard Browser Web Host Loader (`auto` / `shared` / `single`).
 *
 * - Automatically detects `crossOriginIsolated && SharedArrayBuffer && Atomics` in `auto` mode
 *   and seamlessly falls back to `single` when cross-origin isolation is unavailable.
 * - Fails closed with `WebCapabilityError("SharedMemoryUnavailable")` in explicit `shared` mode.
 * - Supports Dedicated Engine Main Worker execution (isolating `Atomics.wait` off UI main thread)
 *   as well as direct in-thread / Worker / custom `instantiateWasm` execution.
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
  spawnIsomorphicWorker,
} from "./engine-worker.mjs";

export {
  TSFG_CAPABILITY_DENIED,
  TSFG_WEB_ABI_VERSION,
  TSFG_WEB_THREADING_SHARED,
  TSFG_WEB_THREADING_SINGLE,
  WebCapabilityError,
  WebRuntimeTrapError,
  WebTableSlotManager,
};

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
 * Probes whether dynamic Wasm module compilation is permitted (respects CSP `wasm-unsafe-eval`
 * and test fixture overrides).
 *
 * @param {Record<string, any>} [env]
 * @returns {boolean}
 */
export function canCompileDynamicWasm(env = globalThis) {
  if (!env || typeof env !== "object") return false;
  if (env.cspBlocksDynamicWasm === true) return false;
  const wasmApi = env.WebAssembly || (typeof WebAssembly !== "undefined" ? WebAssembly : null);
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
 * Instantiates a Wasm source using custom hook, streaming, bytes, or precompiled Module.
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

  if (source instanceof WebAssembly.Module) {
    const instance = await WebAssembly.instantiate(source, imports);
    return { instance, module: source };
  }

  const rawBytes = toBytesSync(source);
  if (rawBytes) {
    const res = await WebAssembly.instantiate(rawBytes, imports);
    return { instance: res.instance, module: res.module };
  }

  const fetchFn = typeof env.fetch === "function" ? env.fetch.bind(env) : (typeof fetch === "function" ? fetch : null);
  const wasmApi = env.WebAssembly || WebAssembly;

  /** @type {Promise<Response> | Response} */
  let responseOrPromise;
  if (typeof source === "string" || source instanceof URL) {
    if (!fetchFn) {
      throw new Error(`Cannot fetch Wasm URL "${String(source)}" because fetch() is unavailable`);
    }
    responseOrPromise = fetchFn(source);
  } else if (isResponseLike(source) || typeof source?.then === "function") {
    responseOrPromise = source;
  } else {
    throw new TypeError("Unsupported Wasm source: expected URL, string, Response, Uint8Array, ArrayBuffer, or WebAssembly.Module");
  }

  if (typeof wasmApi.instantiateStreaming === "function") {
    try {
      const resp = await responseOrPromise;
      if (resp && typeof resp.clone === "function") {
        const clone = resp.clone();
        try {
          const streamed = await wasmApi.instantiateStreaming(Promise.resolve(resp), imports);
          return { instance: streamed.instance, module: streamed.module };
        } catch {
          const bytes = new Uint8Array(await clone.arrayBuffer());
          const fallback = await wasmApi.instantiate(bytes, imports);
          return { instance: fallback.instance, module: fallback.module };
        }
      }
      const streamed = await wasmApi.instantiateStreaming(Promise.resolve(resp), imports);
      return { instance: streamed.instance, module: streamed.module };
    } catch {
      const resp = await responseOrPromise;
      const bytes = new Uint8Array(await resp.arrayBuffer());
      const fallback = await wasmApi.instantiate(bytes, imports);
      return { instance: fallback.instance, module: fallback.module };
    }
  }

  const resp = await responseOrPromise;
  const bytes = new Uint8Array(await resp.arrayBuffer());
  const instantiated = await wasmApi.instantiate(bytes, imports);
  return { instance: instantiated.instance, module: instantiated.module };
}

/**
 * Rehydrates an RPC error payload into a typed `WebCapabilityError` or standard `Error`.
 * @param {any} errObj
 * @returns {Error}
 */
function deserializeRpcError(errObj) {
  if (errObj && errObj.name === "WebCapabilityError") {
    return new WebCapabilityError(
      errObj.reason || "CapabilityDenied",
      errObj.message || errObj.reason || "CapabilityDenied",
      errObj.code ?? TSFG_CAPABILITY_DENIED,
    );
  }
  const err = new Error(errObj?.message || "engine-worker RPC failed");
  if (errObj?.name) err.name = errObj.name;
  if (errObj?.code !== undefined) /** @type {any} */ (err).code = errObj.code;
  return err;
}

/**
 * Spawns `engine-worker.mjs` and exposes the identical high-level async runtime handle
 * over structured-clone RPC so browser UI main threads never call `Atomics.wait`.
 *
 * @param {object} config
 */
async function createDedicatedEngineWorkerHandle(config) {
  const {
    source,
    requestedMode,
    dynamicNativeCode,
    memory,
    memoryInitialPages,
    memoryMaximumPages,
    workerCount,
    workerStackBytes,
    maxHeapBytes,
    arenaBytes,
    entropySeed,
    deterministicClock,
    onLog,
    onTrap,
    engineWorkerUrl = new URL("./engine-worker.mjs", import.meta.url),
    jobWorkerUrl = new URL("./job-worker.mjs", import.meta.url),
  } = config;

  const worker = await spawnIsomorphicWorker(engineWorkerUrl, {
    tsfgWorkerRole: "engine",
  });

  let nextRpcId = 1;
  /** @type {Map<number, { resolve: (v: any) => void, reject: (e: any) => void }>} */
  const pending = new Map();
  let destroyed = false;

  worker.onMessage((msg) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "event") {
      if (msg.event === "log" && typeof onLog === "function") {
        onLog(msg.data.level, msg.data.message, msg.data.timestampNs);
      } else if (msg.event === "trap" && typeof onTrap === "function") {
        onTrap(msg.data);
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
    for (const waiter of pending.values()) {
      waiter.reject(err);
    }
    pending.clear();
  });

  /**
   * @param {string} cmd
   * @param {Record<string, any>} [payload]
   */
  function callRpc(cmd, payload = {}) {
    if (destroyed && cmd !== "destroy") {
      return Promise.reject(new Error("tsfg browser worker runtime handle has already been destroyed"));
    }
    const id = nextRpcId++;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      worker.postMessage({ id, cmd, payload });
    });
  }

  // Prepare transferable/cloneable Wasm payload for engine-worker init.
  /** @type {Record<string, any>} */
  const initPayload = {
    requestedMode,
    dynamicNativeCode,
    memory,
    memoryInitialPages,
    memoryMaximumPages,
    workerCount,
    workerStackBytes,
    maxHeapBytes,
    arenaBytes,
    entropySeed,
    deterministicClock,
    jobWorkerUrl: jobWorkerUrl instanceof URL ? jobWorkerUrl.href : String(jobWorkerUrl),
  };

  if (source instanceof WebAssembly.Module) {
    initPayload.wasmModule = source;
  } else {
    const raw = toBytesSync(source);
    if (raw) {
      initPayload.wasmBytes = raw;
    } else if (isResponseLike(source) || typeof source?.then === "function") {
      const resp = await source;
      initPayload.wasmBytes = new Uint8Array(await resp.arrayBuffer());
    } else if (typeof source === "string" || source instanceof URL) {
      initPayload.wasmUrl = source instanceof URL ? source.href : source;
    } else {
      await worker.terminate();
      throw new TypeError("Unsupported shared Wasm source for Dedicated Engine Main Worker");
    }
  }

  let initInfo;
  try {
    initInfo = await callRpc("init", initPayload);
  } catch (err) {
    destroyed = true;
    await worker.terminate();
    throw err;
  }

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
        await callRpc("destroy", {});
      } finally {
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
      requestedMode,
      dynamicNativeCode,
      memory: options.memory,
      memoryInitialPages: options.memoryInitialPages,
      memoryMaximumPages: options.memoryMaximumPages,
      workerCount: options.workerCount ?? 2,
      workerStackBytes: options.workerStackBytes ?? 65536,
      maxHeapBytes: options.maxHeapBytes,
      arenaBytes: options.arenaBytes,
      entropySeed: options.entropySeed,
      deterministicClock: options.deterministicClock,
      onLog: options.onLog,
      onTrap: options.onTrap,
      engineWorkerUrl: options.engineWorkerUrl,
      jobWorkerUrl: options.jobWorkerUrl,
    });
  }

  /** @type {WebAssembly.Memory | null} */
  let sharedMemory = null;
  if (activeMode === "shared") {
    if (options.memory instanceof WebAssembly.Memory) {
      sharedMemory = options.memory;
    } else {
      const rawBytes = toBytesSync(source);
      const inspected = rawBytes ? inspectWasmMemoryImport(rawBytes) : null;
      const minPages = inspected ? inspected.initial : 256;
      const maxPages = inspected?.maximum ?? options.memoryMaximumPages ?? Math.max(minPages, 4096);
      const initialPages = Math.max(
        minPages,
        Math.min(options.memoryInitialPages ?? minPages, maxPages),
      );
      sharedMemory = new WebAssembly.Memory({
        initial: initialPages,
        maximum: maxPages,
        shared: true,
      });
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

  const { instance, module } = await instantiateBrowserSource(source, imports, {
    activeMode,
    memory: sharedMemory,
    instantiateWasm: options.instantiateWasm,
    env,
  });

  /** @type {Awaited<ReturnType<typeof createJobWorkerPool>> | null} */
  let jobPool = null;

  const handle = createDirectRuntimeHandle({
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
  });

  // If running `shared` directly inside a Worker/Node context (not browser UI main thread),
  // optionally spin up Job Workers when a compiled module and shared memory are available.
  const requestedWorkers = options.workerCount ?? 0;
  if (
    activeMode === "shared" &&
    !isBrowserUiMainThread &&
    !options.instantiateWasm &&
    requestedWorkers > 0 &&
    module instanceof WebAssembly.Module &&
    sharedMemory instanceof WebAssembly.Memory
  ) {
    jobPool = await createJobWorkerPool({
      wasmModule: module,
      memory: sharedMemory,
      exports: handle.exports,
      workerCount: requestedWorkers,
      jobWorkerUrl: options.jobWorkerUrl,
      workerStackBytes: options.workerStackBytes ?? 65536,
      entropySeed: options.entropySeed,
      deterministicClock: options.deterministicClock,
    });
    hostState.setDispatchHandler(jobPool.dispatchAndWait);
  }

  return Object.assign(handle, {
    dedicatedEngineWorker: false,
    workerCount: jobPool ? jobPool.workerCount : 0,
  });
}

export const createBrowserRuntime = loadTsfgBrowser;
