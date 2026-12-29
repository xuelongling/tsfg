// SPDX-License-Identifier: MIT
// Cross-Platform Runtime Static Library Matrix Builder (P2 1.2):
//   Cross-compiles self-contained `libtsfg_runtime.a` via Zig 0.17.1 (`runtime/build.zig -Dlib-only=true`)
//   for `linux-x64`, `linux-arm64`, `macos-arm64`, `android-arm64`, `ios-arm64`, `ohos-arm64`,
//   `wasm32-web-single`, and `wasm32-web-shared`,
//   verifies every archive header (`!<arch>\n` with ELF64 / Mach-O / Wasm32 object members),
//   writes `matrix-manifest.json` + `SHA256SUMS.txt`, and optionally packs `tsfg-runtime-targets-<version>.tar.gz`.
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, sha256 } from '../compiler/tsfg-identity.mjs';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../compiler/tsfg-paths.mjs';
import { writeSha256Sums } from './sdk-descriptors.mjs';

export const MACHO_PLATFORM_MACOS = 1;
export const MACHO_PLATFORM_IOS = 2;
export const MACHO_PLATFORM_IOSSIMULATOR = 7;
const MACHO_PLATFORM_NAMES = Object.freeze({
  [MACHO_PLATFORM_MACOS]: 'macos',
  [MACHO_PLATFORM_IOS]: 'ios',
  [MACHO_PLATFORM_IOSSIMULATOR]: 'iossimulator',
});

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
    zigTarget: 'aarch64-macos.13.0',
    zigCpu: null,
    triple: 'aarch64-apple-macosx13.0.0',
    libName: 'libtsfg_runtime.a',
    category: 'desktop',
    expectedMachOPlatform: MACHO_PLATFORM_MACOS,
  },
  {
    id: 'android-arm64',
    zigTarget: 'aarch64-linux-android',
    zigCpu: null,
    triple: 'aarch64-linux-android24',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
  },
  {
    id: 'ios-arm64',
    zigTarget: 'aarch64-ios.16.0',
    zigCpu: null,
    triple: 'aarch64-apple-ios16.0',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
    expectedMachOPlatform: MACHO_PLATFORM_IOS,
  },
  {
    id: 'ios-arm64-sim',
    zigTarget: 'aarch64-ios.16.0-simulator',
    zigCpu: null,
    triple: 'aarch64-apple-ios16.0-simulator',
    libName: 'libtsfg_runtime.a',
    category: 'mobile',
    expectedMachOPlatform: MACHO_PLATFORM_IOSSIMULATOR,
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

/**
 * Inspect Mach-O 64 object members inside a Unix `.a` static archive, extracting
 * `CPU_TYPE_ARM64` (`0x0100000c`) and `LC_BUILD_VERSION` (`0x32`) platform tags
 * (`MACOS=1`, `IOS=2`, `IOSSIMULATOR=7`).
 * @param {Buffer} buf
 */
export function inspectMachOArchivePlatforms(buf) {
  const isArchive = buf.length >= 8 && buf.subarray(0, 8).toString('ascii') === '!<arch>\n';
  if (!isArchive) {
    return { isArchive: false, machoMemberCount: 0, arm64MemberCount: 0, platforms: [], platformNames: [] };
  }
  const platforms = new Set();
  let machoMemberCount = 0;
  let arm64MemberCount = 0;
  let off = 8;
  while (off + 60 <= buf.length) {
    const hdr = buf.subarray(off, off + 60);
    if (hdr[58] !== 0x60 || hdr[59] !== 0x0a) break;
    const rawName = hdr.subarray(0, 16).toString('ascii').trim();
    const size = Number.parseInt(hdr.subarray(48, 58).toString('ascii').trim(), 10);
    if (!Number.isFinite(size) || size < 0) break;
    const payloadStart = off + 60;
    const payloadEnd = Math.min(buf.length, payloadStart + size);
    let objStart = payloadStart;
    if (rawName.startsWith('#1/')) {
      const extLen = Number.parseInt(rawName.slice(3), 10);
      if (Number.isFinite(extLen) && extLen > 0) {
        objStart = Math.min(payloadEnd, payloadStart + extLen);
      }
    }
    if (objStart + 32 <= payloadEnd && buf.readUInt32LE(objStart) === 0xfeedfacf) {
      machoMemberCount++;
      const cputype = buf.readUInt32LE(objStart + 4);
      if (cputype === 0x0100000c) arm64MemberCount++;
      const ncmds = buf.readUInt32LE(objStart + 16);
      const sizeofcmds = buf.readUInt32LE(objStart + 20);
      const cmdsEnd = Math.min(payloadEnd, objStart + 32 + sizeofcmds);
      let cmdOff = objStart + 32;
      for (let i = 0; i < ncmds && cmdOff + 8 <= cmdsEnd; i++) {
        const cmd = buf.readUInt32LE(cmdOff);
        const cmdsize = buf.readUInt32LE(cmdOff + 4);
        if (cmdsize < 8 || cmdOff + cmdsize > cmdsEnd) break;
        if (cmd === 0x32 && cmdsize >= 24) {
          platforms.add(buf.readUInt32LE(cmdOff + 8));
        }
        cmdOff += cmdsize;
      }
    }
    off = payloadStart + size + (size % 2);
  }
  const platformList = [...platforms].sort((a, b) => a - b);
  return {
    isArchive: true,
    machoMemberCount,
    arm64MemberCount,
    platforms: platformList,
    platformNames: platformList.map((p) => MACHO_PLATFORM_NAMES[p] ?? `unknown(${p})`),
  };
}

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
  if (!isArchive) {
    return { isArchive: false, isWasm: false, format: 'unknown', ok: false };
  }
  let elfMembers = 0;
  let machoMembers = 0;
  let wasmMembers = 0;
  let off = 8;
  while (off + 60 <= buf.length) {
    const hdr = buf.subarray(off, off + 60);
    if (hdr[58] !== 0x60 || hdr[59] !== 0x0a) break;
    const rawName = hdr.subarray(0, 16).toString('ascii').trim();
    const size = Number.parseInt(hdr.subarray(48, 58).toString('ascii').trim(), 10);
    if (!Number.isFinite(size) || size < 0) break;
    const payloadStart = off + 60;
    const payloadEnd = Math.min(buf.length, payloadStart + size);
    let objStart = payloadStart;
    if (rawName.startsWith('#1/')) {
      const extLen = Number.parseInt(rawName.slice(3), 10);
      if (Number.isFinite(extLen) && extLen > 0) {
        objStart = Math.min(payloadEnd, payloadStart + extLen);
      }
    }
    if (objStart + 8 <= payloadEnd) {
      if (buf[objStart] === 0x7f && buf[objStart + 1] === 0x45 && buf[objStart + 2] === 0x4c && buf[objStart + 3] === 0x46) {
        elfMembers++;
      } else if (buf.readUInt32LE(objStart) === 0xfeedfacf) {
        machoMembers++;
      } else if (
        buf[objStart] === 0x00 && buf[objStart + 1] === 0x61 && buf[objStart + 2] === 0x73 && buf[objStart + 3] === 0x6d &&
        buf[objStart + 4] === 0x01 && buf[objStart + 5] === 0x00 && buf[objStart + 6] === 0x00 && buf[objStart + 7] === 0x00
      ) {
        wasmMembers++;
      }
    }
    off = payloadStart + size + (size % 2);
  }
  const macho = machoMembers > 0 ? inspectMachOArchivePlatforms(buf) : null;
  const format = machoMembers > 0 ? 'macho64' : elfMembers > 0 ? 'elf64' : wasmMembers > 0 ? 'wasm32-ar' : 'unknown';
  return {
    isArchive: true,
    isWasm: false,
    format,
    ...(macho ? { machoPlatforms: macho.platforms, machoPlatformNames: macho.platformNames, arm64MemberCount: macho.arm64MemberCount, machoMemberCount: macho.machoMemberCount } : {}),
    ok: format !== 'unknown',
  };
}

function resolveStripExe(overrideExe = undefined) {
  const hostCacheName = process.arch === 'arm64' ? 'llvm-arm64' : 'llvm';
  const cacheRoots = [
    process.env.TSFG_TOOLS_CACHE,
    path.join(os.homedir(), '.cache', 'tsfg-tools'),
  ].filter(Boolean);
  const candidates = [
    overrideExe,
    process.env.TSFG_LLVM_STRIP,
    process.env.TSFG_HOST_LLVM_BIN ? path.join(process.env.TSFG_HOST_LLVM_BIN, 'llvm-strip') : null,
    process.env.TSFG_LOCKED_LLVM ? path.join(process.env.TSFG_LOCKED_LLVM, 'llvm-strip') : null,
    ...cacheRoots.map((r) => path.join(r, hostCacheName, 'bin', 'llvm-strip')),
    ...cacheRoots.map((r) => path.join(r, 'llvm', 'bin', 'llvm-strip')),
    'llvm-strip',
  ].filter(Boolean);
  for (const c of candidates) {
    if (c === 'llvm-strip') {
      const probe = spawnSync(c, ['--version'], { windowsHide: true });
      if (probe.status === 0) return c;
    } else if (existsSync(c)) {
      return c;
    }
  }
  return null;
}

/**
 * Cross-build the static `libtsfg_runtime.a` / `wasm32-web` matrix into `outDir`.
 * @param {string} [outDir]
 * @param {{ zig?: string, stripExe?: string, stripBinaries?: boolean, targets?: string[], archivePath?: string, version?: string, sha256SumsOut?: string | false }} [opts]
 */
export async function buildRuntimeStaticMatrix(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const zigExe = resolveZigExe(opts.zig);
  const stripExe = opts.stripBinaries === false ? null : resolveStripExe(opts.stripExe);
  const zigEnv = resolveZigCacheEnv();
  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const stageDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-matrix'), `tsfg-runtime-targets-${version}`));
  await rm(stageDir, { recursive: true, force: true });
  await mkdir(path.join(stageDir, 'include'), { recursive: true });
  await mkdir(path.join(stageDir, 'lib'), { recursive: true });

  await Promise.all([
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(stageDir, 'include', 'tsfg_runtime.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(stageDir, 'include', 'tsfg_val_helpers.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(stageDir, 'LICENSE'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(stageDir, 'NOTICE'), { dereference: true }),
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
    if (stripExe) {
      const sr = spawnSync(stripExe, ['--strip-debug', libPath], {
        windowsHide: true,
        maxBuffer: 8 * 1024 * 1024,
      });
      if (sr.status !== 0) {
        throw new Error(`runtime-matrix: llvm-strip --strip-debug failed for ${spec.id}:\n${sr.stderr.toString('utf8')}`);
      }
    }
    const raw = await readFile(libPath);
    const audit = inspectArchiveHeader(raw);
    if (!audit.ok) {
      throw new Error(`runtime-matrix: archive header audit failed for ${spec.id}: ${JSON.stringify(audit)}`);
    }
    if ('expectedMachOPlatform' in spec && spec.expectedMachOPlatform !== undefined) {
      const macho = inspectMachOArchivePlatforms(raw);
      if (macho.machoMemberCount === 0 || macho.arm64MemberCount !== macho.machoMemberCount || macho.platforms.length === 0) {
        throw new Error(`runtime-matrix: ${spec.id} missing or non-ARM64 Mach-O LC_BUILD_VERSION metadata: ${JSON.stringify(macho)}`);
      }
      const mismatch = macho.platforms.filter((p) => p !== spec.expectedMachOPlatform);
      if (mismatch.length > 0 || !macho.platforms.includes(spec.expectedMachOPlatform)) {
        throw new Error(
          `runtime-matrix: ${spec.id} Mach-O LC_BUILD_VERSION platform mismatch (got ${JSON.stringify(macho.platformNames)}, expected ${MACHO_PLATFORM_NAMES[spec.expectedMachOPlatform]})`,
        );
      }
    }
    sumFiles.push(libPath);
    const relativeArtifact = path.relative(stageDir, libPath).replaceAll('\\', '/');
    results.push({
      id: spec.id,
      category: spec.category,
      triple: spec.triple,
      zigTarget: spec.zigTarget,
      ...('webThreading' in spec && spec.webThreading ? { webThreading: spec.webThreading } : {}),
      ...(audit.machoPlatformNames && audit.machoPlatformNames.length > 0 ? { machoPlatform: audit.machoPlatformNames[0] } : {}),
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
