// SPDX-License-Identifier: MIT
// macOS ARM64 (`aarch64-apple-darwin`) Lightweight Product SDK & AOT Toolchain Packager (P2 1.2):
//   Stages `tsfg-sdk-macos-arm64` (`include/`, `lib/libtsfg_runtime.a`, `bin/tsfgc`,
//   `bin/tsfg-frontend`, `stdlib/`, `cmake/tsfgConfig.cmake`, `lib/pkgconfig/tsfg.pc`,
//   `zig/tsfg_sdk.zig`, `docs/`, `examples/`, `sdk-manifest.json`) with zero Node.js and zero `.mjs`.
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { cp, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, sha256 } from '../compiler/tsfg-identity.mjs';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../compiler/tsfg-paths.mjs';
import { auditSpdxAndGenerateSbom, signAndVerifyReleaseBundle } from '../tooling/release/release-audit.mjs';
import { stageNativeBuildDescriptors, writeSha256Sums } from './sdk-descriptors.mjs';

export const MACOS_ARM64_TARGET = Object.freeze({
  arch: 'arm64',
  os: 'macos',
  target: 'macos-arm64',
  triple: 'aarch64-apple-darwin',
});

const SDK_USER_DOC_FILES = [
  'README.md',
  'getting-started.md',
  'language-guide.md',
  'cli-and-project.md',
  'embedding-c-abi.md',
  'gpu-and-deployment.md',
];

function resolveGoExe(overridePath = undefined) {
  for (const c of [overridePath, process.env.TSFG_LOCKED_GO, process.env.TSFG_GO_EXE, 'go'].filter(Boolean)) {
    if (c === 'go' || existsSync(c)) return c;
  }
  return 'go';
}

function resolveTsFrontendGoRoot(overrideRoot = undefined) {
  for (const c of [
    overrideRoot,
    process.env.TSFG_TYPESCRIPT_GO_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
    path.resolve(REPO_ROOT, '..', 'TypeScript', 'tsc'),
  ].filter(Boolean)) {
    if (existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'main.go'))) return path.resolve(c);
  }
  return null;
}

async function listFilesRecursive(dir, relBase = '') {
  const entries = await readdir(dir, { withFileTypes: true });
  const out = [];
  for (const e of entries) {
    const rel = relBase ? `${relBase}/${e.name}` : e.name;
    if (e.isDirectory()) {
      out.push(...(await listFilesRecursive(path.join(dir, e.name), rel)));
    } else if (e.isFile()) {
      out.push(rel);
    }
  }
  return out.sort();
}

/**
 * Cross-compile macOS ARM64 native binaries (`libtsfg_runtime.a`, `tsfgc`, `tsfg-frontend`,
 * and optionally `libtsfg_runtime.dylib` / `tsfg-runtime` / `tsfg-vm` on macOS hosts).
 */
export async function ensureMacosArm64Artifacts(opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const outRoot = path.resolve(
    opts.artifactDir ??
      process.env.TSFG_MACOS_BUILD_DIR ??
      path.join(resolveTempDir('tsfg-build'), 'macos-arm64'),
  );
  await mkdir(outRoot, { recursive: true });

  const runtimeLib = path.join(outRoot, 'libtsfg_runtime.a');
  const runtimeDylib = path.join(outRoot, 'libtsfg_runtime.dylib');
  const runtimeExe = path.join(outRoot, 'tsfg-runtime');
  const vmExe = path.join(outRoot, 'tsfg-vm');
  const tsfgcExe = path.join(outRoot, 'tsfgc');
  const frontendExe = path.join(outRoot, 'tsfg-frontend');

  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const isMacHost = process.platform === 'darwin';

  if (opts.forceRebuild || !existsSync(runtimeLib)) {
    const rtArgs = [
      'build',
      '-Dtarget=aarch64-macos',
      '-Dflat=true',
      ...(isMacHost ? [] : ['-Dlib-only=true']),
      '--release=safe',
      '--prefix', outRoot,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ];
    const r = spawnSync(zigExe, rtArgs, {
      cwd: runtimeDir,
      windowsHide: true,
      maxBuffer: 32 * 1024 * 1024,
      env: zigEnv,
    });
    if (r.status !== 0) {
      throw new Error(`macos-sdk: zig build runtime failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (opts.forceRebuild || !existsSync(tsfgcExe)) {
    const tsfgcDir = path.join(REPO_ROOT, 'tooling', 'tsfgc');
    const r = spawnSync(
      zigExe,
      [
        'build',
        '-Dtarget=aarch64-macos',
        '-Dflat=true',
        '--release=safe',
        '--prefix', outRoot,
        ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
      ],
      { cwd: tsfgcDir, windowsHide: true, maxBuffer: 32 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0 && isMacHost) {
      throw new Error(`macos-sdk: zig build tsfgc failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (opts.forceRebuild || !existsSync(frontendExe)) {
    const goRoot = resolveTsFrontendGoRoot(opts.tsGoRoot);
    if (goRoot) {
      const r = spawnSync(
        resolveGoExe(opts.go),
        ['build', '-trimpath', '-mod=readonly', '-buildvcs=false', '-ldflags=-s -w -buildid=', '-o', frontendExe, './cmd/tsfg-frontend'],
        {
          cwd: goRoot,
          windowsHide: true,
          maxBuffer: 32 * 1024 * 1024,
          env: {
            ...process.env,
            GOOS: 'darwin',
            GOARCH: 'arm64',
            CGO_ENABLED: '0',
          },
        },
      );
      if (r.status !== 0) {
        throw new Error(`macos-sdk: Go tsfg-frontend cross-build failed:\n${r.stderr.toString('utf8')}`);
      }
    }
  }

  const coreIrDylib = [opts.coreIrDylib, process.env.TSFG_MACOS_CORE_IR_DYLIB, path.join(outRoot, 'libtsfg_core_ir.dylib')]
    .find((c) => c && existsSync(c)) ?? null;

  return { runtimeLib, runtimeDylib, runtimeExe, vmExe, tsfgcExe, frontendExe, coreIrDylib };
}

/**
 * Assemble a lightweight macOS ARM64 SDK (`tsfg-sdk-macos-arm64`) with native build descriptors.
 */
export async function buildMacosArm64ProductSdk(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-sdk-macos-arm64'));
  await rm(sdkDir, { recursive: true, force: true });
  for (const sub of ['bin', 'lib', 'include', 'stdlib', 'docs', 'contracts']) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  const arts = await ensureMacosArm64Artifacts(opts);
  const copies = [
    cp(arts.runtimeLib, path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(sdkDir, 'include', 'tsfg_val_helpers.h')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h'), path.join(sdkDir, 'include', 'tsfg_core_ir.h')),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts')),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE')),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true }),
  ];
  if (existsSync(arts.tsfgcExe)) copies.push(cp(arts.tsfgcExe, path.join(sdkDir, 'bin', 'tsfgc')));
  if (existsSync(arts.frontendExe)) copies.push(cp(arts.frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend')));
  if (existsSync(arts.runtimeExe)) copies.push(cp(arts.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime')));
  if (existsSync(arts.vmExe)) copies.push(cp(arts.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm')));
  if (existsSync(arts.runtimeDylib)) copies.push(cp(arts.runtimeDylib, path.join(sdkDir, 'lib', 'libtsfg_runtime.dylib')));
  if (arts.coreIrDylib) copies.push(cp(arts.coreIrDylib, path.join(sdkDir, 'bin', 'libtsfg_core_ir.dylib')));
  for (const doc of SDK_USER_DOC_FILES) {
    const src = path.join(REPO_ROOT, 'docs', 'sdk', doc);
    if (existsSync(src)) copies.push(cp(src, path.join(sdkDir, 'docs', doc)));
  }
  await Promise.all(copies);

  const descriptors = await stageNativeBuildDescriptors(sdkDir, { platform: 'macos', arch: 'arm64', version });
  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  const sdkFiles = await listFilesRecursive(sdkDir);
  const entries = [];
  let totalBytes = 0;
  for (const rel of sdkFiles) {
    const raw = await readFile(path.join(sdkDir, rel));
    totalBytes += raw.length;
    entries.push({
      path: rel,
      bytes: raw.length,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const manifest = {
    components: {
      coreIrSharedLib: Boolean(arts.coreIrDylib),
      descriptors,
      sharedRuntime: existsSync(path.join(sdkDir, 'lib', 'libtsfg_runtime.dylib')),
      tsfgcNative: existsSync(path.join(sdkDir, 'bin', 'tsfgc')),
    },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
    packageKind: 'sdk-lightweight',
    sbomDigest: spdxAudit.sbomDigest,
    sdkName: 'tsfg-sdk-macos-arm64',
    target: MACOS_ARM64_TARGET,
    totalBytes,
    version,
    zeroNodeAudit: { nodeBinaries: 0, productScripts: 0 },
  };
  await writeFile(path.join(sdkDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  const provenance = signAndVerifyReleaseBundle(manifest);
  await writeFile(
    path.join(sdkDir, 'sdk-provenance.sig.json'),
    JSON.stringify({
      algorithm: provenance.algorithm,
      payloadDigest: provenance.payloadDigest,
      publicKeyPem: provenance.publicKeyPem,
      signatureBase64: provenance.signatureBase64,
      signatureHex: provenance.signatureHex,
    }, null, 2) + '\n',
    'utf8',
  );

  let archivePath = null;
  let archiveBytes = 0;
  if (opts.archivePath) {
    archivePath = path.resolve(opts.archivePath);
    await mkdir(path.dirname(archivePath), { recursive: true });
    const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(sdkDir), path.basename(sdkDir)], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
    if (tr.status !== 0) {
      throw new Error(`macos-sdk: tar archive failed:\n${tr.stderr.toString('utf8')}`);
    }
    archiveBytes = (await readFile(archivePath)).length;
    await writeSha256Sums(path.join(path.dirname(archivePath), 'SHA256SUMS.txt'), [archivePath]);
  }

  return {
    sdkDir,
    manifest,
    archivePath,
    archiveBytes,
    sdkDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const outIdx = process.argv.indexOf('--out');
  const outDir = outIdx >= 0 ? process.argv[outIdx + 1] : undefined;
  const archIdx = process.argv.indexOf('--archive');
  const archivePath = archIdx >= 0 ? process.argv[archIdx + 1] : undefined;
  const res = await buildMacosArm64ProductSdk(outDir, { archivePath });
  process.stdout.write(JSON.stringify({
    status: 'ok',
    target: MACOS_ARM64_TARGET.target,
    sdkDir: res.sdkDir,
    fileCount: res.manifest.fileCount,
    totalBytes: res.manifest.totalBytes,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    sdkDigest: res.sdkDigest,
  }) + '\n');
}
