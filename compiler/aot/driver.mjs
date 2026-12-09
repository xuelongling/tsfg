// SPDX-License-Identifier: MIT
// Unified Windows x64 & Linux x86_64 AOT Driver Entry Module.
import { compileTsFilesToHir, runCoreIrUnified } from '../ts-driver.mjs';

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

/**
 * Compile TypeScript directly to unified MLIR/LLVM/COFF-obj/Bytecode-v3/ABI/SPIR-V artifacts
 * via `tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1`.
 */
export function compileTsToUnifiedArtifacts(sourceText, opts = {}) {
  const files = opts.files ?? [{ path: opts.filePath ?? '/src/main.ts', content: sourceText }];
  const { hir, hirJson } = compileTsFilesToHir(files, opts);
  const target = opts.target ?? 'x86_64-pc-windows-msvc';
  const optFlag = (opts.optLevel === 'O0' || opts.profile === 'debug') ? '--opt=O0' : '--opt=O2';
  const runtimeAbi = opts.runtimeAbi ?? 'tsfg_rt';

  const emit = (mode, extra = []) => runCoreIrUnified(
    hirJson,
    [`--emit=${mode}`, `--target=${target}`, optFlag, `--runtime-abi=${runtimeAbi}`, ...extra],
    opts,
  );

  const result = { hir, hirJson };
  if (opts.emitBytecode !== false) result.bytecode = emit('bytecode', [`--bytecode-version=${opts.bytecodeVersion ?? 3}`]);
  if (opts.emitMlir) result.mlir = emit('mlir').toString('utf8');
  if (opts.emitLlvmIr) result.llvmIr = emit('llvm-ir').toString('utf8');
  if (opts.emitObj) result.objBytes = emit('obj');
  if (opts.emitAbi) result.abi = JSON.parse(emit('abi').toString('utf8'));
  if (opts.emitSpirv) result.spirv = emit('spirv', opts.kernel ? [`--kernel=${opts.kernel}`] : []);
  return result;
}
