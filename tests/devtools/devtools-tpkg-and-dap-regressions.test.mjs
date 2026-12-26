// SPDX-License-Identifier: MIT
// R12 Detached .tpkg, Materializer, Generic Specialization & DAP Parity Regressions.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  buildTsfgProject,
  loadLocalPackage,
  materializeDetachedPackageModule,
  sealLocalPackage,
} from '../../tooling/project-and-pkg.mjs';
import { InteractiveVmSession } from '../../tooling/debugger/inspector-debugger.mjs';
import { TsfgDapServer } from '../../tooling/debugger/tsfg-dap.mjs';
import { compileTsFilesToCoreAndR05, ensureR05VmBinary } from '../../compiler/ts-driver.mjs';

test('R12 [HIGH-3] DAP InteractiveVmSession Semantics Parity vs tsfg-vm.exe: try/catch Cross-Call Unwinding, Captured Closures, i64 Arithmetic, String evaluate(), Per-File stackTrace & Fail-Closed Traps', async () => {
  const dir = path.join('E:\\tsfg-temp', 'r12-high3-dap-parity');
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  // 1. Cross-call `try/catch` unwinding parity (`mayFail` throws -> caught by caller!)
  const tryFile = path.join(dir, 'try_unwind.ts');
  await writeFile(
    tryFile,
    [
      'export function mayFail(x: i32): i32 {',
      '  if (x < 0) {',
      '    throw 77;',
      '  }',
      '  return x * 2;',
      '}',
      'export function main(x: i32): i32 {',
      '  let out: i32 = 0;',
      '  try {',
      '    out = mayFail(x);',
      '  } catch (e) {',
      '    out = 42;',
      '  }',
      '  return out;',
      '}',
    ].join('\n') + '\n',
    'utf8',
  );
  const dapTry = new TsfgDapServer();
  await dapTry.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dapTry.handleMessage({
    seq: 2,
    type: 'request',
    command: 'launch',
    arguments: { program: tryFile, entry: 'main', entries: ['main', 'mayFail'], args: ['-5'], stopOnEntry: true },
  });
  const tryEnd = await dapTry.handleMessage({ seq: 3, type: 'request', command: 'continue', arguments: { threadId: 1 } });
  assert.ok(tryEnd.some((m) => m.event === 'terminated'));
  assert.equal(dapTry.lastRun.vmResult.status, 'ok');
  assert.equal(dapTry.lastRun.vmResult.i32, 42);
  assert.equal(dapTry.interactive.state, 'terminated', 'Cross-call exception MUST be caught by caller try/catch!');
  assert.equal(dapTry.interactive.returnValue.val, dapTry.lastRun.vmResult.i32);

  // 2. Captured mutable closure invoked via `call_indirect` parity!
  const closureFile = path.join(dir, 'closure_cap.ts');
  await writeFile(
    closureFile,
    [
      'function makeAdder(seed: i32): (k: i32) => i32 {',
      '  let cur: i32 = seed;',
      '  function add(k: i32): i32 {',
      '    cur += k;',
      '    return cur;',
      '  }',
      '  return add;',
      '}',
      'export function main(base: i32, delta: i32): i32 {',
      '  const f: (k: i32) => i32 = makeAdder(base);',
      '  const a: i32 = f(4);',
      '  const b: i32 = f(delta);',
      '  return a + b;',
      '}',
    ].join('\n') + '\n',
    'utf8',
  );
  const dapCl = new TsfgDapServer();
  await dapCl.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dapCl.handleMessage({
    seq: 2,
    type: 'request',
    command: 'launch',
    arguments: { program: closureFile, entry: 'main', args: ['10', '14'], stopOnEntry: true },
  });
  const clEnd = await dapCl.handleMessage({ seq: 3, type: 'request', command: 'continue', arguments: { threadId: 1 } });
  assert.ok(clEnd.some((m) => m.event === 'terminated'));
  assert.equal(dapCl.lastRun.vmResult.status, 'ok');
  assert.equal(dapCl.lastRun.vmResult.i32, 42); // f(4)=14, f(14)=28 -> 14+28 = 42!
  assert.equal(dapCl.interactive.state, 'terminated');
  assert.equal(dapCl.interactive.returnValue.val, dapCl.lastRun.vmResult.i32);

  // 3. `i64` arithmetic parity + string literal `evaluate()`!
  const i64File = path.join(dir, 'i64_str.ts');
  await writeFile(
    i64File,
    [
      'export function main(a: i32, b: i32): i32 {',
      '  const x: i64 = 10000000000;',
      '  const y: i64 = 2500000000;',
      '  const z: i64 = (x + y) / 500000000;',
      '  const label: string = "tsfg";',
      '  const extra: i32 = a + b + 4;',
      '  if (z === 25 && label === "tsfg") {',
      '    return extra + 25;',
      '  }',
      '  return 0;',
      '}',
    ].join('\n') + '\n',
    'utf8',
  );
  const dapI64 = new TsfgDapServer();
  await dapI64.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dapI64.handleMessage({
    seq: 2,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: i64File }, breakpoints: [{ line: 7 }] },
  });
  const i64Launch = await dapI64.handleMessage({
    seq: 3,
    type: 'request',
    command: 'launch',
    arguments: { program: i64File, entry: 'main', args: ['10', '3'], stopOnEntry: false },
  });
  assert.ok(i64Launch.some((m) => m.event === 'stopped' && m.body.reason === 'breakpoint'));
  const evStrConcat = await dapI64.handleMessage({
    seq: 4,
    type: 'request',
    command: 'evaluate',
    arguments: { expression: '"ok:" + label', frameId: 1 },
  });
  assert.equal(evStrConcat[0].success, true);
  assert.equal(evStrConcat[0].body.result, '"ok:tsfg"');
  const evStrEq = await dapI64.handleMessage({
    seq: 5,
    type: 'request',
    command: 'evaluate',
    arguments: { expression: "label === 'tsfg'", frameId: 1 },
  });
  assert.equal(evStrEq[0].success, true);
  assert.equal(evStrEq[0].body.result, 'true');
  const evBig = await dapI64.handleMessage({
    seq: 6,
    type: 'request',
    command: 'evaluate',
    arguments: { expression: '100n + 23n', frameId: 1 },
  });
  assert.equal(evBig[0].success, true);
  assert.equal(evBig[0].body.result, '123');

  const i64End = await dapI64.handleMessage({ seq: 7, type: 'request', command: 'continue', arguments: { threadId: 1 } });
  assert.ok(i64End.some((m) => m.event === 'terminated'));
  assert.equal(dapI64.lastRun.vmResult.status, 'ok');
  assert.equal(dapI64.lastRun.vmResult.i32, 42);
  assert.equal(dapI64.interactive.returnValue.val, dapI64.lastRun.vmResult.i32);

  // 4. Multi-file per-function `source.path` tracking in `stackTrace`!
  const helperFile = path.join(dir, 'mod_helper.ts');
  const mainMultiFile = path.join(dir, 'mod_main.ts');
  await writeFile(helperFile, 'export function doubleIt(v: i32): i32 {\n  const r: i32 = v * 2;\n  return r;\n}\n', 'utf8');
  await writeFile(mainMultiFile, 'import { doubleIt } from "./mod_helper";\nexport function main(x: i32): i32 {\n  const y: i32 = doubleIt(x);\n  return y + 1;\n}\n', 'utf8');
  const dapMulti = new TsfgDapServer();
  await dapMulti.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dapMulti.handleMessage({
    seq: 2,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: mainMultiFile }, breakpoints: [{ line: 3 }] },
  });
  await dapMulti.handleMessage({
    seq: 3,
    type: 'request',
    command: 'launch',
    arguments: { program: mainMultiFile, entry: 'main', args: ['20'], stopOnEntry: false },
  });
  const si = await dapMulti.handleMessage({ seq: 4, type: 'request', command: 'stepIn', arguments: { threadId: 1 } });
  assert.ok(si.some((m) => m.event === 'stopped'));
  const stMulti = await dapMulti.handleMessage({ seq: 5, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.equal(stMulti[0].body.stackFrames.length, 2);
  assert.equal(path.basename(stMulti[0].body.stackFrames[0].source.path), 'mod_helper.ts');
  assert.equal(path.basename(stMulti[0].body.stackFrames[1].source.path), 'mod_main.ts');

  // 5. Fail-closed unimplemented opcode + init-function trap propagation (state MUST stay 'trapped', NEVER 'ready'!)
  const sess = dapTry.interactive;
  sess.decoded.functions[0].instructions.push({ op: 'nonexistent_opcode_999', dst: 0, a: 0, b: 0, imm32: 0, span: { start: 0, end: 1 } });
  sess.callStack = [];
  sess.state = 'ready';
  sess._pushFrame(0, [1], null);
  sess._currentFrame().pc = sess.decoded.functions[0].instructions.length - 1;
  const badStep = sess.stepInstruction();
  assert.equal(badStep.status, 'trapped');
  assert.match(badStep.code, /r05-unimplemented-opcode/);

  const initTrapFile = path.join(dir, 'init_trap.ts');
  await writeFile(
    initTrapFile,
    'function failInit(x: i32): i32 { return 10 / x; }\nconst g: i32 = failInit(0);\nexport function main(): i32 { return g; }\n',
    'utf8',
  );
  const dapInitTrap = new TsfgDapServer();
  await dapInitTrap.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  const initLaunch = await dapInitTrap.handleMessage({
    seq: 2,
    type: 'request',
    command: 'launch',
    arguments: { program: initTrapFile, entry: 'main', args: [], stopOnEntry: true },
  });
  assert.ok(initLaunch.some((m) => m.event === 'terminated'), 'Init trap MUST terminate instead of silently resetting state to ready!');
  assert.equal(dapInitTrap.interactive.state, 'trapped');
  assert.equal(dapInitTrap.interactive.trapCode, 'r01-t-divide-zero');

  await rm(dir, { recursive: true, force: true });
});

test('R12 [R2-HIGH-1] Generic Class nestedSpecTypeMap & Transitive Specialization (Box<T> + Wrapper<T> Detached Execution === 19)', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-r2-high1-nested-generic-class');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'wrap_lib');
  const appDir = path.join(root, 'wrap_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'lib.ts'),
    `
export class Box<T> {
  v: T;
  constructor(v: T) {
    this.v = v;
  }
  get(): T {
    return this.v;
  }
}
export class Wrapper<T> {
  inner: Box<T>;
  constructor(v: T) {
    this.inner = new Box<T>(v);
  }
  unwrap(): T {
    return this.inner.get();
  }
}
export class Echo<T> {
  seed: T;
  constructor(seed: T) {
    this.seed = seed;
  }
  make(v: T): T {
    const tmp: Box<T> = new Box<T>(v);
    return tmp.get();
  }
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'wrap_lib',
      version: '1.0.0',
      entries: ['lib.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const libBuilt = await buildTsfgProject(libDir, { outDir: pkgStore, cacheDir: path.join(root, 'lib-cache'), clean: true });
  await rm(libDir, { recursive: true, force: true });
  assert.equal(existsSync(libDir), false, 'Library .ts sources MUST be deleted before detached consumer build!');

  const loadedPkg = loadLocalPackage(libBuilt.outputs.tpkgBytes);
  assert.deepEqual(loadedPkg.genericTemplates.map((t) => t.name).sort(), ['Box', 'Echo', 'Wrapper']);
  assert.equal(
    JSON.stringify(loadedPkg.genericTemplates).includes('__TsfgTP_'),
    false,
    'Probe sentinel names (__TsfgTP_*) MUST NEVER leak into archived .tpkg generic templates!',
  );

  const wrapperTmpl = loadedPkg.genericTemplates.find((t) => t.name === 'Wrapper');
  assert.equal(wrapperTmpl.hirTemplate.typeDecl.fields[0].type, 'Box<$TP:T>');

  // Consumer ONLY imports Wrapper & Echo (NOT Box!) — transitive specialization MUST register Box<i32> automatically!
  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { Wrapper, Echo } from "wrap_lib";
export function runWrapper(): i32 {
  const w: Wrapper<i32> = new Wrapper<i32>(19);
  return w.unwrap();
}
export function runEcho(): i32 {
  const e: Echo<i32> = new Echo<i32>(1);
  return e.make(23);
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'wrap_app',
      version: '1.0.0',
      entries: ['main.ts'],
      dependencies: [
        { name: 'wrap_lib', packagePath: libBuilt.paths.tpkgPath, expectedAbiHash: libBuilt.outputs.abiHash },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  const vmExe = await ensureR05VmBinary();

  const run1 = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.runWrapper)], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(run1.status, 0, run1.stderr);
  assert.equal(JSON.parse(run1.stdout.trim()).i32, 19);

  const run2 = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.runEcho)], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(run2.status, 0, run2.stderr);
  assert.equal(JSON.parse(run2.stdout.trim()).i32, 23);

  await rm(root, { recursive: true, force: true });
});

test('R12 [R2-HIGH-2] Class Inheritance (extends + super(...)) in Detached .tpkg Materializer (new Derived(41).get() === 42)', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-r2-high2-inheritance');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'inh_lib');
  const appDir = path.join(root, 'inh_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'lib.ts'),
    `
export class Base {
  v: i32;
  constructor(v: i32) {
    this.v = v;
  }
  get(): i32 {
    return this.v;
  }
}
export class Derived extends Base {
  tag: i32;
  constructor(v: i32) {
    super(v + 1);
    this.tag = 7;
  }
}
export class Doubled extends Base {
  constructor(v: i32) {
    super(v);
  }
  override get(): i32 {
    return this.v * 2;
  }
}
export function marker(): i32 {
  return 1;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'inh_lib',
      version: '1.0.0',
      entries: ['lib.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const libBuilt = await buildTsfgProject(libDir, { outDir: pkgStore, cacheDir: path.join(root, 'lib-cache'), clean: true });
  await rm(libDir, { recursive: true, force: true });
  assert.equal(existsSync(libDir), false);

  const loadedPkg = loadLocalPackage(libBuilt.outputs.tpkgBytes);
  const materialized = materializeDetachedPackageModule(loadedPkg, { includeGenericTemplates: true, forV3: false });
  assert.doesNotMatch(materialized, /\bsuper\s*\(\s*this\b/, 'super_ctor MUST NOT emit `super(this, ...)`!');
  assert.match(materialized, /\bsuper\s*\(\s*\(v \+ 1\)\s*\)/);
  const derivedStart = materialized.indexOf('export class Derived extends Base {');
  const doubledStart = materialized.indexOf('export class Doubled extends Base {');
  assert.ok(derivedStart > materialized.indexOf('export class Base {'), 'Base class MUST emit before Derived!');
  const derivedBlock = materialized.slice(derivedStart, doubledStart);
  assert.doesNotMatch(derivedBlock, /^\s*v:\s*i32;/m, 'Derived class MUST NOT redeclare ancestor field `v`!');
  assert.match(derivedBlock, /^\s*tag:\s*i32;/m, 'Derived class MUST keep its own field `tag`!');

  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { Derived, Doubled } from "inh_lib";
export function runDerived(): i32 {
  return new Derived(41).get();
}
export function runDoubled(): i32 {
  return new Doubled(21).get();
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'inh_app',
      version: '1.0.0',
      entries: ['main.ts'],
      dependencies: [
        { name: 'inh_lib', packagePath: libBuilt.paths.tpkgPath, expectedAbiHash: libBuilt.outputs.abiHash },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  const vmExe = await ensureR05VmBinary();

  const runD = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.runDerived)], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(runD.status, 0, runD.stderr);
  assert.equal(JSON.parse(runD.stdout.trim()).i32, 42);

  const run2 = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.runDoubled)], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(run2.status, 0, run2.stderr);
  assert.equal(JSON.parse(run2.stdout.trim()).i32, 42);

  await rm(root, { recursive: true, force: true });
});

test('R12 [R2-MEDIUM-3] .d.ts-Only .tpkg Bare Imports, Standalone HIR Fail-Closed Errors & forV3=false Convert Materialization', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-r2-medium3-dts-hir-convert');
  await rm(root, { recursive: true, force: true });
  const convLibDir = path.join(root, 'conv_lib');
  const convAppDir = path.join(root, 'conv_app');
  const dtsAppDir = path.join(root, 'dts_app');
  const badDir = path.join(root, 'bad_standalone');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(convLibDir, { recursive: true });
  await mkdir(convAppDir, { recursive: true });
  await mkdir(dtsAppDir, { recursive: true });
  await mkdir(badDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  // 1. Standalone project with real TS type error MUST fail closed with `r12-hir-typecheck-failed`
  //    (NEVER silently seal `hirProgram: null`!)
  await writeFile(
    path.join(badDir, 'broken.ts'),
    'export function broken(): i32 {\n  const x: i32 = "not-a-number";\n  return x;\n}\n',
    'utf8',
  );
  await writeFile(
    path.join(badDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'bad_standalone',
      version: '1.0.0',
      entries: ['broken.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  await assert.rejects(
    () => buildTsfgProject(badDir, { outDir: path.join(root, 'bad-out'), cacheDir: path.join(root, 'bad-cache'), clean: true }),
    /r12-hir-typecheck-failed/,
  );

  // 2. `.tpkg` containing `convert` HIR nodes (via `toF64` / `toI32` / `toU32`) materializes cleanly with `forV3=false`
  //    AND compiles directly under `compileTsFilesToCoreAndR05` without `TS2304` or `r01-d-scalar-type`!
  await writeFile(
    path.join(convLibDir, 'lib.ts'),
    `
export function roundTripNum(n: i32): i32 {
  const f: f64 = toF64(n) + 0.75;
  const back: i32 = toI32(f);
  const u: u32 = toU32(back);
  return toI32(u);
}
`,
    'utf8',
  );
  await writeFile(
    path.join(convLibDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'conv_lib',
      version: '1.0.0',
      entries: ['lib.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  // Build library via standalone `--tsfg-hir-v1` + sealed `.tpkg` (note: `roundTripNum` uses Go HIR prelude `toF64`/`toI32`/`toU32`)
  const libHirBuilt = await buildTsfgProject(
    // Use a minimal concrete lib first to get valid abi/tmeta/bytecode, then seal with real HIR containing `convert` nodes!
    await (async () => {
      const seedDir = path.join(root, 'seed_lib');
      await mkdir(seedDir, { recursive: true });
      await writeFile(path.join(seedDir, 'seed.ts'), 'export function seedFn(x: i32): i32 { return x + 1; }\n', 'utf8');
      await writeFile(
        path.join(seedDir, 'tsfg.project.json'),
        JSON.stringify({
          name: 'seed_lib',
          version: '1.0.0',
          entries: ['seed.ts'],
          components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
          systems: [],
        }),
        'utf8',
      );
      return seedDir;
    })(),
    { outDir: path.join(root, 'seed-out'), cacheDir: path.join(root, 'seed-cache'), clean: true },
  );

  // Build real HIR containing `convert` nodes directly from `conv_lib/lib.ts` via Go frontend
  const convLibSrc = await readFile(path.join(convLibDir, 'lib.ts'), 'utf8');
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/project-and-pkg.mjs');
  const convHirResp = compileSourcesToTsfgHirV1([{ path: '/src/lib.ts', content: convLibSrc }], { rootFile: '/src/lib.ts' });
  assert.equal(convHirResp.status, 'ok');
  assert.ok(JSON.stringify(convHirResp.program).includes('"kind":"convert"'), 'HIR MUST contain real convert nodes!');

  const sealedConvPkg = sealLocalPackage({
    name: 'conv_lib',
    version: '1.0.0',
    abiBytes: libHirBuilt.outputs.abiBytes,
    abiHash: libHirBuilt.outputs.abiHash,
    tmetaBytes: libHirBuilt.outputs.tmetaBytes,
    bytecodeBytes: libHirBuilt.outputs.bytecodeBytes,
    dtsDeclarations: 'export declare function roundTripNum(n: i32): i32;\n',
    zigBindings: libHirBuilt.outputs.zigBindings,
    exports: ['roundTripNum'],
    hirProgram: convHirResp.program,
    genericTemplates: [],
  });
  const convPkgPath = path.join(pkgStore, 'conv_lib.tpkg');
  await writeFile(convPkgPath, sealedConvPkg.bytes);
  await rm(convLibDir, { recursive: true, force: true });

  // Direct verification: `materializeDetachedPackageModule(..., { forV3: false })` compiles cleanly in `compileTsFilesToCoreAndR05`!
  const loadedConvPkg = loadLocalPackage(sealedConvPkg.bytes);
  const matConv = materializeDetachedPackageModule(loadedConvPkg, { forV3: false, includeGenericTemplates: false });
  const directConvCompile = compileTsFilesToCoreAndR05(
    [{ path: '/src/conv.ts', content: matConv }],
    { rootFile: '/src/conv.ts', entries: ['roundTripNum'], entry: 'roundTripNum', disableCanonicalLower: true },
  );
  const vmExe = await ensureR05VmBinary();
  const directRun = spawnSync(vmExe, ['--run', String(directConvCompile.exportsByName.get('roundTripNum')), '--args', '42'], {
    input: directConvCompile.bytes,
    encoding: 'utf8',
  });
  assert.equal(directRun.status, 0, directRun.stderr);
  assert.equal(JSON.parse(directRun.stdout.trim()).i32, 42);

  // Consumer project importing `roundTripNum` from detached `conv_lib.tpkg` executes cleanly too!
  await writeFile(
    path.join(convAppDir, 'main.ts'),
    'import { roundTripNum } from "conv_lib";\nexport function main(x: i32): i32 {\n  return roundTripNum(x);\n}\n',
    'utf8',
  );
  await writeFile(
    path.join(convAppDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'conv_app',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'main',
      dependencies: [{ name: 'conv_lib', packagePath: convPkgPath, expectedAbiHash: libHirBuilt.outputs.abiHash }],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  const convAppBuilt = await buildTsfgProject(convAppDir, { outDir: path.join(root, 'conv-app-out'), cacheDir: path.join(root, 'conv-app-cache'), clean: true });
  const convAppRun = spawnSync(vmExe, ['--run', String(convAppBuilt.outputs.exportIndices.main), '--args', '42'], {
    input: convAppBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(convAppRun.status, 0, convAppRun.stderr);
  assert.equal(JSON.parse(convAppRun.stdout.trim()).i32, 42);

  // 3. `.d.ts`-only `.tpkg` (`hirProgram: null, genericTemplates: []`): bare package import resolves cleanly
  //    EVEN WHEN consumer implements `SharedMarker` and calls `readMarker(m: SharedMarker)` (NO `TS2307`/`TS2304`!)
  const sealedDtsOnly = sealLocalPackage({
    name: 'dts_only_pkg',
    version: '1.0.0',
    abiBytes: libHirBuilt.outputs.abiBytes,
    abiHash: libHirBuilt.outputs.abiHash,
    tmetaBytes: libHirBuilt.outputs.tmetaBytes,
    bytecodeBytes: libHirBuilt.outputs.bytecodeBytes,
    dtsDeclarations: 'export interface SharedMarker { readonly id: i32; }\nexport declare const ABI_TAG: "v1";\n',
    zigBindings: libHirBuilt.outputs.zigBindings,
    exports: ['seedFn'],
    hirProgram: null,
    genericTemplates: [],
  });
  const dtsPkgPath = path.join(pkgStore, 'dts_only_pkg.tpkg');
  await writeFile(dtsPkgPath, sealedDtsOnly.bytes);

  await writeFile(
    path.join(dtsAppDir, 'main.ts'),
    `
import { SharedMarker } from "dts_only_pkg";
export class ConcreteMarker implements SharedMarker {
  readonly id: i32;
  constructor(id: i32) {
    this.id = id;
  }
}
export function readMarker(m: SharedMarker): i32 {
  return m.id;
}
export function main(x: i32): i32 {
  const cm: ConcreteMarker = new ConcreteMarker(x + 1);
  return readMarker(cm);
}
`,
    'utf8',
  );
  await writeFile(
    path.join(dtsAppDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'dts_app',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'main',
      dependencies: [{ name: 'dts_only_pkg', packagePath: dtsPkgPath, expectedAbiHash: libHirBuilt.outputs.abiHash }],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  const dtsAppBuilt = await buildTsfgProject(dtsAppDir, { outDir: path.join(root, 'dts-app-out'), cacheDir: path.join(root, 'dts-app-cache'), clean: true });
  const dtsRun = spawnSync(vmExe, ['--run', String(dtsAppBuilt.outputs.exportIndices.main), '--args', '41'], {
    input: dtsAppBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(dtsRun.status, 0, dtsRun.stderr);
  assert.equal(JSON.parse(dtsRun.stdout.trim()).i32, 42);

  await rm(root, { recursive: true, force: true });
});

test('R12 [R2-MEDIUM-4] InteractiveVmSession Exact conv_scalar (0..25) Parity & evaluate() Zero-Divisor + MIN_I32/-1 + Mixed u32/u64 Handling', async () => {
  const dir = path.join('E:\\tsfg-temp', 'r12-r2-medium4-conv-eval');
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });

  const file = path.join(dir, 'eval_div.ts');
  await writeFile(
    file,
    [
      'export function main(z: i32, negOne: i32): i32 {',
      '  const minI32: i32 = -2147483648;',
      '  const minI64: i64 = -9223372036854775808;',
      '  const z64: i64 = 0;',
      '  const negOne64: i64 = -1;',
      '  const uVar: u32 = 10;',
      '  const uZero: u32 = 0;',
      '  const u64A: u64 = 100;',
      '  const u64B: u64 = 25;',
      '  return z + negOne + 1;',
      '}',
    ].join('\n') + '\n',
    'utf8',
  );

  const dap = new TsfgDapServer();
  await dap.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  await dap.handleMessage({
    seq: 2,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: file }, breakpoints: [{ line: 10 }] },
  });
  const launched = await dap.handleMessage({
    seq: 3,
    type: 'request',
    command: 'launch',
    arguments: { program: file, entry: 'main', args: ['0', '-1'], stopOnEntry: false },
  });
  assert.ok(launched.some((m) => m.event === 'stopped' && m.body.reason === 'breakpoint'));

  // 1. `evaluate()` MUST fail closed with explicit Division by zero on i32, mixed u32/literal 0, i64, and u64 `/` and `%`!
  const divZeroI32 = await dap.handleMessage({ seq: 4, type: 'request', command: 'evaluate', arguments: { expression: '1 / z', frameId: 1 } });
  assert.equal(divZeroI32[0].success, false);
  assert.match(divZeroI32[0].message, /Division by zero/);

  const remZeroI32 = await dap.handleMessage({ seq: 5, type: 'request', command: 'evaluate', arguments: { expression: '1 % z', frameId: 1 } });
  assert.equal(remZeroI32[0].success, false);
  assert.match(remZeroI32[0].message, /Division by zero/);

  const divZeroU32Lit = await dap.handleMessage({ seq: 51, type: 'request', command: 'evaluate', arguments: { expression: 'uVar / 0', frameId: 1 } });
  assert.equal(divZeroU32Lit[0].success, false);
  assert.match(divZeroU32Lit[0].message, /Division by zero/);

  const remZeroU32Lit = await dap.handleMessage({ seq: 52, type: 'request', command: 'evaluate', arguments: { expression: 'uVar % 0', frameId: 1 } });
  assert.equal(remZeroU32Lit[0].success, false);
  assert.match(remZeroU32Lit[0].message, /Division by zero/);

  const divZeroLitU32 = await dap.handleMessage({ seq: 53, type: 'request', command: 'evaluate', arguments: { expression: '10 / uZero', frameId: 1 } });
  assert.equal(divZeroLitU32[0].success, false);
  assert.match(divZeroLitU32[0].message, /Division by zero/);

  const u64Add = await dap.handleMessage({ seq: 54, type: 'request', command: 'evaluate', arguments: { expression: 'u64A + u64B', frameId: 1 } });
  assert.equal(u64Add[0].success, true);
  assert.equal(u64Add[0].body.result, '125');

  const u64Cmp = await dap.handleMessage({ seq: 55, type: 'request', command: 'evaluate', arguments: { expression: 'u64A > u64B', frameId: 1 } });
  assert.equal(u64Cmp[0].success, true);
  assert.equal(u64Cmp[0].body.result, 'true');

  const divZeroU64 = await dap.handleMessage({ seq: 56, type: 'request', command: 'evaluate', arguments: { expression: 'u64A / 0', frameId: 1 } });
  assert.equal(divZeroU64[0].success, false);
  assert.match(divZeroU64[0].message, /Division by zero/);

  const divZeroI64 = await dap.handleMessage({ seq: 6, type: 'request', command: 'evaluate', arguments: { expression: '10n / z64', frameId: 1 } });
  assert.equal(divZeroI64[0].success, false);
  assert.match(divZeroI64[0].message, /Division by zero/);

  const remZeroI64 = await dap.handleMessage({ seq: 7, type: 'request', command: 'evaluate', arguments: { expression: '10n % z64', frameId: 1 } });
  assert.equal(remZeroI64[0].success, false);
  assert.match(remZeroI64[0].message, /Division by zero/);

  // 2. `MIN_I32 / -1 === -2147483648`, `MIN_I32 % -1 === 0`, `MIN_I64 / -1n === -9223372036854775808`, `MIN_I64 % -1n === 0`!
  const minDivI32 = await dap.handleMessage({ seq: 8, type: 'request', command: 'evaluate', arguments: { expression: 'minI32 / negOne', frameId: 1 } });
  assert.equal(minDivI32[0].success, true);
  assert.equal(minDivI32[0].body.result, '-2147483648');

  const minRemI32 = await dap.handleMessage({ seq: 9, type: 'request', command: 'evaluate', arguments: { expression: 'minI32 % negOne', frameId: 1 } });
  assert.equal(minRemI32[0].success, true);
  assert.equal(minRemI32[0].body.result, '0');

  const minDivI64 = await dap.handleMessage({ seq: 10, type: 'request', command: 'evaluate', arguments: { expression: 'minI64 / negOne64', frameId: 1 } });
  assert.equal(minDivI64[0].success, true);
  assert.equal(minDivI64[0].body.result, '-9223372036854775808');

  const minRemI64 = await dap.handleMessage({ seq: 11, type: 'request', command: 'evaluate', arguments: { expression: 'minI64 % negOne64', frameId: 1 } });
  assert.equal(minRemI64[0].success, true);
  assert.equal(minRemI64[0].body.result, '0');

  // 3. Direct InteractiveVmSession `conv_scalar` (ConvCode 0..25) verification against merged M2 `tsfg-bytecode.zig` & `tsfg-vm.zig`!
  const sess = dap.interactive;
  const runConv = (convCode, srcTv) => {
    const fn = sess.decoded.functions[0];
    const pcIdx = fn.instructions.length;
    fn.instructions.push({ op: 'conv_scalar', dst: 1, a: 0, b: 0, imm32: convCode, span: { start: 0, end: 1 } });
    sess.callStack = [];
    sess.state = 'ready';
    sess.trapCode = null;
    sess._pushFrame(0, [0, 0], null);
    const frame = sess._currentFrame();
    frame.regs[0] = srcTv;
    frame.pc = pcIdx;
    const stepRes = sess.stepInstruction();
    return { stepRes, dst: frame.regs[1] };
  };

  // Checked conversions (0..9) + narrowing traps (`r01-t-narrow`)
  assert.deepEqual(runConv(0, { tag: 'i32', val: 127 }).dst, { tag: 'i32', val: 127 });
  assert.equal(runConv(0, { tag: 'i32', val: 128 }).stepRes.code, 'r01-t-narrow');
  assert.equal(runConv(0, { tag: 'f64', val: Number.NaN }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(1, { tag: 'i32', val: -32768 }).dst, { tag: 'i32', val: -32768 });
  assert.equal(runConv(1, { tag: 'i32', val: 40000 }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(2, { tag: 'f64', val: 42.9 }).dst, { tag: 'i32', val: 42 });
  assert.equal(runConv(2, { tag: 'f64', val: Number.POSITIVE_INFINITY }).stepRes.code, 'r01-t-narrow');
  assert.equal(runConv(2, { tag: 'f64', val: 3000000000 }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(3, { tag: 'i32', val: -42 }).dst, { tag: 'i64', val: -42n });
  assert.equal(runConv(3, { tag: 'u64', val: 1n << 63n }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(4, { tag: 'i32', val: 255 }).dst, { tag: 'u32', val: 255 });
  assert.equal(runConv(4, { tag: 'i32', val: -1 }).stepRes.code, 'r01-t-narrow');
  assert.equal(runConv(5, { tag: 'i32', val: 70000 }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(6, { tag: 'f64', val: 4294967295 }).dst, { tag: 'u32', val: 4294967295 });
  assert.equal(runConv(7, { tag: 'i64', val: -1n }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(7, { tag: 'u32', val: 99 }).dst, { tag: 'u64', val: 99n });
  assert.equal(runConv(8, { tag: 'f64', val: 1e308 }).stepRes.code, 'r01-t-narrow');
  assert.deepEqual(runConv(8, { tag: 'f64', val: 1.5 }).dst, { tag: 'f32', val: 1.5 });
  assert.deepEqual(runConv(9, { tag: 'i32', val: 42 }).dst, { tag: 'f64', val: 42 });

  // Wrap conversions (10..17)
  assert.deepEqual(runConv(10, { tag: 'i32', val: 255 }).dst, { tag: 'i32', val: -1 });
  assert.deepEqual(runConv(11, { tag: 'i32', val: 65535 }).dst, { tag: 'i32', val: -1 });
  assert.deepEqual(runConv(12, { tag: 'u32', val: 0xffffffff }).dst, { tag: 'i32', val: -1 });
  assert.deepEqual(runConv(13, { tag: 'u64', val: (1n << 64n) - 1n }).dst, { tag: 'i64', val: -1n });
  assert.deepEqual(runConv(14, { tag: 'i32', val: -1 }).dst, { tag: 'u32', val: 255 });
  assert.deepEqual(runConv(15, { tag: 'i32', val: -1 }).dst, { tag: 'u32', val: 65535 });
  assert.deepEqual(runConv(16, { tag: 'i32', val: -1 }).dst, { tag: 'u32', val: 4294967295 });
  assert.deepEqual(runConv(17, { tag: 'i64', val: -1n }).dst, { tag: 'u64', val: (1n << 64n) - 1n });

  // IEEE-754 little-endian bit reinterpretations (18..25)
  assert.deepEqual(runConv(18, { tag: 'f32', val: 1.0 }).dst, { tag: 'u32', val: 0x3f800000 });
  assert.deepEqual(runConv(19, { tag: 'u32', val: 0x3f800000 }).dst, { tag: 'f32', val: 1.0 });
  assert.deepEqual(runConv(20, { tag: 'f64', val: 1.0 }).dst, { tag: 'u64', val: 0x3ff0000000000000n });
  assert.deepEqual(runConv(21, { tag: 'u64', val: 0x3ff0000000000000n }).dst, { tag: 'f64', val: 1.0 });
  assert.deepEqual(runConv(22, { tag: 'f32', val: -2.0 }).dst, { tag: 'i32', val: -1073741824 });
  assert.deepEqual(runConv(23, { tag: 'i32', val: -1073741824 }).dst, { tag: 'f32', val: -2.0 });
  assert.deepEqual(runConv(24, { tag: 'f64', val: -2.0 }).dst, { tag: 'i64', val: -4611686018427387904n });
  assert.deepEqual(runConv(25, { tag: 'i64', val: -4611686018427387904n }).dst, { tag: 'f64', val: -2.0 });

  // Invalid conv code MUST trap fail-closed
  assert.equal(runConv(99, { tag: 'i32', val: 0 }).stepRes.code, 'r05-invalid-conv-scalar:99');

  await rm(dir, { recursive: true, force: true });
});

test('R12 [R3-HIGH-1] forV3=false Convert Materialization: Unsigned->Signed Wrap (-1), Dynamic f64->f32 (1e10), Float Truncation Bounds (127.9), i64 & Reinterpret', async () => {
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/project-and-pkg.mjs');
  const vmExe = await ensureR05VmBinary();

  const cases = [
    {
      name: 'wrapU32ToI8',
      src: 'export function wrapU32ToI8(): i32 { return toI32(wrapI8(toU32(255))); }\n',
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(vmJson.i32, -1, 'toI32(wrapI8(toU32(255))) MUST be -1 (not 127 from u32 underflow!)');
      },
    },
    {
      name: 'f64ToF32Big',
      src: 'export function f64ToF32Big(): f32 { return toF32(10000000000.0); }\n',
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(vmJson.f32Bits, '501502f9', 'toF32(1e10) MUST equal IEEE-754 0x501502f9 (1e10), NOT clamped to 2^31!');
      },
    },
    {
      name: 'floatTruncBounds',
      src: 'export function floatTruncBounds(): i32 { const a: i32 = toI32(127.9); const b: i32 = toI32(toI8(127.9)); const c: i32 = toI32(toI8(-128.9)); return a + b + c; }\n',
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(vmJson.i32, 126, '127 + 127 + (-128) === 126');
      },
    },
    {
      name: 'i64RoundTrip',
      src: 'export function i64RoundTrip(n: i32): i32 { const big: i64 = toI64(n); return toI32(big); }\n',
      args: ['-42'],
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(vmJson.i32, -42);
      },
    },
    {
      name: 'f32ReinterpretBits',
      src: 'export function f32ReinterpretBits(): u32 { return f32ToU32Bits(toF32(1.0)); }\n',
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(vmJson.u32, 0x3f800000, 'f32ToU32Bits(1.0) MUST be 0x3f800000!');
      },
    },
    {
      name: 'wrapI32NegOneToU64',
      src: 'export function wrapI32NegOneToU64(x: i32): u64 { return wrapU64(x); }\n',
      args: ['-1'],
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(BigInt('0x' + vmJson.f64Bits), 18446744073709551615n, 'wrapU64(-1 as i32) MUST be 0xffffffffffffffff!');
      },
    },
    {
      name: 'wrapI32MinToU64',
      src: 'export function wrapI32MinToU64(x: i32): u64 { return wrapU64(x); }\n',
      args: ['-2147483648'],
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(BigInt('0x' + vmJson.f64Bits), 18446744071562067968n, 'wrapU64(-2147483648 as i32) MUST be 0xffffffff80000000!');
      },
    },
    {
      name: 'wrapI64MinToU64',
      src: 'export function wrapI64MinToU64(): u64 { const m: i64 = -9223372036854775808; return wrapU64(m); }\n',
      check: (vmJson) => {
        assert.equal(vmJson.status, 'ok');
        assert.equal(BigInt('0x' + vmJson.f64Bits), 9223372036854775808n, 'wrapU64(minInt(i64)) MUST be 0x8000000000000000!');
      },
    },
  ];

  for (const tc of cases) {
    const hirResp = compileSourcesToTsfgHirV1([{ path: '/src/lib.ts', content: tc.src }], { rootFile: '/src/lib.ts' });
    assert.equal(hirResp.status, 'ok', `${tc.name} HIR failed: ${JSON.stringify(hirResp.diagnostics)}`);
    const mat = materializeDetachedPackageModule(
      { name: tc.name, version: '1.0.0', digest: 'd', hirProgram: hirResp.program, genericTemplates: [] },
      { forV3: false, includeGenericTemplates: false },
    );
    assert.doesNotMatch(mat, /\b(?:toI64|toI32|toI8|toF32|wrapI8|wrapU64|f32ToU32Bits)\s*\(/, `${tc.name} MUST NOT leak undeclared prelude conversion calls under forV3=false!`);
    const compiled = compileTsFilesToCoreAndR05(
      [{ path: `/src/${tc.name}.ts`, content: mat }],
      { rootFile: `/src/${tc.name}.ts`, entries: [tc.name], entry: tc.name, disableCanonicalLower: true },
    );
    const cliArgs = ['--run', String(compiled.exportsByName.get(tc.name))];
    if (tc.args) cliArgs.push('--args', tc.args.join(','));
    const run = spawnSync(vmExe, cliArgs, { input: compiled.bytes, encoding: 'utf8' });
    assert.equal(run.status, 0, `${tc.name} VM failed: ${run.stderr}`);
    tc.check(JSON.parse(run.stdout.trim()));
  }
});

test('R12 [R3-MEDIUM-2] 3-Level Class Inheritance (GrandBase -> Mid super.bump() -> Leaf) Skips Copied Ancestor Methods & Executes Mid.bump() ONCE', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-r3-medium2-3level-inh');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'inh3_lib');
  const appDir = path.join(root, 'inh3_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'lib.ts'),
    `
export class GrandBase {
  v: i32;
  constructor(v: i32) {
    this.v = v;
  }
  bump(): i32 {
    return this.v;
  }
}
export class Mid extends GrandBase {
  m: i32;
  constructor(v: i32, m: i32) {
    super(v);
    this.m = m;
  }
  override bump(): i32 {
    return super.bump() + this.m;
  }
}
export class Leaf extends Mid {
  constructor(v: i32, m: i32) {
    super(v, m);
  }
}
export function marker(): i32 {
  return 1;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'inh3_lib',
      version: '1.0.0',
      entries: ['lib.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  // Build seed ABI/tmeta/bytecode + archive real HIR (with 3-level `super.bump()`) into `.tpkg`
  const seedDir = path.join(root, 'seed_lib');
  await mkdir(seedDir, { recursive: true });
  await writeFile(path.join(seedDir, 'seed.ts'), 'export function marker(): i32 { return 1; }\n', 'utf8');
  await writeFile(
    path.join(seedDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'inh3_lib',
      version: '1.0.0',
      entries: ['seed.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  const seedBuilt = await buildTsfgProject(seedDir, { outDir: path.join(root, 'seed-out'), cacheDir: path.join(root, 'seed-cache'), clean: true });
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/project-and-pkg.mjs');
  const libHir = compileSourcesToTsfgHirV1([{ path: '/src/lib.ts', content: await readFile(path.join(libDir, 'lib.ts'), 'utf8') }], { rootFile: '/src/lib.ts' });
  assert.equal(libHir.status, 'ok');

  const sealedPkg = sealLocalPackage({
    name: 'inh3_lib',
    version: '1.0.0',
    abiBytes: seedBuilt.outputs.abiBytes,
    abiHash: seedBuilt.outputs.abiHash,
    tmetaBytes: seedBuilt.outputs.tmetaBytes,
    bytecodeBytes: seedBuilt.outputs.bytecodeBytes,
    dtsDeclarations: 'export declare class GrandBase { v: i32; constructor(v: i32); bump(): i32; }\nexport declare class Mid extends GrandBase { m: i32; constructor(v: i32, m: i32); bump(): i32; }\nexport declare class Leaf extends Mid { constructor(v: i32, m: i32); }\n',
    zigBindings: seedBuilt.outputs.zigBindings,
    exports: ['marker'],
    hirProgram: libHir.program,
    genericTemplates: [],
  });
  const pkgPath = path.join(pkgStore, 'inh3_lib.tpkg');
  await writeFile(pkgPath, sealedPkg.bytes);
  await rm(libDir, { recursive: true, force: true });
  assert.equal(existsSync(libDir), false);

  // Verify `materializeDetachedPackageModule(..., { forV3: false })` SKIPS inherited `bump()` on `Leaf`!
  const loadedPkg = loadLocalPackage(sealedPkg.bytes);
  const matFull = materializeDetachedPackageModule(loadedPkg, { forV3: false, includeGenericTemplates: false });
  const leafStart = matFull.indexOf('export class Leaf extends Mid {');
  assert.ok(leafStart >= 0);
  const leafEnd = matFull.indexOf('export function marker', leafStart);
  const leafBlock = matFull.slice(leafStart, leafEnd > leafStart ? leafEnd : undefined);
  assert.doesNotMatch(leafBlock, /\bbump\s*\(/, 'Leaf MUST NOT copy inherited un-overridden Mid.bump() method!');

  // Detached consumer executing `new Leaf(10, 5).bump()` MUST return 15 (Mid.bump() executed ONCE, NOT 20!)
  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { Leaf } from "inh3_lib";
export function runLeaf(): i32 {
  return new Leaf(10, 5).bump();
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'inh3_app',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'runLeaf',
      dependencies: [
        { name: 'inh3_lib', packagePath: pkgPath, expectedAbiHash: seedBuilt.outputs.abiHash },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  const vmExe = await ensureR05VmBinary();
  const vmRun = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.runLeaf)], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(vmRun.status, 0, vmRun.stderr);
  assert.equal(JSON.parse(vmRun.stdout.trim()).i32, 15, 'new Leaf(10, 5).bump() MUST execute Mid.bump() ONCE (10 + 5 === 15, NOT 20!)');

  await rm(root, { recursive: true, force: true });
});
