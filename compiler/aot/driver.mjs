// SPDX-License-Identifier: MIT
// Unified Windows x64, Linux x86_64, & Wasm32-Web AOT Driver Entry Module.
import { buildTimingsMs, compileTsFilesToHir, runCoreIrUnified } from '../ts-driver.mjs';
import { WASM32_WEB_TARGET } from '../tsfg-identity.mjs';

export {
  compileHirJsonToWindowsAotExe,
  compileTsToWindowsAot,
  detectRuntimeSupportsTsfgRtAbi,
  ensureTsfgRuntimeLib,
  runTsOnWindowsAot,
} from './link-windows.mjs';
export {
  compileTsToLinuxAot,
  ensureLinuxTsfgRuntimeLib,
} from './link-linux.mjs';
export {
  WASM32_COMMON_ISA_FLAGS,
  WASM32_DEFAULT_INITIAL_MEMORY_BYTES,
  WASM32_DEFAULT_MAX_MEMORY_BYTES,
  WASM32_SHARED_ISA_FLAGS,
  buildWasmAotFromLlvmIr,
  buildWasmDylinkPatchFromLlvmIr,
  compileIrOrCToWasmObj,
  compileTsToWasmAot,
  compressWasmBrotli,
  getWasmBrotliParams,
  linkWasmModule,
  splitWasmDebugInfo,
  writeWasmBrotliFile,
} from './link-wasm.mjs';

/**
 * Compile TypeScript directly to unified MLIR/LLVM/COFF-obj/ELF-obj/Wasm32/Bytecode-v3/ABI/SPIR-V artifacts
 * via `tsfg-frontend --tsfg-hir-v1` -> `tsfg-core-ir --tsfg-unified-v1`.
 */
export function compileTsToUnifiedArtifacts(sourceText, opts = {}) {
  const totalStartNs = process.hrtime.bigint();
  const fastDevLink = Boolean(opts.fastDevLink || opts.fastDev || opts.fastLink);
  if (fastDevLink && (opts.forbidFastDev || opts.profile === 'release')) {
    throw new TypeError('tsfg-aot: --fast-dev / fastDevLink is forbidden with release profile or release packaging');
  }
  const files = opts.files ?? [{ path: opts.filePath ?? '/src/main.ts', content: sourceText }];
  const { hir, hirJson, stageTimingsNs: hirStageNs } = compileTsFilesToHir(files, opts);
  const rawTarget = opts.target ?? 'x86_64-pc-windows-msvc';
  const isWasm32 = rawTarget === WASM32_WEB_TARGET.target || rawTarget.startsWith('wasm32');
  const target = isWasm32 ? WASM32_WEB_TARGET.triple : rawTarget;
  const isDebug = Boolean(fastDevLink || opts.optLevel === 'O0' || opts.profile === 'debug');
  const optFlag = isDebug ? '--opt=O0' : '--opt=O2';
  const aotProfile = opts.aotProfile ?? (isDebug ? 'dev-hotreload' : 'release-patchable');
  const profileArgs = [`--profile=${aotProfile}`];
  if (!isDebug && opts.mode !== 'dylink' && opts.useHotCalls !== true) {
    profileArgs.push('--direct-calls');
  }
  const runtimeAbi = opts.runtimeAbi ?? 'tsfg_rt';
  const emitOnlyFnIds = Array.isArray(opts.emitOnlyFnIds)
    ? opts.emitOnlyFnIds.map((s) => String(s).trim()).filter(Boolean)
    : (typeof opts.emitOnlyFnIds === 'string'
        ? opts.emitOnlyFnIds.split(',').map((s) => s.trim()).filter(Boolean)
        : []);
  const emitOnlyArgs = emitOnlyFnIds.length > 0 ? [`--emit-only-fn-ids=${emitOnlyFnIds.join(',')}`] : [];
  const isaArgs = isWasm32
    ? ['--isa=simd128']
    : (opts.isa ? [`--isa=${opts.isa}`] : []);

  const emit = (mode, extra = []) => runCoreIrUnified(
    hirJson,
    [`--emit=${mode}`, `--target=${target}`, ...profileArgs, optFlag, `--runtime-abi=${runtimeAbi}`, ...isaArgs, ...extra],
    opts,
  );

  let bytecodeEmitNs = 0n;
  let mlirLlvmCodegenNs = 0n;
  const result = { hir, hirJson };
  if (opts.emitBytecode !== false) {
    const t0 = process.hrtime.bigint();
    result.bytecode = emit('bytecode', [`--bytecode-version=${opts.bytecodeVersion ?? 3}`]);
    bytecodeEmitNs += process.hrtime.bigint() - t0;
  }
  if (opts.emitMlir) {
    const t0 = process.hrtime.bigint();
    result.mlir = emit('mlir', emitOnlyArgs).toString('utf8');
    mlirLlvmCodegenNs += process.hrtime.bigint() - t0;
  }
  if (opts.emitLlvmIr) {
    const t0 = process.hrtime.bigint();
    result.llvmIr = emit('llvm-ir', emitOnlyArgs).toString('utf8');
    mlirLlvmCodegenNs += process.hrtime.bigint() - t0;
  }
  if (opts.emitObj) {
    const t0 = process.hrtime.bigint();
    result.objBytes = emit('obj', emitOnlyArgs);
    mlirLlvmCodegenNs += process.hrtime.bigint() - t0;
  }
  if (opts.emitAbi) result.abi = JSON.parse(emit('abi').toString('utf8'));
  if (opts.emitSpirv) result.spirv = emit('spirv', opts.kernel ? [`--kernel=${opts.kernel}`] : []);

  const totalNs = process.hrtime.bigint() - totalStartNs;
  result.timingsMs = buildTimingsMs({
    frontendSnapshotNs: hirStageNs?.frontendSnapshotNs ?? 0n,
    hirCoreIrNs: hirStageNs?.hirCoreIrNs ?? 0n,
    bytecodeEmitNs,
    mlirLlvmCodegenNs,
    lldLinkNs: 0n,
    totalNs,
  });
  return result;
}
