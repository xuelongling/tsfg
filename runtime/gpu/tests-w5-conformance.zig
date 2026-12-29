// SPDX-License-Identifier: MIT
//! Phase 4 S8: Live Vulkan 1.3 (Mesa Lavapipe / Physical GPU) Borrowed-Mode & W5 Conformance Suite.
//! Verifies end-to-end zero-copy host `VkBuffer` compute dispatch (queue-submitted AND host
//! `VkCommandBuffer`-recorded), `ecs-gpu-bridge` zero-copy external buffer binding, W5 multi-vendor
//! conformance gates (`WorkgroupShared` alignment, `OpControlBarrier` visibility, `OpAtomicIAdd`
//! concurrent reduction, external `VkBuffer` round-trip), JSON hardware certification reporting,
//! and post-`TsfgEngine`-destroy host `VkDevice` liveness.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../tsfg-platform.zig");
const host_types = @import("../core/host-types.zig");
const c_eng = @import("../c-abi/engine.zig");
const c_host = @import("../c-abi/host-delegation-abi.zig");
const ecs_storage = @import("../ecs/archetype-storage.zig");
const vk = @import("vk-loader.zig");
const types = @import("types.zig");
const ext_dev = @import("external-device.zig");
const shared_atomics = @import("shared-atomics.zig");
const ecs_bridge = @import("ecs-gpu-bridge.zig");
const ext_tests = @import("tests-external-vulkan.zig");

const HostVkContext = struct {
    allocator: std.mem.Allocator,
    loader: vk.HMODULE,
    fns: vk.VkFns,
    instance: vk.VkInstance,
    physical: vk.VkPhysicalDevice,
    device: vk.VkDevice,
    queue: vk.VkQueue,
    queue_family: u32,
    mem_props: vk.VkPhysicalDeviceMemoryProperties,
    host_cmd_pool: vk.VkCommandPool,

    fn tryCreate(allocator: std.mem.Allocator) !?HostVkContext {
        const is_win = builtin.target.os.tag == .windows;
        const loader_path = if (is_win) "E:\\tsfg-cache\\lavapipe\\vulkan-1.dll" else "libvulkan.so.1";
        const loader = platform.openLibrary(allocator, loader_path) orelse return null;
        errdefer platform.closeLibrary(loader);

        const gipa_raw = platform.lookupSymbol(loader, "vkGetInstanceProcAddr") orelse return null;
        const gipa: vk.GetInstanceProcAddrFn = @ptrCast(@alignCast(gipa_raw));
        const create_inst = vk.loadInstFn(vk.CreateInstanceFn, gipa, null, "vkCreateInstance") catch return null;
        const app_info = vk.VkApplicationInfo{};
        const inst_ci = vk.VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
        var instance: vk.VkInstance = null;
        if (create_inst(&inst_ci, null, &instance) != vk.VK_SUCCESS or instance == null) return null;
        const destroy_inst = vk.loadInstFn(vk.DestroyInstanceFn, gipa, instance, "vkDestroyInstance") catch return null;
        errdefer destroy_inst(instance, null);

        const enum_phys = vk.loadInstFn(vk.EnumeratePhysicalDevicesFn, gipa, instance, "vkEnumeratePhysicalDevices") catch return null;
        var count: u32 = 0;
        if (enum_phys(instance, &count, null) != vk.VK_SUCCESS or count == 0) return null;
        var phys_list: [16]vk.VkPhysicalDevice = undefined;
        count = @min(count, 16);
        if (enum_phys(instance, &count, &phys_list) != vk.VK_SUCCESS or count == 0) return null;

        const get_props = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceProperties), gipa, instance, "vkGetPhysicalDeviceProperties");
        const get_feats = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceFeatures), gipa, instance, "vkGetPhysicalDeviceFeatures");
        const get_mem = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceMemoryProperties), gipa, instance, "vkGetPhysicalDeviceMemoryProperties");
        const get_qf = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetPhysicalDeviceQueueFamilyProperties), gipa, instance, "vkGetPhysicalDeviceQueueFamilyProperties");
        const create_dev = try vk.loadInstFn(vk.CreateDeviceFn, gipa, instance, "vkCreateDevice");
        const gdpa = try vk.loadInstFn(@TypeOf(@as(vk.VkFns, undefined).GetDeviceProcAddr), gipa, instance, "vkGetDeviceProcAddr");

        var chosen_phys: ?vk.VkPhysicalDevice = null;
        var best_score: u32 = 0;
        var props: vk.VkPhysicalDeviceProperties = undefined;
        for (phys_list[0..count]) |p| {
            get_props(p, &props);
            if (!vk.isVulkan13OrNewer(props.apiVersion)) continue;
            const score = vk.rankPhysicalDeviceType(props.deviceType);
            if (score > best_score) {
                best_score = score;
                chosen_phys = p;
            }
        }
        const physical = chosen_phys orelse return null;

        var mem_props: vk.VkPhysicalDeviceMemoryProperties = undefined;
        get_mem(physical, &mem_props);

        var qf_count: u32 = 0;
        get_qf(physical, &qf_count, null);
        var qfs: [16]vk.VkQueueFamilyProperties = undefined;
        qf_count = @min(qf_count, 16);
        get_qf(physical, &qf_count, &qfs);
        var compute_qf: ?u32 = null;
        for (qfs[0..qf_count], 0..) |qf, idx| {
            if ((qf.queueFlags & vk.VK_QUEUE_COMPUTE_BIT) != 0) {
                compute_qf = @intCast(idx);
                break;
            }
        }
        const qf_idx = compute_qf orelse return null;

        const prio: f32 = 1.0;
        const qci = vk.VkDeviceQueueCreateInfo{ .queueFamilyIndex = qf_idx, .pQueuePriorities = &prio };
        const dci = vk.VkDeviceCreateInfo{ .pQueueCreateInfos = &qci };
        var device: vk.VkDevice = null;
        if (create_dev(physical, &dci, null, &device) != vk.VK_SUCCESS or device == null) return error.VulkanCallFailed;

        const fns = try vk.loadDeviceFns(gipa, gdpa, create_inst, destroy_inst, enum_phys, get_props, get_feats, get_mem, get_qf, create_dev, device);
        errdefer fns.DestroyDevice.?(device, null);

        var queue: vk.VkQueue = null;
        fns.GetDeviceQueue.?(device, qf_idx, 0, &queue);

        const cp_ci = vk.VkCommandPoolCreateInfo{ .queueFamilyIndex = qf_idx };
        var cmd_pool: vk.VkCommandPool = 0;
        if (fns.CreateCommandPool(device, &cp_ci, null, &cmd_pool) != vk.VK_SUCCESS) return error.VulkanCallFailed;

        return .{
            .allocator = allocator,
            .loader = loader,
            .fns = fns,
            .instance = instance,
            .physical = physical,
            .device = device,
            .queue = queue,
            .queue_family = qf_idx,
            .mem_props = mem_props,
            .host_cmd_pool = cmd_pool,
        };
    }

    fn deinit(self: *HostVkContext) void {
        _ = self.fns.DeviceWaitIdle(self.device);
        self.fns.DestroyCommandPool(self.device, self.host_cmd_pool, null);
        self.fns.DestroyDevice.?(self.device, null);
        self.fns.DestroyInstance.?(self.instance, null);
        platform.closeLibrary(self.loader);
    }

    const HostBuf = struct { buffer: vk.VkBuffer, memory: vk.VkDeviceMemory, size: usize };

    fn createHostBuffer(self: *const HostVkContext, byte_size: usize) !HostBuf {
        const bci = vk.VkBufferCreateInfo{
            .size = byte_size,
            .usage = vk.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT | vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        };
        var buf: vk.VkBuffer = 0;
        if (self.fns.CreateBuffer(self.device, &bci, null, &buf) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        errdefer self.fns.DestroyBuffer(self.device, buf, null);

        var req: vk.VkMemoryRequirements = undefined;
        self.fns.GetBufferMemoryRequirements(self.device, buf, &req);
        const wanted = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        var mtype: ?u32 = null;
        for (0..self.mem_props.memoryTypeCount) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if ((req.memoryTypeBits & bit) != 0 and (self.mem_props.memoryTypes[i].propertyFlags & wanted) == wanted) {
                mtype = @intCast(i);
                break;
            }
        }
        const mai = vk.VkMemoryAllocateInfo{ .allocationSize = req.size, .memoryTypeIndex = mtype orelse return error.NoMemoryType };
        var mem: vk.VkDeviceMemory = 0;
        if (self.fns.AllocateMemory(self.device, &mai, null, &mem) != vk.VK_SUCCESS) return error.GpuOutOfMemory;
        errdefer self.fns.FreeMemory(self.device, mem, null);
        if (self.fns.BindBufferMemory(self.device, buf, mem, 0) != vk.VK_SUCCESS) return error.VulkanCallFailed;
        return .{ .buffer = buf, .memory = mem, .size = byte_size };
    }

    fn destroyHostBuffer(self: *const HostVkContext, hb: HostBuf) void {
        self.fns.DestroyBuffer(self.device, hb.buffer, null);
        self.fns.FreeMemory(self.device, hb.memory, null);
    }

    fn writeHostBuffer(self: *const HostVkContext, hb: HostBuf, offset: usize, bytes: []const u8) !void {
        var ptr: ?*anyopaque = null;
        if (self.fns.MapMemory(self.device, hb.memory, offset, bytes.len, 0, &ptr) != vk.VK_SUCCESS or ptr == null) {
            return error.VulkanCallFailed;
        }
        defer self.fns.UnmapMemory(self.device, hb.memory);
        @memcpy(@as([*]u8, @ptrCast(ptr.?))[0..bytes.len], bytes);
    }

    fn readHostBuffer(self: *const HostVkContext, hb: HostBuf, offset: usize, dst: []u8) !void {
        var ptr: ?*anyopaque = null;
        if (self.fns.MapMemory(self.device, hb.memory, offset, dst.len, 0, &ptr) != vk.VK_SUCCESS or ptr == null) {
            return error.VulkanCallFailed;
        }
        defer self.fns.UnmapMemory(self.device, hb.memory);
        @memcpy(dst, @as([*]const u8, @ptrCast(ptr.?))[0..dst.len]);
    }
};

const HostQueueLockCounter = struct {
    locks: u32 = 0,
    unlocks: u32 = 0,

    fn lock(ctx: ?*anyopaque) callconv(.c) void {
        const self: *HostQueueLockCounter = @ptrCast(@alignCast(ctx.?));
        self.locks += 1;
    }
    fn unlock(ctx: ?*anyopaque) callconv(.c) void {
        const self: *HostQueueLockCounter = @ptrCast(@alignCast(ctx.?));
        self.unlocks += 1;
    }
};

test "S8 Live Vulkan 1.3 Borrowed Mode, Zero-Copy VkBuffer, Post-Destroy Host Liveness, and W5 Conformance Suite" {
    const alloc = std.testing.allocator;
    var host = (try HostVkContext.tryCreate(alloc)) orelse return error.SkipZigTest;
    defer host.deinit();

    // Host allocates a single 4096B VkBuffer split into 1024B slices (0=in, 1024=out, 2048=post-destroy copy)
    const host_buf = try host.createHostBuffer(4096);
    defer host.destroyHostBuffer(host_buf);

    const count: usize = 256;
    var in_f32: [count]f32 = undefined;
    for (0..count) |i| in_f32[i] = @as(f32, @floatFromInt(i)) * 0.25 + 1.0;
    try host.writeHostBuffer(host_buf, 0, std.mem.sliceAsBytes(&in_f32));

    var q_lock = HostQueueLockCounter{};
    var report: ext_dev.GpuConformanceReport = undefined;

    {
        const eng = try c_eng.TsfgEngine.create(alloc, 4 * 1024 * 1024, 65536, 2, c_eng.DEFAULT_INITIAL_SCHEMA);
        defer eng.destroy();

        const desc = host_types.TsfgExternalVulkanDesc{
            .struct_size = @sizeOf(host_types.TsfgExternalVulkanDesc),
            .queue_family_index = host.queue_family,
            .vk_instance = host.instance,
            .vk_physical_device = host.physical,
            .vk_device = host.device,
            .vk_queue = host.queue,
            .get_instance_proc_addr = @constCast(@ptrCast(host.fns.GetInstanceProcAddr)),
            .host_queue_lock_ctx = &q_lock,
            .lock_queue = &HostQueueLockCounter.lock,
            .unlock_queue = &HostQueueLockCounter.unlock,
        };
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_engine_bind_external_vulkan(eng, &desc));
        report = ext_dev.GpuConformanceReport.fromDevice(&eng.gpu_device.?);

        // Import two sub-ranges of the SAME host VkBuffer with zero copies!
        const vk_buf_ptr: *anyopaque = @ptrFromInt(@as(usize, @intCast(host_buf.buffer)));
        var h_in: u32 = 0;
        var h_out: u32 = 0;
        try std.testing.expectEqual(
            @as(i32, 0),
            c_host.tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 0, 1024, host_types.TSFG_GPU_BUFFER_READ, &h_in),
        );
        try std.testing.expectEqual(
            @as(i32, 0),
            c_host.tsfg_gpu_import_external_buffer(eng, vk_buf_ptr, 1024, 1024, host_types.TSFG_GPU_BUFFER_READ | host_types.TSFG_GPU_BUFFER_WRITE, &h_out),
        );

        // Gate 4a: Queue-submitted zero-copy external compute (out = in * 2.5 + 3.0)
        const spv_scale = try ext_tests.emitScaleAddSpirv(alloc, count, 64);
        defer alloc.free(spv_scale);
        const pc_q = [_]f32{ 2.5, 3.0 };
        const binds_scale = [_]host_types.TsfgGpuExternalBufferBinding{
            .{ .binding = 0, .buffer_handle = h_in, .offset_bytes = 0, .range_bytes = 0 },
            .{ .binding = 1, .buffer_handle = h_out, .offset_bytes = 0, .range_bytes = 0 },
        };
        const disp_q = host_types.TsfgGpuComputeDispatchDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
            .binding_count = 2,
            .spirv_bytes = spv_scale.ptr,
            .spirv_len = spv_scale.len,
            .bindings = &binds_scale,
            .group_count_x = 4,
            .group_count_y = 1,
            .group_count_z = 1,
            .push_constant_bytes = 8,
            .push_constants = &pc_q,
            .host_command_buffer = null,
        };
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp_q));
        try std.testing.expect(q_lock.locks >= 1 and q_lock.locks == q_lock.unlocks);

        var out_f32: [count]f32 = undefined;
        try host.readHostBuffer(host_buf, 1024, std.mem.sliceAsBytes(&out_f32));
        for (0..count) |i| {
            try std.testing.expectApproxEqAbs(in_f32[i] * 2.5 + 3.0, out_f32[i], 1e-4);
        }

        // Gate 4b: Host-recorded VkCommandBuffer compute (out = in * 4.0 - 1.5)
        var host_cmd: vk.VkCommandBuffer = null;
        const cb_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = host.host_cmd_pool };
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.AllocateCommandBuffers(host.device, &cb_ai, &host_cmd));
        defer host.fns.FreeCommandBuffers(host.device, host.host_cmd_pool, 1, &host_cmd);
        const bi = vk.VkCommandBufferBeginInfo{};
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.BeginCommandBuffer(host_cmd, &bi));

        const pc_rec = [_]f32{ 4.0, -1.5 };
        var disp_rec = disp_q;
        disp_rec.push_constants = &pc_rec;
        disp_rec.host_command_buffer = host_cmd;
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp_rec));
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.EndCommandBuffer(host_cmd));

        var fence: vk.VkFence = 0;
        const fci = vk.VkFenceCreateInfo{};
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.CreateFence(host.device, &fci, null, &fence));
        defer host.fns.DestroyFence(host.device, fence, null);
        const sub = vk.VkSubmitInfo{ .pCommandBuffers = &host_cmd };
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.QueueSubmit(host.queue, 1, &sub, fence));
        try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.WaitForFences(host.device, 1, &fence, 1, 10_000_000_000));
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_reclaim_recorded(eng));

        try host.readHostBuffer(host_buf, 1024, std.mem.sliceAsBytes(&out_f32));
        for (0..count) |i| {
            try std.testing.expectApproxEqAbs(in_f32[i] * 4.0 - 1.5, out_f32[i], 1e-4);
        }
        report.external_buffer_zero_copy_ok = true;

        // Gate 1 & Gate 2: W5 WorkgroupShared uvec4[64] alignment + gpuWorkgroupBarrier() visibility
        const spv_wg = try ext_tests.emitW5SharedBarrierSpirv(alloc);
        defer alloc.free(spv_wg);
        const wg_feats = try shared_atomics.inspectSpirvV2(spv_wg);
        try std.testing.expect(wg_feats.has_workgroup_storage);
        try std.testing.expect(wg_feats.has_control_barrier);
        try std.testing.expect(wg_feats.uses_local_invocation_index);

        const w5_n: usize = 128;
        const wg_buf = try host.createHostBuffer(2048);
        defer host.destroyHostBuffer(wg_buf);
        var wg_in: [w5_n]u32 = undefined;
        for (0..w5_n) |i| wg_in[i] = @intCast(1000 + i * 7);
        try host.writeHostBuffer(wg_buf, 0, std.mem.sliceAsBytes(&wg_in));

        const wg_buf_ptr: *anyopaque = @ptrFromInt(@as(usize, @intCast(wg_buf.buffer)));
        var h_wg_in: u32 = 0;
        var h_wg_out: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, wg_buf_ptr, 0, 512, host_types.TSFG_GPU_BUFFER_READ, &h_wg_in));
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, wg_buf_ptr, 1024, 512, host_types.TSFG_GPU_BUFFER_READ | host_types.TSFG_GPU_BUFFER_WRITE, &h_wg_out));

        const binds_wg = [_]host_types.TsfgGpuExternalBufferBinding{
            .{ .binding = 0, .buffer_handle = h_wg_in },
            .{ .binding = 1, .buffer_handle = h_wg_out },
        };
        const disp_wg = host_types.TsfgGpuComputeDispatchDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
            .binding_count = 2,
            .spirv_bytes = spv_wg.ptr,
            .spirv_len = spv_wg.len,
            .bindings = &binds_wg,
            .group_count_x = 2,
            .group_count_y = 1,
            .group_count_z = 1,
        };
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp_wg));

        var wg_out: [w5_n]u32 = undefined;
        try host.readHostBuffer(wg_buf, 1024, std.mem.sliceAsBytes(&wg_out));
        for (0..w5_n) |gid| {
            const wg_base = (gid / 64) * 64;
            const lid: u32 = @intCast(gid % 64);
            const partner = lid ^ 1;
            const mirror = 63 - lid;
            const a = wg_in[wg_base + partner];
            const b = mirror;
            const c = partner * 3 + 1;
            const d = mirror ^ 63;
            try std.testing.expectEqual(a + b + c + d, wg_out[gid]);
        }
        report.workgroup_shared_alignment_ok = true;
        report.workgroup_barrier_visibility_ok = true;

        // Gate 3: W5 gpuAtomicAdd 512-thread concurrent reduction across 8 workgroups
        const atom_n: usize = 512;
        const spv_atom = try ext_tests.emitW5AtomicAddSpirv(alloc, atom_n, 64);
        defer alloc.free(spv_atom);
        const atom_feats = try shared_atomics.inspectSpirvV2(spv_atom);
        try std.testing.expectEqual(@as(u32, 2), atom_feats.atomic_op_count);

        const atom_buf = try host.createHostBuffer(4096);
        defer host.destroyHostBuffer(atom_buf);
        var atom_in: [atom_n]u32 = undefined;
        for (0..atom_n) |i| atom_in[i] = @intCast(i + 1);
        const zero_acc = [_]u32{ 0, 0 };
        try host.writeHostBuffer(atom_buf, 0, std.mem.sliceAsBytes(&atom_in));
        try host.writeHostBuffer(atom_buf, 2048, std.mem.sliceAsBytes(&zero_acc));

        const atom_buf_ptr: *anyopaque = @ptrFromInt(@as(usize, @intCast(atom_buf.buffer)));
        var h_at_in: u32 = 0;
        var h_at_out: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, atom_buf_ptr, 0, 2048, host_types.TSFG_GPU_BUFFER_READ, &h_at_in));
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_import_external_buffer(eng, atom_buf_ptr, 2048, 256, host_types.TSFG_GPU_BUFFER_READ | host_types.TSFG_GPU_BUFFER_WRITE, &h_at_out));

        const binds_at = [_]host_types.TsfgGpuExternalBufferBinding{
            .{ .binding = 0, .buffer_handle = h_at_in },
            .{ .binding = 1, .buffer_handle = h_at_out },
        };
        const disp_at = host_types.TsfgGpuComputeDispatchDesc{
            .struct_size = @sizeOf(host_types.TsfgGpuComputeDispatchDesc),
            .binding_count = 2,
            .spirv_bytes = spv_atom.ptr,
            .spirv_len = spv_atom.len,
            .bindings = &binds_at,
            .group_count_x = 8,
            .group_count_y = 1,
            .group_count_z = 1,
        };
        try std.testing.expectEqual(@as(i32, 0), c_host.tsfg_gpu_dispatch_external_compute(eng, &disp_at));

        var atom_out: [2]u32 = undefined;
        try host.readHostBuffer(atom_buf, 2048, std.mem.sliceAsBytes(&atom_out));
        try std.testing.expectEqual(@as(u32, 512 * 513 / 2), atom_out[0]);
        try std.testing.expectEqual(@as(u32, 512), atom_out[1]);
        report.atomic_add_reduction_ok = true;

        // Hybrid ecs-gpu-bridge test: ECS SoA column -> zero-copy external host VkBuffer output
        // Exercises BOTH `EcsColumnSlot.external_buffer_handle` (.write_only) AND `PassBufferSource.external_buffer`!
        var world = ecs_storage.DynamicEcsWorld.init(alloc);
        defer world.deinit();
        const val_comp = try world.registerComponentSchema("ValPair", &.{
            .{ .name = "src", .kind = .f32 },
            .{ .name = "dst", .kind = .f32 },
        });
        const mask = ecs_storage.DynamicEcsWorld.maskFor(val_comp);
        for (0..count) |i| {
            const e = try world.spawn(mask);
            try world.setFieldF32(e, val_comp, 0, @as(f32, @floatFromInt(i)) + 2.0);
            try world.setFieldF32(e, val_comp, 1, -99.0);
        }
        const dev = &eng.gpu_device.?;
        const bridge_layout = types.KernelLayoutSpec{
            .bindings = &.{
                .{ .binding = 0, .kind = .storage_readonly },
                .{ .binding = 1, .kind = .storage_readwrite },
            },
            .push_constant_bytes = 8,
            .workgroup_size = .{ 64, 1, 1 },
        };
        const kv_bridge = try dev.compileKernelVersion(99, spv_scale, bridge_layout);
        defer @import("pipeline.zig").destroyKernelVersion(dev, kv_bridge);

        // Pass via EcsColumnSlot.external_buffer_handle (slot 1 bypasses CPU readback/writeback!)
        const slots = [_]ecs_bridge.EcsColumnSlot{
            .{ .comp_id = val_comp, .field_idx = 0, .access = .read_only },
            .{ .comp_id = val_comp, .field_idx = 1, .access = .write_only, .external_buffer_handle = h_out },
        };
        const pc_bridge = [_]f32{ 3.0, 5.0 };
        const pass_binds_col = [_]ecs_bridge.EcsPassBinding{
            .{ .binding = 0, .source = .{ .ecs_column = 0 } },
            .{ .binding = 1, .source = .{ .ecs_column = 1 } },
        };
        const passes_col = [_]ecs_bridge.EcsGpuPass{
            .{ .kernel = kv_bridge, .bindings = &pass_binds_col, .push_constants = std.mem.sliceAsBytes(&pc_bridge) },
        };
        const bstats = try ecs_bridge.executeEcsMultiPassPipeline(alloc, dev, &world, mask, 0, &slots, &passes_col, .{});
        try std.testing.expectEqual(count, bstats.entities_processed);
        try std.testing.expectEqual(@as(usize, 1), bstats.columns_uploaded);
        try std.testing.expectEqual(@as(usize, 0), bstats.columns_written_back);
        try std.testing.expectEqual(@as(usize, 1), bstats.external_columns_bound);

        try host.readHostBuffer(host_buf, 1024, std.mem.sliceAsBytes(&out_f32));
        for (0..count) |i| {
            try std.testing.expectApproxEqAbs((@as(f32, @floatFromInt(i)) + 2.0) * 3.0 + 5.0, out_f32[i], 1e-4);
        }

        // Also exercise PassBufferSource.external_buffer directly
        const pc_ext = [_]f32{ 2.0, 7.0 };
        const pass_binds_ext = [_]ecs_bridge.EcsPassBinding{
            .{ .binding = 0, .source = .{ .ecs_column = 0 } },
            .{ .binding = 1, .source = .{ .external_buffer = h_out } },
        };
        const passes_ext = [_]ecs_bridge.EcsGpuPass{
            .{ .kernel = kv_bridge, .bindings = &pass_binds_ext, .push_constants = std.mem.sliceAsBytes(&pc_ext) },
        };
        _ = try ecs_bridge.executeEcsMultiPassPipeline(alloc, dev, &world, mask, 0, slots[0..1], &passes_ext, .{});
        try host.readHostBuffer(host_buf, 1024, std.mem.sliceAsBytes(&out_f32));
        for (0..count) |i| {
            try std.testing.expectApproxEqAbs((@as(f32, @floatFromInt(i)) + 2.0) * 2.0 + 7.0, out_f32[i], 1e-4);
        }

        // Format and validate W5 hardware certification JSON report
        try std.testing.expect(report.allPassed());
        const report_json = try report.toJsonAlloc(alloc);
        defer alloc.free(report_json);
        try std.testing.expect(std.mem.indexOf(u8, report_json, "\"passed\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, report_json, "\"borrowedMode\":true") != null);
    }

    // Engine is NOW DESTROYED! Prove host VkDevice, VkQueue, and VkBuffer are STILL 100% ALIVE
    // by executing a host-only vkCmdCopyBuffer from slice 1 (1024) -> slice 2 (2048) and reading back!
    var post_cmd: vk.VkCommandBuffer = null;
    const post_ai = vk.VkCommandBufferAllocateInfo{ .commandPool = host.host_cmd_pool };
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.AllocateCommandBuffers(host.device, &post_ai, &post_cmd));
    defer host.fns.FreeCommandBuffers(host.device, host.host_cmd_pool, 1, &post_cmd);
    const post_bi = vk.VkCommandBufferBeginInfo{};
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.BeginCommandBuffer(post_cmd, &post_bi));
    const copy_reg = vk.VkBufferCopy{ .srcOffset = 1024, .dstOffset = 2048, .size = 1024 };
    host.fns.CmdCopyBuffer(post_cmd, host_buf.buffer, host_buf.buffer, 1, &copy_reg);
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.EndCommandBuffer(post_cmd));

    var post_fence: vk.VkFence = 0;
    const post_fci = vk.VkFenceCreateInfo{};
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.CreateFence(host.device, &post_fci, null, &post_fence));
    defer host.fns.DestroyFence(host.device, post_fence, null);
    const post_sub = vk.VkSubmitInfo{ .pCommandBuffers = &post_cmd };
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.QueueSubmit(host.queue, 1, &post_sub, post_fence));
    try std.testing.expectEqual(vk.VK_SUCCESS, host.fns.WaitForFences(host.device, 1, &post_fence, 1, 10_000_000_000));

    var post_out: [count]f32 = undefined;
    try host.readHostBuffer(host_buf, 2048, std.mem.sliceAsBytes(&post_out));
    for (0..count) |i| {
        try std.testing.expectApproxEqAbs((@as(f32, @floatFromInt(i)) + 2.0) * 2.0 + 7.0, post_out[i], 1e-4);
    }
}
