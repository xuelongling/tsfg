// SPDX-License-Identifier: MIT
// Subcommand Dispatch & Executors for `tsfgc`.
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { buildTimingsMs, compileTsSourceToR05Bytecode, runTbcOnR05ZigVm, runTsOnR05ZigVm } from '../../compiler/ts-driver.mjs';
import { compileTsToLinuxAot, compileTsToWindowsAot, runTsOnWindowsAot } from '../../compiler/tsfg-aot-driver.mjs';
import { contractSetId, WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';
import { buildTsfgProject, loadLocalPackage } from '../project-and-pkg.mjs';
import { inspectAbi, inspectTbcBytecode, inspectTmeta } from '../debugger/inspector-debugger.mjs';
import { startLspStdioServer } from '../lsp/tsfg-lsp.mjs';
import { startDapStdioServer } from '../debugger/tsfg-dap.mjs';
import { R09CompilerService } from '../compiler-service/compiler-service.mjs';
import { TsLiveHotReloadSession } from '../compiler-service/ts-live-hot-reload.mjs';
import { formatBenchHumanSummary, runBenchSuite } from './cmd-bench.mjs';
import { runInitCommand, runTraceCommand } from './cmd-init-trace.mjs';

async function writeSidecarReport(reportPath, payload) {
  if (!reportPath) return;
  await mkdir(path.dirname(reportPath), { recursive: true });
  await writeFile(reportPath, JSON.stringify(payload, null, 2) + '\n', 'utf8');
}

export async function runTsfgcCommand(parsed) {
  switch (parsed.kind) {
    case 'version':
      process.stdout.write(JSON.stringify({ name: 'tsfgc', version: '1.0.0', target: WINDOWS_X64_TARGET.target, contractSetId: contractSetId() }) + '\n');
      return 0;
    case 'help':
      process.stdout.write(parsed.text);
      return parsed.exitCode;
    case 'lsp': {
      const server = startLspStdioServer();
      await server.closed;
      return 0;
    }
    case 'dap': {
      const server = startDapStdioServer();
      await server.closed;
      return 0;
    }
    case 'service': {
      const fastDevLink = Boolean(parsed.fastLink);
      const includeTimings = Boolean(parsed.timings);
      if (!parsed.watchFile) {
        const startNs = process.hrtime.bigint();
        const svc = new R09CompilerService({ fastDevLink });
        const totalNs = process.hrtime.bigint() - startNs;
        process.stdout.write(JSON.stringify({
          status: 'ready',
          service: 'tsfg-compiler-service',
          workRoot: svc.workRoot,
          fastLink: fastDevLink,
          ...(includeTimings ? { timingsMs: buildTimingsMs({ totalNs }) } : {}),
        }) + '\n');
        return 0;
      }
      const startNs = process.hrtime.bigint();
      const absWatch = path.resolve(parsed.watchFile);
      if (!existsSync(absWatch)) throw new TypeError(`r01-d-input: file not found '${parsed.watchFile}'`);
      const absTweak = parsed.tweakFile ? path.resolve(parsed.tweakFile) : null;
      if (absTweak && !existsSync(absTweak)) {
        throw new TypeError(`r01-d-input: tweak file not found '${parsed.tweakFile}'`);
      }
      const absTmeta = parsed.tmetaFile ? path.resolve(parsed.tmetaFile) : null;
      if (absTmeta && !existsSync(absTmeta)) {
        throw new TypeError(`r01-d-input: tmeta file not found '${parsed.tmetaFile}'`);
      }
      const initialSource = await readFile(absWatch, 'utf8');
      const session = new TsLiveHotReloadSession({ filePath: absWatch, tmetaPath: absTmeta, fastDevLink });
      const ready = await session.start(initialSource);
      const startupTotalNs = process.hrtime.bigint() - startNs;
      const startupTimingsMs = session.lastStartTimingsMs ?? buildTimingsMs({ totalNs: startupTotalNs });
      session.watchFile(absWatch, {
        tier: parsed.tier,
        fastDevLink,
        onUpdate: (u) => {
          const { timingsMs, ...rest } = u ?? {};
          process.stdout.write(JSON.stringify({
            event: 'hot-reload',
            ...rest,
            ...(includeTimings ? { timingsMs: timingsMs ?? buildTimingsMs({}) } : {}),
          }) + '\n');
        },
        onError: (e) => process.stderr.write(JSON.stringify({ event: 'hot-reload-error', message: String(e?.message ?? e) }) + '\n'),
      });
      if (absTweak) {
        session.watchTweakFile(absTweak, {
          applyInitial: true,
          onTweak: (r) => process.stdout.write(JSON.stringify({ event: 'tmeta-tweak', ...r }) + '\n'),
          onError: (e) => process.stderr.write(JSON.stringify({ event: 'tmeta-tweak-error', message: String(e?.message ?? e) }) + '\n'),
        });
      }
      process.stdout.write(JSON.stringify({
        status: 'watching',
        file: absWatch,
        tier: parsed.tier,
        ...(absTweak ? { tweakFile: absTweak } : {}),
        ...(absTmeta ? { tmetaFile: absTmeta } : {}),
        fastLink: fastDevLink,
        ...(includeTimings ? { timingsMs: startupTimingsMs } : {}),
        runtime: ready,
      }) + '\n');
      process.on('SIGINT', async () => { await session.stop(); process.exit(0); });
      process.on('SIGTERM', async () => { await session.stop(); process.exit(0); });
      await new Promise(() => {});
      return 0;
    }
    case 'inspect': {
      const file = parsed.file;
      if (!existsSync(file)) throw new TypeError(`r01-d-input: file not found '${file}'`);
      const bytes = await readFile(file);
      let info;
      if (file.endsWith('.tbc')) info = inspectTbcBytecode(bytes);
      else if (file.endsWith('.tmeta')) info = inspectTmeta(bytes);
      else if (file.endsWith('.tsfgabi')) info = inspectAbi(bytes);
      else if (file.endsWith('.tpkg')) {
        const pkg = loadLocalPackage(bytes);
        info = { name: pkg.name, version: pkg.version, abiHash: pkg.abiHash, exports: pkg.exports, digest: pkg.digest };
      } else if (file.endsWith('.d.ts')) {
        const text = bytes.toString('utf8');
        const exportsList = [...text.matchAll(/export\s+declare\s+(?:function|class|interface|type|const)\s+([A-Za-z0-9_$]+)/g)].map((m) => m[1]);
        info = { kind: 'd.ts', path: path.resolve(file), bytes: bytes.length, lines: text.split(/\r?\n/).length, exports: exportsList };
      } else {
        throw new TypeError(`tsfgc inspect: unsupported extension for '${file}'`);
      }
      process.stdout.write(JSON.stringify(info, null, 2) + '\n');
      return 0;
    }
    case 'build': {
      const built = await buildTsfgProject(path.resolve(parsed.projectDir), parsed.opts);
      const summary = {
        status: 'ok',
        buildKey: built.buildKey,
        cacheHit: built.cacheHit,
        outputDigest: built.outputDigest,
        reflectionMode: built.outputs.reflectionMode ?? 'full',
        usedRealTsPipeline: built.outputs.usedRealTsPipeline,
        paths: built.paths,
        ...(parsed.opts.timings ? { timingsMs: built.timingsMs } : {}),
      };
      if (parsed.opts.reportPath) {
        await writeSidecarReport(parsed.opts.reportPath, { ...summary, timingsMs: built.timingsMs });
      }
      process.stdout.write(JSON.stringify(summary) + '\n');
      return 0;
    }
    case 'run': {
      const absInput = path.resolve(parsed.tsFile);
      if (!existsSync(absInput)) {
        throw new TypeError(`r01-d-input: file not found '${parsed.tsFile}'`);
      }
      const { result, consoleOutput, consoleStderr } = absInput.endsWith('.tbc')
        ? await runTbcOnR05ZigVm(absInput, parsed.runOpts)
        : await runTsOnR05ZigVm(absInput, parsed.runOpts);
      if (consoleOutput) process.stdout.write(consoleOutput);
      if (consoleStderr) process.stderr.write(consoleStderr);
      process.stdout.write(JSON.stringify(result) + '\n');
      return result.status === 'ok' ? 0 : 2;
    }
    case 'aot': {
      const absInput = path.resolve(parsed.tsFile);
      if (!existsSync(absInput)) {
        throw new TypeError(`r01-d-input: file not found '${parsed.tsFile}'`);
      }
      const aotOpts = parsed.aotOpts;
      if (aotOpts.target === 'linux-x86_64-gnu') {
        const linuxMode = aotOpts.mode === 'dll' ? 'so' : aotOpts.mode;
        const artifact = await compileTsToLinuxAot(absInput, { ...aotOpts, mode: linuxMode });
        const summary = {
          status: 'ok',
          target: artifact.target,
          triple: artifact.triple,
          mode: artifact.mode,
          profile: artifact.profile,
          ...(artifact.fastDevLink ? { fastDevLink: true } : {}),
          outPath: artifact.outPath,
          objPath: artifact.objPath,
          ...(aotOpts.timings ? { timingsMs: artifact.timingsMs } : {}),
        };
        if (aotOpts.reportPath) {
          await writeSidecarReport(aotOpts.reportPath, { ...summary, timingsMs: artifact.timingsMs });
        }
        process.stdout.write(JSON.stringify(summary) + '\n');
        return 0;
      }
      if (aotOpts.run) {
        const { artifact, result, consoleOutput, consoleStderr } = await runTsOnWindowsAot(absInput, aotOpts);
        if (consoleOutput) process.stdout.write(consoleOutput);
        if (consoleStderr) process.stderr.write(consoleStderr);
        const summary = {
          ...result,
          exePath: artifact.exePath,
          pdbPath: artifact.pdbPath,
          ...(artifact.fastDevLink ? { fastDevLink: true } : {}),
          ...(aotOpts.timings ? { timingsMs: artifact.timingsMs } : {}),
        };
        if (aotOpts.reportPath) {
          await writeSidecarReport(aotOpts.reportPath, { ...summary, timingsMs: artifact.timingsMs });
        }
        process.stdout.write(JSON.stringify(summary) + '\n');
        return result.status === 'ok' ? 0 : 2;
      }
      const artifact = await compileTsToWindowsAot(absInput, aotOpts);
      const summary = {
        status: 'ok',
        target: WINDOWS_X64_TARGET.target,
        mode: artifact.mode,
        profile: artifact.profile,
        ...(artifact.fastDevLink ? { fastDevLink: true } : {}),
        outPath: artifact.outPath,
        pdbPath: artifact.pdbPath,
        ...(aotOpts.timings ? { timingsMs: artifact.timingsMs } : {}),
      };
      if (aotOpts.reportPath) {
        await writeSidecarReport(aotOpts.reportPath, { ...summary, timingsMs: artifact.timingsMs });
      }
      process.stdout.write(JSON.stringify(summary) + '\n');
      return 0;
    }
    case 'bench': {
      const { report, exitCode } = await runBenchSuite(parsed.benchOpts);
      if (parsed.benchOpts.json) {
        process.stdout.write(JSON.stringify(report) + '\n');
      } else {
        process.stdout.write(formatBenchHumanSummary(report));
      }
      return exitCode;
    }
    case 'init': {
      const result = await runInitCommand(parsed.initOpts);
      process.stdout.write(JSON.stringify(result) + '\n');
      return 0;
    }
    case 'trace': {
      const { summary, exitCode } = await runTraceCommand(parsed.traceOpts);
      process.stdout.write(JSON.stringify(summary) + '\n');
      return exitCode;
    }
    case 'legacy': {
      const options = parsed.options;
      const tsPath = options.get('--ts');
      const emit = options.get('--emit') ?? 'r05-run';
      const entry = options.get('--entry') ?? 'main';
      if (!['r05-run', 'r05-bytecode', 'aot-exe', 'aot-dll', 'aot-run'].includes(emit)) {
        throw new TypeError('r05-cli-options: --ts requires --emit r05-run|r05-bytecode|aot-exe|aot-dll|aot-run');
      }
      if (emit === 'aot-exe' || emit === 'aot-dll' || emit === 'aot-run') {
        const argList = options.has('--args') ? options.get('--args').split(',').filter(Boolean) : [];
        const aotOpts = {
          isFile: true,
          entry,
          args: argList,
          mode: emit === 'aot-dll' ? 'dll' : 'exe',
          profile: options.get('--profile') ?? 'release',
          optimize: options.has('--optimize') ? true : undefined,
          outPath: options.has('--out') ? path.resolve(options.get('--out')) : undefined,
          frontend: options.get('--frontend'),
          core: options.get('--core'),
        };
        if (emit === 'aot-run') {
          const { artifact, result } = await runTsOnWindowsAot(tsPath, aotOpts);
          process.stdout.write(JSON.stringify({ ...result, exePath: artifact.exePath, pdbPath: artifact.pdbPath }) + '\n');
        } else {
          const artifact = await compileTsToWindowsAot(tsPath, aotOpts);
          process.stdout.write(JSON.stringify({ status: 'ok', outPath: artifact.outPath, pdbPath: artifact.pdbPath }) + '\n');
        }
      } else if (emit === 'r05-bytecode') {
        const sourceText = await readFile(tsPath, 'utf8');
        const compiled = compileTsSourceToR05Bytecode(sourceText, {
          filePath: tsPath,
          resolveImports: true,
          entry,
          optimize: options.has('--optimize'),
          frontend: options.get('--frontend'),
          core: options.get('--core'),
        });
        if (options.has('--out')) {
          await writeFile(options.get('--out'), compiled.bytes);
        } else {
          process.stdout.write(compiled.bytes);
        }
      } else {
        const argList = options.has('--args') ? options.get('--args').split(',').filter(Boolean) : [];
        const { result } = await runTsOnR05ZigVm(tsPath, {
          isFile: true,
          entry,
          args: argList,
          unfused: options.has('--unfused'),
          optimize: options.has('--optimize'),
          fuel: options.has('--fuel') ? Number(options.get('--fuel')) : undefined,
          frontend: options.get('--frontend'),
          core: options.get('--core'),
          vm: options.get('--vm'),
        });
        process.stdout.write(JSON.stringify(result) + '\n');
      }
      return 0;
    }
    default:
      throw new TypeError(`tsfgc usage: unsupported command kind '${parsed.kind}'`);
  }
}
