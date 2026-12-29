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
    var out: std.ArrayList(u8) = .empty;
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
        const prefixed = try allocator.print("app_{s}", .{out.items});
        out.deinit(allocator);
        return prefixed;
    }
    return out.toOwnedSlice(allocator);
}

fn emitReject(io: std.Io, allocator: std.mem.Allocator, code: []const u8, msg: []const u8) !u8 {
    var out: std.ArrayList(u8) = .empty;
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
        const msg = try allocator.print("r12-init-invalid-template: unsupported template '{s}' (expected minimal|ecs-game|c-host)", .{opts.template});
        defer allocator.free(msg);
        return emitReject(io, allocator, "r12-init-invalid-template", msg);
    }

    const abs_dir = try ju.resolvePathAlloc(allocator, io, opts.target_dir);
    defer allocator.free(abs_dir);

    if (ju.fileExists(io, abs_dir)) {
        if (!ju.dirExists(io, abs_dir)) {
            const msg = try allocator.print("r12-init-target-not-dir: target path '{s}' exists and is not a directory", .{opts.target_dir});
            defer allocator.free(msg);
            return emitReject(io, allocator, "r12-init-target-not-dir", msg);
        }
        var d = try std.Io.Dir.cwd().openDir(io, abs_dir, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        const has_any = (try it.next(io)) != null;
        if (has_any and !opts.force) {
            const msg = try allocator.print("r12-init-dir-not-empty: target directory '{s}' is not empty (pass --force to overwrite)", .{opts.target_dir});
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
    var written: std.ArrayList([]const u8) = .empty;
    defer written.deinit(allocator);

    const writeRel = struct {
        fn w(a: std.mem.Allocator, io_: std.Io, base: []const u8, rel: []const u8, data: []const u8, list: *std.ArrayList([]const u8)) !void {
            const full = try std.fs.path.join(a, &.{ base, rel });
            defer a.free(full);
            try ju.writeFileBytes(io_, full, data);
            try list.append(a, rel);
        }
    }.w;

    const tsconfig = try allocator.print(
        "{{\n  \"compilerOptions\": {{\n    \"target\": \"ES2022\",\n    \"module\": \"ESNext\",\n    \"moduleResolution\": \"Bundler\",\n    \"strict\": true,\n    \"noEmit\": true,\n    \"skipLibCheck\": true\n  }},\n  \"files\": [\"{s}\"],\n  \"include\": [\"src/**/*.ts\"]\n}}\n",
        .{prelude_posix},
    );
    defer allocator.free(tsconfig);
    try writeRel(allocator, io, abs_dir, "tsconfig.json", tsconfig, &written);

    const launch_json = try allocator.print(
        "{{\n  \"version\": \"0.2.0\",\n  \"configurations\": [\n    {{\n      \"name\": \"tsfg: Debug {s} (VM)\",\n      \"type\": \"tsfg\",\n      \"request\": \"launch\",\n      \"program\": \"${{workspaceFolder}}/src/main.ts\",\n      \"entry\": \"main\",\n      \"args\": [],\n      \"stopOnEntry\": true\n    }}\n  ]\n}}\n",
        .{proj_name},
    );
    defer allocator.free(launch_json);
    try writeRel(allocator, io, abs_dir, ".vscode/launch.json", launch_json, &written);

    const tasks_json = try allocator.print(
        "{{\n  \"version\": \"2.0.0\",\n  \"tasks\": [\n    {{\"label\": \"tsfg: build\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"build\", \".\", \"--timings\"], \"group\": {{\"kind\": \"build\", \"isDefault\": true}}}},\n    {{\"label\": \"tsfg: run\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"run\", \"src/main.ts\", \"--entry\", \"main\"]}},\n    {{\"label\": \"tsfg: aot\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"aot\", \"src/main.ts\", \"--entry\", \"main\", \"--mode\", \"exe\", \"--profile\", \"release\", \"--run\"]}},\n    {{\"label\": \"tsfg: trace\", \"type\": \"shell\", \"command\": \"tsfgc\", \"args\": [\"trace\", \"src/main.ts\", \"--tier\", \"vm\", \"--out\", \"dist/{s}.trace.json\"]}}\n  ]\n}}\n",
        .{proj_name},
    );
    defer allocator.free(tasks_json);
    try writeRel(allocator, io, abs_dir, ".vscode/tasks.json", tasks_json, &written);

    if (std.mem.eql(u8, opts.template, "minimal")) {
        const proj = try allocator.print(
            "{{\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entries\": [\"src/main.ts\"],\n  \"entryFile\": \"src/main.ts\",\n  \"entryFunction\": \"main\",\n  \"reflection\": \"full\",\n  \"effectPolicies\": [{{\"entry\": \"compute\", \"forbid\": [\"heap_alloc\", \"gc_touch\", \"host_io\"]}}]\n}}\n",
            .{proj_name},
        );
        defer allocator.free(proj);
        try writeRel(allocator, io, abs_dir, "tsfg.project.json", proj, &written);
        try writeRel(allocator, io, abs_dir, "src/main.ts", tpl.MINIMAL_MAIN_TS, &written);
    } else if (std.mem.eql(u8, opts.template, "ecs-game")) {
        const proj = try allocator.print(
            "{{\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entries\": [\"src/components.ts\", \"src/main.ts\"],\n  \"entryFile\": \"src/main.ts\",\n  \"entryFunction\": \"main\",\n  \"reflection\": \"full\",\n  \"effectPolicies\": [{{\"entry\": \"integrateSoa\", \"forbid\": [\"heap_alloc\", \"gc_touch\", \"host_io\"]}}]\n}}\n",
            .{proj_name},
        );
        defer allocator.free(proj);
        try writeRel(allocator, io, abs_dir, "tsfg.project.json", proj, &written);
        try writeRel(allocator, io, abs_dir, "src/components.ts", tpl.ECS_COMPONENTS_TS, &written);
        try writeRel(allocator, io, abs_dir, "src/main.ts", tpl.ECS_MAIN_TS, &written);
        try writeRel(allocator, io, abs_dir, "tweaks/live.tweak.json", "{\n  \"components\": {\n    \"Velocity\": {\n      \"vx\": 2.0,\n      \"vy\": -0.5\n    }\n  }\n}\n", &written);
    } else {
        const proj = try allocator.print(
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

    var out: std.ArrayList(u8) = .empty;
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
        const src = try allocator.print(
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
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2,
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

    var out: std.ArrayList(u8) = .empty;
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

fn runVmSingleCallWithInits(
    allocator: std.mem.Allocator,
    mod: *const rt.bytecode.VerifiedModule,
    fn_idx: usize,
    init_fids: []const [32]u8,
    raw_args: []const []const u8,
    fuel: u64,
    unfused: bool,
) !rt.vm.ExecutionOutcome {
    const runtime = try rt.core_rt.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
    defer runtime.destroy();

    var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
    defer call_args.deinit(allocator);
    for (raw_args) |tok| try call_args.append(allocator, try inspector.parseVmArgToken(runtime, tok));

    var str_buf: std.ArrayList(u8) = .empty;
    defer str_buf.deinit(allocator);

    return rt.vm.eval_bytecode_with_inits(
        runtime,
        mod,
        init_fids,
        mod.functions[fn_idx].function_id,
        call_args.items,
        &runtime.capabilities,
        .{
            .semantic_fuel = fuel,
            .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64),
            .use_superinstructions = !unfused,
        },
        &str_buf,
    );
}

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

    var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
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

const AotTimedBench = struct {
    available: bool = false,
    ok: bool = false,
    tag: u16 = 0,
    payload: u64 = 0,
    fuel_consumed: u64 = 0,
    elapsed_ns: u64 = 1000,
};

fn runAotExeBench(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    entry: []const u8,
    raw_args: []const []const u8,
    fuel: u64,
    iters: usize,
    warmup: usize,
) !AotTimedBench {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    const fuel_s = try allocator.print("{d}", .{fuel});
    defer allocator.free(fuel_s);
    const iters_s = try allocator.print("{d}", .{iters});
    defer allocator.free(iters_s);
    const warmup_s = try allocator.print("{d}", .{warmup});
    defer allocator.free(warmup_s);
    var args_joined: ?[]u8 = null;
    defer if (args_joined) |aj| allocator.free(aj);

    try argv.appendSlice(allocator, &.{ exe_path, "--entry", entry, "--fuel", fuel_s, "--bench-iters", iters_s, "--bench-warmup", warmup_s });
    if (raw_args.len > 0) {
        args_joined = try std.mem.join(allocator, ",", raw_args);
        try argv.appendSlice(allocator, &.{ "--args", args_joined.? });
    }

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    const split = ju.splitStdoutJsonLine(cap.stdout);
    const line = std.mem.trim(u8, split.json_line, " \t\r\n");
    if (cap.exit_code != 0 or line.len == 0) return .{ .available = true, .ok = false };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return .{ .available = true, .ok = false };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .available = true, .ok = false };
    const obj = parsed.value.object;
    const status_ok = if (obj.get("status")) |sv| (sv == .string and std.mem.eql(u8, sv.string, "ok")) else false;
    const tag: u16 = if (obj.get("tag")) |tv| (if (tv == .integer and tv.integer >= 0) @intCast(tv.integer) else 0) else 0;
    const fuel_c: u64 = if (obj.get("fuelConsumed")) |fv| (if (fv == .integer and fv.integer >= 0) @intCast(fv.integer) else 0) else 0;
    const el_ns: u64 = if (obj.get("elapsedNs")) |ev| (if (ev == .integer and ev.integer > 0) @intCast(ev.integer) else 1000) else 1000;
    var payload: u64 = 0;
    if (obj.get("u64Str")) |uv| {
        if (uv == .string) payload = std.fmt.parseInt(u64, uv.string, 10) catch 0;
    } else if (obj.get("i32")) |iv| {
        if (iv == .integer) payload = @as(u64, @as(u32, @bitCast(@as(i32, @intCast(iv.integer)))));
    }
    return .{
        .available = true,
        .ok = status_ok,
        .tag = tag,
        .payload = payload,
        .fuel_consumed = fuel_c,
        .elapsed_ns = @max(el_ns, 1000),
    };
}

fn vmMatchesAot(vm_out: rt.vm.ExecutionOutcome, aot_res: AotTimedBench) bool {
    if (!aot_res.available) return true;
    if (!aot_res.ok or vm_out.status != .ok) return false;
    const vm_tag: u16 = @intFromEnum(vm_out.value.tag);
    if (vm_tag != aot_res.tag) return false;
    if (vm_out.fuel_consumed != aot_res.fuel_consumed) return false;
    return switch (vm_out.value.tag) {
        .bool, .i32, .u32, .f32 => (@as(u32, @truncate(vm_out.value.payload)) == @as(u32, @truncate(aot_res.payload))),
        .i64, .u64, .f64 => vm_out.value.payload == aot_res.payload,
        else => true,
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

    var selected: std.ArrayList(tpl.BenchWorkload) = .empty;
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

    const bench_tmp_root = try sdk.tempDirAlloc("tsfgc-bench");
    defer allocator.free(bench_tmp_root);
    const run_dir_name = try allocator.print("run-{d}", .{std.Io.Timestamp.now(io, .real).toMilliseconds()});
    defer allocator.free(run_dir_name);
    const bench_work_dir = try std.fs.path.join(allocator, &.{ bench_tmp_root, run_dir_name });
    defer {
        std.Io.Dir.cwd().deleteTree(io, bench_work_dir) catch {};
        allocator.free(bench_work_dir);
    }

    var report_buf: std.ArrayList(u8) = .empty;
    defer report_buf.deinit(allocator);
    var all_eq = true;
    var any_aot = false;
    var total_fused_ops: u64 = 0;
    var total_predecode_bytes: usize = 0;
    var total_gc_allocs: u64 = 0;
    var speedup_sum: f64 = 0;

    var workloads_json: std.ArrayList(u8) = .empty;
    defer workloads_json.deinit(allocator);
    var table: std.ArrayList(u8) = .empty;
    defer table.deinit(allocator);

    for (selected.items, 0..) |w, wi| {
        const iters = opts.iters orelse w.default_iters;
        const warmup = opts.warmup orelse 1;
        const vpath = try allocator.print("/src/bench_{s}.ts", .{w.id});
        defer allocator.free(vpath);
        const w_dir = try std.fs.path.join(allocator, &.{ bench_work_dir, w.id });
        defer allocator.free(w_dir);

        var aot_art: ?aot_mod.AotArtifact = aot_mod.compileAotArtifact(allocator, io, sdk, &fe, &bridge, .{
            .virtual_source = w.source,
            .virtual_path = vpath,
            .target = rt.platform.TARGET_NAME,
            .entry = w.entry,
            .mode = "exe",
            .profile = "release",
            .emit_pdb = false,
            .emit_also_bytecode = true,
            .out_dir = w_dir,
            .tag = w.id,
        }) catch null;
        defer if (aot_art) |*a| a.deinit();

        var fallback_core: ?core_mod.CompileOutput = null;
        defer if (fallback_core) |*fc| fc.deinit();
        var c_timings = ju.StageTimingsNs{};
        var bc_bytes: []const u8 = &.{};
        var tmeta_bytes: []const u8 = &.{};

        if (aot_art) |*a| {
            bc_bytes = a.bytecode;
            tmeta_bytes = a.tmeta;
            c_timings = a.timings;
        }
        if (bc_bytes.len == 0) {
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
            fallback_core = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
                .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2,
                .bytecode_version = 3,
            });
            const bc_ns = ju.elapsedNs(t_bc, io);
            if (fallback_core.?.status != 0 or fallback_core.?.bytecode.len == 0) {
                try ju.writeStderr(io, "tsfgc bench: core-ir compile failed\n");
                return 2;
            }
            bc_bytes = fallback_core.?.bytecode;
            tmeta_bytes = fallback_core.?.tmeta;
            c_timings = .{
                .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
                .hir_core_ir_ns = fe_res.hir_compile_ns,
                .bytecode_emit_ns = bc_ns,
                .total_ns = ju.elapsedNs(t_comp, io),
            };
        }

        var mod = try rt.bytecode.verifyAndPredecode(allocator, bc_bytes, null);
        defer mod.deinit();
        var meta = try compile_run.parseTmetaExports(allocator, tmeta_bytes, w.entry);
        defer meta.deinit();
        const fn_idx = meta.entry_fn_idx orelse compile_run.resolveEntryFnIndex(&mod, w.entry) orelse return 2;

        var init_fids: std.ArrayList([32]u8) = .empty;
        defer init_fids.deinit(allocator);
        for (meta.init_fn_indices) |ii| {
            if (ii < mod.functions.len and ii != fn_idx) try init_fids.append(allocator, mod.functions[ii].function_id);
        }

        const single_fused = try runVmSingleCallWithInits(allocator, &mod, fn_idx, init_fids.items, w.args, w.fuel, false);
        const single_unfused = try runVmSingleCallWithInits(allocator, &mod, fn_idx, init_fids.items, w.args, w.fuel, true);
        const fused = try runVmInProcessBench(allocator, io, &mod, fn_idx, init_fids.items, w.args, w.fuel, false, iters, warmup);
        const unfused = try runVmInProcessBench(allocator, io, &mod, fn_idx, init_fids.items, w.args, w.fuel, true, iters, warmup);
        const aot_res: AotTimedBench = if (aot_art) |*a| blk: {
            any_aot = true;
            break :blk try runAotExeBench(allocator, io, a.out_path, w.entry, w.args, w.fuel, iters, warmup);
        } else .{};

        const vm_eq = single_fused.status == .ok and
            single_unfused.status == .ok and
            single_fused.value.tag == single_unfused.value.tag and
            single_fused.value.payload == single_unfused.value.payload and
            single_fused.fuel_consumed == single_unfused.fuel_consumed and
            single_fused.instructions_executed == single_unfused.instructions_executed and
            fused.outcome.status == .ok and
            unfused.outcome.status == .ok and
            fused.outcome.value.tag == unfused.outcome.value.tag and
            fused.outcome.value.payload == unfused.outcome.value.payload;
        const aot_eq = vmMatchesAot(single_fused, aot_res);
        const eq_ok = vm_eq and aot_eq;
        if (!eq_ok) all_eq = false;

        const fused_ms = @max(0.001, @as(f64, @floatFromInt(fused.elapsed_ns)) / 1_000_000.0);
        const unfused_ms = @max(0.001, @as(f64, @floatFromInt(unfused.elapsed_ns)) / 1_000_000.0);
        const aot_ms = @max(0.001, @as(f64, @floatFromInt(aot_res.elapsed_ns)) / 1_000_000.0);
        const fused_avg = fused_ms / @as(f64, @floatFromInt(iters));
        const unfused_avg = unfused_ms / @as(f64, @floatFromInt(iters));
        const aot_avg = aot_ms / @as(f64, @floatFromInt(iters));
        const ratio = unfused_ms / fused_ms;
        const aot_ratio = if (aot_res.available) fused_ms / aot_ms else 0.0;
        speedup_sum += ratio;

        const ps = mod.predecode_stats;
        total_fused_ops += ps.superinstructions_fused;
        total_predecode_bytes += ps.total_predecode_bytes;
        total_gc_allocs += fused.gc_allocs;

        if (wi > 0) try workloads_json.append(allocator, ',');
        try workloads_json.print(
            allocator,
            "{{\"id\":\"{s}\",\"title\":\"{s}\",\"category\":\"{s}\",\"equivalence\":{{\"ok\":{s},\"vmFusedVsUnfused\":{s},\"vmVsAot\":{s}}},\"vmFused\":{{\"iters\":{d},\"elapsedMs\":{d:.3},\"avgMs\":{d:.3},\"instructions\":{d},\"fuelConsumed\":{d}}},\"vmUnfused\":{{\"iters\":{d},\"elapsedMs\":{d:.3},\"avgMs\":{d:.3},\"instructions\":{d},\"fuelConsumed\":{d}}},\"aot\":{{\"available\":{s},\"iters\":{d},\"elapsedMs\":{d:.3},\"avgMs\":{d:.3},\"fuelConsumed\":{d}}},\"speedup\":{{\"fusedVsUnfused\":{d:.3},\"aotVsVmFused\":{d:.3}}},\"predecode\":{{\"rawTbcBytes\":{d},\"totalPredecodeBytes\":{d},\"fusedSuperinstructions\":{d}}},\"gc\":{{\"allocCount\":{d},\"minorCollections\":{d},\"majorCollections\":{d},\"liveBytes\":{d}}},\"compileTimingsMs\":",
            .{
                w.id,
                w.title,
                w.category,
                if (eq_ok) "true" else "false",
                if (vm_eq) "true" else "false",
                if (aot_res.available) (if (aot_eq) "true" else "false") else "null",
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
                if (aot_res.available) "true" else "false",
                iters,
                aot_ms,
                aot_avg,
                aot_res.fuel_consumed,
                ratio,
                aot_ratio,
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
            "{s:<20} | {s:<4} | {d:>12.3} | {d:>14.3} | {d:>8.2}x | {d:>7.3} | {d:>9} | {d:>8} | {d:>9} | {d:>10.2}\n",
            .{
                w.id,
                if (eq_ok) "OK" else "FAIL",
                fused_avg,
                unfused_avg,
                ratio,
                if (aot_res.available) aot_avg else 0.0,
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
        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(allocator);
        try hdr.print(
            allocator,
            "tsfgc bench ({s}) — {d} workload(s), equivalence: {s}\nWorkload             | Eq   | VM Fused(ms) | VM Unfused(ms) | Fused/Unf | AOT(ms) | Predec(B) | FusedOps | GC Allocs | Compile(ms)\n---------------------+------+--------------+----------------+-----------+---------+-----------+----------+-----------+-----------\n{s}Summary: fusedSuperinstructions={d}, predecodeBytes={d}, gcAllocs={d}, avgFusedVsUnfused={d:.2}x\n",
            .{
                rt.platform.TARGET_NAME,
                selected.items.len,
                if (all_eq) (if (any_aot) "PASS (VM === AOT)" else "PASS") else "FAIL",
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

pub const PerfettoSpan = struct {
    category: []const u8, name: []const u8, pid: []const u8, tid: u32 = 1,
    ts_ns: u64 = 0, dur_ns: u64 = 0, rows: ?i64 = null, detail_i64: ?i64 = null,
};

pub const PerfettoCounter = struct {
    name: []const u8, ts_ns: u64 = 0, tid: u32 = 1,
    fuel_consumed: ?u64 = null, fuel_limit: ?u64 = null,
    live_bytes: ?u64 = null, arena_bytes: ?u64 = null, value_i64: ?i64 = null,
};

pub const PerfettoTraceInput = struct {
    producer: []const u8 = "tsfgc trace", tier: []const u8 = "vm", entry: []const u8 = "main",
    artifact_sha256: []const u8 = "",
    profiler_events: []const rt.profiler.TraceEvent = &.{},
    extra_spans: []const PerfettoSpan = &.{},
    counters: []const PerfettoCounter = &.{},
};

fn perfettoPidForCategory(cat: []const u8) []const u8 {
    if (std.mem.eql(u8, cat, rt.profiler.CAT_ECS) or std.mem.eql(u8, cat, "ECS")) return "ECS";
    if (std.mem.eql(u8, cat, rt.profiler.CAT_GC) or std.mem.eql(u8, cat, "GC")) return "GC";
    if (std.mem.eql(u8, cat, rt.profiler.CAT_GPU) or std.mem.eql(u8, cat, "GPU")) return "GPU";
    if (std.mem.eql(u8, cat, "compartment") or std.mem.eql(u8, cat, "compartments")) return "Compartments";
    return if (std.mem.eql(u8, cat, rt.profiler.CAT_COMPILE)) "Compile" else "Exec";
}

fn appendOptU64Arg(out: *std.ArrayList(u8), a: std.mem.Allocator, wrote: *bool, key: []const u8, val: ?u64) !void {
    if (val) |v| {
        if (wrote.*) try out.append(a, ',');
        try out.print(a, "\"{s}\":{d}", .{ key, v });
        wrote.* = true;
    }
}

/// Build valid Perfetto / Chrome Trace Event JSON (`displayTimeUnit: "ns"`) from real captured
/// `tsfg_profiler` events, compile/exec spans, and compartment fuel/memory counters.
pub fn buildPerfettoTraceJsonAlloc(a: std.mem.Allocator, input: PerfettoTraceInput) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;
    try out.appendSlice(a, "{\"displayTimeUnit\":\"ns\",\"traceEvents\":[");

    for (input.extra_spans) |sp| {
        if (count > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"cat\":"); try ju.appendJsonString(&out, a, sp.category);
        try out.appendSlice(a, ",\"name\":"); try ju.appendJsonString(&out, a, sp.name);
        try out.print(a, ",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":", .{ sp.ts_ns, sp.dur_ns });
        try ju.appendJsonString(&out, a, sp.pid);
        try out.print(a, ",\"tid\":{d},\"args\":{{", .{sp.tid});
        var wrote = false;
        if (sp.rows) |r| { try out.print(a, "\"rows\":{d}", .{r}); wrote = true; }
        if (sp.detail_i64) |d| { if (wrote) try out.append(a, ','); try out.print(a, "\"detail\":{d}", .{d}); }
        try out.appendSlice(a, "}}");
        count += 1;
    }

    for (input.profiler_events) |ev| {
        if (count > 0) try out.append(a, ',');
        const pid = perfettoPidForCategory(ev.category);
        const ts_ns = ev.ts_us *| 1000;
        const dur_ns = ev.dur_us *| 1000;
        try out.appendSlice(a, "{\"cat\":"); try ju.appendJsonString(&out, a, ev.category);
        try out.appendSlice(a, ",\"name\":"); try ju.appendJsonString(&out, a, ev.name);
        if (std.mem.eql(u8, pid, "Compartments")) {
            try out.print(a, ",\"ph\":\"C\",\"ts\":{d},\"pid\":\"Compartments\",\"tid\":{d},\"args\":{{\"value\":{d}}}}}", .{ ts_ns, ev.tid, ev.detail_i64 });
        } else {
            try out.print(a, ",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":", .{ ts_ns, dur_ns });
            try ju.appendJsonString(&out, a, pid);
            const arg_k: []const u8 = if (std.mem.eql(u8, pid, "ECS")) "rows" else "detail";
            try out.print(a, ",\"tid\":{d},\"args\":{{\"{s}\":{d}}}}}", .{ ev.tid, arg_k, ev.detail_i64 });
        }
        count += 1;
    }

    for (input.counters) |ctr| {
        if (count > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"cat\":\"compartment\",\"name\":"); try ju.appendJsonString(&out, a, ctr.name);
        try out.print(a, ",\"ph\":\"C\",\"ts\":{d},\"pid\":\"Compartments\",\"tid\":{d},\"args\":{{", .{ ctr.ts_ns, ctr.tid });
        var wrote = false;
        try appendOptU64Arg(&out, a, &wrote, "fuelConsumed", ctr.fuel_consumed);
        try appendOptU64Arg(&out, a, &wrote, "fuelLimit", ctr.fuel_limit);
        try appendOptU64Arg(&out, a, &wrote, "gcLiveBytes", ctr.live_bytes);
        try appendOptU64Arg(&out, a, &wrote, "arenaUsedBytes", ctr.arena_bytes);
        if (ctr.value_i64) |vi| { if (wrote) try out.append(a, ','); try out.print(a, "\"value\":{d}", .{vi}); }
        try out.appendSlice(a, "}}");
        count += 1;
    }

    try out.appendSlice(a, "],\"metadata\":{\"producer\":"); try ju.appendJsonString(&out, a, input.producer);
    try out.appendSlice(a, ",\"tier\":"); try ju.appendJsonString(&out, a, input.tier);
    try out.appendSlice(a, ",\"entry\":"); try ju.appendJsonString(&out, a, input.entry);
    try out.appendSlice(a, ",\"artifactSha256\":"); try ju.appendJsonString(&out, a, input.artifact_sha256);
    try out.print(a, ",\"eventCount\":{d}}}}}\n", .{count});
    return out.toOwnedSlice(a);
}

const CapturedExec = struct {
    exit_code: u8, status: rt.vm.OutcomeStatus, fuel_consumed: u64, instructions: u64,
    exec_ns: u64, gc_live_bytes: u64, arena_used_bytes: u64,
    events: []rt.profiler.TraceEvent, result_json: []u8,
    fn deinit(self: *CapturedExec, a: std.mem.Allocator) void {
        a.free(self.events);
        a.free(self.result_json);
    }
};

fn executeBytecodeWithProfiler(
    a: std.mem.Allocator, tbc_bytes: []const u8, entry: []const u8,
    init_fn_indices_hint: []const usize, entry_fn_idx_hint: ?usize,
    raw_args: []const []const u8, param_types_opt: ?[]const []const u8,
    fuel: u64, unfused: bool, io: std.Io,
) !CapturedExec {
    var mod = try rt.bytecode.verifyAndPredecode(a, tbc_bytes, null);
    defer mod.deinit();
    const fn_idx = entry_fn_idx_hint orelse compile_run.resolveEntryFnIndex(&mod, entry) orelse return error.EntryNotFound;
    var norm_args: [][]u8 = &.{};
    defer { for (norm_args) |s| a.free(s); if (norm_args.len > 0) a.free(norm_args); }
    switch (try compile_run.validateAndNormalizeCliArgs(a, raw_args, param_types_opt, entry)) {
        .ok => |list| norm_args = list,
        .reject => |msg| { defer a.free(msg); return error.InvalidArg; },
    }
    var init_fids: std.ArrayList([32]u8) = .empty;
    defer init_fids.deinit(a);
    for (init_fn_indices_hint) |ii| {
        if (ii < mod.functions.len and ii != fn_idx) try init_fids.append(a, mod.functions[ii].function_id);
    }
    const runtime = try rt.core_rt.R06Runtime.create(a, 32 * 1024 * 1024, 65536);
    defer runtime.destroy();
    runtime.trace.setEnabled(true);
    var call_args: std.ArrayList(rt.vm.TypedVal) = .empty;
    defer call_args.deinit(a);
    for (norm_args) |tok| try call_args.append(a, try inspector.parseVmArgToken(runtime, tok));
    var str_buf: std.ArrayList(u8) = .empty;
    defer str_buf.deinit(a);
    const t0 = std.Io.Timestamp.now(io, .awake);
    const res = rt.vm.eval_bytecode_with_inits(runtime, &mod, init_fids.items, mod.functions[fn_idx].function_id, call_args.items, &runtime.capabilities, .{ .semantic_fuel = fuel, .physical_instructions = @max(@as(u64, 10_000_000), fuel *| 64), .use_superinstructions = !unfused }, &str_buf);
    const exec_ns = @max(@as(u64, 1), ju.elapsedNs(t0, io));
    const events_copy = try a.dupe(rt.profiler.TraceEvent, runtime.trace.events.items);
    errdefer a.free(events_copy);
    var rj: std.ArrayList(u8) = .empty;
    errdefer rj.deinit(a);
    try rj.print(a, "{{\"status\":\"{s}\",\"i32\":{d},\"fuelConsumed\":{d},\"instructions\":{d}}}\n", .{ @tagName(res.status), res.value.asI32(), res.fuel_consumed, res.instructions_executed });
    return .{
        .exit_code = if (res.status == .ok) 0 else 2, .status = res.status,
        .fuel_consumed = res.fuel_consumed, .instructions = res.instructions_executed,
        .exec_ns = exec_ns, .gc_live_bytes = runtime.gc.stats.live_bytes,
        .arena_used_bytes = runtime.activeArena().usedBytes(),
        .events = events_copy, .result_json = try rj.toOwnedSlice(a),
    };
}

fn writePerfettoArtifact(
    a: std.mem.Allocator, io: std.Io, pf_path: []const u8, producer: []const u8, tier: []const u8,
    entry: []const u8, artifact_sha: []const u8, snap_ns: u64, hir_ns: u64, bc_ns: u64,
    spirv_bytes: usize, fuel_limit: u64, cap: *const CapturedExec,
) ![]u8 {
    var spans: std.ArrayList(PerfettoSpan) = .empty;
    defer spans.deinit(a);
    var cur_ns: u64 = 0;
    if (snap_ns > 0 or hir_ns > 0 or bc_ns > 0) {
        try spans.append(a, .{ .category = "compile", .name = "compile.frontend_snapshot", .pid = "Compile", .ts_ns = cur_ns, .dur_ns = snap_ns });
        cur_ns += snap_ns;
        try spans.append(a, .{ .category = "compile", .name = "compile.hir_core_ir", .pid = "Compile", .ts_ns = cur_ns, .dur_ns = hir_ns });
        cur_ns += hir_ns;
        try spans.append(a, .{ .category = "compile", .name = "compile.bytecode_emit", .pid = "Compile", .ts_ns = cur_ns, .dur_ns = bc_ns });
        cur_ns += bc_ns;
    }
    if (spirv_bytes > 0) try spans.append(a, .{ .category = "gpu", .name = "gpu.kernel.spirv", .pid = "GPU", .ts_ns = cur_ns, .dur_ns = 0, .detail_i64 = @intCast(spirv_bytes) });
    try spans.append(a, .{ .category = "exec", .name = "exec.entry", .pid = "Exec", .ts_ns = cur_ns, .dur_ns = cap.exec_ns, .detail_i64 = @intCast(cap.instructions) });
    const counters = [_]PerfettoCounter{
        .{ .name = "fuel", .ts_ns = cur_ns + cap.exec_ns, .fuel_consumed = cap.fuel_consumed, .fuel_limit = fuel_limit },
        .{ .name = "memory", .ts_ns = cur_ns + cap.exec_ns, .live_bytes = cap.gc_live_bytes, .arena_bytes = cap.arena_used_bytes },
    };
    const pf_json = try buildPerfettoTraceJsonAlloc(a, .{ .producer = producer, .tier = tier, .entry = entry, .artifact_sha256 = artifact_sha, .profiler_events = cap.events, .extra_spans = spans.items, .counters = &counters });
    defer a.free(pf_json);
    const abs_pf = try ju.resolvePathAlloc(a, io, pf_path);
    errdefer a.free(abs_pf);
    try ju.writeFileBytes(io, abs_pf, pf_json);
    return abs_pf;
}

pub fn runRunCommandWithPerfetto(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths, opts: args_mod.RunOpts) !u8 {
    const pf_path = opts.trace_perfetto orelse return compile_run.runRunCommandCli(allocator, io, sdk, opts);
    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.input_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const em = try allocator.print("r01-d-input: file not found '{s}'\n", .{opts.input_file});
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return 2;
    }
    const fuel = opts.fuel orelse 100_000;
    var bc_owned: ?[]u8 = null;
    defer if (bc_owned) |b| allocator.free(b);
    var core_owned: ?core_mod.CompileOutput = null;
    defer if (core_owned) |*c| c.deinit();
    var meta_owned: ?compile_run.ParsedTmetaExports = null;
    defer if (meta_owned) |*m| m.deinit();
    var snap_ns: u64 = 0;
    var hir_ns: u64 = 0;
    var bc_ns: u64 = 0;
    var bc_bytes: []const u8 = &.{};
    var init_idx: []const usize = &.{};
    var entry_idx: ?usize = null;
    var ptypes: ?[]const []const u8 = null;

    if (std.mem.endsWith(u8, abs_input, ".tbc")) {
        bc_owned = try ju.readFileAlloc(allocator, io, abs_input, 8 * 1024 * 1024);
        bc_bytes = bc_owned.?;
    } else {
        var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
        defer fe.deinit();
        var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
        defer bridge.deinit();
        var fe_res = try fe.compile(.{ .project_root = std.fs.path.dirname(abs_input), .root_file = abs_input, .prefer_binary_hir = true, .emit_timings = true });
        defer fe_res.deinit();
        if (!fe_res.ok) { try ju.writeStderr(io, fe_res.error_message); try ju.writeStderr(io, "\n"); return 2; }
        snap_ns = fe_res.frontend_snapshot_ns;
        hir_ns = fe_res.hir_compile_ns;
        const t_bc = std.Io.Timestamp.now(io, .awake);
        core_owned = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{ .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2, .bytecode_version = 3 });
        bc_ns = ju.elapsedNs(t_bc, io);
        if (core_owned.?.status != 0 or core_owned.?.bytecode.len == 0) { try ju.writeStderr(io, "tsfgc run: bytecode compilation failed\n"); return 2; }
        bc_bytes = core_owned.?.bytecode;
        meta_owned = try compile_run.parseTmetaExports(allocator, core_owned.?.tmeta, opts.entry);
        init_idx = meta_owned.?.init_fn_indices;
        entry_idx = meta_owned.?.entry_fn_idx;
        if (meta_owned.?.param_types.len > 0) ptypes = meta_owned.?.param_types;
    }
    var cap = try executeBytecodeWithProfiler(allocator, bc_bytes, opts.entry, init_idx, entry_idx, opts.args, ptypes, fuel, opts.unfused, io);
    defer cap.deinit(allocator);
    const artifact_sha = try ju.sha256PrefixedAlloc(allocator, bc_bytes);
    defer allocator.free(artifact_sha);
    const abs_pf = try writePerfettoArtifact(allocator, io, pf_path, "tsfgc run --trace-perfetto", "vm", opts.entry, artifact_sha, snap_ns, hir_ns, bc_ns, 0, fuel, &cap);
    allocator.free(abs_pf);
    try ju.writeStdout(io, cap.result_json);
    return cap.exit_code;
}

pub fn runTraceCommand(allocator: std.mem.Allocator, io: std.Io, sdk: *const paths.SdkPaths, opts: args_mod.TraceOpts) !u8 {
    const abs_input = try ju.resolvePathAlloc(allocator, io, opts.ts_file);
    defer allocator.free(abs_input);
    if (!ju.fileExists(io, abs_input)) {
        const em = try allocator.print("r01-d-input: file not found '{s}'\n", .{opts.ts_file});
        defer allocator.free(em);
        try ju.writeStderr(io, em);
        return 2;
    }
    const t_total = std.Io.Timestamp.now(io, .awake);
    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();
    var fe_res = try fe.compile(.{ .project_root = std.fs.path.dirname(abs_input), .root_file = abs_input, .prefer_binary_hir = true, .emit_timings = true });
    defer fe_res.deinit();
    if (!fe_res.ok) { try ju.writeStderr(io, fe_res.error_message); try ju.writeStderr(io, "\n"); return 2; }
    const t_bc = std.Io.Timestamp.now(io, .awake);
    var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{ .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2 | (if (opts.include_gpu) core_mod.EmitFlags.SPIRV else 0), .bytecode_version = 3 });
    defer core_out.deinit();
    const bc_ns = ju.elapsedNs(t_bc, io);
    if (core_out.status != 0 or core_out.bytecode.len == 0) { try ju.writeStderr(io, "tsfgc trace: bytecode compilation failed\n"); return 2; }

    var meta = try compile_run.parseTmetaExports(allocator, core_out.tmeta, opts.entry);
    defer meta.deinit();
    const fuel = opts.fuel orelse 100_000;
    const ptypes: ?[]const []const u8 = if (meta.param_types.len > 0) meta.param_types else null;
    const artifact_sha = try ju.sha256PrefixedAlloc(allocator, core_out.bytecode);
    defer allocator.free(artifact_sha);

    var out_path_abs: ?[]u8 = null;
    defer if (out_path_abs) |p| allocator.free(p);
    var pf_path_abs: ?[]u8 = null;
    defer if (pf_path_abs) |p| allocator.free(p);
    var exit_code: u8 = 0;
    var exec_ns: u64 = 0;
    var exec_status: rt.vm.OutcomeStatus = .ok;
    var exec_fuel_consumed: u64 = 0;
    var exec_instructions: u64 = 0;
    var cap_opt: ?CapturedExec = null;
    defer if (cap_opt) |*c| c.deinit(allocator);

    if (opts.trace_perfetto != null) {
        cap_opt = try executeBytecodeWithProfiler(allocator, core_out.bytecode, opts.entry, meta.init_fn_indices, meta.entry_fn_idx, opts.args, ptypes, fuel, false, io);
        const cap = &cap_opt.?;
        exit_code = cap.exit_code; exec_ns = cap.exec_ns; exec_status = cap.status;
        exec_fuel_consumed = cap.fuel_consumed; exec_instructions = cap.instructions;
    } else {
        const t_exec = std.Io.Timestamp.now(io, .awake);
        const exec = try compile_run.executeBytecodeInProcess(allocator, io, core_out.bytecode, opts.entry, meta.init_fn_indices, meta.entry_fn_idx, opts.args, ptypes, fuel, false, null, null, null);
        defer allocator.free(exec.result_json);
        exec_ns = ju.elapsedNs(t_exec, io); exit_code = exec.exit_code; exec_status = exec.status;
        exec_fuel_consumed = exec.fuel_consumed; exec_instructions = exec.instructions;
    }

    if (opts.out_path) |op| {
        const snap_us = fe_res.frontend_snapshot_ns / 1000;
        const hir_us = fe_res.hir_compile_ns / 1000;
        const bc_us = bc_ns / 1000;
        const exec_us = @max(@as(u64, 1), exec_ns / 1000);
        var cur_us: u64 = 0;
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(allocator);
        try doc.print(allocator, "{{\"displayTimeUnit\":\"ms\",\"metadata\":{{\"producer\":\"tsfgc trace\",\"tier\":\"{s}\",\"entry\":\"{s}\",\"artifactSha256\":\"{s}\"}},\"traceEvents\":[", .{ opts.tier, opts.entry, artifact_sha });
        try doc.print(allocator, "{{\"name\":\"compile.frontend_snapshot\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, snap_us }); cur_us += @max(snap_us, 1);
        try doc.print(allocator, "{{\"name\":\"compile.hir_core_ir\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, hir_us }); cur_us += @max(hir_us, 1);
        try doc.print(allocator, "{{\"name\":\"compile.bytecode_emit\",\"cat\":\"compile\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":1,\"tid\":1}},", .{ cur_us, bc_us }); cur_us += @max(bc_us, 1);
        if (opts.include_gpu) { try doc.print(allocator, "{{\"name\":\"gpu.kernel.spirv\",\"cat\":\"gpu\",\"ph\":\"X\",\"ts\":{d},\"dur\":1,\"pid\":3,\"tid\":1,\"args\":{{\"spirvBytes\":{d}}}}},", .{ cur_us, core_out.spirv.len }); cur_us += 1; }
        try doc.print(allocator, "{{\"name\":\"exec.{s}.{s}\",\"cat\":\"exec\",\"ph\":\"X\",\"ts\":{d},\"dur\":{d},\"pid\":2,\"tid\":1,\"args\":{{\"tier\":\"{s}\",\"entry\":\"{s}\",\"status\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d}}}}},", .{ opts.tier, opts.entry, cur_us, exec_us, opts.tier, opts.entry, @tagName(exec_status), exec_fuel_consumed, exec_instructions }); cur_us += exec_us;
        try doc.print(allocator, "{{\"name\":\"gc.cycle_summary\",\"cat\":\"gc\",\"ph\":\"X\",\"ts\":{d},\"dur\":1,\"pid\":2,\"tid\":2}}]}}\n", .{cur_us});
        out_path_abs = try ju.resolvePathAlloc(allocator, io, op);
        try ju.writeFileBytes(io, out_path_abs.?, doc.items);
    }
    if (opts.trace_perfetto) |pf_path| {
        pf_path_abs = try writePerfettoArtifact(allocator, io, pf_path, "tsfgc trace --trace-perfetto", opts.tier, opts.entry, artifact_sha, fe_res.frontend_snapshot_ns, fe_res.hir_compile_ns, bc_ns, if (opts.include_gpu) core_out.spirv.len else 0, fuel, &cap_opt.?);
    }
    const timings = ju.StageTimingsNs{ .frontend_snapshot_ns = fe_res.frontend_snapshot_ns, .hir_core_ir_ns = fe_res.hir_compile_ns, .bytecode_emit_ns = bc_ns, .total_ns = ju.elapsedNs(t_total, io) };
    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(allocator);
    try summary.print(allocator, "{{\"status\":\"{s}\",\"tier\":\"{s}\",\"entry\":\"{s}\"", .{ if (exit_code == 0) "ok" else "error", opts.tier, opts.entry });
    if (out_path_abs) |op| { try summary.appendSlice(allocator, ",\"outPath\":"); try ju.appendJsonString(&summary, allocator, op); }
    if (pf_path_abs) |pp| { try summary.appendSlice(allocator, ",\"perfettoPath\":"); try ju.appendJsonString(&summary, allocator, pp); }
    try summary.print(allocator, ",\"artifactSha256\":\"{s}\",\"timingsMs\":", .{artifact_sha});
    try timings.appendJson(&summary, allocator);
    try summary.appendSlice(allocator, "}\n");
    try ju.writeStdout(io, summary.items);
    return exit_code;
}

test "buildPerfettoTraceJsonAlloc emits valid Perfetto JSON across all 5 event track categories" {
    const alloc = std.testing.allocator;
    var rec = rt.profiler.TraceRecorder.init(alloc, true);
    defer rec.deinit();
    rec.recordDurationUs(rt.profiler.CAT_ECS, "ecs.wave_0", 10, 40, 1024);
    rec.recordDurationUs(rt.profiler.CAT_ECS, "@physics.integrate", 15, 25, 512);
    rec.recordDurationUs(rt.profiler.CAT_GC, "gc_minor_evacuate", 60, 18, 4096);
    rec.recordDurationUs(rt.profiler.CAT_GPU, "gpu.compute.boids", 90, 55, 2048);
    rec.recordDurationUs("compartment", "fuel_used", 145, 0, 1234);
    const counters = [_]PerfettoCounter{
        .{ .name = "fuel", .ts_ns = 150_000, .fuel_consumed = 1234, .fuel_limit = 10_000 },
        .{ .name = "memory", .ts_ns = 150_000, .live_bytes = 8192, .arena_bytes = 2048 },
    };
    const json_bytes = try buildPerfettoTraceJsonAlloc(alloc, .{
        .producer = "tsfgc trace --trace-perfetto", .tier = "vm", .entry = "tick",
        .artifact_sha256 = "sha256:test", .profiler_events = rec.events.items, .counters = &counters,
    });
    defer alloc.free(json_bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("ns", root.get("displayTimeUnit").?.string);
    try std.testing.expect(root.get("metadata").? == .object);
    var flags: u8 = 0;
    for (root.get("traceEvents").?.array.items) |ev| {
        const o = ev.object;
        const pid = o.get("pid").?.string;
        const ph = o.get("ph").?.string;
        const name = o.get("name").?.string;
        if (std.mem.eql(u8, pid, "ECS") and std.mem.eql(u8, ph, "X") and std.mem.eql(u8, name, "ecs.wave_0")) flags |= 1;
        if (std.mem.eql(u8, pid, "ECS") and std.mem.eql(u8, ph, "X") and std.mem.eql(u8, name, "@physics.integrate") and o.get("args").?.object.get("rows").?.integer == 512) flags |= 2;
        if (std.mem.eql(u8, pid, "GC") and std.mem.eql(u8, ph, "X")) flags |= 4;
        if (std.mem.eql(u8, pid, "Compartments") and std.mem.eql(u8, ph, "C")) flags |= 8;
        if (std.mem.eql(u8, pid, "GPU") and std.mem.eql(u8, ph, "X")) flags |= 16;
    }
    try std.testing.expectEqual(@as(u8, 31), flags);
}
