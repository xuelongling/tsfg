// SPDX-License-Identifier: MIT
// E9 / R13 Deterministic Adversarial Fuzz & High-Churn Concurrency Stress Runner:
//   1. Seeded PRNG (`TSFG_FUZZ_SEED`, `TSFG_FUZZ_ITERS`) for 100% reproducible campaigns
//   2. >= 200 `.tbc` v3 structural (re-signed) & raw bit-flip mutations across magic, header,
//      section framing, register indices, jump targets, exception table spans & constant pools
//   3. >= 100 randomized differential R01 TypeScript programs (VM unfused === VM fused ===
//      AOT -O2 === Independent Oracle) via `tooling/diff-platform/generator.mjs`, automatically
//      invoking `reducer.mjs` on mismatch + synthetic reducer self-test
//   4. High-churn concurrent `FunctionCell` hot-reload (valid + invalid), low young-gen threshold
//      moving GC (`gc_stress_interval = 16`), `.tmeta` live tweaks, ECS `CancelToken` worker
//      cancellation & `ValueArena` OOM / epoch boundary checks with leak verification.
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { spawn, spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import {
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  isRuntimeArtifactStale,
  parseStdoutWithJsonResult,
  validateAndNormalizeCliArgs,
} from '../../compiler/ts-driver.mjs';
import {
  compileTsToWindowsAot,
  ensureTsfgRuntimeLib,
  runTsOnWindowsAot,
} from '../../compiler/tsfg-aot-driver.mjs';
import {
  REPO_ROOT,
  resolveCoreIrExe,
  resolveFrontendExe,
  resolveRuntimeExe,
  resolveRuntimeLib,
  resolveTempDir,
  resolveVmExe,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../../compiler/tsfg-paths.mjs';
import {
  compareStrictTsOutcomes,
  normalizeTsTierOutcome,
} from '../diff-platform/diff-runner.mjs';
import {
  evalTsReferenceOracle,
  generateSeededProgram,
  generateSeededTsProgram,
} from '../diff-platform/generator.mjs';
import {
  reduceFailingProgram,
  reduceFailingTsProgram,
} from '../diff-platform/reducer.mjs';
import { runConcurrentChurnStressWithDeps } from './churn-stress.mjs';

export const DEFAULT_FUZZ_SEED = 0x54534647; // 'TSFG'
export const DEFAULT_BYTECODE_ITERS = 240;
export const DEFAULT_DIFF_ITERS = 100;
export const DEFAULT_STRESS_ROUNDS = 16;

function parseEnvInt(raw) {
  if (raw === undefined || raw === null || String(raw).trim() === '') return undefined;
  const s = String(raw).trim();
  const n = s.startsWith('0x') || s.startsWith('0X') ? Number.parseInt(s.slice(2), 16) : Number.parseInt(s, 10);
  return Number.isFinite(n) ? n : undefined;
}

/**
 * Resolve deterministic fuzz parameters from explicit overrides and `TSFG_FUZZ_*` env vars.
 * @param {{ seed?: number, bytecodeIters?: number, diffIters?: number, stressRounds?: number }} [overrides]
 */
export function resolveFuzzConfig(overrides = {}) {
  const envSeed = parseEnvInt(process.env.TSFG_FUZZ_SEED);
  const envIters = parseEnvInt(process.env.TSFG_FUZZ_ITERS);
  const envDiffIters = parseEnvInt(process.env.TSFG_FUZZ_DIFF_ITERS);
  const envStress = parseEnvInt(process.env.TSFG_FUZZ_STRESS_ROUNDS);
  const seed = ((overrides.seed ?? envSeed ?? DEFAULT_FUZZ_SEED) >>> 0);
  const bytecodeIters = Math.max(1, overrides.bytecodeIters ?? envIters ?? DEFAULT_BYTECODE_ITERS);
  const diffIters = Math.max(1, overrides.diffIters ?? envDiffIters ?? envIters ?? DEFAULT_DIFF_ITERS);
  const stressRounds = Math.max(4, overrides.stressRounds ?? envStress ?? DEFAULT_STRESS_ROUNDS);
  return { seed, bytecodeIters, diffIters, stressRounds };
}

/**
 * Deterministic Mulberry32 PRNG for reproducible fuzzing across machines and CI runs.
 * @param {number} seed
 */
export function createSeededRng(seed) {
  let state = seed >>> 0;
  const nextU32 = () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  return {
    seed: seed >>> 0,
    nextU32,
    nextInt(min, maxExclusive) {
      if (maxExclusive <= min) return min;
      return min + (nextU32() % (maxExclusive - min));
    },
    pick(items) {
      return items[nextU32() % items.length];
    },
    nextBool(numerator = 1, denominator = 2) {
      return (nextU32() % denominator) < numerator;
    },
  };
}

function resolveCompilerToolWithFallback(resolver, overridePath, subPath) {
  if (overridePath && existsSync(overridePath)) return overridePath;
  const direct = resolver(overridePath);
  if (direct && existsSync(direct)) {
    const buildRoot = process.env.TSFG_BUILD_ROOT;
    if (!buildRoot || !subPath) return direct;
    const inBuild = path.join(buildRoot, ...subPath);
    if (existsSync(inBuild) || direct === inBuild) return direct;
    // Avoid picking stale legacy baseline when TSFG_BUILD_ROOT points to an empty worktree build dir.
    const saved = process.env.TSFG_BUILD_ROOT;
    delete process.env.TSFG_BUILD_ROOT;
    try {
      const canonical = resolver(undefined);
      if (canonical && existsSync(canonical)) return canonical;
    } finally {
      process.env.TSFG_BUILD_ROOT = saved;
    }
    return direct;
  }
  if (!overridePath && process.env.TSFG_BUILD_ROOT) {
    const saved = process.env.TSFG_BUILD_ROOT;
    delete process.env.TSFG_BUILD_ROOT;
    try {
      const canonical = resolver(undefined);
      if (canonical && existsSync(canonical)) return canonical;
    } finally {
      process.env.TSFG_BUILD_ROOT = saved;
    }
  }
  return direct;
}

/**
 * Prepare isolated runtime binaries (`tsfg-vm.exe`, `tsfg-runtime.exe`, `tsfg_runtime.lib`)
 * under `TSFG_BUILD_ROOT/runtime` when `TSFG_BUILD_ROOT` is set, preventing writes to shared caches.
 */
export async function ensureFuzzBinaries(opts = {}) {
  const frontendExe = resolveCompilerToolWithFallback(resolveFrontendExe, opts.frontendExe, ['frontend', 'tsfg-frontend.exe']);
  const coreIrExe = resolveCompilerToolWithFallback(resolveCoreIrExe, opts.coreIrExe, ['mlir-sdk', 'bin', 'tsfg-core-ir.exe']);
  const zigExe = resolveZigExe(opts.zig);
  const buildRoot = process.env.TSFG_BUILD_ROOT;

  if (buildRoot && !opts.vmExe && !opts.runtimeExe && !opts.runtimeLib) {
    const rtOut = path.join(buildRoot, 'runtime');
    const vmExe = path.join(rtOut, 'tsfg-vm.exe');
    const runtimeExe = path.join(rtOut, 'tsfg-runtime.exe');
    const runtimeLib = path.join(rtOut, 'tsfg_runtime.lib');
    const stale = isRuntimeArtifactStale(vmExe) || isRuntimeArtifactStale(runtimeExe) || isRuntimeArtifactStale(runtimeLib);
    if (stale) {
      await mkdir(rtOut, { recursive: true });
      const zigEnv = resolveZigCacheEnv();
      const zigArgs = [
        'build',
        '-Dflat=true',
        '--release=safe',
        '--prefix', rtOut,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ];
      const res = spawnSync(zigExe, zigArgs, {
        cwd: path.join(REPO_ROOT, 'runtime'),
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
        env: zigEnv,
      });
      if (res.status !== 0) {
        throw new Error(`e9-fuzz: zig build runtime failed:\n${res.stderr.toString('utf8')}`);
      }
    }
    return { frontendExe, coreIrExe, vmExe, runtimeExe, runtimeLib, zigExe };
  }

  const vmExe = await ensureR05VmBinary(opts.vmExe ?? resolveVmExe(undefined), opts);
  const runtimeLib = await ensureTsfgRuntimeLib(opts.runtimeLib ?? resolveRuntimeLib(undefined), opts);
  const runtimeExe = opts.runtimeExe ?? resolveRuntimeExe(undefined);
  if (isRuntimeArtifactStale(runtimeExe)) {
    const rtOut = path.dirname(runtimeExe);
    await mkdir(rtOut, { recursive: true });
    const zigEnv = resolveZigCacheEnv();
    const res = spawnSync(zigExe, [
      'build', '-Dflat=true', '--release=safe', '--prefix', rtOut,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ], {
      cwd: path.join(REPO_ROOT, 'runtime'),
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    });
    if (res.status !== 0) {
      throw new Error(`e9-fuzz: zig build tsfg-runtime failed:\n${res.stderr.toString('utf8')}`);
    }
  }
  return { frontendExe, coreIrExe, vmExe, runtimeExe, runtimeLib, zigExe };
}

// ============================================================================
// Campaign 1: `.tbc` Structural & Bit-Flip Verifier Fuzz (>= 200 mutations)
// ============================================================================
const SEED_BYTECODE_TS = `
let gAcc: i32 = 7;

class Counter {
  val: i32;
  constructor(v: i32) { this.val = v; }
  add(d: i32): i32 {
    this.val = this.val + d;
    return this.val;
  }
}

function helperMix(x: i32, y: i32): i32 {
  const f: f64 = toF64(x) * 1.25 + 3.5;
  const tag: string = "mix:" + "v3";
  let sum: i32 = toI32(f) + tag.length + gAcc;
  let i: i32 = 0;
  while (i < y) {
    sum = sum + i;
    i = i + 1;
  }
  return sum;
}

export function entry(a: i32, b: i32): i32 {
  const c: Counter = new Counter(a);
  let out: i32 = 0;
  try {
    if (a < 0) {
      throw a + b;
    }
    out = c.add(helperMix(a, b));
  } catch (e) {
    if (typeof e === "number") {
      out = toI32(e) + 11;
    }
  } finally {
    gAcc = gAcc + 1;
  }
  return out;
}
`;

function resignTbc(buf) {
  const out = Buffer.from(buf);
  if (out.length >= 48) {
    out.writeUInt32LE(out.length >>> 0, 12);
    const sha = createHash('sha256').update(out.subarray(48)).digest();
    sha.copy(out, 16);
  }
  return out;
}

/**
 * Parse exact byte offsets of every section in a valid `TSFGR05B` v3 buffer so structural
 * mutations can accurately corrupt headers, pools, type tables, registers, jumps, and handlers.
 * @param {Buffer} buf
 */
export function parseTbcSectionLayout(buf) {
  let off = 48;
  off += 96; // module_id (32) + abi_hash (32) + static_schema_hash (32)
  off += 8; // code_version
  const globalCountOff = off;
  const globalCount = buf.readUInt16LE(off);
  off += 2;
  const capCountOff = off;
  const capCount = buf.readUInt16LE(off);
  off += 2 + capCount * 4;

  const f64CountOff = off;
  const f64Count = buf.readUInt16LE(off);
  off += 2;
  const f64PoolOff = off;
  off += f64Count * 8;

  const strCountOff = off;
  const strCount = buf.readUInt16LE(off);
  off += 2;
  const strEntries = [];
  for (let i = 0; i < strCount; i++) {
    const lenOff = off;
    const len = buf.readUInt32LE(off);
    off += 4;
    strEntries.push({ lenOff, dataOff: off, len });
    off += len * 2;
  }

  const typeCountOff = off;
  const typeCount = buf.readUInt16LE(off);
  off += 2;
  const typeEntries = [];
  for (let i = 0; i < typeCount; i++) {
    const entryOff = off;
    const kindOff = off + 4;
    const vtableLenOff = off + 9;
    const vtableLen = buf.readUInt16LE(vtableLenOff);
    const vtableOff = off + 11;
    typeEntries.push({ entryOff, kindOff, vtableLenOff, vtableLen, vtableOff });
    off = vtableOff + vtableLen * 4;
  }

  const fnCountOff = off;
  const fnCount = buf.readUInt16LE(off);
  off += 2;
  const functions = [];
  for (let fi = 0; fi < fnCount; fi++) {
    const fnStartOff = off;
    const fnIdOff = off;
    off += 32;
    const paramCountOff = off;
    const paramCount = buf.readUInt16LE(off);
    off += 2;
    const regCountOff = off;
    const regCount = buf.readUInt16LE(off);
    off += 2;
    const refMaskOff = off;
    off += 8;
    const exportedOff = off;
    off += 1;
    const nameLenOff = off;
    const nameLen = buf.readUInt16LE(off);
    off += 2 + nameLen + 96; // name + sig(32) + eff(32) + cap(32)
    const handlerCountOff = off;
    const handlerCount = buf.readUInt16LE(off);
    off += 2;
    const handlers = [];
    for (let hi = 0; hi < handlerCount; hi++) {
      handlers.push({
        off,
        tryStart: buf.readUInt32LE(off),
        tryEnd: buf.readUInt32LE(off + 4),
        handlerPc: buf.readUInt32LE(off + 8),
        isFinally: buf[off + 12],
      });
      off += 13;
    }
    const opCountOff = off;
    const opCount = buf.readUInt32LE(off);
    off += 4;
    const ops = [];
    for (let pc = 0; pc < opCount; pc++) {
      ops.push({
        pc,
        off,
        op: buf[off],
        dst: buf.readUInt16LE(off + 2),
        a: buf.readUInt16LE(off + 4),
        b: buf.readUInt16LE(off + 6),
        imm32: buf.readInt32LE(off + 8),
      });
      off += 20;
    }
    functions.push({
      fi,
      fnStartOff,
      fnIdOff,
      paramCountOff,
      paramCount,
      regCountOff,
      regCount,
      refMaskOff,
      exportedOff,
      nameLenOff,
      handlerCountOff,
      handlerCount,
      handlers,
      opCountOff,
      opCount,
      ops,
    });
  }

  return {
    globalCountOff,
    globalCount,
    capCountOff,
    f64CountOff,
    f64Count,
    f64PoolOff,
    strCountOff,
    strCount,
    strEntries,
    typeCountOff,
    typeCount,
    typeEntries,
    fnCountOff,
    fnCount,
    functions,
  };
}

function buildBytecodeMutationCase(baseBuf, layout, category, rng) {
  const b = Buffer.from(baseBuf);
  const fnsWithHandlers = layout.functions.filter((f) => f.handlers.length > 0);
  const fnsWithLoopFuel = layout.functions.filter((f) => f.ops.some((o) => o.op === 1 && o.a === 2));
  const fnsWithBranches = layout.functions.filter((f) => f.ops.some((o) => o.op === 34 || o.op === 35));
  const fnsWithPoolOps = layout.functions.filter((f) => f.ops.some((o) => o.op === 6 || o.op === 70 || o.op === 40 || o.op === 41));

  if (category === 'magic') {
    const pos = rng.nextInt(0, 8);
    b[pos] ^= 1 << rng.nextInt(0, 8);
    return { category, detail: `magic_flip@${pos}`, bytes: b };
  }

  if (category === 'header') {
    const mode = rng.nextInt(0, 6);
    if (mode === 0) {
      b.writeUInt32LE(rng.pick([0, 4, 99, 0xffffffff]), 8);
      return { category, detail: 'bad_version', bytes: b };
    }
    if (mode === 1) {
      b.writeUInt32LE((b.length + rng.pick([-1, 1, 16, 4096])) >>> 0, 12);
      return { category, detail: 'bad_total_len', bytes: b };
    }
    if (mode === 2) {
      b.writeUInt16LE(129 + rng.nextInt(0, 50), layout.capCountOff);
      return { category, detail: 'cap_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3) {
      b.writeUInt16LE(0, layout.fnCountOff);
      return { category, detail: 'fn_count_zero', bytes: resignTbc(b) };
    }
    if (mode === 4 && layout.functions.length >= 2) {
      b.copy(b, layout.functions[1].fnIdOff, layout.functions[0].fnIdOff, layout.functions[0].fnIdOff + 32);
      return { category, detail: 'duplicate_fn_id', bytes: resignTbc(b) };
    }
    const extra = Buffer.concat([b, Buffer.from([0xde, 0xad, 0xbe, 0xef])]);
    return { category, detail: 'trailing_bytes', bytes: resignTbc(extra) };
  }

  if (category === 'section_offsets') {
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      const cut = rng.pick([
        12,
        47,
        layout.f64PoolOff + 3,
        layout.strCountOff + 1,
        layout.typeCountOff + 1,
        layout.functions[0].opCountOff + 2,
        b.length - rng.nextInt(1, 19),
      ]);
      const trunc = b.subarray(0, Math.max(4, Math.min(b.length - 1, cut)));
      return { category, detail: `truncated@${trunc.length}`, bytes: trunc.length >= 48 ? resignTbc(trunc) : trunc };
    }
    if (mode === 1 && layout.typeEntries.length > 0) {
      const te = rng.pick(layout.typeEntries);
      b[te.kindOff] = 5 + rng.nextInt(0, 20);
      return { category, detail: 'invalid_type_kind', bytes: resignTbc(b) };
    }
    if (mode === 2) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.typeCountOff);
      return { category, detail: 'type_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3 && layout.typeEntries.some((t) => t.vtableLen > 0)) {
      const te = layout.typeEntries.find((t) => t.vtableLen > 0);
      b.writeUInt32LE(layout.fnCount + rng.nextInt(1, 50), te.vtableOff);
      return { category, detail: 'vtable_target_oob', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    b.writeUInt32LE(rng.pick([0, 16385, 99999]), fn.opCountOff);
    return { category, detail: 'op_count_invalid', bytes: resignTbc(b) };
  }

  if (category === 'register_indices') {
    const fn = rng.pick(layout.functions);
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      b.writeUInt16LE(0, fn.regCountOff);
      return { category, detail: 'reg_count_zero', bytes: resignTbc(b) };
    }
    if (mode === 1) {
      b.writeUInt16LE(fn.regCount + 1 + rng.nextInt(0, 8), fn.paramCountOff);
      return { category, detail: 'param_gt_reg', bytes: resignTbc(b) };
    }
    if (mode === 2 && fn.regCount < 64) {
      b.writeBigUInt64LE(1n << BigInt(fn.regCount), fn.refMaskOff);
      return { category, detail: 'ref_mask_high_bit', bytes: resignTbc(b) };
    }
    const regOps = fn.ops.filter((o) => o.op !== 0 && o.op !== 1 && o.op !== 34 && o.op !== 56 && o.op !== 69);
    const ins = regOps.length > 0 ? rng.pick(regOps) : fn.ops[fn.ops.length - 1];
    const badReg = fn.regCount + rng.nextInt(0, 40);
    if (mode === 3) {
      b.writeUInt16LE(badReg, ins.off + 2); // dst
      b.writeUInt16LE(badReg, ins.off + 4); // a
      return { category, detail: `reg_oob_op${ins.op}`, bytes: resignTbc(b) };
    }
    b.writeUInt16LE(513 + rng.nextInt(0, 200), fn.regCountOff);
    return { category, detail: 'reg_count_max_overflow', bytes: resignTbc(b) };
  }

  if (category === 'jump_targets') {
    const mode = rng.nextInt(0, 7);
    if (mode === 0 && fnsWithBranches.length > 0) {
      const fn = rng.pick(fnsWithBranches);
      const br = rng.pick(fn.ops.filter((o) => o.op === 34 || o.op === 35));
      b.writeInt32LE(rng.pick([-1, -42, fn.opCount, fn.opCount + 100]), br.off + 8);
      return { category, detail: 'jump_target_oob', bytes: resignTbc(b) };
    }
    if (mode === 1 && fnsWithLoopFuel.length > 0) {
      const fn = rng.pick(fnsWithLoopFuel);
      const lf = rng.pick(fn.ops.filter((o) => o.op === 1 && o.a === 2));
      b[lf.off] = 0; // replace loop fuel with nop -> unmetered CFG cycle
      return { category, detail: 'unmetered_loop', bytes: resignTbc(b) };
    }
    if (mode === 2) {
      const fn = rng.pick(layout.functions);
      b[fn.ops[0].off] = 0; // replace entry fuel with nop
      return { category, detail: 'missing_entry_fuel', bytes: resignTbc(b) };
    }
    if (mode === 3) {
      const fn = rng.pick(layout.functions);
      const last = fn.ops[fn.ops.length - 1];
      b[last.off] = 0; // non-terminating last op
      return { category, detail: 'unterminated_fn', bytes: resignTbc(b) };
    }
    if (mode === 4) {
      const fn = rng.pick(layout.functions);
      const ins = rng.pick(fn.ops);
      b[ins.off] = rng.pick([8, 9, 160, 200, 255]); // invalid disk opcode or internal superinstruction
      return { category, detail: 'invalid_opcode', bytes: resignTbc(b) };
    }
    if (mode === 5) {
      const fn = rng.pick(layout.functions);
      const ins = rng.pick(fn.ops);
      b[ins.off + 1] = 1 + rng.nextInt(0, 7); // non-zero flags
      return { category, detail: 'nonzero_flags', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    const ins = rng.pick(fn.ops);
    b.writeUInt32LE(500, ins.off + 12); // span.start > span.end
    b.writeUInt32LE(100, ins.off + 16);
    return { category, detail: 'inverted_source_span', bytes: resignTbc(b) };
  }

  if (category === 'exception_spans') {
    if (fnsWithHandlers.length > 0) {
      const fn = rng.pick(fnsWithHandlers);
      const h = rng.pick(fn.handlers);
      const mode = rng.nextInt(0, 5);
      if (mode === 0) {
        b.writeUInt32LE(h.tryEnd, h.off); // try_start >= try_end
        return { category, detail: 'handler_start_ge_end', bytes: resignTbc(b) };
      }
      if (mode === 1) {
        b.writeUInt32LE(fn.opCount + 1 + rng.nextInt(0, 10), h.off + 4); // try_end > op_count
        return { category, detail: 'handler_end_oob', bytes: resignTbc(b) };
      }
      if (mode === 2) {
        b.writeUInt32LE(fn.opCount + rng.nextInt(0, 20), h.off + 8); // handler_pc >= op_count
        return { category, detail: 'handler_pc_oob', bytes: resignTbc(b) };
      }
      if (mode === 3) {
        b[h.off + 12] = 2 + rng.nextInt(0, 10); // invalid is_finally bool
        return { category, detail: 'handler_bad_finally_flag', bytes: resignTbc(b) };
      }
      b.writeUInt16LE(257 + rng.nextInt(0, 50), fn.handlerCountOff);
      return { category, detail: 'handler_count_overflow', bytes: resignTbc(b) };
    }
    const fn = rng.pick(layout.functions);
    b.writeUInt16LE(300, fn.handlerCountOff);
    return { category, detail: 'handler_count_overflow', bytes: resignTbc(b) };
  }

  if (category === 'constant_pool') {
    const mode = rng.nextInt(0, 5);
    if (mode === 0) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.f64CountOff);
      return { category, detail: 'f64_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 1) {
      b.writeUInt16LE(4097 + rng.nextInt(0, 100), layout.strCountOff);
      return { category, detail: 'str_count_overflow', bytes: resignTbc(b) };
    }
    if (mode === 2 && layout.strEntries.length > 0) {
      const se = rng.pick(layout.strEntries);
      b.writeUInt32LE(65537 + rng.nextInt(0, 1000), se.lenOff);
      return { category, detail: 'str_len_overflow', bytes: resignTbc(b) };
    }
    if (mode === 3 && fnsWithPoolOps.length > 0) {
      const fn = rng.pick(fnsWithPoolOps);
      const ins = rng.pick(fn.ops.filter((o) => o.op === 6 || o.op === 70 || o.op === 40 || o.op === 41));
      b.writeInt32LE(rng.pick([-1, 4099, 10000]), ins.off + 8);
      return { category, detail: `pool_idx_oob_op${ins.op}`, bytes: resignTbc(b) };
    }
    b.writeUInt16LE(0, layout.globalCountOff);
    const fn = layout.functions.find((f) => f.ops.some((o) => o.op === 40 || o.op === 41));
    if (fn) return { category, detail: 'global_count_shrunk', bytes: resignTbc(b) };
    b.writeUInt16LE(4097, layout.f64CountOff);
    return { category, detail: 'f64_count_overflow_fallback', bytes: resignTbc(b) };
  }

  // raw_bitflip: flip 1..4 random bits without re-signing -> verifies integrity / header rejection
  const flips = 1 + rng.nextInt(0, 4);
  for (let k = 0; k < flips; k++) {
    const pos = rng.nextInt(0, b.length);
    b[pos] ^= 1 << rng.nextInt(0, 8);
  }
  return { category: 'raw_bitflip', detail: `raw_${flips}bit`, bytes: b };
}

function runVmVerifyAsync(vmExe, inputBytes, timeoutMs = 5000) {
  return new Promise((resolve) => {
    const child = spawn(vmExe, ['--verify-only'], {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const outChunks = [];
    const errChunks = [];
    let settled = false;
    let timedOut = false;

    const timer = setTimeout(() => {
      if (settled) return;
      timedOut = true;
      try { child.kill(); } catch { /* ignore */ }
    }, timeoutMs);

    child.stdout.on('data', (c) => outChunks.push(c));
    child.stderr.on('data', (c) => errChunks.push(c));
    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ status: null, signal: null, timedOut, error: err.message, stdout: '', stderr: '' });
    });
    child.on('close', (code, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        status: code,
        signal,
        timedOut,
        stdout: Buffer.concat(outChunks).toString('utf8').trim(),
        stderr: Buffer.concat(errChunks).toString('utf8').trim(),
      });
    });
    child.stdin.on('error', () => { /* child may exit early on bad header */ });
    child.stdin.end(inputBytes);
  });
}

/**
 * Execute >= 200 deterministic structural & bit-flip `.tbc` verifier fuzz cases.
 */
export async function runBytecodeMutationFuzz(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x1a2b3c4d);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const compiled = compileTsSourceToR05Bytecode(SEED_BYTECODE_TS, {
    filePath: '/src/fuzz_seed.ts',
    entries: ['entry'],
    frontend: bins.frontendExe,
    core: bins.coreIrExe,
  });

  // Sanity: unmutated seed MUST verify cleanly with exit 0
  const baseline = await runVmVerifyAsync(bins.vmExe, compiled.bytes, 5000);
  if (baseline.status !== 0) {
    throw new Error(`e9-bytecode-fuzz: baseline seed failed verification: ${baseline.stderr}`);
  }

  const layout = parseTbcSectionLayout(compiled.bytes);
  const categories = [
    'magic',
    'header',
    'section_offsets',
    'register_indices',
    'jump_targets',
    'exception_spans',
    'constant_pool',
    'raw_bitflip',
  ];

  const cases = [];
  for (let i = 0; i < cfg.bytecodeIters; i++) {
    const category = categories[i % categories.length];
    const mutated = buildBytecodeMutationCase(compiled.bytes, layout, category, rng);
    cases.push({ index: i, ...mutated });
  }

  const errorCodeHistogram = Object.create(null);
  const categoryCounts = Object.create(null);
  const failures = [];
  let rejectedCount = 0;
  let crashCount = 0;
  let hangCount = 0;

  const concurrency = Math.min(8, Math.max(1, opts.concurrency ?? 8));
  let cursor = 0;
  const worker = async () => {
    while (cursor < cases.length) {
      const c = cases[cursor++];
      const res = await runVmVerifyAsync(bins.vmExe, c.bytes, opts.timeoutMs ?? 5000);
      categoryCounts[c.category] = (categoryCounts[c.category] ?? 0) + 1;
      if (res.timedOut) {
        hangCount++;
        failures.push({ index: c.index, category: c.category, detail: c.detail, reason: 'timeout' });
        continue;
      }
      if (res.signal || res.status === null) {
        crashCount++;
        failures.push({ index: c.index, category: c.category, detail: c.detail, reason: `crash:${res.signal ?? res.error}` });
        continue;
      }
      const match = res.stderr.match(/r05-verify-reject:([A-Za-z0-9_]+)/);
      if (res.status !== 4 || !match) {
        failures.push({
          index: c.index,
          category: c.category,
          detail: c.detail,
          reason: `unexpected status=${res.status} stderr=${res.stderr} stdout=${res.stdout}`,
        });
        continue;
      }
      rejectedCount++;
      const code = match[1];
      errorCodeHistogram[code] = (errorCodeHistogram[code] ?? 0) + 1;
    }
  };
  await Promise.all(Array.from({ length: concurrency }, () => worker()));

  return {
    ok: failures.length === 0 && crashCount === 0 && hangCount === 0 && rejectedCount === cases.length,
    seed: cfg.seed,
    totalCases: cases.length,
    rejectedCount,
    crashCount,
    hangCount,
    categoriesCovered: Object.keys(categoryCounts).sort(),
    categoryCounts,
    distinctVerifyErrors: Object.keys(errorCodeHistogram).sort(),
    errorCodeHistogram,
    failures,
  };
}

// ============================================================================
// Campaign 2: >= 100 Randomized Differential Programs (VM vs AOT -O2) + Reducer
// ============================================================================
const DIFF_SCHEDULE = Object.freeze([
  { category: 'scalars', variant: 'mixed_int_float' },
  { category: 'scalars', variant: 'strict_f64' },
  { category: 'scalars', variant: 'strict_f32' },
  { category: 'scalars', variant: 'wide_i64' },
  { category: 'scalars', variant: 'math_nan' },
  { category: 'classes', variant: undefined },
  { category: 'closures', variant: undefined },
  { category: 'arrays', variant: undefined },
  { category: 'arrays', variant: 'collections' },
  { category: 'strings', variant: 'string_return' },
  { category: 'strings', variant: 'string_metrics' },
  { category: 'exceptions_traps', variant: 'caught' },
  { category: 'exceptions_traps', variant: 'uncaught' },
  { category: 'exceptions_traps', variant: 'trap_div0' },
  { category: 'exceptions_traps', variant: 'trap_rem0' },
  { category: 'exceptions_traps', variant: 'min_div_wrap' },
  { category: 'exceptions_traps', variant: 'trap_shift' },
  { category: 'exceptions_traps', variant: 'trap_nonnull' },
  { category: 'exceptions_traps', variant: 'trap_checked_narrow' },
  { category: 'exceptions_traps', variant: 'trap_checked_float' },
  { category: 'control_flow', variant: undefined },
]);

function runVmCaseFromCompiled(vmExe, compiled, entryName, rawArgs, unfused, fuel = 100000) {
  const fnIdx = compiled.exportsByName.get(entryName);
  if (fnIdx === undefined) throw new Error(`e9-diff: missing VM export '${entryName}'`);
  const exportMeta = compiled.tmeta?.exports?.[entryName];
  const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entryName);
  const vmArgs = ['--run', String(fnIdx)];
  if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
    const inits = compiled.initFnIndices.filter((i) => i !== fnIdx);
    if (inits.length > 0) vmArgs.push('--init-fns', inits.join(','));
  }
  if (unfused) vmArgs.push('--unfused');
  vmArgs.push('--fuel', String(fuel));
  if (normalizedArgs.length > 0) vmArgs.push('--args', normalizedArgs.join(','));

  const run = spawnSync(vmExe, vmArgs, {
    input: compiled.bytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`e9-diff: tsfg-vm failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  return parseStdoutWithJsonResult(run.stdout.toString('utf8')).result;
}

function runAotCaseFromArtifact(artifact, entryName, rawArgs, fuel = 100000) {
  const exportMeta = artifact.aotMeta?.exports?.[entryName] ?? artifact.compiled?.tmeta?.exports?.[entryName];
  const normalizedArgs = validateAndNormalizeCliArgs(rawArgs, exportMeta?.paramTypes, entryName);
  const runArgs = ['--entry', entryName, '--fuel', String(fuel)];
  if (normalizedArgs.length > 0) runArgs.push('--args', normalizedArgs.join(','));

  const run = spawnSync(artifact.exePath, runArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  const rawOut = run.stdout.toString('utf8');
  const parsed = parseStdoutWithJsonResult(rawOut);
  if (run.status !== 0 && !(run.status === 2 && (parsed.result.status === 'trap' || parsed.result.status === 'managed_exception'))) {
    throw new Error(`e9-diff: AOT exe failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  return parsed.result;
}

async function runSingleIsolatedMismatchCheck(source, prog, bins, workDir) {
  try {
    const compiled = compileTsSourceToR05Bytecode(source, {
      filePath: '/src/reduce_cand.ts',
      entries: [prog.entry],
      frontend: bins.frontendExe,
      core: bins.coreIrExe,
    });
    const vmFused = normalizeTsTierOutcome(
      runVmCaseFromCompiled(bins.vmExe, compiled, prog.entry, prog.args, false),
      prog.returnKind,
    );
    const aotRun = await runTsOnWindowsAot(source, {
      entry: prog.entry,
      entries: [prog.entry],
      args: prog.args,
      profile: 'release',
      emitPdb: false,
      outDir: path.join(workDir, `red_${Date.now()}`),
      tag: 'reduce_o2',
      frontend: bins.frontendExe,
      core: bins.coreIrExe,
      runtimeLib: bins.runtimeLib,
    });
    const aotO2 = normalizeTsTierOutcome(aotRun.result, prog.returnKind);
    return !compareStrictTsOutcomes(vmFused, { aot_release_o2: aotO2 }).ok;
  } catch {
    return false;
  }
}

/**
 * Execute >= 100 randomized differential R01 TypeScript programs (VM unfused === VM fused ===
 * AOT -O2 === Independent Oracle) via `generator.mjs`, auto-invoking `reducer.mjs` on mismatch.
 */
export async function runDifferentialFuzz(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x55aa33cc);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const batchSize = Math.max(1, Math.min(20, opts.batchSize ?? 10));
  const workDir = opts.workDir ?? path.join(resolveTempDir('e9-diff-fuzz'), `s${cfg.seed}_${process.pid}`);
  await mkdir(workDir, { recursive: true });

  const programs = [];
  for (let i = 0; i < cfg.diffIters; i++) {
    const spec = i < DIFF_SCHEDULE.length ? DIFF_SCHEDULE[i] : rng.pick(DIFF_SCHEDULE);
    const progSeed = (cfg.seed + Math.imul(i + 1, 2654435761)) >>> 0;
    const prog = generateSeededTsProgram(progSeed, {
      category: spec.category,
      variant: spec.variant,
    });
    programs.push({ index: i, ...prog });
  }

  const categoryCounts = Object.create(null);
  const failures = [];
  let passedCount = 0;

  try {
    for (let start = 0; start < programs.length; start += batchSize) {
      const batch = programs.slice(start, start + batchSize);
      const batchId = Math.floor(start / batchSize);
      const additionalFiles = [];
      const wrapperLines = [];
      const entries = [];

      for (let j = 0; j < batch.length; j++) {
        const p = batch[j];
        const caseName = `case_${p.index}`;
        const modPath = `/src/${caseName}.ts`;
        additionalFiles.push({ path: modPath, content: p.source });
        const retType = p.returnKind === 'string' ? 'string' : p.returnKind;
        wrapperLines.push(`import { ${p.entry} as _f_${j} } from './${caseName}';`);
        wrapperLines.push(`export function ${caseName}(a: i32, b: i32): ${retType} { return _f_${j}(a, b); }`);
        entries.push(caseName);
      }

      const batchSource = `${wrapperLines.join('\n')}\n`;
      const batchDir = path.join(workDir, `batch_${batchId}`);
      const artifact = await compileTsToWindowsAot(batchSource, {
        filePath: '/src/batch.ts',
        additionalFiles,
        entry: entries[0],
        entries,
        mode: 'exe',
        profile: 'release',
        emitPdb: false,
        outDir: batchDir,
        tag: `diff_b${batchId}`,
        frontend: bins.frontendExe,
        core: bins.coreIrExe,
        runtimeLib: bins.runtimeLib,
      });

      for (let j = 0; j < batch.length; j++) {
        const p = batch[j];
        const caseName = entries[j];
        const oracle = evalTsReferenceOracle(p);
        const vmUnfusedRaw = runVmCaseFromCompiled(bins.vmExe, artifact.compiled, caseName, p.args, true);
        const vmFusedRaw = runVmCaseFromCompiled(bins.vmExe, artifact.compiled, caseName, p.args, false);
        const aotO2Raw = runAotCaseFromArtifact(artifact, caseName, p.args);

        const backends = {
          vm_unfused: normalizeTsTierOutcome(vmUnfusedRaw, p.returnKind),
          vm_fused: normalizeTsTierOutcome(vmFusedRaw, p.returnKind),
          aot_release_o2: normalizeTsTierOutcome(aotO2Raw, p.returnKind),
        };
        const verdict = compareStrictTsOutcomes(oracle, backends);
        categoryCounts[p.category] = (categoryCounts[p.category] ?? 0) + 1;

        if (verdict.ok) {
          passedCount++;
        } else {
          let reduced = null;
          try {
            reduced = await reduceFailingTsProgram(
              p.source,
              (cand) => runSingleIsolatedMismatchCheck(cand, p, bins, path.join(workDir, `reduce_${p.index}`)),
              { frontendExe: bins.frontendExe },
            );
          } catch {
            reduced = null;
          }
          failures.push({
            index: p.index,
            seed: p.seed,
            category: p.category,
            variant: p.variant,
            args: p.args,
            mismatches: verdict.mismatches,
            backends,
            oracle,
            reduced,
          });
        }
      }
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }

  return {
    ok: failures.length === 0 && passedCount === programs.length,
    seed: cfg.seed,
    totalCases: programs.length,
    passedCount,
    categoriesCovered: Object.keys(categoryCounts).sort(),
    categoryCounts,
    failures,
  };
}

/**
 * Explicit self-test proving both `reduceFailingTsProgram` and `reduceFailingProgram`
 * automatically shrink synthetic failing programs while keeping valid syntax/SSA.
 */
export async function runSyntheticReducerSelfTest(opts = {}) {
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const cfg = resolveFuzzConfig(opts);

  const syntheticTs = `function deadOne(x: i32): i32 {
  const y: i32 = x * 13 + 777;
  return y;
}
function deadTwo(a: i32, b: i32): i32 {
  return a - b + 555;
}
export function entry(a: i32, b: i32): i32 {
  let acc: i32 = 424242;
  acc = acc + a;
  acc = acc + 9876;
  const faultTrigger: i32 = b * 31337;
  acc = acc + faultTrigger;
  return acc;
}
`;
  const tsReduced = await reduceFailingTsProgram(
    syntheticTs,
    async (src) =>
      src.includes('export function entry(') &&
      src.includes('const faultTrigger: i32') &&
      src.includes('return acc;'),
    { frontendExe: bins.frontendExe },
  );

  const dialectProg = generateSeededProgram(cfg.seed ^ 0x9999, { kind: 'i32', length: 14 });
  dialectProg.functions[0].ops.splice(7, 0, {
    op: 'tsfg.rem_i32',
    result: 'synthetic_bug_rem',
    type: 'i32',
    attrs: {},
    operands: ['a', 'b'],
  });
  const dialectReduced = await reduceFailingProgram(
    dialectProg,
    async (cand) => cand.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32'),
  );

  const ok =
    tsReduced.reducedLineCount < tsReduced.originalLineCount &&
    tsReduced.reducedSource.includes('export function entry(') &&
    tsReduced.reducedSource.includes('faultTrigger') &&
    !tsReduced.reducedSource.includes('deadOne') &&
    !tsReduced.reducedSource.includes('9876') &&
    dialectReduced.reducedOpCount <= 4 &&
    dialectReduced.reduced.functions[0].ops.some((o) => o.op === 'tsfg.rem_i32');

  return { ok, tsReduced, dialectReduced };
}

// ============================================================================
// Campaign 3: Concurrent Hot-Reload + Moving GC + .tmeta + ECS Cancel / Arena OOM
// ============================================================================
/**
 * High-churn stress campaign delegating to `./churn-stress.mjs`:
 *   A. Live `tsfg-runtime --serve` hot-reload (valid bytecode/native/rollback + invalid rejections),
 *      `.tmeta` live tweaks (valid + transactional rollback + stale handles), and 4-worker ECS steps;
 *   B. Native multi-threaded Zig runtime stress probe with `gc_stress_interval = 16`, concurrent
 *      `FunctionCell` readers vs writer patches, ECS `CancelToken` cancellation, `ValueArena`
 *      OOM/epoch traps, and `DebugAllocator` zero-leak verification.
 */
export async function runConcurrentChurnStress(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const rng = createSeededRng(cfg.seed ^ 0x77cc55aa);
  const bins = opts.bins ?? await ensureFuzzBinaries(opts);
  const workDir = opts.workDir ?? path.join(resolveTempDir('e9-churn-stress'), `s${cfg.seed}_${process.pid}`);
  return runConcurrentChurnStressWithDeps({ cfg, rng, bins, workDir });
}

/**
 * Run all 3 adversarial E9 fuzz & stress campaigns under a single shared seed.
 */
export async function runAllAdversarialCampaigns(opts = {}) {
  const cfg = resolveFuzzConfig(opts);
  const bins = await ensureFuzzBinaries(opts);
  const bytecode = await runBytecodeMutationFuzz({ ...cfg, ...opts, bins });
  const differential = await runDifferentialFuzz({ ...cfg, ...opts, bins });
  const reducerSelfTest = await runSyntheticReducerSelfTest({ ...cfg, ...opts, bins });
  const stress = await runConcurrentChurnStress({ ...cfg, ...opts, bins });
  return {
    ok: bytecode.ok && differential.ok && reducerSelfTest.ok && stress.ok,
    config: cfg,
    bytecode,
    differential,
    reducerSelfTest,
    stress,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const argVal = (flag) => {
    const idx = process.argv.indexOf(flag);
    return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : undefined;
  };
  const overrides = {};
  const s = parseEnvInt(argVal('--seed'));
  if (s !== undefined) overrides.seed = s;
  const bi = parseEnvInt(argVal('--iters'));
  if (bi !== undefined) overrides.bytecodeIters = bi;
  const di = parseEnvInt(argVal('--diff-iters'));
  if (di !== undefined) overrides.diffIters = di;
  const sr = parseEnvInt(argVal('--stress-rounds'));
  if (sr !== undefined) overrides.stressRounds = sr;

  const summary = await runAllAdversarialCampaigns(overrides);
  process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
  if (!summary.ok) process.exit(1);
}
