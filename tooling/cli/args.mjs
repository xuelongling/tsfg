// SPDX-License-Identifier: MIT
// CLI Argument Parser & Usage Definitions for `tsfgc`.
import path from 'node:path';
import { WINDOWS_X64_TARGET } from '../../compiler/tsfg-identity.mjs';

export const HELP_TEXT =
  'Usage: tsfgc <command> [options]\n' +
  '  init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n' +
  '  build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--timings] [--report <path>]\n' +
  '  run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]\n' +
  '  aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n' +
  '  bench [filter|file.ts|dir] [--json] [--report <path>] [--iters N] [--warmup W]\n' +
  '  trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] --out <trace.json>\n' +
  '  inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n' +
  '  lsp              Start JSON-RPC 2.0 tsfg-lsp over stdio\n' +
  '  dap              Start Debug Adapter Protocol tsfg-dap over stdio\n' +
  '  service [--watch <file.ts>] [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]  Start CompilerService / live hot-reload daemon\n' +
  '  version          Print toolchain version and contractSetId\n' +
  '\nExit codes: 0 = ok, 2 = usage / compile / argument / runtime trap or exception failure.\n';

export const SUBCOMMAND_HELP = Object.freeze({
  init: 'Usage: tsfgc init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n',
  lsp: 'Usage: tsfgc lsp  (JSON-RPC 2.0 Language Server over stdio)\n',
  dap: 'Usage: tsfgc dap  (Debug Adapter Protocol server over stdio)\n',
  service: 'Usage: tsfgc service [--watch <file.ts>] [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n',
  inspect: 'Usage: tsfgc inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n',
  build: 'Usage: tsfgc build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--timings] [--report <path>]\n',
  run: 'Usage: tsfgc run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]\n',
  aot: 'Usage: tsfgc aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n',
  bench: 'Usage: tsfgc bench [filter|file.ts|dir] [--json] [--report <path>] [--iters N] [--warmup W]\n',
  trace: 'Usage: tsfgc trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] --out <trace.json>\n',
});

export function requireOptionValue(cmd, argv, idx) {
  const flag = argv[idx];
  const next = argv[idx + 1];
  if (next === undefined || next.startsWith('--')) {
    throw new TypeError(`tsfgc ${cmd} usage: option '${flag}' requires a value`);
  }
  return next;
}

const LEGACY_OPTIONS = [
  '--frontend', '--core', '--vm', '--emit', '--ts', '--entry',
  '--args', '--fuel', '--unfused', '--out', '--profile', '--optimize',
];

export function parseTsfgcArgs(rawArgs) {
  const subcmd = rawArgs[0];

  if (subcmd === 'version' || subcmd === '--version' || subcmd === '-v') {
    return { kind: 'version' };
  }
  if (!subcmd || subcmd === 'help' || subcmd === '--help' || subcmd === '-h') {
    return { kind: 'help', text: HELP_TEXT, exitCode: subcmd ? 0 : 2 };
  }
  if (subcmd === 'lsp' || subcmd === 'dap') {
    if (rawArgs.includes('--help') || rawArgs.includes('-h')) {
      return { kind: 'help', text: SUBCOMMAND_HELP[subcmd], exitCode: 0 };
    }
    return { kind: subcmd };
  }
  if (subcmd === 'service') {
    if (rawArgs.includes('--help') || rawArgs.includes('-h')) {
      return { kind: 'help', text: SUBCOMMAND_HELP.service, exitCode: 0 };
    }
    let watchFile = null;
    let tier = 'bytecode';
    let tweakFile = null;
    let tmetaFile = null;
    let fastLink = false;
    let timings = false;
    for (let i = 1; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--watch') { watchFile = requireOptionValue('service', rawArgs, i); i++; }
      else if (rawArgs[i] === '--tier') { tier = requireOptionValue('service', rawArgs, i); i++; }
      else if (rawArgs[i] === '--tweak-file') { tweakFile = requireOptionValue('service', rawArgs, i); i++; }
      else if (rawArgs[i] === '--tmeta') { tmetaFile = requireOptionValue('service', rawArgs, i); i++; }
      else if (rawArgs[i] === '--fast-link') fastLink = true;
      else if (rawArgs[i] === '--timings') timings = true;
      else throw new TypeError(`tsfgc service usage: unknown option '${rawArgs[i]}'`);
    }
    return { kind: 'service', watchFile, tier, tweakFile, tmetaFile, fastLink, timings };
  }
  if (subcmd === 'inspect') {
    const file = rawArgs[1];
    if (file === '--help' || file === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.inspect, exitCode: 0 };
    }
    if (!file || file.startsWith('-')) throw new TypeError('tsfgc inspect usage: artifact file path required');
    if (rawArgs.length > 2) throw new TypeError(`tsfgc inspect usage: unexpected argument '${rawArgs[2]}'`);
    return { kind: 'inspect', file };
  }
  if (subcmd === 'build') {
    if (rawArgs[1] === '--help' || rawArgs[1] === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.build, exitCode: 0 };
    }
    const projectDir = rawArgs[1] && !rawArgs[1].startsWith('-') ? rawArgs[1] : '.';
    const startIdx = rawArgs[1] && !rawArgs[1].startsWith('-') ? 2 : 1;
    /** @type {{ clean: boolean, emitAot: boolean, profile: string, aotMode: string, outDir?: string, cacheDir?: string, stripReflection?: boolean, reflectionMode?: string, timings: boolean, reportPath?: string }} */
    const opts = { clean: false, emitAot: false, profile: 'release', aotMode: 'exe', timings: false };
    for (let i = startIdx; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--clean') opts.clean = true;
      else if (rawArgs[i] === '--aot') opts.emitAot = true;
      else if (rawArgs[i] === '--strip-reflection') { opts.stripReflection = true; opts.reflectionMode = 'stripped'; }
      else if (rawArgs[i] === '--reflection') {
        const mode = requireOptionValue('build', rawArgs, i); i++;
        if (mode !== 'full' && mode !== 'stripped') {
          throw new TypeError(`tsfgc build usage: invalid --reflection '${mode}' (expected 'full' or 'stripped')`);
        }
        opts.reflectionMode = mode;
        opts.stripReflection = mode === 'stripped';
      }
      else if (rawArgs[i] === '--out') { opts.outDir = requireOptionValue('build', rawArgs, i); i++; }
      else if (rawArgs[i] === '--cache') { opts.cacheDir = requireOptionValue('build', rawArgs, i); i++; }
      else if (rawArgs[i] === '--profile') { opts.profile = requireOptionValue('build', rawArgs, i); i++; }
      else if (rawArgs[i] === '--mode') { opts.aotMode = requireOptionValue('build', rawArgs, i); i++; }
      else if (rawArgs[i] === '--timings') opts.timings = true;
      else if (rawArgs[i] === '--report') { opts.reportPath = path.resolve(requireOptionValue('build', rawArgs, i)); i++; }
      else if (rawArgs[i] === '--fast-dev' || rawArgs[i] === '--fast-link') {
        throw new TypeError(`tsfgc build: ${rawArgs[i]} is forbidden in release/project packaging builds`);
      }
      else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.build, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc build usage: unknown option '${rawArgs[i]}'`);
      }
    }
    return { kind: 'build', projectDir, opts };
  }
  if (subcmd === 'run') {
    const tsFile = rawArgs[1];
    if (tsFile === '--help' || tsFile === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.run, exitCode: 0 };
    }
    if (!tsFile || tsFile.startsWith('-')) throw new TypeError('tsfgc run usage: .ts or .tbc file path required');
    /** @type {{ isFile: boolean, entry: string, args: string[], fuel?: number, unfused?: boolean, profileTrace?: string, breakpointPc?: number }} */
    const runOpts = { isFile: true, entry: 'main', args: [] };
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--entry') { runOpts.entry = requireOptionValue('run', rawArgs, i); i++; }
      else if (rawArgs[i] === '--args') { runOpts.args = requireOptionValue('run', rawArgs, i).split(',').filter(Boolean); i++; }
      else if (rawArgs[i] === '--fuel') {
        const rawFuel = requireOptionValue('run', rawArgs, i); i++;
        runOpts.fuel = Number(rawFuel);
        if (!Number.isFinite(runOpts.fuel) || runOpts.fuel < 0) {
          throw new TypeError(`tsfgc run usage: invalid --fuel value '${rawFuel}'`);
        }
      }
      else if (rawArgs[i] === '--unfused') runOpts.unfused = true;
      else if (rawArgs[i] === '--profile-trace') { runOpts.profileTrace = requireOptionValue('run', rawArgs, i); i++; }
      else if (rawArgs[i] === '--emit-opt-goals') { runOpts.emitOptGoals = path.resolve(requireOptionValue('run', rawArgs, i)); i++; }
      else if (rawArgs[i].startsWith('--emit-opt-goals=')) { runOpts.emitOptGoals = path.resolve(rawArgs[i].slice(17)); }
      else if (rawArgs[i] === '--breakpoint-pc') {
        const rawPc = requireOptionValue('run', rawArgs, i); i++;
        runOpts.breakpointPc = Number(rawPc);
      }
      else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.run, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc run usage: unknown option '${rawArgs[i]}'`);
      }
    }
    return { kind: 'run', tsFile, runOpts };
  }
  if (subcmd === 'aot') {
    const tsFile = rawArgs[1];
    if (tsFile === '--help' || tsFile === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.aot, exitCode: 0 };
    }
    if (!tsFile || tsFile.startsWith('-')) throw new TypeError('tsfgc aot usage: .ts file path required');
    /** @type {{ isFile: boolean, target: string, entry: string, entries?: string[], mode: string, outPath?: string, profile: string, args: string[], fuel?: number, run: boolean, fastDevLink: boolean, emitOnlyFnIds?: string[], timings: boolean, reportPath?: string }} */
    const aotOpts = { isFile: true, target: WINDOWS_X64_TARGET.target, entry: 'main', mode: 'exe', profile: 'release', args: [], run: false, fastDevLink: false, timings: false };
    let explicitProfile = false;
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--target') { aotOpts.target = requireOptionValue('aot', rawArgs, i); i++; }
      else if (rawArgs[i] === '--entry') { aotOpts.entry = requireOptionValue('aot', rawArgs, i); i++; }
      else if (rawArgs[i] === '--entries') { aotOpts.entries = requireOptionValue('aot', rawArgs, i).split(',').filter(Boolean); i++; }
      else if (rawArgs[i] === '--mode') { aotOpts.mode = requireOptionValue('aot', rawArgs, i); i++; }
      else if (rawArgs[i] === '--out') { aotOpts.outPath = path.resolve(requireOptionValue('aot', rawArgs, i)); i++; }
      else if (rawArgs[i] === '--profile') { aotOpts.profile = requireOptionValue('aot', rawArgs, i); explicitProfile = true; i++; }
      else if (rawArgs[i] === '--fast-dev') aotOpts.fastDevLink = true;
      else if (rawArgs[i] === '--emit-only-fn-ids') {
        aotOpts.emitOnlyFnIds = requireOptionValue('aot', rawArgs, i).split(',').map((s) => s.trim()).filter(Boolean);
        i++;
      } else if (rawArgs[i].startsWith('--emit-only-fn-ids=')) {
        aotOpts.emitOnlyFnIds = rawArgs[i].slice(19).split(',').map((s) => s.trim()).filter(Boolean);
      }
      else if (rawArgs[i] === '--timings') aotOpts.timings = true;
      else if (rawArgs[i] === '--report') { aotOpts.reportPath = path.resolve(requireOptionValue('aot', rawArgs, i)); i++; }
      else if (rawArgs[i] === '--emit-opt-goals') { aotOpts.emitOptGoals = path.resolve(requireOptionValue('aot', rawArgs, i)); i++; }
      else if (rawArgs[i].startsWith('--emit-opt-goals=')) { aotOpts.emitOptGoals = path.resolve(rawArgs[i].slice(17)); }
      else if (rawArgs[i] === '--args') { aotOpts.args = requireOptionValue('aot', rawArgs, i).split(',').filter(Boolean); i++; }
      else if (rawArgs[i] === '--fuel') { aotOpts.fuel = Number(requireOptionValue('aot', rawArgs, i)); i++; }
      else if (rawArgs[i] === '--run') aotOpts.run = true;
      else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.aot, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc aot usage: unknown option '${rawArgs[i]}'`);
      }
    }
    if (aotOpts.fastDevLink) {
      if (explicitProfile && aotOpts.profile === 'release') {
        throw new TypeError('tsfgc aot: --fast-dev cannot be combined with --profile release');
      }
      if (!explicitProfile) aotOpts.profile = 'debug';
    }
    return { kind: 'aot', tsFile, aotOpts };
  }
  if (subcmd === 'bench') {
    if (rawArgs[1] === '--help' || rawArgs[1] === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.bench, exitCode: 0 };
    }
    const hasFilter = Boolean(rawArgs[1] && !rawArgs[1].startsWith('-'));
    const filter = hasFilter ? rawArgs[1] : null;
    const startIdx = hasFilter ? 2 : 1;
    /** @type {{ filter: string | null, json: boolean, reportPath?: string, iters?: number, warmup?: number }} */
    const benchOpts = { filter, json: false };
    for (let i = startIdx; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--json') benchOpts.json = true;
      else if (rawArgs[i] === '--report') { benchOpts.reportPath = path.resolve(requireOptionValue('bench', rawArgs, i)); i++; }
      else if (rawArgs[i] === '--iters') {
        const rawN = requireOptionValue('bench', rawArgs, i); i++;
        const n = Number(rawN);
        if (!Number.isInteger(n) || n < 1) {
          throw new TypeError(`tsfgc bench usage: invalid --iters value '${rawN}' (expected positive integer)`);
        }
        benchOpts.iters = n;
      } else if (rawArgs[i] === '--warmup') {
        const rawW = requireOptionValue('bench', rawArgs, i); i++;
        const w = Number(rawW);
        if (!Number.isInteger(w) || w < 0) {
          throw new TypeError(`tsfgc bench usage: invalid --warmup value '${rawW}' (expected non-negative integer)`);
        }
        benchOpts.warmup = w;
      } else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.bench, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc bench usage: unknown option '${rawArgs[i]}'`);
      }
    }
    return { kind: 'bench', benchOpts };
  }
  if (subcmd === 'init') {
    const targetDir = rawArgs[1];
    if (targetDir === '--help' || targetDir === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.init, exitCode: 0 };
    }
    if (!targetDir || targetDir.startsWith('-')) {
      throw new TypeError('tsfgc init usage: target directory path required');
    }
    /** @type {{ targetDir: string, template: string, force: boolean }} */
    const initOpts = { targetDir, template: 'minimal', force: false };
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--template') {
        initOpts.template = requireOptionValue('init', rawArgs, i);
        i++;
      } else if (rawArgs[i] === '--force') {
        initOpts.force = true;
      } else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.init, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc init usage: unknown option '${rawArgs[i]}'`);
      }
    }
    return { kind: 'init', initOpts };
  }
  if (subcmd === 'trace') {
    const tsFile = rawArgs[1];
    if (tsFile === '--help' || tsFile === '-h') {
      return { kind: 'help', text: SUBCOMMAND_HELP.trace, exitCode: 0 };
    }
    if (!tsFile || tsFile.startsWith('-')) {
      throw new TypeError('tsfgc trace usage: .ts entry file path required');
    }
    /** @type {{ tsFile: string, tier: string, entry: string, args: string[], fuel?: number, outPath?: string, includeGpu: boolean }} */
    const traceOpts = { tsFile, tier: 'vm', entry: 'main', args: [], includeGpu: false };
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === '--tier') {
        const t = requireOptionValue('trace', rawArgs, i);
        i++;
        if (t !== 'vm' && t !== 'aot') {
          throw new TypeError(`tsfgc trace usage: invalid --tier '${t}' (expected 'vm' or 'aot')`);
        }
        traceOpts.tier = t;
      } else if (rawArgs[i] === '--entry') {
        traceOpts.entry = requireOptionValue('trace', rawArgs, i);
        i++;
      } else if (rawArgs[i] === '--args') {
        traceOpts.args = requireOptionValue('trace', rawArgs, i).split(',').filter(Boolean);
        i++;
      } else if (rawArgs[i] === '--fuel') {
        const rawFuel = requireOptionValue('trace', rawArgs, i);
        i++;
        traceOpts.fuel = Number(rawFuel);
        if (!Number.isFinite(traceOpts.fuel) || traceOpts.fuel < 0) {
          throw new TypeError(`tsfgc trace usage: invalid --fuel value '${rawFuel}'`);
        }
      } else if (rawArgs[i] === '--out') {
        traceOpts.outPath = path.resolve(requireOptionValue('trace', rawArgs, i));
        i++;
      } else if (rawArgs[i] === '--gpu') {
        traceOpts.includeGpu = true;
      } else if (rawArgs[i] === '--help' || rawArgs[i] === '-h') {
        return { kind: 'help', text: SUBCOMMAND_HELP.trace, exitCode: 0 };
      } else {
        throw new TypeError(`tsfgc trace usage: unknown option '${rawArgs[i]}'`);
      }
    }
    if (!traceOpts.outPath) {
      throw new TypeError('tsfgc trace usage: --out <trace.json> is required');
    }
    return { kind: 'trace', traceOpts };
  }

  if (subcmd && !subcmd.startsWith('-')) {
    throw new TypeError(`tsfgc usage: unknown command '${subcmd}'. Available commands: init, build, run, aot, bench, trace, inspect, lsp, dap, service, version, help`);
  }

  const options = new Map();
  for (let i = 0; i < rawArgs.length; i++) {
    const option = rawArgs[i];
    if (!LEGACY_OPTIONS.includes(option) || options.has(option)) {
      throw new TypeError('tsfgc usage: invalid or duplicate option');
    }
    if (option === '--unfused' || option === '--optimize') {
      options.set(option, 'true');
      continue;
    }
    const value = rawArgs[++i];
    if (!value || LEGACY_OPTIONS.includes(value)) {
      throw new TypeError(`tsfgc usage: ${option} requires a value`);
    }
    options.set(option, value);
  }
  if (!options.has('--ts')) {
    throw new TypeError('tsfgc usage: --ts <file.ts> or a subcommand (init, build, run, aot, bench, trace, inspect, lsp, dap, service, version, help) is required');
  }
  return { kind: 'legacy', options };
}
