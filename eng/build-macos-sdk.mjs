// SPDX-License-Identifier: MIT
// macOS ARM64 (`macos-arm64`, `aarch64-apple-macosx13.0.0`) Native Apple Silicon SDK & AOT Toolchain Packager:
//   Assembles `tsfg-sdk-macos-arm64.tar.gz` (`GOOS=darwin GOARCH=arm64` `tsfg-frontend`, Zig `aarch64-macos`
//   `tsfgc`/`tsfg-runtime`/`tsfg-vm`/`libtsfg_runtime.{a,dylib}`, `@rpath/libtsfg_core_ir.dylib`, native
//   CMake/pkg-config/Zig descriptors, docs, examples, SBOM, Ed25519 provenance) and companion
//   `tsfg-aot-toolchain-macos-arm64.tar.gz` (`ld64.lld`, `wasm-ld`, `ld.lld`, `dsymutil`, `llvm-objcopy`,
//   `llvm-objdump`, zero symlinks/hardlinks) with strict Mach-O 64 `CPU_TYPE_ARM64` + ad-hoc `LC_CODE_SIGNATURE`
//   enforcement.
import { createHash } from 'node:crypto';
import { existsSync, realpathSync } from 'node:fs';
import { chmod, cp, lstat, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, sha256 } from '../compiler/tsfg-identity.mjs';
import { isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import { REPO_ROOT, resolveTempDir, resolveZigCacheEnv, resolveZigExe } from '../compiler/tsfg-paths.mjs';
import { auditSpdxAndGenerateSbom, signAndVerifyReleaseBundle } from '../tooling/release/release-audit.mjs';
import { inspectCoreIrTargets } from './build-linux-sdk.mjs';
import { inspectMachOArchivePlatforms, MACHO_PLATFORM_MACOS } from './build-runtime-matrix.mjs';
import { stageNativeBuildDescriptors, writeSha256Sums } from './sdk-descriptors.mjs';

export const MACOS_ARM64_TARGET = Object.freeze({
  arch: 'arm64',
  llvmDataLayout: 'e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32',
  os: 'macos',
  pointerBits: 64,
  target: 'macos-arm64',
  triple: 'aarch64-apple-macosx13.0.0',
});

const MH_MAGIC_64 = 0xfeedfacf;
const CPU_TYPE_ARM64 = 0x0100000c;
const MH_EXECUTE = 2;
const MH_DYLIB = 6;
const LC_LOAD_DYLIB = 0x0c;
const LC_ID_DYLIB = 0x0d;
const LC_CODE_SIGNATURE = 0x1d;
const LC_LAZY_LOAD_DYLIB = 0x20;
const LC_BUILD_VERSION = 0x32;
const LC_LOAD_WEAK_DYLIB = 0x80000018;
const LC_REEXPORT_DYLIB = 0x8000001f;
const LC_LOAD_UPWARD_DYLIB = 0x80000023;
const CSMAGIC_EMBEDDED_SIGNATURE = 0xfade0cc0;
const CSMAGIC_CODEDIRECTORY = 0xfade0c02;

const FORBIDDEN_DYLIB_PATTERNS = [
  /tsfg[_-]core[_-]ir/i,
  /tsfg[_-]frontend/i,
  /llvm/i,
  /mlir/i,
  /clang/i,
  /libnode/i,
  /\bnode\b/i,
  /quickjs/i,
  /hermes/i,
];

const SDK_USER_DOC_FILES = [
  'README.md',
  'getting-started.md',
  'language-guide.md',
  'cli-and-project.md',
  'embedding-c-abi.md',
  'gpu-and-deployment.md',
];

const MACOS_SDK_README_MD = `<!-- SPDX-License-Identifier: MIT -->

# tsfg macOS ARM64 (Apple Silicon) Binary SDK

Self-contained lightweight macOS ARM64 (\`macos-arm64\`, \`aarch64-apple-macosx13.0.0\`, Apple M1/M2/M3/M4, ad-hoc code signed) binary distribution for **tsfg (TypeScript for Games)**.

## Contents

- \`bin/\` — \`tsfgc\`, \`tsfg-frontend\`, \`libtsfg_core_ir.dylib\` (\`@rpath/libtsfg_core_ir.dylib\`), \`tsfg-runtime\`, \`tsfg-vm\`
- \`lib/\` — \`libtsfg_runtime.a\`, \`libtsfg_runtime.dylib\`, \`lib/pkgconfig/tsfg.pc\`
- \`cmake/\` — \`tsfgConfig.cmake\`, \`tsfgConfigVersion.cmake\`
- \`zig/\` — \`tsfg_sdk.zig\` Zig 0.17.1 integration helper
- \`include/\` — \`tsfg_runtime.h\`, \`tsfg_val_helpers.h\`, \`tsfg_core_ir.h\`
- \`stdlib/\` — \`tsfg-prelude.d.ts\`
- \`contracts/\`, \`docs/\`, \`sdk-manifest.json\`, \`sdk-provenance.sig.json\`, \`spdx-sbom.json\`, \`LICENSE\`, \`NOTICE\`

For AOT \`hot-dylib\`, \`wasm32-web\`, Linux ARM64, and Android 16 KB ELF cross-linking, extract the companion \`tsfg-aot-toolchain-macos-arm64\` archive (providing \`ld64.lld\`, \`wasm-ld\`, \`ld.lld\`, \`dsymutil\`, \`llvm-objcopy\`, and \`llvm-objdump\`) next to this directory or set \`TSFG_AOT_TOOLCHAIN_DIR\`.
`;

export function renderMacosLldTrampolineC(argv0Name, siblingTarget = 'ld64.lld') {
  return `/* SPDX-License-Identifier: MIT */
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc <= 0 || !argv || !argv[0]) {
    fprintf(stderr, "${argv0Name}: missing argv[0]\\n");
    return 127;
  }
  char raw_self[PATH_MAX];
  uint32_t sz = (uint32_t)sizeof(raw_self);
  char *self_buf = raw_self;
  char *heap_buf = NULL;
  if (_NSGetExecutablePath(raw_self, &sz) != 0) {
    heap_buf = (char *)malloc(sz);
    if (!heap_buf || _NSGetExecutablePath(heap_buf, &sz) != 0) {
      free(heap_buf);
      fprintf(stderr, "${argv0Name}: _NSGetExecutablePath failed\\n");
      return 127;
    }
    self_buf = heap_buf;
  }
  char resolved[PATH_MAX];
  if (!realpath(self_buf, resolved)) {
    fprintf(stderr, "${argv0Name}: realpath(%s) failed: %s\\n", self_buf, strerror(errno));
    free(heap_buf);
    return 127;
  }
  free(heap_buf);
  char *slash = strrchr(resolved, '/');
  if (!slash) {
    fprintf(stderr, "${argv0Name}: invalid executable path\\n");
    return 127;
  }
  size_t dir_len = (size_t)(slash - resolved + 1);
  const char *target = "${siblingTarget}";
  size_t target_len = strlen(target);
  if (dir_len + target_len + 1 > sizeof(resolved)) {
    fprintf(stderr, "${argv0Name}: path too long\\n");
    return 127;
  }
  memcpy(resolved + dir_len, target, target_len + 1);
  argv[0] = (char *)"${argv0Name}";
  execv(resolved, argv);
  fprintf(stderr, "${argv0Name}: failed to exec %s: %s\\n", resolved, strerror(errno));
  return 127;
}
`;
}

function readCString(buf, start, limit) {
  if (start < 0 || start >= limit || start >= buf.length) return '';
  let end = start;
  const max = Math.min(limit, buf.length);
  while (end < max && buf[end] !== 0) end++;
  return buf.subarray(start, end).toString('utf8');
}

function isValidCodeSignatureSuperBlob(buf, dataoff, datasize) {
  if (datasize < 12 || dataoff + datasize > buf.length) return false;
  const sbMagic = buf.readUInt32BE(dataoff);
  if (sbMagic !== CSMAGIC_EMBEDDED_SIGNATURE) return false;
  const sbLen = buf.readUInt32BE(dataoff + 4);
  const sbCount = buf.readUInt32BE(dataoff + 8);
  if (sbLen < 12 || sbLen > datasize) return false;
  if (sbCount === 0 || sbCount > 1024) return false;
  const indexTableEnd = 12 + sbCount * 8;
  if (indexTableEnd > sbLen) return false;
  let hasCodeDirectory = false;
  for (let i = 0; i < sbCount; i++) {
    const idxOff = dataoff + 12 + i * 8;
    const blobRelOff = buf.readUInt32BE(idxOff + 4);
    if (blobRelOff < indexTableEnd || blobRelOff + 8 > sbLen) return false;
    const blobAbs = dataoff + blobRelOff;
    const subMagic = buf.readUInt32BE(blobAbs);
    const subLen = buf.readUInt32BE(blobAbs + 4);
    if (subLen < 8 || blobRelOff + subLen > sbLen) return false;
    if (subMagic === CSMAGIC_CODEDIRECTORY) {
      if (subLen < 44) return false;
      hasCodeDirectory = true;
    }
  }
  return hasCodeDirectory;
}

/**
 * Pure Node.js Mach-O 64 binary inspector checking `CPU_TYPE_ARM64`, `LC_BUILD_VERSION`,
 * `LC_CODE_SIGNATURE` (`CS_SuperBlob` + `CS_CodeDirectory`), `LC_ID_DYLIB`, and all load-dylib
 * commands (`LC_LOAD_DYLIB`, `LC_LOAD_WEAK_DYLIB`, `LC_REEXPORT_DYLIB`, `LC_LOAD_UPWARD_DYLIB`,
 * `LC_LAZY_LOAD_DYLIB`), with fail-closed load-command truncation / duplicate signature detection.
 * @param {Buffer | Uint8Array} rawBytes
 * @param {string} [label]
 */
export function inspectMachO64Bytes(rawBytes, label = '<memory>') {
  const buf = Buffer.isBuffer(rawBytes) ? rawBytes : Buffer.from(rawBytes);
  if (buf.length < 32) {
    return { path: path.basename(label), isMachO64: false, isArm64: false, ok: false };
  }
  const magic = buf.readUInt32LE(0);
  if (magic !== MH_MAGIC_64) {
    return { path: path.basename(label), isMachO64: false, isArm64: false, ok: false };
  }
  const cputype = buf.readUInt32LE(4);
  const isArm64 = cputype === CPU_TYPE_ARM64;
  const filetype = buf.readUInt32LE(12);
  const ncmds = buf.readUInt32LE(16);
  const sizeofcmds = buf.readUInt32LE(20);

  let loadCommandsTruncated = (32 + sizeofcmds > buf.length) || ncmds > 4096;
  let hasCodeSignature = false;
  let codeSignatureCount = 0;
  let codeSignatureSize = 0;
  let codeSignatureValidSuperBlob = false;
  let hasBuildVersion = false;
  let platform = 0;
  let minos = null;
  let sdk = null;
  let installName = null;
  const dylibs = [];

  const cmdsEnd = Math.min(buf.length, 32 + sizeofcmds);
  const capCmds = Math.min(ncmds, 4096);
  let off = 32;
  for (let i = 0; i < capCmds; i++) {
    if (off + 8 > cmdsEnd) {
      loadCommandsTruncated = true;
      break;
    }
    const cmd = buf.readUInt32LE(off);
    const cmdsize = buf.readUInt32LE(off + 4);
    if (cmdsize < 8 || off + cmdsize > cmdsEnd) {
      loadCommandsTruncated = true;
      break;
    }

    if (cmd === LC_CODE_SIGNATURE) {
      hasCodeSignature = true;
      codeSignatureCount++;
      codeSignatureValidSuperBlob = false;
      if (cmdsize < 16) {
        loadCommandsTruncated = true;
      } else {
        const dataoff = buf.readUInt32LE(off + 8);
        codeSignatureSize = buf.readUInt32LE(off + 12);
        codeSignatureValidSuperBlob = isValidCodeSignatureSuperBlob(buf, dataoff, codeSignatureSize);
      }
    } else if (cmd === LC_BUILD_VERSION) {
      if (cmdsize < 24) {
        loadCommandsTruncated = true;
      } else {
        hasBuildVersion = true;
        platform = buf.readUInt32LE(off + 8);
        const minosRaw = buf.readUInt32LE(off + 12);
        const sdkRaw = buf.readUInt32LE(off + 16);
        minos = `${(minosRaw >>> 16) & 0xffff}.${(minosRaw >>> 8) & 0xff}.${minosRaw & 0xff}`;
        sdk = `${(sdkRaw >>> 16) & 0xffff}.${(sdkRaw >>> 8) & 0xff}.${sdkRaw & 0xff}`;
      }
    } else if (cmd === LC_ID_DYLIB) {
      if (cmdsize < 24) {
        loadCommandsTruncated = true;
      } else {
        const nameOff = buf.readUInt32LE(off + 8);
        if (nameOff >= 24 && nameOff < cmdsize) installName = readCString(buf, off + nameOff, off + cmdsize);
        else loadCommandsTruncated = true;
      }
    } else if (
      cmd === LC_LOAD_DYLIB ||
      cmd === LC_LOAD_WEAK_DYLIB ||
      cmd === LC_REEXPORT_DYLIB ||
      cmd === LC_LOAD_UPWARD_DYLIB ||
      cmd === LC_LAZY_LOAD_DYLIB
    ) {
      if (cmdsize < 24) {
        loadCommandsTruncated = true;
      } else {
        const nameOff = buf.readUInt32LE(off + 8);
        if (nameOff >= 24 && nameOff < cmdsize) {
          const lib = readCString(buf, off + nameOff, off + cmdsize);
          if (lib) dylibs.push(lib);
        } else {
          loadCommandsTruncated = true;
        }
      }
    }
    off += cmdsize;
  }

  const forbidden = dylibs.filter((d) => FORBIDDEN_DYLIB_PATTERNS.some((re) => re.test(d)));
  const requiresSignature = isArm64 && (filetype === MH_EXECUTE || filetype === MH_DYLIB);
  const sigOk = !requiresSignature || (hasCodeSignature && codeSignatureCount === 1 && codeSignatureSize > 0 && codeSignatureValidSuperBlob);

  return {
    path: path.basename(label),
    bytes: buf.length,
    sha256: `sha256:${createHash('sha256').update(buf).digest('hex')}`,
    isMachO64: true,
    cputype,
    isArm64,
    filetype,
    loadCommandsTruncated,
    hasCodeSignature,
    codeSignatureCount,
    codeSignatureSize,
    codeSignatureValidSuperBlob,
    hasBuildVersion,
    platform,
    minos,
    sdk,
    installName,
    dylibs: [...new Set(dylibs)],
    forbidden: [...new Set(forbidden)],
    ok: isArm64 && !loadCommandsTruncated && codeSignatureCount <= 1 && sigOk && forbidden.length === 0,
  };
}

export async function inspectMachO64Binary(filePath) {
  const buf = await readFile(filePath);
  return inspectMachO64Bytes(buf, filePath);
}

function cachedTsfgToolsPath(...segments) {
  const roots = [
    process.env.TSFG_TOOLS_CACHE,
    path.join(os.homedir(), '.cache', 'tsfg-tools'),
  ].filter(Boolean);
  for (const r of roots) {
    const p = path.join(r, ...segments);
    if (existsSync(p)) return p;
  }
  return null;
}

function resolveGoExe(overridePath = undefined) {
  for (const c of [overridePath, process.env.TSFG_LOCKED_GO, process.env.TSFG_GO_EXE, cachedTsfgToolsPath('go', 'bin', 'go'), 'go'].filter(Boolean)) {
    if (c === 'go' || existsSync(c)) return c;
  }
  return 'go';
}

function resolveLlvmBinDir(overrideDir = undefined) {
  const candidates = [
    overrideDir,
    process.env.TSFG_LOCKED_LLVM,
    process.env.TSFG_MLIR_SDK_DIR ? path.join(process.env.TSFG_MLIR_SDK_DIR, 'bin') : null,
    cachedTsfgToolsPath('llvm', 'bin'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(c)) return path.resolve(c);
  }
  return null;
}

function resolveMlirSdkDir(overrideDir = undefined, llvmBinOverride = undefined) {
  const llvmBin = resolveLlvmBinDir(llvmBinOverride);
  const candidates = [
    overrideDir,
    llvmBinOverride ? path.resolve(llvmBinOverride, '..') : null,
    process.env.TSFG_MLIR_SDK_DIR,
    llvmBin ? path.resolve(llvmBin, '..') : null,
    cachedTsfgToolsPath('llvm'),
  ].filter(Boolean);
  for (const c of candidates) {
    const abs = path.resolve(c);
    if (
      existsSync(path.join(abs, 'lib', 'cmake', 'llvm', 'LLVMConfig.cmake')) &&
      existsSync(path.join(abs, 'lib', 'cmake', 'mlir', 'MLIRConfig.cmake'))
    ) {
      return abs;
    }
  }
  return null;
}

function resolveTsFrontendGoRoot(overrideRoot = undefined) {
  for (const c of [
    overrideRoot,
    process.env.TSFG_TYPESCRIPT_GO_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
    path.resolve(REPO_ROOT, '..', 'TypeScript', 'tsc'),
  ].filter(Boolean)) {
    if (
      existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'frontend_command.go')) ||
      existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'main.go'))
    ) {
      return path.resolve(c);
    }
  }
  return null;
}

function sameRealFile(a, b) {
  try {
    return realpathSync(a) === realpathSync(b);
  } catch {
    return false;
  }
}

async function listFilesRecursive(dir, relBase = '') {
  const entries = await readdir(dir, { withFileTypes: true });
  const out = [];
  for (const e of entries) {
    const rel = relBase ? `${relBase}/${e.name}` : e.name;
    const full = path.join(dir, e.name);
    const st = await lstat(full);
    if (st.isSymbolicLink()) {
      throw new Error(`macos-sdk: symlink forbidden in staged release bundle: ${rel}`);
    }
    if (st.isDirectory()) {
      out.push(...(await listFilesRecursive(full, rel)));
    } else if (st.isFile()) {
      if (st.nlink > 1) {
        throw new Error(`macos-sdk: hardlink forbidden in staged release bundle (nlink=${st.nlink}): ${rel}`);
      }
      out.push(rel);
    }
  }
  return out.sort();
}

function auditZeroNodeSdkFiles(sdkFiles) {
  const nodeFiles = sdkFiles.filter((rel) => /(^|\/)node(\.exe)?$/i.test(rel) || rel.startsWith('toolchain/node/'));
  const scriptFiles = sdkFiles.filter((rel) => /\.(mjs|cjs)$/i.test(rel));
  const violations = [...new Set([...nodeFiles, ...scriptFiles])].sort();
  return {
    ok: violations.length === 0,
    nodeBinaries: nodeFiles.length,
    productScripts: scriptFiles.length,
    violations,
  };
}

/**
 * Enforce ad-hoc code signing on Apple Silicon Mach-O binaries: on `darwin` hosts, sets
 * `@rpath/<basename>` install_name (when required), unconditionally re-signs via
 * `codesign --force --sign -` whenever the binary was mutated by `install_name_tool` or lacks a
 * valid `CS_SuperBlob`+`CS_CodeDirectory`, verifies via `codesign --verify --strict`, and audits
 * via the pure Node.js Mach-O 64 parser.
 */
async function enforceAdhocCodesignAndAudit(filePath, { requireRpathInstallName = false, allowCoreIrDeps = false } = {}) {
  let info = await inspectMachO64Binary(filePath);
  let mutated = false;
  if (process.platform === 'darwin' && info.isMachO64 && info.isArm64 && requireRpathInstallName && info.filetype === MH_DYLIB) {
    const expectedId = `@rpath/${path.basename(filePath)}`;
    if (info.installName !== expectedId) {
      const intRes = spawnSync('install_name_tool', ['-id', expectedId, filePath], { windowsHide: true });
      if (intRes.status !== 0) {
        throw new Error(`macos-sdk: install_name_tool -id failed for ${filePath}:\n${intRes.stderr.toString('utf8')}`);
      }
      mutated = true;
      info = await inspectMachO64Binary(filePath);
    }
  }
  if (
    process.platform === 'darwin' &&
    info.isMachO64 &&
    info.isArm64 &&
    (mutated || !info.hasCodeSignature || !info.codeSignatureValidSuperBlob)
  ) {
    const cs = spawnSync('codesign', ['--force', '--sign', '-', filePath], {
      windowsHide: true,
      maxBuffer: 8 * 1024 * 1024,
    });
    if (cs.status !== 0) {
      throw new Error(`macos-sdk: codesign --force --sign - failed for ${filePath}:\n${cs.stderr.toString('utf8')}`);
    }
    info = await inspectMachO64Binary(filePath);
  }
  if (
    process.platform === 'darwin' &&
    info.isMachO64 &&
    info.isArm64 &&
    (info.filetype === MH_EXECUTE || info.filetype === MH_DYLIB)
  ) {
    const verify = spawnSync('codesign', ['--verify', '--strict', filePath], {
      windowsHide: true,
      maxBuffer: 8 * 1024 * 1024,
    });
    if (verify.status !== 0) {
      throw new Error(`macos-sdk: codesign --verify --strict failed for ${filePath}:\n${verify.stderr.toString('utf8')}`);
    }
  }
  if (!info.isMachO64 || !info.isArm64) {
    throw new Error(`macos-sdk: ${filePath} is not a valid Mach-O 64 ARM64 binary`);
  }
  if (info.loadCommandsTruncated) {
    throw new Error(`macos-sdk: ${filePath} has truncated or malformed Mach-O load commands`);
  }
  if (info.codeSignatureCount > 1) {
    throw new Error(`macos-sdk: ${filePath} has duplicate LC_CODE_SIGNATURE entries (${info.codeSignatureCount})`);
  }
  if ((info.filetype === MH_EXECUTE || info.filetype === MH_DYLIB) && (!info.hasCodeSignature || info.codeSignatureCount !== 1 || !info.codeSignatureValidSuperBlob)) {
    throw new Error(`macos-sdk: ${filePath} missing valid ad-hoc LC_CODE_SIGNATURE (Apple Silicon requires signed Mach-O)`);
  }
  if (!allowCoreIrDeps && info.forbidden.length > 0) {
    throw new Error(`macos-sdk: ${filePath} references forbidden dylibs: ${JSON.stringify(info.forbidden)}`);
  }
  if (requireRpathInstallName && info.filetype === MH_DYLIB) {
    const expectedId = `@rpath/${path.basename(filePath)}`;
    if (info.installName !== expectedId) {
      throw new Error(`macos-sdk: ${filePath} LC_ID_DYLIB='${info.installName}' (expected '${expectedId}')`);
    }
  }
  return info;
}

async function buildMacosCoreIrDylib(outRoot, opts = {}) {
  if (process.platform !== 'darwin') {
    throw new Error('macos-sdk: building libtsfg_core_ir.dylib from source requires a macOS host (or pass --core-ir-dylib)');
  }
  const mlirSdkDir = resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir);
  if (!mlirSdkDir) {
    throw new Error('macos-sdk: cannot build libtsfg_core_ir.dylib without an LLVM/MLIR SDK (set TSFG_MLIR_SDK_DIR or pass --mlir-sdk)');
  }
  const llvmBin = path.join(mlirSdkDir, 'bin');
  const clang = existsSync(path.join(llvmBin, 'clang')) ? path.join(llvmBin, 'clang') : 'clang';
  const clangxx = existsSync(path.join(llvmBin, 'clang++')) ? path.join(llvmBin, 'clang++') : 'clang++';
  const coreIrSrc = path.join(REPO_ROOT, 'compiler', 'core-ir');
  const buildDir = path.join(outRoot, 'core-ir-build');
  if (opts.forceRebuild || opts.buildCoreIr) {
    await Promise.all([
      rm(path.join(buildDir, 'CMakeCache.txt'), { force: true }),
      rm(path.join(buildDir, 'CMakeFiles'), { recursive: true, force: true }),
    ]);
  }
  await mkdir(buildDir, { recursive: true });

  const cmakeArgs = [
    '-S', coreIrSrc,
    '-B', buildDir,
    '-G', 'Ninja',
    '-DCMAKE_BUILD_TYPE=Release',
    '-DCMAKE_OSX_ARCHITECTURES=arm64',
    '-DCMAKE_OSX_DEPLOYMENT_TARGET=13.0',
    '-DCMAKE_INSTALL_NAME_DIR=@rpath',
    '-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON',
    `-DTSFG_MLIR_SDK_DIR=${mlirSdkDir}`,
    `-DCMAKE_C_COMPILER=${clang}`,
    `-DCMAKE_CXX_COMPILER=${clangxx}`,
  ];
  const cfg = spawnSync('cmake', cmakeArgs, { cwd: REPO_ROOT, windowsHide: true, maxBuffer: 32 * 1024 * 1024 });
  if (cfg.status !== 0) {
    throw new Error(`macos-sdk: cmake configure compiler/core-ir failed:\n${cfg.stderr.toString('utf8')}`);
  }
  const jobs = String(Math.max(1, os.cpus().length));
  const bld = spawnSync('cmake', ['--build', buildDir, '--target', 'tsfg_core_ir', '-j', jobs], {
    cwd: REPO_ROOT,
    windowsHide: true,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (bld.status !== 0) {
    throw new Error(`macos-sdk: cmake build tsfg_core_ir failed:\n${bld.stderr.toString('utf8')}`);
  }
  const builtDylib = path.join(buildDir, 'lib', 'libtsfg_core_ir.dylib');
  if (!existsSync(builtDylib)) {
    throw new Error(`macos-sdk: built libtsfg_core_ir.dylib missing at ${builtDylib}`);
  }
  const outDylib = path.join(outRoot, 'libtsfg_core_ir.dylib');
  await cp(builtDylib, outDylib, { dereference: true });
  const intRes = spawnSync('install_name_tool', ['-id', '@rpath/libtsfg_core_ir.dylib', outDylib], { windowsHide: true });
  if (intRes.status !== 0) {
    throw new Error(`macos-sdk: install_name_tool -id failed:\n${intRes.stderr.toString('utf8')}`);
  }
  const cs = spawnSync('codesign', ['--force', '--sign', '-', outDylib], { windowsHide: true });
  if (cs.status !== 0) {
    throw new Error(`macos-sdk: codesign libtsfg_core_ir.dylib failed:\n${cs.stderr.toString('utf8')}`);
  }
  return outDylib;
}

async function buildMacosLldTrampoline(outPath, argv0Name, siblingTarget, opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const zigEnv = resolveZigCacheEnv();
  const safeName = argv0Name.replace(/[^a-z0-9]/gi, '_');
  const tmpDir = await mkdtemp(path.join(resolveTempDir(), `tsfg-macos-${safeName}-`));
  try {
    const srcPath = path.join(tmpDir, `${safeName}_trampoline.c`);
    await writeFile(srcPath, renderMacosLldTrampolineC(argv0Name, siblingTarget), 'utf8');
    const r = spawnSync(
      zigExe,
      ['cc', '-target', 'aarch64-macos', '-Os', srcPath, '-o', outPath],
      { windowsHide: true, maxBuffer: 8 * 1024 * 1024, env: zigEnv },
    );
    if (r.status !== 0) {
      throw new Error(`macos-aot-toolchain: zig cc ${argv0Name} trampoline failed:\n${r.stderr.toString('utf8')}`);
    }
    await chmod(outPath, 0o755);
  } finally {
    await rm(tmpDir, { recursive: true, force: true });
  }
}

/**
 * Cross-compile macOS ARM64 native binaries (`libtsfg_runtime.a`, `tsfgc`, `tsfg-frontend`,
 * and on macOS hosts `libtsfg_runtime.dylib`, `tsfg-runtime`, `tsfg-vm`, `@rpath/libtsfg_core_ir.dylib`).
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

  const needsRuntimeRebuild =
    opts.forceRebuild ||
    isRuntimeArtifactStale(runtimeLib) ||
    (isMacHost && (isRuntimeArtifactStale(runtimeDylib) || isRuntimeArtifactStale(runtimeExe) || isRuntimeArtifactStale(vmExe)));

  if (needsRuntimeRebuild) {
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
    if (r.status !== 0) {
      throw new Error(`macos-sdk: zig build tsfgc failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (opts.forceRebuild || !existsSync(frontendExe)) {
    const goRoot = resolveTsFrontendGoRoot(opts.tsGoRoot);
    if (goRoot) {
      const buildRoot = process.env.TSFG_BUILD_ROOT ?? resolveTempDir('tsfg-build');
      const goBuildCache = process.env.GOCACHE ?? cachedTsfgToolsPath('go-build-cache') ?? path.join(buildRoot, 'go-build-cache');
      const goModCache = process.env.GOMODCACHE ?? cachedTsfgToolsPath('go-mod-cache') ?? path.join(buildRoot, 'go-mod-cache');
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
            GOTOOLCHAIN: process.env.GOTOOLCHAIN ?? 'local',
            GOCACHE: goBuildCache,
            GOMODCACHE: goModCache,
          },
        },
      );
      if (r.status !== 0) {
        throw new Error(`macos-sdk: Go tsfg-frontend cross-build failed:\n${r.stderr.toString('utf8')}`);
      }
    }
  }

  let coreIrDylib = [opts.coreIrDylib, process.env.TSFG_MACOS_CORE_IR_DYLIB, path.join(outRoot, 'libtsfg_core_ir.dylib')]
    .find((c) => c && existsSync(c)) ?? null;
  if ((!coreIrDylib || opts.buildCoreIr || opts.forceRebuild) && !opts.coreIrDylib && isMacHost && opts.buildCoreIr !== false && resolveMlirSdkDir(opts.mlirSdkDir, opts.llvmBinDir)) {
    coreIrDylib = await buildMacosCoreIrDylib(outRoot, opts);
  }
  if (!coreIrDylib && opts.requireCoreIrDylib) {
    throw new Error('macos-sdk: libtsfg_core_ir.dylib not found (pass --core-ir-dylib or build on macOS with TSFG_MLIR_SDK_DIR)');
  }

  let coreIrWasm32Target = false;
  let coreIrAArch64Target = false;
  if (coreIrDylib) {
    const tInfo = await inspectCoreIrTargets(coreIrDylib);
    coreIrWasm32Target = tInfo.coreIrWasm32Target;
    coreIrAArch64Target = tInfo.coreIrAArch64Target;
  }

  return {
    runtimeLib,
    runtimeDylib,
    runtimeExe,
    vmExe,
    tsfgcExe,
    frontendExe,
    coreIrDylib,
    coreIrWasm32Target,
    coreIrAArch64Target,
  };
}

/**
 * Assemble companion macOS ARM64 AOT toolchain (`tsfg-aot-toolchain-macos-arm64.tar.gz`) containing
 * `ld64.lld`, `wasm-ld`, `ld.lld`, `dsymutil`, `llvm-objcopy`, and `llvm-objdump` with zero
 * symlinks/hardlinks and enforced ad-hoc Mach-O 64 ARM64 code signatures.
 */
export async function buildMacosArm64AotToolchain(outDir, opts = {}) {
  const version = opts.version ?? '1.0.0';
  const tcDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-aot-toolchain-macos-arm64'));
  await rm(tcDir, { recursive: true, force: true });
  const llvmBinDst = path.join(tcDir, 'toolchain', 'llvm', 'bin');
  await mkdir(llvmBinDst, { recursive: true });

  const llvmBinSrc = resolveLlvmBinDir(opts.llvmBinDir);
  const resolveTool = (name) => {
    if (llvmBinSrc && existsSync(path.join(llvmBinSrc, name))) return path.join(llvmBinSrc, name);
    if (process.platform === 'darwin') {
      const w = spawnSync('which', [name], { windowsHide: true });
      if (w.status === 0) {
        const p = w.stdout.toString('utf8').trim();
        if (p && existsSync(p)) return p;
      }
    }
    return null;
  };

  const ld64Lld = resolveTool('ld64.lld') ?? resolveTool('lld');
  if (!ld64Lld) {
    throw new Error('macos-aot-toolchain: ld64.lld not found (set TSFG_LOCKED_LLVM or pass --llvm-bin on macOS)');
  }
  const wasmLd = resolveTool('wasm-ld');
  const ldLld = resolveTool('ld.lld');
  const dsymutil = resolveTool('dsymutil');
  const objcopy = resolveTool('llvm-objcopy');
  const objdump = resolveTool('llvm-objdump');

  const ld64Dst = path.join(llvmBinDst, 'ld64.lld');
  const wasmLdDst = path.join(llvmBinDst, 'wasm-ld');
  const ldLldDst = path.join(llvmBinDst, 'ld.lld');
  const dsymutilDst = path.join(llvmBinDst, 'dsymutil');
  const objcopyDst = path.join(llvmBinDst, 'llvm-objcopy');
  const objdumpDst = path.join(llvmBinDst, 'llvm-objdump');

  const copies = [
    cp(ld64Lld, ld64Dst, { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(tcDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(tcDir, 'NOTICE')),
  ];
  if (dsymutil) copies.push(cp(dsymutil, dsymutilDst, { dereference: true }));
  if (objcopy) copies.push(cp(objcopy, objcopyDst, { dereference: true }));
  if (objdump) copies.push(cp(objdump, objdumpDst, { dereference: true }));

  const isMultiCall = (() => {
    try {
      return path.basename(realpathSync(ld64Lld)) === 'lld';
    } catch {
      return false;
    }
  })();

  const needWasmTrampoline = Boolean((wasmLd && sameRealFile(wasmLd, ld64Lld)) || (!wasmLd && isMultiCall));
  const needLdLldTrampoline = Boolean((ldLld && sameRealFile(ldLld, ld64Lld)) || (!ldLld && isMultiCall));

  let wasmLdStaged = false;
  let wasmLdMode = null;
  let ldLldStaged = false;
  let ldLldMode = null;

  if (wasmLd && !needWasmTrampoline) {
    copies.push(cp(wasmLd, wasmLdDst, { dereference: true }));
    wasmLdStaged = true;
    wasmLdMode = 'standalone';
  }
  if (ldLld && !needLdLldTrampoline) {
    copies.push(cp(ldLld, ldLldDst, { dereference: true }));
    ldLldStaged = true;
    ldLldMode = 'standalone';
  }

  await Promise.all(copies);

  if (needWasmTrampoline) {
    await buildMacosLldTrampoline(wasmLdDst, 'wasm-ld', 'ld64.lld', opts);
    wasmLdStaged = true;
    wasmLdMode = 'macho64-trampoline';
  }
  if (needLdLldTrampoline) {
    await buildMacosLldTrampoline(ldLldDst, 'ld.lld', 'ld64.lld', opts);
    ldLldStaged = true;
    ldLldMode = 'macho64-trampoline';
  }

  const stagedBins = [
    ld64Dst,
    ...(wasmLdStaged ? [wasmLdDst] : []),
    ...(ldLldStaged ? [ldLldDst] : []),
    ...(dsymutil ? [dsymutilDst] : []),
    ...(objcopy ? [objcopyDst] : []),
    ...(objdump ? [objdumpDst] : []),
  ];
  const machoAudits = [];
  for (const bp of stagedBins) {
    if (!existsSync(bp)) continue;
    await chmod(bp, 0o755);
    machoAudits.push(await enforceAdhocCodesignAndAudit(bp, { allowCoreIrDeps: true }));
  }

  const files = await listFilesRecursive(tcDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(files);
  if (!zeroNodeAudit.ok) {
    throw new Error(`macos-aot-toolchain: zero-Node violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
  }
  const entries = [];
  let totalBytes = 0;
  for (const rel of files) {
    const raw = await readFile(path.join(tcDir, rel));
    totalBytes += raw.length;
    entries.push({
      path: rel,
      bytes: raw.length,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const manifest = {
    components: {
      dsymutil: Boolean(dsymutil),
      ld64Lld: true,
      ldLld: ldLldStaged,
      ...(ldLldMode ? { ldLldMode } : {}),
      llvmObjcopy: Boolean(objcopy),
      llvmObjdump: Boolean(objdump),
      wasmLd: wasmLdStaged,
      ...(wasmLdMode ? { wasmLdMode } : {}),
    },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
    machoBinaryAudits: machoAudits,
    packageKind: 'aot-toolchain',
    sdkName: 'tsfg-aot-toolchain-macos-arm64',
    target: MACOS_ARM64_TARGET,
    totalBytes,
    version,
    zeroNodeAudit: { nodeBinaries: zeroNodeAudit.nodeBinaries, productScripts: zeroNodeAudit.productScripts },
  };
  await writeFile(path.join(tcDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  let archivePath = null;
  let archiveBytes = 0;
  if (opts.archivePath) {
    archivePath = path.resolve(opts.archivePath);
    await mkdir(path.dirname(archivePath), { recursive: true });
    const tr = spawnSync('tar', ['-czf', archivePath, '-C', path.dirname(tcDir), path.basename(tcDir)], {
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: { ...process.env, COPYFILE_DISABLE: '1' },
    });
    if (tr.status !== 0) {
      throw new Error(`macos-aot-toolchain: tar archive failed:\n${tr.stderr.toString('utf8')}`);
    }
    archiveBytes = (await readFile(archivePath)).length;
  }

  return {
    toolchainDir: tcDir,
    manifest,
    archivePath,
    archiveBytes,
    machoAudits,
    digest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

/**
 * Assemble a lightweight macOS ARM64 SDK (`tsfg-sdk-macos-arm64`) with native build descriptors,
 * `@rpath/libtsfg_core_ir.dylib`, Mach-O 64 `CPU_TYPE_ARM64` + ad-hoc `LC_CODE_SIGNATURE` audit.
 */
export async function buildMacosArm64ProductSdk(outDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new Error('macos-sdk: --fast-dev is forbidden in release macOS SDK packaging');
  }
  if (process.platform !== 'darwin' && !opts.allowPartialCrossStage) {
    throw new Error(
      'macos-sdk: full macOS ARM64 SDK packaging (libtsfg_runtime.dylib, tsfg-runtime, tsfg-vm, libtsfg_core_ir.dylib, codesign --verify) requires a darwin host; pass --allow-partial-cross-stage (allowPartialCrossStage: true) to stage partial cross-compiled artifacts only',
    );
  }
  const version = opts.version ?? '1.0.0';
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-sdk-macos-arm64'));
  await rm(sdkDir, { recursive: true, force: true });
  for (const sub of ['bin', 'lib', 'include', 'stdlib', 'docs', 'contracts']) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  const arts = await ensureMacosArm64Artifacts(opts);
  const copies = [
    cp(arts.runtimeLib, path.join(sdkDir, 'lib', 'libtsfg_runtime.a'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_val_helpers.h'), path.join(sdkDir, 'include', 'tsfg_val_helpers.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_core_ir.h'), path.join(sdkDir, 'include', 'tsfg_core_ir.h'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE'), { dereference: true }),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true, dereference: true }),
    writeFile(path.join(sdkDir, 'README.md'), MACOS_SDK_README_MD, 'utf8'),
  ];
  if (existsSync(arts.tsfgcExe)) copies.push(cp(arts.tsfgcExe, path.join(sdkDir, 'bin', 'tsfgc'), { dereference: true }));
  if (existsSync(arts.frontendExe)) copies.push(cp(arts.frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend'), { dereference: true }));
  if (existsSync(arts.runtimeExe)) copies.push(cp(arts.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime'), { dereference: true }));
  if (existsSync(arts.vmExe)) copies.push(cp(arts.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm'), { dereference: true }));
  if (existsSync(arts.runtimeDylib)) copies.push(cp(arts.runtimeDylib, path.join(sdkDir, 'lib', 'libtsfg_runtime.dylib'), { dereference: true }));
  if (arts.coreIrDylib) copies.push(cp(arts.coreIrDylib, path.join(sdkDir, 'bin', 'libtsfg_core_ir.dylib'), { dereference: true }));
  for (const doc of SDK_USER_DOC_FILES) {
    const src = path.join(REPO_ROOT, 'docs', 'sdk', doc);
    if (existsSync(src)) copies.push(cp(src, path.join(sdkDir, 'docs', doc), { dereference: true }));
  }
  await Promise.all(copies);

  // Verify static archive is Mach-O 64 ARM64 targeting MACOS
  const rtArchiveRaw = await readFile(path.join(sdkDir, 'lib', 'libtsfg_runtime.a'));
  const rtArchiveMachO = inspectMachOArchivePlatforms(rtArchiveRaw);
  if (
    !rtArchiveMachO.isArchive ||
    rtArchiveMachO.machoMemberCount === 0 ||
    rtArchiveMachO.arm64MemberCount !== rtArchiveMachO.machoMemberCount ||
    !rtArchiveMachO.platforms.includes(MACHO_PLATFORM_MACOS)
  ) {
    throw new Error(`macos-sdk: libtsfg_runtime.a Mach-O ARM64 MACOS verification failed: ${JSON.stringify(rtArchiveMachO)}`);
  }

  // Audit & enforce ad-hoc code signatures on all staged Mach-O executables/dylibs
  const machoAudits = [];
  const runtimeBinsToAudit = [
    { p: path.join(sdkDir, 'bin', 'tsfg-runtime'), opts: {} },
    { p: path.join(sdkDir, 'bin', 'tsfg-vm'), opts: {} },
    { p: path.join(sdkDir, 'lib', 'libtsfg_runtime.dylib'), opts: { requireRpathInstallName: true } },
    { p: path.join(sdkDir, 'bin', 'tsfg-frontend'), opts: {} },
    { p: path.join(sdkDir, 'bin', 'tsfgc'), opts: {} },
    { p: path.join(sdkDir, 'bin', 'libtsfg_core_ir.dylib'), opts: { requireRpathInstallName: true, allowCoreIrDeps: true } },
  ];
  for (const item of runtimeBinsToAudit) {
    if (!existsSync(item.p)) continue;
    await chmod(item.p, 0o755);
    machoAudits.push(await enforceAdhocCodesignAndAudit(item.p, item.opts));
  }

  const descriptors = await stageNativeBuildDescriptors(sdkDir, { platform: 'macos', arch: 'arm64', version });
  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  const sdkFiles = await listFilesRecursive(sdkDir);
  const zeroNodeAudit = auditZeroNodeSdkFiles(sdkFiles);
  if (!zeroNodeAudit.ok) {
    throw new Error(`macos-sdk: zero-Node SDK violation: ${JSON.stringify(zeroNodeAudit.violations)}`);
  }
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
      coreIrAArch64Target: Boolean(arts.coreIrAArch64Target),
      coreIrSharedLib: Boolean(arts.coreIrDylib),
      coreIrWasm32Target: Boolean(arts.coreIrWasm32Target),
      descriptors,
      sharedRuntime: existsSync(path.join(sdkDir, 'lib', 'libtsfg_runtime.dylib')),
      tsfgcNative: existsSync(path.join(sdkDir, 'bin', 'tsfgc')),
    },
    contractSetId: contractSetId(),
    fileCount: entries.length,
    files: entries,
    machoBinaryAudits: machoAudits,
    packageKind: 'sdk-lightweight',
    sbomDigest: spdxAudit.sbomDigest,
    sdkName: 'tsfg-sdk-macos-arm64',
    target: MACOS_ARM64_TARGET,
    totalBytes,
    version,
    zeroNodeAudit: { nodeBinaries: zeroNodeAudit.nodeBinaries, productScripts: zeroNodeAudit.productScripts },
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
      env: { ...process.env, COPYFILE_DISABLE: '1' },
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
    machoAudits,
    archivePath,
    archiveBytes,
    sdkDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

function cliFlagValue(flag) {
  const idx = process.argv.indexOf(flag);
  return idx >= 0 ? process.argv[idx + 1] : undefined;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('macos-sdk: --fast-dev is forbidden in release macOS SDK packaging');
  }
  const outDir = cliFlagValue('--out');
  const archivePath = cliFlagValue('--archive');
  const tcOutDir = cliFlagValue('--aot-toolchain-out');
  const tcArchivePath = cliFlagValue('--aot-toolchain-archive');
  const sha256SumsOut = cliFlagValue('--sha256sums');
  const version = cliFlagValue('--version');
  const coreIrDylib = cliFlagValue('--core-ir-dylib');
  const llvmBinDir = cliFlagValue('--llvm-bin');
  const mlirSdkDir = cliFlagValue('--mlir-sdk');
  const zig = cliFlagValue('--zig');
  const go = cliFlagValue('--go');
  const forceRebuild = process.argv.includes('--force-rebuild');
  const requireCoreIrDylib = process.argv.includes('--require-core-ir');
  const allowPartialCrossStage = process.argv.includes('--allow-partial-cross-stage');
  const buildCoreIr = process.argv.includes('--no-build-core-ir')
    ? false
    : (process.argv.includes('--build-core-ir') ? true : undefined);

  const res = await buildMacosArm64ProductSdk(outDir, {
    archivePath,
    version,
    coreIrDylib,
    llvmBinDir,
    mlirSdkDir,
    zig,
    go,
    forceRebuild,
    buildCoreIr,
    requireCoreIrDylib,
    allowPartialCrossStage,
  });
  let tcRes = null;
  if (tcOutDir || tcArchivePath) {
    tcRes = await buildMacosArm64AotToolchain(tcOutDir, {
      archivePath: tcArchivePath,
      version,
      llvmBinDir,
      zig,
    });
  }
  const sumTargets = [res.archivePath, tcRes?.archivePath].filter(Boolean);
  let sha256Sums = null;
  if (sha256SumsOut && sumTargets.length > 0) {
    sha256Sums = await writeSha256Sums(path.resolve(sha256SumsOut), sumTargets);
  } else if (sumTargets.length > 0) {
    sha256Sums = await writeSha256Sums(path.join(path.dirname(sumTargets[0]), 'SHA256SUMS.txt'), sumTargets);
  }

  process.stdout.write(JSON.stringify({
    status: 'ok',
    target: MACOS_ARM64_TARGET.target,
    version: res.manifest.version,
    sdkDir: res.sdkDir,
    fileCount: res.manifest.fileCount,
    totalBytes: res.manifest.totalBytes,
    coreIrWasm32Target: res.manifest.components.coreIrWasm32Target,
    coreIrAArch64Target: res.manifest.components.coreIrAArch64Target,
    archivePath: res.archivePath,
    archiveBytes: res.archiveBytes,
    sdkDigest: res.sdkDigest,
    aotToolchain: tcRes ? {
      toolchainDir: tcRes.toolchainDir,
      archivePath: tcRes.archivePath,
      archiveBytes: tcRes.archiveBytes,
      fileCount: tcRes.manifest.fileCount,
      components: tcRes.manifest.components,
    } : null,
    sha256SumsPath: sha256Sums?.outFile ?? null,
  }) + '\n');
}
