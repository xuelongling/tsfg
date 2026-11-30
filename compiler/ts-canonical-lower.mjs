// SPDX-License-Identifier: MIT
// TypeChecker-Driven TypeScript -> Canonical TSFG Lowerer.
// Expands tsfg's executable TypeScript coverage over the shared HIR -> Core MLIR -> (Zig R05 VM & LLVM AOT)
// pipeline with zero JS runtime fallback:
//   - Full TypeScript type inference (locals, parameters, defaults, return types)
//   - Generic function & generic class monomorphization (full-program specialization)
//   - Numeric & string `enum` / `const enum` constant folding & lowering
//   - `interface`, `implements`, `type` aliases, and structural object literals `{ ... }` -> closed nominal classes
//   - `static` class fields/methods, empty `;` class elements, overload erasure, `var` -> `let`
//   - Control flow & syntax sugar: `for`, `do..while`, `for..of`, `switch`/`case`/`default`, `break`/`continue`,
//     ternary `?:`, arrow functions, function expressions, template literals, destructuring, `**`, `void`,
//     top-level executable statements.
import { existsSync, readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { REPO_ROOT } from './tsfg-paths.mjs';
import { TSFG_PRELUDE_DTS, TSFG_PRELUDE_VIRTUAL_PATH } from './stdlib/tsfg-prelude.mjs';

const require = createRequire(import.meta.url);

let cachedTs = null;
function loadTypeScript() {
  if (cachedTs) return cachedTs;
  try {
    cachedTs = require('typescript');
    return cachedTs;
  } catch {
    const localTs = path.join(REPO_ROOT, 'node_modules', 'typescript', 'lib', 'typescript.js');
    if (existsSync(localTs)) {
      cachedTs = require(localTs);
      return cachedTs;
    }
    throw new Error('ts-canonical-lower: offline `typescript` package is required in node_modules');
  }
}

let cachedLibFiles = null;
function getStandardLibMap(ts) {
  if (cachedLibFiles) return cachedLibFiles;
  cachedLibFiles = new Map();
  const libDir = path.dirname(require.resolve('typescript'));
  const libNames = [
    'lib.es5.d.ts',
    'lib.es2015.core.d.ts',
    'lib.es2015.collection.d.ts',
    'lib.es2015.iterable.d.ts',
    'lib.es2015.symbol.d.ts',
    'lib.es2015.d.ts',
    'lib.es2016.array.include.d.ts',
    'lib.es2016.d.ts',
    'lib.es2017.string.d.ts',
    'lib.es2017.object.d.ts',
    'lib.es2017.d.ts',
    'lib.es2018.d.ts',
    'lib.es2019.array.d.ts',
    'lib.es2019.string.d.ts',
    'lib.es2019.d.ts',
    'lib.es2020.string.d.ts',
    'lib.es2020.d.ts',
    'lib.es2021.string.d.ts',
    'lib.es2021.d.ts',
    'lib.es2022.array.d.ts',
    'lib.es2022.d.ts',
  ];
  for (const name of libNames) {
    const full = path.join(libDir, name);
    if (existsSync(full)) {
      const content = readFileSync(full, 'utf8');
      cachedLibFiles.set(`/__tslib/${name}`, ts.createSourceFile(`/__tslib/${name}`, content, ts.ScriptTarget.ES2022, true));
    }
  }
  return cachedLibFiles;
}

const TSFG_SCALAR_NAMES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
  'f32', 'f64', 'bool', 'string', 'void', 'null', 'undefined',
]);

const TSFG_CHECKER_PRELUDE = [
  'type i8 = number;',
  'type i16 = number;',
  'type i32 = number;',
  'type i64 = number;',
  'type isize = number;',
  'type u8 = number;',
  'type u16 = number;',
  'type u32 = number;',
  'type u64 = number;',
  'type usize = number;',
  'type f32 = number;',
  'type f64 = number;',
  'type bool = boolean;',
  'interface ReadSpan<T> { readonly [n: number]: T; readonly length: u32; }',
  'declare function readSpan<T>(owner: T[], start: u32, length: u32): ReadSpan<T>;',
  'interface ClassDecoratorContext<C> { readonly kind: "class"; readonly name: string | undefined; addInitializer(initializer: (this: C) => void): void; }',
  'declare function tsfgValue<C>(target: C, context: ClassDecoratorContext<C>): void;',
  'declare function tsfgComponent<C>(target: C, context: ClassDecoratorContext<C>): void;',
  'declare function value<C>(target: C, context?: unknown): void;',
  'declare function component<C>(target: C, context?: unknown): void;',
  'declare const console: { log(...args: unknown[]): void; warn(...args: unknown[]): void; error(...args: unknown[]): void; assert(cond?: boolean, ...args: unknown[]): void; };',
  '',
].join('\n');

function sanitizeTypeId(t) {
  return t.replace(/[^A-Za-z0-9_]/g, '_').replace(/_+/g, '_').replace(/^_|_$/g, '') || 'T';
}

function escapeStr(s) {
  return JSON.stringify(s);
}

/**
 * Lower one or more TypeScript files into strictly-typed, monomorphized canonical TSFG TypeScript
 * backed by the real TypeScript TypeChecker.
 *
 * @param {Array<{ path: string, content: string }>} files
 * @param {{ rootFile?: string, entry?: string, entries?: string[], strict?: boolean }} [opts]
 */
export function lowerTsFilesToCanonicalTsfg(files, opts = {}) {
  const ts = loadTypeScript();
  const libMap = getStandardLibMap(ts);
  const strict = opts.strict ?? true;

  /** @type {Map<string, string>} */
  const vfs = new Map();
  /** @type {Map<string, any>} */
  const sfCache = new Map();
  const userPaths = [];

  for (const f of files) {
    if (f.path === TSFG_PRELUDE_VIRTUAL_PATH || f.path.endsWith('.d.ts')) continue;
    const norm = f.path.startsWith('/src/') ? f.path : `/src/${f.path.replace(/^\/+/, '')}`;
    const text = f.content.charCodeAt(0) === 0xfeff ? f.content.slice(1) : f.content;
    vfs.set(norm, text);
    userPaths.push(norm);
  }
  const preludePath = '/src/__tsfg_checker_prelude.d.ts';
  vfs.set(preludePath, TSFG_CHECKER_PRELUDE);

  /** @type {import('typescript').CompilerOptions} */
  const compilerOptions = {
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    strict,
    noEmit: true,
    allowJs: false,
    checkJs: false,
    skipLibCheck: true,
    noImplicitAny: strict,
    strictNullChecks: strict,
    experimentalDecorators: false,
  };

  /** @type {import('typescript').CompilerHost} */
  const host = {
    getSourceFile(fileName, languageVersion) {
      if (libMap.has(fileName)) return libMap.get(fileName);
      if (sfCache.has(fileName)) return sfCache.get(fileName);
      const text = vfs.get(fileName);
      if (text !== undefined) {
        const sf = ts.createSourceFile(fileName, text, languageVersion, true);
        sfCache.set(fileName, sf);
        return sf;
      }
      return undefined;
    },
    getDefaultLibFileName: () => '/__tslib/lib.es2022.d.ts',
    writeFile: () => {},
    getCurrentDirectory: () => '/src',
    getCanonicalFileName: (f) => f,
    useCaseSensitiveFileNames: () => true,
    getNewLine: () => '\n',
    fileExists: (f) => vfs.has(f) || libMap.has(f),
    readFile: (f) => vfs.get(f) ?? libMap.get(f)?.text,
    directoryExists: () => true,
    getDirectories: () => [],
  };

  const program = ts.createProgram([...userPaths, preludePath], compilerOptions, host);
  const checker = program.getTypeChecker();

  // Check real TypeScript syntactic & semantic diagnostics on user files
  const tsErrors = [];
  for (const p of userPaths) {
    const sf = program.getSourceFile(p);
    if (!sf) continue;
    const diags = [
      ...program.getSyntacticDiagnostics(sf),
      ...program.getSemanticDiagnostics(sf),
    ].filter((d) => d.category === ts.DiagnosticCategory.Error);
    for (const d of diags) {
      tsErrors.push({
        code: `TS${d.code}`,
        file: p,
        message: ts.flattenDiagnosticMessageText(d.messageText, ' '),
      });
    }
  }
  if (tsErrors.length > 0) {
    const first = tsErrors[0];
    const err = Object.assign(
      new TypeError(`r05-ts-typecheck-error: ${first.code} (${first.file}): ${first.message}`),
      { diagnostics: tsErrors },
    );
    throw err;
  }

  // Global lowering state across the compilation closure
  let tempCounter = 0;
  const fresh = (prefix) => `__tsfg_${prefix}_${tempCounter++}`;

  // Enum registry: symbol -> { kind: 'f64'|'string', members: Map<string, number|string> }
  const enumInfoBySym = new Map();
  const enumInfoByName = new Map();

  // Generic templates: name -> AST declaration
  const genericFns = new Map();
  const genericClasses = new Map();
  // Specialized instances: key -> { mangledName, decl, subst: Map<string, string>, emitted: boolean }
  const specializedFns = new Map();
  const specializedClasses = new Map();

  // Interface / structural object shape registry: shapeKey -> { className, fields: Array<{name, type}> }
  const objShapesByKey = new Map();
  const objShapesList = [];
  const mapShapes = new Map(); // `K=>V` -> { className, kType, vType }
  const setShapes = new Map(); // `T` -> { className, tType }
  const interfaceImplementers = new Map(); // interfaceName -> Set<className>
  const interfaceDecls = new Map(); // interfaceName -> InterfaceDeclaration
  const staticMembers = new Map(); // `${className}.${memberName}` -> { mangledName, isMethod, type }
  const nsMembers = new Map(); // `Ns.member` -> { mangledName, kind }
  const nsClassByDecl = new Map(); // ClassDeclaration AST node -> mangledName
  const nsFlattenedDecls = []; // emitted top-level declarations from namespaces
  const classGetters = new Map(); // `${className}.${propName}` -> getter method name
  const classSetters = new Map(); // `${className}.${propName}` -> setter method name
  const needsHelper = {
    numToStr: false,
    boolToStr: false,
    powF64: false,
    f64Box: false,
    strBox: false,
    boolBox: false,
    f64ToI32: false,
    i32ToF64: false,
    u32ToF64: false,
    mathAbs: false,
    mathMin: false,
    mathMax: false,
    mathFloor: false,
    mathCeil: false,
    mathTrunc: false,
    mathRound: false,
    mathSign: false,
  };

  const SCALAR_BOX_SPECS = Object.freeze({
    f64: { boxCls: '__TsfgBox_f64', helperKey: 'f64Box', init: '0', unboxFn: '__tsfg_unbox_f64', typeofFn: '__tsfg_typeof_f64', typeofOptFn: '__tsfg_typeof_opt_f64', typeofName: 'number' },
    string: { boxCls: '__TsfgBox_string', helperKey: 'strBox', init: '""', unboxFn: '__tsfg_unbox_string', typeofFn: '__tsfg_typeof_string', typeofOptFn: '__tsfg_typeof_opt_string', typeofName: 'string' },
    bool: { boxCls: '__TsfgBox_bool', helperKey: 'boolBox', init: 'false', unboxFn: '__tsfg_unbox_bool', typeofFn: '__tsfg_typeof_bool', typeofOptFn: '__tsfg_typeof_opt_bool', typeofName: 'boolean' },
  });

  function scalarBoxSpec(t) {
    const spec = SCALAR_BOX_SPECS[t];
    if (!spec) return null;
    needsHelper[spec.helperKey] = true;
    return spec;
  }

  function scalarBoxClass(t) {
    return scalarBoxSpec(t)?.boxCls ?? null;
  }

  function unboxNullableType(tsfgType) {
    for (const [scalarType, spec] of Object.entries(SCALAR_BOX_SPECS)) {
      if (tsfgType === `${spec.boxCls} | null`) {
        return { boxCls: spec.boxCls, scalarType, spec };
      }
    }
    return null;
  }

  function stripOuterParens(s) {
    let cur = (s ?? '').trim();
    while (cur.startsWith('(') && cur.endsWith(')')) {
      let depth = 0;
      let wrapsAll = true;
      for (let i = 0; i < cur.length; i++) {
        if (cur[i] === '(') depth++;
        else if (cur[i] === ')') {
          depth--;
          if (depth === 0 && i < cur.length - 1) {
            wrapsAll = false;
            break;
          }
        }
      }
      if (!wrapsAll) break;
      cur = cur.slice(1, -1).trim();
    }
    return cur;
  }

  function isTopLevelFunctionType(typeStr) {
    const cur = stripOuterParens(typeStr);
    if (!cur.startsWith('(')) return false;
    let depth = 0;
    for (let i = 0; i < cur.length; i++) {
      if (cur[i] === '(') depth++;
      else if (cur[i] === ')') {
        depth--;
        if (depth === 0) {
          return cur.slice(i + 1).trimStart().startsWith('=>');
        }
      }
    }
    return false;
  }

  function splitTopLevelUnion(typeStr) {
    const cur = (typeStr ?? '').trim();
    if (!cur) return [];
    if (isTopLevelFunctionType(cur)) return [cur];
    const parts = [];
    let depth = 0;
    let start = 0;
    for (let i = 0; i < cur.length; i++) {
      const ch = cur[i];
      if (ch === '(' || ch === '<' || ch === '[' || ch === '{') depth++;
      else if (ch === ')' || ch === '>' || ch === ']' || ch === '}') depth = Math.max(0, depth - 1);
      else if (ch === '|' && depth === 0) {
        const seg = cur.slice(start, i).trim();
        if (seg) parts.push(seg);
        start = i + 1;
      }
    }
    const tail = cur.slice(start).trim();
    if (tail) parts.push(tail);
    return parts;
  }

  function emitArrayCopyLoop(preludeStmts, dstVar, srcVar, isF64Boxed, startExpr = '0', endExpr = null) {
    const idxVar = fresh('acpy');
    const copyExpr = isF64Boxed ? `new __TsfgBox_f64(${srcVar}[${idxVar}].v)` : `${srcVar}[${idxVar}]`;
    preludeStmts.push(`let ${idxVar}: u32 = ${startExpr};`);
    if (endExpr) {
      preludeStmts.push(`const __end_${idxVar}: u32 = ${endExpr};`);
      preludeStmts.push(`while (${idxVar} < __end_${idxVar} && ${idxVar} < ${srcVar}.length) { ${dstVar}[${dstVar}.length] = ${copyExpr}; ${idxVar} = ${idxVar} + 1; }`);
    } else {
      preludeStmts.push(`while (${idxVar} < ${srcVar}.length) { ${dstVar}[${dstVar}.length] = ${copyExpr}; ${idxVar} = ${idxVar} + 1; }`);
    }
  }

  function normalizeScalarNullUnion(parts) {
    // tsfg-frontend forbids `f64 | null` (scalar | null); represent nullable scalars via `Box | null`
    const hasNull = parts.includes('null');
    if (!hasNull) return null;
    const nonNullish = parts.filter((p) => p !== 'null' && p !== 'undefined');
    if (nonNullish.length === 1) {
      const boxCls = scalarBoxClass(nonNullish[0]);
      if (boxCls) return `${boxCls} | null`;
    }
    return null;
  }

  // Maps lowered expression text / temp var name to `{ boxCls, scalarType }` when it evaluates to `Box | null`
  const boxedOptExprs = new Map();
  // Tracks synthesized ternary temps already emitted with `Box | null` storage type (unique monotonic names)
  const boxedNullableTemps = new Set();

  function withBoxedOptScope(shadowedNames, fn) {
    const saved = new Map(boxedOptExprs);
    if (shadowedNames) {
      for (const name of shadowedNames) boxedOptExprs.delete(name);
    }
    try {
      return fn();
    } finally {
      boxedOptExprs.clear();
      for (const [k, v] of saved.entries()) boxedOptExprs.set(k, v);
    }
  }

  function nonNullishCondition(varName, tsfgType) {
    const parts = (tsfgType ?? '').split('|').map((s) => s.trim());
    const hasUndef = parts.includes('undefined');
    const hasNull = parts.includes('null');
    if (hasUndef && hasNull) return `${varName} !== undefined && ${varName} !== null`;
    if (hasUndef) return `${varName} !== undefined`;
    if (hasNull) return `${varName} !== null`;
    return null;
  }

  const INT_SCALARS = new Set(['i8', 'i16', 'i32', 'i64', 'isize', 'u8', 'u16', 'u32', 'u64', 'usize']);
  const FLOAT_SCALARS = new Set(['f32', 'f64']);

  function defaultInitializerForType(tsfgType) {
    if (!tsfgType || tsfgType === 'void' || tsfgType === 'undefined') return { type: 'undefined', init: 'undefined', needsNonNull: false };
    if (tsfgType === 'null') return { type: 'null', init: 'null', needsNonNull: false };
    if (INT_SCALARS.has(tsfgType) || FLOAT_SCALARS.has(tsfgType)) return { type: tsfgType, init: '0', needsNonNull: false };
    if (tsfgType === 'bool') return { type: 'bool', init: 'false', needsNonNull: false };
    if (tsfgType === 'string') return { type: 'string', init: '""', needsNonNull: false };
    if (tsfgType.startsWith('Array<')) return { type: tsfgType, init: '[]', needsNonNull: false };
    if (tsfgType.includes('undefined')) return { type: tsfgType, init: 'undefined', needsNonNull: false };
    if (tsfgType.includes('null')) return { type: tsfgType, init: 'null', needsNonNull: false };
    return { type: `${tsfgType} | undefined`, init: 'undefined', needsNonNull: true };
  }

  function coerceScalar(code, fromType, toType) {
    if (!toType || !fromType || fromType === toType) return code;
    if (fromType === 'f64' && toType === 'i32') {
      needsHelper.f64ToI32 = true;
      return `__tsfg_f64_to_i32(${code})`;
    }
    if (fromType === 'i32' && toType === 'f64') {
      needsHelper.i32ToF64 = true;
      return `__tsfg_i32_to_f64(${code})`;
    }
    return code;
  }

  // Pre-pass: collect enums, generic templates, interfaces, implements relations, static members, getters/setters, namespaces
  function preScanStatements(stmts, sf, nsPrefix) {
    for (const stmt of stmts) {
      if (stmt.modifiers?.some((m) => m.kind === ts.SyntaxKind.DeclareKeyword)) continue;
      if (ts.isModuleDeclaration(stmt) && stmt.body && ts.isIdentifier(stmt.name)) {
        const subPrefix = nsPrefix ? `${nsPrefix}.${stmt.name.text}` : stmt.name.text;
        let body = stmt.body;
        let curPrefix = subPrefix;
        while (ts.isModuleDeclaration(body) && ts.isIdentifier(body.name) && body.body) {
          curPrefix = `${curPrefix}.${body.name.text}`;
          body = body.body;
        }
        if (ts.isModuleBlock(body)) {
          preScanStatements(body.statements, sf, curPrefix);
        }
        continue;
      }
      if (ts.isEnumDeclaration(stmt)) {
        const rawName = stmt.name.text;
        const qualName = nsPrefix ? `${nsPrefix}.${rawName}` : rawName;
        const sym = checker.getSymbolAtLocation(stmt.name);
        const members = new Map();
        let nextNum = 0;
        let isStringEnum = false;
        for (const m of stmt.members) {
          const mName = ts.isIdentifier(m.name) || ts.isStringLiteral(m.name) ? m.name.text : m.name.getText(sf);
          const cv = checker.getConstantValue(m);
          if (typeof cv === 'string') {
            isStringEnum = true;
            members.set(mName, cv);
          } else if (typeof cv === 'number') {
            members.set(mName, cv);
            nextNum = cv + 1;
          } else {
            members.set(mName, nextNum);
            nextNum++;
          }
        }
        const info = { name: qualName, kind: isStringEnum ? 'string' : 'f64', members };
        if (sym) enumInfoBySym.set(sym, info);
        enumInfoByName.set(qualName, info);
        if (!nsPrefix) enumInfoByName.set(rawName, info);
      } else if (ts.isFunctionDeclaration(stmt) && stmt.name && stmt.body) {
        if (nsPrefix) {
          const qual = `${nsPrefix}.${stmt.name.text}`;
          const mangled = `__tsfg_ns_${sanitizeTypeId(qual)}`;
          nsMembers.set(qual, { mangledName: mangled, kind: 'function', stmt, sf });
        } else if (stmt.typeParameters?.length) {
          genericFns.set(stmt.name.text, { decl: stmt, sf });
        }
      } else if (ts.isClassDeclaration(stmt) && stmt.name) {
        const rawName = stmt.name.text;
        const clsName = nsPrefix ? `__tsfg_ns_${sanitizeTypeId(`${nsPrefix}.${rawName}`)}` : rawName;
        if (nsPrefix) {
          nsMembers.set(`${nsPrefix}.${rawName}`, { mangledName: clsName, kind: 'class', stmt, sf });
          nsClassByDecl.set(stmt, clsName);
        }
        if (stmt.typeParameters?.length) {
          genericClasses.set(clsName, { decl: stmt, sf });
          continue;
        }
        if (stmt.heritageClauses) {
          for (const hc of stmt.heritageClauses) {
            if (hc.token === ts.SyntaxKind.ImplementsKeyword) {
              for (const expr of hc.types) {
                const iName = expr.expression.getText(sf);
                if (!interfaceImplementers.has(iName)) interfaceImplementers.set(iName, new Set());
                interfaceImplementers.get(iName).add(clsName);
              }
            }
          }
        }
        for (const mem of stmt.members) {
          const isStatic = mem.modifiers?.some((m) => m.kind === ts.SyntaxKind.StaticKeyword);
          if (ts.isGetAccessorDeclaration(mem) && mem.name && !isStatic) {
            const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
            classGetters.set(`${clsName}.${mName}`, `__tsfg_get_${mName}`);
            continue;
          }
          if (ts.isSetAccessorDeclaration(mem) && mem.name && !isStatic) {
            const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
            classSetters.set(`${clsName}.${mName}`, `__tsfg_set_${mName}`);
            continue;
          }
          if (!isStatic || !mem.name) continue;
          const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
          staticMembers.set(`${clsName}.${mName}`, {
            mangledName: `__tsfg_static_${clsName}_${mName}`,
            isMethod: ts.isMethodDeclaration(mem),
          });
        }
      } else if (ts.isInterfaceDeclaration(stmt)) {
        const qual = nsPrefix ? `${nsPrefix}.${stmt.name.text}` : stmt.name.text;
        interfaceDecls.set(qual, { decl: stmt, sf });
      } else if (ts.isVariableStatement(stmt) && nsPrefix) {
        for (const decl of stmt.declarationList.declarations) {
          if (ts.isIdentifier(decl.name)) {
            const qual = `${nsPrefix}.${decl.name.text}`;
            const mangled = `__tsfg_ns_${sanitizeTypeId(qual)}`;
            nsMembers.set(qual, { mangledName: mangled, kind: 'var', decl, stmt, sf });
          }
        }
      }
    }
  }

  for (const p of userPaths) {
    const sf = program.getSourceFile(p);
    if (sf) preScanStatements(sf.statements, sf, '');
  }

  function getOrCreateObjectShape(fields) {
    const sorted = [...fields].sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    const key = sorted.map((f) => `${f.name}:${f.type}`).join(';');
    if (objShapesByKey.has(key)) return objShapesByKey.get(key);
    const className = `__TsfgObj_${objShapesList.length}`;
    const shape = { className, fields: sorted };
    objShapesByKey.set(key, shape);
    objShapesList.push(shape);
    return shape;
  }

  function requestMapClass(kType, vType) {
    const key = `${kType}=>${vType}`;
    if (mapShapes.has(key)) return mapShapes.get(key).className;
    const className = `__TsfgMap_${sanitizeTypeId(kType)}_${sanitizeTypeId(vType)}`;
    if (kType === 'f64' || vType === 'f64') needsHelper.f64Box = true;
    mapShapes.set(key, { className, kType, vType });
    return className;
  }

  function requestSetClass(tType) {
    if (setShapes.has(tType)) return setShapes.get(tType).className;
    const className = `__TsfgSet_${sanitizeTypeId(tType)}`;
    if (tType === 'f64') needsHelper.f64Box = true;
    setShapes.set(tType, { className, tType });
    return className;
  }

  function requestGenericClass(baseName, concreteArgs) {
    const tpl = genericClasses.get(baseName);
    if (!tpl) return baseName;
    const key = `${baseName}<${concreteArgs.join(',')}>`;
    if (specializedClasses.has(key)) return specializedClasses.get(key).mangledName;
    if (specializedClasses.size >= 64) {
      throw new TypeError(`r05-generic-budget: exceeded maximum 64 generic class specializations`);
    }
    const mangledName = `${baseName}__${concreteArgs.map(sanitizeTypeId).join('__')}`;
    const subst = new Map();
    tpl.decl.typeParameters.forEach((tp, idx) => {
      subst.set(tp.name.text, concreteArgs[idx] ?? 'f64');
    });
    specializedClasses.set(key, { mangledName, decl: tpl.decl, sf: tpl.sf, subst, emitted: false });
    return mangledName;
  }

  function requestGenericFn(baseName, concreteArgs) {
    const tpl = genericFns.get(baseName);
    if (!tpl) return baseName;
    const key = `${baseName}<${concreteArgs.join(',')}>`;
    if (specializedFns.has(key)) return specializedFns.get(key).mangledName;
    if (specializedFns.size >= 64) {
      throw new TypeError(`r05-generic-budget: exceeded maximum 64 generic function specializations`);
    }
    const mangledName = `${baseName}__${concreteArgs.map(sanitizeTypeId).join('__')}`;
    const subst = new Map();
    tpl.decl.typeParameters.forEach((tp, idx) => {
      subst.set(tp.name.text, concreteArgs[idx] ?? 'f64');
    });
    specializedFns.set(key, { mangledName, decl: tpl.decl, sf: tpl.sf, subst, emitted: false });
    return mangledName;
  }

  /**
   * Resolve a TypeScript AST TypeNode or ts.Type to a canonical TSFG type string.
   */
  function typeNodeToTsfg(typeNode, sf, subst) {
    if (!typeNode) return null;
    if (ts.isParenthesizedTypeNode(typeNode)) return typeNodeToTsfg(typeNode.type, sf, subst);
    if (typeNode.kind === ts.SyntaxKind.NumberKeyword) return 'f64';
    if (typeNode.kind === ts.SyntaxKind.BooleanKeyword) return 'bool';
    if (typeNode.kind === ts.SyntaxKind.StringKeyword) return 'string';
    if (typeNode.kind === ts.SyntaxKind.VoidKeyword) return 'void';
    if (typeNode.kind === ts.SyntaxKind.NullKeyword) return 'null';
    if (typeNode.kind === ts.SyntaxKind.UndefinedKeyword) return 'undefined';
    if (ts.isLiteralTypeNode(typeNode)) {
      if (typeNode.literal.kind === ts.SyntaxKind.NullKeyword) return 'null';
      if (typeNode.literal.kind === ts.SyntaxKind.TrueKeyword || typeNode.literal.kind === ts.SyntaxKind.FalseKeyword) return 'bool';
      if (ts.isNumericLiteral(typeNode.literal) || ts.isPrefixUnaryExpression(typeNode.literal)) return 'f64';
      if (ts.isStringLiteral(typeNode.literal)) return 'string';
    }
    if (ts.isTypeReferenceNode(typeNode)) {
      const name = typeNode.typeName.getText(sf);
      if (subst?.has(name)) return subst.get(name);
      if (TSFG_SCALAR_NAMES.has(name)) return name;
      if (nsMembers.has(name) && nsMembers.get(name).kind === 'class') return nsMembers.get(name).mangledName;
      if (enumInfoByName.has(name)) return enumInfoByName.get(name).kind;
      if (name === 'Array' && typeNode.typeArguments?.length === 1) {
        const elem = typeNodeToTsfg(typeNode.typeArguments[0], sf, subst) ?? 'f64';
        return canonicalArrayType(elem);
      }
      if (name === 'ReadSpan' && typeNode.typeArguments?.length === 1) {
        const elem = typeNodeToTsfg(typeNode.typeArguments[0], sf, subst) ?? 'i32';
        return `ReadSpan<${elem}>`;
      }
      if (name === 'Map' && typeNode.typeArguments?.length === 2) {
        const kt = typeNodeToTsfg(typeNode.typeArguments[0], sf, subst) ?? 'string';
        const vt = typeNodeToTsfg(typeNode.typeArguments[1], sf, subst) ?? 'f64';
        return requestMapClass(kt, vt);
      }
      if (name === 'Set' && typeNode.typeArguments?.length === 1) {
        const tt = typeNodeToTsfg(typeNode.typeArguments[0], sf, subst) ?? 'f64';
        return requestSetClass(tt);
      }
      if (genericClasses.has(name) && typeNode.typeArguments?.length) {
        const args = typeNode.typeArguments.map((ta) => typeNodeToTsfg(ta, sf, subst) ?? 'f64');
        return requestGenericClass(name, args);
      }
      if (interfaceDecls.has(name)) {
        return resolveInterfaceTypeName(name, subst);
      }
      // Check if it's a type alias or nominal class via checker
      const t = checker.getTypeFromTypeNode(typeNode);
      return tsTypeToTsfg(t, sf, subst);
    }
    if (ts.isArrayTypeNode(typeNode)) {
      const elem = typeNodeToTsfg(typeNode.elementType, sf, subst) ?? 'f64';
      return canonicalArrayType(elem);
    }
    if (ts.isUnionTypeNode(typeNode)) {
      const parts = [];
      for (const m of typeNode.types) {
        const mt = typeNodeToTsfg(m, sf, subst);
        if (mt && !parts.includes(mt)) parts.push(mt);
      }
      if (parts.length === 1) return parts[0];
      return normalizeScalarNullUnion(parts) ?? parts.join(' | ');
    }
    if (ts.isFunctionTypeNode(typeNode)) {
      const ps = typeNode.parameters.map((p, idx) => {
        const pn = ts.isIdentifier(p.name) ? p.name.text : `p${idx}`;
        const pt = typeNodeToTsfg(p.type, sf, subst) ?? 'f64';
        return `${pn}: ${pt}`;
      });
      const rt = typeNodeToTsfg(typeNode.type, sf, subst) ?? 'void';
      return `(${ps.join(', ')}) => ${rt}`;
    }
    if (ts.isTypeLiteralNode(typeNode)) {
      const fields = [];
      for (const mem of typeNode.members) {
        if (ts.isPropertySignature(mem) && mem.name) {
          const fn = ts.isIdentifier(mem.name) || ts.isStringLiteral(mem.name) ? mem.name.text : mem.name.getText(sf);
          let ft = typeNodeToTsfg(mem.type, sf, subst) ?? 'f64';
          if (mem.questionToken && !ft.includes('undefined')) ft = `${ft} | undefined`;
          fields.push({ name: fn, type: ft });
        }
      }
      return getOrCreateObjectShape(fields).className;
    }
    const t = checker.getTypeFromTypeNode(typeNode);
    return tsTypeToTsfg(t, sf, subst);
  }

  function canonicalArrayType(elem) {
    if (elem === 'f64') {
      needsHelper.f64Box = true;
      return 'Array<__TsfgBox_f64>';
    }
    return `Array<${elem}>`;
  }

  function resolveInterfaceTypeName(name, subst) {
    const impls = interfaceImplementers.get(name);
    if (impls && impls.size === 1) {
      return [...impls][0];
    }
    const entry = interfaceDecls.get(name);
    if (!entry) return name;
    const fields = [];
    for (const mem of entry.decl.members) {
      if (ts.isPropertySignature(mem) && mem.name) {
        const fn = ts.isIdentifier(mem.name) || ts.isStringLiteral(mem.name) ? mem.name.text : mem.name.getText(entry.sf);
        let ft = typeNodeToTsfg(mem.type, entry.sf, subst) ?? 'f64';
        if (mem.questionToken && !ft.includes('undefined')) ft = `${ft} | undefined`;
        fields.push({ name: fn, type: ft });
      }
    }
    return getOrCreateObjectShape(fields).className;
  }

  function tsTypeToTsfg(type, sf, subst, depth = 0) {
    if (!type || depth > 8) return 'f64';
    const flags = type.flags;
    if (flags & ts.TypeFlags.TypeParameter) {
      const tpName = type.symbol?.name;
      if (tpName && subst?.has(tpName)) return subst.get(tpName);
      return 'f64';
    }
    if (flags & ts.TypeFlags.EnumLike) {
      const parentSym = type.symbol?.parent ?? type.symbol;
      const eInfo = (parentSym && enumInfoBySym.get(parentSym)) ?? enumInfoByName.get(type.symbol?.name);
      if (eInfo) return eInfo.kind;
      if (flags & ts.TypeFlags.StringLike) return 'string';
      return 'f64';
    }
    if (flags & (ts.TypeFlags.Number | ts.TypeFlags.NumberLiteral)) return 'f64';
    if (flags & (ts.TypeFlags.Boolean | ts.TypeFlags.BooleanLiteral)) return 'bool';
    if (flags & (ts.TypeFlags.String | ts.TypeFlags.StringLiteral)) return 'string';
    if (flags & ts.TypeFlags.Void) return 'void';
    if (flags & ts.TypeFlags.Undefined) return 'undefined';
    if (flags & ts.TypeFlags.Null) return 'null';
    if (flags & ts.TypeFlags.Never) return 'void';

    if (type.isUnion()) {
      const members = [];
      let hasTrue = false, hasFalse = false;
      for (const m of type.types) {
        if (m.flags & ts.TypeFlags.BooleanLiteral) {
          const s = checker.typeToString(m);
          if (s === 'true') hasTrue = true;
          if (s === 'false') hasFalse = true;
          continue;
        }
        const mt = tsTypeToTsfg(m, sf, subst, depth + 1);
        if (mt && !members.includes(mt)) members.push(mt);
      }
      if (hasTrue || hasFalse) {
        if (!members.includes('bool')) members.unshift('bool');
      }
      if (members.length === 0) return 'void';
      if (members.length === 1) return members[0];
      return normalizeScalarNullUnion(members) ?? members.join(' | ');
    }

    // Check Array<T>
    if (checker.isArrayType(type)) {
      const typeArgs = checker.getTypeArguments(type);
      const elem = typeArgs?.[0] ? tsTypeToTsfg(typeArgs[0], sf, subst, depth + 1) : 'f64';
      return canonicalArrayType(elem);
    }

    // Check tuple
    if (checker.isTupleType(type)) {
      const typeArgs = checker.getTypeArguments(type);
      if (typeArgs && typeArgs.length > 0) {
        const fields = typeArgs.map((ta, idx) => ({
          name: `_${idx}`,
          type: tsTypeToTsfg(ta, sf, subst, depth + 1),
        }));
        return getOrCreateObjectShape(fields).className;
      }
    }

    // Check function / call signatures
    const callSigs = type.getCallSignatures();
    if (callSigs.length > 0 && type.getProperties().length === 0) {
      const sig = callSigs[0];
      const ps = sig.parameters.map((p, idx) => {
        const pt = tsTypeToTsfg(checker.getTypeOfSymbolAtLocation(p, sf), sf, subst, depth + 1);
        return `${p.name || `p${idx}`}: ${pt}`;
      });
      const rt = tsTypeToTsfg(sig.getReturnType(), sf, subst, depth + 1);
      return `(${ps.join(', ')}) => ${rt}`;
    }

    // Check nominal class or specialized generic class
    const sym = type.symbol;
    if (sym) {
      const name = sym.name;
      if (name === 'ReadSpan') {
        const tArgs = checker.getTypeArguments(type);
        const elem = tArgs?.[0] ? tsTypeToTsfg(tArgs[0], sf, subst, depth + 1) : 'i32';
        return `ReadSpan<${elem}>`;
      }
      if (name === 'Map') {
        const tArgs = checker.getTypeArguments(type);
        const kt = tArgs?.[0] ? tsTypeToTsfg(tArgs[0], sf, subst, depth + 1) : 'string';
        const vt = tArgs?.[1] ? tsTypeToTsfg(tArgs[1], sf, subst, depth + 1) : 'f64';
        return requestMapClass(kt, vt);
      }
      if (name === 'Set') {
        const tArgs = checker.getTypeArguments(type);
        const tt = tArgs?.[0] ? tsTypeToTsfg(tArgs[0], sf, subst, depth + 1) : 'f64';
        return requestSetClass(tt);
      }
      if (genericClasses.has(name)) {
        const tArgs = checker.getTypeArguments(type);
        if (tArgs && tArgs.length > 0) {
          const concreteArgs = tArgs.map((a) => tsTypeToTsfg(a, sf, subst, depth + 1));
          return requestGenericClass(name, concreteArgs);
        }
      }
      if (sym.valueDeclaration && ts.isClassDeclaration(sym.valueDeclaration)) {
        return nsClassByDecl.get(sym.valueDeclaration) ?? name;
      }
      if (interfaceDecls.has(name)) {
        return resolveInterfaceTypeName(name, subst);
      }
    }

    // Structural object type -> synthesize closed nominal class
    const props = type.getProperties();
    if (props.length > 0) {
      const fields = [];
      for (const prop of props) {
        const propType = checker.getTypeOfSymbolAtLocation(prop, sf);
        // Skip methods on built-in prototypes
        if (propType.getCallSignatures().length > 0 && !prop.valueDeclaration) continue;
        fields.push({
          name: prop.name,
          type: tsTypeToTsfg(propType, sf, subst, depth + 1),
        });
      }
      if (fields.length > 0) {
        return getOrCreateObjectShape(fields).className;
      }
    }

    return 'f64';
  }

  function inferExprType(expr, sf, subst) {
    if (ts.isArrowFunction(expr) || ts.isFunctionExpression(expr)) {
      const sig = checker.getSignatureFromDeclaration(expr);
      const retT = typeNodeToTsfg(expr.type, sf, subst)
        ?? (sig ? tsTypeToTsfg(sig.getReturnType(), sf, subst) : 'void');
      const params = expr.parameters.map((p, idx) => {
        const pName = ts.isIdentifier(p.name) ? p.name.text : `p${idx}`;
        const pType = typeNodeToTsfg(p.type, sf, subst)
          ?? (p.initializer ? inferExprType(p.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst));
        return `${pName}: ${pType}`;
      });
      return `(${params.join(', ')}) => ${retT}`;
    }
    if (ts.isIdentifier(expr)) {
      const sym = checker.getSymbolAtLocation(expr);
      const decl = sym?.valueDeclaration;
      if (decl && (ts.isVariableDeclaration(decl) || ts.isParameter(decl) || ts.isPropertyDeclaration(decl)) && decl.type) {
        const explicit = typeNodeToTsfg(decl.type, decl.getSourceFile(), subst);
        if (explicit) return explicit;
      }
    }
    const t = checker.getTypeAtLocation(expr);
    return tsTypeToTsfg(t, sf, subst);
  }

  function getShapeForObjectType(type, sf, subst) {
    const className = tsTypeToTsfg(type, sf, subst);
    const shape = objShapesList.find((s) => s.className === className);
    return shape ?? null;
  }

  function lowerCallArguments(callNode, providedArgs, sf, callerSubst, calleeSubst, preludeStmts) {
    const sig = checker.getResolvedSignature(callNode);
    const decl = sig?.declaration;
    const declParams = decl && 'parameters' in decl ? decl.parameters : null;
    const declSf = decl ? decl.getSourceFile() : sf;
    const out = [];
    const total = declParams ? Math.max(providedArgs.length, declParams.length) : providedArgs.length;
    for (let i = 0; i < total; i++) {
      const pDecl = declParams?.[i];
      const pType = pDecl
        ? (typeNodeToTsfg(pDecl.type, declSf, calleeSubst)
          ?? (pDecl.initializer ? inferExprType(pDecl.initializer, declSf, calleeSubst) : tsTypeToTsfg(checker.getTypeAtLocation(pDecl), declSf, calleeSubst)))
        : null;
      if (i < providedArgs.length) {
        const arg = providedArgs[i];
        if (pDecl?.initializer && ts.isIdentifier(arg) && arg.text === 'undefined') {
          out.push(lowerExpr(pDecl.initializer, declSf, calleeSubst, preludeStmts, pType));
        } else {
          out.push(lowerExpr(arg, sf, callerSubst, preludeStmts, pType));
        }
      } else if (pDecl) {
        if (pDecl.initializer) {
          out.push(lowerExpr(pDecl.initializer, declSf, calleeSubst, preludeStmts, pType));
        } else if (pDecl.questionToken) {
          out.push('undefined');
        }
      }
    }
    return out;
  }

  function inferStorageType(exprNode, sf, subst) {
    let raw = exprNode;
    while (raw && ts.isParenthesizedExpression(raw)) raw = raw.expression;
    if (!raw) return null;
    if (ts.isIdentifier(raw)) {
      const sym = checker.getSymbolAtLocation(raw);
      const decl = sym?.valueDeclaration;
      if (decl && (ts.isVariableDeclaration(decl) || ts.isParameter(decl) || ts.isPropertyDeclaration(decl))) {
        if (decl.type) {
          const explicit = typeNodeToTsfg(decl.type, decl.getSourceFile(), subst);
          if (explicit) return explicit;
        }
        return tsTypeToTsfg(checker.getTypeOfSymbolAtLocation(sym, decl), decl.getSourceFile(), subst);
      }
    }
    return inferExprType(raw, sf, subst);
  }

  function boxIfNeededForNullable(code, exprNode, expectedType, sf, subst) {
    const ub = unboxNullableType(expectedType);
    if (!ub) return code;
    const bare = stripOuterParens(code);
    if (bare === 'null') return code;
    if (bare === 'undefined') return 'null';
    if (boxedOptExprs.has(code) || boxedOptExprs.has(bare) || boxedNullableTemps.has(bare) || bare.startsWith(`new ${ub.boxCls}(`)) {
      return code;
    }
    const actualT = inferStorageType(exprNode, sf, subst);
    if (actualT === ub.scalarType) {
      return `new ${ub.boxCls}(${code})`;
    }
    return code;
  }

  function lowerSimpleAssignment(leftExpr, rightExpr, sf, subst, preludeStmts) {
    const lBox = ts.isIdentifier(leftExpr) ? boxedOptExprs.get(leftExpr.text) : null;
    const lType = lBox ? `${lBox.boxCls} | null` : inferExprType(leftExpr, sf, subst);
    const l = lowerExpr(leftExpr, sf, subst, preludeStmts, lType);
    const r = boxIfNeededForNullable(lowerExpr(rightExpr, sf, subst, preludeStmts, lType), rightExpr, lType, sf, subst);
    return { l, r };
  }

  function lowerExprAsStatement(expr, sf, subst, preludeStmts) {
    if (ts.isPrefixUnaryExpression(expr) || ts.isPostfixUnaryExpression(expr)) {
      const op = ts.tokenToString(expr.operator);
      if (op === '++' || op === '--') {
        const delta = op === '++' ? '+' : '-';
        const operand = lowerExpr(expr.operand, sf, subst, preludeStmts);
        return `${operand} = ${operand} ${delta} 1;`;
      }
    }
    if (ts.isBinaryExpression(expr)) {
      const kind = expr.operatorToken.kind;
      const compoundMap = {
        [ts.SyntaxKind.PlusEqualsToken]: '+',
        [ts.SyntaxKind.MinusEqualsToken]: '-',
        [ts.SyntaxKind.AsteriskEqualsToken]: '*',
        [ts.SyntaxKind.SlashEqualsToken]: '/',
        [ts.SyntaxKind.PercentEqualsToken]: '%',
      };
      if (compoundMap[kind]) {
        const lType = inferExprType(expr.left, sf, subst);
        const l = lowerExpr(expr.left, sf, subst, preludeStmts, lType);
        const r = lowerExpr(expr.right, sf, subst, preludeStmts, lType);
        return `${l} = ${l} ${compoundMap[kind]} ${r};`;
      }
      if (kind === ts.SyntaxKind.EqualsToken) {
        if (ts.isPropertyAccessExpression(expr.left)) {
          const objType = inferExprType(expr.left.expression, sf, subst);
          const setter = classSetters.get(`${objType}.${expr.left.name.text}`);
          if (setter) {
            const obj = lowerExpr(expr.left.expression, sf, subst, preludeStmts);
            const r = lowerExpr(expr.right, sf, subst, preludeStmts);
            return `${obj}.${setter}(${r});`;
          }
        }
        const { l, r } = lowerSimpleAssignment(expr.left, expr.right, sf, subst, preludeStmts);
        return `${l} = ${r};`;
      }
    }
    return `${lowerExpr(expr, sf, subst, preludeStmts)};`;
  }

  /**
   * Lower an expression, optionally hoisting prerequisite statements into `preludeStmts`.
   */
  function lowerExpr(expr, sf, subst, preludeStmts, expectedType = null) {
    if (!expr) return 'undefined';
    if (ts.isParenthesizedExpression(expr)) {
      return `(${lowerExpr(expr.expression, sf, subst, preludeStmts, expectedType)})`;
    }
    if (ts.isNumericLiteral(expr)) {
      const ub = unboxNullableType(expectedType);
      if (ub && ub.scalarType === 'f64') return `new ${ub.boxCls}(${expr.text})`;
      return expr.text;
    }
    if (ts.isStringLiteral(expr) || ts.isNoSubstitutionTemplateLiteral(expr)) {
      const ub = unboxNullableType(expectedType);
      if (ub && ub.scalarType === 'string') return `new ${ub.boxCls}(${escapeStr(expr.text)})`;
      return escapeStr(expr.text);
    }
    if (expr.kind === ts.SyntaxKind.TrueKeyword) {
      const ub = unboxNullableType(expectedType);
      return ub && ub.scalarType === 'bool' ? `new ${ub.boxCls}(true)` : 'true';
    }
    if (expr.kind === ts.SyntaxKind.FalseKeyword) {
      const ub = unboxNullableType(expectedType);
      return ub && ub.scalarType === 'bool' ? `new ${ub.boxCls}(false)` : 'false';
    }
    if (expr.kind === ts.SyntaxKind.NullKeyword) return 'null';
    if (expr.kind === ts.SyntaxKind.ThisKeyword) return 'this';
    if (expr.kind === ts.SyntaxKind.SuperKeyword) return 'super';
    if (ts.isIdentifier(expr)) {
      if (expr.text === 'undefined' && unboxNullableType(expectedType)) return 'null';
      return expr.text;
    }

    // Template literal `a ${x} b`
    if (ts.isTemplateExpression(expr)) {
      const parts = [];
      if (expr.head.text.length > 0) parts.push(escapeStr(expr.head.text));
      for (const span of expr.templateSpans) {
        const subType = inferExprType(span.expression, sf, subst);
        const subCode = lowerExpr(span.expression, sf, subst, preludeStmts);
        if (subType === 'string') {
          parts.push(subCode);
        } else if (subType === 'bool') {
          needsHelper.boolToStr = true;
          parts.push(`__tsfg_bool_to_str(${subCode})`);
        } else {
          needsHelper.numToStr = true;
          parts.push(`__tsfg_num_to_str(${subCode})`);
        }
        if (span.literal.text.length > 0) parts.push(escapeStr(span.literal.text));
      }
      return parts.length === 0 ? '""' : parts.join(' + ');
    }

    // `as T` or `<T>expr` type assertion
    if (ts.isAsExpression(expr) || ts.isTypeAssertionExpression(expr)) {
      const targetT = typeNodeToTsfg(expr.type, sf, subst);
      const srcT = inferExprType(expr.expression, sf, subst);
      if (ts.isNumericLiteral(expr.expression) || (ts.isPrefixUnaryExpression(expr.expression) && ts.isNumericLiteral(expr.expression.operand))) {
        return lowerExpr(expr.expression, sf, subst, preludeStmts, targetT);
      }
      const inner = lowerExpr(expr.expression, sf, subst, preludeStmts, srcT);
      return coerceScalar(inner, srcT, targetT);
    }

    // Non-null assertion `expr!`
    if (ts.isNonNullExpression(expr)) {
      return `(${lowerExpr(expr.expression, sf, subst, preludeStmts, expectedType)})!`;
    }

    // `typeof expr` -> static typeof resolution + dynamic null/undefined check for nullable/optional scalars
    if (ts.isTypeOfExpression(expr)) {
      const innerT = inferExprType(expr.expression, sf, subst);
      const unwrapParens = (n) => {
        let cur = n;
        while (cur && ts.isParenthesizedExpression(cur)) cur = cur.expression;
        return cur;
      };
      const rawOp = unwrapParens(expr.expression);
      const isPureOperand = rawOp && (
        ts.isIdentifier(rawOp) ||
        ts.isNumericLiteral(rawOp) ||
        ts.isStringLiteral(rawOp) ||
        ts.isNoSubstitutionTemplateLiteral(rawOp) ||
        rawOp.kind === ts.SyntaxKind.TrueKeyword ||
        rawOp.kind === ts.SyntaxKind.FalseKeyword ||
        rawOp.kind === ts.SyntaxKind.NullKeyword
      );
      const isStmtOperand = rawOp && (
        ts.isCallExpression(rawOp) ||
        ts.isNewExpression(rawOp) ||
        ts.isPostfixUnaryExpression(rawOp) ||
        (ts.isPrefixUnaryExpression(rawOp) && (rawOp.operator === ts.SyntaxKind.PlusPlusToken || rawOp.operator === ts.SyntaxKind.MinusMinusToken)) ||
        (ts.isBinaryExpression(rawOp) && (
          rawOp.operatorToken.kind === ts.SyntaxKind.EqualsToken ||
          rawOp.operatorToken.kind === ts.SyntaxKind.PlusEqualsToken ||
          rawOp.operatorToken.kind === ts.SyntaxKind.MinusEqualsToken ||
          rawOp.operatorToken.kind === ts.SyntaxKind.AsteriskEqualsToken ||
          rawOp.operatorToken.kind === ts.SyntaxKind.SlashEqualsToken ||
          rawOp.operatorToken.kind === ts.SyntaxKind.PercentEqualsToken
        ))
      );
      const emitSideEffectsForStatic = () => {
        if (isPureOperand) return;
        if (innerT === 'void' || isStmtOperand) {
          preludeStmts.push(lowerExprAsStatement(rawOp, sf, subst, preludeStmts));
        } else {
          const code = lowerExpr(expr.expression, sf, subst, preludeStmts, innerT);
          const disc = fresh('todisc');
          preludeStmts.push(`const ${disc}: ${innerT} = ${code};`);
        }
      };
      const staticTypeof = isTopLevelFunctionType(innerT) ? '"function"'
        : (INT_SCALARS.has(innerT) || FLOAT_SCALARS.has(innerT)) ? '"number"'
        : innerT === 'string' ? '"string"'
        : innerT === 'bool' ? '"boolean"'
        : (innerT === 'undefined' || innerT === 'void') ? '"undefined"'
        : null;
      if (staticTypeof) {
        emitSideEffectsForStatic();
        return staticTypeof;
      }
      const innerCode = lowerExpr(expr.expression, sf, subst, preludeStmts, innerT);
      const boxedOpt = boxedOptExprs.get(innerCode) ?? boxedOptExprs.get(stripOuterParens(innerCode));
      if (boxedOpt) {
        const spec = SCALAR_BOX_SPECS[boxedOpt.scalarType];
        if (spec) {
          needsHelper[spec.helperKey] = true;
          return `${spec.typeofOptFn}(${innerCode})`;
        }
      }
      const ub = unboxNullableType(innerT);
      if (ub) {
        needsHelper[ub.spec.helperKey] = true;
        return `${ub.spec.typeofFn}(${innerCode})`;
      }
      const uParts = splitTopLevelUnion(innerT);
      if (uParts.length >= 2 && uParts.includes('undefined')) {
        const nonUndef = uParts.filter((p) => p !== 'undefined').map((p) => stripOuterParens(p));
        const typeofCategory = (part) => {
          if (INT_SCALARS.has(part) || FLOAT_SCALARS.has(part)) return 'number';
          if (part === 'string') return 'string';
          if (part === 'bool') return 'boolean';
          if (isTopLevelFunctionType(part)) return 'function';
          return 'object';
        };
        const cats = [...new Set(nonUndef.map(typeofCategory))];
        if (cats.length === 1) {
          const tmpV = fresh('tov');
          const outV = fresh('tor');
          preludeStmts.push(`const ${tmpV}: ${innerT} = ${innerCode};`);
          preludeStmts.push(`let ${outV}: string = "undefined";`);
          preludeStmts.push(`if (${tmpV} !== undefined) { ${outV} = "${cats[0]}"; }`);
          return outV;
        }
      }
      if (!isPureOperand) {
        const disc = fresh('todisc');
        preludeStmts.push(`const ${disc}: ${innerT} = ${innerCode};`);
      }
      return '"object"';
    }

    // `void expr`
    if (ts.isVoidExpression(expr)) {
      const inner = lowerExpr(expr.expression, sf, subst, preludeStmts);
      preludeStmts.push(`${inner};`);
      return 'undefined';
    }

    // Ternary `cond ? a : b` -> hoist initialized temp local
    if (ts.isConditionalExpression(expr)) {
      const resType = expectedType ?? inferExprType(expr, sf, subst);
      const tmp = fresh('tern');
      const condCode = lowerExpr(expr.condition, sf, subst, preludeStmts, 'bool');
      let thenPre = [];
      let thenRaw = lowerExpr(expr.whenTrue, sf, subst, thenPre, resType);
      let elsePre = [];
      let elseRaw = lowerExpr(expr.whenFalse, sf, subst, elsePre, resType);
      const thenBox = boxedOptExprs.get(thenRaw) ?? boxedOptExprs.get(stripOuterParens(thenRaw));
      const elseBox = boxedOptExprs.get(elseRaw) ?? boxedOptExprs.get(stripOuterParens(elseRaw));
      const optBox = thenBox ?? elseBox;
      const promotedBox = Boolean(optBox && !unboxNullableType(resType));
      const effResType = promotedBox ? `${optBox.boxCls} | null` : resType;
      if (promotedBox) {
        if (!thenBox) {
          thenPre = [];
          thenRaw = lowerExpr(expr.whenTrue, sf, subst, thenPre, effResType);
        }
        if (!elseBox) {
          elsePre = [];
          elseRaw = lowerExpr(expr.whenFalse, sf, subst, elsePre, effResType);
        }
      }
      const thenVal = boxIfNeededForNullable(thenRaw, expr.whenTrue, effResType, sf, subst);
      const elseVal = boxIfNeededForNullable(elseRaw, expr.whenFalse, effResType, sf, subst);
      const def = defaultInitializerForType(effResType);
      preludeStmts.push(`let ${tmp}: ${def.type} = ${def.init};`);
      preludeStmts.push(`if (${condCode}) {\n${thenPre.join('\n')}\n${tmp} = ${thenVal};\n} else {\n${elsePre.join('\n')}\n${tmp} = ${elseVal};\n}`);
      if (optBox) boxedOptExprs.set(tmp, optBox);
      if (unboxNullableType(effResType)) boxedNullableTemps.add(tmp);
      return def.needsNonNull ? `(${tmp})!` : tmp;
    }

    // Arrow function / Function expression -> hoist local `function __fn(...)`
    if (ts.isArrowFunction(expr) || ts.isFunctionExpression(expr)) {
      const fnName = (ts.isFunctionExpression(expr) && expr.name) ? expr.name.text : fresh('fn');
      const sig = checker.getSignatureFromDeclaration(expr);
      const retT = typeNodeToTsfg(expr.type, sf, subst)
        ?? (sig ? tsTypeToTsfg(sig.getReturnType(), sf, subst) : 'void');
      const shadowed = [];
      if (ts.isFunctionExpression(expr) && expr.name) shadowed.push(expr.name.text);
      const params = expr.parameters.map((p, idx) => {
        const pName = ts.isIdentifier(p.name) ? p.name.text : `p${idx}`;
        shadowed.push(pName);
        const pType = typeNodeToTsfg(p.type, sf, subst)
          ?? (p.initializer ? inferExprType(p.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst));
        return `${pName}: ${pType}`;
      });
      const bodyCode = withBoxedOptScope(shadowed, () => {
        if (ts.isBlock(expr.body)) {
          return lowerBlockStatements(expr.body.statements, sf, subst, null);
        }
        const bPre = [];
        const bVal = lowerExpr(expr.body, sf, subst, bPre, retT);
        return retT === 'void'
          ? [...bPre, `${bVal};`].join('\n')
          : [...bPre, `return ${bVal};`].join('\n');
      });
      preludeStmts.push(`function ${fnName}(${params.join(', ')}): ${retT} {\n${bodyCode}\n}`);
      return fnName;
    }

    // Property access: enum constant folding, namespace members, static class fields, getters, or normal field access
    if (ts.isPropertyAccessExpression(expr)) {
      const fullPath = expr.getText(sf);
      if (nsMembers.has(fullPath)) {
        return nsMembers.get(fullPath).mangledName;
      }
      const lhsText = expr.expression.getText(sf);
      const nsEnum = enumInfoByName.get(lhsText);
      if (nsEnum && nsEnum.members.has(expr.name.text)) {
        const val = nsEnum.members.get(expr.name.text);
        return typeof val === 'string' ? escapeStr(val) : String(val);
      }
      if (ts.isIdentifier(expr.expression)) {
        const staticKey = `${expr.expression.text}.${expr.name.text}`;
        if (staticMembers.has(staticKey)) {
          return staticMembers.get(staticKey).mangledName;
        }
      }
      const objType = inferExprType(expr.expression, sf, subst);
      const obj = lowerExpr(expr.expression, sf, subst, preludeStmts);
      const propName = expr.name.text;
      // Optional chaining `obj?.prop`
      if (expr.questionDotToken) {
        if (objType === 'null' || objType === 'undefined') {
          return 'undefined';
        }
        const tmpObj = fresh('opt');
        const resT = expectedType ?? inferExprType(expr, sf, subst);
        const baseObjType = objType.replace(/\s*\|\s*(?:undefined|null)/g, '').replace(/(?:undefined|null)\s*\|\s*/g, '').trim();
        const getter = classGetters.get(`${baseObjType}.${propName}`);
        const readExpr = getter ? `${tmpObj}.${getter}()` : `${tmpObj}.${propName}`;
        const cond = nonNullishCondition(tmpObj, objType);
        preludeStmts.push(`const ${tmpObj}: ${objType} = ${obj};`);
        if (!cond) {
          return readExpr;
        }
        const resVar = fresh('optv');
        if (resT.includes('undefined')) {
          preludeStmts.push(`let ${resVar}: ${resT} = undefined;`);
          preludeStmts.push(`if (${cond}) { ${resVar} = ${readExpr}; }`);
          return resVar;
        }
        const def = defaultInitializerForType(resT);
        preludeStmts.push(`let ${resVar}: ${def.type} = ${def.init};`);
        preludeStmts.push(`if (${cond}) { ${resVar} = ${readExpr}; }`);
        return def.needsNonNull ? `(${resVar})!` : resVar;
      }
      if (propName === 'size' && objType.startsWith('__TsfgMap_')) {
        needsHelper.u32ToF64 = true;
        return `__tsfg_u32_to_f64(${obj}.entries.length)`;
      }
      if (propName === 'size' && objType.startsWith('__TsfgSet_')) {
        needsHelper.u32ToF64 = true;
        return `__tsfg_u32_to_f64(${obj}.items.length)`;
      }
      const getter = classGetters.get(`${objType}.${propName}`);
      if (getter) {
        return `${obj}.${getter}()`;
      }
      return `${obj}.${propName}`;
    }

    // Element access `arr[idx]`
    if (ts.isElementAccessExpression(expr)) {
      const objType = inferExprType(expr.expression, sf, subst);
      const obj = lowerExpr(expr.expression, sf, subst, preludeStmts);
      const idx = lowerExpr(expr.argumentExpression, sf, subst, preludeStmts, 'i32');
      if (objType === 'Array<__TsfgBox_f64>') {
        return `${obj}[${idx}].v`;
      }
      return `${obj}[${idx}]`;
    }

    // Array literal `[a, b, c]` (including spread `[...a, x]`)
    if (ts.isArrayLiteralExpression(expr)) {
      const arrType = expectedType?.startsWith('Array<') ? expectedType : inferExprType(expr, sf, subst);
      const isF64Boxed = arrType === 'Array<__TsfgBox_f64>';
      const elemExpected = arrType.startsWith('Array<') ? arrType.slice(6, -1) : 'f64';
      const hasSpread = expr.elements.some((el) => ts.isSpreadElement(el));
      if (!hasSpread) {
        const elems = expr.elements.map((el) => {
          const code = lowerExpr(el, sf, subst, preludeStmts, isF64Boxed ? 'f64' : elemExpected);
          return isF64Boxed ? `new __TsfgBox_f64(${code})` : code;
        });
        return `[${elems.join(', ')}]`;
      }
      const outVar = fresh('arrsp');
      preludeStmts.push(`const ${outVar}: ${arrType} = [];`);
      for (const el of expr.elements) {
        if (ts.isSpreadElement(el)) {
          const srcCode = lowerExpr(el.expression, sf, subst, preludeStmts, arrType);
          const srcVar = fresh('spsrc');
          preludeStmts.push(`const ${srcVar}: ${arrType} = ${srcCode};`);
          emitArrayCopyLoop(preludeStmts, outVar, srcVar, isF64Boxed);
        } else {
          const code = lowerExpr(el, sf, subst, preludeStmts, isF64Boxed ? 'f64' : elemExpected);
          const wrapped = isF64Boxed ? `new __TsfgBox_f64(${code})` : code;
          preludeStmts.push(`${outVar}[${outVar}.length] = ${wrapped};`);
        }
      }
      return outVar;
    }

    // Object literal `{ x: 1, ...base, y }` -> `new __TsfgObj_N(...)`
    if (ts.isObjectLiteralExpression(expr)) {
      const propValues = new Map();
      const inferredFields = [];
      for (const prop of expr.properties) {
        if (ts.isPropertyAssignment(prop)) {
          const pName = ts.isIdentifier(prop.name) || ts.isStringLiteral(prop.name) ? prop.name.text : prop.name.getText(sf);
          const pType = inferExprType(prop.initializer, sf, subst);
          inferredFields.push({ name: pName, type: pType });
          propValues.set(pName, { node: prop.initializer, type: pType });
        } else if (ts.isShorthandPropertyAssignment(prop)) {
          const pName = prop.name.text;
          const pType = inferExprType(prop.name, sf, subst);
          inferredFields.push({ name: pName, type: pType });
          propValues.set(pName, { node: prop.name, type: pType });
        } else if (ts.isSpreadAssignment(prop)) {
          const spType = checker.getTypeAtLocation(prop.expression);
          const spVar = fresh('objsp');
          const spTsfgType = tsTypeToTsfg(spType, sf, subst);
          const spCode = lowerExpr(prop.expression, sf, subst, preludeStmts, spTsfgType);
          preludeStmts.push(`const ${spVar}: ${spTsfgType} = ${spCode};`);
          for (const sym of spType.getProperties()) {
            const pType = tsTypeToTsfg(checker.getTypeOfSymbolAtLocation(sym, prop), sf, subst);
            if (!propValues.has(sym.name)) inferredFields.push({ name: sym.name, type: pType });
            propValues.set(sym.name, { directCode: `${spVar}.${sym.name}`, type: pType });
          }
        }
      }
      // Prefer expected nominal shape if it matches
      let shape = null;
      if (expectedType) {
        shape = objShapesList.find((s) => s.className === expectedType) ?? null;
      }
      if (!shape) {
        const exprType = checker.getTypeAtLocation(expr);
        shape = getShapeForObjectType(exprType, sf, subst) ?? getOrCreateObjectShape(inferredFields);
      }
      const ctorArgs = shape.fields.map((f) => {
        const entry = propValues.get(f.name);
        if (!entry) return defaultInitializerForType(f.type).init;
        if (entry.directCode !== undefined) return entry.directCode;
        return lowerExpr(entry.node, sf, subst, preludeStmts, f.type);
      });
      return `new ${shape.className}(${ctorArgs.join(', ')})`;
    }

    // `new Cls<T>(args...)` including `new Map<K, V>()` and `new Set<T>()`
    if (ts.isNewExpression(expr)) {
      let clsName = expr.expression.getText(sf);
      if (clsName === 'Map') {
        const kt = expr.typeArguments?.[0] ? (typeNodeToTsfg(expr.typeArguments[0], sf, subst) ?? 'string')
          : tsTypeToTsfg(checker.getTypeArguments(checker.getTypeAtLocation(expr))?.[0], sf, subst);
        const vt = expr.typeArguments?.[1] ? (typeNodeToTsfg(expr.typeArguments[1], sf, subst) ?? 'f64')
          : tsTypeToTsfg(checker.getTypeArguments(checker.getTypeAtLocation(expr))?.[1], sf, subst);
        return `new ${requestMapClass(kt, vt)}()`;
      }
      if (clsName === 'Set') {
        const tt = expr.typeArguments?.[0] ? (typeNodeToTsfg(expr.typeArguments[0], sf, subst) ?? 'f64')
          : tsTypeToTsfg(checker.getTypeArguments(checker.getTypeAtLocation(expr))?.[0], sf, subst);
        return `new ${requestSetClass(tt)}()`;
      }
      if (nsMembers.has(clsName) && nsMembers.get(clsName).kind === 'class') {
        clsName = nsMembers.get(clsName).mangledName;
      }
      let ctorSubst = subst;
      if (genericClasses.has(clsName)) {
        let concreteArgs;
        if (expr.typeArguments?.length) {
          concreteArgs = expr.typeArguments.map((ta) => typeNodeToTsfg(ta, sf, subst) ?? 'f64');
        } else {
          const instType = checker.getTypeAtLocation(expr);
          const tArgs = checker.getTypeArguments(instType);
          concreteArgs = (tArgs ?? []).map((a) => tsTypeToTsfg(a, sf, subst));
        }
        clsName = requestGenericClass(clsName, concreteArgs);
        const tpl = genericClasses.get(expr.expression.getText(sf));
        if (tpl) {
          ctorSubst = new Map();
          tpl.decl.typeParameters.forEach((tp, idx) => ctorSubst.set(tp.name.text, concreteArgs[idx] ?? 'f64'));
        }
      }
      const args = lowerCallArguments(expr, expr.arguments ?? [], sf, subst, ctorSubst, preludeStmts);
      return `new ${clsName}(${args.join(', ')})`;
    }

    // Function / method call (including generic monomorphization, default-arg filling, console, Array HOFs, and Math.* helpers)
    if (ts.isCallExpression(expr)) {
      // `console.log(...)` / `warn` / `error` -> evaluate side-effects, return undefined
      if (ts.isPropertyAccessExpression(expr.expression) && ts.isIdentifier(expr.expression.expression) && expr.expression.expression.text === 'console') {
        for (const a of expr.arguments) {
          const val = lowerExpr(a, sf, subst, preludeStmts);
          if (ts.isCallExpression(a) || ts.isBinaryExpression(a) || ts.isPostfixUnaryExpression(a) || ts.isPrefixUnaryExpression(a)) {
            preludeStmts.push(`${val};`);
          }
        }
        return 'undefined';
      }

      // Pure `Array` & `String` stdlib methods (only infer receiver type when method name matches!)
      if (ts.isPropertyAccessExpression(expr.expression)) {
        const method = expr.expression.name.text;
        const isArrayMethod =
          method === 'every' || method === 'some' || method === 'forEach' || method === 'indexOf' ||
          method === 'includes' || method === 'push' || method === 'pop' || method === 'map' ||
          method === 'filter' || method === 'reduce' || method === 'find' || method === 'slice' ||
          method === 'concat' || method === 'reverse';
        const isStringMethod = method === 'repeat';
        if (isStringMethod || isArrayMethod) {
        const recvType = inferExprType(expr.expression.expression, sf, subst);

        // `str.repeat(n)`
        if (recvType === 'string' && method === 'repeat' && expr.arguments.length >= 1) {
          const sVar = fresh('srep');
          const nVar = fresh('nrep');
          const outVar = fresh('orep');
          const iVar = fresh('irep');
          const sCode = lowerExpr(expr.expression.expression, sf, subst, preludeStmts, 'string');
          const nCode = lowerExpr(expr.arguments[0], sf, subst, preludeStmts, 'f64');
          preludeStmts.push(`const ${sVar}: string = ${sCode};`);
          preludeStmts.push(`const ${nVar}: f64 = ${nCode};`);
          preludeStmts.push(`let ${outVar}: string = "";`);
          preludeStmts.push(`let ${iVar}: f64 = 0;`);
          preludeStmts.push(`while (${iVar} < ${nVar}) { ${outVar} = ${outVar} + ${sVar}; ${iVar} = ${iVar} + 1; }`);
          return outVar;
        }

        if (recvType.startsWith('Array<') && isArrayMethod) {
          const arrVar = fresh('arr');
          const arrCode = lowerExpr(expr.expression.expression, sf, subst, preludeStmts, recvType);
          const isF64Boxed = recvType === 'Array<__TsfgBox_f64>';
          const elemType = isF64Boxed ? 'f64' : recvType.slice(6, -1);
          const wrapElem = (code) => (isF64Boxed ? `new __TsfgBox_f64(${code})` : code);
          const idxVar = fresh('ai');
          const elemRead = isF64Boxed ? `${arrVar}[${idxVar}].v` : `${arrVar}[${idxVar}]`;
          preludeStmts.push(`const ${arrVar}: ${recvType} = ${arrCode};`);

          if (method === 'push') {
            for (const a of expr.arguments) {
              const vCode = lowerExpr(a, sf, subst, preludeStmts, elemType);
              preludeStmts.push(`${arrVar}[${arrVar}.length] = ${wrapElem(vCode)};`);
            }
            needsHelper.u32ToF64 = true;
            return `__tsfg_u32_to_f64(${arrVar}.length)`;
          }
          if (method === 'pop') {
            const resVar = fresh('popv');
            const boxCls = scalarBoxClass(elemType);
            if (boxCls) {
              preludeStmts.push(`let ${resVar}: ${boxCls} | null = null;`);
              preludeStmts.push(`if (${arrVar}.length > 0) { const __last: u32 = ${arrVar}.length - 1; ${resVar} = new ${boxCls}(${isF64Boxed ? `${arrVar}[__last].v` : `${arrVar}[__last]`}); ${arrVar}.length = __last; }`);
              boxedOptExprs.set(resVar, { boxCls, scalarType: elemType });
            } else {
              preludeStmts.push(`let ${resVar}: ${elemType} | undefined = undefined;`);
              preludeStmts.push(`if (${arrVar}.length > 0) { const __last: u32 = ${arrVar}.length - 1; ${resVar} = ${arrVar}[__last]; ${arrVar}.length = __last; }`);
            }
            return resVar;
          }
          if (method === 'map') {
            const outArrType = expectedType?.startsWith('Array<') ? expectedType : inferExprType(expr, sf, subst);
            const outF64Boxed = outArrType === 'Array<__TsfgBox_f64>';
            const outElemType = outF64Boxed ? 'f64' : (outArrType.startsWith('Array<') ? outArrType.slice(6, -1) : elemType);
            const outVar = fresh('amap');
            const cbArg = expr.arguments[0];
            preludeStmts.push(`const ${outVar}: ${outArrType} = [];`);
            preludeStmts.push(`let ${idxVar}: u32 = 0;`);
            if (cbArg && ts.isArrowFunction(cbArg) && !ts.isBlock(cbArg.body) && cbArg.parameters.length >= 1 && ts.isIdentifier(cbArg.parameters[0].name)) {
              const pName = cbArg.parameters[0].name.text;
              const bPre = [];
              const mapped = withBoxedOptScope([pName], () => lowerExpr(cbArg.body, sf, subst, bPre, outElemType));
              const wrapped = outF64Boxed ? `new __TsfgBox_f64(${mapped})` : mapped;
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\nconst ${pName}: ${elemType} = ${elemRead};\n${bPre.join('\n')}\n${outVar}[${outVar}.length] = ${wrapped};\n${idxVar} = ${idxVar} + 1;\n}`);
            } else {
              const fnVar = fresh('cb');
              const fnCode = lowerExpr(cbArg, sf, subst, preludeStmts);
              const callExpr = `${fnVar}(${elemRead})`;
              const wrapped = outF64Boxed ? `new __TsfgBox_f64(${callExpr})` : callExpr;
              preludeStmts.push(`const ${fnVar}: (x: ${elemType}) => ${outElemType} = ${fnCode};`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\n${outVar}[${outVar}.length] = ${wrapped};\n${idxVar} = ${idxVar} + 1;\n}`);
            }
            return outVar;
          }
          if (method === 'filter') {
            const outVar = fresh('aflt');
            const cbArg = expr.arguments[0];
            const copyElem = isF64Boxed ? `new __TsfgBox_f64(${arrVar}[${idxVar}].v)` : `${arrVar}[${idxVar}]`;
            preludeStmts.push(`const ${outVar}: ${recvType} = [];`);
            preludeStmts.push(`let ${idxVar}: u32 = 0;`);
            if (cbArg && ts.isArrowFunction(cbArg) && !ts.isBlock(cbArg.body) && cbArg.parameters.length >= 1 && ts.isIdentifier(cbArg.parameters[0].name)) {
              const pName = cbArg.parameters[0].name.text;
              const bPre = [];
              const condCode = withBoxedOptScope([pName], () => lowerExpr(cbArg.body, sf, subst, bPre, 'bool'));
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\nconst ${pName}: ${elemType} = ${elemRead};\n${bPre.join('\n')}\nif (${condCode}) { ${outVar}[${outVar}.length] = ${copyElem}; }\n${idxVar} = ${idxVar} + 1;\n}`);
            } else {
              const fnVar = fresh('cb');
              const fnCode = lowerExpr(cbArg, sf, subst, preludeStmts);
              preludeStmts.push(`const ${fnVar}: (x: ${elemType}) => bool = ${fnCode};`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\nif (${fnVar}(${elemRead})) { ${outVar}[${outVar}.length] = ${copyElem}; }\n${idxVar} = ${idxVar} + 1;\n}`);
            }
            return outVar;
          }
          if (method === 'reduce' && expr.arguments.length >= 2) {
            const accType = expectedType ?? inferExprType(expr.arguments[1], sf, subst);
            const accInit = lowerExpr(expr.arguments[1], sf, subst, preludeStmts, accType);
            const accVar = fresh('ared');
            const cbArg = expr.arguments[0];
            preludeStmts.push(`let ${accVar}: ${accType} = ${accInit};`);
            preludeStmts.push(`let ${idxVar}: u32 = 0;`);
            if (cbArg && ts.isArrowFunction(cbArg) && !ts.isBlock(cbArg.body) && cbArg.parameters.length >= 2 && ts.isIdentifier(cbArg.parameters[0].name) && ts.isIdentifier(cbArg.parameters[1].name)) {
              const pAcc = cbArg.parameters[0].name.text;
              const pEl = cbArg.parameters[1].name.text;
              const bPre = [];
              const nextVal = withBoxedOptScope([pAcc, pEl], () => lowerExpr(cbArg.body, sf, subst, bPre, accType));
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\nconst ${pAcc}: ${accType} = ${accVar};\nconst ${pEl}: ${elemType} = ${elemRead};\n${bPre.join('\n')}\n${accVar} = ${nextVal};\n${idxVar} = ${idxVar} + 1;\n}`);
            } else {
              const fnVar = fresh('cb');
              const fnCode = lowerExpr(cbArg, sf, subst, preludeStmts);
              preludeStmts.push(`const ${fnVar}: (a: ${accType}, x: ${elemType}) => ${accType} = ${fnCode};`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\n${accVar} = ${fnVar}(${accVar}, ${elemRead});\n${idxVar} = ${idxVar} + 1;\n}`);
            }
            return accVar;
          }
          if (method === 'find') {
            const resVar = fresh('afnd');
            const hitVar = fresh('afhit');
            const cbArg = expr.arguments[0];
            const boxCls = scalarBoxClass(elemType);
            if (boxCls) {
              preludeStmts.push(`let ${resVar}: ${boxCls} | null = null;`);
              boxedOptExprs.set(resVar, { boxCls, scalarType: elemType });
            } else {
              preludeStmts.push(`let ${resVar}: ${elemType} | undefined = undefined;`);
            }
            preludeStmts.push(`let ${hitVar}: bool = false;`);
            preludeStmts.push(`let ${idxVar}: u32 = 0;`);
            const assignHit = (v) => (boxCls ? `${resVar} = new ${boxCls}(${v});` : `${resVar} = ${v};`);
            if (cbArg && ts.isArrowFunction(cbArg) && !ts.isBlock(cbArg.body) && cbArg.parameters.length >= 1 && ts.isIdentifier(cbArg.parameters[0].name)) {
              const pName = cbArg.parameters[0].name.text;
              const bPre = [];
              const condCode = withBoxedOptScope([pName], () => lowerExpr(cbArg.body, sf, subst, bPre, 'bool'));
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length && !${hitVar}) {\nconst ${pName}: ${elemType} = ${elemRead};\n${bPre.join('\n')}\nif (${condCode}) { ${assignHit(pName)} ${hitVar} = true; }\n${idxVar} = ${idxVar} + 1;\n}`);
            } else {
              const fnVar = fresh('cb');
              const fnCode = lowerExpr(cbArg, sf, subst, preludeStmts);
              preludeStmts.push(`const ${fnVar}: (x: ${elemType}) => bool = ${fnCode};`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length && !${hitVar}) {\nconst __cand: ${elemType} = ${elemRead};\nif (${fnVar}(__cand)) { ${assignHit('__cand')} ${hitVar} = true; }\n${idxVar} = ${idxVar} + 1;\n}`);
            }
            return resVar;
          }
          if (method === 'slice') {
            const outVar = fresh('aslc');
            const stCode = expr.arguments[0] ? lowerExpr(expr.arguments[0], sf, subst, preludeStmts, 'u32') : '0';
            const enCode = expr.arguments[1] ? lowerExpr(expr.arguments[1], sf, subst, preludeStmts, 'u32') : `${arrVar}.length`;
            preludeStmts.push(`const ${outVar}: ${recvType} = [];`);
            emitArrayCopyLoop(preludeStmts, outVar, arrVar, isF64Boxed, stCode, enCode);
            return outVar;
          }
          if (method === 'concat') {
            const outVar = fresh('acat');
            preludeStmts.push(`const ${outVar}: ${recvType} = [];`);
            emitArrayCopyLoop(preludeStmts, outVar, arrVar, isF64Boxed);
            for (const a of expr.arguments) {
              const oVar = fresh('catarg');
              const oCode = lowerExpr(a, sf, subst, preludeStmts, recvType);
              preludeStmts.push(`const ${oVar}: ${recvType} = ${oCode};`);
              emitArrayCopyLoop(preludeStmts, outVar, oVar, isF64Boxed);
            }
            return outVar;
          }
          if (method === 'reverse') {
            const loVar = fresh('rlo');
            const hiVar = fresh('rhi');
            if (isF64Boxed) {
              preludeStmts.push(`if (${arrVar}.length > 1) { let ${loVar}: u32 = 0; let ${hiVar}: u32 = ${arrVar}.length - 1; while (${loVar} < ${hiVar}) { const __tmp: f64 = ${arrVar}[${loVar}].v; ${arrVar}[${loVar}].v = ${arrVar}[${hiVar}].v; ${arrVar}[${hiVar}].v = __tmp; ${loVar} = ${loVar} + 1; ${hiVar} = ${hiVar} - 1; } }`);
            } else {
              preludeStmts.push(`if (${arrVar}.length > 1) { let ${loVar}: u32 = 0; let ${hiVar}: u32 = ${arrVar}.length - 1; while (${loVar} < ${hiVar}) { const __tmp: ${elemType} = ${arrVar}[${loVar}]; ${arrVar}[${loVar}] = ${arrVar}[${hiVar}]; ${arrVar}[${hiVar}] = __tmp; ${loVar} = ${loVar} + 1; ${hiVar} = ${hiVar} - 1; } }`);
            }
            return arrVar;
          }

          preludeStmts.push(`let ${idxVar}: u32 = 0;`);
          if (method === 'every' || method === 'some') {
            const cbArg = expr.arguments[0];
            const resVar = fresh('ares');
            const initBool = method === 'every' ? 'true' : 'false';
            const stopCond = method === 'every' ? resVar : `!${resVar}`;
            preludeStmts.push(`let ${resVar}: bool = ${initBool};`);
            if (cbArg && ts.isArrowFunction(cbArg) && !ts.isBlock(cbArg.body) && cbArg.parameters.length === 1 && ts.isIdentifier(cbArg.parameters[0].name)) {
              const pName = cbArg.parameters[0].name.text;
              const bodyPre = [];
              const condCode = withBoxedOptScope([pName], () => lowerExpr(cbArg.body, sf, subst, bodyPre, 'bool'));
              const update = method === 'every' ? `if (!(${condCode})) { ${resVar} = false; }` : `if (${condCode}) { ${resVar} = true; }`;
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length && ${stopCond}) {\nconst ${pName}: ${elemType} = ${elemRead};\n${bodyPre.join('\n')}\n${update}\n${idxVar} = ${idxVar} + 1;\n}`);
            } else {
              const fnVar = fresh('cb');
              const fnCode = lowerExpr(cbArg, sf, subst, preludeStmts);
              const update = method === 'every' ? `if (!${fnVar}(${elemRead})) { ${resVar} = false; }` : `if (${fnVar}(${elemRead})) { ${resVar} = true; }`;
              preludeStmts.push(`const ${fnVar}: (x: ${elemType}) => bool = ${fnCode};`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length && ${stopCond}) {\n${update}\n${idxVar} = ${idxVar} + 1;\n}`);
            }
            return resVar;
          }
          if (method === 'forEach') {
            const fnVar = fresh('cb');
            const fnCode = lowerExpr(expr.arguments[0], sf, subst, preludeStmts);
            preludeStmts.push(`const ${fnVar}: (x: ${elemType}) => void = ${fnCode};`);
            preludeStmts.push(`while (${idxVar} < ${arrVar}.length) {\n${fnVar}(${elemRead});\n${idxVar} = ${idxVar} + 1;\n}`);
            return 'undefined';
          }
          if (method === 'includes' || method === 'indexOf') {
            const needleVar = fresh('needle');
            const needleCode = lowerExpr(expr.arguments[0], sf, subst, preludeStmts, elemType);
            preludeStmts.push(`const ${needleVar}: ${elemType} = ${needleCode};`);
            if (method === 'includes') {
              const resVar = fresh('ainc');
              preludeStmts.push(`let ${resVar}: bool = false;`);
              preludeStmts.push(`while (${idxVar} < ${arrVar}.length && !${resVar}) {\nif (${elemRead} === ${needleVar}) { ${resVar} = true; }\n${idxVar} = ${idxVar} + 1;\n}`);
              return resVar;
            }
            const resVar = fresh('aidx');
            preludeStmts.push(`let ${resVar}: i32 = -1;`);
            preludeStmts.push(`while (${idxVar} < ${arrVar}.length && ${resVar} === -1) {\nif (${elemRead} === ${needleVar}) { ${resVar} = ${idxVar}; }\n${idxVar} = ${idxVar} + 1;\n}`);
            return resVar;
          }
        }
        }
      }

      // Pure Math.* intrinsics
      if (ts.isPropertyAccessExpression(expr.expression) && ts.isIdentifier(expr.expression.expression) && expr.expression.expression.text === 'Math') {
        const m = expr.expression.name.text;
        const rawArgs = expr.arguments.map((a) => lowerExpr(a, sf, subst, preludeStmts, 'f64'));
        if (m === 'abs' && rawArgs.length >= 1) { needsHelper.mathAbs = true; return `__tsfg_math_abs(${rawArgs[0]})`; }
        if (m === 'min' && rawArgs.length >= 2) { needsHelper.mathMin = true; return `__tsfg_math_min(${rawArgs[0]}, ${rawArgs[1]})`; }
        if (m === 'max' && rawArgs.length >= 2) { needsHelper.mathMax = true; return `__tsfg_math_max(${rawArgs[0]}, ${rawArgs[1]})`; }
        if (m === 'floor' && rawArgs.length >= 1) { needsHelper.mathFloor = true; return `__tsfg_math_floor(${rawArgs[0]})`; }
        if (m === 'ceil' && rawArgs.length >= 1) { needsHelper.mathCeil = true; return `__tsfg_math_ceil(${rawArgs[0]})`; }
        if (m === 'trunc' && rawArgs.length >= 1) { needsHelper.mathTrunc = true; return `__tsfg_math_trunc(${rawArgs[0]})`; }
        if (m === 'round' && rawArgs.length >= 1) { needsHelper.mathRound = true; return `__tsfg_math_round(${rawArgs[0]})`; }
        if (m === 'sign' && rawArgs.length >= 1) { needsHelper.mathSign = true; return `__tsfg_math_sign(${rawArgs[0]})`; }
        if (m === 'pow' && rawArgs.length >= 2) { needsHelper.powF64 = true; return `__tsfg_pow_f64(${rawArgs[0]}, ${rawArgs[1]})`; }
      }

      if (ts.isIdentifier(expr.expression) && genericFns.has(expr.expression.text)) {
        const baseName = expr.expression.text;
        const tpl = genericFns.get(baseName);
        let concreteArgs = [];
        if (expr.typeArguments?.length) {
          concreteArgs = expr.typeArguments.map((ta) => typeNodeToTsfg(ta, sf, subst) ?? 'f64');
        } else {
          const sig = checker.getResolvedSignature(expr);
          const inferredMap = new Map();
          if (sig) {
            const sigParams = sig.parameters;
            tpl.decl.parameters.forEach((p, idx) => {
              if (p.type && ts.isTypeReferenceNode(p.type)) {
                const tpName = p.type.typeName.getText(tpl.sf);
                if (tpl.decl.typeParameters.some((tp) => tp.name.text === tpName) && !inferredMap.has(tpName)) {
                  const argNode = expr.arguments[idx];
                  if (argNode) {
                    inferredMap.set(tpName, inferExprType(argNode, sf, subst));
                  } else if (sigParams[idx]) {
                    inferredMap.set(tpName, tsTypeToTsfg(checker.getTypeOfSymbolAtLocation(sigParams[idx], expr), sf, subst));
                  }
                }
              }
            });
          }
          concreteArgs = tpl.decl.typeParameters.map((tp) => inferredMap.get(tp.name.text) ?? 'f64');
        }
        const mangled = requestGenericFn(baseName, concreteArgs);
        const fnSubst = new Map();
        tpl.decl.typeParameters.forEach((tp, idx) => fnSubst.set(tp.name.text, concreteArgs[idx] ?? 'f64'));
        const args = lowerCallArguments(expr, expr.arguments, sf, subst, fnSubst, preludeStmts);
        return `${mangled}(${args.join(', ')})`;
      }

      // Static method call `Cls.method(...)`
      if (ts.isPropertyAccessExpression(expr.expression) && ts.isIdentifier(expr.expression.expression)) {
        const staticKey = `${expr.expression.expression.text}.${expr.expression.name.text}`;
        if (staticMembers.has(staticKey)) {
          const mangled = staticMembers.get(staticKey).mangledName;
          const args = lowerCallArguments(expr, expr.arguments, sf, subst, subst, preludeStmts);
          return `${mangled}(${args.join(', ')})`;
        }
      }

      // Map.get() returns `Box | null` for scalar value types
      if (ts.isPropertyAccessExpression(expr.expression) && expr.expression.name.text === 'get') {
        const recvType = inferExprType(expr.expression.expression, sf, subst);
        for (const m of mapShapes.values()) {
          if (m.className === recvType) {
            const boxCls = scalarBoxClass(m.vType);
            if (boxCls) {
              const callee = lowerExpr(expr.expression, sf, subst, preludeStmts);
              const args = lowerCallArguments(expr, expr.arguments, sf, subst, subst, preludeStmts);
              const callCode = `${callee}(${args.join(', ')})`;
              boxedOptExprs.set(callCode, { boxCls, scalarType: m.vType });
              return callCode;
            }
          }
        }
      }

      const callee = lowerExpr(expr.expression, sf, subst, preludeStmts);
      const args = lowerCallArguments(expr, expr.arguments, sf, subst, subst, preludeStmts);
      return `${callee}(${args.join(', ')})`;
    }

    // Prefix / Postfix unary expressions
    if (ts.isPrefixUnaryExpression(expr)) {
      const op = ts.tokenToString(expr.operator);
      const operand = lowerExpr(expr.operand, sf, subst, preludeStmts);
      if (op === '++' || op === '--') {
        const delta = op === '++' ? '+' : '-';
        preludeStmts.push(`${operand} = ${operand} ${delta} 1;`);
        return operand;
      }
      return `${op}${operand}`;
    }
    if (ts.isPostfixUnaryExpression(expr)) {
      const op = ts.tokenToString(expr.operator);
      const operand = lowerExpr(expr.operand, sf, subst, preludeStmts);
      const opType = inferExprType(expr.operand, sf, subst);
      const oldTmp = fresh('post');
      const delta = op === '++' ? '+' : '-';
      preludeStmts.push(`const ${oldTmp}: ${opType} = ${operand};`);
      preludeStmts.push(`${operand} = ${operand} ${delta} 1;`);
      return oldTmp;
    }

    // Binary expressions
    if (ts.isBinaryExpression(expr)) {
      const kind = expr.operatorToken.kind;
      // Comma operator `(a, b)`
      if (kind === ts.SyntaxKind.CommaToken) {
        const l = lowerExpr(expr.left, sf, subst, preludeStmts);
        preludeStmts.push(`${l};`);
        return lowerExpr(expr.right, sf, subst, preludeStmts, expectedType);
      }
      // Nullish coalescing `a ?? b`
      if (kind === ts.SyntaxKind.QuestionQuestionToken) {
        const resT = expectedType ?? inferExprType(expr, sf, subst);
        const lType = inferExprType(expr.left, sf, subst);
        const lCode = lowerExpr(expr.left, sf, subst, preludeStmts, lType);
        const boxedOpt = boxedOptExprs.get(lCode) ?? unboxNullableType(lType);
        if (!boxedOpt && (lType === 'null' || lType === 'undefined')) {
          return lowerExpr(expr.right, sf, subst, preludeStmts, resT);
        }
        const lVar = fresh('nc');
        const rPre = [];
        const rCode = lowerExpr(expr.right, sf, subst, rPre, resT);
        const def = defaultInitializerForType(resT);
        const outVar = fresh('ncv');
        if (boxedOpt) {
          if (rPre.length === 0) {
            if (boxedOpt.scalarType === 'f64') { needsHelper.f64Box = true; return `__tsfg_unbox_f64(${lCode}, ${rCode})`; }
            if (boxedOpt.scalarType === 'string') { needsHelper.strBox = true; return `__tsfg_unbox_string(${lCode}, ${rCode})`; }
            if (boxedOpt.scalarType === 'bool') { needsHelper.boolBox = true; return `__tsfg_unbox_bool(${lCode}, ${rCode})`; }
          }
          preludeStmts.push(`const ${lVar}: ${boxedOpt.boxCls} | null = ${lCode};`);
          preludeStmts.push(`let ${outVar}: ${def.type} = ${def.init};`);
          preludeStmts.push(`if (${lVar} !== null) { ${outVar} = ${lVar}.v; } else {\n${rPre.join('\n')}\n${outVar} = ${rCode};\n}`);
          return def.needsNonNull ? `(${outVar})!` : outVar;
        }
        const cond = nonNullishCondition(lVar, lType);
        if (!cond) {
          return lCode;
        }
        preludeStmts.push(`const ${lVar}: ${lType} = ${lCode};`);
        preludeStmts.push(`let ${outVar}: ${def.type} = ${def.init};`);
        preludeStmts.push(`if (${cond}) { ${outVar} = ${lVar}; } else {\n${rPre.join('\n')}\n${outVar} = ${rCode};\n}`);
        return def.needsNonNull ? `(${outVar})!` : outVar;
      }
      // Exponentiation `a ** b`
      if (kind === ts.SyntaxKind.AsteriskAsteriskToken) {
        needsHelper.powF64 = true;
        const l = lowerExpr(expr.left, sf, subst, preludeStmts, 'f64');
        const r = lowerExpr(expr.right, sf, subst, preludeStmts, 'f64');
        return `__tsfg_pow_f64(${l}, ${r})`;
      }
      // Compound assignment `+=`, `-=`, `*=`, `/=`, `%=`
      const compoundMap = {
        [ts.SyntaxKind.PlusEqualsToken]: '+',
        [ts.SyntaxKind.MinusEqualsToken]: '-',
        [ts.SyntaxKind.AsteriskEqualsToken]: '*',
        [ts.SyntaxKind.SlashEqualsToken]: '/',
        [ts.SyntaxKind.PercentEqualsToken]: '%',
      };
      if (compoundMap[kind]) {
        const lType = inferExprType(expr.left, sf, subst);
        const l = lowerExpr(expr.left, sf, subst, preludeStmts, lType);
        const r = lowerExpr(expr.right, sf, subst, preludeStmts, lType);
        return `(${l} = ${l} ${compoundMap[kind]} ${r})`;
      }
      if (kind === ts.SyntaxKind.EqualsToken) {
        const { l, r } = lowerSimpleAssignment(expr.left, expr.right, sf, subst, preludeStmts);
        return `(${l} = ${r})`;
      }
      const op = ts.tokenToString(kind);
      const l = lowerExpr(expr.left, sf, subst, preludeStmts);
      const r = lowerExpr(expr.right, sf, subst, preludeStmts);
      if (kind === ts.SyntaxKind.EqualsEqualsEqualsToken || kind === ts.SyntaxKind.ExclamationEqualsEqualsToken) {
        if ((boxedOptExprs.has(l) || boxedOptExprs.has(stripOuterParens(l))) && r === 'undefined') {
          return `(${l} ${op} null)`;
        }
        if ((boxedOptExprs.has(r) || boxedOptExprs.has(stripOuterParens(r))) && l === 'undefined') {
          return `(null ${op} ${r})`;
        }
      }
      return `(${l} ${op} ${r})`;
    }

    // Fallback: emit source text
    return expr.getText(sf);
  }

  /**
   * Lower a list of statements inside a block, properly guarding statements that follow
   * conditional `break`/`continue` in loops.
   * @param {any} loopCtx - `{ brkVar: string, contVar: string } | null`
   */
  function lowerBlockStatements(stmts, sf, subst, loopCtx) {
    return withBoxedOptScope(null, () => {
      const out = [];
      for (let i = 0; i < stmts.length; i++) {
        const s = stmts[i];
        const code = lowerStatement(s, sf, subst, loopCtx);
        if (!code) continue;
        if (loopCtx && containsBreakOrContinue(s) && i + 1 < stmts.length) {
          out.push(code);
          const rest = lowerBlockStatements(stmts.slice(i + 1), sf, subst, loopCtx);
          if (rest.trim().length > 0) {
            out.push(`if (!${loopCtx.brkVar} && !${loopCtx.contVar}) {\n${rest}\n}`);
          }
          break;
        }
        out.push(code);
      }
      return out.join('\n');
    });
  }

  function containsBreakOrContinue(node) {
    let found = false;
    const visit = (n) => {
      if (found) return;
      if (ts.isBreakStatement(n) || ts.isContinueStatement(n)) {
        found = true;
        return;
      }
      // Do not descend into inner loops/functions
      if (
        ts.isWhileStatement(n) || ts.isForStatement(n) || ts.isForOfStatement(n) ||
        ts.isDoStatement(n) || ts.isSwitchStatement(n) ||
        ts.isFunctionDeclaration(n) || ts.isArrowFunction(n) || ts.isFunctionExpression(n)
      ) {
        return;
      }
      ts.forEachChild(n, visit);
    };
    visit(node);
    return found;
  }

  function lowerStatement(stmt, sf, subst, loopCtx) {
    if (!stmt || ts.isEmptyStatement(stmt)) return '';

    // Erase type-only declarations inside blocks
    if (ts.isInterfaceDeclaration(stmt) || ts.isTypeAliasDeclaration(stmt) || ts.isEnumDeclaration(stmt)) {
      return '';
    }

    if (ts.isBlock(stmt)) {
      return `{\n${lowerBlockStatements(stmt.statements, sf, subst, loopCtx)}\n}`;
    }

    // Variable statement (`const`/`let`/`var` + destructuring)
    if (ts.isVariableStatement(stmt)) {
      const isConst = (stmt.declarationList.flags & ts.NodeFlags.Const) !== 0;
      const kw = isConst ? 'const' : 'let';
      const lines = [];
      for (const decl of stmt.declarationList.declarations) {
        const pre = [];
        if (ts.isIdentifier(decl.name)) {
          const varName = decl.name.text;
          const varType = typeNodeToTsfg(decl.type, sf, subst)
            ?? (decl.initializer ? inferExprType(decl.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(decl), sf, subst));
          if (decl.initializer) {
            const initCode = lowerExpr(decl.initializer, sf, subst, pre, varType);
            const bo = boxedOptExprs.get(initCode) ?? boxedOptExprs.get(stripOuterParens(initCode));
            if (bo) {
              boxedOptExprs.set(varName, bo);
              lines.push(...pre, `${kw} ${varName}: ${bo.boxCls} | null = ${initCode};`);
            } else {
              boxedOptExprs.delete(varName);
              lines.push(...pre, `${kw} ${varName}: ${varType} = ${initCode};`);
            }
          } else {
            boxedOptExprs.delete(varName);
            const def = defaultInitializerForType(varType);
            lines.push(`let ${varName}: ${def.type} = ${def.init};`);
          }
        } else if (ts.isObjectBindingPattern(decl.name) && decl.initializer) {
          const objType = inferExprType(decl.initializer, sf, subst);
          const tmp = fresh('destr');
          const initCode = lowerExpr(decl.initializer, sf, subst, pre, objType);
          lines.push(...pre, `const ${tmp}: ${objType} = ${initCode};`);
          for (const el of decl.name.elements) {
            if (!ts.isIdentifier(el.name)) continue;
            const localName = el.name.text;
            boxedOptExprs.delete(localName);
            const propName = el.propertyName ? el.propertyName.getText(sf) : localName;
            const elType = tsTypeToTsfg(checker.getTypeAtLocation(el.name), sf, subst);
            lines.push(`${kw} ${localName}: ${elType} = ${tmp}.${propName};`);
          }
        } else if (ts.isArrayBindingPattern(decl.name) && decl.initializer) {
          const arrType = inferExprType(decl.initializer, sf, subst);
          const tmp = fresh('adestr');
          const initCode = lowerExpr(decl.initializer, sf, subst, pre, arrType);
          lines.push(...pre, `const ${tmp}: ${arrType} = ${initCode};`);
          decl.name.elements.forEach((el, idx) => {
            if (ts.isOmittedExpression(el) || !ts.isIdentifier(el.name)) return;
            const localName = el.name.text;
            boxedOptExprs.delete(localName);
            const elType = tsTypeToTsfg(checker.getTypeAtLocation(el.name), sf, subst);
            const access = arrType === 'Array<__TsfgBox_f64>' ? `${tmp}[${idx}].v` : `${tmp}[${idx}]`;
            lines.push(`${kw} ${localName}: ${elType} = ${access};`);
          });
        }
      }
      return lines.join('\n');
    }

    // Expression statement
    if (ts.isExpressionStatement(stmt)) {
      const pre = [];
      const code = lowerExprAsStatement(stmt.expression, sf, subst, pre);
      return [...pre, code].join('\n');
    }

    // Return statement
    if (ts.isReturnStatement(stmt)) {
      if (!stmt.expression) return 'return;';
      const pre = [];
      const code = lowerExpr(stmt.expression, sf, subst, pre);
      return [...pre, `return ${code};`].join('\n');
    }

    // If statement
    if (ts.isIfStatement(stmt)) {
      const pre = [];
      const cond = lowerExpr(stmt.expression, sf, subst, pre, 'bool');
      const thenBody = ts.isBlock(stmt.thenStatement)
        ? lowerBlockStatements(stmt.thenStatement.statements, sf, subst, loopCtx)
        : lowerStatement(stmt.thenStatement, sf, subst, loopCtx);
      let res = [...pre, `if (${cond}) {\n${thenBody}\n}`].join('\n');
      if (stmt.elseStatement) {
        const elseBody = ts.isBlock(stmt.elseStatement)
          ? lowerBlockStatements(stmt.elseStatement.statements, sf, subst, loopCtx)
          : lowerStatement(stmt.elseStatement, sf, subst, loopCtx);
        res += ` else {\n${elseBody}\n}`;
      }
      return res;
    }

    // Break / Continue
    if (ts.isBreakStatement(stmt)) {
      if (loopCtx) return `${loopCtx.brkVar} = true;`;
      return '';
    }
    if (ts.isContinueStatement(stmt)) {
      if (loopCtx) return `${loopCtx.contVar} = true;`;
      return '';
    }

    // While loop
    if (ts.isWhileStatement(stmt)) {
      const needsGuard = containsBreakOrContinue(stmt.statement);
      if (!needsGuard) {
        const condPre = [];
        const cond = lowerExpr(stmt.expression, sf, subst, condPre, 'bool');
        const body = ts.isBlock(stmt.statement)
          ? lowerBlockStatements(stmt.statement.statements, sf, subst, null)
          : lowerStatement(stmt.statement, sf, subst, null);
        if (condPre.length === 0) {
          return `while (${cond}) {\n${body}\n}`;
        }
        const cVar = fresh('wcond');
        return `let ${cVar}: bool = true;\nwhile (${cVar}) {\n${condPre.join('\n')}\n${cVar} = ${cond};\nif (${cVar}) {\n${body}\n}\n}`;
      }
      const brkVar = fresh('brk');
      const contVar = fresh('cont');
      const innerCtx = { brkVar, contVar };
      const condPre = [];
      const cond = lowerExpr(stmt.expression, sf, subst, condPre, 'bool');
      const body = ts.isBlock(stmt.statement)
        ? lowerBlockStatements(stmt.statement.statements, sf, subst, innerCtx)
        : lowerStatement(stmt.statement, sf, subst, innerCtx);
      return [
        `let ${brkVar}: bool = false;`,
        `while (!${brkVar} && (${cond})) {`,
        `let ${contVar}: bool = false;`,
        body,
        `}`,
      ].join('\n');
    }

    // Do-while loop
    if (ts.isDoStatement(stmt)) {
      const needsGuard = containsBreakOrContinue(stmt.statement);
      const runVar = fresh('dorun');
      const condPre = [];
      const cond = lowerExpr(stmt.expression, sf, subst, condPre, 'bool');
      if (!needsGuard) {
        const body = ts.isBlock(stmt.statement)
          ? lowerBlockStatements(stmt.statement.statements, sf, subst, null)
          : lowerStatement(stmt.statement, sf, subst, null);
        return [
          `let ${runVar}: bool = true;`,
          `while (${runVar}) {`,
          body,
          ...condPre,
          `${runVar} = ${cond};`,
          `}`,
        ].join('\n');
      }
      const brkVar = fresh('brk');
      const contVar = fresh('cont');
      const innerCtx = { brkVar, contVar };
      const body = ts.isBlock(stmt.statement)
        ? lowerBlockStatements(stmt.statement.statements, sf, subst, innerCtx)
        : lowerStatement(stmt.statement, sf, subst, innerCtx);
      return [
        `let ${brkVar}: bool = false;`,
        `let ${runVar}: bool = true;`,
        `while (!${brkVar} && ${runVar}) {`,
        `let ${contVar}: bool = false;`,
        body,
        `if (!${brkVar}) { ${condPre.join(' ')} ${runVar} = ${cond}; }`,
        `}`,
      ].join('\n');
    }

    // For loop `for (init; cond; incr) body`
    if (ts.isForStatement(stmt)) {
      return withBoxedOptScope(null, () => {
        const initLines = [];
        if (stmt.initializer) {
          if (ts.isVariableDeclarationList(stmt.initializer)) {
            for (const decl of stmt.initializer.declarations) {
              if (ts.isIdentifier(decl.name)) {
                const vType = typeNodeToTsfg(decl.type, sf, subst)
                  ?? (decl.initializer ? inferExprType(decl.initializer, sf, subst) : 'f64');
                const pre = [];
                const initCode = decl.initializer ? lowerExpr(decl.initializer, sf, subst, pre, vType) : '0';
                const bo = boxedOptExprs.get(initCode) ?? boxedOptExprs.get(stripOuterParens(initCode));
                if (bo) {
                  boxedOptExprs.set(decl.name.text, bo);
                  initLines.push(...pre, `let ${decl.name.text}: ${bo.boxCls} | null = ${initCode};`);
                } else {
                  boxedOptExprs.delete(decl.name.text);
                  initLines.push(...pre, `let ${decl.name.text}: ${vType} = ${initCode};`);
                }
              }
            }
          } else {
            const pre = [];
            const initCode = lowerExprAsStatement(stmt.initializer, sf, subst, pre);
            initLines.push(...pre, initCode);
          }
        }
        const needsGuard = containsBreakOrContinue(stmt.statement);
        const condPre = [];
        const cond = stmt.condition ? lowerExpr(stmt.condition, sf, subst, condPre, 'bool') : 'true';
        const incrPre = [];
        const incr = stmt.incrementor ? lowerExprAsStatement(stmt.incrementor, sf, subst, incrPre) : '';
        if (!needsGuard) {
          const body = ts.isBlock(stmt.statement)
            ? lowerBlockStatements(stmt.statement.statements, sf, subst, null)
            : lowerStatement(stmt.statement, sf, subst, null);
          return [
            '{',
            ...initLines,
            `while (${cond}) {`,
            body,
            ...incrPre,
            incr,
            '}',
            '}',
          ].filter(Boolean).join('\n');
        }
        const brkVar = fresh('brk');
        const contVar = fresh('cont');
        const innerCtx = { brkVar, contVar };
        const body = ts.isBlock(stmt.statement)
          ? lowerBlockStatements(stmt.statement.statements, sf, subst, innerCtx)
          : lowerStatement(stmt.statement, sf, subst, innerCtx);
        const lines = [
          '{',
          ...initLines,
          `let ${brkVar}: bool = false;`,
          `while (!${brkVar} && (${cond})) {`,
          `let ${contVar}: bool = false;`,
          body,
          incr ? `if (!${brkVar}) {\n${incrPre.join('\n')}\n${incr}\n}` : '',
          '}',
          '}',
        ].filter(Boolean);
        return lines.join('\n');
      });
    }

    // For-of loop `for (const x of arr) body`
    if (ts.isForOfStatement(stmt)) {
      const arrPre = [];
      const arrType = inferExprType(stmt.expression, sf, subst);
      const arrCode = lowerExpr(stmt.expression, sf, subst, arrPre, arrType);
      const arrVar = fresh('forof_arr');
      const idxVar = fresh('forof_i');
      const brkVar = fresh('brk');
      const contVar = fresh('cont');
      const innerCtx = { brkVar, contVar };
      let elemVarName = fresh('item');
      let elemType = arrType === 'Array<__TsfgBox_f64>' ? 'f64'
        : arrType.startsWith('Array<') ? arrType.slice(6, -1)
        : arrType.startsWith('ReadSpan<') ? arrType.slice(9, -1)
        : 'f64';
      if (ts.isVariableDeclarationList(stmt.initializer) && stmt.initializer.declarations.length > 0) {
        const d = stmt.initializer.declarations[0];
        if (ts.isIdentifier(d.name)) elemVarName = d.name.text;
        if (d.type) elemType = typeNodeToTsfg(d.type, sf, subst) ?? elemType;
      }
      const elemRead = arrType === 'Array<__TsfgBox_f64>' ? `${arrVar}[${idxVar}].v` : `${arrVar}[${idxVar}]`;
      const needsGuard = containsBreakOrContinue(stmt.statement);
      return withBoxedOptScope([elemVarName], () => {
        if (!needsGuard) {
          const body = ts.isBlock(stmt.statement)
            ? lowerBlockStatements(stmt.statement.statements, sf, subst, null)
            : lowerStatement(stmt.statement, sf, subst, null);
          return [
            '{',
            ...arrPre,
            `const ${arrVar}: ${arrType} = ${arrCode};`,
            `let ${idxVar}: u32 = 0;`,
            `while (${idxVar} < ${arrVar}.length) {`,
            `const ${elemVarName}: ${elemType} = ${elemRead};`,
            body,
            `${idxVar} = ${idxVar} + 1;`,
            '}',
            '}',
          ].join('\n');
        }
        const body = ts.isBlock(stmt.statement)
          ? lowerBlockStatements(stmt.statement.statements, sf, subst, innerCtx)
          : lowerStatement(stmt.statement, sf, subst, innerCtx);
        return [
          '{',
          ...arrPre,
          `const ${arrVar}: ${arrType} = ${arrCode};`,
          `let ${idxVar}: u32 = 0;`,
          `let ${brkVar}: bool = false;`,
          `while (!${brkVar} && ${idxVar} < ${arrVar}.length) {`,
          `let ${contVar}: bool = false;`,
          `const ${elemVarName}: ${elemType} = ${elemRead};`,
          body,
          `if (!${brkVar}) { ${idxVar} = ${idxVar} + 1; }`,
          '}',
          '}',
        ].join('\n');
      });
    }

    // Switch statement `switch (disc) { case v: ... default: ... }`
    if (ts.isSwitchStatement(stmt)) {
      const pre = [];
      const discType = inferExprType(stmt.expression, sf, subst);
      const discCode = lowerExpr(stmt.expression, sf, subst, pre, discType);
      const discVar = fresh('sw');
      const caseClauses = stmt.caseBlock.clauses;

      // Fast path: non-fallthrough switch (every non-empty non-last clause ends in break/return/throw)
      // Emits compact `if / else if / else` chain with zero synthetic flag locals.
      const isSimpleNoFallthrough = caseClauses.every((cl, idx) => {
        if (idx === caseClauses.length - 1) return true;
        if (cl.statements.length === 0) return false;
        const last = cl.statements[cl.statements.length - 1];
        return ts.isBreakStatement(last) || ts.isReturnStatement(last) || ts.isThrowStatement(last);
      });
      if (isSimpleNoFallthrough) {
        const lines = ['{', ...pre, `const ${discVar}: ${discType} = ${discCode};`];
        let defaultClause = null;
        const cases = [];
        for (const cl of caseClauses) {
          if (ts.isCaseClause(cl)) cases.push(cl);
          else defaultClause = cl;
        }
        const chainParts = [];
        for (let idx = 0; idx < cases.length; idx++) {
          const cl = cases[idx];
          const cPre = [];
          const cVal = lowerExpr(cl.expression, sf, subst, cPre, discType);
          lines.push(...cPre);
          const stmts = cl.statements.length > 0 && ts.isBreakStatement(cl.statements[cl.statements.length - 1])
            ? cl.statements.slice(0, -1)
            : cl.statements;
          const body = lowerBlockStatements(stmts, sf, subst, loopCtx);
          const kw = idx === 0 ? 'if' : 'else if';
          chainParts.push(`${kw} (${discVar} === (${cVal})) {\n${body}\n}`);
        }
        if (defaultClause) {
          const stmts = defaultClause.statements.length > 0 && ts.isBreakStatement(defaultClause.statements[defaultClause.statements.length - 1])
            ? defaultClause.statements.slice(0, -1)
            : defaultClause.statements;
          const body = lowerBlockStatements(stmts, sf, subst, loopCtx);
          if (chainParts.length === 0) {
            chainParts.push(body);
          } else {
            chainParts.push(`else {\n${body}\n}`);
          }
        }
        lines.push(chainParts.join(' '), '}');
        return lines.join('\n');
      }

      const matchedVar = fresh('sw_hit');
      const doneVar = fresh('sw_done');
      const swCtx = { brkVar: doneVar, contVar: loopCtx ? loopCtx.contVar : fresh('sw_noop') };

      const lines = [
        '{',
        ...pre,
        `const ${discVar}: ${discType} = ${discCode};`,
        `let ${matchedVar}: bool = false;`,
        `let ${doneVar}: bool = false;`,
      ];

      // Determine whether any case matches before running default
      const nonDefaultChecks = [];
      for (const cl of caseClauses) {
        if (ts.isCaseClause(cl)) {
          const cPre = [];
          const cVal = lowerExpr(cl.expression, sf, subst, cPre, discType);
          nonDefaultChecks.push({ cPre, cVal });
        }
      }
      const anyCaseHitVar = fresh('sw_any');
      if (nonDefaultChecks.length > 0) {
        for (const chk of nonDefaultChecks) lines.push(...chk.cPre);
        lines.push(`const ${anyCaseHitVar}: bool = ${nonDefaultChecks.map((c) => `(${discVar} === (${c.cVal}))`).join(' || ')};`);
      } else {
        lines.push(`const ${anyCaseHitVar}: bool = false;`);
      }

      for (const cl of caseClauses) {
        if (ts.isCaseClause(cl)) {
          const cPre = [];
          const cVal = lowerExpr(cl.expression, sf, subst, cPre, discType);
          const body = lowerBlockStatements(cl.statements, sf, subst, swCtx);
          lines.push(...cPre);
          lines.push(`if (!${doneVar} && (${matchedVar} || ${discVar} === (${cVal}))) { ${matchedVar} = true;\n${body}\n}`);
        } else {
          const body = lowerBlockStatements(cl.statements, sf, subst, swCtx);
          lines.push(`if (!${doneVar} && (${matchedVar} || !${anyCaseHitVar})) { ${matchedVar} = true;\n${body}\n}`);
        }
      }
      lines.push('}');
      return lines.join('\n');
    }

    // Try / catch / finally
    if (ts.isTryStatement(stmt)) {
      const tryBody = lowerBlockStatements(stmt.tryBlock.statements, sf, subst, loopCtx);
      let code = `try {\n${tryBody}\n}`;
      if (stmt.catchClause) {
        const catchVar = stmt.catchClause.variableDeclaration?.name?.getText(sf) ?? fresh('err');
        const catchBody = withBoxedOptScope([catchVar], () =>
          lowerBlockStatements(stmt.catchClause.block.statements, sf, subst, loopCtx),
        );
        code += ` catch (${catchVar}) {\n${catchBody}\n}`;
      }
      if (stmt.finallyBlock) {
        const finBody = lowerBlockStatements(stmt.finallyBlock.statements, sf, subst, loopCtx);
        code += ` finally {\n${finBody}\n}`;
      }
      return code;
    }

    // Throw statement
    if (ts.isThrowStatement(stmt)) {
      const pre = [];
      const val = lowerExpr(stmt.expression, sf, subst, pre);
      return [...pre, `throw ${val};`].join('\n');
    }

    // Local function declaration
    if (ts.isFunctionDeclaration(stmt) && stmt.body && stmt.name) {
      if (stmt.typeParameters?.length) return ''; // generic template erased
      return lowerFunctionDecl(stmt, sf, subst, stmt.name.text, false);
    }

    return '';
  }

  function lowerFunctionDecl(decl, sf, subst, emitName, isExported) {
    const sig = checker.getSignatureFromDeclaration(decl);
    const retType = typeNodeToTsfg(decl.type, sf, subst)
      ?? (sig ? tsTypeToTsfg(sig.getReturnType(), sf, subst) : 'void');

    const shadowed = [];
    const params = [];
    for (const p of decl.parameters) {
      const pName = ts.isIdentifier(p.name) ? p.name.text : fresh('param');
      shadowed.push(pName);
      let pType = typeNodeToTsfg(p.type, sf, subst)
        ?? (p.initializer ? inferExprType(p.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst));
      if (p.questionToken && !p.initializer && !pType.includes('undefined')) {
        pType = `${pType} | undefined`;
      }
      params.push(`${pName}: ${pType}`);
    }

    const bodyCode = withBoxedOptScope(shadowed, () => lowerBlockStatements(decl.body.statements, sf, subst, null));
    const expPrefix = isExported ? 'export ' : '';
    return `${expPrefix}function ${emitName}(${params.join(', ')}): ${retType} {\n${bodyCode}\n}`;
  }

  function lowerClassDecl(decl, sf, subst, emitName, isExported, staticTopLevelDecls) {
    const decorators = [];
    if (decl.modifiers) {
      for (const m of decl.modifiers) {
        if (ts.isDecorator(m)) {
          const dText = m.getText(sf);
          if (/@(?:value|tsfgValue)\b/.test(dText)) decorators.push('@tsfgValue');
          else if (/@(?:component|tsfgComponent)\b/.test(dText)) decorators.push('@tsfgComponent');
        }
      }
    }

    let extendsClause = '';
    if (decl.heritageClauses) {
      for (const hc of decl.heritageClauses) {
        if (hc.token === ts.SyntaxKind.ExtendsKeyword && hc.types.length > 0) {
          const baseExpr = hc.types[0];
          let baseName = baseExpr.expression.getText(sf);
          if (genericClasses.has(baseName) && baseExpr.typeArguments?.length) {
            const args = baseExpr.typeArguments.map((ta) => typeNodeToTsfg(ta, sf, subst) ?? 'f64');
            baseName = requestGenericClass(baseName, args);
          }
          extendsClause = ` extends ${baseName}`;
        }
      }
    }

    const memberLines = [];
    for (const mem of decl.members) {
      if (ts.isSemicolonClassElement(mem)) continue; // strip empty `;` class elements
      const isStatic = mem.modifiers?.some((m) => m.kind === ts.SyntaxKind.StaticKeyword);

      if (ts.isPropertyDeclaration(mem) && mem.name) {
        const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
        const mType = typeNodeToTsfg(mem.type, sf, subst)
          ?? (mem.initializer ? inferExprType(mem.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(mem), sf, subst));
        if (isStatic) {
          const pre = [];
          const init = mem.initializer ? lowerExpr(mem.initializer, sf, subst, pre, mType) : '0';
          staticTopLevelDecls.push(...pre, `let __tsfg_static_${emitName}_${mName}: ${mType} = ${init};`);
          continue;
        }
        const access = mem.modifiers?.find((m) =>
          m.kind === ts.SyntaxKind.PublicKeyword || m.kind === ts.SyntaxKind.PrivateKeyword || m.kind === ts.SyntaxKind.ProtectedKeyword
        );
        const isReadonly = mem.modifiers?.some((m) => m.kind === ts.SyntaxKind.ReadonlyKeyword);
        const prefix = [access ? ts.tokenToString(access.kind) : '', isReadonly ? 'readonly' : ''].filter(Boolean).join(' ');
        if (mem.initializer) {
          const pre = [];
          const init = lowerExpr(mem.initializer, sf, subst, pre, mType);
          memberLines.push(`${prefix ? prefix + ' ' : ''}${mName}: ${mType} = ${init};`);
        } else {
          const def = defaultInitializerForType(mType);
          if (!def.needsNonNull) {
            memberLines.push(`${prefix ? prefix + ' ' : ''}${mName}: ${def.type} = ${def.init};`);
          } else {
            memberLines.push(`${prefix ? prefix + ' ' : ''}${mName}: ${mType};`);
          }
        }
      } else if (ts.isConstructorDeclaration(mem) && mem.body) {
        const ctorParams = [];
        const ctorParamNames = [];
        for (const p of mem.parameters) {
          const pName = ts.isIdentifier(p.name) ? p.name.text : fresh('cp');
          ctorParamNames.push(pName);
          const pType = typeNodeToTsfg(p.type, sf, subst)
            ?? (p.initializer ? inferExprType(p.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst));
          const pMods = (p.modifiers ?? [])
            .filter((m) =>
              m.kind === ts.SyntaxKind.PublicKeyword ||
              m.kind === ts.SyntaxKind.PrivateKeyword ||
              m.kind === ts.SyntaxKind.ProtectedKeyword ||
              m.kind === ts.SyntaxKind.ReadonlyKeyword
            )
            .map((m) => ts.tokenToString(m.kind))
            .join(' ');
          const effType = (p.questionToken && !p.initializer && !pType.includes('undefined')) ? `${pType} | undefined` : pType;
          ctorParams.push(`${pMods ? pMods + ' ' : ''}${pName}: ${effType}`);
        }
        const body = withBoxedOptScope(ctorParamNames, () => lowerBlockStatements(mem.body.statements, sf, subst, null));
        memberLines.push(`constructor(${ctorParams.join(', ')}) {\n${body}\n}`);
      } else if (ts.isGetAccessorDeclaration(mem) && mem.body && mem.name) {
        const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
        const sig = checker.getSignatureFromDeclaration(mem);
        const retType = typeNodeToTsfg(mem.type, sf, subst)
          ?? (sig ? tsTypeToTsfg(sig.getReturnType(), sf, subst) : 'f64');
        const body = withBoxedOptScope(null, () => lowerBlockStatements(mem.body.statements, sf, subst, null));
        memberLines.push(`public __tsfg_get_${mName}(): ${retType} {\n${body}\n}`);
      } else if (ts.isSetAccessorDeclaration(mem) && mem.body && mem.name && mem.parameters.length > 0) {
        const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
        const p = mem.parameters[0];
        const pName = ts.isIdentifier(p.name) ? p.name.text : 'v';
        const pType = typeNodeToTsfg(p.type, sf, subst) ?? tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst);
        const body = withBoxedOptScope([pName], () => lowerBlockStatements(mem.body.statements, sf, subst, null));
        memberLines.push(`public __tsfg_set_${mName}(${pName}: ${pType}): void {\n${body}\n}`);
      } else if (ts.isMethodDeclaration(mem) && mem.body && mem.name) {
        const mName = ts.isIdentifier(mem.name) ? mem.name.text : mem.name.getText(sf);
        const sig = checker.getSignatureFromDeclaration(mem);
        const retType = typeNodeToTsfg(mem.type, sf, subst)
          ?? (sig ? tsTypeToTsfg(sig.getReturnType(), sf, subst) : 'void');
        const mParamNames = [];
        const mParams = mem.parameters.map((p, idx) => {
          const pName = ts.isIdentifier(p.name) ? p.name.text : `p${idx}`;
          mParamNames.push(pName);
          const pType = typeNodeToTsfg(p.type, sf, subst)
            ?? (p.initializer ? inferExprType(p.initializer, sf, subst) : tsTypeToTsfg(checker.getTypeAtLocation(p), sf, subst));
          const effType = (p.questionToken && !p.initializer && !pType.includes('undefined')) ? `${pType} | undefined` : pType;
          return `${pName}: ${effType}`;
        });
        const body = withBoxedOptScope(mParamNames, () => lowerBlockStatements(mem.body.statements, sf, subst, null));
        if (isStatic) {
          staticTopLevelDecls.push(`function __tsfg_static_${emitName}_${mName}(${mParams.join(', ')}): ${retType} {\n${body}\n}`);
        } else {
          const access = mem.modifiers?.find((m) =>
            m.kind === ts.SyntaxKind.PublicKeyword || m.kind === ts.SyntaxKind.PrivateKeyword || m.kind === ts.SyntaxKind.ProtectedKeyword
          );
          const accStr = access ? `${ts.tokenToString(access.kind)} ` : '';
          memberLines.push(`${accStr}${mName}(${mParams.join(', ')}): ${retType} {\n${body}\n}`);
        }
      }
    }

    const expPrefix = isExported ? 'export ' : '';
    const decStr = decorators.length > 0 ? decorators.join('\n') + '\n' : '';
    return `${decStr}${expPrefix}class ${emitName}${extendsClause} {\n${memberLines.join('\n')}\n}`;
  }

  // Lower each user source file
  const loweredFiles = [];
  for (const p of userPaths) {
    const sf = program.getSourceFile(p);
    if (!sf) continue;
    const declChunks = [];
    const staticTopLevelDecls = [];
    const topLevelExecStmts = [];
    const importChunks = [];
    const seenTopVars = new Set();

    function lowerTopLevelStmts(stmts, nsPrefix) {
      for (const stmt of stmts) {
        if (ts.isImportDeclaration(stmt)) {
          if (!stmt.importClause?.isTypeOnly) {
            importChunks.push(stmt.getText(sf));
          }
          continue;
        }
        // Erase ambient `declare`, `interface`, `type`, `enum`, empty `;`
        if (
          stmt.modifiers?.some((m) => m.kind === ts.SyntaxKind.DeclareKeyword) ||
          ts.isInterfaceDeclaration(stmt) ||
          ts.isTypeAliasDeclaration(stmt) ||
          ts.isEnumDeclaration(stmt) ||
          ts.isEmptyStatement(stmt)
        ) {
          continue;
        }

        // Flatten non-ambient `namespace` / `module` declarations
        if (ts.isModuleDeclaration(stmt) && stmt.body && ts.isIdentifier(stmt.name)) {
          let curPrefix = nsPrefix ? `${nsPrefix}.${stmt.name.text}` : stmt.name.text;
          let body = stmt.body;
          while (ts.isModuleDeclaration(body) && ts.isIdentifier(body.name) && body.body) {
            curPrefix = `${curPrefix}.${body.name.text}`;
            body = body.body;
          }
          if (ts.isModuleBlock(body)) {
            lowerTopLevelStmts(body.statements, curPrefix);
          }
          continue;
        }

        const isExported = !nsPrefix && Boolean(stmt.modifiers?.some((m) => m.kind === ts.SyntaxKind.ExportKeyword));

        if (ts.isFunctionDeclaration(stmt)) {
          if (!stmt.body || !stmt.name) continue;
          if (stmt.typeParameters?.length) continue;
          const emitName = nsPrefix ? `__tsfg_ns_${sanitizeTypeId(`${nsPrefix}.${stmt.name.text}`)}` : stmt.name.text;
          declChunks.push(lowerFunctionDecl(stmt, sf, null, emitName, isExported));
          continue;
        }

        if (ts.isClassDeclaration(stmt) && stmt.name) {
          if (stmt.typeParameters?.length) continue;
          const emitName = nsPrefix ? `__tsfg_ns_${sanitizeTypeId(`${nsPrefix}.${stmt.name.text}`)}` : stmt.name.text;
          declChunks.push(lowerClassDecl(stmt, sf, null, emitName, isExported, staticTopLevelDecls));
          continue;
        }

        if (ts.isVariableStatement(stmt)) {
          const allSimpleIdent = stmt.declarationList.declarations.every((d) => ts.isIdentifier(d.name));
          if (allSimpleIdent) {
            const isConst = (stmt.declarationList.flags & ts.NodeFlags.Const) !== 0;
            const kw = isConst ? 'const' : 'let';
            for (const decl of stmt.declarationList.declarations) {
              if (!ts.isIdentifier(decl.name)) continue;
              const varName = nsPrefix ? `__tsfg_ns_${sanitizeTypeId(`${nsPrefix}.${decl.name.text}`)}` : decl.name.text;
              const varType = typeNodeToTsfg(decl.type, sf, null)
                ?? (decl.initializer ? inferExprType(decl.initializer, sf, null) : tsTypeToTsfg(checker.getTypeAtLocation(decl), sf, null));
              const pre = [];
              const initCode = decl.initializer ? lowerExpr(decl.initializer, sf, null, pre, varType) : null;
              if (seenTopVars.has(varName)) {
                if (initCode !== null) {
                  topLevelExecStmts.push(...pre, `${varName} = ${initCode};`);
                }
                continue;
              }
              seenTopVars.add(varName);
              if (pre.length === 0 && initCode !== null) {
                declChunks.push(`${isExported ? 'export ' : ''}${kw} ${varName}: ${varType} = ${initCode};`);
              } else {
                const def = defaultInitializerForType(varType);
                declChunks.push(`${isExported ? 'export ' : ''}let ${varName}: ${def.type} = ${def.init};`);
                if (initCode !== null) {
                  topLevelExecStmts.push(...pre, `${varName} = ${initCode};`);
                }
              }
            }
            continue;
          }
        }

        const execCode = lowerStatement(stmt, sf, null, null);
        if (execCode.trim().length > 0) topLevelExecStmts.push(execCode);
      }
    }

    lowerTopLevelStmts(sf.statements, '');

    // Drain monomorphization worklist (fixed-point so transitive generic calls are emitted!)
    const specClassChunks = [];
    const specFnChunks = [];
    let progress = true;
    while (progress) {
      progress = false;
      for (const entry of specializedClasses.values()) {
        if (entry.emitted) continue;
        entry.emitted = true;
        progress = true;
        specClassChunks.push(lowerClassDecl(entry.decl, entry.sf, entry.subst, entry.mangledName, false, staticTopLevelDecls));
      }
      for (const entry of specializedFns.values()) {
        if (entry.emitted) continue;
        entry.emitted = true;
        progress = true;
        specFnChunks.push(lowerFunctionDecl(entry.decl, entry.sf, entry.subst, entry.mangledName, false));
      }
    }

    // Emit synthesized object literal / interface nominal classes (into root file or first file)
    const synthChunks = [];
    if (p === (opts.rootFile ?? userPaths[0])) {
      for (const m of mapShapes.values()) {
        scalarBoxClass(m.vType);
      }
      for (const s of setShapes.values()) {
        scalarBoxSpec(s.tType);
      }
      for (const [scalarType, spec] of Object.entries(SCALAR_BOX_SPECS)) {
        if (!needsHelper[spec.helperKey]) continue;
        synthChunks.push([
          `class ${spec.boxCls} {`,
          `  v: ${scalarType} = ${spec.init};`,
          `  constructor(v: ${scalarType}) { this.v = v; }`,
          `}`,
          `function ${spec.unboxFn}(b: ${spec.boxCls} | null, fallback: ${scalarType}): ${scalarType} {`,
          `  if (b !== null) { return b.v; }`,
          `  return fallback;`,
          `}`,
          `function ${spec.typeofFn}(b: ${spec.boxCls} | null): string {`,
          `  if (b !== null) { return "${spec.typeofName}"; }`,
          `  return "object";`,
          `}`,
          `function ${spec.typeofOptFn}(b: ${spec.boxCls} | null): string {`,
          `  if (b !== null) { return "${spec.typeofName}"; }`,
          `  return "undefined";`,
          `}`,
        ].join('\n'));
      }
      for (const shape of objShapesList) {
        const fDecls = shape.fields.map((f) => {
          const def = defaultInitializerForType(f.type);
          return def.needsNonNull ? `  ${f.name}: ${f.type};` : `  ${f.name}: ${def.type} = ${def.init};`;
        }).join('\n');
        const cParams = shape.fields.map((f) => `${f.name}: ${f.type}`).join(', ');
        const cAssigns = shape.fields.map((f) => `    this.${f.name} = ${f.name};`).join('\n');
        synthChunks.push(`class ${shape.className} {\n${fDecls}\n  constructor(${cParams}) {\n${cAssigns}\n  }\n}`);
      }
      const boxSpec = (t) => {
        const spec = SCALAR_BOX_SPECS[t];
        if (spec) return { arrT: `Array<${spec.boxCls}>`, boxed: true, boxCls: spec.boxCls };
        return { arrT: canonicalArrayType(t), boxed: false, boxCls: null };
      };
      for (const m of mapShapes.values()) {
        const entryCls = `__TsfgMapEntry_${sanitizeTypeId(m.kType)}_${sanitizeTypeId(m.vType)}`;
        const vBoxCls = scalarBoxClass(m.vType);
        const getRetT = vBoxCls ? `${vBoxCls} | null` : `${m.vType} | undefined`;
        const getFound = (e) => (vBoxCls ? `new ${vBoxCls}(${e})` : e);
        const getMiss = vBoxCls ? 'null' : 'undefined';
        const kDef = defaultInitializerForType(m.kType);
        const vDef = defaultInitializerForType(m.vType);
        const kField = kDef.needsNonNull ? `  k: ${m.kType};` : `  k: ${kDef.type} = ${kDef.init};`;
        const vField = vDef.needsNonNull ? `  v: ${m.vType};` : `  v: ${vDef.type} = ${vDef.init};`;
        synthChunks.push([
          `class ${entryCls} {`,
          kField,
          vField,
          `  constructor(k: ${m.kType}, v: ${m.vType}) { this.k = k; this.v = v; }`,
          `}`,
          `class ${m.className} {`,
          `  entries: Array<${entryCls}> = [];`,
          `  public set(k: ${m.kType}, v: ${m.vType}): void {`,
          `    let i: u32 = 0;`,
          `    while (i < this.entries.length) {`,
          `      if (this.entries[i].k === k) { this.entries[i].v = v; return; }`,
          `      i = i + 1;`,
          `    }`,
          `    this.entries[this.entries.length] = new ${entryCls}(k, v);`,
          `  }`,
          `  public get(k: ${m.kType}): ${getRetT} {`,
          `    let i: u32 = 0;`,
          `    while (i < this.entries.length) {`,
          `      if (this.entries[i].k === k) { return ${getFound('this.entries[i].v')}; }`,
          `      i = i + 1;`,
          `    }`,
          `    return ${getMiss};`,
          `  }`,
          `  public has(k: ${m.kType}): bool {`,
          `    let i: u32 = 0;`,
          `    while (i < this.entries.length) {`,
          `      if (this.entries[i].k === k) { return true; }`,
          `      i = i + 1;`,
          `    }`,
          `    return false;`,
          `  }`,
          `  public delete(k: ${m.kType}): bool {`,
          `    let i: u32 = 0;`,
          `    while (i < this.entries.length) {`,
          `      if (this.entries[i].k === k) {`,
          `        const last: u32 = this.entries.length - 1;`,
          `        this.entries[i].k = this.entries[last].k;`,
          `        this.entries[i].v = this.entries[last].v;`,
          `        this.entries.length = last;`,
          `        return true;`,
          `      }`,
          `      i = i + 1;`,
          `    }`,
          `    return false;`,
          `  }`,
          `  public clear(): void { this.entries.length = 0; }`,
          `}`,
        ].join('\n'));
      }
      for (const s of setShapes.values()) {
        const ts_ = boxSpec(s.tType);
        const tRead = (i) => (ts_.boxed ? `this.items[${i}].v` : `this.items[${i}]`);
        const tWrap = (x) => (ts_.boxed ? `new ${ts_.boxCls}(${x})` : x);
        const tAssign = (i, j) => (ts_.boxed ? `this.items[${i}].v = this.items[${j}].v;` : `this.items[${i}] = this.items[${j}];`);
        synthChunks.push([
          `class ${s.className} {`,
          `  items: ${ts_.arrT} = [];`,
          `  public add(v: ${s.tType}): void {`,
          `    let i: u32 = 0;`,
          `    while (i < this.items.length) {`,
          `      if (${tRead('i')} === v) { return; }`,
          `      i = i + 1;`,
          `    }`,
          `    this.items[this.items.length] = ${tWrap('v')};`,
          `  }`,
          `  public has(v: ${s.tType}): bool {`,
          `    let i: u32 = 0;`,
          `    while (i < this.items.length) {`,
          `      if (${tRead('i')} === v) { return true; }`,
          `      i = i + 1;`,
          `    }`,
          `    return false;`,
          `  }`,
          `  public delete(v: ${s.tType}): bool {`,
          `    let i: u32 = 0;`,
          `    while (i < this.items.length) {`,
          `      if (${tRead('i')} === v) {`,
          `        const last: u32 = this.items.length - 1;`,
          `        ${tAssign('i', 'last')}`,
          `        this.items.length = last;`,
          `        return true;`,
          `      }`,
          `      i = i + 1;`,
          `    }`,
          `    return false;`,
          `  }`,
          `  public clear(): void { this.items.length = 0; }`,
          `}`,
        ].join('\n'));
      }
      if (needsHelper.boolToStr) {
        synthChunks.push('function __tsfg_bool_to_str(b: bool): string {\n  if (b) { return "true"; }\n  return "false";\n}');
      }
      if (needsHelper.numToStr) {
        synthChunks.push([
          'function __tsfg_digit_str(d: i32): string {',
          '  if (d < 5) {',
          '    if (d < 2) { if (d === 0) { return "0"; } return "1"; }',
          '    if (d === 2) { return "2"; }',
          '    if (d === 3) { return "3"; }',
          '    return "4";',
          '  }',
          '  if (d < 7) { if (d === 5) { return "5"; } return "6"; }',
          '  if (d === 7) { return "7"; }',
          '  if (d === 8) { return "8"; }',
          '  return "9";',
          '}',
          'function __tsfg_num_to_str(n: f64): string {',
          '  if (n === 0) { return "0"; }',
          '  if (n < 0) { return "-" + __tsfg_num_to_str(-n); }',
          '  let q: f64 = 0;',
          '  let r: f64 = n;',
          '  while (r >= 10) { r = r - 10; q = q + 1; }',
          '  let d: i32 = 0;',
          '  while (r >= 1) { r = r - 1; d = d + 1; }',
          '  if (q === 0) { return __tsfg_digit_str(d); }',
          '  return __tsfg_num_to_str(q) + __tsfg_digit_str(d);',
          '}',
        ].join('\n'));
      }
      if (needsHelper.f64ToI32) {
        synthChunks.push([
          'function __tsfg_f64_to_i32(x: f64): i32 {',
          '  let neg: bool = false;',
          '  let rem: f64 = x;',
          '  if (rem < 0) { neg = true; rem = -rem; }',
          '  let res: i32 = 0;',
          '  let bitF: f64 = 1073741824;',
          '  let bitI: i32 = 1073741824;',
          '  while (bitI >= 1) {',
          '    if (rem >= bitF) { rem = rem - bitF; res = res + bitI; }',
          '    bitF = bitF / 2;',
          '    bitI = bitI / 2;',
          '  }',
          '  if (neg) { return -res; }',
          '  return res;',
          '}',
        ].join('\n'));
      }
      if (needsHelper.i32ToF64) {
        synthChunks.push([
          'function __tsfg_i32_to_f64(x: i32): f64 {',
          '  let neg: bool = false;',
          '  let rem: i32 = x;',
          '  if (rem < 0) { neg = true; rem = -rem; }',
          '  let res: f64 = 0;',
          '  let bitF: f64 = 1073741824;',
          '  let bitI: i32 = 1073741824;',
          '  while (bitI >= 1) {',
          '    if (rem >= bitI) { rem = rem - bitI; res = res + bitF; }',
          '    bitF = bitF / 2;',
          '    bitI = bitI / 2;',
          '  }',
          '  if (neg) { return -res; }',
          '  return res;',
          '}',
        ].join('\n'));
      }
      if (needsHelper.u32ToF64) {
        synthChunks.push([
          'function __tsfg_u32_to_f64(x: u32): f64 {',
          '  let rem: u32 = x;',
          '  let res: f64 = 0;',
          '  let bitU: u32 = 2147483648;',
          '  let bitF: f64 = 2147483648;',
          '  while (bitU >= 1) {',
          '    if (rem >= bitU) { rem = rem - bitU; res = res + bitF; }',
          '    bitU = bitU / 2;',
          '    bitF = bitF / 2;',
          '  }',
          '  return res;',
          '}',
        ].join('\n'));
      }
      if (needsHelper.powF64) {
        synthChunks.push([
          'function __tsfg_pow_f64(base: f64, exp: f64): f64 {',
          '  let r: f64 = 1;',
          '  let b: f64 = base;',
          '  let e: f64 = exp;',
          '  const one: f64 = 1;',
          '  if (e < 0) { b = one / b; e = -e; }',
          '  while (e >= 1) {',
          '    r = r * b;',
          '    e = e - 1;',
          '  }',
          '  return r;',
          '}',
        ].join('\n'));
      }
      if (needsHelper.mathAbs) {
        synthChunks.push('function __tsfg_math_abs(x: f64): f64 { if (x < 0) { return -x; } return x; }');
      }
      if (needsHelper.mathMin) {
        synthChunks.push('function __tsfg_math_min(a: f64, b: f64): f64 { if (a < b) { return a; } return b; }');
      }
      if (needsHelper.mathMax) {
        synthChunks.push('function __tsfg_math_max(a: f64, b: f64): f64 { if (a > b) { return a; } return b; }');
      }
      if (needsHelper.mathSign) {
        synthChunks.push('function __tsfg_math_sign(x: f64): f64 { if (x > 0) { return 1; } if (x < 0) { return -1; } return 0; }');
      }
      if (needsHelper.mathTrunc || needsHelper.mathFloor || needsHelper.mathCeil || needsHelper.mathRound) {
        synthChunks.push([
          'function __tsfg_math_trunc(x: f64): f64 {',
          '  let neg: bool = false;',
          '  let rem: f64 = x;',
          '  if (rem < 0) { neg = true; rem = -rem; }',
          '  let res: f64 = 0;',
          '  let bit: f64 = 1073741824;',
          '  while (bit >= 1) {',
          '    if (rem >= bit) { rem = rem - bit; res = res + bit; }',
          '    bit = bit / 2;',
          '  }',
          '  if (neg) { return -res; }',
          '  return res;',
          '}',
        ].join('\n'));
      }
      if (needsHelper.mathFloor) {
        synthChunks.push('function __tsfg_math_floor(x: f64): f64 { const t: f64 = __tsfg_math_trunc(x); if (x < t) { return t - 1; } return t; }');
      }
      if (needsHelper.mathCeil) {
        synthChunks.push('function __tsfg_math_ceil(x: f64): f64 { const t: f64 = __tsfg_math_trunc(x); if (x > t) { return t + 1; } return t; }');
      }
      if (needsHelper.mathRound) {
        synthChunks.push('function __tsfg_math_round(x: f64): f64 { return __tsfg_math_floor(x + 0.5); }');
      }
    }

    if (topLevelExecStmts.length > 0) {
      declChunks.push(`function __tsfg_run_top(): i32 {\n${topLevelExecStmts.join('\n')}\nreturn 0;\n}`);
      declChunks.push('const __tsfg_init_done: i32 = __tsfg_run_top();');
    }

    const finalContent = [
      ...importChunks,
      ...synthChunks,
      ...specClassChunks,
      ...staticTopLevelDecls,
      ...specFnChunks,
      ...declChunks,
    ]
      .filter((s) => s && s.trim().length > 0)
      .join('\n\n') + '\n';

    loweredFiles.push({ path: p, content: finalContent });
  }

  return {
    files: loweredFiles,
    stats: {
      enumsFolded: enumInfoByName.size,
      genericFnsSpecialized: specializedFns.size,
      genericClassesSpecialized: specializedClasses.size,
      objectShapesSynthesized: objShapesList.length,
    },
  };
}
