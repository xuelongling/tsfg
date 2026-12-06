// SPDX-License-Identifier: MIT
// R12 Production Project Build Engine (`tsfgc` project/package workflow):
//   - `tsfg.project.json` manifest loading & strict module resolution (rejects `.js`/`.mjs`/`any`/`eval`)
//   - REAL TypeScript `.ts` compilation through Go Frontend (`--tsfg-hir-v1` + `--program-facts-io-v3`)
//     -> HIR -> C++ MLIR Core IR -> `TSFGR05B` `.tbc` (and optional Windows x64 AOT `.exe`/`.dll` + `.pdb`)
//   - Automatic `@component`/`@system` extraction from `tsfg.hir.v1` / `.ts` source when not overridden
//   - Content-addressed incremental build cache (proven byte-identical to clean build!)
//   - Self-contained `.tpkg` archive containing compiled `.tbc`, `.tmeta`, `.tsfgabi`, `.d.ts`,
//     verified `tsfg.hir.v1` concrete HIR, AND verified `tsfg.hir.v1` generic HIR templates so downstream
//     projects can import, instantiate generics from, and link against a `.tpkg` completely detached
//     AFTER the original `.ts` source files are deleted!
//   - Integrated Zig `extern` ABI binding generation (`r04-bindgen.mjs`)
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { canonical, contractSetId, sha256, WINDOWS_X64_TARGET } from '../compiler/r04-identity.mjs';
import { emitAbiArtifact, validateAbiArtifact } from '../compiler/r04-abi.mjs';
import { generateTsDeclarations, generateZigBindings } from '../compiler/r04-bindgen.mjs';
import { validateTmetaArtifact } from '../compiler/r04-protocols.mjs';
import { compileTsSourceToR05Bytecode } from '../compiler/r05-ts-driver.mjs';
import { compileTsToWindowsAot } from '../compiler/tsfg-aot-driver.mjs';
import { resolveFrontendExe } from '../compiler/tsfg-paths.mjs';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  emitEcsTmeta,
  extractEcsFromTsSource,
} from '../compiler/r10-ecs-query-compiler.mjs';
import { encodeDialectToR05Bytecode } from './diff-platform/r08-generator.mjs';

const FORBIDDEN_SOURCE_PATTERNS = [
  { code: 'r02b-forbid-any', re: /:\s*any\b|\bas\s+any\b/, msg: '`any` type is forbidden in tsfg' },
  { code: 'r02b-forbid-eval', re: /\beval\s*\(|new\s+Function\s*\(/, msg: 'dynamic eval/Function is forbidden in tsfg' },
  { code: 'r02b-forbid-js-import', re: /from\s+['"][^'"]+\.(?:m?js|cjs)['"]/, msg: 'JS module imports are forbidden in tsfg' },
  { code: 'r02b-forbid-proxy', re: /\bnew\s+Proxy\s*\(/, msg: 'Proxy is forbidden in tsfg' },
];

const FORBIDDEN_GENERIC_TYPE_ARGS = new Set(['any', 'unknown', 'Function', 'Object', 'object']);

export function checkSourceTsfgCompliance(filePath, sourceText) {
  if (/\.(?:m?js|cjs)$/i.test(filePath)) {
    return [{ code: 'r02b-forbid-js-file', file: filePath, line: 0, message: 'JS files are forbidden in tsfg' }];
  }
  const diags = [];
  const lines = sourceText.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    for (const rule of FORBIDDEN_SOURCE_PATTERNS) {
      if (rule.re.test(lines[i])) {
        diags.push({ code: rule.code, file: filePath, line: i, message: rule.msg });
      }
    }
  }
  return diags;
}

function extractConcreteExportedFunctions(sourceText) {
  const stripped = sourceText.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
  const names = [];
  const re = /\bexport\s+function\s+([A-Za-z_]\w*)\s*\(/g;
  let m;
  while ((m = re.exec(stripped)) !== null) {
    names.push(m[1]);
  }
  return [...new Set(names)].sort();
}

function splitTopLevelCommas(str) {
  const parts = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < str.length; i++) {
    const ch = str[i];
    if (ch === '<' || ch === '(' || ch === '[' || ch === '{') depth += 1;
    else if (ch === '>' || ch === ')' || ch === ']' || ch === '}') depth = Math.max(0, depth - 1);
    else if (ch === ',' && depth === 0) {
      const part = str.slice(start, i).trim();
      if (part) parts.push(part);
      start = i + 1;
    }
  }
  const tail = str.slice(start).trim();
  if (tail) parts.push(tail);
  return parts;
}

function parseTypeParamList(raw) {
  return splitTopLevelCommas(raw).map((tp) => {
    const m = tp.match(/^([A-Za-z_]\w*)(?:\s+extends\s+(.+))?$/);
    if (!m) return { name: tp.trim(), constraint: null };
    return { name: m[1], constraint: m[2]?.trim() ?? null };
  });
}

function parseDeclParams(raw) {
  return splitTopLevelCommas(raw).map((p) => {
    const colon = p.indexOf(':');
    if (colon < 0) return { name: p.trim(), type: 'i32' };
    return { name: p.slice(0, colon).trim().replace(/\?$/, ''), type: p.slice(colon + 1).trim() };
  });
}

function findExportedGenericDecls(sources) {
  const decls = [];
  for (const s of sources) {
    const stripped = s.text.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
    const fnRe = /\bexport\s+function\s+([A-Za-z_]\w*)\s*<([^>]+)>\s*\(([^)]*)\)\s*(?::\s*([^{;]+))?\s*\{/g;
    let m;
    while ((m = fnRe.exec(stripped)) !== null) {
      decls.push({
        kind: 'function',
        name: m[1],
        moduleRel: s.rel,
        typeParams: parseTypeParamList(m[2]),
        params: parseDeclParams(m[3]),
        returnType: m[4]?.trim() ?? 'void',
      });
    }
    const clsRe = /\bexport\s+class\s+([A-Za-z_]\w*)\s*<([^>]+)>\s*\{/g;
    while ((m = clsRe.exec(stripped)) !== null) {
      // Scan balanced class body to discover constructor + public method signatures for probe calls
      const bodyStart = m.index + m[0].length;
      let depth = 1;
      let pos = bodyStart;
      while (pos < stripped.length && depth > 0) {
        if (stripped[pos] === '{') depth += 1;
        else if (stripped[pos] === '}') depth -= 1;
        pos += 1;
      }
      const bodyText = stripped.slice(bodyStart, Math.max(bodyStart, pos - 1));
      const ctorMatch = bodyText.match(/\bconstructor\s*\(([^)]*)\)/);
      const ctorParams = ctorMatch ? parseDeclParams(ctorMatch[1]) : [];
      const methods = [];
      const methRe = /(?:^|[;\n}])\s*(?:public\s+)?([A-Za-z_]\w*)\s*\(([^)]*)\)\s*(?::\s*([^{;]+))?\s*\{/g;
      let mm;
      while ((mm = methRe.exec(bodyText)) !== null) {
        const mname = mm[1];
        if (mname === 'constructor' || mname === 'if' || mname === 'while' || mname === 'for' || mname === 'switch') continue;
        methods.push({ name: mname, params: parseDeclParams(mm[2]), returnType: mm[3]?.trim() ?? 'void' });
      }
      decls.push({
        kind: 'class',
        name: m[1],
        moduleRel: s.rel,
        typeParams: parseTypeParamList(m[2]),
        ctorParams,
        methods,
      });
    }
  }
  return decls;
}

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

function defaultExprForType(ty, tpToSentinel) {
  if (tpToSentinel.has(ty)) return `new ${tpToSentinel.get(ty)}()`;
  if (ty === 'f32' || ty === 'f64' || ty === 'number') return '0.0';
  if (ty === 'bool' || ty === 'boolean') return 'false';
  if (ty === 'string') return '""';
  return '0';
}

/**
 * Extract verified `tsfg.hir.v1` Generic HIR Templates for every exported generic function & class
 * in `sources` by instantiating probe specializations through the official Go `tsfg-frontend.exe --tsfg-hir-v1`
 * and abstracting sentinel nominal types back into canonical `$TP:<ParamName>` template variables!
 */
export function extractGenericHirTemplates(sources, opts = {}) {
  const decls = findExportedGenericDecls(sources);
  if (decls.length === 0) return [];

  const templates = [];
  const baseFiles = sources.map((s) => ({
    path: `/src/${s.rel.replace(/\\/g, '/')}`,
    content: s.text,
  }));

  for (const decl of decls) {
    const modBase = `./${decl.moduleRel.replace(/\\/g, '/').replace(/\.ts$/, '')}`;
    const sentinelClassDecls = [];
    const tpToSentinel = new Map();
    const sentinelTypeIdToParam = new Map();

    for (let i = 0; i < decl.typeParams.length; i++) {
      const tp = decl.typeParams[i];
      if (tp.constraint && ['i32', 'f32', 'f64', 'u32', 'i64', 'u64', 'bool'].includes(tp.constraint)) {
        tpToSentinel.set(tp.name, tp.constraint);
        sentinelTypeIdToParam.set(tp.constraint, `$TP:${tp.name}`);
      } else {
        const sName = `__TsfgTP_${i}`;
        sentinelClassDecls.push(`class ${sName} { _tp_tag: i32 = ${i}; }`);
        tpToSentinel.set(tp.name, sName);
        sentinelTypeIdToParam.set(`type:/src/__tpkg_probe.ts:${sName}`, `$TP:${tp.name}`);
        sentinelTypeIdToParam.set(sName, `$TP:${tp.name}`);
      }
    }

    const typeArgList = decl.typeParams.map((tp) => tpToSentinel.get(tp.name)).join(', ');
    const probeLines = [
      `import { ${decl.name} } from ${JSON.stringify(modBase)};`,
      ...sentinelClassDecls,
      `export function __probe_entry(): void {`,
    ];

    if (decl.kind === 'function') {
      const argExprs = decl.params.map((p) => defaultExprForType(p.type, tpToSentinel));
      probeLines.push(`  const __r = ${decl.name}<${typeArgList}>(${argExprs.join(', ')});`);
      probeLines.push(`  if (__r === __r) {}`);
    } else {
      const ctorArgs = decl.ctorParams.map((p) => defaultExprForType(p.type, tpToSentinel));
      probeLines.push(`  const __inst = new ${decl.name}<${typeArgList}>(${ctorArgs.join(', ')});`);
      for (const meth of decl.methods) {
        const mArgs = meth.params.map((p) => defaultExprForType(p.type, tpToSentinel));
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

    if (decl.kind === 'function') {
      const specFn = prog.functions.find(
        (f) => f.modulePath === modPath && (f.name === decl.name || f.name.startsWith(`${decl.name}__`)),
      );
      if (!specFn) {
        throw new TypeError(`r12-tpkg-generic-hir-missing: could not locate monomorphized HIR for '${decl.name}'`);
      }
      const abstractFn = deepReplaceStrings(specFn, (s) => {
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        for (const [k, v] of sentinelTypeIdToParam.entries()) {
          if (k.startsWith('type:') && res.includes(k)) res = res.replaceAll(k, v);
        }
        return res;
      });
      abstractFn.name = decl.name;
      abstractFn.id = `generic_fn:${decl.name}`;
      abstractFn.exported = true;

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

      const abstractStr = (s) => {
        if (s === selfTypeId || s === specType.name) return `$SELF:${decl.name}`;
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        if (res.includes(selfTypeId)) res = res.replaceAll(selfTypeId, `$SELF:${decl.name}`);
        for (const [k, v] of sentinelTypeIdToParam.entries()) {
          if (k.startsWith('type:') && res.includes(k)) res = res.replaceAll(k, v);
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

      const tpSig = decl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      const fieldLines = (abstractType.fields ?? []).map((f) => `  ${f.name}: ${hirTypeToTs(f.type)};`);
      const ctorSig = `  constructor(${decl.ctorParams.map((p) => `${p.name}: ${p.type}`).join(', ')});`;
      const methLines = decl.methods.map(
        (mt) => `  ${mt.name}(${mt.params.map((p) => `${p.name}: ${p.type}`).join(', ')}): ${mt.returnType};`,
      );
      const dtsSignature = [`export declare class ${decl.name}<${tpSig}> {`, ...fieldLines, ctorSig, ...methLines, '}'].join('\n');

      const bodyObj = {
        kind: 'class',
        name: decl.name,
        typeParams: decl.typeParams,
        ctorParams: decl.ctorParams,
        methods: decl.methods,
        hirTemplate: {
          typeDecl: abstractType,
          constructorFn: abstractCtor,
          methodFns: abstractMethods,
        },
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
 * with concrete `typeArgs` (completely detached from original `.ts` source files!).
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
  for (const ta of typeArgs) {
    if (typeof ta !== 'string' || !ta.trim() || FORBIDDEN_GENERIC_TYPE_ARGS.has(ta.trim())) {
      throw new TypeError(`r01-forbid-any: invalid generic type argument '${ta}'`);
    }
  }

  const substMap = new Map();
  for (let i = 0; i < tmpl.typeParams.length; i++) {
    substMap.set(`$TP:${tmpl.typeParams[i].name}`, typeArgs[i].trim());
  }
  const mangledName = `${tmpl.name}__${typeArgs.map((a) => a.trim().replace(/[^A-Za-z0-9_]/g, '_')).join('__')}`;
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

// ============================================================================
// Canonical `tsfg.hir.v1` -> Detached Linkable Module Materializer
// ============================================================================
function hirTypeToTs(ty) {
  if (!ty) return 'void';
  if (ty.startsWith('$TP:')) return ty.slice(4);
  if (ty.startsWith('$SELF:')) return ty.slice(6);
  if (/^(?:type|ctor|fn|method):/.test(ty)) {
    const lastColon = ty.lastIndexOf(':');
    return lastColon >= 0 ? ty.slice(lastColon + 1) : ty;
  }
  return ty;
}

function emitHirExpr(expr, fnNameById) {
  if (!expr) return 'undefined';
  switch (expr.kind) {
    case 'int_lit':
      return String(expr.intVal ?? '0');
    case 'float_lit':
      return String(expr.floatVal ?? '0');
    case 'bool_lit':
      return expr.boolVal ? 'true' : 'false';
    case 'str_lit':
      return JSON.stringify(expr.strVal ?? '');
    case 'undef':
      return 'undefined';
    case 'null':
      return 'null';
    case 'this':
      return 'this';
    case 'local':
    case 'env_var':
    case 'global':
      return expr.name;
    case 'fn_ref':
      return fnNameById.get(expr.target) ?? expr.name;
    case 'unary':
      return `(${expr.op}${emitHirExpr(expr.left ?? expr.receiver, fnNameById)})`;
    case 'binary':
      return `(${emitHirExpr(expr.left, fnNameById)} ${expr.op} ${emitHirExpr(expr.right, fnNameById)})`;
    case 'assign':
      return `${emitHirExpr(expr.left, fnNameById)} ${expr.op || '='} ${emitHirExpr(expr.right, fnNameById)}`;
    case 'ternary':
      return `(${emitHirExpr(expr.cond, fnNameById)} ? ${emitHirExpr(expr.then, fnNameById)} : ${emitHirExpr(expr.else, fnNameById)})`;
    case 'prop_get':
      return `${emitHirExpr(expr.receiver, fnNameById)}.${expr.name}`;
    case 'prop_set':
      return `${emitHirExpr(expr.receiver, fnNameById)}.${expr.name} = ${emitHirExpr(expr.right ?? expr.left, fnNameById)}`;
    case 'elem_get':
      return `${emitHirExpr(expr.receiver, fnNameById)}[${emitHirExpr(expr.left, fnNameById)}]`;
    case 'elem_set':
      return `${emitHirExpr(expr.receiver, fnNameById)}[${emitHirExpr(expr.left, fnNameById)}] = ${emitHirExpr(expr.right, fnNameById)}`;
    case 'call': {
      const callee = fnNameById.get(expr.target) ?? expr.name;
      const args = (expr.args ?? []).map((a) => emitHirExpr(a, fnNameById)).join(', ');
      return `${callee}(${args})`;
    }
    case 'method_call': {
      const recv = emitHirExpr(expr.receiver, fnNameById);
      const args = (expr.args ?? []).map((a) => emitHirExpr(a, fnNameById)).join(', ');
      return `${recv}.${expr.name}(${args})`;
    }
    case 'new': {
      const cls = hirTypeToTs(expr.target || expr.type);
      const args = (expr.args ?? []).map((a) => emitHirExpr(a, fnNameById)).join(', ');
      return `new ${cls}(${args})`;
    }
    case 'array_lit':
      return `[${(expr.args ?? []).map((a) => emitHirExpr(a, fnNameById)).join(', ')}]`;
    case 'cast':
    case 'convert':
      return `(${emitHirExpr(expr.left ?? expr.args?.[0], fnNameById)} as ${hirTypeToTs(expr.type)})`;
    case 'non_null':
      return `(${emitHirExpr(expr.left, fnNameById)}!)`;
    case 'nullish':
      return `(${emitHirExpr(expr.left, fnNameById)} ?? ${emitHirExpr(expr.right, fnNameById)})`;
    default:
      if (expr.left && expr.right && expr.op) {
        return `(${emitHirExpr(expr.left, fnNameById)} ${expr.op} ${emitHirExpr(expr.right, fnNameById)})`;
      }
      return expr.name ?? '0';
  }
}

function emitHirStmts(stmts, fnNameById, indent = '  ') {
  const lines = [];
  for (const st of stmts ?? []) {
    switch (st.kind) {
      case 'var': {
        const kw = st.mutable ? 'let' : 'const';
        const ty = st.type ? `: ${hirTypeToTs(st.type)}` : '';
        const init = st.expr ? ` = ${emitHirExpr(st.expr, fnNameById)}` : '';
        lines.push(`${indent}${kw} ${st.name}${ty}${init};`);
        break;
      }
      case 'return':
        lines.push(st.expr ? `${indent}return ${emitHirExpr(st.expr, fnNameById)};` : `${indent}return;`);
        break;
      case 'expr':
        lines.push(`${indent}${emitHirExpr(st.expr, fnNameById)};`);
        break;
      case 'if': {
        lines.push(`${indent}if (${emitHirExpr(st.cond, fnNameById)}) {`);
        lines.push(...emitHirStmts(st.then, fnNameById, indent + '  '));
        if (st.else && st.else.length > 0) {
          lines.push(`${indent}} else {`);
          lines.push(...emitHirStmts(st.else, fnNameById, indent + '  '));
        }
        lines.push(`${indent}}`);
        break;
      }
      case 'while': {
        lines.push(`${indent}while (${emitHirExpr(st.cond, fnNameById)}) {`);
        lines.push(...emitHirStmts(st.body, fnNameById, indent + '  '));
        lines.push(`${indent}}`);
        break;
      }
      case 'block': {
        lines.push(`${indent}{`);
        lines.push(...emitHirStmts(st.body, fnNameById, indent + '  '));
        lines.push(`${indent}}`);
        break;
      }
      case 'break':
        lines.push(`${indent}break;`);
        break;
      case 'continue':
        lines.push(`${indent}continue;`);
        break;
      case 'throw':
        lines.push(`${indent}throw ${emitHirExpr(st.expr, fnNameById)};`);
        break;
      default:
        break;
    }
  }
  return lines;
}

/**
 * Reconstruct a linkable tsfg module strictly from a `.tpkg`'s archived `tsfg.hir.v1` concrete HIR
 * and `genericTemplates` (ZERO access to deleted original `.ts` source files!).
 */
export function materializeDetachedPackageModule(loadedPkg) {
  const lines = [
    `// Materialized from precompiled .tpkg '${loadedPkg.name}@${loadedPkg.version}' (digest: ${loadedPkg.digest})`,
  ];
  const fnNameById = new Map();
  const prog = loadedPkg.hirProgram;
  if (prog) {
    for (const fn of prog.functions ?? []) {
      fnNameById.set(fn.id, fn.name);
    }
    // Emit concrete classes / @value / @component types from archived HIR
    const ctorAndMethodIds = new Set();
    for (const td of prog.types ?? []) {
      if (td.kind === 'interface' || td.kind === 'struct_lit' || td.kind === 'tuple') continue;
      if (td.kind === 'component') lines.push('@component');
      else if (td.kind === 'value') lines.push('@value');
      lines.push(`export class ${td.name} {`);
      for (const f of td.fields ?? []) {
        const defExpr = f.defaultVal ? ` = ${emitHirExpr(f.defaultVal, fnNameById)}` : '';
        lines.push(`  ${f.name}: ${hirTypeToTs(f.type)}${defExpr};`);
      }
      if (td.constructorId) {
        ctorAndMethodIds.add(td.constructorId);
        const ctor = (prog.functions ?? []).find((fn) => fn.id === td.constructorId);
        if (ctor) {
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          // Filter out trailing implicit `return this;` synthesized by HIR for constructors
          const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
          lines.push(`  constructor(${ps}) {`);
          lines.push(...emitHirStmts(bodyStmts, fnNameById, '    '));
          lines.push('  }');
        }
      }
      for (const ms of td.methods ?? []) {
        ctorAndMethodIds.add(ms.functionId);
        const mfn = (prog.functions ?? []).find((fn) => fn.id === ms.functionId);
        if (!mfn) continue;
        const ps = (mfn.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
        lines.push(`  ${ms.name}(${ps}): ${hirTypeToTs(mfn.returnType)} {`);
        lines.push(...emitHirStmts(mfn.body, fnNameById, '    '));
        lines.push('  }');
      }
      lines.push('}');
    }
    // Emit concrete globals
    for (const g of prog.globals ?? []) {
      const kw = g.mutable ? 'let' : 'const';
      const exp = g.exported ? 'export ' : '';
      const init = g.initExpr ? ` = ${emitHirExpr(g.initExpr, fnNameById)}` : '';
      lines.push(`${exp}${kw} ${g.name}: ${hirTypeToTs(g.type)}${init};`);
    }
    // Emit concrete functions
    for (const fn of prog.functions ?? []) {
      if (fn.kind !== 'function' || ctorAndMethodIds.has(fn.id)) continue;
      const exp = fn.exported ? 'export ' : '';
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
      lines.push(`${exp}function ${fn.name}(${ps}): ${hirTypeToTs(fn.returnType)} {`);
      lines.push(...emitHirStmts(fn.body, fnNameById, '  '));
      lines.push('}');
    }
  }

  // Emit generic HIR templates archived in `.tpkg` so downstream projects can instantiate ANY concrete type args!
  for (const tmpl of loadedPkg.genericTemplates ?? []) {
    const tpSig = tmpl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
    if (tmpl.kind === 'function') {
      const fn = tmpl.hirTemplate;
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
      lines.push(`export function ${tmpl.name}<${tpSig}>(${ps}): ${hirTypeToTs(fn.returnType)} {`);
      lines.push(...emitHirStmts(fn.body, fnNameById, '  '));
      lines.push('}');
    } else if (tmpl.kind === 'class') {
      const td = tmpl.hirTemplate.typeDecl;
      lines.push(`export class ${tmpl.name}<${tpSig}> {`);
      for (const f of td.fields ?? []) {
        lines.push(`  ${f.name}: ${hirTypeToTs(f.type)};`);
      }
      if (tmpl.hirTemplate.constructorFn) {
        const ctor = tmpl.hirTemplate.constructorFn;
        const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
        const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
        lines.push(`  constructor(${ps}) {`);
        lines.push(...emitHirStmts(bodyStmts, fnNameById, '    '));
        lines.push('  }');
      }
      for (const mf of tmpl.hirTemplate.methodFns ?? []) {
        const shortName = mf.name.includes('#') ? mf.name.slice(mf.name.indexOf('#') + 1) : mf.name;
        const ps = (mf.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
        lines.push(`  ${shortName}(${ps}): ${hirTypeToTs(mf.returnType)} {`);
        lines.push(...emitHirStmts(mf.body, fnNameById, '    '));
        lines.push('  }');
      }
      lines.push('}');
    }
  }

  return lines.join('\n') + '\n';
}

/**
 * Materialize a concrete monomorphized `tsfg.hir.v1` program (all generics already specialized
 * by Go `tsfg-frontend.exe --tsfg-hir-v1`) into a single concrete tsfg compilation unit
 * ready for `--program-facts-io-v3` -> C++ MLIR Core IR -> `TSFGR05B` `.tbc` lowering.
 */
export function materializeMonomorphizedProgram(hirProgram) {
  return materializeDetachedPackageModule({
    name: 'monomorphized',
    version: '1.0.0',
    digest: hirProgram?.staticSchemaHash ?? 'hir',
    hirProgram,
    genericTemplates: [],
  });
}

function buildCombinedPackageDts(abiDts, hirProgram, genericTemplates) {
  const sections = [abiDts.trimEnd()];
  const declared = new Set();
  for (const m of abiDts.matchAll(/\bfunction\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);
  for (const m of abiDts.matchAll(/\b(?:interface|class|type)\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);

  if (hirProgram) {
    for (const fn of hirProgram.functions ?? []) {
      if (fn.kind !== 'function' || !fn.exported || declared.has(fn.name)) continue;
      declared.add(fn.name);
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
      sections.push(`export declare function ${fn.name}(${ps}): ${hirTypeToTs(fn.returnType)};`);
    }
  }
  for (const tmpl of genericTemplates ?? []) {
    if (declared.has(tmpl.name)) continue;
    declared.add(tmpl.name);
    sections.push(tmpl.dtsSignature);
  }
  return sections.join('\n') + '\n';
}

/**
 * Seal a standalone precompiled `.tpkg` archive containing `.tbc`, `.tmeta`, `.tsfgabi`,
 * `.d.ts`, concrete `tsfg.hir.v1` HIR, AND generic HIR templates (consumable completely
 * detached after original `.ts` sources are deleted!).
 */
export function sealLocalPackage(pkgSpec) {
  const genericTemplates = [...(pkgSpec.genericTemplates ?? [])].sort((a, b) => a.name.localeCompare(b.name));
  const genericTemplatesDigest = sha256(Buffer.from(canonical(genericTemplates), 'utf8'));
  const payload = {
    abiBase64: Buffer.from(pkgSpec.abiBytes).toString('base64'),
    abiHash: pkgSpec.abiHash,
    bytecodeBase64: Buffer.from(pkgSpec.bytecodeBytes).toString('base64'),
    contractSetId: contractSetId(),
    dtsDeclarations: pkgSpec.dtsDeclarations,
    exports: [...new Set(pkgSpec.exports ?? [])].sort(),
    format: 'tsfg.package',
    formatVersion: 1,
    genericTemplates,
    genericTemplatesDigest,
    hirProgram: pkgSpec.hirProgram ?? null,
    name: pkgSpec.name,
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
  validateTmetaArtifact(tmetaBytes, { abiHash: payload.abiHash });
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

  return {
    abiBytes,
    abiHash: payload.abiHash,
    bytecodeBytes,
    digest: env.digest,
    dtsDeclarations: payload.dtsDeclarations,
    exports: payload.exports,
    genericTemplates,
    hirProgram: payload.hirProgram ?? null,
    name: payload.name,
    tmetaBytes,
    version: payload.version,
    zigBindings: payload.zigBindings,
  };
}

/**
 * Build a tsfg project from `tsfg.project.json` with deterministic incremental caching.
 * Clean build and incremental build ALWAYS produce byte-identical artifacts!
 * Real `.ts` sources compile through the full Go Frontend (`--tsfg-hir-v1`) -> HIR -> Core MLIR
 * -> `TSFGR05B` pipeline, archiving generic HIR templates into `.tpkg` and consuming downstream
 * `.tpkg` dependencies completely detached from deleted source trees!
 */
export async function buildTsfgProject(projectDir, opts = {}) {
  const outDir = opts.outDir ?? path.join(projectDir, 'dist');
  const cacheDir = opts.cacheDir ?? path.join(projectDir, '.tsfg-cache');
  const manifestPath = path.join(projectDir, 'tsfg.project.json');
  const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));

  // 1. Read & verify all `.ts` entry sources (strictly reject path traversal and JS/any/eval/Proxy)
  const resolvedRoot = path.resolve(projectDir);
  const sources = [];
  for (const rel of [...(manifest.entries ?? [])].sort()) {
    const abs = path.resolve(projectDir, rel);
    if (!abs.startsWith(resolvedRoot + path.sep)) {
      throw new TypeError(`r12-path-escape: entry '${rel}' escapes project root`);
    }
    const text = await readFile(abs, 'utf8');
    const diags = checkSourceTsfgCompliance(rel, text);
    if (diags.length > 0) {
      throw new TypeError(`r12-build-diagnostics: ${diags.map((d) => `${d.code}@${d.file}:${d.line}`).join(', ')}`);
    }
    sources.push({ rel, abs, sha256: sha256(Buffer.from(text, 'utf8')), text });
  }

  // 2. Load & verify any precompiled `.tpkg` dependencies (completely detached from dependency sources!)
  const loadedDeps = [];
  const depVirtualFiles = [];
  const depRewriteSpecs = [];
  for (const dep of [...(manifest.dependencies ?? [])].sort((a, b) => a.name.localeCompare(b.name))) {
    const pkgPath = path.isAbsolute(dep.packagePath) ? dep.packagePath : path.resolve(projectDir, dep.packagePath);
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
      dtsDeclarations: loaded.dtsDeclarations,
      genericTemplates: loaded.genericTemplates.map((t) => t.name),
    });
    const safeName = dep.name.replace(/[^a-zA-Z0-9_]/g, '_');
    const hasHirOrGenerics = Boolean(loaded.hirProgram || loaded.genericTemplates.length > 0);
    if (hasHirOrGenerics) {
      const materialized = materializeDetachedPackageModule(loaded);
      depVirtualFiles.push({ path: `/src/__tpkg_${safeName}.ts`, content: materialized });
      depRewriteSpecs.push({ pkgName: dep.name, relTarget: `./__tpkg_${safeName}` });
    } else if (loaded.dtsDeclarations) {
      depVirtualFiles.push({ path: `/src/__tpkg_${safeName}.d.ts`, content: loaded.dtsDeclarations });
    }
  }

  // Auto-extract @component / @system from `.ts` sources when manifest omits them
  const combinedSource = sources.map((s) => s.text).join('\n');
  const extractedEcs = extractEcsFromTsSource(combinedSource);
  const effectiveComponents = manifest.components ?? extractedEcs.components;
  const effectiveSystems = manifest.systems ?? extractedEcs.systems;
  const compileRealTs = !manifest.irProgram && sources.length > 0;

  // 3. Compute canonical incremental cache key (independent of outDir/cacheDir paths!)
  const buildKey = sha256(
    Buffer.from(
      canonical({
        manifest: {
          name: manifest.name,
          version: manifest.version,
          entryFunction: manifest.entryFunction ?? null,
          components: effectiveComponents,
          systems: effectiveSystems,
          abiFunctions: manifest.abiFunctions ?? [],
          irProgram: manifest.irProgram ?? null,
          compileRealTs,
        },
        sources: sources.map((s) => ({ rel: s.rel, sha256: s.sha256 })),
        deps: loadedDeps.map((d) => ({
          name: d.name,
          digest: d.digest,
          abiHash: d.abiHash,
          exports: d.exports,
          genericTemplates: d.genericTemplates,
        })),
        target: WINDOWS_X64_TARGET,
      }),
    ),
  );

  await mkdir(outDir, { recursive: true });
  await mkdir(cacheDir, { recursive: true });
  const cacheFile = path.join(cacheDir, `${buildKey.slice(7, 23)}.json`);

  let cacheHit = false;
  let outputs;
  if (!opts.clean) {
    try {
      const cached = JSON.parse(await readFile(cacheFile, 'utf8'));
      if (cached.buildKey === buildKey) {
        cacheHit = true;
        outputs = {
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
          usedRealTsPipeline: Boolean(cached.usedRealTsPipeline),
        };
      }
    } catch {
      // cache miss -> compile cleanly
    }
  }

  if (!outputs) {
    const schemas = compileComponentSchemas(effectiveComponents);
    const conflictGraph = analyzeQueryConflictGraph(effectiveSystems, schemas);

    const abiArtifact = emitAbiArtifact({
      moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
      types: schemas.map((c) => ({
        kind: 'struct',
        name: c.name,
        fields: c.fields.map((f) => ({ name: f.name, type: f.type })),
      })),
      functions: manifest.abiFunctions ?? [
        { name: 'step_frame', params: [{ name: 'dt_ms', type: 'i32' }, { name: 'flags', type: 'i32' }], returnType: 'i32' },
      ],
    });
    const abiHash = abiArtifact.payload.abiHash;
    const tmetaArtifact = emitEcsTmeta(schemas, conflictGraph, { abiHash });
    const zigBindings = generateZigBindings(abiArtifact.payload);
    const baseDts = generateTsDeclarations(abiArtifact.payload);

    // Rewrite bare `.tpkg` imports in memory (e.g. `from 'math_lib'` -> `from './__tpkg_math_lib'`)
    const rewriteDepImports = (text) => {
      let cur = text;
      for (const spec of depRewriteSpecs) {
        const escaped = spec.pkgName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        cur = cur.replace(new RegExp(`(from\\s+['"])${escaped}(['"])`, 'g'), `$1${spec.relTarget}$2`);
      }
      return cur;
    };

    let bytecodeBytes;
    let compiledExports = [];
    let exportIndices = {};
    let usedRealTsPipeline = false;
    let hirProgram = null;
    let genericTemplates = [];

    if (compileRealTs) {
      const rewrittenSources = sources.map((s) => ({ ...s, text: rewriteDepImports(s.text) }));
      const hirFiles = [
        ...rewrittenSources.map((s) => ({ path: `/src/${s.rel.replace(/\\/g, '/')}`, content: s.text })),
        ...depVirtualFiles,
      ];
      const hirResp = compileSourcesToTsfgHirV1(hirFiles, {
        rootFile: `/src/${rewrittenSources[0].rel.replace(/\\/g, '/')}`,
        frontendExe: opts.frontendExe,
      });
      if (hirResp.status === 'ok' && hirResp.program) {
        hirProgram = hirResp.program;
      }

      // Extract genuine `tsfg.hir.v1` generic HIR templates for any exported generic functions/classes!
      genericTemplates = extractGenericHirTemplates(rewrittenSources, { frontendExe: opts.frontendExe });

      // REAL TypeScript -> Go Frontend -> HIR -> C++ MLIR Core IR -> TSFGR05B bytecode!
      const primary = rewrittenSources[0];
      const detectedExports = extractConcreteExportedFunctions(primary.text);
      const entryNames = manifest.entryFunction
        ? [manifest.entryFunction]
        : detectedExports.length > 0
          ? detectedExports
          : ['main'];
      const hasLinkedTpkgMods = depRewriteSpecs.length > 0;
      const hasGenericsInSource = genericTemplates.length > 0;

      let compileSourceText = primary.text;
      let additionalFiles = [
        ...rewrittenSources.slice(1).map((s) => ({ path: `/src/${s.rel.replace(/\\/g, '/')}`, content: s.text })),
        ...depVirtualFiles,
      ];
      let resolveImports = additionalFiles.length === 0;

      // When compiling generic libraries or projects importing/instantiating `.tpkg` generics,
      // emit the concrete Go-frontend-monomorphized `tsfg.hir.v1` program directly so zero
      // unspecialized generic syntax or deleted-source imports remain!
      if ((hasLinkedTpkgMods || hasGenericsInSource) && hirProgram) {
        compileSourceText = materializeMonomorphizedProgram(hirProgram);
        additionalFiles = [];
        resolveImports = false;
      }

      const compiled = compileTsSourceToR05Bytecode(compileSourceText, {
        filePath: primary.abs,
        resolveImports,
        additionalFiles: additionalFiles.length > 0 ? additionalFiles : undefined,
        entries: entryNames,
        entry: entryNames[0],
        abiHash,
        moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
        staticSchemaHash: tmetaArtifact.payload.reflectionDigest,
        optimize: opts.profile === 'release',
      });
      bytecodeBytes = compiled.bytes;
      compiledExports = [...compiled.exportsByName.keys()].sort();
      exportIndices = Object.fromEntries([...compiled.exportsByName.entries()].sort((a, b) => a[0].localeCompare(b[0])));
      usedRealTsPipeline = true;
    } else {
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
    }

    const dtsDeclarations = buildCombinedPackageDts(baseDts, hirProgram, genericTemplates);

    const pkg = sealLocalPackage({
      name: manifest.name,
      version: manifest.version,
      abiHash,
      abiBytes: abiArtifact.bytes,
      tmetaBytes: tmetaArtifact.bytes,
      bytecodeBytes,
      exports: [...new Set([...compiledExports, ...genericTemplates.map((t) => t.name), ...schemas.map((s) => s.name)])],
      zigBindings,
      dtsDeclarations,
      hirProgram,
      genericTemplates,
    });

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
      hirProgram,
      usedRealTsPipeline,
    };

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
        usedRealTsPipeline: outputs.usedRealTsPipeline,
      }),
      'utf8',
    );
  }

  // Write deterministic outputs to `outDir`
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

  // Optional native Windows x64 AOT binary + detached PDB emission!
  let aotArtifact = null;
  if ((opts.emitAot || manifest.emitAot) && sources.length > 0) {
    const primary = sources[0];
    const detectedExports = extractConcreteExportedFunctions(primary.text);
    const entryNames = manifest.entryFunction
      ? [manifest.entryFunction]
      : detectedExports.length > 0
        ? detectedExports
        : ['main'];
    const aotMode = opts.aotMode ?? manifest.aotMode ?? 'exe';
    aotArtifact = await compileTsToWindowsAot(primary.abs, {
      isFile: true,
      entries: entryNames,
      entry: entryNames[0],
      mode: aotMode,
      profile: opts.profile ?? 'release',
      tag: manifest.name,
      outDir,
      outPath: path.join(outDir, `${manifest.name}.${aotMode}`),
      emitPdb: true,
    });
    paths.aotPath = aotArtifact.outPath;
    paths.pdbPath = aotArtifact.pdbPath;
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

  return {
    aotArtifact,
    buildKey,
    cacheHit,
    loadedDeps,
    outputDigest,
    outputs,
    paths,
  };
}
