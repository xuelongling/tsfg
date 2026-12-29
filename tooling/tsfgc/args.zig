// SPDX-License-Identifier: MIT
//! Complete CLI Argument Parser & Usage Definitions for `tsfgc` (100% compatible with
//! `tooling/cli/args.mjs` plus native `check`, `pkg`, `watch`, `audit`, and `--compiler-incremental`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const subcmds = @import("args-subcommands.zig");
const aot_profile = @import("aot-profile.zig");

pub const HELP_TEXT =
    "Usage: tsfgc <command> [options]\n" ++
    "  init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n" ++
    "  check <file.ts> [--entry <fn>] [--json] [--timings]\n" ++
    "  build [project-dir|tsfg.project.json] [--project <path>] [--out <dir>] [--cache <dir>] [--clean] [--aot] [--emit tbc,hot-dll|tbc,hot-so|tbc,hot-dylib|tbc,wasm|tbc,static-obj|...] [--mode exe|dll|so|dylib|hot-dll|hot-so|hot-dylib|wasm|hot-wasm|obj|static-obj] [--target windows-x86_64-msvc|linux-x86_64-gnu|linux-aarch64-gnu|linux-aarch64-musl|ohos-arm64|macos-arm64|android-arm64|ios-arm64|ios-arm64-sim|wasm32-web] [--web-threading auto|single|shared] [--profile dev-hotreload|release-patchable|release-lto|debug|release] [--strip-reflection] [--reflection full|stripped] [--watch] [--json-events] [--poll-ms N] [--max-events N] [--timings] [--report <path>]\n" ++
    "  run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--hybrid-aot] [--hybrid-base <base.tbc>] [--hybrid-tmeta <file.tmeta>] [--hybrid-lib <lib.dll|.so>] [--profile-trace <path>] [--trace-perfetto <out.json>] [--collect-profile <path.tprof>] [--emit-profile <path.tprof>] [--pgo-profile <path.tprof>] [--breakpoint-pc N] [--json]\n" ++
    "  optimize-tbc <in.tbc> --profile <in.tprof> -o <out.tbc> [--allow-stale-profile] [--min-hot-count N] [--no-inline] [--no-macros] [--no-reg-compact] [--json]\n" ++
    "  aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu|linux-aarch64-gnu|linux-aarch64-musl|ohos-arm64|macos-arm64|android-arm64|ios-arm64|ios-arm64-sim|wasm32-web] [--web-threading auto|single|shared] [--entry <fn>] [--entries a,b] [--mode exe|dll|so|dylib|hot-dll|hot-so|hot-dylib|wasm|hot-wasm|obj|static-obj] [--static-module <slug>] [--emit tbc,hot-dll|tbc,hot-so|tbc,hot-dylib|tbc,wasm|tbc,static-obj|...] [--out <path>] [--profile dev-hotreload|release-patchable|release-lto|debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--isa x86-64-v2|avx2|simd128|neon|arm64-neon] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n" ++
    "    AOT modes: exe (standalone binary), dll/so/dylib (standalone private runtime), hot-dll/hot-so/hot-dylib (shared host TsfgEngineHandle via tsfg_hot_bind_host_api), wasm (wasm32-web main module), hot-wasm (wasm32-web dylink.0 side module), obj (unlinked object), static-obj (symbol-isolated static AOT object; required on ios-arm64/ios-arm64-sim)\n" ++
    "  pkg <build|pack|verify|info> [target] [--target <target-triple>] [--out <path>] [--abi-hash <hash>] [--contract-set-id <id>]\n" ++
    "  keygen --out-priv <priv.key> --out-pub <pub.key> [--seed <hex64>] [--json]\n" ++
    "  pack-patch --tbc <patch.tbc> --signing-key <priv.key> [--base-tmeta <shipped.tmeta>] [--base-hash <hex64>] [--epoch N] [--slot-map <map>] [--platform pc|android|ios|console] -o <patch.tpak> [--json]\n" ++
    "  verify-patch <patch.tpak> --public-key <pub.key> [--min-epoch N] [--base-hash <hex64>] [--json]\n" ++
    "  bench [filter|file.ts|dir] [--compiler-incremental] [--json] [--report <path>] [--iters N] [--warmup W]\n" ++
    "  trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] [--out <trace.json>] [--trace-perfetto <out.json>]\n" ++
    "  replay-diff <traceA> <traceB> [--json]\n" ++
    "  inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n" ++
    "  lsp              Start native JSON-RPC 2.0 tsfg-frontend --lsp over stdio\n" ++
    "  dap              Start native Debug Adapter Protocol server over stdio\n" ++
    "  watch <file.ts> [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n" ++
    "  service [--watch <file.ts>] [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n" ++
    "  bindgen --lang <c|cpp|zig|rust> --input <host.d.ts|host.ts|spec.tmeta|spec.tsfgabi> [--input <more> ...] --output <out> [--namespace <ns>] [--prefix <pfx>] [--class <HostClass>] [--exports] [--exports-class <ExportsClass>] [--exports-prefix <pfx>] [--compartment]\n" ++
    "  test [path] [--dual-tier] [--seed <u64>] [--runs <u32>|--fuzz-runs <u32>] [--filter <substr>] [--json]\n" ++
    "  audit [--sdk <dir>] [--aot-toolchain <dir>] [--repo <dir>] [--binaries a,b] [--out-sbom <path>] [--max-glibc 2.36] [--require-16kb-align] [--expect-macho-platform macos|ios|ios-sim] [--skip-isa]\n" ++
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
    aot_mode_explicit: bool = false,
    target: []const u8 = rt.platform.TARGET_NAME,
    web_threading: []const u8 = "auto",
    profile: []const u8 = "release",
    profile_explicit: bool = false,
    strip_reflection: bool = false,
    reflection_mode: ?[]const u8 = null,
    gpu_targets: ?[]const u8 = null,
    timings: bool = false,
    report_path: ?[]const u8 = null,
    watch: bool = false,
    watch_epoch: u64 = 0,
    json_events: bool = false,
    poll_ms: u64 = 75,
    debounce_ms: u64 = 80,
    max_events: ?usize = null,
};

pub const RunOpts = struct {
    input_file: []const u8,
    entry: []const u8 = "main",
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
    unfused: bool = false,
    hybrid_aot: bool = false,
    hybrid_base: ?[]const u8 = null,
    hybrid_tmeta: ?[]const u8 = null,
    hybrid_lib: ?[]const u8 = null,
    profile_trace: ?[]const u8 = null,
    trace_perfetto: ?[]const u8 = null,
    emit_profile: ?[]const u8 = null,
    pgo_profile: ?[]const u8 = null,
    emit_opt_goals: ?[]const u8 = null,
    breakpoint_pc: ?u32 = null,
    json: bool = true,
    timings: bool = false,
};

pub const OptimizeTbcOpts = struct {
    input_tbc: []const u8,
    profile_path: []const u8,
    out_path: []const u8,
    allow_stale_profile: bool = false,
    min_hot_count: u64 = 4,
    no_inline: bool = false,
    no_macros: bool = false,
    no_reg_compact: bool = false,
    json: bool = false,
};

pub const AotOpts = struct {
    ts_file: []const u8,
    target: []const u8 = rt.platform.TARGET_NAME,
    web_threading: []const u8 = "auto",
    entry: []const u8 = "main",
    entries: []const []const u8 = &.{},
    mode: []const u8 = "exe",
    static_module: ?[]const u8 = null,
    emit_tbc: bool = false,
    emit_targets: []const []const u8 = &.{},
    out_path: ?[]const u8 = null,
    profile: []const u8 = "release",
    profile_explicit: bool = false,
    fast_dev: bool = false,
    emit_only_fn_ids: []const []const u8 = &.{},
    isa: ?[]const u8 = null,
    timings: bool = false,
    report_path: ?[]const u8 = null,
    emit_opt_goals: ?[]const u8 = null,
    gpu_targets: ?[]const u8 = null,
    run: bool = false,
    args: []const []const u8 = &.{},
    fuel: ?u64 = null,
};

pub const PkgAction = enum { build, pack, verify, info };

pub const PkgOpts = struct {
    action: PkgAction = .build,
    target: []const u8 = ".",
    build_target: []const u8 = rt.platform.TARGET_NAME,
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
    out_path: ?[]const u8 = null,
    trace_perfetto: ?[]const u8 = null,
    include_gpu: bool = false,
};

pub const ReplayDiffOpts = struct {
    trace_a: []const u8,
    trace_b: []const u8,
    json: bool = false,
};

pub const WatchOpts = struct {
    watch_file: ?[]const u8 = null,
    tier: []const u8 = "bytecode",
    tweak_file: ?[]const u8 = null,
    tmeta_file: ?[]const u8 = null,
    fast_link: bool = false,
    timings: bool = false,
    debounce_ms: u64 = 80,
    allow_schema_migration: bool = false,
};

pub const AuditOpts = struct {
    sdk_dir: ?[]const u8 = null,
    aot_toolchain_dir: ?[]const u8 = null,
    repo_dir: ?[]const u8 = null,
    binaries: []const []const u8 = &.{},
    out_sbom: ?[]const u8 = null,
    max_glibc: []const u8 = "2.36",
    require_16kb_align: bool = false,
    expect_macho_platform: ?[]const u8 = null,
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
    compartment: bool = false,
};

pub const TestOpts = struct {
    path: []const u8 = ".",
    dual_tier: bool = false,
    seed: ?u64 = null,
    runs: ?u32 = null,
    filter: ?[]const u8 = null,
    json: bool = false,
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

pub const TpakCliOpts = struct {
    subcmd: []const u8,
    raw_args: []const []const u8,
};

pub const Command = union(enum) {
    version,
    help: struct { text: []const u8, exit_code: u8 },
    init: InitOpts,
    check: CheckOpts,
    build: BuildOpts,
    run: RunOpts,
    optimize_tbc: OptimizeTbcOpts,
    tpak_cli: TpakCliOpts,
    aot: AotOpts,
    pkg: PkgOpts,
    bench: BenchOpts,
    trace: TraceOpts,
    replay_diff: ReplayDiffOpts,
    inspect: []const u8,
    lsp,
    dap,
    service: WatchOpts,
    bindgen: BindgenOpts,
    @"test": TestOpts,
    audit: AuditOpts,
    legacy: LegacyOpts,
    usage_error: []const u8,
};

pub fn splitCommaAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t");
        if (trimmed.len > 0) try list.append(allocator, trimmed);
    }
    return list.toOwnedSlice(allocator);
}

pub fn requireVal(allocator: std.mem.Allocator, cmd: []const u8, argv: []const []const u8, idx: usize) !union(enum) { val: []const u8, err: []const u8 } {
    const flag = argv[idx];
    if (idx + 1 >= argv.len or std.mem.startsWith(u8, argv[idx + 1], "--")) {
        return .{ .err = try allocator.print("tsfgc {s} usage: option '{s}' requires a value", .{ cmd, flag }) };
    }
    return .{ .val = argv[idx + 1] };
}

pub fn isHelpFlag(s: []const u8) bool {
    return std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h");
}

pub fn subcommandHelp(cmd: []const u8) []const u8 {
    if (std.mem.eql(u8, cmd, "init")) return "Usage: tsfgc init <target-dir> [--template minimal|ecs-game|c-host] [--force]\n";
    if (std.mem.eql(u8, cmd, "check")) return "Usage: tsfgc check <file.ts> [--entry <fn>] [--json] [--timings]\n";
    if (std.mem.eql(u8, cmd, "build")) return "Usage: tsfgc build [project-dir|tsfg.project.json] [--project <path>] [--out <dir>] [--cache <dir>] [--clean] [--aot] [--emit tbc,hot-dll|tbc,hot-so|tbc,hot-dylib|tbc,wasm|tbc,static-obj|...] [--mode exe|dll|so|dylib|hot-dll|hot-so|hot-dylib|wasm|hot-wasm|obj|static-obj] [--target windows-x86_64-msvc|linux-x86_64-gnu|linux-aarch64-gnu|macos-arm64|android-arm64|ios-arm64|ios-arm64-sim|wasm32-web] [--web-threading auto|single|shared] [--profile dev-hotreload|release-patchable|release-lto|debug|release] [--strip-reflection] [--reflection full|stripped] [--watch] [--json-events] [--poll-ms N] [--max-events N] [--timings] [--report <path>]\n";
    if (std.mem.eql(u8, cmd, "run")) return "Usage: tsfgc run <file.ts|file.tbc> [--entry <fn>] [--args a,b] [--fuel N] [--unfused] [--hybrid-aot] [--hybrid-base <base.tbc>] [--hybrid-tmeta <file.tmeta>] [--hybrid-lib <lib.dll|.so>] [--profile-trace <path>] [--trace-perfetto <out.json>] [--collect-profile <path.tprof>] [--emit-profile <path.tprof>] [--pgo-profile <path.tprof>] [--breakpoint-pc N] [--json]\n";
    if (std.mem.eql(u8, cmd, "optimize-tbc") or std.mem.eql(u8, cmd, "optimize-bytecode")) return "Usage: tsfgc optimize-tbc <in.tbc> --profile <in.tprof> -o <out.tbc> [--allow-stale-profile] [--min-hot-count N] [--no-inline] [--no-macros] [--no-reg-compact] [--json]\n";
    if (std.mem.eql(u8, cmd, "aot")) return "Usage: tsfgc aot <file.ts> [--target windows-x86_64-msvc|linux-x86_64-gnu|linux-aarch64-gnu|macos-arm64|android-arm64|ios-arm64|ios-arm64-sim|wasm32-web] [--web-threading auto|single|shared] [--entry <fn>] [--entries a,b] [--mode exe|dll|so|dylib|hot-dll|hot-so|hot-dylib|wasm|hot-wasm|obj|static-obj] [--static-module <slug>] [--emit tbc,hot-dll|tbc,hot-so|tbc,hot-dylib|tbc,wasm|tbc,static-obj|...] [--out <path>] [--profile dev-hotreload|release-patchable|release-lto|debug|release] [--fast-dev] [--emit-only-fn-ids a,b] [--isa x86-64-v2|avx2|simd128|neon|arm64-neon] [--timings] [--report <path>] [--run] [--args a,b] [--fuel N]\n  Modes: exe = standalone executable, dll/so/dylib = standalone private runtime library, hot-dll/hot-so/hot-dylib = host-shared runtime module (exports tsfg_hot_bind_host_api), wasm = wasm32-web main module, hot-wasm = wasm32-web dylink.0 side module, obj = unlinked object file, static-obj = symbol-isolated static AOT object (exports tsfg_static_module_<slug>_desc; required on ios-arm64/ios-arm64-sim)\n";
    if (std.mem.eql(u8, cmd, "pkg")) return "Usage: tsfgc pkg <build|pack|verify|info> [target] [--target <target-triple>] [--out <path>] [--abi-hash <hash>] [--contract-set-id <id>]\n";
    if (std.mem.eql(u8, cmd, "bench")) return "Usage: tsfgc bench [filter|file.ts|dir] [--compiler-incremental] [--json] [--report <path>] [--iters N] [--warmup W]\n";
    if (std.mem.eql(u8, cmd, "trace")) return "Usage: tsfgc trace <entry.ts> [--tier vm|aot] [--entry <fn>] [--args a,b] [--fuel N] [--gpu] [--out <trace.json>] [--trace-perfetto <out.json>]\n";
    if (std.mem.eql(u8, cmd, "replay-diff")) return "Usage: tsfgc replay-diff <traceA> <traceB> [--json]\n";
    if (std.mem.eql(u8, cmd, "inspect")) return "Usage: tsfgc inspect <artifact.tbc|.tmeta|.tsfgabi|.tpkg|.d.ts>\n";
    if (std.mem.eql(u8, cmd, "lsp")) return "Usage: tsfgc lsp  (JSON-RPC 2.0 Language Server over stdio)\n";
    if (std.mem.eql(u8, cmd, "dap")) return "Usage: tsfgc dap  (Debug Adapter Protocol server over stdio)\n";
    if (std.mem.eql(u8, cmd, "watch") or std.mem.eql(u8, cmd, "service")) return "Usage: tsfgc watch <file.ts> [--tier bytecode|native|three_phase] [--fast-link] [--timings] [--tweak-file <params.json>] [--tmeta <file.tmeta>]\n";
    if (std.mem.eql(u8, cmd, "bindgen")) return "Usage: tsfgc bindgen --lang <c|cpp|zig|rust> --input <host.d.ts|host.ts|spec.tmeta|spec.tsfgabi> [--input <more> ...] --output <out> [--namespace <ns>] [--prefix <pfx>] [--class <HostClass>] [--exports] [--exports-class <ExportsClass>] [--exports-prefix <pfx>] [--compartment]\n";
    if (std.mem.eql(u8, cmd, "test")) return "Usage: tsfgc test [path] [--dual-tier] [--seed <u64>] [--runs <u32>|--fuzz-runs <u32>] [--filter <substr>] [--json]\n";
    if (std.mem.eql(u8, cmd, "audit")) return "Usage: tsfgc audit [--sdk <dir>] [--aot-toolchain <dir>] [--repo <dir>] [--binaries a,b] [--out-sbom <path>] [--max-glibc 2.36] [--require-16kb-align] [--expect-macho-platform macos|ios|ios-sim] [--skip-isa]\n";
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
    if (std.mem.eql(u8, sub, "optimize-tbc") or std.mem.eql(u8, sub, "optimize-bytecode")) return subcmds.parseOptimizeTbc(arena, raw_args);
    if (std.mem.eql(u8, sub, "keygen") or std.mem.eql(u8, sub, "pack-patch") or std.mem.eql(u8, sub, "verify-patch") or std.mem.eql(u8, sub, "tpak")) {
        return .{ .tpak_cli = .{ .subcmd = sub, .raw_args = raw_args[1..] } };
    }
    if (std.mem.eql(u8, sub, "aot")) return subcmds.parseAot(arena, raw_args);
    if (std.mem.eql(u8, sub, "pkg")) return subcmds.parsePkg(arena, raw_args);
    if (std.mem.eql(u8, sub, "bench")) return subcmds.parseBench(arena, raw_args);
    if (std.mem.eql(u8, sub, "trace")) return subcmds.parseTrace(arena, raw_args);
    if (std.mem.eql(u8, sub, "replay-diff")) return subcmds.parseReplayDiff(arena, raw_args);
    if (std.mem.eql(u8, sub, "inspect")) return subcmds.parseInspect(arena, raw_args);
    if (std.mem.eql(u8, sub, "service") or std.mem.eql(u8, sub, "watch")) return subcmds.parseWatch(arena, raw_args, std.mem.eql(u8, sub, "watch"));
    if (std.mem.eql(u8, sub, "bindgen")) return subcmds.parseBindgen(arena, raw_args);
    if (std.mem.eql(u8, sub, "test")) return subcmds.parseTest(arena, raw_args);
    if (std.mem.eql(u8, sub, "audit")) return subcmds.parseAudit(arena, raw_args);

    if (!std.mem.startsWith(u8, sub, "-")) {
        return .{ .usage_error = try arena.print(
            "tsfgc usage: unknown command '{s}'. Available commands: init, check, build, run, test, optimize-tbc, keygen, pack-patch, verify-patch, aot, pkg, bench, trace, replay-diff, inspect, lsp, dap, watch, service, bindgen, audit, version, help",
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
            return .{ .usage_error = try arena.print("tsfgc init usage: unknown option '{s}'", .{a}) };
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
            return .{ .usage_error = try arena.print("tsfgc check usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .check = opts };
}

fn isDigitsOnly(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isVersionTag(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return false;
    var prev_dot = false;
    for (s) |c| {
        if (std.ascii.isDigit(c)) {
            prev_dot = false;
        } else if (c == '.' and !prev_dot) {
            prev_dot = true;
        } else {
            return false;
        }
    }
    return !prev_dot;
}

pub fn normalizeTargetName(raw: []const u8) ?[]const u8 {
    const tok = std.mem.trim(u8, raw, " \t\r\n");
    if (tok.len == 0) return null;

    if (std.mem.eql(u8, tok, "windows-x86_64-msvc") or
        std.mem.eql(u8, tok, "windows-x64") or
        std.mem.eql(u8, tok, "x86_64-pc-windows-msvc") or
        std.mem.eql(u8, tok, "x86_64-windows-msvc"))
    {
        return "windows-x86_64-msvc";
    }
    if (std.mem.eql(u8, tok, "linux-x86_64-gnu") or
        std.mem.eql(u8, tok, "linux-x64") or
        std.mem.eql(u8, tok, "x86_64-unknown-linux-gnu") or
        std.mem.eql(u8, tok, "x86_64-linux-gnu"))
    {
        return "linux-x86_64-gnu";
    }
    if (std.mem.eql(u8, tok, "linux-aarch64-gnu") or
        std.mem.eql(u8, tok, "linux-arm64") or
        std.mem.eql(u8, tok, "aarch64-unknown-linux-gnu") or
        std.mem.eql(u8, tok, "aarch64-linux-gnu"))
    {
        return "linux-aarch64-gnu";
    }
    if (std.mem.eql(u8, tok, "linux-aarch64-musl") or
        std.mem.eql(u8, tok, "linux-arm64-musl") or
        std.mem.eql(u8, tok, "aarch64-unknown-linux-musl") or
        std.mem.eql(u8, tok, "aarch64-linux-musl"))
    {
        return "linux-aarch64-musl";
    }
    if (std.mem.eql(u8, tok, "ohos-arm64") or
        std.mem.eql(u8, tok, "aarch64-linux-ohos") or
        std.mem.eql(u8, tok, "aarch64-unknown-linux-ohos"))
    {
        return "ohos-arm64";
    }
    if (std.mem.eql(u8, tok, "macos-arm64") or
        std.mem.eql(u8, tok, "aarch64-macos") or
        std.mem.eql(u8, tok, "aarch64-apple-darwin") or
        std.mem.eql(u8, tok, "arm64-apple-darwin") or
        std.mem.eql(u8, tok, "aarch64-apple-macosx") or
        std.mem.eql(u8, tok, "arm64-apple-macosx"))
    {
        return "macos-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-apple-macosx") and isVersionTag(tok["aarch64-apple-macosx".len..])) {
        return "macos-arm64";
    }
    if (std.mem.startsWith(u8, tok, "arm64-apple-macosx") and isVersionTag(tok["arm64-apple-macosx".len..])) {
        return "macos-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-macos.") and isVersionTag(tok["aarch64-macos.".len..])) {
        return "macos-arm64";
    }
    if (std.mem.eql(u8, tok, "android-arm64") or
        std.mem.eql(u8, tok, "aarch64-linux-android") or
        std.mem.eql(u8, tok, "aarch64-unknown-linux-android"))
    {
        return "android-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-linux-android") and isDigitsOnly(tok["aarch64-linux-android".len..])) {
        return "android-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-unknown-linux-android") and isDigitsOnly(tok["aarch64-unknown-linux-android".len..])) {
        return "android-arm64";
    }
    // Check iOS Simulator BEFORE iOS device so `-simulator` never matches device prefix
    if (std.mem.eql(u8, tok, "ios-arm64-sim") or
        std.mem.eql(u8, tok, "ios-arm64-simulator") or
        std.mem.eql(u8, tok, "aarch64-ios-simulator") or
        std.mem.eql(u8, tok, "aarch64-apple-ios-simulator") or
        std.mem.eql(u8, tok, "arm64-apple-ios-simulator"))
    {
        return "ios-arm64-sim";
    }
    if (std.mem.endsWith(u8, tok, "-simulator")) {
        const prefix_part = tok[0 .. tok.len - "-simulator".len];
        if (std.mem.startsWith(u8, prefix_part, "aarch64-apple-ios") and isVersionTag(prefix_part["aarch64-apple-ios".len..])) {
            return "ios-arm64-sim";
        }
        if (std.mem.startsWith(u8, prefix_part, "arm64-apple-ios") and isVersionTag(prefix_part["arm64-apple-ios".len..])) {
            return "ios-arm64-sim";
        }
        if (std.mem.startsWith(u8, prefix_part, "aarch64-ios.") and isVersionTag(prefix_part["aarch64-ios.".len..])) {
            return "ios-arm64-sim";
        }
    }
    if (std.mem.eql(u8, tok, "ios-arm64") or
        std.mem.eql(u8, tok, "aarch64-ios") or
        std.mem.eql(u8, tok, "aarch64-apple-ios") or
        std.mem.eql(u8, tok, "arm64-apple-ios"))
    {
        return "ios-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-apple-ios") and isVersionTag(tok["aarch64-apple-ios".len..])) {
        return "ios-arm64";
    }
    if (std.mem.startsWith(u8, tok, "arm64-apple-ios") and isVersionTag(tok["arm64-apple-ios".len..])) {
        return "ios-arm64";
    }
    if (std.mem.startsWith(u8, tok, "aarch64-ios.") and isVersionTag(tok["aarch64-ios.".len..])) {
        return "ios-arm64";
    }
    if (std.mem.eql(u8, tok, "wasm32-web") or
        std.mem.eql(u8, tok, "wasm32-unknown-unknown") or
        std.mem.eql(u8, tok, "wasm32-freestanding"))
    {
        return "wasm32-web";
    }
    return null;
}

pub fn isValidTarget(tok: []const u8) bool {
    return normalizeTargetName(tok) != null;
}

pub fn isIosTarget(tok: []const u8) bool {
    const norm = normalizeTargetName(tok) orelse return false;
    return std.mem.eql(u8, norm, "ios-arm64") or std.mem.eql(u8, norm, "ios-arm64-sim");
}

pub fn isModeAllowedForTarget(target: []const u8, mode: []const u8) bool {
    if (isIosTarget(target)) {
        return std.mem.eql(u8, mode, "static-obj") or std.mem.eql(u8, mode, "obj");
    }
    return true;
}

pub fn isValidWebThreading(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "auto") or
        std.mem.eql(u8, tok, "single") or
        std.mem.eql(u8, tok, "shared");
}

pub fn isValidAotModeToken(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "exe") or
        std.mem.eql(u8, tok, "dll") or
        std.mem.eql(u8, tok, "so") or
        std.mem.eql(u8, tok, "dylib") or
        std.mem.eql(u8, tok, "hot-dll") or
        std.mem.eql(u8, tok, "hot-so") or
        std.mem.eql(u8, tok, "hot-dylib") or
        std.mem.eql(u8, tok, "wasm") or
        std.mem.eql(u8, tok, "hot-wasm") or
        std.mem.eql(u8, tok, "obj") or
        std.mem.eql(u8, tok, "static-obj");
}

/// Validates explicit `--static-module <slug>`: must be a valid C identifier `[A-Za-z_][A-Za-z0-9_]*`
/// containing at least one alphanumeric character (rejects empty, hyphens, leading digits, all-underscore).
pub fn isValidExplicitStaticSlug(slug: []const u8) bool {
    if (slug.len == 0) return false;
    const c0 = slug[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z') or c0 == '_')) return false;
    var has_alnum = false;
    for (slug) |c| {
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9')) {
            has_alnum = true;
        } else if (c != '_') {
            return false;
        }
    }
    return has_alnum;
}

pub const ParsedEmitSpec = struct {
    targets: []const []const u8,
    emit_tbc: bool,
    emit_aot: bool,
    aot_mode: ?[]const u8,
};

pub fn parseEmitSpec(
    arena: std.mem.Allocator,
    cmd: []const u8,
    raw: []const u8,
) !union(enum) { ok: ParsedEmitSpec, err: []const u8 } {
    const toks = try splitCommaAlloc(arena, raw);
    if (toks.len == 0) {
        return .{ .err = try arena.print("tsfgc {s} usage: --emit requires at least one target (tbc, tpkg, hot-dll, hot-so, hot-dylib, dll, so, dylib, exe, wasm, hot-wasm, obj, static-obj)", .{cmd}) };
    }
    var emit_tbc = false;
    var emit_aot = false;
    var aot_mode: ?[]const u8 = null;
    for (toks) |tok| {
        if (std.mem.eql(u8, tok, "tbc") or std.mem.eql(u8, tok, "bytecode") or std.mem.eql(u8, tok, "tpkg")) {
            emit_tbc = true;
        } else if (isValidAotModeToken(tok)) {
            if (aot_mode != null and !std.mem.eql(u8, aot_mode.?, tok)) {
                return .{ .err = try arena.print("tsfgc {s} usage: --emit cannot specify multiple AOT modes ('{s}' and '{s}')", .{ cmd, aot_mode.?, tok }) };
            }
            emit_aot = true;
            aot_mode = tok;
        } else {
            return .{ .err = try arena.print("tsfgc {s} usage: unknown --emit target '{s}' (expected tbc, tpkg, hot-dll, hot-so, hot-dylib, dll, so, dylib, exe, wasm, hot-wasm, obj, static-obj)", .{ cmd, tok }) };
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
    var explicit_web_threading = false;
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
                    opts.emit_aot = sp.emit_aot;
                    if (sp.aot_mode) |m| opts.aot_mode = m;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--target") or std.mem.startsWith(u8, a, "--target=")) {
            const raw_target: []const u8 = if (std.mem.startsWith(u8, a, "--target="))
                a[9..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            const norm_target = normalizeTargetName(raw_target) orelse {
                return .{ .usage_error = try arena.print("tsfgc build usage: invalid --target '{s}' (expected windows-x86_64-msvc, linux-x86_64-gnu, linux-aarch64-gnu, linux-aarch64-musl, ohos-arm64, macos-arm64, android-arm64, ios-arm64, ios-arm64-sim, or wasm32-web)", .{raw_target}) };
            };
            opts.target = norm_target;
        } else if (std.mem.eql(u8, a, "--web-threading") or std.mem.startsWith(u8, a, "--web-threading=")) {
            const raw_wt: []const u8 = if (std.mem.startsWith(u8, a, "--web-threading="))
                a[16..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!isValidWebThreading(raw_wt)) {
                return .{ .usage_error = try arena.print("tsfgc build usage: invalid --web-threading '{s}' (expected auto, single, or shared)", .{raw_wt}) };
            }
            opts.web_threading = raw_wt;
            explicit_web_threading = true;
        } else if (std.mem.eql(u8, a, "--watch")) {
            opts.watch = true;
        } else if (std.mem.eql(u8, a, "--json-events")) {
            opts.json_events = true;
        } else if (std.mem.eql(u8, a, "--poll-ms")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    const ms = std.fmt.parseInt(u64, v, 10) catch 0;
                    if (ms == 0) return .{ .usage_error = try arena.print("tsfgc build usage: invalid --poll-ms '{s}' (expected positive integer)", .{v}) };
                    opts.poll_ms = ms;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--debounce-ms")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    opts.debounce_ms = std.fmt.parseInt(u64, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc build usage: invalid --debounce-ms '{s}' (expected non-negative integer)", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--max-events")) {
            switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| {
                    const n = std.fmt.parseInt(usize, v, 10) catch 0;
                    if (n == 0) return .{ .usage_error = try arena.print("tsfgc build usage: invalid --max-events '{s}' (expected positive integer)", .{v}) };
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
                        return .{ .usage_error = try arena.print("tsfgc build usage: invalid --reflection '{s}' (expected 'full' or 'stripped')", .{m}) };
                    }
                    opts.reflection_mode = m;
                    opts.strip_reflection = std.mem.eql(u8, m, "stripped");
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--gpu-targets") or std.mem.startsWith(u8, a, "--gpu-targets=")) {
            const raw_gt: []const u8 = if (std.mem.startsWith(u8, a, "--gpu-targets="))
                a[14..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            opts.gpu_targets = raw_gt;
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
        } else if (std.mem.eql(u8, a, "--profile") or std.mem.eql(u8, a, "--aot-profile") or
            std.mem.startsWith(u8, a, "--profile=") or std.mem.startsWith(u8, a, "--aot-profile="))
        {
            const raw_prof: []const u8 = if (std.mem.startsWith(u8, a, "--profile="))
                a["--profile=".len..]
            else if (std.mem.startsWith(u8, a, "--aot-profile="))
                a["--aot-profile=".len..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            _ = aot_profile.parseProfile(raw_prof) catch {
                return .{ .usage_error = try arena.print("tsfgc build usage: invalid --profile '{s}' (expected dev-hotreload, release-patchable, release-lto, debug, release, or lto)", .{raw_prof}) };
            };
            const trimmed = std.mem.trim(u8, raw_prof, " \t\r\n");
            opts.profile = if (std.mem.eql(u8, trimmed, "release")) "release-patchable" else raw_prof;
            opts.profile_explicit = true;
        } else if (std.mem.eql(u8, a, "--mode") or std.mem.startsWith(u8, a, "--mode=")) {
            const raw_mode: []const u8 = if (std.mem.startsWith(u8, a, "--mode="))
                a[7..]
            else switch (try requireVal(arena, "build", raw_args, i)) {
                .val => |v| blk: {
                    i += 1;
                    break :blk v;
                },
                .err => |e| return .{ .usage_error = e },
            };
            if (!isValidAotModeToken(raw_mode)) {
                return .{ .usage_error = try arena.print("tsfgc build usage: invalid --mode '{s}' (expected exe, dll, so, dylib, hot-dll, hot-so, hot-dylib, wasm, hot-wasm, obj, or static-obj)", .{raw_mode}) };
            }
            opts.aot_mode = raw_mode;
            opts.aot_mode_explicit = true;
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
            return .{ .usage_error = try arena.print("tsfgc build: {s} is forbidden in release/project packaging builds", .{a}) };
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("build"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc build usage: unknown option '{s}'", .{a}) };
        }
    }
    if (explicit_web_threading and !std.mem.eql(u8, opts.target, "wasm32-web")) {
        return .{ .usage_error = "tsfgc build usage: --web-threading is only valid for --target wasm32-web" };
    }
    if ((opts.emit_aot or opts.aot_mode_explicit) and isIosTarget(opts.target) and !isModeAllowedForTarget(opts.target, opts.aot_mode)) {
        return .{ .usage_error = try arena.print(
            "tsfgc build: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)",
            .{ opts.target, opts.aot_mode },
        ) };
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
                        return .{ .usage_error = try arena.print("tsfgc run usage: invalid --fuel value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--unfused")) {
            opts.unfused = true;
        } else if (std.mem.eql(u8, a, "--hybrid-aot")) {
            opts.hybrid_aot = true;
        } else if (std.mem.eql(u8, a, "--hybrid-base")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.hybrid_base = v;
                    opts.hybrid_aot = true;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--hybrid-tmeta")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.hybrid_tmeta = v;
                    opts.hybrid_aot = true;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.eql(u8, a, "--hybrid-lib")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.hybrid_lib = v;
                    opts.hybrid_aot = true;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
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
        } else if (std.mem.eql(u8, a, "--trace-perfetto")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.trace_perfetto = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--trace-perfetto=")) {
            const v = a["--trace-perfetto=".len..];
            if (v.len == 0) return .{ .usage_error = "tsfgc run usage: option '--trace-perfetto' requires a value" };
            opts.trace_perfetto = v;
        } else if (std.mem.eql(u8, a, "--collect-profile") or std.mem.eql(u8, a, "--emit-profile")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.emit_profile = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--collect-profile=")) {
            opts.emit_profile = a[18..];
        } else if (std.mem.startsWith(u8, a, "--emit-profile=")) {
            opts.emit_profile = a[15..];
        } else if (std.mem.eql(u8, a, "--pgo-profile")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.pgo_profile = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--pgo-profile=")) {
            opts.pgo_profile = a[14..];
        } else if (std.mem.eql(u8, a, "--emit-opt-goals")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.emit_opt_goals = v;
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (std.mem.startsWith(u8, a, "--emit-opt-goals=")) {
            opts.emit_opt_goals = a[17..];
        } else if (std.mem.eql(u8, a, "--breakpoint-pc")) {
            switch (try requireVal(arena, "run", raw_args, i)) {
                .val => |v| {
                    opts.breakpoint_pc = std.fmt.parseInt(u32, v, 10) catch {
                        return .{ .usage_error = try arena.print("tsfgc run usage: invalid --breakpoint-pc value '{s}'", .{v}) };
                    };
                    i += 1;
                },
                .err => |e| return .{ .usage_error = e },
            }
        } else if (isHelpFlag(a)) {
            return .{ .help = .{ .text = subcommandHelp("run"), .exit_code = 0 } };
        } else {
            return .{ .usage_error = try arena.print("tsfgc run usage: unknown option '{s}'", .{a}) };
        }
    }
    return .{ .run = opts };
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
            return .{ .usage_error = try arena.print("tsfgc usage: {s} requires a value", .{opt}) };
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
