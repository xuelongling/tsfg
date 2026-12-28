// SPDX-License-Identifier: MIT
//! x86-64 Tier-0.5 W^X Stencil 2.0 Baseline Engine (`runtime/vm/stencil-x64.zig`).
//!
//! Extracted from `runtime/vm/dispatch-fast.zig` with:
//!   - Strict W^X (RW -> RX, never RWX) slabs + Win64 dynamic SEH unwind registration
//!   - Dual-buffer emission (`fast_buf` straight-line hot code + `cold_buf` flush/exit stubs)
//!   - O(N) loop-header frequency register pinning (%rsi/%rdx/%rcx/%r8/%r9/%rbx, %r10/%r11, %xmm4..%xmm11)
//!   - Intra-block Liftoff `CacheState` forwarding & lazy loop-exit +qNaN canonicalization
//!   - Zero FMA, exact IEEE-754 -0.0 preservation, and dirty-register flush on every cold exit

pub const std = @import("std");
pub const builtin = @import("builtin");
pub const bc = @import("../tsfg-bytecode.zig");
pub const gc_mod = @import("../gen-gc.zig");
pub const rt_mod = @import("../tsfg-core-runtime.zig");
pub const values = @import("../core/values.zig");
pub const predecode = @import("predecode.zig");
pub const regtypes = @import("predecode-regtypes.zig");
pub const super_mod = @import("superinstructions.zig");
pub const reg_file_mod = @import("reg-file.zig");
pub const call_frames_mod = @import("call-frames.zig");
pub const types = @import("types.zig");
pub const interp = @import("interpreter.zig");
pub const dispatch_fast = @import("dispatch-fast.zig");

pub const VmInstance = interp.VmInstance;
pub const Op = types.Op;
pub const ValTag = types.ValTag;
pub const TypedVal = types.TypedVal;
pub const VmRegFile = reg_file_mod.VmRegFile;
pub const ArithKind = super_mod.ArithKind;
pub const Inst8 = predecode.Inst8;
pub const NO_REG8 = predecode.NO_REG8;
pub const BlockMeta = predecode.BlockMeta;
pub const LoopFrameState = dispatch_fast.LoopFrameState;
pub const TailDispatchFn = dispatch_fast.TailDispatchFn;
pub const TAIL_CC = dispatch_fast.TAIL_CC;

// ============================================================================
// Tier-0.5 Zero-Dependency W^X Copy-and-Patch Stencil Engine (Spec Chapter 9)
// ============================================================================
// Strictly opt-in (`RequestLimits.enable_stencil == false` by default -> 0 allocations,
// 0 VirtualAlloc/mmap calls). Uses SSE2 only (`x86_64_v2`-safe, zero AVX, zero FMA,
// zero `.rodata %rip` loads, zero `push`/`pop`/`sub %rsp`, volatile `%xmm0..%xmm5` only).

pub const StencilFn = *const fn (
    [*]const Inst8,
    [*]u64,
    [*]ValTag,
    u64,
    *LoopFrameState,
) callconv(TAIL_CC) void;

pub const StencilResumeEntry = struct {
    sfn: StencilFn,
    blk_start: u16,
    blk_cost: u16,
};

pub inline fn resumeEntry(fs: *LoopFrameState, pc: usize) ?StencilResumeEntry {
    const self = fs.vm;
    if (self.active_stencil_fs == null or
        self.total_hot_patches != 0 or
        fs.cur_mod != self.mod or
        self.code_version_epoch != self.stencil_cache.compiled_epoch)
    {
        return null;
    }
    return self.stencil_cache.getPcEntry(fs.cur_fn_idx, pc);
}

pub inline fn resumeFn(fs: *LoopFrameState, pc: usize) ?StencilFn {
    return if (resumeEntry(fs, pc)) |re| re.sfn else null;
}

pub const STENCIL_ENABLED_PLATFORM = @import("builtin").target.cpu.arch == .x86_64 and
    (@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag == .macos);

pub const StencilFnEntry = struct {
    slab_base: ?[*]const u8 = null,
    pc_offsets: []u64 = &.{},
    pure_leaf_off: u32 = std.math.maxInt(u32),
};

pub const WinRuntimeFunction = extern struct {
    begin_address: u32,
    end_address: u32,
    unwind_info_address: u32,
};

pub const WinUnwindInfo = extern struct {
    version_and_flags: u8 = 1,
    size_of_prolog: u8 = 0,
    count_of_codes: u8 = 0,
    frame_register_and_offset: u8 = 0,
};

pub const WinUnwindInfoAlloc = extern struct {
    version_and_flags: u8 = 1,
    size_of_prolog: u8 = 4,
    count_of_codes: u8 = 1,
    frame_register_and_offset: u8 = 0,
    code_offset: u8 = 4,
    unwind_op_and_info: u8,
    pad: u16 = 0,
};

pub const RasRange = extern struct {
    begin_off: u32,
    end_off: u32,
    /// 0 = leaf (0B), 1 = alloc40 (prolog 4B), 2 = alloc104 (prolog 4B), 3 = alloc40 cold (prolog 0B), 4 = alloc8 cold (prolog 0B)
    kind: u8,
    pad0: u8 = 0,
    pad1: u16 = 0,
};

pub const RasCpuFrame = extern struct {
    caller_fn_idx: u32,
    call_pc: u32,
    dst_reg: u16,
    pad0: u16,
    callee_fn_idx: u32,
    caller_scalars: usize,
    caller_tags: usize,
    reserved: u64,
    return_addr: usize,
};

pub const RasExitInfo = extern struct {
    cur_rsp: usize,
    leaf_vals: usize,
    leaf_tags: usize,
    leaf_fn_idx: u32,
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    slot: u8,
    set_deopt: u8,
    pad0: u16,
    deopt_tgt_pc: u32,
    pad1: u32,
    out_root_rsp: usize,
    saved_fs: usize,
};

comptime {
    if (STENCIL_ENABLED_PLATFORM) {
        if (@sizeOf(WinUnwindInfoAlloc) != 8) @compileError("WinUnwindInfoAlloc must be 8 B");
        if (@sizeOf(RasCpuFrame) != 48) @compileError("RasCpuFrame must be 48 B");
        if (@sizeOf(RasExitInfo) != 64) @compileError("RasExitInfo must be 64 B");
    }
}

pub fn materializeRasFramesToVm(fs: *LoopFrameState, info: *RasExitInfo) callconv(.c) u64 {
    @setRuntimeSafety(false);
    const self = fs.vm;
    const mod = fs.cur_mod;
    const root_rsp = fs.ras_root_rsp;
    const ras_depth = fs.ras_depth;
    info.out_root_rsp = root_rsp;

    const scalars_base = @intFromPtr(self.reg_file.scalars.ptr);
    if (ras_depth > 1) {
        const nested_count: usize = ras_depth - 1;
        const frames_ptr: [*]const RasCpuFrame = @ptrFromInt(info.cur_rsp);
        // Ensure call_frames and ActiveRegFrame capacity before pushing materialized frames.
        const need_cf = self.call_frames.sp + nested_count;
        if (need_cf > self.call_frames.frames.len) {
            self.call_frames.ensureDepth(self.rt.allocator, need_cf) catch {};
        }
        self.reg_file.frames.ensureTotalCapacity(self.rt.allocator, self.reg_file.frames.items.len + nested_count) catch {};

        var prev_frame_idx = fs.cur_frame_idx;
        var prev_pure = fs.cur_pure;
        var prev_mask: *const predecode.RefBitSet = fs.cur_mask;
        const bor_mark = self.active_borrows.items.len;
        const bv_mark = self.active_byte_views.items.len;

        var i: usize = nested_count;
        while (i > 0) {
            i -= 1;
            const rf = &frames_ptr[i];
            if (rf.dst_reg == 0xFFFF) continue;
            const caller_fn = &mod.functions[rf.caller_fn_idx];
            const callee_fn = &mod.functions[rf.callee_fn_idx];
            const caller_base_sp: usize = (rf.caller_scalars - scalars_base) >> 3;
            const next_scalars_addr: usize = if (i > 0) frames_ptr[i - 1].caller_scalars else info.leaf_vals;
            const callee_base_sp: usize = (next_scalars_addr - scalars_base) >> 3;

            const cf_sp = self.call_frames.sp;
            if (cf_sp < self.call_frames.frames.len) {
                self.call_frames.frames[cf_sp] = .{
                    .caller_mod = mod,
                    .caller_func = caller_fn,
                    .caller_fn_idx = rf.caller_fn_idx,
                    .return_ip = caller_fn.predecoded.inst8_stream.ptr + (rf.call_pc + 1),
                    .call_pc = rf.call_pc,
                    .dst_reg = rf.dst_reg,
                    .caller_base_sp = caller_base_sp,
                    .caller_scalars = @ptrFromInt(rf.caller_scalars),
                    .caller_tags = @ptrFromInt(rf.caller_tags),
                    .caller_reg_count = caller_fn.reg_count,
                    .caller_frame_idx = prev_frame_idx,
                    .caller_is_pure_scalar = prev_pure,
                    .callee_sp_restore = callee_base_sp,
                    .callee_borrow_mark = bor_mark,
                    .callee_byte_view_mark = bv_mark,
                    .callee_hot_slot = 0xFFFF_FFFF,
                    .was_overlapped = false,
                    .pushed_active_frame = false,
                    .caller_stencil_ret = null,
                    .caller_stencil_epoch = 0,
                };
                const elide_af = callee_fn.predecoded.is_pure_scalar_frame and
                    callee_fn.predecoded.can_elide_active_frame and
                    self.code_version_epoch == 1;
                if (!elide_af and self.reg_file.frames.items.len < self.reg_file.frames.capacity) {
                    const af_idx = self.reg_file.frames.items.len;
                    const mask_ptr: *const predecode.RefBitSet = if (callee_fn.predecoded.is_pure_scalar_frame)
                        &callee_fn.predecoded.may_hold_ref
                    else
                        &callee_fn.predecoded.call_ready_ref_mask;
                    self.reg_file.frames.appendAssumeCapacity(.{
                        .base = callee_base_sp,
                        .may_hold_ref = mask_ptr,
                        .overflow = null,
                        .reg_count = callee_fn.reg_count,
                        .inline_mask_idx = 0xFFFF,
                        .is_pure_scalar_frame = callee_fn.predecoded.is_pure_scalar_frame,
                        .is_overflow = false,
                        .vreg_base = 0,
                        .vreg_stride = 0,
                    });
                    self.call_frames.frames[cf_sp].pushed_active_frame = true;
                    prev_frame_idx = af_idx;
                    prev_mask = mask_ptr;
                    prev_pure = callee_fn.predecoded.is_pure_scalar_frame;
                } else {
                    prev_frame_idx = call_frames_mod.NO_ACTIVE_FRAME;
                    prev_mask = &callee_fn.predecoded.may_hold_ref;
                    prev_pure = true;
                }
                self.call_frames.sp = cf_sp + 1;
                self.depth += 1;
            }
        }
        const leaf_fn = &mod.functions[info.leaf_fn_idx];
        const leaf_base_sp: usize = (info.leaf_vals - scalars_base) >> 3;
        const leaf_aligned: usize = (@as(usize, leaf_fn.reg_count) + 1) & ~@as(usize, 1);
        self.reg_file.sp = leaf_base_sp + leaf_aligned;
        fs.cur_func = leaf_fn;
        fs.cur_fn_idx = info.leaf_fn_idx;
        fs.ops_base = leaf_fn.predecoded.inst8_stream.ptr;
        fs.side16_base = leaf_fn.predecoded.fused_stream.ptr;
        fs.array_ics = leaf_fn.predecoded.array_ics.ptr;
        fs.blocks = leaf_fn.predecoded.fused_blocks.ptr;
        fs.cur_base_sp = leaf_base_sp;
        fs.cur_frame_idx = prev_frame_idx;
        fs.cur_reg_count = leaf_fn.reg_count;
        fs.cur_mask = prev_mask;
        fs.cur_pure = prev_pure;
    }
    fs.scalars = @ptrFromInt(info.leaf_vals);
    fs.tags = @ptrFromInt(info.leaf_tags);
    fs.blk_start = info.blk_start;
    fs.blk_cost = info.blk_cost;
    if (info.set_deopt != 0) {
        fs.deopt_tgt_pc = info.deopt_tgt_pc;
    }
    fs.ras_depth = 0;
    fs.ras_root_rsp = 0;
    fs.ras_max_depth = 0;
    const fns = dispatch_fast.islandTargets();
    return @intFromPtr(fns[info.slot]);
}

pub const StencilSlab = struct {
    ptr: [*]align(4096) u8,
    size: usize,
    code_end: usize = ISLAND_BYTES,
    seh_off: usize = 0,
    seh_registered: bool = false,
    seh_table: ?*anyopaque = null,
    seh_count: u32 = 0,

    pub fn allocRw(size: usize) ?StencilSlab {
        return allocRwWithSeh(size, 64);
    }

    pub fn allocRwWithSeh(size: usize, extra_seh_bytes: usize) ?StencilSlab {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        const page_size: usize = 4096;
        const with_seh = size + (if (builtin.target.os.tag == .windows) @max(@as(usize, 64), extra_seh_bytes) else 0);
        const aligned = (with_seh + page_size - 1) & ~(page_size - 1);
        if (builtin.target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
            };
            const p = Win.VirtualAlloc(null, aligned, 0x3000, 0x04) orelse return null; // MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE
            return .{ .ptr = @ptrCast(@alignCast(p)), .size = aligned };
        } else {
            const slice = std.posix.mmap(
                null,
                aligned,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch return null;
            return .{ .ptr = @alignCast(slice.ptr), .size = slice.len };
        }
    }

    pub fn makeRxWithRanges(self: *StencilSlab, ranges: []const RasRange) bool {
        if (comptime !STENCIL_ENABLED_PLATFORM) return false;
        if (builtin.target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
                extern "kernel32" fn FlushInstructionCache(hProcess: *anyopaque, lpBaseAddress: ?*const anyopaque, dwSize: usize) callconv(.winapi) i32;
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
                extern "kernel32" fn RtlAddFunctionTable(FunctionTable: *anyopaque, EntryCount: u32, BaseAddress: u64) callconv(.winapi) u8;
            };
            const aligned_end = (self.code_end + 15) & ~@as(usize, 15);
            const rf_count: usize = if (ranges.len > 0) ranges.len else 1;
            const ui_bytes: usize = if (ranges.len > 0) 4 + 8 + 8 + 8 + 8 else 4;
            const total_seh = rf_count * @sizeOf(WinRuntimeFunction) + ui_bytes;
            const seh_off = if (aligned_end + total_seh <= self.size) aligned_end else return false;
            self.seh_off = seh_off;
            const ui_base = seh_off + rf_count * @sizeOf(WinRuntimeFunction);
            const tbl_ptr: [*]WinRuntimeFunction = @ptrCast(@alignCast(self.ptr + seh_off));
            if (ranges.len == 0) {
                const rf_end = @min(@max(self.code_end, ISLAND_BYTES + 1), seh_off);
                if (rf_end > ISLAND_BYTES and self.size >= 32) {
                    const ui_ptr: *WinUnwindInfo = @ptrCast(@alignCast(self.ptr + ui_base));
                    ui_ptr.* = .{};
                    tbl_ptr[0] = .{
                        .begin_address = 0,
                        .end_address = @intCast(rf_end),
                        .unwind_info_address = @intCast(ui_base),
                    };
                    self.seh_table = @ptrCast(tbl_ptr);
                    self.seh_count = 1;
                }
            } else {
                const ui_leaf_off: u32 = @intCast(ui_base);
                const ui_a40_off: u32 = ui_leaf_off + 4;
                const ui_a104_off: u32 = ui_a40_off + 8;
                const ui_a40_cold_off: u32 = ui_a104_off + 8;
                const ui_a8_cold_off: u32 = ui_a40_cold_off + 8;
                @as(*WinUnwindInfo, @ptrCast(@alignCast(self.ptr + ui_leaf_off))).* = .{};
                @as(*WinUnwindInfoAlloc, @ptrCast(@alignCast(self.ptr + ui_a40_off))).* = .{ .size_of_prolog = 4, .code_offset = 4, .unwind_op_and_info = 0x42 }; // alloc 40
                @as(*WinUnwindInfoAlloc, @ptrCast(@alignCast(self.ptr + ui_a104_off))).* = .{ .size_of_prolog = 4, .code_offset = 4, .unwind_op_and_info = 0xC2 }; // alloc 104
                @as(*WinUnwindInfoAlloc, @ptrCast(@alignCast(self.ptr + ui_a40_cold_off))).* = .{ .size_of_prolog = 0, .code_offset = 0, .unwind_op_and_info = 0x42 }; // cold alloc 40
                @as(*WinUnwindInfoAlloc, @ptrCast(@alignCast(self.ptr + ui_a8_cold_off))).* = .{ .size_of_prolog = 0, .code_offset = 0, .unwind_op_and_info = 0x02 }; // cold alloc 8
                var out_n: usize = 0;
                for (ranges) |rg| {
                    if (rg.end_off <= rg.begin_off or rg.end_off > seh_off) continue;
                    const uoff = switch (rg.kind) { 0 => ui_leaf_off, 1 => ui_a40_off, 2 => ui_a104_off, 3 => ui_a40_cold_off, else => ui_a8_cold_off };
                    tbl_ptr[out_n] = .{ .begin_address = rg.begin_off, .end_address = rg.end_off, .unwind_info_address = uoff };
                    out_n += 1;
                }
                if (out_n > 0) { self.seh_table = @ptrCast(tbl_ptr); self.seh_count = @intCast(out_n); }
            }
            const rx_end = @min(self.size, ((ui_base + ui_bytes) + 4095) & ~@as(usize, 4095));
            const flush_len = @min(self.size, @max(self.code_end, 1));
            var old_prot: u32 = 0;
            if (Win.VirtualProtect(self.ptr, rx_end, 0x20, &old_prot) == 0) return false; // PAGE_EXECUTE_READ
            _ = Win.FlushInstructionCache(Win.GetCurrentProcess(), self.ptr, flush_len);
            if (self.seh_table) |tbl| {
                if (Win.RtlAddFunctionTable(tbl, self.seh_count, @intFromPtr(self.ptr)) != 0) self.seh_registered = true;
            }
            return true;
        } else {
            const rx_end = @min(self.size, (@max(self.code_end, 1) + 4095) & ~@as(usize, 4095));
            if (builtin.link_libc) {
                return std.c.mprotect(@ptrCast(self.ptr), rx_end, .{ .READ = true, .EXEC = true }) == 0;
            } else if (builtin.target.os.tag == .linux) {
                return std.posix.errno(std.os.linux.mprotect(self.ptr, rx_end, .{ .READ = true, .EXEC = true })) == .SUCCESS;
            } else {
                return false;
            }
        }
    }

    pub fn makeRx(self: *StencilSlab) bool {
        return self.makeRxWithRanges(&.{});
    }

    pub fn free(self: StencilSlab) void {
        if (comptime !STENCIL_ENABLED_PLATFORM) return;
        if (builtin.target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn RtlDeleteFunctionTable(FunctionTable: *anyopaque) callconv(.winapi) u8;
                extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
            };
            if (self.seh_registered) {
                if (self.seh_table) |tbl| {
                    _ = Win.RtlDeleteFunctionTable(tbl);
                }
            }
            _ = Win.VirtualFree(self.ptr, 0, 0x8000); // MEM_RELEASE
        } else {
            const slice: []align(4096) u8 = self.ptr[0..self.size];
            std.posix.munmap(slice);
        }
    }
};

pub const StencilCache = struct {
    compiled_mod: ?*const bc.VerifiedModule = null,
    compiled_epoch: u64 = 0,
    attempted: bool = false,
    slabs: std.ArrayList(StencilSlab) = .empty,
    retired_slabs: std.ArrayList(StencilSlab) = .empty,
    entries: []StencilFnEntry = &.{},
    flat_pc_offsets: []u64 = &.{},
    retired_offset_lists: std.ArrayList([]u64) = .empty,
    hot_fns_mask: []u8 = &.{},
    deferred_any: bool = false,
    needs_tier_up: bool = false,
    compiled_fns: u32 = 0,
    total_fns: u32 = 0,
    initial_compile_ns: u64 = 0,
    cumulative_compile_ns: u64 = 0,
    compile_ns: u64 = 0,
    fast_code_bytes: u64 = 0,
    cold_code_bytes: u64 = 0,

    pub inline fn recordDeferredCall(self: *StencilCache, fn_idx: u32) void {
        if (!self.deferred_any or fn_idx >= self.hot_fns_mask.len) return;
        const v = self.hot_fns_mask[fn_idx];
        if (v >= 0x80) return;
        const nv = v + 1;
        if (nv >= 2) { self.hot_fns_mask[fn_idx] = 0x80; self.needs_tier_up = true; } else self.hot_fns_mask[fn_idx] = nv;
    }

    pub fn deinit(self: *StencilCache, allocator: std.mem.Allocator) void {
        self.releaseActiveEntries(allocator, true, true); _ = self.reclaimRetired(allocator, true);
        self.slabs.deinit(allocator); self.retired_slabs.deinit(allocator); self.retired_offset_lists.deinit(allocator);
        self.* = .{};
    }

    fn releaseActiveEntries(self: *StencilCache, allocator: std.mem.Allocator, free_now: bool, free_hot_mask: bool) void {
        if (self.flat_pc_offsets.len > 0) {
            if (free_now) allocator.free(self.flat_pc_offsets) else self.retired_offset_lists.append(allocator, self.flat_pc_offsets) catch allocator.free(self.flat_pc_offsets);
            self.flat_pc_offsets = &.{};
        }
        if (self.entries.len > 0) allocator.free(self.entries);
        self.entries = &.{};
        for (self.slabs.items) |sl| { if (free_now) sl.free() else self.retired_slabs.append(allocator, sl) catch sl.free(); }
        self.slabs.clearRetainingCapacity();
        if (free_hot_mask) {
            if (self.hot_fns_mask.len > 0) allocator.free(self.hot_fns_mask);
            self.hot_fns_mask = &.{}; self.deferred_any = false; self.needs_tier_up = false;
        }
        self.compiled_mod = null; self.compiled_epoch = 0; self.attempted = false;
    }

    pub fn retireAll(self: *StencilCache, allocator: std.mem.Allocator, can_free_now: bool) void {
        if (self.entries.len == 0 and self.slabs.items.len == 0 and self.hot_fns_mask.len == 0) {
            self.compiled_mod = null; self.compiled_epoch = 0; self.attempted = false; self.deferred_any = false; self.needs_tier_up = false;
            return;
        }
        self.releaseActiveEntries(allocator, can_free_now, true);
        if (can_free_now) _ = self.reclaimRetired(allocator, true);
    }

    pub fn reclaimRetired(self: *StencilCache, allocator: std.mem.Allocator, safe_to_free: bool) u64 {
        if (!safe_to_free) return 0;
        var count: u64 = 0;
        for (self.retired_slabs.items) |sl| {
            sl.free();
            count += 1;
        }
        self.retired_slabs.clearRetainingCapacity();
        for (self.retired_offset_lists.items) |ol| {
            allocator.free(ol);
        }
        self.retired_offset_lists.clearRetainingCapacity();
        return count;
    }

    pub inline fn getPcEntry(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilResumeEntry {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        if (fn_idx >= self.entries.len) return null;
        const e = &self.entries[fn_idx];
        const base = e.slab_base orelse return null;
        if (pc >= e.pc_offsets.len) return null;
        const packed_v = e.pc_offsets[pc];
        const off: u32 = @truncate(packed_v);
        if (off == std.math.maxInt(u32)) return null;
        return .{
            .sfn = @ptrCast(@alignCast(base + off)),
            .blk_start = @truncate(packed_v >> 48),
            .blk_cost = @truncate(packed_v >> 32),
        };
    }

    pub inline fn getPcFn(self: *const StencilCache, fn_idx: u32, pc: usize) ?StencilFn {
        return if (self.getPcEntry(fn_idx, pc)) |re| re.sfn else null;
    }

    pub fn ensureModulePcFn(
        self: *StencilCache,
        allocator: std.mem.Allocator,
        mod: *const bc.VerifiedModule,
        epoch: u64,
        fn_idx: u32,
        pc: usize,
        can_free_now: bool,
    ) ?StencilFn {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        if (self.compiled_mod == mod and self.compiled_epoch == epoch and self.attempted) {
            if (self.deferred_any and fn_idx < self.hot_fns_mask.len and self.hot_fns_mask[fn_idx] < 0x80 and stencilFnShouldCompile(&mod.functions[fn_idx])) {
                self.hot_fns_mask[fn_idx] = 0x80;
                self.needs_tier_up = true;
            }
            if (!self.needs_tier_up or !can_free_now) return self.getPcFn(fn_idx, pc);
            self.needs_tier_up = false;
            self.releaseActiveEntries(allocator, true, false);
            self.attempted = true; self.compiled_mod = mod; self.compiled_epoch = epoch;
            const t0 = readMonotonicNs();
            stencilCompileModule(self, allocator, mod, epoch, fn_idx, true) catch {
                self.releaseActiveEntries(allocator, true, true);
                self.attempted = true; self.compiled_mod = mod; self.compiled_epoch = epoch;
                return null;
            };
            self.cumulative_compile_ns +|= readMonotonicNs() -| t0;
            self.compile_ns = self.cumulative_compile_ns;
            return self.getPcFn(fn_idx, pc);
        }
        if (fn_idx >= mod.functions.len or !stencilFnShouldCompile(&mod.functions[fn_idx])) return null;
        if (self.entries.len > 0 or self.slabs.items.len > 0 or self.hot_fns_mask.len > 0) self.retireAll(allocator, can_free_now);
        self.attempted = true; self.compiled_mod = mod; self.compiled_epoch = epoch;
        const start_ns = readMonotonicNs();
        stencilCompileModule(self, allocator, mod, epoch, fn_idx, false) catch {
            self.releaseActiveEntries(allocator, can_free_now, true);
            self.attempted = true; self.compiled_mod = mod; self.compiled_epoch = epoch;
            return null;
        };
        const dt_ns = readMonotonicNs() -| start_ns;
        if (self.initial_compile_ns == 0) self.initial_compile_ns = dt_ns;
        self.cumulative_compile_ns +|= dt_ns;
        self.compile_ns = self.cumulative_compile_ns;
        return self.getPcFn(fn_idx, pc);
    }
};

pub fn readMonotonicNs() u64 {
    if (builtin.target.os.tag == .windows) {
        const Win = struct {
            extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
            extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;
        };
        var cnt: i64 = 0;
        var freq: i64 = 1;
        _ = Win.QueryPerformanceCounter(&cnt);
        _ = Win.QueryPerformanceFrequency(&freq);
        if (cnt <= 0 or freq <= 0) return 0;
        const ns: u128 = (@as(u128, @intCast(cnt)) * 1_000_000_000) / @as(u128, @intCast(freq));
        return @truncate(ns);
    } else if (builtin.target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    } else {
        return 0;
    }
}

// 384-byte Per-Slab Exit Trampoline Island slots (24 x 16B: FF 25 00 00 00 00 <u64> 90 90)
pub const ISLAND_BYTES: usize = 384;
pub const SLAB_DEFAULT_BYTES: usize = 16 * 1024;
pub const IslandSlot = enum(u8) {
    dispatch_bridge = 0,
    trap_fuel = 1,
    trap_shift = 2,
    trap_narrow = 3,
    deopt_tgt = 4,
    deopt_mid = 5,
    deopt_guard = 6,
    slow_op = 7,
    call_push = 8,
    ret_state = 9,
    alloc_compact_slow = 10,
    field_get_miss = 11,
    field_set_miss = 12,
    write_barrier_slow = 13,
    cold_pure = 14,
    call_intra_fast = 15,
    vec_op_vreg = 16,
    vec_mov_vreg = 17,
    fastcall_builtin = 18,
    math_binary_slow = 19,
    math_unary_slow = 20,
    map_get_slow = 21,
    set_has_slow = 22,
    byte_op_slow = 23,
};

pub fn populateSlabIsland(base: [*]u8) void {
    const fns = dispatch_fast.islandTargets();
    for (fns, 0..) |f, i| {
        const off = i * 16;
        base[off + 0] = 0xFF;
        base[off + 1] = 0x25;
        base[off + 2] = 0x00;
        base[off + 3] = 0x00;
        base[off + 4] = 0x00;
        base[off + 5] = 0x00;
        std.mem.writeInt(u64, base[off + 6 ..][0..8], @intFromPtr(f), .little);
        base[off + 14] = 0x90;
        base[off + 15] = 0x90;
    }
}

// Offsets verified by Zig at compile time (zero magic numbers that could drift!).
pub const OFF_FS_PHYS_OPS: i32 = @offsetOf(LoopFrameState, "phys_ops");
pub const OFF_FS_PHYS_LIMIT: i32 = @offsetOf(LoopFrameState, "phys_limit");
pub const OFF_FS_VM: i32 = @offsetOf(LoopFrameState, "vm");
pub const OFF_FS_ENTRY_CF_SP: i32 = @offsetOf(LoopFrameState, "entry_cf_sp");
pub const OFF_FS_DEPTH_LIMIT: i32 = @offsetOf(LoopFrameState, "depth_limit");
pub const OFF_FS_CUR_MOD: i32 = @offsetOf(LoopFrameState, "cur_mod");
pub const OFF_FS_CUR_FUNC: i32 = @offsetOf(LoopFrameState, "cur_func");
pub const OFF_FS_CUR_FN_IDX: i32 = @offsetOf(LoopFrameState, "cur_fn_idx");
pub const OFF_FS_OPS_BASE: i32 = @offsetOf(LoopFrameState, "ops_base");
pub const OFF_FS_SIDE16_BASE: i32 = @offsetOf(LoopFrameState, "side16_base");
pub const OFF_FS_ARRAY_ICS: i32 = @offsetOf(LoopFrameState, "array_ics");
pub const OFF_FS_BLOCKS: i32 = @offsetOf(LoopFrameState, "blocks");
pub const OFF_FS_CUR_BASE_SP: i32 = @offsetOf(LoopFrameState, "cur_base_sp");
pub const OFF_FS_CUR_FRAME_IDX: i32 = @offsetOf(LoopFrameState, "cur_frame_idx");
pub const OFF_FS_CUR_REG_COUNT: i32 = @offsetOf(LoopFrameState, "cur_reg_count");
pub const OFF_FS_SCALARS: i32 = @offsetOf(LoopFrameState, "scalars");
pub const OFF_FS_TAGS: i32 = @offsetOf(LoopFrameState, "tags");
pub const OFF_FS_VREGS: i32 = @offsetOf(LoopFrameState, "vregs");
pub const OFF_FS_VREGS_EVER_ACTIVE: i32 = @offsetOf(LoopFrameState, "vregs_ever_active");
pub const OFF_FS_CUR_VREG_BASE: i32 = @offsetOf(LoopFrameState, "cur_vreg_base");
pub const OFF_FS_CUR_VREG_STRIDE: i32 = @offsetOf(LoopFrameState, "cur_vreg_stride");
pub const OFF_FS_CUR_MASK: i32 = @offsetOf(LoopFrameState, "cur_mask");
pub const OFF_FS_CUR_PURE: i32 = @offsetOf(LoopFrameState, "cur_pure");
pub const OFF_FS_BLK_START: i32 = @offsetOf(LoopFrameState, "blk_start");
pub const OFF_FS_BLK_COST: i32 = @offsetOf(LoopFrameState, "blk_cost");
pub const OFF_FS_FUEL_ENABLED: i32 = @offsetOf(LoopFrameState, "fuel_enabled");
pub const OFF_FS_SC_EPOCH: i32 = @offsetOf(LoopFrameState, "sc_epoch");
pub const OFF_FS_NURSERY_CUR: i32 = @offsetOf(LoopFrameState, "nursery_cur");
pub const OFF_FS_EFF_NURSERY_LIMIT: i32 = @offsetOf(LoopFrameState, "eff_nursery_limit");
pub const OFF_FS_YOUNG_PTR: i32 = @offsetOf(LoopFrameState, "young_ptr");
pub const OFF_FS_YOUNG_LEN: i32 = @offsetOf(LoopFrameState, "young_len");
pub const OFF_FS_FAST_ALLOC_COUNT: i32 = @offsetOf(LoopFrameState, "fast_alloc_count");
pub const OFF_FS_MAJOR_MARKING: i32 = @offsetOf(LoopFrameState, "major_marking_active");
pub const OFF_FS_DEOPT_TGT_PC: i32 = @offsetOf(LoopFrameState, "deopt_tgt_pc");
pub const OFF_FS_CALLEE_MOD: i32 = @offsetOf(LoopFrameState, "callee_mod");
pub const OFF_FS_CALLEE_IDX: i32 = @offsetOf(LoopFrameState, "callee_idx");
pub const OFF_FS_HOT_SLOT: i32 = @offsetOf(LoopFrameState, "hot_slot");
pub const OFF_FS_ARG_BASE: i32 = @offsetOf(LoopFrameState, "arg_base");
pub const OFF_FS_ARGC: i32 = @offsetOf(LoopFrameState, "argc");
pub const OFF_FS_DST: i32 = @offsetOf(LoopFrameState, "dst");
pub const OFF_FS_OVERLAP: i32 = @offsetOf(LoopFrameState, "overlap");
pub const OFF_FS_PREPEND_ENV: i32 = @offsetOf(LoopFrameState, "prepend_env");
pub const OFF_FS_ENV_OBJ: i32 = @offsetOf(LoopFrameState, "env_obj");
pub const OFF_FS_RET_RAW: i32 = @offsetOf(LoopFrameState, "ret_raw");
pub const OFF_FS_RET_TAG: i32 = @offsetOf(LoopFrameState, "ret_tag");
pub const OFF_FS_STENCIL_RET: i32 = @offsetOf(LoopFrameState, "stencil_ret_addr");
pub const OFF_FS_STENCIL_SAVE_R9: i32 = @offsetOf(LoopFrameState, "stencil_save_r9");
pub const OFF_FS_STENCIL_HOIST1_PTR: i32 = @offsetOf(LoopFrameState, "stencil_hoist1_ptr");
pub const OFF_FS_STENCIL_HOIST1_LEN: i32 = @offsetOf(LoopFrameState, "stencil_hoist1_len");
pub const OFF_FS_STENCIL_HOIST2_PTR: i32 = @offsetOf(LoopFrameState, "stencil_hoist2_ptr");
pub const OFF_FS_STENCIL_HOIST2_LEN: i32 = @offsetOf(LoopFrameState, "stencil_hoist2_len");
pub const OFF_FS_RAS_ROOT_RSP: i32 = @offsetOf(LoopFrameState, "ras_root_rsp");
pub const OFF_FS_RAS_DEPTH: i32 = @offsetOf(LoopFrameState, "ras_depth");
pub const OFF_FS_RAS_MAX_DEPTH: i32 = @offsetOf(LoopFrameState, "ras_max_depth");

pub const OFF_VM_DEPTH: i32 = @offsetOf(VmInstance, "depth");
pub const OFF_VM_RT: i32 = @offsetOf(VmInstance, "rt");
pub const OFF_VM_HOT_HOOK: i32 = @offsetOf(VmInstance, "hot_dispatch_hook");
pub const OFF_VM_HOST_HOOK: i32 = @offsetOf(VmInstance, "host_fn_hook");
pub const OFF_VM_CODE_EPOCH: i32 = @offsetOf(VmInstance, "code_version_epoch");
pub const OFF_VM_HOT_PATCHES: i32 = @offsetOf(VmInstance, "total_hot_patches");
pub const OFF_VM_SCRATCH_CACHE: i32 = @offsetOf(VmInstance, "scratch_cache");
pub const OFF_VM_SHARED_GLOBALS: i32 = @offsetOf(VmInstance, "shared_globals");
pub const OFF_VM_GLOBALS_PTR: i32 = @offsetOf(VmInstance, "globals");
pub const OFF_VM_GLOBAL_INIT_PTR: i32 = @offsetOf(VmInstance, "global_init");
pub const OFF_TV_TAG: i32 = @offsetOf(TypedVal, "tag");
pub const OFF_TV_PAY: i32 = @offsetOf(TypedVal, "payload");
pub const OFF_TV_OBJ: i32 = @offsetOf(TypedVal, "obj_ptr");
pub const SIZE_TV: i32 = @sizeOf(TypedVal);
pub const OFF_RT_GC_NEXT_ID: i32 = @offsetOf(rt_mod.R06Runtime, "gc") + @offsetOf(gc_mod.GenGc, "next_id");
pub const OFF_RT_BC_SLOTS_PTR: i32 = @offsetOf(rt_mod.R06Runtime, "byte_cursors") + @offsetOf(rt_mod.binary_codec.ByteCursorStore, "slots") + @offsetOf(std.ArrayList(rt_mod.binary_codec.ByteCursorSlot), "items");
pub const OFF_RT_BC_SLOTS_LEN: i32 = OFF_RT_BC_SLOTS_PTR + 8;
pub const OFF_BCS_GEN: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "generation");
pub const OFF_BCS_BACKING: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "backing");
pub const OFF_BCS_IS_WRITER: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "is_writer");
pub const OFF_BCS_OFFSET: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "offset");
pub const OFF_BCS_SCRATCH_HANDLE: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "scratch_handle");
pub const OFF_VM_REG_SCALARS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars");
pub const OFF_VM_REG_SCALARS_LEN: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars") + 8;
pub const OFF_VM_REG_TAGS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "tags");
pub const OFF_VM_REG_SP: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "sp");
pub const OFF_VM_REG_FRAMES_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "frames") + @offsetOf(std.ArrayList(reg_file_mod.ActiveRegFrame), "items");
pub const OFF_VM_REG_FRAMES_LEN: i32 = OFF_VM_REG_FRAMES_PTR + 8;
pub const OFF_VM_REG_FRAMES_CAP: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "frames") + @offsetOf(std.ArrayList(reg_file_mod.ActiveRegFrame), "capacity");
pub const OFF_AF_BASE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "base");
pub const OFF_AF_MASK: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "may_hold_ref");
pub const OFF_AF_OVERFLOW: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "overflow");
pub const OFF_AF_REG_COUNT: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "reg_count");
pub const OFF_AF_INLINE_MASK_IDX: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "inline_mask_idx");
pub const OFF_AF_PURE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "is_pure_scalar_frame");
pub const OFF_AF_IS_OVERFLOW: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "is_overflow");
pub const OFF_AF_VREG_BASE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "vreg_base");
pub const OFF_AF_VREG_STRIDE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "vreg_stride");
pub const OFF_VM_CF_FRAMES: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames");
pub const OFF_VM_CF_FRAMES_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames") + 8;
pub const OFF_VM_CF_VT_ICS: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics");
pub const OFF_VM_CF_VT_ICS_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics") + 8;
pub const OFF_VM_CF_SP: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "sp");
pub const OFF_VT_EXP_TID: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "expected_type_id");
pub const OFF_VT_EPOCH: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "epoch");
pub const OFF_VT_FN_IDX: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "resolved_fn_idx");
pub const OFF_VT_ALT_COUNT: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_count");
pub const OFF_VT_ALT_TIDS: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_type_ids");
pub const OFF_VT_ALT_FN_IDXS: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_fn_idxs");

pub const HotHookCheckInfo = struct {
    off: i32,
    null_val: u8,
};

pub fn probeOptHookLayout(comptime HookT: type, base_off: i32, sample: HookT) HotHookCheckInfo {
    var null_v: ?HookT = undefined;
    var nonnull_v: ?HookT = undefined;
    @memset(std.mem.asBytes(&null_v), 0);
    @memset(std.mem.asBytes(&nonnull_v), 0);
    null_v = null;
    nonnull_v = sample;
    const nb = std.mem.asBytes(&null_v);
    const sb = std.mem.asBytes(&nonnull_v);
    if (nb.len > @sizeOf(HookT)) {
        for (@sizeOf(HookT)..nb.len) |i| {
            if (nb[i] != sb[i]) return .{ .off = base_off + @as(i32, @intCast(i)), .null_val = nb[i] };
        }
        for (0..nb.len - @sizeOf(HookT)) |i| {
            if (nb[i] != sb[i]) return .{ .off = base_off + @as(i32, @intCast(i)), .null_val = nb[i] };
        }
    }
    return .{ .off = base_off, .null_val = 0 };
}

pub fn probeHotHookLayout() HotHookCheckInfo {
    const dummy_fn = struct {
        fn d(_: *anyopaque, _: *VmInstance, _: u32, _: ?*gc_mod.GcObject, _: []const TypedVal, _: bool) types.HotDispatchResult {
            return .{};
        }
    }.d;
    return probeOptHookLayout(types.HotDispatchHook, OFF_VM_HOT_HOOK, .{ .ctx = @ptrFromInt(8), .dispatch_fn = &dummy_fn });
}

pub fn probeHostHookLayout() HotHookCheckInfo {
    const dummy_fn = struct {
        fn d(_: *anyopaque, _: *VmInstance, _: []const u16, _: []const TypedVal) types.HotDispatchResult {
            return .{};
        }
    }.d;
    return probeOptHookLayout(types.HostFnHook, OFF_VM_HOST_HOOK, .{ .ctx = @ptrFromInt(8), .call_fn = &dummy_fn });
}
pub const OFF_VM_BORROWS_LEN: i32 = @offsetOf(VmInstance, "active_borrows") + @offsetOf(std.ArrayList(?*gc_mod.GcObject), "items") + 8;
pub const OFF_VM_BVS_LEN: i32 = @offsetOf(VmInstance, "active_byte_views") + @offsetOf(std.ArrayList(rt_mod.TsfgVal), "items") + 8;

pub const OFF_SCE_HANDLE: i32 = @offsetOf(interp.ScratchCacheEntry, "handle");
pub const OFF_SCE_EPOCH: i32 = @offsetOf(interp.ScratchCacheEntry, "arena_epoch");
pub const OFF_SCE_VIEW_PTR: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "ptr");
pub const OFF_SCE_VIEW_LEN: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "len");
pub const OFF_SCE_VIEW_KIND: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "elem_kind");
pub const OFF_SCE_VIEW_MUT: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "is_mut");

pub const OFF_CF_CALLER_MOD: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_mod");
pub const OFF_CF_CALLER_FUNC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_func");
pub const OFF_CF_CALLER_FN_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_fn_idx");
pub const OFF_CF_RETURN_IP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "return_ip");
pub const OFF_CF_CALL_PC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "call_pc");
pub const OFF_CF_DST_REG: i32 = @offsetOf(call_frames_mod.VmCallFrame, "dst_reg");
pub const OFF_CF_CALLER_BASE_SP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_base_sp");
pub const OFF_CF_CALLER_SCALARS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_scalars");
pub const OFF_CF_CALLER_TAGS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_tags");
pub const OFF_CF_CALLER_REG_CNT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_reg_count");
pub const OFF_CF_CALLER_FRAME_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_frame_idx");
pub const OFF_CF_CALLER_PURE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_is_pure_scalar");
pub const OFF_CF_SP_RESTORE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_sp_restore");
pub const OFF_CF_BORROW_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_borrow_mark");
pub const OFF_CF_BV_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_byte_view_mark");
pub const OFF_CF_HOT_SLOT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_hot_slot");
pub const OFF_CF_WAS_OVERLAPPED: i32 = @offsetOf(call_frames_mod.VmCallFrame, "was_overlapped");
pub const OFF_CF_PUSHED_AF: i32 = @offsetOf(call_frames_mod.VmCallFrame, "pushed_active_frame");
pub const OFF_CF_STENCIL_RET: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_ret");
pub const OFF_CF_STENCIL_EPOCH: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_epoch");

pub const OFF_OBJ_ID: i32 = @offsetOf(gc_mod.GcObject, "id");
pub const OFF_OBJ_TYPE_ID: i32 = @offsetOf(gc_mod.GcObject, "type_id");
pub const OFF_OBJ_KIND: i32 = @offsetOf(gc_mod.GcObject, "kind");
pub const OFF_OBJ_GEN: i32 = @offsetOf(gc_mod.GcObject, "generation");
pub const OFF_OBJ_AGE: i32 = @offsetOf(gc_mod.GcObject, "age");
pub const OFF_OBJ_COLOR: i32 = @offsetOf(gc_mod.GcObject, "color");
pub const OFF_OBJ_IN_REM_SET: i32 = @offsetOf(gc_mod.GcObject, "in_remembered_set");
pub const OFF_OBJ_ALLOC_MODE: i32 = @offsetOf(gc_mod.GcObject, "alloc_mode");
pub const OFF_OBJ_DETACHED: i32 = @offsetOf(gc_mod.GcObject, "detached_mask");
pub const OFF_OBJ_IN_HB_LIST: i32 = @offsetOf(gc_mod.GcObject, "in_heap_backed_list");
pub const OFF_OBJ_AUX_U32: i32 = @offsetOf(gc_mod.GcObject, "aux_u32");
pub const OFF_OBJ_AUX_U32_2: i32 = @offsetOf(gc_mod.GcObject, "aux_u32_2");
pub const OFF_OBJ_AUX_U64: i32 = @offsetOf(gc_mod.GcObject, "aux_u64");
pub const OFF_OBJ_BYTES_PTR: i32 = @offsetOf(gc_mod.GcObject, "bytes");
pub const OFF_OBJ_BYTES_LEN: i32 = @offsetOf(gc_mod.GcObject, "bytes") + 8;
pub const OFF_OBJ_SCALARS_PTR: i32 = @offsetOf(gc_mod.GcObject, "scalars");
pub const OFF_OBJ_SCALARS_LEN: i32 = @offsetOf(gc_mod.GcObject, "scalars") + 8;
pub const OFF_OBJ_EDGES_PTR: i32 = @offsetOf(gc_mod.GcObject, "edges");
pub const OFF_OBJ_EDGES_LEN: i32 = @offsetOf(gc_mod.GcObject, "edges") + 8;
pub const OFF_OBJ_APPROX_BYTES: i32 = @offsetOf(gc_mod.GcObject, "approx_bytes");
pub const OFF_OBJ_BLOCK_BYTES: i32 = @offsetOf(gc_mod.GcObject, "block_bytes");
pub const OFF_OBJ_FWD_PTR: i32 = @offsetOf(gc_mod.GcObject, "forward_ptr");

pub const OFF_FN_REG_COUNT: i32 = @offsetOf(bc.VerifiedFunction, "reg_count");
pub const OFF_FN_PARAM_COUNT: i32 = @offsetOf(bc.VerifiedFunction, "param_count");
pub const OFF_FN_PRE: i32 = @offsetOf(bc.VerifiedFunction, "predecoded");
pub const OFF_FN_INST8_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "inst8_stream");
pub const OFF_FN_FUSED_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_stream");
pub const OFF_FN_AIC_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "array_ics");
pub const OFF_FN_BLK_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_blocks");
pub const OFF_FN_MAY_HOLD_REF: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "may_hold_ref");
pub const OFF_FN_CALL_READY_MASK: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "call_ready_ref_mask");
pub const OFF_FN_ENTRY_TAGS_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "entry_tags");
pub const OFF_FN_ENTRY_TAGS_LEN: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "entry_tags") + 8;
pub const OFF_FN_PURE_FRAME: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "is_pure_scalar_frame");
pub const OFF_FN_CAN_ELIDE_AF: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "can_elide_active_frame");
pub const OFF_FN_VREG_STRIDE: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "vreg_stride");
pub const OFF_FN_HAS_UNINIT_NONPARAM: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "has_uninit_nonparam_scalars");

comptime {
    if (STENCIL_ENABLED_PLATFORM) {
        const assertSliceLayout = struct {
            fn check(comptime SliceT: type) void {
                if (@typeInfo(SliceT).pointer.size != .slice or @sizeOf(SliceT) != 2 * @sizeOf(usize) or @sizeOf(usize) != 8) {
                    @compileError("Slice layout assumption violated (expected 16B { ptr, len } slice)");
                }
            }
        }.check;
        assertSliceLayout([]align(16) u64);
        assertSliceLayout([]call_frames_mod.VmCallFrame);
        assertSliceLayout([]call_frames_mod.VtableCallSiteIc);
        assertSliceLayout(std.ArrayList(?*gc_mod.GcObject).Slice);
        assertSliceLayout(std.ArrayList(rt_mod.TsfgVal).Slice);
        if (@sizeOf(@TypeOf((@as(gc_mod.GcObject, undefined)).id)) != 8 or @import("builtin").target.cpu.arch.endian() != .little) {
            @compileError("OFF_OBJ_ID + 4 requires little-endian u64 GcObject.id");
        }
        if (@sizeOf(predecode.PredecodedInst) != 16) {
            @compileError("side16 stride assumption violated");
        }
    }
}

pub inline fn next_pc_u16(next_pc: usize) u16 {
    return @intCast(next_pc);
}

pub const R_RAX: u8 = 0;
pub const R_CL_SCRATCH: u8 = 1; // %rcx / %cl
pub const R_RCX_TMP: u8 = R_CL_SCRATCH;
pub const R_RDX: u8 = 2;
pub const R_RBX: u8 = 3; // callee-saved in outer Win64/SysV caller, caller-saved in preserve_none
pub const R_RSI: u8 = 6;
pub const R_FS: u8 = 7; // %rdi (param 4)
pub const R_R8: u8 = 8;
pub const R_R9: u8 = 9;
pub const R_R10: u8 = 10;
pub const R_R11: u8 = 11;
pub const R_IP: u8 = 12; // %r12 (param 0, cold-exit ip only; needs SIB 0x24 as base)
pub const R_VALS: u8 = 13; // %r13 (param 1; needs Mod 01 + disp8=0 for disp=0)
pub const R_TAGS: u8 = 14; // %r14 (param 2)
pub const R_FUEL: u8 = 15; // %r15 (param 3)

pub const LOOP_GPR_POOL = [_]u8{ R_RSI, R_RDX, R_CL_SCRATCH, R_R8, R_R9, R_RBX };
pub const LOOP_XMM_POOL = [_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

pub const CC_E: u8 = 0x84;
pub const CC_NE: u8 = 0x85;
pub const CC_B: u8 = 0x82;
pub const CC_AE: u8 = 0x83;
pub const CC_BE: u8 = 0x86;
pub const CC_A: u8 = 0x87;
pub const CC_L: u8 = 0x8C;
pub const CC_GE: u8 = 0x8D;
pub const CC_LE: u8 = 0x8E;
pub const CC_G: u8 = 0x8F;

pub const PinKind = enum(u8) {
    none = 0,
    i32 = 1,
    u32 = 2,
    bool_v = 3,
    f32 = 4,
    f64 = 5,
    vec3f = 6,
    vec4f = 7,
    quatf = 8,
    conflict = 255,

    pub fn isGpr(self: PinKind) bool {
        return self == .i32 or self == .u32 or self == .bool_v;
    }
    pub fn isXmmScalar(self: PinKind) bool {
        return self == .f32 or self == .f64;
    }
    pub fn isVec(self: PinKind) bool {
        return self == .vec3f or self == .vec4f or self == .quatf;
    }
    pub fn toValTag(self: PinKind) ValTag {
        return switch (self) {
            .i32 => .i32,
            .u32 => .u32,
            .bool_v => .bool,
            .f32 => .f32,
            .f64 => .f64,
            .vec3f => .vec3f,
            .vec4f => .vec4f,
            .quatf => .quatf,
            else => .@"undefined",
        };
    }
};

pub const PinnedGpr = struct {
    bc_reg: u8,
    phys: u8,
    kind: PinKind,
    live_in: bool = false,
    needs_guard: bool = false,
    dirty: bool = false,
};

pub const PinnedXmm = struct {
    bc_reg: u8,
    phys: u8,
    kind: PinKind,
    v_idx: u8 = NO_REG8,
    live_in: bool = true,
    needs_guard: bool = false,
    dirty: bool = false,
    unwashed: bool = false,
};

pub const FlushPlan = struct {
    gprs: [6]PinnedGpr = undefined,
    gpr_len: u8 = 0,
    xmms: [12]PinnedXmm = undefined,
    xmm_len: u8 = 0,
    dirty_gpr_mask: u16 = 0,
    dirty_xmm_mask: u16 = 0,
    xmm_unwashed_nan_mask: u16 = 0,
    has_vregs_base_r10: bool = false,
    // Optional dirty vreg indices (non-pinned Mat4/Vec4 written in loop without per-op canon)
    dirty_vregs: [32]u8 = @splat(NO_REG8),
    dirty_vreg_len: u8 = 0,
    // Deferred inline vreg handle writes (`vals[pack_bc] = VREG_INLINE_BIT | (base + pack_vidx)`).
    pack_bc: [16]u8 = @splat(NO_REG8),
    pack_vidx: [16]u8 = @splat(NO_REG8),
    pack_tag: [16]u8 = @splat(0),
    pack_len: u8 = 0,
};

pub const ColdTrailerKey = struct {
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
    set_deopt_tgt: bool,
    deopt_tgt_pc: u32,
    flush_plan_idx: u32,
    jump_to_bc_fn: u32,
    jump_to_bc_pc: u32,
    in_ras: bool = false,
    ras_fn_idx: u32 = 0,
};

pub const ColdExitFixup = struct {
    patch_off: u32, // offset of rel32 inside jcc/jmp
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
    set_deopt_tgt: bool = false,
    deopt_tgt_pc: u32 = 0,
    flush_plan_idx: u32 = std.math.maxInt(u32),
    jump_to_bc_fn: u32 = std.math.maxInt(u32),
    jump_to_bc_pc: u32 = 0,
    in_ras: bool = false,
    ras_fn_idx: u32 = 0,
};

pub const RasCallFixup = struct {
    patch_off: u32, // offset of rel32 inside E8 call
    tgt_fn_idx: u32,
};

pub const RasMissFixup = struct {
    patch_off: u32,
    fn_idx: u32,
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    target_idx: u32, // 0xFFFF_FFFF = dynamic (uses %eax)
    arg_base: u16,
    argc: u16,
    dst: u16,
    is_post_deopt: bool = false,
    deopt_tgt_pc: u32 = 0,
};

pub const BcJumpFixup = struct {
    patch_off: u32, // offset of rel32 inside jmp/jcc
    tgt_fn_idx: u32,
    tgt_pc: u32,
};

pub const SelfAddrFixup = struct {
    patch_off: u32, // offset of imm64 inside movabsq
    exact_off: u32, // offset inside slab
};


const buf_mod = @import("stencil-x64-buf.zig");
const inst_mod = @import("stencil-x64-inst.zig");
const loop_plan = @import("stencil-x64-loop-plan.zig");
const loop_emit = @import("stencil-x64-loop-emit.zig");
pub const StencilCodeBuf = buf_mod.StencilCodeBuf;
const findInnermostLoops = loop_plan.findInnermostLoops;
const buildLoopPinPlan = loop_plan.buildLoopPinPlan;
const NaturalLoop = loop_plan.NaturalLoop;
const emitPinnedLoop = loop_emit.emitPinnedLoop;
const stencilEmitInst = inst_mod.stencilEmitInst;

pub const BcachePair = struct { reg: u8, val: u32 };
pub const BcacheSnap = struct { start: u32, len: u16 };

pub const BlockCache = struct {
    obj_tid_shape: [256]u32 align(8) = @splat(0),
    has_any: bool = false,

    pub fn clear(self: *BlockCache) void {
        if (!self.has_any) return;
        @memset(&self.obj_tid_shape, 0);
        self.has_any = false;
    }
    pub inline fn invalidate(self: *BlockCache, reg: u8) void { self.obj_tid_shape[reg] = 0; }
    pub inline fn checkOrRecordCompact(self: *BlockCache, obj_reg: u8, tid_and_shape: u32) bool {
        const key = tid_and_shape | 0x0080_0000;
        if (self.obj_tid_shape[obj_reg] == key) return true;
        self.obj_tid_shape[obj_reg] = key;
        self.has_any = true;
        return false;
    }
    pub fn snapshot(self: *const BlockCache, ta: std.mem.Allocator, pairs: *std.ArrayList(BcachePair)) !?BcacheSnap {
        if (!self.has_any) return null;
        const start: u32 = @intCast(pairs.items.len);
        const qw: *const [128]u64 = @ptrCast(&self.obj_tid_shape);
        for (qw, 0..) |w, qi| {
            if (w == 0) continue;
            const r0: u8 = @intCast(qi * 2);
            const lo: u32 = @truncate(w);
            const hi: u32 = @truncate(w >> 32);
            if (lo != 0) try pairs.append(ta, .{ .reg = r0, .val = lo });
            if (hi != 0) try pairs.append(ta, .{ .reg = r0 + 1, .val = hi });
        }
        const n = pairs.items.len - start;
        return if (n == 0) null else .{ .start = start, .len = @intCast(n) };
    }
    pub fn restore(self: *BlockCache, pairs: []const BcachePair) void {
        self.clear();
        for (pairs) |pr| self.obj_tid_shape[pr.reg] = pr.val;
        self.has_any = pairs.len > 0;
    }
};

pub fn isSafeBcacheBranchOp(opc: u8) bool {
    return switch (opc) {
        @intFromEnum(Op.br), @intFromEnum(Op.cond_br), regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        @intFromEnum(Op.super_br_if_lt_i32), @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp), @intFromEnum(Op.super_br_if_eq_imm),
        => true,
        else => false,
    };
}


pub fn stencilOpcodeSupported(opc: u8) bool {
    return switch (opc) {
        @intFromEnum(Op.nop), @intFromEnum(Op.fuel), @intFromEnum(Op.const_i32), @intFromEnum(Op.const_u32), @intFromEnum(Op.const_bool),
        @intFromEnum(Op.const_undef), @intFromEnum(Op.const_null), @intFromEnum(Op.const_f64), @intFromEnum(Op.const_f32), @intFromEnum(Op.mov),
        @intFromEnum(Op.assert_non_null), @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32), @intFromEnum(Op.mul_i32), @intFromEnum(Op.lt_i32),
        @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32), @intFromEnum(Op.bool_not), @intFromEnum(Op.int_wrap),
        @intFromEnum(Op.lt_u32), @intFromEnum(Op.add_f64), @intFromEnum(Op.sub_f64), @intFromEnum(Op.mul_f64), @intFromEnum(Op.div_f64),
        @intFromEnum(Op.neg_f64), @intFromEnum(Op.lt_f64), @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64),
        @intFromEnum(Op.add_f32), @intFromEnum(Op.sub_f32), @intFromEnum(Op.mul_f32), @intFromEnum(Op.div_f32), @intFromEnum(Op.strict_eq),
        @intFromEnum(Op.guard_fn_id), @intFromEnum(Op.br), @intFromEnum(Op.cond_br), @intFromEnum(Op.mark_init), @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method), @intFromEnum(Op.call_hot), @intFromEnum(Op.call_vtable), @intFromEnum(Op.call_host), @intFromEnum(Op.ret),
        @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32), @intFromEnum(Op.super_sub_mul_i32_imm),
        @intFromEnum(Op.super_br_if_lt_i32), @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.vec_op), @intFromEnum(Op.vec_field_get), @intFromEnum(Op.math_unary), @intFromEnum(Op.math_binary),
        @intFromEnum(Op.super_field_get_ic_arith), @intFromEnum(Op.super_field_inc_ic), @intFromEnum(Op.array_len), @intFromEnum(Op.array_new),
        @intFromEnum(Op.array_push), @intFromEnum(Op.array_pop), @intFromEnum(Op.field_get), @intFromEnum(Op.field_set), @intFromEnum(Op.conv_scalar),
        @intFromEnum(Op.super_br_if_eq_imm), @intFromEnum(Op.macro_branch_loop), @intFromEnum(Op.scratch_span_get), @intFromEnum(Op.scratch_span_set),
        @intFromEnum(Op.gc_safepoint), regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS, regtypes.OP_CONST_BOOL_SS,
        regtypes.OP_CONST_F64_SS, regtypes.OP_MOV_SS, regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS, regtypes.OP_NEG_I32_SS,
        regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS, regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS,
        regtypes.OP_BIT_XOR_I32_SS, regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS, regtypes.OP_CONV_I32_TO_U32_SS,
        regtypes.OP_VEC_MOV, regtypes.OP_FASTCALL_BUILTIN, regtypes.OP_BOOL_NOT_SS, regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS,
        regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS, regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS,
        regtypes.OP_DIV_F64_SS, regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS,
        regtypes.OP_NEG_F64_SS, regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS, regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS,
        regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS, regtypes.OP_WARM_PURE_SIDECAR,
        regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST, regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST, regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST, regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS, regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS, regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS, regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS, regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_NEW_COMPACT8_FAST,
        regtypes.OP_FIELD_GET_COMPACT_SCALAR, regtypes.OP_FIELD_GET_COMPACT_REF, regtypes.OP_FIELD_SET_COMPACT_SCALAR,
        regtypes.OP_FIELD_SET_COMPACT_REF, regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS,
        regtypes.OP_ARRAY_GET_PACKED_REF_IC, regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS,
        regtypes.OP_SCRATCH_GET_SS, regtypes.OP_SCRATCH_SET_SS, regtypes.OP_CALL_INTRA_SCALAR_FAST, regtypes.OP_SUPER_ADD_I32_IMM_SS,
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS, regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS, regtypes.OP_SUPER_ARITH2_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS, regtypes.OP_MACRO_ARITH_I32_SS,
        regtypes.OP_ARRAY_SWAP_I32_IC,
        => true,
        else => false,
    };
}

pub fn inst8BranchTarget(f: *const bc.VerifiedFunction, pc: usize, ins: Inst8) ?struct { tgt: ?usize, exit_pc: ?usize, is_terminator: bool } {
    switch (ins.op) {
        @intFromEnum(Op.br), @intFromEnum(Op.cond_br), regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST, regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS, regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS, regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS, regtypes.OP_SUPER_FOR_INC1_LT_I32_SS, @intFromEnum(Op.super_br_if_lt_i32),
        => return .{
            .tgt = if (ins.imm32 >= 0) @intCast(ins.imm32) else null,
            .exit_pc = null,
            .is_terminator = true,
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (ins.imm32 >= 0) @intCast(@as(u32, @bitCast(ins.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_for_inc_lt_backedge), regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (s16.imm32 >= 0) @intCast(@as(u32, @bitCast(s16.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp), @intFromEnum(Op.super_br_if_eq_imm),
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (s16.imm32 >= 0) @intCast(s16.imm32) else null,
                .exit_pc = null,
                .is_terminator = true,
            };
        },
        regtypes.OP_COLD_SIDECAR => {
            const s16 = f.predecoded.fused_stream[pc];
            return switch (s16.op) {
                @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.br), @intFromEnum(Op.cond_br),
                => .{
                    .tgt = if (s16.imm32 >= 0) @intCast(s16.imm32) else null,
                    .exit_pc = null,
                    .is_terminator = true,
                },
                @intFromEnum(Op.guard_fn_id), @intFromEnum(Op.guard_shape),
                => .{ .tgt = s16.dst, .exit_pc = null, .is_terminator = false },
                @intFromEnum(Op.call_host), @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method), @intFromEnum(Op.call_hot),
                @intFromEnum(Op.call_vtable), @intFromEnum(Op.call_indirect), @intFromEnum(Op.throw_exc), @intFromEnum(Op.ret),
                @intFromEnum(Op.unreachable_trap),
                => .{ .tgt = null, .exit_pc = null, .is_terminator = true },
                else => null,
            };
        },
        @intFromEnum(Op.macro_branch_loop) => return .{
            .tgt = f.predecoded.fused_stream[pc].dst,
            .exit_pc = null,
            .is_terminator = true,
        },
        @intFromEnum(Op.guard_fn_id), @intFromEnum(Op.guard_shape),
        => return .{
            .tgt = f.predecoded.fused_stream[pc].dst,
            .exit_pc = null,
            .is_terminator = false,
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method), @intFromEnum(Op.call_hot), @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_indirect), @intFromEnum(Op.call_host), regtypes.OP_CALL_INTRA_SCALAR_FAST, @intFromEnum(Op.ret),
        @intFromEnum(Op.throw_exc),
        => return .{ .tgt = null, .exit_pc = null, .is_terminator = true },
        else => return null,
    }
}

fn fnHasLoopBackedge(f: *const bc.VerifiedFunction) bool {
    for (f.predecoded.inst8_stream, 0..) |ins, pc| { if (inst8BranchTarget(f, pc, ins)) |info| if (info.tgt) |t| if (t <= pc) return true; }
    return false;
}
pub fn stencilFnShouldCompile(f: *const bc.VerifiedFunction) bool {
    if (f.predecoded.has_tile_program or !f.predecoded.has_inst8 or f.predecoded.inst8_stream.len == 0 or f.predecoded.inst8_stream.len > 16384) return false;
    if (fnHasLoopBackedge(f)) return true;
    for (f.predecoded.inst8_stream) |ins| if (ins.op == @intFromEnum(Op.global_set) or ins.op == @intFromEnum(Op.env_new)) return false;
    return true;
}

const InlineAnalysis = struct {
    ok: bool = false,
    worst_cost: u16 = 0,
    worst_fuel: u16 = 0,
    writes: u8 = 0,
};

fn analyzeFnInline(mod: *const bc.VerifiedModule, f: *const bc.VerifiedFunction) InlineAnalysis {
    if (!f.predecoded.has_inst8 or f.predecoded.vreg_stride != 0 or f.predecoded.has_uninit_nonparam_scalars) return .{};
    if (f.handlers.len != 0 or f.predecoded.fused_handlers.len != 0 or f.reg_count > 64) return .{};
    const ops = f.predecoded.inst8_stream;
    if (ops.len == 0 or ops.len > 28) return .{};
    const blocks = f.predecoded.fused_blocks;
    var writes: u8 = 0;
    var max_fuel: [29]u16 = @splat(0);
    var max_cost: [29]u16 = @splat(0);
    var has_write_on_path: [29]bool = @splat(false);
    var mut_compact_reg: [29]u8 = @splat(NO_REG8);
    var reachable: [29]bool = @splat(false);
    reachable[0] = true;
    max_cost[0] = blocks[0].phys_cost;
    var best_fuel: u16 = 0;
    var best_cost: u16 = 0;
    var saw_ret = false;
    var arr_checked_cnt: u8 = 0;
    var arr_checked_a: [4]u8 = @splat(NO_REG8);
    var arr_checked_i: [4]u8 = @splat(NO_REG8);
    var arr_checked_k: [4]u8 = @splat(0);
    var arr_reg_written: u64 = 0;
    var any_branch = false;

    for (ops, 0..) |ins, pc| {
        const opc = ins.op;
        var is_term = false;
        var tgt_opt: ?usize = null;
        var is_fuel = false;
        var is_ret = false;
        switch (opc) {
            @intFromEnum(Op.nop) => {},
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS, regtypes.OP_CONST_BOOL_SS,
            regtypes.OP_CONST_F64_SS, @intFromEnum(Op.const_i32), @intFromEnum(Op.const_u32), @intFromEnum(Op.const_bool),
            @intFromEnum(Op.const_undef), @intFromEnum(Op.const_null), regtypes.OP_MOV_SS, @intFromEnum(Op.mov),
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS, @intFromEnum(Op.add_i32),
            @intFromEnum(Op.sub_i32), @intFromEnum(Op.mul_i32), regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS,
            regtypes.OP_MUL_I32_IMM_SS, regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS,
            regtypes.OP_GE_I32_SS, @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32),
            @intFromEnum(Op.ge_i32), regtypes.OP_BOOL_NOT_SS, @intFromEnum(Op.bool_not),
            => {
                if (ins.dst < 64) arr_reg_written |= (@as(u64, 1) << @intCast(ins.dst));
            },
            @intFromEnum(Op.super_add_i32_imm), regtypes.OP_SUPER_ADD_I32_IMM_SS, @intFromEnum(Op.super_inc_local_i32),
            => {
                const s16 = f.predecoded.fused_stream[pc];
                if (s16.dst < 64) arr_reg_written |= (@as(u64, 1) << @intCast(s16.dst));
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                const s16 = f.predecoded.fused_stream[pc];
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor), @intFromEnum(Op.bit_not),
                    => {
                        if (has_write_on_path[pc]) return .{};
                        if (s16.dst < 64) arr_reg_written |= (@as(u64, 1) << @intCast(s16.dst));
                    },
                    else => return .{},
                }
            },
            @intFromEnum(Op.strict_eq) => {
                if (has_write_on_path[pc]) return .{};
                if (ins.dst < 64) arr_reg_written |= (@as(u64, 1) << @intCast(ins.dst));
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR, regtypes.OP_FIELD_GET_COMPACT_REF,
            => {
                if (has_write_on_path[pc]) {
                    if (mut_compact_reg[pc] != ins.a) return .{};
                }
                if (ins.a >= 64 or ins.dst >= 64) return .{};
                arr_reg_written |= (@as(u64, 1) << @intCast(ins.dst));
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                if (ins.a >= 64 or ins.dst >= 64) return .{};
                const imm_u: u32 = @bitCast(ins.imm32);
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (has_write_on_path[pc]) {
                    if (mut_compact_reg[pc] != ins.a) return .{};
                    if (tag_byte == @intFromEnum(ValTag.f64) or tag_byte == @intFromEnum(ValTag.f32)) return .{};
                } else {
                    mut_compact_reg[pc] = ins.a;
                    has_write_on_path[pc] = true;
                }
                writes +|= 1;
            },
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS,
            regtypes.OP_ARRAY_GET_PACKED_REF_IC,
            => {
                if (has_write_on_path[pc]) return .{};
                if (ins.a >= 64 or ins.b >= 64 or ins.dst >= 64) return .{};
                const kind: u8 = switch (opc) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => 6,
                    regtypes.OP_ARRAY_GET_F64_IC_SS => 11,
                    regtypes.OP_ARRAY_GET_BOOL_IC_SS => 3,
                    else => 12,
                };
                if (!any_branch and arr_checked_cnt < 4) {
                    const a_bit = @as(u64, 1) << @intCast(ins.a);
                    const b_bit = @as(u64, 1) << @intCast(ins.b);
                    if ((arr_reg_written & (a_bit | b_bit)) == 0) {
                        arr_checked_a[arr_checked_cnt] = ins.a;
                        arr_checked_i[arr_checked_cnt] = ins.b;
                        arr_checked_k[arr_checked_cnt] = kind;
                        arr_checked_cnt += 1;
                    }
                }
                arr_reg_written |= (@as(u64, 1) << @intCast(ins.dst));
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS,
            => {
                if (ins.a >= 64 or ins.b >= 64 or ins.dst >= 64) return .{};
                const kind: u8 = switch (opc) {
                    regtypes.OP_ARRAY_SET_I32_IC_SS => 6,
                    regtypes.OP_ARRAY_SET_F64_IC_SS => 11,
                    else => 3,
                };
                var pair_ok = false;
                if (!any_branch) {
                    const a_bit = @as(u64, 1) << @intCast(ins.a);
                    const b_bit = @as(u64, 1) << @intCast(ins.b);
                    if ((arr_reg_written & (a_bit | b_bit)) == 0) {
                        for (0..arr_checked_cnt) |ci| {
                            if (arr_checked_a[ci] == ins.a and arr_checked_i[ci] == ins.b and arr_checked_k[ci] == kind) {
                                pair_ok = true;
                                break;
                            }
                        }
                    }
                }
                if (has_write_on_path[pc] and !pair_ok) return .{};
                if (!has_write_on_path[pc]) {
                    has_write_on_path[pc] = true;
                    mut_compact_reg[pc] = NO_REG8;
                    if (!any_branch and arr_checked_cnt < 4) {
                        const a_bit = @as(u64, 1) << @intCast(ins.a);
                        const b_bit = @as(u64, 1) << @intCast(ins.b);
                        if ((arr_reg_written & (a_bit | b_bit)) == 0) {
                            arr_checked_a[arr_checked_cnt] = ins.a;
                            arr_checked_i[arr_checked_cnt] = ins.b;
                            arr_checked_k[arr_checked_cnt] = kind;
                            arr_checked_cnt += 1;
                        }
                    }
                }
                writes +|= 1;
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                if (ins.imm32 != 0 or has_write_on_path[pc]) return .{};
                has_write_on_path[pc] = true;
                mut_compact_reg[pc] = NO_REG8;
                writes +|= 1;
            },
            @intFromEnum(Op.fuel) => is_fuel = true,
            @intFromEnum(Op.br) => {
                if (ins.imm32 < 0) return .{};
                const t: usize = @intCast(ins.imm32);
                if (t <= pc or t >= ops.len) return .{};
                tgt_opt = t;
                is_term = true;
                any_branch = true;
            },
            @intFromEnum(Op.cond_br), regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST,
            regtypes.OP_BR_IF_NE_I32_FAST,
            => {
                if (ins.imm32 < 0) return .{};
                const t: usize = @intCast(ins.imm32);
                if (t <= pc or t >= ops.len) return .{};
                tgt_opt = t;
                any_branch = true;
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const s16 = f.predecoded.fused_stream[pc];
                if (s16.imm32 < 0) return .{};
                const t: usize = @intCast(s16.imm32);
                if (t <= pc or t >= ops.len) return .{};
                tgt_opt = t;
                any_branch = true;
            },
            @intFromEnum(Op.ret) => {
                saw_ret = true;
                is_ret = true;
                is_term = true;
            },
            else => return .{},
        }
        if (opc == regtypes.OP_CONST_F64_SS and (@as(usize, @intCast(ins.imm32)) >= mod.const_pool_f64.len)) return .{};
        if (reachable[pc]) {
            const nf: u16 = max_fuel[pc] + @as(u16, @intFromBool(is_fuel));
            if (is_ret) {
                if (nf > best_fuel) best_fuel = nf;
                if (max_cost[pc] > best_cost) best_cost = max_cost[pc];
            } else {
                if (tgt_opt) |t| {
                    reachable[t] = true;
                    const tc = max_cost[pc] + blocks[t].phys_cost;
                    if (nf > max_fuel[t]) max_fuel[t] = nf;
                    if (tc > max_cost[t]) max_cost[t] = tc;
                    if (has_write_on_path[pc]) {
                        if (has_write_on_path[t] and mut_compact_reg[t] != mut_compact_reg[pc]) {
                            mut_compact_reg[t] = NO_REG8;
                        } else {
                            mut_compact_reg[t] = mut_compact_reg[pc];
                        }
                        has_write_on_path[t] = true;
                    }
                }
                if (!is_term and pc + 1 < ops.len) {
                    const next_pc = pc + 1;
                    const next_blk_add: u16 = if (tgt_opt != null) blocks[next_pc].phys_cost else 0;
                    const nc = max_cost[pc] + next_blk_add;
                    reachable[next_pc] = true;
                    if (nf > max_fuel[next_pc]) max_fuel[next_pc] = nf;
                    if (nc > max_cost[next_pc]) max_cost[next_pc] = nc;
                    if (has_write_on_path[pc]) {
                        if (has_write_on_path[next_pc] and mut_compact_reg[next_pc] != mut_compact_reg[pc]) {
                            mut_compact_reg[next_pc] = NO_REG8;
                        } else {
                            mut_compact_reg[next_pc] = mut_compact_reg[pc];
                        }
                        has_write_on_path[next_pc] = true;
                    }
                }
            }
        }
    }
    if (!saw_ret) return .{};
    return .{ .ok = true, .worst_cost = best_cost, .worst_fuel = best_fuel, .writes = writes };
}

fn fnCanReturnRef(f: *const bc.VerifiedFunction) bool {
    if (f.predecoded.is_pure_scalar_frame) return false;
    for (f.predecoded.inst8_stream) |ins| {
        if (ins.op == @intFromEnum(Op.ret) and ins.a != NO_REG8) {
            if (ins.a >= 64 or f.predecoded.may_hold_ref.isSet(ins.a) or f.predecoded.call_ready_ref_mask.isSet(ins.a)) {
                return true;
            }
        }
    }
    return false;
}

fn prevOpCanCallFallthrough(opc: u8) bool {
    return switch (opc) {
        regtypes.OP_CALL_INTRA_SCALAR_FAST, @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method), @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable), @intFromEnum(Op.call_indirect), @intFromEnum(Op.call_host), regtypes.OP_NEW_COMPACT8_FAST,
        regtypes.OP_FIELD_GET_COMPACT_SCALAR, regtypes.OP_FIELD_GET_COMPACT_REF, regtypes.OP_FIELD_SET_COMPACT_SCALAR,
        regtypes.OP_FIELD_SET_COMPACT_REF, @intFromEnum(Op.field_get), @intFromEnum(Op.field_set), @intFromEnum(Op.array_new),
        @intFromEnum(Op.array_push), @intFromEnum(Op.array_pop), @intFromEnum(Op.array_len), regtypes.OP_ARRAY_GET_IC,
        regtypes.OP_ARRAY_SET_IC, regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS,
        regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC, regtypes.OP_ARRAY_SET_I32_IC_SS,
        regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS, regtypes.OP_SCRATCH_GET_SS, regtypes.OP_SCRATCH_SET_SS,
        @intFromEnum(Op.scratch_span_get), @intFromEnum(Op.scratch_span_set), regtypes.OP_FASTCALL_BUILTIN,
        regtypes.OP_WARM_PURE_SIDECAR, regtypes.OP_COLD_SIDECAR, @intFromEnum(Op.map_get), @intFromEnum(Op.set_has),
        @intFromEnum(Op.map_set), @intFromEnum(Op.set_add), @intFromEnum(Op.gc_safepoint), @intFromEnum(Op.math_unary),
        @intFromEnum(Op.math_binary), @intFromEnum(Op.conv_scalar),
        => true,
        else => false,
    };
}

const SYSV_CC: std.builtin.CallingConvention = if (builtin.target.cpu.arch == .x86_64) .{ .x86_64_sysv = .{} } else .c;

pub fn callFusedVecDirect(fs: *LoopFrameState, vals: [*]u64, tags: [*]ValTag, imm32_u: u32) callconv(SYSV_CC) u8 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const ins: Inst8 = .{ .op = regtypes.OP_FASTCALL_BUILTIN, .dst = 0, .a = 0, .b = 0, .imm32 = @bitCast(imm32_u) };
    return @intFromBool(dispatch_fast.helpersForSuper.execFastCallBuiltin(fs.vm, fs, vals, tags, ins));
}

pub fn callTrsSkinDirect(fs: *LoopFrameState, vals: [*]u64, tags: [*]ValTag, descs: [*]const predecode.VecChainDesc) callconv(SYSV_CC) u8 {
    @setFloatMode(.strict);
    @setRuntimeSafety(false);
    const vregs = fs.vm.reg_file.vregs;
    const vlen = vregs.len;
    const qd = descs[0];
    const xd = descs[1];
    const vd = descs[2];
    if (vlen == 0 or tags[qd.r0] != .mat4f or tags[qd.r1] != .quatf or tags[xd.r2] != .vec3f or
        tags[vd.r0] != .f32 or tags[vd.r1] != .f32 or tags[vd.r2] != .f32) return 0;
    const pm_raw = vals[qd.r0];
    const q_raw = vals[qd.r1];
    const acc_raw = vals[xd.r2];
    if (!reg_file_mod.isInlineVregRaw(pm_raw) or !reg_file_mod.isInlineVregRaw(q_raw) or !reg_file_mod.isInlineVregRaw(acc_raw)) return 0;
    const pm_abs = reg_file_mod.inlineVregAbsIdx(pm_raw);
    const q_abs = reg_file_mod.inlineVregAbsIdx(q_raw);
    const acc_abs = reg_file_mod.inlineVregAbsIdx(acc_raw);
    const dst_abs = fs.cur_vreg_base + xd.dst_vreg;
    if (pm_abs + 4 > vlen or q_abs >= vlen or acc_abs >= vlen or dst_abs >= vlen) return 0;
    const vec_math = rt_mod.vec_math;
    const readF = struct {
        inline fn f(vs: [*]const u64, ts: [*]const ValTag, r: usize) ?f32 {
            @setFloatMode(.strict);
            const t = ts[r];
            if (t == .f32) return @bitCast(@as(u32, @truncate(vs[r])));
            if (t == .f64) {
                const db: f64 = @bitCast(vs[r]);
                const fv: f32 = @floatCast(db);
                if (!std.math.isNan(db) and !std.math.isInf(db) and std.math.isInf(fv)) return null;
                return fv;
            }
            return null;
        }
    }.f;
    var sx: f32 = undefined; var sy: f32 = undefined; var sz: f32 = undefined;
    if ((qd.flags & 1) != 0) {
        if (tags[qd.r3] != .vec3f or !reg_file_mod.isInlineVregRaw(vals[qd.r3])) return 0;
        const sa = reg_file_mod.inlineVregAbsIdx(vals[qd.r3]);
        if (sa >= vlen) return 0;
        const sv = vregs.ptr[sa];
        sx = sv[0]; sy = sv[1]; sz = sv[2];
    } else {
        sx = readF(vals, tags, qd.r3) orelse return 0;
        sy = readF(vals, tags, qd.r4) orelse return 0;
        sz = readF(vals, tags, qd.r5) orelse return 0;
    }
    const w = readF(vals, tags, xd.r3) orelse return 0;
    const lx = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r0]))));
    const ly = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r1]))));
    const lz = vec_math.canonF32(@bitCast(@as(u32, @truncate(vals[vd.r2]))));
    const vp = vregs.ptr;
    const pm: [4][4]f32 = .{ vp[pm_abs + 0], vp[pm_abs + 1], vp[pm_abs + 2], vp[pm_abs + 3] };
    const q = vp[q_abs]; const acc = vp[acc_abs];
    const pos = vec_math.quatRotateVec3Arr(q, .{ lx, ly, lz, 0.0 });
    var lm: [4][4]f32 = undefined; var wm: [4][4]f32 = undefined;
    vec_math.mat4TrsArr(pos, q, .{ vec_math.canonF32(sx), vec_math.canonF32(sy), vec_math.canonF32(sz), 0.0 }, &lm);
    vec_math.mat4MulArr(&pm, &lm, &wm);
    const p4 = vec_math.mat4TransformVec4Arr(&wm, .{ lx, ly, lz, vec_math.canonF32(w) });
    vp[dst_abs] = vec_math.v3AddArr(acc, .{ p4[0], p4[1], p4[2], 0.0 });
    vals[xd.dst] = reg_file_mod.packInlineVregRaw(dst_abs);
    tags[xd.dst] = .vec3f;
    return 1;
}

fn emitSysvVecThunk(cb: *StencilCodeBuf, target_addr: u64) u32 {
    while ((cb.pos & 15) != 0) cb.b(0x90);
    const start: u32 = @intCast(cb.pos);
    cb.b(0x48); cb.b(0x83); cb.b(0xEC); cb.b(40); // Exact 4B prolog: UWOP_ALLOC_SMALL 40
    cb.storeR64(4, 32, R_FS);
    cb.movR64R64(R_RSI, R_VALS); cb.movR64R64(R_RDX, R_TAGS);
    cb.movImm64(R_RAX, target_addr);
    cb.b(0xFF); cb.b(0xD0); // call *%rax
    cb.loadR64(R_FS, 4, 32);
    cb.b(0x48); cb.b(0x83); cb.b(0xC4); cb.b(40);
    cb.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
    return start;
}

fn tryEmitFusedVecFast(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, func: *const bc.VerifiedFunction,
    pc: usize, bs: u16, bc_cost: u16, ins: Inst8, bcache: *BlockCache, fv_thunk_off: u32, trs_thunk_off: u32,
) !bool {
    if (cb.in_ras or fv_thunk_off == std.math.maxInt(u32) or ins.op != regtypes.OP_FASTCALL_BUILTIN) return false;
    const imm_u: u32 = @bitCast(ins.imm32);
    const fc_id: u8 = @truncate(imm_u);
    if (fc_id < 128) return false;
    const di: usize = imm_u >> 8;
    bcache.clear();
    const use_trs = fc_id == predecode.FC_TRS_SKIN_ACCUM and trs_thunk_off != std.math.maxInt(u32) and di + 2 < func.predecoded.vec_chain_descs.len;
    if (use_trs) {
        cb.movImm64(R_RCX_TMP, @intFromPtr(func.predecoded.vec_chain_descs.ptr + di));
    } else {
        cb.movImm32z(R_RCX_TMP, imm_u);
    }
    const lea_po = cb.leaRipRel(R_R10);
    cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_R10);
    cb.jmpRel32Off(if (use_trs) trs_thunk_off else fv_thunk_off);
    const ret_off: u32 = @intCast(cb.pos);
    if (!cb.overflow and lea_po + 4 <= cb.buf.len) {
        std.mem.writeInt(i32, cb.buf[lea_po..][0..4], @intCast(@as(i64, ret_off) - (@as(i64, lea_po) + 4)), .little);
    }
    cb.b(0x84); cb.b(0xC0); // test %al, %al
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .fastcall_builtin);
    return true;
}

fn mixColdFix(f: ColdExitFixup) usize {
    var h: u64 = @as(u64, f.bc_pc) | (@as(u64, f.blk_start) << 32) | (@as(u64, f.blk_cost) << 48);
    h ^= @as(u64, @intFromEnum(f.slot)) | (@as(u64, @intFromBool(f.set_deopt_tgt)) << 8) | (@as(u64, f.deopt_tgt_pc) << 16);
    h = (h ^ (@as(u64, f.flush_plan_idx) << 1)) *% 0x9E3779B97F4A7C15;
    h ^= @as(u64, f.jump_to_bc_fn) ^ (@as(u64, f.jump_to_bc_pc) << 20) ^ (@as(u64, f.ras_fn_idx) << 40);
    return @truncate((h ^ (h >> 30)) *% 0xBF58476D1CE4E5B9);
}

inline fn coldFixEq(a: ColdExitFixup, b: ColdExitFixup) bool {
    return a.bc_pc == b.bc_pc and a.blk_start == b.blk_start and a.blk_cost == b.blk_cost and
        a.slot == b.slot and a.set_deopt_tgt == b.set_deopt_tgt and a.deopt_tgt_pc == b.deopt_tgt_pc and
        a.flush_plan_idx == b.flush_plan_idx and a.jump_to_bc_fn == b.jump_to_bc_fn and
        a.jump_to_bc_pc == b.jump_to_bc_pc and a.ras_fn_idx == b.ras_fn_idx;
}

fn mixMissFix(f: RasMissFixup) usize {
    var h: u64 = @as(u64, f.fn_idx) | (@as(u64, f.bc_pc) << 16) | (@as(u64, f.blk_start) << 32) | (@as(u64, f.blk_cost) << 48);
    h = (h ^ @as(u64, f.target_idx)) *% 0x9E3779B97F4A7C15;
    h ^= @as(u64, f.arg_base) | (@as(u64, f.argc) << 16) | (@as(u64, f.dst) << 32) | (@as(u64, @intFromBool(f.is_post_deopt)) << 48);
    h ^= (@as(u64, f.deopt_tgt_pc) << 24);
    return @truncate((h ^ (h >> 30)) *% 0xBF58476D1CE4E5B9);
}

inline fn missFixEq(a: RasMissFixup, b: RasMissFixup) bool {
    return a.fn_idx == b.fn_idx and a.bc_pc == b.bc_pc and a.blk_start == b.blk_start and a.blk_cost == b.blk_cost and
        a.target_idx == b.target_idx and a.arg_base == b.arg_base and a.argc == b.argc and a.dst == b.dst and
        a.is_post_deopt == b.is_post_deopt and a.deopt_tgt_pc == b.deopt_tgt_pc;
}

fn pow2Cap(n: usize) usize {
    var c: usize = 64; const need = n + (n >> 1) + 16;
    while (c < need) c <<= 1;
    return c;
}
const ScratchPool = struct {
    var slot: std.atomic.Value(?[*]u8) = .init(null);
    const DEFAULT_CAP: usize = 512 * 1024;
    fn acquire(min_cap: usize) ?struct { buf: []u8, pooled: bool } {
        if (min_cap <= DEFAULT_CAP) {
            if (slot.swap(null, .acquire)) |p| return .{ .buf = p[0..DEFAULT_CAP], .pooled = true };
            return .{ .buf = std.heap.page_allocator.alloc(u8, DEFAULT_CAP) catch return null, .pooled = true };
        }
        return .{ .buf = std.heap.page_allocator.alloc(u8, min_cap) catch return null, .pooled = false };
    }
    fn release(buf: []u8, pooled: bool) void {
        if (pooled and buf.len == DEFAULT_CAP and slot.cmpxchgStrong(null, buf.ptr, .release, .monotonic) == null) return;
        std.heap.page_allocator.free(buf);
    }
};
const TmpPool = struct {
    var slot: std.atomic.Value(?[*]u8) = .init(null);
    const CAP: usize = 256 * 1024;
    fn acquire() ?[]u8 { return if (slot.swap(null, .acquire)) |p| p[0..CAP] else (std.heap.page_allocator.alloc(u8, CAP) catch null); }
    fn release(buf: []u8) void { if (buf.len != CAP or slot.cmpxchgStrong(null, buf.ptr, .release, .monotonic) != null) std.heap.page_allocator.free(buf); }
};
const TmpAlloc = struct {
    fba: std.heap.FixedBufferAllocator, fallback: std.heap.ArenaAllocator,
    fn allocator(self: *TmpAlloc) std.mem.Allocator { return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } }; }
    fn allocFn(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *TmpAlloc = @ptrCast(@alignCast(ctx));
        return self.fba.allocator().rawAlloc(n, al, ra) orelse self.fallback.allocator().rawAlloc(n, al, ra);
    }
    fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool { return false; }
    fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 { return null; }
    fn freeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
};
const DdSlot = struct { idx: u32, pos: u32 };

fn tryEmitConvScalarFast(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, func: *const bc.VerifiedFunction,
    pc: usize, bs: u16, bc_cost: u16, ins: Inst8, bcache: *BlockCache, is_tgt: []const bool,
) !bool {
    if (ins.op == @intFromEnum(Op.strict_eq)) {
        bcache.invalidate(ins.dst);
        const invert = ins.imm32 != 0;
        const da: i32 = @as(i32, ins.a) * 8; const db: i32 = @as(i32, ins.b) * 8; const ddst: i32 = @as(i32, ins.dst) * 8;
        cb.loadU8z(R_R10, R_TAGS, @intCast(ins.a)); cb.loadU8z(R_R11, R_TAGS, @intCast(ins.b)); cb.cmpR32R32(R_R10, R_R11);
        const tag_ne = cb.jccRel32(CC_NE);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null")); const eq_const = cb.jccRel32(CC_BE);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f64)); const is_f64 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f32)); const is_f32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool)); const is_i32_a = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32)); const is_i32_b = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32)); const is_i32_c = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_R10, 15); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
        cb.movImm32z(R_R9, 0xC1E0); cb.btR32R32(R_R9, R_R10); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
        cb.xorR32R32(R_RAX, R_RAX); cb.loadR64(R_R9, R_VALS, da); cb.cmpR64Mem(R_R9, R_VALS, db);
        cb.setccR8(if (invert) 0x95 else 0x94, R_RAX); const eq_done_r = cb.jmpRel32();
        cb.patchRel32Here(is_i32_a); cb.patchRel32Here(is_i32_b); cb.patchRel32Here(is_i32_c);
        cb.xorR32R32(R_RAX, R_RAX); cb.loadR32(R_R9, R_VALS, da); cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
        cb.setccR8(if (invert) 0x95 else 0x94, R_RAX); const eq_done_i = cb.jmpRel32();
        cb.patchRel32Here(is_f64); cb.xorR32R32(R_RAX, R_RAX); cb.sseSdMem(0x10, 0, R_VALS, da); cb.ucomisdMem(0, R_VALS, db);
        const f64_nan = cb.jccRel32(0x8A); cb.setccR8(if (invert) 0x95 else 0x94, R_RAX); const eq_done_f = cb.jmpRel32();
        cb.patchRel32Here(is_f32); cb.xorR32R32(R_RAX, R_RAX); cb.sseSsMem(0x10, 0, R_VALS, da); cb.ucomissMem(0, R_VALS, db);
        const f32_nan = cb.jccRel32(0x8A); cb.setccR8(if (invert) 0x95 else 0x94, R_RAX); const eq_done_f32 = cb.jmpRel32();
        cb.patchRel32Here(tag_ne); cb.patchRel32Here(f64_nan); cb.patchRel32Here(f32_nan);
        cb.movImm32z(R_RAX, if (invert) 1 else 0); const eq_done_n = cb.jmpRel32();
        cb.patchRel32Here(eq_const); cb.movImm32z(R_RAX, if (invert) 0 else 1);
        cb.patchRel32Here(eq_done_r); cb.patchRel32Here(eq_done_i); cb.patchRel32Here(eq_done_f); cb.patchRel32Here(eq_done_f32); cb.patchRel32Here(eq_done_n);
        cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
        return true;
    }
    if (ins.op == @intFromEnum(Op.global_get)) {
        const s16 = func.predecoded.fused_stream[pc];
        if (s16.imm32 >= 0 and s16.imm32 < 4096) {
            const slot: i32 = s16.imm32; const ddst: i32 = @as(i32, s16.dst) * 8;
            cb.loadR64(R_R10, R_FS, OFF_FS_VM); cb.cmpMem64Imm32(R_R10, OFF_VM_SHARED_GLOBALS, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_VM_GLOBAL_INIT_PTR); cb.cmpMem8Imm8(R_R11, slot, 0); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_VM_GLOBALS_PTR); const g_base: i32 = slot * SIZE_TV;
            cb.loadU8z(R_RAX, R_R11, g_base + OFF_TV_TAG); cb.aluR32Imm(7, R_RAX, 15); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.movImm32z(R_R9, 0xC3E0); cb.btR32R32(R_R9, R_RAX); const is_ref = cb.jccRel32(0x82);
            cb.loadR64(R_R9, R_R11, g_base + OFF_TV_PAY); const have_v = cb.jmpRel32();
            cb.patchRel32Here(is_ref); cb.loadR64(R_R9, R_R11, g_base + OFF_TV_OBJ); cb.patchRel32Here(have_v);
            cb.storeR64(R_VALS, ddst, R_R9); cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
            if (s16.dst < 256) bcache.invalidate(@intCast(s16.dst));
            return true;
        }
        return false;
    }
    if (ins.op != @intFromEnum(Op.conv_scalar)) return false;
    const s16 = func.predecoded.fused_stream[pc]; const da: i32 = @as(i32, s16.a) * 8; const ddst: i32 = @as(i32, s16.dst) * 8;
    if (s16.extra == regtypes.CONV_EXTRA_STATIC_I32_TO_U32) {
        cb.loadR32(R_RAX, R_VALS, da); cb.testR32R32(R_RAX, R_RAX); try cb.emitColdJcc(alloc, 0x88, pc, bs, bc_cost, .cold_pure);
        cb.storeR64(R_VALS, ddst, R_RAX); if (s16.dst < 256) bcache.invalidate(@intCast(s16.dst)); return true;
    }
    const static_dst = (s16.extra != 0);
    const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
    switch (conv) {
        .wrap_to_i8, .wrap_to_i16, .wrap_to_i32, .bits_f32_to_i32, .wrap_to_u8, .wrap_to_u16, .wrap_to_u32, .bits_f32_to_u32, .bits_u32_to_f32, .bits_i32_to_f32, .checked_to_f32, .checked_to_i32, .checked_to_u32 => if (s16.dst < 256) bcache.invalidate(@intCast(s16.dst)),
        else => {},
    }
    switch (conv) {
        .wrap_to_i8 => { cb.loadR32(R_RAX, R_VALS, da); cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); return true; },
        .wrap_to_i16 => { cb.loadR32(R_RAX, R_VALS, da); cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); return true; },
        .wrap_to_i32, .bits_f32_to_i32 => { cb.loadR32(R_RAX, R_VALS, da); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); return true; },
        .wrap_to_u8 => { cb.loadR32(R_RAX, R_VALS, da); cb.andR32Imm32(R_RAX, 0xFF); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); return true; },
        .wrap_to_u16 => { cb.loadR32(R_RAX, R_VALS, da); cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); return true; },
        .wrap_to_u32, .bits_f32_to_u32 => { cb.loadR32(R_RAX, R_VALS, da); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); return true; },
        .bits_u32_to_f32, .bits_i32_to_f32 => { cb.loadR32(R_RAX, R_VALS, da); cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32)); return true; },
        .checked_to_f32 => {
            if (pc > 0 and !is_tgt[pc]) {
                const prev = func.predecoded.inst8_stream[pc - 1];
                if (prev.op == regtypes.OP_CONST_F64_SS and prev.dst == s16.a and prev.imm32 >= 0 and @as(usize, @intCast(prev.imm32)) < mod.const_pool_f64.len) {
                    const db: f64 = @bitCast(mod.const_pool_f64[@intCast(prev.imm32)]); const fv: f32 = @floatCast(db);
                    if (!std.math.isNan(db) and !std.math.isInf(db) and !std.math.isInf(fv)) {
                        cb.movImm32z(R_RAX, @bitCast(fv)); cb.storeR64(R_VALS, ddst, R_RAX);
                        if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32)); return true;
                    }
                }
            }
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const is_u32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const is_i32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64)); const is_f64 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.sseSsMem(0x10, 0, R_VALS, da); const d1 = cb.jmpRel32();
            cb.patchRel32Here(is_f64); cb.sseSdMem(0x10, 0, R_VALS, da); cb.cvtsd2ssRR(0, 0);
            cb.movdGprFromXmm(R_RAX, 0); cb.andR32Imm32(R_RAX, 0x7F80_0000); cb.aluR32Imm(7, R_RAX, 0x7F80_0000);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure); const d3 = cb.jmpRel32();
            cb.patchRel32Here(is_u32); cb.loadR32(R_RAX, R_VALS, da); cb.b(0xF3); cb.b(0x48); cb.b(0x0F); cb.b(0x2A); cb.b(0xC0); const d2 = cb.jmpRel32();
            cb.patchRel32Here(is_i32); cb.loadR32(R_R9, R_VALS, da); cb.b(0xF3); cb.b(0x41); cb.b(0x0F); cb.b(0x2A); cb.b(0xC1);
            cb.patchRel32Here(d1); cb.patchRel32Here(d2); cb.patchRel32Here(d3); cb.canonF32Xmm0AndStore(ddst);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32)); return true;
        },
        .checked_to_i32 => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const is_i = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const is_u = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x2C); cb.modrmDisp(0, R_VALS, da);
            cb.aluR32Imm(7, R_RAX, @bitCast(@as(u32, 0x8000_0000))); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure); const d1 = cb.jmpRel32();
            cb.patchRel32Here(is_u); cb.loadR32(R_RAX, R_VALS, da); cb.testR32R32(R_RAX, R_RAX); try cb.emitColdJcc(alloc, 0x88, pc, bs, bc_cost, .cold_pure); const d2 = cb.jmpRel32();
            cb.patchRel32Here(is_i); cb.loadR32(R_RAX, R_VALS, da); cb.patchRel32Here(d1); cb.patchRel32Here(d2);
            cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); return true;
        },
        .checked_to_u32 => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const is_u = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_RAX, R_VALS, da); cb.testR32R32(R_RAX, R_RAX); try cb.emitColdJcc(alloc, 0x88, pc, bs, bc_cost, .cold_pure); const d1 = cb.jmpRel32();
            cb.patchRel32Here(is_u); cb.loadR32(R_RAX, R_VALS, da); cb.patchRel32Here(d1);
            cb.storeR64(R_VALS, ddst, R_RAX); if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); return true;
        },
        else => return false,
    }
}

const LoopRange = struct { fi: usize, hdr: usize, latch: usize };

fn emitOneFn(
    cb: *StencilCodeBuf, ta: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64,
    hook_info: HotHookCheckInfo, fi: usize, f: *const bc.VerifiedFunction, is_ras: bool,
    scratch_tgt: []bool, scratch_ldr: []bool, scratch_pred: []u8, scratch_fclr: []bool, scratch_snap: []u32,
    pc_offs: []u64, emit_pc_offs: []u64, resumable: []bool,
    all_pc_offsets: []const []u64, fn_eligible: []const bool, bcache: *BlockCache,
    hdr_body_offs: *std.AutoHashMapUnmanaged(u64, u32), loop_interior_ranges: *std.ArrayList(LoopRange),
    fn_fast_offs: []u32, fn_body0_offs: []u32, fv_thunk_off: u32, trs_thunk_off: u32,
    snaps: *std.ArrayList(BcacheSnap), snap_pairs: *std.ArrayList(BcachePair),
) !void {
    cb.in_ras = is_ras;
    cb.ras_fn_idx = if (is_ras) @intCast(fi) else 0;
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;
    @memset(pc_offs, std.math.maxInt(u64));
    @memset(emit_pc_offs, std.math.maxInt(u64));
    @memset(resumable, false);
    const is_tgt = scratch_tgt[0..ops.len]; const is_leader = scratch_ldr[0..ops.len];
    const pred_cnt = scratch_pred[0..ops.len]; const force_clr = scratch_fclr[0..ops.len];
    const snap_idx = scratch_snap[0..ops.len];
    @memset(is_tgt, false); @memset(is_leader, false); @memset(pred_cnt, 0);
    @memset(force_clr, false); @memset(snap_idx, std.math.maxInt(u32));
    is_tgt[0] = true; is_leader[0] = true; force_clr[0] = true;
    if (!is_ras) for (f.predecoded.fused_handlers) |h| if (h.handler_pc < ops.len) { is_tgt[h.handler_pc] = true; is_leader[h.handler_pc] = true; force_clr[h.handler_pc] = true; };
    var has_back = false;
    for (ops, 0..) |ins, pc_s| {
        if (inst8BranchTarget(f, pc_s, ins)) |info| {
            const safe_br = isSafeBcacheBranchOp(ins.op);
            if (info.tgt) |t| if (t < ops.len) {
                if (t <= pc_s) has_back = true;
                is_tgt[t] = true; is_leader[t] = true;
                pred_cnt[t] = @min(@as(u8, 2), pred_cnt[t] +| 1);
                if (t <= pc_s or !safe_br) force_clr[t] = true;
            };
            if (info.exit_pc) |epc| if (epc < ops.len) {
                is_tgt[epc] = true; is_leader[epc] = true;
                pred_cnt[epc] = @min(@as(u8, 2), pred_cnt[epc] +| 1);
                force_clr[epc] = true;
            };
            if (info.is_terminator and pc_s + 1 < ops.len) is_leader[pc_s + 1] = true;
            if (pc_s + 1 < ops.len) {
                if (!info.is_terminator or (safe_br and ins.op != @intFromEnum(Op.br))) {
                    pred_cnt[pc_s + 1] = @min(@as(u8, 2), pred_cnt[pc_s + 1] +| 1);
                } else if (ins.op != @intFromEnum(Op.br) and ins.op != @intFromEnum(Op.ret) and ins.op != @intFromEnum(Op.throw_exc)) {
                    force_clr[pc_s + 1] = true;
                }
            }
        } else if (pc_s + 1 < ops.len) {
            pred_cnt[pc_s + 1] = @min(@as(u8, 2), pred_cnt[pc_s + 1] +| 1);
        }
    }
    const loops: []const NaturalLoop = if (has_back) try findInnermostLoops(ta, f) else &.{};
    for (loops) |lp| {
        if (lp.latch_pc + 1 < ops.len) force_clr[lp.latch_pc + 1] = true;
        var k = lp.hdr_pc;
        while (k <= lp.latch_pc and k < ops.len) : (k += 1) {
            if (inst8BranchTarget(f, k, ops[k])) |info| {
                if (info.tgt) |t| if (t > lp.latch_pc and t < ops.len) { force_clr[t] = true; };
                if (info.exit_pc) |epc| if (epc < ops.len) { force_clr[epc] = true; };
            }
        }
    }
    while ((cb.pos & 15) != 0) cb.b(0x90);
    if (is_ras) {
        fn_fast_offs[fi] = @intCast(cb.pos);
        cb.emitRasProlog(@intCast(fi), f);
        fn_body0_offs[fi] = @intCast(cb.pos);
    }
    var cur_blk_start: u16 = 0; var cur_blk_cost: u16 = blocks[0].phys_cost; var prev_ended = true; var prev_safe_cond_br = false; var pc: usize = 0;
    while (pc < ops.len) {
        if (is_ras) resumable[pc] = (pc == 0 or is_tgt[pc] or is_leader[pc] or prevOpCanCallFallthrough(ops[pc - 1].op));
        var matched_loop: ?NaturalLoop = null;
        for (loops) |lp| if (lp.hdr_pc == pc) { matched_loop = lp; break; };
        if (matched_loop) |lp| if (buildLoopPinPlan(f, lp, is_tgt)) |plan| {
            bcache.clear(); try emitPinnedLoop(cb, ta, mod, @intCast(fi), f, lp, plan, is_tgt, is_leader, pc_offs, hdr_body_offs);
            var lk = lp.hdr_pc; while (lk <= lp.latch_pc and lk < ops.len) : (lk += 1) if (pc_offs[lk] != std.math.maxInt(u64)) { emit_pc_offs[lk] = pc_offs[lk]; };
            try loop_interior_ranges.append(ta, .{ .fi = fi, .hdr = lp.hdr_pc, .latch = lp.latch_pc });
            if (cb.overflow) break;
            pc = lp.latch_pc + 1; prev_ended = true; prev_safe_cond_br = false; continue;
        };
        if (!prev_ended and is_tgt[pc]) {
            if (cur_blk_cost > blocks[pc].phys_cost) { cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost)); cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX); }
            cur_blk_start = @intCast(pc); cur_blk_cost = blocks[pc].phys_cost;
        } else if (is_leader[pc]) { cur_blk_start = @intCast(pc); cur_blk_cost = blocks[pc].phys_cost; }
        if (force_clr[pc] or pred_cnt[pc] != 1) { bcache.clear(); }
        else if (is_tgt[pc]) {
            const si = snap_idx[pc];
            if (si == std.math.maxInt(u32) or si == 0) bcache.clear() else { const sn = snaps.items[si - 1]; bcache.restore(snap_pairs.items[sn.start..][0..sn.len]); }
        } else if (prev_ended and !prev_safe_cond_br) { bcache.clear(); }
        const packed_off = (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
        emit_pc_offs[pc] = packed_off;
        if (bcache.has_any) { pc_offs[pc] = std.math.maxInt(u64); if (is_ras) resumable[pc] = false; } else { pc_offs[pc] = packed_off; }
        const ins = ops[pc];
        const safe_br = isSafeBcacheBranchOp(ins.op);
        if (safe_br) {
            if (ins.op == @intFromEnum(Op.super_br_if_lt_i32) and ins.dst != NO_REG8) {
                bcache.invalidate(ins.dst);
            } else if (ins.op == @intFromEnum(Op.super_br_if_cmp_i32) or ins.op == @intFromEnum(Op.super_fuel_br_if_cmp)) {
                const sd = f.predecoded.fused_stream[pc].dst;
                if (sd < 256) bcache.invalidate(@intCast(sd));
            }
            if (inst8BranchTarget(f, pc, ins)) |info| if (info.tgt) |t| {
                if (t > pc and t < ops.len and pred_cnt[t] == 1 and !force_clr[t]) {
                    if (try bcache.snapshot(ta, snap_pairs)) |sn| {
                        try snaps.append(ta, sn); snap_idx[t] = @intCast(snaps.items.len);
                    } else { snap_idx[t] = 0; }
                }
            };
        }
        prev_ended = if (!is_ras and try tryEmitFusedVecFast(cb, ta, f, pc, cur_blk_start, cur_blk_cost, ins, bcache, fv_thunk_off, trs_thunk_off)) false else if (try tryEmitConvScalarFast(cb, ta, mod, f, pc, cur_blk_start, cur_blk_cost, ins, bcache, is_tgt)) false else try stencilEmitInst(cb, ta, mod, epoch, hook_info, @intCast(fi), f, pc, cur_blk_start, cur_blk_cost, ins, all_pc_offsets, fn_eligible, bcache);
        prev_safe_cond_br = safe_br and ins.op != @intFromEnum(Op.br);
        if (cb.overflow) break;
        pc += 1;
    }
}

fn stencilCompileModule(
    cache: *StencilCache, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64, req_fn_idx: u32, promote_mode: bool,
) !void {
    const fn_count = mod.functions.len;
    if (fn_count == 0) return;

    const tmp_buf = TmpPool.acquire();
    defer if (tmp_buf) |tb| TmpPool.release(tb);
    var tmp_alloc = TmpAlloc{ .fba = std.heap.FixedBufferAllocator.init(tmp_buf orelse &.{}), .fallback = std.heap.ArenaAllocator.init(alloc) };
    defer tmp_alloc.fallback.deinit();
    const ta = tmp_alloc.allocator();

    const fn_eligible = try ta.alloc(bool, fn_count);
    const fn_has_intra_call = try ta.alloc(bool, fn_count);
    const fn_is_intra_target = try ta.alloc(bool, fn_count);
    const fn_called_in_loop = try ta.alloc(bool, fn_count);
    const fn_self_rec = try ta.alloc(bool, fn_count);
    const fn_ras_eligible = try ta.alloc(bool, fn_count);
    const fn_returns_ref = try ta.alloc(bool, fn_count);
    const fn_inline_ok = try ta.alloc(bool, fn_count);
    const fn_inline_cost = try ta.alloc(u16, fn_count);
    const fn_inline_fuel = try ta.alloc(u16, fn_count);
    const fn_inline_writes = try ta.alloc(u8, fn_count);
    const fn_fast_offs = try ta.alloc(u32, fn_count);
    const fn_body0_offs = try ta.alloc(u32, fn_count);
    @memset(fn_has_intra_call, false); @memset(fn_is_intra_target, false); @memset(fn_called_in_loop, false); @memset(fn_self_rec, false);

    var compiled_count: u32 = 0; var need_arr_thunk = false; var need_obj_set_thunk = false;
    if (!promote_mode) {
        var elig_cnt: usize = 0; var elig_ops: usize = 0;
        for (mod.functions, 0..) |*f, i| {
            const e = stencilFnShouldCompile(f); fn_eligible[i] = e;
            if (e) { elig_cnt += 1; elig_ops += f.predecoded.inst8_stream.len; }
        }
        if (elig_cnt > 12 and elig_ops > 520) {
            const hm = try alloc.alloc(u8, fn_count);
            cache.hot_fns_mask = hm;
            var def_any = false;
            for (mod.functions, 0..) |*f, i| {
                if (!fn_eligible[i]) { hm[i] = 0xFF; }
                else if (i == req_fn_idx or fnHasLoopBackedge(f)) { hm[i] = 0x80; }
                else { hm[i] = 0; fn_eligible[i] = false; def_any = true; }
            }
            cache.deferred_any = def_any;
        }
    } else if (cache.hot_fns_mask.len == fn_count) {
        var def_any = false;
        for (mod.functions, 0..) |*f, i| {
            const hv = cache.hot_fns_mask[i];
            if (hv == 0x80 and stencilFnShouldCompile(f)) { fn_eligible[i] = true; }
            else { fn_eligible[i] = false; if (hv < 0x80) def_any = true; }
        }
        cache.deferred_any = def_any;
    } else {
        for (mod.functions, 0..) |*f, i| fn_eligible[i] = stencilFnShouldCompile(f);
    }
    for (mod.functions, 0..) |*f, i| {
        if (fn_eligible[i]) {
            compiled_count += 1;
            const ops = f.predecoded.inst8_stream;
            const loops_i = if (fnHasLoopBackedge(f)) try findInnermostLoops(ta, f) else &.{};
            for (ops, 0..) |ins, pc_s| {
                const in_lp = blk: { for (loops_i) |lp| if (pc_s >= lp.hdr_pc and pc_s <= lp.latch_pc) break :blk true; break :blk false; };
                switch (ins.op) {
                    regtypes.OP_CALL_INTRA_SCALAR_FAST, @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method),
                    => {
                        const tidx = @as(u32, @bitCast(ins.imm32)) & regtypes.CALL_IMM_TARGET_MASK;
                        fn_has_intra_call[i] = true;
                        if (tidx < fn_count) { fn_is_intra_target[tidx] = true; if (in_lp) fn_called_in_loop[tidx] = true; if (tidx == i) fn_self_rec[i] = true; }
                    },
                    @intFromEnum(Op.call_hot) => {
                        const s16 = f.predecoded.fused_stream[pc_s];
                        fn_has_intra_call[i] = true;
                        if (s16.imm32 >= 0 and @as(u32, @intCast(s16.imm32)) < fn_count) {
                            const tidx: usize = @intCast(s16.imm32);
                            fn_is_intra_target[tidx] = true; if (in_lp) fn_called_in_loop[tidx] = true; if (tidx == i) fn_self_rec[i] = true;
                        }
                    },
                    @intFromEnum(Op.call_vtable) => {
                        const s16 = f.predecoded.fused_stream[pc_s];
                        fn_has_intra_call[i] = true;
                        if (s16.imm32 >= 0) {
                            const vslot: usize = @intCast(s16.imm32);
                            for (mod.type_table) |te| if (vslot < te.vtable_fn_indices.len) {
                                const tf = te.vtable_fn_indices[vslot];
                                if (tf != 0xFFFF_FFFF and tf < fn_count) { fn_is_intra_target[tf] = true; if (in_lp) fn_called_in_loop[tf] = true; }
                            };
                        }
                    },
                    @intFromEnum(Op.array_get), @intFromEnum(Op.array_set), @intFromEnum(Op.array_push), @intFromEnum(Op.array_pop),
                    @intFromEnum(Op.array_len), regtypes.OP_ARRAY_GET_IC, regtypes.OP_ARRAY_SET_IC, regtypes.OP_ARRAY_GET_I32_IC_SS,
                    regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC,
                    regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS,
                    regtypes.OP_ARRAY_SWAP_I32_IC, @intFromEnum(Op.scratch_span_get), @intFromEnum(Op.scratch_span_set),
                    regtypes.OP_SCRATCH_GET_SS, regtypes.OP_SCRATCH_SET_SS,
                    => need_arr_thunk = true,
                    @intFromEnum(Op.field_set), regtypes.OP_FIELD_SET_COMPACT_SCALAR, regtypes.OP_FIELD_SET_COMPACT_REF,
                    @intFromEnum(Op.super_field_inc_ic),
                    => need_obj_set_thunk = true,
                    regtypes.OP_COLD_SIDECAR => { need_arr_thunk = true; need_obj_set_thunk = true; },
                    else => {},
                }
            }
        }
    }
    cache.total_fns = @intCast(fn_count);
    cache.compiled_fns = compiled_count;
    if (compiled_count == 0) return;

    var has_ras_fns = false;
    var has_non_ras_fns = false;
    var non_ras_has_call = false;
    var has_fused_vec_thunk = false;
    var max_ras_aligned: u32 = 0;
    for (mod.functions, 0..) |*f, i| {
        if (fn_eligible[i] and f.predecoded.vreg_stride > 0) for (f.predecoded.inst8_stream) |ins| {
            if (ins.op == regtypes.OP_FASTCALL_BUILTIN and @as(u8, @truncate(@as(u32, @bitCast(ins.imm32)))) >= 128) { has_fused_vec_thunk = true; break; }
        };
        const base_ras = fn_eligible[i] and i < 0xFFFF and f.predecoded.vreg_stride == 0 and !f.predecoded.has_uninit_nonparam_scalars and f.handlers.len == 0 and f.predecoded.fused_handlers.len == 0;
        const huge_wrapper = f.reg_count > 128 and !fnHasLoopBackedge(f) and !fn_called_in_loop[i] and !fn_self_rec[i];
        const is_ras = base_ras and !huge_wrapper and (fn_has_intra_call[i] or fn_is_intra_target[i]);
        fn_ras_eligible[i] = is_ras; fn_returns_ref[i] = fnCanReturnRef(f);
        if (is_ras) {
            has_ras_fns = true;
            const aligned_rc: u32 = @intCast((@as(usize, f.reg_count) + 1) & ~@as(usize, 1));
            if (aligned_rc > max_ras_aligned) max_ras_aligned = aligned_rc;
        } else if (fn_eligible[i]) {
            has_non_ras_fns = true;
            if (fn_has_intra_call[i]) non_ras_has_call = true else for (f.predecoded.inst8_stream) |ins| {
                if (ins.op == @intFromEnum(Op.call_indirect) or ins.op == regtypes.OP_COLD_SIDECAR) { non_ras_has_call = true; break; }
            }
        }
        const ia = if (is_ras) analyzeFnInline(mod, f) else InlineAnalysis{};
        fn_inline_ok[i] = ia.ok; fn_inline_cost[i] = ia.worst_cost; fn_inline_fuel[i] = ia.worst_fuel; fn_inline_writes[i] = ia.writes;
        fn_fast_offs[i] = std.math.maxInt(u32); fn_body0_offs[i] = std.math.maxInt(u32);
    }
    const ras_step_shift: u8 = if (!has_ras_fns or max_ras_aligned > 128) 0 else if (max_ras_aligned <= 16) 4 else if (max_ras_aligned <= 32) 5 else if (max_ras_aligned <= 64) 6 else 7;

    const entries = try alloc.alloc(StencilFnEntry, fn_count);
    errdefer alloc.free(entries);
    for (entries) |*e| e.* = .{};

    const all_pc_offsets = try ta.alloc([]u64, fn_count);
    const all_emit_offsets = try ta.alloc([]u64, fn_count);
    var total_inst_est: usize = 0; var max_ops_len: usize = 0;
    for (mod.functions, 0..) |f, i| if (fn_eligible[i]) {
        const olen = f.predecoded.inst8_stream.len;
        total_inst_est += olen;
        if (olen > max_ops_len) max_ops_len = olen;
    };
    const flat_po: []u64 = if (total_inst_est > 0) try alloc.alloc(u64, total_inst_est) else &.{};
    errdefer if (flat_po.len > 0) alloc.free(flat_po);
    const flat_eo: []u64 = if (total_inst_est > 0) try ta.alloc(u64, total_inst_est) else &.{};
    const all_resumable: [][]bool = try ta.alloc([]bool, fn_count);
    const flat_res: []bool = if (total_inst_est > 0) try ta.alloc(bool, total_inst_est) else &.{};
    var flat_cur: usize = 0;
    for (mod.functions, 0..) |f, i| {
        if (fn_eligible[i]) {
            const olen = f.predecoded.inst8_stream.len;
            all_pc_offsets[i] = flat_po[flat_cur .. flat_cur + olen];
            all_emit_offsets[i] = flat_eo[flat_cur .. flat_cur + olen];
            all_resumable[i] = flat_res[flat_cur .. flat_cur + olen];
            entries[i].pc_offsets = all_pc_offsets[i];
            flat_cur += olen;
        } else { all_pc_offsets[i] = &.{}; all_emit_offsets[i] = &.{}; all_resumable[i] = &.{}; }
    }

    const scratch_tgt: []bool = if (max_ops_len > 0) try ta.alloc(bool, max_ops_len) else &.{};
    const scratch_ldr: []bool = if (max_ops_len > 0) try ta.alloc(bool, max_ops_len) else &.{};
    const scratch_pred: []u8 = if (max_ops_len > 0) try ta.alloc(u8, max_ops_len) else &.{};
    const scratch_fclr: []bool = if (max_ops_len > 0) try ta.alloc(bool, max_ops_len) else &.{};
    const scratch_snap: []u32 = if (max_ops_len > 0) try ta.alloc(u32, max_ops_len) else &.{};
    var snaps: std.ArrayList(BcacheSnap) = .empty;
    var snap_pairs: std.ArrayList(BcachePair) = .empty;

    const est_slab_bytes = @max(SLAB_DEFAULT_BYTES, @min(@as(usize, 8 * 1024 * 1024), ISLAND_BYTES + 4096 + fn_count * 8 + compiled_count * 128 + total_inst_est * 188 + 4096));
    const extra_seh_est: usize = (fn_count + 24) * @sizeOf(WinRuntimeFunction) + 80;
    var scratch_cap = est_slab_bytes;
    var ras_ranges: std.ArrayList(RasRange) = .empty;

    while (true) {
        const direct_slab = (ScratchPool.slot.load(.monotonic) == null and scratch_cap <= 1024 * 1024);
        var opt_slab: ?StencilSlab = if (direct_slab) StencilSlab.allocRwWithSeh(scratch_cap, extra_seh_est) else null;
        var opt_slab_owned = opt_slab != null;
        errdefer if (opt_slab_owned) if (opt_slab) |sl| sl.free();
        const sc = if (opt_slab == null) (ScratchPool.acquire(@max(ScratchPool.DEFAULT_CAP, scratch_cap)) orelse return error.OutOfMemory) else null;
        defer if (sc) |s| ScratchPool.release(s.buf, s.pooled);
        const code_buf: []u8 = if (opt_slab) |sl| sl.ptr[0..(sl.size - (if (builtin.target.os.tag == .windows) @max(@as(usize, 64), extra_seh_est) else 0))] else sc.?.buf;
        ras_ranges.clearRetainingCapacity();
        var cb = StencilCodeBuf{
            .buf = code_buf,
            .pos = ISLAND_BYTES,
            .ras_eligible = fn_ras_eligible,
            .fn_returns_ref = fn_returns_ref,
            .fn_inline_ok = fn_inline_ok,
            .fn_inline_cost = fn_inline_cost,
            .fn_inline_fuel = fn_inline_fuel,
            .fn_inline_writes = fn_inline_writes,
            .ras_step_shift = ras_step_shift,
        };
        try cb.cold_fixups.ensureTotalCapacity(ta, total_inst_est / 2 + 32);
        try cb.bc_fixups.ensureTotalCapacity(ta, total_inst_est / 4 + 16);
        try cb.self_fixups.ensureTotalCapacity(ta, total_inst_est / 8 + 16);
        try cb.ras_call_fixups.ensureTotalCapacity(ta, total_inst_est / 8 + 16);
        try cb.ras_miss_fixups.ensureTotalCapacity(ta, total_inst_est / 8 + 16);
        cb.emitLeafThunksFiltered(need_arr_thunk, false, need_obj_set_thunk);

        var hdr_body_offs: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        var loop_interior_ranges: std.ArrayList(LoopRange) = .empty;
        const hook_info = probeHotHookLayout();
        if (has_non_ras_fns) {
            try cb.emitCallRetThunks(ta, mod, epoch, hook_info, non_ras_has_call);
        } else {
            while ((cb.pos & 15) != 0) cb.b(0x90);
            cb.fn_table_off = @intCast(cb.pos);
            if (cb.pos + fn_count * 4 <= cb.buf.len) @memset(cb.buf[cb.pos..][0 .. fn_count * 4], 0xFF) else cb.overflow = true;
            cb.pos += fn_count * 4;
            while ((cb.pos & 15) != 0) cb.b(0x90);
            cb.fast_entry_table_off = @intCast(cb.pos);
            if (cb.pos + fn_count * 4 <= cb.buf.len) @memset(cb.buf[cb.pos..][0 .. fn_count * 4], 0xFF) else cb.overflow = true;
            cb.pos += fn_count * 4;
        }
        if (has_ras_fns) {
            try cb.emitRasThunks(ta, mod, epoch, hook_info);
            try cb.emitRasExitDescStub(ta);
            try cb.emitRasMissDescStub(ta, mod);
            try ras_ranges.append(ta, .{ .begin_off = 0, .end_off = cb.vm_resume_ras_body_off, .kind = 0 });
            try ras_ranges.append(ta, .{ .begin_off = cb.vm_resume_ras_body_off, .end_off = cb.vm_resume_ras_end, .kind = 1 });
            try ras_ranges.append(ta, .{ .begin_off = cb.resume_entry_helper_off, .end_off = cb.resume_entry_helper_end, .kind = 1 });
            try ras_ranges.append(ta, .{ .begin_off = cb.ras_exit_fast_off, .end_off = cb.ras_exit_stub_off, .kind = 0 });
            try ras_ranges.append(ta, .{ .begin_off = cb.ras_exit_stub_off, .end_off = cb.ras_exit_stub_end, .kind = 2 });
            try ras_ranges.append(ta, .{ .begin_off = cb.ras_exit_desc_stub_off, .end_off = cb.ras_miss_desc_stub_end, .kind = 0 });
        }
        var fv_thunk_off: u32 = std.math.maxInt(u32);
        var trs_thunk_off: u32 = std.math.maxInt(u32);
        if (has_fused_vec_thunk) {
            fv_thunk_off = emitSysvVecThunk(&cb, @intFromPtr(&callFusedVecDirect));
            trs_thunk_off = emitSysvVecThunk(&cb, @intFromPtr(&callTrsSkinDirect));
            const fv_end: u32 = @intCast(cb.pos);
            if (!has_ras_fns) try ras_ranges.append(ta, .{ .begin_off = 0, .end_off = fv_thunk_off, .kind = 0 });
            try ras_ranges.append(ta, .{ .begin_off = fv_thunk_off, .end_off = trs_thunk_off, .kind = 1 });
            try ras_ranges.append(ta, .{ .begin_off = trs_thunk_off, .end_off = fv_end, .kind = 1 });
        }
        if (has_non_ras_fns) {
            try cb.emitNormExitDescStub(ta);
            if (!has_ras_fns and !has_fused_vec_thunk) try ras_ranges.append(ta, .{ .begin_off = 0, .end_off = cb.norm_exit_desc_stub_off, .kind = 0 });
            try ras_ranges.append(ta, .{ .begin_off = cb.norm_exit_desc_stub_off, .end_off = cb.norm_exit_desc_stub_rsp_end, .kind = 4 });
            try ras_ranges.append(ta, .{ .begin_off = cb.norm_exit_desc_stub_rsp_end, .end_off = cb.norm_exit_desc_stub_end, .kind = 0 });
        }

        var bcache = BlockCache{};
        while ((cb.pos & 15) != 0) cb.b(0x90);
        const normal_start: u32 = @intCast(cb.pos);
        for (mod.functions, 0..) |*f, fi| {
            if (!fn_eligible[fi] or fn_ras_eligible[fi]) continue;
            try emitOneFn(&cb, ta, mod, epoch, hook_info, fi, f, false, scratch_tgt, scratch_ldr, scratch_pred, scratch_fclr, scratch_snap, all_pc_offsets[fi], all_emit_offsets[fi], all_resumable[fi], all_pc_offsets, fn_eligible, &bcache, &hdr_body_offs, &loop_interior_ranges, fn_fast_offs, fn_body0_offs, fv_thunk_off, trs_thunk_off, &snaps, &snap_pairs);
            if (cb.overflow) break;
        }
        const normal_end: u32 = @intCast(cb.pos);
        if (normal_end > normal_start) try ras_ranges.append(ta, .{ .begin_off = normal_start, .end_off = normal_end, .kind = 0 });

        if (!cb.overflow and has_ras_fns) {
            for (mod.functions, 0..) |*f, fi| {
                if (!fn_ras_eligible[fi]) continue;
                while ((cb.pos & 15) != 0) cb.b(0x90);
                const fe_start: u32 = @intCast(cb.pos);
                try emitOneFn(&cb, ta, mod, epoch, hook_info, fi, f, true, scratch_tgt, scratch_ldr, scratch_pred, scratch_fclr, scratch_snap, all_pc_offsets[fi], all_emit_offsets[fi], all_resumable[fi], all_pc_offsets, fn_eligible, &bcache, &hdr_body_offs, &loop_interior_ranges, fn_fast_offs, fn_body0_offs, fv_thunk_off, trs_thunk_off, &snaps, &snap_pairs);
                const fe_end: u32 = @intCast(cb.pos);
                if (fe_end > fe_start) try ras_ranges.append(ta, .{ .begin_off = fe_start, .end_off = fe_end, .kind = 1 });
                if (cb.overflow) break;
            }
        }
        cb.in_ras = false;
        if (cb.overflow) {
            if (opt_slab_owned) { if (opt_slab) |sl| sl.free(); opt_slab_owned = false; opt_slab = null; }
            if (scratch_cap >= 8 * 1024 * 1024) return error.OutOfMemory;
            scratch_cap *= 2; continue;
        }

        // Phase 2A: Normal cold trailers + contiguous 5 B call / 8 B desc table.
        while ((cb.pos & 15) != 0) cb.b(0x90);
        const cold_start = cb.pos;
        const fast_bytes: u64 = @intCast(cold_start - ISLAND_BYTES);
        var n_cnt: usize = 0; var r_cnt: usize = 0;
        for (cb.cold_fixups.items) |fix| { if (fix.in_ras) r_cnt += 1 else n_cnt += 1; }
        const dd_cap = pow2Cap(@max(n_cnt, r_cnt));
        const dd_mask = dd_cap - 1;
        const dd: []DdSlot = if (n_cnt > 0 or r_cnt > 0) try ta.alloc(DdSlot, dd_cap) else &.{};
        if (n_cnt > 0) @memset(dd, .{ .idx = 0xFFFF_FFFF, .pos = 0 });
        const FlushFix = struct { patch_off: u32, fp_idx: u32 };
        var shared_flush_fixups: std.ArrayList(FlushFix) = .empty;
        const shared_flush_used = try ta.alloc(bool, cb.flush_plans.items.len);
        @memset(shared_flush_used, false);
        const CompactFix = struct { desc: u64 };
        const CompactPatch = struct { patch_off: u32, ci: u32 };
        var n_compact: std.ArrayList(CompactFix) = .empty;
        var n_patch: std.ArrayList(CompactPatch) = .empty;
        if (n_cnt > 0) for (cb.cold_fixups.items, 0..) |fix, fi_idx| {
            if (fix.in_ras) continue;
            var slot_i = mixColdFix(fix) & dd_mask;
            var found_pos: ?u32 = null;
            while (dd[slot_i].idx != 0xFFFF_FFFF) : (slot_i = (slot_i + 1) & dd_mask) {
                if (coldFixEq(cb.cold_fixups.items[dd[slot_i].idx], fix)) { found_pos = dd[slot_i].pos; break; }
            }
            if (found_pos) |existing| {
                if ((existing & 0x8000_0000) != 0) try n_patch.append(ta, .{ .patch_off = fix.patch_off, .ci = existing & 0x7FFF_FFFF }) else std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(@as(i64, existing) - (@as(i64, fix.patch_off) + 4)), .little);
                continue;
            }
            const can_pack = fix.flush_plan_idx == std.math.maxInt(u32) and fix.jump_to_bc_fn == std.math.maxInt(u32) and
                fix.bc_pc < 16384 and fix.blk_start < 16384 and fix.blk_cost < 32768 and @intFromEnum(fix.slot) < 32 and
                (!fix.set_deopt_tgt or fix.deopt_tgt_pc < 16384);
            if (can_pack) {
                const ci: u32 = @intCast(n_compact.items.len);
                const d: u64 = @as(u64, fix.bc_pc) | (@as(u64, fix.blk_start) << 14) | (@as(u64, fix.blk_cost) << 28) |
                    (@as(u64, @intFromEnum(fix.slot)) << 43) | (if (fix.set_deopt_tgt) (@as(u64, 1) << 48) | (@as(u64, fix.deopt_tgt_pc) << 49) else 0);
                try n_compact.append(ta, .{ .desc = d });
                try n_patch.append(ta, .{ .patch_off = fix.patch_off, .ci = ci });
                dd[slot_i] = .{ .idx = @intCast(fi_idx), .pos = 0x8000_0000 | ci };
                continue;
            }
            const tp: u32 = @intCast(cb.pos);
            if (fix.flush_plan_idx != std.math.maxInt(u32) and fix.jump_to_bc_fn == std.math.maxInt(u32)) {
                cb.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start); cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
                if (fix.set_deopt_tgt) cb.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
                cb.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
                const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
                if (disp != 0) cb.leaR64(R_IP, R_IP, disp);
                const sf_idx = try cb.emitMovImm64SelfFixup(ta, R_RAX);
                cb.self_fixups.items[sf_idx].exact_off = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
                cb.movqXmmFromGpr(3, R_RAX);
                try shared_flush_fixups.append(ta, .{ .patch_off = cb.jmpRel32(), .fp_idx = fix.flush_plan_idx });
                shared_flush_used[fix.flush_plan_idx] = true;
            } else try cb.emitColdTrailer(ta, fix);
            if (cb.overflow) break;
            dd[slot_i] = .{ .idx = @intCast(fi_idx), .pos = tp };
            std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, fix.patch_off) + 4)), .little);
        };
        if (!cb.overflow) {
            const shared_flush_offs = try ta.alloc(u32, cb.flush_plans.items.len);
            @memset(shared_flush_offs, 0);
            for (cb.flush_plans.items, 0..) |*fp, fpi| {
                if (!shared_flush_used[fpi]) continue;
                shared_flush_offs[fpi] = @intCast(cb.pos);
                cb.emitFlushPlan(fp); cb.movqGprFromXmm(R_RAX, 3); cb.jmpReg(R_RAX);
                if (cb.overflow) break;
            }
            if (!cb.overflow) for (shared_flush_fixups.items) |sff| {
                std.mem.writeInt(i32, cb.buf[sff.patch_off..][0..4], @intCast(@as(i64, shared_flush_offs[sff.fp_idx]) - (@as(i64, sff.patch_off) + 4)), .little);
            };
        }
        var ncold_calls_end: u32 = @intCast(cb.pos);
        if (!cb.overflow and n_compact.items.len > 0) {
            const calls_start: u32 = @intCast(cb.pos);
            cb.emitCallRel32Batch(cb.norm_exit_desc_stub_off, n_compact.items.len);
            ncold_calls_end = @intCast(cb.pos);
            for (n_patch.items) |pt| {
                const tp = calls_start + pt.ci * 5;
                std.mem.writeInt(i32, cb.buf[pt.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, pt.patch_off) + 4)), .little);
            }
            while ((cb.pos & 7) != 0) cb.b(0x90);
            const descs_start: u32 = @intCast(cb.pos);
            cb.emitU64Batch(n_compact.items);
            cb.self_fixups.items[cb.fix_ncold_calls].exact_off = calls_start + 5;
            cb.self_fixups.items[cb.fix_ncold_descs].exact_off = descs_start;
        }
        if (ncold_calls_end > cold_start) try ras_ranges.append(ta, .{ .begin_off = @intCast(cold_start), .end_off = ncold_calls_end, .kind = 0 });

        // Phase 2B: RAS cold trailers (`kind = 3`, prolog-less `UWOP_ALLOC_SMALL 40`) + compact 5 B call tables.
        while ((cb.pos & 15) != 0) cb.b(0x90);
        const fe_cold_start: u32 = @intCast(cb.pos);
        var fe_calls_end: u32 = fe_cold_start;
        if (has_ras_fns and !cb.overflow and (r_cnt > 0 or cb.ras_miss_fixups.items.len > 0)) {
            if (r_cnt > 0) @memset(dd, .{ .idx = 0xFFFF_FFFF, .pos = 0 });
            var r_compact: std.ArrayList(CompactFix) = .empty;
            var r_patch: std.ArrayList(CompactPatch) = .empty;
            if (r_cnt > 0) for (cb.cold_fixups.items, 0..) |fix, fi_idx| {
                if (!fix.in_ras) continue;
                var slot_i = mixColdFix(fix) & dd_mask;
                var found_pos: ?u32 = null;
                while (dd[slot_i].idx != 0xFFFF_FFFF) : (slot_i = (slot_i + 1) & dd_mask) {
                    if (coldFixEq(cb.cold_fixups.items[dd[slot_i].idx], fix)) { found_pos = dd[slot_i].pos; break; }
                }
                if (found_pos) |existing| {
                    if ((existing & 0x8000_0000) != 0) try r_patch.append(ta, .{ .patch_off = fix.patch_off, .ci = existing & 0x7FFF_FFFF }) else std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(@as(i64, existing) - (@as(i64, fix.patch_off) + 4)), .little);
                    continue;
                }
                const can_pack = !fix.set_deopt_tgt and fix.flush_plan_idx == std.math.maxInt(u32) and fix.jump_to_bc_fn == std.math.maxInt(u32) and
                    fix.ras_fn_idx < 65536 and fix.bc_pc < 16384 and fix.blk_start < 16384 and fix.blk_cost < 32768 and @intFromEnum(fix.slot) < 32;
                if (can_pack) {
                    const ci: u32 = @intCast(r_compact.items.len);
                    const d: u64 = @as(u64, fix.ras_fn_idx) | (@as(u64, fix.bc_pc) << 16) | (@as(u64, fix.blk_start) << 30) |
                        (@as(u64, fix.blk_cost) << 44) | (@as(u64, @intFromEnum(fix.slot)) << 59);
                    try r_compact.append(ta, .{ .desc = d });
                    try r_patch.append(ta, .{ .patch_off = fix.patch_off, .ci = ci });
                    dd[slot_i] = .{ .idx = @intCast(fi_idx), .pos = 0x8000_0000 | ci };
                    continue;
                }
                const tp: u32 = @intCast(cb.pos);
                try cb.emitColdTrailer(ta, fix);
                if (cb.overflow) break;
                dd[slot_i] = .{ .idx = @intCast(fi_idx), .pos = tp };
                std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, fix.patch_off) + 4)), .little);
            };
            const MissDesc = struct { w0: u64, w1: u64 };
            var m_compact: std.ArrayList(MissDesc) = .empty;
            var m_patch: std.ArrayList(CompactPatch) = .empty;
            if (!cb.overflow and cb.ras_miss_fixups.items.len > 0) {
                const md_cap = pow2Cap(cb.ras_miss_fixups.items.len);
                const md_mask = md_cap - 1;
                const md = try ta.alloc(DdSlot, md_cap);
                @memset(md, .{ .idx = 0xFFFF_FFFF, .pos = 0 });
                for (cb.ras_miss_fixups.items, 0..) |mf, mi_idx| {
                    if (cb.overflow) break;
                    var slot_i = mixMissFix(mf) & md_mask;
                    var found_pos: ?u32 = null;
                    while (md[slot_i].idx != 0xFFFF_FFFF) : (slot_i = (slot_i + 1) & md_mask) {
                        if (missFixEq(cb.ras_miss_fixups.items[md[slot_i].idx], mf)) { found_pos = md[slot_i].pos; break; }
                    }
                    if (found_pos) |existing| {
                        if ((existing & 0x8000_0000) != 0) try m_patch.append(ta, .{ .patch_off = mf.patch_off, .ci = existing & 0x7FFF_FFFF }) else std.mem.writeInt(i32, cb.buf[mf.patch_off..][0..4], @intCast(@as(i64, existing) - (@as(i64, mf.patch_off) + 4)), .little);
                        continue;
                    }
                    if (!mf.is_post_deopt and mf.fn_idx < 65536 and mf.bc_pc < 16384 and mf.blk_start < 16384 and mf.blk_cost < 32768 and (mf.target_idx == 0xFFFF_FFFF or mf.target_idx < 65536)) {
                        const ci: u32 = @intCast(m_compact.items.len);
                        const is_dyn: u64 = if (mf.target_idx == 0xFFFF_FFFF) 1 else 0;
                        const w0: u64 = @as(u64, mf.fn_idx) | (@as(u64, mf.bc_pc) << 16) | (@as(u64, mf.blk_start) << 30) | (@as(u64, mf.blk_cost) << 44) | (is_dyn << 59);
                        const w1: u64 = @as(u64, if (is_dyn != 0) 0 else mf.target_idx) | (@as(u64, mf.arg_base) << 16) | (@as(u64, mf.argc) << 32) | (@as(u64, mf.dst) << 48);
                        try m_compact.append(ta, .{ .w0 = w0, .w1 = w1 });
                        try m_patch.append(ta, .{ .patch_off = mf.patch_off, .ci = ci });
                        md[slot_i] = .{ .idx = @intCast(mi_idx), .pos = 0x8000_0000 | ci };
                        continue;
                    }
                    const tp: u32 = @intCast(cb.pos);
                    if (mf.is_post_deopt) {
                        cb.emitRasExitCall(mf.fn_idx, mf.bc_pc, mf.blk_start, mf.blk_cost, .deopt_tgt, true, mf.deopt_tgt_pc);
                    } else {
                        cb.movImm64(R_R10, @intFromPtr(mod)); cb.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_R10);
                        if (mf.target_idx != 0xFFFF_FFFF) cb.storeImm32_32(R_FS, OFF_FS_CALLEE_IDX, mf.target_idx) else cb.storeR32(R_FS, OFF_FS_CALLEE_IDX, R_RAX);
                        cb.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
                        cb.storeImm16(R_FS, OFF_FS_ARG_BASE, mf.arg_base); cb.storeImm16(R_FS, OFF_FS_ARGC, mf.argc);
                        cb.storeImm16(R_FS, OFF_FS_DST, mf.dst); cb.storeImm8(R_FS, OFF_FS_OVERLAP, 0);
                        cb.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0); cb.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
                        cb.emitRasExitCall(mf.fn_idx, mf.bc_pc, mf.blk_start, mf.blk_cost, .call_push, false, 0);
                    }
                    md[slot_i] = .{ .idx = @intCast(mi_idx), .pos = tp };
                    std.mem.writeInt(i32, cb.buf[mf.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, mf.patch_off) + 4)), .little);
                }
            }
            var rcalls_start: u32 = 0; var mcalls_start: u32 = 0;
            if (!cb.overflow and r_compact.items.len > 0) {
                rcalls_start = @intCast(cb.pos);
                cb.emitCallRel32Batch(cb.ras_exit_desc_stub_off, r_compact.items.len);
                for (r_patch.items) |pt| {
                    const tp = rcalls_start + pt.ci * 5;
                    std.mem.writeInt(i32, cb.buf[pt.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, pt.patch_off) + 4)), .little);
                }
            }
            if (!cb.overflow and m_compact.items.len > 0) {
                mcalls_start = @intCast(cb.pos);
                cb.emitCallRel32Batch(cb.ras_miss_desc_stub_off, m_compact.items.len);
                for (m_patch.items) |pt| {
                    const tp = mcalls_start + pt.ci * 5;
                    std.mem.writeInt(i32, cb.buf[pt.patch_off..][0..4], @intCast(@as(i64, tp) - (@as(i64, pt.patch_off) + 4)), .little);
                }
            }
            fe_calls_end = @intCast(cb.pos);
            if (!cb.overflow and r_compact.items.len > 0) {
                while ((cb.pos & 7) != 0) cb.b(0x90);
                const rdescs_start: u32 = @intCast(cb.pos);
                cb.emitU64Batch(r_compact.items);
                cb.self_fixups.items[cb.fix_rcold_calls].exact_off = rcalls_start + 5;
                cb.self_fixups.items[cb.fix_rcold_descs].exact_off = rdescs_start;
            }
            if (!cb.overflow and m_compact.items.len > 0) {
                while ((cb.pos & 7) != 0) cb.b(0x90);
                const mdescs_start: u32 = @intCast(cb.pos);
                for (m_compact.items) |mc| { cb.u64le(mc.w0); cb.u64le(mc.w1); }
                cb.self_fixups.items[cb.fix_rmiss_calls].exact_off = mcalls_start + 5;
                cb.self_fixups.items[cb.fix_rmiss_descs].exact_off = mdescs_start;
            }
        }
        if (has_ras_fns and fe_calls_end > fe_cold_start) try ras_ranges.append(ta, .{ .begin_off = fe_cold_start, .end_off = fe_calls_end, .kind = 3 });
        if (cb.overflow) {
            if (opt_slab_owned) { if (opt_slab) |sl| sl.free(); opt_slab_owned = false; opt_slab = null; }
            if (scratch_cap >= 8 * 1024 * 1024) return error.OutOfMemory;
            scratch_cap *= 2; continue;
        }

        // Patch all direct bytecode branch rel32 jumps using emit offsets (allows bcache-warm targets!).
        for (cb.bc_fixups.items) |bf| {
            const is_body_hdr = (bf.tgt_fn_idx & 0x8000_0000) != 0;
            const real_fn = bf.tgt_fn_idx & 0x7FFF_FFFF;
            const tgt_off: u32 = if (is_body_hdr) hdr_body_offs.get((@as(u64, real_fn) << 32) | @as(u64, bf.tgt_pc)) orelse return error.OutOfMemory else @truncate(all_emit_offsets[real_fn][bf.tgt_pc]);
            if (tgt_off == std.math.maxInt(u32)) return error.OutOfMemory;
            std.mem.writeInt(i32, cb.buf[bf.patch_off..][0..4], @intCast(@as(i64, tgt_off) - (@as(i64, bf.patch_off) + 4)), .little);
        }
        for (cb.ras_call_fixups.items) |rf| {
            const tgt_off = fn_fast_offs[rf.tgt_fn_idx];
            if (tgt_off == std.math.maxInt(u32)) return error.OutOfMemory;
            std.mem.writeInt(i32, cb.buf[rf.patch_off..][0..4], @intCast(@as(i64, tgt_off) - (@as(i64, rf.patch_off) + 4)), .little);
        }
        for (loop_interior_ranges.items) |lr| {
            var k = lr.hdr + 1;
            while (k <= lr.latch) : (k += 1) { all_pc_offsets[lr.fi][k] = std.math.maxInt(u64); all_resumable[lr.fi][k] = false; }
        }

        // Phase 2C: Emit 10 B VM->RAS resume stubs (`movl $body_off, %eax; jmp vm_resume_ras_guard_off`, `kind = 0`).
        const stubs_start: u32 = @intCast(cb.pos);
        if (has_ras_fns) {
            while ((cb.pos & 15) != 0) cb.b(0x90);
            for (0..fn_count) |fi| {
                if (!fn_ras_eligible[fi]) continue;
                const pc_offs = all_pc_offsets[fi]; const resumable = all_resumable[fi];
                for (pc_offs, 0..) |*po_slot, pc| {
                    const raw_v = po_slot.*;
                    const body_off: u32 = if (raw_v != std.math.maxInt(u64)) @truncate(raw_v) else if (pc == 0) fn_body0_offs[fi] else std.math.maxInt(u32);
                    if (!resumable[pc] or body_off == std.math.maxInt(u32)) { po_slot.* = std.math.maxInt(u64); continue; }
                    const stub_off: u32 = @intCast(cb.pos);
                    cb.b(0xB8); cb.u32le(body_off); cb.jmpRel32Off(cb.vm_resume_ras_guard_off);
                    po_slot.* = (raw_v & 0xFFFF_FFFF_0000_0000) | @as(u64, stub_off);
                    if (cb.overflow) break;
                }
                if (cb.overflow) break;
            }
        }
        const stubs_end: u32 = @intCast(cb.pos);
        if (has_ras_fns and stubs_end > stubs_start) try ras_ranges.append(ta, .{ .begin_off = stubs_start, .end_off = stubs_end, .kind = 0 });
        if (cb.overflow) {
            if (opt_slab_owned) { if (opt_slab) |sl| sl.free(); opt_slab_owned = false; opt_slab = null; }
            if (scratch_cap >= 8 * 1024 * 1024) return error.OutOfMemory;
            scratch_cap *= 2; continue;
        }

        const cold_end = cb.pos;
        const cold_bytes: u64 = @intCast(cold_end - cold_start);
        const tight_seh = ras_ranges.items.len * @sizeOf(WinRuntimeFunction) + 80;
        var slab = if (opt_slab) |sl| sl else (StencilSlab.allocRwWithSeh(cold_end, tight_seh) orelse return error.OutOfMemory);
        var slab_owned = true;
        opt_slab_owned = false;
        errdefer if (slab_owned) slab.free();
        slab.code_end = cold_end;
        for (0..fn_count) |fi| {
            const entry_off: u32 = if (fn_eligible[fi] and all_pc_offsets[fi].len > 0) @truncate(all_pc_offsets[fi][0]) else std.math.maxInt(u32);
            std.mem.writeInt(u32, cb.buf[cb.fn_table_off + fi * 4 ..][0..4], entry_off, .little);
            std.mem.writeInt(u32, cb.buf[cb.fast_entry_table_off + fi * 4 ..][0..4], fn_fast_offs[fi], .little);
            if (fn_eligible[fi]) entries[fi].slab_base = slab.ptr;
        }
        if (opt_slab == null) @memcpy(slab.ptr[ISLAND_BYTES..cold_end], cb.buf[ISLAND_BYTES..cold_end]);
        populateSlabIsland(slab.ptr);
        const slab_base_addr = @intFromPtr(slab.ptr);
        for (cb.self_fixups.items) |sf| std.mem.writeInt(u64, slab.ptr[sf.patch_off..][0..8], slab_base_addr + sf.exact_off, .little);
        if (!slab.makeRxWithRanges(ras_ranges.items)) return error.OutOfMemory;
        try cache.slabs.append(alloc, slab);
        slab_owned = false;
        cache.entries = entries; cache.flat_pc_offsets = flat_po;
        cache.fast_code_bytes = fast_bytes; cache.cold_code_bytes = cold_bytes;
        return;
    }
}


test {
    _ = @import("stencil-x64-tests.zig");
}
