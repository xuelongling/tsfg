// SPDX-License-Identifier: MIT
// Input-guard unit tests for the unified compiler driver static module graph.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';

const ts = createRequire(import.meta.url)('typescript');
const productUrl = new URL('../../', import.meta.url);

test('unified compiler drivers close a self-contained static module graph and prelude declaration data', async () => {
  const pending = ['compiler/ts-driver.mjs', 'compiler/tsfg-aot-driver.mjs', 'tooling/tsfgc.mjs'];
  const visited = new Set();

  while (pending.length) {
    const name = pending.pop();
    if (visited.has(name)) continue;
    visited.add(name);
    const text = await readFile(new URL(name, productUrl), 'utf8');
    if (!name.endsWith('.mjs')) continue;
    const parsed = ts.createSourceFile(name, text, ts.ScriptTarget.ESNext, true, ts.ScriptKind.JS);
    for (const statement of parsed.statements) {
      if (!ts.isImportDeclaration(statement) && !ts.isExportDeclaration(statement)) continue;
      const specifier = statement.moduleSpecifier;
      if (!specifier) continue;
      assert.ok(ts.isStringLiteralLike(specifier), 'module requests must be literal');
      if (!specifier.text.startsWith('.')) {
        assert.ok(specifier.text.startsWith('node:'), 'unexpected external module ' + specifier.text);
        continue;
      }
      const child = path.posix.normalize(path.posix.join(path.posix.dirname(name), specifier.text));
      assert.ok(!child.startsWith('../') && !path.posix.isAbsolute(child), 'module escapes product: ' + child);
      assert.match(child, /\.(mjs|json)$/, 'unsupported static input ' + child);
      pending.push(child);
    }
  }

  assert.ok(visited.has('compiler/ts-driver.mjs'));
  assert.ok(visited.has('compiler/tsfg-aot-driver.mjs'));
  assert.ok(visited.has('compiler/tsfg-paths.mjs'));
  assert.ok(visited.has('compiler/tsfg-identity.mjs'));

  const prelude = await readFile(new URL('compiler/stdlib/tsfg-prelude.d.ts', productUrl), 'utf8');
  assert.ok(prelude.length > 0, 'unified prelude declarations must be non-empty');
});
