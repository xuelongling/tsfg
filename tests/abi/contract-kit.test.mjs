// SPDX-License-Identifier: MIT
// R04 Pillar 6: Standalone Contract Test Kit, Golden Fixtures, Old-Version Fixtures,
// Deterministic Fuzz Mutation Corpus (JS + Zig Runtime), and RF-01 Verification.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import {
  emitCompilerServiceMessage,
  emitNativePatch,
  validateCompilerServiceMessage,
  validateNativePatch,
} from '../../compiler/protocols.mjs';
import { LINUX_X64_TARGET, MACOS_ARM64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { resolveRuntimeExe } from '../../compiler/tsfg-paths.mjs';
import { runContractKit, runZigValidator } from '../../tooling/contract-kit/contract-kit.mjs';
import { ensureR04ValidatorExe } from './test-helpers.mjs';

const VM_EXE = process.env.TSFG_RUNTIME_EXE ?? process.env.TSFG_VM_EXE ?? resolveRuntimeExe();

test('R04 Standalone Contract Test Kit: registry, golden fixtures, old-version rejection, JS+Zig fuzzing, and RF-01', async () => {
  const validatorExe = await ensureR04ValidatorExe();
  const report = await runContractKit({
    validatorExe,
    vmExe: VM_EXE,
  });

  assert.equal(report.registryVerified, 12, 'all 12 registered contract families verified');
  assert.equal(report.goldenPassed, 7, 'all 7 R04 golden fixtures passed in JS and Zig Runtime');
  assert.equal(report.oldVersionRejected, 7, 'all 6 old R04 envelopes + old-v11.tbc cleanly rejected');
  assert.ok(report.fuzzRejected >= 150, `expected >= 150 fuzz cases rejected cleanly, got ${report.fuzzRejected}`);
  assert.equal(report.rf01Verified, true, 'RF-01 dual-directory Reflection Digest verified');
});

test('R04 v1.1.0 protocol allowlists: compiler-service ops & native-patch formats/adapters pass in both JS and Zig Runtime', async () => {
  const validatorExe = await ensureR04ValidatorExe();

  const csSeed = validateCompilerServiceMessage(
    await readFile(path.resolve('tests/fixtures/r04/valid.compiler-service-req.json')),
  ).payload;
  const v11Ops = [
    'patch_batch_stage',
    'patch_batch_native',
    'commit_pending_hot_reload',
    'discard_pending_hot_reload',
    'migrate_begin',
    'migrate_stage',
    'migrate_commit',
    'migrate_rollback',
  ];
  for (const operation of v11Ops) {
    const { bytes } = emitCompilerServiceMessage({
      ...csSeed,
      operation,
      requestId: `v11-${operation}`,
    });
    const jsParsed = validateCompilerServiceMessage(bytes);
    assert.equal(jsParsed.payload.operation, operation);
    const z = runZigValidator(validatorExe, 'compiler-service', bytes);
    assert.equal(z.status, 0, `Zig validator rejected v1.1.0 compiler-service op ${operation}: ${z.stderr}`);
  }

  const npSeed = validateNativePatch(
    await readFile(path.resolve('tests/fixtures/r04/valid.tpatch')),
  ).payload;
  const npCombos = [
    { target: LINUX_X64_TARGET, format: 'elf-so', abiCallConv: 'sysv_c', tierAdapter: 'aot_to_vm_thunk' },
    { target: MACOS_ARM64_TARGET, format: 'macho-dylib', abiCallConv: 'darwin_arm64_c', tierAdapter: 'direct_c_abi' },
  ];
  for (const { target, format, abiCallConv, tierAdapter } of npCombos) {
    const { bytes } = emitNativePatch({
      ...npSeed,
      target,
      artifact: { ...npSeed.artifact, format },
      functions: npSeed.functions.map((f) => ({ ...f, abiCallConv, tierAdapter })),
    });
    const jsParsed = validateNativePatch(bytes);
    assert.equal(jsParsed.payload.artifact.format, format);
    assert.equal(jsParsed.payload.functions[0].tierAdapter, tierAdapter);
    const z = runZigValidator(validatorExe, 'native-patch', bytes);
    assert.equal(z.status, 0, `Zig validator rejected v1.1.0 native-patch ${format}/${tierAdapter}: ${z.stderr}`);
  }
});
