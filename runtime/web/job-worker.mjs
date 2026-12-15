// SPDX-License-Identifier: MIT
/**
 * tsfg Web Parallel Wave / Work-Stealing Job Worker.
 * Isomorphic entrypoint for Browser Dedicated Web Workers and Node `worker_threads`.
 *
 * Instantiates the shared `WebAssembly.Module` against the shared `WebAssembly.Memory` (SAB),
 * initializes per-worker linear shadow stack (`__stack_pointer`) and TLS (`tsfg_web_worker_init` /
 * `__wasm_init_tls`), blocks on `Atomics.wait` over a 64-byte SAB control block, steals tasks via
 * atomic cursor, restores `__stack_pointer` in `finally` after every task (even on Wasm trap),
 * rejects unpropagated dynamic `dylink.0` table slots, and signals wave completion / abort.
 */

import {
  JOB_CONTROL_SLOTS,
  createHostImports,
} from "./host-imports.mjs";
import { resolveParentPort } from "./worker-pool.mjs";

/**
 * Reads an unsigned 32-bit Wasm global export (or numeric mock), returning `null` if absent.
 * @param {any} exp
 * @returns {number | null}
 */
function readExportU32(exp) {
  if (exp && typeof exp.value === "number") return exp.value >>> 0;
  if (typeof exp === "number") return exp >>> 0;
  return null;
}

/**
 * Invokes a single parallel wave task on the worker's instantiated Wasm exports.
 * Guards against `dylink.0` table divergence by rejecting table indices outside this
 * worker's static `__indirect_function_table`.
 *
 * @param {Record<string, any>} exports
 * @param {number} cbTableIdx
 * @param {number} taskIdx
 * @param {number} ctxPtr
 * @param {number} workerSlot
 * @returns {number}
 */
export function invokeWasmWaveTask(exports, cbTableIdx, taskIdx, ctxPtr, workerSlot) {
  const idx = cbTableIdx >>> 0;
  const table = exports.__indirect_function_table instanceof WebAssembly.Table
    ? exports.__indirect_function_table
    : null;
  if (table && idx >= table.length) {
    throw new RangeError(
      `Job Worker cannot invoke unpropagated dynamic table slot ${idx} (static table length ${table.length})`,
    );
  }
  if (typeof exports.tsfg_web_worker_invoke === "function") {
    const rc = exports.tsfg_web_worker_invoke(
      idx,
      taskIdx >>> 0,
      ctxPtr >>> 0,
      workerSlot >>> 0,
    );
    return typeof rc === "number" ? (rc | 0) : 0;
  }
  if (!table) {
    throw new Error("Shared Wasm module does not export __indirect_function_table or tsfg_web_worker_invoke");
  }
  const fn = table.get(idx);
  if (typeof fn !== "function") {
    throw new Error(`__indirect_function_table slot ${idx} is not callable`);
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
 * Restores `exports.__stack_pointer.value = baseSp` in `finally` around every task so a Wasm trap
 * never leaks shadow-stack space into adjacent linear heap memory.
 *
 * @param {Int32Array} ctrl
 * @param {Record<string, any>} exports
 * @param {number} workerSlot
 * @param {number} [initialGen]
 * @param {number} [baseSpArg]
 */
export function runJobWorkerLoop(ctrl, exports, workerSlot, initialGen = 0, baseSpArg = undefined) {
  let seenGen = initialGen | 0;
  const slotBit = 1 << (workerSlot & 31);
  const hasStackPointer = exports.__stack_pointer instanceof WebAssembly.Global;
  const baseSp = hasStackPointer
    ? (baseSpArg !== undefined ? (baseSpArg | 0) : (exports.__stack_pointer.value | 0))
    : 0;

  while (true) {
    if (Atomics.load(ctrl, JOB_CONTROL_SLOTS.SHUTDOWN) !== 0) {
      break;
    }
    const curGen = Atomics.load(ctrl, JOB_CONTROL_SLOTS.GENERATION);
    if (curGen === seenGen) {
      try {
        Atomics.wait(ctrl, JOB_CONTROL_SLOTS.GENERATION, seenGen);
      } catch {
        break;
      }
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
        } finally {
          if (hasStackPointer) {
            exports.__stack_pointer.value = baseSp;
          }
        }
        if (rc !== 0) {
          Atomics.compareExchange(ctrl, JOB_CONTROL_SLOTS.STATUS, 0, rc | 0);
        }
        Atomics.add(ctrl, JOB_CONTROL_SLOTS.TASKS_EXECUTED, 1);
        Atomics.or(ctrl, JOB_CONTROL_SLOTS.ACTIVE_WORKER_MASK, slotBit);
        Atomics.sub(ctrl, JOB_CONTROL_SLOTS.REMAINING, 1);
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
  const port = await resolveParentPort("job-worker.mjs");
  let initialized = false;

  port.onMessage(async (msg) => {
    if (!msg || msg.type !== "init") return;
    if (initialized) return;
    initialized = true;

    const workerSlot = (msg.workerSlot ?? 0) >>> 0;
    /** @type {Int32Array | null} */
    let ctrl = null;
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
      ctrl = new Int32Array(controlBuffer);

      const { imports, hostState } = createHostImports({
        threading: "shared",
        memory,
        entropySeed: msg.entropySeed,
        deterministicClock: msg.deterministicClock,
      });

      const instance = await WebAssembly.instantiate(wasmModule, imports);
      hostState.attachInstance(instance);
      const exports = /** @type {Record<string, any>} */ (instance.exports);

      // 1. Set per-worker shadow stack pointer unconditionally BEFORE invoking any Wasm init export.
      const hasStackPointer = exports.__stack_pointer instanceof WebAssembly.Global;
      const stackTopU32 = workerStackTop >>> 0;
      if (hasStackPointer && stackTopU32 === 0) {
        throw new Error(`Job Worker ${workerSlot} requires non-zero workerStackTop for __stack_pointer`);
      }
      const baseSp = hasStackPointer ? (stackTopU32 | 0) : 0;
      if (hasStackPointer) {
        exports.__stack_pointer.value = baseSp;
      }

      // 2. Initialize per-worker TLS via `tsfg_web_worker_init(tlsBase)` or `__wasm_init_tls(tlsBase)`.
      const hasInitTls = typeof exports.__wasm_init_tls === "function";
      const hasWorkerInit = typeof exports.tsfg_web_worker_init === "function";
      const rawTlsSize = readExportU32(exports.__tls_size);
      if (hasInitTls && rawTlsSize === null) {
        throw new Error("Shared Wasm module exports __wasm_init_tls without __tls_size");
      }
      const tlsBaseU32 = tlsBase >>> 0;
      if (rawTlsSize !== null && rawTlsSize > 0 && (hasInitTls || hasWorkerInit) && tlsBaseU32 === 0) {
        throw new Error(`Job Worker ${workerSlot} requires non-zero tlsBase for ${rawTlsSize}-byte TLS`);
      }
      if (hasWorkerInit) {
        if (exports.tsfg_web_worker_init.length >= 3) {
          exports.tsfg_web_worker_init(workerSlot >>> 0, stackTopU32, tlsBaseU32);
        } else {
          exports.tsfg_web_worker_init(tlsBaseU32);
        }
      } else if (tlsBaseU32 > 0 && hasInitTls) {
        exports.__wasm_init_tls(tlsBaseU32);
      }

      // Re-assert base shadow stack pointer after TLS init in case init touched the stack.
      if (hasStackPointer) {
        exports.__stack_pointer.value = baseSp;
      }

      // Snapshot generation BEFORE signaling ready so Wave 1 can never be missed.
      const initialGen = Atomics.load(ctrl, JOB_CONTROL_SLOTS.GENERATION);
      Atomics.add(ctrl, JOB_CONTROL_SLOTS.WORKERS_READY, 1);
      Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_READY);
      port.postMessage({ type: "ready", workerSlot });

      // Block in work-stealing loop until coordinator signals SHUTDOWN.
      runJobWorkerLoop(ctrl, exports, workerSlot, initialGen, baseSp);
      port.postMessage({ type: "stopped", workerSlot });
    } catch (err) {
      if (ctrl) {
        Atomics.add(ctrl, JOB_CONTROL_SLOTS.ABORTED, 1);
        Atomics.compareExchange(ctrl, JOB_CONTROL_SLOTS.STATUS, 0, -2);
        Atomics.notify(ctrl, JOB_CONTROL_SLOTS.WORKERS_LEFT);
      }
      const e = /** @type {Error} */ (err);
      port.postMessage({
        type: "error",
        workerSlot,
        message: e?.message || String(err),
        stack: e?.stack || "",
      });
    } finally {
      port.close();
    }
  });
}

/**
 * Auto-start ONLY when explicitly spawned as a Job Worker entrypoint.
 */
async function maybeAutoStart() {
  if (typeof self !== "undefined" && typeof self.postMessage === "function" && typeof self.document === "undefined") {
    const href = typeof self.location !== "undefined" ? self.location?.href : "";
    if (!href || href === import.meta.url || href.endsWith("/job-worker.mjs")) {
      await startJobWorker();
    }
    return;
  }
  if (typeof process !== "undefined" && process.versions?.node) {
    const wt = await import("node:worker_threads");
    if (!wt.isMainThread && wt.workerData?.tsfgWorkerRole === "job") {
      await startJobWorker();
    }
  }
}

void maybeAutoStart();
