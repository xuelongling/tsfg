// SPDX-License-Identifier: MIT
// Official TypeScript Conformance & Compiler Suite Runner (Non-JS) for tsfg.
// Scans the official TypeScript test suite (`tests/cases/{conformance,compiler}`),
// strictly excludes all JavaScript-oriented cases (`salsa`, `jsdoc`, `@allowJs`, `@checkJs`,
// `.js/.jsx/.mjs/.cjs` files and embedded JS units), and verifies tsfg's frontend,
// static-subset boundary, R05 Zig VM, and Windows x64 AOT pipeline against official cases.
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { REPO_ROOT } from '../compiler/tsfg-paths.mjs';
import {
  checkTsfgForbiddenSyntax,
  compileTsSourceToR05Bytecode,
  runTsOnR05ZigVm,
} from '../compiler/r05-ts-driver.mjs';
import { runTsOnWindowsAot } from '../compiler/tsfg-aot-driver.mjs';

const JS_EXT_RE = /\.(?:js|jsx|mjs|cjs)$/i;
const TS_EXT_RE = /\.(?:ts|tsx|mts|cts)$/i;
const JS_NAME_RE = /jsDoc|checkJs|allowJs|salsa/i;
const ALLOW_JS_RE = /^\/\/\s*@allowJs\s*:\s*true\b/im;
const CHECK_JS_RE = /^\/\/\s*@checkJs\s*:\s*true\b/im;
const EMBEDDED_JS_UNIT_RE = /^\/\/\s*@filename\s*:[^\r\n]*\.(?:js|jsx|mjs|cjs)\s*$/im;

export function resolveOfficialTsRoot(explicitRoot = undefined) {
  const candidates = [
    explicitRoot,
    process.env.TSFG_OFFICIAL_TS_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript'),
  ].filter(Boolean);
  for (const dir of candidates) {
    const abs = path.resolve(dir);
    if (
      existsSync(path.join(abs, 'tests', 'cases', 'conformance')) &&
      existsSync(path.join(abs, 'tests', 'cases', 'compiler'))
    ) {
      return abs;
    }
  }
  return null;
}

/**
 * Determine whether an official TypeScript test case belongs to the JS/JSDoc/Salsa subset
 * that is excluded by tsfg's TypeScript-only policy.
 * @returns {string | null} Exclusion reason if JS-related, or null if pure TypeScript.
 */
export function classifyJsExclusion(relSlashPath, content) {
  const lower = relSlashPath.toLowerCase();
  if (JS_EXT_RE.test(relSlashPath)) return 'js-ext';
  if (lower.startsWith('conformance/salsa/') || lower.startsWith('conformance/jsdoc/')) {
    return 'salsa-or-jsdoc';
  }
  if (JS_NAME_RE.test(path.basename(relSlashPath))) return 'js-named';
  if (ALLOW_JS_RE.test(content)) return 'allowJs';
  if (CHECK_JS_RE.test(content)) return 'checkJs';
  if (EMBEDDED_JS_UNIT_RE.test(content)) return 'embedded-js-unit';
  return null;
}

function walkCases(dir, out = []) {
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, ent.name);
    if (ent.isDirectory()) walkCases(full, out);
    else if (TS_EXT_RE.test(ent.name) || JS_EXT_RE.test(ent.name)) out.push(full);
  }
  return out;
}

/**
 * Scan official TypeScript `conformance` + `compiler` suites and compute the exact
 * non-JS inventory and baseline error index.
 */
export function scanOfficialTsCorpus(tsRoot = resolveOfficialTsRoot()) {
  if (!tsRoot) {
    throw new Error('ts-official-conformance: official TypeScript repo not found (set TSFG_OFFICIAL_TS_ROOT)');
  }
  const casesRoot = path.join(tsRoot, 'tests', 'cases');
  const refRoot = path.join(tsRoot, 'tests', 'baselines', 'reference');
  const errorBaselines = new Set();
  if (existsSync(refRoot)) {
    for (const name of readdirSync(refRoot)) {
      const lower = name.toLowerCase();
      if (lower.endsWith('.errors.txt')) {
        const stem = lower.slice(0, -'.errors.txt'.length);
        const paren = stem.indexOf('(');
        errorBaselines.add(paren > 0 ? stem.slice(0, paren) : stem);
      }
    }
  }

  let totalScanned = 0;
  let excludedJs = 0;
  const excludedReasons = {};
  const nonJsCases = [];

  for (const suite of ['conformance', 'compiler']) {
    const files = walkCases(path.join(casesRoot, suite)).sort();
    for (const fullPath of files) {
      totalScanned++;
      const rel = path.relative(casesRoot, fullPath).replaceAll('\\', '/');
      const content = readFileSync(fullPath, 'utf8');
      const jsReason = classifyJsExclusion(rel, content);
      if (jsReason) {
        excludedJs++;
        excludedReasons[jsReason] = (excludedReasons[jsReason] || 0) + 1;
        continue;
      }
      const stem = path.basename(fullPath).replace(TS_EXT_RE, '').toLowerCase();
      nonJsCases.push({
        suite,
        rel,
        fullPath,
        hasErrorBaseline: errorBaselines.has(stem),
      });
    }
  }

  return {
    tsRoot,
    totalScanned,
    excludedJs,
    excludedReasons,
    nonJsTotal: nonJsCases.length,
    nonJsCases,
  };
}

/**
 * Curated official TypeScript `conformance` & `compiler` positive test cases that fall
 * cleanly inside tsfg's strict static TypeScript subset and compile end-to-end through
 * tsfg-frontend -> HIR -> Core MLIR -> TSFGR05B -> Zig R05 VM and Windows x64 AOT.
 */
export const OFFICIAL_TS_POSITIVE_CASES = [
  'conformance/parser/ecmascript5/ClassDeclarations/parserClassDeclaration23.ts',
  'conformance/parser/ecmascript5/ConstructorDeclarations/parserConstructorDeclaration1.ts',
  'conformance/parser/ecmascript5/ConstructorDeclarations/parserConstructorDeclaration5.ts',
  'conformance/parser/ecmascript5/Protected/Protected3.ts',
  'conformance/classes/constructorDeclarations/constructorParameters/declarationEmitReadonly.ts',
  'conformance/enums/enumConstantMemberWithTemplateLiteralsEmitDeclaration.ts',
  'conformance/ambient/ambientEnumDeclaration1.ts',
  'conformance/ambient/ambientEnumDeclaration2.ts',
  'conformance/es6/variableDeclarations/VariableDeclaration8_es6.ts',
  'conformance/classes/classDeclarations/classAbstractKeyword/classAbstractAsIdentifier.ts',
  'compiler/sourceMap-Comments2.ts',
  'compiler/declarationEmitDefaultExport1.ts',
  'compiler/noEmitHelpers.ts',
  'compiler/parameterPropertyInitializerInInitializers.ts',
  'compiler/parameterPropertyReferencingOtherParameter.ts',
  'compiler/noImplicitReturnInConstructors.ts',
  'compiler/strictBooleanMemberAssignability.ts',
  'compiler/stripInternal1.ts',
  'compiler/parameterPropertyInConstructor4.ts',
  'compiler/breakInIterationOrSwitchStatement3.ts',
  'conformance/classes/classStaticBlock/classStaticBlock14.ts',
  'compiler/commentsMultiModuleSingleFile.ts',
  'compiler/enumWithQuotedElementName1.ts',
  'conformance/classes/classDeclarations/classWithSemicolonClassElement2.ts',
  'conformance/classes/classStaticBlock/classStaticBlock21.ts',
  'conformance/classes/classStaticBlock/classStaticBlock25.ts',
  'compiler/constDeclarations.ts',
  'compiler/functionWithDefaultParameterWithNoStatements7.ts',
];

/**
 * Curated official TypeScript `conformance` & `compiler` negative/error cases (each backed
 * by an official `.errors.txt` baseline) spanning parser, scanner, types, classes, functions,
 * controlFlow, expressions, and statements.
 */
export const OFFICIAL_TS_NEGATIVE_CASES = [
  'conformance/classes/classDeclarations/classAbstractKeyword/classAbstractFactoryFunction.ts',
  'conformance/classes/constructorDeclarations/superCalls/derivedClassSuperCallsWithThisArg.ts',
  'conformance/controlFlow/controlFlowAliasingCatchVariables.ts',
  'conformance/expressions/binaryOperators/additionOperator/additionOperatorWithInvalidOperands.ts',
  'conformance/expressions/unaryOperators/incrementOperator/incrementOperatorWithUnsupportedBooleanType.ts',
  'conformance/functions/functionOverloadErrors.ts',
  'conformance/parser/ecmascript5/ErrorRecovery/parserErrorRecovery_ArgumentList1.ts',
  'conformance/parser/ecmascript5/Statements/parserForInStatement1.ts',
  'conformance/statements/breakStatements/invalidBreakStatements.ts',
  'conformance/statements/continueStatements/invalidContinueStatements.ts',
  'conformance/statements/returnStatements/returnStatementNoAsi.ts',
  'conformance/types/primitives/boolean/assignEveryTypeToBoolean.ts',
  'conformance/types/primitives/number/assignEveryTypeToNumber.ts',
  'conformance/types/primitives/string/assignEveryTypeToString.ts',
  'conformance/types/union/unionTypeCallSignatures.ts',
  'compiler/abstractClassInLocalScope.ts',
  'compiler/accessorsOverrideProperty.ts',
  'compiler/arrayAssignmentTest1.ts',
  'compiler/assignToFn.ts',
  'compiler/badArrayIndex.ts',
];

/**
 * Run an official positive TypeScript test file end-to-end on the Zig R05 VM,
 * and optionally also compile & execute it as a native Windows x64 AOT binary.
 */
export async function executeOfficialPositiveCase(tsRoot, relPath, opts = {}) {
  const fullPath = path.join(tsRoot, 'tests', 'cases', relPath);
  const raw = readFileSync(fullPath, 'utf8');
  const hasExportFn = /\bexport\s+function\s+([A-Za-z_$][\w$]*)\s*\(/.exec(raw);
  const entry = hasExportFn ? hasExportFn[1] : '__tsfg_conformance_entry';
  const sourceText = hasExportFn
    ? raw
    : `${raw}\nexport function __tsfg_conformance_entry(): number { return 0; }\n`;

  const vmRun = await runTsOnR05ZigVm(sourceText, {
    filePath: `/src/${path.basename(fullPath)}`,
    entry,
  });

  let aotRun = null;
  if (opts.verifyAot && opts.aotOutDir) {
    const safeName = path.basename(relPath, path.extname(relPath)).replace(/[^a-zA-Z0-9_-]/g, '_');
    const aot = await runTsOnWindowsAot(sourceText, {
      filePath: `/src/${path.basename(fullPath)}`,
      entry,
      entries: [entry],
      outDir: path.join(opts.aotOutDir, safeName),
      name: safeName,
      profile: 'debug',
      emitPdb: false,
    });
    aotRun = { exePath: aot.artifact.exePath, result: aot.result };
  }

  return {
    relPath,
    entry,
    bytecodeBytes: vmRun.compiled.bytes.length,
    vmStatus: vmRun.result.status,
    aotStatus: aotRun ? aotRun.result.status : null,
  };
}

/**
 * Verify that an official negative TypeScript test file is cleanly rejected by tsfg
 * (never silently compiled, never crashes the process).
 */
export function verifyOfficialNegativeCaseRejected(tsRoot, relPath) {
  const fullPath = path.join(tsRoot, 'tests', 'cases', relPath);
  const raw = readFileSync(fullPath, 'utf8');
  const sourceText = /\bexport\s+function\b/.test(raw)
    ? raw
    : `${raw}\nexport function __tsfg_neg_probe(): number { return 0; }\n`;
  try {
    compileTsSourceToR05Bytecode(sourceText, {
      filePath: `/src/${path.basename(fullPath)}`,
      entry: '__tsfg_neg_probe',
    });
    return { relPath, rejected: false, reason: 'unexpectedly compiled without error' };
  } catch (err) {
    const msg = String(err?.message || err);
    return { relPath, rejected: true, reason: msg.split('\n')[0].slice(0, 140) };
  }
}

export function verifyForbiddenDynamicOfficialCases(tsRoot) {
  const casesRoot = path.join(tsRoot, 'tests', 'cases');
  const targets = [
    { rel: 'conformance/types/primitives/any/anyAssignabilityInInheritance.ts', expectedCode: 'r01-forbid-any' },
    { rel: 'conformance/expressions/functionCalls/callWithSpread.ts', checkAnyOrLoose: true },
    { rel: 'conformance/expressions/unaryOperators/deleteOperator/deleteOperatorWithAnyOtherType.ts', expectedCode: 'r01-forbid-any' },
  ];
  const results = [];
  for (const t of targets) {
    const full = path.join(casesRoot, t.rel);
    if (!existsSync(full)) continue;
    const content = readFileSync(full, 'utf8');
    const diags = checkTsfgForbiddenSyntax(full, content);
    results.push({
      rel: t.rel,
      codes: diags.map((d) => d.code),
      expectedCode: t.expectedCode ?? null,
    });
  }
  return results;
}
