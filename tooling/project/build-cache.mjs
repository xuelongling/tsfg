// SPDX-License-Identifier: MIT
// Content-Addressed Incremental Project Build Cache & Orchestrator (`buildTsfgProject`).
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  canonical,
  effectHash,
  functionId,
  sha256,
  signatureHash,
  WINDOWS_X64_TARGET,
} from '../../compiler/tsfg-identity.mjs';
import { emitAbiArtifact } from '../../compiler/abi.mjs';
import { generateTsDeclarations, generateZigBindings } from '../../compiler/bindgen.mjs';
import { buildTimingsMs, compileTsFilesToCoreAndR05 } from '../../compiler/ts-driver.mjs';
import { compileTsToWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  emitEcsTmeta,
  extractEcsFromTsSource,
} from '../../compiler/ecs-query-compiler.mjs';
import { encodeDialectToR05Bytecode } from '../diff-platform/generator.mjs';
import {
  enforceProjectEffectPolicies,
  extractConcreteExportedFunctions,
  extractExportEffectsFromHir,
  loadProjectManifestAndSources,
  resolveProjectReflectionMode,
} from './manifest.mjs';
import { buildCombinedPackageDts } from './hir-materializer.mjs';
import {
  compileSourcesToTsfgHirV1,
  extractGenericHirTemplates,
} from './generic-templates.mjs';
import {
  loadProjectDependencies,
  prepareConcreteCompilationUnit,
  rewriteBareDepPaths,
} from './dependency-graph.mjs';
import { sealLocalPackage } from './packager.mjs';

export function computeProjectBuildKey({
  manifest,
  primarySource,
  effectiveComponents,
  effectiveSystems,
  compileRealTs,
  reflectionMode,
  sources,
  loadedDeps,
}) {
  return sha256(
    Buffer.from(
      canonical({
        manifest: {
          name: manifest.name,
          version: manifest.version,
          entryFile: primarySource?.rel ?? null,
          entryFunction: manifest.entryFunction ?? null,
          components: effectiveComponents,
          systems: effectiveSystems,
          abiFunctions: manifest.abiFunctions ?? [],
          effectPolicies: manifest.effectPolicies ?? [],
          irProgram: manifest.irProgram ?? null,
          compileRealTs,
          reflectionMode: reflectionMode ?? 'full',
        },
        sources: [...sources]
          .sort((a, b) => a.rel.localeCompare(b.rel))
          .map((s) => ({ rel: s.rel, sha256: s.sha256 })),
        deps: loadedDeps.map((d) => ({
          name: d.name,
          digest: d.digest,
          abiHash: d.abiHash,
          exports: d.exports,
          exportEffects: d.exportEffects ?? {},
          genericTemplates: d.genericTemplates,
        })),
        target: WINDOWS_X64_TARGET,
      }),
    ),
  );
}

export async function readBuildCache(cacheFile, buildKey) {
  try {
    const cached = JSON.parse(await readFile(cacheFile, 'utf8'));
    if (cached.buildKey !== buildKey) return null;
    return {
      abiBytes: Buffer.from(cached.abiBase64, 'base64'),
      abiHash: cached.abiHash,
      tmetaBytes: Buffer.from(cached.tmetaBase64, 'base64'),
      bytecodeBytes: Buffer.from(cached.bytecodeBase64, 'base64'),
      tpkgBytes: Buffer.from(cached.tpkgBase64, 'base64'),
      zigBindings: cached.zigBindings,
      dtsDeclarations: cached.dtsDeclarations,
      conflictGraph: cached.conflictGraph,
      compiledExports: cached.compiledExports ?? [],
      exportIndices: cached.exportIndices ?? {},
      genericTemplates: cached.genericTemplates ?? [],
      hirProgram: cached.hirProgram ?? null,
      reflectionMode: cached.reflectionMode ?? 'full',
      usedRealTsPipeline: Boolean(cached.usedRealTsPipeline),
    };
  } catch {
    return null;
  }
}

export async function writeBuildCache(cacheFile, buildKey, outputs) {
  await writeFile(
    cacheFile,
    canonical({
      buildKey,
      abiBase64: outputs.abiBytes.toString('base64'),
      abiHash: outputs.abiHash,
      tmetaBase64: outputs.tmetaBytes.toString('base64'),
      bytecodeBase64: outputs.bytecodeBytes.toString('base64'),
      tpkgBase64: outputs.tpkgBytes.toString('base64'),
      zigBindings: outputs.zigBindings,
      dtsDeclarations: outputs.dtsDeclarations,
      conflictGraph: outputs.conflictGraph,
      compiledExports: outputs.compiledExports,
      exportIndices: outputs.exportIndices,
      genericTemplates: outputs.genericTemplates,
      hirProgram: outputs.hirProgram,
      reflectionMode: outputs.reflectionMode ?? 'full',
      usedRealTsPipeline: outputs.usedRealTsPipeline,
    }),
    'utf8',
  );
}

function buildTmetaFunctionEntries(hirProgram, manifestName, rootVirtualPath) {
  if (!hirProgram || !Array.isArray(hirProgram.functions)) return [];
  const staticSchema = sha256(`tsfg.static-schema\0${manifestName}`);
  const seen = new Set();
  const entries = [];
  for (const fn of hirProgram.functions) {
    if (fn.kind !== 'function' && fn.kind !== 'ecs_system' && fn.kind !== 'gpu_kernel') continue;
    if (!fn.name) continue;
    const paramTypes = (fn.params ?? []).map((p) => String(p.type ?? 'void'));
    const retType = String(fn.returnType ?? 'void');
    const sourcePath = fn.modulePath ?? fn.filePath ?? rootVirtualPath ?? '/src/main.ts';
    const fnId = functionId(sourcePath, fn.name, retType, paramTypes);
    if (seen.has(fnId)) continue;
    seen.add(fnId);
    const effList = Array.isArray(fn.effects) ? fn.effects : [];
    entries.push({
      captureLayoutHash: sha256(`tsfg.capture\0${fn.id ?? fn.name}`),
      effectHash: effectHash({
        mayAllocate: effList.includes('heap_alloc'),
        mayCallHost: effList.includes('host_io'),
        mayThrow: effList.includes('throw'),
      }),
      exported: Boolean(fn.exported),
      functionId: fnId,
      name: fn.name,
      signatureHash: signatureHash(retType, paramTypes),
      staticSchemaHash: staticSchema,
    });
  }
  return entries;
}

function sanitizeHirForStrippedDts(hirProgram, abiTypeNames) {
  if (!hirProgram) return null;
  return {
    ...hirProgram,
    types: (hirProgram.types ?? []).map((td) => {
      if (abiTypeNames.has(td.name) || td.abi === true || td.isAbi === true) return td;
      return {
        ...td,
        fields: (td.fields ?? []).map((f, idx) => ({ ...f, name: `f${idx}` })),
      };
    }),
    functions: (hirProgram.functions ?? []).filter((fn) => Boolean(fn.exported)),
  };
}

/**
 * Build a tsfg project from `tsfg.project.json` with deterministic incremental caching.
 * Clean build and incremental build ALWAYS produce byte-identical artifacts.
 */
export async function buildTsfgProject(projectDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new TypeError('r13-fast-dev-forbidden: --fast-dev is forbidden in release/project packaging builds');
  }
  const totalStartNs = process.hrtime.bigint();
  const snapStartNs = totalStartNs;
  const outDir = opts.outDir ?? path.join(projectDir, 'dist');
  const cacheDir = opts.cacheDir ?? path.join(projectDir, '.tsfg-cache');

  const { manifest, sources, primarySource } = await loadProjectManifestAndSources(projectDir);
  const {
    loadedDeps,
    loadedPkgRecords,
    depHirVirtualFiles,
    depRewriteSpecs,
  } = await loadProjectDependencies(projectDir, manifest);

  const combinedSource = sources.map((s) => s.text).join('\n');
  const extractedEcs = extractEcsFromTsSource(combinedSource);
  const effectiveComponents = manifest.components ?? extractedEcs.components;
  const effectiveSystems = manifest.systems ?? extractedEcs.systems;
  const compileRealTs = !manifest.irProgram && sources.length > 0;
  const reflectionMode = resolveProjectReflectionMode(manifest, opts);

  const buildKey = computeProjectBuildKey({
    manifest,
    primarySource,
    effectiveComponents,
    effectiveSystems,
    compileRealTs,
    reflectionMode,
    sources,
    loadedDeps,
  });

  await mkdir(outDir, { recursive: true });
  await mkdir(cacheDir, { recursive: true });
  const cacheFile = path.join(cacheDir, `${buildKey.slice(7, 23)}.json`);

  /** @type {any} */
  let outputs = opts.clean ? null : await readBuildCache(cacheFile, buildKey);
  const cacheHit = outputs !== null;
  let frontendSnapshotNs = process.hrtime.bigint() - snapStartNs;
  let hirCoreIrNs = 0n;
  let bytecodeEmitNs = 0n;
  let mlirLlvmCodegenNs = 0n;
  let lldLinkNs = 0n;

  if (!outputs) {
    const prepStartNs = process.hrtime.bigint();
    const schemas = compileComponentSchemas(effectiveComponents);
    const conflictGraph = analyzeQueryConflictGraph(effectiveSystems, schemas);
    const abiTypeNames = new Set(schemas.filter((c) => c.abi).map((c) => c.name));

    const abiArtifact = emitAbiArtifact({
      moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
      types: schemas.map((c) => ({
        kind: 'struct',
        name: c.name,
        fields: c.fields.map((f, fi) => ({
          name: reflectionMode === 'stripped' && !c.abi ? `f${fi}` : f.name,
          type: f.type,
        })),
      })),
      functions: manifest.abiFunctions ?? [
        { name: 'step_frame', params: [{ name: 'dt_ms', type: 'i32' }, { name: 'flags', type: 'i32' }], returnType: 'i32' },
      ],
    });
    const abiHash = abiArtifact.payload.abiHash;
    hirCoreIrNs += process.hrtime.bigint() - prepStartNs;

    let bytecodeBytes;
    let compiledExports = [];
    let exportIndices = {};
    let usedRealTsPipeline = false;
    let hirProgram = null;
    let genericTemplates = [];
    let tmetaFunctions = [];
    let rootVirtualPath = null;
    let hirSources = null;

    let hirStartNs = 0n;
    if (compileRealTs) {
      hirStartNs = process.hrtime.bigint();
      hirSources = sources.map((s) => ({ ...s, text: rewriteBareDepPaths(s.text, s.rel, depRewriteSpecs) }));
      rootVirtualPath = `/src/${primarySource.rel}`;
      const hirFiles = [
        ...hirSources.map((s) => ({ path: `/src/${s.rel}`, content: s.text })),
        ...depHirVirtualFiles,
      ];

      const hirResp = compileSourcesToTsfgHirV1(hirFiles, {
        rootFile: rootVirtualPath,
        frontendExe: opts.frontendExe,
      });
      if (hirResp.status !== 'ok' || !hirResp.program) {
        const msg = (hirResp.diagnostics ?? []).map((d) => `${d.code}:${d.message}`).join('; ')
          || `status=${hirResp.status ?? 'unknown'}`;
        throw new TypeError(`r12-hir-typecheck-failed: ${msg}`);
      }
      hirProgram = hirResp.program;
      enforceProjectEffectPolicies(hirProgram, manifest.effectPolicies ?? [], loadedPkgRecords);
      tmetaFunctions = buildTmetaFunctionEntries(hirProgram, manifest.name, rootVirtualPath);
    }

    const tmetaArtifact = emitEcsTmeta(schemas, conflictGraph, {
      abiHash,
      functions: tmetaFunctions,
      reflectionMode,
    });
    const zigBindings = generateZigBindings(abiArtifact.payload);
    const baseDts = generateTsDeclarations(abiArtifact.payload);

    if (compileRealTs) {
      genericTemplates = extractGenericHirTemplates(hirSources, { frontendExe: opts.frontendExe });

      const unit = prepareConcreteCompilationUnit({
        manifest,
        sources,
        primarySource,
        loadedPkgRecords,
        genericTemplates,
        rootVirtualPath,
      });
      hirCoreIrNs += process.hrtime.bigint() - hirStartNs;

      const compiled = compileTsFilesToCoreAndR05(unit.files, {
        rootFile: rootVirtualPath,
        entries: unit.entryNames,
        entry: unit.entryNames[0],
        abiHash,
        moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
        staticSchemaHash: tmetaArtifact.payload.reflectionDigest,
        optimize: opts.profile === 'release',
      });
      frontendSnapshotNs += compiled.stageTimingsNs?.frontendSnapshotNs ?? 0n;
      hirCoreIrNs += compiled.stageTimingsNs?.hirCoreIrNs ?? 0n;
      bytecodeEmitNs += compiled.stageTimingsNs?.bytecodeEmitNs ?? 0n;

      bytecodeBytes = compiled.bytes;
      compiledExports = [...compiled.exportsByName.keys()].sort();
      exportIndices = Object.fromEntries([...compiled.exportsByName.entries()].sort((a, b) => a[0].localeCompare(b[0])));
      usedRealTsPipeline = true;
    } else {
      const bcStartNs = process.hrtime.bigint();
      const irProg = manifest.irProgram ?? {
        name: 'step_frame',
        returnType: 'i32',
        ops: [
          { op: 'tsfg.fuel' },
          { op: 'tsfg.add_i32', result: 'r0', operands: ['a', 'b'] },
          { op: 'tsfg.return', operands: ['r0'] },
        ],
      };
      const bcMod = {
        abiHash,
        functions: [
          {
            functionId: sha256(Buffer.from(`fn:${manifest.name}:${irProg.name}`)),
            name: irProg.name,
            returnType: irProg.returnType,
            params: [{ name: 'a', type: irProg.returnType }, { name: 'b', type: irProg.returnType }],
            ops: irProg.ops[0]?.op === 'tsfg.fuel' ? irProg.ops : [{ op: 'tsfg.fuel' }, ...irProg.ops],
          },
        ],
      };
      bytecodeBytes = encodeDialectToR05Bytecode(bcMod);
      compiledExports = [irProg.name];
      exportIndices = { [irProg.name]: 0 };
      bytecodeEmitNs += process.hrtime.bigint() - bcStartNs;
    }

    const sealStartNs = process.hrtime.bigint();
    const dtsHir = reflectionMode === 'stripped' ? sanitizeHirForStrippedDts(hirProgram, abiTypeNames) : hirProgram;
    const dtsDeclarations = buildCombinedPackageDts(baseDts, dtsHir, genericTemplates);

    const pkg = sealLocalPackage({
      name: manifest.name,
      version: manifest.version,
      abiHash,
      abiBytes: abiArtifact.bytes,
      tmetaBytes: tmetaArtifact.bytes,
      bytecodeBytes,
      exports: [...new Set([...compiledExports, ...genericTemplates.map((t) => t.name), ...schemas.map((s) => s.name)])],
      exportEffects: extractExportEffectsFromHir(hirProgram),
      zigBindings,
      dtsDeclarations,
      hirProgram,
      genericTemplates,
      reflectionMode,
    });
    bytecodeEmitNs += process.hrtime.bigint() - sealStartNs;

    outputs = {
      abiBytes: abiArtifact.bytes,
      abiHash,
      tmetaBytes: tmetaArtifact.bytes,
      bytecodeBytes,
      tpkgBytes: pkg.bytes,
      zigBindings,
      dtsDeclarations,
      conflictGraph,
      compiledExports,
      exportIndices,
      genericTemplates,
      hirProgram: reflectionMode === 'stripped' ? null : hirProgram,
      reflectionMode,
      usedRealTsPipeline,
    };

    await writeBuildCache(cacheFile, buildKey, outputs);
  }

  const paths = {
    abiPath: path.join(outDir, `${manifest.name}.tsfgabi`),
    tmetaPath: path.join(outDir, `${manifest.name}.tmeta`),
    bytecodePath: path.join(outDir, `${manifest.name}.tbc`),
    tpkgPath: path.join(outDir, `${manifest.name}.tpkg`),
    zigBindingsPath: path.join(outDir, `${manifest.name}_abi.zig`),
    dtsPath: path.join(outDir, `${manifest.name}.d.ts`),
    aotPath: null,
    pdbPath: null,
  };
  await Promise.all([
    writeFile(paths.abiPath, outputs.abiBytes),
    writeFile(paths.tmetaPath, outputs.tmetaBytes),
    writeFile(paths.bytecodePath, outputs.bytecodeBytes),
    writeFile(paths.tpkgPath, outputs.tpkgBytes),
    writeFile(paths.zigBindingsPath, outputs.zigBindings, 'utf8'),
    writeFile(paths.dtsPath, outputs.dtsDeclarations, 'utf8'),
  ]);

  let aotArtifact = null;
  if ((opts.emitAot || manifest.emitAot) && primarySource) {
    const detectedExports = extractConcreteExportedFunctions(primarySource.text, primarySource.rel);
    const entryNames = manifest.entryFunction
      ? [manifest.entryFunction]
      : detectedExports.length > 0
        ? detectedExports
        : ['main'];
    const aotMode = opts.aotMode ?? manifest.aotMode ?? 'exe';
    aotArtifact = await compileTsToWindowsAot(primarySource.abs, {
      isFile: true,
      entries: entryNames,
      entry: entryNames[0],
      mode: aotMode,
      profile: opts.profile ?? 'release',
      tag: manifest.name,
      outDir,
      outPath: path.join(outDir, `${manifest.name}.${aotMode}`),
      emitPdb: true,
      forbidFastDev: true,
    });
    paths.aotPath = aotArtifact.outPath;
    paths.pdbPath = aotArtifact.pdbPath;
    frontendSnapshotNs += aotArtifact.stageTimingsNs?.frontendSnapshotNs ?? 0n;
    hirCoreIrNs += aotArtifact.stageTimingsNs?.hirCoreIrNs ?? 0n;
    bytecodeEmitNs += aotArtifact.stageTimingsNs?.bytecodeEmitNs ?? 0n;
    mlirLlvmCodegenNs += aotArtifact.stageTimingsNs?.mlirLlvmCodegenNs ?? 0n;
    lldLinkNs += aotArtifact.stageTimingsNs?.lldLinkNs ?? 0n;
  }

  const outputDigest = sha256(
    Buffer.concat([
      outputs.abiBytes,
      outputs.tmetaBytes,
      outputs.bytecodeBytes,
      outputs.tpkgBytes,
      Buffer.from(outputs.zigBindings, 'utf8'),
    ]),
  );

  const timingsMs = buildTimingsMs({
    frontendSnapshotNs,
    hirCoreIrNs,
    bytecodeEmitNs,
    mlirLlvmCodegenNs,
    lldLinkNs,
    totalNs: process.hrtime.bigint() - totalStartNs,
  });

  return {
    aotArtifact,
    buildKey,
    cacheHit,
    loadedDeps,
    outputDigest,
    outputs,
    paths,
    timingsMs,
  };
}
