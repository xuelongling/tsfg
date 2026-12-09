// SPDX-License-Identifier: MIT
// Project Dependency Graph Resolution, Detached `.tpkg` Loading, and Generic Specialization Linking.
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { contractSetId } from '../../compiler/tsfg-identity.mjs';
import {
  extractConcreteExportedFunctions,
  mangleGenericName,
  parseGenericTypeApp,
  readBalanced,
  readIdentAt,
  scanTopLevelDecls,
  skipStringOrComment,
  skipWsAndComments,
  splitTopLevelCommas,
} from './manifest.mjs';
import { buildInlineConvHelperCode } from './hir-inline-conv.mjs';
import {
  emitConcreteSpecializationLines,
  hirTypeToTs,
  materializeDetachedPackageModule,
  synthConcreteDefaultExpr,
} from './hir-materializer.mjs';
import { instantiateGenericTemplate } from './generic-templates.mjs';
import { loadLocalPackage } from './packager.mjs';

export function resolveDepRelTarget(sourceRel, relTarget) {
  const fromDir = path.posix.dirname(`/src/${String(sourceRel ?? '').replace(/\\/g, '/')}`);
  const depAbs = `/src/${String(relTarget ?? '').replace(/^\.\//, '')}`;
  let rel = path.posix.relative(fromDir, depAbs);
  if (!rel.startsWith('.')) rel = `./${rel}`;
  return rel;
}

export function rewriteBareDepPaths(text, sourceRel, depRewriteSpecs) {
  let cur = text;
  for (const spec of depRewriteSpecs) {
    const escaped = spec.pkgName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const target = resolveDepRelTarget(sourceRel, spec.relTarget);
    cur = cur.replace(new RegExp(`(from\\s+['"])${escaped}(['"])`, 'g'), `$1${target}$2`);
  }
  return cur;
}

function rewriteGenericInstantiationsInSource(sourceText, genericNameSet) {
  const discovered = [];
  const seenKey = new Set();

  const rewritePass = (text) => {
    let out = '';
    let i = 0;
    const n = text.length;
    while (i < n) {
      const sk = skipStringOrComment(text, i);
      if (sk !== i) {
        out += text.slice(i, sk);
        i = sk;
        continue;
      }
      const id = readIdentAt(text, i);
      if (id && genericNameSet.has(id.value)) {
        const prevSlice = out.slice(Math.max(0, out.length - 32));
        if (!/\b(?:function|class|interface)\s+$/.test(prevSlice)) {
          const ws = skipWsAndComments(text, id.end);
          if (text[ws] === '<') {
            const bal = readBalanced(text, ws, '<', '>');
            if (bal) {
              const rewrittenInner = rewritePass(bal.inner);
              const args = splitTopLevelCommas(rewrittenInner);
              if (args.length > 0) {
                const mangled = mangleGenericName(id.value, args);
                const key = `${id.value}<${args.join(',')}>`;
                if (!seenKey.has(key)) {
                  seenKey.add(key);
                  discovered.push({ name: id.value, typeArgs: args, mangledName: mangled });
                }
                out += mangled;
                i = bal.end;
                continue;
              }
            }
          }
        }
      }
      if (id) {
        out += id.value;
        i = id.end;
      } else {
        out += text[i];
        i += 1;
      }
    }
    return out;
  };

  const text = rewritePass(sourceText);
  return { text, discovered };
}

function stripGenericDeclsFromSource(sourceText, moduleRel) {
  const decls = scanTopLevelDecls(sourceText, moduleRel).filter(
    (d) => (d.kind === 'function' || d.kind === 'class') && d.typeParams.length > 0,
  );
  if (decls.length === 0) return sourceText;
  let out = sourceText;
  for (const d of [...decls].sort((a, b) => b.declStart - a.declStart)) {
    out = out.slice(0, d.declStart) + out.slice(d.declEnd);
  }
  return out;
}

function rewriteDepImportsForConcrete(sourceText, depPlans) {
  let cur = sourceText;
  for (const plan of depPlans) {
    const escaped = plan.pkgName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    if (plan.dtsOnly) {
      cur = cur.replace(
        new RegExp(`((?:import|export)\\s+(?:type\\s+)?(?:[^'"\\n]*?\\s+from\\s+)?['"])${escaped}(['"])`, 'g'),
        `$1${plan.relTarget}$2`,
      );
      continue;
    }
    const re = new RegExp(`import\\s*\\{([^}]*)\\}\\s*from\\s*(['"])${escaped}\\2`, 'g');
    cur = cur.replace(re, (_full, specList, quote) => {
      const items = splitTopLevelCommas(specList);
      const outNames = [];
      const added = new Set();
      for (const item of items) {
        const clean = item.trim();
        if (!clean) continue;
        if (plan.genericNameSet.has(clean)) {
          const mangledList = plan.mangledByTemplate.get(clean) ?? [];
          for (const mn of mangledList) {
            if (!added.has(mn)) {
              added.add(mn);
              outNames.push(mn);
            }
          }
        } else if (!added.has(clean)) {
          added.add(clean);
          outNames.push(clean);
        }
      }
      if (outNames.length === 0) {
        return `import {} from ${quote}${plan.relTarget}${quote}`;
      }
      return `import { ${outNames.join(', ')} } from ${quote}${plan.relTarget}${quote}`;
    });
    cur = cur.replace(
      new RegExp(`((?:import|export)\\s+(?:type\\s+)?(?:[^'"\\n]*?\\s+from\\s+)?['"])${escaped}(['"])`, 'g'),
      `$1${plan.relTarget}$2`,
    );
  }
  return cur;
}

function synthesizeV3DtsCompanionModule(dtsText, pkgName) {
  const ifaces = scanTopLevelDecls(dtsText, `${pkgName}.d.ts`).filter((d) => d.kind === 'interface');
  const ifaceMap = new Map();
  const lines = [`// Legacy v3 interface companion for .d.ts-only .tpkg '${pkgName}'`];
  for (const iface of ifaces) {
    ifaceMap.set(iface.name, iface);
    lines.push(`export class ${iface.name} {`);
    for (const f of iface.fields ?? []) {
      const defVal = synthConcreteDefaultExpr(f.type, null) ?? '0';
      lines.push(`  ${f.name}: ${f.type} = ${defVal};`);
    }
    lines.push('  constructor() {}');
    lines.push('}');
  }
  if (ifaces.length === 0) {
    lines.push(`export const __tpkg_dts_${pkgName.replace(/[^a-zA-Z0-9_]/g, '_')}: i32 = 0;`);
  }
  return { content: lines.join('\n') + '\n', ifaceMap };
}

function lowerDtsOnlyImplementsForV3(sourceText, relPath, dtsIfaceMap, dtsRelTargets) {
  let cur = sourceText;
  for (const relTarget of dtsRelTargets) {
    const esc = relTarget.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    cur = cur.replace(
      new RegExp(`import\\s+type\\s*\\{([^}]*)\\}\\s*from\\s*(['"])${esc}\\2\\s*;?`, 'g'),
      (_full, specList, quote) => {
        const kept = splitTopLevelCommas(specList)
          .map((s) => s.trim())
          .filter((name) => name && dtsIfaceMap.has(name));
        if (kept.length === 0) return '';
        return `import { ${kept.join(', ')} } from ${quote}${relTarget}${quote};`;
      },
    );
  }
  if (dtsIfaceMap.size === 0) return cur;

  const classDecls = scanTopLevelDecls(cur, relPath).filter((d) => d.kind === 'class' && d.heritage);
  for (const cls of [...classDecls].sort((a, b) => b.declStart - a.declStart)) {
    const implMatch = cls.heritage.match(/\bimplements\s+([A-Za-z_]\w*)/);
    if (!implMatch || !dtsIfaceMap.has(implMatch[1])) continue;
    const ifaceName = implMatch[1];
    const iface = dtsIfaceMap.get(ifaceName);
    const ifaceFieldNames = new Set((iface.fields ?? []).map((f) => f.name));
    let snippet = cur.slice(cls.declStart, cls.declEnd);
    snippet = snippet.replace(new RegExp(`\\bimplements\\s+${ifaceName}\\b`), `extends ${ifaceName}`);
    for (const fName of ifaceFieldNames) {
      snippet = snippet.replace(
        new RegExp(`^\\s*(?:public\\s+|private\\s+|protected\\s+)?(?:readonly\\s+)?${fName}\\s*:\\s*[^;\\n]+;\\s*$`, 'gm'),
        '',
      );
    }
    snippet = snippet.replace(/(\bconstructor\s*\([^)]*\)\s*\{)/, '$1\n    super();');
    cur = cur.slice(0, cls.declStart) + snippet + cur.slice(cls.declEnd);
  }
  return cur;
}

/**
 * Load & verify all declared `.tpkg` dependencies in deterministic sorted order.
 */
export async function loadProjectDependencies(projectDir, manifest) {
  const loadedDeps = [];
  const loadedPkgRecords = [];
  const depHirVirtualFiles = [];
  const depRewriteSpecs = [];
  for (const dep of [...(manifest.dependencies ?? [])].sort((a, b) => a.name.localeCompare(b.name))) {
    const depRelPath = dep.path ?? dep.packagePath;
    if (typeof depRelPath !== 'string' || depRelPath.length === 0) {
      throw new TypeError(`r12-dep-path-missing: dependency '${dep.name}' requires a non-empty string 'path' (or 'packagePath')`);
    }
    const pkgPath = path.isAbsolute(depRelPath) ? depRelPath : path.resolve(projectDir, depRelPath);
    const raw = await readFile(pkgPath);
    const loaded = loadLocalPackage(raw, {
      abiHash: dep.expectedAbiHash,
      contractSetId: contractSetId(),
    });
    loadedDeps.push({
      name: dep.name,
      digest: loaded.digest,
      abiHash: loaded.abiHash,
      exports: loaded.exports,
      exportEffects: loaded.exportEffects ?? {},
      dtsDeclarations: loaded.dtsDeclarations,
      genericTemplates: loaded.genericTemplates.map((t) => t.name),
    });
    const safeName = dep.name.replace(/[^a-zA-Z0-9_]/g, '_');
    const virtualPath = `/src/__tpkg_${safeName}.ts`;
    const relTarget = `./__tpkg_${safeName}`;
    const hasHirOrGenerics = Boolean(loaded.hirProgram || loaded.genericTemplates.length > 0);
    const hasDtsOnly = !hasHirOrGenerics && Boolean(loaded.dtsDeclarations);
    loadedPkgRecords.push({ depName: dep.name, safeName, virtualPath, relTarget, loaded, hasHirOrGenerics, hasDtsOnly });
    if (hasHirOrGenerics) {
      const materializedFull = materializeDetachedPackageModule(loaded, { includeGenericTemplates: true, forV3: false });
      depHirVirtualFiles.push({ path: virtualPath, content: materializedFull });
      depRewriteSpecs.push({ pkgName: dep.name, relTarget });
    } else if (hasDtsOnly) {
      depHirVirtualFiles.push({ path: `/src/__tpkg_${safeName}.d.ts`, content: loaded.dtsDeclarations });
      depRewriteSpecs.push({ pkgName: dep.name, relTarget });
    }
  }
  return { loadedDeps, loadedPkgRecords, depHirVirtualFiles, depRewriteSpecs };
}

/**
 * Prepare concrete consumer files & materialized detached `.tpkg` dependency modules,
 * instantiating any concrete generic specializations discovered in consumer sources.
 */
export function prepareConcreteCompilationUnit({
  manifest,
  sources,
  primarySource,
  loadedPkgRecords,
  genericTemplates,
  rootVirtualPath,
}) {
  const genericToPkg = new Map();
  for (const rec of loadedPkgRecords) {
    for (const tmpl of rec.loaded.genericTemplates ?? []) {
      genericToPkg.set(tmpl.name, rec);
    }
  }
  const localGenericNames = new Set(genericTemplates.map((t) => t.name));
  const allGenericNames = new Set([...genericToPkg.keys(), ...localGenericNames]);

  const specsByDep = new Map(loadedPkgRecords.map((r) => [r.depName, new Map()]));
  const mangledByDepTemplate = new Map(loadedPkgRecords.map((r) => [r.depName, new Map()]));
  const localSpecs = new Map();
  const visitingSpecs = new Set();

  const stripNominalPrefixForSpec = (s) => {
    let out = String(s ?? '').trim();
    if (/^(?:type|ctor|fn|method|builtin):/.test(out)) {
      const firstColon = out.indexOf(':');
      const rest = out.slice(firstColon + 1);
      const nextColon = rest.indexOf(':', rest.length >= 2 && rest[1] === ':' ? 2 : 0);
      out = nextColon >= 0 ? rest.slice(nextColon + 1) : rest;
      const hashIdx = out.indexOf('#');
      if (hashIdx >= 0) out = out.slice(0, hashIdx);
    }
    return out;
  };

  const checkNestedTypeStr = (rawStr) => {
    if (typeof rawStr !== 'string' || !rawStr.includes('<')) return;
    const clean = stripNominalPrefixForSpec(rawStr);
    const app = parseGenericTypeApp(clean);
    if (!app || app.typeArgs.length === 0) return;
    const concreteArgs = app.typeArgs.map((arg) => {
      checkNestedTypeStr(arg);
      const argApp = parseGenericTypeApp(stripNominalPrefixForSpec(arg));
      if (argApp && argApp.typeArgs.length > 0 && allGenericNames.has(argApp.base)) {
        return mangleGenericName(argApp.base, argApp.typeArgs);
      }
      return arg;
    });
    if (allGenericNames.has(app.base)) {
      registerSpecialization(app.base, concreteArgs);
    }
  };

  const walkHirStringsForNestedGenerics = (node) => {
    if (!node) return;
    if (typeof node === 'string') {
      checkNestedTypeStr(node);
      return;
    }
    if (Array.isArray(node)) {
      for (const item of node) walkHirStringsForNestedGenerics(item);
      return;
    }
    if (typeof node === 'object') {
      for (const v of Object.values(node)) walkHirStringsForNestedGenerics(v);
    }
  };

  const inspectSpecForNested = (spec) => {
    if (spec.kind === 'function') {
      for (const p of spec.hirFunction.params ?? []) checkNestedTypeStr(p.type);
      checkNestedTypeStr(spec.hirFunction.returnType);
      walkHirStringsForNestedGenerics(spec.hirFunction.body);
    } else if (spec.kind === 'class') {
      for (const f of spec.hirType.fields ?? []) checkNestedTypeStr(f.type);
      if (spec.hirConstructor) {
        for (const p of spec.hirConstructor.params ?? []) checkNestedTypeStr(p.type);
        walkHirStringsForNestedGenerics(spec.hirConstructor.body);
      }
      for (const mf of spec.hirMethods ?? []) {
        for (const p of mf.params ?? []) checkNestedTypeStr(p.type);
        checkNestedTypeStr(mf.returnType);
        walkHirStringsForNestedGenerics(mf.body);
      }
    }
  };

  const registerSpecialization = (tmplName, typeArgs) => {
    const key = mangleGenericName(tmplName, typeArgs);
    const visitKey = `${tmplName}::${key}`;
    if (visitingSpecs.has(visitKey)) return;
    if (genericToPkg.has(tmplName)) {
      const rec = genericToPkg.get(tmplName);
      const depSpecs = specsByDep.get(rec.depName);
      if (depSpecs.has(key)) return;
      visitingSpecs.add(visitKey);
      const spec = instantiateGenericTemplate(rec.loaded, tmplName, typeArgs);
      inspectSpecForNested(spec);
      depSpecs.set(key, spec);
      const mMap = mangledByDepTemplate.get(rec.depName);
      if (!mMap.has(tmplName)) mMap.set(tmplName, []);
      mMap.get(tmplName).push(spec.mangledName);
      visitingSpecs.delete(visitKey);
    } else if (localGenericNames.has(tmplName)) {
      if (localSpecs.has(key)) return;
      visitingSpecs.add(visitKey);
      const spec = instantiateGenericTemplate({ name: manifest.name, genericTemplates }, tmplName, typeArgs);
      inspectSpecForNested(spec);
      localSpecs.set(key, spec);
      visitingSpecs.delete(visitKey);
    }
  };

  const rewrittenConsumerTexts = [];
  for (const s of sources) {
    let txt = stripGenericDeclsFromSource(s.text, s.rel);
    if (allGenericNames.size > 0) {
      const rw = rewriteGenericInstantiationsInSource(txt, allGenericNames);
      txt = rw.text;
      for (const d of rw.discovered) {
        registerSpecialization(d.name, d.typeArgs);
      }
    }
    rewrittenConsumerTexts.push({ ...s, text: txt });
  }

  if (localSpecs.size > 0) {
    const localMangleSet = new Set(localGenericNames);
    const localUsedConvs = new Set();
    const localConcreteClassCtorMap = new Map();
    for (const spec of localSpecs.values()) {
      if (spec.kind !== 'class') continue;
      const pTypes = (spec.hirConstructor?.params ?? []).filter((p) => p.name !== 'this').map((p) => hirTypeToTs(p.type, localMangleSet));
      localConcreteClassCtorMap.set(spec.mangledName, pTypes);
    }
    const localSpecLines = [];
    for (const spec of localSpecs.values()) {
      localSpecLines.push(...emitConcreteSpecializationLines(spec, {
        fnNameById: new Map(),
        fnById: new Map(),
        typeNameById: new Map(),
        mangleGenericMap: localMangleSet,
        forV3: true,
        loopSeq: { n: 0 },
        usedConvHelpers: localUsedConvs,
        concreteClassCtorMap: localConcreteClassCtorMap,
      }));
    }
    const localConvLines = [...localUsedConvs].sort().map((k) => {
      const [ck, st, dt] = k.split('|');
      return buildInlineConvHelperCode(ck, st, dt);
    });
    const pEntry = rewrittenConsumerTexts.find((s) => s.rel === primarySource.rel);
    if (pEntry) pEntry.text = `${pEntry.text.trimEnd()}\n${[...localConvLines, ...localSpecLines].join('\n')}\n`;
  }

  const depPlans = loadedPkgRecords
    .filter((r) => r.hasHirOrGenerics || r.hasDtsOnly)
    .map((r) => ({
      pkgName: r.depName,
      relTarget: r.relTarget,
      dtsOnly: r.hasDtsOnly,
      genericNameSet: new Set((r.loaded.genericTemplates ?? []).map((t) => t.name)),
      mangledByTemplate: mangledByDepTemplate.get(r.depName),
    }));

  const concreteConsumerFiles = rewrittenConsumerTexts.map((s) => {
    const perSourceDepPlans = depPlans.map((p) => ({
      ...p,
      relTarget: resolveDepRelTarget(s.rel, p.relTarget),
    }));
    return {
      path: `/src/${s.rel}`,
      content: rewriteDepImportsForConcrete(s.text, perSourceDepPlans),
    };
  });

  const dtsOnlyRecords = loadedPkgRecords.filter((r) => r.hasDtsOnly);
  const dtsRelTargets = dtsOnlyRecords.map((r) => r.relTarget);
  const dtsIfaceMapForV3 = new Map();
  const dtsV3CompanionFiles = [];
  for (const r of dtsOnlyRecords) {
    const comp = synthesizeV3DtsCompanionModule(r.loaded.dtsDeclarations, r.depName);
    for (const [k, v] of comp.ifaceMap.entries()) dtsIfaceMapForV3.set(k, v);
    dtsV3CompanionFiles.push({ path: r.virtualPath, content: comp.content });
  }

  const concreteDepFiles = loadedPkgRecords
    .filter((r) => r.hasHirOrGenerics)
    .map((r) => {
      const depMangleSet = new Set((r.loaded.genericTemplates ?? []).map((t) => t.name));
      const specs = [...specsByDep.get(r.depName).values()];
      const content = materializeDetachedPackageModule(r.loaded, {
        includeGenericTemplates: false,
        concreteSpecializations: specs,
        mangleGenericMap: depMangleSet,
        forV3: false,
      });
      return { path: r.virtualPath, content };
    });
  concreteDepFiles.push(...dtsV3CompanionFiles);

  const preparedConsumerFiles = dtsOnlyRecords.length > 0
    ? concreteConsumerFiles.map((f) => ({
        path: f.path,
        content: lowerDtsOnlyImplementsForV3(f.content, f.path, dtsIfaceMapForV3, dtsRelTargets),
      }))
    : concreteConsumerFiles;

  const primaryConcrete = preparedConsumerFiles.find((f) => f.path === rootVirtualPath);
  const detectedExports = extractConcreteExportedFunctions(primarySource.text, primarySource.rel);
  const entryNames = manifest.entryFunction
    ? [manifest.entryFunction]
    : detectedExports.length > 0
      ? detectedExports
      : ['main'];

  if (detectedExports.length === 0 && !manifest.entryFunction && genericTemplates.length > 0 && primaryConcrete) {
    primaryConcrete.content = `${primaryConcrete.content.trimEnd()}\nexport function __tpkg_generic_lib_marker(): i32 { return 0; }\n`;
    entryNames.splice(0, entryNames.length, '__tpkg_generic_lib_marker');
  }

  return {
    files: [...preparedConsumerFiles, ...concreteDepFiles],
    entryNames,
  };
}
