// SPDX-License-Identifier: MIT
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { copyFile, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import {
  auditCompatibilityMatrixAndMigrate,
  auditRuntimeDependencyClosure,
  auditSpdxAndGenerateSbom,
  signAndVerifyReleaseBundle,
  verifyReproducibleDualDirBuild,
} from '../../tooling/release/release-audit.mjs';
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
  'tooling/release/release-audit.mjs',
];

test('R13 Runtime Zero-Compiler-Dependency Closure Audit (Source Imports + Real PE32+ Import Table Inspection)', async () => {
  const audit = await auditRuntimeDependencyClosure(REPO_ROOT);
  assert.ok(audit.auditedFiles.length >= 12, `expected >= 12 runtime .zig files, audited ${audit.auditedFiles.length}`);
  assert.ok(audit.binaryAudits.length >= 2, `expected >= 2 shipping runtime PE32+ binaries audited, got ${audit.binaryAudits.length}`);
  assert.equal(audit.ok, true, `Runtime dependency closure violations: ${JSON.stringify(audit.violations)}`);
});

test('R13 Full-Repo SPDX License Header Audit, NOTICE File & Valid SPDX 2.3 SBOM Generation', async () => {
  assert.ok(existsSync(path.join(REPO_ROOT, 'NOTICE')), 'Top-level NOTICE file must exist');
  const res = await auditSpdxAndGenerateSbom(REPO_ROOT);
  assert.equal(res.ok, true, `Missing SPDX headers: ${res.missingSpdx.join(', ')}`);
  assert.equal(res.sbom.spdxVersion, 'SPDX-2.3');
  assert.ok(typeof res.sbom.creationInfo.created === 'string' && res.sbom.creationInfo.created.endsWith('Z'));
  assert.ok(res.sbom.files.length >= DELIVERED_FILES.length, `expected full-repo scan >= ${DELIVERED_FILES.length}, got ${res.sbom.files.length}`);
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
      'bin/tsfg-core-ir.exe',
      'bin/tsfgc.cmd',
      'lib/tsfg_runtime.lib',
      'lib/tsfg_runtime.dll.lib',
      'include/tsfg_runtime.h',
      'stdlib/tsfg-prelude.d.ts',
      'toolchain/node/node.exe',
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
    ];
    for (const rel of requiredFiles) {
      assert.ok(existsSync(path.join(sdkRoot, rel)), `missing required SDK file: ${rel}`);
    }
    for (const forbiddenDevDoc of ['docs/tsfg-architecture.md', 'docs/r01-language-contract.md', 'docs/tsfg-roadmap.md', 'docs/adr']) {
      assert.equal(existsSync(path.join(sdkRoot, forbiddenDevDoc)), false, `internal dev doc must not ship in SDK: ${forbiddenDevDoc}`);
    }
    assert.ok(built.zipPath && existsSync(built.zipPath), 'missing SDK .zip archive');

    const portableIcd = JSON.parse(await readFile(path.join(sdkRoot, 'redist', 'lavapipe', 'lvp_icd.x86_64.json'), 'utf8'));
    assert.equal(portableIcd.ICD.library_path, './vulkan_lvp.dll');

    // Execute `tsfgc.cmd run`, `tsfgc.cmd aot --run`, and `tsfg-runtime.exe` from an isolated directory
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

    const runCli = spawnSync('cmd.exe', ['/c', path.join(sdkRoot, 'bin', 'tsfgc.cmd'), 'run', sampleTs, '--entry', 'main', '--args', '6,4'], {
      cwd: cleanUserDir,
      env: isolatedEnv,
      encoding: 'utf8',
      windowsHide: true,
    });
    assert.equal(runCli.status, 0, `Standalone SDK tsfgc.cmd run failed:\n${runCli.stdout}\n${runCli.stderr}`);
    const out = JSON.parse(runCli.stdout.trim());
    assert.equal(out.status, 'ok');
    assert.equal(out.i32, 30);

    const aotExeOut = path.join(cleanUserDir, 'hello_aot.exe');
    const aotCli = spawnSync(
      'cmd.exe',
      ['/c', path.join(sdkRoot, 'bin', 'tsfgc.cmd'), 'aot', sampleTs, '--entry', 'main', '--mode', 'exe', '--profile', 'release', '--args', '6,4', '--out', aotExeOut, '--run'],
      {
        cwd: cleanUserDir,
        env: isolatedEnv,
        encoding: 'utf8',
        windowsHide: true,
      },
    );
    assert.equal(aotCli.status, 0, `Standalone SDK tsfgc.cmd aot --run failed:\n${aotCli.stdout}\n${aotCli.stderr}`);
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
