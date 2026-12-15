// SPDX-License-Identifier: MIT
/**
 * tsfg Web Parallel Wave / Work-Stealing Job Worker.
 * Isomorphic entrypoint for Browser Dedicated Web Workers and Node `worker_threads`.
 *
 * Instantiates the shared `WebAssembly.Module` against the shared `WebAssembly.Memory` (SAB),
 * blocks on `Atomics.wait` over a 64-byte SAB control block, steals tasks via atomic cursor,
 * invokes `cb_table_idx(taskIdx, ctxPtr)` via `__indirect_function_table` (or exported
 * `tsfg_web_worker_invoke`), and signals wave completion via `Atomics.sub` + `Atomics.notify`.
 */

import {
  JOB_CONTROL_SLOTS,
  createHostImports,
} from "./host-imports.mjs";

/**
 * Resolves the isomorphic worker parent port (Browser Web Worker or Node `worker_threads`).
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
    throw new Error("job-worker.mjs must execute inside a Web Worker or Node worker_threads Worker");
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
 * Invokes a single parallel wave task on the worker's instantiated Wasm exports.
 * @param {Record<string, any>} exports
 * @param {number} cbTableIdx
 * @param {number} taskIdx
 * @param {number} ctxPtr
 * @param {number} workerSlot
 * @returns {number}
 */
export function invokeWasmWaveTask(exports, cbTableIdx, taskIdx, ctxPtr, workerSlot) {
  if (typeof exports.tsfg_web_worker_invoke === "function") {
    const rc = exports.tsfg_web_worker_invoke(
      cbTableIdx >>> 0,
      taskIdx >>> 0,
      ctxPtr >>> 0,
      workerSlot >>> 0,
    );
    return typeof rc === "number" ? (rc | 0) : 0;
  }
  const table = /** @type {WebAssembly.Table | undefined} */ (exports.__indirect_function_table);
  if (!table) {
    throw new Error("Shared Wasm module does not export __indirect_function_table or tsfg_web_worker_invoke");
  }
  const fn = table.get(cbTableIdx >>> 0);
  if (typeof fn !== "function") {
    throw new Error(`__indirect_function_table slot ${cbTableIdx} is not callable`);
  }
  const arity = fn.length;
  const ret = arity >= 3
    ? fn(taskIdx >>> 0, ctxPtr >>> 0, workerSlot >>> 0)
    : arity === 2
      ? fn(taskIdx >>> 0, ctxPtr >>> 0)
      : arity === 1
        ? fn(taskIdx >>> 0)
        : fn();
  return typeof ret === "number" ? (ret | 0) : 0;
}

/**
 * Runs the blocking `Atomics.wait` work-stealing loop over `ctrl` until `SHUTDOWN` is signaled.
 * @param {Int32Array} ctrl
 * @param {Record<string, any>} exports
 * @param {number} workerSlot
 * @param {number} [initialGen]
 */
export function runJobWorkerLoop(ctrl, exports, workerSlot, initialGen = 0) {
  let seenGen = initialGen | 0;
  const slotBit = 1 << (workerSlot & 31);

  while (true) {
    if (Atomics.load(ctrl, JOB_CONTROL_SLOTS.SHUTDOWN) !== 0) {
      break;
    }
    const curGen = Atomics.load(ctrl, JOB_CONTROL_SLOTS.GENERATION);
    if (curGen === seenGen) {
      Atomics.wait(ctrl, JOB_CONTROL_SLOTS.GENERATION, seenGen);
      continue;
    }
    seenGen = curGen;
    if (Atomics.load(ctrl, JOB_CONTROL_SLOTS.SHUTDOWN) !== 0) {
      break;
    }

    const taskCount = Atomics.load(ctrl, JOB_CONTROL_SLOTS.TASK_COUNT) >>> 0;
    const cbTableIdx = Atomics.load(ctrl, JOB_CONTROL_SLOTS.CB_TABLE_IDX) >>> 0;
    const ctxPtr = Atomics.load(ctrl, JOB_CONTROL_SLOTS.CTX_PTR) >>> 0;

    try {
      while (true) {
        const rawIdx = Atomics.add(ctrl, JOB_CONTROL_SLOTS.NEXT_TASK, 1);
        if (rawIdx < 0 || rawIdx >= taskCount) {
          break;
        }
        let rc = 0;
        try {
          rc = invokeWasmWaveTask(exports, cbTableIdx, rawIdx >>> 0, ctxPtr, workerSlot);
        } catch (_err) {
          rc = -1;
        }
        if (rc !== 0) {
          Atomics.compareExchange(ctrl, JOB_CONTROL_SLOTS.STATUS, 0, rc | 0);
        }
        Atomics.add(ctrl, JOB_CONTROL_SLOTS.TASKS_EXECUTED, 1);
        Atomics.or(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK, slotBit);
        const prevRem = Atomics.sub(ctrl, JOB_CONTROL_SLOTS.REMAINING, 1);
        if (prevRem === 1) {
          Atomics.notify(ctrl, JOB_CONTROL_SLOTS.REMAINING, 1);
        }
      }
    } finally {
      const prevWorkersLeft = Atomics.sub(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, 1);
      if (prevWorkersLeft === 1) {
        Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT, 1);
      }
    }
  }
}

/**
 * Starts the Job Worker message listener and waits for the `init` payload from Engine Main Worker.
 */
export async function startJobWorker() {
  const port = await resolveParentPort();

  port.onMessage(async (msg) => {
    if (!msg || msg.type !== "init") return;

    const workerSlot = (msg.workerSlot ?? 0) >>> 0;
    try {
      const { wasmModule, memory, controlBuffer, workerStackTop = 0, tlsBase = 0 } = msg;
      if (!(wasmModule instanceof WebAssembly.Module)) {
        throw new TypeError("job-worker init requires a WebAssembly.Module");
      }
      if (!(memory instanceof WebAssembly.Memory)) {
        throw new TypeError("job-worker init requires a shared WebAssembly.Memory");
      }
      if (!(controlBuffer instanceof SharedArrayBuffer)) {
        throw new TypeError("job-worker init requires a SharedArrayBuffer controlBuffer");
      }

      const { imports, hostState } = createHostImports({
        threading: "shared",
        memory,
        entropySeed: msg.entropySeed,
        deterministicClock: msg.deterministicClock,
      });

      const instance = await WebAssembly.instantiate(wasmModule, imports);
      hostState.attachInstance(instance);
      const exports = /** @type {Record<string, any>} */ (instance.exports);

      // Initialize dedicated per-worker linear stack & TLS so parallel workers never clobber stacks.
      if (typeof exports.tsfg_web_worker_init === "function") {
        exports.tsfg_web_worker_init(workerSlot >>> 0, workerStackTop >>> 0, tlsBase >>> 0);
      } else {
        if (workerStackTop > 0 && exports.__stack_pointer instanceof WebAssembly.Global) {
          exports.__stack_pointer.value = workerStackTop | 0;
        }
        if (tlsBase > 0 && typeof exports.__wasm_init_tls === "function") {
          exports.__wasm_init_tls(tlsBase >>> 0);
        }
      }

      const ctrl = new Int32Array(controlBuffer);
      // Snapshot generation BEFORE signaling ready so Wave 1 can never be missed.
      const initialGen = Atomics.load(ctrl, JOB_CONTROL_SLOTS.GENERATION);
      Atomics.add(ctrl, JOB_CONTROL_SLOTS.WORKERS_READY, 1);
      Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_READY);
      port.postMessage({ type: "ready", workerSlot });

      // Block in work-stealing loop until coordinator signals SHUTDOWN.
      runJobWorkerLoop(ctrl, exports, workerSlot, initialGen);
      port.postMessage({ type: "stopped", workerSlot });
      port.close();
    } catch (err) {
      const e = /** @type {Error} */ (err);
      port.postMessage({
        type: "error",
        workerSlot,
        message: e?.message || String(err),
        stack: e?.stack || "",
      });
      port.close();
    }
  });
}

/**
 * Auto-start only when loaded directly as a Worker entrypoint (Browser or Node worker_threads).
 */
async function maybeAutoStart() {
  if (typeof self !== "undefined" && typeof self.postMessage === "function") {
    const href = typeof self.location !== "undefined" ? self.location?.href : "";
    if (!href || href === import.meta.url || href.endsWith("/job-worker.mjs")) {
      await startJobWorker();
    }
    return;
  }
  if (typeof process !== "undefined" && process.versions?.node) {
    const wt = await import("node:worker_threads");
    if (!wt.isMainThread && (!wt.workerData?.tsfgWorkerRole || wt.workerData.tsfgWorkerRole === "job")) {
      await startJobWorker();
    }
  }
}

void maybeAutoStart();
