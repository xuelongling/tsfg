// SPDX-License-Identifier: MIT
//! R11 Production Vulkan 1.3 Lavapipe GPU Execution CLI (`tsfg-r11-gpu.exe`).
//! Supports TWO modes:
//!   1. Legacy 6-Arg Mode (100% backward compatible):
//!        tsfg-r11-gpu.exe <vulkan-1.dll> <lvp_icd.json> <v1.spv> <v2.spv> <out_v1.bin> <out_v2.bin>
//!   2. Arbitrary Multi-Binding Dispatch Spec Mode (compatible with `tsfgHirGpuKernel.bindings` + MLIR SPIR-V):
//!        tsfg-r11-gpu.exe --dispatch-spec <spec.json>
//!        tsfg-r11-gpu.exe --dispatch-spec-stdin
//!      Executes arbitrary `StorageBuffer<T>` readonly/readwrite + `UniformBuffer<T>` + PushConstant
//!      SPIR-V 1.3 compute kernels with fence-guarded `GpuKernelCell` hot-reload on Lavapipe!
//!   3. Multi-Pass 3D Compute Pipeline Mode (E6 `dispatchMultiPass` with `VkBufferMemoryBarrier`):
//!        tsfg-r11-gpu.exe --multi-pass-spec <spec.json>
//!        tsfg-r11-gpu.exe --multi-pass-spec-stdin
const std = @import("std");
const gpu = @import("vulkan-gpu.zig");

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
    return reader.interface.allocRemaining(allocator, .limited(16 * 1024 * 1024));
}

fn jsonAsF64(val: std.json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| try std.fmt.parseFloat(f64, s),
        else => error.InvalidSpecValue,
    };
}

fn jsonAsU64(val: std.json.Value) !u64 {
    return switch (val) {
        .integer => |i| if (i < 0) return error.InvalidSpecValue else @intCast(i),
        .float => |f| if (f < 0) return error.InvalidSpecValue else @intFromFloat(f),
        .number_string => |s| try std.fmt.parseInt(u64, s, 10),
        else => error.InvalidSpecValue,
    };
}

fn jsonAsI64(val: std.json.Value) !i64 {
    return switch (val) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| try std.fmt.parseInt(i64, s, 10),
        else => error.InvalidSpecValue,
    };
}

fn runDispatchSpecMode(allocator: std.mem.Allocator, io: std.Io, json_bytes: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSpec;
    const root = parsed.value.object;

    const loader_path = if (root.get("loaderPath")) |v| v.string else "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll";
    const icd_path = if (root.get("icdPath")) |v| v.string else "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json";
    const budget: usize = if (root.get("memoryBudgetBytes")) |v| @intCast(try jsonAsU64(v)) else 8 * 1024 * 1024;
    const spirv_path = (root.get("spirvPath") orelse return error.MissingSpirvPath).string;
    const v1_spv = try std.Io.Dir.cwd().readFileAlloc(io, spirv_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(v1_spv);
    const spv_info = try gpu.validateAndInspectSpirv(v1_spv);

    var v2_spv: ?[]u8 = null;
    defer if (v2_spv) |b| allocator.free(b);
    if (root.get("hotReloadSpirvPath")) |v2p| {
        if (v2p == .string and v2p.string.len > 0) {
            v2_spv = try std.Io.Dir.cwd().readFileAlloc(io, v2p.string, allocator, .limited(4 * 1024 * 1024));
        }
    }

    var groups: [3]u32 = .{ 1, 1, 1 };
    if (root.get("groups")) |gv| {
        if (gv == .array) {
            for (0..@min(gv.array.items.len, 3)) |gi| {
                groups[gi] = @intCast(@max(1, try jsonAsU64(gv.array.items[gi])));
            }
        }
    }

    var wg_size: [3]u32 = spv_info.workgroup_size;
    if (root.get("workgroupSize")) |wv| {
        if (wv == .array) {
            for (0..@min(wv.array.items.len, 3)) |wi| {
                wg_size[wi] = @intCast(@max(1, try jsonAsU64(wv.array.items[wi])));
            }
        } else if (wv == .integer) {
            wg_size = .{ @intCast(@max(1, try jsonAsU64(wv))), 1, 1 };
        }
    }

    const entry_point: ?[]const u8 = if (root.get("entryPoint")) |ep|
        (if (ep == .string and ep.string.len > 0) ep.string else null)
    else
        null;

    // Push constants (f32 or u32 arrays)
    var push_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer push_bytes.deinit(allocator);
    if (root.get("pushConstantsF32")) |pcv| {
        if (pcv == .array) {
            for (pcv.array.items) |item| {
                const f: f32 = @floatCast(try jsonAsF64(item));
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, @bitCast(f), .little);
                try push_bytes.appendSlice(allocator, &b);
            }
        }
    } else if (root.get("pushConstantsU32")) |pcv| {
        if (pcv == .array) {
            for (pcv.array.items) |item| {
                const u: u32 = @intCast(try jsonAsU64(item));
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, u, .little);
                try push_bytes.appendSlice(allocator, &b);
            }
        }
    }

    var dev = try gpu.VulkanGpuDevice.init(allocator, loader_path, icd_path, budget);
    defer dev.deinit();

    const bindings_v = root.get("bindings") orelse return error.MissingBindings;
    if (bindings_v != .array or bindings_v.array.items.len == 0) return error.MissingBindings;
    const nb = bindings_v.array.items.len;

    const layout_bindings = try allocator.alloc(gpu.BindingDesc, nb);
    defer allocator.free(layout_bindings);
    const bufs_v1 = try allocator.alloc(gpu.GpuBuffer, nb);
    defer {
        for (bufs_v1) |*b| dev.destroyBuffer(b);
        allocator.free(bufs_v1);
    }
    @memset(bufs_v1, .{});
    const bufs_v2 = try allocator.alloc(?gpu.GpuBuffer, nb);
    defer {
        for (bufs_v2) |*mb| {
            if (mb.*) |*b| dev.destroyBuffer(b);
        }
        allocator.free(bufs_v2);
    }
    @memset(bufs_v2, null);

    const out_paths_v1 = try allocator.alloc(?[]const u8, nb);
    defer allocator.free(out_paths_v1);
    const out_paths_v2 = try allocator.alloc(?[]const u8, nb);
    defer allocator.free(out_paths_v2);
    const bound_v1 = try allocator.alloc(gpu.BoundBuffer, nb);
    defer allocator.free(bound_v1);
    const bound_v2 = try allocator.alloc(gpu.BoundBuffer, nb);
    defer allocator.free(bound_v2);

    for (bindings_v.array.items, 0..) |bv, bi| {
        if (bv != .object) return error.InvalidSpec;
        const bo = bv.object;
        const b_idx: u32 = if (bo.get("binding")) |v| @intCast(try jsonAsU64(v)) else @intCast(bi);
        const as_str = (bo.get("addressSpace") orelse return error.InvalidSpec).string;
        const kind = gpu.DescriptorKind.fromAddressSpace(as_str) orelse return error.InvalidSpec;
        layout_bindings[bi] = .{ .binding = b_idx, .kind = kind };

        var init_bytes: std.ArrayListUnmanaged(u8) = .empty;
        defer init_bytes.deinit(allocator);
        if (bo.get("f32Data")) |dv| {
            if (dv == .array) {
                for (dv.array.items) |it| {
                    const f: f32 = @floatCast(try jsonAsF64(it));
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(u32, &b, @bitCast(f), .little);
                    try init_bytes.appendSlice(allocator, &b);
                }
            }
        } else if (bo.get("i32Data")) |dv| {
            if (dv == .array) {
                for (dv.array.items) |it| {
                    const x: i32 = @intCast(try jsonAsI64(it));
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(i32, &b, x, .little);
                    try init_bytes.appendSlice(allocator, &b);
                }
            }
        } else if (bo.get("u32Data")) |dv| {
            if (dv == .array) {
                for (dv.array.items) |it| {
                    const x: u32 = @intCast(try jsonAsU64(it));
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(u32, &b, x, .little);
                    try init_bytes.appendSlice(allocator, &b);
                }
            }
        } else if (bo.get("inputPath")) |ip| {
            if (ip == .string) {
                const raw = try std.Io.Dir.cwd().readFileAlloc(io, ip.string, allocator, .limited(16 * 1024 * 1024));
                defer allocator.free(raw);
                try init_bytes.appendSlice(allocator, raw);
            }
        }

        const byte_size: usize = if (bo.get("byteSize")) |bs|
            @intCast(try jsonAsU64(bs))
        else
            @max(init_bytes.items.len, 16);

        bufs_v1[bi] = if (kind == .uniform) try dev.createUniformBuffer(byte_size) else try dev.createBuffer(byte_size);
        if (init_bytes.items.len > 0) try dev.uploadBytes(bufs_v1[bi], init_bytes.items);
        bound_v1[bi] = .{ .binding = b_idx, .buffer = bufs_v1[bi] };

        out_paths_v1[bi] = if (bo.get("outputPath")) |op| (if (op == .string) op.string else null) else null;
        out_paths_v2[bi] = if (bo.get("hotReloadOutputPath")) |op| (if (op == .string) op.string else null) else null;

        if (v2_spv != null and kind == .storage_readwrite) {
            const b2 = try dev.createBuffer(byte_size);
            if (init_bytes.items.len > 0) try dev.uploadBytes(b2, init_bytes.items);
            bufs_v2[bi] = b2;
            bound_v2[bi] = .{ .binding = b_idx, .buffer = b2 };
        } else {
            bound_v2[bi] = bound_v1[bi];
        }
    }

    const layout_spec = gpu.KernelLayoutSpec{
        .bindings = layout_bindings,
        .push_constant_bytes = @intCast(push_bytes.items.len),
        .entry_point = entry_point,
        .workgroup_size = wg_size,
    };

    var cell = try gpu.GpuKernelCell.init(allocator, "spec_kernel");
    defer cell.deinit(&dev);
    try cell.publishSpirv(&dev, 1, v1_spv, layout_spec);

    var disp1 = try cell.dispatchAsync(&dev, bound_v1, groups, push_bytes.items);
    var deferred_while_in_flight: u64 = 0;
    var reclaimed_after_fence: u64 = 0;

    if (v2_spv) |spv2| {
        try cell.publishSpirv(&dev, 2, spv2, layout_spec);
        _ = cell.reclaim(&dev);
        deferred_while_in_flight = cell.deferred_reclaims;
    }

    try dev.waitAndComplete(&disp1);
    if (v2_spv != null) {
        _ = cell.reclaim(&dev);
        reclaimed_after_fence = cell.reclaimed_kernels;
    }

    // Write v1 outputs
    for (0..nb) |bi| {
        if (out_paths_v1[bi]) |op| {
            const tmp = try allocator.alloc(u8, bufs_v1[bi].byte_size);
            defer allocator.free(tmp);
            try dev.downloadBytes(bufs_v1[bi], tmp);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = op, .data = tmp });
        }
    }

    // Dispatch v2 if provided
    if (v2_spv != null) {
        var disp2 = try cell.dispatchAsync(&dev, bound_v2, groups, push_bytes.items);
        try dev.waitAndComplete(&disp2);
        for (0..nb) |bi| {
            if (out_paths_v2[bi]) |op| {
                const target_buf = bufs_v2[bi] orelse bufs_v1[bi];
                const tmp = try allocator.alloc(u8, target_buf.byte_size);
                defer allocator.free(tmp);
                try dev.downloadBytes(target_buf, tmp);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = op, .data = tmp });
            }
        }
    }

    const dev_name = std.mem.sliceTo(&dev.device_name, 0);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ok\",\"deviceName\":\"{s}\",\"apiVersion\":{d},\"entryPoint\":\"{s}\",\"workgroupSize\":[{d},{d},{d}],\"bindingCount\":{d},\"pushConstantBytes\":{d},\"deferredWhileInFlight\":{d},\"reclaimedAfterFence\":{d},\"remainingRetired\":{d}}}\n",
        .{
            dev_name,
            dev.api_version,
            entry_point orelse spv_info.entryPointSlice(),
            wg_size[0],
            wg_size[1],
            wg_size[2],
            nb,
            push_bytes.items.len,
            deferred_while_in_flight,
            reclaimed_after_fence,
            cell.retired.items.len,
        },
    );
    try writeStdout(io, out.items);
}

fn runMultiPassSpecMode(allocator: std.mem.Allocator, io: std.Io, json_bytes: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSpec;
    const root = parsed.value.object;

    const loader_path = if (root.get("loaderPath")) |v| v.string else "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll";
    const icd_path = if (root.get("icdPath")) |v| v.string else "E:\\tsfg-cache\\lavapipe\\lvp_icd.x86_64.json";
    const budget: usize = if (root.get("memoryBudgetBytes")) |v| @intCast(try jsonAsU64(v)) else 16 * 1024 * 1024;

    var dev = try gpu.VulkanGpuDevice.init(allocator, loader_path, icd_path, budget);
    defer dev.deinit();

    const bufs_v = root.get("buffers") orelse return error.MissingBuffers;
    if (bufs_v != .array or bufs_v.array.items.len == 0) return error.MissingBuffers;
    const nbuf = bufs_v.array.items.len;

    const buf_names = try allocator.alloc([]const u8, nbuf);
    defer allocator.free(buf_names);
    const gpu_bufs = try allocator.alloc(gpu.GpuBuffer, nbuf);
    @memset(gpu_bufs, .{});
    defer {
        for (gpu_bufs) |*b| {
            if (b.buffer != 0) dev.destroyBuffer(b);
        }
        allocator.free(gpu_bufs);
    }
    const out_paths = try allocator.alloc(?[]const u8, nbuf);
    defer allocator.free(out_paths);

    for (bufs_v.array.items, 0..) |bv, bi| {
        if (bv != .object) return error.InvalidSpec;
        const bo = bv.object;
        buf_names[bi] = (bo.get("name") orelse return error.InvalidSpec).string;
        const is_uniform = if (bo.get("kind")) |kv| std.mem.eql(u8, kv.string, "uniform") else false;

        var init_bytes: std.ArrayListUnmanaged(u8) = .empty;
        defer init_bytes.deinit(allocator);
        if (bo.get("f32Data")) |dv| {
            for (dv.array.items) |it| {
                const f: f32 = @floatCast(try jsonAsF64(it));
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, @bitCast(f), .little);
                try init_bytes.appendSlice(allocator, &b);
            }
        } else if (bo.get("i32Data")) |dv| {
            for (dv.array.items) |it| {
                const x: i32 = @intCast(try jsonAsI64(it));
                var b: [4]u8 = undefined;
                std.mem.writeInt(i32, &b, x, .little);
                try init_bytes.appendSlice(allocator, &b);
            }
        } else if (bo.get("u32Data")) |dv| {
            for (dv.array.items) |it| {
                const x: u32 = @intCast(try jsonAsU64(it));
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, x, .little);
                try init_bytes.appendSlice(allocator, &b);
            }
        } else if (bo.get("inputPath")) |ip| {
            if (ip == .string) {
                const raw = try std.Io.Dir.cwd().readFileAlloc(io, ip.string, allocator, .limited(32 * 1024 * 1024));
                defer allocator.free(raw);
                try init_bytes.appendSlice(allocator, raw);
            }
        }

        const byte_size: usize = if (bo.get("byteSize")) |bs|
            @intCast(try jsonAsU64(bs))
        else
            @max(init_bytes.items.len, 16);

        gpu_bufs[bi] = if (is_uniform) try dev.createUniformBuffer(byte_size) else try dev.createBuffer(byte_size);
        if (init_bytes.items.len > 0) {
            try dev.uploadBytes(gpu_bufs[bi], init_bytes.items);
        } else {
            const zeros = try allocator.alloc(u8, byte_size);
            defer allocator.free(zeros);
            @memset(zeros, 0);
            try dev.uploadBytes(gpu_bufs[bi], zeros);
        }
        out_paths[bi] = if (bo.get("outputPath")) |op| (if (op == .string) op.string else null) else null;
    }

    const passes_v = root.get("passes") orelse return error.MissingPasses;
    if (passes_v != .array or passes_v.array.items.len == 0 or passes_v.array.items.len > gpu.MAX_MULTI_PASS_COUNT) {
        return error.InvalidSpec;
    }
    const npass = passes_v.array.items.len;

    const kvs = try allocator.alloc(?*gpu.KernelVersion, npass);
    @memset(kvs, null);
    defer {
        for (kvs) |mkv| {
            if (mkv) |kv| gpu.pipeline.destroyKernelVersion(&dev, kv);
        }
        allocator.free(kvs);
    }

    var pass_bound: [gpu.MAX_MULTI_PASS_COUNT][gpu.MAX_KERNEL_BINDINGS]gpu.BoundBuffer = undefined;
    var pass_descs: [gpu.MAX_MULTI_PASS_COUNT]gpu.ComputePassDesc = undefined;

    for (passes_v.array.items, 0..) |pv, pi| {
        if (pv != .object) return error.InvalidSpec;
        const po = pv.object;
        const spv_path = (po.get("spirvPath") orelse return error.MissingSpirvPath).string;
        const spv_bytes = try std.Io.Dir.cwd().readFileAlloc(io, spv_path, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(spv_bytes);
        const feats = try gpu.inspectSpirvV2(spv_bytes);

        const pb_v = po.get("bindings") orelse return error.MissingBindings;
        if (pb_v != .array or pb_v.array.items.len == 0 or pb_v.array.items.len > gpu.MAX_KERNEL_BINDINGS) {
            return error.InvalidSpec;
        }
        const nbp = pb_v.array.items.len;
        const layout_b = try allocator.alloc(gpu.BindingDesc, nbp);
        defer allocator.free(layout_b);

        for (pb_v.array.items, 0..) |bv, bi| {
            const bo = bv.object;
            const b_idx: u32 = if (bo.get("binding")) |v| @intCast(try jsonAsU64(v)) else @intCast(bi);
            const as_str = (bo.get("addressSpace") orelse return error.InvalidSpec).string;
            const kind = gpu.DescriptorKind.fromAddressSpace(as_str) orelse return error.InvalidSpec;
            const target_name = (bo.get("buffer") orelse return error.InvalidSpec).string;

            var found_idx: ?usize = null;
            for (buf_names, 0..) |nm, idx| {
                if (std.mem.eql(u8, nm, target_name)) {
                    found_idx = idx;
                    break;
                }
            }
            const buf_i = found_idx orelse return error.InvalidSpec;
            layout_b[bi] = .{ .binding = b_idx, .kind = kind };
            pass_bound[pi][bi] = .{ .binding = b_idx, .buffer = gpu_bufs[buf_i] };
        }

        var groups: [3]u32 = .{ 1, 1, 1 };
        if (po.get("groups")) |gv| {
            if (gv == .array) {
                for (0..@min(gv.array.items.len, 3)) |gi| {
                    groups[gi] = @intCast(@max(1, try jsonAsU64(gv.array.items[gi])));
                }
            }
        }
        const entry_point: ?[]const u8 = if (po.get("entryPoint")) |ep|
            (if (ep == .string and ep.string.len > 0) ep.string else null)
        else
            null;

        kvs[pi] = try dev.compileKernelVersion(pi + 1, spv_bytes, .{
            .bindings = layout_b,
            .push_constant_bytes = 0,
            .entry_point = entry_point,
            .workgroup_size = feats.base.workgroup_size,
        });
        pass_descs[pi] = .{
            .kernel = kvs[pi].?,
            .bound_buffers = pass_bound[pi][0..nbp],
            .groups = groups,
        };
    }

    const mp_stats = try dev.dispatchMultiPass(pass_descs[0..npass]);

    for (0..nbuf) |bi| {
        if (out_paths[bi]) |op| {
            const tmp = try allocator.alloc(u8, gpu_bufs[bi].byte_size);
            defer allocator.free(tmp);
            try dev.downloadBytes(gpu_bufs[bi], tmp);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = op, .data = tmp });
        }
    }

    const dev_name = std.mem.sliceTo(&dev.device_name, 0);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"ok\",\"deviceName\":\"{s}\",\"apiVersion\":{d},\"passesExecuted\":{d},\"barriersEmitted\":{d},\"bufferCount\":{d}}}\n",
        .{ dev_name, dev.api_version, mp_stats.passes_executed, mp_stats.barriers_emitted, nbuf },
    );
    try writeStdout(io, out.items);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: r11-gpu-cli <vulkan-1.dll> <lvp_icd.json> <v1.spv> <v2.spv> <out_v1.bin> <out_v2.bin> | --dispatch-spec <spec.json> | --dispatch-spec-stdin\n", .{});
        std.process.exit(2);
    }

    if (std.mem.eql(u8, args[1], "--dispatch-spec-stdin")) {
        const bytes = try readStdinAll(allocator, io);
        defer allocator.free(bytes);
        try runDispatchSpecMode(allocator, io, bytes);
        return;
    }
    if (std.mem.eql(u8, args[1], "--dispatch-spec")) {
        if (args.len < 3) {
            std.debug.print("r11-gpu-cli: --dispatch-spec requires a JSON file path\n", .{});
            std.process.exit(2);
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(bytes);
        try runDispatchSpecMode(allocator, io, bytes);
        return;
    }
    if (std.mem.eql(u8, args[1], "--multi-pass-spec-stdin")) {
        const bytes = try readStdinAll(allocator, io);
        defer allocator.free(bytes);
        try runMultiPassSpecMode(allocator, io, bytes);
        return;
    }
    if (std.mem.eql(u8, args[1], "--multi-pass-spec")) {
        if (args.len < 3) {
            std.debug.print("r11-gpu-cli: --multi-pass-spec requires a JSON file path\n", .{});
            std.process.exit(2);
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(bytes);
        try runMultiPassSpecMode(allocator, io, bytes);
        return;
    }

    if (args.len < 7) {
        std.debug.print("usage: r11-gpu-cli <vulkan-1.dll> <lvp_icd.json> <v1.spv> <v2.spv> <out_v1.bin> <out_v2.bin>\n", .{});
        std.process.exit(2);
    }

    const loader_path = args[1];
    const icd_path = args[2];
    const v1_spv_path = args[3];
    const v2_spv_path = args[4];
    const out_v1_path = args[5];
    const out_v2_path = args[6];

    const v1_spv = try std.Io.Dir.cwd().readFileAlloc(io, v1_spv_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(v1_spv);
    const v2_spv = try std.Io.Dir.cwd().readFileAlloc(io, v2_spv_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(v2_spv);

    var dev = try gpu.VulkanGpuDevice.init(allocator, loader_path, icd_path, 1024 * 1024);
    defer dev.deinit();

    try dev.negotiateFeature("compute_shader");
    var unsupported_feature_rejected = false;
    if (dev.negotiateFeature("ray_tracing_khr")) |_| {} else |_| {
        unsupported_feature_rejected = true;
    }

    var oom_rejected = false;
    if (dev.createBuffer(8 * 1024 * 1024)) |b| {
        var tmp = b;
        dev.destroyBuffer(&tmp);
    } else |err| {
        oom_rejected = (err == error.GpuOutOfMemory);
    }

    const count: usize = 1024;
    const byte_len = count * @sizeOf(f32);
    var host_a: [count]f32 = undefined;
    var host_b: [count]f32 = undefined;
    for (0..count) |i| {
        host_a[i] = @as(f32, @floatFromInt(i)) * 0.5 + 1.25;
        host_b[i] = @as(f32, @floatFromInt(i % 17)) * 0.25 - 2.0;
    }

    var buf_a = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_a);
    var buf_b = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_b);
    var buf_out_v1 = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_out_v1);
    var buf_out_v2 = try dev.createBuffer(byte_len);
    defer dev.destroyBuffer(&buf_out_v2);

    try dev.uploadBytes(buf_a, std.mem.sliceAsBytes(&host_a));
    try dev.uploadBytes(buf_b, std.mem.sliceAsBytes(&host_b));

    try dev.publishSpirvKernel(1, v1_spv);
    var disp1 = try dev.dispatchAsync(buf_a, buf_b, buf_out_v1, @intCast(count / 64));

    try dev.publishSpirvKernel(2, v2_spv);
    dev.reclaimRetiredKernels();
    const deferred_while_in_flight = dev.deferred_reclaims;

    try dev.waitAndComplete(&disp1);
    dev.reclaimRetiredKernels();
    const reclaimed_after_fence = dev.reclaimed_kernels;

    var res_v1: [count]f32 = undefined;
    try dev.downloadBytes(buf_out_v1, std.mem.sliceAsBytes(&res_v1));

    for (0..6) |_| {
        var disp2 = try dev.dispatchAsync(buf_a, buf_b, buf_out_v2, @intCast(count / 64));
        try dev.waitAndComplete(&disp2);
    }
    var res_v2: [count]f32 = undefined;
    try dev.downloadBytes(buf_out_v2, std.mem.sliceAsBytes(&res_v2));

    const mem_before = dev.memory_used_bytes;
    var probe_buf = try dev.createBuffer(100);
    dev.destroyBuffer(&probe_buf);
    if (dev.memory_used_bytes != mem_before) return error.VulkanCallFailed;

    const valid_cache = try dev.exportSealedPipelineCache(allocator);
    defer allocator.free(valid_cache);
    const bad_cache = try allocator.dupe(u8, valid_cache);
    defer allocator.free(bad_cache);
    bad_cache[8] ^= 0xff;
    var corrupt_cache_rejected = false;
    if (dev.loadSealedPipelineCache(bad_cache)) |_| {} else |err| {
        corrupt_cache_rejected = (err == error.CorruptPipelineCache);
    }
    try dev.rebuildPipelineCache();
    try dev.loadSealedPipelineCache(valid_cache);

    dev.simulateDeviceLost();
    var device_lost_rejected = false;
    if (dev.dispatchAsync(buf_a, buf_b, buf_out_v2, 1)) |_| {} else |err| {
        device_lost_rejected = (err == error.DeviceLost);
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_v1_path, .data = std.mem.sliceAsBytes(&res_v1) });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_v2_path, .data = std.mem.sliceAsBytes(&res_v2) });

    const dev_name = std.mem.sliceTo(&dev.device_name, 0);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"deviceName\":\"{s}\",\"apiVersion\":{d},\"supportsF64\":{},\"unsupportedFeatureRejected\":{},\"oomRejected\":{},\"deferredWhileInFlight\":{d},\"reclaimedAfterFence\":{d},\"corruptCacheRejected\":{},\"deviceLostRejected\":{},\"remainingRetired\":{d}}}\n",
        .{
            dev_name,
            dev.api_version,
            dev.supports_f64,
            unsupported_feature_rejected,
            oom_rejected,
            deferred_while_in_flight,
            reclaimed_after_fence,
            corrupt_cache_rejected,
            device_lost_rejected,
            dev.retired_kernels.items.len,
        },
    );
    try writeStdout(io, out.items);
}
