// SPDX-License-Identifier: MIT
// Live Interactive R05 Bytecode VM Debugger Session (Breakpoints, Stepping, Stack & Variables).
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { inspectTbcBytecode, offsetToLineCol } from './tbc-disasm.mjs';
import {
  evaluateFrameExpression,
  formatTypedVal,
  parseCliArgToken,
  tvUndef,
} from './vm-values.mjs';
import { stepVmInstruction } from './vm-step-ops.mjs';

/**
 * Live Interactive R05 Bytecode Debugger Session.
 * Executes verified `TSFGR05B` bytecode interactively on-demand for `next`, `stepIn`, `stepOut`,
 * `continue`, dynamic `setBreakpoints`, multi-frame `stackTrace`, per-frame `scopes`/`variables`,
 * and live expression `evaluate`, cross-verified against live `tsfg-vm.exe` + Win32 QPC trace.
 */
export class InteractiveVmSession {
  constructor({ file, sourceText, compiled, entry, args = [], fuel = 100_000, vmVerification = null, hostCapabilities = null, additionalSources = null }) {
    this.file = file;
    this.sourceText = sourceText ?? '';
    this.compiled = compiled;
    this.decoded = inspectTbcBytecode(compiled.bytes);
    this.entry = entry;
    this.entryFnIdx = compiled.exportsByName.get(entry);
    if (this.entryFnIdx === undefined) {
      throw new TypeError(`r12-dap-entry: exported function '${entry}' not found`);
    }
    this.entryArgs = args.map(parseCliArgToken);
    this.fuelBudget = fuel;
    this.fuelRemaining = fuel;
    this.fuelConsumed = 0;
    this.instructionsExecuted = 0;
    this.vmVerification = vmVerification;
    this.trace = vmVerification?.trace ?? null;
    this.hostCapabilities = hostCapabilities instanceof Map ? hostCapabilities : new Map();

    this.sourcesByPath = new Map();
    this.sourcesByPath.set(this._normFile(this.file), this.sourceText);
    if (additionalSources instanceof Map) {
      for (const [sp, txt] of additionalSources.entries()) {
        this.sourcesByPath.set(this._normFile(sp), txt);
      }
    } else if (additionalSources && typeof additionalSources === 'object') {
      for (const [sp, txt] of Object.entries(additionalSources)) {
        this.sourcesByPath.set(this._normFile(sp), txt);
      }
    }

    const resolveSourceFile = (rawPath) => {
      if (!rawPath) return this.file;
      const normRaw = String(rawPath).replaceAll('\\', '/');
      if (normRaw === '/src/main.ts' || path.basename(normRaw) === path.basename(String(this.file ?? ''))) {
        return this.file;
      }
      if (normRaw.startsWith('/src/') && this.file && !String(this.file).startsWith('/src/')) {
        const candidate = path.resolve(path.dirname(this.file), normRaw.slice(5));
        if (existsSync(candidate)) {
          const normCand = this._normFile(candidate);
          if (!this.sourcesByPath.has(normCand)) {
            try {
              this.sourcesByPath.set(normCand, readFileSync(candidate, 'utf8'));
            } catch {
              // ignore unreadable auxiliary source
            }
          }
          return candidate;
        }
      }
      return rawPath;
    };

    this.fnMeta = this.decoded.functions.map((f, idx) => {
      let name = f.name ?? `fn_${idx}`;
      let paramNames = [];
      let sourceFile = this.file;
      for (const [expName, expIdx] of compiled.exportsByName.entries()) {
        if (expIdx === idx) name = expName;
      }
      const hirFn = (compiled.hir?.functions ?? []).find(
        (hf) => hf.id?.replace(/^sha256:/, '') === f.fnIdHex || hf.name === name,
      );
      if (hirFn) {
        if (hirFn.name) name = hirFn.name;
        paramNames = (hirFn.parameters ?? hirFn.params ?? []).map((p) => p.name);
        const rawSrc = hirFn.sourcePath ?? hirFn.sourceFile ?? hirFn.file ?? hirFn.modulePath ?? null;
        if (rawSrc) sourceFile = resolveSourceFile(rawSrc);
      }
      return { fnIdx: idx, name, paramNames, sourceFile };
    });

    this.globals = Array.from({ length: this.decoded.globalCount }, () => tvUndef());
    this.globalInit = Array.from({ length: this.decoded.globalCount }, () => false);
    this.typeTableById = new Map((this.decoded.typeTable ?? []).map((t) => [t.numericTypeId, t]));
    this.heap = {
      nextObjId: 1,
      nextArrId: 1,
      nextSpanId: 1,
      nextClosureId: 1,
      nextMapId: 1,
      nextSetId: 1,
      objects: new Map(),
      arrays: new Map(),
      spans: new Map(),
      closures: new Map(),
      maps: new Map(),
      sets: new Map(),
    };
    this.excActive = false;
    this.excVal = tvUndef();
    this.callStack = [];
    this.state = 'ready';
    this.trapCode = null;
    this.returnValue = tvUndef();
    this.breakpointsByFile = new Map();
    this.nextFrameSeq = 1;
    this.stepHistoryCount = 0;
  }

  _normFile(f) {
    return String(f ?? '').replaceAll('\\', '/').toLowerCase();
  }

  _sourceTextForFile(filePath) {
    return this.sourcesByPath.get(this._normFile(filePath)) ?? this.sourceText;
  }

  setBreakpointsForFile(filePath, lines) {
    const key = this._normFile(filePath);
    const lineSet = new Set(lines.map((l) => Number(l)).filter((l) => Number.isFinite(l) && l > 0));
    this.breakpointsByFile.set(key, lineSet);
    return [...lineSet].sort((a, b) => a - b);
  }

  _isBreakpointLine(line, sourceFile = this.file) {
    const set = this.breakpointsByFile.get(this._normFile(sourceFile));
    return Boolean(set && set.has(line));
  }

  _currentFrame() {
    return this.callStack.length > 0 ? this.callStack[this.callStack.length - 1] : null;
  }

  _frameLineCol(frame) {
    if (!frame) return { line: 1, col: 1 };
    const fn = this.decoded.functions[frame.fnIdx];
    const srcText = this._sourceTextForFile(frame.sourceFile);
    const ins = fn.instructions[Math.min(frame.pc, fn.instructions.length - 1)];
    if (!ins || !srcText) return { line: 1, col: 1 };
    if (ins.span.start === 0 && ins.span.end <= 1) {
      for (let p = frame.pc; p < fn.instructions.length; p++) {
        const sp = fn.instructions[p].span;
        if (sp.start > 0 || sp.end > 1) return offsetToLineCol(srcText, sp.start);
      }
    }
    return offsetToLineCol(srcText, ins.span.start);
  }

  _pushFrame(fnIdx, argVals, returnDstReg = null) {
    const fn = this.decoded.functions[fnIdx];
    const meta = this.fnMeta[fnIdx];
    const regs = Array.from({ length: fn.regCount }, () => tvUndef());
    for (let i = 0; i < Math.min(argVals.length, fn.paramCount); i++) {
      regs[i] = argVals[i];
    }
    const frame = {
      frameId: this.nextFrameSeq++,
      fnIdx,
      functionName: meta.name,
      paramNames: meta.paramNames,
      sourceFile: meta.sourceFile ?? this.file,
      pc: 0,
      regs,
      returnDstReg,
      localVarBindings: new Map(),
    };
    for (let i = 0; i < meta.paramNames.length && i < fn.paramCount; i++) {
      frame.localVarBindings.set(meta.paramNames[i], i);
    }
    this.callStack.push(frame);
    return frame;
  }

  _discoverAssignedVarName(span, sourceFile = this.file) {
    const srcText = this._sourceTextForFile(sourceFile);
    if (!srcText || !span || (span.start === 0 && span.end <= 1)) return null;
    const lc = offsetToLineCol(srcText, span.start);
    const lineText = srcText.split(/\r?\n/)[lc.line - 1] ?? '';
    const decl = lineText.match(/\b(?:const|let|var)\s+([A-Za-z_]\w*)\b/);
    if (decl) return decl[1];
    const assign = lineText.match(/^\s*([A-Za-z_]\w*)\s*=/);
    if (assign) return assign[1];
    return null;
  }

  _recordDstVarBinding(frame, dstReg, span) {
    if (dstReg < frame.paramNames.length) return;
    const varName = this._discoverAssignedVarName(span, frame.sourceFile);
    if (varName && !frame.paramNames.includes(varName)) {
      frame.localVarBindings.set(varName, dstReg);
    }
  }

  _trap(code) {
    this.state = 'trapped';
    this.trapCode = code;
    return { status: 'trapped', code };
  }

  _raiseException(payloadVal) {
    this.excActive = true;
    this.excVal = payloadVal;
    while (this.callStack.length > 0) {
      const frame = this._currentFrame();
      const fn = this.decoded.functions[frame.fnIdx];
      const curPc = frame.pc;
      const handler = fn.handlers.find((h) => curPc >= h.tryStart && curPc < h.tryEnd);
      if (handler) {
        frame.pc = handler.handlerPc;
        return { status: 'ok' };
      }
      this.callStack.pop();
    }
    this.state = 'exception';
    return { status: 'exception', value: payloadVal };
  }

  /** Execute exactly ONE live bytecode instruction on the top call frame. */
  stepInstruction() {
    return stepVmInstruction(this);
  }

  _runInitFunctions() {
    const initIndices = this.compiled.initFnIndices?.length > 0
      ? this.compiled.initFnIndices.filter((i) => i !== this.entryFnIdx)
      : this.compiled.initFnIndex !== null && this.compiled.initFnIndex !== undefined && this.compiled.initFnIndex !== this.entryFnIdx
        ? [this.compiled.initFnIndex]
        : [];
    for (const initIdx of initIndices) {
      this._pushFrame(initIdx, [], null);
      while (this.callStack.length > 0) {
        const st = this.stepInstruction();
        if (st.status === 'trapped' || st.status === 'exception') {
          return st;
        }
        if (st.status !== 'ok') break;
      }
    }
    this.state = 'ready';
    return { status: 'ok' };
  }

  /** Start live execution: runs module initializers, enters `entry`, stops on entry or first breakpoint. */
  start({ stopOnEntry = false } = {}) {
    const initRes = this._runInitFunctions();
    if (initRes.status === 'trapped' || initRes.status === 'exception') {
      return {
        stopped: false,
        reason: initRes.status,
        returnValue: initRes.status === 'exception' ? this.excVal : this.returnValue,
        trapCode: this.trapCode,
      };
    }
    this._pushFrame(this.entryFnIdx, this.entryArgs, null);
    this.state = 'paused';
    const f0 = this._currentFrame();
    if (f0 && this.decoded.functions[f0.fnIdx].instructions[f0.pc]?.op === 'fuel') {
      const fst = this.stepInstruction();
      if (fst.status !== 'ok') {
        return { stopped: false, reason: fst.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
    }
    if (stopOnEntry) {
      return this._pauseResult('entry');
    }
    const cur = this._currentFrame();
    const line = this._frameLineCol(cur).line;
    if (cur && this._isBreakpointLine(line, cur.sourceFile)) {
      return this._pauseResult('breakpoint');
    }
    return this.continueRun();
  }

  _pauseResult(reason) {
    this.state = 'paused';
    this.stepHistoryCount += 1;
    const top = this._currentFrame();
    const lc = this._frameLineCol(top);
    return {
      stopped: true,
      reason,
      line: lc.line,
      column: lc.col,
      pc: top?.pc ?? 0,
      functionName: top?.functionName ?? this.entry,
      depth: this.callStack.length,
    };
  }

  /** Continue live VM execution forward until hitting a dynamic breakpoint or termination. */
  continueRun() {
    if (this.state === 'terminated' || this.state === 'trapped' || this.state === 'exception') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;
    let leftStartLine = false;
    let lastLine = startLine;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curLine = this._frameLineCol(cur).line;
      if (curLine !== startLine || cur.frameId !== startFrame?.frameId) {
        leftStartLine = true;
      }
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;
      if (leftStartLine && enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `next` (step over): execute to the next source line in the current frame (or return to caller). */
  stepOver() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;
    let lastLine = startLine;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curLine = this._frameLineCol(cur).line;
      const curDepth = this.callStack.length;
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;

      if (curDepth < startDepth) {
        return this._pauseResult('step');
      }
      if (curDepth === startDepth && curLine !== startLine) {
        return this._pauseResult('step');
      }
      if (curDepth > startDepth && enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `stepIn`: enter any callee frame on the current statement, or advance to next source line. */
  stepIn() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    const startLine = this._frameLineCol(startFrame).line;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      const curDepth = this.callStack.length;
      if (curDepth > startDepth) {
        if (this.decoded.functions[cur.fnIdx].instructions[cur.pc]?.op === 'fuel') {
          this.stepInstruction();
        }
        return this._pauseResult('step');
      }
      const curLine = this._frameLineCol(cur).line;
      if (curDepth < startDepth || curLine !== startLine) {
        return this._pauseResult('step');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Live `stepOut`: execute until returning from the current frame back to its caller (or hitting a breakpoint). */
  stepOut() {
    if (this.state !== 'paused') {
      return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
    }
    const startDepth = this.callStack.length;
    const startFrame = this._currentFrame();
    let lastLine = this._frameLineCol(startFrame).line;
    let lastFrameId = startFrame?.frameId ?? -1;

    while (this.callStack.length > 0) {
      const st = this.stepInstruction();
      if (st.status !== 'ok') {
        return { stopped: false, reason: st.status, returnValue: this.returnValue, trapCode: this.trapCode };
      }
      const cur = this._currentFrame();
      if (!cur) break;
      if (this.callStack.length < startDepth) {
        return this._pauseResult('step');
      }
      const curLine = this._frameLineCol(cur).line;
      const enteredNewLine = curLine !== lastLine || cur.frameId !== lastFrameId;
      lastLine = curLine;
      lastFrameId = cur.frameId;
      if (enteredNewLine && this._isBreakpointLine(curLine, cur.sourceFile)) {
        return this._pauseResult('breakpoint');
      }
    }
    this.state = 'terminated';
    return { stopped: false, reason: 'terminated', returnValue: this.returnValue };
  }

  /** Return full live multi-frame stack trace (innermost frame first, id=1..N). */
  getStackTrace() {
    if (this.state !== 'paused') return [];
    const frames = [];
    for (let i = this.callStack.length - 1; i >= 0; i--) {
      const f = this.callStack[i];
      const lc = this._frameLineCol(f);
      frames.push({
        id: this.callStack.length - i,
        name: f.functionName,
        source: { name: f.sourceFile, path: f.sourceFile },
        line: lc.line,
        column: lc.col,
        pc: f.pc,
        fnIdx: f.fnIdx,
      });
    }
    return frames;
  }

  _frameByStackId(frameId) {
    if (this.callStack.length === 0) return null;
    const id = Number(frameId) || 1;
    const idx = this.callStack.length - id;
    if (idx < 0 || idx >= this.callStack.length) return this._currentFrame();
    return this.callStack[idx];
  }

  getScopes(frameId = 1) {
    const id = Number(frameId) || 1;
    return [
      { name: 'Locals', variablesReference: id * 10 + 1, expensive: false },
      { name: 'Registers', variablesReference: id * 10 + 2, expensive: false },
      { name: 'Globals', variablesReference: id * 10 + 3, expensive: false },
      { name: 'VM State', variablesReference: id * 10 + 4, expensive: false },
    ];
  }

  getVariables(variablesReference) {
    const ref = Number(variablesReference) || 0;
    if (ref >= 20000) {
      const arr = this.heap.arrays.get(ref - 20000);
      if (!arr) return [];
      return arr.items.map((item, idx) => {
        const fmt = formatTypedVal(item, this.heap);
        return { name: String(idx), value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
      });
    }
    if (ref >= 10000) {
      const obj = this.heap.objects.get(ref - 10000);
      if (!obj) return [];
      return [...obj.fields.entries()]
        .sort((a, b) => a[0] - b[0])
        .map(([fidx, val]) => {
          const fmt = formatTypedVal(val, this.heap);
          return { name: `field_${fidx}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
        });
    }

    const scopeKind = ref % 10;
    const frameId = Math.floor(ref / 10) || 1;
    const frame = this._frameByStackId(frameId);
    if (!frame) return [];

    if (scopeKind === 1) {
      const vars = [];
      const emittedRegs = new Set();
      for (const [vname, ridx] of frame.localVarBindings.entries()) {
        emittedRegs.add(ridx);
        const fmt = formatTypedVal(frame.regs[ridx], this.heap);
        vars.push({ name: vname, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef });
      }
      for (let r = 0; r < frame.regs.length; r++) {
        if (emittedRegs.has(r) || frame.regs[r].tag === 'undefined') continue;
        const fmt = formatTypedVal(frame.regs[r], this.heap);
        vars.push({ name: `r${r}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef });
      }
      return vars;
    }

    if (scopeKind === 2) {
      return frame.regs
        .map((tv, idx) => ({ idx, fmt: formatTypedVal(tv, this.heap), tag: tv.tag }))
        .filter((x) => x.tag !== 'undefined')
        .map((x) => ({ name: `r${x.idx}`, value: x.fmt.value, type: x.fmt.type, variablesReference: x.fmt.varRef }));
    }

    if (scopeKind === 3) {
      return this.globals.map((gv, idx) => {
        const fmt = formatTypedVal(gv, this.heap);
        return { name: `global_${idx}`, value: fmt.value, type: fmt.type, variablesReference: fmt.varRef };
      });
    }

    if (scopeKind === 4) {
      const fn = this.decoded.functions[frame.fnIdx];
      const ins = fn.instructions[frame.pc];
      return [
        { name: 'pc', value: String(frame.pc), type: 'u32', variablesReference: 0 },
        { name: 'opcode', value: ins ? ins.op : 'end', type: 'string', variablesReference: 0 },
        { name: 'depth', value: String(this.callStack.length), type: 'u32', variablesReference: 0 },
        { name: 'fuelConsumed', value: String(this.fuelConsumed), type: 'u64', variablesReference: 0 },
        { name: 'instructionsExecuted', value: String(this.instructionsExecuted), type: 'u64', variablesReference: 0 },
        { name: 'tier', value: 'bytecode', type: 'string', variablesReference: 0 },
      ];
    }

    return [];
  }

  evaluate(expression, frameId = 1) {
    return evaluateFrameExpression(this, expression, frameId);
  }
}
