// SPDX-License-Identifier: MIT
// Unit tests for AST-backed module graph discovery (`--tsfg-module-graph-v1`)
// and SDK prelude parity against `tsfg-frontend.exe --tsfg-prelude-v1`.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { collectTsModuleGraphFromDisk } from '../../compiler/ts-driver.mjs';
import { REPO_ROOT, resolveFrontendExe } from '../../compiler/tsfg-paths.mjs';

const ts = createRequire(import.meta.url)('typescript');

function extractPreludeSurface(sourceText, fileName) {
  const sf = ts.createSourceFile(fileName, sourceText, ts.ScriptTarget.ESNext, true, ts.ScriptKind.TS);
  const typeAliases = new Set();
  const interfaces = new Map();
  const functions = new Set();
  const vars = new Map();
  const classes = new Map();

  const collectMembers = (members) => {
    const names = new Set();
    for (const m of members ?? []) {
      if (m.name && (ts.isIdentifier(m.name) || ts.isStringLiteral(m.name))) {
        names.add(m.name.text);
      }
    }
    return names;
  };

  for (const stmt of sf.statements) {
    if (ts.isTypeAliasDeclaration(stmt)) {
      typeAliases.add(stmt.name.text);
    } else if (ts.isInterfaceDeclaration(stmt)) {
      interfaces.set(stmt.name.text, collectMembers(stmt.members));
    } else if (ts.isFunctionDeclaration(stmt) && stmt.name) {
      functions.add(stmt.name.text);
    } else if (ts.isClassDeclaration(stmt) && stmt.name) {
      classes.set(stmt.name.text, collectMembers(stmt.members));
    } else if (ts.isVariableStatement(stmt)) {
      for (const decl of stmt.declarationList.declarations) {
        if (!ts.isIdentifier(decl.name)) continue;
        const name = decl.name.text;
        if (decl.type && ts.isTypeLiteralNode(decl.type)) {
          vars.set(name, collectMembers(decl.type.members));
        } else if (decl.type && ts.isTypeReferenceNode(decl.type) && ts.isIdentifier(decl.type.typeName)) {
          vars.set(name, decl.type.typeName.text);
        } else {
          vars.set(name, null);
        }
      }
    }
  }

  const resolveObjectMembers = (varName) => {
    const entry = vars.get(varName);
    if (entry instanceof Set) return entry;
    if (typeof entry === 'string' && interfaces.has(entry)) return interfaces.get(entry);
    return new Set();
  };

  return { typeAliases, interfaces, functions, vars, classes, resolveObjectMembers };
}

test('collectTsModuleGraphFromDisk uses AST parser and ignores fake imports in strings & template literals', () => {
  const tmpDir = mkdtempSync(path.join(os.tmpdir(), 'tsfg-modgraph-ast-'));
  try {
    writeFileSync(
      path.join(tmpDir, 'leaf.ts'),
      'export const LEAF: i32 = 7;\n',
      'utf8',
    );
    writeFileSync(
      path.join(tmpDir, 'mid.ts'),
      'export { LEAF } from "./leaf";\nexport const MID: i32 = 35;\n',
      'utf8',
    );
    writeFileSync(
      path.join(tmpDir, 'main.ts'),
      [
        'import { LEAF, MID } from "./mid";',
        'const fakeSingle = \'import "./nonexistent-single"\';',
        'const fakeDouble = "import \'./nonexistent-double\'";',
        'const fakeTemplate = `',
        '  import "./nonexistent";',
        '  export { x } from "./also-nonexistent";',
        '`;',
        '// import "./commented-out";',
        '/* export * from "./block-commented"; */',
        'export function main(): i32 {',
        '  return fakeSingle.length > 0 && fakeDouble.length > 0 && fakeTemplate.length > 0 ? LEAF + MID : 0;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const graph = collectTsModuleGraphFromDisk(path.join(tmpDir, 'main.ts'), tmpDir);
    assert.equal(graph.rootVirtualPath, '/src/main.ts');
    assert.deepEqual(graph.importOrder, ['/src/leaf.ts', '/src/mid.ts', '/src/main.ts']);
    assert.equal(graph.files.length, 3);
    assert.deepEqual(
      graph.files.map((f) => f.virtualPath).sort(),
      ['/src/leaf.ts', '/src/main.ts', '/src/mid.ts'],
    );
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('collectTsModuleGraphFromDisk preserves exact tsfg diagnostic error codes', () => {
  const outerDir = mkdtempSync(path.join(os.tmpdir(), 'tsfg-modgraph-err-'));
  const outsideFile = path.join(outerDir, 'outside.ts');
  try {
    writeFileSync(outsideFile, 'export const ESCAPED: i32 = 1;\n', 'utf8');
    const subProj = mkdtempSync(path.join(outerDir, 'sub-'));

    // 1. r01-forbid-js-file
    const jsRoot = path.join(subProj, 'entry.js');
    writeFileSync(jsRoot, 'export const x = 1;\n', 'utf8');
    assert.throws(
      () => collectTsModuleGraphFromDisk(jsRoot, subProj),
      /r01-forbid-js-file/,
    );

    // 2. r01-forbid-js-import
    const jsImp = path.join(subProj, 'imports-js.ts');
    writeFileSync(jsImp, 'import "./entry.js";\nexport function f(): i32 { return 1; }\n', 'utf8');
    assert.throws(
      () => collectTsModuleGraphFromDisk(jsImp, subProj),
      /r01-forbid-js-import/,
    );

    // 3. r05-module-escape
    const escImp = path.join(subProj, 'escape.ts');
    writeFileSync(escImp, 'import { ESCAPED } from "../outside";\nexport function f(): i32 { return ESCAPED; }\n', 'utf8');
    assert.throws(
      () => collectTsModuleGraphFromDisk(escImp, subProj),
      /r05-module-escape/,
    );

    // 4. r05-module-not-found
    const missingImp = path.join(subProj, 'missing.ts');
    writeFileSync(missingImp, 'import { nope } from "./does-not-exist";\nexport function f(): i32 { return nope; }\n', 'utf8');
    assert.throws(
      () => collectTsModuleGraphFromDisk(missingImp, subProj),
      /r05-module-not-found/,
    );
  } finally {
    rmSync(outerDir, { recursive: true, force: true });
  }
});

test('compiler/stdlib/tsfg-prelude.d.ts stays in sync with tsfg-frontend --tsfg-prelude-v1', () => {
  const frontendExe = resolveFrontendExe();
  const res = spawnSync(frontendExe, ['--tsfg-prelude-v1'], {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(res.error, undefined, `failed to run tsfg-frontend --tsfg-prelude-v1: ${res.error?.message}`);
  assert.equal(res.status, 0, `tsfg-frontend --tsfg-prelude-v1 failed: ${res.stderr}`);
  const frontendPreludeText = res.stdout.replace(/^\uFEFF/, '');
  assert.ok(frontendPreludeText.length > 1000, 'frontend prelude output must be non-empty');

  const sdkPreludePath = path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts');
  const sdkPreludeText = readFileSync(sdkPreludePath, 'utf8');

  const fe = extractPreludeSurface(frontendPreludeText, 'frontend-prelude.d.ts');
  const sdk = extractPreludeSurface(sdkPreludeText, 'tsfg-prelude.d.ts');

  // 1. Every type alias declared in SDK prelude must exist in frontend prelude
  for (const t of sdk.typeAliases) {
    assert.ok(fe.typeAliases.has(t), `SDK prelude type alias '${t}' missing from tsfg-frontend --tsfg-prelude-v1`);
  }
  const requiredScalars = ['i8', 'i16', 'i32', 'i64', 'isize', 'u8', 'u16', 'u32', 'u64', 'usize', 'f16', 'f32', 'f64', 'bool'];
  for (const s of requiredScalars) {
    assert.ok(sdk.typeAliases.has(s), `SDK prelude missing scalar type '${s}'`);
    assert.ok(fe.typeAliases.has(s), `Frontend prelude missing scalar type '${s}'`);
  }

  // 2. Bidirectional function parity (excluding frontend-only internal R03 matrix `checked_*`/`wrap_*`/`reinterpret_*`)
  for (const fn of sdk.functions) {
    assert.ok(fe.functions.has(fn), `SDK prelude function '${fn}' missing from tsfg-frontend --tsfg-prelude-v1`);
  }
  for (const fn of fe.functions) {
    if (/^(?:checked|wrap|reinterpret)_/.test(fn)) continue;
    assert.ok(sdk.functions.has(fn), `Frontend prelude function '${fn}' missing from compiler/stdlib/tsfg-prelude.d.ts`);
  }

  // 3. Exact Math, Number, console, JsonCodec, BinaryCodec, Stage surface parity
  for (const globalObj of ['Math', 'Number', 'console', 'JsonCodec', 'BinaryCodec', 'Stage']) {
    const feMembers = [...fe.resolveObjectMembers(globalObj)].sort();
    const sdkMembers = [...sdk.resolveObjectMembers(globalObj)].sort();
    assert.ok(feMembers.length > 0, `Frontend prelude missing members for '${globalObj}'`);
    assert.deepEqual(
      sdkMembers,
      feMembers,
      `Global '${globalObj}' surface drift between tsfg-prelude.d.ts and tsfg-frontend --tsfg-prelude-v1`,
    );
  }
  assert.ok(!fe.resolveObjectMembers('Math').has('random'), 'Math.random must not be declared');

  // 4. Shared domain interfaces parity (StringView, Span, Scratch, Vec/Mat/Quat, ByteReader/Writer, ECS, GPU buffers)
  const sharedInterfaces = [
    'StringView',
    'ReadSpan',
    'Span',
    'ReadScratchSpan',
    'ScratchSpan',
    'ScratchArena',
    'Vec2f',
    'Vec3f',
    'Vec4f',
    'Quatf',
    'Mat4f',
    'ByteReader',
    'ByteWriter',
    'Handle',
    'Read',
    'Write',
    'With',
    'Without',
    'Changed',
    'Query',
    'CommandBuffer',
    'StorageReadBuffer',
    'StorageBuffer',
    'UniformBuffer',
    'WorkgroupShared',
    'YieldWait',
    'CoroStep',
    'Coroutine',
    'Lookup',
    'Pair',
    'ChildOf',
    'PrefabOf',
    'EventWriter',
    'EventReader',
    'Res',
    'ResMut',
    'FixedArray',
    'DecodeResult',
    'JsonCodec',
    'BinaryCodec',
    'Uint8ArrayView',
    'Int32ArrayView',
    'Float32ArrayView',
    'Vec2fx',
    'Vec3fx',
    'Pcg32',
    'Xoroshiro128Plus',
    'StageEnum',
  ];
  for (const iface of sharedInterfaces) {
    assert.ok(fe.interfaces.has(iface), `Frontend prelude missing interface '${iface}'`);
    assert.ok(sdk.interfaces.has(iface), `SDK prelude missing interface '${iface}'`);
    assert.deepEqual(
      [...sdk.interfaces.get(iface)].sort(),
      [...fe.interfaces.get(iface)].sort(),
      `Interface '${iface}' members drifted between tsfg-prelude.d.ts and tsfg-frontend --tsfg-prelude-v1`,
    );
  }

  // 5. Global Infinity/NaN and Error parity
  for (const g of ['Infinity', 'NaN']) {
    assert.ok(fe.vars.has(g), `Frontend prelude missing global '${g}'`);
    assert.ok(sdk.vars.has(g), `SDK prelude missing global '${g}'`);
  }
  const feErrorMembers = fe.classes.get('Error') ?? fe.interfaces.get('Error') ?? new Set();
  const sdkErrorMembers = sdk.interfaces.get('Error') ?? new Set();
  for (const m of ['name', 'message']) {
    assert.ok(feErrorMembers.has(m), `Frontend Error missing '${m}'`);
    assert.ok(sdkErrorMembers.has(m), `SDK Error missing '${m}'`);
  }
});
