// SPDX-License-Identifier: MIT
// E9 / R13 Deterministic Adversarial Fuzz & High-Churn Concurrency Stress Test Suite:
//   1. Seeded deterministic PRNG & `TSFG_FUZZ_SEED` / `TSFG_FUZZ_ITERS` reproducibility
//   2. >= 240 `.tbc` v3 structural (re-signed) & raw bit-flip verifier/predecode/superinstruction
//      mutations across core & E1/E2 (`160..171`) seeds -> 100% clean structured rejection
//      (`r05-verify-reject:*`, exit 4), ZERO crashes, ZERO hangs
//   3. >= 100 randomized differential R01 + E1–E3 TypeScript programs across 4-way equivalence:
//      `VM(unfused) === VM(fused) === AOT(x86-64-v2 via TSFG_FORCE_ISA=x86-64-v2) === AOT(avx2)`
//      (+ independent oracle where applicable + dual-ISA `@system` SoA DLL dispatch),
//      auto-invoking `reducer.mjs` on mismatch + explicit synthetic reducer shrinking self-test
//   4. High-churn concurrent `FunctionCell` hot-reload, moving GC (`gc_stress_interval = 16`),
//      E5 `CommandBuffer` concurrent `spawn`/`despawn`/`addComponent`/`removeComponent` under
//      `CancelToken` cancellation, `Changed<T>` + S3 `.tmeta` live tweaks, 1T vs 4T SHA-256
//      determinism, `ValueArena` OOM/epoch traps & `DebugAllocator` zero-leak verification.
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_BYTECODE_ITERS,
  DEFAULT_DIFF_ITERS,
  DEFAULT_FUZZ_SEED,
  createSeededRng,
  ensureFuzzBinaries,
  resolveFuzzConfig,
  runBytecodeMutationFuzz,
  runConcurrentChurnStress,
  runDifferentialFuzz,
  runSyntheticReducerSelfTest,
} from '../../tooling/fuzz/adversarial-runner.mjs';
import { E1_E2_REQUIRED_OPCODES } from '../../tooling/fuzz/bytecode-mutation.mjs';

let sharedBinsPromise = null;
function getSharedBins() {
  if (!sharedBinsPromise) {
    sharedBinsPromise = ensureFuzzBinaries();
  }
  return sharedBinsPromise;
}

test('R13 Adversarial Fuzz: seeded PRNG determinism & TSFG_FUZZ_SEED / TSFG_FUZZ_ITERS overrides', () => {
  const r1 = createSeededRng(0x13579bdf);
  const r2 = createSeededRng(0x13579bdf);
  const r3 = createSeededRng(0x2468ace0);
  const seq1 = Array.from({ length: 32 }, () => r1.nextU32());
  const seq2 = Array.from({ length: 32 }, () => r2.nextU32());
  const seq3 = Array.from({ length: 32 }, () => r3.nextU32());
  assert.deepEqual(seq1, seq2, 'identical seeds must produce bit-identical PRNG sequences');
  assert.notDeepEqual(seq1, seq3, 'distinct seeds must diverge');

  const prevSeed = process.env.TSFG_FUZZ_SEED;
  const prevIters = process.env.TSFG_FUZZ_ITERS;
  const prevDiff = process.env.TSFG_FUZZ_DIFF_ITERS;
  try {
    delete process.env.TSFG_FUZZ_SEED;
    delete process.env.TSFG_FUZZ_ITERS;
    delete process.env.TSFG_FUZZ_DIFF_ITERS;
    const defaults = resolveFuzzConfig();
    assert.equal(defaults.seed, DEFAULT_FUZZ_SEED);
    assert.equal(defaults.bytecodeIters, DEFAULT_BYTECODE_ITERS);
    assert.ok(defaults.bytecodeIters >= 240, `expected default bytecodeIters >= 240, got ${defaults.bytecodeIters}`);
    assert.equal(defaults.diffIters, DEFAULT_DIFF_ITERS);

    process.env.TSFG_FUZZ_SEED = '0xCAFEBABE';
    process.env.TSFG_FUZZ_ITERS = '256';
    const fromEnv = resolveFuzzConfig();
    assert.equal(fromEnv.seed, 0xcafebabe);
    assert.equal(fromEnv.bytecodeIters, 256);
    assert.equal(fromEnv.diffIters, 256);

    const explicit = resolveFuzzConfig({ seed: 42, bytecodeIters: 240, diffIters: 105 });
    assert.equal(explicit.seed, 42);
    assert.equal(explicit.bytecodeIters, 240);
    assert.equal(explicit.diffIters, 105);
  } finally {
    if (prevSeed === undefined) delete process.env.TSFG_FUZZ_SEED;
    else process.env.TSFG_FUZZ_SEED = prevSeed;
    if (prevIters === undefined) delete process.env.TSFG_FUZZ_ITERS;
    else process.env.TSFG_FUZZ_ITERS = prevIters;
    if (prevDiff === undefined) delete process.env.TSFG_FUZZ_DIFF_ITERS;
    else process.env.TSFG_FUZZ_DIFF_ITERS = prevDiff;
  }
});

test('R13 Adversarial Fuzz: >= 240 .tbc structural & bit-flip mutations (incl. E1/E2 opcodes 160..171) rejected cleanly with ZERO crashes/hangs', async () => {
  const bins = await getSharedBins();
  const cfg = resolveFuzzConfig();
  const bytecodeIters = Math.max(240, cfg.bytecodeIters);
  const res = await runBytecodeMutationFuzz({ bins, seed: cfg.seed, bytecodeIters });

  assert.equal(res.ok, true, `unexpected verifier failures: ${JSON.stringify(res.failures.slice(0, 5))}`);
  assert.ok(res.totalCases >= 240, `expected >= 240 mutation cases, got ${res.totalCases}`);
  assert.equal(res.rejectedCount, res.totalCases, '100% of mutated .tbc payloads must be rejected cleanly');
  assert.equal(res.crashCount, 0, 'verifier/predecode/superinstructions must suffer ZERO crashes');
  assert.equal(res.hangCount, 0, 'verifier/predecode/superinstructions must suffer ZERO hangs');
  assert.deepEqual(
    res.e1e2OpcodesCovered,
    [...E1_E2_REQUIRED_OPCODES],
    'E1/E2 seed .tbc must contain all 12 opcodes 160..171',
  );
  assert.equal(
    res.e1e2BaselineParity.unfusedU32,
    res.e1e2BaselineParity.fusedU32,
    'E1/E2 baseline seed must produce identical output in unfused and fused VM',
  );
  assert.ok((res.seedCounts.core ?? 0) > 0 && (res.seedCounts.e1_e2 ?? 0) > 0, 'both core and E1/E2 seeds must be mutated');
  assert.deepEqual(
    res.categoriesCovered,
    [
      'constant_pool',
      'e1_e2_opcodes',
      'exception_spans',
      'header',
      'jump_targets',
      'magic',
      'raw_bitflip',
      'register_indices',
      'section_offsets',
    ],
    'all 9 structural, E1/E2 opcode, and bit-flip mutation categories must be covered',
  );
  assert.ok(
    res.distinctVerifyErrors.length >= 10,
    `expected >= 10 distinct verifier error diagnostics, got ${res.distinctVerifyErrors.length}: ${res.distinctVerifyErrors.join(', ')}`,
  );
});

test('R13 Adversarial Fuzz: >= 100 randomized 4-way VM/dual-ISA differential programs (incl. E1–E3) + automatic reducer self-test', async () => {
  const bins = await getSharedBins();
  const cfg = resolveFuzzConfig();
  const diffIters = Math.max(100, cfg.diffIters);

  const red = await runSyntheticReducerSelfTest({ bins, seed: cfg.seed });
  assert.equal(red.ok, true, `synthetic reducer self-test failed: ${JSON.stringify(red)}`);
  assert.ok(
    red.tsReduced.reducedLineCount < red.tsReduced.originalLineCount,
    `TS reducer must shrink failing source (${red.tsReduced.originalLineCount} -> ${red.tsReduced.reducedLineCount})`,
  );
  assert.ok(
    red.dialectReduced.reducedOpCount <= 4,
    `dialect reducer must shrink failing IR ops to <= 4 (got ${red.dialectReduced.reducedOpCount})`,
  );

  const diff = await runDifferentialFuzz({ bins, seed: cfg.seed, diffIters });
  assert.equal(diff.ok, true, `differential mismatches: ${JSON.stringify(diff.failures.slice(0, 3))}`);
  assert.ok(diff.totalCases >= 100, `expected >= 100 differential programs, got ${diff.totalCases}`);
  assert.equal(diff.passedCount, diff.totalCases);
  assert.ok(diff.oracleCheckedCount >= 90, `expected >= 90 oracle-checked programs, got ${diff.oracleCheckedCount}`);
  assert.deepEqual(diff.tiersVerified, ['vm_unfused', 'vm_fused', 'aot_x86_64_v2', 'aot_avx2']);
  assert.equal(diff.dualIsaSystem?.ok, true, `dual-ISA @system DLL diff failed: ${JSON.stringify(diff.dualIsaSystem)}`);
  assert.equal(diff.dualIsaSystem?.v2ResolvedIsa, 'x86-64-v2');
  assert.deepEqual(
    diff.categoriesCovered,
    [
      'arrays',
      'bounded_loops',
      'classes',
      'closures',
      'control_flow',
      'exceptions_traps',
      'scalars',
      'scratch_arena',
      'strings',
      'vec_binary',
    ],
    'all 10 R01 + E1–E3 TypeScript differential categories must be exercised',
  );
});

test('R13 Adversarial Stress: concurrent FunctionCell hot-reload + moving GC + E5 CommandBuffer/CancelToken/Changed<T> + .tmeta tweaks + ValueArena OOM', async () => {
  const bins = await getSharedBins();
  const cfg = resolveFuzzConfig();
  const res = await runConcurrentChurnStress({ bins, seed: cfg.seed, stressRounds: cfg.stressRounds });

  assert.equal(res.ok, true, `concurrent churn stress failed: ${JSON.stringify(res)}`);

  // Live tsfg-runtime --serve session assertions
  const live = res.liveSession;
  assert.equal(live.ok, true, `live session checks failed: ${JSON.stringify(live)}`);
  assert.ok(live.validPatches >= cfg.stressRounds);
  assert.ok(live.invalidRejections >= cfg.stressRounds);
  assert.ok(live.validTweaks >= cfg.stressRounds);
  assert.ok(live.rejectedTweaks >= cfg.stressRounds);
  assert.ok(live.ecsSteps >= cfg.stressRounds);
  assert.ok(live.rollbacks >= 1);
  assert.ok(live.changedWakeups >= 2, `expected >= 2 live Changed<Config> wake-ups, got ${live.changedWakeups}`);
  assert.ok(live.changedSteadySkips >= 1, `expected >= 1 live Changed<Config> steady skips, got ${live.changedSteadySkips}`);
  assert.ok(live.changedRollbackCleanChecks >= 1, 'rolled-back Config tweaks must not dirty Changed<Config>');
  assert.equal(live.retiredCount, 0, 'all retired FunctionCell descriptors must be reclaimed');
  assert.ok(live.reclaimedDescriptors > 0);
  assert.ok(live.unloadedDlls >= 1, 'rolled-back native hot-patch DLL must unload cleanly');
  assert.equal(live.soaPackedBitExact, true);
  assert.equal(live.soaPackedMismatches, 0);

  // Native multi-threaded Zig runtime stress probe assertions
  const nat = res.nativeProbe;
  assert.equal(nat.ok, true, `native probe failed: ${JSON.stringify(nat)}`);
  assert.equal(nat.zeroLeaks, true, 'DebugAllocator must report ZERO memory leaks');
  assert.ok(nat.gcMinor >= 10, `expected >= 10 minor moving GCs, got ${nat.gcMinor}`);
  assert.ok(nat.gcRelocated >= 50, `expected >= 50 relocated objects, got ${nat.gcRelocated}`);
  assert.ok(nat.gcWriteBarriers >= 1, `expected old->young write barriers to fire, got ${nat.gcWriteBarriers}`);
  assert.ok(nat.staleHandleRejects >= 1, 'stale HandleTable handles must be rejected');
  assert.equal(nat.badReaderResults, 0, 'concurrent FunctionCell readers must observe ZERO torn/stale results');
  assert.ok(nat.readerCalls >= 96, `expected >= 96 concurrent reader invocations, got ${nat.readerCalls}`);
  assert.equal(nat.hrRemainingRetired, 0, 'all retired multi-threaded FunctionCell descriptors must reclaim');
  assert.ok(nat.hrReclaimed >= cfg.stressRounds * 2);
  assert.equal(nat.ecsCancelObserved, true, 'mid-flight ECS CancelToken cancellation must be observed');
  assert.equal(nat.ecsPostCancelCompleted, 64, 'pool must cleanly complete subsequent dispatch after CancelToken reset');
  assert.ok(nat.arenaOomTraps >= 64, `expected >= 64 ValueArena OOM traps, got ${nat.arenaOomTraps}`);
  assert.ok(nat.arenaExpiredTraps >= 64, `expected >= 64 ValueArena SpanExpired traps, got ${nat.arenaExpiredTraps}`);
  assert.ok(nat.ecsStaleEntityRejects >= 1, 'stale ECS entity handle tweaks must reject transactionally');
  assert.equal(nat.ecsSoaMismatches, 0, 'SoA and packed ECS columns must remain bit-exact');
  assert.equal(nat.e5CmdCancelAborted, true, 'mid-wave CancelToken must cleanly abort and discard partial CommandBuffer mutations');
  assert.ok(nat.e5CmdReplayed > 100, `expected > 100 concurrent E5 CommandBuffer mutations replayed, got ${nat.e5CmdReplayed}`);
  assert.ok(nat.e5CmdRejectedStale > 0, `expected > 0 stale CommandBuffer handles rejected cleanly, got ${nat.e5CmdRejectedStale}`);
  assert.ok(nat.e5ChangedSteadySkips > 0, 'Changed<T> must skip unchanged chunks in steady frames');
  assert.ok(nat.e5ChangedTweakWakeups > 0, 'valid S3 .tmeta tweak must immediately wake Changed<T>');
  assert.equal(nat.e5ChangedRollbackClean, true, 'rolled-back S3 .tmeta tweak must not dirty Changed<T>');
  assert.equal(nat.e5CmdDeterminismMatch, true, '1-thread and 4-thread CommandBuffer simulations must yield identical SHA-256 digests');
});
