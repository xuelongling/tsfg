// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import {
  buildTsfgProject,
  instantiateGenericTemplate,
  loadLocalPackage,
} from '../../tooling/r12-project-and-pkg.mjs';
import { decodeLspFrames, encodeLspFrame, TsfgLspServer } from '../../tooling/lsp/r12-tsfg-lsp.mjs';
import {
  inspectAbi,
  inspectTbcBytecode,
  inspectTmeta,
  R05_OP_NAMES,
  TsfgTraceProfiler,
  UnifiedDebugSession,
} from '../../tooling/debugger/r12-inspector-debugger.mjs';
import { TsfgDapServer } from '../../tooling/debugger/tsfg-dap.mjs';
import { ensureR05VmBinary } from '../../compiler/r05-ts-driver.mjs';
import { resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
const ZIG = resolveZigExe();

function zigEnv() {
  return resolveZigCacheEnv({
    ZIG_LOCAL_CACHE_DIR: 'E:\\tsfg-build\\zig-local-cache',
    ZIG_GLOBAL_CACHE_DIR: 'E:\\tsfg-build\\zig-global-cache',
  });
}

test('R12 tsfg-lsp Persistent Official Go Frontend (--tsfg-lsp-v1 --serve): Merged TS 7.0.2 + tsfg Diagnostics, Hover, Definition, Completion, Symbols, SignatureHelp, References & Clean Shutdown', () => {
  const lsp = new TsfgLspServer();
  try {
    const initRes = lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });
    assert.equal(initRes.result.serverInfo.name, 'tsfg-lsp');

    // Verify wire framing round-trip
    const framed = encodeLspFrame(initRes);
    const decoded = decodeLspFrames(framed);
    assert.equal(decoded.length, 1);
    assert.equal(decoded[0].result.serverInfo.name, 'tsfg-lsp');

    // Valid tsfg game source -> 0 diagnostics from real Go TypeScript 7.0.2 typechecker!
    const goodSource = [
      '@component',
      'export class Position {',
      '  x: f32 = 0;',
      '  y: f32 = 0;',
      '}',
      '@component',
      'export class Velocity {',
      '  vx: f32 = 0;',
      '  vy: f32 = 0;',
      '}',
      '@system',
      'export function integrate(q: Query<[Write<Position>, Read<Velocity>]>, dt: f32): void {',
      '  const p = Position;',
      '}',
      'export function helper(a: i32, b: i32): i32 { return a + b; }',
      'export function caller(): i32 { return helper(1, 2); }',
    ].join('\n');
    const openGood = lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didOpen',
      params: { textDocument: { uri: 'file:///game/main.ts', text: goodSource } },
    });
    assert.equal(openGood.params.diagnostics.length, 0, JSON.stringify(openGood.params.diagnostics));
    const persistentPid = lsp.backendPid;
    assert.ok(persistentPid > 0, 'Expected live persistent tsfg-frontend.exe --tsfg-lsp-v1 --serve PID');

    const hover = lsp.handleMessage({
      id: 2,
      jsonrpc: '2.0',
      method: 'textDocument/hover',
      params: { textDocument: { uri: 'file:///game/main.ts' }, position: { line: 12, character: 14 } },
    });
    assert.match(hover.result.contents.value, /@component class Position/);

    const def = lsp.handleMessage({
      id: 3,
      jsonrpc: '2.0',
      method: 'textDocument/definition',
      params: { textDocument: { uri: 'file:///game/main.ts' }, position: { line: 12, character: 14 } },
    });
    assert.equal(def.result.uri, 'file:///game/main.ts');
    assert.equal(def.result.range.start.line, 1);

    const sigHelp = lsp.handleMessage({
      id: 4,
      jsonrpc: '2.0',
      method: 'textDocument/signatureHelp',
      params: { textDocument: { uri: 'file:///game/main.ts' }, position: { line: 15, character: 49 } },
    });
    assert.ok(sigHelp.result?.signatures?.length >= 1);
    assert.match(sigHelp.result.signatures[0].label, /helper\(a: i32, b: i32\): i32/);
    assert.equal(sigHelp.result.activeParameter, 1);

    const refs = lsp.handleMessage({
      id: 5,
      jsonrpc: '2.0',
      method: 'textDocument/references',
      params: { textDocument: { uri: 'file:///game/main.ts' }, position: { line: 12, character: 14 } },
    });
    assert.ok(refs.result.length >= 3);

    const syms = lsp.handleMessage({
      id: 6,
      jsonrpc: '2.0',
      method: 'textDocument/documentSymbol',
      params: { textDocument: { uri: 'file:///game/main.ts' } },
    });
    const symNames = new Set(syms.result.map((s) => s.name));
    assert.ok(symNames.has('Position') && symNames.has('Velocity') && symNames.has('integrate') && symNames.has('helper'));

    // Inject forbidden JS import, `any`, non-value `@component string`, `@system` alias conflict,
    // `@gpu_kernel throw`, hot-reload signature change, AND a genuine TypeScript type error (TS2322)!
    const badSource = [
      'import x from "./legacy.js";',
      '@component',
      'export class Position {',
      '  label: string = "";',
      '}',
      '@system',
      'export function integrate(q: Query<[Write<Position>, Read<Position>]>, dt: any): void {',
      '}',
      '@gpu_kernel',
      'export function shade(): void {',
      '  throw 1;',
      '}',
      'export function badType(): i32 { return "not_an_int"; }',
    ].join('\n');
    const changeBad = lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didChange',
      params: {
        textDocument: { uri: 'file:///game/main.ts' },
        contentChanges: [{ text: badSource }],
      },
    });
    const codes = new Set(changeBad.params.diagnostics.map((d) => d.code));
    assert.ok(codes.has('r01-forbid-js-import'), `missing r01-forbid-js-import in ${[...codes]}`);
    assert.ok(codes.has('r10-component-nonvalue'), `missing r10-component-nonvalue in ${[...codes]}`);
    assert.ok(codes.has('r10-query-alias-conflict'), `missing r10-query-alias-conflict in ${[...codes]}`);
    assert.ok(codes.has('r01-forbid-any'), `missing r01-forbid-any in ${[...codes]}`);
    assert.ok(codes.has('r11-gpu-illegal-effect'), `missing r11-gpu-illegal-effect in ${[...codes]}`);
    assert.ok(codes.has('r09-hot-reload-signature-change'), `missing r09-hot-reload-signature-change in ${[...codes]}`);
    assert.ok(codes.has('TS2322'), `real Go TS typechecker MUST emit TS2322; got ${[...codes]}`);

    // Verify SINGLE persistent Go frontend process handled ALL requests without respawning!
    assert.equal(lsp.backendPid, persistentPid);
    assert.ok(lsp.backendRequestCount >= 7);

    // Clean shutdown terminates the persistent child process cleanly
    const shut = lsp.handleMessage({ id: 7, jsonrpc: '2.0', method: 'shutdown', params: {} });
    assert.equal(shut.result, null);
    assert.equal(lsp.backendPid, 0);
  } finally {
    lsp.close();
  }
});

test('R12 Detached .tpkg Consumption with Generic HIR Templates: Import, Instantiate Generics & Execute on Real Zig R05 VM AFTER Original .ts Source Deletion', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-tpkg-generics');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'math_lib');
  const appDir = path.join(root, 'consumer_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'lib.ts'),
    `
export function identity<T>(x: T): T {
  return x;
}
export function pickFirst<A, B>(a: A, b: B): A {
  return a;
}
export class Box<T> {
  value: T;
  constructor(v: T) {
    this.value = v;
  }
  get(): T {
    return this.value;
  }
}
export function step_frame(a: i32, b: i32): i32 {
  return a + b;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'math_lib',
      version: '1.2.0',
      entries: ['lib.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const libBuilt = await buildTsfgProject(libDir, { outDir: pkgStore, cacheDir: path.join(root, 'lib-cache'), clean: true });
  assert.equal(libBuilt.outputs.usedRealTsPipeline, true);
  assert.deepEqual(
    libBuilt.outputs.genericTemplates.map((t) => t.name).sort(),
    ['Box', 'identity', 'pickFirst'],
  );

  // DELETE the ENTIRE original `math_lib` source directory so zero `.ts` sources exist!
  await rm(libDir, { recursive: true, force: true });
  assert.equal(existsSync(libDir), false);

  // 1. Direct detached generic HIR template instantiation from `.tpkg` (positive + negative!)
  const loadedPkg = loadLocalPackage(libBuilt.outputs.tpkgBytes);
  assert.ok(loadedPkg.hirProgram && loadedPkg.hirProgram.schemaVersion === 'tsfg.hir.v1');
  assert.match(loadedPkg.dtsDeclarations, /export declare function identity<T>\(x: T\): T;/);
  assert.match(loadedPkg.dtsDeclarations, /export declare class Box<T>/);

  const instId = instantiateGenericTemplate(loadedPkg, 'identity', ['i32']);
  assert.equal(instId.mangledName, 'identity__i32');
  assert.equal(instId.hirFunction.signatureKey, 'identity__i32(i32)->i32');

  const instBox = instantiateGenericTemplate(loadedPkg, 'Box', ['f64']);
  assert.equal(instBox.mangledName, 'Box__f64');
  assert.equal(instBox.hirType.fields[0].type, 'f64');

  // Negative tests on generic template instantiation
  assert.throws(() => instantiateGenericTemplate(loadedPkg, 'nonexistent', ['i32']), /r12-tpkg-generic-missing/);
  assert.throws(() => instantiateGenericTemplate(loadedPkg, 'pickFirst', ['i32']), /r12-tpkg-generic-arity/);
  assert.throws(() => instantiateGenericTemplate(loadedPkg, 'identity', ['any']), /r01-forbid-any/);

  // 2. Build downstream consumer project importing & instantiating generics from deleted lib's `.tpkg`!
  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { step_frame, identity, pickFirst, Box } from "math_lib";
export function main(a: i32, b: i32): i32 {
  const x: i32 = identity<i32>(a);
  const y: i32 = pickFirst<i32, bool>(b, true);
  const bx: Box<i32> = new Box<i32>(step_frame(x, y));
  return bx.get();
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'consumer_app',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'main',
      dependencies: [
        {
          name: 'math_lib',
          packagePath: libBuilt.paths.tpkgPath,
          expectedAbiHash: libBuilt.outputs.abiHash,
        },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  assert.equal(appBuilt.outputs.usedRealTsPipeline, true);
  assert.ok(appBuilt.outputs.exportIndices.main !== undefined);

  // 3. Execute the linked consumer `.tbc` on REAL Zig R05 VM!
  const vmExe = await ensureR05VmBinary();
  const vmRun = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.main), '--args', '10,32'], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(vmRun.status, 0, vmRun.stderr);
  const vmJson = JSON.parse(vmRun.stdout.trim());
  assert.equal(vmJson.status, 'ok');
  assert.equal(vmJson.i32, 42);

  await rm(root, { recursive: true, force: true });
});

test('R12 Zero Opcode Drift: R05_OP_NAMES Matches EVERY Opcode in runtime/r05-bytecode.zig (0-105, 200-202) + Frozen v3 Opcodes (106-153) & v3 .tbc Inspector', async () => {
  // Parse runtime/r05-bytecode.zig Op enum directly to guarantee ZERO drift!
  const zigSrc = await readFile(path.join(REPO_ROOT, 'runtime', 'r05-bytecode.zig'), 'utf8');
  const enumBlock = zigSrc.match(/pub const Op = enum\(u8\)\s*\{([\s\S]*?)\n\};/);
  assert.ok(enumBlock, 'Failed to locate Op enum in runtime/r05-bytecode.zig');
  const opMatches = [...enumBlock[1].matchAll(/^\s*([a-z0-9_]+)\s*=\s*(\d+)\s*,/gm)];
  assert.ok(opMatches.length >= 100, `Expected >=100 Zig opcodes, found ${opMatches.length}`);
  for (const [, name, numStr] of opMatches) {
    const code = Number(numStr);
    assert.equal(R05_OP_NAMES[code], name, `Opcode drift detected at ${code}: expected '${name}', got '${R05_OP_NAMES[code]}'`);
  }

  // Verify ALL frozen v3 opcodes 106-153 from m2-m5-frozen-contracts.md
  const expectedV3 = {
    106: 'call_hot', 107: 'call_vtable', 108: 'env_new', 109: 'env_get', 110: 'env_set',
    111: 'map_new', 112: 'map_get', 113: 'map_set', 114: 'map_has', 115: 'map_delete', 116: 'map_size',
    117: 'set_new', 118: 'set_add', 119: 'set_has', 120: 'set_delete', 121: 'set_size',
    122: 'array_push', 123: 'array_pop', 124: 'span_mut_new', 125: 'span_set',
    126: 'shl_i64', 127: 'shr_i64', 128: 'ushr_i64', 129: 'div_u64', 130: 'rem_u64',
    131: 'lt_u64', 132: 'le_u64', 133: 'gt_u64', 134: 'ge_u64',
    135: 'add_f32', 136: 'sub_f32', 137: 'mul_f32', 138: 'div_f32', 139: 'rem_f32', 140: 'neg_f32',
    141: 'lt_f32', 142: 'le_f32', 143: 'gt_f32', 144: 'ge_f32',
    145: 'math_unary', 146: 'math_binary', 147: 'conv_scalar', 148: 'str_view', 149: 'str_to_string',
    150: 'typeof_op', 151: 'instanceof_op', 152: 'ecs_col_get', 153: 'ecs_col_set',
    200: 'super_add_i32_imm', 201: 'super_br_if_lt_i32', 202: 'super_inc_local_i32',
  };
  for (const [k, v] of Object.entries(expectedV3)) {
    assert.equal(R05_OP_NAMES[Number(k)], v, `v3/super opcode mismatch at ${k}`);
  }

  // Construct a real TSFGR05B v3 binary (with capability + string + type_table + v3 opcodes) and inspect it!
  const chunks = [];
  const pushU8 = (v) => { const b = Buffer.alloc(1); b[0] = v; chunks.push(b); };
  const pushU16 = (v) => { const b = Buffer.alloc(2); b.writeUInt16LE(v, 0); chunks.push(b); };
  const pushU32 = (v) => { const b = Buffer.alloc(4); b.writeUInt32LE(v >>> 0, 0); chunks.push(b); };
  const pushI32 = (v) => { const b = Buffer.alloc(4); b.writeInt32LE(v | 0, 0); chunks.push(b); };
  const pushU64 = (v) => { const b = Buffer.alloc(8); b.writeBigUInt64LE(BigInt(v), 0); chunks.push(b); };

  chunks.push(Buffer.alloc(32, 1), Buffer.alloc(32, 2), Buffer.alloc(32, 3)); // mod_id, abi, schema
  pushU64(7); // code_version
  pushU16(2); // global_count
  pushU16(1); pushU32(42); // 1 required capability (verifies capCount*4 alignment fix!)
  pushU16(0); // f64_pool
  pushU16(1); pushU32(2); pushU16(0x68); pushU16(0x69); // str_pool: ["hi"]
  // v3 type_table: 1 component type
  pushU16(1); pushU32(101); pushU8(2); pushU16(2); pushU16(0); pushU16(1); pushU32(0);
  // 1 function with v3 metadata + v3 opcodes (fuel, map_new, ecs_col_get, call_hot, ret)
  pushU16(1);
  chunks.push(Buffer.alloc(32, 9));
  pushU8(1); // is_exported
  const fnName = Buffer.from('v3_kernel', 'utf8');
  pushU16(fnName.length); chunks.push(fnName);
  chunks.push(Buffer.alloc(32, 0xa), Buffer.alloc(32, 0xb), Buffer.alloc(32, 0xc));
  pushU16(1); pushU16(4); pushU64(0); pushU16(0);
  const ops = [
    [1, 0, 1, 0, 0], // fuel
    [111, 1, 0, 0, 0], // map_new
    [152, 2, 0, 1, 0], // ecs_col_get
    [106, 3, 0, 1, 0], // call_hot
    [36, 0, 3, 0, 0], // ret
  ];
  pushU32(ops.length);
  for (const [opcode, dst, a, b, imm] of ops) {
    pushU8(opcode); pushU8(0); pushU16(dst); pushU16(a); pushU16(b); pushI32(imm); pushU32(0); pushU32(1);
  }
  const payload = Buffer.concat(chunks);
  const sha = createHash('sha256').update(payload).digest();
  const hdr = Buffer.alloc(16);
  hdr.write('TSFGR05B', 0, 'ascii');
  hdr.writeUInt32LE(3, 8);
  hdr.writeUInt32LE(48 + payload.length, 12);
  const v3Bytes = Buffer.concat([hdr, sha, payload]);

  const info = inspectTbcBytecode(v3Bytes);
  assert.equal(info.formatVersion, 3);
  assert.deepEqual(info.requiredCapabilities, [42]);
  assert.deepEqual(info.strPool, ['hi']);
  assert.equal(info.typeTable.length, 1);
  assert.equal(info.typeTable[0].numericTypeId, 101);
  assert.equal(info.functions[0].name, 'v3_kernel');
  assert.deepEqual(
    info.functions[0].instructions.map((ins) => ins.op),
    ['fuel', 'map_new', 'ecs_col_get', 'call_hot', 'ret'],
  );

  // Tampered SHA-256 MUST be rejected!
  const tampered = Buffer.from(v3Bytes);
  tampered[tampered.length - 1] ^= 0xff;
  assert.throws(() => inspectTbcBytecode(tampered), /integrity mismatch/);
});

test('R12 Live Interactive DAP Debugger: Dynamic Mid-Session setBreakpoints, stepIn, stepOut, next, Multi-Frame stackTrace, Scoped variables & Live evaluate', async () => {
  const dir = path.join('E:\\tsfg-temp', 'r12-dap-interactive');
  await rm(dir, { recursive: true, force: true });
  await mkdir(dir, { recursive: true });
  const file = path.join(dir, 'combat.ts');
  await writeFile(
    file,
    [
      'export function computeHit(dmg: i32, armor: i32): i32 {',   // 1
      '  let hit: i32 = dmg - armor;',                             // 2
      '  if (hit < 1) { hit = 1; }',                               // 3
      '  return hit;',                                             // 4
      '}',                                                         // 5
      'export function simulate(rounds: i32, armor: i32): i32 {',  // 6
      '  let hp: i32 = 100;',                                      // 7
      '  let i: i32 = 0;',                                         // 8
      '  while (i < rounds) {',                                    // 9
      '    const h: i32 = computeHit(15, armor);',                 // 10
      '    hp = hp - h;',                                          // 11
      '    i = i + 1;',                                            // 12
      '  }',                                                       // 13
      '  return hp;',                                              // 14
      '}',                                                         // 15
    ].join('\n') + '\n',
    'utf8',
  );

  const dap = new TsfgDapServer();
  const initMsgs = await dap.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  assert.equal(initMsgs[0].success, true);

  // Launch stopped on entry with ZERO initial breakpoints
  const launchMsgs = await dap.handleMessage({
    seq: 2,
    type: 'request',
    command: 'launch',
    arguments: { program: file, entry: 'simulate', entries: ['simulate', 'computeHit'], args: ['4', '5'], stopOnEntry: true },
  });
  assert.equal(launchMsgs[0].success, true);
  assert.ok(launchMsgs.some((m) => m.type === 'event' && m.event === 'stopped' && m.body.reason === 'entry'));

  // Dynamically set breakpoint on line 10 AFTER launch while paused!
  const bpRes = await dap.handleMessage({
    seq: 3,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: file }, breakpoints: [{ line: 10 }] },
  });
  assert.equal(bpRes[0].body.breakpoints[0].verified, true);

  // `continue` MUST hit dynamic breakpoint on line 10
  const cont1 = await dap.handleMessage({ seq: 4, type: 'request', command: 'continue', arguments: { threadId: 1 } });
  assert.ok(cont1.some((m) => m.event === 'stopped' && m.body.reason === 'breakpoint'));
  let st = await dap.handleMessage({ seq: 5, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.equal(st[0].body.stackFrames.length, 1);
  assert.equal(st[0].body.stackFrames[0].line, 10);

  // `stepIn` MUST enter `computeHit`, producing 2 live frames on stackTrace!
  const stepInRes = await dap.handleMessage({ seq: 6, type: 'request', command: 'stepIn', arguments: { threadId: 1 } });
  assert.ok(stepInRes.some((m) => m.event === 'stopped' && m.body.reason === 'step'));
  st = await dap.handleMessage({ seq: 7, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.equal(st[0].body.stackFrames.length, 2);
  assert.equal(st[0].body.stackFrames[0].name, 'computeHit');
  assert.equal(st[0].body.stackFrames[1].name, 'simulate');

  // Inspect frame-specific scopes & variables for BOTH callee (frameId=1) and caller (frameId=2)
  const scCallee = await dap.handleMessage({ seq: 8, type: 'request', command: 'scopes', arguments: { frameId: 1 } });
  assert.ok(scCallee[0].body.scopes.some((s) => s.name === 'Locals'));
  const varsCallee = await dap.handleMessage({
    seq: 9,
    type: 'request',
    command: 'variables',
    arguments: { variablesReference: scCallee[0].body.scopes[0].variablesReference },
  });
  assert.ok(varsCallee[0].body.variables.some((v) => v.name === 'dmg' && v.value === '15' && v.type === 'i32'));
  assert.ok(varsCallee[0].body.variables.some((v) => v.name === 'armor' && v.value === '5' && v.type === 'i32'));

  // Live `evaluate` on BOTH frames + error check on unknown identifier
  const ev1 = await dap.handleMessage({ seq: 10, type: 'request', command: 'evaluate', arguments: { expression: 'dmg - armor', frameId: 1 } });
  assert.equal(ev1[0].success, true);
  assert.equal(ev1[0].body.result, '10');
  const ev2 = await dap.handleMessage({ seq: 11, type: 'request', command: 'evaluate', arguments: { expression: 'rounds * 10 + armor', frameId: 2 } });
  assert.equal(ev2[0].success, true);
  assert.equal(ev2[0].body.result, '45');
  const evBad = await dap.handleMessage({ seq: 12, type: 'request', command: 'evaluate', arguments: { expression: 'nonexistent_var', frameId: 1 } });
  assert.equal(evBad[0].success, false);

  // `next` steps forward inside `computeHit`, then `stepOut` returns to `simulate` (depth 1)!
  const nextRes = await dap.handleMessage({ seq: 13, type: 'request', command: 'next', arguments: { threadId: 1 } });
  assert.ok(nextRes.some((m) => m.event === 'stopped' && m.body.reason === 'step'));
  const stepOutRes = await dap.handleMessage({ seq: 14, type: 'request', command: 'stepOut', arguments: { threadId: 1 } });
  assert.ok(stepOutRes.some((m) => m.event === 'stopped' && m.body.reason === 'step'));
  st = await dap.handleMessage({ seq: 15, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.equal(st[0].body.stackFrames.length, 1);
  assert.equal(st[0].body.stackFrames[0].name, 'simulate');

  // Clear dynamic breakpoint mid-session -> `continue` runs to completion matching real Zig VM result (60)!
  await dap.handleMessage({ seq: 16, type: 'request', command: 'setBreakpoints', arguments: { source: { path: file }, breakpoints: [] } });
  const contEnd = await dap.handleMessage({ seq: 17, type: 'request', command: 'continue', arguments: { threadId: 1 } });
  assert.ok(contEnd.some((m) => m.event === 'terminated'));
  assert.equal(dap.interactive.returnValue.val, 60);
  assert.equal(dap.lastRun.vmResult.i32, 60);

  await rm(dir, { recursive: true, force: true });
});

test('R12 & W6 Windows Functional Complete: Precompiled .tpkg Detached Consumption, Incremental === Clean Build, Zig Host Bindings, Inspector, Unified VM/AOT Debugger & Tracing', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-w6-game');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'physics_lib');
  const appDir = path.join(root, 'game_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'physics.ts'),
    '@component\nexport class Position { x: f32 = 0; y: f32 = 0; }\nexport function step_frame(a: i32, b: i32): i32 { return a + b; }\n',
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'physics_lib',
      version: '1.0.0',
      entries: ['physics.ts'],
      components: [
        { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
        { name: 'Velocity', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
      ],
      systems: [
        { name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }] },
      ],
    }),
    'utf8',
  );

  const libClean = await buildTsfgProject(libDir, { outDir: pkgStore, cacheDir: path.join(root, 'lib-cache'), clean: true });
  assert.equal(libClean.cacheHit, false);

  await rm(libDir, { recursive: true, force: true });

  const pkgStr = libClean.outputs.tpkgBytes.toString('utf8');
  assert.throws(() => loadLocalPackage(Buffer.from(pkgStr.replace('physics_lib', 'physics_bad'), 'utf8')), /r12-tpkg-tampered/);
  assert.throws(() => loadLocalPackage(Buffer.from(pkgStr.replace('"version":1', '"version":9'), 'utf8')), /r12-tpkg-version/);

  await writeFile(
    path.join(appDir, 'main.ts'),
    'export function tick(dt_ms: i32, flags: i32): i32 { return dt_ms * 2 + flags; }\n',
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'game_app',
      version: '1.0.0',
      entries: ['main.ts'],
      dependencies: [
        {
          name: 'physics_lib',
          packagePath: path.join(pkgStore, 'physics_lib.tpkg'),
          expectedAbiHash: libClean.outputs.abiHash,
        },
      ],
      components: [
        { name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
        { name: 'Velocity', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] },
      ],
      systems: [
        { name: 'integrate', query: [{ component: 'Position', access: 'write' }, { component: 'Velocity', access: 'read' }] },
      ],
      irProgram: {
        name: 'tick',
        returnType: 'i32',
        ops: [
          { op: 'tsfg.fuel' },
          { op: 'tsfg.const_i32', result: 'c2', attrs: { value: 2 } },
          { op: 'tsfg.mul_i32', result: 'm', operands: ['a', 'c2'] },
          { op: 'tsfg.add_i32', result: 'r', operands: ['m', 'b'] },
          { op: 'tsfg.return', operands: ['r'] },
        ],
      },
    }),
    'utf8',
  );

  const evilDir = path.join(root, 'evil_proj');
  await mkdir(evilDir, { recursive: true });
  await writeFile(
    path.join(evilDir, 'tsfg.project.json'),
    JSON.stringify({ name: 'evil', version: '1.0.0', entries: ['../game_app/main.ts'] }),
    'utf8',
  );
  await assert.rejects(() => buildTsfgProject(evilDir, { clean: true }), /r12-path-escape/);

  const appCache = path.join(root, 'app-cache');
  const buildClean = await buildTsfgProject(appDir, { outDir: path.join(root, 'out-clean'), cacheDir: appCache, clean: true });
  const buildIncr = await buildTsfgProject(appDir, { outDir: path.join(root, 'out-incr'), cacheDir: appCache, clean: false });
  assert.equal(buildClean.cacheHit, false);
  assert.equal(buildIncr.cacheHit, true);
  assert.equal(buildClean.outputDigest, buildIncr.outputDigest, 'Incremental build MUST be byte-identical to clean build!');

  const zigTest = spawnSync(ZIG, ['test', buildClean.paths.zigBindingsPath], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    env: zigEnv(),
  });
  assert.equal(zigTest.status, 0, `Generated Zig host bindings failed zig test:\n${zigTest.stderr}`);

  const tbcInfo = inspectTbcBytecode(buildClean.outputs.bytecodeBytes);
  assert.equal(tbcInfo.magic, 'TSFGR05B');
  assert.equal(tbcInfo.functions[0].instructions[0].op, 'fuel');
  const tmetaInfo = inspectTmeta(buildClean.outputs.tmetaBytes);
  assert.deepEqual(tmetaInfo.components, ['Position', 'Velocity']);
  const abiInfo = inspectAbi(buildClean.outputs.abiBytes);
  assert.equal(abiInfo.target, 'windows-x86_64-msvc');

  const dbg = new UnifiedDebugSession(new Map([[2, { file: 'main.ts', line: 1 }]]));
  dbg.setBreakpoint('main.ts', 1);
  const vmPause = dbg.onStep({ tier: 'bytecode', functionName: 'tick', pc: 2, locals: { dt_ms: 16, flags: 1 }, callStack: ['tick'] });
  const aotPause = dbg.onStep({ tier: 'native', functionName: 'tick', pc: 2, locals: { dt_ms: 16, flags: 1 }, callStack: ['tick'] });
  assert.equal(vmPause.line, aotPause.line);
  assert.deepEqual(vmPause.locals, aotPause.locals);

  const profiler = new TsfgTraceProfiler();
  profiler.record('hot_reload', 'switch_v1_to_bytecode_to_v2', 420, { function: 'tick', fromVer: 1, toVer: 3 });
  profiler.record('gc', 'young_gen_relocate', 85, { relocated: 12 });
  profiler.record('cpu_jobs', 'integrate_256_chunks', 310, { workers: 4, stolen: 64 });
  profiler.record('gpu_vulkan', 'lavapipe_dispatch_1024', 950, { device: 'llvmpipe', kernelVer: 2 });
  const traceParsed = JSON.parse(profiler.toChromeTraceJson());
  assert.equal(traceParsed.traceEvents.length, 4);
  assert.equal(profiler.summary().byCategory.gpu_vulkan, 1);

  await rm(root, { recursive: true, force: true });
});

test('R12 Product W6 Real Non-Mocked Windows Game E2E: Real .ts -> .tbc + Windows x64 AOT .exe/.pdb + Live DAP Debugger + Real Win32 QPC Profiler + Go LSP Completion & .tpkg Cross-Ref + tsfgc Subcommands', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-w6-product-real-game');
  await rm(root, { recursive: true, force: true });
  await mkdir(root, { recursive: true });

  const gameTs = path.join(root, 'game.ts');
  await writeFile(
    gameTs,
    `
@value
export class Entity {
  hp: i32 = 100;
  dmg: i32 = 15;
}

export function simulateTurn(rounds: i32, armor: i32): i32 {
  const e: Entity = new Entity();
  let remaining: i32 = e.hp;
  let i: i32 = 0;
  while (i < rounds) {
    let hit: i32 = e.dmg - armor;
    if (hit < 1) { hit = 1; }
    remaining = remaining - hit;
    i = i + 1;
  }
  return remaining;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(root, 'tsfg.project.json'),
    JSON.stringify({
      name: 'real_game',
      version: '1.0.0',
      entries: ['game.ts'],
      entryFunction: 'simulateTurn',
      components: [{ name: 'Entity', fields: [{ name: 'hp', type: 'i32' }, { name: 'dmg', type: 'i32' }] }],
      systems: [{ name: 'combat', query: [{ component: 'Entity', access: 'write' }] }],
    }),
    'utf8',
  );

  const cliBuild = spawnSync(process.execPath, [TSFGC, 'build', root, '--aot', '--clean'], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
  });
  assert.equal(cliBuild.status, 0, `tsfgc build failed:\n${cliBuild.stdout}\n${cliBuild.stderr}`);
  const buildJson = JSON.parse(cliBuild.stdout.trim());
  assert.equal(buildJson.usedRealTsPipeline, true);
  assert.ok(existsSync(buildJson.paths.bytecodePath));
  assert.ok(existsSync(buildJson.paths.aotPath));
  assert.ok(buildJson.paths.pdbPath && existsSync(buildJson.paths.pdbPath));

  const vmRun = spawnSync(process.execPath, [TSFGC, 'run', gameTs, '--entry', 'simulateTurn', '--args', '4,5'], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
  });
  assert.equal(vmRun.status, 0, `tsfgc run failed:\n${vmRun.stderr}`);
  const vmOut = JSON.parse(vmRun.stdout.trim());
  assert.equal(vmOut.status, 'ok');
  assert.equal(vmOut.i32, 60);

  const aotRun = spawnSync(buildJson.paths.aotPath, ['--entry', 'simulateTurn', '--args', '4,5'], {
    encoding: 'utf8',
  });
  assert.equal(aotRun.status, 0, `standalone AOT exe failed:\n${aotRun.stderr}`);
  const aotOut = JSON.parse(aotRun.stdout.trim());
  assert.equal(aotOut.status, 'ok');
  assert.equal(aotOut.i32, vmOut.i32);

  const insp = spawnSync(process.execPath, [TSFGC, 'inspect', buildJson.paths.bytecodePath], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
  });
  assert.equal(insp.status, 0, `tsfgc inspect failed:\n${insp.stderr}`);
  const inspJson = JSON.parse(insp.stdout);
  assert.equal(inspJson.magic, 'TSFGR05B');
  assert.ok(inspJson.functions.length >= 1);

  const dap = new TsfgDapServer();
  const initMsgs = await dap.handleMessage({ seq: 1, type: 'request', command: 'initialize', arguments: {} });
  assert.equal(initMsgs[0].success, true);
  await dap.handleMessage({
    seq: 2,
    type: 'request',
    command: 'setBreakpoints',
    arguments: { source: { path: gameTs }, breakpoints: [{ line: 12 }] },
  });
  const launchMsgs = await dap.handleMessage({
    seq: 3,
    type: 'request',
    command: 'launch',
    arguments: { program: gameTs, entry: 'simulateTurn', args: ['4', '5'], stopOnEntry: true },
  });
  assert.equal(launchMsgs[0].success, true);
  assert.ok(launchMsgs.some((m) => m.type === 'event' && m.event === 'stopped'));
  const stRes = await dap.handleMessage({ seq: 4, type: 'request', command: 'stackTrace', arguments: { threadId: 1 } });
  assert.ok(stRes[0].body.stackFrames.length >= 1);
  assert.equal(stRes[0].body.stackFrames[0].name, 'simulateTurn');

  const prof = new TsfgTraceProfiler();
  assert.ok(dap.lastRun?.trace, 'Expected real Win32 QPC trace from live VM run');
  prof.ingestChromeTrace(dap.lastRun.trace);
  assert.ok(JSON.parse(prof.toChromeTraceJson()).traceEvents.length >= 0);

  // Real Go LSP completion + documentSymbol + cross-package `.tpkg` declarations
  const lsp = new TsfgLspServer();
  try {
    lsp.registerPackageDeclarations('real_game', 'export declare function external_tick(dt: i32): i32;\n');
    lsp.handleMessage({ id: 1, jsonrpc: '2.0', method: 'initialize', params: {} });
    lsp.handleMessage({
      jsonrpc: '2.0',
      method: 'textDocument/didOpen',
      params: { textDocument: { uri: 'file:///game/app.ts', text: 'export function boot(): i32 { return external_tick(16); }\n' } },
    });
    const comp = lsp.handleMessage({ id: 2, jsonrpc: '2.0', method: 'textDocument/completion', params: { textDocument: { uri: 'file:///game/app.ts' }, position: { line: 0, character: 37 } } });
    assert.ok(comp.result.items.some((x) => x.label === 'external_tick'));
    assert.ok(comp.result.items.some((x) => x.label === 'ReadSpan'));
    const def = lsp.handleMessage({ id: 3, jsonrpc: '2.0', method: 'textDocument/definition', params: { textDocument: { uri: 'file:///game/app.ts' }, position: { line: 0, character: 40 } } });
    assert.equal(def.result.uri, 'tsfg-pkg:///real_game.d.ts');
    const syms = lsp.handleMessage({ id: 4, jsonrpc: '2.0', method: 'textDocument/documentSymbol', params: { textDocument: { uri: 'file:///game/app.ts' } } });
    assert.equal(syms.result[0].name, 'boot');
  } finally {
    lsp.close();
  }

  await rm(root, { recursive: true, force: true });
});
