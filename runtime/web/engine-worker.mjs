// SPDX-License-Identifier: MIT
/**
 * tsfg Dedicated Engine Main Worker (`shared` mode).
 * Isomorphic entrypoint for Browser Dedicated Web Workers and Node `worker_threads`.
 *
 * Owns the `shared` Wasm runtime instance over a shared `WebAssembly.Memory` (SAB),
 * initializes Engine Main Worker TLS, spawns and coordinates `job-worker.mjs` workers,
 * safely executes bounded `Atomics.wait` off the UI main thread, and handles RPC commands.
 */

import {
  WebCapabilityError,
  createDirectRuntimeHandle,
  createHostImports,
  inspectWasmMemoryImport,
  toUint8Array,
} from "./host-imports.mjs";
import {
  createJobWorkerPool,
  freeMainThreadTls,
  initMainThreadTls,
  resolveParentPort,
  spawnIsomorphicWorker,
} from "./worker-pool.mjs";

export { createJobWorkerPool, spawnIsomorphicWorker };

const DEFAULT_SHARED_MIN_PAGES = 32;
const DEFAULT_SHARED_MAX_PAGES = 1024;

/**
 * Serializes an Error (preserving `WebCapabilityError`, `WebRuntimeTrapError`, `trap`, `stack`)
 * for structured-clone RPC responses.
 * @param {any} err
 */
function serializeError(err) {
  return {
    name: err?.name || "Error",
    message: err?.message || String(err),
    reason: err?.reason,
    code: err?.code,
    trap: err?.trap,
    stack: err?.stack || "",
  };
}

/**
 * Resolves a `WebAssembly.Module` and shared `WebAssembly.Memory` for `engine-worker` init.
 * Matches `--initial-memory=2097152 --max-memory=67108864` (32..1024 pages) when only a
 * precompiled `WebAssembly.Module` is supplied without raw bytes.
 * @param {Record<string, any>} payload
 */
async function compileSharedModuleAndMemory(payload) {
  /** @type {Uint8Array | null} */
  let rawBytes = null;
  /** @type {WebAssembly.Module} */
  let wasmModule;

  if (payload.wasmModule instanceof WebAssembly.Module) {
    wasmModule = payload.wasmModule;
  } else if (
    payload.wasmBytes instanceof Uint8Array ||
    payload.wasmBytes instanceof ArrayBuffer ||
    ArrayBuffer.isView(payload.wasmBytes)
  ) {
    rawBytes = toUint8Array(payload.wasmBytes);
    wasmModule = await WebAssembly.compile(rawBytes);
  } else if (typeof payload.wasmUrl === "string") {
    const resp = await fetch(payload.wasmUrl);
    if (!resp.ok) {
      throw new Error(`Failed to fetch shared Wasm module (${resp.status}): ${payload.wasmUrl}`);
    }
    rawBytes = new Uint8Array(await resp.arrayBuffer());
    wasmModule = await WebAssembly.compile(rawBytes);
  } else {
    throw new TypeError("engine-worker init requires wasmModule, wasmBytes, or wasmUrl");
  }

  /** @type {WebAssembly.Memory} */
  let memory;
  if (payload.memory instanceof WebAssembly.Memory) {
    memory = payload.memory;
  } else {
    const inspected = rawBytes ? inspectWasmMemoryImport(rawBytes) : null;
    const minPages = inspected ? inspected.initial : DEFAULT_SHARED_MIN_PAGES;
    let maxPages;
    if (inspected?.maximum !== undefined) {
      maxPages = payload.memoryMaximumPages !== undefined
        ? Math.min(inspected.maximum, payload.memoryMaximumPages >>> 0)
        : inspected.maximum;
    } else if (payload.memoryMaximumPages !== undefined) {
      maxPages = Math.max(minPages, payload.memoryMaximumPages >>> 0);
    } else {
      maxPages = Math.max(minPages, DEFAULT_SHARED_MAX_PAGES);
    }
    if (maxPages < minPages) {
      maxPages = minPages;
    }
    const initialPages = Math.max(
      minPages,
      Math.min(payload.memoryInitialPages ?? minPages, maxPages),
    );
    memory = new WebAssembly.Memory({
      initial: initialPages,
      maximum: maxPages,
      shared: true,
    });
  }

  return { wasmModule, memory };
}

/**
 * Starts the Dedicated Engine Main Worker RPC loop.
 */
export async function startEngineWorker() {
  const port = await resolveParentPort("engine-worker.mjs");

  /** @type {ReturnType<typeof createDirectRuntimeHandle> | null} */
  let runtime = null;
  /** @type {Awaited<ReturnType<typeof createJobWorkerPool>> | null} */
  let jobPool = null;
  /** @type {ReturnType<typeof initMainThreadTls>} */
  let mainTls = null;

  /**
   * @param {string} cmd
   * @param {Record<string, any>} payload
   */
  async function handleCommand(cmd, payload) {
    if (cmd === "init") {
      if (runtime) {
        throw new Error("engine-worker is already initialized");
      }
      if (typeof SharedArrayBuffer === "undefined" || typeof Atomics === "undefined") {
        throw new WebCapabilityError(
          "SharedMemoryUnavailable",
          "engine-worker requires SharedArrayBuffer and Atomics",
        );
      }

      const { wasmModule, memory } = await compileSharedModuleAndMemory(payload);
      const dynamicNativeCode = Boolean(payload.dynamicNativeCode);
      const workerCount = payload.workerCount !== undefined
        ? Math.max(0, payload.workerCount | 0)
        : 2;

      const { imports, hostState } = createHostImports({
        threading: "shared",
        memory,
        entropySeed: payload.entropySeed,
        deterministicClock: payload.deterministicClock,
        onLog(level, message, timestampNs) {
          port.postMessage({ type: "event", event: "log", data: { level, message, timestampNs } });
        },
        onTrap(record) {
          port.postMessage({ type: "event", event: "trap", data: record });
        },
        onMemoryGrow(oldPages, newPages) {
          port.postMessage({ type: "event", event: "memoryGrow", data: { oldPages, newPages } });
        },
      });

      const instance = await WebAssembly.instantiate(wasmModule, imports);
      hostState.attachInstance(instance);

      // Initialize Engine Main Worker TLS before creating TsfgEngine.
      mainTls = initMainThreadTls(instance.exports, memory);

      try {
        runtime = createDirectRuntimeHandle({
          instance,
          module: wasmModule,
          hostState,
          imports,
          activeMode: "shared",
          requestedMode: payload.requestedMode || "shared",
          fallbackUsed: false,
          dynamicNativeCode,
          maxHeapBytes: payload.maxHeapBytes,
          arenaBytes: payload.arenaBytes,
          workerThreads: Math.max(1, workerCount),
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

        if (workerCount > 0) {
          jobPool = await createJobWorkerPool({
            wasmModule,
            memory,
            exports: runtime.exports,
            workerCount,
            jobWorkerUrl: payload.jobWorkerUrl || new URL("./job-worker.mjs", import.meta.url),
            workerStackBytes: payload.workerStackBytes ?? 65536,
            dispatchTimeoutMs: payload.dispatchTimeoutMs,
            entropySeed: payload.entropySeed,
            deterministicClock: payload.deterministicClock,
          });
          hostState.setDispatchHandler(jobPool.dispatchAndWait);
        }
      } catch (err) {
        if (runtime) {
          const rt = runtime;
          runtime = null;
          try {
            await rt.destroy();
          } catch {
            // Preserve original startup error after best-effort cleanup.
          }
        } else {
          freeMainThreadTls(instance.exports, mainTls);
          mainTls = null;
        }
        throw err;
      }

      return {
        ok: true,
        mode: "shared",
        abiVersion: runtime.abiVersion,
        threadingMode: runtime.threadingMode,
        dynamicNativeCode: runtime.dynamicNativeCode,
        workerCount,
        memoryPages: memory.buffer.byteLength >>> 16,
      };
    }

    if (cmd === "destroy") {
      if (!runtime) {
        return { ok: true };
      }
      const rt = runtime;
      runtime = null;
      await rt.destroy();
      return { ok: true };
    }

    if (!runtime) {
      throw new Error(`engine-worker received "${cmd}" before init`);
    }

    switch (cmd) {
      case "evalI32":
        return runtime.evalI32(payload.bytecode, payload.fnIdx, payload.arg0, payload.arg1);
      case "loadModule":
        return { modHandle: await runtime.loadModule(payload.bytecode, payload.flags) };
      case "unloadModule":
        await runtime.unloadModule(payload.modHandle);
        return { ok: true };
      case "moduleEvalI32":
        return runtime.moduleEvalI32(payload.modHandle, payload.fnIdx, payload.arg0, payload.arg1);
      case "moduleFindExport":
        return runtime.moduleFindExport(payload.modHandle, payload.exportName);
      case "setCallBudget":
        await runtime.setCallBudget(payload.fuel, payload.maxDepth);
        return { ok: true };
      case "runEcsWave": {
        const res = await runtime.runEcsWave(payload.entityCount, payload.iterations);
        const telemetry = jobPool
          ? jobPool.getTelemetry()
          : { workerCount: 0, dispatchCount: 0, tasksExecuted: 0, activeWorkerMask: 0 };
        return {
          ...res,
          workerCount: telemetry.workerCount,
          workerDispatches: telemetry.dispatchCount,
          workerTasksExecuted: telemetry.tasksExecuted,
          activeWorkerMask: telemetry.activeWorkerMask,
        };
      }
      case "patchBytecode":
        return runtime.patchBytecode(payload.modId, payload.bytecode);
      case "prepareNativePatch":
        return runtime.prepareNativePatch(payload.patchBytes);
      case "applyNativePatch":
        return runtime.applyNativePatch(payload.fnId, payload.patchBytes, payload.exportName);
      case "reclaimEpoch":
        return runtime.reclaimEpoch();
      case "gcCollect":
        return runtime.gcCollect();
      case "getStats":
        return runtime.getStats();
      case "getLastTrap":
        return runtime.getLastTrap();
      case "getLogs":
        return runtime.getLogs();
      default:
        throw new Error(`Unknown engine-worker RPC command: ${cmd}`);
    }
  }

  // Serialize RPC execution in arrival order so engine state transitions remain deterministic.
  let queue = Promise.resolve();

  port.onMessage((msg) => {
    if (!msg || typeof msg.id === "undefined" || typeof msg.cmd !== "string") return;
    queue = queue.then(async () => {
      try {
        const result = await handleCommand(msg.cmd, msg.payload || {});
        port.postMessage({ id: msg.id, ok: true, result });
      } catch (err) {
        port.postMessage({ id: msg.id, ok: false, error: serializeError(err) });
      } finally {
        if (msg.cmd === "destroy") {
          port.close();
        }
      }
    });
  });
}

/**
 * Auto-start ONLY when explicitly loaded as a Dedicated Engine Main Worker entrypoint.
 */
async function maybeAutoStart() {
  if (typeof self !== "undefined" && typeof self.postMessage === "function" && typeof self.document === "undefined") {
    const href = typeof self.location !== "undefined" ? self.location?.href : "";
    if (!href || href === import.meta.url || href.endsWith("/engine-worker.mjs")) {
      await startEngineWorker();
    }
    return;
  }
  if (typeof process !== "undefined" && process.versions?.node) {
    const wt = await import("node:worker_threads");
    if (!wt.isMainThread && wt.workerData?.tsfgWorkerRole === "engine") {
      await startEngineWorker();
    }
  }
}

void maybeAutoStart();
