// SPDX-License-Identifier: MIT
// Transactional Module Static-State Schema Migration (`ModuleReloadTx`) Executor.
import { writeFile } from 'node:fs/promises';
import path from 'node:path';
import { sha256 } from '../../compiler/tsfg-identity.mjs';
import { emitCompilerServiceMessage } from '../../compiler/protocols.mjs';
import { compileTsSourceToR05Bytecode } from '../../compiler/ts-driver.mjs';
import { diffTsFunctions, mapCompiledModuleToHir } from './hir-contract-diff.mjs';

/**
 * Execute an explicit transactional `.ts` static-state schema migration (`ModuleReloadTx`:
 * `migrate_begin` -> `migrate_stage` -> `validate` -> `migrate_commit` | `migrate_rollback`)
 * on a live `TsLiveHotReloadSession` when a `.ts` edit adds, removes, or modifies module globals.
 */
export async function executeModuleReloadTx(session, newSource, opts = {}) {
  if (session._stopped) {
    throw new Error('ts-live-hot-reload: session has been stopped');
  }
  session._cancelBackgroundCompiles();
  const diff = diffTsFunctions(session.currentSource, newSource, session.filePath, {
    frontend: session.frontendExe,
    targetTriple: session.targetTriple,
  });
  const toEpoch = opts.toEpoch ?? (session.staticEpoch + 1);

  const beginRes = await session._send({
    op: 'migrate_begin',
    staticSchemaHash: diff.newStaticSchemaHash,
    toEpoch,
  });
  if (!beginRes.ok) {
    return {
      status: 'rolled_back',
      phase: 'begin',
      error: beginRes.error,
      staticEpoch: session.staticEpoch,
      runtimeResponse: beginRes,
    };
  }

  let compiled;
  let mapping;
  try {
    const newExportNames = [...diff.newById.values()]
      .filter((f) => f.isExported && f.kind === 'function')
      .map((f) => f.name);
    if (newExportNames.length === 0) {
      throw new Error('r09-tx-no-exports');
    }
    compiled = compileTsSourceToR05Bytecode(newSource, {
      filePath: session.filePath,
      entries: newExportNames,
      abiHash: session.abiHash,
      staticSchemaHash: diff.newStaticSchemaHash,
      frontend: session.frontendExe,
    });
    mapping = mapCompiledModuleToHir(compiled, diff.newMod);
  } catch (err) {
    await session._send({ op: 'migrate_rollback' });
    return {
      status: 'rolled_back',
      phase: 'compile',
      error: err.message,
      staticEpoch: session.staticEpoch,
    };
  }

  const preserveSlots = [];
  for (const pg of diff.globalsDiff.preserved) {
    const fromSlot = session.globalSlotsByName.get(pg.name);
    const toSlot = mapping.globalSlotsByName.get(pg.name);
    if (fromSlot !== undefined && toSlot !== undefined) {
      preserveSlots.push({ fromSlot, toSlot, name: pg.name });
    }
  }

  let defaultValues = [];
  if (opts.defaultValues) {
    for (const dv of opts.defaultValues) {
      const slot = typeof dv.slot === 'number'
        ? dv.slot
        : mapping.globalSlotsByName.get(dv.name);
      defaultValues.push({ slot: slot ?? 9999, value: String(dv.value) });
    }
  }
  const plan = {
    fromEpoch: session.staticEpoch,
    toEpoch,
    oldStaticSchemaHash: diff.oldStaticSchemaHash,
    newStaticSchemaHash: diff.newStaticSchemaHash,
    globalsDiff: diff.globalsDiff,
    preserveSlots,
    defaultValues,
  };
  if (typeof opts.validate === 'function') {
    try {
      const ok = await opts.validate(plan);
      if (ok === false) {
        await session._send({ op: 'migrate_rollback' });
        return { status: 'rolled_back', phase: 'validate', error: 'migration-validation-rejected', staticEpoch: session.staticEpoch };
      }
    } catch (err) {
      await session._send({ op: 'migrate_rollback' });
      return { status: 'rolled_back', phase: 'validate', error: err.message, staticEpoch: session.staticEpoch };
    }
  }

  const txReq = emitCompilerServiceMessage({
    direction: 'request',
    operation: 'compile_module_reload',
    requestId: `tx-${session.staticEpoch}->${toEpoch}`,
    epoch: toEpoch,
    inputDigest: diff.newStaticSchemaHash,
  });
  const svcTx = await session.compilerService.handleRequest(txReq.bytes, {
    moduleId: sha256(Buffer.from(session.filePath)),
    fromEpoch: session.staticEpoch,
    toEpoch,
    previousSchemaHash: diff.oldStaticSchemaHash,
    nextSchemaHash: diff.newStaticSchemaHash,
    affectedGlobals: [
      ...diff.globalsDiff.added.map((g) => g.name),
      ...diff.globalsDiff.removed.map((g) => g.name),
      ...diff.globalsDiff.typeChanged.map((g) => g.name),
    ],
    phase: 'stage',
  });

  session.patchSeq += 1;
  const txBcPath = path.join(session.workDir, `migrate_epoch${toEpoch}_v${session.patchSeq}.tbc`);
  await writeFile(txBcPath, compiled.bytes);

  const stageRes = await session._send({
    op: 'migrate_stage',
    bcPath: txBcPath,
    preserveSlots: (opts.preserveSlots ?? preserveSlots).map((p) => ({ fromSlot: p.fromSlot, toSlot: p.toSlot })),
    defaultValues,
    initFnIndices: compiled.initFnIndices ?? [],
    failTransform: Boolean(opts.failTransform),
  });
  if (!stageRes.ok) {
    return {
      status: 'rolled_back',
      phase: 'stage',
      error: stageRes.error,
      staticEpoch: session.staticEpoch,
      runtimeResponse: stageRes,
      reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
    };
  }

  if (opts.forceRollbackAfterStage) {
    const rbRes = await session._send({ op: 'migrate_rollback' });
    return {
      status: 'rolled_back',
      phase: 'rollback',
      staticEpoch: rbRes.staticEpoch ?? session.staticEpoch,
      runtimeResponse: rbRes,
      reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
    };
  }

  const commitRes = await session._send({
    op: 'migrate_commit',
    functions: mapping.manifest,
  });
  if (!commitRes.ok) {
    await session._send({ op: 'migrate_rollback' }).catch(() => {});
    return {
      status: 'rolled_back',
      phase: 'commit',
      error: commitRes.error,
      staticEpoch: session.staticEpoch,
      runtimeResponse: commitRes,
    };
  }

  session.currentSource = newSource;
  session.staticEpoch = commitRes.staticEpoch ?? toEpoch;
  session._bindModuleState(diff.newMod, mapping);

  return {
    status: 'committed',
    staticEpoch: session.staticEpoch,
    staticSchemaHash: session.currentStaticSchemaHash,
    globalsDiff: diff.globalsDiff,
    preservedSlots: preserveSlots,
    runtimeResponse: commitRes,
    reloadEnvelope: svcTx.artifacts?.reloadEnvelope,
  };
}
