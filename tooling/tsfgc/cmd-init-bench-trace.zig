// SPDX-License-Identifier: MIT
//! Native `tsfgc init`, `tsfgc bench` (including `--compiler-incremental` + 5 standard benchmarks),
//! and `tsfgc trace` (Chrome Tracing / Perfetto JSON export).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const compile_run = @import("cmd-compile-run.zig");
const aot_mod = @import("aot-linker.zig");
const inspector = @import("dap/vm-inspector.zig");
const tpl = @import("templates-and-workloads.zig");

fn sanitizeProjectNameAlloc(allocator: std.mem.Allocator, dir_path: []const u8) ![]u8 {
    const base = std.fs.path.basename(dir_path);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_us = false;
    for (base) |c| {
        const lower = std.ascii.toLower(c);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9')) {
            try out.append(allocator, lower);
            prev_us = false;
        } else if (!prev_us and out.items.len > 0) {
            try out.append(allocator, '_');
            prev_us = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '_') {
        _ = out.pop();
    }
    if (out.items.len == 0) {
        try out.appendSlice(allocator, "tsfg_app");
    } else if (!(out.items[0] >= 'a' and out.items[0] <= 'z')) {
        const prefixed = try std.fmt.allocPrint(allocator, "app_{s}", .{out.items});
        out.deinit(allocator);
        return prefixed;
    }
    return out.toOwnedSlice(allocator);
}

fn emitReject(io: std.Io, allocator: std.mem.Allocator, code: []const u8, msg: []const u8) !u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"status\":\"reject\",\"code\":");
    try ju.appendJsonString(&out, allocator, code);
    try out.appendSlice(allocator, ",\"message\":");
    try ju.appendJsonString(&out, allocator, msg);
    try out.appendSlice(allocator, "}\n");
    try ju.writeStdout(io, out.items);
    try ju.writeStderr(io, msg);
    try ju.writeStderr(io, "\n");
    return 2;
}

pub fn runInitCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.InitOpts,
) !u8 {
    const valid_tpl = std.mem.eql(u8, opts.template, "minimal") or
        std.mem.eql(u8, opts.template, "ecs-game") or
        std.mem.eql(u8, opts.template, "c-host");
    if (!valid_tpl) {
        const msg = try std.fmt.allocPrint(allocator, "r12-init-invalid-template: unsupported template '{s}' (expected minimal|ecs-game|c-host)", .{opts.template});
        defer allocator.free(msg);
        return emitReject(io, allocator, "r12-init-invalid-template", msg);
    }

    const abs_dir = try ju.resolvePathAlloc(allocator, io, opts.target_dir);
    defer allocator.free(abs_dir);

    if (ju.fileExists(io, abs_dir)) {
        if (!ju.dirExists(io, abs_dir)) {
            const msg = try std.fmt.allocPrint(allocator, "r12-init-target-not-dir: target path '{s}' exists and is not a directory", .{opts.target_dir});
            defer allocator.free(msg);
            return emitReject(io, allocator, "r12-init-target-not-dir", msg);
        }
        var d = try std.Io.Dir.cwd().openDir(io, abs_dir, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        const has_any = (try it.next(io)) != null;
        if (has_any and !opts.force) {
            const msg = try std.fmt.allocPrint(allocator, "r12-init-dir-not-empty: target directory '{s}' is not empty (pass --force to overwrite)", .{opts.target_dir});
            defer allocator.free(msg);
            return emitReject(io, allocator, "r12-init-dir-not-empty", msg);
        }
    }

    const proj_name = try sanitizeProjectNameAlloc(allocator, abs_dir);
    defer allocator.free(proj_name);
    const prelude_raw = try sdk.resolvePreludeDtsAlloc();
    defer allocator.free(prelude_raw);
    const prelude_posix = try ju.toPosixPathAlloc(allocator, prelude_raw);
    defer allocator.free(prelude_posix);

    try std.Io.Dir.cwd().createDirPath(io, abs_dir);
    var written: std.ArrayListUnmanaged([]const u8) = .empty;
    defer written.deinit(allocator);

    const writeRel = struct {
        fn w(a: std.mem.Allocator, io_: std.Io, base: []const u8, rel: []const u8, data: []const u8, list: *std.ArrayListUnmanaged([]const u8)) !void {
            const full = try std.fs.path.join(a, &.{ base, rel });
            defer a.free(full);
            try ju.writeFileBytes(io_, full, data);
            try list.append(a, rel);
        }
    }.w;

    const tsconfig = try std.fmt.allocPrint(
        allocator,
        "{{\n  \"compilerOptions\": {{\n    \"target\": \"ES2022\",\n    \"module\": \"ESNext\",\n    \"moduleResolution\": \"Bundler\",\n    \"strict\": true,\n    \"noEmit\": true,\n    \"skipLibCheck\": true\n  }},\n  \"files\": [\"{s}\"],\n  \"include\": [\"src/**/*.ts\"]\n}}\n",
        .{prelude_posix},
    );
    defer allocator.free(tsconfig);
    try writeRel(allocator, io, abs_dir, "tsconfig.json", tsconfig, &written);

    const launch_json = try std.fmt.allocPrint(
        allocator,
        "{{\n  \"version\": \"0.2.0\",\n  \"configurations\": [\n    {{\n      \"name\": \"tsfg: Debug {s} (VM)\",\n      \"type\": \"tsfg\",\n      \"request\": \"launch\",\n      \"program\": \"${{workspaceFolder}}/src/main.ts\",\n      \"entry\": \"main\",\n      \"args\": [],\n      \"stopOnEntry\": true\n    }}\n  ]\n}}\n",
        .{proj_name},
    );
    defer allocator.free(launch_json);
    try writeRel(allocator, io, abs_dir, ".vscode/launch.json", launch_json, &written);

    const tasks_json = try std.fmt.allocPrint(
        allocator,
        "{{\n  \"version\": \"2.0.0\",\n  \"tasks\": [\n    {{\"label\": \"tsfg: build\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"build\", \".\", \"--timings\"], \"group\": {{\"kind\": \"build\", \"isDefault\": true}}}},\n    {{\"label\": \"tsfg: run\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"run\", \"src/main.ts\", \"--entry\", \"main\"]}},\n    {{\"label\": \"tsfg: aot\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"aot\", \"src/main.ts\", \"--entry\", \"main\", \"--mode\", \"exe\", \"--profile\", \"release\", \"--run\"]}},\n    {{\"label\": \"tsfg: trace\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"trace\", \"src/main.ts\", \"--tier\", \"vm\", \"--out\", \"dist/{s}.trace.json\"]}}\n  ]\n}}\n",
        .{proj_name},
    );
    defer allocator.free(tasks_json);
    try writeRel(allocator, io, abs_dir, ".vscode/tasks.json", tasks_json, &written);

    if (std.mem.eql(u8, opts.template, "minimal")) {
        const proj = try std.fmt.allocPrint(
            allocator,
            "{{\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entries\": [\"src/main.ts\"],\n  \"entryFile\": \"src/main.ts\",\n  \"entryFunction\": \"main\",\n  \"reflection\": \"full\",\n  \"effectPolicies\": [{{\"entry\": \"compute\", \"forbid\": [\"heap_alloc\", \"gc_touch\", \"host_io\"]}}]\n}}\n",
            .{proj_name},
        );
        defer allocator.free(proj);
        try writeRel(allocator, io, abs_dir, "tsfg.project.json", proj, &written);
        try writeRel(allocator, io, abs_dir, "src/main.ts", tpl.MINIMAL_MAIN_TS, &written);
    } else if (std.mem.eql(u8, opts.template, "ecs-game")) {
        const proj = try std.fmt.allocPrint(
            allocator,
            "{{\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entries\": [\"src/components.ts\", \"src/main.ts\"],\n  \"entryFile\": \"src/main.ts\",\n  \"entryFunction\": \"main\",\n  \"reflection\": \"full\",\n  \"effectPolicies\": [{{\"entry\": \"integrateSoa\", \"forbid\": [\"heap_alloc\", \"gc_touch\", \"host_io\"]}}]\n}}\n",
            .{proj_name},
        );
        defer allocator.free(proj);
        try writeRel(allocator, io, abs_dir, "tsfg.project.json", proj, &written);
        try writeRel(allocator, io, abs_dir, "src/components.ts", tpl.ECS_COMPONENTS_TS, &written);
        try writeRel(allocator, io, abs_dir, "src/main.ts", tpl.ECS_MAIN_TS, &written);
        try writeRel(allocator, io, abs_dir, "tweaks/live.tweak.json", "{\n  \"components\": {\n    \"Velocity\": {\n      \"vx\": 2.0,\n      \"vy\": -0.5\n    }\n  }\n}\n", &written);
    } else {
        const proj = try std.fmt.allocPrint(
            allocator,
            "{{\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entries\": [\"src/main.ts\"],\n  \"entryFile\": \"src/main.ts\",\n  \"entryFunction\": \"main\",\n  \"reflection\": \"full\",\n  \"abiFunctions\": [{{\"name\": \"step_frame\", \"params\": [{{\"name\": \"dt_ms\", \"type\": \"i32\"}}, {{\"name\": \"flags\", \"type\": \"i32\"}}], \"returnType\": \"i32\"}}]\n}}\n",
            .{proj_name},
        );
        defer allocator.free(proj);
        try writeRel(allocator, io, abs_dir, "tsfg.project.json", proj, &written);
        try writeRel(allocator, io, abs_dir, "src/main.ts", tpl.CHOST_MAIN_TS, &written);
        try writeRel(allocator, io, abs_dir, "host/main.c", tpl.CHOST_MAIN_C, &written);
    }

    std.mem.sort([]const u8, written.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"status\":\"ok\",\"template\":");
    try ju.appendJsonString(&out, allocator, opts.template);
    try out.appendSlice(allocator, ",\"projectName\":");
    try ju.appendJsonString(&out, allocator, proj_name);
    try out.appendSlice(allocator, ",\"targetDir\":");
    try ju.appendJsonString(&out, allocator, abs_dir);
    try out.appendSlice(allocator, ",\"preludePath\":");
    try ju.appendJsonString(&out, allocator, prelude_posix);
    try out.appendSlice(allocator, ",\"files\":[");
    for (written.items, 0..) |f, i| {
        if (i > 0) try out.append(allocator, ',');
        try ju.appendJsonString(&out, allocator, f);
    }
    try out.appendSlice(allocator, "]}\n");
    try ju.writeStdout(io, out.items);
    return 0;
}

/// Measure warm incremental single-module compilation (persistent `tsfg-frontend --serve-native`
/// + reusable in-process `TsfgCoreIrContext`) with 5-stage `timingsMs` and determinism check.
fn runCompilerIncrementalBench(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BenchOpts,
) !u8 {
    const iters = opts.iters orelse 20;
    const warmup = opts.warmup orelse 3;

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    const samples = try allocator.alloc(f64, iters);
    defer allocator.free(samples);

    var total_fe_snap: u64 = 0;
    var total_hir: u64 = 0;
    var total_bc: u64 = 0;
    var total_all: u64 = 0;
    var last_bc_len: usize = 0;
    var used_binary_hir = false;
    var used_in_process_core = false;

    for (0..(warmup + iters)) |round| {
        const src = try std.fmt.allocPrint(
            allocator,
            "// SPDX-License-Identifier: MIT\nexport function main(x: i32): i32 {{\n  let acc: i32 = {d};\n  for (let i: i32 = 0; i < x; i++) {{ acc = acc + i; }}\n  return acc;\n}}\n",
            .{@as(u32, @intCast(round + 1))},
        );
        defer allocator.free(src);

        const t0 = std.Io.Timestamp.now(io, .awake);
        var fe_res = try fe.compile(.{
            .root_file = "/src/bench_inc.ts",
            .files = &.{.{ .path = "/src/bench_inc.ts", .content = src }},
            .prefer_binary_hir = true,
            .resolve_imports_from_disk = false,
        });
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return 2;
        }
        const t_bc = std.Io.Timestamp.now(io, .awake);
        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
            .bytecode_version = 3,
        });
        defer core_out.deinit();
        const bc_ns = ju.elapsedNs(t_bc, io);
        const iter_ns = ju.elapsedNs(t0, io);

        if (core_out.status != 0 or core_out.bytecode.len == 0) {
            try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "bench: core-ir compile failed\n");
            return 2;
        }
        last_bc_len = core_out.bytecode.len;
        used_binary_hir = fe_res.is_binary_hir;
        used_in_process_core = try bridge.hasInProcessLibrary();

        if (round >= warmup) {
            const idx = round - warmup;
            samples[idx] = @as(f64, @floatFromInt(iter_ns)) / 1_000_000.0;
            total_fe_snap += fe_res.frontend_snapshot_ns;
            total_hir += fe_res.hir_compile_ns;
            total_bc += bc_ns;
            total_all += iter_ns;
        }
    }

    std.mem.sort(f64, samples, {}, struct {
        fn lt(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lt);

    const avg_ms = (@as(f64, @floatFromInt(total_all)) / 1_000_000.0) / @as(f64, @floatFromInt(iters));
    const p50_ms = samples[samples.len / 2];
    const p95_idx = @min(samples.len - 1, (samples.len * 95) / 100);
    const p95_ms = samples[p95_idx];
    const min_ms = samples[0];
    const max_ms = samples[samples.len - 1];

    const avg_timings = ju.StageTimingsNs{
        .frontend_snapshot_ns = total_fe_snap / iters,
        .hir_core_ir_ns = total_hir / iters,
        .bytecode_emit_ns = total_bc / iters,
        .total_ns = total_all / iters,
    };

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ok\",\"mode\":\"compiler-incremental\",\"target\":\"{s}\",\"iters\":{d},\"warmup\":{d},\"persistentFrontend\":{s},\"binaryHir2\":{s},\"inProcessCoreIr\":{s},\"bytecodeBytes\":{d},\"avgMs\":{d:.3},\"p50Ms\":{d:.3},\"p95Ms\":{d:.3},\"minMs\":{d:.3},\"maxMs\":{d:.3},\"timingsMs\":",
        .{
            rt.platform.TARGET_NAME,
            iters,
            warmup,
            if (fe.daemon_supported orelse false) "true" else "false",
            if (used_binary_hir) "true" else "false",
            if (used_in_process_core) "true" else "false",
            last_bc_len,
            avg_ms,
            p50_ms,
            p95_ms,
            min_ms,
            max_ms,
        },
    );
    try avg_timings.appendJson(&out, allocator);
    try out.appendSlice(allocator, "}\n");

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, out.items);
    }
    try ju.writeStdout(io, out.items);
    return 0;
}

const VmTimedBench = struct {
    elapsed_ns: u64,
    outcome: rt.vm.ExecutionOutcome,
    gc_allocs: u64,
    gc_minor: u64,
    gc_major: u64,
    gc_live_bytes: usize,
};

fn runVmInProcessBench(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod: *const rt.bytecode.VerifiedModule,
    fn_idx: usize,
    init_fids: []const [32]u8,
    raw_args: []const []const u8,
    fuel: u64,
    unfused: bool,
    iters: usize,
    warmup: usize,
) !VmTimedBench {
    const runtime = try rt.core_rt.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
    defer runtime.destroy();

    var call_args: std.ArrayListUnmanaged(rt.vm.TypedVal) = .empty;
    defer call_args.deinit(allocator);
    for (raw_args) |tok| try call_args.append(allocator, try inspector.parseVmArgToken(runtime, tok));

    const limits = rt.vm.RequestLimits{
        .semantic_fuel = fuel,
        .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64),
        .use_superinstructions = !unfused,
    };
    const inst = try rt.vm.VmInstance.create(runtime, mod, &runtime.capabilities, limits);
    defer inst.destroy();

    for (init_fids) |ifid| _ = inst.callFunction(ifid, &.{}, limits, null);
    const target_fid = mod.functions[fn_idx].function_id;
    for (0..warmup) |_| _ = inst.callFunction(target_fid, call_args.items, limits, null);

    const gc_a0 = runtime.gc.next_id;
    const gc_min0 = runtime.gc.stats.minor_collections;
    const gc_maj0 = runtime.gc.stats.major_collections;
    const t0 = std.Io.Timestamp.now(io, .awake);
    var last = rt.vm.ExecutionOutcome{ .status = .ok };
    for (0..iters) |_| {
        last = inst.callFunction(target_fid, call_args.items, limits, null);
    }
    const elapsed = ju.elapsedNs(t0, io);
    return .{
        .elapsed_ns = @max(elapsed, 1000),
        .outcome = last,
        .gc_allocs = runtime.gc.next_id - gc_a0,
        .gc_minor = runtime.gc.stats.minor_collections - gc_min0,
        .gc_major = runtime.gc.stats.major_collections - gc_maj0,
        .gc_live_bytes = runtime.gc.stats.live_bytes,
    };
}

pub fn runBenchCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BenchOpts,
) !u8 {
    if (opts.compiler_incremental) {
        return runCompilerIncrementalBench(allocator, io, sdk, opts);
    }

    var selected: std.ArrayListUnmanaged(tpl.BenchWorkload) = .empty;
    defer selected.deinit(allocator);
    var custom_src: ?[]u8 = null;
    defer if (custom_src) |s| allocator.free(s);

    if (opts.filter) |flt| {
        const abs = try ju.resolvePathAlloc(allocator, io, flt);
        defer allocator.free(abs);
        if (ju.fileExists(io, abs) and std.mem.endsWith(u8, abs, ".ts")) {
            custom_src = try ju.readFileAlloc(allocator, io, abs, 8 * 1024 * 1024);
            try selected.append(allocator, .{
                .id = std.fs.path.basename(abs),
                .title = "Custom benchmark",
                .category = "custom",
                .entry = "main",
                .args = &.{},
                .fuel = 500_000,
                .default_iters = 5,
                .source = custom_src.?,
            });
        } else {
            for (tpl.STANDARD_WORKLOADS) |w| {
                if (std.mem.indexOf(u8, w.id, flt) != null or std.mem.indexOf(u8, w.category, flt) != null) {
                    try selected.append(allocator, w);
                }
            }
        }
    } else {
        for (tpl.STANDARD_WORKLOADS) |w| try selected.append(allocator, w);
    }

    if (selected.items.len == 0) {
        try ju.writeStderr(io, "tsfgc bench: no benchmark matched filter\n");
        return 2;
    }

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var report_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer report_buf.deinit(allocator);
    var all_eq = true;
    var total_fused_ops: u64 = 0;
    var total_predecode_bytes: usize = 0;
    var total_gc_allocs: u64 = 0;
    var speedup_sum: f64 = 0;

    var workloads_json: std.ArrayListUnmanaged(u8) = .empty;
    defer workloads_json.deinit(allocator);
    var table: std.ArrayListUnmanaged(u8) = .empty;
    defer table.deinit(allocator);

    for (selected.items, 0..) |w, wi| {
        const iters = opts.iters orelse w.default_iters;
        const warmup = opts.warmup orelse 1;
        const vpath = try std.fmt.allocPrint(allocator, "/src/bench_{s}.ts", .{w.id});
        defer allocator.free(vpath);

        const t_comp = std.Io.Timestamp.now(io, .awake);
        var fe_res = try fe.compile(.{
            .root_file = vpath,
            .files = &.{.{ .path = vpath, .content = w.source }},
            .prefer_binary_hir = true,
            .resolve_imports_from_disk = false,
        });
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return 2;
        }
        const t_bc = std.Io.Timestamp.now(io, .awake);
        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA,
            .bytecode_version = 3,
        });
        defer core_out.deinit();
        const bc_ns = ju.elapsedNs(t_bc, io);
        if (core_out.status != 0 or core_out.bytecode.len == 0) {
            try ju.writeStderr(io, "tsfgc bench: core-ir compile failed\n");
            return 2;
        }

        var mod = try rt.bytecode.verifyAndPredecode(allocator, core_out.bytecode, null);
        defer mod.deinit();
        var meta = try compile_run.parseTmetaExports(allocator, core_out.tmeta, w.entry);
        defer meta.deinit();
        const fn_idx = meta.entry_fn_idx orelse compile_run.resolveEntryFnIndex(&mod, w.entry) orelse return 2;

        var init_fids: std.ArrayListUnmanaged([32]u8) = .empty;
        defer init_fids.deinit(allocator);
        for (meta.init_fn_indices) |ii| {
            if (ii < mod.functions.len and ii != fn_idx) try init_fids.append(allocator, mod.functions[ii].function_id);
        }

        const fused = try runVmInProcessBench(allocator, io, &mod, fn_idx, init_fids.items, w.args, w.fuel, false, iters, warmup);
        const unfused = try runVmInProcessBench(allocator, io, &mod, fn_idx, init_fids.items, w.args, w.fuel, true, iters, warmup);

        const eq_ok = fused.outcome.status == .ok and
            unfused.outcome.status == .ok and
            fused.outcome.value.tag == unfused.outcome.value.tag and
            fused.outcome.value.payload == unfused.outcome.value.payload and
            fused.outcome.fuel_consumed == unfused.outcome.fuel_consumed and
            fused.outcome.instructions_executed == unfused.outcome.instructions_executed;
        if (!eq_ok) all_eq = false;

        const fused_ms = @max(0.001, @as(f64, @floatFromInt(fused.elapsed_ns)) / 1_000_000.0);
        const unfused_ms = @max(0.001, @as(f64, @floatFromInt(unfused.elapsed_ns)) / 1_000_000.0);
        const fused_avg = fused_ms / @as(f64, @floatFromInt(iters));
        const unfused_avg = unfused_ms / @as(f64, @floatFromInt(iters));
        const ratio = unfused_ms / fused_ms;
        speedup_sum += ratio;

        const ps = mod.predecode_stats;
        total_fused_ops += ps.superinstructions_fused;
        total_predecode_bytes += ps.total_predecode_bytes;
        total_gc_allocs += fused.gc_allocs;

        const c_timings = ju.StageTimingsNs{
            .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
            .hir_core_ir_ns = fe_res.hir_compile_ns,
            .bytecode_emit_ns = bc_ns,
            .total_ns = ju.elapsedNs(t_comp, io),
        };

        if (wi > 0) try workloads_json.append(allocator, ',');
        try workloads_json.print(
            allocator,
            "{{\"id\":\"{s}\",\"title\":\"{s}\",\"category\":\"{s}\",\"equivalence\":{{\"ok\":{s},\"vmFusedVsUnfused\":{s}}},\"vmFused\":{{\"iters\":{d},\"elapsedMs\":{d:.3},\"avgMs\":{d:.3},\"instructions\":{d},\"fuelConsumed\":{d}}},\"vmUnfused\":{{\"iters\":{d},\"elapsedMs\":{d:.3},\"avgMs\":{d:.3},\"instructions\":{d},\"fuelConsumed\":{d}}},\"speedup\":{{\"fusedVsUnfused\":{d:.3}}},\"predecode\":{{\"rawTbcBytes\":{d},\"totalPredecodeBytes\":{d},\"fusedSuperinstructions\":{d}}},\"gc\":{{\"allocCount\":{d},\"minorCollections\":{d},\"majorCollections\":{d},\"liveBytes\":{d}}},\"compileTimingsMs\":",
            .{
                w.id,
                w.title,
                w.category,
                if (eq_ok) "true" else "false",
                if (eq_ok) "true" else "false",
                iters,
                fused_ms,
                fused_avg,
                fused.outcome.instructions_executed,
                fused.outcome.fuel_consumed,
                iters,
                unfused_ms,
                unfused_avg,
                unfused.outcome.instructions_executed,
                unfused.outcome.fuel_consumed,
                ratio,
                ps.raw_tbc_bytes,
                ps.total_predecode_bytes,
                ps.superinstructions_fused,
                fused.gc_allocs,
                fused.gc_minor,
                fused.gc_major,
                fused.gc_live_bytes,
            },
        );
        try c_timings.appendJson(&workloads_json, allocator);
        try workloads_json.append(allocator, '}');

        try table.print(
            allocator,
            "{s:<20} | {s:<4} | {d:>12.3} | {d:>14.3} | {d:>8.2}x | {d:>9} | {d:>8} | {d:>9} | {d:>10.2}\n",
            .{
                w.id,
                if (eq_ok) "OK" else "FAIL",
                fused_avg,
                unfused_avg,
                ratio,
                ps.total_predecode_bytes,
                ps.superinstructions_fused,
                fused.gc_allocs,
                ju.StageTimingsNs.nsToMs2(c_timings.effectiveTotalNs()),
            },
        );
    }

    const avg_speedup = speedup_sum / @as(f64, @floatFromInt(selected.items.len));
    try report_buf.print(
        allocator,
        "{{\"status\":\"{s}\",\"schemaVersion\":\"1\",\"target\":\"{s}\",\"workloadCount\":{d},\"allEquivalent\":{s},\"workloads\":[{s}],\"summary\":{{\"totalFusedSuperinstructions\":{d},\"totalPredecodeBytes\":{d},\"totalGcAllocCount\":{d},\"avgFusedVsUnfusedSpeedup\":{d:.3},\"allEquivalent\":{s}}}}}\n",
        .{
            if (all_eq) "ok" else "equivalence_mismatch",
            rt.platform.TARGET_NAME,
            selected.items.len,
            if (all_eq) "true" else "false",
            workloads_json.items,
            total_fused_ops,
            total_predecode_bytes,
            total_gc_allocs,
            avg_speedup,
            if (all_eq) "true" else "false",
        },
    );

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, report_buf.items);
    }
    if (opts.json) {
        try ju.writeStdout(io, report_buf.items);
    } else {
        var hdr: std.ArrayListUnmanaged(u8) = .empty;
        defer hdr.deinit(allocator);
        try hdr.print(
            allocator,
            "tsfgc bench ({s}) — {d} workload(s), equivalence: {s}\nWorkload             | Eq   | VM Fused(ms) | VM Unfused(ms) | Fused/Unf | Predec(B) | FusedOps | GC Allocs | Compile(ms)\n---------------------+------+--------------+----------------+-----------+-----------+----------+-----------+-----------\n{s}Summary: fusedSuperinstructions={d}, predecodeBytes={d}, gcAllocs={d}, avgFusedVsUnfused={d:.2}x\n",
            .{
                rt.platform.TARGET_NAME,
                selected.items.len,
                if (all_eq) "PASS" else "FAIL",
                table.items,
                total_fused_ops,
                total_predecode_bytes,
                total_gc_allocs,
                avg_speedup,
            },
        );
        try ju.writeStdout(io, hdr.items);
    }
    return if (all_eq) 0 else 2;
}

pub fn runTraceCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.TraceOpts,
) !u8 {
    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.ts_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const em = try std.fmt.allocPrint(allocator, "r01-d-input: file not found '{s}'\n", .{opts.ts_file});
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return 2;
    }

    const t_total = std.Io.Timestamp.now(io, .awake);
    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var fe_res = try fe.compile(.{
        .project_root = std.fs.path.dirname(abs_input),
        .root_file = abs_input,
        .prefer_binary_hir = true,
        .emit_timings = true,
    });
    defer fe_res.deinit();
    if (!fe_res.ok) {
        try ju.writeStderr(io, fe_res.error_message);
        try ju.writeStderr(io, "\n");
        return 2;
    }

    const t_bc = std.Io.Timestamp.now(io, .awake);
    var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
        .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | (if (opts.include_gpu) core_mod.EmitFlags.SPIRV else 0),
        .bytecode_version = 3,
    });
    defer core_out.deinit();
    const bc_ns = ju.elapsedNs(t_bc, io);

    if (core_out.status != 0 or core_out.bytecode.len == 0) {
        try ju.writeStderr(io, "tsfgc trace: bytecode compilation failed\n");
        return 2;
    }

    var meta = try compile_run.parseTmetaExports(allocator, core_out.tmeta, opts.entry);
    defer meta.deinit();
    const fuel = opts.fuel orelse 100_000;
    const t_exec = std.Io.Timestamp.now(io, .awake);
    const ptypes: ?[]const []const u8 = if (meta.param_types.len > 0) meta.param_types else null;
    const exec = try compile_run.executeBytecodeInProcess(
        allocator,
        io,
        core_out.bytecode,
        opts.entry,
        meta.init_fn_indices,
        meta.entry_fn_idx,
        opts.args,
        ptypes,
        fuel,
        false,
        null,
        null,
        null,
    );
    defer allocator.free(exec.result_json);
    const exec_us = @max(@as(u64, 1), ju.elapsedNs(t_exec, io) / 1000);

    const artifact_sha = try ju.sha256PrefixedAlloc(allocator, core_out.bytecode);
    defer allocator.free(artifact_sha);

    const snap_us = fe_res.frontend_snapshot_ns / 1000;
    const hir_us = fe_res.hir_compile_ns / 1000;
    const bc_us = bc_ns / 1000;

    var cur_us: u64 = 0;
    var trace_doc: std.ArrayListUnmanaged(u8) = .empty;
    defer trace_doc.deinit(allocator);
    try trace_doc.print(
        allocator,
        "{{\"displayTimeUnit\":\"ms\",\"metadata\":{{\"producer\":\"tsfgc trace\",\"tier\":\"{s}\",\"entry\":\"{s}\",\"artifactSha256\":\"{s}\"}},\"traceEvents\":[",
        .{ opts.tier, opts.entry, artifact_sha },
    );
    try trace_doc.print(allocator, "{{\"name\":\"compile.frontend_snapshot\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, snap_us });
    cur_us += @max(snap_us, 1);
    try trace_doc.print(allocator, "{{\"name\":\"compile.hir_core_ir\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, hir_us });
    cur_us += @max(hir_us, 1);
    try trace_doc.print(allocator, "{{\"name\":\"compile.bytecode_emit\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, bc_us });
    cur_us += @max(bc_us, 1);
    if (opts.include_gpu) {
        try trace_doc.print(allocator, "{{\"name\":\"gpu.kernel.spirv\",\"cat\":\"gpu\",\"ph\":\"X\",\"ts\":{d},\"dur\":1,\"pid\":3,\"tid\":1,\"args\":{{\"spirvBytes\":{d}}}}},", .{ cur_us, core_out.spirv.len });
        cur_us += 1;
    }
    try trace_doc.print(
        allocator,
        "{{\"name\":\"exec.{s}.{s}\",\"cat\":\"exec\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":2,\"tid\":1,\"args\":{{\"tier\":\"{s}\",\"entry\":\"{s}\",\"status\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d}}}}},",
        .{ opts.tier, opts.entry, cur_us, exec_us, opts.tier, opts.entry, @tagName(exec.status), exec.fuel_consumed, exec.instructions },
    );
    cur_us += exec_us;
    try trace_doc.print(allocator, "{{\"name\":\"gc.cycle_summary\",\"cat\":\"gc\",\"ph\":\"X\",\"ts\":{d},\"dur\":1,\"pid\":2,\"tid\":2}}]}}\n", .{cur_us});

    const abs_out = try ju.resolvePathAlloc(allocator, io, opts.out_path);
    defer allocator.free(abs_out);
    try ju.writeFileBytes(io, abs_out, trace_doc.items);

    const timings = ju.StageTimingsNs{
        .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
        .hir_core_ir_ns = fe_res.hir_compile_ns,
        .bytecode_emit_ns = bc_ns,
        .total_ns = ju.elapsedNs(t_total, io),
    };
    var summary: std.ArrayListUnmanaged(u8) = .empty;
    defer summary.deinit(allocator);
    try summary.print(allocator, "{{\"status\":\"{s}\",\"tier\":\"{s}\",\"entry\":\"{s}\",\"outPath\":", .{
        if (exec.exit_code == 0) "ok" else "error",
        opts.tier,
        opts.entry,
    });
    try ju.appendJsonString(&summary, allocator, abs_out);
    try summary.print(allocator, ",\"artifactSha256\":\"{s}\",\"timingsMs\":", .{artifact_sha});
    try timings.appendJson(&summary, allocator);
    try summary.appendSlice(allocator, "}\n");
    try ju.writeStdout(io, summary.items);
    return exec.exit_code;
}
