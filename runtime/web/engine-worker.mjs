// SPDX-License-Identifier: MIT
/**
 * tsfg Dedicated Engine Main Worker (`shared` mode).
 * Isomorphic entrypoint for Browser Dedicated Web Workers and Node `worker_threads`.
 *
 * Owns the `shared` Wasm runtime instance over a shared `WebAssembly.Memory` (SAB),
 * spawns and coordinates `job-worker.mjs` workers, safely executes `Atomics.wait`
 * off the UI main thread, and handles main-thread RPC commands.
 */

import {
  JOB_CONTROL_BYTE_LENGTH,
  JOB_CONTROL_SLOTS,
  WebCapabilityError,
  createDirectRuntimeHandle,
  createHostImports,
  inspectWasmMemoryImport,
} from "./host-imports.mjs";

/**
 * Spawns an isomorphic Worker (Browser `new Worker(url, { type: "module" })` or
 * Node `worker_threads.Worker`) with a uniform message/error/terminate interface.
 *
 * @param {string | URL} scriptUrl
 * @param {Record<string, any>} [workerData]
 * @returns {Promise<{ postMessage: (msg: any, transfer?: any[]) => void, onMessage: (fn: (msg: any) => void) => void, onError: (fn: (err: Error) => void) => void, terminate: () => Promise<void> }>}
 */
export async function spawnIsomorphicWorker(scriptUrl, workerData = {}) {
  const url = scriptUrl instanceof URL ? scriptUrl : new URL(scriptUrl, import.meta.url);
  if (typeof Worker !== "undefined") {
    const w = new Worker(url, { type: "module" });
    return {
      postMessage(msg, transfer) {
        w.postMessage(msg, transfer || []);
      },
      onMessage(handler) {
        w.addEventListener("message", (ev) => handler(ev.data));
      },
      onError(handler) {
        w.addEventListener("error", (ev) => {
          handler(ev.error instanceof Error ? ev.error : new Error(ev.message || "Web Worker error"));
        });
      },
      async terminate() {
        w.terminate();
      },
    };
  }
  const wt = await import("node:worker_threads");
  // Avoid inheriting non-worker-safe flags (e.g. Node 24 `node --test` or `--input-type`).
  const w = new wt.Worker(url, { workerData, execArgv: [] });
  return {
    postMessage(msg, transfer) {
      w.postMessage(msg, transfer);
    },
    onMessage(handler) {
      w.on("message", (data) => handler(data));
    },
    onError(handler) {
      w.on("error", (err) => handler(err instanceof Error ? err : new Error(String(err))));
    },
    async terminate() {
      await w.terminate();
    },
  };
}

/**
 * Resolves the isomorphic worker parent port.
 * @returns {Promise<{ isNode: boolean, postMessage: (msg: any, transfer?: any[]) => void, onMessage: (fn: (msg: any) => void) => void, close: () => void }>}
 */
async function resolveParentPort() {
  if (typeof self !== "undefined" && typeof self.postMessage === "function") {
    return {
      isNode: false,
      postMessage(msg, transfer) {
        self.postMessage(msg, transfer || []);
      },
      onMessage(handler) {
        self.addEventListener("message", (ev) => handler(ev.data));
      },
      close() {
        if (typeof self.close === "function") self.close();
      },
    };
  }
  const wt = await import("node:worker_threads");
  if (!wt.parentPort) {
    throw new Error("engine-worker.mjs must execute inside a Web Worker or Node worker_threads Worker");
  }
  const port = wt.parentPort;
  return {
    isNode: true,
    postMessage(msg, transfer) {
      port.postMessage(msg, transfer);
    },
    onMessage(handler) {
      port.on("message", (data) => handler(data));
    },
    close() {
      port.close();
    },
  };
}

/**
 * Spawns and coordinates a pool of `job-worker.mjs` parallel wave workers sharing
 * `wasmModule` and `memory` (SAB) with zero spin-waiting (`Atomics.wait` / `Atomics.notify`).
 *
 * @param {object} options
 * @param {WebAssembly.Module} options.wasmModule
 * @param {WebAssembly.Memory} options.memory
 * @param {Record<string, any>} options.exports
 * @param {number} options.workerCount
 * @param {string | URL} [options.jobWorkerUrl]
 * @param {number} [options.workerStackBytes]
 * @param {bigint | number} [options.entropySeed]
 * @param {boolean | { startNs?: bigint | number, stepNs?: bigint | number }} [options.deterministicClock]
 */
export async function createJobWorkerPool(options) {
  const {
    wasmModule,
    memory,
    exports,
    workerCount,
    jobWorkerUrl = new URL("./job-worker.mjs", import.meta.url),
    workerStackBytes = 65536,
    entropySeed,
    deterministicClock,
  } = options;

  const count = Math.max(0, workerCount | 0);
  const controlBuffer = new SharedArrayBuffer(JOB_CONTROL_BYTE_LENGTH);
  const ctrl = new Int32Array(controlBuffer);
  let dispatchCount = 0;
  let closed = false;

  /** @type {Array<{ worker: Awaited<ReturnType<typeof spawnIsomorphicWorker>>, stackBase: number, stackSize: number, tlsBase: number, tlsSize: number, tlsAlign: number }>} */
  const workers = [];

  if (count > 0) {
    const tlsSize = typeof exports.__tls_size?.value === "number" ? (exports.__tls_size.value >>> 0) : 0;
    const tlsAlign = typeof exports.__tls_align?.value === "number"
      ? Math.max(16, exports.__tls_align.value >>> 0)
      : 16;

    const readyPromises = [];

    for (let slot = 0; slot < count; slot += 1) {
      let stackBase = 0;
      let stackSize = 0;
      let workerStackTop = 0;
      let tlsBase = 0;

      if (typeof exports.tsfg_web_alloc === "function") {
        const needsStack =
          typeof exports.tsfg_web_worker_init === "function" ||
          exports.__stack_pointer instanceof WebAssembly.Global;
        if (needsStack && workerStackBytes > 0) {
          stackSize = workerStackBytes >>> 0;
          stackBase = exports.tsfg_web_alloc(stackSize, 16) >>> 0;
          if (stackBase === 0) {
            throw new Error(`Failed to allocate ${stackSize}-byte stack for Job Worker ${slot}`);
          }
          workerStackTop = (stackBase + stackSize) & ~15;
        }
        if (tlsSize > 0) {
          tlsBase = exports.tsfg_web_alloc(tlsSize, tlsAlign) >>> 0;
          if (tlsBase === 0) {
            throw new Error(`Failed to allocate ${tlsSize}-byte TLS block for Job Worker ${slot}`);
          }
        }
      }

      const worker = await spawnIsomorphicWorker(jobWorkerUrl, {
        tsfgWorkerRole: "job",
        workerSlot: slot,
      });

      const entry = { worker, stackBase, stackSize, tlsBase, tlsSize, tlsAlign };
      workers.push(entry);

      const readyPromise = new Promise((resolve, reject) => {
        let settled = false;
        worker.onMessage((msg) => {
          if (settled || !msg) return;
          if (msg.type === "ready") {
            settled = true;
            resolve(undefined);
          } else if (msg.type === "error") {
            settled = true;
            reject(new Error(`Job Worker ${slot} failed: ${msg.message || "unknown error"}`));
          }
        });
        worker.onError((err) => {
          if (settled) return;
          settled = true;
          reject(err);
        });
      });

      worker.postMessage({
        type: "init",
        workerSlot: slot,
        wasmModule,
        memory,
        controlBuffer,
        workerStackTop,
        tlsBase,
        entropySeed,
        deterministicClock,
      });

      readyPromises.push(readyPromise);
    }

    try {
      await Promise.all(readyPromises);
    } catch (err) {
      await shutdown();
      throw err;
    }
  }

  /**
   * Synchronously dispatches `taskCount` tasks to the Job Worker pool and waits
   * on the SAB barrier via `Atomics.wait` until all tasks and workers complete.
   *
   * @param {number} taskCount
   * @param {number} cbTableIdx
   * @param {number} ctxPtr
   * @returns {number}
   */
  function dispatchAndWait(taskCount, cbTableIdx, ctxPtr) {
    const tasks = taskCount >>> 0;
    if (tasks === 0) return 0;
    if (closed || count === 0) {
      return -1;
    }

    Atomics.store(ctrl, JOB_CONTROL_SLOTS.TASK_COUNT, tasks | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.NEXT_TASK, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.CB_TABLE_IDX, cbTableIdx | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.CTX_PTR, ctxPtr | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.STATUS, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.REMAINING, tasks | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, count | 0);

    dispatchCount += 1;
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.GENERATION, 1);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.GENERATION);

    while (true) {
      const left = Atomics.load(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT);
      if (left <= 0) break;
      Atomics.wait(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, left);
    }

    return Atomics.load(ctrl, JOB_CONTROL_SLOTS.STATUS) | 0;
  }

  function getTelemetry() {
    return {
      workerCount: count,
      dispatchCount,
      tasksExecuted: Atomics.load(ctrl, JOB_CONTROL_SLOTS.TASKS_EXECUTED) >>> 0,
      activeWorkerMask: Atomics.load(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK) >>> 0,
    };
  }

  async function shutdown() {
    if (closed) return;
    closed = true;

    Atomics.store(ctrl, JOB_CONTROL_SLOTS.SHUTDOWN, 1);
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.GENERATION, 1);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.GENERATION);

    await Promise.allSettled(workers.map((w) => w.worker.terminate()));

    if (typeof exports.tsfg_web_free === "function") {
      for (const entry of workers) {
        if (entry.stackBase > 0 && entry.stackSize > 0) {
          exports.tsfg_web_free(entry.stackBase >>> 0, entry.stackSize >>> 0, 16);
        }
        if (entry.tlsBase > 0 && entry.tlsSize > 0) {
          exports.tsfg_web_free(entry.tlsBase >>> 0, entry.tlsSize >>> 0, entry.tlsAlign >>> 0);
        }
      }
    }
    workers.length = 0;
  }

  return {
    controlBuffer,
    workerCount: count,
    dispatchAndWait,
    getTelemetry,
    shutdown,
  };
}

/**
 * Serializes an Error (preserving `WebCapabilityError` fields) for RPC responses.
 * @param {any} err
 */
function serializeError(err) {
  return {
    name: err?.name || "Error",
    message: err?.message || String(err),
    reason: err?.reason,
    code: err?.code,
    stack: err?.stack || "",
  };
}

/**
 * Resolves a `WebAssembly.Module` and shared `WebAssembly.Memory` for `engine-worker` init.
 * @param {Record<string, any>} payload
 */
async function compileSharedModuleAndMemory(payload) {
  /** @type {Uint8Array | null} */
  let rawBytes = null;
  /** @type {WebAssembly.Module} */
  let wasmModule;

  if (payload.wasmModule instanceof WebAssembly.Module) {
    wasmModule = payload.wasmModule;
  } else if (payload.wasmBytes instanceof Uint8Array || payload.wasmBytes instanceof ArrayBuffer || ArrayBuffer.isView(payload.wasmBytes)) {
    rawBytes = payload.wasmBytes instanceof Uint8Array
      ? payload.wasmBytes
      : payload.wasmBytes instanceof ArrayBuffer
        ? new Uint8Array(payload.wasmBytes)
        : new Uint8Array(payload.wasmBytes.buffer, payload.wasmBytes.byteOffset, payload.wasmBytes.byteLength);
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
    const minPages = inspected ? inspected.initial : 256;
    const maxPages = inspected?.maximum ?? payload.memoryMaximumPages ?? Math.max(minPages, 4096);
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
  const port = await resolveParentPort();

  /** @type {ReturnType<typeof createDirectRuntimeHandle> | null} */
  let runtime = null;
  /** @type {Awaited<ReturnType<typeof createJobWorkerPool>> | null} */
  let jobPool = null;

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
      });

      const instance = await WebAssembly.instantiate(wasmModule, imports);
      hostState.attachInstance(instance);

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
      });

      if (workerCount > 0) {
        jobPool = await createJobWorkerPool({
          wasmModule,
          memory,
          exports: runtime.exports,
          workerCount,
          jobWorkerUrl: payload.jobWorkerUrl || new URL("./job-worker.mjs", import.meta.url),
          workerStackBytes: payload.workerStackBytes ?? 65536,
          entropySeed: payload.entropySeed,
          deterministicClock: payload.deterministicClock,
        });
        hostState.setDispatchHandler(jobPool.dispatchAndWait);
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
      case "destroy": {
        const rt = runtime;
        runtime = null;
        await rt.destroy();
        return { ok: true };
      }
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
        if (msg.cmd === "destroy") {
          port.close();
        }
      } catch (err) {
        port.postMessage({ id: msg.id, ok: false, error: serializeError(err) });
      }
    });
  });
}

/**
 * Auto-start only when loaded directly as a Dedicated Engine Main Worker entrypoint.
 */
async function maybeAutoStart() {
  if (typeof self !== "undefined" && typeof self.postMessage === "function") {
    const href = typeof self.location !== "undefined" ? self.location?.href : "";
    if (!href || href === import.meta.url || href.endsWith("/engine-worker.mjs")) {
      await startEngineWorker();
    }
    return;
  }
  if (typeof process !== "undefined" && process.versions?.node) {
    const wt = await import("node:worker_threads");
    if (!wt.isMainThread && (!wt.workerData?.tsfgWorkerRole || wt.workerData.tsfgWorkerRole === "engine")) {
      await startEngineWorker();
    }
  }
}

void maybeAutoStart();
