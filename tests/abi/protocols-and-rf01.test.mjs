// SPDX-License-Identifier: MIT
// R04 Pillar 2 & 5: Cross-language (JS === Zig) identity parity, RF-01 Reflection Digest,
// real Core IR exchange envelope, Native Patch (.tpatch) with AOT GC root maps,
// transactional Module Reload (forbidding silent migration), and Compiler-Service RPC.
import test from 'node:test';
import assert from 'node:assert/strict';
import { rm } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  AARCH64_ELF_DATA_LAYOUT,
  ANDROID_ARM64_TARGET,
  contractSetId,
  effectHash,
  functionId,
  HANDLE_LAYOUT,
  IOS_ARM64_SIM_TARGET,
  IOS_ARM64_TARGET,
  LINUX_ARM64_MUSL_TARGET,
  LINUX_ARM64_TARGET,
  LINUX_X64_TARGET,
  MACOS_ARM64_TARGET,
  resolveTargetDescriptor,
  sha256,
  signatureHash,
  typeIdFnPtr,
  typeIdHandle,
  typeIdNominal,
  typeIdScalar,
  typeIdSpan,
  typeIdStringView,
  WASM32_WEB_TARGET,
  WINDOWS_X64_TARGET,
} from '../../compiler/tsfg-identity.mjs';
import { emitAbiArtifact, validateAbiArtifact } from '../../compiler/abi.mjs';
import {
  emitCompilerServiceMessage,
  emitCoreIrExchange,
  emitModuleReload,
  emitNativePatch,
  emitTmetaArtifact,
  emitTmetaToDirectory,
  validateCompilerServiceMessage,
  validateCoreIrExchange,
  validateModuleReload,
  validateNativePatch,
  validateTmetaArtifact,
} from '../../compiler/protocols.mjs';
import { buildFullR04AbiSpec, ensureR04ValidatorExe } from './test-helpers.mjs';

const CORE_EXE = process.env.TSFG_CORE_IR_EXE ?? 'E:\\tsfg-build\\mlir-sdk\\bin\\tsfg-core-ir.exe';

function zigValidate(exe, kind, bytes) {
  const res = spawnSync(exe, ['--validate', kind], { input: bytes, windowsHide: true });
  return { status: res.status, stderr: res.stderr.toString('utf8').trim(), stdout: res.stdout.toString('utf8').trim() };
}

test('R04 Cross-Language Identity Parity: Node/JS === Zig Runtime bit-for-bit', async () => {
  const validatorExe = await ensureR04ValidatorExe();
  const probe = spawnSync(validatorExe, ['--identity-probe'], { windowsHide: true });
  assert.equal(probe.status, 0, probe.stderr.toString('utf8'));
  const zigIds = JSON.parse(probe.stdout.toString('utf8'));

  const nominalId = typeIdNominal('struct', '/src/abi.ts', 'Vec3');
  const i32Id = typeIdScalar('i32');
  const sigHash = signatureHash('i32', ['i32', 'f64']);
  const jsIds = {
    boolTypeId: typeIdScalar('bool'),
    contractSetId: contractSetId(),
    effectHash: effectHash({
      capabilities: ['host.log'],
      mayAllocate: false,
      mayCallHost: true,
      mayThrow: false,
      reads: ['Position'],
      writes: ['Velocity'],
    }),
    fnPtrTypeId: typeIdFnPtr(sigHash),
    functionId: functionId('/src/abi.ts', 'step', 'i32', ['i32', 'f64']),
    handleAlign: HANDLE_LAYOUT.align,
    handleSize: HANDLE_LAYOUT.size,
    handleTypeId: typeIdHandle(nominalId),
    i32TypeId: i32Id,
    nominalTypeId: nominalId,
    readSpanTypeId: typeIdSpan(false, i32Id),
    signatureHash: sigHash,
    spanTypeId: typeIdSpan(true, i32Id),
    stringViewTypeId: typeIdStringView(),
  };

  assert.deepEqual(zigIds, jsIds, 'Node/JS and Zig Runtime identity hashes must match bit-for-bit');
});

test('R04 RF-01 Reflection Digest determinism across independent output dirs + mutation detection', async () => {
  const validatorExe = await ensureR04ValidatorExe();
  const abi = emitAbiArtifact(buildFullR04AbiSpec());
  const fnId = functionId('/src/game.ts', 'integrate', 'void', ['f32']);
  const sigHash = signatureHash('void', ['f32']);
  const effHash = effectHash({ reads: ['Velocity'], writes: ['Position'] });
  const staticSchema = sha256('static-schema-v1');
  const captureHash = sha256('capture-empty');

  const spec = {
    abiHash: abi.payload.abiHash,
    components: ['Position', 'Velocity'],
    functions: [
      {
        captureLayoutHash: captureHash,
        effectHash: effHash,
        functionId: fnId,
        name: 'integrate',
        signatureHash: sigHash,
        staticSchemaHash: staticSchema,
      },
    ],
    inputIdentity: sha256('input-game-v1'),
    queries: [
      {
        conflictsWith: [],
        name: 'integrate',
        queryTmetaDigest: sha256('query-tmeta-v2-integrate'),
        reads: ['Velocity'],
        writes: ['Position'],
      },
    ],
    types: abi.payload.types.filter((t) => t.kind === 'struct'),
  };

  const baseTmp = 'E:\\tsfg-temp\\r04-rf01-test';
  try {
    const outA = await emitTmetaToDirectory(path.join(baseTmp, 'dir-one'), spec);
    const outB = await emitTmetaToDirectory(path.join(baseTmp, 'dir-two'), spec);
    assert.ok(outA.bytes.equals(outB.bytes), 'RF-01: .tmeta bytes must be identical across independent output dirs');
    assert.equal(outA.reflectionDigest, outB.reflectionDigest, 'RF-01: reflectionDigest must match across dirs');

    validateTmetaArtifact(outA.bytes, { abiHash: abi.payload.abiHash });
    assert.equal(zigValidate(validatorExe, 'tmeta', outA.bytes).status, 0);

    // Mutate relevant input -> digest MUST change
    const outMut = await emitTmetaToDirectory(path.join(baseTmp, 'dir-mut'), {
      ...spec,
      queries: [{ ...spec.queries[0], writes: ['Position', 'Velocity'] }],
    });
    assert.notEqual(outMut.reflectionDigest, outA.reflectionDigest, 'RF-01: mutating query write set must change digest');
  } finally {
    await rm(baseTmp, { recursive: true, force: true });
  }
});

test('R04 Core IR Exchange, Native Patch (.tpatch + GC stackmap), Module Reload, and Compiler-Service RPC (JS + Zig)', async () => {
  const validatorExe = await ensureR04ValidatorExe();
  const abi = emitAbiArtifact(buildFullR04AbiSpec());
  const fnId = functionId('/src/hot.ts', 'tick', 'i32', ['i32']);
  const sigHash = signatureHash('i32', ['i32']);
  const effHash = effectHash({ reads: ['Position'], writes: ['Position'] });
  const captureHash = sha256('capture-env-v1');
  const schemaV1 = sha256('module-static-schema-v1');
  const schemaV2 = sha256('module-static-schema-v2');

  // 1. Core IR Exchange wrapping real canonical MLIR text
  const sampleIr = 'builtin.module {\n  func.func @tick(%arg0: i32) -> i32 {\n    return %arg0 : i32\n  }\n}\n';
  const irEx = emitCoreIrExchange({
    abiHash: abi.payload.abiHash,
    canonicalIr: sampleIr,
    capabilities: ['common20', 'win64_c'],
    inputIdentity: sha256('core-ir-input'),
    irDialect: 'tsfg_program',
    publishedFunctions: [{ effectHash: effHash, functionId: fnId, signatureHash: sigHash }],
    sourceDigest: sha256('source-hot-ts'),
  });
  validateCoreIrExchange(irEx.bytes, { abiHash: abi.payload.abiHash });
  assert.equal(zigValidate(validatorExe, 'core-ir-exchange', irEx.bytes).status, 0);

  // Corrupt IR text inside envelope -> rejected by both JS and Zig
  const badIrBytes = Buffer.from(irEx.bytes.toString('utf8').replace('return %arg0', 'return %arg1'), 'utf8');
  assert.throws(() => validateCoreIrExchange(badIrBytes), /r04-payload-corrupted|r04-core-ir/);
  assert.equal(zigValidate(validatorExe, 'core-ir-exchange', badIrBytes).status, 4);

  // 2. Native Patch (.tpatch) with AOT GC safepoint root map + live FunctionCell checks
  const patchSpec = {
    abiHash: abi.payload.abiHash,
    artifact: { byteSize: 4096, format: 'coff-dll', sha256: sha256('coff-dll-bytes-v2') },
    codeVersion: 2,
    epoch: 10,
    functions: [
      {
        abiCallConv: 'win64_c',
        captureLayoutHash: captureHash,
        effectHash: effHash,
        entrySymbol: 'tsfg_hot_tick_v2',
        functionId: fnId,
        signatureHash: sigHash,
        stackMap: [
          {
            frameSize: 64,
            pcOffset: 24,
            roots: [
              { kind: 'live_ref', slotOffset: 8, tagOffset: -1 },
              { kind: 'nullable_ref', slotOffset: 16, tagOffset: -1 },
              { kind: 'union_active_ref', slotOffset: 24, tagOffset: 20 },
              { kind: 'derived_span', slotOffset: 32, tagOffset: -1 },
            ],
          },
        ],
        tierAdapter: 'vm_trampoline',
      },
    ],
    moduleId: sha256('/src/hot.ts'),
    patchId: sha256('patch-v2'),
    staticSchemaHash: schemaV1,
  };
  const patch = emitNativePatch(patchSpec);
  const liveState = {
    abiHash: abi.payload.abiHash,
    cells: new Map([[fnId, { captureLayoutHash: captureHash, effectHash: effHash, signatureHash: sigHash }]]),
    codeVersion: 1,
    staticSchemaHash: schemaV1,
  };
  validateNativePatch(patch.bytes, liveState);
  assert.equal(zigValidate(validatorExe, 'native-patch', patch.bytes).status, 0);

  // Negative patch cases: stale version, silent schema migration, signature/effect/capture mismatch, invalid root kind
  assert.throws(() => validateNativePatch(patch.bytes, { ...liveState, codeVersion: 2 }), /r04-patch-stale-version/);
  assert.throws(() => validateNativePatch(patch.bytes, { ...liveState, staticSchemaHash: schemaV2 }), /r04-patch-static-schema-mismatch/);
  assert.throws(
    () => validateNativePatch(patch.bytes, { ...liveState, cells: new Map([[fnId, { captureLayoutHash: captureHash, effectHash: effHash, signatureHash: sha256('other-sig') }]]) }),
    /r04-patch-signature-mismatch/,
  );
  assert.throws(
    () => emitNativePatch({ ...patchSpec, forbidDataMigration: false }),
    /r04-patch-migration-forbidden/,
  );
  assert.throws(
    () => emitNativePatch({
      ...patchSpec,
      functions: [{ ...patchSpec.functions[0], stackMap: [{ frameSize: 32, pcOffset: 8, roots: [{ kind: 'scalar_i32', slotOffset: 0 }] }] }],
    }),
    /r04-patch-root-kind/,
  );

  // 3. Module Reload Transaction (explicit schema transform + rollback)
  const migHook = functionId('/src/hot.ts', 'migrateV1ToV2', 'void', []);
  const reload = emitModuleReload({
    abiHash: abi.payload.abiHash,
    affectedGlobals: ['score', 'wave'],
    fromEpoch: 10,
    migrationHookFunctionId: migHook,
    migrationMode: 'explicit_transform',
    moduleId: sha256('/src/hot.ts'),
    nextSchemaHash: schemaV2,
    patchDigest: patch.envelope.payloadHash,
    phase: 'stage',
    previousSchemaHash: schemaV1,
    toEpoch: 11,
    transactionId: sha256('tx-reload-1'),
  });
  validateModuleReload(reload.bytes, { abiHash: abi.payload.abiHash });
  assert.equal(zigValidate(validatorExe, 'module-reload', reload.bytes).status, 0);

  // Negative: schema changed with migrationMode='none' MUST be rejected
  assert.throws(
    () => emitModuleReload({
      abiHash: abi.payload.abiHash,
      fromEpoch: 10,
      migrationMode: 'none',
      moduleId: sha256('/src/hot.ts'),
      nextSchemaHash: schemaV2,
      patchDigest: patch.envelope.payloadHash,
      phase: 'stage',
      previousSchemaHash: schemaV1,
      toEpoch: 11,
      transactionId: sha256('tx-bad'),
    }),
    /r04-reload-schema-change/,
  );

  // 4. Compiler-Service RPC Request & Response
  const reqMsg = emitCompilerServiceMessage({
    direction: 'request',
    epoch: 11,
    inputDigest: sha256('req-input-11'),
    operation: 'compile_patch',
    options: { optimize: true },
    requestId: 'req-0011',
  });
  validateCompilerServiceMessage(reqMsg.bytes, { contractSetId: contractSetId(), minEpoch: 10 });
  assert.equal(zigValidate(validatorExe, 'compiler-service', reqMsg.bytes).status, 0);
  assert.throws(() => validateCompilerServiceMessage(reqMsg.bytes, { minEpoch: 12 }), /r04-service-stale-epoch/);

  const resOk = emitCompilerServiceMessage({
    artifactDigest: patch.envelope.payloadHash,
    artifactFamily: 'tsfg.native-patch',
    direction: 'response',
    elapsedMs: 14,
    epoch: 11,
    operation: 'compile_patch',
    requestId: 'req-0011',
    status: 'ok',
  });
  validateCompilerServiceMessage(resOk.bytes, { minEpoch: 11 });
  assert.equal(zigValidate(validatorExe, 'compiler-service', resOk.bytes).status, 0);

  const resErr = emitCompilerServiceMessage({
    diagnosticCode: 'r04-patch-static-schema-mismatch',
    direction: 'response',
    elapsedMs: 3,
    epoch: 11,
    operation: 'compile_patch',
    requestId: 'req-0012',
    status: 'rejected',
  });
  validateCompilerServiceMessage(resErr.bytes, { minEpoch: 11 });
  assert.equal(zigValidate(validatorExe, 'compiler-service', resErr.bytes).status, 0);
  assert.throws(
    () => emitCompilerServiceMessage({ direction: 'response', epoch: 11, operation: 'compile_patch', requestId: 'x', status: 'rejected' }),
    /r04-service-diag/,
  );
});

test('R04 ARM64 ABI (darwin_arm64_c vs aapcs64_c): DarwinPCS packs scalars & HFAs sub-8B while non-HFA composites occupy 8B-aligned slots', () => {
  const types = [
    { kind: 'struct', name: 'S1', fields: [{ name: 'a', type: 'u8' }] },
    { kind: 'struct', name: 'S4', fields: [{ name: 'a', type: 'i32' }] },
    { kind: 'struct', name: 'S12', fields: [{ name: 'a', type: 'i32' }, { name: 'b', type: 'i32' }, { name: 'c', type: 'i32' }] },
    { kind: 'struct', name: 'Hfa1', fields: [{ name: 'x', type: 'f32' }] },
    { kind: 'struct', name: 'Hfa3', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }, { name: 'z', type: 'f32' }] },
  ];
  const functions = [
    {
      name: 'spillNonHfa',
      returnType: 'i32',
      params: [
        { name: 'r0', type: 'i64' }, { name: 'r1', type: 'i64' }, { name: 'r2', type: 'i64' }, { name: 'r3', type: 'i64' },
        { name: 'r4', type: 'i64' }, { name: 'r5', type: 'i64' }, { name: 'r6', type: 'i64' }, { name: 'r7', type: 'i64' },
        { name: 's0', type: 'u8' },
        { name: 's1', type: 'S1' },
        { name: 's2', type: 'u8' },
        { name: 's3', type: 'S4' },
        { name: 's4', type: 'u8' },
        { name: 's5', type: 'S12' },
        { name: 's6', type: 'u8' },
      ],
    },
    {
      name: 'spillHfa',
      returnType: 'f32',
      params: [
        { name: 'd0', type: 'f64' }, { name: 'd1', type: 'f64' }, { name: 'd2', type: 'f64' }, { name: 'd3', type: 'f64' },
        { name: 'd4', type: 'f64' }, { name: 'd5', type: 'f64' }, { name: 'd6', type: 'f64' }, { name: 'd7', type: 'f64' },
        { name: 'f0', type: 'f32' },
        { name: 'h1', type: 'Hfa1' },
        { name: 'f2', type: 'f32' },
        { name: 'h3', type: 'Hfa3' },
        { name: 'f4', type: 'f32' },
      ],
    },
  ];

  // DarwinPCS (macos-arm64): exact match to Clang 22.1.6 `--target=aarch64-apple-macosx13.0.0`
  const macAbi = emitAbiArtifact({ target: MACOS_ARM64_TARGET, types, functions });
  const macVer = validateAbiArtifact(macAbi.bytes, { target: 'macos-arm64' });
  assert.equal(macVer.payload.callingConvention, 'darwin_arm64_c');
  const macNonHfa = macVer.payload.functions.find((f) => f.name === 'spillNonHfa');
  assert.deepEqual(
    macNonHfa.params.slice(8).map((p) => p.location),
    ['STACK_0', 'STACK_8', 'STACK_16', 'STACK_24', 'STACK_32', 'STACK_40', 'STACK_56'],
  );
  const macHfa = macVer.payload.functions.find((f) => f.name === 'spillHfa');
  assert.deepEqual(
    macHfa.params.slice(8).map((p) => p.location),
    ['STACK_0', 'STACK_4', 'STACK_8', 'STACK_12', 'STACK_24'],
  );

  // AAPCS64 (linux-aarch64-gnu): every spilled parameter occupies 8-byte-aligned multiples of 8B
  const linAbi = emitAbiArtifact({ target: LINUX_ARM64_TARGET, types, functions });
  const linVer = validateAbiArtifact(linAbi.bytes, { target: 'linux-aarch64-gnu' });
  assert.equal(linVer.payload.callingConvention, 'aapcs64_c');
  const linNonHfa = linVer.payload.functions.find((f) => f.name === 'spillNonHfa');
  assert.deepEqual(
    linNonHfa.params.slice(8).map((p) => p.location),
    ['STACK_0', 'STACK_8', 'STACK_16', 'STACK_24', 'STACK_32', 'STACK_40', 'STACK_56'],
  );
  const linHfa = linVer.payload.functions.find((f) => f.name === 'spillHfa');
  assert.deepEqual(
    linHfa.params.slice(8).map((p) => p.location),
    ['STACK_0', 'STACK_8', 'STACK_16', 'STACK_24', 'STACK_40'],
  );
});

test('R04 Native Patch (.tpatch) ARM64 & iOS compliance validation (JS === Zig parity)', async () => {
  const validatorExe = await ensureR04ValidatorExe();
  const fnId = functionId('/src/hot.ts', 'tick', 'i32', ['i32']);
  const sigHash = signatureHash('i32', ['i32']);
  const effHash = effectHash({ reads: ['Position'], writes: ['Position'] });
  const captureHash = sha256('capture-env-v1');
  const schemaV1 = sha256('module-static-schema-v1');

  const makePatch = (target, format, abiCallConv, tierAdapter = 'direct_c_abi') =>
    emitNativePatch({
      abiHash: sha256(`abi-${target.target}`),
      artifact: { byteSize: 4096, format, sha256: sha256(`artifact-${target.target}-${format}`) },
      codeVersion: 2,
      epoch: 10,
      functions: [
        {
          ...(abiCallConv !== undefined ? { abiCallConv } : {}),
          captureLayoutHash: captureHash,
          effectHash: effHash,
          entrySymbol: 'tsfg_hot_tick_v2',
          functionId: fnId,
          signatureHash: sigHash,
          stackMap: [],
          tierAdapter,
        },
      ],
      moduleId: sha256('/src/hot.ts'),
      patchId: sha256(`patch-${target.target}-${format}`),
      staticSchemaHash: schemaV1,
      target,
    });

  // Valid ARM64, x86_64, and wasm32-web patches accepted by BOTH JS and Zig
  const validCases = [
    [IOS_ARM64_TARGET, 'macho-static-obj', 'darwin_arm64_c', 'direct_c_abi'],
    [IOS_ARM64_SIM_TARGET, 'macho-static-obj', 'darwin_arm64_c', 'direct_c_abi'],
    [MACOS_ARM64_TARGET, 'macho-dylib', 'darwin_arm64_c', 'direct_c_abi'],
    [MACOS_ARM64_TARGET, 'macho-static-obj', 'darwin_arm64_c', 'direct_c_abi'],
    [LINUX_ARM64_TARGET, 'elf-so', 'aapcs64_c', 'direct_c_abi'],
    [LINUX_ARM64_TARGET, 'elf-static-obj', 'aapcs64_c', 'direct_c_abi'],
    [LINUX_ARM64_MUSL_TARGET, 'elf-so', 'aapcs64_c', 'direct_c_abi'],
    [LINUX_ARM64_MUSL_TARGET, 'elf-static-obj', 'aapcs64_c', 'direct_c_abi'],
    [ANDROID_ARM64_TARGET, 'elf-so', 'aapcs64_c', 'direct_c_abi'],
    [ANDROID_ARM64_TARGET, 'elf-static-obj', 'aapcs64_c', 'direct_c_abi'],
    [WINDOWS_X64_TARGET, 'coff-dll', 'win64_c', 'direct_c_abi'],
    [WINDOWS_X64_TARGET, 'coff-obj', 'win64_c', 'direct_c_abi'],
    [LINUX_X64_TARGET, 'elf-so', 'sysv_c', 'direct_c_abi'],
    [LINUX_X64_TARGET, 'elf-static-obj', 'sysv_c', 'direct_c_abi'],
    [WASM32_WEB_TARGET, 'wasm-dylink', 'wasm32_c', 'wasm_table_slot'],
  ];
  for (const [target, fmt, cc, adapter] of validCases) {
    const p = makePatch(target, fmt, cc, adapter);
    validateNativePatch(p.bytes);
    assert.equal(zigValidate(validatorExe, 'native-patch', p.bytes).status, 0, `${target.target}/${fmt}/${cc}/${adapter}`);
  }

  // Default callingConvention resolves `arm64-apple-*` triples to `darwin_arm64_c`
  const arm64AliasPatch = makePatch(
    { ...MACOS_ARM64_TARGET, triple: 'arm64-apple-macosx13.0.0' },
    'macho-dylib',
    undefined,
  );
  assert.equal(arm64AliasPatch.payload.functions[0].abiCallConv, 'darwin_arm64_c');

  // Invalid format, callingConvention, tierAdapter, or target metadata MUST be rejected by BOTH JS and Zig
  const invalidCases = [
    [IOS_ARM64_TARGET, 'macho-dylib', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [IOS_ARM64_SIM_TARGET, 'macho-dylib', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [IOS_ARM64_TARGET, 'elf-so', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [IOS_ARM64_TARGET, 'coff-dll', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [IOS_ARM64_TARGET, 'macho-static-obj', 'aapcs64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    [IOS_ARM64_TARGET, 'macho-static-obj', 'win64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    [MACOS_ARM64_TARGET, 'elf-so', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [MACOS_ARM64_TARGET, 'macho-dylib', 'aapcs64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    [LINUX_ARM64_TARGET, 'macho-dylib', 'aapcs64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [LINUX_ARM64_TARGET, 'elf-so', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    [ANDROID_ARM64_TARGET, 'elf-so', 'win64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    // Explicit x86_64 format & callingConvention locks
    [WINDOWS_X64_TARGET, 'elf-so', 'win64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [WINDOWS_X64_TARGET, 'macho-dylib', 'win64_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [WINDOWS_X64_TARGET, 'coff-dll', 'sysv_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    [LINUX_X64_TARGET, 'coff-dll', 'sysv_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [LINUX_X64_TARGET, 'macho-dylib', 'sysv_c', 'direct_c_abi', /r04-patch-target-format-mismatch/],
    [LINUX_X64_TARGET, 'elf-so', 'win64_c', 'direct_c_abi', /r04-patch-target-call-conv-mismatch/],
    // Target <-> tierAdapter parity across JS and Zig
    [WASM32_WEB_TARGET, 'wasm-dylink', 'wasm32_c', 'direct_c_abi', /r04-patch-target-tier-adapter-mismatch/],
    [WINDOWS_X64_TARGET, 'coff-dll', 'win64_c', 'wasm_table_slot', /r04-patch-target-tier-adapter-mismatch/],
    [MACOS_ARM64_TARGET, 'macho-dylib', 'darwin_arm64_c', 'wasm_table_slot', /r04-patch-target-tier-adapter-mismatch/],
    // Target descriptor triple & llvmDataLayout validation parity across JS and Zig
    [{ ...MACOS_ARM64_TARGET, llvmDataLayout: AARCH64_ELF_DATA_LAYOUT }, 'macho-dylib', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target/],
    [{ ...MACOS_ARM64_TARGET, triple: 'x86_64-unknown-linux-gnu' }, 'macho-dylib', 'darwin_arm64_c', 'direct_c_abi', /r04-patch-target/],
    [{ ...LINUX_ARM64_TARGET, pointerBits: 32 }, 'elf-so', 'aapcs64_c', 'direct_c_abi', /r04-patch-target/],
  ];
  for (const [target, fmt, cc, adapter, errRe] of invalidCases) {
    const p = makePatch(target, fmt, cc, adapter);
    assert.throws(() => validateNativePatch(p.bytes), errRe, `${target.target}/${fmt}/${cc}/${adapter} JS`);
    assert.notEqual(zigValidate(validatorExe, 'native-patch', p.bytes).status, 0, `${target.target}/${fmt}/${cc}/${adapter} Zig`);
  }
});

test('R04 Target Descriptor resolution covers linux-aarch64-musl, Android API 24+, and arm64-apple-* aliases', () => {
  assert.equal(resolveTargetDescriptor('linux-aarch64-musl').triple, 'aarch64-unknown-linux-musl');
  assert.equal(resolveTargetDescriptor('aarch64-unknown-linux-musl').target, 'linux-aarch64-musl');
  assert.equal(resolveTargetDescriptor('aarch64-linux-musl').target, 'linux-aarch64-musl');
  assert.equal(resolveTargetDescriptor('aarch64-unknown-linux-android').target, 'android-arm64');
  assert.equal(resolveTargetDescriptor('aarch64-unknown-linux-android24').target, 'android-arm64');
  assert.equal(resolveTargetDescriptor('aarch64-unknown-linux-android34').target, 'android-arm64');
  assert.throws(() => resolveTargetDescriptor('aarch64-unknown-linux-android21'), /r04-unknown-target/);
  assert.throws(() => resolveTargetDescriptor('aarch64-linux-android23'), /r04-unknown-target/);
  assert.equal(resolveTargetDescriptor('arm64-apple-darwin').target, 'macos-arm64');
  assert.equal(resolveTargetDescriptor('arm64-apple-macosx13.0.0').target, 'macos-arm64');
  assert.equal(resolveTargetDescriptor('arm64-apple-ios16.0').target, 'ios-arm64');
  assert.equal(resolveTargetDescriptor('arm64-apple-ios16.0-simulator').target, 'ios-arm64-sim');
});
