// SPDX-License-Identifier: MIT
// Unified Windows x64, Linux x86_64, & Wasm32-Web AOT Compiler Driver Facade.
export {
  WASM32_COMMON_ISA_FLAGS,
  WASM32_DEFAULT_MAX_MEMORY_BYTES,
  WASM32_SHARED_ISA_FLAGS,
  buildWasmAotFromLlvmIr,
  buildWasmDylinkPatchFromLlvmIr,
  compileHirJsonToWindowsAotExe,
  compileIrOrCToWasmObj,
  compileTsToLinuxAot,
  compileTsToUnifiedArtifacts,
  compileTsToWasmAot,
  compileTsToWindowsAot,
  compressWasmBrotli,
  detectRuntimeSupportsTsfgRtAbi,
  ensureLinuxTsfgRuntimeLib,
  ensureTsfgRuntimeLib,
  getWasmBrotliParams,
  linkWasmModule,
  runTsOnWindowsAot,
  splitWasmDebugInfo,
  writeWasmBrotliFile,
} from './aot/driver.mjs';
