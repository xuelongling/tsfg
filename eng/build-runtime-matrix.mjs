// SPDX-License-Identifier: MIT
// Cross-Platform Runtime Static Library Matrix Builder (P2 1.2):
//   Cross-compiles self-contained `libtsfg_runtime.a` via Zig 0.16 (`runtime/build.zig -Dlib-only=true`)
//   for `linux-x64`, `linux-arm64`, `macos-arm64`, `android-arm64`, `ios-arm64`, `ohos-arm64`,
//   `wasm32-web-single`, and `wasm32-web-shared`,
//   verifies every archive header (`!<arch>\n` with ELF64 / Mach-O / Wasm32 object members),
//   writes `matrix-manifest.json` + `SHA256SUMS.txt`, and optionally packs `tsfg-runtime-targets-<version>.tar.gz`.
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, sha256 } from '../compiler/tsfg-identity.mjs';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../compiler/tsfg-paths.mjs';
import { writeSha256Sums } from './sdk-descriptors.mjs';

export const RUNTIME_MATRIX_TARGETS = Object.freeze([
  {
    id: 'linux-x64',
    zigTarget: 'x86_64-linux-gnu.2.36',
    zigCpu: 'x86_64_v2',
    triple: 'x86_64-unknown-linux-gnu',
    libName: 'libtsfg_runtime.a',
    category: 'desktop',
  },
  {
    id: 'linux-arm64',
    zigTarget: 'aarch64-linux-gnu.2.36',
    zigCpu: null,
    triple: 'aarch64-unknown-linux-gnu',
    libName: 'libtsfg_runtime.a',
    category: 'desktop',
  },
  {
    id: 'macos-arm64',
    zigTarget: 'aarch64-macos',
    zigCpu: null,
    triple: 'aarch64-apple-darwin',
    libName: 'libtsfg_runtime.a',
    category: 'desktop',
  },
  {
    id: 'android-arm64',
    zigTarget: 'aarch64-linux-android',
    zigCpu: null,
    triple: 'aarch64-linux-android',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
  },
  {
    id: 'ios-arm64',
    zigTarget: 'aarch64-ios',
    zigCpu: null,
    triple: 'aarch64-apple-ios',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
  },
  {
    id: 'ohos-arm64',
    zigTarget: 'aarch64-linux-musl',
    zigCpu: null,
    triple: 'aarch64-linux-ohos',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
  },
  {
    id: 'wasm32-web-single',
    zigTarget: 'wasm32-freestanding',
    zigCpu: 'mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals',
    triple: 'wasm32-unknown-unknown',
    libName: 'libtsfg_runtime.a',
    webThreading: 'single',
    category: 'web',
  },
  {
    id: 'wasm32-web-shared',
    zigTarget: 'wasm32-freestanding',
    zigCpu: 'mvp+simd128+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals+atomics',
    triple: 'wasm32-unknown-unknown',
    libName: 'libtsfg_runtime.a',
    webThreading: 'shared',
    category: 'web',
  },
]);

export function inspectArchiveHeader(buf) {
  const isWasm = buf.length >= 8 &&
    buf[0] === 0x00 && buf[1] === 0x61 && buf[2] === 0x73 && buf[3] === 0x6d &&
    buf[4] === 0x01 && buf[5] === 0x00 && buf[6] === 0x00 && buf[7] === 0x00;
  if (isWasm) {
    return {
      isArchive: false,
      isWasm: true,
      format: 'wasm32',
      ok: true,
    };
  }
  const isArchive = buf.length >= 8 && buf.subarray(0, 8).toString('ascii') === '!<arch>\n';
  const hasElf = buf.indexOf(Buffer.from([0x7f, 0x45, 0x4c, 0x46])) !== -1;
  const hasMachO = buf.indexOf(Buffer.from([0xcf, 0xfa, 0xed, 0xfe])) !== -1;
  const hasWasmObj = buf.indexOf(Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00])) !== -1;
  return {
    isArchive,
    isWasm: false,
    format: hasElf ? 'elf64' : hasMachO ? 'macho64' : hasWasmObj ? 'wasm32-ar' : 'unknown',
    ok: isArchive && (hasElf || hasMachO || hasWasmObj),
  };
}

/**
 * Cross-build the static `libtsfg_runtime.a` / `wasm32-web` matrix into `outDir`.
 * @param {string} [outDir]
 * @param {{ zig?: string, targets?: string[], archivePath?: string, version?: string, sha256SumsOut?: string | false }} [opts]
 */
export async function buildRuntimeStaticMatrix(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const stageDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-matrix'), `tsfg-runtime-targets-${version}`));
  await rm(stageDir, { recursive: true, force: true });
  await mkdir(path.join(stageDir, 'include'), { recursive: true });
  await mkdir(path.join(stageDir, 'lib'), { recursive: true });

  await Promise.all([
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(stageDir, 'include', 'tsfg_runtime.h')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(stageDir, 'include', 'tsfg_val_helpers.h')),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(stageDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(stageDir, 'NOTICE')),
  ]);

  const filterSet = opts.targets && opts.targets.length > 0 ? new Set(opts.targets) : null;
  const selected = filterSet
    ? RUNTIME_MATRIX_TARGETS.filter((t) => filterSet.has(t.id))
    : RUNTIME_MATRIX_TARGETS;
  if (selected.length === 0) {
    throw new Error(`runtime-matrix: no matching targets for filter ${JSON.stringify(opts.targets)}`);
  }

  const results = [];
  const sumFiles = [];

  for (const spec of selected) {
    const targetDir = path.join(stageDir, 'lib', spec.id);
    await mkdir(targetDir, { recursive: true });
    const args = [
      'build',
      `-Dtarget=${spec.zigTarget}`,
      ...(spec.zigCpu ? [`-Dcpu=${spec.zigCpu}`] : []),
      '-Dflat=true',
      '-Dlib-only=true',
      '--release=safe',
      '--prefix', targetDir,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ];
    const r = spawnSync(zigExe, args, {
      cwd: runtimeDir,
      windowsHide: true,
      maxBuffer: 32 * 1024 * 1024,
      env: zigEnv,
    });
    if (r.status !== 0) {
      throw new Error(`runtime-matrix: zig build failed for ${spec.id} (${spec.zigTarget}):\n${r.stderr.toString('utf8')}`);
    }
    const libPath = path.join(targetDir, spec.libName);
    if (!existsSync(libPath)) {
      throw new Error(`runtime-matrix: expected output missing: ${libPath}`);
    }
    const raw = await readFile(libPath);
    const audit = inspectArchiveHeader(raw);
    if (!audit.ok) {
      throw new Error(`runtime-matrix: archive header audit failed for ${spec.id}: ${JSON.stringify(audit)}`);
    }
    sumFiles.push(libPath);
    const relativeArtifact = path.relative(stageDir, libPath).replaceAll('\\', '/');
    results.push({
      id: spec.id,
      category: spec.category,
      triple: spec.triple,
      zigTarget: spec.zigTarget,
      ...('webThreading' in spec && spec.webThreading ? { webThreading: spec.webThreading } : {}),
      path: relativeArtifact,
      bytes: raw.length,
      format: audit.format,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const manifest = {
    contractSetId: contractSetId(),
    packageKind: 'runtime-targets-matrix',
    sdkName: `tsfg-runtime-targets-${version}`,
    targetCount: results.length,
    targets: results,
    version,
  };
  await writeFile(path.join(stageDir, 'matrix-manifest.json'), canonical(manifest) + '\n', 'utf8');
  const stageSums = await writeSha256Sums(path.join(stageDir, 'SHA256SUMS.txt'), sumFiles, { baseDir: stageDir });

  let archivePath = null;
  let archiveBytes = 0;
  let archiveSumsPath = null;
  if (opts.archivePath) {
    archivePath = path.resolve(opts.archivePath);
    await mkdir(path.dirname(archivePath), { recursive: true });
    const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(stageDir), path.basename(stageDir)], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
    });
    if (tr.status !== 0) {
      throw new Error(`runtime-matrix: tar archive failed:\n${tr.stderr.toString('utf8')}`);
    }
    archiveBytes = (await readFile(archivePath)).length;
    if (opts.sha256SumsOut !== false) {
      const sumsTarget = typeof opts.sha256SumsOut === 'string'
        ? path.resolve(opts.sha256SumsOut)
        : path.join(path.dirname(archivePath), 'SHA256SUMS.txt');
      const archSums = await writeSha256Sums(sumsTarget, [archivePath]);
      archiveSumsPath = archSums.outFile;
    }
  }

  return {
    stageDir,
    manifest,
    archivePath,
    archiveBytes,
    sha256SumsPath: archiveSumsPath ?? stageSums.outFile,
    stageSha256SumsPath: stageSums.outFile,
    matrixDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const outIdx = process.argv.indexOf('--out');
  const outDir = outIdx >= 0 ? process.argv[outIdx + 1] : undefined;
  const archIdx = process.argv.indexOf('--archive');
  const archivePath = archIdx >= 0 ? process.argv[archIdx + 1] : undefined;
  const verIdx = process.argv.indexOf('--version');
  const version = verIdx >= 0 ? process.argv[verIdx + 1] : undefined;
  const zigIdx = process.argv.indexOf('--zig');
  const zig = zigIdx >= 0 ? process.argv[zigIdx + 1] : undefined;
  const sumsIdx = process.argv.indexOf('--sha256sums');
  const sha256SumsOut = process.argv.includes('--no-sha256sums')
    ? false
    : (sumsIdx >= 0 ? process.argv[sumsIdx + 1] : undefined);
  const tgtIdx = process.argv.indexOf('--targets');
  const targets = tgtIdx >= 0 && process.argv[tgtIdx + 1]
    ? process.argv[tgtIdx + 1].split(',').map((s) => s.trim()).filter(Boolean)
    : undefined;
  const res = await buildRuntimeStaticMatrix(outDir, { archivePath, targets, version, zig, sha256SumsOut });
  process.stdout.write(JSON.stringify({
    status: 'ok',
    version: res.manifest.version,
    stageDir: res.stageDir,
    targetCount: res.manifest.targetCount,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    sha256SumsPath: res.sha256SumsPath,
    targets: res.manifest.targets.map((t) => ({ id: t.id, bytes: t.bytes, format: t.format, sha256: t.sha256 })),
  }) + '\n');
}
