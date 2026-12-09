// SPDX-License-Identifier: MIT
import { existsSync } from "node:fs";
import { readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { compileTsSourceToR05Bytecode, runTbcOnR05ZigVm, runTsOnR05ZigVm } from "../compiler/ts-driver.mjs";
import { compileTsToLinuxAot, compileTsToWindowsAot, runTsOnWindowsAot } from "../compiler/tsfg-aot-driver.mjs";
import { buildTsfgProject, loadLocalPackage } from "./project-and-pkg.mjs";
import { inspectAbi, inspectTbcBytecode, inspectTmeta } from "./debugger/inspector-debugger.mjs";
import { startLspStdioServer } from "./lsp/tsfg-lsp.mjs";
import { startDapStdioServer } from "./debugger/tsfg-dap.mjs";
import { R09CompilerService } from "./compiler-service/compiler-service.mjs";
import { TsLiveHotReloadSession } from "./compiler-service/ts-live-hot-reload.mjs";
import { contractSetId, WINDOWS_X64_TARGET } from "../compiler/tsfg-identity.mjs";

try {
  const rawArgs = process.argv.slice(2);
  const subcmd = rawArgs[0];

  const HELP_TEXT =
    "Usage: tsfgc <command> [options]\n" +
    "  build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release]\n" +
    "  run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]\n" +
    "  aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--run] [--args a,b] [--fuel N]\n" +
    "  inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n" +
    "  lsp              Start JSON-RPC 2.0 tsfg-lsp over stdio\n" +
    "  dap              Start Debug Adapter Protocol tsfg-dap over stdio\n" +
    "  service [--watch <file.ts>] [--tier bytecode|native]  Start CompilerService / live hot-reload daemon\n" +
    "  version          Print toolchain version and contractSetId\n" +
    "\nExit codes: 0 = ok, 2 = usage / compile / argument / runtime trap or exception failure.\n";

  const requireOptionValue = (cmd, argv, idx) => {
    const flag = argv[idx];
    const next = argv[idx + 1];
    if (next === undefined || next.startsWith("--")) {
      throw new TypeError(`tsfgc ${cmd} usage: option '${flag}' requires a value`);
    }
    return next;
  };

  if (subcmd === "version" || subcmd === "--version" || subcmd === "-v") {
    process.stdout.write(JSON.stringify({ name: "tsfgc", version: "1.0.0", target: WINDOWS_X64_TARGET.target, contractSetId: contractSetId() }) + "\n");
    process.exit(0);
  }
  if (!subcmd || subcmd === "help" || subcmd === "--help" || subcmd === "-h") {
    process.stdout.write(HELP_TEXT);
    process.exit(subcmd ? 0 : 2);
  }
  if (subcmd === "lsp") {
    if (rawArgs.includes("--help") || rawArgs.includes("-h")) {
      process.stdout.write("Usage: tsfgc lsp  (JSON-RPC 2.0 Language Server over stdio)\n");
      process.exit(0);
    }
    const server = startLspStdioServer();
    await server.closed;
    process.exit(0);
  }
  if (subcmd === "dap") {
    if (rawArgs.includes("--help") || rawArgs.includes("-h")) {
      process.stdout.write("Usage: tsfgc dap  (Debug Adapter Protocol server over stdio)\n");
      process.exit(0);
    }
    const server = startDapStdioServer();
    await server.closed;
    process.exit(0);
  }
  if (subcmd === "service") {
    if (rawArgs.includes("--help") || rawArgs.includes("-h")) {
      process.stdout.write("Usage: tsfgc service [--watch <file.ts>] [--tier bytecode|native]\n");
      process.exit(0);
    }
    let watchFile = null;
    let tier = "bytecode";
    for (let i = 1; i < rawArgs.length; i++) {
      if (rawArgs[i] === "--watch") { watchFile = requireOptionValue("service", rawArgs, i); i++; }
      else if (rawArgs[i] === "--tier") { tier = requireOptionValue("service", rawArgs, i); i++; }
      else throw new TypeError(`tsfgc service usage: unknown option '${rawArgs[i]}'`);
    }
    if (!watchFile) {
      const svc = new R09CompilerService();
      process.stdout.write(JSON.stringify({ status: "ready", service: "tsfg-compiler-service", workRoot: svc.workRoot }) + "\n");
      process.exit(0);
    }
    const absWatch = path.resolve(watchFile);
    if (!existsSync(absWatch)) throw new TypeError(`r01-d-input: file not found '${watchFile}'`);
    const initialSource = await readFile(absWatch, "utf8");
    const session = new TsLiveHotReloadSession({ filePath: absWatch });
    const ready = await session.start(initialSource);
    session.watchFile(absWatch, {
      tier,
      onUpdate: (u) => process.stdout.write(JSON.stringify({ event: "hot-reload", ...u }) + "\n"),
      onError: (e) => process.stderr.write(JSON.stringify({ event: "hot-reload-error", message: String(e?.message ?? e) }) + "\n"),
    });
    process.stdout.write(JSON.stringify({ status: "watching", file: absWatch, tier, runtime: ready }) + "\n");
    process.on("SIGINT", async () => { await session.stop(); process.exit(0); });
    process.on("SIGTERM", async () => { await session.stop(); process.exit(0); });
    await new Promise(() => {});
  }
  if (subcmd === "inspect") {
    const file = rawArgs[1];
    if (file === "--help" || file === "-h") {
      process.stdout.write("Usage: tsfgc inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n");
      process.exit(0);
    }
    if (!file || file.startsWith("-")) throw new TypeError("tsfgc inspect usage: artifact file path required");
    if (rawArgs.length > 2) throw new TypeError(`tsfgc inspect usage: unexpected argument '${rawArgs[2]}'`);
    if (!existsSync(file)) throw new TypeError(`r01-d-input: file not found '${file}'`);
    const bytes = await readFile(file);
    let info;
    if (file.endsWith(".tbc")) info = inspectTbcBytecode(bytes);
    else if (file.endsWith(".tmeta")) info = inspectTmeta(bytes);
    else if (file.endsWith(".tsfgabi")) info = inspectAbi(bytes);
    else if (file.endsWith(".tpkg")) {
      const pkg = loadLocalPackage(bytes);
      info = { name: pkg.name, version: pkg.version, abiHash: pkg.abiHash, exports: pkg.exports, digest: pkg.digest };
    } else if (file.endsWith(".d.ts")) {
      const text = bytes.toString("utf8");
      const exportsList = [...text.matchAll(/export\s+declare\s+(?:function|class|interface|type|const)\s+([A-Za-z0-9_$]+)/g)].map((m) => m[1]);
      info = { kind: "d.ts", path: path.resolve(file), bytes: bytes.length, lines: text.split(/\r?\n/).length, exports: exportsList };
    } else {
      throw new TypeError(`tsfgc inspect: unsupported extension for '${file}'`);
    }
    process.stdout.write(JSON.stringify(info, null, 2) + "\n");
    process.exit(0);
  }
  if (subcmd === "build") {
    if (rawArgs[1] === "--help" || rawArgs[1] === "-h") {
      process.stdout.write("Usage: tsfgc build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release]\n");
      process.exit(0);
    }
    const projectDir = rawArgs[1] && !rawArgs[1].startsWith("-") ? rawArgs[1] : ".";
    const startIdx = rawArgs[1] && !rawArgs[1].startsWith("-") ? 2 : 1;
    const opts = { clean: false, emitAot: false, profile: "release", aotMode: "exe" };
    for (let i = startIdx; i < rawArgs.length; i++) {
      if (rawArgs[i] === "--clean") opts.clean = true;
      else if (rawArgs[i] === "--aot") opts.emitAot = true;
      else if (rawArgs[i] === "--out") { opts.outDir = requireOptionValue("build", rawArgs, i); i++; }
      else if (rawArgs[i] === "--cache") { opts.cacheDir = requireOptionValue("build", rawArgs, i); i++; }
      else if (rawArgs[i] === "--profile") { opts.profile = requireOptionValue("build", rawArgs, i); i++; }
      else if (rawArgs[i] === "--mode") { opts.aotMode = requireOptionValue("build", rawArgs, i); i++; }
      else if (rawArgs[i] === "--help" || rawArgs[i] === "-h") {
        process.stdout.write("Usage: tsfgc build <project-dir> [--out <dir>] [--cache <dir>] [--clean] [--aot] [--mode exe|dll] [--profile debug|release]\n");
        process.exit(0);
      } else {
        throw new TypeError(`tsfgc build usage: unknown option '${rawArgs[i]}'`);
      }
    }
    const built = await buildTsfgProject(path.resolve(projectDir), opts);
    process.stdout.write(JSON.stringify({
      status: "ok",
      buildKey: built.buildKey,
      cacheHit: built.cacheHit,
      outputDigest: built.outputDigest,
      usedRealTsPipeline: built.outputs.usedRealTsPipeline,
      paths: built.paths,
    }) + "\n");
    process.exit(0);
  }
  if (subcmd === "run") {
    const tsFile = rawArgs[1];
    if (tsFile === "--help" || tsFile === "-h") {
      process.stdout.write("Usage: tsfgc run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]\n");
      process.exit(0);
    }
    if (!tsFile || tsFile.startsWith("-")) throw new TypeError("tsfgc run usage: .ts or .tbc file path required");
    const runOpts = { isFile: true, entry: "main", args: [] };
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === "--entry") { runOpts.entry = requireOptionValue("run", rawArgs, i); i++; }
      else if (rawArgs[i] === "--args") { runOpts.args = requireOptionValue("run", rawArgs, i).split(",").filter(Boolean); i++; }
      else if (rawArgs[i] === "--fuel") {
        const rawFuel = requireOptionValue("run", rawArgs, i); i++;
        runOpts.fuel = Number(rawFuel);
        if (!Number.isFinite(runOpts.fuel) || runOpts.fuel < 0) throw new TypeError(`tsfgc run usage: invalid --fuel value '${rawFuel}'`);
      }
      else if (rawArgs[i] === "--unfused") runOpts.unfused = true;
      else if (rawArgs[i] === "--profile-trace") { runOpts.profileTrace = requireOptionValue("run", rawArgs, i); i++; }
      else if (rawArgs[i] === "--breakpoint-pc") {
        const rawPc = requireOptionValue("run", rawArgs, i); i++;
        runOpts.breakpointPc = Number(rawPc);
      }
      else if (rawArgs[i] === "--help" || rawArgs[i] === "-h") {
        process.stdout.write("Usage: tsfgc run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N]\n");
        process.exit(0);
      } else {
        throw new TypeError(`tsfgc run usage: unknown option '${rawArgs[i]}'`);
      }
    }
    const absInput = path.resolve(tsFile);
    if (!existsSync(absInput)) {
      throw new TypeError(`r01-d-input: file not found '${tsFile}'`);
    }
    const { result, consoleOutput, consoleStderr } = absInput.endsWith(".tbc")
      ? await runTbcOnR05ZigVm(absInput, runOpts)
      : await runTsOnR05ZigVm(absInput, runOpts);
    if (consoleOutput) process.stdout.write(consoleOutput);
    if (consoleStderr) process.stderr.write(consoleStderr);
    process.stdout.write(JSON.stringify(result) + "\n");
    process.exit(result.status === "ok" ? 0 : 2);
  }
  if (subcmd === "aot") {
    const tsFile = rawArgs[1];
    if (tsFile === "--help" || tsFile === "-h") {
      process.stdout.write("Usage: tsfgc aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--run] [--args a,b] [--fuel N]\n");
      process.exit(0);
    }
    if (!tsFile || tsFile.startsWith("-")) throw new TypeError("tsfgc aot usage: .ts file path required");
    /** @type {{ isFile: boolean, target: string, entry: string, entries?: string[], mode: string, outPath?: string, profile: string, args: string[], fuel?: number, run: boolean }} */
    const aotOpts = { isFile: true, target: WINDOWS_X64_TARGET.target, entry: "main", mode: "exe", profile: "release", args: [], run: false };
    for (let i = 2; i < rawArgs.length; i++) {
      if (rawArgs[i] === "--target") { aotOpts.target = requireOptionValue("aot", rawArgs, i); i++; }
      else if (rawArgs[i] === "--entry") { aotOpts.entry = requireOptionValue("aot", rawArgs, i); i++; }
      else if (rawArgs[i] === "--entries") { aotOpts.entries = requireOptionValue("aot", rawArgs, i).split(",").filter(Boolean); i++; }
      else if (rawArgs[i] === "--mode") { aotOpts.mode = requireOptionValue("aot", rawArgs, i); i++; }
      else if (rawArgs[i] === "--out") { aotOpts.outPath = path.resolve(requireOptionValue("aot", rawArgs, i)); i++; }
      else if (rawArgs[i] === "--profile") { aotOpts.profile = requireOptionValue("aot", rawArgs, i); i++; }
      else if (rawArgs[i] === "--args") { aotOpts.args = requireOptionValue("aot", rawArgs, i).split(",").filter(Boolean); i++; }
      else if (rawArgs[i] === "--fuel") { aotOpts.fuel = Number(requireOptionValue("aot", rawArgs, i)); i++; }
      else if (rawArgs[i] === "--run") aotOpts.run = true;
      else if (rawArgs[i] === "--help" || rawArgs[i] === "-h") {
        process.stdout.write("Usage: tsfgc aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so] [--out <path>] [--profile debug|release] [--run] [--args a,b] [--fuel N]\n");
        process.exit(0);
      } else {
        throw new TypeError(`tsfgc aot usage: unknown option '${rawArgs[i]}'`);
      }
    }
    const absInput = path.resolve(tsFile);
    if (!existsSync(absInput)) {
      throw new TypeError(`r01-d-input: file not found '${tsFile}'`);
    }
    if (aotOpts.target === "linux-x86_64-gnu") {
      const linuxMode = aotOpts.mode === "dll" ? "so" : aotOpts.mode;
      const artifact = await compileTsToLinuxAot(absInput, { ...aotOpts, mode: linuxMode });
      process.stdout.write(JSON.stringify({ status: "ok", target: artifact.target, triple: artifact.triple, mode: artifact.mode, profile: artifact.profile, outPath: artifact.outPath, objPath: artifact.objPath }) + "\n");
      process.exit(0);
    } else if (aotOpts.run) {
      const { artifact, result, consoleOutput, consoleStderr } = await runTsOnWindowsAot(absInput, aotOpts);
      if (consoleOutput) process.stdout.write(consoleOutput);
      if (consoleStderr) process.stderr.write(consoleStderr);
      process.stdout.write(JSON.stringify({ ...result, exePath: artifact.exePath, pdbPath: artifact.pdbPath }) + "\n");
      process.exit(result.status === "ok" ? 0 : 2);
    } else {
      const artifact = await compileTsToWindowsAot(absInput, aotOpts);
      process.stdout.write(JSON.stringify({ status: "ok", target: WINDOWS_X64_TARGET.target, mode: artifact.mode, profile: artifact.profile, outPath: artifact.outPath, pdbPath: artifact.pdbPath }) + "\n");
      process.exit(0);
    }
  }

  if (subcmd && !subcmd.startsWith("-")) {
    throw new TypeError(`tsfgc usage: unknown command '${subcmd}'. Available commands: build, run, aot, inspect, lsp, dap, service, version, help`);
  }

  const optionNames = ["--frontend", "--core", "--vm", "--emit", "--ts", "--entry", "--args", "--fuel", "--unfused", "--out", "--profile", "--optimize"];
  const options = new Map();
  const args = rawArgs;
  for (let i = 0; i < args.length; i++) {
    const option = args[i];
    if (!optionNames.includes(option) || options.has(option)) throw new TypeError("tsfgc usage: invalid or duplicate option");
    if (option === "--unfused" || option === "--optimize") {
      options.set(option, "true");
      continue;
    }
    const value = args[++i];
    if (!value || optionNames.includes(value)) throw new TypeError(`tsfgc usage: ${option} requires a value`);
    options.set(option, value);
  }
  if (!options.has("--ts")) {
    throw new TypeError("tsfgc usage: --ts <file.ts> or a subcommand (build, run, aot, inspect, lsp, dap, service, version, help) is required");
  }
  const tsPath = options.get("--ts");
  const emit = options.get("--emit") ?? "r05-run";
  const entry = options.get("--entry") ?? "main";
  if (!["r05-run", "r05-bytecode", "aot-exe", "aot-dll", "aot-run"].includes(emit)) {
    throw new TypeError("r05-cli-options: --ts requires --emit r05-run|r05-bytecode|aot-exe|aot-dll|aot-run");
  }
  if (emit === "aot-exe" || emit === "aot-dll" || emit === "aot-run") {
    const argList = options.has("--args") ? options.get("--args").split(",").filter(Boolean) : [];
    const aotOpts = {
      isFile: true,
      entry,
      args: argList,
      mode: emit === "aot-dll" ? "dll" : "exe",
      profile: options.get("--profile") ?? "release",
      optimize: options.has("--optimize") ? true : undefined,
      outPath: options.has("--out") ? path.resolve(options.get("--out")) : undefined,
      frontend: options.get("--frontend"),
      core: options.get("--core"),
    };
    if (emit === "aot-run") {
      const { artifact, result } = await runTsOnWindowsAot(tsPath, aotOpts);
      process.stdout.write(JSON.stringify({ ...result, exePath: artifact.exePath, pdbPath: artifact.pdbPath }) + "\n");
    } else {
      const artifact = await compileTsToWindowsAot(tsPath, aotOpts);
      process.stdout.write(JSON.stringify({ status: "ok", outPath: artifact.outPath, pdbPath: artifact.pdbPath }) + "\n");
    }
  } else if (emit === "r05-bytecode") {
    const sourceText = await readFile(tsPath, "utf8");
    const compiled = compileTsSourceToR05Bytecode(sourceText, {
      filePath: tsPath,
      resolveImports: true,
      entry,
      optimize: options.has("--optimize"),
      frontend: options.get("--frontend"),
      core: options.get("--core"),
    });
    if (options.has("--out")) {
      await writeFile(options.get("--out"), compiled.bytes);
    } else {
      process.stdout.write(compiled.bytes);
    }
  } else {
    const argList = options.has("--args") ? options.get("--args").split(",").filter(Boolean) : [];
    const { result } = await runTsOnR05ZigVm(tsPath, {
      isFile: true,
      entry,
      args: argList,
      unfused: options.has("--unfused"),
      optimize: options.has("--optimize"),
      fuel: options.has("--fuel") ? Number(options.get("--fuel")) : undefined,
      frontend: options.get("--frontend"),
      core: options.get("--core"),
      vm: options.get("--vm"),
    });
    process.stdout.write(JSON.stringify(result) + "\n");
  }
  process.exit(0);
} catch (error) {
  if (error instanceof Error && "status" in error && error.status === "reject" && "code" in error) {
    process.stdout.write(JSON.stringify({ status: "reject", code: error.code, message: error.message }) + "\n");
  }
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 2;
}
