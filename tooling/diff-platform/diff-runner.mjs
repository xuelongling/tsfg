// SPDX-License-Identifier: MIT
// R08 Cross-Backend Differential Runner & Domain-Specific Comparators:
//   1. Strict Equivalence Comparator (VM unfused === VM fused === AOT /O0 === AOT /O2 === Independent Oracle)
//   2. Full Real R01 TypeScript 5-Way Differential Runner (VM unfused, VM fused, AOT Debug -O0, AOT Release -O2, TS Reference Oracle)
//   3. Separate Non-Strict Domain Comparators (fast-math ULP tolerance, parallel reduction order, GPU tolerance)
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { runCoreIrUnified, runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { compileHirJsonToWindowsAotExe, runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { evalIndependentOracle, f64HexToNum, strToUtf16Units } from './generator.mjs';

const TRAP_NUM_TO_KIND = Object.freeze({
  1: 'fuel',
  2: 'depth',
  3: 'divide_zero',
  4: 'bounds',
  5: 'borrow_conflict',
  6: 'span_expired',
  7: 'span_readonly',
  8: 'span_escape',
  9: 'undefined_numeric',
  10: 'tdz',
  11: 'narrow',
  12: 'oom',
  13: 'invalid_handle',
  14: 'remainder_zero',
  15: 'shift_count',
  16: 'invalid_utf8',
});

const TRAP_STR_TO_KIND = Object.freeze({
  'r01-t-fuel': 'fuel',
  'r01-t-depth': 'depth',
  'r01-t-divide-zero': 'divide_zero',
  'r01-t-div-zero': 'divide_zero',
  'r01-t-bounds': 'bounds',
  'r01-t-borrow-conflict': 'borrow_conflict',
  'r01-t-span-expired': 'span_expired',
  'r01-t-span-readonly': 'span_readonly',
  'r01-t-span-escape': 'span_escape',
  'r01-t-undefined-numeric': 'undefined_numeric',
  'r01-t-tdz': 'tdz',
  'r01-t-narrow': 'narrow',
  'r01-t-oom': 'oom',
  'r01-t-invalid-handle': 'invalid_handle',
  'r01-t-remainder-zero': 'remainder_zero',
  'r01-t-shift-count': 'shift_count',
  'r01-t-invalid-utf8': 'invalid_utf8',
});

const TRAP_KIND_TO_NUM = Object.freeze(
  Object.fromEntries(Object.entries(TRAP_NUM_TO_KIND).map(([n, k]) => [k, Number(n)])),
);

/**
 * Normalize VM string trap code OR AOT numeric `TsfgTrapCode` into canonical trap kind.
 */
export function normalizeTrapKind(raw) {
  if (!raw || typeof raw !== 'object') return 'unknown';
  if (typeof raw.trapKind === 'string' && raw.trapKind.length > 0) return raw.trapKind;
  if (typeof raw.code === 'string' && raw.code.length > 0) {
    return TRAP_STR_TO_KIND[raw.code] ?? raw.code;
  }
  if (typeof raw.trap === 'number' && raw.trap > 0) {
    return TRAP_NUM_TO_KIND[raw.trap] ?? `trap_${raw.trap}`;
  }
  return 'unknown';
}

/**
 * Strict Execution Equivalence Comparator (for ordinary CPU/VM/AOT semantics).
 * NEVER accepts "two backends agree" — every backend MUST match the independent Semantic Oracle!
 */
export function compareStrictOutcomes(oracle, backends) {
  const mismatches = [];
  for (const [name, actual] of Object.entries(backends)) {
    if (actual.trap !== oracle.trap) {
      mismatches.push(`${name}: trap mismatch (oracle=${oracle.trap}, actual=${actual.trap})`);
      continue;
    }
    if (oracle.trap === 0) {
      if (oracle.kind === 'i32' && actual.value !== oracle.value) {
        mismatches.push(`${name}: i32 value mismatch (oracle=${oracle.value}, actual=${actual.value})`);
      } else if (oracle.kind === 'f64' && actual.bits !== oracle.bits) {
        mismatches.push(`${name}: f64 raw bits mismatch (oracle=${oracle.bits}, actual=${actual.bits})`);
      }
    }
  }
  return { mismatches, ok: mismatches.length === 0 };
}

/**
 * Normalize raw VM or AOT JSON execution output into a uniform strict outcome record.
 */
export function normalizeTsTierOutcome(raw, returnKind = 'i32') {
  const status = raw?.status ?? 'error';
  if (status === 'trap') {
    return { status: 'trap', returnKind, trapKind: normalizeTrapKind(raw) };
  }
  if (status === 'managed_exception') {
    return { status: 'managed_exception', returnKind, excTag: raw.tag ?? 0, excI32: raw.i32 | 0 };
  }
  if (status !== 'ok') {
    return { status, returnKind, raw };
  }
  const f64Hex = typeof raw.f64Bits === 'string' ? raw.f64Bits.toLowerCase().padStart(16, '0') : '0000000000000000';
  const f32Hex = typeof raw.f32Bits === 'string' ? raw.f32Bits.toLowerCase().padStart(8, '0') : f64Hex.slice(8);
  if (returnKind === 'f64') {
    return { status: 'ok', returnKind: 'f64', f64Bits: f64Hex };
  }
  if (returnKind === 'f32') {
    return { status: 'ok', returnKind: 'f32', f32Bits: f32Hex };
  }
  if (returnKind === 'i64') {
    const signed64 = BigInt.asIntN(64, BigInt('0x' + f64Hex));
    return { status: 'ok', returnKind: 'i64', i64: signed64.toString() };
  }
  if (returnKind === 'u64') {
    const unsigned64 = BigInt.asUintN(64, BigInt('0x' + f64Hex));
    return { status: 'ok', returnKind: 'u64', u64: unsigned64.toString() };
  }
  if (returnKind === 'u32') {
    return { status: 'ok', returnKind: 'u32', u32: (raw.u32 >>> 0) };
  }
  if (returnKind === 'bool') {
    const b = typeof raw.bool === 'boolean' ? raw.bool : (raw.i32 !== 0);
    return { status: 'ok', returnKind: 'bool', bool: b };
  }
  if (returnKind === 'string') {
    const units = Array.isArray(raw.stringUnits)
      ? raw.stringUnits
      : strToUtf16Units(typeof raw.str === 'string' ? raw.str : '');
    return {
      status: 'ok',
      returnKind: 'string',
      string: String.fromCharCode(...units),
      stringUnits: units,
    };
  }
  return { status: 'ok', returnKind: 'i32', i32: raw.i32 | 0 };
}

/**
 * Strict 5-Way Comparator for Real R01 TypeScript Programs:
 * Verifies bit-exact parity across ALL tiers against the independent reference oracle
 * (or against VM unfused when running custom user TS without a precomputed oracle).
 */
export function compareStrictTsOutcomes(oracle, backends) {
  const mismatches = [];
  const ref = oracle ?? backends.vm_unfused;
  if (!ref) {
    return { ok: false, mismatches: ['no reference oracle or baseline tier provided'] };
  }
  const rk = ref.returnKind ?? 'i32';

  for (const [tier, actual] of Object.entries(backends)) {
    if (!actual) {
      mismatches.push(`${tier}: missing execution result`);
      continue;
    }
    if (actual.status !== ref.status) {
      mismatches.push(`${tier}: status mismatch (expected=${ref.status}, actual=${actual.status})`);
      continue;
    }
    if (ref.status === 'trap') {
      const expKind = ref.trapKind ?? (ref.code || ref.trap ? normalizeTrapKind(ref) : undefined);
      const actKind = actual.trapKind ?? normalizeTrapKind(actual);
      if (expKind && actKind !== expKind) {
        mismatches.push(`${tier}: trapKind mismatch (expected=${expKind}, actual=${actKind})`);
      }
      continue;
    }
    if (ref.status === 'managed_exception') {
      if (ref.excI32 !== undefined && actual.excI32 !== ref.excI32) {
        mismatches.push(`${tier}: managed_exception payload mismatch (expected=${ref.excI32}, actual=${actual.excI32})`);
      }
      continue;
    }
    if (rk === 'f64') {
      if (actual.f64Bits !== ref.f64Bits) {
        mismatches.push(`${tier}: f64 bits mismatch (expected=${ref.f64Bits}, actual=${actual.f64Bits})`);
      }
    } else if (rk === 'f32') {
      if (actual.f32Bits !== ref.f32Bits) {
        mismatches.push(`${tier}: f32 bits mismatch (expected=${ref.f32Bits}, actual=${actual.f32Bits})`);
      }
    } else if (rk === 'i64') {
      if (actual.i64 !== ref.i64) {
        mismatches.push(`${tier}: i64 mismatch (expected=${ref.i64}, actual=${actual.i64})`);
      }
    } else if (rk === 'u64') {
      if (actual.u64 !== ref.u64) {
        mismatches.push(`${tier}: u64 mismatch (expected=${ref.u64}, actual=${actual.u64})`);
      }
    } else if (rk === 'u32') {
      if (actual.u32 !== ref.u32) {
        mismatches.push(`${tier}: u32 mismatch (expected=${ref.u32}, actual=${actual.u32})`);
      }
    } else if (rk === 'bool') {
      if (actual.bool !== ref.bool) {
        mismatches.push(`${tier}: bool mismatch (expected=${ref.bool}, actual=${actual.bool})`);
      }
    } else if (rk === 'string') {
      const expU = JSON.stringify(ref.stringUnits ?? []);
      const actU = JSON.stringify(actual.stringUnits ?? []);
      if (expU !== actU) {
        mismatches.push(`${tier}: string UTF-16 units mismatch (expected=${expU}, actual=${actU})`);
      }
    } else {
      if (actual.i32 !== ref.i32) {
        mismatches.push(`${tier}: i32 mismatch (expected=${ref.i32}, actual=${actual.i32})`);
      }
    }
  }
  return { mismatches, ok: mismatches.length === 0 };
}

/**
 * Separate Non-Strict Domain Comparator for fast-math, parallel reductions, and GPU kernels.
 * Enforces explicit ULP / absolute tolerance and NaN/Inf contracts without conflating with strict CPU equivalence!
 */
export function compareDomainRelaxedOutcomes(reference, candidate, contract) {
  const domain = contract.domain; // 'fast-math' | 'parallel-reduction' | 'gpu'
  if (!['fast-math', 'parallel-reduction', 'gpu'].includes(domain)) {
    throw new TypeError(`r08-comparator: unknown relaxed domain ${domain}`);
  }
  if (Number.isNaN(reference) || Number.isNaN(candidate)) {
    const ok = contract.allowNanBoth ? (Number.isNaN(reference) && Number.isNaN(candidate)) : false;
    return { absError: NaN, domain, ok, reason: ok ? '' : 'unexpected NaN under domain contract' };
  }
  if (!Number.isFinite(reference) || !Number.isFinite(candidate)) {
    const ok = reference === candidate;
    return { absError: Infinity, domain, ok, reason: ok ? '' : 'Inf mismatch under domain contract' };
  }
  const absError = Math.abs(reference - candidate);
  const relScale = Math.max(1.0, Math.abs(reference));
  const maxErr = (contract.absTolerance ?? 0) + (contract.relTolerance ?? 0) * relScale;
  const ok = absError <= maxErr;
  return {
    absError,
    domain,
    maxAllowedError: maxErr,
    ok,
    reason: ok ? '' : `absError ${absError} exceeded ${domain} bound ${maxErr}`,
  };
}

/**
 * Execute a real R01 TypeScript program across ALL 5 production execution tiers:
 *   1. VM unfused bytecode (`tsfg-vm --unfused`)
 *   2. VM fused bytecode (`tsfg-vm`)
 *   3. AOT Debug (`--opt=O0` MLIR->LLVM COFF `.obj` -> `.exe`)
 *   4. AOT Release (`--opt=O2` MLIR->LLVM COFF `.obj` -> `.exe`)
 *   5. Independent Reference Semantics Oracle
 */
export async function runTsFiveWayDiff(tsProgramOrSource, opts = {}) {
  const isObj = typeof tsProgramOrSource === 'object' && tsProgramOrSource !== null;
  const source = isObj ? tsProgramOrSource.source : String(tsProgramOrSource);
  const entry = opts.entry ?? (isObj ? tsProgramOrSource.entry : 'entry') ?? 'entry';
  const args = opts.args ?? (isObj ? tsProgramOrSource.args : []) ?? [];
  const returnKind = opts.returnKind ?? (isObj ? tsProgramOrSource.returnKind : 'i32') ?? 'i32';
  const oracle = opts.oracle ?? (isObj ? tsProgramOrSource.oracle : null) ?? null;
  const tagBase = opts.tag ?? `tsdiff_${isObj ? (tsProgramOrSource.category ?? 'prog') : 'prog'}_${isObj ? (tsProgramOrSource.seed ?? 0) : 0}`;
  const workDir = opts.workDir ?? path.join(resolveTempDir('r08-ts-diff'), tagBase);

  // Tier 1: R05 Zig VM (unfused)
  const vmUnfusedRun = await runTsOnR05ZigVm(source, {
    entry,
    entries: [entry],
    args,
    unfused: true,
    fuel: opts.fuel ?? 100000,
    vm: opts.vm,
    frontendExe: opts.frontendExe,
    coreIrExe: opts.coreIrExe,
  });

  // Tier 2: R05 Zig VM (superinstruction-fused)
  const vmFusedRun = await runTsOnR05ZigVm(source, {
    entry,
    entries: [entry],
    args,
    unfused: false,
    fuel: opts.fuel ?? 100000,
    vm: opts.vm,
    frontendExe: opts.frontendExe,
    coreIrExe: opts.coreIrExe,
  });

  // Tier 3: Windows x64 AOT Debug (`-O0` MLIR->LLVM COFF `.obj` -> `.exe`)
  const aotDebugRun = await runTsOnWindowsAot(source, {
    entry,
    entries: [entry],
    args,
    profile: 'debug',
    optimize: false,
    emitPdb: false,
    fuel: opts.fuel ?? 100000,
    tag: `${tagBase}_o0`,
    outDir: path.join(workDir, 'o0'),
    frontendExe: opts.frontendExe,
    coreIrExe: opts.coreIrExe,
  });

  // Tier 4: Windows x64 AOT Release (`-O2` MLIR->LLVM COFF `.obj` -> `.exe`)
  const aotReleaseRun = await runTsOnWindowsAot(source, {
    entry,
    entries: [entry],
    args,
    profile: 'release',
    optimize: true,
    emitPdb: false,
    fuel: opts.fuel ?? 100000,
    tag: `${tagBase}_o2`,
    outDir: path.join(workDir, 'o2'),
    frontendExe: opts.frontendExe,
    coreIrExe: opts.coreIrExe,
  });

  const backends = {
    vm_unfused: normalizeTsTierOutcome(vmUnfusedRun.result, returnKind),
    vm_fused: normalizeTsTierOutcome(vmFusedRun.result, returnKind),
    aot_debug_o0: normalizeTsTierOutcome(aotDebugRun.result, returnKind),
    aot_release_o2: normalizeTsTierOutcome(aotReleaseRun.result, returnKind),
  };
  if (oracle) {
    backends.reference_oracle = oracle;
  }

  const verdict = compareStrictTsOutcomes(oracle, backends);
  return {
    entry,
    args,
    returnKind,
    oracle,
    backends,
    verdict,
    raw: {
      vm_unfused: vmUnfusedRun.result,
      vm_fused: vmFusedRun.result,
      aot_debug_o0: aotDebugRun.result,
      aot_release_o2: aotReleaseRun.result,
    },
  };
}

function dialectProgramToHirJson(program) {
  const fn = program.functions[0];
  const ty = fn.returnType === 'f64' ? 'f64' : 'i32';
  const body = [];
  const binMap = {
    'tsfg.add_i32': '+', 'tsfg.sub_i32': '-', 'tsfg.mul_i32': '*', 'tsfg.div_i32': '/', 'tsfg.rem_i32': '%',
    'tsfg.add_f64': '+', 'tsfg.sub_f64': '-', 'tsfg.mul_f64': '*', 'tsfg.div_f64': '/',
  };
  for (const op of fn.ops) {
    if (op.op === 'tsfg.fuel') continue;
    if (op.op === 'tsfg.const_i32') {
      body.push({
        kind: 'var',
        name: op.result,
        type: 'i32',
        expr: { kind: 'int_lit', type: 'i32', intVal: String(op.attrs.value | 0) },
      });
    } else if (op.op === 'tsfg.const_f64') {
      body.push({
        kind: 'var',
        name: op.result,
        type: 'f64',
        expr: { kind: 'float_lit', type: 'f64', floatBits: String(op.attrs.bits).padStart(16, '0') },
      });
    } else if (binMap[op.op]) {
      body.push({
        kind: 'var',
        name: op.result,
        type: ty,
        expr: {
          kind: 'binary',
          op: binMap[op.op],
          type: ty,
          left: { kind: 'local', name: op.operands[0], type: ty },
          right: { kind: 'local', name: op.operands[1], type: ty },
        },
      });
    } else if (op.op === 'tsfg.return') {
      body.push({
        kind: 'return',
        expr: { kind: 'local', name: op.operands[0], type: ty },
      });
    }
  }
  return {
    schemaVersion: 'tsfg.hir.v1',
    target: 'x86_64-pc-windows-msvc',
    abiHash: program.abiHash ?? 'sha256:00',
    staticSchemaHash: 'sha256:00',
    modules: [{ path: '/src/diff.ts', imports: [], exports: { [fn.name]: `fn:${fn.name}` } }],
    initOrder: [],
    types: [],
    globals: [],
    exports: { [fn.name]: `fn:${fn.name}` },
    functions: [
      {
        id: `fn:${fn.name}`,
        name: fn.name,
        kind: 'function',
        modulePath: '/src/diff.ts',
        exported: true,
        params: fn.params.map((p) => ({ name: p.name, type: p.type })),
        returnType: ty,
        captures: [],
        needsEnv: false,
        ownEnvSlots: [],
        effects: [],
        directCalls: [],
        body,
      },
    ],
  };
}

function formatExactF64Arg(hexStr) {
  const norm = String(hexStr).toLowerCase().padStart(16, '0');
  if (norm === '0000000000000000') return '0.0';
  if (norm === '8000000000000000') return '-0.0';
  if (norm === '7ff0000000000000') return 'inf';
  if (norm === 'fff0000000000000') return '-inf';
  const num = f64HexToNum(norm);
  return Object.is(num, -0) ? '-0.0' : String(num);
}

/**
 * Execute one generated/recorded Core IR program across ALL 5 unified production targets
 * (for BOTH `i32` AND `f64`!):
 *   - Independent Semantic Oracle
 *   - R05 Zig VM v3 (unfused)
 *   - R05 Zig VM v3 (superinstruction-fused)
 *   - Unified MLIR->LLVM Windows x64 AOT (`-O0` debug + `tsfg_runtime.lib`)
 *   - Unified MLIR->LLVM Windows x64 AOT (`-O2` release + `tsfg_runtime.lib`)
 */
export async function runFiveWayDiff(program, arg0, arg1, { r05VmExe, workDir }) {
  const oracle = evalIndependentOracle(program, arg0, arg1);
  const fn = program.functions[0];
  const isF64 = fn.returnType === 'f64';
  const hirJson = Buffer.from(JSON.stringify(dialectProgramToHirJson(program)), 'utf8');
  const cliArgs = isF64
    ? `f64:${formatExactF64Arg(arg0)},f64:${formatExactF64Arg(arg1)}`
    : `${arg0},${arg1}`;

  // Tier 1 & 2: Unified `tsfg-core-ir.exe --tsfg-unified-v1 --emit=bytecode --bytecode-version=3` -> `tsfg-vm.exe`
  const tbcBytes = runCoreIrUnified(hirJson, ['--emit=bytecode', '--bytecode-version=3']);
  const runVm = (unfused) => {
    const vmArgs = ['--run', '0', ...(unfused ? ['--unfused'] : []), '--args', cliArgs];
    const res = spawnSync(r05VmExe, vmArgs, { input: tbcBytes, windowsHide: true });
    if (res.status !== 0) throw new Error(`R05 VM crashed: ${res.stderr.toString('utf8')}`);
    const j = JSON.parse(res.stdout.toString('utf8'));
    const trap = j.status === 'trap' ? (TRAP_KIND_TO_NUM[normalizeTrapKind(j)] ?? 1) : 0;
    return isF64
      ? { status: j.status, trap, bits: String(j.f64Bits ?? '').toLowerCase().padStart(16, '0') }
      : { status: j.status, trap, value: j.i32 | 0 };
  };

  // Tier 3 & 4: Unified `tsfg-core-ir.exe --tsfg-unified-v1 --emit=obj --runtime-abi=tsfg_rt` + `tsfg_runtime.lib`
  const aotO0 = await compileHirJsonToWindowsAotExe(hirJson, {
    entry: fn.name,
    profile: 'debug',
    outDir: path.join(workDir, `${fn.name}_o0`),
    tag: `${fn.name}_o0`,
  });
  const aotO2 = await compileHirJsonToWindowsAotExe(hirJson, {
    entry: fn.name,
    profile: 'release',
    outDir: path.join(workDir, `${fn.name}_o2`),
    tag: `${fn.name}_o2`,
  });

  const runAot = (compiled) => {
    const res = spawnSync(compiled.exePath, ['--entry', fn.name, '--args', cliArgs], { windowsHide: true });
    const stdoutText = res.stdout.toString('utf8').trim();
    if ((res.status !== 0 && res.status !== 2) || !stdoutText) {
      throw new Error(`Unified AOT exe failed (exit ${res.status}): ${res.stderr.toString('utf8')}`);
    }
    const j = JSON.parse(stdoutText);
    const trap = j.status === 'trap' ? (TRAP_KIND_TO_NUM[normalizeTrapKind(j)] ?? j.trap ?? 1) : 0;
    return isF64
      ? { status: j.status, trap, bits: String(j.f64Bits ?? '').toLowerCase().padStart(16, '0') }
      : { status: j.status, trap, value: j.i32 | 0 };
  };

  const backends = {
    aot_o0: runAot(aotO0),
    aot_o2: runAot(aotO2),
    vm_fused: runVm(false),
    vm_unfused: runVm(true),
  };

  const verdict = compareStrictOutcomes(oracle, backends);
  return { backends, oracle, verdict };
}
