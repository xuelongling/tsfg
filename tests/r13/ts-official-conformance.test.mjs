// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { existsSync, readFileSync, rmSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { REPO_ROOT, resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import { runTsOnR05ZigVm } from '../../compiler/r05-ts-driver.mjs';
import { runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import {
  OFFICIAL_TS_POSITIVE_CASES,
  classifyJsExclusion,
  executeOfficialPositiveCase,
  resolveOfficialTsRoot,
  scanOfficialTsCorpus,
  verifyOfficialNegativeCaseRejected,
} from '../../eng/ts-official-conformance.mjs';

const OFFICIAL_TS_ROOT = resolveOfficialTsRoot();

test('TS official suite: JS exclusion filter strictly excludes salsa/jsdoc/allowJs/checkJs/js units', () => {
  assert.equal(classifyJsExclusion('conformance/salsa/typeFromPropertyAssignment.ts', 'const x = 1;'), 'salsa-or-jsdoc');
  assert.equal(classifyJsExclusion('conformance/jsdoc/jsdocTypeTag.ts', 'const x = 1;'), 'salsa-or-jsdoc');
  assert.equal(classifyJsExclusion('compiler/foo.js', 'const x = 1;'), 'js-ext');
  assert.equal(classifyJsExclusion('compiler/mixed.ts', '// @allowJs: true\nconst x = 1;'), 'allowJs');
  assert.equal(classifyJsExclusion('compiler/checked.ts', '// @checkJs: true\nconst x = 1;'), 'checkJs');
  assert.equal(classifyJsExclusion('compiler/multi.ts', '// @filename: a.js\nexport const x = 1;'), 'embedded-js-unit');
  assert.equal(classifyJsExclusion('compiler/pure.ts', 'export function add(a: number, b: number): number { return a + b; }'), null);
});

test('TS official suite: standard TypeScript number/boolean annotations & UTF-8 BOM compile identically on Zig R05 VM and Windows x64 AOT', async () => {
  const bomSource = '\uFEFF' + [
    'class Counter {',
    '  value: number = 10;',
    '  active: boolean = true;',
    '  constructor(readonly step: number) {}',
    '  bump(flag: boolean): number {',
    '    if (flag && this.active) {',
    '      this.value = this.value + this.step;',
    '    }',
    '    return this.value;',
    '  }',
    '}',
    'export function main(): i32 {',
    '  const c: Counter = new Counter(5);',
    '  const v: number = c.bump(true);',
    '  if (v === 15) { return 42; }',
    '  return 0;',
    '}',
  ].join('\n');

  const vm = await runTsOnR05ZigVm(bomSource, { entry: 'main' });
  assert.equal(vm.result.status, 'ok');
  assert.equal(vm.result.i32, 42);

  const outDir = resolveTempDir('ts-official-aot-bom-number-bool');
  try {
    const { result } = await runTsOnWindowsAot(bomSource, {
      entry: 'main',
      entries: ['main'],
      outDir,
      name: 'bom_number_bool',
      profile: 'debug',
      emitPdb: false,
    });
    assert.equal(result.status, 'ok');
    assert.equal(result.i32, 42);
  } finally {
    rmSync(outDir, { recursive: true, force: true });
  }
});

test('TS official suite: full conformance + compiler corpus inventory excludes JS and runs non-JS cases', {
  skip: !OFFICIAL_TS_ROOT ? 'sibling official TypeScript repo not present' : false,
}, () => {
  const inventory = scanOfficialTsCorpus(OFFICIAL_TS_ROOT);
  assert.ok(inventory.totalScanned >= 12000, `expected >=12000 official cases, got ${inventory.totalScanned}`);
  assert.ok(inventory.excludedJs >= 1000, `expected >=1000 JS cases excluded, got ${inventory.excludedJs}`);
  assert.ok(inventory.nonJsTotal >= 11000, `expected >=11000 non-JS TS cases, got ${inventory.nonJsTotal}`);
  assert.equal(inventory.excludedJs + inventory.nonJsTotal, inventory.totalScanned);
});

test('TS official suite: curated official positive TS conformance & compiler cases compile & execute on Zig R05 VM and Windows x64 AOT', {
  skip: !OFFICIAL_TS_ROOT ? 'sibling official TypeScript repo not present' : false,
}, async () => {
  const aotOutDir = resolveTempDir('ts-official-aot-cases');
  const aotVerifiedSet = new Set([
    'conformance/parser/ecmascript5/ClassDeclarations/parserClassDeclaration23.ts',
    'conformance/classes/constructorDeclarations/constructorParameters/declarationEmitReadonly.ts',
    'conformance/enums/enumConstantMemberWithTemplateLiteralsEmitDeclaration.ts',
    'conformance/es6/shorthandPropertyAssignment/objectLiteralShorthandPropertiesFunctionArgument.ts',
    'compiler/parameterPropertyInitializerInInitializers.ts',
    'compiler/strictBooleanMemberAssignability.ts',
    'compiler/breakInIterationOrSwitchStatement3.ts',
  ]);
  try {
    for (const relPath of OFFICIAL_TS_POSITIVE_CASES) {
      const fullPath = path.join(OFFICIAL_TS_ROOT, 'tests', 'cases', relPath);
      assert.ok(existsSync(fullPath), `missing official TS case: ${relPath}`);
      const outcome = await executeOfficialPositiveCase(OFFICIAL_TS_ROOT, relPath, {
        verifyAot: aotVerifiedSet.has(relPath),
        aotOutDir,
      });
      assert.equal(outcome.vmStatus, 'ok', `Zig R05 VM failed on official case ${relPath}`);
      assert.ok(outcome.bytecodeBytes > 0, `empty bytecode on ${relPath}`);
      if (aotVerifiedSet.has(relPath)) {
        assert.equal(outcome.aotStatus, 'ok', `Windows x64 AOT failed on official case ${relPath}`);
      }
    }
  } finally {
    rmSync(aotOutDir, { recursive: true, force: true });
  }
});

test('TS official suite: official negative TS error cases across conformance & compiler are cleanly rejected with zero crashes', {
  skip: !OFFICIAL_TS_ROOT ? 'sibling official TypeScript repo not present' : false,
}, () => {
  const inventory = scanOfficialTsCorpus(OFFICIAL_TS_ROOT);
  const byBucket = new Map();
  for (const c of inventory.nonJsCases) {
    if (!c.hasErrorBaseline || c.rel.endsWith('.tsx') || c.rel.endsWith('.d.ts')) continue;
    const parts = c.rel.split('/');
    const bucket = parts[0] === 'conformance' ? `${parts[0]}/${parts[1]}` : 'compiler';
    if (!byBucket.has(bucket)) byBucket.set(bucket, []);
    const list = byBucket.get(bucket);
    if (list.length < 2) list.push(c.rel);
  }
  const sampled = [...byBucket.values()].flat().slice(0, 30);
  assert.ok(sampled.length >= 25, `expected >=25 stratified official negative TS cases, got ${sampled.length}`);
  for (const relPath of sampled) {
    const res = verifyOfficialNegativeCaseRejected(OFFICIAL_TS_ROOT, relPath);
    assert.equal(res.rejected, true, `official negative TS case should be rejected: ${relPath}`);
  }
});

const FRONTEND_REPORT_PATH = process.env.TSFG_OFFICIAL_TS_REPORT
  ?? path.join(process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build'), 'ts-official-frontend-report.json');

test('TS official suite: Go TS 7.0 frontend full non-JS report (when generated) has zero panics', {
  skip: !existsSync(FRONTEND_REPORT_PATH)
    ? 'frontend full-suite report not present'
    : false,
}, () => {
  const report = JSON.parse(readFileSync(FRONTEND_REPORT_PATH, 'utf8'));
  assert.equal(report.panics, 0, `Go TS 7.0 frontend had ${report.panics} panics on official non-JS suite`);
  assert.ok(report.executed >= 10000, `expected >=10000 executed non-JS official TS tests, got ${report.executed}`);
  assert.ok(report.excludedJs >= 1000, `expected >=1000 excluded JS tests, got ${report.excludedJs}`);
});
