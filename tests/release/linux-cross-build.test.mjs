// SPDX-License-Identifier: MIT
// Linux x86_64 GNU Cross-Platform Build & ELF64 SDK Verification Suite:
// Verifies real cross-compiled ELF64 binaries (`tsfg-runtime`, `tsfg-vm`, `tsfg-frontend`),
// Unix static library (`libtsfg_runtime.a`),
// real TypeScript -> Core MLIR -> Linux x86_64 LLVM IR -> ELF64 executable & `.so` AOT builds,
// and full portable Linux x64 Product SDK packaging + Ed25519 provenance.
import test from 'node:test';
import assert from 'node:assert/strict';
import { copyFileSync, existsSync, linkSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { compileTsToLinuxAot } from '../../compiler/tsfg-aot-driver.mjs';
import { resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../../compiler/tsfg-paths.mjs';
import { renderZigSdkHelper } from '../../eng/sdk-descriptors.mjs';
import {
  buildLinuxX64ProductSdk,
  inspectElf64Binary,
  inspectUnixStaticArchive,
} from '../../eng/build-linux-sdk.mjs';
import {
  auditDualIsaAotObject,
  auditElf64DependencyAndGlibcBaseline,
  auditRuntimeDependencyClosure,
  R13_LINUX_GLIBC_BASELINE,
} from '../../tooling/release/release-audit.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');

test('Linux x86_64 GNU cross-build: TypeScript -> Core MLIR -> LLVM IR -> ELF64 executable & .so shared library', async () => {
  const src = `
enum Factor { Base = 6 }
interface Pair { a: number; b: number; }
function identity<T>(v: T): T { return v; }
export function main(): i32 {
  const p: Pair = { a: 3, b: 4 };
  const sum = identity(p.a + p.b);
  return toI32(sum * toF64(Factor.Base));
}`;

  const outDir = resolveTempDir('r13-linux-aot-verify');
  try {
    const exe = await compileTsToLinuxAot(src, {
      entry: 'main',
      mode: 'exe',
      profile: 'release',
      outDir,
      tag: 'tsfg_linux_app',
    });
    assert.equal(exe.target, 'linux-x86_64-gnu');
    assert.equal(exe.triple, 'x86_64-unknown-linux-gnu');
    assert.ok(existsSync(exe.objPath), 'missing ELF64 .o object');
    assert.ok(existsSync(exe.outPath), 'missing linked ELF64 executable');

    const objAudit = await inspectElf64Binary(exe.objPath);
    assert.equal(objAudit.isElf64, true);
    assert.equal(objAudit.isX86_64, true);
    assert.equal(objAudit.eType, 1, 'expected ET_REL relocatable ELF64 object');

    const exeAudit = await inspectElf64Binary(exe.outPath);
    assert.equal(exeAudit.ok, true, `ELF64 exe audit failed: ${JSON.stringify(exeAudit)}`);
    assert.equal(exeAudit.isX86_64, true);
    assert.ok(exeAudit.eType === 2 || exeAudit.eType === 3, `expected ET_EXEC/ET_DYN, got ${exeAudit.eType}`);
    assert.deepEqual(exeAudit.forbidden, []);
    assert.deepEqual(exeAudit.glibcViolations, []);

    const so = await compileTsToLinuxAot(src, {
      entry: 'main',
      mode: 'so',
      profile: 'release',
      outDir,
      tag: 'tsfg_linux_mod',
    });
    assert.ok(existsSync(so.outPath), 'missing linked ELF64 .so shared library');
    const soAudit = await inspectElf64Binary(so.outPath);
    assert.equal(soAudit.ok, true, `ELF64 .so audit failed: ${JSON.stringify(soAudit)}`);
    assert.equal(soAudit.eType, 3, 'expected ET_DYN shared library');
    assert.deepEqual(soAudit.forbidden, []);
    assert.deepEqual(soAudit.glibcViolations, []);

    // Verify dual-ISA Linux ELF64 AOT object (`<sym>_v2` zero VEX/EVEX + `<sym>_avx2` genuine YMM AVX2 zero FMA)
    const dualIsaSrc = `
@component
class Pos { x: f32 = 0.0; y: f32 = 0.0; }
@component
class Vel { vx: f32 = 0.0; vy: f32 = 0.0; }
@system
export function integrate(q: Query<[Write<Pos>, Read<Vel>]>, dt: f32): void {
  for (const [p, v] of q) {
    p.x = p.x + v.vx * dt;
    p.y = p.y + v.vy * dt;
  }
}
export function main(): i32 { return 0; }`;
    const dualSo = await compileTsToLinuxAot(dualIsaSrc, {
      entry: 'main',
      mode: 'so',
      profile: 'release',
      outDir,
      tag: 'tsfg_linux_dual_isa',
    });
    const dualAudit = auditDualIsaAotObject(dualSo.objPath);
    assert.equal(dualAudit.ok, true, `Linux ELF64 dual-ISA disassembly audit failed: ${JSON.stringify(dualAudit.violations)}`);
    assert.ok(dualAudit.symbolPairs.some((p) => p.v2 === 'tsfg_sys_integrate_v2' && p.avx2 === 'tsfg_sys_integrate_avx2'));
    assert.equal(dualAudit.baselineV2.vexCount, 0);
    assert.equal(dualAudit.baselineV2.evexCount, 0);
    assert.equal(dualAudit.baselineV2.fmaCount, 0);
    assert.ok(dualAudit.avx2NoFma.avx2YmmCount >= 2, `expected AVX2 YMM instructions in Linux _avx2 symbol, got ${dualAudit.avx2NoFma.avx2YmmCount}`);
    assert.equal(dualAudit.avx2NoFma.evexCount, 0);
    assert.equal(dualAudit.avx2NoFma.fmaCount, 0);
  } finally {
    rmSync(outDir, { recursive: true, force: true });
  }
});

test('Linux x86_64 GNU cross-build: complete portable Linux SDK assembly, ELF64 dependency closure, GLIBC baseline, x86-64-v2 ISA audit, SPDX SBOM & Ed25519 provenance', async () => {
  const sdkDir = path.join(resolveTempDir('r13-linux-sdk-test'), 'tsfg-linux-x64-sdk');
  try {
    const res = await buildLinuxX64ProductSdk(sdkDir);
    assert.equal(res.manifest.sdkName, 'tsfg-sdk-linux-x64');
    assert.equal(res.manifest.target.target, 'linux-x86_64-gnu');
    assert.equal(res.manifest.target.triple, 'x86_64-unknown-linux-gnu');
    assert.equal(res.manifest.glibcBaseline, `GLIBC_${R13_LINUX_GLIBC_BASELINE}`);
    assert.ok(res.manifest.fileCount >= 60, `expected >=60 SDK files, got ${res.manifest.fileCount}`);
    assert.deepEqual(res.manifest.zeroNodeAudit, { nodeBinaries: 0, productScripts: 0 });
    const shippedScripts = res.manifest.files.filter((entry) => /\.(mjs|cjs)$/i.test(entry.path) || /(^|\/)node$/i.test(entry.path));
    assert.deepEqual(shippedScripts, [], 'zero-Node Linux SDK must contain 0 node binaries and 0 product .mjs scripts');
    for (const forbidden of ['compiler', 'eng', 'package.json', 'tooling/tsfgc.mjs', 'tooling/cli', 'tooling/lsp']) {
      assert.equal(existsSync(path.join(sdkDir, forbidden)), false, `zero-Node Linux SDK must not ship: ${forbidden}`);
    }
    assert.equal(res.provenance.valid, true);
    assert.equal(res.provenance.tamperedRejected, true);

    const shippingElfRuntime = [
      path.join(sdkDir, 'bin', 'tsfg-runtime'),
      path.join(sdkDir, 'bin', 'tsfg-vm'),
      path.join(sdkDir, 'lib', 'libtsfg_runtime.so'),
    ];
    for (const p of [
      ...shippingElfRuntime,
      path.join(sdkDir, 'bin', 'tsfg-frontend'),
      path.join(sdkDir, 'bin', 'tsfgc'),
      ...(res.manifest.components.coreIrSharedLib ? [path.join(sdkDir, 'bin', 'libtsfg_core_ir.so')] : []),
    ]) {
      assert.ok(existsSync(p), `missing Linux SDK ELF64 artifact: ${p}`);
    }
    const tsfgcAudit = res.elfAudits.find((audit) => audit.path.endsWith('tsfgc'));
    assert.ok(tsfgcAudit, 'native tsfgc must be part of the ELF64/GLIBC audit');
    assert.equal(tsfgcAudit.isElf64, true);

    const elfDepAudit = await auditElf64DependencyAndGlibcBaseline(shippingElfRuntime);
    assert.equal(elfDepAudit.ok, true, `ELF64/GLIBC audit failed: ${JSON.stringify(elfDepAudit.violations)}`);
    assert.equal(elfDepAudit.binaries.length, 3);
    for (const b of elfDepAudit.binaries) {
      assert.equal(b.isElf64, true);
      assert.equal(b.isX86_64, true);
      assert.deepEqual(b.forbidden, []);
      assert.deepEqual(b.glibcViolations, []);
      assert.ok(b.glibcVersions.length > 0, `expected versioned GLIBC imports on ${b.path}`);
      assert.ok(b.maxGlibcVersion, `expected maxGlibcVersion on ${b.path}`);
    }

    // Verify unified release-audit closure also validates ELF64 + GLIBC baseline
    const closureAudit = await auditRuntimeDependencyClosure(REPO_ROOT, {
      binaries: [],
      elfBinaries: shippingElfRuntime,
    });
    assert.equal(closureAudit.ok, true, `unified ELF64 closure audit failed: ${JSON.stringify(closureAudit.violations)}`);
    assert.equal(closureAudit.elfBinaryAudits.length, 3);

    // Verify baseline x86-64-v2 ISA disassembly audit across all 3 Linux ELF64 shipping runtime binaries
    assert.equal(res.isaAudit?.ok, true, `Linux runtime ISA baseline audit failed: ${JSON.stringify(res.isaAudit?.violations)}`);
    assert.equal(res.manifest.isaBaselineAudits?.length, 3);
    for (const b of res.manifest.isaBaselineAudits) {
      assert.equal(b.ok, true);
      assert.ok(b.instructionCount > 10000);
      assert.equal(b.vexCount, 0);
      assert.equal(b.evexCount, 0);
      assert.equal(b.avxCount, 0);
      assert.equal(b.fmaCount, 0);
    }

    for (const lib of ['libtsfg_runtime.a']) {
      const p = path.join(sdkDir, 'lib', lib);
      assert.ok(existsSync(p), `missing Linux SDK archive: ${lib}`);
      const audit = await inspectUnixStaticArchive(p);
      assert.equal(audit.ok, true, `Unix archive audit failed for ${lib}`);
    }

    // Verify full E1-E9 alignment in Linux x64 SDK
    const requiredLinuxSdkFiles = [
      'README.md',
      'LICENSE',
      'NOTICE',
      'bin/tsfgc',
      'lib/libtsfg_runtime.a',
      'lib/libtsfg_runtime.so',
      'include/tsfg_runtime.h',
      'include/tsfg_core_ir.h',
      'stdlib/tsfg-prelude.d.ts',
      'docs/README.md',
      'docs/getting-started.md',
      'docs/language-guide.md',
      'docs/cli-and-project.md',
      'docs/embedding-c-abi.md',
      'docs/gpu-and-deployment.md',
      'examples/hello/hello.ts',
      'examples/c-host/main.c',
      'examples/flagship-swarm-sim/tsfg.project.json',
      'examples/flagship-swarm-sim/src/main.ts',
      'examples/flagship-swarm-sim/host/host-main.c',
      'tooling/vscode-tsfg/package.json',
      'tooling/vscode-tsfg/extension.js',
      'sdk-manifest.json',
      'sdk-provenance.sig.json',
      'spdx-sbom.json',
    ];
    for (const rel of requiredLinuxSdkFiles) {
      assert.ok(existsSync(path.join(sdkDir, ...rel.split('/'))), `missing required Linux SDK file: ${rel}`);
    }
  } finally {
    rmSync(path.dirname(sdkDir), { recursive: true, force: true });
  }
});

test('Linux x86_64 GNU external consumer: build.zig + tsfg_sdk.zig cross-links libtsfg_runtime.a under GLIBC 2.36 with no symbol drift', async (t) => {
  const buildRoot = process.env.TSFG_BUILD_ROOT ?? 'E:\\tsfg-build';
  const archivePath = [
    process.env.TSFG_LINUX_RUNTIME_LIB,
    path.join(buildRoot, 'runtime-linux-x64-fast', 'lib', 'libtsfg_runtime.a'),
    path.join(buildRoot, 'runtime-linux-x64', 'lib', 'libtsfg_runtime.a'),
  ].filter(Boolean).find((p) => existsSync(p));
  if (!archivePath) {
    t.skip('prebuilt Linux x64 libtsfg_runtime.a not found');
    return;
  }

  const workDir = path.join(resolveTempDir('r13-linux-glibc-consumer'), `run-${process.pid}-${Date.now()}`);
  const fakeSdkDir = path.join(workDir, 'sdk');
  const consumerDir = path.join(workDir, 'consumer');
  try {
    mkdirSync(path.join(fakeSdkDir, 'include'), { recursive: true });
    mkdirSync(path.join(fakeSdkDir, 'lib'), { recursive: true });
    mkdirSync(path.join(consumerDir, 'src'), { recursive: true });

    copyFileSync(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(fakeSdkDir, 'include', 'tsfg_runtime.h'));
    const stagedArchive = path.join(fakeSdkDir, 'lib', 'libtsfg_runtime.a');
    try {
      linkSync(archivePath, stagedArchive);
    } catch {
      copyFileSync(archivePath, stagedArchive);
    }

    writeFileSync(
      path.join(consumerDir, 'tsfg_sdk.zig'),
      renderZigSdkHelper({ platform: 'linux', arch: 'x64', version: '1.0.0' }),
      'utf8',
    );
    writeFileSync(
      path.join(consumerDir, 'build.zig'),
      [
        '// SPDX-License-Identifier: MIT',
        'const std = @import("std");',
        'const tsfg_sdk = @import("tsfg_sdk.zig");',
        '',
        'pub fn build(b: *std.Build) void {',
        '    const target = b.standardTargetOptions(.{});',
        '    const optimize = b.standardOptimizeOption(.{});',
        '    const sdk_root = b.option([]const u8, "sdk-root", "Path to extracted tsfg SDK") orelse "../sdk";',
        '    const mod = b.createModule(.{',
        '        .target = target,',
        '        .optimize = optimize,',
        '        .link_libc = true,',
        '    });',
        '    mod.addCSourceFile(.{',
        '        .file = b.path("src/main.c"),',
        '        .flags = &.{"-std=c11"},',
        '    });',
        '    tsfg_sdk.addTsfgRuntime(b, mod, .{ .sdk_root = sdk_root });',
        '    const exe = b.addExecutable(.{ .name = "tsfg_consumer", .root_module = mod });',
        '    b.installArtifact(exe);',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );
    writeFileSync(
      path.join(consumerDir, 'src', 'main.c'),
      [
        '/* SPDX-License-Identifier: MIT */',
        '#include "tsfg_runtime.h"',
        'int main(void) {',
        '  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 65536u, 1u);',
        '  if (!eng) return 1;',
        '  tsfg_engine_destroy(eng);',
        '  return 0;',
        '}',
        '',
      ].join('\n'),
      'utf8',
    );

    const zigExe = resolveZigExe();
    const zigEnv = resolveZigCacheEnv();
    const prefixDir = path.join(consumerDir, 'zig-out');
    const buildRes = spawnSync(
      zigExe,
      [
        'build',
        '-Dtarget=x86_64-linux-gnu.2.36',
        '--release=safe',
        `-Dsdk-root=${fakeSdkDir}`,
        '--prefix',
        prefixDir,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ],
      {
        cwd: consumerDir,
        env: zigEnv,
        windowsHide: true,
        encoding: 'utf8',
        maxBuffer: 16 * 1024 * 1024,
      },
    );
    assert.equal(buildRes.status, 0, `external consumer zig build failed:\n${buildRes.stdout}\n${buildRes.stderr}`);

    const exePath = path.join(prefixDir, 'bin', 'tsfg_consumer');
    assert.ok(existsSync(exePath), `missing cross-linked consumer ELF64 binary at ${exePath}`);
    const audit = await inspectElf64Binary(exePath);
    assert.equal(audit.ok, true, `consumer ELF64 GLIBC 2.36 audit failed: ${JSON.stringify(audit)}`);
    assert.equal(audit.isElf64, true);
    assert.equal(audit.isX86_64, true);
    assert.deepEqual(audit.forbidden, []);
    assert.deepEqual(audit.glibcViolations, []);
    assert.ok(audit.glibcVersions.length > 0, 'expected versioned GLIBC imports on consumer binary');
    const [maj, min] = (audit.maxGlibcVersion ?? '99.99').replace(/^GLIBC_/, '').split('.').map(Number);
    const [bMaj, bMin] = R13_LINUX_GLIBC_BASELINE.split('.').map(Number);
    assert.ok(maj < bMaj || (maj === bMaj && min <= bMin), `consumer GLIBC ${audit.maxGlibcVersion} exceeds ${R13_LINUX_GLIBC_BASELINE}`);
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});
