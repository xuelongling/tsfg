// SPDX-License-Identifier: MIT
// Unified Windows x64 & Linux x86_64 AOT Compiler Driver Facade
// (`tsfg-frontend.exe --tsfg-hir-v1` -> `tsfg-core-ir.exe --tsfg-unified-v1 --emit=obj` -> native link).
export {
  compileHirJsonToWindowsAotExe,
  compileTsToLinuxAot,
  compileTsToUnifiedArtifacts,
  compileTsToWindowsAot,
  detectRuntimeSupportsTsfgRtAbi,
  ensureLinuxTsfgRuntimeLib,
  ensureTsfgRuntimeLib,
  runTsOnWindowsAot,
} from './aot/driver.mjs';
