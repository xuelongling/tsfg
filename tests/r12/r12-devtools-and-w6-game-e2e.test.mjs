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
  emitHirExpr,
  emitHirStmts,
  instantiateGenericTemplate,
  loadLocalPackage,
  materializeDetachedPackageModule,
  sealLocalPackage,
} from '../../tooling/r12-project-and-pkg.mjs';
import { decodeLspFrames, encodeLspFrame, TsfgLspServer } from '../../tooling/lsp/r12-tsfg-lsp.mjs';
import {
  inspectAbi,
  inspectTbcBytecode,
  inspectTmeta,
  InteractiveVmSession,
  R05_OP_NAMES,
  TsfgTraceProfiler,
  UnifiedDebugSession,
} from '../../tooling/debugger/r12-inspector-debugger.mjs';
import { TsfgDapServer } from '../../tooling/debugger/tsfg-dap.mjs';
import { compileTsFilesToCoreAndR05, ensureR05VmBinary } from '../../compiler/r05-ts-driver.mjs';
import { resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const TSFGC = path.join(REPO_ROOT, 'tooling', 'tsfgc.mjs');
const ZIG = resolveZigExe();

function zigEnv() {
  return resolveZigCacheEnv({
    ZIG_LOCAL_CACHE_DIR: process.env.ZIG_LOCAL_CACHE_DIR ?? 'E:\\tsfg-build\\m5-worktree\\zig-local-cache',
    ZIG_GLOBAL_CACHE_DIR: process.env.ZIG_GLOBAL_CACHE_DIR ?? 'E:\\tsfg-build\\zig-global-cache',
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
  // 2 functions matching exact M2/M3 wire order:
  // fn_id (32B) -> param_count (u16) -> reg_count (u16) -> ref_reg_mask (u64)
  // -> v3 metadata (is_exported u8, name_len u16, name_utf8, sig_hash 32B, effect_hash 32B, capture_layout_hash 32B)
  // -> handlers -> ops
  pushU16(2);
  // Function 0: `v3_kernel` — executes real v3 Map opcodes (map_new, const_i32, map_set, map_get, ret -> 42!)
  chunks.push(Buffer.alloc(32, 9));
  pushU16(0); pushU16(5); pushU64(0);
  pushU8(1); // is_exported
  const fnName = Buffer.from('v3_kernel', 'utf8');
  pushU16(fnName.length); chunks.push(fnName);
  chunks.push(Buffer.alloc(32, 0xa), Buffer.alloc(32, 0xb), Buffer.alloc(32, 0xc));
  pushU16(0); // handler_count
  const ops0 = [
    [1, 0, 1, 0, 0],   // fuel
    [111, 1, 0, 0, 0], // map_new r1
    [2, 2, 0, 0, 7],   // const_i32 r2 = 7
    [2, 3, 0, 0, 42],  // const_i32 r3 = 42
    [113, 3, 1, 2, 0], // map_set: map=r1(a), key=r2(b), val=r3(dst)
    [112, 4, 1, 2, 0], // map_get: dst=r4, map=r1(a), key=r2(b)
    [36, 0, 4, 0, 0],  // ret r4
  ];
  pushU32(ops0.length);
  for (const [opcode, dst, a, b, imm] of ops0) {
    pushU8(opcode); pushU8(0); pushU16(dst); pushU16(a); pushU16(b); pushI32(imm); pushU32(0); pushU32(1);
  }
  // Function 1: `v3_ecs_stub` — covers ecs_col_get + call_hot v3 opcodes
  chunks.push(Buffer.alloc(32, 10));
  pushU16(1); pushU16(4); pushU64(0);
  pushU8(1); // is_exported
  const fn1Name = Buffer.from('v3_ecs_stub', 'utf8');
  pushU16(fn1Name.length); chunks.push(fn1Name);
  chunks.push(Buffer.alloc(32, 0xd), Buffer.alloc(32, 0xe), Buffer.alloc(32, 0xf));
  pushU16(0); // handler_count
  const ops1 = [
    [1, 0, 1, 0, 0],   // fuel
    [152, 2, 0, 1, 0], // ecs_col_get
    [106, 3, 0, 0, 0], // call_hot fn 0 (0 args)
    [36, 0, 3, 0, 0],  // ret
  ];
  pushU32(ops1.length);
  for (const [opcode, dst, a, b, imm] of ops1) {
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
  assert.equal(info.functions.length, 2);
  assert.equal(info.functions[0].name, 'v3_kernel');
  assert.equal(info.functions[0].paramCount, 0);
  assert.equal(info.functions[0].regCount, 5);
  assert.equal(info.functions[0].isExported, true);
  assert.deepEqual(
    info.functions[0].instructions.map((ins) => ins.op),
    ['fuel', 'map_new', 'const_i32', 'const_i32', 'map_set', 'map_get', 'ret'],
  );
  assert.equal(info.functions[1].name, 'v3_ecs_stub');
  assert.deepEqual(
    info.functions[1].instructions.map((ins) => ins.op),
    ['fuel', 'ecs_col_get', 'call_hot', 'ret'],
  );

  // Verify LIVE against M2 `tsfg-r05-vm.exe --verify-only` AND `--run 0` (proves zero binary wire drift with M2/M3!)
  const vmExe = await ensureR05VmBinary();
  const v3Verify = spawnSync(vmExe, ['--verify-only'], { input: v3Bytes, encoding: 'utf8' });
  assert.equal(v3Verify.status, 0, `tsfg-r05-vm.exe --verify-only failed: ${v3Verify.stderr || v3Verify.stdout}`);
  const verifyJson = JSON.parse(v3Verify.stdout.trim());
  assert.equal(verifyJson.status, 'verified');
  assert.equal(verifyJson.version, 3);
  assert.equal(verifyJson.functions, 2);
  assert.equal(verifyJson.types, 1);

  const v3Run = spawnSync(vmExe, ['--run', '0'], { input: v3Bytes, encoding: 'utf8' });
  assert.equal(v3Run.status, 0, `tsfg-r05-vm.exe --run 0 failed: ${v3Run.stderr || v3Run.stdout}`);
  const v3RunJson = JSON.parse(v3Run.stdout.trim());
  assert.equal(v3RunJson.status, 'ok');
  assert.equal(v3RunJson.i32, 42);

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

test('R12 [HIGH-1] Complete Fail-Closed .tpkg HIR Materializer (for/try-catch/classes/interfaces/@system) & Untouched Consumer for-Loop Execution (main(5) === 20)', async () => {
  // 1. Fail-closed verification: unrecognized HIR stmt/expr kinds MUST throw (NEVER silently skip or return '0'!)
  assert.throws(() => emitHirStmts([{ kind: 'unknown_bogus_stmt' }]), /r12-hir-unsupported-stmt/);
  assert.throws(() => emitHirExpr({ kind: 'unknown_bogus_expr' }), /r12-hir-unsupported-expr/);

  const root = path.join('E:\\tsfg-temp', 'r12-high1-tpkg-for-try');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'algo_lib');
  const appDir = path.join(root, 'app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(pkgStore, { recursive: true });

  await writeFile(
    path.join(libDir, 'algo.ts'),
    `
export interface Metric {
  weight: i32;
}
export class Counter {
  value: i32;
  constructor(v: i32) {
    this.value = v;
  }
  get(): i32 {
    return this.value;
  }
}
export function id<T>(x: T): T {
  return x;
}
export function sumTo(n: i32): i32 {
  let acc: i32 = 0;
  for (let i: i32 = 1; i <= n; i = i + 1) {
    acc = acc + i;
  }
  return acc;
}
export function safeRun(x: i32): i32 {
  try {
    if (x < 0) {
      throw 99;
    }
    return x;
  } catch (e) {
    return 0;
  }
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'algo_lib',
      version: '1.0.0',
      entries: ['algo.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const libBuilt = await buildTsfgProject(libDir, { outDir: pkgStore, cacheDir: path.join(root, 'lib-cache'), clean: true });
  // DELETE original library `.ts` sources completely!
  await rm(libDir, { recursive: true, force: true });
  assert.equal(existsSync(libDir), false);

  const loadedPkg = loadLocalPackage(libBuilt.outputs.tpkgBytes);
  // Concrete non-component class & interface MUST appear in `.d.ts`!
  assert.match(loadedPkg.dtsDeclarations, /export declare interface Metric/);
  assert.match(loadedPkg.dtsDeclarations, /export declare class Counter/);
  // Detached materialization preserves `for` and `try/catch`!
  const mat = materializeDetachedPackageModule(loadedPkg);
  assert.match(mat, /\bfor\s*\(/);
  assert.match(mat, /\btry\s*\{/);
  assert.match(mat, /\bcatch\s*\(/);

  // Also verify `@system` / `@gpu_kernel` preservation in `materializeDetachedPackageModule`
  const synthPkg = {
    name: 'kernel_pkg',
    version: '1.0.0',
    digest: 'sha256:test',
    genericTemplates: [],
    hirProgram: {
      types: [],
      globals: [],
      functions: [
        {
          id: 'fn:sys',
          name: 'moveSys',
          kind: 'ecs_system',
          exported: true,
          params: [{ name: 'q', type: 'Query<[Write<Position>]>' }],
          returnType: 'void',
          body: [{ kind: 'ecs_for_query', expr: { kind: 'local', name: 'q' }, iterVars: ['p'], body: [] }],
        },
        {
          id: 'fn:gpu',
          name: 'shadeKernel',
          kind: 'gpu_kernel',
          exported: true,
          params: [],
          returnType: 'void',
          body: [{ kind: 'var', name: 'gid', type: 'u32', mutable: false, expr: { kind: 'gpu_builtin', op: 'gpuGlobalInvocationIdX' } }],
        },
      ],
    },
  };
  const matKernels = materializeDetachedPackageModule(synthPkg);
  assert.match(matKernels, /@system\nexport function moveSys/);
  assert.match(matKernels, /@gpu_kernel\nexport function shadeKernel/);
  assert.match(matKernels, /for \(const \[p\] of q\)/);
  assert.match(matKernels, /gpuGlobalInvocationIdX\(\)/);

  // Consumer with its OWN `for` loop calling detached `.tpkg`'s `sumTo(n)` + `safeRun` + generic `id<i32>`!
  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { sumTo, safeRun, id } from "algo_lib";
export function main(n: i32): i32 {
  let extra: i32 = 0;
  for (let i: i32 = 0; i < 5; i = i + 1) {
    extra = extra + 1;
  }
  return id<i32>(sumTo(n)) + safeRun(-1) + extra;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'algo_consumer',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'main',
      dependencies: [
        { name: 'algo_lib', packagePath: libBuilt.paths.tpkgPath, expectedAbiHash: libBuilt.outputs.abiHash },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );

  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  const vmExe = await ensureR05VmBinary();
  const vmRun = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.main), '--args', '5'], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(vmRun.status, 0, vmRun.stderr);
  const vmJson = JSON.parse(vmRun.stdout.trim());
  assert.equal(vmJson.status, 'ok');
  assert.equal(vmJson.i32, 20, 'sumTo(5)=15 + safeRun(-1)=0 + consumer for-loop extra=5 MUST equal 20!');

  await rm(root, { recursive: true, force: true });
});

test('R12 [HIGH-2] Constrained Generics (<T extends i32>), Nested Generic Params (unbox<T>(b: Box<T>)) & Multi-Entry Order (entries: ["main.ts", "helper.ts"])', async () => {
  const root = path.join('E:\\tsfg-temp', 'r12-high2-generics-multientry');
  await rm(root, { recursive: true, force: true });
  const libDir = path.join(root, 'gen_lib');
  const appDir = path.join(root, 'gen_app');
  const multiDir = path.join(root, 'multi_app');
  const pkgStore = path.join(root, 'pkg_store');
  await mkdir(libDir, { recursive: true });
  await mkdir(appDir, { recursive: true });
  await mkdir(multiDir, { recursive: true });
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
export function unbox<T>(b: Box<T>): T {
  return b.get();
}
export function keepI32<T extends i32>(x: T): T {
  const k: i32 = 10;
  if (k > 0) {
    return x;
  }
  return x;
}
export function baseVal(): i32 {
  return 1;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(libDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'gen_lib',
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
  assert.deepEqual(loadedPkg.genericTemplates.map((t) => t.name).sort(), ['Box', 'keepI32', 'unbox']);

  // Verify `<T extends i32>` did NOT corrupt concrete `const k: i32 = 10` inside body into `$TP:T`!
  const keepTmpl = loadedPkg.genericTemplates.find((t) => t.name === 'keepI32');
  assert.equal(keepTmpl.hirTemplate.params[0].type, '$TP:T');
  assert.equal(keepTmpl.hirTemplate.returnType, '$TP:T');
  assert.equal(keepTmpl.hirTemplate.body[0].type, 'i32', 'Concrete `const k: i32 = 10` in body MUST stay `i32`!');

  // Constraint check on `instantiateGenericTemplate`: `i32` passes, `string` rejects!
  const instKeep = instantiateGenericTemplate(loadedPkg, 'keepI32', ['i32']);
  assert.equal(instKeep.mangledName, 'keepI32__i32');
  assert.throws(() => instantiateGenericTemplate(loadedPkg, 'keepI32', ['string']), /r12-tpkg-generic-constraint/);

  // Nested generic param `unbox<T>(b: Box<T>): T` instantiates cleanly!
  const instUnbox = instantiateGenericTemplate(loadedPkg, 'unbox', ['i32']);
  assert.equal(instUnbox.mangledName, 'unbox__i32');
  assert.equal(instUnbox.hirFunction.params[0].type, 'Box<i32>');
  assert.equal(instUnbox.hirFunction.returnType, 'i32');

  // Detached consumer executing BOTH `keepI32<i32>` and `unbox<i32>(new Box<i32>(...))` on Zig R05 VM!
  await writeFile(
    path.join(appDir, 'main.ts'),
    `
import { Box, unbox, keepI32 } from "gen_lib";
export function main(a: i32, b: i32): i32 {
  const x: i32 = keepI32<i32>(a);
  const bx: Box<i32> = new Box<i32>(b);
  return x + unbox<i32>(bx);
}
`,
    'utf8',
  );
  await writeFile(
    path.join(appDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'gen_consumer',
      version: '1.0.0',
      entries: ['main.ts'],
      entryFunction: 'main',
      dependencies: [
        { name: 'gen_lib', packagePath: libBuilt.paths.tpkgPath, expectedAbiHash: libBuilt.outputs.abiHash },
      ],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  const appBuilt = await buildTsfgProject(appDir, { outDir: path.join(root, 'app-out'), cacheDir: path.join(root, 'app-cache'), clean: true });
  const vmExe = await ensureR05VmBinary();
  const vmRun = spawnSync(vmExe, ['--run', String(appBuilt.outputs.exportIndices.main), '--args', '17,25'], {
    input: appBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(vmRun.status, 0, vmRun.stderr);
  assert.equal(JSON.parse(vmRun.stdout.trim()).i32, 42);

  // Multi-entry project ordering: `entries: ['main.ts', 'helper.ts']` MUST pick `main.ts` as primary (NOT sorted `helper.ts`)
  // and resolve `import { addTwice } from './helper'` cleanly!
  await writeFile(
    path.join(multiDir, 'helper.ts'),
    `
export function addTwice(x: i32, y: i32): i32 {
  return x + y + y;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(multiDir, 'main.ts'),
    `
import { addTwice } from "./helper";
export function runMain(a: i32, b: i32): i32 {
  return addTwice(a, b) + 1;
}
`,
    'utf8',
  );
  await writeFile(
    path.join(multiDir, 'tsfg.project.json'),
    JSON.stringify({
      name: 'multi_app',
      version: '1.0.0',
      entries: ['main.ts', 'helper.ts'],
      components: [{ name: 'Position', fields: [{ name: 'x', type: 'f32' }, { name: 'y', type: 'f32' }] }],
      systems: [],
    }),
    'utf8',
  );
  const multiBuilt = await buildTsfgProject(multiDir, { outDir: path.join(root, 'multi-out'), cacheDir: path.join(root, 'multi-cache'), clean: true });
  assert.ok(multiBuilt.outputs.exportIndices.runMain !== undefined, 'main.ts MUST be primary entry even though helper.ts sorts earlier!');
  const multiRun = spawnSync(vmExe, ['--run', String(multiBuilt.outputs.exportIndices.runMain), '--args', '10,5'], {
    input: multiBuilt.outputs.bytecodeBytes,
    encoding: 'utf8',
  });
  assert.equal(multiRun.status, 0, multiRun.stderr);
  assert.equal(JSON.parse(multiRun.stdout.trim()).i32, 21);

  await rm(root, { recursive: true, force: true });
});

test('R12 [HIGH-3] DAP InteractiveVmSession Semantics Parity vs tsfg-r05-vm.exe: try/catch Cross-Call Unwinding, Captured Closures, i64 Arithmetic, String evaluate(), Per-File stackTrace & Fail-Closed Traps', async () => {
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
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/r12-project-and-pkg.mjs');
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

  // 3. Direct InteractiveVmSession `conv_scalar` (ConvCode 0..25) verification against merged M2 `r05-bytecode.zig` & `r05-vm.zig`!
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
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/r12-project-and-pkg.mjs');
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
  const { compileSourcesToTsfgHirV1 } = await import('../../tooling/r12-project-and-pkg.mjs');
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
