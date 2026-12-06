// SPDX-License-Identifier: MIT
// Linux x86_64 GNU Cross-Platform Build & ELF64 SDK Verification Suite:
// Verifies real cross-compiled ELF64 binaries (`tsfg-runtime`, `tsfg-r05-vm`, `tsfg-frontend`),
// Unix static libraries (`libtsfg_runtime.a`, `libtsfg_common_engine.a`),
// real TypeScript -> Core MLIR -> Linux x86_64 LLVM IR -> ELF64 executable & `.so` AOT builds,
// and full portable Linux x64 Product SDK packaging + Ed25519 provenance.
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, rmSync } from 'node:fs';
import path from 'node:path';
import { compileTsToLinuxAot } from '../../compiler/tsfg-aot-driver.mjs';
import { resolveTempDir } from '../../compiler/tsfg-paths.mjs';
import {
  buildLinuxX64ProductSdk,
  inspectElf64Binary,
  inspectUnixStaticArchive,
} from '../../eng/build-linux-sdk.mjs';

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
  } finally {
    rmSync(outDir, { recursive: true, force: true });
  }
});

test('Linux x86_64 GNU cross-build: complete portable Linux SDK assembly, ELF64 dependency closure, SPDX SBOM & Ed25519 provenance', async () => {
  const sdkDir = path.join(resolveTempDir('r13-linux-sdk-test'), 'tsfg-linux-x64-sdk');
  try {
    const res = await buildLinuxX64ProductSdk(sdkDir);
    assert.equal(res.manifest.sdkName, 'tsfg-linux-x64-sdk');
    assert.equal(res.manifest.target.target, 'linux-x86_64-gnu');
    assert.equal(res.manifest.target.triple, 'x86_64-unknown-linux-gnu');
    assert.ok(res.manifest.fileCount >= 100, `expected >=100 SDK files, got ${res.manifest.fileCount}`);
    assert.equal(res.provenance.valid, true);
    assert.equal(res.provenance.tamperedRejected, true);

    for (const bin of ['tsfg-runtime', 'tsfg-r05-vm', 'tsfg-frontend']) {
      const p = path.join(sdkDir, 'bin', bin);
      assert.ok(existsSync(p), `missing Linux SDK binary: ${bin}`);
      const audit = await inspectElf64Binary(p);
      assert.equal(audit.ok, true, `ELF64 audit failed for ${bin}: ${JSON.stringify(audit)}`);
      assert.equal(audit.isX86_64, true);
      assert.deepEqual(audit.forbidden, []);
    }

    for (const lib of ['libtsfg_runtime.a', 'libtsfg_common_engine.a']) {
      const p = path.join(sdkDir, 'lib', lib);
      assert.ok(existsSync(p), `missing Linux SDK archive: ${lib}`);
      const audit = await inspectUnixStaticArchive(p);
      assert.equal(audit.ok, true, `Unix archive audit failed for ${lib}`);
    }

    assert.ok(existsSync(path.join(sdkDir, 'bin', 'tsfgc')));
    assert.ok(existsSync(path.join(sdkDir, 'sdk-manifest.json')));
    assert.ok(existsSync(path.join(sdkDir, 'sdk-provenance.sig.json')));
    assert.ok(existsSync(path.join(sdkDir, 'spdx-sbom.json')));
  } finally {
    rmSync(path.dirname(sdkDir), { recursive: true, force: true });
  }
});
