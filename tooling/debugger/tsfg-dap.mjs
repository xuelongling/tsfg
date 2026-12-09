// SPDX-License-Identifier: MIT
// Production Debug Adapter Protocol (DAP) Server for tsfg (Live Interactive VM + AOT PDB).
// Implements Content-Length framed JSON-RPC over stdio (and programmatic `handleMessage`)
// driving live interactive `InteractiveVmSession` execution (`next`, `stepIn`, `stepOut`,
// `continue`, dynamic `setBreakpoints`, multi-frame `stackTrace`, scoped `scopes`/`variables`,
// and live `evaluate`), verified against `tsfg-vm.exe` with Win32 QPC Chrome tracing!
import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { UnifiedDebugSession } from './inspector-debugger.mjs';

export class TsfgDapServer {
  constructor() {
    this.seq = 1;
    this.breakpointsByFile = new Map(); // file -> number[]
    this.session = new UnifiedDebugSession();
    this.interactive = null; // live InteractiveVmSession
    this.lastRun = null; // { compiled, vmResult, trace, session }
    /** @type {Promise<number> | null} */
    this.closed = null;
  }

  _event(event, body = {}) {
    return { seq: this.seq++, type: 'event', event, body };
  }

  _response(req, body = {}, success = true, message = undefined) {
    const res = {
      seq: this.seq++,
      type: 'response',
      request_seq: req.seq,
      success,
      command: req.command,
      body,
    };
    if (message) res.message = message;
    return res;
  }

  _emitStepOutcome(outcome, msgs) {
    if (outcome.stopped) {
      msgs.push(
        this._event('stopped', {
          reason: outcome.reason,
          threadId: 1,
          allThreadsStopped: true,
        }),
      );
    } else {
      const detail = outcome.trapCode
        ? `trap=${outcome.trapCode}`
        : outcome.returnValue !== undefined
          ? String(outcome.returnValue.val)
          : '';
      msgs.push(
        this._event('output', {
          category: outcome.reason === 'trapped' || outcome.reason === 'exception' ? 'stderr' : 'console',
          output: `tsfg-vm exited (${outcome.reason}): ${detail}\n`,
        }),
      );
      msgs.push(this._event('terminated', {
        reason: outcome.reason,
        ...(outcome.trapCode ? { trapCode: outcome.trapCode } : {}),
        ...(outcome.returnValue ? { returnValue: outcome.returnValue.val } : {}),
      }));
    }
  }

  async handleMessage(req) {
    const msgs = [];
    const cmd = req.command;
    const args = req.arguments ?? {};

    if (cmd === 'initialize') {
      msgs.push(
        this._response(req, {
          supportsConfigurationDoneRequest: true,
          supportsEvaluateForHovers: true,
          supportsStepBack: false,
          supportsTerminateRequest: true,
        }),
      );
      msgs.push(this._event('initialized'));
      return msgs;
    }

    if (cmd === 'setBreakpoints') {
      const file = args.source?.path ?? '';
      const lines = (args.breakpoints ?? []).map((b) => Number(b.line)).filter((n) => Number.isFinite(n) && n > 0);
      this.breakpointsByFile.set(file, lines);
      for (const l of lines) this.session.setBreakpoint(file, l);
      // Dynamically update active breakpoints on a live running/paused interactive VM immediately!
      if (this.interactive) {
        this.interactive.setBreakpointsForFile(file, lines);
      }
      msgs.push(
        this._response(req, {
          breakpoints: lines.map((line, i) => ({ id: i + 1, verified: true, line })),
        }),
      );
      return msgs;
    }

    if (cmd === 'configurationDone') {
      msgs.push(this._response(req));
      return msgs;
    }

    if (cmd === 'launch') {
      const program = args.program;
      if (!program) {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: launch requires `program` (.ts file path)'));
        return msgs;
      }
      const sourceText = await readFile(program, 'utf8');
      const live = await this.session.startInteractiveSession(program, {
        isFile: true,
        sourceText,
        entry: args.entry ?? 'main',
        entries: args.entries,
        args: args.args ?? [],
        fuel: args.fuel,
      });
      this.lastRun = live;
      this.interactive = live.session;

      // Apply all pre-registered breakpoints to the live interactive VM
      for (const [bpFile, bpLines] of this.breakpointsByFile.entries()) {
        this.interactive.setBreakpointsForFile(bpFile, bpLines);
      }

      const outcome = this.interactive.start({
        stopOnEntry: Boolean(args.stopOnEntry),
      });
      msgs.push(this._response(req));
      this._emitStepOutcome(outcome, msgs);
      return msgs;
    }

    if (cmd === 'threads') {
      msgs.push(this._response(req, { threads: [{ id: 1, name: 'tsfg-vm-main' }] }));
      return msgs;
    }

    if (cmd === 'stackTrace') {
      const frames = this.interactive ? this.interactive.getStackTrace() : [];
      msgs.push(this._response(req, { stackFrames: frames, totalFrames: frames.length }));
      return msgs;
    }

    if (cmd === 'scopes') {
      const frameId = args.frameId ?? 1;
      const scopes = this.interactive ? this.interactive.getScopes(frameId) : [];
      msgs.push(this._response(req, { scopes }));
      return msgs;
    }

    if (cmd === 'variables') {
      const varRef = args.variablesReference ?? 11;
      const variables = this.interactive ? this.interactive.getVariables(varRef) : [];
      msgs.push(this._response(req, { variables }));
      return msgs;
    }

    if (cmd === 'evaluate') {
      if (!this.interactive || this.interactive.state !== 'paused') {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: cannot evaluate when VM is not paused'));
        return msgs;
      }
      try {
        const ev = this.interactive.evaluate(args.expression, args.frameId ?? 1);
        msgs.push(
          this._response(req, {
            result: ev.result,
            type: ev.type,
            variablesReference: ev.variablesReference,
          }),
        );
      } catch (err) {
        msgs.push(this._response(req, {}, false, String(err?.message ?? err)));
      }
      return msgs;
    }

    if (cmd === 'next') {
      if (!this.interactive) {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: no active debug session'));
        return msgs;
      }
      msgs.push(this._response(req));
      const outcome = this.interactive.stepOver();
      this._emitStepOutcome(outcome, msgs);
      return msgs;
    }

    if (cmd === 'stepIn') {
      if (!this.interactive) {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: no active debug session'));
        return msgs;
      }
      msgs.push(this._response(req));
      const outcome = this.interactive.stepIn();
      this._emitStepOutcome(outcome, msgs);
      return msgs;
    }

    if (cmd === 'stepOut') {
      if (!this.interactive) {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: no active debug session'));
        return msgs;
      }
      msgs.push(this._response(req));
      const outcome = this.interactive.stepOut();
      this._emitStepOutcome(outcome, msgs);
      return msgs;
    }

    if (cmd === 'continue') {
      if (!this.interactive) {
        msgs.push(this._response(req, {}, false, 'tsfg-dap: no active debug session'));
        return msgs;
      }
      msgs.push(this._response(req, { allThreadsContinued: true }));
      const outcome = this.interactive.continueRun();
      this._emitStepOutcome(outcome, msgs);
      return msgs;
    }

    if (cmd === 'disconnect' || cmd === 'terminate') {
      this.interactive = null;
      msgs.push(this._response(req));
      return msgs;
    }

    msgs.push(this._response(req, {}, false, `tsfg-dap: unsupported command '${cmd}'`));
    return msgs;
  }
}

export function encodeDapFrame(obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  return Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, 'ascii'), body]);
}

export function startDapStdioServer() {
  const server = new TsfgDapServer();
  let buf = Buffer.alloc(0);
  let queue = Promise.resolve();

  process.stdin.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    const reqs = [];
    while (true) {
      const hdrEnd = buf.indexOf('\r\n\r\n');
      if (hdrEnd < 0) break;
      const m = buf.subarray(0, hdrEnd).toString('ascii').match(/Content-Length:\s*(\d+)/i);
      if (!m) break;
      const len = Number(m[1]);
      if (buf.length < hdrEnd + 4 + len) break;
      reqs.push(JSON.parse(buf.subarray(hdrEnd + 4, hdrEnd + 4 + len).toString('utf8')));
      buf = buf.subarray(hdrEnd + 4 + len);
    }
    for (const req of reqs) {
      queue = queue.then(async () => {
        const responses = await server.handleMessage(req);
        for (const r of responses) process.stdout.write(encodeDapFrame(r));
        if (req.command === 'disconnect') process.exit(0);
      });
    }
  });

  let resolveClosed;
  const closed = new Promise((r) => { resolveClosed = r; });
  process.stdin.on('end', () => {
    queue.finally(() => resolveClosed(0));
  });
  server.closed = closed;
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  startDapStdioServer();
}
