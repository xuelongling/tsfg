// SPDX-License-Identifier: MIT
// Apple Multi-Slice XCFramework Packager & Structural/Mach-O Verifier:
//   Assembles a self-contained `TsfgRuntime.xcframework` (and optional `.tar.gz`,
//   zero symlinks/hardlinks) from `ios-arm64`, `ios-arm64-sim` (`ios-arm64-simulator`),
//   and `macos-arm64` static `libtsfg_runtime.a` archives + C/C++ headers
//   (`tsfg_runtime.h`, `tsfg_val_helpers.h`) + `module.modulemap` + Apple `Info.plist`,
//   and verifies directory structure, zero symlinks/hardlinks, and Mach-O 64
//   `CPU_TYPE_ARM64` + `LC_BUILD_VERSION` platform tags (`IOS=2`, `IOSSIMULATOR=7`, `MACOS=1`).
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { cp, lstat, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { REPO_ROOT, resolveTempDir } from '../compiler/tsfg-paths.mjs';
import {
  buildRuntimeStaticMatrix,
  inspectMachOArchivePlatforms,
  MACHO_PLATFORM_IOS,
  MACHO_PLATFORM_IOSSIMULATOR,
  MACHO_PLATFORM_MACOS,
} from './build-runtime-matrix.mjs';
import { writeSha256Sums } from './sdk-descriptors.mjs';

export const APPLE_XCFRAMEWORK_SLICES = Object.freeze([
  {
    matrixId: 'ios-arm64',
    libraryIdentifier: 'ios-arm64',
    supportedPlatform: 'ios',
    supportedPlatformVariant: null,
    expectedMachOPlatform: MACHO_PLATFORM_IOS,
    platformName: 'ios',
  },
  {
    matrixId: 'ios-arm64-sim',
    libraryIdentifier: 'ios-arm64-simulator',
    supportedPlatform: 'ios',
    supportedPlatformVariant: 'simulator',
    expectedMachOPlatform: MACHO_PLATFORM_IOSSIMULATOR,
    platformName: 'iossimulator',
  },
  {
    matrixId: 'macos-arm64',
    libraryIdentifier: 'macos-arm64',
    supportedPlatform: 'macos',
    supportedPlatformVariant: null,
    expectedMachOPlatform: MACHO_PLATFORM_MACOS,
    platformName: 'macos',
  },
]);

export const MODULE_MAP_TEXT = `// SPDX-License-Identifier: MIT
module TsfgRuntime {
    header "tsfg_runtime.h"
    header "tsfg_val_helpers.h"
    export *
}
`;

export function renderXcframeworkInfoPlist() {
  const dicts = APPLE_XCFRAMEWORK_SLICES.map((slice) => {
    const variantXml = slice.supportedPlatformVariant
      ? `\n\t\t\t<key>SupportedPlatformVariant</key>\n\t\t\t<string>${slice.supportedPlatformVariant}</string>`
      : '';
    return `\t\t<dict>
\t\t\t<key>BinaryPath</key>
\t\t\t<string>libtsfg_runtime.a</string>
\t\t\t<key>HeadersPath</key>
\t\t\t<string>Headers</string>
\t\t\t<key>LibraryIdentifier</key>
\t\t\t<string>${slice.libraryIdentifier}</string>
\t\t\t<key>LibraryPath</key>
\t\t\t<string>libtsfg_runtime.a</string>
\t\t\t<key>SupportedArchitectures</key>
\t\t\t<array>
\t\t\t\t<string>arm64</string>
\t\t\t</array>
\t\t\t<key>SupportedPlatform</key>
\t\t\t<string>${slice.supportedPlatform}</string>${variantXml}
\t\t</dict>`;
  }).join('\n');

  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>AvailableLibraries</key>
\t<array>
${dicts}
\t</array>
\t<key>CFBundlePackageType</key>
\t<string>XFWK</string>
\t<key>XCFrameworkFormatVersion</key>
\t<string>1.0</string>
</dict>
</plist>
`;
}

async function auditNoLinksAndCollectFiles(rootDir, relBase = '') {
  const entries = await readdir(rootDir, { withFileTypes: true });
  const files = [];
  const violations = [];
  for (const ent of entries) {
    const rel = relBase ? `${relBase}/${ent.name}` : ent.name;
    const full = path.join(rootDir, ent.name);
    const st = await lstat(full);
    if (st.isSymbolicLink()) {
      violations.push(`symlink forbidden in xcframework: ${rel}`);
      continue;
    }
    if (st.isDirectory()) {
      const sub = await auditNoLinksAndCollectFiles(full, rel);
      files.push(...sub.files);
      violations.push(...sub.violations);
    } else if (st.isFile()) {
      if (st.nlink > 1) {
        violations.push(`hardlink forbidden in xcframework (nlink=${st.nlink}): ${rel}`);
      }
      files.push(rel);
    }
  }
  return { files: files.sort(), violations };
}

/**
 * Verify `TsfgRuntime.xcframework` structural integrity, Apple `Info.plist`, zero symlinks/hardlinks,
 * headers + `module.modulemap`, and Mach-O 64 `CPU_TYPE_ARM64` + `LC_BUILD_VERSION` platform tags.
 * @param {string} xcframeworkDir
 */
export async function verifyAppleXcframework(xcframeworkDir) {
  const absDir = path.resolve(xcframeworkDir);
  const violations = [];
  if (!existsSync(absDir)) {
    return { ok: false, xcframeworkDir: absDir, slices: [], violations: [`directory not found: ${absDir}`] };
  }

  const linkAudit = await auditNoLinksAndCollectFiles(absDir);
  violations.push(...linkAudit.violations);

  const plistPath = path.join(absDir, 'Info.plist');
  if (!existsSync(plistPath)) {
    violations.push('missing Info.plist');
  } else {
    const plistText = await readFile(plistPath, 'utf8');
    if (!plistText.includes('<string>XFWK</string>')) violations.push('Info.plist missing CFBundlePackageType XFWK');
    if (!plistText.includes('<key>XCFrameworkFormatVersion</key>')) violations.push('Info.plist missing XCFrameworkFormatVersion');
    const binaryPathMatches = plistText.match(/<key>BinaryPath<\/key>\s*<string>libtsfg_runtime\.a<\/string>/g) ?? [];
    if (binaryPathMatches.length < APPLE_XCFRAMEWORK_SLICES.length) {
      violations.push(`Info.plist missing BinaryPath entries for slices (found ${binaryPathMatches.length}, expected ${APPLE_XCFRAMEWORK_SLICES.length})`);
    }
    for (const slice of APPLE_XCFRAMEWORK_SLICES) {
      if (!plistText.includes(`<string>${slice.libraryIdentifier}</string>`)) {
        violations.push(`Info.plist missing slice LibraryIdentifier '${slice.libraryIdentifier}'`);
      }
      if (slice.supportedPlatformVariant && !plistText.includes(`<string>${slice.supportedPlatformVariant}</string>`)) {
        violations.push(`Info.plist missing SupportedPlatformVariant '${slice.supportedPlatformVariant}'`);
      }
    }
  }

  const slices = [];
  for (const slice of APPLE_XCFRAMEWORK_SLICES) {
    const sliceDir = path.join(absDir, slice.libraryIdentifier);
    const libPath = path.join(sliceDir, 'libtsfg_runtime.a');
    const hdrRuntime = path.join(sliceDir, 'Headers', 'tsfg_runtime.h');
    const hdrVal = path.join(sliceDir, 'Headers', 'tsfg_val_helpers.h');
    const moduleMap = path.join(sliceDir, 'Headers', 'module.modulemap');
    const shadowedModulesMap = path.join(sliceDir, 'Modules', 'module.modulemap');

    for (const req of [
      { p: libPath, label: `${slice.libraryIdentifier}/libtsfg_runtime.a` },
      { p: hdrRuntime, label: `${slice.libraryIdentifier}/Headers/tsfg_runtime.h` },
      { p: hdrVal, label: `${slice.libraryIdentifier}/Headers/tsfg_val_helpers.h` },
      { p: moduleMap, label: `${slice.libraryIdentifier}/Headers/module.modulemap` },
    ]) {
      if (!existsSync(req.p)) violations.push(`missing required file: ${req.label}`);
    }
    if (existsSync(shadowedModulesMap)) {
      violations.push(
        `duplicate shadowed modulemap forbidden in static-library XCFramework slice: ${slice.libraryIdentifier}/Modules/module.modulemap`,
      );
    }

    let macho = null;
    let bytes = 0;
    let libSha256 = null;
    if (existsSync(libPath)) {
      const raw = await readFile(libPath);
      bytes = raw.length;
      libSha256 = `sha256:${createHash('sha256').update(raw).digest('hex')}`;
      macho = inspectMachOArchivePlatforms(raw);
      if (!macho.isArchive || macho.machoMemberCount === 0 || macho.arm64MemberCount !== macho.machoMemberCount) {
        violations.push(`${slice.libraryIdentifier}/libtsfg_runtime.a missing or non-ARM64 Mach-O archive members`);
      }
      if (!macho.platforms.includes(slice.expectedMachOPlatform)) {
        violations.push(
          `${slice.libraryIdentifier}/libtsfg_runtime.a LC_BUILD_VERSION mismatch: got ${JSON.stringify(macho.platformNames)}, expected '${slice.platformName}'`,
        );
      }
      const unexpected = macho.platforms.filter((p) => p !== slice.expectedMachOPlatform);
      if (unexpected.length > 0) {
        violations.push(
          `${slice.libraryIdentifier}/libtsfg_runtime.a contains mixed LC_BUILD_VERSION platforms: ${JSON.stringify(macho.platformNames)}`,
        );
      }
    }
    slices.push({
      libraryIdentifier: slice.libraryIdentifier,
      supportedPlatform: slice.supportedPlatform,
      supportedPlatformVariant: slice.supportedPlatformVariant,
      bytes,
      sha256: libSha256,
      machoPlatforms: macho?.platformNames ?? [],
      arm64MemberCount: macho?.arm64MemberCount ?? 0,
    });
  }

  return {
    ok: violations.length === 0,
    xcframeworkDir: absDir,
    fileCount: linkAudit.files.length,
    slices,
    violations,
  };
}

/**
 * Build `TsfgRuntime.xcframework` (and optional `.tar.gz` archive) from either a prebuilt
 * runtime matrix (`opts.matrixDir`) or by cross-compiling the 3 Apple targets with Zig 0.17.1.
 * @param {string} [outDir]
 * @param {{ matrixDir?: string, zig?: string, version?: string, archivePath?: string, sha256SumsOut?: string | false }} [opts]
 */
export async function buildAppleXcframework(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const xcfDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-xcframework'), 'TsfgRuntime.xcframework'));

  let matrixDir = opts.matrixDir ? path.resolve(opts.matrixDir) : null;
  let tempMatrixDir = null;
  if (!matrixDir) {
    tempMatrixDir = path.join(resolveTempDir('tsfg-xcframework'), `apple-matrix-${Date.now()}`);
    const mRes = await buildRuntimeStaticMatrix(tempMatrixDir, {
      zig: opts.zig,
      version,
      targets: APPLE_XCFRAMEWORK_SLICES.map((s) => s.matrixId),
      sha256SumsOut: false,
    });
    matrixDir = mRes.stageDir;
  }

  try {
    await rm(xcfDir, { recursive: true, force: true });
    await mkdir(xcfDir, { recursive: true });

    const hdrRuntimeSrc = path.join(REPO_ROOT, 'include', 'tsfg_runtime.h');
    const hdrValSrc = path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h');
    if (!existsSync(hdrRuntimeSrc) || !existsSync(hdrValSrc)) {
      throw new Error('apple-xcframework: missing include/tsfg_runtime.h or include/tsfg_val_helpers.h');
    }

    for (const slice of APPLE_XCFRAMEWORK_SLICES) {
      const libSrc = path.join(matrixDir, 'lib', slice.matrixId, 'libtsfg_runtime.a');
      if (!existsSync(libSrc)) {
        throw new Error(`apple-xcframework: missing static runtime archive: ${libSrc}`);
      }
      const sliceDir = path.join(xcfDir, slice.libraryIdentifier);
      const headersDir = path.join(sliceDir, 'Headers');
      await mkdir(headersDir, { recursive: true });
      await Promise.all([
        cp(libSrc, path.join(sliceDir, 'libtsfg_runtime.a'), { dereference: true }),
        cp(hdrRuntimeSrc, path.join(headersDir, 'tsfg_runtime.h'), { dereference: true }),
        cp(hdrValSrc, path.join(headersDir, 'tsfg_val_helpers.h'), { dereference: true }),
        writeFile(path.join(headersDir, 'module.modulemap'), MODULE_MAP_TEXT, 'utf8'),
      ]);
    }

    await Promise.all([
      writeFile(path.join(xcfDir, 'Info.plist'), renderXcframeworkInfoPlist(), 'utf8'),
      cp(path.join(REPO_ROOT, 'LICENSE'), path.join(xcfDir, 'LICENSE'), { dereference: true }),
      cp(path.join(REPO_ROOT, 'NOTICE'), path.join(xcfDir, 'NOTICE'), { dereference: true }),
    ]);

    const verification = await verifyAppleXcframework(xcfDir);
    if (!verification.ok) {
      throw new Error(`apple-xcframework: verification failed: ${JSON.stringify(verification.violations)}`);
    }

    let archivePath = null;
    let archiveBytes = 0;
    let sha256SumsPath = null;
    if (opts.archivePath) {
      archivePath = path.resolve(opts.archivePath);
      await mkdir(path.dirname(archivePath), { recursive: true });
      const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(xcfDir), path.basename(xcfDir)], {
        windowsHide: true,
        maxBuffer: 16 * 1024 * 1024,
        env: { ...process.env, COPYFILE_DISABLE: '1' },
      });
      if (tr.status !== 0) {
        throw new Error(`apple-xcframework: tar archive failed:\n${tr.stderr.toString('utf8')}`);
      }
      archiveBytes = (await readFile(archivePath)).length;
      if (opts.sha256SumsOut !== false) {
        const sumsTarget = typeof opts.sha256SumsOut === 'string'
          ? path.resolve(opts.sha256SumsOut)
          : path.join(path.dirname(archivePath), 'SHA256SUMS.txt');
        const sumsRes = await writeSha256Sums(sumsTarget, [archivePath]);
        sha256SumsPath = sumsRes.outFile;
      }
    }

    return {
      xcframeworkDir: xcfDir,
      version,
      verification,
      archivePath,
      archiveBytes,
      sha256SumsPath,
    };
  } finally {
    if (tempMatrixDir) {
      await rm(tempMatrixDir, { recursive: true, force: true });
    }
  }
}

function cliFlagValue(flag) {
  const idx = process.argv.indexOf(flag);
  return idx >= 0 ? process.argv[idx + 1] : undefined;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const verifyOnly = cliFlagValue('--verify');
  if (verifyOnly) {
    const v = await verifyAppleXcframework(verifyOnly);
    process.stdout.write(JSON.stringify(v) + '\n');
    if (!v.ok) process.exit(2);
  } else {
    const outDir = cliFlagValue('--out');
    const matrixDir = cliFlagValue('--matrix-dir');
    const archivePath = cliFlagValue('--archive');
    const version = cliFlagValue('--version');
    const zig = cliFlagValue('--zig');
    const sha256SumsOut = process.argv.includes('--no-sha256sums')
      ? false
      : cliFlagValue('--sha256sums');
    const res = await buildAppleXcframework(outDir, {
      matrixDir,
      archivePath,
      version,
      zig,
      sha256SumsOut,
    });
    process.stdout.write(JSON.stringify({
      status: 'ok',
      version: res.version,
      xcframeworkDir: res.xcframeworkDir,
      archivePath: res.archivePath,
      archiveBytes: res.archiveBytes,
      sha256SumsPath: res.sha256SumsPath,
      verification: res.verification,
    }) + '\n');
  }
}
