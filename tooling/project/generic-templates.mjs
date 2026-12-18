// SPDX-License-Identifier: MIT
// Generic HIR Template Extraction & Detached Monomorphization (`tsfg.hir.v1`).
import { spawnSync } from 'node:child_process';
import { canonical, sha256, WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { resolveFrontendExe } from '../../compiler/tsfg-paths.mjs';
import {
  FLOAT_SCALAR_TYPES,
  FORBIDDEN_GENERIC_TYPE_ARGS,
  INT_SCALAR_TYPES,
  PRIMITIVE_SCALAR_TYPES,
  mangleGenericName,
  parseGenericTypeApp,
  readIdentAt,
  scanTopLevelDecls,
  skipStringOrComment,
  splitTopLevelBy,
  splitTopLevelCommas,
} from './manifest.mjs';
import { hirTypeToTs } from './hir-materializer.mjs';

/**
 * Compile TypeScript source files directly through `tsfg-frontend.exe --tsfg-hir-v1`
 * to produce a verified canonical `tsfg.hir.v1` program.
 */
export function compileSourcesToTsfgHirV1(files, opts = {}) {
  const frontendExe = resolveFrontendExe(opts.frontendExe);
  const rootFile = opts.rootFile ?? files[0].path;
  const req = {
    rootFile,
    files: files.map((f) => ({ path: f.path, content: f.content })),
    target: WINDOWS_X64_TARGET.target,
  };
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify(req) + '\n',
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
    encoding: 'utf8',
  });
  if (res.error) {
    throw new Error(`r12-hir-frontend-spawn: ${res.error.message}`);
  }
  const stdout = (res.stdout ?? '').trim();
  if (!stdout) {
    throw new Error(`r12-hir-frontend-empty: exit=${res.status} stderr=${(res.stderr ?? '').trim()}`);
  }
  return JSON.parse(stdout);
}

function deepReplaceStrings(value, replacer) {
  if (typeof value === 'string') return replacer(value);
  if (Array.isArray(value)) return value.map((item) => deepReplaceStrings(item, replacer));
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = deepReplaceStrings(v, replacer);
    }
    return out;
  }
  return value;
}

function substituteTypeIdentifiers(typeStr, substMap) {
  if (!typeStr) return typeStr;
  let out = '';
  let i = 0;
  const n = typeStr.length;
  while (i < n) {
    const sk = skipStringOrComment(typeStr, i);
    if (sk !== i) {
      out += typeStr.slice(i, sk);
      i = sk;
      continue;
    }
    const id = readIdentAt(typeStr, i);
    if (id) {
      out += substMap.has(id.value) ? substMap.get(id.value) : id.value;
      i = id.end;
      continue;
    }
    out += typeStr[i];
    i += 1;
  }
  return out;
}

function typeStrMentionsAny(typeStr, nameSet) {
  if (!typeStr || nameSet.size === 0) return false;
  let i = 0;
  while (i < typeStr.length) {
    const id = readIdentAt(typeStr, i);
    if (id) {
      if (nameSet.has(id.value)) return true;
      i = id.end;
    } else {
      i += 1;
    }
  }
  return false;
}

function primitiveDefaultExpr(ty) {
  if (INT_SCALAR_TYPES.has(ty)) return `(0 as ${ty})`;
  if (ty === 'f16' || ty === 'f32' || ty === 'f64') return `(0.0 as ${ty})`;
  if (ty === 'number') return '0.0';
  if (ty === 'bool' || ty === 'boolean') return 'false';
  if (ty === 'string') return '""';
  if (ty === 'void' || ty === 'undefined') return 'undefined';
  if (ty === 'null') return 'null';
  return null;
}

function defaultExprForType(rawType, tpToSentinel, classDeclMap, ifaceDeclMap, seen = new Set()) {
  const substituted = substituteTypeIdentifiers(String(rawType ?? 'i32').trim(), tpToSentinel).trim();
  const prim = primitiveDefaultExpr(substituted);
  if (prim !== null) return prim;

  const unionArms = splitTopLevelBy(substituted, '|');
  if (unionArms.length > 1) {
    const nonNull = unionArms.find((a) => a !== 'undefined' && a !== 'null') ?? unionArms[0];
    return defaultExprForType(nonNull, new Map(), classDeclMap, ifaceDeclMap, seen);
  }

  if (substituted.startsWith('[') && substituted.endsWith(']')) {
    const elems = splitTopLevelCommas(substituted.slice(1, -1));
    return `[${elems.map((e) => defaultExprForType(e, new Map(), classDeclMap, ifaceDeclMap, seen)).join(', ')}]`;
  }

  if (substituted.endsWith('[]')) {
    return `([] as ${substituted})`;
  }

  const app = parseGenericTypeApp(substituted);
  if (app) {
    if (app.base === 'Array' || app.base === 'ReadonlyArray') {
      return `([] as ${substituted})`;
    }
    if (app.base === 'Map') {
      return `new Map<${app.typeArgs.join(', ')}>()`;
    }
    if (app.base === 'Set') {
      return `new Set<${app.typeArgs.join(', ')}>()`;
    }
    if (app.base.startsWith('__TsfgTP_')) {
      return `new ${app.base}()`;
    }
    if (classDeclMap.has(app.base) && !seen.has(substituted)) {
      const nextSeen = new Set(seen);
      nextSeen.add(substituted);
      const cls = classDeclMap.get(app.base);
      const localSubst = new Map();
      for (let i = 0; i < (cls.typeParams?.length ?? 0) && i < app.typeArgs.length; i++) {
        localSubst.set(cls.typeParams[i].name, app.typeArgs[i]);
      }
      const ctorArgs = (cls.ctorParams ?? []).map((p) => {
        const concreteParamType = substituteTypeIdentifiers(p.type, localSubst);
        return defaultExprForType(concreteParamType, new Map(), classDeclMap, ifaceDeclMap, nextSeen);
      });
      const tArgsStr = app.typeArgs.length > 0 ? `<${app.typeArgs.join(', ')}>` : '';
      return `new ${app.base}${tArgsStr}(${ctorArgs.join(', ')})`;
    }
    if (ifaceDeclMap.has(app.base) && !seen.has(substituted)) {
      const nextSeen = new Set(seen);
      nextSeen.add(substituted);
      const iface = ifaceDeclMap.get(app.base);
      const localSubst = new Map();
      for (let i = 0; i < (iface.typeParams?.length ?? 0) && i < app.typeArgs.length; i++) {
        localSubst.set(iface.typeParams[i].name, app.typeArgs[i]);
      }
      const fieldAssigns = (iface.fields ?? []).map((f) => {
        const ft = substituteTypeIdentifiers(f.type, localSubst);
        return `${f.name}: ${defaultExprForType(ft, new Map(), classDeclMap, ifaceDeclMap, nextSeen)}`;
      });
      return `({ ${fieldAssigns.join(', ')} } as ${substituted})`;
    }
    const tArgsStr = app.typeArgs.length > 0 ? `<${app.typeArgs.join(', ')}>` : '';
    return `new ${app.base}${tArgsStr}()`;
  }

  return '(0 as i32)';
}

function parameterizeDeclType(declType, tpNameSet) {
  const map = new Map();
  for (const name of tpNameSet) map.set(name, `$TP:${name}`);
  return substituteTypeIdentifiers(declType, map);
}

/**
 * Extract verified `tsfg.hir.v1` Generic HIR Templates for every exported generic function & class
 * in `sources` via `tsfg-frontend.exe --tsfg-hir-v1`.
 */
export function extractGenericHirTemplates(sources, opts = {}) {
  const allDecls = [];
  const classDeclMap = new Map();
  const ifaceDeclMap = new Map();
  const exportsByMod = new Map();

  for (const s of sources) {
    const fileDecls = scanTopLevelDecls(s.text, s.rel);
    const modExports = new Set();
    for (const d of fileDecls) {
      allDecls.push(d);
      if (d.kind === 'class') classDeclMap.set(d.name, d);
      if (d.kind === 'interface') ifaceDeclMap.set(d.name, d);
      if (d.exported) modExports.add(d.name);
    }
    exportsByMod.set(s.rel, [...modExports].sort());
  }

  const decls = allDecls.filter((d) => (d.kind === 'function' || d.kind === 'class') && d.exported && d.typeParams.length > 0);
  if (decls.length === 0) return [];

  const templates = [];
  const baseFiles = sources.map((s) => ({
    path: `/src/${s.rel.replace(/\\/g, '/')}`,
    content: s.text,
  }));

  for (const decl of decls) {
    const tpToSentinel = new Map();
    const sentinelTypeIdToParam = new Map();
    const scalarConstrainedParams = new Set();
    const allTpNames = new Set(decl.typeParams.map((tp) => tp.name));
    const sentinelClassDecls = [];

    for (let i = 0; i < decl.typeParams.length; i++) {
      const tp = decl.typeParams[i];
      if (tp.constraint && PRIMITIVE_SCALAR_TYPES.has(tp.constraint)) {
        tpToSentinel.set(tp.name, tp.constraint);
        scalarConstrainedParams.add(tp.name);
      } else {
        const sName = `__TsfgTP_${i}`;
        if (tp.constraint) {
          const cApp = parseGenericTypeApp(tp.constraint);
          if (cApp && classDeclMap.has(cApp.base)) {
            const baseCls = classDeclMap.get(cApp.base);
            const localSubst = new Map();
            for (let j = 0; j < (baseCls.typeParams?.length ?? 0) && j < cApp.typeArgs.length; j++) {
              localSubst.set(baseCls.typeParams[j].name, cApp.typeArgs[j]);
            }
            const superArgs = (baseCls.ctorParams ?? []).map((p) =>
              defaultExprForType(substituteTypeIdentifiers(p.type, localSubst), tpToSentinel, classDeclMap, ifaceDeclMap),
            );
            sentinelClassDecls.push(`class ${sName} extends ${tp.constraint} { _tp_tag: i32 = ${i}; constructor() { super(${superArgs.join(', ')}); } }`);
          } else if (cApp && ifaceDeclMap.has(cApp.base)) {
            const baseIface = ifaceDeclMap.get(cApp.base);
            const localSubst = new Map();
            for (let j = 0; j < (baseIface.typeParams?.length ?? 0) && j < cApp.typeArgs.length; j++) {
              localSubst.set(baseIface.typeParams[j].name, cApp.typeArgs[j]);
            }
            const fLines = (baseIface.fields ?? []).map((f) => {
              const ft = substituteTypeIdentifiers(f.type, localSubst);
              return `  ${f.name}: ${ft} = ${defaultExprForType(ft, tpToSentinel, classDeclMap, ifaceDeclMap)};`;
            });
            sentinelClassDecls.push(`class ${sName} implements ${tp.constraint} {\n  _tp_tag: i32 = ${i};\n${fLines.join('\n')}\n}`);
          } else {
            sentinelClassDecls.push(`class ${sName} { _tp_tag: i32 = ${i}; }`);
          }
        } else {
          sentinelClassDecls.push(`class ${sName} { _tp_tag: i32 = ${i}; }`);
        }
        tpToSentinel.set(tp.name, sName);
        sentinelTypeIdToParam.set(`type:/src/__tpkg_probe.ts:${sName}`, `$TP:${tp.name}`);
        sentinelTypeIdToParam.set(sName, `$TP:${tp.name}`);
      }
    }

    const probeImportLines = [];
    const importedNames = new Set();
    for (const s of sources) {
      const modExp = (exportsByMod.get(s.rel) ?? []).filter((nm) => !importedNames.has(nm));
      if (modExp.length === 0) continue;
      for (const nm of modExp) importedNames.add(nm);
      const relSpec = `./${s.rel.replace(/\\/g, '/').replace(/\.ts$/, '')}`;
      probeImportLines.push(`import { ${modExp.join(', ')} } from ${JSON.stringify(relSpec)};`);
    }

    const typeArgList = decl.typeParams.map((tp) => tpToSentinel.get(tp.name)).join(', ');
    const probeLines = [
      ...probeImportLines,
      ...sentinelClassDecls,
      `export function __probe_entry(): void {`,
    ];

    if (decl.kind === 'function') {
      const argExprs = decl.params.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
      if (decl.returnType === 'void') {
        probeLines.push(`  ${decl.name}<${typeArgList}>(${argExprs.join(', ')});`);
      } else {
        probeLines.push(`  const __r = ${decl.name}<${typeArgList}>(${argExprs.join(', ')});`);
        probeLines.push(`  if (__r === __r) {}`);
      }
    } else {
      const ctorArgs = decl.ctorParams.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
      probeLines.push(`  const __inst = new ${decl.name}<${typeArgList}>(${ctorArgs.join(', ')});`);
      for (const meth of decl.methods) {
        const mArgs = meth.params.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
        probeLines.push(`  __inst.${meth.name}(${mArgs.join(', ')});`);
      }
    }
    probeLines.push('}');

    const probeContent = probeLines.join('\n') + '\n';
    const hirResp = compileSourcesToTsfgHirV1(
      [...baseFiles, { path: '/src/__tpkg_probe.ts', content: probeContent }],
      { rootFile: '/src/__tpkg_probe.ts', frontendExe: opts.frontendExe },
    );
    if (hirResp.status !== 'ok' || !hirResp.program) {
      const msg = (hirResp.diagnostics ?? []).map((d) => `${d.code}:${d.message}`).join('; ');
      throw new TypeError(`r12-tpkg-generic-hir-failed: failed to compile generic template '${decl.name}': ${msg}`);
    }

    const prog = hirResp.program;
    const modPath = `/src/${decl.moduleRel.replace(/\\/g, '/')}`;

    const nestedSpecTypeMap = new Map();
    const registerNestedTypeMapping = (declTyStr, loweredTyStr) => {
      if (!declTyStr || !loweredTyStr) return;
      const dStr = String(declTyStr).trim();
      const lStr = String(loweredTyStr).trim();
      if (!typeStrMentionsAny(dStr, allTpNames)) return;
      const dApp = parseGenericTypeApp(dStr);
      const lApp = parseGenericTypeApp(lStr);
      if (dApp && lApp && dApp.base === lApp.base && dApp.typeArgs.length === lApp.typeArgs.length && dApp.typeArgs.length > 0) {
        for (let k = 0; k < dApp.typeArgs.length; k++) {
          registerNestedTypeMapping(dApp.typeArgs[k], lApp.typeArgs[k]);
        }
        return;
      }
      if (dApp && dApp.typeArgs.length > 0 && lStr.startsWith('type:')) {
        const parameterized = parameterizeDeclType(dStr, allTpNames);
        nestedSpecTypeMap.set(lStr, parameterized);
        const firstColon = lStr.indexOf(':');
        const rest = lStr.slice(firstColon + 1);
        const nextColon = rest.indexOf(':', rest.length >= 2 && rest[1] === ':' ? 2 : 0);
        if (nextColon >= 0) {
          nestedSpecTypeMap.set(rest.slice(nextColon + 1), parameterized);
        }
      }
    };

    const registerBodyMonomorphizedNestedTypes = (selfTypeIdToSkip = null) => {
      for (const t of prog.types ?? []) {
        if (!t || t.id === selfTypeIdToSkip || nestedSpecTypeMap.has(t.id)) continue;
        if (!t.name || !t.name.includes('__TsfgTP_')) continue;
        const sepIdx = t.name.indexOf('__');
        if (sepIdx <= 0) continue;
        const baseName = t.name.slice(0, sepIdx);
        const gDecl = classDeclMap.get(baseName);
        if (!gDecl || (gDecl.typeParams?.length ?? 0) === 0) continue;

        const resolved = new Map();
        const gFieldMap = new Map((gDecl.fields ?? []).map((f) => [f.name, f.type]));
        for (const tf of t.fields ?? []) {
          const gfType = gFieldMap.get(tf.name);
          if (gfType && gDecl.typeParams.some((tp) => tp.name === gfType)) {
            const mapped = nestedSpecTypeMap.get(tf.type) ?? sentinelTypeIdToParam.get(tf.type) ?? tf.type;
            resolved.set(gfType, mapped);
          }
        }
        const tCtor = (prog.functions ?? []).find((f) => f.id === t.constructorId);
        if (tCtor) {
          const nonThis = (tCtor.params ?? []).filter((p) => p.name !== 'this');
          for (let k = 0; k < (gDecl.ctorParams?.length ?? 0) && k < nonThis.length; k++) {
            const pt = gDecl.ctorParams[k].type;
            if (gDecl.typeParams.some((tp) => tp.name === pt) && !resolved.has(pt)) {
              const mapped = nestedSpecTypeMap.get(nonThis[k].type) ?? sentinelTypeIdToParam.get(nonThis[k].type) ?? nonThis[k].type;
              resolved.set(pt, mapped);
            }
          }
        }
        let typeArgExprs = null;
        if (resolved.size === gDecl.typeParams.length) {
          typeArgExprs = gDecl.typeParams.map((tp) => resolved.get(tp.name));
        } else if (gDecl.typeParams.length === 1) {
          for (const tp of decl.typeParams) {
            const sName = tpToSentinel.get(tp.name);
            if (sName && sName.startsWith('__TsfgTP_') && t.name.includes(sName)) {
              typeArgExprs = [`$TP:${tp.name}`];
              break;
            }
          }
        }
        if (typeArgExprs) {
          const parameterized = `${baseName}<${typeArgExprs.join(', ')}>`;
          nestedSpecTypeMap.set(t.id, parameterized);
          nestedSpecTypeMap.set(t.name, parameterized);
        }
      }
    };

    if (decl.kind === 'function') {
      const specFn = prog.functions.find(
        (f) => f.modulePath === modPath && (f.name === decl.name || f.name.startsWith(`${decl.name}__`)),
      );
      if (!specFn) {
        throw new TypeError(`r12-tpkg-generic-hir-missing: could not locate monomorphized HIR for '${decl.name}'`);
      }

      for (let pi = 0; pi < decl.params.length && pi < (specFn.params?.length ?? 0); pi++) {
        registerNestedTypeMapping(decl.params[pi].type, specFn.params[pi].type);
      }
      registerNestedTypeMapping(decl.returnType, specFn.returnType);
      registerBodyMonomorphizedNestedTypes(null);

      const sortedNestedEntries = [...nestedSpecTypeMap.entries()].sort((a, b) => b[0].length - a[0].length);
      const sortedSentinelEntries = [...sentinelTypeIdToParam.entries()].sort((a, b) => b[0].length - a[0].length);

      const abstractFn = deepReplaceStrings(specFn, (s) => {
        if (nestedSpecTypeMap.has(s)) return nestedSpecTypeMap.get(s);
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        if (specFn.name !== decl.name && res.includes(specFn.name)) {
          res = res.replaceAll(specFn.name, decl.name);
        }
        for (const [k, v] of sortedNestedEntries) {
          if (res.includes(k)) res = res.replaceAll(k, v);
        }
        for (const [k, v] of sortedSentinelEntries) {
          if (res.includes(k)) res = res.replaceAll(k, v);
        }
        return res;
      });

      if (scalarConstrainedParams.size > 0) {
        for (let pi = 0; pi < decl.params.length && pi < (abstractFn.params?.length ?? 0); pi++) {
          if (typeStrMentionsAny(decl.params[pi].type, scalarConstrainedParams)) {
            abstractFn.params[pi].type = parameterizeDeclType(decl.params[pi].type, allTpNames);
          }
        }
        if (typeStrMentionsAny(decl.returnType, scalarConstrainedParams)) {
          abstractFn.returnType = parameterizeDeclType(decl.returnType, allTpNames);
        }
      }

      abstractFn.name = decl.name;
      abstractFn.id = `generic_fn:${decl.name}`;
      abstractFn.exported = true;

      if (JSON.stringify(abstractFn).includes('__TsfgTP_')) {
        throw new TypeError(`r12-tpkg-generic-probe-leak: probe sentinel leaked into generic function template '${decl.name}'`);
      }

      const tpSig = decl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      const paramSig = decl.params.map((p) => `${p.name}: ${p.type}`).join(', ');
      const dtsSignature = `export declare function ${decl.name}<${tpSig}>(${paramSig}): ${decl.returnType};`;
      const bodyObj = {
        kind: 'function',
        name: decl.name,
        typeParams: decl.typeParams,
        params: decl.params,
        returnType: decl.returnType,
        hirTemplate: abstractFn,
        dtsSignature,
      };
      templates.push({
        ...bodyObj,
        templateDigest: sha256(Buffer.from(canonical(bodyObj), 'utf8')),
      });
    } else {
      const specType = prog.types.find(
        (t) => t.modulePath === modPath && (t.name === decl.name || t.name.startsWith(`${decl.name}__`)),
      );
      if (!specType) {
        throw new TypeError(`r12-tpkg-generic-hir-missing: could not locate monomorphized class HIR for '${decl.name}'`);
      }
      const selfTypeId = specType.id;
      const specCtor = prog.functions.find((f) => f.id === specType.constructorId) ?? null;
      const specMethods = (specType.methods ?? [])
        .map((ms) => prog.functions.find((f) => f.id === ms.functionId))
        .filter(Boolean);

      const fieldDeclByName = new Map((decl.fields ?? []).map((f) => [f.name, f.type]));
      for (const f of specType.fields ?? []) {
        registerNestedTypeMapping(fieldDeclByName.get(f.name), f.type);
      }
      if (specCtor) {
        const nonThis = (specCtor.params ?? []).filter((p) => p.name !== 'this');
        for (let pi = 0; pi < (decl.ctorParams?.length ?? 0) && pi < nonThis.length; pi++) {
          registerNestedTypeMapping(decl.ctorParams[pi].type, nonThis[pi].type);
        }
      }
      const methDeclByName = new Map((decl.methods ?? []).map((mt) => [mt.name, mt]));
      for (const mf of specMethods) {
        const shortName = mf.name.includes('#') ? mf.name.slice(mf.name.indexOf('#') + 1) : mf.name;
        const md = methDeclByName.get(shortName);
        if (!md) continue;
        const nonThis = (mf.params ?? []).filter((p) => p.name !== 'this');
        for (let pi = 0; pi < (md.params?.length ?? 0) && pi < nonThis.length; pi++) {
          registerNestedTypeMapping(md.params[pi].type, nonThis[pi].type);
        }
        registerNestedTypeMapping(md.returnType, mf.returnType);
      }
      registerBodyMonomorphizedNestedTypes(selfTypeId);

      const sortedNestedEntries = [...nestedSpecTypeMap.entries()].sort((a, b) => b[0].length - a[0].length);
      const sortedSentinelEntries = [...sentinelTypeIdToParam.entries()].sort((a, b) => b[0].length - a[0].length);

      const abstractStr = (s) => {
        if (s === selfTypeId || s === specType.name) return `$SELF:${decl.name}`;
        if (nestedSpecTypeMap.has(s)) return nestedSpecTypeMap.get(s);
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        if (res.includes(selfTypeId)) res = res.replaceAll(selfTypeId, `$SELF:${decl.name}`);
        if (specType.name !== decl.name && res.includes(specType.name)) {
          res = res.replaceAll(specType.name, `$SELF:${decl.name}`);
        }
        for (const [k, v] of sortedNestedEntries) {
          if (res.includes(k)) res = res.replaceAll(k, v);
        }
        for (const [k, v] of sortedSentinelEntries) {
          if (res.includes(k)) res = res.replaceAll(k, v);
        }
        return res;
      };

      const abstractType = deepReplaceStrings(specType, abstractStr);
      abstractType.name = decl.name;
      abstractType.id = `generic_type:${decl.name}`;
      const abstractCtor = specCtor ? deepReplaceStrings(specCtor, abstractStr) : null;
      if (abstractCtor) abstractCtor.name = `${decl.name}.constructor`;
      const abstractMethods = specMethods.map((mf) => {
        const am = deepReplaceStrings(mf, abstractStr);
        const hashIdx = am.name.indexOf('#');
        if (hashIdx >= 0) am.name = `${decl.name}${am.name.slice(hashIdx)}`;
        return am;
      });

      if (scalarConstrainedParams.size > 0) {
        for (const f of abstractType.fields ?? []) {
          const dt = fieldDeclByName.get(f.name);
          if (dt && typeStrMentionsAny(dt, scalarConstrainedParams)) {
            f.type = parameterizeDeclType(dt, allTpNames);
          }
        }
        if (abstractCtor) {
          const nonThis = (abstractCtor.params ?? []).filter((p) => p.name !== 'this');
          for (let pi = 0; pi < decl.ctorParams.length && pi < nonThis.length; pi++) {
            if (typeStrMentionsAny(decl.ctorParams[pi].type, scalarConstrainedParams)) {
              nonThis[pi].type = parameterizeDeclType(decl.ctorParams[pi].type, allTpNames);
            }
          }
        }
        for (const am of abstractMethods) {
          const shortName = am.name.includes('#') ? am.name.slice(am.name.indexOf('#') + 1) : am.name;
          const md = methDeclByName.get(shortName);
          if (!md) continue;
          const nonThis = (am.params ?? []).filter((p) => p.name !== 'this');
          for (let pi = 0; pi < md.params.length && pi < nonThis.length; pi++) {
            if (typeStrMentionsAny(md.params[pi].type, scalarConstrainedParams)) {
              nonThis[pi].type = parameterizeDeclType(md.params[pi].type, allTpNames);
            }
          }
          if (typeStrMentionsAny(md.returnType, scalarConstrainedParams)) {
            am.returnType = parameterizeDeclType(md.returnType, allTpNames);
          }
        }
      }

      const classHirTemplate = {
        typeDecl: abstractType,
        constructorFn: abstractCtor,
        methodFns: abstractMethods,
      };
      if (JSON.stringify(classHirTemplate).includes('__TsfgTP_')) {
        throw new TypeError(`r12-tpkg-generic-probe-leak: probe sentinel leaked into generic class template '${decl.name}'`);
      }

      const tpSig = decl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      const fieldLines = (abstractType.fields ?? []).map((f) => `  ${f.name}: ${hirTypeToTs(f.type)};`);
      const ctorSig = `  constructor(${decl.ctorParams.map((p) => `${p.name}: ${p.type}`).join(', ')});`;
      const methLines = decl.methods.map(
        (mt) => `  ${mt.name}(${mt.params.map((p) => `${p.name}: ${p.type}`).join(', ')}): ${mt.returnType};`,
      );
      const heritageStr = decl.heritage ? ` ${decl.heritage}` : '';
      const dtsSignature = [`export declare class ${decl.name}<${tpSig}>${heritageStr} {`, ...fieldLines, ctorSig, ...methLines, '}'].join('\n');

      const bodyObj = {
        kind: 'class',
        name: decl.name,
        typeParams: decl.typeParams,
        heritage: decl.heritage ?? '',
        ctorParams: decl.ctorParams,
        methods: decl.methods,
        hirTemplate: classHirTemplate,
        dtsSignature,
      };
      templates.push({
        ...bodyObj,
        templateDigest: sha256(Buffer.from(canonical(bodyObj), 'utf8')),
      });
    }
  }

  templates.sort((a, b) => a.name.localeCompare(b.name));
  return templates;
}

/**
 * Monomorphize / instantiate a `tsfg.hir.v1` Generic HIR Template directly from a loaded `.tpkg`
 * with concrete `typeArgs` (completely detached from original `.ts` source files).
 */
export function instantiateGenericTemplate(loadedPkg, templateName, typeArgs) {
  const templates = loadedPkg?.genericTemplates ?? [];
  const tmpl = templates.find((t) => t.name === templateName);
  if (!tmpl) {
    throw new TypeError(`r12-tpkg-generic-missing: generic template '${templateName}' not found in package '${loadedPkg?.name ?? 'unknown'}'`);
  }
  if (!Array.isArray(typeArgs) || typeArgs.length !== tmpl.typeParams.length) {
    throw new TypeError(
      `r12-tpkg-generic-arity: '${templateName}' expects ${tmpl.typeParams.length} type arguments, got ${typeArgs?.length ?? 0}`,
    );
  }
  for (let i = 0; i < typeArgs.length; i++) {
    const ta = typeArgs[i];
    if (typeof ta !== 'string' || !ta.trim() || FORBIDDEN_GENERIC_TYPE_ARGS.has(ta.trim())) {
      throw new TypeError(`r01-forbid-any: invalid generic type argument '${ta}'`);
    }
    const constraint = tmpl.typeParams[i].constraint;
    if (constraint && PRIMITIVE_SCALAR_TYPES.has(constraint)) {
      const trimmed = ta.trim();
      const ok = trimmed === constraint || (constraint === 'number' && (INT_SCALAR_TYPES.has(trimmed) || FLOAT_SCALAR_TYPES.has(trimmed)));
      if (!ok) {
        throw new TypeError(
          `r12-tpkg-generic-constraint: type argument '${trimmed}' does not satisfy constraint '${tmpl.typeParams[i].name} extends ${constraint}'`,
        );
      }
    }
  }

  const substMap = new Map();
  for (let i = 0; i < tmpl.typeParams.length; i++) {
    substMap.set(`$TP:${tmpl.typeParams[i].name}`, typeArgs[i].trim());
  }
  const mangledName = mangleGenericName(tmpl.name, typeArgs);
  substMap.set(`$SELF:${tmpl.name}`, mangledName);

  const replaceToken = (s) => {
    if (substMap.has(s)) return substMap.get(s);
    let out = s;
    for (const [k, v] of substMap.entries()) {
      if (out.includes(k)) out = out.replaceAll(k, v);
    }
    return out;
  };

  if (tmpl.kind === 'function') {
    const concreteFn = deepReplaceStrings(tmpl.hirTemplate, replaceToken);
    concreteFn.name = mangledName;
    concreteFn.id = `fn:/__tpkg__/${loadedPkg.name}:${mangledName}`;
    const paramTypes = (concreteFn.params ?? []).map((p) => p.type);
    concreteFn.signatureKey = `${mangledName}(${paramTypes.join(',')})->${concreteFn.returnType}`;
    concreteFn.signatureHash = sha256(Buffer.from(concreteFn.signatureKey, 'utf8'));
    return {
      kind: 'function',
      name: tmpl.name,
      mangledName,
      typeArgs: [...typeArgs],
      templateDigest: tmpl.templateDigest,
      hirFunction: concreteFn,
    };
  }

  const concreteType = deepReplaceStrings(tmpl.hirTemplate.typeDecl, replaceToken);
  concreteType.name = mangledName;
  concreteType.id = `type:/__tpkg__/${loadedPkg.name}:${mangledName}`;
  const concreteCtor = tmpl.hirTemplate.constructorFn ? deepReplaceStrings(tmpl.hirTemplate.constructorFn, replaceToken) : null;
  if (concreteCtor) {
    concreteCtor.id = `ctor:/__tpkg__/${loadedPkg.name}:${mangledName}`;
    concreteCtor.name = `${mangledName}.constructor`;
    concreteCtor.ownerClass = concreteType.id;
    concreteType.constructorId = concreteCtor.id;
  }
  const concreteMethods = (tmpl.hirTemplate.methodFns ?? []).map((mf) => {
    const cm = deepReplaceStrings(mf, replaceToken);
    const shortName = cm.name.includes('#') ? cm.name.slice(cm.name.indexOf('#') + 1) : cm.name;
    cm.id = `method:/__tpkg__/${loadedPkg.name}:${mangledName}#${shortName}`;
    cm.name = `${mangledName}#${shortName}`;
    cm.ownerClass = concreteType.id;
    return cm;
  });
  return {
    kind: 'class',
    name: tmpl.name,
    mangledName,
    typeArgs: [...typeArgs],
    templateDigest: tmpl.templateDigest,
    hirType: concreteType,
    hirConstructor: concreteCtor,
    hirMethods: concreteMethods,
  };
}
