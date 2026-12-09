// SPDX-License-Identifier: MIT
// S5 ECS Query Row Non-Escape Static Enforcement Tests (`r10-query-row-escape`)
// Covers `tsfg-frontend --tsfg-hir-v1`, `tsfg-lsp` (`--tsfg-lsp-v1 --serve`), and
// `compiler/ecs-query-compiler.mjs` HIR-driven validator.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  analyzeQueryConflictGraph,
  checkHirQueryRowNonEscape,
  compileComponentSchemas,
  validateHirQueryRowNonEscape,
} from '../../compiler/ecs-query-compiler.mjs';
import { compileTsFilesToHir } from '../../compiler/ts-driver.mjs';
import { resolveFrontendExe } from '../../compiler/tsfg-paths.mjs';
import { TsfgLspServer } from '../../tooling/lsp/tsfg-lsp.mjs';

const COMP_HEADER = `
@component
export class Pos {
  x: f32 = 0.0;
  y: f32 = 0.0;
}
@component
export class Vel {
  vx: f32 = 1.0;
  vy: f32 = 2.0;
}
`;

function runFrontendHir(source) {
  const frontendExe = resolveFrontendExe();
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify({ rootFile: '/src/ecs.ts', files: [{ path: '/src/ecs.ts', content: source }] }),
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  assert.equal(res.status, 0, `tsfg-frontend --tsfg-hir-v1 crashed (${res.status}): ${res.stderr}`);
  return JSON.parse(res.stdout);
}

test('S5 Query Row Non-Escape: Positive direct field read/write passes tsfgc, tsfg-lsp & ecs-query-compiler', () => {
  const positiveSrc = `${COMP_HEADER}
@system
export function integrate(q: Query<[Read<Pos>, Write<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    v.vx = v.vx + p.x * dt;
    v.vy = v.vy + p.y * dt;
  }
}
`;
  const { hir } = compileTsFilesToHir([{ path: '/src/ecs.ts', content: positiveSrc }], {
    rootFile: '/src/ecs.ts',
  });
  assert.equal(checkHirQueryRowNonEscape(hir).length, 0);
  assert.equal(validateHirQueryRowNonEscape(hir).ok, true);

  const lsp = new TsfgLspServer();
  try {
    lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });
    const open = lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didOpen',
      params: { textDocument: { uri: 'file:///ecs/good.ts', text: positiveSrc } },
    });
    assert.equal(open.params.diagnostics.length, 0, JSON.stringify(open.params.diagnostics));
  } finally {
    lsp.close();
  }
});

test('S5 Query Row Non-Escape: All 5 escape forms rejected with r10-query-row-escape on BOTH tsfgc and tsfg-lsp', () => {
  const cases = [
    {
      name: 'outer variable assignment',
      code: `${COMP_HEADER}
@system
export function badOuter(q: Query<[Read<Pos>, Write<Vel>]>): void {
  let leaked: unknown = null;
  for (const [p, v] of q) {
    leaked = p;
    v.vx = v.vx + toF32(1.0);
  }
  void leaked;
}
`,
    },
    {
      name: 'return row binding',
      code: `${COMP_HEADER}
@system
export function badReturn(q: Query<[Read<Pos>, Write<Vel>]>): unknown {
  for (const [p, v] of q) {
    v.vx = p.x;
    return p;
  }
  return null;
}
`,
    },
    {
      name: 'closure capture',
      code: `${COMP_HEADER}
@system
export function badClosure(q: Query<[Read<Pos>, Write<Vel>]>): void {
  for (const [p, v] of q) {
    const reader = (): f32 => p.x;
    v.vx = reader();
  }
}
`,
    },
    {
      name: 'function argument escape',
      code: `${COMP_HEADER}
function consume(item: unknown): void {
  void item;
}
@system
export function badFnArg(q: Query<[Read<Pos>, Write<Vel>]>): void {
  for (const [p, v] of q) {
    consume(p);
    v.vx = p.x;
  }
}
`,
    },
    {
      name: 'object spread escape',
      code: `${COMP_HEADER}
@system
export function badSpread(q: Query<[Read<Pos>, Write<Vel>]>): void {
  for (const [p, v] of q) {
    const copy = { ...p };
    v.vx = v.vx + toF32(1.0);
    void copy;
  }
}
`,
    },
    {
      name: 'local alias binding',
      code: `${COMP_HEADER}
@system
export function badAlias(q: Query<[Write<Pos>, Read<Vel>]>): void {
  for (const [p, v] of q) {
    const alias = p;
    alias.x = alias.x + v.vx;
  }
}
`,
    },
  ];

  const lsp = new TsfgLspServer();
  try {
    lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });

    for (let i = 0; i < cases.length; i++) {
      const c = cases[i];
      // 1. tsfgc frontend (`--tsfg-hir-v1`)
      const hirResp = runFrontendHir(c.code);
      assert.equal(hirResp.status, 'error', `[${c.name}] expected tsfgc error, got: ${JSON.stringify(hirResp.status)}`);
      const hasHirEscape = (hirResp.diagnostics ?? []).some((d) => d.code === 'r10-query-row-escape');
      assert.ok(hasHirEscape, `[${c.name}] expected r10-query-row-escape from tsfgc, got: ${JSON.stringify(hirResp.diagnostics)}`);

      // 2. tsfg-lsp (`--tsfg-lsp-v1 --serve`)
      const uri = `file:///ecs/bad_${i}.ts`;
      const open = lsp.handleMessage({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri, text: c.code } },
      });
      const hasLspEscape = (open.params?.diagnostics ?? []).some((d) => d.code === 'r10-query-row-escape');
      assert.ok(hasLspEscape, `[${c.name}] expected r10-query-row-escape from tsfg-lsp, got: ${JSON.stringify(open.params?.diagnostics)}`);
    }
  } finally {
    lsp.close();
  }
});

test('S5 ecs-query-compiler.mjs mirrors r10-query-row-escape on canonical HIR for all 5 escape forms', () => {
  const schemas = compileComponentSchemas([
    { name: 'Pos', fields: [{ name: 'x', type: 'f32' }] },
    { name: 'Vel', fields: [{ name: 'vx', type: 'f32' }] },
  ]);

  const makeSys = (name, body, extraFns = []) => ({
    functions: [
      {
        id: `fn:/src/ecs.ts:${name}`,
        name,
        kind: 'ecs_system',
        body: [
          {
            kind: 'ecs_for_query',
            iterVars: ['p', 'v'],
            body,
          },
        ],
      },
      ...extraFns,
    ],
  });

  // Positive: direct field read/write
  const goodProg = makeSys('goodSys', [
    {
      kind: 'expr',
      expr: {
        kind: 'prop_set',
        receiver: { kind: 'local', name: 'v' },
        name: 'vx',
        right: { kind: 'prop_get', receiver: { kind: 'local', name: 'p' }, name: 'x' },
      },
    },
  ]);
  assert.equal(validateHirQueryRowNonEscape(goodProg).ok, true);

  // 6 negative HIR cases (incl. local alias binding matching tsfg-frontend borrow/escape_check.go)
  const badPrograms = [
    ['outer var', makeSys('badOuter', [{ kind: 'expr', expr: { kind: 'assign', left: { kind: 'local', name: 'out' }, right: { kind: 'local', name: 'p' } } }])],
    ['return', makeSys('badRet', [{ kind: 'return', expr: { kind: 'local', name: 'p' } }])],
    ['closure capture', makeSys('badCap', [{ kind: 'expr', expr: { kind: 'closure', target: 'fn:/src/ecs.ts:badCap$c0' } }], [{ id: 'fn:/src/ecs.ts:badCap$c0', parentFnId: 'fn:/src/ecs.ts:badCap', captures: [{ name: 'p' }], body: [] }])],
    ['fn arg', makeSys('badArg', [{ kind: 'expr', expr: { kind: 'call', target: 'fn:/src/ecs.ts:sink', args: [{ kind: 'local', name: 'p' }] } }])],
    ['object spread', makeSys('badSpread', [{ kind: 'expr', expr: { kind: 'object_lit', props: [{ name: '...spread', value: { kind: 'spread', left: { kind: 'local', name: 'p' } } }] } }])],
    ['local alias', makeSys('badAlias', [{ kind: 'var', name: 'alias', expr: { kind: 'local', name: 'p' } }])],
  ];

  for (const [label, prog] of badPrograms) {
    assert.throws(
      () => validateHirQueryRowNonEscape(prog),
      /r10-query-row-escape/,
      `[${label}] validateHirQueryRowNonEscape must reject with r10-query-row-escape`,
    );
    assert.throws(
      () => analyzeQueryConflictGraph([{
        name: prog.functions[0].name,
        query: [{ component: 'Pos', access: 'read' }, { component: 'Vel', access: 'write' }],
        hirProgram: prog,
      }], schemas),
      /r10-query-row-escape/,
      `[${label}] analyzeQueryConflictGraph must reject with r10-query-row-escape`,
    );
  }
});

test('S5 Regression: sibling closure outside ecs_for_query capturing same-named local is allowed while inner closure capturing row is rejected', () => {
  // 1. tsfg-frontend also never emits `r10-query-row-escape` for a sibling closure outside `for (const [p, v] of q)`
  const siblingSrc = `${COMP_HEADER}
@system
export function siblingClosureAllowed(q: Query<[Read<Pos>, Write<Vel>]>): void {
  const p: f32 = 2.5;
  const getBias = (): f32 => p;
  for (const [p, v] of q) {
    v.vx = v.vx + p.x + getBias();
  }
}
`;
  const feResp = runFrontendHir(siblingSrc);
  const feEscapeDiags = (feResp.diagnostics ?? []).filter((d) => d.code === 'r10-query-row-escape');
  assert.deepEqual(feEscapeDiags, [], `tsfg-frontend must not emit r10-query-row-escape for sibling closure: ${JSON.stringify(feEscapeDiags)}`);

  // 2. Canonical HIR direct check (`ecs-query-compiler.mjs`): sibling closure OUTSIDE `ecs_for_query`
  //    capturing an unrelated same-named local `p` (both with spans outside st.span and without spans) is ALLOWED!
  const siblingHir = {
    functions: [
      {
        id: 'fn:/src/ecs.ts:siblingSys',
        name: 'siblingSys',
        kind: 'ecs_system',
        body: [
          { kind: 'var', name: 'p', expr: { kind: 'float_lit', floatVal: '2.5' } },
          { kind: 'var', name: 'getBias', expr: { kind: 'closure', target: 'fn:/src/ecs.ts:siblingSys$c0' } },
          {
            kind: 'ecs_for_query',
            span: { file: '/src/ecs.ts', start: 200, end: 300 },
            iterVars: ['p', 'v'],
            body: [
              {
                kind: 'expr',
                expr: {
                  kind: 'prop_set',
                  receiver: { kind: 'local', name: 'v' },
                  name: 'vx',
                  right: { kind: 'prop_get', receiver: { kind: 'local', name: 'p' }, name: 'x' },
                },
              },
            ],
          },
        ],
      },
      {
        id: 'fn:/src/ecs.ts:siblingSys$c0',
        parentFnId: 'fn:/src/ecs.ts:siblingSys',
        span: { file: '/src/ecs.ts', start: 50, end: 120 },
        captures: [{ name: 'p' }],
        body: [],
      },
    ],
  };
  assert.deepEqual(checkHirQueryRowNonEscape(siblingHir), []);
  assert.equal(validateHirQueryRowNonEscape(siblingHir).ok, true);

  const siblingHirNoSpans = {
    functions: [
      {
        id: 'fn:/src/ecs.ts:siblingNoSpan',
        name: 'siblingNoSpan',
        kind: 'ecs_system',
        body: [
          { kind: 'var', name: 'p', expr: { kind: 'float_lit', floatVal: '2.5' } },
          { kind: 'var', name: 'getBias', expr: { kind: 'closure', target: 'fn:/src/ecs.ts:siblingNoSpan$c0' } },
          {
            kind: 'ecs_for_query',
            iterVars: ['p', 'v'],
            body: [
              {
                kind: 'expr',
                expr: {
                  kind: 'prop_set',
                  receiver: { kind: 'local', name: 'v' },
                  name: 'vx',
                  right: { kind: 'prop_get', receiver: { kind: 'local', name: 'p' }, name: 'x' },
                },
              },
            ],
          },
        ],
      },
      {
        id: 'fn:/src/ecs.ts:siblingNoSpan$c0',
        parentFnId: 'fn:/src/ecs.ts:siblingNoSpan',
        captures: [{ name: 'p' }],
        body: [],
      },
    ],
  };
  assert.deepEqual(checkHirQueryRowNonEscape(siblingHirNoSpans), []);
  assert.equal(validateHirQueryRowNonEscape(siblingHirNoSpans).ok, true);

  // 3. Closure INSIDE `ecs_for_query` capturing query row `p` is REJECTED with `r10-query-row-escape`
  const innerEscapeHir = {
    functions: [
      {
        id: 'fn:/src/ecs.ts:innerEscapeSys',
        name: 'innerEscapeSys',
        kind: 'ecs_system',
        body: [
          {
            kind: 'ecs_for_query',
            span: { file: '/src/ecs.ts', start: 200, end: 300 },
            iterVars: ['p', 'v'],
            body: [
              { kind: 'var', name: 'reader', expr: { kind: 'closure', target: 'fn:/src/ecs.ts:innerEscapeSys$c0' } },
            ],
          },
        ],
      },
      {
        id: 'fn:/src/ecs.ts:innerEscapeSys$c0',
        parentFnId: 'fn:/src/ecs.ts:innerEscapeSys',
        span: { file: '/src/ecs.ts', start: 220, end: 260 },
        captures: [{ name: 'p' }],
        body: [],
      },
    ],
  };
  assert.throws(() => validateHirQueryRowNonEscape(innerEscapeHir), /r10-query-row-escape/);

  // 4. Unreferenced nested closure whose span lies INSIDE `st.span` capturing query row `p` is also REJECTED
  const innerSpanOnlyHir = {
    functions: [
      {
        id: 'fn:/src/ecs.ts:innerSpanSys',
        name: 'innerSpanSys',
        kind: 'ecs_system',
        body: [
          {
            kind: 'ecs_for_query',
            span: { file: '/src/ecs.ts', start: 200, end: 300 },
            iterVars: ['p', 'v'],
            body: [],
          },
        ],
      },
      {
        id: 'fn:/src/ecs.ts:innerSpanSys$c0',
        parentFnId: 'fn:/src/ecs.ts:innerSpanSys',
        span: { file: '/src/ecs.ts', start: 220, end: 260 },
        captures: [{ name: 'p' }],
        body: [],
      },
    ],
  };
  assert.throws(() => validateHirQueryRowNonEscape(innerSpanOnlyHir), /r10-query-row-escape/);
});
