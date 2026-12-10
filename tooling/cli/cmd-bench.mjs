// SPDX-License-Identifier: MIT
// Standardized `tsfgc bench` Benchmark Suite & VM/AOT Equivalence Harness.
// Evaluates 5 built-in workloads (or user-provided `.ts` files/directories) across:
//   - Predecoded fused VM (`tsfg-vm.exe --bench`)
//   - Predecoded unfused VM (`tsfg-vm.exe --bench --unfused`)
//   - Native Windows x64 AOT (`-O2`, x86-64-v2)
// Verifies bit-exact `VM(fused) === VM(unfused) === AOT` equivalence and reports
// throughput, speedup ratios, load-time predecode memory, GC alloc counts, and 5-stage compile timings.
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  compileTsSourceToR05Bytecode,
  ensureR05VmBinary,
  parseStdoutWithJsonResult,
  validateAndNormalizeCliArgs,
} from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';

/**
 * @typedef {{
 *   id: string,
 *   title: string,
 *   category: string,
 *   entry: string,
 *   args: string[],
 *   fuel: number,
 *   defaultIters: number,
 *   rowsProcessed?: number,
 *   source: string,
 *   filePath?: string,
 * }} BenchWorkload
 */

/** @type {readonly BenchWorkload[]} */
export const STANDARD_BENCH_WORKLOADS = Object.freeze([
  {
    id: 'scalar-loop',
    title: 'Dense scalar numerical loop',
    category: 'scalar',
    entry: 'main',
    args: ['20000'],
    fuel: 200000,
    defaultIters: 5,
    source: [
      '// SPDX-License-Identifier: MIT',
      'export function main(n: i32): i32 {',
      '  let acc: i32 = 17;',
      '  let fsum: f32 = 0.0;',
      '  const stepF: f32 = 0.25;',
      '  for (let i: i32 = 0; i < n; i++) {',
      '    acc = acc + (i * 3 - 1);',
      '    acc = acc ^ (i + 7);',
      '    fsum = fsum + stepF;',
      '  }',
      '  return acc + toI32(fsum);',
      '}',
      '',
    ].join('\n'),
  },
  {
    id: 'poly-dispatch',
    title: 'Polymorphic object & closure dispatch',
    category: 'dispatch',
    entry: 'main',
    args: ['400'],
    fuel: 200000,
    defaultIters: 5,
    source: [
      '// SPDX-License-Identifier: MIT',
      'class Shape {',
      '  x: i32;',
      '  y: i32;',
      '  constructor(x: i32, y: i32) {',
      '    this.x = x;',
      '    this.y = y;',
      '  }',
      '  score(k: i32): i32 {',
      '    return this.x + this.y + k;',
      '  }',
      '}',
      'class Circle extends Shape {',
      '  r: i32;',
      '  constructor(x: i32, y: i32, r: i32) {',
      '    super(x, y);',
      '    this.r = r;',
      '  }',
      '  score(k: i32): i32 {',
      '    this.x += 1;',
      '    return this.x * k + this.y + this.r;',
      '  }',
      '}',
      'class Rect extends Shape {',
      '  w: i32;',
      '  constructor(x: i32, y: i32, w: i32) {',
      '    super(x, y);',
      '    this.w = w;',
      '  }',
      '  score(k: i32): i32 {',
      '    this.y += 2;',
      '    return this.x + this.y * k + this.w;',
      '  }',
      '}',
      'function makeMixer(seed: i32): (v: i32) => i32 {',
      '  let state: i32 = seed;',
      '  function apply(v: i32): i32 {',
      '    state = state + v;',
      '    return state;',
      '  }',
      '  return apply;',
      '}',
      'export function main(rounds: i32): i32 {',
      '  const a: Shape = new Circle(3, 5, 7);',
      '  const b: Shape = new Rect(4, 6, 9);',
      '  const mix: (v: i32) => i32 = makeMixer(11);',
      '  let total: i32 = 0;',
      '  for (let i: i32 = 0; i < rounds; i++) {',
      '    const s: Shape = (i & 1) === 0 ? a : b;',
      '    total = total + mix(s.score(3));',
      '  }',
      '  return total;',
      '}',
      '',
    ].join('\n'),
  },
  {
    id: 'zero-gc-span',
    title: 'Zero-GC Scratch/Span batch loop',
    category: 'span',
    entry: 'main',
    args: ['100'],
    fuel: 500000,
    defaultIters: 5,
    source: [
      '// SPDX-License-Identifier: MIT',
      'function buildScratch(halfLen: i32): i32[] {',
      '  const out: i32[] = [];',
      '  for (let i: i32 = 0; i < halfLen; i++) {',
      '    out.push((i * 7 + 3) & 255);',
      '  }',
      '  for (let i: i32 = 0; i < halfLen; i++) {',
      '    out.push(0);',
      '  }',
      '  return out;',
      '}',
      'const SCRATCH_BUF: i32[] = buildScratch(256);',
      '@no_gc',
      '@no_host_io',
      'function spanBatchKernel(buf: Span<i32>, rounds: i32): i32 {',
      '  let acc: i32 = 0;',
      '  const half: u32 = 256;',
      '  for (let r: i32 = 0; r < rounds; r++) {',
      '    for (let i: u32 = 0; i < half; i++) {',
      '      const v: i32 = buf[i];',
      '      buf[i + half] = v + r;',
      '      acc = acc + v;',
      '    }',
      '    acc = acc + buf[256];',
      '  }',
      '  return acc;',
      '}',
      '@no_gc',
      '@no_host_io',
      'function spanChecksum(rd: ReadSpan<i32>): i32 {',
      '  let sum: i32 = rd[0];',
      '  const len: u32 = rd.length;',
      '  for (let i: u32 = 0; i < len; i++) {',
      '    sum = sum + rd[i];',
      '  }',
      '  return sum;',
      '}',
      'export function main(rounds: i32): i32 {',
      '  let total: i32 = 0;',
      '  {',
      '    const wr: Span<i32> = mutSpan(SCRATCH_BUF, 0, 512);',
      '    total = spanBatchKernel(wr, rounds);',
      '  }',
      '  {',
      '    const rd: ReadSpan<i32> = readSpan(SCRATCH_BUF, 256, 256);',
      '    total = total + spanChecksum(rd);',
      '  }',
      '  return total;',
      '}',
      '',
    ].join('\n'),
  },
  {
    id: 'ecs-soa-integrate',
    title: 'ECS 100k-row SoA integrate',
    category: 'ecs-soa',
    entry: 'main',
    args: ['100'],
    fuel: 1000000,
    defaultIters: 3,
    rowsProcessed: 100000,
    source: [
      '// SPDX-License-Identifier: MIT',
      'const ROW_COUNT: u32 = 1000;',
      'function buildSoaArena(rows: i32): f32[] {',
      '  const out: f32[] = [];',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * 0.25 + 1.0); }',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * -0.125 + 2.0); }',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(0.0); }',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(0.0); }',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * 0.0625 + 1.5); }',
      '  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * -0.03125 - 0.5); }',
      '  return out;',
      '}',
      'const SOA_ARENA: f32[] = buildSoaArena(1000);',
      '@no_gc',
      '@no_host_io',
      'function integrateSoa(soa: Span<f32>, ticks: i32): f32 {',
      '  const n: u32 = ROW_COUNT;',
      '  const offPy0: u32 = 1000;',
      '  const offPx: u32 = 2000;',
      '  const offPy: u32 = 3000;',
      '  const offVx: u32 = 4000;',
      '  const offVy: u32 = 5000;',
      '  for (let i: u32 = 0; i < n; i++) {',
      '    soa[offPx + i] = soa[i];',
      '    soa[offPy + i] = soa[offPy0 + i];',
      '  }',
      '  const dt: f32 = 0.015625;',
      '  for (let t: i32 = 0; t < ticks; t++) {',
      '    for (let i: u32 = 0; i < n; i++) {',
      '      soa[offPx + i] = soa[offPx + i] + soa[offVx + i] * dt;',
      '      soa[offPy + i] = soa[offPy + i] + soa[offVy + i] * dt;',
      '    }',
      '  }',
      '  let checksum: f32 = 0.0;',
      '  for (let i: u32 = 0; i < n; i++) {',
      '    checksum = checksum + soa[offPx + i];',
      '    checksum = checksum + soa[offPy + i];',
      '  }',
      '  return checksum;',
      '}',
      'export function main(ticks: i32): f32 {',
      '  const soa: Span<f32> = mutSpan(SOA_ARENA, 0, 6000);',
      '  return integrateSoa(soa, ticks);',
      '}',
      '',
    ].join('\n'),
  },
  {
    id: 'binary-codec',
    title: 'Endian binary/array processing',
    category: 'binary',
    entry: 'main',
    args: ['40'],
    fuel: 500000,
    defaultIters: 5,
    source: [
      '// SPDX-License-Identifier: MIT',
      'const PACKET_BYTES: u32 = 1024;',
      'function makeByteBuf(len: i32): u8[] {',
      '  const out: u8[] = [];',
      '  for (let i: i32 = 0; i < len; i++) {',
      '    out.push(wrapU8(0));',
      '  }',
      '  return out;',
      '}',
      'const PKT_BUF: u8[] = makeByteBuf(1024);',
      '@no_gc',
      '@no_host_io',
      'function writeU32LE(buf: Span<u8>, off: u32, v: u32): void {',
      '  buf[off] = wrapU8(v & 255);',
      '  buf[off + 1] = wrapU8((v >>> 8) & 255);',
      '  buf[off + 2] = wrapU8((v >>> 16) & 255);',
      '  buf[off + 3] = wrapU8((v >>> 24) & 255);',
      '}',
      '@no_gc',
      '@no_host_io',
      'function readU32LE(buf: Span<u8>, off: u32): u32 {',
      '  const b0: u32 = wrapU32(buf[off]);',
      '  const b1: u32 = wrapU32(buf[off + 1]);',
      '  const b2: u32 = wrapU32(buf[off + 2]);',
      '  const b3: u32 = wrapU32(buf[off + 3]);',
      '  return wrapU32(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24));',
      '}',
      '@no_gc',
      '@no_host_io',
      'function writeU32BE(buf: Span<u8>, off: u32, v: u32): void {',
      '  buf[off] = wrapU8((v >>> 24) & 255);',
      '  buf[off + 1] = wrapU8((v >>> 16) & 255);',
      '  buf[off + 2] = wrapU8((v >>> 8) & 255);',
      '  buf[off + 3] = wrapU8(v & 255);',
      '}',
      '@no_gc',
      '@no_host_io',
      'function readU32BE(buf: Span<u8>, off: u32): u32 {',
      '  const b0: u32 = wrapU32(buf[off]);',
      '  const b1: u32 = wrapU32(buf[off + 1]);',
      '  const b2: u32 = wrapU32(buf[off + 2]);',
      '  const b3: u32 = wrapU32(buf[off + 3]);',
      '  return wrapU32((b0 << 24) | (b1 << 16) | (b2 << 8) | b3);',
      '}',
      '@no_gc',
      '@no_host_io',
      'function encodeBatch(buf: Span<u8>, round: u32): void {',
      '  for (let i: u32 = 0; i < 64; i++) {',
      '    const base: u32 = i * 16;',
      '    const id: u32 = wrapU32(round * 64 + i + 1);',
      '    const flags: u32 = wrapU32((id * 2654435) ^ 1431655765);',
      '    const valF: f32 = toF32(i) * 0.5 + toF32(round) * 0.25;',
      '    writeU32LE(buf, base, id);',
      '    writeU32BE(buf, base + 4, flags);',
      '    writeU32LE(buf, base + 8, f32ToU32Bits(valF));',
      '    writeU32BE(buf, base + 12, wrapU32(id ^ flags));',
      '  }',
      '}',
      '@no_gc',
      '@no_host_io',
      'function decodeBatch(buf: Span<u8>): u32 {',
      '  let hash: u32 = 2166136261;',
      '  for (let i: u32 = 0; i < 64; i++) {',
      '    const base: u32 = i * 16;',
      '    const id: u32 = readU32LE(buf, base);',
      '    const flags: u32 = readU32BE(buf, base + 4);',
      '    const fbits: u32 = readU32LE(buf, base + 8);',
      '    const fval: f32 = u32BitsToF32(fbits);',
      '    const tag: u32 = readU32BE(buf, base + 12);',
      '    const check: u32 = wrapU32(id ^ flags ^ tag ^ f32ToU32Bits(fval + 1.0));',
      '    hash = wrapU32((hash ^ check) * 16777619);',
      '  }',
      '  return hash;',
      '}',
      'export function main(rounds: i32): u32 {',
      '  const buf: Span<u8> = mutSpan(PKT_BUF, 0, PACKET_BYTES);',
      '  let total: u32 = 0;',
      '  for (let r: i32 = 0; r < rounds; r++) {',
      '    encodeBatch(buf, wrapU32(r));',
      '    total = wrapU32(total ^ decodeBatch(buf));',
      '  }',
      '  return total;',
      '}',
      '',
    ].join('\n'),
  },
]);

function round2(n) {
  return Math.round(n * 100) / 100;
}

function round3(n) {
  return Math.round(n * 1000) / 1000;
}

function extractCanonicalOutcome(raw) {
  const tag = Number(raw?.tag ?? 0);
  return {
    status: String(raw?.status ?? 'unknown'),
    tag,
    i32: Number(raw?.i32 ?? 0),
    u32: Number(raw?.u32 ?? 0),
    i64Str: String(raw?.i64Str ?? '0'),
    u64Str: String(raw?.u64Str ?? '0'),
    f32Bits: String(raw?.f32Bits ?? '00000000'),
    f64Bits: String(raw?.f64Bits ?? '0000000000000000'),
    bool: Boolean(raw?.bool),
    fuelConsumed: Number(raw?.fuelConsumed ?? 0),
  };
}

function outcomesEquivalent(a, b) {
  if (a.status !== b.status || a.tag !== b.tag) return false;
  if (a.fuelConsumed !== b.fuelConsumed) return false;
  switch (a.tag) {
    case 2: return a.bool === b.bool;
    case 3: return a.i32 === b.i32;
    case 4: return a.f64Bits === b.f64Bits;
    case 10: return a.i64Str === b.i64Str;
    case 11: return a.u32 === b.u32;
    case 12: return a.u64Str === b.u64Str;
    case 13: return a.f32Bits === b.f32Bits;
    default: return a.i32 === b.i32;
  }
}

function runVmCli(vmExe, tbcBytes, vmArgs) {
  const run = spawnSync(vmExe, vmArgs, {
    input: tbcBytes,
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`tsfgc bench: tsfg-vm failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  return parseStdoutWithJsonResult(run.stdout.toString('utf8')).result;
}

function runAotExeBench(exePath, entry, args, fuel, iters, warmup) {
  const cliArgs = [
    '--entry', entry,
    '--fuel', String(fuel),
    '--bench-iters', String(iters),
    '--bench-warmup', String(warmup),
  ];
  if (args.length > 0) cliArgs.push('--args', args.join(','));
  const t0 = process.hrtime.bigint();
  const run = spawnSync(exePath, cliArgs, {
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  const wallNs = process.hrtime.bigint() - t0;
  if (run.status !== 0) {
    throw new Error(`tsfgc bench: AOT exe failed (exit ${run.status}): ${run.stderr.toString('utf8').trim()}`);
  }
  const { result } = parseStdoutWithJsonResult(run.stdout.toString('utf8'));
  const elapsedNs = typeof result?.elapsedNs === 'number' && result.elapsedNs >= 0
    ? BigInt(Math.round(result.elapsedNs))
    : wallNs;
  return { result, elapsedNs };
}

/**
 * Resolve benchmark workloads from optional filter, `.ts` file, or directory.
 * @param {string | null | undefined} filter
 * @returns {Promise<BenchWorkload[]>}
 */
export async function selectBenchWorkloads(filter) {
  if (!filter) return [...STANDARD_BENCH_WORKLOADS];

  const resolvedPath = path.resolve(filter);
  if (existsSync(resolvedPath)) {
    const st = statSync(resolvedPath);
    if (st.isFile() && resolvedPath.endsWith('.ts')) {
      const source = await readFile(resolvedPath, 'utf8');
      return [{
        id: path.basename(resolvedPath, '.ts'),
        title: `Custom benchmark (${path.basename(resolvedPath)})`,
        category: 'custom',
        entry: 'main',
        args: [],
        fuel: 500000,
        defaultIters: 5,
        source,
        filePath: resolvedPath,
      }];
    }
    if (st.isDirectory()) {
      const files = readdirSync(resolvedPath)
        .filter((f) => f.endsWith('.ts'))
        .sort();
      if (files.length === 0) {
        throw new TypeError(`tsfgc bench: no .ts files found in directory '${filter}'`);
      }
      /** @type {BenchWorkload[]} */
      const out = [];
      for (const f of files) {
        const abs = path.join(resolvedPath, f);
        out.push({
          id: path.basename(f, '.ts'),
          title: `Custom benchmark (${f})`,
          category: 'custom',
          entry: 'main',
          args: [],
          fuel: 500000,
          defaultIters: 5,
          source: await readFile(abs, 'utf8'),
          filePath: abs,
        });
      }
      return out;
    }
  }

  const tokens = String(filter)
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
  const matched = STANDARD_BENCH_WORKLOADS.filter((w) =>
    tokens.some((tok) => w.id.toLowerCase().includes(tok) || w.category.toLowerCase().includes(tok)),
  );
  if (matched.length === 0) {
    const names = STANDARD_BENCH_WORKLOADS.map((w) => w.id).join(', ');
    throw new TypeError(`tsfgc bench: no benchmark matched filter '${filter}'. Built-in suites: ${names}`);
  }
  return matched;
}

/**
 * Execute a single benchmark workload across VM (fused & unfused) and AOT (-O2),
 * verifying exact equivalence and collecting throughput, predecode memory, GC, and compile timings.
 * @param {BenchWorkload} workload
 * @param {{ vmExe: string, workDir: string, iters?: number, warmup?: number }} ctx
 */
async function runSingleWorkload(workload, ctx) {
  const iters = ctx.iters ?? workload.defaultIters;
  const warmup = ctx.warmup ?? 1;
  const virtualFile = workload.filePath ?? `/src/bench_${workload.id.replace(/[^a-z0-9_]/gi, '_')}.ts`;

  // 1. Compile TypeScript -> Bytecode v3 + Windows x64 AOT (-O2, x86-64-v2)
  const aotArtifact = await compileTsToWindowsAot(workload.source, {
    filePath: virtualFile,
    entry: workload.entry,
    entries: [workload.entry],
    mode: 'exe',
    profile: 'release',
    emitPdb: false,
    outDir: path.join(ctx.workDir, workload.id.replace(/[^a-z0-9_-]/gi, '_')),
    tag: `bench_${workload.id.replace(/[^a-z0-9_]/gi, '_')}`,
  });

  const compiled = aotArtifact.compiled ?? compileTsSourceToR05Bytecode(workload.source, {
    filePath: virtualFile,
    entries: [workload.entry],
  });
  const fnIdx = compiled.exportsByName.get(workload.entry);
  if (fnIdx === undefined) {
    throw new TypeError(`tsfgc bench: exported function '${workload.entry}' not found in workload '${workload.id}'`);
  }
  const exportMeta = compiled.tmeta?.exports?.[workload.entry];
  const normalizedArgs = validateAndNormalizeCliArgs(workload.args, exportMeta?.paramTypes, workload.entry);

  const initArgs = [];
  if (compiled.initFnIndices && compiled.initFnIndices.length > 0) {
    const filtered = compiled.initFnIndices.filter((i) => i !== fnIdx);
    if (filtered.length > 0) initArgs.push('--init-fns', filtered.join(','));
  } else if (compiled.initFnIndex !== null && compiled.initFnIndex !== fnIdx) {
    initArgs.push('--init-fn', String(compiled.initFnIndex));
  }
  const argFlags = normalizedArgs.length > 0 ? ['--args', normalizedArgs.join(',')] : [];

  // 2. Single-call exact equivalence check (VM fused === VM unfused === AOT)
  const verifyInfo = runVmCli(ctx.vmExe, compiled.bytes, ['--verify-only']);
  const vmRunFused = runVmCli(ctx.vmExe, compiled.bytes, [
    '--run', String(fnIdx), ...initArgs, '--fuel', String(workload.fuel), ...argFlags,
  ]);
  const vmRunUnfused = runVmCli(ctx.vmExe, compiled.bytes, [
    '--run', String(fnIdx), '--unfused', ...initArgs, '--fuel', String(workload.fuel), ...argFlags,
  ]);

  // 3. Timed VM fused & unfused steady-state benchmark loops
  const vmBenchFused = runVmCli(ctx.vmExe, compiled.bytes, [
    '--bench', String(fnIdx), String(iters), '--warmup', String(warmup), ...initArgs, '--fuel', String(workload.fuel), ...argFlags,
  ]);
  const vmBenchUnfused = runVmCli(ctx.vmExe, compiled.bytes, [
    '--bench', String(fnIdx), String(iters), '--warmup', String(warmup), '--unfused', ...initArgs, '--fuel', String(workload.fuel), ...argFlags,
  ]);

  // 4. Timed AOT execution (single-call equivalence + in-process warmup & measured loop)
  const aotRun = runAotExeBench(aotArtifact.exePath, workload.entry, normalizedArgs, workload.fuel, iters, warmup);
  const aotElapsedNs = aotRun.elapsedNs;
  const aotFirstResult = aotRun.result;

  const fusedCanon = extractCanonicalOutcome(vmRunFused);
  const unfusedCanon = extractCanonicalOutcome(vmRunUnfused);
  const aotCanon = extractCanonicalOutcome(aotFirstResult);

  const vmFusedVsUnfused = outcomesEquivalent(fusedCanon, unfusedCanon) &&
    Number(vmRunFused.instructions ?? 0) === Number(vmRunUnfused.instructions ?? 0);
  const vmVsAot = outcomesEquivalent(fusedCanon, aotCanon);
  const eqOk = fusedCanon.status === 'ok' && vmFusedVsUnfused && vmVsAot;

  const fusedMs = Math.max(0.001, Number(vmBenchFused.elapsedNs ?? 0) / 1e6);
  const unfusedMs = Math.max(0.001, Number(vmBenchUnfused.elapsedNs ?? 0) / 1e6);
  const aotMs = Math.max(0.001, Number(aotElapsedNs) / 1e6);

  const fusedAvgMs = fusedMs / iters;
  const unfusedAvgMs = unfusedMs / iters;
  const aotAvgMs = aotMs / iters;

  return {
    id: workload.id,
    title: workload.title,
    category: workload.category,
    ...(workload.rowsProcessed ? { rowsProcessed: workload.rowsProcessed } : {}),
    equivalence: {
      ok: eqOk,
      vmFusedVsUnfused,
      vmVsAot,
      vmFusedResult: fusedCanon,
      vmUnfusedResult: unfusedCanon,
      aotResult: aotCanon,
    },
    vmFused: {
      iters,
      elapsedMs: round3(fusedMs),
      avgMs: round3(fusedAvgMs),
      opsPerSec: round2(1000 / fusedAvgMs),
      instructions: Number(vmBenchFused.instructions ?? vmRunFused.instructions ?? 0),
      fuelConsumed: Number(vmBenchFused.fuelConsumed ?? vmRunFused.fuelConsumed ?? 0),
    },
    vmUnfused: {
      iters,
      elapsedMs: round3(unfusedMs),
      avgMs: round3(unfusedAvgMs),
      opsPerSec: round2(1000 / unfusedAvgMs),
      instructions: Number(vmBenchUnfused.instructions ?? vmRunUnfused.instructions ?? 0),
      fuelConsumed: Number(vmBenchUnfused.fuelConsumed ?? vmRunUnfused.fuelConsumed ?? 0),
    },
    aot: {
      iters,
      elapsedMs: round3(aotMs),
      avgMs: round3(aotAvgMs),
      opsPerSec: round2(1000 / aotAvgMs),
      fuelConsumed: aotCanon.fuelConsumed,
    },
    speedup: {
      fusedVsUnfused: round3(unfusedMs / fusedMs),
      aotVsVmFused: round3(fusedMs / aotMs),
    },
    predecode: {
      rawTbcBytes: Number(verifyInfo.rawTbcBytes ?? compiled.bytes.length),
      hotUnfusedBytes: Number(verifyInfo.hotUnfusedBytes ?? 0),
      hotFusedBytes: Number(verifyInfo.hotFusedBytes ?? 0),
      coldSideTableBytes: Number(verifyInfo.coldSideTableBytes ?? 0),
      totalPredecodeBytes: Number(verifyInfo.predecodeBytes ?? 0),
      unfusedInstCount: Number(verifyInfo.unfusedInstCount ?? 0),
      fusedInstCount: Number(verifyInfo.fusedInstCount ?? 0),
      fusedSuperinstructions: Number(verifyInfo.fusedSuperinstructions ?? 0),
      fusionSkippedByTarget: Number(verifyInfo.fusionSkippedByTarget ?? 0),
      fusionBreakdown: verifyInfo.fusionBreakdown ?? {},
    },
    gc: {
      allocCount: Number(vmBenchFused.gcAllocCount ?? 0),
      allocPerIter: round2(Number(vmBenchFused.gcAllocCount ?? 0) / iters),
      minorCollections: Number(vmBenchFused.gcMinorCollections ?? 0),
      majorCollections: Number(vmBenchFused.gcMajorCollections ?? 0),
      liveBytes: Number(vmBenchFused.gcLiveBytes ?? 0),
    },
    compileTimingsMs: aotArtifact.timingsMs,
  };
}

/**
 * Format a compact human-readable benchmark table for non-`--json` runs.
 * @param {any} report
 */
export function formatBenchHumanSummary(report) {
  const lines = [
    `tsfgc bench (${report.target}) — ${report.workloadCount} workload(s), equivalence: ${report.allEquivalent ? 'PASS (VM === AOT)' : 'FAIL'}`,
    'Workload             | Eq   | VM Fused(ms) | VM Unfused(ms) | Fused/Unf | AOT(ms) | Predec(B) | FusedOps | GC Allocs | Compile(ms)',
    '---------------------+------+--------------+----------------+-----------+---------+-----------+----------+-----------+------------',
  ];
  for (const w of report.workloads) {
    const pad = (s, n) => String(s).padEnd(n, ' ');
    const rpad = (s, n) => String(s).padStart(n, ' ');
    lines.push(
      `${pad(w.id, 20)} | ${pad(w.equivalence.ok ? 'OK' : 'FAIL', 4)} | ${rpad(w.vmFused.avgMs.toFixed(3), 12)} | ${rpad(w.vmUnfused.avgMs.toFixed(3), 14)} | ${rpad(`${w.speedup.fusedVsUnfused.toFixed(2)}x`, 9)} | ${rpad(w.aot.avgMs.toFixed(2), 7)} | ${rpad(w.predecode.totalPredecodeBytes, 9)} | ${rpad(w.predecode.fusedSuperinstructions, 8)} | ${rpad(w.gc.allocCount, 9)} | ${rpad(w.compileTimingsMs.total.toFixed(1), 11)}`,
    );
  }
  lines.push(
    `Summary: fusedSuperinstructions=${report.summary.totalFusedSuperinstructions}, predecodeBytes=${report.summary.totalPredecodeBytes}, gcAllocs=${report.summary.totalGcAllocCount}, avgFusedVsUnfused=${report.summary.avgFusedVsUnfusedSpeedup.toFixed(2)}x`,
  );
  return lines.join('\n') + '\n';
}

/**
 * Execute `tsfgc bench` suite and return structured report + exit code.
 * @param {{ filter?: string | null, json?: boolean, reportPath?: string, iters?: number, warmup?: number }} opts
 */
export async function runBenchSuite(opts = {}) {
  const workloads = await selectBenchWorkloads(opts.filter);
  const vmExe = await ensureR05VmBinary();
  const workDir = path.join(resolveTempDir('tsfg-bench'), `run_${process.pid}_${Date.now()}`);
  await mkdir(workDir, { recursive: true });

  try {
    const results = [];
    for (const w of workloads) {
      results.push(await runSingleWorkload(w, {
        vmExe,
        workDir,
        iters: opts.iters,
        warmup: opts.warmup,
      }));
    }

    const allEquivalent = results.every((r) => r.equivalence.ok);
    const totalFusedSuperinstructions = results.reduce((s, r) => s + r.predecode.fusedSuperinstructions, 0);
    const totalPredecodeBytes = results.reduce((s, r) => s + r.predecode.totalPredecodeBytes, 0);
    const totalGcAllocCount = results.reduce((s, r) => s + r.gc.allocCount, 0);
    const avgFusedVsUnfusedSpeedup = results.length > 0
      ? round3(results.reduce((s, r) => s + r.speedup.fusedVsUnfused, 0) / results.length)
      : 1;

    const report = {
      status: allEquivalent ? 'ok' : 'equivalence_mismatch',
      schemaVersion: '1',
      target: WINDOWS_X64_TARGET.target,
      filter: opts.filter ?? null,
      workloadCount: results.length,
      allEquivalent,
      workloads: results,
      summary: {
        totalFusedSuperinstructions,
        totalPredecodeBytes,
        totalGcAllocCount,
        avgFusedVsUnfusedSpeedup,
        allEquivalent,
      },
    };

    if (opts.reportPath) {
      await mkdir(path.dirname(opts.reportPath), { recursive: true });
      await writeFile(opts.reportPath, JSON.stringify(report, null, 2) + '\n', 'utf8');
    }

    return { report, exitCode: allEquivalent ? 0 : 2 };
  } finally {
    await rm(workDir, { recursive: true, force: true }).catch(() => {});
  }
}
