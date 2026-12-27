// SPDX-License-Identifier: MIT
//! Standalone Zero-Compiler-Dependency Zig R05 Predecoded Register VM CLI (`tsfg-vm.exe`).
//! Accepts `TSFGR05B` binary bytecode on stdin, runs strict pre-load verification,
//! and executes requests exclusively via `r05-vm.eval_bytecode_with_inits` on `r06-runtime.R06Runtime`.
//! Supports multi-module `--init-fns`, live VM `--breakpoint-pc` / `--breakpoint-offset` / `--debug-step`,
//! and real Win32 QPC `--profile-trace` Chrome Trace JSON output.
const std = @import("std");
const bc = @import("tsfg-bytecode.zig");
const vm = @import("tsfg-vm.zig");
const rt_mod = @import("tsfg-core-runtime.zig");
const platform = @import("tsfg-platform.zig");

fn writeFilePath(io: std.Io, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var write_buf: [4096]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    const stdout_file = std.Io.File.stdout();
    var write_buf: [4096]u8 = undefined;
    var writer = stdout_file.writer(io, &write_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn readStdinAll(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const stdin_file = std.Io.File.stdin();
    var read_buf: [4096]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);
    return reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024));
}

fn parseVmArgToken(rt: *rt_mod.R06Runtime, tok: []const u8) !vm.TypedVal {
    if (std.mem.eql(u8, tok, "undefined")) return vm.TypedVal.undef();
    if (std.mem.eql(u8, tok, "null")) return vm.TypedVal.nullVal();
    if (std.mem.eql(u8, tok, "true")) return vm.TypedVal.fromBool(true);
    if (std.mem.eql(u8, tok, "false")) return vm.TypedVal.fromBool(false);
    if (std.mem.startsWith(u8, tok, "bool:")) {
        const v = tok[5..];
        if (std.mem.eql(u8, v, "true")) return vm.TypedVal.fromBool(true);
        if (std.mem.eql(u8, v, "false")) return vm.TypedVal.fromBool(false);
        return error.InvalidCharacter;
    }
    if (std.mem.startsWith(u8, tok, "f64:")) {
        const f = try std.fmt.parseFloat(f64, tok[4..]);
        return vm.TypedVal.fromF64Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "f32:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        return vm.TypedVal.fromF32Bits(@bitCast(f));
    }
    if (std.mem.startsWith(u8, tok, "f16:")) {
        const f = try std.fmt.parseFloat(f32, tok[4..]);
        const h: f16 = @floatCast(f);
        const f32v: f32 = @floatCast(h);
        return vm.TypedVal.fromF32Bits(@bitCast(f32v));
    }
    if (std.mem.startsWith(u8, tok, "i8:")) {
        const n = try std.fmt.parseInt(i8, tok[3..], 10);
        return vm.TypedVal.fromI32(n);
    }
    if (std.mem.startsWith(u8, tok, "i16:")) {
        const n = try std.fmt.parseInt(i16, tok[4..], 10);
        return vm.TypedVal.fromI32(n);
    }
    if (std.mem.startsWith(u8, tok, "i32:")) {
        const n = try std.fmt.parseInt(i32, tok[4..], 10);
        return vm.TypedVal.fromI32(n);
    }
    if (std.mem.startsWith(u8, tok, "i64:")) {
        const n = try std.fmt.parseInt(i64, tok[4..], 10);
        return vm.TypedVal.fromI64(n);
    }
    if (std.mem.startsWith(u8, tok, "isize:")) {
        const n = try std.fmt.parseInt(i64, tok[6..], 10);
        return vm.TypedVal.fromI64(n);
    }
    if (std.mem.startsWith(u8, tok, "u8:")) {
        const n = try std.fmt.parseInt(u8, tok[3..], 10);
        return vm.TypedVal.fromU32(n);
    }
    if (std.mem.startsWith(u8, tok, "u16:")) {
        const n = try std.fmt.parseInt(u16, tok[4..], 10);
        return vm.TypedVal.fromU32(n);
    }
    if (std.mem.startsWith(u8, tok, "u32:")) {
        const n = try std.fmt.parseInt(u32, tok[4..], 10);
        return vm.TypedVal.fromU32(n);
    }
    if (std.mem.startsWith(u8, tok, "u64:")) {
        const n = try std.fmt.parseInt(u64, tok[4..], 10);
        return vm.TypedVal.fromU64(n);
    }
    if (std.mem.startsWith(u8, tok, "usize:")) {
        const n = try std.fmt.parseInt(u64, tok[6..], 10);
        return vm.TypedVal.fromU64(n);
    }
    if (std.mem.startsWith(u8, tok, "string:")) {
        const sobj = try rt.allocStringUtf8(tok[7..]);
        return vm.TypedVal.fromStringObj(sobj);
    }
    const n = try std.fmt.parseInt(i32, tok, 10);
    return vm.TypedVal.fromI32(n);
}

fn appendFusionBreakdownJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, h: bc.predecode.FusionHistogram) !void {
    try out.print(
        allocator,
        "{{\"addI32Imm\":{d},\"subMulI32Imm\":{d},\"localArithMov\":{d},\"brIfCmp\":{d},\"fuelBrIfCmp\":{d},\"forIncLtBackedge\":{d},\"spanGetConst\":{d},\"spanGetAdd\":{d},\"fieldGetIcArith\":{d},\"fieldIncIc\":{d},\"ecsColGetArith\":{d},\"arith2\":{d}}}",
        .{
            h.add_i32_imm,
            h.sub_mul_i32_imm,
            h.local_arith_mov,
            h.br_if_cmp,
            h.fuel_br_if_cmp,
            h.for_inc_lt_backedge,
            h.span_get_const,
            h.span_get_add,
            h.field_get_ic_arith,
            h.field_inc_ic,
            h.ecs_col_get_arith,
            h.arith2,
        },
    );
}

fn pinProcessToCpu(cpu_idx: u32) void {
    const builtin = @import("builtin");
    if (cpu_idx >= 64) return;
    if (builtin.target.os.tag == .windows) {
        const Win = struct {
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
            extern "kernel32" fn SetProcessAffinityMask(hProcess: *anyopaque, dwProcessAffinityMask: usize) callconv(.winapi) i32;
        };
        const mask: usize = @as(usize, 1) << @intCast(cpu_idx);
        _ = Win.SetProcessAffinityMask(Win.GetCurrentProcess(), mask);
    } else if (builtin.target.os.tag == .linux) {
        var set: [128 / @sizeOf(usize)]usize = @splat(0);
        set[0] = @as(usize, 1) << @intCast(cpu_idx);
        _ = std.os.linux.syscall3(.sched_setaffinity, 0, @sizeOf(@TypeOf(set)), @intFromPtr(&set));
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        const usage = "tsfg-vm usage (reads .tbc bytecode module from stdin):\n  --verify-only [--emit-opt-goals[=<path>]]\n  --emit-opt-goals[=<path>]\n  --run <fn_idx> [--unfused] [--no-fuel] [--stencil] [--gc-stress] [--pin-cpu N] [--fuel N] [--init-fn i | --init-fns i0,i1] [--args a,b] [--breakpoint-pc P] [--breakpoint-offset O] [--debug-step] [--profile-trace] [--emit-opt-goals[=<path>]]\n  --bench <fn_idx> <iters> [--unfused] [--no-fuel] [--stencil] [--gc-stress] [--pin-cpu N] [--fuel N] [--warmup W] [--init-fn i | --init-fns i0,i1] [--args a,b] [--emit-opt-goals[=<path>]]\n";
        if (args.len >= 2) {
            try writeStdout(io, usage);
            return;
        }
        std.debug.print("r05-vm-usage: {s}", .{usage});
        std.process.exit(2);
    }

    const bytes = readStdinAll(allocator, io) catch |err| {
        std.debug.print("r05-vm-stdin: {s}\n", .{@errorName(err)});
        std.process.exit(3);
    };
    defer allocator.free(bytes);

    var mod = bc.verifyAndPredecode(allocator, bytes, null) catch |err| {
        std.debug.print("r05-verify-reject:{s}\n", .{@errorName(err)});
        std.process.exit(4);
    };
    defer mod.deinit();

    var opt_goals_path: ?[]const u8 = null;
    var opt_goals_stdout = false;
    {
        var oi: usize = 1;
        while (oi < args.len) : (oi += 1) {
            const oa = args[oi];
            if (std.mem.startsWith(u8, oa, "--emit-opt-goals=")) {
                const p = oa["--emit-opt-goals=".len..];
                if (p.len == 0 or std.mem.eql(u8, p, "-")) opt_goals_stdout = true else opt_goals_path = p;
            } else if (std.mem.eql(u8, oa, "--emit-opt-goals")) {
                if (oi + 1 < args.len and !std.mem.startsWith(u8, args[oi + 1], "--")) {
                    oi += 1;
                    if (std.mem.eql(u8, args[oi], "-")) opt_goals_stdout = true else opt_goals_path = args[oi];
                } else {
                    opt_goals_stdout = true;
                }
            }
        }
    }
    if (opt_goals_path != null or opt_goals_stdout) {
        const goals_json = try bc.predecode.emitVmOptGoalsJsonAlloc(allocator, &mod);
        defer allocator.free(goals_json);
        if (opt_goals_path) |gp| {
            try writeFilePath(io, gp, goals_json);
        }
        if (std.mem.eql(u8, args[1], "--emit-opt-goals") or std.mem.startsWith(u8, args[1], "--emit-opt-goals=")) {
            if (opt_goals_stdout) try writeStdout(io, goals_json);
            return;
        }
    }

    if (std.mem.eql(u8, args[1], "--verify-only")) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        const ps = mod.predecode_stats;
        try out.print(
            allocator,
            "{{\"status\":\"verified\",\"version\":{d},\"functions\":{d},\"types\":{d},\"fusedSuperinstructions\":{d},\"rawTbcBytes\":{d},\"hotUnfusedBytes\":{d},\"hotFusedBytes\":{d},\"coldSideTableBytes\":{d},\"predecodeBytes\":{d},\"unfusedInstCount\":{d},\"fusedInstCount\":{d},\"fusionSkippedByTarget\":{d},\"fusionBreakdown\":",
            .{
                mod.version,
                mod.functions.len,
                mod.type_table.len,
                ps.superinstructions_fused,
                ps.raw_tbc_bytes,
                ps.hot_unfused_bytes,
                ps.hot_fused_bytes,
                ps.cold_side_table_bytes,
                ps.total_predecode_bytes,
                ps.unfused_inst_count,
                ps.fused_inst_count,
                ps.fusion_skipped_by_target,
            },
        );
        try appendFusionBreakdownJson(&out, allocator, ps.fusion_counts);
        try out.appendSlice(allocator, "}\n");
        try writeStdout(io, out.items);
        return;
    }

    var unfused = false;
    var no_fuel = false;
    var gc_stress = false;
    var use_stencil = false;
    var no_tile_simd = false;
    var env_buf: [16]u8 = undefined;
    if (platform.getEnvBuf("TSFG_VM_STENCIL", &env_buf)) |env_val| {
        if (std.mem.eql(u8, env_val, "1")) use_stencil = true;
    }
    var fuel: u64 = 100_000;
    var warmup_iters: usize = 0;
    var profile_trace = false;
    var debug_step = false;
    var init_fn_indices: std.ArrayList(usize) = .empty;
    defer init_fn_indices.deinit(allocator);
    var breakpoints: std.ArrayList(vm.DebugBreakpoint) = .empty;
    defer breakpoints.deinit(allocator);
    var raw_arg_tokens: std.ArrayList([]const u8) = .empty;
    defer raw_arg_tokens.deinit(allocator);
    var call_args: std.ArrayList(vm.TypedVal) = .empty;
    defer call_args.deinit(allocator);

    var ai: usize = 3;
    const is_bench = std.mem.eql(u8, args[1], "--bench");
    const bench_iters: usize = if (is_bench and args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 1;
    if (is_bench) ai = 4;

    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--unfused")) {
            unfused = true;
        } else if (std.mem.eql(u8, args[ai], "--no-fuel")) {
            no_fuel = true;
        } else if (std.mem.eql(u8, args[ai], "--gc-stress")) {
            gc_stress = true;
        } else if (std.mem.eql(u8, args[ai], "--stencil")) {
            use_stencil = true;
        } else if (std.mem.eql(u8, args[ai], "--no-tile-simd")) {
            no_tile_simd = true;
        } else if (std.mem.eql(u8, args[ai], "--pin-cpu") and ai + 1 < args.len) {
            ai += 1;
            const cpu_idx = try std.fmt.parseInt(u32, args[ai], 10);
            pinProcessToCpu(cpu_idx);
        } else if (std.mem.eql(u8, args[ai], "--profile-trace")) {
            profile_trace = true;
        } else if (std.mem.eql(u8, args[ai], "--debug-step")) {
            debug_step = true;
        } else if (std.mem.eql(u8, args[ai], "--breakpoint-pc") and ai + 1 < args.len) {
            ai += 1;
            const pc_bp = try std.fmt.parseInt(u32, args[ai], 10);
            try breakpoints.append(allocator, .{ .pc = pc_bp });
        } else if (std.mem.eql(u8, args[ai], "--breakpoint-offset") and ai + 1 < args.len) {
            ai += 1;
            const off_bp = try std.fmt.parseInt(u32, args[ai], 10);
            try breakpoints.append(allocator, .{ .source_offset = off_bp });
        } else if (std.mem.eql(u8, args[ai], "--fuel") and ai + 1 < args.len) {
            ai += 1;
            fuel = try std.fmt.parseInt(u64, args[ai], 10);
        } else if (std.mem.eql(u8, args[ai], "--warmup") and ai + 1 < args.len) {
            ai += 1;
            warmup_iters = try std.fmt.parseInt(usize, args[ai], 10);
        } else if (std.mem.eql(u8, args[ai], "--init-fn") and ai + 1 < args.len) {
            ai += 1;
            try init_fn_indices.append(allocator, try std.fmt.parseInt(usize, args[ai], 10));
        } else if (std.mem.eql(u8, args[ai], "--init-fns") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                try init_fn_indices.append(allocator, try std.fmt.parseInt(usize, tok, 10));
            }
        } else if (std.mem.startsWith(u8, args[ai], "--emit-opt-goals=")) {
            // handled pre-dispatch
        } else if (std.mem.eql(u8, args[ai], "--emit-opt-goals")) {
            if (ai + 1 < args.len and !std.mem.startsWith(u8, args[ai + 1], "--")) ai += 1;
        } else if (std.mem.eql(u8, args[ai], "--args") and ai + 1 < args.len) {
            ai += 1;
            var it = std.mem.splitScalar(u8, args[ai], ',');
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                try raw_arg_tokens.append(allocator, tok);
            }
        }
    }

    const fn_idx = try std.fmt.parseInt(usize, args[2], 10);
    if (fn_idx >= mod.functions.len) {
        std.debug.print("r05-vm-fn-oob\n", .{});
        std.process.exit(5);
    }

    var init_fids: std.ArrayList([32]u8) = .empty;
    defer init_fids.deinit(allocator);
    for (init_fn_indices.items) |ii| {
        if (ii >= mod.functions.len) {
            std.debug.print("r05-vm-init-fn-oob\n", .{});
            std.process.exit(5);
        }
        try init_fids.append(allocator, mod.functions[ii].function_id);
    }

    const rt = try rt_mod.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
    defer rt.destroy();
    if (profile_trace) rt.trace.setEnabled(true);
    if (gc_stress) rt.gc.gc_stress_mode = true;

    for (raw_arg_tokens.items) |tok| {
        try call_args.append(allocator, try parseVmArgToken(rt, tok));
    }

    if (is_bench) {
        const bench_limits = vm.RequestLimits{
            .semantic_fuel = fuel,
            .physical_instructions = if (no_fuel) std.math.maxInt(u64) else @max(@as(u64, 10_000_000), fuel *| 256),
            .use_superinstructions = !unfused,
            .enable_fuel_metering = !no_fuel,
            .enable_stencil = use_stencil,
            .enable_tile_simd = !no_tile_simd,
            .gc_stress_interval = if (gc_stress) 1 else 0,
        };
        const inst = try vm.VmInstance.create(rt, &mod, &rt.capabilities, bench_limits);
        defer inst.destroy();
        for (init_fids.items) |init_id| {
            const init_out = inst.callFunction(init_id, &.{}, bench_limits, null);
            if (init_out.status != .ok) {
                std.debug.print("r05-vm-bench-init-fail:{s}\n", .{init_out.code});
                std.process.exit(6);
            }
        }
        const target_fid = mod.functions[fn_idx].function_id;
        for (0..warmup_iters) |_| {
            _ = inst.callFunction(target_fid, call_args.items, bench_limits, null);
        }
        const gc_allocs_before = rt.gc.next_id;
        const gc_minor_before = rt.gc.stats.minor_collections;
        const gc_major_before = rt.gc.stats.major_collections;

        const timer = std.Io.Timestamp.now(io, .awake);
        var last_out = vm.ExecutionOutcome{ .status = .ok };
        for (0..bench_iters) |_| {
            last_out = inst.callFunction(target_fid, call_args.items, bench_limits, null);
        }
        const elapsed_ns = timer.untilNow(io, .awake).toNanoseconds();
        const gc_allocs = rt.gc.next_id - gc_allocs_before;
        const gc_minor = rt.gc.stats.minor_collections - gc_minor_before;
        const gc_major = rt.gc.stats.major_collections - gc_major_before;
        const ps = mod.predecode_stats;
        const expanded_bytes = ps.total_predecode_bytes;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(
            allocator,
            "{{\"mode\":\"{s}\",\"iters\":{d},\"status\":\"{s}\",\"tag\":{d},\"value\":{d},\"i32\":{d},\"i64Str\":\"{d}\",\"u32\":{d},\"u64Str\":\"{d}\",\"f32Bits\":\"{x:0>8}\",\"f64Bits\":\"{x:0>16}\",\"bool\":{},\"code\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d},\"elapsedNs\":{d},\"fusedOps\":{d},\"expandedBytes\":{d},\"rawTbcBytes\":{d},\"hotUnfusedBytes\":{d},\"hotFusedBytes\":{d},\"coldSideTableBytes\":{d},\"predecodeBytes\":{d},\"fusionSkippedByTarget\":{d},\"gcAllocCount\":{d},\"gcMinorCollections\":{d},\"gcMajorCollections\":{d},\"gcLiveBytes\":{d},\"vecStoreAllocs\":{d},",
            .{
                if (unfused) "unfused" else "fused",
                bench_iters,
                @tagName(last_out.status),
                @intFromEnum(last_out.value.tag),
                last_out.value.asI32(),
                last_out.value.asI32(),
                last_out.value.asI64(),
                last_out.value.asU32(),
                last_out.value.asU64(),
                @as(u32, @truncate(last_out.value.payload)),
                last_out.value.payload,
                last_out.value.payload != 0,
                last_out.code,
                last_out.fuel_consumed,
                last_out.instructions_executed,
                elapsed_ns,
                ps.superinstructions_fused,
                expanded_bytes,
                ps.raw_tbc_bytes,
                ps.hot_unfused_bytes,
                ps.hot_fused_bytes,
                ps.cold_side_table_bytes,
                ps.total_predecode_bytes,
                ps.fusion_skipped_by_target,
                gc_allocs,
                gc_minor,
                gc_major,
                rt.gc.stats.live_bytes,
                rt.vec_store.getAllocCount(),
            },
        );
        try out.print(
            allocator,
            "\"stencilCompiledFns\":{d},\"stencilTotalFns\":{d},\"stencilCompileNs\":{d},\"stencilFastBytes\":{d},\"stencilColdBytes\":{d},\"fusionBreakdown\":",
            .{
                inst.stencil_cache.compiled_fns,
                inst.stencil_cache.total_fns,
                inst.stencil_cache.compile_ns,
                inst.stencil_cache.fast_code_bytes,
                inst.stencil_cache.cold_code_bytes,
            },
        );
        try appendFusionBreakdownJson(&out, allocator, ps.fusion_counts);
        try out.appendSlice(allocator, "}\n");
        try writeStdout(io, out.items);
        return;
    }

    var debug_hook = vm.DebugHook{
        .breakpoints = breakpoints.items,
        .step_all = debug_step,
    };
    defer debug_hook.deinit(allocator);
    const use_debug = debug_step or breakpoints.items.len > 0;

    var str_buf: std.ArrayList(u8) = .empty;
    defer str_buf.deinit(allocator);
    const gc_allocs_run_before = rt.gc.next_id;
    const res = vm.eval_bytecode_with_inits(rt, &mod, init_fids.items, mod.functions[fn_idx].function_id, call_args.items, &rt.capabilities, .{
        .semantic_fuel = fuel,
        .physical_instructions = if (no_fuel) std.math.maxInt(u64) else @max(@as(u64, 10_000_000), fuel *| 256),
        .use_superinstructions = !unfused,
        .enable_fuel_metering = !no_fuel,
        .enable_stencil = use_stencil,
        .enable_tile_simd = !no_tile_simd,
        .gc_stress_interval = if (gc_stress) 1 else 0,
        .debug_hook = if (use_debug) &debug_hook else null,
    }, &str_buf);
    const gc_allocs_run = rt.gc.next_id - gc_allocs_run_before;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"{s}\",\"tag\":{d},\"i32\":{d},\"i64\":{d},\"i64Str\":\"{d}\",\"u32\":{d},\"u64\":{d},\"u64Str\":\"{d}\",\"f32Bits\":\"{x:0>8}\",\"f64Bits\":\"{x:0>16}\",\"bool\":{},\"str\":",
        .{
            @tagName(res.status),
            @intFromEnum(res.value.tag),
            res.value.asI32(),
            res.value.asI64(),
            res.value.asI64(),
            res.value.asU32(),
            res.value.asU64(),
            res.value.asU64(),
            @as(u32, @truncate(res.value.payload)),
            res.value.payload,
            res.value.payload != 0,
        },
    );
    try out.append(allocator, '"');
    for (str_buf.items) |ch| {
        if (ch == '"' or ch == '\\') {
            try out.append(allocator, '\\');
            try out.append(allocator, ch);
        } else if (ch == '\n') {
            try out.appendSlice(allocator, "\\n");
        } else if (ch == '\r') {
            try out.appendSlice(allocator, "\\r");
        } else if (ch == '\t') {
            try out.appendSlice(allocator, "\\t");
        } else {
            try out.append(allocator, ch);
        }
    }
    const ps_run = mod.predecode_stats;
    try out.print(
        allocator,
        "\",\"code\":\"{s}\",\"fuelConsumed\":{d},\"instructions\":{d},\"sourceStart\":{d},\"sourceEnd\":{d},\"gcAllocCount\":{d},\"gcAllocDelta\":{d},\"gcMinorCollections\":{d},\"gcMajorCollections\":{d},\"gcLiveBytes\":{d},\"vecStoreAllocs\":{d},\"arenaUsedBytes\":{d},\"arenaPeakBytes\":{d},\"predecodeBytes\":{d},\"hotUnfusedBytes\":{d},\"hotFusedBytes\":{d},\"coldSideTableBytes\":{d},\"fusedSuperinstructions\":{d}",
        .{
            res.code,
            res.fuel_consumed,
            res.instructions_executed,
            res.source_start,
            res.source_end,
            gc_allocs_run,
            res.gc_alloc_delta,
            rt.gc.stats.minor_collections,
            rt.gc.stats.major_collections,
            rt.gc.stats.live_bytes,
            rt.vec_store.getAllocCount(),
            rt.activeArena().usedBytes(),
            rt.activeArena().peakBytes(),
            ps_run.total_predecode_bytes,
            ps_run.hot_unfused_bytes,
            ps_run.hot_fused_bytes,
            ps_run.cold_side_table_bytes,
            ps_run.superinstructions_fused,
        },
    );
    if (use_debug) {
        try out.appendSlice(allocator, ",\"debugPauses\":[");
        for (debug_hook.events.items, 0..) |ev, ei| {
            if (ei > 0) try out.append(allocator, ',');
            try out.print(
                allocator,
                "{{\"fnIdx\":{d},\"pc\":{d},\"sourceStart\":{d},\"sourceEnd\":{d},\"depth\":{d},\"locals\":[",
                .{ ev.fn_idx, ev.pc, ev.source_start, ev.source_end, ev.call_depth },
            );
            for (0..ev.local_count) |li| {
                if (li > 0) try out.append(allocator, ',');
                const loc = ev.locals[li];
                try out.print(allocator, "{{\"reg\":{d},\"tag\":{d},\"i32\":{d}}}", .{ loc.reg, @intFromEnum(loc.tag), loc.i32_val });
            }
            try out.appendSlice(allocator, "]}");
        }
        try out.append(allocator, ']');
    }
    if (profile_trace) {
        const trace_json = try rt.trace.toChromeTraceJsonAlloc(allocator);
        defer allocator.free(trace_json);
        try out.appendSlice(allocator, ",\"trace\":");
        try out.appendSlice(allocator, trace_json);
    }
    try out.appendSlice(allocator, "}\n");
    try writeStdout(io, out.items);
}
