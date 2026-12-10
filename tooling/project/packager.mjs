// SPDX-License-Identifier: MIT
// Standalone Precompiled `.tpkg` Archive Sealer & Verifier.
import { canonical, contractSetId, sha256, WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { validateAbiArtifact } from '../../compiler/abi.mjs';
import { validateTmetaArtifact } from '../../compiler/protocols.mjs';
import { extractExportEffectsFromHir } from './manifest.mjs';

function normalizeExportEffects(rawMap, hirProgram) {
  const src = rawMap && typeof rawMap === 'object' && !Array.isArray(rawMap)
    ? rawMap
    : extractExportEffectsFromHir(hirProgram);
  /** @type {[string, string[]][]} */
  const pairs = [];
  for (const [k, v] of Object.entries(src ?? {})) {
    if (!Array.isArray(v) || v.some((e) => typeof e !== 'string')) {
      throw new TypeError(`r12-tpkg-effects-invalid: malformed exportEffects entry for '${k}'`);
    }
    pairs.push([k, [...new Set(v)].sort()]);
  }
  pairs.sort((a, b) => a[0].localeCompare(b[0]));
  return Object.fromEntries(pairs);
}

/**
 * Seal a standalone precompiled `.tpkg` archive containing `.tbc`, `.tmeta`, `.tsfgabi`,
 * `.d.ts`, concrete `tsfg.hir.v1` HIR, verified per-export effect sets, AND generic HIR templates
 * (consumable completely detached after original `.ts` sources are deleted).
 */
export function sealLocalPackage(pkgSpec) {
  const reflectionMode = pkgSpec.reflectionMode ?? 'full';
  if (reflectionMode !== 'full' && reflectionMode !== 'stripped') {
    throw new TypeError(`r12-tpkg-reflection: invalid reflectionMode '${reflectionMode}' (expected 'full' or 'stripped')`);
  }
  const genericTemplates = [...(pkgSpec.genericTemplates ?? [])].sort((a, b) => a.name.localeCompare(b.name));
  const genericTemplatesDigest = sha256(Buffer.from(canonical(genericTemplates), 'utf8'));
  const exportEffects = normalizeExportEffects(pkgSpec.exportEffects, pkgSpec.hirProgram);
  const rawSourceModules = Array.isArray(pkgSpec.sourceModules) ? pkgSpec.sourceModules : [];
  const sourceModules = rawSourceModules
    .filter((m) => m && typeof m.path === 'string' && typeof m.content === 'string' && m.path.length > 0)
    .map((m) => ({
      content: m.content.startsWith('\uFEFF') ? m.content.slice(1) : m.content,
      path: m.path.replace(/\\/g, '/').replace(/^\.\//, '').replace(/^\/+/, ''),
    }))
    .sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  const entryModule = typeof pkgSpec.entryModule === 'string' && pkgSpec.entryModule.length > 0
    ? pkgSpec.entryModule.replace(/\\/g, '/').replace(/^\.\//, '').replace(/^\/+/, '')
    : (sourceModules.length > 0 ? sourceModules[0].path : undefined);
  const payload = {
    abiBase64: Buffer.from(pkgSpec.abiBytes).toString('base64'),
    abiHash: pkgSpec.abiHash,
    bytecodeBase64: Buffer.from(pkgSpec.bytecodeBytes).toString('base64'),
    contractSetId: contractSetId(),
    dtsDeclarations: pkgSpec.dtsDeclarations,
    ...(entryModule ? { entryModule } : {}),
    exportEffects,
    exports: [...new Set(pkgSpec.exports ?? [])].sort(),
    format: 'tsfg.package',
    formatVersion: 1,
    genericTemplates,
    genericTemplatesDigest,
    hirProgram: reflectionMode === 'stripped' ? null : (pkgSpec.hirProgram ?? null),
    name: pkgSpec.name,
    ...(sourceModules.length > 0 ? { sourceModules } : {}),
    target: WINDOWS_X64_TARGET,
    tmetaBase64: Buffer.from(pkgSpec.tmetaBytes).toString('base64'),
    version: pkgSpec.version,
    zigBindings: pkgSpec.zigBindings,
  };
  const payloadText = canonical(payload);
  const digest = sha256(Buffer.from(payloadText, 'utf8'));
  const envelope = {
    digest,
    family: 'tsfg.package',
    payload: payloadText,
    version: 1,
  };
  return {
    bytes: Buffer.from(canonical(envelope), 'utf8'),
    digest,
    payload,
  };
}

/**
 * Load & strictly verify a local precompiled `.tpkg` archive completely detached from source files.
 */
export function loadLocalPackage(rawBytes, expected = {}) {
  let env;
  try {
    env = JSON.parse(Buffer.from(rawBytes).toString('utf8'));
  } catch {
    throw new TypeError('r12-tpkg-malformed: invalid JSON envelope');
  }
  if (env.family !== 'tsfg.package' || env.version !== 1 || typeof env.payload !== 'string') {
    throw new TypeError('r12-tpkg-version: unsupported .tpkg format or version');
  }
  const actualDigest = sha256(Buffer.from(env.payload, 'utf8'));
  if (actualDigest !== env.digest) {
    throw new TypeError(`r12-tpkg-tampered: digest mismatch (${actualDigest} !== ${env.digest})`);
  }
  const payload = JSON.parse(env.payload);
  if (payload.target?.target !== WINDOWS_X64_TARGET.target) {
    throw new TypeError(`r12-tpkg-target: incompatible target ${payload.target?.target}`);
  }
  if (expected.contractSetId && payload.contractSetId !== expected.contractSetId) {
    throw new TypeError('r12-tpkg-contract-set: incompatible contractSetId');
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) {
    throw new TypeError('r12-tpkg-abi-mismatch: incompatible ABI hash');
  }

  const abiBytes = Buffer.from(payload.abiBase64, 'base64');
  const tmetaBytes = Buffer.from(payload.tmetaBase64, 'base64');
  const bytecodeBytes = Buffer.from(payload.bytecodeBase64, 'base64');
  validateAbiArtifact(abiBytes, { abiHash: payload.abiHash });
  const { payload: tmetaPayload } = validateTmetaArtifact(tmetaBytes, { abiHash: payload.abiHash });
  if (bytecodeBytes.subarray(0, 8).toString('ascii') !== 'TSFGR05B') {
    throw new TypeError('r12-tpkg-bad-bytecode: invalid TSFGR05B magic inside package');
  }

  const genericTemplates = Array.isArray(payload.genericTemplates) ? payload.genericTemplates : [];
  if (payload.genericTemplatesDigest) {
    const actualTmplDigest = sha256(Buffer.from(canonical(genericTemplates), 'utf8'));
    if (actualTmplDigest !== payload.genericTemplatesDigest) {
      throw new TypeError('r12-tpkg-tampered: genericTemplatesDigest mismatch');
    }
  }
  for (const tmpl of genericTemplates) {
    if (!tmpl.name || !tmpl.hirTemplate || !Array.isArray(tmpl.typeParams)) {
      throw new TypeError(`r12-tpkg-generic-invalid: malformed generic HIR template '${tmpl?.name}'`);
    }
  }

  const exportEffects = normalizeExportEffects(payload.exportEffects, payload.hirProgram);

  const sourceModules = Array.isArray(payload.sourceModules)
    ? payload.sourceModules
      .filter((m) => m && typeof m.path === 'string' && typeof m.content === 'string')
      .map((m) => ({ path: m.path, content: m.content }))
    : [];
  const entryModule = typeof payload.entryModule === 'string' && payload.entryModule.length > 0
    ? payload.entryModule
    : (sourceModules.length > 0 ? sourceModules[0].path : null);

  return {
    abiBytes,
    abiHash: payload.abiHash,
    bytecodeBytes,
    digest: env.digest,
    dtsDeclarations: payload.dtsDeclarations,
    entryModule,
    exportEffects,
    exports: payload.exports,
    genericTemplates,
    hirProgram: payload.hirProgram ?? null,
    name: payload.name,
    reflectionStripped: Boolean(tmetaPayload.types?.some((t) => t.stripped === true)),
    sourceModules,
    tmetaBytes,
    version: payload.version,
    zigBindings: payload.zigBindings,
  };
}
