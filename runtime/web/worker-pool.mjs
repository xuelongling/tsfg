// SPDX-License-Identifier: MIT
/**
 * tsfg Side-Effect-Free Isomorphic Worker Primitives, Main-Thread TLS Helpers,
 * and SharedArrayBuffer Job Worker Pool (`worker-pool.mjs`).
 *
 * Strictly free of top-level worker auto-start side effects so importing
 * `browser-loader.mjs` inside a user Browser Worker or Node `worker_threads.Worker`
 * never hijacks `self` or `parentPort`.
 *
 * Zero external dependencies. Standard ES Module (Browser + Node 24).
 */

import { JOB_CONTROL_BYTE_LENGTH, JOB_CONTROL_SLOTS } from "./host-imports.mjs";

export const MIN_WORKER_STACK_BYTES = 4096;
export const DEFAULT_WORKER_STACK_BYTES = 65536;
export const DEFAULT_DISPATCH_TIMEOUT_MS = 30000;
export const DEFAULT_DISPATCH_POLL_MS = 50;

/**
 * Reads an unsigned 32-bit Wasm global export (or plain number mock), returning `null` if absent.
 * @param {any} exp
 * @returns {number | null}
 */
function readExportU32(exp) {
  if (exp && typeof exp.value === "number") return exp.value >>> 0;
  if (typeof exp === "number") return exp >>> 0;
  return null;
}

/**
 * Spawns an isomorphic Worker (Browser `new Worker(url, { type: "module" })` or
 * Node `worker_threads.Worker`) with uniform `postMessage`, `onMessage`, `onError`,
 * `onExit`, and idempotent `terminate` hooks.
 *
 * @param {string | URL} scriptUrl
 * @param {Record<string, any>} [workerData]
 * @returns {Promise<{
 *   postMessage: (msg: any, transfer?: any[]) => void,
 *   onMessage: (fn: (msg: any) => void) => void,
 *   onError: (fn: (err: Error) => void) => void,
 *   onExit: (fn: (code: number) => void) => void,
 *   isTerminated: () => boolean,
 *   terminate: () => Promise<void>
 * }>}
 */
export async function spawnIsomorphicWorker(scriptUrl, workerData = {}) {
  const url = scriptUrl instanceof URL ? scriptUrl : new URL(scriptUrl, import.meta.url);
  if (typeof Worker !== "undefined") {
    const w = new Worker(url, { type: "module" });
    let terminated = false;
    let exited = false;
    let exitCode = 0;
    /** @type {Array<(code: number) => void>} */
    const exitListeners = [];
    const emitExit = (code) => {
      if (exited) return;
      exited = true;
      exitCode = code;
      for (const fn of exitListeners.slice()) {
        try {
          fn(code);
        } catch {
          // Listener errors must not break worker lifecycle cleanup.
        }
      }
    };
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
        w.addEventListener("messageerror", () => {
          handler(new Error("Web Worker message deserialization error"));
        });
      },
      onExit(handler) {
        if (exited) {
          handler(exitCode);
        } else {
          exitListeners.push(handler);
        }
      },
      isTerminated() {
        return terminated || exited;
      },
      async terminate() {
        if (terminated) return;
        terminated = true;
        w.terminate();
        emitExit(0);
      },
    };
  }

  const wt = await import("node:worker_threads");
  // Avoid inheriting non-worker-safe flags (e.g. Node 24 `node --test` or `--input-type`).
  const w = new wt.Worker(url, { workerData, execArgv: [] });
  let terminated = false;
  let exited = false;
  let exitCode = 0;
  /** @type {Array<(code: number) => void>} */
  const exitListeners = [];

  w.on("exit", (code) => {
    exited = true;
    exitCode = code | 0;
    for (const fn of exitListeners.slice()) {
      try {
        fn(exitCode);
      } catch {
        // Listener errors must not break worker lifecycle cleanup.
      }
    }
  });

  return {
    postMessage(msg, transfer) {
      w.postMessage(msg, transfer);
    },
    onMessage(handler) {
      w.on("message", (data) => handler(data));
    },
    onError(handler) {
      w.on("error", (err) => handler(err instanceof Error ? err : new Error(String(err))));
      w.on("messageerror", (err) => handler(err instanceof Error ? err : new Error("Worker messageerror")));
    },
    onExit(handler) {
      if (exited) {
        handler(exitCode);
      } else {
        exitListeners.push(handler);
      }
    },
    isTerminated() {
      return terminated || exited;
    },
    async terminate() {
      if (terminated) return;
      terminated = true;
      await w.terminate();
    },
  };
}

/**
 * Resolves the isomorphic worker parent port (Browser Web Worker `self` or Node `parentPort`).
 * @param {string} [scriptName]
 * @returns {Promise<{ isNode: boolean, postMessage: (msg: any, transfer?: any[]) => void, onMessage: (fn: (msg: any) => void) => void, close: () => void }>}
 */
export async function resolveParentPort(scriptName = "worker") {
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
    throw new Error(`${scriptName} must execute inside a Web Worker or Node worker_threads Worker`);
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
 * Allocates and initializes the TLS segment for the current Wasm thread (Engine Main Worker
 * or direct in-thread `shared` host) using `tsfg_web_worker_init(tlsBase)` or `__wasm_init_tls(tlsBase)`.
 * Fails closed if `__wasm_init_tls` is exported without `__tls_size` or if allocation fails.
 *
 * @param {Record<string, any>} exports
 * @param {WebAssembly.Memory | null} [memory]
 * @returns {{ tlsBase: number, tlsSize: number, tlsAlign: number } | null}
 */
export function initMainThreadTls(exports, memory = null) {
  if (!exports || typeof exports !== "object") return null;
  const hasInitTls = typeof exports.__wasm_init_tls === "function";
  const has1ArgWorkerInit =
    typeof exports.tsfg_web_worker_init === "function" &&
    exports.tsfg_web_worker_init.length <= 1;
  const rawTlsSize = readExportU32(exports.__tls_size);
  const rawTlsAlign = readExportU32(exports.__tls_align);

  if (hasInitTls && rawTlsSize === null) {
    throw new Error("Shared Wasm module exports __wasm_init_tls without __tls_size");
  }

  const tlsSize = rawTlsSize ?? 0;
  if (tlsSize === 0 || (!hasInitTls && !has1ArgWorkerInit)) {
    return null;
  }

  if (typeof exports.tsfg_web_alloc !== "function") {
    throw new Error(`Shared Wasm module requires ${tlsSize}-byte TLS allocation but tsfg_web_alloc is missing`);
  }

  const tlsAlign = Math.max(16, rawTlsAlign || 16);
  const tlsBase = exports.tsfg_web_alloc(tlsSize >>> 0, tlsAlign >>> 0) >>> 0;
  if (tlsBase === 0) {
    throw new Error(`Failed to allocate ${tlsSize}-byte TLS block for engine thread`);
  }

  try {
    const mem = memory || (exports.memory instanceof WebAssembly.Memory ? exports.memory : null);
    if (mem) {
      const u8 = new Uint8Array(mem.buffer);
      if (tlsBase + tlsSize > u8.byteLength) {
        throw new RangeError(`TLS allocation [${tlsBase}, ${tlsBase + tlsSize}) exceeds linear memory`);
      }
      u8.fill(0, tlsBase, tlsBase + tlsSize);
    }
    if (has1ArgWorkerInit) {
      exports.tsfg_web_worker_init(tlsBase >>> 0);
    } else if (hasInitTls) {
      exports.__wasm_init_tls(tlsBase >>> 0);
    }
  } catch (err) {
    if (typeof exports.tsfg_web_free === "function") {
      exports.tsfg_web_free(tlsBase >>> 0, tlsSize >>> 0, tlsAlign >>> 0);
    }
    throw err;
  }

  return { tlsBase, tlsSize, tlsAlign };
}

/**
 * Releases a TLS block previously allocated by `initMainThreadTls`. Idempotent.
 *
 * @param {Record<string, any>} exports
 * @param {{ tlsBase: number, tlsSize: number, tlsAlign: number } | null} tlsBlock
 */
export function freeMainThreadTls(exports, tlsBlock) {
  if (!tlsBlock || tlsBlock.tlsBase === 0 || tlsBlock.tlsSize === 0) return;
  const base = tlsBlock.tlsBase >>> 0;
  const size = tlsBlock.tlsSize >>> 0;
  const align = (tlsBlock.tlsAlign || 16) >>> 0;
  tlsBlock.tlsBase = 0;
  if (exports && typeof exports.tsfg_web_free === "function") {
    exports.tsfg_web_free(base, size, align);
  }
}

/**
 * Spawns and coordinates a pool of `job-worker.mjs` parallel wave workers sharing
 * `wasmModule` and `memory` (SAB) with bounded `Atomics.wait` crash/timeout detection
 * and per-worker shadow stack + TLS isolation.
 *
 * Table divergence invariant:
 * Each Job Worker holds its own `WebAssembly.Instance` and static `__indirect_function_table`
 * (WebAssembly tables cannot be shared across threads). `dispatchAndWait` therefore rejects
 * dispatching any dynamic `dylink.0` side-module table slot (`cbTableIdx >= baseTableLength`)
 * that was allocated only on the Engine Main Worker's table.
 *
 * @param {object} options
 * @param {WebAssembly.Module} options.wasmModule
 * @param {WebAssembly.Memory} options.memory
 * @param {Record<string, any>} options.exports
 * @param {number} options.workerCount
 * @param {string | URL} [options.jobWorkerUrl]
 * @param {number} [options.workerStackBytes]
 * @param {number} [options.dispatchTimeoutMs]
 * @param {number} [options.pollMs]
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
    workerStackBytes = DEFAULT_WORKER_STACK_BYTES,
    dispatchTimeoutMs = DEFAULT_DISPATCH_TIMEOUT_MS,
    pollMs = DEFAULT_DISPATCH_POLL_MS,
    entropySeed,
    deterministicClock,
  } = options;

  const count = Math.max(0, workerCount | 0);
  const timeoutMs = typeof dispatchTimeoutMs === "number" && Number.isFinite(dispatchTimeoutMs) && dispatchTimeoutMs > 0
    ? dispatchTimeoutMs
    : DEFAULT_DISPATCH_TIMEOUT_MS;
  const stepPollMs = Math.max(
    1,
    Math.min(
      timeoutMs,
      typeof pollMs === "number" && Number.isFinite(pollMs) && pollMs > 0 ? pollMs : DEFAULT_DISPATCH_POLL_MS,
    ),
  );

  const controlBuffer = new SharedArrayBuffer(JOB_CONTROL_BYTE_LENGTH);
  const ctrl = new Int32Array(controlBuffer);
  let dispatchCount = 0;
  let closed = false;
  let poolAborted = false;

  // Snapshot the static table length before any `dylink.0` side modules grow the main table.
  const baseTableLength = exports.__indirect_function_table instanceof WebAssembly.Table
    ? exports.__indirect_function_table.length
    : null;

  /** @type {Array<{ worker: Awaited<ReturnType<typeof spawnIsomorphicWorker>> | null, stackBase: number, stackSize: number, tlsBase: number, tlsSize: number, tlsAlign: number, dead: boolean }>} */
  const workers = [];

  async function shutdown() {
    if (closed) return;
    closed = true;

    Atomics.store(ctrl, JOB_CONTROL_SLOTS.SHUTDOWN, 1);
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.ABORTED, 1);
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.GENERATION, 1);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.GENERATION);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT);

    await Promise.allSettled(
      workers.map((entry) => (entry.worker ? entry.worker.terminate() : Promise.resolve())),
    );

    if (typeof exports.tsfg_web_free === "function") {
      for (const entry of workers) {
        if (entry.stackBase > 0 && entry.stackSize > 0) {
          exports.tsfg_web_free(entry.stackBase >>> 0, entry.stackSize >>> 0, 16);
          entry.stackBase = 0;
        }
        if (entry.tlsBase > 0 && entry.tlsSize > 0) {
          exports.tsfg_web_free(entry.tlsBase >>> 0, entry.tlsSize >>> 0, entry.tlsAlign >>> 0);
          entry.tlsBase = 0;
        }
      }
    }
    workers.length = 0;
  }

  /**
   * @param {{ dead: boolean }} entry
   */
  function markWorkerDead(entry) {
    if (entry.dead || closed) return;
    entry.dead = true;
    poolAborted = true;
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.ABORTED, 1);
    Atomics.compareExchange(ctrl, JOB_CONTROL_SLOTS.STATUS, 0, -2);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT);
  }

  if (count > 0) {
    if (
      typeof workerStackBytes !== "number" ||
      !Number.isFinite(workerStackBytes) ||
      workerStackBytes < MIN_WORKER_STACK_BYTES
    ) {
      throw new RangeError(
        `workerStackBytes must be a finite number >= ${MIN_WORKER_STACK_BYTES} (got ${String(workerStackBytes)})`,
      );
    }

    const hasStackPointer = exports.__stack_pointer instanceof WebAssembly.Global;
    const hasAlloc = typeof exports.tsfg_web_alloc === "function";
    const hasWorkerInit = typeof exports.tsfg_web_worker_init === "function";
    const hasInitTls = typeof exports.__wasm_init_tls === "function";

    // Fail closed when worker shadow-stack isolation cannot be established.
    if (hasStackPointer && !hasAlloc) {
      throw new Error(
        "Job Worker pool requires tsfg_web_alloc to allocate per-worker shadow stacks for __stack_pointer",
      );
    }
    if (!hasWorkerInit && !(hasStackPointer && hasAlloc)) {
      throw new Error(
        "Job Worker pool requires tsfg_web_worker_init or (__stack_pointer + tsfg_web_alloc) for per-worker stack isolation",
      );
    }

    const rawTlsSize = readExportU32(exports.__tls_size);
    const rawTlsAlign = readExportU32(exports.__tls_align);
    if (hasInitTls && rawTlsSize === null) {
      throw new Error("Shared Wasm module exports __wasm_init_tls without __tls_size");
    }
    const tlsSize = rawTlsSize ?? 0;
    const tlsAlign = Math.max(16, rawTlsAlign || 16);
    if (tlsSize > 0 && (hasInitTls || hasWorkerInit) && !hasAlloc) {
      throw new Error(
        `Job Worker pool requires tsfg_web_alloc to allocate ${tlsSize}-byte TLS blocks`,
      );
    }

    const alignedStackSize = ((workerStackBytes >>> 0) + 15) & ~15;
    const needsStack = hasStackPointer || (hasWorkerInit && exports.tsfg_web_worker_init.length >= 3);

    /** @type {Array<Promise<void>>} */
    const readyPromises = [];

    try {
      for (let slot = 0; slot < count; slot += 1) {
        const entry = {
          worker: /** @type {Awaited<ReturnType<typeof spawnIsomorphicWorker>> | null} */ (null),
          stackBase: 0,
          stackSize: 0,
          tlsBase: 0,
          tlsSize,
          tlsAlign,
          dead: false,
        };
        // Register entry BEFORE allocations so `shutdown()` frees any partial allocation on throw.
        workers.push(entry);

        let workerStackTop = 0;
        if (needsStack && hasAlloc) {
          const stackBase = exports.tsfg_web_alloc(alignedStackSize >>> 0, 16) >>> 0;
          if (stackBase === 0) {
            throw new Error(`Failed to allocate ${alignedStackSize}-byte stack for Job Worker ${slot}`);
          }
          entry.stackBase = stackBase;
          entry.stackSize = alignedStackSize;
          const endAddr = stackBase + alignedStackSize;
          if (endAddr > 0xffffffff) {
            throw new RangeError(`Job Worker ${slot} stack allocation overflows 32-bit address space`);
          }
          workerStackTop = ((stackBase + alignedStackSize) & ~15) >>> 0;
          if ((workerStackTop >>> 0) === 0) {
            throw new Error(`Computed invalid zero workerStackTop for Job Worker ${slot}`);
          }
        }

        if (tlsSize > 0 && (hasInitTls || hasWorkerInit)) {
          const tlsBase = exports.tsfg_web_alloc(tlsSize >>> 0, tlsAlign >>> 0) >>> 0;
          if (tlsBase === 0) {
            throw new Error(`Failed to allocate ${tlsSize}-byte TLS block for Job Worker ${slot}`);
          }
          entry.tlsBase = tlsBase;
          const memU8 = new Uint8Array(memory.buffer);
          if (tlsBase + tlsSize > memU8.byteLength) {
            throw new RangeError(`Job Worker ${slot} TLS allocation exceeds linear memory`);
          }
          memU8.fill(0, tlsBase, tlsBase + tlsSize);
        }

        const worker = await spawnIsomorphicWorker(jobWorkerUrl, {
          tsfgWorkerRole: "job",
          workerSlot: slot,
        });
        entry.worker = worker;

        const readyPromise = new Promise((resolve, reject) => {
          let settled = false;
          worker.onMessage((msg) => {
            if (settled || !msg) return;
            if (msg.type === "ready") {
              settled = true;
              resolve(undefined);
            } else if (msg.type === "error") {
              settled = true;
              markWorkerDead(entry);
              reject(new Error(`Job Worker ${slot} failed: ${msg.message || "unknown error"}`));
            }
          });
          worker.onError((err) => {
            markWorkerDead(entry);
            if (!settled) {
              settled = true;
              reject(err);
            }
          });
          worker.onExit((code) => {
            if (!closed) {
              markWorkerDead(entry);
            }
            if (!settled) {
              settled = true;
              reject(new Error(`Job Worker ${slot} exited before ready (code ${code})`));
            }
          });
        });

        worker.postMessage({
          type: "init",
          workerSlot: slot,
          wasmModule,
          memory,
          controlBuffer,
          workerStackTop: workerStackTop >>> 0,
          tlsBase: entry.tlsBase >>> 0,
          entropySeed,
          deterministicClock,
        });

        readyPromises.push(readyPromise);
      }

      await Promise.all(readyPromises);
    } catch (err) {
      await shutdown();
      throw err;
    }
  }

  /**
   * Synchronously dispatches `taskCount` tasks to the Job Worker pool and waits
   * on the SAB barrier with bounded `Atomics.wait` timeout + worker-abort detection.
   *
   * @param {number} taskCount
   * @param {number} cbTableIdx
   * @param {number} ctxPtr
   * @returns {number}
   */
  function dispatchAndWait(taskCount, cbTableIdx, ctxPtr) {
    const tasks = taskCount >>> 0;
    if (tasks === 0) return 0;
    if (closed || poolAborted || count === 0) {
      return -1;
    }
    if (Atomics.load(ctrl, JOB_CONTROL_SLOTS.ABORTED) !== 0) {
      poolAborted = true;
      return -2;
    }

    const cbIdx = cbTableIdx >>> 0;
    if (baseTableLength !== null && cbIdx >= baseTableLength) {
      // Dynamic `dylink.0` side-module slots live only in the Engine Main Worker's
      // `__indirect_function_table` and cannot be invoked safely across Job Workers.
      return -100;
    }

    Atomics.store(ctrl, JOB_CONTROL_SLOTS.TASK_COUNT, tasks | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.NEXT_TASK, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.CB_TABLE_IDX, cbIdx | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.CTX_PTR, ctxPtr | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.STATUS, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.REMAINING, tasks | 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK, 0);
    Atomics.store(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, count | 0);

    dispatchCount += 1;
    Atomics.add(ctrl, JOB_CONTROL_SLOTS.GENERATION, 1);
    Atomics.notify(ctrl, JOB_CONTROL_SLOTS.GENERATION);

    const deadline = Date.now() + timeoutMs;
    while (true) {
      const left = Atomics.load(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT);
      if (left <= 0) break;
      if (poolAborted || closed || Atomics.load(ctrl, JOB_CONTROL_SLOTS.ABORTED) !== 0) {
        poolAborted = true;
        return -2;
      }
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 0) {
        poolAborted = true;
        Atomics.add(ctrl, JOB_CONTROL_SLOTS.ABORTED, 1);
        Atomics.compareExchange(ctrl, JOB_CONTROL_SLOTS.STATUS, 0, -110);
        return -110;
      }
      const waitMs = Math.min(stepPollMs, remainingMs);
      try {
        Atomics.wait(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, left, waitMs);
      } catch {
        return -1;
      }
    }

    if (Atomics.load(ctrl, JOB_CONTROL_SLOTS.ABORTED) !== 0) {
      poolAborted = true;
      const st = Atomics.load(ctrl, JOB_CONTROL_SLOTS.STATUS) | 0;
      return st !== 0 ? st : -2;
    }

    return Atomics.load(ctrl, JOB_CONTROL_SLOTS.STATUS) | 0;
  }

  function getTelemetry() {
    return {
      workerCount: count,
      dispatchCount,
      tasksExecuted: Atomics.load(ctrl, JOB_CONTROL_SLOTS.TASKS_EXECUTED) >>> 0,
      activeWorkerMask: Atomics.load(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK) >>> 0,
      aborted: poolAborted || Atomics.load(ctrl, JOB_CONTROL_SLOTS.ABORTED) !== 0,
    };
  }

  return {
    controlBuffer,
    workerCount: count,
    baseTableLength,
    dispatchAndWait,
    getTelemetry,
    shutdown,
  };
}
