// SPDX-License-Identifier: MIT
// Cross-Platform Linux x86_64 GNU (`linux-x86_64-gnu`) Product SDK Packager:
//   Cross-compiles native ELF64 x86-64 binaries (`tsfg-runtime`, `tsfg-vm`, `tsfg-frontend`)
//   and static archive (`libtsfg_runtime.a`) directly from Windows or Linux,
//   audits ELF64 headers & dynamic dependencies (zero LLVM/Clang/Go/Node/MLIR imports in runtime),
//   and emits a self-contained Linux x64 SDK layout with SPDX 2.3 SBOM, SHA-256 manifest, and Ed25519 provenance.
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { cp, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { canonical, contractSetId, LINUX_X64_TARGET, sha256 } from '../compiler/tsfg-identity.mjs';
import { isRuntimeArtifactStale } from '../compiler/ts-driver.mjs';
import {
  REPO_ROOT,
  resolveTempDir,
  resolveZigCacheEnv,
  resolveZigExe,
} from '../compiler/tsfg-paths.mjs';
import {
  auditSpdxAndGenerateSbom,
  signAndVerifyReleaseBundle,
} from '../tooling/release/release-audit.mjs';

const FORBIDDEN_ELF_NEEDED_RE = /(?:llvm|clang|mlir|node|v8|kernel32|msvcrt|ucrtbase)/i;

const REQUIRED_RUNTIME_VM_SOURCES = [
  'runtime/core/vec-math.zig',
  'runtime/core/binary-codec.zig',
  'runtime/c-abi/vec-binary-abi.zig',
  'runtime/vm/dispatch-scratch-vec.zig',
  'runtime/vm/dispatch-super.zig',
  'runtime/vm/predecode.zig',
  'runtime/vm/superinstructions.zig',
  'runtime/ecs/query-filters.zig',
  'runtime/ecs/command-buffer.zig',
  'runtime/c-abi/ecs-abi.zig',
  'runtime/gpu/shared-atomics.zig',
  'runtime/gpu/ecs-gpu-bridge.zig',
];

const REQUIRED_SDK_TOOLING_FILES = [
  'tooling/cli/args.mjs',
  'tooling/cli/cmd-bench.mjs',
  'tooling/cli/cmd-init-trace.mjs',
  'tooling/cli/commands.mjs',
  'tooling/diff-platform/e1-e3-generators.mjs',
  'tooling/fuzz/adversarial-runner.mjs',
  'tooling/fuzz/bytecode-mutation.mjs',
  'tooling/fuzz/churn-stress.mjs',
  'tooling/vscode-tsfg/disasm-tweak-panel.js',
  'tooling/vscode-tsfg/extension.js',
  'tooling/vscode-tsfg/lsp-client.js',
  'tooling/vscode-tsfg/package.json',
  'tooling/vscode-tsfg/status-telemetry.js',
  'tooling/vscode-tsfg/syntaxes/tsfg.tm-language.json',
];

const REQUIRED_FLAGSHIP_EXAMPLE_FILES = [
  'examples/flagship-swarm-sim/README.md',
  'examples/flagship-swarm-sim/host/host-main.c',
  'examples/flagship-swarm-sim/src/codec-snapshot.ts',
  'examples/flagship-swarm-sim/src/components.ts',
  'examples/flagship-swarm-sim/src/kernels-gpu.ts',
  'examples/flagship-swarm-sim/src/main.ts',
  'examples/flagship-swarm-sim/src/spatial-grid.ts',
  'examples/flagship-swarm-sim/src/systems-cpu.ts',
  'examples/flagship-swarm-sim/tsconfig.json',
  'examples/flagship-swarm-sim/tsfg.project.json',
  'examples/flagship-swarm-sim/tweaks/live.tweak.json',
];

/**
 * Inspect an ELF64 binary header, machine architecture, program headers, and DT_NEEDED entries
 * (pure Node.js binary parser — works identically on Windows and Linux hosts).
 */
export async function inspectElf64Binary(filePath) {
  const buf = await readFile(filePath);
  if (buf.length < 64) {
    throw new Error(`ELF64 audit failed (${filePath}): file smaller than 64 bytes`);
  }
  const magic = buf.subarray(0, 4).toString('hex');
  const isElf = magic === '7f454c46';
  const eiClass = buf[4]; // 2 = ELFCLASS64
  const eiData = buf[5];  // 1 = ELFDATA2LSB
  const eType = buf.readUInt16LE(16); // 1=REL, 2=EXEC, 3=DYN
  const eMachine = buf.readUInt16LE(18); // 62 = EM_X86_64
  const eShoff = Number(buf.readBigUInt64LE(40));
  const eShentsize = buf.readUInt16LE(58);
  const eShnum = buf.readUInt16LE(60);

  // Extract DT_NEEDED shared library names from SHT_DYNAMIC (6) + linked SHT_STRTAB
  const needed = [];
  if (isElf && eiClass === 2 && eiData === 1 && eShoff > 0 && eShentsize >= 64 && eShnum > 0) {
    for (let i = 0; i < eShnum; i++) {
      const off = eShoff + i * eShentsize;
      if (off + 64 > buf.length) break;
      const shType = buf.readUInt32LE(off + 4);
      if (shType !== 6) continue; // SHT_DYNAMIC
      const dynOff = Number(buf.readBigUInt64LE(off + 24));
      const dynSize = Number(buf.readBigUInt64LE(off + 32));
      const strIdx = buf.readUInt32LE(off + 40);
      if (strIdx >= eShnum) continue;
      const strHdr = eShoff + strIdx * eShentsize;
      const strOff = Number(buf.readBigUInt64LE(strHdr + 24));
      const strSize = Number(buf.readBigUInt64LE(strHdr + 32));
      for (let p = dynOff; p + 16 <= dynOff + dynSize && p + 16 <= buf.length; p += 16) {
        const dTag = buf.readBigInt64LE(p);
        const dVal = Number(buf.readBigUInt64LE(p + 8));
        if (dTag === 0n) break;
        if (dTag === 1n && dVal < strSize) { // DT_NEEDED
          let end = strOff + dVal;
          while (end < strOff + strSize && end < buf.length && buf[end] !== 0) end++;
          needed.push(buf.subarray(strOff + dVal, end).toString('utf8'));
        }
      }
    }
  }

  const forbidden = needed.filter((lib) => FORBIDDEN_ELF_NEEDED_RE.test(lib));
  return {
    path: path.basename(filePath),
    bytes: buf.length,
    sha256: `sha256:${createHash('sha256').update(buf).digest('hex')}`,
    isElf64: isElf && eiClass === 2 && eiData === 1,
    eType,
    eMachine,
    isX86_64: eMachine === 62,
    needed,
    forbidden,
    ok: isElf && eiClass === 2 && eiData === 1 && eMachine === 62 && forbidden.length === 0,
  };
}

/**
 * Inspect a Unix static archive (`.a`) header (`!<arch>\n`) and verify embedded ELF64 members.
 */
export async function inspectUnixStaticArchive(filePath) {
  const buf = await readFile(filePath);
  const isArchive = buf.length >= 8 && buf.subarray(0, 8).toString('ascii') === '!<arch>\n';
  const containsElf = buf.indexOf(Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01])) !== -1;
  return {
    path: path.basename(filePath),
    bytes: buf.length,
    sha256: `sha256:${createHash('sha256').update(buf).digest('hex')}`,
    isArchive,
    containsElf64Member: containsElf,
    ok: isArchive && containsElf,
  };
}

function resolveGoExe(overridePath = undefined) {
  const candidates = [
    overridePath,
    process.env.TSFG_LOCKED_GO,
    process.env.TSFG_GO_EXE,
    'go',
  ].filter(Boolean);
  for (const c of candidates) {
    if (c === 'go' || existsSync(c)) return c;
  }
  return 'go';
}

function resolveTsFrontendGoRoot(overrideRoot = undefined) {
  const candidates = [
    overrideRoot,
    process.env.TSFG_TYPESCRIPT_GO_ROOT,
    path.resolve(REPO_ROOT, '..', 'typescript', 'tsc'),
  ].filter(Boolean);
  for (const c of candidates) {
    if (existsSync(path.join(c, 'cmd', 'tsfg-frontend', 'main.go'))) return path.resolve(c);
  }
  return null;
}

/**
 * Cross-compile all Linux x86_64 GNU native artifacts (`tsfg-runtime`, `tsfg-vm`,
 * `libtsfg_runtime.a`, and Go `tsfg-frontend`).
 */
export async function ensureLinuxRuntimeArtifacts(opts = {}) {
  const zigExe = resolveZigExe(opts.zig);
  const outRoot = path.resolve(
    opts.artifactDir ??
      process.env.TSFG_LINUX_BUILD_DIR ??
      path.join(process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build'), 'linux-x64'),
  );
  await mkdir(outRoot, { recursive: true });

  const runtimeLib = path.join(outRoot, 'libtsfg_runtime.a');
  const vmExe = path.join(outRoot, 'tsfg-vm');
  const runtimeExe = path.join(outRoot, 'tsfg-runtime');
  const frontendExe = path.join(outRoot, 'tsfg-frontend');

  const runtimeDir = path.join(REPO_ROOT, 'runtime');
  const zigEnv = resolveZigCacheEnv();
  const needsZigBuild =
    opts.forceRebuild ||
    isRuntimeArtifactStale(runtimeLib) ||
    isRuntimeArtifactStale(vmExe) ||
    isRuntimeArtifactStale(runtimeExe);

  if (needsZigBuild && existsSync(path.join(runtimeDir, 'build.zig'))) {
    const zigArgs = [
      'build',
      '-Dtarget=x86_64-linux-gnu',
      '-Dflat=true',
      '--release=safe',
      '--prefix', outRoot,
      ...(zigEnv.ZIG_LOCAL_CACHE_DIR ? ['--cache-dir', zigEnv.ZIG_LOCAL_CACHE_DIR] : []),
    ];
    const r = spawnSync(zigExe, zigArgs, {
      cwd: runtimeDir,
      windowsHide: true,
      maxBuffer: 16 * 1024 * 1024,
      env: zigEnv,
    });
    if (r.status !== 0) throw new Error(`linux-sdk: zig build runtime artifacts failed:\n${r.stderr.toString('utf8')}`);
  } else if (needsZigBuild) {
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeLib)) {
      const r = spawnSync(
        zigExe,
        ['build-lib', 'tsfg-runtime.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fPIC', '-fno-lto', '-lc', `-femit-bin=${runtimeLib}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build libtsfg_runtime.a failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(vmExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-vm-cli.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fno-lto', '-lc', `-femit-bin=${vmExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build tsfg-vm failed:\n${r.stderr.toString('utf8')}`);
    }
    if (opts.forceRebuild || isRuntimeArtifactStale(runtimeExe)) {
      const r = spawnSync(
        zigExe,
        ['build-exe', 'tsfg-runtime-cli.zig', '-target', 'x86_64-linux-gnu', '-mcpu', 'x86_64_v2', '-O', 'ReleaseSafe', '-fno-lto', '-lc', `-femit-bin=${runtimeExe}`],
        { cwd: runtimeDir, windowsHide: true, maxBuffer: 16 * 1024 * 1024, env: zigEnv },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: build tsfg-runtime failed:\n${r.stderr.toString('utf8')}`);
    }
  }

  if (!existsSync(frontendExe) || opts.forceRebuild) {
    const goRoot = resolveTsFrontendGoRoot(opts.tsGoRoot);
    if (goRoot) {
      const goExe = resolveGoExe(opts.go);
      const buildRoot = process.env.TSFG_BUILD_ROOT ?? path.resolve(REPO_ROOT, '..', '..', '..', 'tsfg-build');
      const r = spawnSync(
        goExe,
        ['build', '-trimpath', '-mod=readonly', '-buildvcs=false', '-ldflags=-s -w -buildid=', '-o', frontendExe, './cmd/tsfg-frontend'],
        {
          cwd: goRoot,
          windowsHide: true,
          maxBuffer: 16 * 1024 * 1024,
          env: {
            ...process.env,
            GOOS: 'linux',
            GOARCH: 'amd64',
            GOAMD64: 'v2',
            CGO_ENABLED: '0',
            GOCACHE: process.env.GOCACHE ?? path.join(buildRoot, 'go-build-cache'),
            GOMODCACHE: process.env.GOMODCACHE ?? path.join(buildRoot, 'go-mod-cache'),
          },
        },
      );
      if (r.status !== 0) throw new Error(`linux-sdk: Go tsfg-frontend cross-build failed:\n${r.stderr.toString('utf8')}`);
    } else if (!existsSync(frontendExe)) {
      throw new Error('linux-sdk: tsfg-frontend Linux binary not found and sibling typescript/tsc source absent');
    }
  }

  return { vmExe, runtimeExe, runtimeLib, frontendExe };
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
 * Assemble a complete standalone Linux x86_64 GNU Product SDK in `outDir`.
 */
export async function buildLinuxX64ProductSdk(outDir, opts = {}) {
  if (opts.fastDev || opts.fastDevLink || opts.fastLink) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const sdkDir = path.resolve(outDir ?? path.join(resolveTempDir('tsfg-sdk'), 'tsfg-linux-x64-sdk'));
  await rm(sdkDir, { recursive: true, force: true });
  for (const sub of ['bin', 'lib', 'include', 'stdlib', 'compiler', 'tooling', 'contracts', 'eng']) {
    await mkdir(path.join(sdkDir, sub), { recursive: true });
  }

  for (const rel of REQUIRED_RUNTIME_VM_SOURCES) {
    if (!existsSync(path.join(REPO_ROOT, rel))) {
      throw new Error(`linux-sdk: required VM runtime source missing: ${rel}`);
    }
  }
  const bins = await ensureLinuxRuntimeArtifacts(opts);

  await Promise.all([
    cp(bins.runtimeExe, path.join(sdkDir, 'bin', 'tsfg-runtime')),
    cp(bins.vmExe, path.join(sdkDir, 'bin', 'tsfg-vm')),
    cp(bins.frontendExe, path.join(sdkDir, 'bin', 'tsfg-frontend')),
    cp(path.join(REPO_ROOT, 'bin', 'tsfgc'), path.join(sdkDir, 'bin', 'tsfgc')),
    cp(bins.runtimeLib, path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
    cp(path.join(REPO_ROOT, 'include', 'tsfg_runtime.h'), path.join(sdkDir, 'include', 'tsfg_runtime.h')),
    cp(path.join(REPO_ROOT, 'compiler', 'stdlib', 'tsfg-prelude.d.ts'), path.join(sdkDir, 'stdlib', 'tsfg-prelude.d.ts')),
    cp(path.join(REPO_ROOT, 'LICENSE'), path.join(sdkDir, 'LICENSE')),
    cp(path.join(REPO_ROOT, 'NOTICE'), path.join(sdkDir, 'NOTICE')),
  ]);

  await Promise.all([
    cp(path.join(REPO_ROOT, 'compiler'), path.join(sdkDir, 'compiler'), {
      recursive: true,
      filter: (src) =>
        src !== path.join(REPO_ROOT, 'compiler', 'core-ir') &&
        !src.includes(`${path.sep}core-ir${path.sep}`) &&
        !src.endsWith('.cpp') &&
        !src.endsWith('.hpp') &&
        !src.endsWith('.h'),
    }),
    cp(path.join(REPO_ROOT, 'tooling'), path.join(sdkDir, 'tooling'), { recursive: true }),
    cp(path.join(REPO_ROOT, 'contracts'), path.join(sdkDir, 'contracts'), { recursive: true }),
    cp(path.join(REPO_ROOT, 'eng'), path.join(sdkDir, 'eng'), {
      recursive: true,
      filter: (src) => src === path.join(REPO_ROOT, 'eng') || src.endsWith('.mjs') || src.endsWith('.json'),
    }),
  ]);
  for (const rel of REQUIRED_SDK_TOOLING_FILES) {
    if (!existsSync(path.join(sdkDir, ...rel.split('/')))) {
      throw new Error(`linux-sdk: required tooling file missing from staged SDK: ${rel}`);
    }
  }

  const flagshipSrc = path.join(REPO_ROOT, 'examples', 'flagship-swarm-sim');
  const flagshipDst = path.join(sdkDir, 'examples', 'flagship-swarm-sim');
  if (!existsSync(flagshipSrc)) {
    throw new Error(`linux-sdk: required flagship example missing: ${flagshipSrc}`);
  }
  await cp(flagshipSrc, flagshipDst, {
    recursive: true,
    filter: (src) => {
      const base = path.basename(src);
      return base !== 'dist' && base !== '.tsfg-cache' && base !== '.tmp';
    },
  });
  const stagedTsconfigPath = path.join(flagshipDst, 'tsconfig.json');
  if (existsSync(stagedTsconfigPath)) {
    const rawTsconfig = await readFile(stagedTsconfigPath, 'utf8');
    await writeFile(
      stagedTsconfigPath,
      rawTsconfig.replace('../../compiler/stdlib/tsfg-prelude.d.ts', '../../stdlib/tsfg-prelude.d.ts'),
      'utf8',
    );
  }
  for (const rel of REQUIRED_FLAGSHIP_EXAMPLE_FILES) {
    if (!existsSync(path.join(sdkDir, ...rel.split('/')))) {
      throw new Error(`linux-sdk: required flagship example file missing from staged SDK: ${rel}`);
    }
  }

  await writeFile(
    path.join(sdkDir, 'package.json'),
    JSON.stringify({ name: 'tsfg-linux-x64-sdk', version: '1.0.0', type: 'module', private: true }, null, 2) + '\n',
    'utf8',
  );

  // ELF64 binary & archive audits (Zero compiler/LLVM/Go/Node runtime dependencies)
  const elfAudits = await Promise.all([
    inspectElf64Binary(path.join(sdkDir, 'bin', 'tsfg-runtime')),
    inspectElf64Binary(path.join(sdkDir, 'bin', 'tsfg-vm')),
    inspectElf64Binary(path.join(sdkDir, 'bin', 'tsfg-frontend')),
  ]);
  for (const a of elfAudits) {
    if (!a.ok) throw new Error(`linux-sdk: ELF64 audit failed for ${a.path}: ${JSON.stringify(a)}`);
  }
  const archiveAudits = await Promise.all([
    inspectUnixStaticArchive(path.join(sdkDir, 'lib', 'libtsfg_runtime.a')),
  ]);
  for (const a of archiveAudits) {
    if (!a.ok) throw new Error(`linux-sdk: archive audit failed for ${a.path}: ${JSON.stringify(a)}`);
  }

  const spdxAudit = await auditSpdxAndGenerateSbom(REPO_ROOT);
  await writeFile(path.join(sdkDir, 'spdx-sbom.json'), JSON.stringify(spdxAudit.sbom, null, 2) + '\n', 'utf8');

  const sdkFiles = await listFilesRecursive(sdkDir);
  const entries = [];
  for (const rel of sdkFiles) {
    const raw = await readFile(path.join(sdkDir, rel));
    entries.push({
      path: rel,
      bytes: raw.length,
      sha256: `sha256:${createHash('sha256').update(raw).digest('hex')}`,
    });
  }

  const manifest = {
    archiveAudits,
    contractSetId: contractSetId(),
    elfBinaryAudits: elfAudits,
    fileCount: entries.length,
    files: entries,
    sbomDigest: spdxAudit.sbomDigest,
    sdkName: 'tsfg-linux-x64-sdk',
    target: LINUX_X64_TARGET,
    version: '1.0.0',
  };
  await writeFile(path.join(sdkDir, 'sdk-manifest.json'), canonical(manifest) + '\n', 'utf8');

  const provenance = signAndVerifyReleaseBundle(manifest);
  await writeFile(
    path.join(sdkDir, 'sdk-provenance.sig.json'),
    JSON.stringify(
      {
        algorithm: provenance.algorithm,
        payloadDigest: provenance.payloadDigest,
        publicKeyPem: provenance.publicKeyPem,
        signatureBase64: provenance.signatureBase64,
        signatureHex: provenance.signatureHex,
      },
      null,
      2,
    ) + '\n',
    'utf8',
  );

  return {
    sdkDir,
    manifest,
    provenance,
    elfAudits,
    archiveAudits,
    spdxAudit,
    sdkDigest: sha256(Buffer.from(canonical(manifest), 'utf8')),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.includes('--fast-dev') || process.argv.includes('--fast-link')) {
    throw new Error('linux-sdk: --fast-dev is forbidden in release Linux SDK packaging');
  }
  const outIdx = process.argv.indexOf('--out');
  const outDir = outIdx >= 0 ? process.argv[outIdx + 1] : undefined;
  const res = await buildLinuxX64ProductSdk(outDir);
  process.stdout.write(JSON.stringify({
    status: 'ok',
    target: LINUX_X64_TARGET.target,
    sdkDir: res.sdkDir,
    fileCount: res.manifest.fileCount,
    sdkDigest: res.sdkDigest,
    elfBinaries: res.elfAudits.map((a) => ({ path: a.path, bytes: a.bytes, needed: a.needed })),
  }) + '\n');
}
