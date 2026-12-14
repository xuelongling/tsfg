// SPDX-License-Identifier: MIT
//! Complete CLI Argument Parser & Usage Definitions for `tsfgc` (100% compatible with
//! `tooling/cli/args.mjs` plus native `check`, `pkg`, `watch`, `audit`, and `--compiler-incremental`).
const std = @import("std");
const rt = @import("tsfg_runtime");

pub const HELP_TEXT =
    "Usage: tsfgc <command> [options]\n" ++
    "  init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n" ++
    "  check <file.ts> [--entry <fn>] [--json] [--timings]\n" ++
    "  build [project-dir|tsfg.project.json] [--project <path>] [--out <dir>] [--cache <dir>] [--clean] [--aot] [--emit tbc,hot-dll|tbc,hot-so|...] [--mode exe|dll|so|hot-dll|hot-so|obj] [--target windows-x86_64-msvc|linux-x86_64-gnu] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--watch] [--json-events] [--poll-ms N] [--max-events N] [--timings] [--report <path>]\n" ++
    "  run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N] [--json]\n" ++
    "  aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so|hot-dll|hot-so|obj] [--emit tbc,hot-dll|tbc,hot-so|...] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--isa x86-64-v2|avx2] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n" ++
    "    AOT modes: exe (standalone binary), dll/so (standalone private runtime), hot-dll/hot-so (shared host TsfgEngineHandle via tsfg_hot_bind_host_api), obj (unlinked object)\n" ++
    "  pkg <build|pack|verify|info> [target] [--out <path>] [--abi-hash <hash>] [--contract-set-id <id>]\n" ++
    "  bench [filter|file.ts|dir] [--compiler-incremental] [--json] [--report <path>] [--iters N] [--warmup W]\n" ++
    "  trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] --out <trace.json>\n" ++
    "  inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n" ++
    "  lsp              Start native JSON-RPC 2.0 tsfg-frontend --lsp over stdio\n" ++
    "  dap              Start native Debug Adapter Protocol server over stdio\n" ++
    "  watch <file.ts> [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n" ++
    "  service [--watch <file.ts>] [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n" ++
    "  bindgen --lang <c|cpp> --input <host.d.ts|host.ts> [--input <more.ts> ...] --output <out.h|out.hpp> [--namespace <ns>] [--prefix <pfx>] [--class <HostClass>] [--exports] [--exports-class <ExportsClass>] [--exports-prefix <pfx>]\n" ++
    "  audit [--sdk <dir>] [--repo <dir>] [--binaries a,b] [--out-sbom <path>] [--max-glibc 2.36] [--skip-isa]\n" ++
    "  version          Print toolchain version and contractSetId\n" ++
    "\nExit codes: 0 = ok, 2 = usage / compile / argument / runtime trap or exception failure.\n";

pub const InitOpts = struct {
    target_dir: []const u8,
    template: []const u8 = "minimal",
    force: bool = false,
};

pub const CheckOpts = struct {
    ts_file: []const u8,
    entry: ?[]const u8 = null,
    json: bool = true,
    timings: bool = false,
};

pub const BuildOpts = struct {
    project_dir: []const u8 = ".",
    project_file: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    clean: bool = false,
    emit_aot: bool = false,
    emit_tbc: bool = true,
    emit_targets: []const []const u8 = &.{},
    aot_mode: []const u8 = "exe",
    target: []const u8 = rt.platform.TARGET_NAME,
    profile: []const u8 = "release",
    strip_reflection: bool = false,
    reflection_mode: ?[]const u8 = null,
    timings: bool = false,
    report_path: ?[]const u8 = null,
    watch: bool = false,
    json_events: bool = false,
    poll_ms: u64 = 75,
    max_events: ?usize = null,
};

pub const RunOpts = struct {
    input_file: []const u8,
    entry: []const u8 = "main",
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
    unfused: bool = false,
    profile_trace: ?[]const u8 = null,
    breakpoint_pc: ?u32 = null,
    json: bool = true,
    timings: bool = false,
};

pub const AotOpts = struct {
    ts_file: []const u8,
    target: []const u8 = rt.platform.TARGET_NAME,
    entry: []const u8 = "main",
    entries: []const []const u8 = &.{},
    mode: []const u8 = "exe",
    emit_tbc: bool = false,
    emit_targets: []const []const u8 = &.{},
    out_path: ?[]const u8 = null,
    profile: []const u8 = "release",
    fast_dev: bool = false,
    emit_only_fn_ids: []const []const u8 = &.{},
    isa: ?[]const u8 = null,
    timings: bool = false,
    report_path: ?[]const u8 = null,
    run: bool = false,
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
};

pub const PkgAction = enum { build, pack, verify, info };

pub const PkgOpts = struct {
    action: PkgAction = .build,
    target: []const u8 = ".",
    out_path: ?[]const u8 = null,
    abi_hash: ?[]const u8 = null,
    contract_set_id: ?[]const u8 = null,
    clean: bool = false,
};

pub const BenchOpts = struct {
    filter: ?[]const u8 = null,
    compiler_incremental: bool = false,
    json: bool = false,
    report_path: ?[]const u8 = null,
    iters: ?usize = null,
    warmup: ?usize = null,
};

pub const TraceOpts = struct {
    ts_file: []const u8,
    tier: []const u8 = "vm",
    entry: []const u8 = "main",
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
    out_path: []const u8,
    include_gpu: bool = false,
};

pub const WatchOpts = struct {
    watch_file: ?[]const u8 = null,
    tier: []const u8 = "bytecode",
    tweak_file: ?[]const u8 = null,
    tmeta_file: ?[]const u8 = null,
    fast_link: bool = false,
    timings: bool = false,
};

pub const AuditOpts = struct {
    sdk_dir: ?[]const u8 = null,
    aot_toolchain_dir: ?[]const u8 = null,
    repo_dir: ?[]const u8 = null,
    binaries: []const []const u8 = &.{},
    out_sbom: ?[]const u8 = null,
    max_glibc: []const u8 = "2.36",
    skip_isa: bool = false,
};

pub const BindgenOpts = struct {
    lang: []const u8 = "cpp",
    input_path: []const u8,
    extra_inputs: []const []const u8 = &.{},
    output_path: []const u8,
    namespace: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    class_name: ?[]const u8 = null,
    exports: bool = false,
    exports_class: ?[]const u8 = null,
    exports_prefix: ?[]const u8 = null,
};

pub const LegacyOpts = struct {
    ts_file: []const u8,
    emit: []const u8 = "r05-run",
    entry: []const u8 = "main",
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
    unfused: bool = false,
    out_path: ?[]const u8 = null,
    profile: []const u8 = "release",
    optimize: bool = false,
    frontend: ?[]const u8 = null,
    core: ?[]const u8 = null,
    vm: ?[]const u8 = null,
};

pub const Command = union(enum) {
    version,
    help: struct { text: []const u8, exit_code: u8 },
    init: InitOpts,
    check: CheckOpts,
    build: BuildOpts,
    run: RunOpts,
    aot: AotOpts,
    pkg: PkgOpts,
    bench: BenchOpts,
    trace: TraceOpts,
    inspect: []const u8,
    lsp,
    dap,
    service: WatchOpts,
    bindgen: BindgenOpts,
    audit: AuditOpts,
    legacy: LegacyOpts,
    usage_error: []const u8,
};

fn splitCommaAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t");
        if (trimmed.len > 0) try list.append(allocator, trimmed);
    }
    return list.toOwnedSlice(allocator);
}

fn requireVal(allocator: std.mem.Allocator, cmd: []const u8, argv: []const []const u8, idx: usize) !union(enum) { val: []const u8, err: []const u8 } {
    const flag = argv[idx];
    if (idx + 1 >= argv.len or std.mem.startsWith(u8, argv[idx + 1], "--")) {
        return .{ .err = try std.fmt.allocPrint(allocator, "tsfgc {s} usage: option '{s}' requires a value", .{ cmd, flag }) };
    }
    return .{ .val = argv[idx + 1] };
}

fn isHelpFlag(s: []const u8) bool {
    return std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h");
}

fn subcommandHelp(cmd: []const u8) []const u8 {
    if (std.mem.eql(u8, cmd, "init")) return "Usage: tsfgc init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n";
    if (std.mem.eql(u8, cmd, "check")) return "Usage: tsfgc check <file.ts> [--entry <fn>] [--json] [--timings]\n";
    if (std.mem.eql(u8, cmd, "build")) return "Usage: tsfgc build [project-dir|tsfg.project.json] [--project <path>] [--out <dir>] [--cache <dir>] [--clean] [--aot] [--emit tbc,hot-dll|tbc,hot-so|...] [--mode exe|dll|so|hot-dll|hot-so|obj] [--target windows-x86_64-msvc|linux-x86_64-gnu] [--profile debug|release] [--strip-reflection] [--reflection full|stripped] [--watch] [--json-events] [--poll-ms N] [--max-events N] [--timings] [--report <path>]\n";
    if (std.mem.eql(u8, cmd, "run")) return "Usage: tsfgc run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--profile-trace <path>] [--breakpoint-pc N] [--json]\n";
    if (std.mem.eql(u8, cmd, "aot")) return "Usage: tsfgc aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu] [--entry <fn>] [--entries a,b] [--mode exe|dll|so|hot-dll|hot-so|obj] [--emit tbc,hot-dll|tbc,hot-so|...] [--out <path>] [--profile debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--isa x86-64-v2|avx2] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n  Modes: exe = standalone executable, dll/so = standalone private runtime library, hot-dll/hot-so = host-shared runtime module (exports tsfg_hot_bind_host_api), obj = unlinked object file\n";
    if (std.mem.eql(u8, cmd, "pkg")) return "Usage: tsfgc pkg <build|pack|verify|info> [target] [--out <path>] [--abi-hash <hash>] [--contract-set-id <id>]\n";
    if (std.mem.eql(u8, cmd, "bench")) return "Usage: tsfgc bench [filter|file.ts|dir] [--compiler-incremental] [--json] [--report <path>] [--iters N] [--warmup W]\n";
    if (std.mem.eql(u8, cmd, "trace")) return "Usage: tsfgc trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] --out <trace.json>\n";
    if (std.mem.eql(u8, cmd, "inspect")) return "Usage: tsfgc inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n";
    if (std.mem.eql(u8, cmd, "lsp")) return "Usage: tsfgc lsp  (JSON-RPC 2.0 Language Server over stdio)\n";
    if (std.mem.eql(u8, cmd, "dap")) return "Usage: tsfgc dap  (Debug Adapter Protocol server over stdio)\n";
    if (std.mem.eql(u8, cmd, "watch") or std.mem.eql(u8, cmd, "service")) return "Usage: tsfgc watch <file.ts> [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n";
    if (std.mem.eql(u8, cmd, "bindgen")) return "Usage: tsfgc bindgen --lang <c|cpp> --input <host.d.ts|host.ts> [--input <more.ts> ...] --output <out.h|out.hpp> [--namespace <ns>] [--prefix <pfx>] [--class <HostClass>] [--exports] [--exports-class <ExportsClass>] [--exports-prefix <pfx>]\n";
    if (std.mem.eql(u8, cmd, "audit")) return "Usage: tsfgc audit [--sdk <dir>] [--repo <dir>] [--binaries a,b] [--out-sbom <path>] [--max-glibc 2.36] [--skip-isa]\n";
    return HELP_TEXT;
}

/// Parse CLI arguments (excluding argv[0]). Allocations use `arena`.
pub fn parseArgs(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len == 0) {
        return .{ .help = .{ .text = HELP_TEXT, .exit_code = 2 } };
    }
    const sub = raw_args[0];
    if (std.mem.eql(u8, sub, "version") or std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-v")) {
        return .version;
    }
    if (std.mem.eql(u8, sub, "help") or isHelpFlag(sub)) {
        return .{ .help = .{ .text = HELP_TEXT, .exit_code = 0 } };
    }
    if (std.mem.eql(u8, sub, "lsp") or std.mem.eql(u8, sub, "dap")) {
        for (raw_args[1..]) |a| {
            if (isHelpFlag(a)) return .{ .help = .{ .text = subcommandHelp(sub), .exit_code = 0 } };
        }
        return if (std.mem.eql(u8, sub, "lsp")) .lsp else .dap;
    }
    if (std.mem.eql(u8, sub, "init")) return parseInit(arena, raw_args);
    if (std.mem.eql(u8, sub, "check")) return parseCheck(arena, raw_args);
    if (std.mem.eql(u8, sub, "build")) return parseBuild(arena, raw_args);
    if (std.mem.eql(u8, sub, "run")) return parseRun(arena, raw_args);
    if (std.mem.eql(u8, sub, "aot")) return parseAot(arena, raw_args);
    if (std.mem.eql(u8, sub, "pkg")) return parsePkg(arena, raw_args);
    if (std.mem.eql(u8, sub, "bench")) return parseBench(arena, raw_args);
    if (std.mem.eql(u8, sub, "trace")) return parseTrace(arena, raw_args);
    if (std.mem.eql(u8, sub, "inspect")) return parseInspect(arena, raw_args);
    if (std.mem.eql(u8, sub, "service") or std.mem.eql(u8, sub, "watch")) return parseWatch(arena, raw_args, std.mem.eql(u8, sub, "watch"));
    if (std.mem.eql(u8, sub, "bindgen")) return parseBindgen(arena, raw_args);
    if (std.mem.eql(u8, sub, "audit")) return parseAudit(arena, raw_args);

    if (!std.mem.startsWith(u8, sub, "-")) {
        return .{ .usage_error = try std.fmt.allocPrint(
            arena,
            "tsfgc usage: unknown command '{s}'. Available commands: init, check, build, run, aot, pkg, bench, trace, inspect, lsp, dap, watch, service, bindgen, audit, version, help",
            .{sub},
        ) };
    }
    return parseLegacy(arena, raw_args);
}

fn parseInit(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("init"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc init usage: target directory path required" };
    }
    var opts = InitOpts{ .target_dir = raw_args[1] };
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--template")) {
            switch (try requireVal(arena, "init", raw_args, i)) {
                .val => |v| {
                    opts.template = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--force")) {
            opts.force = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("init"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc init usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .init = opts };
}

fn parseCheck(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("check"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc check usage: .ts file path required" };
    }
    var opts = CheckOpts{ .ts_file = raw_args[1] };
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--entry")) {
            switch (try requireVal(arena, "check", raw_args, i)) {
                .val => |v| {
                    opts.entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("check"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc check usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .check = opts };
}

fn isValidAotModeToken(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "exe") or
        std.mem.eql(u8, tok, "dll") or
        std.mem.eql(u8, tok, "so") or
        std.mem.eql(u8, tok, "hot-dll") or
        std.mem.eql(u8, tok, "hot-so") or
        std.mem.eql(u8, tok, "obj");
}

const ParsedEmitSpec = struct {
    targets: []const []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    aot_mode: ?[]const u8,
};

fn parseEmitSpec(
    arena: std.mem.Allocator,
    cmd: []const u8,
    raw: []const u8,
) !union(enum) { ok: ParsedEmitSpec, err: []const u8 } {
    const toks = try splitCommaAlloc(arena, raw);
    if (toks.len == 0) {
        return .{ .err = try std.fmt.allocPrint(arena, "tsfgc {s} usage: --emit requires at least one target (tbc, tpkg, hot-dll, hot-so, dll, so, exe, obj)", .{cmd}) };
    }
    var emit_tbc = false;
    var emit_aot = false;
    var aot_mode: ?[]const u8 = null;
    for (toks) |tok| {
        if (std.mem.eql(u8, tok, "tbc") or std.mem.eql(u8, tok, "bytecode") or std.mem.eql(u8, tok, "tpkg")) {
            emit_tbc = true;
        } else if (isValidAotModeToken(tok)) {
            if (aot_mode != null and !std.mem.eql(u8, aot_mode.?, tok)) {
                return .{ .err = try std.fmt.allocPrint(arena, "tsfgc {s} usage: --emit cannot specify multiple AOT modes ('{s}' and '{s}')", .{ cmd, aot_mode.?, tok }) };
            }
            emit_aot = true;
            aot_mode = tok;
        } else {
            return .{ .err = try std.fmt.allocPrint(arena, "tsfgc {s} usage: unknown --emit target '{s}' (expected tbc, tpkg, hot-dll, hot-so, dll, so, exe, obj)", .{ cmd, tok }) };
        }
    }
    return .{ .ok = .{
        .targets = toks,
        .emit_tbc = emit_tbc,
        .emit_aot = emit_aot,
        .aot_mode = aot_mode,
    } };
}

fn parseBuild(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("build"), .exit_code = 0 } };
    var opts = BuildOpts{};
    var start_idx: usize = 1;
    if (raw_args.len >= 2 and !std.mem.startsWith(u8, raw_args[1], "-")) {
        if (std.mem.endsWith(u8, raw_args[1], ".json")) {
            opts.project_file = raw_args[1];
            opts.project_dir = std.fs.path.dirname(raw_args[1]) orelse ".";
        } else {
            opts.project_dir = raw_args[1];
        }
        start_idx = 2;
    }
    var i: usize = start_idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--clean")) {
            opts.clean = true;
        } else if (std.mem.eql(u8, a, "--aot")) {
            opts.emit_aot = true;
        } else if (std.mem.eql(u8, a, "--project")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    if (std.mem.endsWith(u8, v, ".json")) {
                        opts.project_file = v;
                        opts.project_dir = std.fs.path.dirname(v) orelse ".";
                    } else {
                        opts.project_dir = v;
                        opts.project_file = null;
                    }
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--emit") or std.mem.startsWith(u8, a, "--emit=")) {
            const raw_emit: []const u8 = if (std.mem.startsWith(u8, a, "--emit="))
                a[7..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            switch (try parseEmitSpec(arena, "build", raw_emit)) {
                .ok => |sp| {
                    opts.emit_targets = sp.targets;
                    opts.emit_tbc = sp.emit_tbc;
                    if (sp.emit_aot) {
                        opts.emit_aot = true;
                        if (sp.aot_mode) |m| opts.aot_mode = m;
                    }
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--target")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.target = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--watch")) {
            opts.watch = true;
        } else if (std.mem.eql(u8, a, "--json-events")) {
            opts.json_events = true;
        } else if (std.mem.eql(u8, a, "--poll-ms")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    const ms = std.fmt.parseInt(u64, v, 10) catch 0;
                    if (ms == 0) return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc build usage: invalid --poll-ms '{s}' (expected positive integer)", .{v}) };
                    opts.poll_ms = ms;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--max-events")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    const n = std.fmt.parseInt(usize, v, 10) catch 0;
                    if (n == 0) return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc build usage: invalid --max-events '{s}' (expected positive integer)", .{v}) };
                    opts.max_events = n;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--strip-reflection")) {
            opts.strip_reflection = true;
            opts.reflection_mode = "stripped";
        } else if (std.mem.eql(u8, a, "--reflection")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |m| {
                    if (!std.mem.eql(u8, m, "full") and !std.mem.eql(u8, m, "stripped")) {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc build usage: invalid --reflection '{s}' (expected 'full' or 'stripped')", .{m}) };
                    }
                    opts.reflection_mode = m;
                    opts.strip_reflection = std.mem.eql(u8, m, "stripped");
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.out_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--cache")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.cache_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--profile")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.profile = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--mode")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.aot_mode = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--report")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.report_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fast-dev") or std.mem.eql(u8, a, "--fast-link")) {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc build: {s} is forbidden in release/project packaging builds", .{a}) };
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("build"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc build usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .build = opts };
}

fn parseRun(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("run"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc run usage: .ts or .tbc file path required" };
    }
    var opts = RunOpts{ .input_file = raw_args[1] };
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--entry")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--args")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.args = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fuel")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.fuel = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc run usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--unfused")) {
            opts.unfused = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--profile-trace")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.profile_trace = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--breakpoint-pc")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.breakpoint_pc = std.fmt.parseInt(u32, v, 10) catch {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc run usage: invalid --breakpoint-pc value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("run"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc run usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .run = opts };
}

fn parseAot(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("aot"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc aot usage: .ts file path required" };
    }
    var opts = AotOpts{ .ts_file = raw_args[1] };
    var explicit_profile = false;
    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--target")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.target = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--entry")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--entries")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.entries = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--mode")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.mode = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--emit") or std.mem.startsWith(u8, a, "--emit=")) {
            const raw_emit: []const u8 = if (std.mem.startsWith(u8, a, "--emit="))
                a[7..]
            else switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            switch (try parseEmitSpec(arena, "aot", raw_emit)) {
                .ok => |sp| {
                    opts.emit_targets = sp.targets;
                    opts.emit_tbc = sp.emit_tbc;
                    if (sp.aot_mode) |m| opts.mode = m;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--profile")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.profile = v;
                    explicit_profile = true;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--isa")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.isa = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fast-dev")) {
            opts.fast_dev = true;
        } else if (std.mem.eql(u8, a, "--emit-only-fn-ids")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.emit_only_fn_ids = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--emit-only-fn-ids=")) {
            opts.emit_only_fn_ids = try splitCommaAlloc(arena, a[19..]);
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (std.mem.eql(u8, a, "--report")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.report_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--args")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.args = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fuel")) {
            switch (try requireVal(arena, "aot", raw_args, i)) {
                .val => |v| {
                    opts.fuel = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc aot usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--run")) {
            opts.run = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("aot"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc aot usage: unknown option '{s}'", .{a}) };
        }
    }
    if (opts.fast_dev) {
        if (explicit_profile and std.mem.eql(u8, opts.profile, "release")) {
            return .{ .usage_error = "tsfgc aot: --fast-dev cannot be combined with --profile release" };
        }
        if (!explicit_profile) opts.profile = "debug";
    }
    return .{ .aot = opts };
}

fn parsePkg(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("pkg"), .exit_code = 0 } };
    var opts = PkgOpts{};
    var idx: usize = 1;
    if (idx < raw_args.len and !std.mem.startsWith(u8, raw_args[idx], "-")) {
        const act = raw_args[idx];
        if (std.mem.eql(u8, act, "build")) {
            opts.action = .build;
            idx += 1;
        } else if (std.mem.eql(u8, act, "pack")) {
            opts.action = .pack;
            idx += 1;
        } else if (std.mem.eql(u8, act, "verify")) {
            opts.action = .verify;
            idx += 1;
        } else if (std.mem.eql(u8, act, "info")) {
            opts.action = .info;
            idx += 1;
        } else {
            opts.target = act;
            idx += 1;
        }
    }
    if (idx < raw_args.len and !std.mem.startsWith(u8, raw_args[idx], "-")) {
        opts.target = raw_args[idx];
        idx += 1;
    }
    var i = idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--out")) {
            switch (try requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--abi-hash")) {
            switch (try requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.abi_hash = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--contract-set-id")) {
            switch (try requireVal(arena, "pkg", raw_args, i)) {
                .val => |v| {
                    opts.contract_set_id = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--clean")) {
            opts.clean = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("pkg"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc pkg usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .pkg = opts };
}

fn parseBench(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("bench"), .exit_code = 0 } };
    var opts = BenchOpts{};
    var start_idx: usize = 1;
    if (raw_args.len >= 2 and !std.mem.startsWith(u8, raw_args[1], "-")) {
        opts.filter = raw_args[1];
        start_idx = 2;
    }
    var i: usize = start_idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--compiler-incremental")) {
            opts.compiler_incremental = true;
        } else if (std.mem.eql(u8, a, "--report")) {
            switch (try requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    opts.report_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--iters")) {
            switch (try requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    const n = std.fmt.parseInt(usize, v, 10) catch 0;
                    if (n < 1) return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc bench usage: invalid --iters value '{s}' (expected positive integer)", .{v}) };
                    opts.iters = n;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--warmup")) {
            switch (try requireVal(arena, "bench", raw_args, i)) {
                .val => |v| {
                    opts.warmup = std.fmt.parseInt(usize, v, 10) catch {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc bench usage: invalid --warmup value '{s}' (expected non-negative integer)", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("bench"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc bench usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .bench = opts };
}

fn parseTrace(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("trace"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc trace usage: .ts entry file path required" };
    }
    var tier: []const u8 = "vm";
    var entry: []const u8 = "main";
    var args_list: []const []const u8 = &.{};
    var fuel: ?u64 = null;
    var out_path: ?[]const u8 = null;
    var include_gpu = false;

    var i: usize = 2;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--tier")) {
            switch (try requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    if (!std.mem.eql(u8, v, "vm") and !std.mem.eql(u8, v, "aot")) {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc trace usage: invalid --tier '{s}' (expected 'vm' or 'aot')", .{v}) };
                    }
                    tier = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--entry")) {
            switch (try requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    entry = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--args")) {
            switch (try requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    args_list = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fuel")) {
            switch (try requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    fuel = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc trace usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out")) {
            switch (try requireVal(arena, "trace", raw_args, i)) {
                .val => |v| {
                    out_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--gpu")) {
            include_gpu = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("trace"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc trace usage: unknown option '{s}'", .{a}) };
        }
    }
    const final_out = out_path orelse return .{ .usage_error = "tsfgc trace usage: --out <trace.json> is required" };
    return .{ .trace = .{
        .ts_file = raw_args[1],
        .tier = tier,
        .entry = entry,
        .args = args_list,
        .fuel = fuel,
        .out_path = final_out,
        .include_gpu = include_gpu,
    } };
}

fn parseInspect(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) return .{ .help = .{ .text = subcommandHelp("inspect"), .exit_code = 0 } };
    if (raw_args.len < 2 or std.mem.startsWith(u8, raw_args[1], "-")) {
        return .{ .usage_error = "tsfgc inspect usage: artifact file path required" };
    }
    if (raw_args.len > 2) {
        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc inspect usage: unexpected argument '{s}'", .{raw_args[2]}) };
    }
    return .{ .inspect = raw_args[1] };
}

fn parseWatch(arena: std.mem.Allocator, raw_args: []const []const u8, is_watch_alias: bool) !Command {
    const cmd_name = if (is_watch_alias) "watch" else "service";
    var opts = WatchOpts{ .tier = if (is_watch_alias) "three_phase" else "bytecode" };
    var start_idx: usize = 1;
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = subcommandHelp(cmd_name), .exit_code = 0 } };
    }
    if (is_watch_alias and raw_args.len >= 2 and !std.mem.startsWith(u8, raw_args[1], "-")) {
        opts.watch_file = raw_args[1];
        start_idx = 2;
    }
    var i: usize = start_idx;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--watch")) {
            switch (try requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.watch_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tier")) {
            switch (try requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tier = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tweak-file")) {
            switch (try requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tweak_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--tmeta")) {
            switch (try requireVal(arena, cmd_name, raw_args, i)) {
                .val => |v| {
                    opts.tmeta_file = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--fast-link")) {
            opts.fast_link = true;
        } else if (std.mem.eql(u8, a, "--timings")) {
            opts.timings = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp(cmd_name), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc {s} usage: unknown option '{s}'", .{ cmd_name, a }) };
        }
    }
    return .{ .service = opts };
}

fn parseBindgen(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    if (raw_args.len >= 2 and isHelpFlag(raw_args[1])) {
        return .{ .help = .{ .text = subcommandHelp("bindgen"), .exit_code = 0 } };
    }
    var lang: ?[]const u8 = null;
    var input_path: ?[]const u8 = null;
    var extra_inputs: std.ArrayListUnmanaged([]const u8) = .empty;
    var output_path: ?[]const u8 = null;
    var namespace: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    var class_name: ?[]const u8 = null;
    var exports = false;
    var exports_class: ?[]const u8 = null;
    var exports_prefix: ?[]const u8 = null;

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--lang")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    if (!std.mem.eql(u8, v, "c") and !std.mem.eql(u8, v, "cpp")) {
                        return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc bindgen usage: invalid --lang '{s}' (expected 'c' or 'cpp')", .{v}) };
                    }
                    lang = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--input")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    if (input_path == null) {
                        input_path = v;
                    } else {
                        try extra_inputs.append(arena, v);
                    }
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--output") or std.mem.eql(u8, a, "--out")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    output_path = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--namespace")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    namespace = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--prefix")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    prefix = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--class")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    class_name = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--exports")) {
            exports = true;
        } else if (std.mem.eql(u8, a, "--exports-class")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    exports = true;
                    exports_class = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--exports-prefix")) {
            switch (try requireVal(arena, "bindgen", raw_args, i)) {
                .val => |v| {
                    exports = true;
                    exports_prefix = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("bindgen"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc bindgen usage: unknown option '{s}'", .{a}) };
        }
    }

    const final_lang = lang orelse return .{ .usage_error = "tsfgc bindgen usage: --lang <c|cpp> is required" };
    const final_input = input_path orelse return .{ .usage_error = "tsfgc bindgen usage: --input <host.d.ts|host.ts> is required" };
    const final_output = output_path orelse return .{ .usage_error = "tsfgc bindgen usage: --output <out.h|out.hpp> is required" };
    return .{ .bindgen = .{
        .lang = final_lang,
        .input_path = final_input,
        .extra_inputs = try extra_inputs.toOwnedSlice(arena),
        .output_path = final_output,
        .namespace = namespace,
        .prefix = prefix,
        .class_name = class_name,
        .exports = exports,
        .exports_class = exports_class,
        .exports_prefix = exports_prefix,
    } };
}

fn parseAudit(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    var opts = AuditOpts{};
    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        const a = raw_args[i];
        if (std.mem.eql(u8, a, "--sdk")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.sdk_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--aot-toolchain")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.aot_toolchain_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--repo")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.repo_dir = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--binaries")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.binaries = try splitCommaAlloc(arena, v);
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--out-sbom")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.out_sbom = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--max-glibc")) {
            switch (try requireVal(arena, "audit", raw_args, i)) {
                .val => |v| {
                    opts.max_glibc = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--skip-isa")) {
            opts.skip_isa = true;
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("audit"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc audit usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .audit = opts };
}

fn parseLegacy(arena: std.mem.Allocator, raw_args: []const []const u8) !Command {
    var ts_file: ?[]const u8 = null;
    var emit: []const u8 = "r05-run";
    var entry: []const u8 = "main";
    var args_list: []const []const u8 = &.{};
    var fuel: ?u64 = null;
    var unfused = false;
    var out_path: ?[]const u8 = null;
    var profile: []const u8 = "release";
    var optimize = false;
    var frontend: ?[]const u8 = null;
    var core: ?[]const u8 = null;
    var vm_opt: ?[]const u8 = null;

    var seen = std.StringHashMap(void).init(arena);
    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        const opt = raw_args[i];
        if (seen.contains(opt)) return .{ .usage_error = "tsfgc usage: invalid or duplicate option" };
        if (std.mem.eql(u8, opt, "--unfused")) {
            try seen.put(opt, {});
            unfused = true;
            continue;
        }
        if (std.mem.eql(u8, opt, "--optimize")) {
            try seen.put(opt, {});
            optimize = true;
            continue;
        }
        const is_val_opt = std.mem.eql(u8, opt, "--ts") or std.mem.eql(u8, opt, "--emit") or
            std.mem.eql(u8, opt, "--entry") or std.mem.eql(u8, opt, "--args") or
            std.mem.eql(u8, opt, "--fuel") or std.mem.eql(u8, opt, "--out") or
            std.mem.eql(u8, opt, "--profile") or std.mem.eql(u8, opt, "--frontend") or
            std.mem.eql(u8, opt, "--core") or std.mem.eql(u8, opt, "--vm");
        if (!is_val_opt) return .{ .usage_error = "tsfgc usage: invalid or duplicate option" };
        try seen.put(opt, {});
        if (i + 1 >= raw_args.len or std.mem.startsWith(u8, raw_args[i + 1], "--")) {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "tsfgc usage: {s} requires a value", .{opt}) };
        }
        i += 1;
        const val = raw_args[i];
        if (std.mem.eql(u8, opt, "--ts")) ts_file = val else if (std.mem.eql(u8, opt, "--emit")) emit = val else if (std.mem.eql(u8, opt, "--entry")) entry = val else if (std.mem.eql(u8, opt, "--args")) args_list = try splitCommaAlloc(arena, val) else if (std.mem.eql(u8, opt, "--fuel")) {
            fuel = std.fmt.parseInt(u64, val, 10) catch return .{ .usage_error = "tsfgc usage: invalid --fuel value" };
        } else if (std.mem.eql(u8, opt, "--out")) out_path = val else if (std.mem.eql(u8, opt, "--profile")) profile = val else if (std.mem.eql(u8, opt, "--frontend")) frontend = val else if (std.mem.eql(u8, opt, "--core")) core = val else if (std.mem.eql(u8, opt, "--vm")) vm_opt = val;
    }
    const ts = ts_file orelse return .{ .usage_error = "tsfgc usage: --ts <file.ts> or a subcommand (init, check, build, run, aot, pkg, bench, trace, inspect, lsp, dap, watch, service, bindgen, audit, version, help) is required" };
    return .{ .legacy = .{
        .ts_file = ts,
        .emit = emit,
        .entry = entry,
        .args = args_list,
        .fuel = fuel,
        .unfused = unfused,
        .out_path = out_path,
        .profile = profile,
        .optimize = optimize,
        .frontend = frontend,
        .core = core,
        .vm = vm_opt,
    } };
}
