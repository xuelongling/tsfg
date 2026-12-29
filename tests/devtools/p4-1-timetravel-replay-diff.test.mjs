// SPDX-License-Identifier: MIT
// Wave P4-1 E2E Integration Test: Time-Travel DAP, hotReloadAndReplay, .treplay round-trip,
// binary replay-diff O(log F) 1-bit bisection, and Perfetto JSON export.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveTempDir, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '..', '..');
const EXE_EXT = process.platform === 'win32' ? '.exe' : '';

function resolveTsfgcExe() {
  const candidates = [];
  if (process.env.TSFGC_EXE) candidates.push(process.env.TSFGC_EXE);
  if (process.env.TSFG_SDK_BIN) candidates.push(path.join(process.env.TSFG_SDK_BIN, `tsfgc${EXE_EXT}`));
  if (process.env.TSFG_SDK_ROOT) candidates.push(path.join(process.env.TSFG_SDK_ROOT, 'bin', `tsfgc${EXE_EXT}`));
  candidates.push(path.join(REPO_ROOT, 'tooling', 'tsfgc', 'zig-out', 'bin', `tsfgc${EXE_EXT}`));
  for (const cand of candidates) {
    if (cand && existsSync(cand)) return cand;
  }
  return `tsfgc${EXE_EXT}`;
}

function buildChildEnv(tsfgcExe) {
  const env = { ...process.env };
  const binDir = path.dirname(tsfgcExe);
  const sdkCandidate = path.dirname(binDir);
  if (!env.TSFG_SDK_ROOT && existsSync(path.join(sdkCandidate, 'bin', `tsfg-frontend${EXE_EXT}`))) {
    env.TSFG_SDK_ROOT = sdkCandidate;
  }
  return env;
}

class DapStdioClient {
  constructor(tsfgcExe, env) {
    this.proc = spawn(tsfgcExe, ['dap'], { stdio: ['pipe', 'pipe', 'pipe'], env });
    this.buf = Buffer.alloc(0);
    this.seq = 1;
    this.pending = new Map();
    this.events = [];
    this.stderr = '';
    this.proc.stderr.on('data', (chunk) => {
      this.stderr += chunk.toString('utf8');
    });
    this.proc.stdout.on('data', (chunk) => {
      this.buf = Buffer.concat([this.buf, chunk]);
      this.drain();
    });
    this.proc.on('exit', (code, signal) => {
      for (const [, entry] of this.pending) {
        clearTimeout(entry.timer);
        entry.reject(new Error(`tsfgc dap exited early (code=${code}, signal=${signal}): ${this.stderr}`));
      }
      this.pending.clear();
    });
  }

  drain() {
    while (true) {
      const headerEnd = this.buf.indexOf('\r\n\r\n');
      if (headerEnd === -1) return;
      const headerText = this.buf.subarray(0, headerEnd).toString('ascii');
      const m = /Content-Length:\s*(\d+)/i.exec(headerText);
      if (!m) throw new Error(`Malformed DAP header: ${headerText}`);
      const bodyLen = Number.parseInt(m[1], 10);
      const frameEnd = headerEnd + 4 + bodyLen;
      if (this.buf.length < frameEnd) return;
      const body = this.buf.subarray(headerEnd + 4, frameEnd).toString('utf8');
      this.buf = this.buf.subarray(frameEnd);
      const msg = JSON.parse(body);
      if (msg.type === 'response') {
        const entry = this.pending.get(msg.request_seq);
        if (entry) {
          this.pending.delete(msg.request_seq);
          clearTimeout(entry.timer);
          entry.resolve(msg);
        }
      } else if (msg.type === 'event') {
        this.events.push(msg);
        for (const waiter of this.eventWaiters || []) waiter();
      }
    }
  }

  request(command, args = {}, timeoutMs = 15000) {
    const seq = this.seq++;
    const payload = Buffer.from(JSON.stringify({ seq, type: 'request', command, arguments: args }), 'utf8');
    const frame = Buffer.concat([Buffer.from(`Content-Length: ${payload.length}\r\n\r\n`, 'ascii'), payload]);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(seq);
        reject(new Error(`DAP request '${command}' timed out after ${timeoutMs}ms; stderr=${this.stderr}`));
      }, timeoutMs);
      this.pending.set(seq, { resolve, reject, timer });
      this.proc.stdin.write(frame);
    });
  }

  waitForEvent(eventName, startIndex = 0, timeoutMs = 10000) {
    const existing = this.events.slice(startIndex).find((e) => e.event === eventName);
    if (existing) return Promise.resolve(existing);
    if (!this.eventWaiters) this.eventWaiters = [];
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error(`Timed out waiting for DAP event '${eventName}'; stderr=${this.stderr}`));
      }, timeoutMs);
      const check = () => {
        const hit = this.events.slice(startIndex).find((e) => e.event === eventName);
        if (hit) {
          clearTimeout(timer);
          this.eventWaiters = this.eventWaiters.filter((w) => w !== check);
          resolve(hit);
        }
      };
      this.eventWaiters.push(check);
    });
  }

  async close() {
    try {
      await this.request('disconnect', {}, 3000);
    } catch {
      // ignore if already closing
    }
    this.proc.stdin.end();
    await new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.proc.kill();
        resolve();
      }, 2000);
      this.proc.once('exit', () => {
        clearTimeout(timer);
        resolve();
      });
    });
  }
}

class BinWriter {
  constructor() {
    this.parts = [];
  }
  u8(v) {
    const b = Buffer.allocUnsafe(1);
    b.writeUInt8(v, 0);
    this.parts.push(b);
  }
  u32(v) {
    const b = Buffer.allocUnsafe(4);
    b.writeUInt32LE(v >>> 0, 0);
    this.parts.push(b);
  }
  u64(v) {
    const b = Buffer.allocUnsafe(8);
    b.writeBigUInt64LE(BigInt.asUintN(64, BigInt(v)), 0);
    this.parts.push(b);
  }
  bytes(buf) {
    this.parts.push(Buffer.from(buf));
  }
  lenStr(s) {
    const b = Buffer.from(s, 'utf8');
    this.u32(b.length);
    this.parts.push(b);
  }
  finish() {
    return Buffer.concat(this.parts);
  }
}

function buildBinaryTReplay({ frameCount, detailFrame, mutateFrom }) {
  const dig = new BinWriter();
  dig.u8(2); // DIGEST_MODE_FULL_HIERARCHY
  dig.u8(0);
  dig.u8(0);
  dig.u8(0);
  dig.u32(frameCount);

  for (let f = 0; f < frameCount; f++) {
    const div = mutateFrom !== null && f >= mutateFrom;
    const fhash = (0x1000000000000000n + BigInt(f) * 0x9e3779b9n + (div ? 1n : 0n)) & 0xffffffffffffffffn;
    dig.u32(f);
    dig.u32(f === detailFrame ? 2 : 0);
    dig.u64(fhash);
    if (f === detailFrame) {
      const tag = div ? 2n : 1n;
      dig.lenStr('@update');
      dig.u32(0);
      dig.u64(0xaaaa1111n);

      dig.lenStr('@physics');
      dig.u32(1);
      dig.u64(0xbbbb0000n + tag);

      dig.lenStr('integrateVelocity');
      dig.u32(1);
      dig.u64(0xcccc0000n + tag);

      dig.u32(7); // archetypeId
      dig.u32(3); // compId
      dig.lenStr('Health');
      dig.u64(0xdddd0000n + tag);

      dig.u32(2); // entity_fields
      dig.u32(41);
      dig.u32(1);
      dig.lenStr('hp');
      dig.u32(4); // field_offset
      dig.u32(4); // raw_len
      dig.u32(0x42c80000); // 100.0f

      dig.u32(42);
      dig.u32(5);
      dig.lenStr('hp');
      dig.u32(4);
      dig.u32(4);
      dig.u32(div ? (0x3f800000 | 0x08) : 0x3f800000);
    }
  }

  const baseSnap = Buffer.from('TSFGDECS-base', 'utf8');
  const events = Buffer.from([0, 0, 0, 0]); // count = 0
  const digests = dig.finish();

  const hdr = new BinWriter();
  hdr.bytes(Buffer.from('TSFGREP1', 'ascii'));
  hdr.u32(1); // version
  hdr.u32(0x01 | 0x02 | 0x04 | 0x08); // base_snap | events | digests | full_hierarchy
  hdr.u32(0); // start_frame
  hdr.u32(frameCount);
  hdr.u64(42n); // world_seed
  hdr.u32(baseSnap.length);
  hdr.u32(events.length);
  hdr.u32(digests.length);
  hdr.u32(0); // reserved
  return Buffer.concat([hdr.finish(), baseSnap, events, digests]);
}

test('P4-1 E2E: DAP time-travel, hotReloadAndReplay, .treplay playback', async () => {
  const tsfgcExe = resolveTsfgcExe();
  const env = buildChildEnv(tsfgcExe);
  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-p4-1-dap-'));
  try {
    const progV1 = path.join(workDir, 'loop_v1.ts');
    const progV2 = path.join(workDir, 'loop_v2.ts');
    const replayPath = path.join(workDir, 'session.treplay');

    await writeFile(
      progV1,
      [
        '// SPDX-License-Identifier: MIT',
        'export function main(): i32 {',
        '  let acc: i32 = 0;',
        '  for (let i: i32 = 0; i < 6; i = i + 1) {',
        '    acc = acc + 3;',
        '  }',
        '  return acc;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );
    await writeFile(
      progV2,
      [
        '// SPDX-License-Identifier: MIT',
        'export function main(): i32 {',
        '  let acc: i32 = 0;',
        '  for (let i: i32 = 0; i < 6; i = i + 1) {',
        '    acc = acc + 7;',
        '  }',
        '  return acc;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const dap = new DapStdioClient(tsfgcExe, env);
    try {
      const initEv0 = dap.events.length;
      const initResp = await dap.request('initialize', { adapterID: 'tsfg' });
      assert.equal(initResp.success, true);
      assert.equal(initResp.body.supportsStepBack, true);
      await dap.waitForEvent('initialized', initEv0);

      const bpResp = await dap.request('setBreakpoints', {
        source: { path: progV1 },
        breakpoints: [{ line: 5 }],
      });
      assert.equal(bpResp.success, true);
      assert.equal(bpResp.body.breakpoints.length, 1);

      const launchEv0 = dap.events.length;
      const launchResp = await dap.request('launch', {
        program: progV1,
        entry: 'main',
        stopOnEntry: true,
        worldSeed: 1337,
        historyFrames: 600,
        fuel: 100000,
      });
      assert.equal(launchResp.success, true, launchResp.message || 'launch failed');
      await dap.waitForEvent('stopped', launchEv0);

      // Advance to breakpoint twice so we have multiple recorded frames & an earlier breakpoint.
      const c1Ev = dap.events.length;
      assert.equal((await dap.request('continue', { threadId: 1 })).success, true);
      assert.equal((await dap.waitForEvent('stopped', c1Ev)).body.reason, 'breakpoint');
      const f1 = Number((await dap.request('evaluate', { expression: '$frame' })).body.result);
      assert.equal((await dap.request('evaluate', { expression: '$seed' })).body.result, '1337');

      const c2Ev = dap.events.length;
      assert.equal((await dap.request('continue', { threadId: 1 })).success, true);
      assert.equal((await dap.waitForEvent('stopped', c2Ev)).body.reason, 'breakpoint');
      const f2 = Number((await dap.request('evaluate', { expression: '$frame' })).body.result);
      assert.ok(f2 > f1, `expected frame to advance (${f2} > ${f1})`);

      // stepBack moves strictly earlier.
      const sbEv = dap.events.length;
      assert.equal((await dap.request('stepBack', { threadId: 1 })).success, true);
      await dap.waitForEvent('stopped', sbEv);
      const fBack = Number((await dap.request('evaluate', { expression: '$frame' })).body.result);
      assert.ok(fBack < f2, `expected stepBack frame (${fBack}) < ${f2}`);

      // reverseContinue returns to earlier breakpoint line visit (same line 5, strictly earlier than stepBack).
      const rcEv = dap.events.length;
      assert.equal((await dap.request('reverseContinue', { threadId: 1 })).success, true);
      assert.equal((await dap.waitForEvent('stopped', rcEv)).body.reason, 'breakpoint');
      const fRev = Number((await dap.request('evaluate', { expression: '$frame' })).body.result);
      const stRev = await dap.request('stackTrace', { threadId: 1 });
      assert.equal(stRev.body.stackFrames[0].line, 5);
      assert.ok(fRev < fBack && fRev < f2, `expected reverseContinue frame (${fRev}) < stepBack (${fBack}) < f2 (${f2})`);

      // Arbitrary frame scrub.
      const scrubEv = dap.events.length;
      const scrubResp = await dap.request('tsfg/scrubFrame', { frame: 1 });
      assert.equal(scrubResp.success, true, scrubResp.message || 'scrubFrame failed');
      assert.equal(scrubResp.body.frame, 1);
      assert.match(scrubResp.body.hash, /^0x[0-9a-f]{16}$/);
      await dap.waitForEvent('stopped', scrubEv);

      // Hot-reload & replay on updated .ts source (delta 3 -> 7, final return 18 -> 42).
      const hrEv = dap.events.length;
      const hrResp = await dap.request('tsfg/hotReloadAndReplay', {
        fromFrame: 1,
        modulePath: progV2,
      });
      assert.equal(hrResp.success, true, hrResp.message || 'hotReloadAndReplay failed');
      assert.ok(hrResp.body.replayedFrames > 0, 'expected replayedFrames > 0');
      assert.equal(hrResp.body.oldReturn, 18);
      assert.equal(hrResp.body.newReturn, 42);
      assert.notEqual(hrResp.body.divergedFrame, null);
      assert.notEqual(hrResp.body.oldFinalHash, hrResp.body.newFinalHash);
      await dap.waitForEvent('stopped', hrEv);

      // Export deterministic .treplay archive.
      const expResp = await dap.request('tsfg/exportReplay', { path: replayPath });
      assert.equal(expResp.success, true, expResp.message || 'exportReplay failed');
      assert.ok(expResp.body.bytes > 48);
      assert.equal(expResp.body.worldSeed, 1337);
      const rawReplay = await readFile(replayPath);
      assert.equal(rawReplay.subarray(0, 8).toString('ascii'), 'TSFGREP1');
    } finally {
      await dap.close();
    }

    // Fresh DAP process launches directly from exported .treplay.
    const dap2 = new DapStdioClient(tsfgcExe, env);
    try {
      const initResp = await dap2.request('initialize', { adapterID: 'tsfg' });
      assert.equal(initResp.success, true);
      assert.equal(initResp.body.supportsStepBack, true);

      const ev0 = dap2.events.length;
      const launchReplay = await dap2.request('launch', { replayPath });
      assert.equal(launchReplay.success, true, launchReplay.message || 'replayPath launch failed');
      assert.equal(launchReplay.body.worldSeed, 1337);
      assert.ok(launchReplay.body.frameCount > 0);
      await dap2.waitForEvent('stopped', ev0);

      const scrubResp = await dap2.request('tsfg/scrubFrame', { frame: 0 });
      assert.equal(scrubResp.success, true);
      assert.equal(scrubResp.body.frame, 0);
      assert.match(scrubResp.body.hash, /^0x[0-9a-f]{16}$/);
    } finally {
      await dap2.close();
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('P4-1 E2E: tsfgc replay-diff binary .treplay identical, 1-bit mutation, corrupt magic', async () => {
  const tsfgcExe = resolveTsfgcExe();
  const env = buildChildEnv(tsfgcExe);
  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-p4-1-diff-'));
  try {
    const fileA = path.join(workDir, 'run_a.treplay');
    const fileB = path.join(workDir, 'run_b_mutated.treplay');
    const fileBad = path.join(workDir, 'corrupt.treplay');

    await writeFile(fileA, buildBinaryTReplay({ frameCount: 1200, detailFrame: 873, mutateFrom: null }));
    await writeFile(fileB, buildBinaryTReplay({ frameCount: 1200, detailFrame: 873, mutateFrom: 873 }));
    const badBuf = Buffer.from('BADMAGIC-corrupt', 'ascii');
    await writeFile(fileBad, badBuf);

    // 1. Identical -> exit 0
    const eqRes = spawnSync(tsfgcExe, ['replay-diff', fileA, fileA, '--json'], { env, encoding: 'utf8' });
    assert.equal(eqRes.status, 0, eqRes.stderr);
    const eqJson = JSON.parse(eqRes.stdout);
    assert.equal(eqJson.status, 'identical');
    assert.equal(eqJson.totalFramesA, 1200);

    // 2. 1-bit mutated -> exit 1 in < 1s with exact field location & bit delta
    const t0 = performance.now();
    const diffRes = spawnSync(tsfgcExe, ['replay-diff', fileA, fileB, '--json'], { env, encoding: 'utf8' });
    const elapsedMs = performance.now() - t0;
    assert.equal(diffRes.status, 1, diffRes.stderr);
    assert.ok(elapsedMs < 1000, `replay-diff took ${elapsedMs.toFixed(1)}ms (>= 1000ms)`);
    const rep = JSON.parse(diffRes.stdout);
    assert.equal(rep.status, 'diverged');
    assert.equal(rep.frame, 873);
    assert.equal(rep.stageName, '@physics');
    assert.equal(rep.systemName, 'integrateVelocity');
    assert.equal(rep.archetypeId, 7);
    assert.equal(rep.compId, 3);
    assert.equal(rep.compName, 'Health');
    assert.equal(rep.entityId, 42);
    assert.equal(rep.generation, 5);
    assert.equal(rep.fieldName, 'hp');
    assert.equal(rep.fieldOffset, 4);
    assert.equal(rep.xorBitDelta, '0x00000008');
    assert.equal(rep.firstDifferingBit, 3);
    assert.ok(rep.binarySearchProbes <= 12);

    // 3. Corrupt magic -> exit 2
    const badRes = spawnSync(tsfgcExe, ['replay-diff', fileBad, fileA, '--json'], { env, encoding: 'utf8' });
    assert.equal(badRes.status, 2, badRes.stdout);
    const badJson = JSON.parse(badRes.stdout);
    assert.equal(badJson.status, 'error');
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('P4-1 E2E: tsfgc trace --trace-perfetto exports valid ns-unit Perfetto JSON', async () => {
  const tsfgcExe = resolveTsfgcExe();
  const env = buildChildEnv(tsfgcExe);
  const workDir = await mkdtemp(path.join(os.tmpdir(), 'tsfg-p4-1-perfetto-'));
  try {
    const srcPath = path.join(workDir, 'sample.ts');
    const perfettoPath = path.join(workDir, 'trace.perfetto.json');
    await writeFile(
      srcPath,
      [
        '// SPDX-License-Identifier: MIT',
        'export function main(): i32 {',
        '  let sum: i32 = 0;',
        '  for (let i: i32 = 1; i <= 10; i = i + 1) {',
        '    sum = sum + i;',
        '  }',
        '  return sum;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const res = spawnSync(
      tsfgcExe,
      ['trace', srcPath, '--trace-perfetto', perfettoPath, '--fuel', '50000'],
      { env, encoding: 'utf8' },
    );
    assert.equal(res.status, 0, res.stderr);
    const trace = JSON.parse(await readFile(perfettoPath, 'utf8'));
    assert.equal(trace.displayTimeUnit, 'ns');
    assert.ok(Array.isArray(trace.traceEvents));
    assert.ok(trace.traceEvents.length > 0, 'expected non-empty traceEvents');
    let sawCompleteSpan = false;
    for (const ev of trace.traceEvents) {
      assert.equal(typeof ev.name, 'string');
      assert.equal(typeof ev.ts, 'number');
      assert.ok(ev.ts >= 0, `negative Perfetto ts: ${JSON.stringify(ev)}`);
      if (ev.ph === 'X') {
        assert.equal(typeof ev.dur, 'number');
        assert.ok(ev.dur >= 0, `negative Perfetto dur: ${JSON.stringify(ev)}`);
        sawCompleteSpan = true;
      }
    }
    assert.ok(sawCompleteSpan, `expected at least one ph:'X' complete span in Perfetto JSON: ${JSON.stringify(trace.traceEvents)}`);
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('P4-1 E2E: runtime profiler fires non-zero on_zone_begin->on_zone_end span and ns-aligned Perfetto JSON', () => {
  const zigExe = resolveZigExe();
  const r = spawnSync(
    zigExe,
    [
      'test',
      path.join(REPO_ROOT, 'runtime', 'tsfg-profiler.zig'),
      '--test-filter',
      'beginScope/endScope',
      '--cache-dir',
      process.env.ZIG_LOCAL_CACHE_DIR || path.join(resolveTempDir(), 'tsfg-zig-local'),
    ],
    { cwd: path.join(REPO_ROOT, 'runtime'), encoding: 'utf8', windowsHide: true },
  );
  assert.equal(r.status, 0, `tsfg-profiler zone test failed:\n${r.stderr}\n${r.stdout}`);
});
