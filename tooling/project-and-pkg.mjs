// SPDX-License-Identifier: MIT
// R12 Production Project Build & Package Workflow Facade.
export {
  checkSourceTsfgCompliance,
  enforceProjectEffectPolicies,
  evaluateHirEffectPolicies,
  extractExportEffectsFromHir,
  mangleGenericName,
  normalizeEffectPolicies,
  resolveProjectReflectionMode,
} from './project/manifest.mjs';
export {
  compileSourcesToTsfgHirV1,
  extractGenericHirTemplates,
  instantiateGenericTemplate,
} from './project/generic-templates.mjs';
export {
  emitHirExpr,
  emitHirStmts,
  materializeDetachedPackageModule,
  materializeMonomorphizedProgram,
} from './project/hir-materializer.mjs';
export {
  loadLocalPackage,
  sealLocalPackage,
} from './project/packager.mjs';
export { buildTsfgProject } from './project/build-cache.mjs';
