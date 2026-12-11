// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { copyFile, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  auditCompatibilityMatrixAndMigrate,
  auditDisassemblyForAvx2NoFma,
  auditDisassemblyForBaselineV2,
  auditNativeReleaseIsaCompliance,
  auditRuntimeDependencyClosure,
  auditSpdxAndGenerateSbom,
  compareGlibcVersions,
  inspectElf64Bytes,
  signAndVerifyReleaseBundle,
  verifyReproducibleDualDirBuild,
} from '../../tooling/release/release-audit.mjs';
import { compileTsFilesToHir, runCoreIrUnified } from '../../compiler/ts-driver.mjs';
import { buildWindowsX64ProductSdk } from '../../eng/build-windows-sdk.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');

const DELIVERED_FILES = [
  'compiler/tsfg-identity.mjs',
  'compiler/abi.mjs',
  'compiler/bindgen.mjs',
  'compiler/protocols.mjs',
  'compiler/ts-driver.mjs',
  'compiler/tsfg-aot-driver.mjs',
  'compiler/tsfg-paths.mjs',
  'compiler/tsfg-dialect.mjs',
  'compiler/aot-backend.mjs',
  'compiler/ecs-query-compiler.mjs',
  'compiler/gpu-kernel-compiler.mjs',
  'runtime/identity.zig',
  'runtime/abi.zig',
  'runtime/protocols.zig',
  'runtime/tsfg-bytecode.zig',
  'runtime/tsfg-vm.zig',
  'runtime/gen-gc.zig',
  'runtime/tsfg-core-runtime.zig',
  'runtime/aot-loader.zig',
  'runtime/hot-reload.zig',
  'runtime/ecs-jobs.zig',
  'runtime/vulkan-gpu.zig',
  'tooling/contract-kit/contract-kit.mjs',
  'tooling/diff-platform/generator.mjs',
  'tooling/diff-platform/reducer.mjs',
  'tooling/diff-platform/diff-runner.mjs',
  'tooling/compiler-service/compiler-service.mjs',
  'tooling/project-and-pkg.mjs',
  'tooling/lsp/tsfg-lsp.mjs',
  'tooling/debugger/inspector-debugger.mjs',
  'tooling/release/isa-and-elf-audit.mjs',
  'tooling/release/release-audit.mjs',
];

function buildSyntheticElf64({ neededLibs = [], verneedEntries = [] }) {
  // Build minimal valid ELF64 little-endian EM_X86_64 with:
  //   sec 0: SHT_NULL
  //   sec 1: .dynstr (SHT_STRTAB = 3)
  //   sec 2: .dynamic (SHT_DYNAMIC = 6, link = 1)
  //   sec 3: .gnu.version_r (SHT_GNU_verneed = 0x6ffffffe, link = 1)
  const strChunks = [Buffer.from([0])];
  const strOffsets = new Map();
  let strCursor = 1;
  const intern = (s) => {
    if (strOffsets.has(s)) return strOffsets.get(s);
    const off = strCursor;
    const b = Buffer.from(`${s}\0`, 'utf8');
    strChunks.push(b);
    strCursor += b.length;
    strOffsets.set(s, off);
    return off;
  };
  for (const lib of neededLibs) intern(lib);
  for (const vn of verneedEntries) {
    intern(vn.file);
    for (const v of vn.versions) intern(v);
  }
  const dynstr = Buffer.concat(strChunks);

  const dynBuf = Buffer.alloc((neededLibs.length + 1) * 16);
  for (let i = 0; i < neededLibs.length; i++) {
    dynBuf.writeBigInt64LE(1n, i * 16); // DT_NEEDED
    dynBuf.writeBigUInt64LE(BigInt(intern(neededLibs[i])), i * 16 + 8);
  }

  const vnParts = [];
  for (let i = 0; i < verneedEntries.length; i++) {
    const vn = verneedEntries[i];
    const entrySize = 16 + vn.versions.length * 16;
    const block = Buffer.alloc(entrySize);
    block.writeUInt16LE(1, 0); // vn_version
    block.writeUInt16LE(vn.versions.length, 2); // vn_cnt
    block.writeUInt32LE(intern(vn.file), 4); // vn_file
    block.writeUInt32LE(vn.versions.length > 0 ? 16 : 0, 8); // vn_aux
    block.writeUInt32LE(i + 1 < verneedEntries.length ? entrySize : 0, 12); // vn_next
    for (let j = 0; j < vn.versions.length; j++) {
      const aOff = 16 + j * 16;
      block.writeUInt32LE(0, aOff); // vna_hash
      block.writeUInt16LE(0, aOff + 4); // vna_flags
      block.writeUInt16LE(j + 2, aOff + 6); // vna_other
      block.writeUInt32LE(intern(vn.versions[j]), aOff + 8); // vna_name
      block.writeUInt32LE(j + 1 < vn.versions.length ? 16 : 0, aOff + 12); // vna_next
    }
    vnParts.push(block);
  }
  const verneedBuf = Buffer.concat(vnParts);

  const ehdrSize = 64;
  const dynstrOff = ehdrSize;
  const dynamicOff = dynstrOff + dynstr.length;
  const verneedOff = dynamicOff + dynBuf.length;
  const shdrOff = verneedOff + verneedBuf.length;
  const shnum = 4;
  const total = shdrOff + shnum * 64;
  const out = Buffer.alloc(total);

  // ELF64 Header
  out.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0], 0);
  out.writeUInt16LE(3, 16); // ET_DYN
  out.writeUInt16LE(62, 18); // EM_X86_64
  out.writeUInt32LE(1, 20); // EV_CURRENT
  out.writeBigUInt64LE(BigInt(shdrOff), 40); // e_shoff
  out.writeUInt16LE(64, 52); // e_ehsize
  out.writeUInt16LE(64, 58); // e_shentsize
  out.writeUInt16LE(shnum, 60); // e_shnum

  dynstr.copy(out, dynstrOff);
  dynBuf.copy(out, dynamicOff);
  verneedBuf.copy(out, verneedOff);

  const writeShdr = (idx, type, offset, size, link, info) => {
    const o = shdrOff + idx * 64;
    out.writeUInt32LE(type, o + 4);
    out.writeBigUInt64LE(BigInt(offset), o + 24);
    out.writeBigUInt64LE(BigInt(size), o + 32);
    out.writeUInt32LE(link, o + 40);
    out.writeUInt32LE(info, o + 44);
  };
  writeShdr(1, 3, dynstrOff, dynstr.length, 0, 0);
  writeShdr(2, 6, dynamicOff, dynBuf.length, 1, 0);
  writeShdr(3, 0x6ffffffe, verneedOff, verneedBuf.length, 1, verneedEntries.length);
  return out;
}

test('R13 Runtime Zero-Compiler-Dependency Closure Audit (Source Imports + Real PE32+ Import Table Inspection)', async () => {
  const audit = await auditRuntimeDependencyClosure(REPO_ROOT);
  assert.ok(audit.auditedFiles.length >= 12, `expected >= 12 runtime .zig files, audited ${audit.auditedFiles.length}`);
  assert.ok(audit.binaryAudits.length >= 3, `expected >= 3 shipping runtime PE32+ binaries audited, got ${audit.binaryAudits.length}`);
  assert.equal(audit.ok, true, `Runtime dependency closure violations: ${JSON.stringify(audit.violations)}`);
});

test('R13 Native Binary ISA Static Disassembly Audit (x86-64-v2 Zero VEX/EVEX Baseline & Dual-ISA _avx2 Zero FMA + Fail-Closed Guards)', async () => {
  const workDir = path.join(resolveTempDir('r13-isa-audit'), `run_${Date.now()}`);
  await mkdir(workDir, { recursive: true });
  try {
    const dualIsaSrc = `
@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }

@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }

@component
class Pos64 { x: f64 = 0.0; }

@component
class Vel64 { vx: f64 = 0.0; }

@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}

@system
export function scaleF64(q: Query<[Write<Pos64>, Read<Vel64>]>, dt: f64): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
  }
}
`;
    const { hirJson } = compileTsFilesToHir([{ path: '/src/r13_dual_isa.ts', content: dualIsaSrc }]);
    const objPath = path.join(workDir, 'r13_dual_isa.obj');
    runCoreIrUnified(hirJson, [
      '--emit=obj',
      '--opt=O2',
      '--target=x86_64-pc-windows-msvc',
      '--runtime-abi=tsfg_rt',
      `--out=${objPath}`,
    ]);

    const compliance = auditNativeReleaseIsaCompliance({
      dualIsaObjects: [{ objectPath: objPath }],
    });
    assert.equal(compliance.ok, true, `ISA compliance failed: ${JSON.stringify(compliance.violations)}`);
    assert.ok(compliance.runtimeBaseline.binaries.length >= 3, 'expected >= 3 shipping Windows runtime PE32+ binaries audited');
    for (const b of compliance.runtimeBaseline.binaries) {
      assert.equal(b.ok, true, `baseline ISA failed for ${b.binary}`);
      assert.ok(b.instructionCount > 10000, `unexpectedly small disassembly for ${b.binary}: ${b.instructionCount}`);
      assert.equal(b.vexCount, 0);
      assert.equal(b.evexCount, 0);
      assert.equal(b.avxCount, 0);
      assert.equal(b.fmaCount, 0);
    }

    assert.equal(compliance.dualIsaAudits.length, 1);
    const dual = compliance.dualIsaAudits[0];
    assert.equal(dual.ok, true, `dual-ISA object audit failed: ${JSON.stringify(dual.violations)}`);
    assert.ok(dual.symbolPairs.some((p) => p.v2 === 'tsfg_sys_integrate_v2' && p.avx2 === 'tsfg_sys_integrate_avx2'));
    assert.ok(dual.symbolPairs.some((p) => p.v2 === 'tsfg_sys_scaleF64_v2' && p.avx2 === 'tsfg_sys_scaleF64_avx2'));
    assert.equal(dual.baselineV2.vexCount, 0);
    assert.equal(dual.baselineV2.evexCount, 0);
    assert.equal(dual.baselineV2.fmaCount, 0);
    assert.ok(dual.avx2NoFma.avx2YmmCount >= 4, `expected >= 4 AVX2 YMM instructions, got ${dual.avx2NoFma.avx2YmmCount}`);
    assert.equal(dual.avx2NoFma.evexCount, 0);
    assert.equal(dual.avx2NoFma.fmaCount, 0);

    // Negative fail-closed assertions: illegal VEX/EVEX in baseline v2 & implicit FMA/EVEX/non-YMM in _avx2 MUST fail!
    const badV2Vex = '0000000000000000 <fn_v2>:\n  0:\tc5 fc 59 c1\tvmulps %ymm1, %ymm0, %ymm0\n';
    const v2VexRes = auditDisassemblyForBaselineV2(badV2Vex, { requiredSymbols: ['fn_v2'] });
    assert.equal(v2VexRes.ok, false);
    assert.equal(v2VexRes.vexCount, 1);

    const badV2Evex = '0000000000000000 <fn_v2>:\n  0:\t62 f1 7c 48 59 c1\tvmulps %zmm1, %zmm0, %zmm0\n';
    const v2EvexRes = auditDisassemblyForBaselineV2(badV2Evex, { requiredSymbols: ['fn_v2'] });
    assert.equal(v2EvexRes.ok, false);
    assert.equal(v2EvexRes.evexCount, 1);

    const badAvx2Fma = '0000000000000000 <fn_avx2>:\n  0:\tc5 fc 59 c1\tvmulps %ymm1, %ymm0, %ymm0\n  4:\tc4 e2 75 a8 c1\tvfmadd213ps %ymm1, %ymm1, %ymm0\n';
    const avx2FmaRes = auditDisassemblyForAvx2NoFma(badAvx2Fma, ['fn_avx2']);
    assert.equal(avx2FmaRes.ok, false);
    assert.equal(avx2FmaRes.fmaCount, 1);

    const badAvx2NoYmm = '0000000000000000 <fn_avx2>:\n  0:\t0f 59 c1\tmulps %xmm1, %xmm0\n';
    const avx2NoYmmRes = auditDisassemblyForAvx2NoFma(badAvx2NoYmm, ['fn_avx2']);
    assert.equal(avx2NoYmmRes.ok, false);
    assert.ok(avx2NoYmmRes.violations.some((v) => v.reasons.includes('missing_avx2_ymm_instructions')));
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('R13 ELF64 DT_NEEDED & GLIBC Baseline Fail-Closed Parser Proof (Debian 12 <= GLIBC_2.36)', () => {
  assert.ok(compareGlibcVersions('2.2.5', '2.3') < 0);
  assert.ok(compareGlibcVersions('2.28', '2.36') < 0);
  assert.equal(compareGlibcVersions('2.36', '2.36'), 0);
  assert.ok(compareGlibcVersions('2.38', '2.36') > 0);

  const okElf = buildSyntheticElf64({
    neededLibs: ['libc.so.6', 'libpthread.so.0', 'libdl.so.2'],
    verneedEntries: [
      { file: 'libc.so.6', versions: ['GLIBC_2.2.5', 'GLIBC_2.28', 'GLIBC_2.36'] },
      { file: 'libpthread.so.0', versions: ['GLIBC_2.2.5'] },
    ],
  });
  const okAudit = inspectElf64Bytes(okElf, 'ok-runtime');
  assert.equal(okAudit.ok, true);
  assert.equal(okAudit.maxGlibcVersion, 'GLIBC_2.36');
  assert.deepEqual(okAudit.forbidden, []);
  assert.deepEqual(okAudit.glibcViolations, []);

  const tooNewGlibc = buildSyntheticElf64({
    neededLibs: ['libc.so.6'],
    verneedEntries: [{ file: 'libc.so.6', versions: ['GLIBC_2.2.5', 'GLIBC_2.38'] }],
  });
  const tooNewAudit = inspectElf64Bytes(tooNewGlibc, 'too-new-runtime');
  assert.equal(tooNewAudit.ok, false);
  assert.equal(tooNewAudit.glibcViolations.length, 1);
  assert.equal(tooNewAudit.glibcViolations[0].version, 'GLIBC_2.38');

  const privateGlibc = buildSyntheticElf64({
    neededLibs: ['libc.so.6'],
    verneedEntries: [{ file: 'libc.so.6', versions: ['GLIBC_PRIVATE'] }],
  });
  const privateAudit = inspectElf64Bytes(privateGlibc, 'private-glibc-runtime');
  assert.equal(privateAudit.ok, false);
  assert.equal(privateAudit.glibcViolations[0].version, 'GLIBC_PRIVATE');

  const forbiddenDep = buildSyntheticElf64({
    neededLibs: ['libc.so.6', 'libLLVM-19.so'],
    verneedEntries: [{ file: 'libc.so.6', versions: ['GLIBC_2.28'] }],
  });
  const forbiddenAudit = inspectElf64Bytes(forbiddenDep, 'llvm-linked-runtime');
  assert.equal(forbiddenAudit.ok, false);
  assert.deepEqual(forbiddenAudit.forbidden, ['libLLVM-19.so']);
});

test('R13 Full-Repo SPDX License Header Audit, NOTICE File & Valid SPDX 2.3 SBOM Generation', async () => {
  assert.ok(existsSync(path.join(REPO_ROOT, 'NOTICE')), 'Top-level NOTICE file must exist');
  const res = await auditSpdxAndGenerateSbom(REPO_ROOT);
  assert.equal(res.ok, true, `Missing SPDX headers: ${res.missingSpdx.join(', ')}`);
  assert.equal(res.sbom.spdxVersion, 'SPDX-2.3');
  assert.ok(typeof res.sbom.creationInfo.created === 'string' && res.sbom.creationInfo.created.endsWith('Z'));
  assert.ok(res.sbom.files.length >= DELIVERED_FILES.length, `expected full-repo scan >= ${DELIVERED_FILES.length}, got ${res.sbom.files.length}`);
  assert.ok(res.sbom.files.some((f) => f.fileName === 'tooling/release/isa-and-elf-audit.mjs'), 'SBOM must index tooling/release/isa-and-elf-audit.mjs');
  assert.ok(res.sbomDigest.startsWith('sha256:'));
});

test('R13 Dual-Directory Reproducible Build Proof, Cross-Version Compatibility/Migration & Ed25519 Provenance Signing', async () => {
  const repro = await verifyReproducibleDualDirBuild(resolveTempDir('r13-repro'));
  assert.equal(repro.identical, true, 'Dual-directory builds MUST be byte-for-byte identical!');
  assert.equal(repro.digestA, repro.digestB);

  const compat = await auditCompatibilityMatrixAndMigrate(REPO_ROOT, repro.tpkgBytes);
  assert.ok(compat.registeredFamilies.length >= 9);
  assert.equal(compat.migratedVersion, '1.1.0');
  assert.equal(compat.rolledBackVersion, '1.0.0');

  const signed = signAndVerifyReleaseBundle({
    contractSetId: compat.contractSetId,
    reproducibleDigest: repro.digestA,
    target: compat.target,
    windowsFunctionalComplete: true,
    certifiedReleasePendingExternal: ['win11-24h2-min-vm', 'linux-debian12-matrix', 'multi-vendor-physical-gpu', 'external-code-sign-cert'],
  });
  assert.equal(signed.valid, true);
  assert.equal(signed.tamperedRejected, true);
  assert.match(signed.publicKeyPem, /BEGIN PUBLIC KEY/);
});

test('R13 Standalone Unpacked Windows x64 Product SDK Clean-Directory E2E Proof (Zero Repo Checkout Required)', async () => {
  const workRoot = resolveTempDir('r13-win-sdk');
  const sdkRoot = path.join(workRoot, 'sdk');
  const cleanUserDir = path.join(workRoot, 'user-app');
  await rm(workRoot, { recursive: true, force: true });

  try {
    const built = await buildWindowsX64ProductSdk(sdkRoot, { zip: true });

    // Core binaries, static/dynamic libs, symbols, headers, docs, examples, toolchain, Lavapipe & provenance
    const requiredFiles = [
      'README.md',
      'LICENSE',
      'NOTICE',
      'spdx-sbom.json',
      'sdk-manifest.json',
      'sdk-provenance.sig.json',
      'bin/tsfg-runtime.exe',
      'bin/tsfg-vm.exe',
      'bin/tsfg_runtime.dll',
      'bin/tsfg-frontend.exe',
      'bin/tsfg_core_ir.dll',
      'bin/tsfgc.exe',
      'lib/tsfg_runtime.lib',
      'lib/tsfg_runtime.dll.lib',
      'include/tsfg_runtime.h',
      'include/tsfg_core_ir.h',
      'stdlib/tsfg-prelude.d.ts',
      'toolchain/llvm/bin/clang-cl.exe',
      'toolchain/llvm/bin/lld-link.exe',
      'toolchain/msvc/lib/x64/libcmt.lib',
      'redist/lavapipe/vulkan-1.dll',
      'redist/lavapipe/vulkan_lvp.dll',
      'redist/lavapipe/lvp_icd.x86_64.json',
      'docs/README.md',
      'docs/getting-started.md',
      'docs/language-guide.md',
      'docs/cli-and-project.md',
      'docs/embedding-c-abi.md',
      'docs/gpu-and-deployment.md',
      'examples/hello/hello.ts',
      'examples/c-host/main.c',
      'examples/flagship-swarm-sim/README.md',
      'examples/flagship-swarm-sim/tsfg.project.json',
      'examples/flagship-swarm-sim/tsconfig.json',
      'examples/flagship-swarm-sim/src/main.ts',
      'examples/flagship-swarm-sim/host/host-main.c',
      'examples/flagship-swarm-sim/tweaks/live.tweak.json',
      'tooling/vscode-tsfg/package.json',
      'tooling/vscode-tsfg/extension.js',
      'tooling/vscode-tsfg/lsp-client.js',
      'tooling/vscode-tsfg/status-telemetry.js',
      'tooling/vscode-tsfg/disasm-tweak-panel.js',
      'tooling/vscode-tsfg/syntaxes/tsfg.tm-language.json',
    ];
    for (const rel of requiredFiles) {
      assert.ok(existsSync(path.join(sdkRoot, rel)), `missing required SDK file: ${rel}`);
    }
    for (const forbidden of ['toolchain/node', 'bin/tsfgc.cmd', 'bin/tsfg-core-ir.exe', 'compiler', 'eng', 'package.json', 'tooling/tsfgc.mjs', 'tooling/cli', 'tooling/lsp']) {
      assert.equal(existsSync(path.join(sdkRoot, forbidden)), false, `zero-Node SDK must not ship: ${forbidden}`);
    }
    const shippedScripts = built.manifest.files.filter((entry) => /\.(mjs|cjs)$/i.test(entry.path) || /(^|\/)node(\.exe)?$/i.test(entry.path));
    assert.deepEqual(shippedScripts, [], 'zero-Node SDK must contain 0 node binaries and 0 product .mjs scripts');
    assert.deepEqual(built.manifest.zeroNodeAudit, { nodeBinaries: 0, productScripts: 0 });
    assert.equal(built.isaAudit?.ok, true, 'Windows SDK shipping binaries must pass x86-64-v2 ISA baseline audit');
    assert.equal(built.manifest.isaBaselineAudits?.length, 3);
    assert.equal(built.provenance.valid, true);
    assert.equal(built.provenance.tamperedRejected, true);
    for (const forbiddenDevDoc of ['docs/tsfg-architecture.md', 'docs/r01-language-contract.md', 'docs/tsfg-roadmap.md', 'docs/adr']) {
      assert.equal(existsSync(path.join(sdkRoot, forbiddenDevDoc)), false, `internal dev doc must not ship in SDK: ${forbiddenDevDoc}`);
    }
    assert.ok(built.zipPath && existsSync(built.zipPath), 'missing SDK .zip archive');

    const portableIcd = JSON.parse(await readFile(path.join(sdkRoot, 'redist', 'lavapipe', 'lvp_icd.x86_64.json'), 'utf8'));
    assert.equal(portableIcd.ICD.library_path, './vulkan_lvp.dll');

    // Execute native `tsfgc.exe run`, `tsfgc.exe aot --run`, and `tsfg-runtime.exe` from an isolated directory
    // with minimal Windows System32 PATH and ZERO external TSFG_* / Node.js / VS env vars!
    await mkdir(cleanUserDir, { recursive: true });
    const sampleTs = path.join(cleanUserDir, 'hello.ts');
    await writeFile(
      sampleTs,
      'export function main(a: i32, b: i32): i32 { return (a + b) * 3; }\n',
      'utf8',
    );

    const sysRoot = process.env.SystemRoot ?? 'C:\\Windows';
    const isolatedEnv = {
      SystemRoot: sysRoot,
      COMSPEC: process.env.COMSPEC ?? path.join(sysRoot, 'System32', 'cmd.exe'),
      PATH: path.join(sysRoot, 'System32'),
      TEMP: cleanUserDir,
      TMP: cleanUserDir,
      TSFG_TEMP_DIR: cleanUserDir,
    };

    const runCli = spawnSync(path.join(sdkRoot, 'bin', 'tsfgc.exe'), ['run', sampleTs, '--entry', 'main', '--args', '6,4'], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(runCli.status, 0, `Standalone SDK tsfgc.exe run failed:\n${runCli.stdout}\n${runCli.stderr}`);
    const out = JSON.parse(runCli.stdout.trim());
    assert.equal(out.status, 'ok');
    assert.equal(out.i32, 30);

    const aotExeOut = path.join(cleanUserDir, 'hello_aot.exe');
    const aotCli = spawnSync(
      path.join(sdkRoot, 'bin', 'tsfgc.exe'),
      ['aot', sampleTs, '--entry', 'main', '--mode', 'exe', '--profile', 'release', '--args', '6,4', '--out', aotExeOut, '--run'],
      {
        cwd: cleanUserDir,
        env: isolatedEnv,
        encoding: 'utf8',
        windowsHide: true,
      },
    );
    assert.equal(aotCli.status, 0, `Standalone SDK tsfgc.exe aot --run failed:\n${aotCli.stdout}\n${aotCli.stderr}`);
    const aotRes = JSON.parse(aotCli.stdout.trim());
    assert.equal(aotRes.status, 'ok');
    assert.equal(aotRes.i32, 30);
    assert.ok(existsSync(aotExeOut), 'missing AOT exe output');

    const rtCheck = spawnSync(path.join(sdkRoot, 'bin', 'tsfg-runtime.exe'), ['--info'], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(rtCheck.status, 0, `Standalone SDK tsfg-runtime.exe --info failed:\n${rtCheck.stderr}`);
    const rtInfo = JSON.parse(rtCheck.stdout.trim());
    assert.equal(rtInfo.runtime, 'tsfg-runtime');

    // Verify E7 `tsfgc init` scaffold + immediate clean-dir execution from unpacked SDK
    const initProjectDir = path.join(cleanUserDir, 'scaffold-app');
    const initCli = spawnSync(path.join(sdkRoot, 'bin', 'tsfgc.exe'), ['init', initProjectDir, '--template', 'minimal'], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(initCli.status, 0, `Standalone SDK tsfgc.exe init failed:\n${initCli.stdout}\n${initCli.stderr}`);
    const initSummary = JSON.parse(initCli.stdout.trim());
    assert.equal(initSummary.status, 'ok');
    assert.equal(initSummary.template, 'minimal');
    const initRunCli = spawnSync(path.join(sdkRoot, 'bin', 'tsfgc.exe'), ['run', path.join(initProjectDir, 'src', 'main.ts'), '--entry', 'main'], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(initRunCli.status, 0, `Standalone SDK tsfgc.exe run on initialized project failed:\n${initRunCli.stdout}\n${initRunCli.stderr}`);
    assert.equal(JSON.parse(initRunCli.stdout.trim()).i32, 55);

    // Verify E4 `tsfgc bench` VM(fused) === VM(unfused) === AOT equivalence from unpacked SDK
    const benchCli = spawnSync(
      path.join(sdkRoot, 'bin', 'tsfgc.exe'),
      ['bench', 'scalar-loop', '--iters', '1', '--warmup', '0', '--json'],
      {
        cwd: cleanUserDir,
        env: isolatedEnv,
        encoding: 'utf8',
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
      },
    );
    assert.equal(benchCli.status, 0, `Standalone SDK tsfgc.exe bench failed:\n${benchCli.stdout}\n${benchCli.stderr}`);
    const benchReport = JSON.parse(benchCli.stdout.trim());
    assert.equal(benchReport.status, 'ok');
    assert.equal(benchReport.allEquivalent, true);
    assert.equal(benchReport.workloadCount, 1);
    assert.equal(benchReport.workloads[0].equivalence.ok, true);

    // Verify E8 `examples/flagship-swarm-sim` build & zero-GC tile execution from unpacked SDK
    const flagshipDir = path.join(sdkRoot, 'examples', 'flagship-swarm-sim');
    const flagshipDist = path.join(cleanUserDir, 'flagship-dist');
    const flagshipBuildCli = spawnSync(
      path.join(sdkRoot, 'bin', 'tsfgc.exe'),
      ['build', flagshipDir, '--out', flagshipDist, '--cache', path.join(cleanUserDir, 'flagship-cache')],
      {
        cwd: cleanUserDir,
        env: isolatedEnv,
        encoding: 'utf8',
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
      },
    );
    assert.equal(flagshipBuildCli.status, 0, `Standalone SDK flagship-swarm-sim build failed:\n${flagshipBuildCli.stdout}\n${flagshipBuildCli.stderr}`);
    assert.ok(existsSync(path.join(flagshipDist, 'flagship_swarm_sim.tbc')), 'flagship build must emit .tbc');
    assert.ok(existsSync(path.join(flagshipDist, 'flagship_swarm_sim.tpkg')), 'flagship build must emit .tpkg');
    const flagshipRunCli = spawnSync(
      path.join(sdkRoot, 'bin', 'tsfgc.exe'),
      ['run', path.join(flagshipDir, 'src', 'main.ts'), '--entry', 'runZeroGcTileSimulation', '--args', '64,4'],
      {
        cwd: cleanUserDir,
        env: isolatedEnv,
        encoding: 'utf8',
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
      },
    );
    assert.equal(flagshipRunCli.status, 0, `Standalone SDK flagship-swarm-sim run failed:\n${flagshipRunCli.stdout}\n${flagshipRunCli.stderr}`);
    const flagshipRunRes = JSON.parse(flagshipRunCli.stdout.trim());
    assert.equal(flagshipRunRes.status, 'ok');
    assert.equal(typeof flagshipRunRes.u32, 'number');

    // Verify C host compilation & linking against BOTH static (`tsfg_runtime.lib`) and dynamic (`tsfg_runtime.dll.lib` + `tsfg_runtime.dll`) libs using bundled toolchain!
    const winSdkVer = built.manifest.components.toolchain.winSdkVer;
    const clangVer = built.manifest.components.toolchain.clangVer;
    const clangCl = path.join(sdkRoot, 'toolchain', 'llvm', 'bin', 'clang-cl.exe');
    const lldLink = path.join(sdkRoot, 'toolchain', 'llvm', 'bin', 'lld-link.exe');
    const cHostObj = path.join(cleanUserDir, 'c_host.obj');
    const ccRes = spawnSync(
      clangCl,
      [
        '/c', '/O2', '/MT',
        `/I${path.join(sdkRoot, 'include')}`,
        `/I${path.join(sdkRoot, 'toolchain', 'msvc', 'include')}`,
        `/I${path.join(sdkRoot, 'toolchain', 'winsdk', 'Include', winSdkVer, 'ucrt')}`,
        `/I${path.join(sdkRoot, 'toolchain', 'winsdk', 'Include', winSdkVer, 'um')}`,
        `/I${path.join(sdkRoot, 'toolchain', 'winsdk', 'Include', winSdkVer, 'shared')}`,
        path.join(sdkRoot, 'examples', 'c-host', 'main.c'),
        `/Fo${cHostObj}`,
      ],
      { cwd: cleanUserDir, env: isolatedEnv, encoding: 'utf8', windowsHide: true },
    );
    assert.equal(ccRes.status, 0, `Bundled clang-cl C host compile failed:\n${ccRes.stderr}`);

    const builtinsLib = clangVer
      ? [path.join(sdkRoot, 'toolchain', 'llvm', 'lib', 'clang', clangVer, 'lib', 'windows', 'clang_rt.builtins-x86_64.lib')]
      : [];
    const baseLinkArgs = [
      '/MACHINE:X64',
      '/NODEFAULTLIB',
      `/LIBPATH:${path.join(sdkRoot, 'toolchain', 'msvc', 'lib', 'x64')}`,
      `/LIBPATH:${path.join(sdkRoot, 'toolchain', 'winsdk', 'Lib', winSdkVer, 'ucrt', 'x64')}`,
      `/LIBPATH:${path.join(sdkRoot, 'toolchain', 'winsdk', 'Lib', winSdkVer, 'um', 'x64')}`,
      cHostObj,
    ];
    const sysLibs = [...builtinsLib, 'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib'];

    const staticHostExe = path.join(cleanUserDir, 'c_host_static.exe');
    const ldStatic = spawnSync(lldLink, [`/OUT:${staticHostExe}`, ...baseLinkArgs, path.join(sdkRoot, 'lib', 'tsfg_runtime.lib'), ...sysLibs], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(ldStatic.status, 0, `Bundled lld-link static C host failed:\n${ldStatic.stderr}`);
    const runStatic = spawnSync(staticHostExe, [], { cwd: cleanUserDir, env: isolatedEnv, encoding: 'utf8', windowsHide: true });
    assert.equal(runStatic.status, 0, `Static C host run failed:\n${runStatic.stderr}`);
    assert.deepEqual(JSON.parse(runStatic.stdout.trim()), { status: 'ok', abiVersion: 1, fuel: 100000 });

    const dynHostDir = path.join(cleanUserDir, 'dyn-host');
    await mkdir(dynHostDir, { recursive: true });
    const dynHostExe = path.join(dynHostDir, 'c_host_dynamic.exe');
    const ldDyn = spawnSync(lldLink, [`/OUT:${dynHostExe}`, ...baseLinkArgs, path.join(sdkRoot, 'lib', 'tsfg_runtime.dll.lib'), ...sysLibs], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(ldDyn.status, 0, `Bundled lld-link dynamic C host failed:\n${ldDyn.stderr}`);
    await copyFile(path.join(sdkRoot, 'bin', 'tsfg_runtime.dll'), path.join(dynHostDir, 'tsfg_runtime.dll'));
    const runDyn = spawnSync(dynHostExe, [], { cwd: dynHostDir, env: isolatedEnv, encoding: 'utf8', windowsHide: true });
    assert.equal(runDyn.status, 0, `Dynamic C host run failed:\n${runDyn.stderr}`);
    assert.deepEqual(JSON.parse(runDyn.stdout.trim()), { status: 'ok', abiVersion: 1, fuel: 100000 });
  } finally {
    await rm(workRoot, { recursive: true, force: true });
  }
});
