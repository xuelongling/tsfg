// SPDX-License-Identifier: MIT
// Unified VM & AOT Debug Session Coordinator and Chrome Trace Profiler.
import { existsSync, statSync } from 'node:fs';
import { runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { lineToOffset, offsetToLineCol } from './tbc-disasm.mjs';
import { InteractiveVmSession } from './debug-session.mjs';

/**
 * Unified VM & AOT Source-Mapped Debugger Session.
 * Supports direct callback step tracking, batch `runLiveVmSession`, live interactive
 * `startInteractiveSession` (for DAP `next`/`stepIn`/`stepOut`/`continue`/`evaluate`),
 * and Windows `.pdb` AOT symbol verification.
 */
export class UnifiedDebugSession {
  constructor(sourceMap = new Map()) {
    this.sourceMap = sourceMap;
    this.breakpoints = new Set();
    this.pausedEvents = [];
  }

  setBreakpoint(file, line) {
    this.breakpoints.add(`${file}:${line}`);
  }

  clearBreakpoint(file, line) {
    this.breakpoints.delete(`${file}:${line}`);
  }

  onStep({ tier, functionName, pc, locals, callStack }) {
    const loc = this.sourceMap.get(pc);
    if (!loc) return null;
    const key = `${loc.file}:${loc.line}`;
    if (!this.breakpoints.has(key)) return null;
    const frame = {
      tier,
      functionName,
      file: loc.file,
      line: loc.line,
      pc,
      locals: { ...locals },
      callStack: [...callStack],
    };
    this.pausedEvents.push(frame);
    return frame;
  }

  /**
   * Compile `.ts` into verified `TSFGR05B` bytecode, capture real Win32 QPC trace & reference
   * outcome via `tsfg-vm.exe`, and launch a LIVE interactive stepping session (`InteractiveVmSession`).
   */
  async startInteractiveSession(sourceOrPath, opts = {}) {
    const isFile = Boolean(opts.isFile);
    const file = opts.file ?? (isFile ? sourceOrPath : '/src/main.ts');
    const sourceText = opts.sourceText ?? (isFile ? null : sourceOrPath);
    const entry = opts.entry ?? 'main';

    const { compiled, result } = await runTsOnR05ZigVm(sourceOrPath, {
      ...opts,
      entry,
      profileTrace: opts.profileTrace ?? true,
    });

    const session = new InteractiveVmSession({
      file,
      sourceText,
      compiled,
      entry,
      args: opts.args ?? [],
      fuel: opts.fuel ?? 100_000,
      vmVerification: result,
    });
    return { compiled, vmResult: result, trace: result.trace ?? null, session };
  }

  async runLiveVmSession(sourceOrPath, opts = {}) {
    const file = opts.file ?? (opts.isFile ? sourceOrPath : '/src/main.ts');
    const sourceText = opts.sourceText ?? (opts.isFile ? null : sourceOrPath);
    /** @type {any} */
    const vmOpts = {
      ...opts,
      profileTrace: opts.profileTrace ?? true,
    };
    if (opts.breakpointLine !== undefined && sourceText) {
      vmOpts.breakpointOffset = lineToOffset(sourceText, opts.breakpointLine);
    } else if (opts.breakpointPc === undefined && opts.breakpointOffset === undefined && !opts.debugStep) {
      vmOpts.breakpointPc = 0;
    }

    const { compiled, result } = await runTsOnR05ZigVm(sourceOrPath, vmOpts);
    const pauses = [];
    for (const p of result.debugPauses ?? []) {
      const lc = sourceText ? offsetToLineCol(sourceText, p.sourceStart ?? 0) : { line: 1, col: 1 };
      const localsObj = {};
      for (const l of p.locals ?? []) {
        localsObj[`r${l.reg}`] = l.i32;
      }
      const frame = {
        tier: 'bytecode',
        functionName: opts.entry ?? 'main',
        file,
        line: lc.line,
        column: lc.col,
        pc: p.pc,
        depth: p.depth,
        locals: localsObj,
        callStack: [opts.entry ?? 'main'],
      };
      this.pausedEvents.push(frame);
      pauses.push(frame);
    }
    return { compiled, result, pauses, trace: result.trace ?? null };
  }

  verifyAotPdb(aotArtifact) {
    const pdb = aotArtifact?.pdbPath;
    if (!pdb || !existsSync(pdb)) {
      return { ok: false, reason: 'missing_pdb' };
    }
    const size = statSync(pdb).size;
    return { ok: size > 0, pdbPath: pdb, pdbBytes: size, targetPath: aotArtifact.outPath };
  }
}

export class TsfgTraceProfiler {
  constructor() {
    this.events = [];
    this.seq = 0;
  }

  record(category, name, durationUs, args = {}, tid = 1) {
    const ts = this.seq * 100;
    this.seq += 1;
    this.events.push({
      cat: category,
      name,
      ph: 'X',
      pid: 1,
      tid,
      ts,
      dur: durationUs,
      args,
    });
  }

  ingestChromeTrace(traceInput) {
    const parsed = typeof traceInput === 'string' ? JSON.parse(traceInput) : traceInput;
    const list = Array.isArray(parsed?.traceEvents) ? parsed.traceEvents : [];
    for (const ev of list) {
      this.events.push(ev);
    }
    return list.length;
  }

  summary() {
    const byCategory = {};
    for (const ev of this.events) {
      byCategory[ev.cat] = (byCategory[ev.cat] ?? 0) + 1;
    }
    return { totalEvents: this.events.length, byCategory };
  }

  toChromeTraceJson() {
    return JSON.stringify({ traceEvents: this.events });
  }
}
