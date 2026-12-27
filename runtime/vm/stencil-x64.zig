// SPDX-License-Identifier: MIT
//! x86-64 Tier-0.5 W^X Stencil 2.0 Baseline Engine (`runtime/vm/stencil-x64.zig`).
//!
//! Extracted from `runtime/vm/dispatch-fast.zig` with:
//!   - Strict W^X (RW -> RX, never RWX) slabs + Win64 dynamic SEH unwind registration
//!   - Dual-buffer emission (`fast_buf` straight-line hot code + `cold_buf` flush/exit stubs)
//!   - O(N) loop-header frequency register pinning (%rsi/%rdx/%rcx/%r8/%r9/%rbx, %r10/%r11, %xmm4..%xmm11)
//!   - Intra-block Liftoff `CacheState` forwarding & lazy loop-exit +qNaN canonicalization
//!   - Zero FMA, exact IEEE-754 -0.0 preservation, and dirty-register flush on every cold exit

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../tsfg-bytecode.zig");
const gc_mod = @import("../gen-gc.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const values = @import("../core/values.zig");
const predecode = @import("predecode.zig");
const regtypes = @import("predecode-regtypes.zig");
const super_mod = @import("superinstructions.zig");
const reg_file_mod = @import("reg-file.zig");
const call_frames_mod = @import("call-frames.zig");
const types = @import("types.zig");
const interp = @import("interpreter.zig");
const dispatch_fast = @import("dispatch-fast.zig");

const VmInstance = interp.VmInstance;
const Op = types.Op;
const ValTag = types.ValTag;
const TypedVal = types.TypedVal;
const VmRegFile = reg_file_mod.VmRegFile;
const ArithKind = super_mod.ArithKind;
const Inst8 = predecode.Inst8;
const NO_REG8 = predecode.NO_REG8;
const BlockMeta = predecode.BlockMeta;
const LoopFrameState = dispatch_fast.LoopFrameState;
const TailDispatchFn = dispatch_fast.TailDispatchFn;
const TAIL_CC = dispatch_fast.TAIL_CC;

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

const STENCIL_ENABLED_PLATFORM = @import("builtin").target.cpu.arch == .x86_64 and
    (@import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag == .macos);

pub const StencilFnEntry = struct {
    slab_base: ?[*]const u8 = null,
    pc_offsets: []u64 = &.{},
    pure_leaf_off: u32 = std.math.maxInt(u32),
};

const WinRuntimeFunction = extern struct {
    begin_address: u32,
    end_address: u32,
    unwind_info_address: u32,
};

const WinUnwindInfo = extern struct {
    version_and_flags: u8 = 1,
    size_of_prolog: u8 = 0,
    count_of_codes: u8 = 0,
    frame_register_and_offset: u8 = 0,
};

pub const StencilSlab = struct {
    ptr: [*]align(4096) u8,
    size: usize,
    code_end: usize = ISLAND_BYTES,
    seh_off: usize = 0,
    seh_registered: bool = false,
    seh_table: ?*anyopaque = null,

    pub fn allocRw(size: usize) ?StencilSlab {
        if (comptime !STENCIL_ENABLED_PLATFORM) return null;
        const page_size: usize = 4096;
        const with_seh = size + (if (builtin.target.os.tag == .windows) @as(usize, 64) else 0);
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

    pub fn makeRx(self: *StencilSlab) bool {
        if (comptime !STENCIL_ENABLED_PLATFORM) return false;
        if (builtin.target.os.tag == .windows) {
            const Win = struct {
                extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
                extern "kernel32" fn FlushInstructionCache(hProcess: *anyopaque, lpBaseAddress: ?*const anyopaque, dwSize: usize) callconv(.winapi) i32;
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
                extern "kernel32" fn RtlAddFunctionTable(FunctionTable: *anyopaque, EntryCount: u32, BaseAddress: u64) callconv(.winapi) u8;
            };
            const aligned_end = (self.code_end + 15) & ~@as(usize, 15);
            const seh_off = if (aligned_end + 16 <= self.size) aligned_end else self.size - 16;
            self.seh_off = seh_off;
            const rf_end = @min(@max(self.code_end, ISLAND_BYTES + 1), seh_off);
            if (rf_end > ISLAND_BYTES and self.size >= 32) {
                const rf_ptr: *WinRuntimeFunction = @ptrCast(@alignCast(self.ptr + seh_off));
                const ui_ptr: *WinUnwindInfo = @ptrCast(@alignCast(self.ptr + seh_off + 12));
                ui_ptr.* = .{};
                rf_ptr.* = .{
                    .begin_address = 0,
                    .end_address = @intCast(rf_end),
                    .unwind_info_address = @intCast(seh_off + 12),
                };
                self.seh_table = @ptrCast(rf_ptr);
            }
            const rx_end = @min(self.size, ((seh_off + 16) + 4095) & ~@as(usize, 4095));
            const flush_len = @min(self.size, @max(self.code_end, 1));
            var old_prot: u32 = 0;
            if (Win.VirtualProtect(self.ptr, rx_end, 0x20, &old_prot) == 0) return false; // PAGE_EXECUTE_READ
            _ = Win.FlushInstructionCache(Win.GetCurrentProcess(), self.ptr, flush_len);
            if (self.seh_table) |tbl| {
                if (Win.RtlAddFunctionTable(tbl, 1, @intFromPtr(self.ptr)) != 0) {
                    self.seh_registered = true;
                }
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
    compiled_fns: u32 = 0,
    total_fns: u32 = 0,
    compile_ns: u64 = 0,
    fast_code_bytes: u64 = 0,
    cold_code_bytes: u64 = 0,

    pub fn deinit(self: *StencilCache, allocator: std.mem.Allocator) void {
        self.releaseActiveEntries(allocator, true);
        _ = self.reclaimRetired(allocator, true);
        self.slabs.deinit(allocator);
        self.retired_slabs.deinit(allocator);
        self.retired_offset_lists.deinit(allocator);
        self.* = .{};
    }

    fn releaseActiveEntries(self: *StencilCache, allocator: std.mem.Allocator, free_now: bool) void {
        if (self.flat_pc_offsets.len > 0) {
            if (free_now) {
                allocator.free(self.flat_pc_offsets);
            } else {
                self.retired_offset_lists.append(allocator, self.flat_pc_offsets) catch allocator.free(self.flat_pc_offsets);
            }
            self.flat_pc_offsets = &.{};
        }
        if (self.entries.len > 0) allocator.free(self.entries);
        self.entries = &.{};
        for (self.slabs.items) |sl| {
            if (free_now) {
                sl.free();
            } else {
                self.retired_slabs.append(allocator, sl) catch sl.free();
            }
        }
        self.slabs.clearRetainingCapacity();
        self.compiled_mod = null;
        self.compiled_epoch = 0;
        self.attempted = false;
    }

    pub fn retireAll(self: *StencilCache, allocator: std.mem.Allocator, can_free_now: bool) void {
        if (self.entries.len == 0 and self.slabs.items.len == 0) {
            self.compiled_mod = null;
            self.compiled_epoch = 0;
            self.attempted = false;
            return;
        }
        self.releaseActiveEntries(allocator, can_free_now);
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
            return self.getPcFn(fn_idx, pc);
        }
        if (self.entries.len > 0 or self.slabs.items.len > 0) {
            self.retireAll(allocator, can_free_now);
        }
        self.attempted = true;
        self.compiled_mod = mod;
        self.compiled_epoch = epoch;
        const start_ns = readMonotonicNs();
        stencilCompileModule(self, allocator, mod, epoch) catch {
            self.releaseActiveEntries(allocator, can_free_now);
            self.attempted = true;
            self.compiled_mod = mod;
            self.compiled_epoch = epoch;
            return null;
        };
        self.compile_ns = readMonotonicNs() -| start_ns;
        return self.getPcFn(fn_idx, pc);
    }
};

fn readMonotonicNs() u64 {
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
const ISLAND_BYTES: usize = 384;
const SLAB_DEFAULT_BYTES: usize = 16 * 1024;
const IslandSlot = enum(u8) {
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

fn populateSlabIsland(base: [*]u8) void {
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
const OFF_FS_PHYS_OPS: i32 = @offsetOf(LoopFrameState, "phys_ops");
const OFF_FS_PHYS_LIMIT: i32 = @offsetOf(LoopFrameState, "phys_limit");
const OFF_FS_VM: i32 = @offsetOf(LoopFrameState, "vm");
const OFF_FS_ENTRY_CF_SP: i32 = @offsetOf(LoopFrameState, "entry_cf_sp");
const OFF_FS_DEPTH_LIMIT: i32 = @offsetOf(LoopFrameState, "depth_limit");
const OFF_FS_CUR_MOD: i32 = @offsetOf(LoopFrameState, "cur_mod");
const OFF_FS_CUR_FUNC: i32 = @offsetOf(LoopFrameState, "cur_func");
const OFF_FS_CUR_FN_IDX: i32 = @offsetOf(LoopFrameState, "cur_fn_idx");
const OFF_FS_OPS_BASE: i32 = @offsetOf(LoopFrameState, "ops_base");
const OFF_FS_SIDE16_BASE: i32 = @offsetOf(LoopFrameState, "side16_base");
const OFF_FS_ARRAY_ICS: i32 = @offsetOf(LoopFrameState, "array_ics");
const OFF_FS_BLOCKS: i32 = @offsetOf(LoopFrameState, "blocks");
const OFF_FS_CUR_BASE_SP: i32 = @offsetOf(LoopFrameState, "cur_base_sp");
const OFF_FS_CUR_FRAME_IDX: i32 = @offsetOf(LoopFrameState, "cur_frame_idx");
const OFF_FS_CUR_REG_COUNT: i32 = @offsetOf(LoopFrameState, "cur_reg_count");
const OFF_FS_SCALARS: i32 = @offsetOf(LoopFrameState, "scalars");
const OFF_FS_TAGS: i32 = @offsetOf(LoopFrameState, "tags");
const OFF_FS_VREGS: i32 = @offsetOf(LoopFrameState, "vregs");
const OFF_FS_VREGS_EVER_ACTIVE: i32 = @offsetOf(LoopFrameState, "vregs_ever_active");
const OFF_FS_CUR_VREG_BASE: i32 = @offsetOf(LoopFrameState, "cur_vreg_base");
const OFF_FS_CUR_VREG_STRIDE: i32 = @offsetOf(LoopFrameState, "cur_vreg_stride");
const OFF_FS_CUR_MASK: i32 = @offsetOf(LoopFrameState, "cur_mask");
const OFF_FS_CUR_PURE: i32 = @offsetOf(LoopFrameState, "cur_pure");
const OFF_FS_BLK_START: i32 = @offsetOf(LoopFrameState, "blk_start");
const OFF_FS_BLK_COST: i32 = @offsetOf(LoopFrameState, "blk_cost");
const OFF_FS_FUEL_ENABLED: i32 = @offsetOf(LoopFrameState, "fuel_enabled");
const OFF_FS_SC_EPOCH: i32 = @offsetOf(LoopFrameState, "sc_epoch");
const OFF_FS_NURSERY_CUR: i32 = @offsetOf(LoopFrameState, "nursery_cur");
const OFF_FS_EFF_NURSERY_LIMIT: i32 = @offsetOf(LoopFrameState, "eff_nursery_limit");
const OFF_FS_YOUNG_PTR: i32 = @offsetOf(LoopFrameState, "young_ptr");
const OFF_FS_YOUNG_LEN: i32 = @offsetOf(LoopFrameState, "young_len");
const OFF_FS_FAST_ALLOC_COUNT: i32 = @offsetOf(LoopFrameState, "fast_alloc_count");
const OFF_FS_MAJOR_MARKING: i32 = @offsetOf(LoopFrameState, "major_marking_active");
const OFF_FS_DEOPT_TGT_PC: i32 = @offsetOf(LoopFrameState, "deopt_tgt_pc");
const OFF_FS_CALLEE_MOD: i32 = @offsetOf(LoopFrameState, "callee_mod");
const OFF_FS_CALLEE_IDX: i32 = @offsetOf(LoopFrameState, "callee_idx");
const OFF_FS_HOT_SLOT: i32 = @offsetOf(LoopFrameState, "hot_slot");
const OFF_FS_ARG_BASE: i32 = @offsetOf(LoopFrameState, "arg_base");
const OFF_FS_ARGC: i32 = @offsetOf(LoopFrameState, "argc");
const OFF_FS_DST: i32 = @offsetOf(LoopFrameState, "dst");
const OFF_FS_OVERLAP: i32 = @offsetOf(LoopFrameState, "overlap");
const OFF_FS_PREPEND_ENV: i32 = @offsetOf(LoopFrameState, "prepend_env");
const OFF_FS_ENV_OBJ: i32 = @offsetOf(LoopFrameState, "env_obj");
const OFF_FS_RET_RAW: i32 = @offsetOf(LoopFrameState, "ret_raw");
const OFF_FS_RET_TAG: i32 = @offsetOf(LoopFrameState, "ret_tag");
const OFF_FS_STENCIL_RET: i32 = @offsetOf(LoopFrameState, "stencil_ret_addr");
const OFF_FS_STENCIL_SAVE_R9: i32 = @offsetOf(LoopFrameState, "stencil_save_r9");
const OFF_FS_STENCIL_HOIST1_PTR: i32 = @offsetOf(LoopFrameState, "stencil_hoist1_ptr");
const OFF_FS_STENCIL_HOIST1_LEN: i32 = @offsetOf(LoopFrameState, "stencil_hoist1_len");
const OFF_FS_STENCIL_HOIST2_PTR: i32 = @offsetOf(LoopFrameState, "stencil_hoist2_ptr");
const OFF_FS_STENCIL_HOIST2_LEN: i32 = @offsetOf(LoopFrameState, "stencil_hoist2_len");

const OFF_VM_DEPTH: i32 = @offsetOf(VmInstance, "depth");
const OFF_VM_RT: i32 = @offsetOf(VmInstance, "rt");
const OFF_VM_HOT_HOOK: i32 = @offsetOf(VmInstance, "hot_dispatch_hook");
const OFF_VM_HOST_HOOK: i32 = @offsetOf(VmInstance, "host_fn_hook");
const OFF_VM_CODE_EPOCH: i32 = @offsetOf(VmInstance, "code_version_epoch");
const OFF_VM_HOT_PATCHES: i32 = @offsetOf(VmInstance, "total_hot_patches");
const OFF_VM_SCRATCH_CACHE: i32 = @offsetOf(VmInstance, "scratch_cache");
const OFF_RT_GC_NEXT_ID: i32 = @offsetOf(rt_mod.R06Runtime, "gc") + @offsetOf(gc_mod.GenGc, "next_id");
const OFF_RT_BC_SLOTS_PTR: i32 = @offsetOf(rt_mod.R06Runtime, "byte_cursors") + @offsetOf(rt_mod.binary_codec.ByteCursorStore, "slots") + @offsetOf(std.ArrayList(rt_mod.binary_codec.ByteCursorSlot), "items");
const OFF_RT_BC_SLOTS_LEN: i32 = OFF_RT_BC_SLOTS_PTR + 8;
const OFF_BCS_GEN: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "generation");
const OFF_BCS_BACKING: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "backing");
const OFF_BCS_IS_WRITER: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "is_writer");
const OFF_BCS_OFFSET: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "offset");
const OFF_BCS_SCRATCH_HANDLE: i32 = @offsetOf(rt_mod.binary_codec.ByteCursorSlot, "scratch_handle");
const OFF_VM_REG_SCALARS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars");
const OFF_VM_REG_SCALARS_LEN: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "scalars") + 8;
const OFF_VM_REG_TAGS_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "tags");
const OFF_VM_REG_SP: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "sp");
const OFF_VM_REG_FRAMES_PTR: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "frames") + @offsetOf(std.ArrayList(reg_file_mod.ActiveRegFrame), "items");
const OFF_VM_REG_FRAMES_LEN: i32 = OFF_VM_REG_FRAMES_PTR + 8;
const OFF_VM_REG_FRAMES_CAP: i32 = @offsetOf(VmInstance, "reg_file") + @offsetOf(VmRegFile, "frames") + @offsetOf(std.ArrayList(reg_file_mod.ActiveRegFrame), "capacity");
const OFF_AF_BASE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "base");
const OFF_AF_MASK: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "may_hold_ref");
const OFF_AF_OVERFLOW: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "overflow");
const OFF_AF_REG_COUNT: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "reg_count");
const OFF_AF_INLINE_MASK_IDX: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "inline_mask_idx");
const OFF_AF_PURE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "is_pure_scalar_frame");
const OFF_AF_IS_OVERFLOW: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "is_overflow");
const OFF_AF_VREG_BASE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "vreg_base");
const OFF_AF_VREG_STRIDE: i32 = @offsetOf(reg_file_mod.ActiveRegFrame, "vreg_stride");
const OFF_VM_CF_FRAMES: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames");
const OFF_VM_CF_FRAMES_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "frames") + 8;
const OFF_VM_CF_VT_ICS: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics");
const OFF_VM_CF_VT_ICS_LEN: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "vtable_ics") + 8;
const OFF_VM_CF_SP: i32 = @offsetOf(VmInstance, "call_frames") + @offsetOf(call_frames_mod.CallFrameStack, "sp");
const OFF_VT_EXP_TID: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "expected_type_id");
const OFF_VT_EPOCH: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "epoch");
const OFF_VT_FN_IDX: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "resolved_fn_idx");
const OFF_VT_ALT_COUNT: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_count");
const OFF_VT_ALT_TIDS: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_type_ids");
const OFF_VT_ALT_FN_IDXS: i32 = @offsetOf(call_frames_mod.VtableCallSiteIc, "alt_fn_idxs");

const HotHookCheckInfo = struct {
    off: i32,
    null_val: u8,
};

fn probeOptHookLayout(comptime HookT: type, base_off: i32, sample: HookT) HotHookCheckInfo {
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

fn probeHotHookLayout() HotHookCheckInfo {
    const dummy_fn = struct {
        fn d(_: *anyopaque, _: *VmInstance, _: u32, _: ?*gc_mod.GcObject, _: []const TypedVal, _: bool) types.HotDispatchResult {
            return .{};
        }
    }.d;
    return probeOptHookLayout(types.HotDispatchHook, OFF_VM_HOT_HOOK, .{ .ctx = @ptrFromInt(8), .dispatch_fn = &dummy_fn });
}

fn probeHostHookLayout() HotHookCheckInfo {
    const dummy_fn = struct {
        fn d(_: *anyopaque, _: *VmInstance, _: []const u16, _: []const TypedVal) types.HotDispatchResult {
            return .{};
        }
    }.d;
    return probeOptHookLayout(types.HostFnHook, OFF_VM_HOST_HOOK, .{ .ctx = @ptrFromInt(8), .call_fn = &dummy_fn });
}
const OFF_VM_BORROWS_LEN: i32 = @offsetOf(VmInstance, "active_borrows") + @offsetOf(std.ArrayList(?*gc_mod.GcObject), "items") + 8;
const OFF_VM_BVS_LEN: i32 = @offsetOf(VmInstance, "active_byte_views") + @offsetOf(std.ArrayList(rt_mod.TsfgVal), "items") + 8;

const OFF_SCE_HANDLE: i32 = @offsetOf(interp.ScratchCacheEntry, "handle");
const OFF_SCE_EPOCH: i32 = @offsetOf(interp.ScratchCacheEntry, "arena_epoch");
const OFF_SCE_VIEW_PTR: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "ptr");
const OFF_SCE_VIEW_LEN: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "len");
const OFF_SCE_VIEW_KIND: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "elem_kind");
const OFF_SCE_VIEW_MUT: i32 = @offsetOf(interp.ScratchCacheEntry, "view") + @offsetOf(values.ValueArena.FastScratchView, "is_mut");

const OFF_CF_CALLER_MOD: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_mod");
const OFF_CF_CALLER_FUNC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_func");
const OFF_CF_CALLER_FN_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_fn_idx");
const OFF_CF_RETURN_IP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "return_ip");
const OFF_CF_CALL_PC: i32 = @offsetOf(call_frames_mod.VmCallFrame, "call_pc");
const OFF_CF_DST_REG: i32 = @offsetOf(call_frames_mod.VmCallFrame, "dst_reg");
const OFF_CF_CALLER_BASE_SP: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_base_sp");
const OFF_CF_CALLER_SCALARS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_scalars");
const OFF_CF_CALLER_TAGS: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_tags");
const OFF_CF_CALLER_REG_CNT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_reg_count");
const OFF_CF_CALLER_FRAME_IDX: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_frame_idx");
const OFF_CF_CALLER_PURE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_is_pure_scalar");
const OFF_CF_SP_RESTORE: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_sp_restore");
const OFF_CF_BORROW_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_borrow_mark");
const OFF_CF_BV_MARK: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_byte_view_mark");
const OFF_CF_HOT_SLOT: i32 = @offsetOf(call_frames_mod.VmCallFrame, "callee_hot_slot");
const OFF_CF_WAS_OVERLAPPED: i32 = @offsetOf(call_frames_mod.VmCallFrame, "was_overlapped");
const OFF_CF_PUSHED_AF: i32 = @offsetOf(call_frames_mod.VmCallFrame, "pushed_active_frame");
const OFF_CF_STENCIL_RET: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_ret");
const OFF_CF_STENCIL_EPOCH: i32 = @offsetOf(call_frames_mod.VmCallFrame, "caller_stencil_epoch");

const OFF_OBJ_ID: i32 = @offsetOf(gc_mod.GcObject, "id");
const OFF_OBJ_TYPE_ID: i32 = @offsetOf(gc_mod.GcObject, "type_id");
const OFF_OBJ_KIND: i32 = @offsetOf(gc_mod.GcObject, "kind");
const OFF_OBJ_GEN: i32 = @offsetOf(gc_mod.GcObject, "generation");
const OFF_OBJ_AGE: i32 = @offsetOf(gc_mod.GcObject, "age");
const OFF_OBJ_COLOR: i32 = @offsetOf(gc_mod.GcObject, "color");
const OFF_OBJ_IN_REM_SET: i32 = @offsetOf(gc_mod.GcObject, "in_remembered_set");
const OFF_OBJ_ALLOC_MODE: i32 = @offsetOf(gc_mod.GcObject, "alloc_mode");
const OFF_OBJ_DETACHED: i32 = @offsetOf(gc_mod.GcObject, "detached_mask");
const OFF_OBJ_IN_HB_LIST: i32 = @offsetOf(gc_mod.GcObject, "in_heap_backed_list");
const OFF_OBJ_AUX_U32: i32 = @offsetOf(gc_mod.GcObject, "aux_u32");
const OFF_OBJ_AUX_U32_2: i32 = @offsetOf(gc_mod.GcObject, "aux_u32_2");
const OFF_OBJ_AUX_U64: i32 = @offsetOf(gc_mod.GcObject, "aux_u64");
const OFF_OBJ_BYTES_PTR: i32 = @offsetOf(gc_mod.GcObject, "bytes");
const OFF_OBJ_BYTES_LEN: i32 = @offsetOf(gc_mod.GcObject, "bytes") + 8;
const OFF_OBJ_SCALARS_PTR: i32 = @offsetOf(gc_mod.GcObject, "scalars");
const OFF_OBJ_SCALARS_LEN: i32 = @offsetOf(gc_mod.GcObject, "scalars") + 8;
const OFF_OBJ_EDGES_PTR: i32 = @offsetOf(gc_mod.GcObject, "edges");
const OFF_OBJ_EDGES_LEN: i32 = @offsetOf(gc_mod.GcObject, "edges") + 8;
const OFF_OBJ_APPROX_BYTES: i32 = @offsetOf(gc_mod.GcObject, "approx_bytes");
const OFF_OBJ_BLOCK_BYTES: i32 = @offsetOf(gc_mod.GcObject, "block_bytes");
const OFF_OBJ_FWD_PTR: i32 = @offsetOf(gc_mod.GcObject, "forward_ptr");

const OFF_FN_REG_COUNT: i32 = @offsetOf(bc.VerifiedFunction, "reg_count");
const OFF_FN_PARAM_COUNT: i32 = @offsetOf(bc.VerifiedFunction, "param_count");
const OFF_FN_PRE: i32 = @offsetOf(bc.VerifiedFunction, "predecoded");
const OFF_FN_INST8_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "inst8_stream");
const OFF_FN_FUSED_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_stream");
const OFF_FN_AIC_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "array_ics");
const OFF_FN_BLK_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "fused_blocks");
const OFF_FN_MAY_HOLD_REF: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "may_hold_ref");
const OFF_FN_CALL_READY_MASK: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "call_ready_ref_mask");
const OFF_FN_ENTRY_TAGS_PTR: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "entry_tags");
const OFF_FN_PURE_FRAME: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "is_pure_scalar_frame");
const OFF_FN_CAN_ELIDE_AF: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "can_elide_active_frame");
const OFF_FN_VREG_STRIDE: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "vreg_stride");
const OFF_FN_HAS_UNINIT_NONPARAM: i32 = OFF_FN_PRE + @offsetOf(predecode.PredecodedFunction, "has_uninit_nonparam_scalars");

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

inline fn next_pc_u16(next_pc: usize) u16 {
    return @intCast(next_pc);
}

const R_RAX: u8 = 0;
const R_CL_SCRATCH: u8 = 1; // %rcx / %cl
const R_RCX_TMP: u8 = R_CL_SCRATCH;
const R_RDX: u8 = 2;
const R_RBX: u8 = 3; // callee-saved in outer Win64/SysV caller, caller-saved in preserve_none
const R_RSI: u8 = 6;
const R_FS: u8 = 7; // %rdi (param 4)
const R_R8: u8 = 8;
const R_R9: u8 = 9;
const R_R10: u8 = 10;
const R_R11: u8 = 11;
const R_IP: u8 = 12; // %r12 (param 0, cold-exit ip only; needs SIB 0x24 as base)
const R_VALS: u8 = 13; // %r13 (param 1; needs Mod 01 + disp8=0 for disp=0)
const R_TAGS: u8 = 14; // %r14 (param 2)
const R_FUEL: u8 = 15; // %r15 (param 3)

const LOOP_GPR_POOL = [_]u8{ R_RSI, R_RDX, R_CL_SCRATCH, R_R8, R_R9, R_RBX };
const LOOP_XMM_POOL = [_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

const CC_E: u8 = 0x84;
const CC_NE: u8 = 0x85;
const CC_B: u8 = 0x82;
const CC_AE: u8 = 0x83;
const CC_BE: u8 = 0x86;
const CC_A: u8 = 0x87;
const CC_L: u8 = 0x8C;
const CC_GE: u8 = 0x8D;
const CC_LE: u8 = 0x8E;
const CC_G: u8 = 0x8F;

const PinKind = enum(u8) {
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

    fn isGpr(self: PinKind) bool {
        return self == .i32 or self == .u32 or self == .bool_v;
    }
    fn isXmmScalar(self: PinKind) bool {
        return self == .f32 or self == .f64;
    }
    fn isVec(self: PinKind) bool {
        return self == .vec3f or self == .vec4f or self == .quatf;
    }
    fn toValTag(self: PinKind) ValTag {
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

const PinnedGpr = struct {
    bc_reg: u8,
    phys: u8,
    kind: PinKind,
    live_in: bool = false,
    needs_guard: bool = false,
    dirty: bool = false,
};

const PinnedXmm = struct {
    bc_reg: u8,
    phys: u8,
    kind: PinKind,
    v_idx: u8 = NO_REG8,
    live_in: bool = true,
    needs_guard: bool = false,
    dirty: bool = false,
    unwashed: bool = false,
};

const FlushPlan = struct {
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

const ColdTrailerKey = struct {
    bc_pc: u32,
    blk_start: u16,
    blk_cost: u16,
    slot: IslandSlot,
    set_deopt_tgt: bool,
    deopt_tgt_pc: u32,
    flush_plan_idx: u32,
    jump_to_bc_fn: u32,
    jump_to_bc_pc: u32,
};

const ColdExitFixup = struct {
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
};

const BcJumpFixup = struct {
    patch_off: u32, // offset of rel32 inside jmp/jcc
    tgt_fn_idx: u32,
    tgt_pc: u32,
};

const SelfAddrFixup = struct {
    patch_off: u32, // offset of imm64 inside movabsq
    exact_off: u32, // offset inside slab
};

const StencilCodeBuf = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,
    cold_fixups: std.ArrayList(ColdExitFixup) = .empty,
    flush_plans: std.ArrayList(FlushPlan) = .empty,
    bc_fixups: std.ArrayList(BcJumpFixup) = .empty,
    self_fixups: std.ArrayList(SelfAddrFixup) = .empty,
    active_flush_plan_idx: u32 = std.math.maxInt(u32),
    thunk_arr_span_get: u32 = std.math.maxInt(u32),
    thunk_arr_span_set: u32 = std.math.maxInt(u32),
    thunk_call_intra: u32 = std.math.maxInt(u32),
    thunk_ret_intra: u32 = std.math.maxInt(u32),
    fn_table_off: u32 = 0,

    fn deinit(self: *StencilCodeBuf, alloc: std.mem.Allocator) void {
        self.cold_fixups.deinit(alloc);
        self.flush_plans.deinit(alloc);
        self.bc_fixups.deinit(alloc);
        self.self_fixups.deinit(alloc);
    }

    inline fn b(self: *StencilCodeBuf, v: u8) void {
        if (self.pos < self.buf.len) {
            self.buf[self.pos] = v;
        } else {
            self.overflow = true;
        }
        self.pos += 1;
    }

    inline fn i32le(self: *StencilCodeBuf, v: i32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(i32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    inline fn u32le(self: *StencilCodeBuf, v: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 4;
    }

    inline fn u64le(self: *StencilCodeBuf, v: u64) void {
        if (self.pos + 8 <= self.buf.len) {
            std.mem.writeInt(u64, self.buf[self.pos..][0..8], v, .little);
        } else {
            self.overflow = true;
        }
        self.pos += 8;
    }

    inline fn rexOpt(self: *StencilCodeBuf, w: u1, reg: u8, idx: u8, rm: u8, force: bool) void {
        const v: u8 = 0x40 | (@as(u8, w) << 3) | ((reg >> 3) << 2) | ((idx >> 3) << 1) | (rm >> 3);
        if (force or v != 0x40) self.b(v);
    }

    inline fn modrmDisp(self: *StencilCodeBuf, reg: u8, base: u8, disp: i32) void {
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        if (base_lo == 4) {
            // %rsp / %r12 require SIB byte 0x24 (scale=0, index=4 [none], base=4).
            if (disp == 0) {
                self.b((reg_lo << 3) | 4);
                self.b(0x24);
            } else if (disp >= -128 and disp <= 127) {
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.b(@bitCast(@as(i8, @intCast(disp))));
            } else {
                self.b(0x80 | (reg_lo << 3) | 4);
                self.b(0x24);
                self.i32le(disp);
            }
            return;
        }
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 must use Mod 01 + disp8=0x00 (Mod 00 rm=5 is RIP-relative).
                self.b(0x40 | (reg_lo << 3) | base_lo);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | base_lo);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | base_lo);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | base_lo);
            self.i32le(disp);
        }
    }

    inline fn modrmSibDisp(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        std.debug.assert(idx != 4);
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        const sib: u8 = (@as(u8, scale_shift) << 6) | ((idx & 7) << 3) | base_lo;
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 in SIB form must use Mod 01 + disp8=0x00.
                self.b(0x40 | (reg_lo << 3) | 4);
                self.b(sib);
                self.b(0x00);
            } else {
                self.b((reg_lo << 3) | 4);
                self.b(sib);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | 4);
            self.b(sib);
            self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | 4);
            self.b(sib);
            self.i32le(disp);
        }
    }

    inline fn modrmSib(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.modrmSibDisp(reg, base, idx, scale_shift, 0);
    }

    // GPR moves / loads / stores
    fn loadR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    fn storeR64(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(1, src, 0, base, true);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn loadR32(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x8B);
        self.modrmDisp(dst, base, disp);
    }
    fn storeR32(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn storeR16(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, src, 0, base, false);
        self.b(0x89);
        self.modrmDisp(src, base, disp);
    }
    fn loadU8z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmDisp(dst, base, disp);
    }
    fn loadU16z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xB7);
        self.modrmDisp(dst, base, disp);
    }
    fn storeU8(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.rexOpt(0, src, 0, base, src >= 4);
        self.b(0x88);
        self.modrmDisp(src, base, disp);
    }
    fn storeImm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    fn storeImm16(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.b(@truncate(imm));
        self.b(@truncate(imm >> 8));
    }
    fn storeImm32_64(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.i32le(imm);
    }
    fn storeImm32_32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xC7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    fn movImm32z(self: *StencilCodeBuf, dst: u8, imm: u32) void {
        if (imm == 0) {
            self.xorR32R32(dst, dst);
        } else {
            self.rexOpt(0, 0, 0, dst, false);
            self.b(0xB8 | (dst & 7));
            self.u32le(imm);
        }
    }
    fn movImm64(self: *StencilCodeBuf, dst: u8, imm: u64) void {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        self.u64le(imm);
    }
    fn movR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn movR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x89);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn leaR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x8D);
        self.modrmDisp(dst, base, disp);
    }
    fn leaR64Idx(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8D);
        self.modrmSibDisp(dst, base, idx, scale_shift, disp);
    }
    fn cmpMem16Imm(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.b(@truncate(imm));
        self.b(@truncate(imm >> 8));
    }
    fn loadIdxR32(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 2);
    }
    fn loadIdxR64(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, 3);
    }
    fn loadIdxU8z(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmSib(dst, base, idx, 0);
    }
    fn storeIdxR32(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, 2);
    }
    fn storeIdxR64(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(1, src, idx, base, true);
        self.b(0x89);
        self.modrmSib(src, base, idx, 3);
    }
    fn storeIdxU8(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void {
        self.rexOpt(0, src, idx, base, src >= 4);
        self.b(0x88);
        self.modrmSib(src, base, idx, 0);
    }

    // ALU
    fn aluR32Mem(self: *StencilCodeBuf, op_byte: u8, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(op_byte);
        self.modrmDisp(dst, base, disp);
    }
    fn aluR32Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(0, 0, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn aluR64Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        self.rexOpt(1, 0, 0, dst, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.b(0xC0 | (ext << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn addR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x01);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn addR64Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(1, dst, 0, base, true);
        self.b(0x03);
        self.modrmDisp(dst, base, disp);
    }
    fn subR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x29);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn imulR32Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        self.rexOpt(0, dst, 0, base, false);
        self.b(0x0F);
        self.b(0xAF);
        self.modrmDisp(dst, base, disp);
    }
    fn imulR32Imm(self: *StencilCodeBuf, dst: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, dst, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (dst & 7));
            self.i32le(imm);
        }
    }
    fn imulR64Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(1, dst, 0, src, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    fn negR32(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xD8 | (r & 7));
    }
    fn xorR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn xorR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn orR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x09);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn andR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(1, src, 0, dst, true);
        self.b(0x21);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn btR64R64(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(1, bit_r, 0, base_r, true);
        self.b(0x0F);
        self.b(0xA3);
        self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    fn jmpIsland(self: *StencilCodeBuf, slot: IslandSlot) void {
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    fn loadIdxR64Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(1, dst, idx, base, true);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    fn loadIdxR32Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x8B);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    fn loadIdxU8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB6);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    fn loadIdxI8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xBE);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    fn loadIdxU16Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.rexOpt(0, dst, idx, base, false);
        self.b(0x0F);
        self.b(0xB7);
        self.modrmSib(dst, base, idx, scale_shift);
    }
    fn storeIdxR32Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, scale_shift);
    }
    fn storeIdxU16Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, src, idx, base, false);
        self.b(0x89);
        self.modrmSib(src, base, idx, scale_shift);
    }
    fn bswapR32(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0x0F);
        self.b(0xC8 | (r & 7));
    }
    fn rolR16Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.b(0x66);
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xC1);
        self.b(0xC0 | (r & 7));
        self.b(imm);
    }
    fn movsxI8R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, src >= 4);
        self.b(0x0F);
        self.b(0xBE);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn movsxI16R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xBF);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn storeIdxU8Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void {
        self.rexOpt(0, src, idx, base, src >= 4);
        self.b(0x88);
        self.modrmSib(src, base, idx, scale_shift);
    }
    fn andR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.aluR32Imm(4, r, @bitCast(imm));
    }
    fn cmpR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn cmpR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x39);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn cmpR64Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(1, a, 0, base, true);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    fn cmpR32Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void {
        self.rexOpt(0, a, 0, base, false);
        self.b(0x3B);
        self.modrmDisp(a, base, disp);
    }
    fn cmpMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        self.rexOpt(1, 0, 0, base, true);
        if (imm >= -128 and imm <= 127) {
            self.b(0x83);
            self.modrmDisp(7, base, disp);
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x81);
            self.modrmDisp(7, base, disp);
            self.i32le(imm);
        }
    }
    fn cmpMem32Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.u32le(imm);
    }
    fn cmpMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x80);
        self.modrmDisp(7, base, disp);
        self.b(imm);
    }
    fn testR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn testR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x85);
        self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    fn testMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(1, 0, 0, base, true);
        self.b(0xF7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    fn testR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7);
        self.b(0xC0 | (r & 7));
        self.u32le(imm);
    }
    fn testMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xF6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    fn btR32R32(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(0, bit_r, 0, base_r, false);
        self.b(0x0F);
        self.b(0xA3);
        self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    fn shrR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE8 | (r & 7));
        self.b(imm);
    }
    fn shlR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1);
        self.b(0xE0 | (r & 7));
        self.b(imm);
    }
    fn shiftR32Cl(self: *StencilCodeBuf, ext: u8, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xD3);
        self.b(0xC0 | (ext << 3) | (r & 7));
    }
    fn setccR8(self: *StencilCodeBuf, set_cc: u8, dst: u8) void {
        self.rexOpt(0, 0, 0, dst, dst >= 4);
        self.b(0x0F);
        self.b(set_cc);
        self.b(0xC0 | (dst & 7));
    }
    fn cmovccR32R32(self: *StencilCodeBuf, cmov_cc: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(cmov_cc);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn jmpReg(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xFF);
        self.b(0xE0 | (r & 7));
    }
    fn jmpMem64(self: *StencilCodeBuf, base: u8, disp: i32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xFF);
        self.modrmDisp(4, base, disp);
    }
    fn leaRipRel(self: *StencilCodeBuf, dst: u8) u32 {
        self.rexOpt(1, dst, 0, 0, true);
        self.b(0x8D);
        self.b(0x05 | ((dst & 7) << 3));
        const po: u32 = @intCast(self.pos);
        self.i32le(0);
        return po;
    }
    fn jmpRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE9);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    fn callRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE8);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    fn retInsn(self: *StencilCodeBuf) void {
        self.b(0xC3);
    }

    // Full REX-aware SSE2 encoders (zero AVX, zero FMA, x86_64_v2-safe, xmm0..xmm15!)
    fn ssePsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    fn ssePsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x29); // movaps [base+disp], xmm
        self.modrmDisp(xmm, base, disp);
    }
    fn ssePsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn shufPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xC6);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
        self.b(imm);
    }
    fn cmpPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xC2);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
        self.b(imm);
    }
    fn ssePdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn sseSdMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSdIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    fn sseSdStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSdStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    fn sseSdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn ucomisdRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.b(0x66);
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    fn ucomisdMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    fn sseSsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    fn sseSsStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F);
        self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    fn sseSsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(op_byte);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn ucomissRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    fn ucomissMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    fn movqXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn movqGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x7E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn movdXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn movdGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x7E);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn cvtsi2sdR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn cvtsi2sdR64(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn cvtsi2ssR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F);
        self.b(0x2A);
        self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    fn cvtsd2ssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x5A);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn cvtss2sdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x5A);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn cvttss2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F);
        self.b(0x2C);
        self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    fn cvttsd2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F);
        self.b(0x2C);
        self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    fn sqrtsdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x51);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn sqrtssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0x51);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn addR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x01);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn andR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x21);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn orR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x09);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn xorR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31);
        self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    fn imulR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xAF);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn imulR32R32Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, src, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69);
            self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    fn bsrR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F);
        self.b(0xBD);
        self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    fn idivR32(self: *StencilCodeBuf, divisor: u8) void {
        self.rexOpt(0, 0, 0, divisor, false);
        self.b(0xF7);
        self.b(0xF8 | (divisor & 7));
    }
    fn pushR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x50 | (r & 7));
    }
    fn popR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x58 | (r & 7));
    }
    fn canonF64XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomisdRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.movqXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    fn canonF32XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomissRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.movdXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    fn canonVec4XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        // Uses xmm1, xmm2, rax as scratch (xr must NOT be xmm1 or xmm2!).
        std.debug.assert(xr != 1 and xr != 2);
        self.ssePsRR(0x28, 1, xr); // movaps xmm1, xr
        self.cmpPsRR(1, xr, 0); // cmpps xmm1, xr, 0 (EQ -> all-1s if ordered)
        self.ssePsRR(0x54, xr, 1); // andps xr, xmm1
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.movdXmmFromGpr(2, R_RAX);
        self.shufPsRR(2, 2, 0x00);
        self.ssePsRR(0x55, 1, 2); // andnps xmm1, xmm2
        self.ssePsRR(0x56, xr, 1); // orps xr, xmm1
    }
    fn emitFlushPlan(self: *StencilCodeBuf, plan: *const FlushPlan) void {
        // Flush all dirty pinned scalar GPRs back to [r13 + reg*8].
        var gi: usize = 0;
        while (gi < plan.gpr_len) : (gi += 1) {
            const g = plan.gprs[gi];
            if ((plan.dirty_gpr_mask & (@as(u16, 1) << @intCast(g.phys))) != 0) {
                self.storeR64(R_VALS, @as(i32, g.bc_reg) * 8, g.phys);
            }
        }
        // Check if any dirty vec/vreg needs fs.vregs pointer in %rax or %r10.
        var need_vregs = false;
        var xi: usize = 0;
        while (xi < plan.xmm_len) : (xi += 1) {
            const x = plan.xmms[xi];
            if (x.kind.isVec() and (plan.dirty_xmm_mask & (@as(u16, 1) << @intCast(x.phys))) != 0) {
                need_vregs = true;
                break;
            }
        }
        if (plan.dirty_vreg_len > 0 or plan.pack_len > 0) need_vregs = true;
        // Flush all dirty pinned scalar XMMs first (with lazy +qNaN canonicalization!).
        xi = 0;
        while (xi < plan.xmm_len) : (xi += 1) {
            const x = plan.xmms[xi];
            const bit = @as(u16, 1) << @intCast(x.phys);
            if ((plan.dirty_xmm_mask & bit) == 0) continue;
            const unwashed = (plan.xmm_unwashed_nan_mask & bit) != 0;
            if (x.kind == .f64) {
                if (unwashed) self.canonF64XmmInPlace(x.phys);
                self.sseSdStore(R_VALS, @as(i32, x.bc_reg) * 8, x.phys);
            } else if (x.kind == .f32) {
                if (unwashed) self.canonF32XmmInPlace(x.phys);
                self.movdGprFromXmm(R_RAX, x.phys);
                self.storeR64(R_VALS, @as(i32, x.bc_reg) * 8, R_RAX);
            }
        }
        if (need_vregs) {
            // Load fs.vregs into %r11 (preserving %r10 in case cold path doesn't care; cold exits clobber r10/r11 freely).
            const vr = if (plan.has_vregs_base_r10) R_R10 else R_R11;
            if (!plan.has_vregs_base_r10) self.loadR64(vr, R_FS, OFF_FS_VREGS);
            // Wash any non-pinned dirty vregs written inside the loop without per-op canon.
            var vi: usize = 0;
            while (vi < plan.dirty_vreg_len) : (vi += 1) {
                const vslot = plan.dirty_vregs[vi];
                if (vslot == NO_REG8) continue;
                self.ssePsMem(0x28, 0, vr, @as(i32, vslot) * 16);
                self.canonVec4XmmInPlace(0);
                self.ssePsStore(vr, @as(i32, vslot) * 16, 0);
            }
            // Write deferred inline vreg handles back to vals[] / tags[] on loop exit.
            if (plan.pack_len > 0) {
                self.loadR64(R_R9, R_FS, OFF_FS_CUR_VREG_BASE);
                var pi: usize = 0;
                while (pi < plan.pack_len) : (pi += 1) {
                    const pbc = plan.pack_bc[pi];
                    if (pbc == NO_REG8) continue;
                    self.movR64R64(R_RAX, R_R9);
                    if (plan.pack_vidx[pi] != 0) self.aluR64Imm(0, R_RAX, plan.pack_vidx[pi]);
                    self.b(0x48);
                    self.b(0x0F);
                    self.b(0xBA);
                    self.b(0xE8);
                    self.b(63); // btsq $63, %rax
                    self.storeR64(R_VALS, @as(i32, pbc) * 8, R_RAX);
                    self.storeImm8(R_TAGS, @intCast(pbc), plan.pack_tag[pi]);
                }
            }
            // Flush pinned wide vectors back to vregs[v_idx*16] + vals[bc_reg] + tags[bc_reg].
            xi = 0;
            while (xi < plan.xmm_len) : (xi += 1) {
                const x = plan.xmms[xi];
                const bit = @as(u16, 1) << @intCast(x.phys);
                if (!x.kind.isVec() or (plan.dirty_xmm_mask & bit) == 0) continue;
                if ((plan.xmm_unwashed_nan_mask & bit) != 0) self.canonVec4XmmInPlace(x.phys);
                self.ssePsStore(vr, @as(i32, x.v_idx) * 16, x.phys);
                if (x.kind == .vec3f) {
                    self.storeImm32_32(vr, @as(i32, x.v_idx) * 16 + 12, 0);
                }
                self.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                if (x.v_idx != 0) self.aluR64Imm(0, R_RAX, x.v_idx);
                // btsq $63, %rax (sets VREG_INLINE_BIT with zero scratch register clobber!)
                self.b(0x48);
                self.b(0x0F);
                self.b(0xBA);
                self.b(0xE8);
                self.b(63);
                self.storeR64(R_VALS, @as(i32, x.bc_reg) * 8, R_RAX);
                self.storeImm8(R_TAGS, @intCast(x.bc_reg), @intFromEnum(x.kind.toValTag()));
            }
        }
    }
    fn canonF64Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF64XmmInPlace(0);
        self.sseSdStore(R_VALS, dst_disp, 0);
    }
    fn canonF32Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF32XmmInPlace(0);
        self.movdGprFromXmm(R_RAX, 0);
        self.storeR64(R_VALS, dst_disp, R_RAX);
    }
    fn emitSseArithStepF64(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdMem(opb, xmm, R_VALS, disp);
    }
    fn emitSseArithStepF32(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsMem(opb, xmm, R_VALS, disp);
    }
    fn emitSseArithStepF64RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdRR(opb, dst, src);
    }
    fn emitSseArithStepF32RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsRR(opb, dst, src);
    }
    fn emitMovImm64SelfFixup(self: *StencilCodeBuf, alloc: std.mem.Allocator, dst: u8) !usize {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        const po: u32 = @intCast(self.pos);
        self.u64le(0);
        try self.self_fixups.append(alloc, .{ .patch_off = po, .exact_off = 0 });
        return self.self_fixups.items.len - 1;
    }
    fn canonF64RaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movq %rax, %xmm0; ucomisd %xmm0, %xmm0; jnp +10; movabsq $CANON_NAN_F64, %rax
        self.b(0x66);
        self.b(0x48);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x66);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x0A);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.storeIdxR64(base, idx, R_RAX);
    }
    fn canonF32EaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movd %eax, %xmm0; ucomiss %xmm0, %xmm0; jnp +5; movl $CANON_NAN_F32, %eax
        self.b(0x66);
        self.b(0x0F);
        self.b(0x6E);
        self.b(0xC0);
        self.b(0x0F);
        self.b(0x2E);
        self.b(0xC0);
        self.b(0x7B);
        self.b(0x05);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.storeIdxR32(base, idx, R_RAX);
    }

    fn emitLeafThunks(self: *StencilCodeBuf) void {
        // Pure-leaf shared thunks (zero island exits, zero RSP drift, 100% Win64 SEH leaf-safe).
        // Never touch %rsi/%rdx/%rcx/%r8/%r9/%rbx or %xmm2..%xmm15!
        //
        // 1. thunk_arr_span_get:
        //    In:  %r10 = container_raw, %rax = container_tag (7=array, 8=span), %r11d = idx (u32)
        //    Out: %r11d = 0 (hit: %rax = val_raw, %r10d = val_tag) | 1 (miss/OOB)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_arr_span_get = @intCast(self.pos);
        self.movR32R32(R_R11, R_R11); // zero-ext idx to 64-bit
        self.movqXmmFromGpr(0, R_R11); // xmm0 = idx
        self.testR64R64(R_R10, R_R10);
        const g_m1 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m2 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const g_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const g_m3 = self.jccRel32(CC_NE);
        // Span<T> / ReadSpan<T>
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const g_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
        const g_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
        const g_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, OFF_OBJ_SCALARS_PTR);
        self.testMem64Imm32(R_R11, 8, 1); // live bit
        const g_m7 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, 0); // start | (len << 32)
        self.movR32R32(R_R11, R_RAX); // start (zero-ext)
        self.movqXmmFromGpr(1, R_R11); // xmm1 = start
        self.shrR64Imm8(R_RAX, 32); // len (zero-ext)
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const g_m8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m10 = self.jccRel32(CC_NE);
        // Check idx < len
        self.movqGprFromXmm(R_R11, 0);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m11 = self.jccRel32(CC_AE);
        // Check start + len <= arr.aux_u32
        self.movqGprFromXmm(R_R11, 1);
        self.addR64R64(R_RAX, R_R11);
        self.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const g_m12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11
        self.movqGprFromXmm(R_R11, 1);
        self.movqGprFromXmm(R_RAX, 0);
        self.addR64R64(R_R11, R_RAX);
        const g_have_arr = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(g_is_arr);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m13 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m14 = self.jccRel32(CC_AE);
        // Have validated (%r10 = arr, %r11 = eff_idx)
        self.patchRel32Here(g_have_arr);
        self.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
        self.aluR64Imm(7, R_RAX, 6); // i32
        const gk_i32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 7); // u32
        const gk_u32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 11); // f64
        const gk_f64 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 8); // f32
        const gk_f32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 1); // u8
        const gk_u8 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 3); // bool
        const gk_bool = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 12); // packed_ref
        const g_m15 = self.jccRel32(CC_NE);
        // packed_ref
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.ref));
        self.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
        self.testR64R64(R_RAX, R_RAX);
        self.cmovccR32R32(0x44, R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // i32
        self.patchRel32Here(gk_i32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.i32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(gk_u32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(gk_f32);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(gk_f64);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f64));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u8 -> u32
        self.patchRel32Here(gk_u8);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxU8z(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(gk_bool);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.loadIdxU8z(R_R11, R_R10, R_R11);
        self.xorR32R32(R_RAX, R_RAX);
        self.testR32R32(R_R11, R_R11);
        self.setccR8(0x95, R_RAX);
        self.movImm32z(R_R10, @intFromEnum(ValTag.bool));
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ g_m1, g_m2, g_m3, g_m4, g_m5, g_m6, g_m7, g_m8, g_m9, g_m10, g_m11, g_m12, g_m13, g_m14, g_m15 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);

        // 2. thunk_arr_span_set:
        //    In:  %r10 = container_raw, %rax = val_raw,
        //         %r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
        //    Out: %r11d = 0 (hit) | 1 (miss/OOB/type-mismatch/frozen)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_arr_span_set = @intCast(self.pos);
        self.movqXmmFromGpr(1, R_R11); // xmm1 = packed (idx | val_tag<<32 | c_tag<<40)
        self.testR64R64(R_R10, R_R10);
        const s_m1 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const s_m2 = self.jccRel32(CC_NE);
        self.movqXmmFromGpr(0, R_RAX); // xmm0 = val_raw
        // Extract container_tag -> %rax
        self.movR64R64(R_RAX, R_R11);
        self.shrR64Imm8(R_RAX, 40);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const s_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const s_m3 = self.jccRel32(CC_NE);
        // Span<T> (must be live AND mutable; do NOT require backing aux_u32_2 == 0)
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const s_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
        const s_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
        const s_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, OFF_OBJ_SCALARS_PTR);
        self.loadR64(R_RAX, R_R11, 8);
        self.andR32Imm32(R_RAX, 3);
        self.aluR32Imm(7, R_RAX, 3); // live && mutable
        const s_m7 = self.jccRel32(CC_NE);
        // Save %r9 (may hold pinned loop GPR) in LoopFrameState — zero RSP drift!
        self.storeR64(R_FS, OFF_FS_STENCIL_SAVE_R9, R_R9);
        self.loadR64(R_R9, R_R11, 0); // start | (len << 32)
        self.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const s_sm8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
        const s_sm9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const s_sm10 = self.jccRel32(CC_NE);
        // Check idx < len
        self.movR64R64(R_RAX, R_R9);
        self.shrR64Imm8(R_RAX, 32); // len
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); // idx
        self.cmpR64R64(R_R11, R_RAX);
        const s_sm11 = self.jccRel32(CC_AE);
        // Check start + len <= arr.aux_u32
        self.movR32R32(R_R9, R_R9); // start (zero-ext)
        self.addR64R64(R_RAX, R_R9); // start + len
        self.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const s_sm12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11, restore %r9
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11);
        self.addR64R64(R_R11, R_R9);
        self.loadR64(R_R9, R_FS, OFF_FS_STENCIL_SAVE_R9);
        const s_have_arr = self.jmpRel32();
        inline for (.{ s_sm8, s_sm9, s_sm10, s_sm11, s_sm12 }) |sm| {
            self.patchRel32Here(sm);
        }
        self.loadR64(R_R9, R_FS, OFF_FS_STENCIL_SAVE_R9);
        const s_sm_out = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(s_is_arr);
        self.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const s_m13 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
        const s_m14 = self.jccRel32(CC_NE);
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); // idx
        self.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const s_m15 = self.jccRel32(CC_AE);
        // Have (%r10 = arr, %r11 = eff_idx, xmm0 = val_raw, xmm1 = packed val_tag<<32)
        self.patchRel32Here(s_have_arr);
        self.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
        self.aluR64Imm(7, R_RAX, 6);
        const sk_i32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 7);
        const sk_u32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 11);
        const sk_f64 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 8);
        const sk_f32 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 1);
        const sk_u8 = self.jccRel32(CC_E);
        self.aluR64Imm(7, R_RAX, 3);
        const sk_bool = self.jccRel32(CC_E);
        const s_m16 = self.jmpRel32();
        // i32
        self.patchRel32Here(sk_i32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mi = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(sk_u32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_mu = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(sk_f64);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
        const s_mf64 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF64RaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(sk_f32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
        const s_mf32 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF32EaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // u8 (accepts u32 or i32? Match runtime `valToByte`: truncate u32/i32!)
        self.patchRel32Here(sk_u8);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_u8_ok = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mu8 = self.jccRel32(CC_NE);
        self.patchRel32Here(s_u8_ok);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxU8(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(sk_bool);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32);
        self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.bool));
        const s_mb = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.testR64R64(R_RAX, R_RAX);
        self.setccR8(0x95, R_RAX);
        self.andR32Imm32(R_RAX, 1);
        self.storeIdxU8(R_R10, R_R11, R_RAX);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ s_m1, s_m2, s_m3, s_m4, s_m5, s_m6, s_m7, s_sm_out, s_m13, s_m14, s_m15, s_m16, s_mi, s_mu, s_mf64, s_mf32, s_mu8, s_mb }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, OFF_FS_STENCIL_RET);
    }

    fn emitCallRetThunks(self: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64, hook_info: HotHookCheckInfo) !void {
        // Reserve 4-byte-per-function entry offset table inside slab (patched after Phase 1).
        while ((self.pos & 15) != 0) self.b(0x90);
        self.fn_table_off = @intCast(self.pos);
        const tbl_bytes = mod.functions.len * 4;
        var bi: usize = 0;
        while (bi < tbl_bytes) : (bi += 1) self.b(0xFF);

        // ------------------------------------------------------------------
        // thunk_call_intra (entered via `jmp` from stencilEmitInst; %rsi..%rbx free!)
        //   Caller pre-filled: fs.callee_idx, fs.arg_base, fs.argc, fs.dst,
        //                      fs.blk_start, fs.blk_cost
        //   Regs in: %r8d = call_pc, %r9 = caller_ret_addr
        //   Handles BOTH pure-scalar AND ref/OOP/vtable-IC intra-module calls!
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_call_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, OFF_FS_VREGS_EVER_ACTIVE, 0);
        const c_m1 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const c_m2 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, @intFromPtr(mod));
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
        const c_m3 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, epoch);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
        const c_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
        const c_m5 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.cmpR32Mem(R_RAX, R_FS, OFF_FS_DEPTH_LIMIT);
        const c_m6 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES_LEN);
        const c_m7 = self.jccRel32(CC_AE);

        // Lookup slab entry offset: fn_table[callee_idx]
        self.loadR32(R_RDX, R_FS, OFF_FS_CALLEE_IDX);
        self.aluR32Imm(7, R_RDX, @intCast(mod.functions.len));
        const c_m8 = self.jccRel32(CC_AE);
        const tbl_fix = try self.emitMovImm64SelfFixup(alloc, R_RSI);
        self.self_fixups.items[tbl_fix].exact_off = self.fn_table_off;
        self.loadIdxR32Scale(R_RBX, R_RSI, R_RDX, 2); // %ebx = callee_entry_off
        self.aluR32Imm(7, R_RBX, -1);
        const c_m9 = self.jccRel32(CC_E);

        // %rsi = &mod.functions[callee_idx]
        self.movR64R64(R_RAX, R_RDX);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(bc.VerifiedFunction));
        self.movImm64(R_RSI, @intFromPtr(mod.functions.ptr));
        self.addR64R64(R_RSI, R_RAX);

        // Require vreg_stride == 0, has_uninit_nonparam_scalars == 0, argc == param_count
        self.cmpMem16Imm(R_RSI, OFF_FN_VREG_STRIDE, 0);
        const c_m10 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_RSI, OFF_FN_HAS_UNINIT_NONPARAM, 0);
        const c_m11 = self.jccRel32(CC_NE);
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.loadU16z(R_RAX, R_RSI, OFF_FN_PARAM_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_RAX);
        const c_m12 = self.jccRel32(CC_NE);

        // Check budget: fs.phys_ops + fs.blk_cost + callee_blocks[0].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_RSI, OFF_FN_BLK_PTR);
        self.loadU16z(R_RAX, R_RAX, @offsetOf(BlockMeta, "phys_cost"));
        self.loadR64(R_R11, R_FS, OFF_FS_BLK_COST);
        self.addR64R64(R_RAX, R_R11);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        const c_m13 = self.jccRel32(CC_A);

        // Check reg_file.sp + aligned_rc <= reg_file.scalars.len
        self.loadU16z(R_RAX, R_RSI, OFF_FN_REG_COUNT);
        self.aluR32Imm(0, R_RAX, 1);
        self.andR32Imm32(R_RAX, 0xFFFF_FFFE); // aligned_rc
        self.loadR64(R_R11, R_R10, OFF_VM_REG_SP); // callee_base_sp
        self.addR64R64(R_RAX, R_R11); // new_sp
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_LEN);
        const c_m14 = self.jccRel32(CC_A);

        // Check ActiveRegFrame capacity if not elidable pure frame
        // xmm0 = callee_base_sp, xmm1 = new_sp
        self.movqXmmFromGpr(0, R_R11);
        self.movqXmmFromGpr(1, R_RAX);
        self.loadU8z(R_RAX, R_RSI, OFF_FN_PURE_FRAME);
        self.testR32R32(R_RAX, R_RAX);
        const c_chk_af = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, OFF_FN_CAN_ELIDE_AF);
        self.testR32R32(R_RAX, R_RAX);
        const c_chk_af2 = self.jccRel32(CC_E);
        self.movImm64(R_RAX, epoch);
        self.aluR64Imm(7, R_RAX, 1);
        const c_af_ok = self.jccRel32(CC_E);
        self.patchRel32Here(c_chk_af);
        self.patchRel32Here(c_chk_af2);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_REG_FRAMES_CAP);
        const c_m15 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_af_ok);

        // Compute c_vals (%xmm2) and c_tags (%xmm3) and verify arg refs fit in call_ready_ref_mask.masks[0]!
        self.movR64R64(R_RAX, R_R11);
        self.shlR64Imm8(R_RAX, 3);
        self.addR64Mem(R_RAX, R_R10, OFF_VM_REG_SCALARS_PTR); // c_vals
        self.movqXmmFromGpr(2, R_RAX);
        self.addR64Mem(R_R11, R_R10, OFF_VM_REG_TAGS_PTR); // c_tags
        self.movqXmmFromGpr(3, R_R11);
        // Save %r8 (call_pc) & %r9 (ret_addr) inside xmm0/xmm1 high? Use stack? No, save %r8/%r9 in fs? No, keep %r8/%r9 untouched:
        // Copy loop uses %rax (val/tmp), %rcx (k), %r11 (src_off -> dst), %r10 (vm).
        self.loadU16z(R_R11, R_FS, OFF_FS_ARG_BASE);
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_args_done = self.jccRel32(CC_E);
        // Check pure callee rejects any non-null managed ref arg; non-pure requires bit in call_ready_ref_mask.masks[0]
        const c_arg_loop = @as(u32, @intCast(self.pos));
        self.aluR32Imm(5, R_RCX_TMP, 1); // k = argc-1 .. 0
        self.movR64R64(R_RAX, R_R11);
        self.addR64R64(R_RAX, R_RCX_TMP); // arg_base + k
        // Load tag -> %r10d temporarily? Reload vm after loop!
        self.loadIdxU8Scale(R_R10, R_TAGS, R_RAX, 0);
        // Store tag to c_tags[k]
        self.movqGprFromXmm(R_RAX, 3);
        self.storeIdxU8Scale(R_RAX, R_RCX_TMP, 0, R_R10);
        // Load val -> %rax
        self.movR64R64(R_RAX, R_R11);
        self.addR64R64(R_RAX, R_RCX_TMP);
        self.loadIdxR64Scale(R_RAX, R_VALS, R_RAX, 3);
        // Store val to c_vals[k]
        self.movqGprFromXmm(R_R10, 2);
        self.storeIdxR64(R_R10, R_RCX_TMP, R_RAX);
        // Check if managed ref & non-null
        self.testR64R64(R_RAX, R_RAX);
        const c_arg_next1 = self.jccRel32(CC_E);
        self.movqGprFromXmm(R_R10, 3);
        self.loadIdxU8Scale(R_R10, R_R10, R_RCX_TMP, 0); // tag
        self.aluR32Imm(7, R_R10, 15);
        const c_arg_next2 = self.jccRel32(CC_A);
        self.movImm32z(R_RAX, 0xC3E0);
        self.btR32R32(R_RAX, R_R10);
        const c_arg_next3 = self.jccRel32(CC_AE); // not ref
        // Non-null managed ref at arg k: reject pure callee, or k >= 64, or bit k unset in call_ready_ref_mask.masks[0]
        self.cmpMem8Imm8(R_RSI, OFF_FN_PURE_FRAME, 0);
        const c_m16 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RCX_TMP, 64);
        const c_m17 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_RSI, OFF_FN_CALL_READY_MASK);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const c_m18 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_arg_next1);
        self.patchRel32Here(c_arg_next2);
        self.patchRel32Here(c_arg_next3);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_back = self.jccRel32(CC_NE);
        {
            const rel: i64 = @as(i64, c_arg_loop) - (@as(i64, c_back) + 4);
            std.mem.writeInt(i32, self.buf[c_back..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_args_done);

        // Reload %r10 = vm (all checks passed -> COMMIT!)
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.movqGprFromXmm(R_RAX, 1); // new_sp
        self.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
        // fs.phys_ops += fs.blk_cost
        self.loadR64(R_RAX, R_FS, OFF_FS_BLK_COST);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);

        // Seed c_tags[argc .. callee.reg_count - 1] from callee.entry_tags (8 B qwords, byte tail).
        self.loadU16z(R_RCX_TMP, R_FS, OFF_FS_ARGC);
        self.loadU16z(R_R11, R_RSI, OFF_FN_REG_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tags_done = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_RSI, OFF_FN_ENTRY_TAGS_PTR); // src tags
        self.movqGprFromXmm(R_RDX, 3); // dst c_tags
        // Qword loop while (rcx + 8 <= r11)
        const c_tq_chk = @as(u32, @intCast(self.pos));
        self.leaR64(R_R10, R_RCX_TMP, 8);
        self.cmpR32R32(R_R10, R_R11);
        const c_tq_done = self.jccRel32(CC_A);
        self.loadIdxR64Scale(R_R10, R_RAX, R_RCX_TMP, 0);
        self.rexOpt(1, R_R10, R_RCX_TMP, R_RDX, true);
        self.b(0x89);
        self.modrmSib(R_R10, R_RDX, R_RCX_TMP, 0); // movq %r10, (%rdx, %rcx, 1)
        self.aluR32Imm(0, R_RCX_TMP, 8);
        const c_tq_back = self.jmpRel32();
        {
            const rel: i64 = @as(i64, c_tq_chk) - (@as(i64, c_tq_back) + 4);
            std.mem.writeInt(i32, self.buf[c_tq_back..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_tq_done);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tbyte_skip = self.jccRel32(CC_AE);
        const c_tag_loop = @as(u32, @intCast(self.pos));
        self.loadIdxU8Scale(R_R10, R_RAX, R_RCX_TMP, 0);
        self.storeIdxU8Scale(R_RDX, R_RCX_TMP, 0, R_R10);
        self.aluR32Imm(0, R_RCX_TMP, 1);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tback = self.jccRel32(CC_B);
        {
            const rel: i64 = @as(i64, c_tag_loop) - (@as(i64, c_tback) + 4);
            std.mem.writeInt(i32, self.buf[c_tback..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_tbyte_skip);
        self.patchRel32Here(c_tags_done);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);

        // Populate VmCallFrame at frames[cf_sp]
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VmCallFrame));
        self.addR64Mem(R_RAX, R_R10, OFF_VM_CF_FRAMES);
        self.movqGprFromXmm(R_R11, 0);
        self.storeR64(R_RAX, OFF_CF_SP_RESTORE, R_R11);
        self.storeImm8(R_RAX, OFF_CF_WAS_OVERLAPPED, 0);
        self.movImm64(R_R11, @intFromPtr(mod));
        self.storeR64(R_RAX, OFF_CF_CALLER_MOD, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_FUNC);
        self.storeR64(R_RAX, OFF_CF_CALLER_FUNC, R_R11);
        self.loadR32(R_R11, R_FS, OFF_FS_CUR_FN_IDX);
        self.storeR32(R_RAX, OFF_CF_CALLER_FN_IDX, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_RCX_TMP, R_R8);
        self.leaR64Idx(R_R11, R_R11, R_RCX_TMP, 3, 8); // return_ip = ops_base + (call_pc + 1) * 8
        self.storeR64(R_RAX, OFF_CF_RETURN_IP, R_R11);
        self.storeR32(R_RAX, OFF_CF_CALL_PC, R_R8);
        self.loadU16z(R_R11, R_FS, OFF_FS_DST);
        self.storeR16(R_RAX, OFF_CF_DST_REG, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_BASE_SP);
        self.storeR64(R_RAX, OFF_CF_CALLER_BASE_SP, R_R11);
        self.storeR64(R_RAX, OFF_CF_CALLER_SCALARS, R_VALS);
        self.storeR64(R_RAX, OFF_CF_CALLER_TAGS, R_TAGS);
        self.loadU16z(R_R11, R_FS, OFF_FS_CUR_REG_COUNT);
        self.storeR16(R_RAX, OFF_CF_CALLER_REG_CNT, R_R11);
        self.loadR64(R_R11, R_FS, OFF_FS_CUR_FRAME_IDX);
        self.storeR64(R_RAX, OFF_CF_CALLER_FRAME_IDX, R_R11);
        self.loadU8z(R_R11, R_FS, OFF_FS_CUR_PURE);
        self.storeU8(R_RAX, OFF_CF_CALLER_PURE, R_R11);
        self.loadR64(R_R11, R_R10, OFF_VM_BORROWS_LEN);
        self.storeR64(R_RAX, OFF_CF_BORROW_MARK, R_R11);
        self.loadR64(R_R11, R_R10, OFF_VM_BVS_LEN);
        self.storeR64(R_RAX, OFF_CF_BV_MARK, R_R11);
        self.storeImm32_32(R_RAX, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
        self.storeR64(R_RAX, OFF_CF_STENCIL_RET, R_R9);
        self.movImm64(R_R11, epoch);
        self.storeR64(R_RAX, OFF_CF_STENCIL_EPOCH, R_R11);

        // Push ActiveRegFrame iff not elidable pure frame
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_PURE_FRAME);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af1 = self.jccRel32(CC_E);
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_CAN_ELIDE_AF);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af2 = self.jccRel32(CC_E);
        self.movImm64(R_R11, epoch);
        self.aluR64Imm(7, R_R11, 1);
        const c_push_af3 = self.jccRel32(CC_NE);
        // Elided pure frame!
        self.storeImm8(R_RAX, OFF_CF_PUSHED_AF, 0);
        self.storeImm32_64(R_FS, OFF_FS_CUR_FRAME_IDX, -1);
        self.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
        self.leaR64(R_R11, R_RSI, OFF_FN_MAY_HOLD_REF);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_R11);
        const c_af_done = self.jmpRel32();
        // Push ActiveRegFrame (inline_mask_idx = 0xFFFF)
        self.patchRel32Here(c_push_af1);
        self.patchRel32Here(c_push_af2);
        self.patchRel32Here(c_push_af3);
        self.storeImm8(R_RAX, OFF_CF_PUSHED_AF, 1);
        self.loadR64(R_RDX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.storeR64(R_FS, OFF_FS_CUR_FRAME_IDX, R_RDX);
        self.leaR64(R_R11, R_RDX, 1);
        self.storeR64(R_R10, OFF_VM_REG_FRAMES_LEN, R_R11);
        self.imulR64Imm(R_RDX, R_RDX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RDX, R_R10, OFF_VM_REG_FRAMES_PTR);
        self.movqGprFromXmm(R_R11, 0); // callee_base_sp
        self.storeR64(R_RDX, OFF_AF_BASE, R_R11);
        self.loadU8z(R_RCX_TMP, R_RSI, OFF_FN_PURE_FRAME);
        self.storeU8(R_RDX, OFF_AF_PURE, R_RCX_TMP);
        self.storeU8(R_FS, OFF_FS_CUR_PURE, R_RCX_TMP);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_af_p = self.jccRel32(CC_NE);
        self.leaR64(R_R11, R_RSI, OFF_FN_CALL_READY_MASK);
        const c_af_m = self.jmpRel32();
        self.patchRel32Here(c_af_p);
        self.leaR64(R_R11, R_RSI, OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(c_af_m);
        self.storeR64(R_RDX, OFF_AF_MASK, R_R11);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.storeR64(R_RDX, OFF_AF_OVERFLOW, R_R11);
        self.storeImm8(R_RDX, OFF_AF_IS_OVERFLOW, 0);
        self.storeR64(R_RDX, OFF_AF_VREG_BASE, R_R11);
        self.storeR16(R_RDX, OFF_AF_VREG_STRIDE, R_R11);
        self.loadU16z(R_R11, R_RSI, OFF_FN_REG_COUNT);
        self.storeR16(R_RDX, OFF_AF_REG_COUNT, R_R11);
        self.storeImm16(R_RDX, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        self.patchRel32Here(c_af_done);

        // Increment cf_sp & depth
        self.loadR64(R_RAX, R_R10, OFF_VM_CF_SP);
        self.aluR64Imm(0, R_RAX, 1);
        self.storeR64(R_R10, OFF_VM_CF_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.aluR32Imm(0, R_RAX, 1);
        self.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 and fs metadata to callee!
        self.movqGprFromXmm(R_VALS, 2);
        self.movqGprFromXmm(R_TAGS, 3);
        self.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
        self.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_RAX);
        self.loadR32(R_RDX, R_FS, OFF_FS_CALLEE_IDX);
        self.cmpR32Mem(R_RDX, R_FS, OFF_FS_CUR_FN_IDX);
        const c_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, OFF_FS_CUR_FN_IDX, R_RDX);
        self.storeR64(R_FS, OFF_FS_CUR_FUNC, R_RSI);
        self.loadU16z(R_RAX, R_RSI, OFF_FN_REG_COUNT);
        self.storeR16(R_FS, OFF_FS_CUR_REG_COUNT, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_INST8_PTR);
        self.storeR64(R_FS, OFF_FS_OPS_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_FUSED_PTR);
        self.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_AIC_PTR);
        self.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_RAX);
        self.loadR64(R_RAX, R_RSI, OFF_FN_BLK_PTR);
        self.storeR64(R_FS, OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(c_same_fn);

        // Jump straight to slab_base + callee_entry_off!
        const base_fix = try self.emitMovImm64SelfFixup(alloc, R_RAX);
        self.self_fixups.items[base_fix].exact_off = 0;
        self.movR32R32(R_RBX, R_RBX);
        self.addR64R64(R_RAX, R_RBX);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.call_push
        inline for (.{ c_m1, c_m2, c_m3, c_m4, c_m5, c_m6, c_m7, c_m8, c_m9, c_m10, c_m11, c_m12, c_m13, c_m14, c_m15, c_m16, c_m17, c_m18 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm64(R_RAX, @intFromPtr(mod));
        self.storeR64(R_FS, OFF_FS_CALLEE_MOD, R_RAX);
        self.storeImm32_32(R_FS, OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
        self.storeImm8(R_FS, OFF_FS_OVERLAP, 0);
        self.storeImm8(R_FS, OFF_FS_PREPEND_ENV, 0);
        self.storeImm32_64(R_FS, OFF_FS_ENV_OBJ, 0);
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_R8, R_R8);
        self.leaR64Idx(R_IP, R_IP, R_R8, 3, 0);
        self.jmpIsland(.call_push);

        // ------------------------------------------------------------------
        // thunk_ret_intra (entered via `jmp` from Op.ret; handles scalar & ref/OOP frames!)
        //   Caller pre-filled: fs.ret_raw, fs.ret_tag, fs.phys_ops (+= bc_cost),
        //                      fs.blk_start, fs.blk_cost
        //   Reg in: %edx = ret_pc
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_ret_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, OFF_FS_VREGS_EVER_ACTIVE, 0);
        const r_mv = self.jccRel32(CC_NE);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
        const r_m0 = self.jccRel32(CC_AE);
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
        self.cmpR64Mem(R_R9, R_FS, OFF_FS_ENTRY_CF_SP);
        const r_m1 = self.jccRel32(CC_BE);
        self.aluR64Imm(5, R_R9, 1); // next_sp
        self.imulR64Imm(R_RAX, R_R9, @sizeOf(call_frames_mod.VmCallFrame));
        self.loadR64(R_R11, R_R10, OFF_VM_CF_FRAMES);
        self.addR64R64(R_R11, R_RAX); // %r11 = &cf
        self.cmpMem8Imm8(R_R11, OFF_CF_WAS_OVERLAPPED, 0);
        const r_m2 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R11, OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
        const r_m3 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
        self.testR64R64(R_RAX, R_RAX);
        const r_m4 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
        const r_m5 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const r_m6 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_MOD);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
        const r_m7 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_BV_MARK);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_BVS_LEN);
        const r_m8 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, OFF_CF_BORROW_MARK);
        self.cmpR64Mem(R_RAX, R_R10, OFF_VM_BORROWS_LEN);
        const r_m9 = self.jccRel32(CC_NE);

        // If pushed_active_frame != 0, require top ActiveRegFrame.inline_mask_idx == 0xFFFF
        self.cmpMem8Imm8(R_R11, OFF_CF_PUSHED_AF, 0);
        const r_no_pop_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.aluR64Imm(5, R_RAX, 1);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RAX, R_R10, OFF_VM_REG_FRAMES_PTR);
        self.cmpMem16Imm(R_RAX, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m10 = self.jccRel32(CC_NE);
        self.patchRel32Here(r_no_pop_af);

        // Check caller ActiveRegFrame (if caller_frame_idx != -1) has inline_mask_idx == 0xFFFF
        self.loadR64(R_RSI, R_R11, OFF_CF_CALLER_FRAME_IDX);
        self.aluR64Imm(7, R_RSI, -1);
        const r_c_pure = self.jccRel32(CC_E);
        self.imulR64Imm(R_RSI, R_RSI, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RSI, R_R10, OFF_VM_REG_FRAMES_PTR); // %rsi = caller ActiveRegFrame*
        self.cmpMem16Imm(R_RSI, OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m11 = self.jccRel32(CC_NE);
        self.loadR64(R_RBX, R_RSI, OFF_AF_MASK); // %rbx = caller_mask*
        const r_have_cmask = self.jmpRel32();
        self.patchRel32Here(r_c_pure);
        self.xorR32R32(R_RSI, R_RSI); // null => pure caller frame
        self.loadR64(R_RBX, R_R11, OFF_CF_CALLER_FUNC);
        self.leaR64(R_RBX, R_RBX, OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(r_have_cmask);

        // If returning non-null managed ref, require non-pure caller & dst_reg bit set in caller_mask!
        self.loadR64(R_RAX, R_FS, OFF_FS_RET_RAW);
        self.testR64R64(R_RAX, R_RAX);
        const r_ref_ok1 = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.aluR32Imm(7, R_RAX, 15);
        const r_ref_ok2 = self.jccRel32(CC_A);
        self.movImm32z(R_RCX_TMP, 0xC3E0);
        self.btR32R32(R_RCX_TMP, R_RAX);
        const r_ref_ok3 = self.jccRel32(CC_AE); // not ref
        self.testR64R64(R_RSI, R_RSI);
        const r_m12 = self.jccRel32(CC_E); // ref returned into pure frame -> ret_state!
        self.loadU16z(R_RCX_TMP, R_R11, OFF_CF_DST_REG);
        self.movR32R32(R_RAX, R_RCX_TMP);
        self.shrR64Imm8(R_RAX, 6); // word_idx
        self.andR32Imm32(R_RCX_TMP, 63); // bit_idx
        self.loadIdxR64Scale(R_RAX, R_RBX, R_RAX, 3);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const r_m13 = self.jccRel32(CC_AE); // dst slot not in caller_mask -> ret_state promotes!
        self.patchRel32Here(r_ref_ok1);
        self.patchRel32Here(r_ref_ok2);
        self.patchRel32Here(r_ref_ok3);

        // Check caller next_blk budget: fs.phys_ops + caller_blocks[call_pc + 1].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_FUNC);
        self.loadR64(R_RAX, R_RAX, OFF_FN_BLK_PTR);
        self.loadR32(R_RCX_TMP, R_R11, OFF_CF_CALL_PC);
        self.aluR32Imm(0, R_RCX_TMP, 1);
        self.leaR64Idx(R_RAX, R_RAX, R_RCX_TMP, 2, @offsetOf(BlockMeta, "phys_cost"));
        self.loadU16z(R_RAX, R_RAX, 0);
        self.addR64Mem(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        const r_m14 = self.jccRel32(CC_A);

        // COMMIT POP!
        self.loadR64(R_R9, R_R10, OFF_VM_CF_SP);
        self.aluR64Imm(5, R_R9, 1);
        self.storeR64(R_R10, OFF_VM_CF_SP, R_R9);
        self.cmpMem8Imm8(R_R11, OFF_CF_PUSHED_AF, 0);
        const r_skip_dec_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, OFF_VM_REG_FRAMES_LEN);
        self.aluR64Imm(5, R_RAX, 1);
        self.storeR64(R_R10, OFF_VM_REG_FRAMES_LEN, R_RAX);
        self.patchRel32Here(r_skip_dec_af);
        self.loadR64(R_RAX, R_R11, OFF_CF_SP_RESTORE);
        self.storeR64(R_R10, OFF_VM_REG_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, OFF_VM_DEPTH);
        self.aluR32Imm(5, R_RAX, 1);
        self.storeR32(R_R10, OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 to caller frame & write return value!
        self.loadR64(R_VALS, R_R11, OFF_CF_CALLER_SCALARS);
        self.loadR64(R_TAGS, R_R11, OFF_CF_CALLER_TAGS);
        self.loadU16z(R_R9, R_R11, OFF_CF_DST_REG);
        self.loadR64(R_RAX, R_FS, OFF_FS_RET_RAW);
        self.storeIdxR64(R_VALS, R_R9, R_RAX);
        self.loadU8z(R_RAX, R_FS, OFF_FS_RET_TAG);
        self.storeIdxU8(R_TAGS, R_R9, R_RAX);

        // Restore fs pointers + caller_mask + caller_pure
        self.storeR64(R_FS, OFF_FS_SCALARS, R_VALS);
        self.storeR64(R_FS, OFF_FS_TAGS, R_TAGS);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_BASE_SP);
        self.storeR64(R_FS, OFF_FS_CUR_BASE_SP, R_RAX);
        self.loadR64(R_RAX, R_R11, OFF_CF_CALLER_FRAME_IDX);
        self.storeR64(R_FS, OFF_FS_CUR_FRAME_IDX, R_RAX);
        self.storeR64(R_FS, OFF_FS_CUR_MASK, R_RBX);
        self.testR64R64(R_RSI, R_RSI);
        const r_set_p = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, OFF_AF_PURE);
        self.storeU8(R_FS, OFF_FS_CUR_PURE, R_RAX);
        const r_set_pd = self.jmpRel32();
        self.patchRel32Here(r_set_p);
        self.storeImm8(R_FS, OFF_FS_CUR_PURE, 1);
        self.patchRel32Here(r_set_pd);

        // Restore caller func fields iff caller_fn_idx != cur_fn_idx
        self.loadR32(R_R9, R_R11, OFF_CF_CALLER_FN_IDX);
        self.cmpR32Mem(R_R9, R_FS, OFF_FS_CUR_FN_IDX);
        const r_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, OFF_FS_CUR_FN_IDX, R_R9);
        self.loadR64(R_R10, R_R11, OFF_CF_CALLER_FUNC);
        self.storeR64(R_FS, OFF_FS_CUR_FUNC, R_R10);
        self.loadU16z(R_RAX, R_R11, OFF_CF_CALLER_REG_CNT);
        self.storeR16(R_FS, OFF_FS_CUR_REG_COUNT, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_INST8_PTR);
        self.storeR64(R_FS, OFF_FS_OPS_BASE, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_FUSED_PTR);
        self.storeR64(R_FS, OFF_FS_SIDE16_BASE, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_AIC_PTR);
        self.storeR64(R_FS, OFF_FS_ARRAY_ICS, R_RAX);
        self.loadR64(R_RAX, R_R10, OFF_FN_BLK_PTR);
        self.storeR64(R_FS, OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(r_same_fn);
        self.loadR64(R_RAX, R_R11, OFF_CF_STENCIL_RET);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.ret_state
        inline for (.{ r_mv, r_m0, r_m1, r_m2, r_m3, r_m4, r_m5, r_m6, r_m7, r_m8, r_m9, r_m10, r_m11, r_m12, r_m13, r_m14 }) |m| {
            self.patchRel32Here(m);
        }
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        self.movR32R32(R_RDX, R_RDX);
        self.leaR64Idx(R_IP, R_IP, R_RDX, 3, 0);
        self.jmpIsland(.ret_state);
    }

    // Branch fixup helpers
    fn jmpRel32(self: *StencilCodeBuf) u32 {
        self.b(0xE9);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    fn jccRel32(self: *StencilCodeBuf, cc: u8) u32 {
        self.b(0x0F);
        self.b(cc);
        const off: u32 = @intCast(self.pos);
        self.i32le(0);
        return off;
    }
    fn patchRel32Here(self: *StencilCodeBuf, patch_off: u32) void {
        if (patch_off + 4 <= self.buf.len) {
            const rel: i64 = @as(i64, @intCast(self.pos)) - (@as(i64, patch_off) + 4);
            std.mem.writeInt(i32, self.buf[patch_off..][0..4], @intCast(rel), .little);
        }
    }
    fn emitColdJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    fn emitColdJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jmpRel32();
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    fn emitDeoptTgtJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = .deopt_tgt,
            .set_deopt_tgt = true,
            .deopt_tgt_pc = @intCast(tgt_pc),
            .flush_plan_idx = self.active_flush_plan_idx,
        });
    }
    fn emitBcJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jmpRel32();
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }
    fn emitBcJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }

    // Common guard helpers
    fn emitCheckManagedRefTagSafe(self: *StencilCodeBuf, alloc: std.mem.Allocator, tag_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadU8z(R_RAX, R_TAGS, @intCast(tag_reg));
        self.aluR32Imm(7, R_RAX, 15);
        try self.emitColdJcc(alloc, CC_A, bc_pc, bs, bc_cost, miss_slot);
        self.movImm32z(R_R9, 0xC3E0);
        self.btR32R32(R_R9, R_RAX);
        try self.emitColdJcc(alloc, CC_AE, bc_pc, bs, bc_cost, miss_slot); // jnc (CF==0) -> miss!
    }

    fn emitCheckCompactHeader(self: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, tid_and_shape: u32, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadR64(R_R10, R_VALS, @as(i32, obj_reg) * 8);
        self.testR64R64(R_R10, R_R10);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, miss_slot);
        self.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
        try self.emitColdJcc(alloc, CC_B, bc_pc, bs, bc_cost, miss_slot);
        self.loadR32(R_RAX, R_R10, 0);
        self.andR32Imm32(R_RAX, 0xFF00_FFFF);
        self.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, miss_slot);
    }

    fn emitFuelCheck(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        self.cmpMem8Imm8(R_FS, OFF_FS_FUEL_ENABLED, 0);
        const skip_off = self.jccRel32(CC_E);
        self.testR64R64(R_FUEL, R_FUEL);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .trap_fuel);
        self.aluR64Imm(5, R_FUEL, 1); // subq $1, %r15
        self.patchRel32Here(skip_off);
    }

    fn emitScratchLookup(self: *StencilCodeBuf, alloc: std.mem.Allocator, span_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        // Expects tags[span_reg] == .scratch_span (16), resolves &vm.scratch_cache[way] into %r10
        self.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8);
        self.testR64R64(R_RAX, R_RAX);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .cold_pure);
        self.movR64R64(R_R9, R_RAX);
        self.shrR64Imm8(R_R9, 5);
        self.xorR64R64(R_R9, R_RAX);
        self.andR32Imm32(R_R9, 31);
        self.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
        self.loadR64(R_R10, R_FS, OFF_FS_VM);
        self.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
        self.addR64R64(R_R10, R_R9);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
    }

    fn emitBranchEnd(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, tgt_pc: usize) !void {
        // addq $bc_cost, fs.phys_ops -> %rax; cmpq fs.phys_limit, %rax; ja deopt_tgt; jmp tgt_pc
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, tgt_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        try self.emitBcJmp(alloc, fn_idx, tgt_pc);
    }

    fn emitCondBranch(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, take_cc: u8, tgt_pc: usize) !void {
        // Assumes flags set by preceding cmp/test such that `take_cc` means take branch to tgt_pc!
        const take_off = self.jccRel32(take_cc);
        // Fallthrough -> bc_pc + 1
        const next_pc = bc_pc + 1;
        const next_cost: i32 = @intCast(blocks[next_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        self.aluR64Imm(0, R_RAX, next_cost);
        self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, next_pc);
        const ft_end = self.jmpRel32();
        self.patchRel32Here(take_off);
        try self.emitBranchEnd(alloc, fn_idx, blocks, bc_pc, bs, bc_cost, tgt_pc);
        self.patchRel32Here(ft_end);
    }

    fn emitColdTrailer(self: *StencilCodeBuf, alloc: std.mem.Allocator, fix: ColdExitFixup) !void {
        // Dirty-Register Flush Contract: flush ALL dirty pinned GPRs & XMMs (with +qNaN wash!)
        // BEFORE handing control to any exit/deopt/trap/OSR/breakpoint/yield/call/target handler.
        if (fix.flush_plan_idx != std.math.maxInt(u32)) {
            self.emitFlushPlan(&self.flush_plans.items[fix.flush_plan_idx]);
        }
        if (fix.jump_to_bc_fn != std.math.maxInt(u32)) {
            // Loop-exit flush stub: update blk_start/phys_ops & jump straight to target bytecode PC!
            self.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
            self.aluR64Imm(0, R_RAX, @intCast(fix.blk_cost));
            self.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            self.aluR64Imm(0, R_RAX, @intCast(fix.deopt_tgt_pc)); // stores tgt_cost when jump_to_bc_fn != max
            self.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
            const deopt_po = self.jccRel32(CC_A);
            try self.bc_fixups.append(alloc, .{ .patch_off = self.jmpRel32(), .tgt_fn_idx = fix.jump_to_bc_fn, .tgt_pc = fix.jump_to_bc_pc });
            self.patchRel32Here(deopt_po);
            self.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
            self.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
            self.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.jump_to_bc_pc));
            self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
            const disp_d: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
            if (disp_d != 0) self.leaR64(R_IP, R_IP, disp_d);
            const island_d: i64 = @intCast(@as(usize, @intFromEnum(IslandSlot.deopt_tgt)) * 16);
            self.b(0xE9);
            const rel_d: i64 = island_d - (@as(i64, @intCast(self.pos)) + 4);
            self.i32le(@intCast(rel_d));
            return;
        }
        self.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
        self.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
        if (fix.set_deopt_tgt) {
            self.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
        }
        self.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
        const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
        if (disp != 0) self.leaR64(R_IP, R_IP, disp);
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
};

const BlockCache = struct {
    obj_tid_shape: [256]u32 = @splat(0),
    has_any: bool = false,

    fn clear(self: *BlockCache) void {
        @memset(&self.obj_tid_shape, 0);
        self.has_any = false;
    }
    inline fn checkOrRecordCompact(self: *BlockCache, obj_reg: u8, tid_and_shape: u32) bool {
        const key = tid_and_shape | 0x0080_0000;
        if (self.obj_tid_shape[obj_reg] == key) return true;
        self.obj_tid_shape[obj_reg] = key;
        self.has_any = true;
        return false;
    }
};

fn emitCallIntraSite(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    target_idx_opt: ?u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    if (target_idx_opt) |tidx| {
        cb.storeImm32_32(R_FS, OFF_FS_CALLEE_IDX, tidx);
    } else {
        cb.storeR32(R_FS, OFF_FS_CALLEE_IDX, R_RAX);
    }
    cb.storeImm16(R_FS, OFF_FS_ARG_BASE, arg_base);
    cb.storeImm16(R_FS, OFF_FS_ARGC, argc);
    cb.storeImm16(R_FS, OFF_FS_DST, dst);
    cb.storeImm32_64(R_FS, OFF_FS_BLK_START, bs);
    cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, bc_cost);
    cb.movImm32z(R_R8, @intCast(pc));
    const ret_fix = try cb.emitMovImm64SelfFixup(alloc, R_R9);
    const jpo = cb.jmpRel32();
    const rel: i64 = @as(i64, cb.thunk_call_intra) - (@as(i64, jpo) + 4);
    std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
    cb.self_fixups.items[ret_fix].exact_off = @intCast(cb.pos);
}

fn stencilEmitInst(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
    hook_info: HotHookCheckInfo,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    ins: Inst8,
    all_pc_offsets: []const []u64,
    fn_eligible: []const bool,
    bcache: *BlockCache,
) !bool {
    _ = all_pc_offsets;
    // Invalidate cached CompactObj8 guard on destination register before emitting (except stores that read dst).
    defer {
        switch (ins.op) {
            regtypes.OP_FIELD_SET_COMPACT_SCALAR,
            regtypes.OP_FIELD_SET_COMPACT_REF,
            regtypes.OP_ARRAY_SET_I32_IC_SS,
            regtypes.OP_ARRAY_SET_F64_IC_SS,
            regtypes.OP_ARRAY_SET_BOOL_IC_SS,
            regtypes.OP_ARRAY_SET_IC,
            regtypes.OP_SCRATCH_SET_SS,
            @intFromEnum(Op.scratch_span_set),
            regtypes.OP_ARRAY_SWAP_I32_IC,
            @intFromEnum(Op.br),
            @intFromEnum(Op.cond_br),
            @intFromEnum(Op.ret),
            @intFromEnum(Op.nop),
            @intFromEnum(Op.fuel),
            @intFromEnum(Op.mark_init),
            @intFromEnum(Op.assert_non_null),
            @intFromEnum(Op.guard_fn_id),
            @intFromEnum(Op.super_br_if_eq_imm),
            @intFromEnum(Op.super_br_if_cmp_i32),
            @intFromEnum(Op.super_fuel_br_if_cmp),
            @intFromEnum(Op.macro_branch_loop),
            => {},
            @intFromEnum(Op.super_field_inc_ic) => {
                const s16_d = func.predecoded.fused_stream[pc].dst;
                if (s16_d < 256) bcache.obj_tid_shape[s16_d] = 0;
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const s16_d = func.predecoded.fused_stream[pc].dst;
                if (s16_d < 256) bcache.obj_tid_shape[s16_d] = 0;
            },
            regtypes.OP_NEW_COMPACT8_FAST,
            @intFromEnum(Op.array_new),
            @intFromEnum(Op.array_push),
            @intFromEnum(Op.gc_safepoint),
            regtypes.OP_CALL_INTRA_SCALAR_FAST,
            @intFromEnum(Op.call_direct),
            @intFromEnum(Op.call_method),
            @intFromEnum(Op.call_hot),
            @intFromEnum(Op.call_vtable),
            @intFromEnum(Op.call_host),
            => bcache.clear(),
            else => {
                if (ins.dst != NO_REG8) bcache.obj_tid_shape[ins.dst] = 0;
            },
        }
    }
    const blocks = func.predecoded.fused_blocks;
    const da: i32 = @as(i32, ins.a) * 8;
    const db: i32 = @as(i32, ins.b) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
    const opc = ins.op;

    switch (opc) {
        @intFromEnum(Op.nop) => return false,
        @intFromEnum(Op.fuel) => {
            try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            return false;
        },
        regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
            const u: u32 = @bitCast(ins.imm32);
            if (u == 0) {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeR64(R_VALS, ddst, R_RAX);
            } else {
                cb.movImm32z(R_RAX, u);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        regtypes.OP_CONST_BOOL_SS => {
            cb.storeImm32_64(R_VALS, ddst, if (ins.imm32 != 0) 1 else 0);
            return false;
        },
        regtypes.OP_CONST_F64_SS => {
            const bits = mod.const_pool_f64[@intCast(ins.imm32)];
            cb.movImm64(R_RAX, bits);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MOV_SS => {
            if (ins.dst != ins.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        @intFromEnum(Op.const_i32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.const_u32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.const_bool) => {
            cb.storeImm32_64(R_VALS, ddst, if (ins.imm32 != 0) 1 else 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.const_undef) => {
            cb.storeImm32_64(R_VALS, ddst, 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"undefined"));
            return false;
        },
        @intFromEnum(Op.const_null) => {
            cb.storeImm32_64(R_VALS, ddst, 0);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
            return false;
        },
        @intFromEnum(Op.const_f64) => {
            const bits = mod.const_pool_f64[@intCast(ins.imm32)];
            cb.movImm64(R_RAX, bits);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.mov) => {
            if (ins.dst != ins.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            }
            return false;
        },
        @intFromEnum(Op.assert_non_null) => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, 1); // undefined(0) or null(1)
            try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .trap_narrow);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (ins.dst != ins.a) {
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_RAX);
            }
            return false;
        },
        regtypes.OP_ADD_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SUB_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MUL_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.imulR32Mem(R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_NEG_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.negR32(R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_ADD_I32_IMM_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Imm(0, R_RAX, ins.imm32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SUB_I32_IMM_SS => {
            if (ins.b == 0) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Imm(5, R_RAX, ins.imm32);
            } else {
                cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, da);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_MUL_I32_IMM_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.imulR32Imm(R_RAX, ins.imm32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_AND_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x23, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_OR_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x0B, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BIT_XOR_I32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Mem(0x33, R_RAX, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
            const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
            cb.loadR32(R_R9, R_VALS, db);
            cb.aluR32Imm(7, R_R9, lim);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
            cb.loadR32(R_RAX, R_VALS, da);
            cb.movR32R32(R_CL_SCRATCH, R_R9);
            const ext: u8 = if (opc == regtypes.OP_SHL_I32_SS) 4 else if (opc == regtypes.OP_SHR_I32_SS) 7 else 5;
            cb.shiftR32Cl(ext, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_CONV_I32_TO_U32_SS => {
            cb.loadR32(R_RAX, R_VALS, da);
            cb.testR32R32(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .cold_pure);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_BOOL_NOT_SS => {
            cb.loadR64(R_R9, R_VALS, da);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR64R64(R_R9, R_R9);
            cb.setccR8(0x94, R_RAX); // sete
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const scc: u8 = switch (opc) {
                regtypes.OP_LT_I32_SS => 0x9C,
                regtypes.OP_LE_I32_SS => 0x9E,
                regtypes.OP_GT_I32_SS => 0x9F,
                else => 0x9D,
            };
            cb.setccR8(scc, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32), @intFromEnum(Op.mul_i32) => {
            cb.loadR32(R_RAX, R_VALS, da);
            if (opc == @intFromEnum(Op.add_i32)) {
                cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
            } else if (opc == @intFromEnum(Op.sub_i32)) {
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
            } else {
                cb.imulR32Mem(R_RAX, R_VALS, db);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32) => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const scc: u8 = switch (opc) {
                @intFromEnum(Op.lt_i32) => 0x9C,
                @intFromEnum(Op.le_i32) => 0x9E,
                @intFromEnum(Op.gt_i32) => 0x9F,
                else => 0x9D,
            };
            cb.setccR8(scc, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.bool_not) => {
            cb.loadR64(R_R9, R_VALS, da);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR64R64(R_R9, R_R9);
            cb.setccR8(0x94, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        // Strict Zero-FMA IEEE-754 Float `_SS` (SSE2 + inline +qNaN canonicalization)
        regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
            const opb: u8 = switch (opc) {
                regtypes.OP_ADD_F64_SS => 0x58,
                regtypes.OP_SUB_F64_SS => 0x5C,
                regtypes.OP_MUL_F64_SS => 0x59,
                else => 0x5E,
            };
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(opb, 0, R_VALS, db);
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
            const opb: u8 = switch (opc) {
                regtypes.OP_ADD_F32_SS => 0x58,
                regtypes.OP_SUB_F32_SS => 0x5C,
                regtypes.OP_MUL_F32_SS => 0x59,
                else => 0x5E,
            };
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(opb, 0, R_VALS, db);
            cb.canonF32Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_NEG_F64_SS => {
            cb.loadR64(R_RAX, R_VALS, da);
            cb.movImm64(R_R9, 0x8000_0000_0000_0000);
            cb.xorR64R64(R_RAX, R_R9);
            cb.b(0x66);
            cb.b(0x48);
            cb.b(0x0F);
            cb.b(0x6E);
            cb.b(0xC0); // movq %rax, %xmm0
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
            const z_u: u32 = @bitCast(ins.imm32);
            const z_disp: i32 = @as(i32, @intCast(z_u & 0xFF)) * 8;
            const is_add = opc == regtypes.OP_FMUL_FADD_F64_SS;
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(0x59, 0, R_VALS, db); // mulsd -> xmm0 (strictly rounded!)
            if ((z_u & 0x200) != 0) {
                cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, 0);
            } else if ((z_u & 0x100) != 0) {
                cb.sseSdMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, z_disp);
            } else {
                cb.sseSdMem(0x10, 1, R_VALS, z_disp);
                cb.sseSdRR(if (is_add) 0x58 else 0x5C, 1, 0);
                cb.sseSdRR(0x10, 0, 1); // movsd %xmm1, %xmm0
            }
            cb.canonF64Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
            const z_u: u32 = @bitCast(ins.imm32);
            const z_disp: i32 = @as(i32, @intCast(z_u & 0xFF)) * 8;
            const is_add = opc == regtypes.OP_FMUL_FADD_F32_SS;
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(0x59, 0, R_VALS, db); // mulss -> xmm0
            if ((z_u & 0x200) != 0) {
                cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, 0);
            } else if ((z_u & 0x100) != 0) {
                cb.sseSsMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, z_disp);
            } else {
                cb.sseSsMem(0x10, 1, R_VALS, z_disp);
                cb.sseSsRR(if (is_add) 0x58 else 0x5C, 1, 0);
                cb.sseSsRR(0x10, 0, 1);
            }
            cb.canonF32Xmm0AndStore(ddst);
            return false;
        },
        regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
            // NaN-safe: load reversed operand for `<`/`<=` so seta/setae return false on unordered!
            const is_lt_le = (opc == regtypes.OP_LT_F64_SS or opc == regtypes.OP_LE_F64_SS);
            const is_strict = (opc == regtypes.OP_LT_F64_SS or opc == regtypes.OP_GT_F64_SS);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.sseSdMem(0x10, 0, R_VALS, if (is_lt_le) db else da);
            cb.ucomisdMem(0, R_VALS, if (is_lt_le) da else db);
            cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX); // seta / setae
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        // Control flow & fuel metering (zero block-table loads, direct E9 rel32!)
        @intFromEnum(Op.br) => {
            try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(ins.imm32));
            return true;
        },
        @intFromEnum(Op.cond_br) => {
            cb.cmpMem64Imm32(R_VALS, da, 0);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_NE, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_NULL_FAST, regtypes.OP_BR_IF_NOT_NULL_FAST => {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const cc = if (opc == regtypes.OP_BR_IF_NULL_FAST) CC_E else CC_NE;
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        => {
            if (opc >= regtypes.OP_FUEL_BR_IF_LT_I32_FAST) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const cc: u8 = switch (opc) {
                regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST => CC_L,
                regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST => CC_LE,
                regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST => CC_E,
                else => CC_NE,
            };
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            const cc: u8 = if (opc == regtypes.OP_BR_IF_LE_U32_FAST or opc == regtypes.OP_FUEL_BR_IF_LE_U32_FAST) CC_BE else CC_B;
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS)
            {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            const is_le = (opc == regtypes.OP_BR_IF_LE_F64_SS or opc == regtypes.OP_BR_IF_NLE_F64_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
            const is_inv = (opc == regtypes.OP_BR_IF_NLT_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                opc == regtypes.OP_BR_IF_NLE_F64_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
            cb.sseSdMem(0x10, 0, R_VALS, db);
            cb.ucomisdMem(0, R_VALS, da);
            const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        => {
            if (opc == regtypes.OP_FUEL_BR_IF_LT_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS)
            {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            const is_le = (opc == regtypes.OP_BR_IF_LE_F32_SS or opc == regtypes.OP_BR_IF_NLE_F32_SS or
                opc == regtypes.OP_FUEL_BR_IF_LE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
            const is_inv = (opc == regtypes.OP_BR_IF_NLT_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                opc == regtypes.OP_BR_IF_NLE_F32_SS or opc == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
            cb.sseSsMem(0x10, 0, R_VALS, db);
            cb.ucomissMem(0, R_VALS, da);
            const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
            cb.loadR32(R_R9, R_VALS, ddst);
            cb.aluR32Imm(0, R_R9, 1);
            cb.storeR64(R_VALS, ddst, R_R9);
            try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, da);
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, @intCast(ins.imm32));
            return true;
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            cb.loadR32(R_R9, R_VALS, ddst);
            cb.aluR32Mem(0x03, R_R9, R_VALS, db);
            cb.storeR64(R_VALS, ddst, R_R9);
            if (opc == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            cb.aluR32Mem(0x3B, R_R9, R_VALS, da);
            const is_gt = ((s16.extra >> 31) & 1) != 0;
            const is_eq = ((s16.extra >> 14) & 1) != 0;
            const cc: u8 = if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L);
            const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
            if (exit_pc == pc + 1) {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, @intCast(ins.imm32));
            } else {
                const take_off = cb.jccRel32(cc);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, exit_pc);
                cb.patchRel32Here(take_off);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(ins.imm32));
            }
            return true;
        },
        // CompactObj8 inline nursery bump + young-list append + field get/set
        regtypes.OP_NEW_COMPACT8_FAST => {
            const desc = &mod.compact_descs[@intCast(ins.imm32)];
            const ab: i32 = @intCast(desc.alloc_bytes);
            if (ab <= 248 and ab >= 16) {
                cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                cb.leaR64(R_R9, R_RAX, ab);
                cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .alloc_compact_slow);
                cb.movImm64(R_R10, desc.header_word);
                cb.storeR64(R_RAX, 0, R_R10);
                cb.xorR32R32(R_R10, R_R10);
                if (ab <= 64) {
                    var off: i32 = 8;
                    while (off < ab) : (off += 8) {
                        cb.storeR64(R_RAX, off, R_R10);
                    }
                } else {
                    cb.leaR64(R_R11, R_RAX, 8);
                    const lp_top = cb.pos;
                    cb.storeR64(R_R11, 0, R_R10);
                    cb.aluR64Imm(0, R_R11, 8);
                    cb.cmpR64R64(R_R11, R_R9);
                    cb.b(0x72); // jb rel8
                    const rel8: i8 = @intCast(@as(isize, @intCast(lp_top)) - @as(isize, @intCast(cb.pos + 1)));
                    cb.b(@bitCast(rel8));
                }
                cb.storeR64(R_FS, OFF_FS_NURSERY_CUR, R_R9);
                cb.loadR64(R_R9, R_FS, OFF_FS_YOUNG_PTR);
                cb.loadR64(R_R10, R_FS, OFF_FS_YOUNG_LEN);
                cb.storeIdxR64(R_R9, R_R10, R_RAX);
                cb.aluR64Imm(0, R_R10, 1);
                cb.storeR64(R_FS, OFF_FS_YOUNG_LEN, R_R10);
                cb.loadR32(R_R10, R_FS, OFF_FS_FAST_ALLOC_COUNT);
                cb.aluR32Imm(0, R_R10, 1);
                cb.storeR32(R_FS, OFF_FS_FAST_ALLOC_COUNT, R_R10);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .alloc_compact_slow);
            return true;
        },
        regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            const skip_tag = (imm_u & (1 << 23)) != 0;
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (!skip_tag) {
                cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
            }
            return false;
        },
        regtypes.OP_FIELD_GET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_get_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_get_miss);
            }
            cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.movImm32z(R_R9, tag_byte);
            cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
            cb.testR64R64(R_RAX, R_RAX);
            cb.cmovccR32R32(0x44, R_R9, R_R11); // cmove
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            if (tag_byte == @intFromEnum(ValTag.f64)) {
                cb.sseSdMem(0x10, 0, R_VALS, ddst);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomisd %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm64(R_RAX, types.CANON_NAN_F64);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR64(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                cb.sseSsMem(0x10, 0, R_VALS, ddst);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                const not_nan = cb.jccRel32(0x8B); // jnp
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                const nan_done = cb.jmpRel32();
                cb.patchRel32Here(not_nan);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.patchRel32Here(nan_done);
            } else if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                cb.loadR32(R_RAX, R_VALS, ddst);
            } else {
                cb.loadR64(R_RAX, R_VALS, ddst);
            }
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
            return false;
        },
        regtypes.OP_FIELD_SET_COMPACT_REF => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
            const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
            if (bcache.checkOrRecordCompact(ins.a, tid_and_shape)) {
                cb.loadR64(R_R10, R_VALS, da);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .field_set_miss);
                try cb.emitCheckCompactHeader(alloc, ins.a, tid_and_shape, pc, bs, bc_cost, .field_set_miss);
            }
            // child_tag == null or child_tag == fm.static_tag
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const is_null_off = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, tag_byte);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
            cb.loadR64(R_R11, R_VALS, ddst);
            const have_child_off = cb.jmpRel32();
            cb.patchRel32Here(is_null_off);
            cb.xorR32R32(R_R11, R_R11);
            cb.patchRel32Here(have_child_off);
            // Write barrier check: (flags & 0x01) == 0 && !major_marking_active
            cb.testMem8Imm8(R_R10, 2, 0x01);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
            cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_R11);
            return false;
        },
        @intFromEnum(Op.mark_init) => {
            // On CompactObj8, mark_init is a no-op; on GcObject, exit to dispatch bridge.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, 15);
            const not_ref1 = cb.jccRel32(CC_A);
            cb.movImm32z(R_R9, 0xC3E0);
            cb.btR32R32(R_R9, R_RAX);
            const not_ref2 = cb.jccRel32(CC_AE);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            const is_null = cb.jccRel32(CC_E);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(not_ref1);
            cb.patchRel32Here(not_ref2);
            cb.patchRel32Here(is_null);
            return false;
        },
        // Monomorphic Arrays (`i32[]`, `f64[]`, `bool[]`, packed ref `[]`)
        regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS, regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_GET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_GET_F64_IC_SS => 11,
                regtypes.OP_ARRAY_GET_BOOL_IC_SS => 3,
                else => 12,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            if (opc == regtypes.OP_ARRAY_GET_PACKED_REF_IC) {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R10, R_R9);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.movImm32z(R_R9, @intFromEnum(ValTag.ref));
                cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                cb.testR64R64(R_RAX, R_RAX);
                cb.cmovccR32R32(0x44, R_R9, R_R11);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
            } else {
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                switch (opc) {
                    regtypes.OP_ARRAY_GET_I32_IC_SS => {
                        cb.loadIdxR32(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    regtypes.OP_ARRAY_GET_F64_IC_SS => {
                        cb.loadIdxR64(R_RAX, R_R10, R_R9);
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    else => {
                        cb.loadIdxU8z(R_R9, R_R10, R_R9);
                        cb.xorR32R32(R_RAX, R_RAX);
                        cb.testR32R32(R_R9, R_R9);
                        cb.setccR8(0x95, R_RAX); // setne
                        cb.storeR64(R_VALS, ddst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    },
                }
            }
            return false;
        },
        regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
            const want_kind: u32 = switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => 6,
                regtypes.OP_ARRAY_SET_F64_IC_SS => 11,
                else => 3,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, @intCast(want_kind));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            switch (opc) {
                regtypes.OP_ARRAY_SET_I32_IC_SS => {
                    cb.loadR32(R_RAX, R_VALS, ddst);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                },
                regtypes.OP_ARRAY_SET_F64_IC_SS => {
                    cb.loadR64(R_RAX, R_VALS, ddst);
                    cb.canonF64RaxToMem(R_R10, R_R9);
                },
                else => {
                    cb.loadR64(R_R11, R_VALS, ddst);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.testR64R64(R_R11, R_R11);
                    cb.setccR8(0x95, R_RAX);
                    cb.storeIdxU8(R_R10, R_R9, R_RAX);
                },
            }
            return false;
        },
        regtypes.OP_SCRATCH_GET_SS => {
            try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
            if (ins.imm32 == 0) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const ok_i = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(ok_i);
            }
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            // 4B: I32(6), U32(7), F32(8)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const is_4b_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const is_4b_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const is_4b_c = cb.jccRel32(CC_E);
            // 8B: F64(13), I64(9), U64(10)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const is_8b_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
            const is_8b_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
            const is_8b_c = cb.jccRel32(CC_E);
            // 1B: U8(2), BOOL(0)
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const is_u8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            // BOOL
            cb.loadIdxU8z(R_R9, R_R10, R_R9);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR32R32(R_R9, R_R9);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_bool = cb.jmpRel32();
            cb.patchRel32Here(is_u8);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_u8 = cb.jmpRel32();
            cb.patchRel32Here(is_8b_a);
            cb.patchRel32Here(is_8b_b);
            cb.patchRel32Here(is_8b_c);
            cb.loadIdxR64(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            const end_8b = cb.jmpRel32();
            cb.patchRel32Here(is_4b_a);
            cb.patchRel32Here(is_4b_b);
            cb.patchRel32Here(is_4b_c);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.patchRel32Here(end_bool);
            cb.patchRel32Here(end_u8);
            cb.patchRel32Here(end_8b);
            return false;
        },
        regtypes.OP_SCRATCH_SET_SS => {
            try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const vt_b: u8 = @intCast(ins.imm32);
            if (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const k1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(k1a);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const k_end = cb.jmpRel32();
                cb.patchRel32Here(k4a);
                cb.patchRel32Here(k4b);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(k_end);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.f32)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, ddst);
                cb.canonF32EaxToMem(R_R10, R_R9);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.f64)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_RAX, R_VALS, ddst);
                cb.canonF64RaxToMem(R_R10, R_R9);
                return false;
            } else if (vt_b == @intFromEnum(ValTag.bool)) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R11, R_VALS, ddst);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR64R64(R_R11, R_R11);
                cb.setccR8(0x95, R_RAX);
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.super_field_get_ic_arith) => {
            const s16 = func.predecoded.fused_stream[pc];
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
            const lhs_is_field = ((s16.extra >> 16) & 1) != 0;
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const is_f64 = (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64);
            const is_i32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            const want_tag: ValTag = if (is_f64) .f64 else .i32;
            const fidx: usize = @intCast(s16.imm32);
            var matched_descs: usize = 0;
            var sole_tid_sh: u32 = 0;
            var sole_off: i32 = 0;
            for (mod.compact_descs) |d| {
                if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                    matched_descs += 1;
                    sole_tid_sh = @truncate(d.header_word & 0xFF00_FFFF);
                    sole_off = @as(i32, d.fields[fidx].word_offset) * 8;
                }
            }
            if ((!is_f64 and !is_i32) or (has_imm and is_f64) or matched_descs == 0) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(want_tag));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            if (matched_descs == 1 and s16.a < 256) {
                if (bcache.checkOrRecordCompact(@intCast(s16.a), sole_tid_sh)) {
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                } else {
                    try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                    try cb.emitCheckCompactHeader(alloc, @intCast(s16.a), sole_tid_sh, pc, bs, bc_cost, .dispatch_bridge);
                }
                if (is_f64) cb.sseSdMem(0x10, 0, R_R10, sole_off) else cb.loadR32(R_RAX, R_R10, sole_off);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                var done_jmps: [16]u32 = undefined;
                var done_len: usize = 0;
                for (mod.compact_descs) |d| {
                    if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                        const tid_sh: u32 = @truncate(d.header_word & 0xFF00_FFFF);
                        const off_b: i32 = @as(i32, d.fields[fidx].word_offset) * 8;
                        cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh));
                        const miss = cb.jccRel32(CC_NE);
                        if (is_f64) cb.sseSdMem(0x10, 0, R_R10, off_b) else cb.loadR32(R_RAX, R_R10, off_b);
                        if (done_len < done_jmps.len) {
                            done_jmps[done_len] = cb.jmpRel32();
                            done_len += 1;
                        }
                        cb.patchRel32Here(miss);
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                for (done_jmps[0..done_len]) |dj| cb.patchRel32Here(dj);
            }
            if (is_f64) {
                const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                if (lhs_is_field) {
                    cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                    cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                } else {
                    cb.sseSdMem(0x10, 1, R_VALS, @as(i32, s16.b) * 8);
                    cb.sseSdRR(opb, 1, 0);
                    cb.canonF64XmmInPlace(1);
                    cb.sseSdStore(R_VALS, @as(i32, s16.dst) * 8, 1);
                }
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            } else {
                const oimm: i32 = @as(i16, @bitCast(s16.b));
                if (has_imm) {
                    if (lhs_is_field) {
                        if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
                    } else {
                        cb.movImm32z(R_R9, @bitCast(oimm));
                        if (ak == .add_i32) cb.addR32RR(R_R9, R_RAX) else if (ak == .sub_i32) cb.subR32R32(R_R9, R_RAX) else cb.imulR32RR(R_R9, R_RAX);
                        cb.movR32R32(R_RAX, R_R9);
                    }
                } else if (lhs_is_field) {
                    if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                } else {
                    cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
                    if (ak == .add_i32) cb.addR32RR(R_R9, R_RAX) else if (ak == .sub_i32) cb.subR32R32(R_R9, R_RAX) else cb.imulR32RR(R_R9, R_RAX);
                    cb.movR32R32(R_RAX, R_R9);
                }
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        @intFromEnum(Op.super_field_inc_ic) => {
            const s16 = func.predecoded.fused_stream[pc];
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 16) & 0xFF)));
            const is_i32 = (ak == .add_i32 or ak == .sub_i32 or ak == .mul_i32);
            const fidx: usize = @intCast(s16.imm32);
            var matched_descs: usize = 0;
            var sole_tid_sh: u32 = 0;
            var sole_off: i32 = 0;
            for (mod.compact_descs) |d| {
                if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == .i32) {
                    matched_descs += 1;
                    sole_tid_sh = @truncate(d.header_word & 0xFF00_FFFF);
                    sole_off = @as(i32, d.fields[fidx].word_offset) * 8;
                }
            }
            if (!is_i32 or matched_descs != 1 or s16.a >= 256) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (!has_imm) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            if (bcache.checkOrRecordCompact(@intCast(s16.a), sole_tid_sh)) {
                cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
            } else {
                try cb.emitCheckManagedRefTagSafe(alloc, @intCast(s16.a), pc, bs, bc_cost, .dispatch_bridge);
                try cb.emitCheckCompactHeader(alloc, @intCast(s16.a), sole_tid_sh, pc, bs, bc_cost, .dispatch_bridge);
            }
            cb.loadR32(R_RAX, R_R10, sole_off);
            if (has_imm) {
                const oimm: i32 = @as(i16, @bitCast(s16.b));
                if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
            } else {
                if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.storeR64(R_R10, sole_off, R_RAX);
            if (s16.dst != 0xFFFF) {
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            }
            return false;
        },
        regtypes.OP_CALL_INTRA_SCALAR_FAST => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len and fn_eligible[target_idx]) {
                try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .call_intra_fast);
            return true;
        },
        @intFromEnum(Op.ret) => {
            cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
            cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
            cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            if (ins.a == NO_REG8) {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.storeImm8(R_FS, OFF_FS_RET_TAG, @intFromEnum(ValTag.@"undefined"));
            } else {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_FS, OFF_FS_RET_RAW, R_RAX);
                cb.loadU8z(R_R9, R_TAGS, @intCast(ins.a));
                cb.storeU8(R_FS, OFF_FS_RET_TAG, R_R9);
            }
            cb.storeImm32_64(R_FS, OFF_FS_BLK_START, bs);
            cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, bc_cost);
            cb.movImm32z(R_RDX, @intCast(pc));
            const jpo = cb.jmpRel32();
            const rel: i64 = @as(i64, cb.thunk_ret_intra) - (@as(i64, jpo) + 4);
            std.mem.writeInt(i32, cb.buf[jpo..][0..4], @intCast(rel), .little);
            return true;
        },
        regtypes.OP_SUPER_ADD_I32_IMM_SS, @intFromEnum(Op.super_add_i32_imm), @intFromEnum(Op.super_inc_local_i32) => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            cb.loadR32(R_RAX, R_VALS, da);
            cb.aluR32Imm(0, R_RAX, ins.imm32);
            if (chk_u32) {
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (opc != regtypes.OP_SUPER_ADD_I32_IMM_SS) {
                const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(out_tag));
            }
            return false;
        },
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS, @intFromEnum(Op.super_sub_mul_i32_imm) => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            const kind = s16.extra & 3;
            if (kind == 0) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Imm(5, R_RAX, ins.imm32);
            } else if (kind == 1) {
                cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                cb.aluR32Mem(0x2B, R_RAX, R_VALS, da);
            } else {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.imulR32Imm(R_RAX, ins.imm32);
            }
            if (chk_u32) {
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            if (opc != regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS) {
                const out_tag: ValTag = if ((s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0) .u32 else .i32;
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(out_tag));
            }
            return false;
        },
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (ak) {
                .add_i32, .sub_i32, .mul_i32 => {
                    cb.loadR32(R_RAX, R_VALS, sa);
                    if (ak == .add_i32) {
                        cb.aluR32Mem(0x03, R_RAX, R_VALS, sb);
                    } else if (ak == .sub_i32) {
                        cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb);
                    } else {
                        cb.imulR32Mem(R_RAX, R_VALS, sb);
                    }
                    if (chk_u32) {
                        cb.testR32R32(R_RAX, R_RAX);
                        try cb.emitColdJcc(alloc, CC_L, pc, bs, bc_cost, .deopt_mid);
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                },
                .add_f32, .sub_f32, .mul_f32 => {
                    cb.sseSsMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF32(ak, 0, sb);
                    cb.canonF32Xmm0AndStore(sdst);
                },
                .add_f64, .sub_f64, .mul_f64 => {
                    cb.sseSdMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF64(ak, 0, sb);
                    cb.canonF64Xmm0AndStore(sdst);
                },
            }
            return false;
        },
        regtypes.OP_SUPER_ARITH2_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
            const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
            const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
            const both_t0 = ((s16.extra >> 9) & 1) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (ak0) {
                .add_i32, .sub_i32, .mul_i32 => {
                    cb.loadR32(R_RAX, R_VALS, sa);
                    if (ak0 == .add_i32) {
                        cb.aluR32Mem(0x03, R_RAX, R_VALS, sb);
                    } else if (ak0 == .sub_i32) {
                        cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb);
                    } else {
                        cb.imulR32Mem(R_RAX, R_VALS, sb);
                    }
                    if (both_t0) {
                        if (ak1 == .add_i32) {
                            cb.b(0x01);
                            cb.b(0xC0); // addl %eax, %eax
                        } else if (ak1 == .sub_i32) {
                            cb.xorR32R32(R_RAX, R_RAX);
                        } else {
                            cb.b(0x0F);
                            cb.b(0xAF);
                            cb.b(0xC0); // imull %eax, %eax
                        }
                    } else if (lhs_is_t0) {
                        if (ak1 == .add_i32) {
                            cb.aluR32Mem(0x03, R_RAX, R_VALS, sz);
                        } else if (ak1 == .sub_i32) {
                            cb.aluR32Mem(0x2B, R_RAX, R_VALS, sz);
                        } else {
                            cb.imulR32Mem(R_RAX, R_VALS, sz);
                        }
                    } else {
                        cb.loadR32(R_R9, R_VALS, sz);
                        if (ak1 == .add_i32) {
                            cb.b(0x41);
                            cb.b(0x01);
                            cb.b(0xC1); // addl %eax, %r9d
                        } else if (ak1 == .sub_i32) {
                            cb.b(0x41);
                            cb.b(0x29);
                            cb.b(0xC1); // subl %eax, %r9d
                        } else {
                            cb.b(0x44);
                            cb.b(0x0F);
                            cb.b(0xAF);
                            cb.b(0xC8); // imull %eax, %r9d
                        }
                        cb.movR32R32(R_RAX, R_R9);
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                },
                .add_f32, .sub_f32, .mul_f32 => {
                    cb.sseSsMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF32(ak0, 0, sb);
                    if (both_t0) {
                        cb.emitSseArithStepF32RR(ak1, 0, 0);
                    } else if (lhs_is_t0) {
                        cb.emitSseArithStepF32(ak1, 0, sz);
                    } else {
                        cb.sseSsMem(0x10, 1, R_VALS, sz);
                        cb.emitSseArithStepF32RR(ak1, 1, 0);
                        cb.sseSsRR(0x10, 0, 1);
                    }
                    cb.canonF32Xmm0AndStore(sdst);
                },
                .add_f64, .sub_f64, .mul_f64 => {
                    cb.sseSdMem(0x10, 0, R_VALS, sa);
                    cb.emitSseArithStepF64(ak0, 0, sb);
                    if (both_t0) {
                        cb.emitSseArithStepF64RR(ak1, 0, 0);
                    } else if (lhs_is_t0) {
                        cb.emitSseArithStepF64(ak1, 0, sz);
                    } else {
                        cb.sseSdMem(0x10, 1, R_VALS, sz);
                        cb.emitSseArithStepF64RR(ak1, 1, 0);
                        cb.sseSdRR(0x10, 0, 1);
                    }
                    cb.canonF64Xmm0AndStore(sdst);
                },
            }
            return false;
        },
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_imm = opc == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
            const is_u32 = ((s16.extra >> 30) & 1) != 0;
            const is_gt = ((s16.extra >> 31) & 1) != 0;
            const is_eq = ((s16.extra >> 14) & 1) != 0;
            const has_fuel = ((s16.extra >> 15) & 1) != 0;
            const step_i32: i32 = @as(i16, @bitCast(s16.b));
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadR32(R_R9, R_VALS, sdst);
            cb.aluR32Imm(0, R_R9, step_i32);
            cb.storeR64(R_VALS, sdst, R_R9);
            if (has_fuel) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            if (is_imm) {
                const bound_imm: i32 = if (is_u32) @bitCast(@as(u32, s16.a)) else @as(i32, @as(i16, @bitCast(s16.a)));
                cb.aluR32Imm(7, R_R9, bound_imm);
            } else {
                cb.aluR32Mem(0x3B, R_R9, R_VALS, @as(i32, s16.a) * 8);
            }
            const cc: u8 = if (is_u32)
                (if (is_gt) (if (is_eq) CC_AE else CC_A) else (if (is_eq) CC_BE else CC_B))
            else
                (if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L));
            const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
            const tgt_pc: usize = @intCast(s16.imm32);
            if (exit_pc == pc + 1) {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, tgt_pc);
            } else {
                const take_off = cb.jccRel32(cc);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, exit_pc);
                cb.patchRel32Here(take_off);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, tgt_pc);
            }
            return true;
        },
        @intFromEnum(Op.super_br_if_lt_i32) => {
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            if (ins.dst != NO_REG8) {
                cb.setccR8(0x9C, R_RAX);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_NE, @intCast(ins.imm32));
            } else {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, @intCast(ins.imm32));
            }
            return true;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
            const s16 = func.predecoded.fused_stream[pc];
            const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
            const invert = ((s16.extra >> 8) & 1) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const is_simple_cmp = switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_f64, .le_f64, .gt_f64, .ge_f64, .lt_f32, .le_f32, .gt_f32, .ge_f32 => true,
                else => false,
            };
            const is_f64_or_f32 = (kind == .lt_f64 or kind == .le_f64 or kind == .gt_f64 or kind == .ge_f64 or
                kind == .lt_f32 or kind == .le_f32 or kind == .gt_f32 or kind == .ge_f32);
            if (!is_simple_cmp or (is_f64_or_f32 and (kind == .lt_f64 or kind == .le_f64 or kind == .gt_f64 or kind == .ge_f64) and (s16.extra & regtypes.CMP_EXTRA_STATIC_F64) == 0)) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                return true;
            }
            if (opc == @intFromEnum(Op.super_fuel_br_if_cmp)) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
            }
            if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
            var take_cc: u8 = CC_L;
            var set_cc: u8 = 0x9C;
            switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32 => {
                    cb.loadR32(R_R9, R_VALS, sa);
                    cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                    take_cc = switch (kind) {
                        .lt_i32 => if (invert) CC_GE else CC_L,
                        .le_i32 => if (invert) CC_G else CC_LE,
                        .gt_i32 => if (invert) CC_LE else CC_G,
                        .ge_i32 => if (invert) CC_L else CC_GE,
                        .lt_u32 => if (invert) CC_AE else CC_B,
                        .le_u32 => if (invert) CC_A else CC_BE,
                        .gt_u32 => if (invert) CC_BE else CC_A,
                        else => if (invert) CC_B else CC_AE,
                    };
                    set_cc = switch (kind) {
                        .lt_i32 => 0x9C,
                        .le_i32 => 0x9E,
                        .gt_i32 => 0x9F,
                        .ge_i32 => 0x9D,
                        .lt_u32 => 0x92,
                        .le_u32 => 0x96,
                        .gt_u32 => 0x97,
                        else => 0x93,
                    };
                },
                .lt_f64, .le_f64, .gt_f64, .ge_f64 => {
                    const rev = (kind == .lt_f64 or kind == .le_f64);
                    const strict = (kind == .lt_f64 or kind == .gt_f64);
                    cb.sseSdMem(0x10, 0, R_VALS, if (rev) sb else sa);
                    cb.ucomisdMem(0, R_VALS, if (rev) sa else sb);
                    set_cc = if (strict) 0x97 else 0x93; // seta / setae (false on NaN!)
                    take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                },
                .lt_f32, .le_f32, .gt_f32, .ge_f32 => {
                    const rev = (kind == .lt_f32 or kind == .le_f32);
                    const strict = (kind == .lt_f32 or kind == .gt_f32);
                    cb.sseSsMem(0x10, 0, R_VALS, if (rev) sb else sa);
                    cb.ucomissMem(0, R_VALS, if (rev) sa else sb);
                    set_cc = if (strict) 0x97 else 0x93;
                    take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                },
                else => unreachable,
            }
            if (s16.dst != 0xFFFF) {
                cb.setccR8(set_cc, R_RAX);
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, if (invert) CC_E else CC_NE, @intCast(s16.imm32));
            } else {
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, take_cc, @intCast(s16.imm32));
            }
            return true;
        },
        @intFromEnum(Op.math_unary) => {
            const s16 = func.predecoded.fused_stream[pc];
            const mop: u32 = @bitCast(s16.imm32);
            if (mop == @intFromEnum(bc.MathUnaryOp.sqrt)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .math_unary_slow);
                cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                cb.sqrtsdRR(0, 0);
                cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .math_unary_slow);
                cb.loadR64(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                cb.movImm64(R_R9, 0x7FFF_FFFF_FFFF_FFFF);
                cb.rexOpt(1, R_R9, 0, R_RAX, true);
                cb.b(0x21);
                cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // and rax, r9
                cb.movqXmmFromGpr(0, R_RAX);
                cb.canonF64Xmm0AndStore(@as(i32, s16.dst) * 8);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (mop == @intFromEnum(bc.MathUnaryOp.clz32)) {
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.a) * 8);
                cb.testR32R32(R_R9, R_R9);
                const nz = cb.jccRel32(CC_NE);
                cb.movImm32z(R_RAX, 32);
                const clz_done = cb.jmpRel32();
                cb.patchRel32Here(nz);
                cb.bsrR32R32(R_RAX, R_R9);
                cb.aluR32Imm(6, R_RAX, 31); // xor eax, 31
                cb.patchRel32Here(clz_done);
                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .math_unary_slow);
            return true;
        },
        @intFromEnum(Op.math_binary) => {
            if (ins.imm32 == @intFromEnum(bc.MathBinaryOp.imul)) {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.imulR32Mem(R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .math_binary_slow);
            return true;
        },
        @intFromEnum(Op.array_len) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        regtypes.OP_MACRO_ARITH_I32_SS => {
            const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
            const reg_c_disp: i32 = @as(i32, bc.unpackMacroRegC(ins.imm32)) * 8;
            const imm29: i32 = bc.unpackMacroImm29(ins.imm32);
            switch (sub) {
                .madd_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, reg_c_disp);
                },
                .msub_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Mem(0x2B, R_RAX, R_VALS, reg_c_disp);
                },
                .add_mul_imm_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
                    cb.imulR32Imm(R_RAX, imm29);
                },
                .mul_add_imm_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, db);
                    cb.aluR32Imm(0, R_RAX, imm29);
                },
                .scale_add_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Imm(R_RAX, imm29);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, db);
                },
                .scale_sub_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Imm(R_RAX, imm29);
                    cb.aluR32Mem(0x2B, R_RAX, R_VALS, db);
                },
                .shl_add_i32 => {
                    cb.loadR32(R_R9, R_VALS, db);
                    cb.aluR32Imm(7, R_R9, 32);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    cb.shiftR32Cl(4, R_RAX);
                    cb.aluR32Mem(0x03, R_RAX, R_VALS, reg_c_disp);
                },
                .clamp_i32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.loadR32(R_R9, R_VALS, db);
                    cb.cmpR32R32(R_RAX, R_R9);
                    cb.cmovccR32R32(0x4C, R_RAX, R_R9); // cmovl
                    cb.loadR32(R_R9, R_VALS, reg_c_disp);
                    cb.cmpR32R32(R_RAX, R_R9);
                    cb.cmovccR32R32(0x4F, R_RAX, R_R9); // cmovg
                },
            }
            cb.storeR64(R_VALS, ddst, R_RAX);
            return false;
        },
        regtypes.OP_ARRAY_SWAP_I32_IC => {
            if (ins.imm32 == 1) {
                try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k1 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k2 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(k1);
                cb.patchRel32Here(k2);
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.loadIdxR32(R_RAX, R_R10, R_R11);
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R11, R_RAX);
                return false;
            }
            if (ins.imm32 == 0 or ins.imm32 == 2 or ins.imm32 == 3) {
                // Verify index tags are i32 or u32
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const ti_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(ti_ok);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const tj_ok = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.patchRel32Here(tj_ok);
                // Verify GcArray header
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                // Bounds check indices
                cb.loadR32(R_R9, R_VALS, db);
                cb.cmpR32Mem(R_R9, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                cb.loadR32(R_R11, R_VALS, ddst);
                cb.cmpR32Mem(R_R11, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .deopt_mid);
                if (ins.imm32 == 0) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    return false;
                } else if (ins.imm32 == 2) {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    return false;
                } else {
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 11);
                    const is_f64 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    const k6 = cb.jccRel32(CC_E);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 7);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .deopt_mid);
                    cb.patchRel32Here(k6);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR32(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR32(R_RAX, R_R10, R_R11);
                    cb.storeIdxR32(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR32(R_R10, R_R11, R_RAX);
                    const sw_done = cb.jmpRel32();
                    cb.patchRel32Here(is_f64);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    cb.loadIdxR64(R_RAX, R_R10, R_R9);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                    cb.loadIdxR64(R_RAX, R_R10, R_R11);
                    cb.storeIdxR64(R_R10, R_R9, R_RAX);
                    cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
                    cb.storeIdxR64(R_R10, R_R11, R_RAX);
                    cb.patchRel32Here(sw_done);
                    return false;
                }
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.conv_scalar) => {
            const s16 = func.predecoded.fused_stream[pc];
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
            const static_dst = (s16.extra != 0);
            if (conv == .checked_to_f64) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const is_i32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                const is_u32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                const is_f64 = cb.jccRel32(CC_E);
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(is_u32);
                cb.loadR32(R_RAX, R_VALS, da); // zero-extends u32 -> 64-bit %rax!
                cb.b(0xF2);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC0); // cvtsi2sd %rax, %xmm0
                const cvt_done1 = cb.jmpRel32();
                cb.patchRel32Here(is_f64);
                cb.sseSdMem(0x10, 0, R_VALS, da);
                const cvt_done2 = cb.jmpRel32();
                cb.patchRel32Here(is_i32);
                cb.loadR32(R_R9, R_VALS, da);
                cb.b(0xF2);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC1); // cvtsi2sd %r9d, %xmm0
                cb.patchRel32Here(cvt_done1);
                cb.patchRel32Here(cvt_done2);
                cb.canonF64Xmm0AndStore(ddst);
                if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                return false;
            }
            if (conv == .checked_to_f32) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const is_i32 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                const is_f64 = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.sseSsMem(0x10, 0, R_VALS, da);
                const cvt_d1 = cb.jmpRel32();
                cb.patchRel32Here(is_f64);
                cb.b(0xF2);
                cb.rexOpt(0, 0, 0, R_VALS, false);
                cb.b(0x0F);
                cb.b(0x5A);
                cb.modrmDisp(0, R_VALS, da); // cvtsd2ss [r13 + da], %xmm0
                // Bail to cold_pure on NaN/Inf/f32-overflow so r01-t-narrow and NaN canon stay exact.
                cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0); // movd %xmm0, %eax
                cb.b(0x25); cb.u32le(0x7F80_0000); // and $0x7F800000, %eax
                cb.b(0x3D); cb.u32le(0x7F80_0000); // cmp $0x7F800000, %eax
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                const cvt_d2 = cb.jmpRel32();
                cb.patchRel32Here(is_i32);
                cb.loadR32(R_R9, R_VALS, da);
                cb.b(0xF3);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x2A);
                cb.b(0xC1); // cvtsi2ss %r9d, %xmm0
                cb.patchRel32Here(cvt_d1);
                cb.patchRel32Here(cvt_d2);
                cb.canonF32Xmm0AndStore(ddst);
                if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.super_br_if_eq_imm) => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_null = (s16.extra & 1) != 0;
            const invert = (s16.extra & 2) != 0;
            const is_u32 = (s16.extra & 4) != 0;
            const sa: i32 = @as(i32, s16.a) * 8;
            if (is_null) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32));
            } else {
                const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                const imm_cmp: i32 = if (is_u32) @bitCast(@as(u32, s16.b)) else @as(i32, @as(i16, @bitCast(s16.b)));
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, want_tag);
                const tag_miss = cb.jccRel32(CC_NE);
                cb.loadR32(R_R9, R_VALS, sa);
                cb.aluR32Imm(7, R_R9, imm_cmp);
                const take_off = cb.jccRel32(if (invert) CC_NE else CC_E);
                const no_take_off = cb.jmpRel32();
                cb.patchRel32Here(tag_miss);
                const tag_miss_jmp = if (invert) cb.jmpRel32() else 0;
                cb.patchRel32Here(no_take_off);
                // Fallthrough -> pc + 1
                const next_pc = pc + 1;
                cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                try cb.emitDeoptTgtJcc(alloc, CC_A, pc, bs, bc_cost, next_pc);
                const ft_end = cb.jmpRel32();
                cb.patchRel32Here(take_off);
                if (invert) cb.patchRel32Here(tag_miss_jmp);
                try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(s16.imm32));
                cb.patchRel32Here(ft_end);
            }
            return true;
        },
        @intFromEnum(Op.macro_branch_loop) => {
            const s16 = func.predecoded.fused_stream[pc];
            const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const tgt_pc: usize = s16.dst;
            if (sub == .fuel_inc_lt_br_i32) {
                try cb.emitFuelCheck(alloc, pc, bs, bc_cost);
                cb.loadR32(R_R9, R_VALS, sa);
                cb.aluR32Imm(0, R_R9, bc.unpackMacroImm29(s16.imm32));
                cb.storeR64(R_VALS, sa, R_R9);
                cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, tgt_pc);
                return true;
            }
            cb.loadR32(R_R9, R_VALS, sa);
            if (sub == .br_if_lt_imm_i32) {
                cb.aluR32Imm(7, R_R9, bc.unpackMacroImm29(s16.imm32));
                try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, CC_L, tgt_pc);
                return true;
            }
            cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
            const cc: u8 = switch (sub) {
                .br_if_lt_i32 => CC_L,
                .br_if_le_i32 => CC_LE,
                .br_if_ge_i32 => CC_GE,
                .br_if_gt_i32 => CC_G,
                .br_if_eq_i32 => CC_E,
                .br_if_ne_i32 => CC_NE,
                else => unreachable,
            };
            try cb.emitCondBranch(alloc, fn_idx, blocks, pc, bs, bc_cost, cc, tgt_pc);
            return true;
        },
        @intFromEnum(Op.scratch_span_get) => {
            const s16 = func.predecoded.fused_stream[pc];
            const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
            const static_dst = (s16.extra & 1) != 0;
            if ((s16.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) != 0) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                return true;
            }
            try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
            if (const_idx) {
                if (s16.imm32 < 0) {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                    return true;
                }
                cb.movImm32z(R_R9, @bitCast(s16.imm32));
            } else {
                const idx_is_static_int = s16.b >= func.param_count and
                    s16.b < func.predecoded.entry_tags.len and
                    func.predecoded.is_static_scalar.isSet(s16.b) and
                    (func.predecoded.entry_tags[s16.b] == .i32 or func.predecoded.entry_tags[s16.b] == .u32);
                if (!idx_is_static_int) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const oi = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                    cb.patchRel32Here(oi);
                }
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
            }
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const k_f64 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const k_i32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const k_u32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const k_f32 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const k_u8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
            const k_i8 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
            const k_bool = cb.jccRel32(CC_E);
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(k_bool);
            cb.loadIdxU8z(R_R9, R_R10, R_R9);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.testR32R32(R_R9, R_R9);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
            const ke_bool = cb.jmpRel32();
            cb.patchRel32Here(k_i8);
            cb.loadIdxI8Scale(R_RAX, R_R10, R_R9, 0);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            const ke_i8 = cb.jmpRel32();
            cb.patchRel32Here(k_u8);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
            const ke_u8 = cb.jmpRel32();
            cb.patchRel32Here(k_f64);
            cb.loadIdxR64(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            const ke_f64 = cb.jmpRel32();
            cb.patchRel32Here(k_i32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            const ke_i32 = cb.jmpRel32();
            cb.patchRel32Here(k_u32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
            const ke_u32 = cb.jmpRel32();
            cb.patchRel32Here(k_f32);
            cb.loadIdxR32(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, sdst, R_RAX);
            if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
            cb.patchRel32Here(ke_bool);
            cb.patchRel32Here(ke_i8);
            cb.patchRel32Here(ke_u8);
            cb.patchRel32Here(ke_f64);
            cb.patchRel32Here(ke_i32);
            cb.patchRel32Here(ke_u32);
            return false;
        },
        @intFromEnum(Op.const_f32) => {
            cb.movImm32z(R_RAX, @bitCast(ins.imm32));
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            return false;
        },
        @intFromEnum(Op.int_wrap) => {
            // Fast tag check for i32/u32; floats, undef/null, refs, and handles route to tag-safe cold_pure.
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const iw_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(iw_ok);
            switch (ins.imm32) {
                8 => {
                    cb.rexOpt(0, R_RAX, 0, R_VALS, false);
                    cb.b(0x0F);
                    cb.b(0xBE);
                    cb.modrmDisp(R_RAX, R_VALS, da); // movsbl
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
                -8 => {
                    cb.loadU8z(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                16 => {
                    cb.rexOpt(0, R_RAX, 0, R_VALS, false);
                    cb.b(0x0F);
                    cb.b(0xBF);
                    cb.modrmDisp(R_RAX, R_VALS, da); // movswl
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
                -16 => {
                    cb.loadU16z(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                -32 => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                },
                64 => {
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i64));
                },
                -64 => {
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u64));
                },
                else => {
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                },
            }
            return false;
        },
        @intFromEnum(Op.lt_u32) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            cb.setccR8(0x92, R_RAX); // setb
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.add_f64), @intFromEnum(Op.sub_f64), @intFromEnum(Op.mul_f64), @intFromEnum(Op.div_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const opb: u8 = switch (opc) {
                @intFromEnum(Op.add_f64) => 0x58,
                @intFromEnum(Op.sub_f64) => 0x5C,
                @intFromEnum(Op.mul_f64) => 0x59,
                else => 0x5E,
            };
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.sseSdMem(opb, 0, R_VALS, db);
            cb.canonF64Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.neg_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_VALS, da);
            cb.movImm64(R_R9, 0x8000_0000_0000_0000);
            cb.xorR64R64(R_RAX, R_R9);
            cb.b(0x66);
            cb.b(0x48);
            cb.b(0x0F);
            cb.b(0x6E);
            cb.b(0xC0); // movq %rax, %xmm0
            cb.canonF64Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            return false;
        },
        @intFromEnum(Op.lt_f64), @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const is_lt_le = (opc == @intFromEnum(Op.lt_f64) or opc == @intFromEnum(Op.le_f64));
            const is_strict = (opc == @intFromEnum(Op.lt_f64) or opc == @intFromEnum(Op.gt_f64));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.sseSdMem(0x10, 0, R_VALS, if (is_lt_le) db else da);
            cb.ucomisdMem(0, R_VALS, if (is_lt_le) da else db);
            cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.add_f32), @intFromEnum(Op.sub_f32), @intFromEnum(Op.mul_f32), @intFromEnum(Op.div_f32) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            const opb: u8 = switch (opc) {
                @intFromEnum(Op.add_f32) => 0x58,
                @intFromEnum(Op.sub_f32) => 0x5C,
                @intFromEnum(Op.mul_f32) => 0x59,
                else => 0x5E,
            };
            cb.sseSsMem(0x10, 0, R_VALS, da);
            cb.sseSsMem(opb, 0, R_VALS, db);
            cb.canonF32Xmm0AndStore(ddst);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            return false;
        },
        @intFromEnum(Op.strict_eq) => {
            const invert = ins.imm32 != 0;
            cb.xorR32R32(R_RAX, R_RAX);
            cb.loadU8z(R_R10, R_TAGS, @intCast(ins.a));
            cb.loadU8z(R_R11, R_TAGS, @intCast(ins.b));
            cb.cmpR32R32(R_R10, R_R11);
            const tag_ne = cb.jccRel32(CC_NE);
            // undefined(0), null(1)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
            const eq_const = cb.jccRel32(CC_BE);
            // f64(4)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.f64));
            const is_f64 = cb.jccRel32(CC_E);
            // bool(2), i32(3), u32(11)
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool));
            const is_i32_a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32));
            const is_i32_b = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(is_i32_a);
            cb.patchRel32Here(is_i32_b);
            cb.loadR32(R_R9, R_VALS, da);
            cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
            cb.setccR8(if (invert) 0x95 else 0x94, R_RAX);
            const eq_done_i = cb.jmpRel32();
            cb.patchRel32Here(is_f64);
            cb.sseSdMem(0x10, 0, R_VALS, da);
            cb.ucomisdMem(0, R_VALS, db);
            const f64_nan = cb.jccRel32(0x8A); // jp (unordered / NaN)
            cb.setccR8(if (invert) 0x95 else 0x94, R_RAX);
            const eq_done_f = cb.jmpRel32();
            cb.patchRel32Here(tag_ne);
            cb.patchRel32Here(f64_nan);
            cb.movImm32z(R_RAX, if (invert) 1 else 0);
            const eq_done_n = cb.jmpRel32();
            cb.patchRel32Here(eq_const);
            cb.movImm32z(R_RAX, if (invert) 0 else 1);
            cb.patchRel32Here(eq_done_i);
            cb.patchRel32Here(eq_done_f);
            cb.patchRel32Here(eq_done_n);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            return false;
        },
        @intFromEnum(Op.guard_fn_id) => {
            if (ins.b == @intFromEnum(bc.GuardFnMode.direct_fn_unpatched)) {
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.vtable_type_id)) {
                const want_tid: u32 = @bitCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_CODE_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.movImm32z(R_R9, 0xC3E0);
                cb.btR32R32(R_R9, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const not_c8 = cb.jccRel32(CC_B);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFFFF);
                const cmp_tid = cb.jmpRel32();
                cb.patchRel32Here(not_c8);
                cb.cmpMem32Imm32(R_R10, 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_R10, OFF_OBJ_TYPE_ID);
                cb.patchRel32Here(cmp_tid);
                cb.movImm32z(R_R9, want_tid);
                cb.cmpR64R64(R_RAX, R_R9);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            if (ins.b == @intFromEnum(bc.GuardFnMode.val_tag)) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @truncate(@as(u32, @bitCast(ins.imm32))));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_hot) => {
            const s16 = func.predecoded.fused_stream[pc];
            if (s16.imm32 >= 0 and @as(u32, @intCast(s16.imm32)) < mod.functions.len and fn_eligible[@intCast(s16.imm32)]) {
                try emitCallIntraSite(cb, alloc, @intCast(s16.imm32), s16.a, s16.b, s16.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_direct), @intFromEnum(Op.call_method) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            const target_idx: u32 = imm_u & regtypes.CALL_IMM_TARGET_MASK;
            if (target_idx < mod.functions.len and fn_eligible[target_idx]) {
                try emitCallIntraSite(cb, alloc, target_idx, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.call_vtable) => {
            if (ins.imm32 >= 0) {
                const ic_idx: u32 = @intCast(ins.imm32);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, @intFromPtr(mod));
                cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_CUR_MOD);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm64(R_RAX, epoch);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CODE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_R10, OFF_VM_HOT_PATCHES, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.movImm32z(R_RAX, ic_idx);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_VM_CF_VT_ICS_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R11, R_R10, OFF_VM_CF_VT_ICS);
                if (ic_idx != 0) {
                    cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VtableCallSiteIc));
                    cb.addR64R64(R_R11, R_RAX);
                }
                // Check managed ref tag + non-null receiver
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                // Extract type_id: CompactObj8 (hi32 >= 0xC000_0000) or full GcObject (bit63 == 0)
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                const is_c8 = cb.jccRel32(CC_AE);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_R9, R_R10, OFF_OBJ_TYPE_ID);
                const have_tid = cb.jmpRel32();
                cb.patchRel32Here(is_c8);
                cb.loadU16z(R_R9, R_R10, 0);
                cb.patchRel32Here(have_tid);
                // 8-way polymorphic IC lookup (epoch == 1, slot 0 + alt_type_ids[0..alt_count]).
                cb.cmpMem64Imm32(R_R11, OFF_VT_EPOCH, 1);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpR64Mem(R_R9, R_R11, OFF_VT_EXP_TID);
                const slot0_miss = cb.jccRel32(CC_NE);
                cb.loadR32(R_RAX, R_R11, OFF_VT_FN_IDX);
                cb.aluR32Imm(7, R_RAX, -1); // 0xFFFF_FFFF
                const slot0_hit = cb.jccRel32(CC_NE);
                cb.patchRel32Here(slot0_miss);
                cb.loadU8z(R_R10, R_R11, OFF_VT_ALT_COUNT);
                cb.testR32R32(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.aluR32Imm(7, R_R10, 7);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                var alt_hits: [7]u32 = undefined;
                inline for (0..7) |ak| {
                    cb.cmpR64Mem(R_R9, R_R11, OFF_VT_ALT_TIDS + @as(i32, ak) * 8);
                    const ak_ne = cb.jccRel32(CC_NE);
                    cb.loadR32(R_RAX, R_R11, OFF_VT_ALT_FN_IDXS + @as(i32, ak) * 4);
                    cb.aluR32Imm(7, R_RAX, -1);
                    alt_hits[ak] = cb.jccRel32(CC_NE);
                    cb.patchRel32Here(ak_ne);
                    if (ak < 6) {
                        cb.aluR32Imm(7, R_R10, @intCast(ak + 1));
                        try cb.emitColdJcc(alloc, CC_BE, pc, bs, bc_cost, .dispatch_bridge);
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                cb.patchRel32Here(slot0_hit);
                inline for (0..7) |ak| cb.patchRel32Here(alt_hits[ak]);
                try emitCallIntraSite(cb, alloc, null, ins.a, ins.b, ins.dst, pc, bs, bc_cost);
                return true;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.scratch_span_set) => {
            const s16 = func.predecoded.fused_stream[pc];
            const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
            const is_copy = s16.extra == super_mod.SCRATCH_SET_EXTRA_COPY_SPAN;
            if (!is_imm and !is_copy and s16.extra != 0 and s16.extra != super_mod.SCRATCH_SET_EXTRA_FUSED_IDX) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
                return true;
            }
            if (is_copy) {
                const src_span_reg: u8 = @intCast(s16.dst);
                const src_idx_reg: u16 = @intCast(s16.imm32);
                try cb.emitScratchLookup(alloc, src_span_reg, pc, bs, bc_cost);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(src_idx_reg));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const osi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(osi);
                cb.loadR32(R_R9, R_VALS, @as(i32, src_idx_reg) * 8);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                // Save src elem_kind in %xmm1
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC8); // movd %eax, %xmm1
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                // Load src element into %xmm0 (4B / 8B / 1B)
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const s4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const s4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                const s4c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                const s8a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
                const s8b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
                const s8c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const s1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                const s1b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(s1a);
                cb.patchRel32Here(s1b);
                cb.loadIdxU8z(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movd %eax, %xmm0
                const sld1 = cb.jmpRel32();
                cb.patchRel32Here(s8a);
                cb.patchRel32Here(s8b);
                cb.patchRel32Here(s8c);
                cb.loadIdxR64(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movq %rax, %xmm0
                const sld8 = cb.jmpRel32();
                cb.patchRel32Here(s4a);
                cb.patchRel32Here(s4b);
                cb.patchRel32Here(s4c);
                cb.loadIdxR32(R_RAX, R_R10, R_R9);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x6E);
                cb.b(0xC0); // movd %eax, %xmm0
                cb.patchRel32Here(sld1);
                cb.patchRel32Here(sld8);
                // Lookup dst span and verify mutability, bounds, and matching elem_kind
                try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const odi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(odi);
                cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
                cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
                cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                cb.b(0x66);
                cb.b(0x41);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xCB); // movd %xmm1, %r11d
                cb.cmpR32R32(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const d4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const d4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                const d4c = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
                const d8a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64);
                const d8b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64);
                const d8c = cb.jccRel32(CC_E);
                // 1B store
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const dce1 = cb.jmpRel32();
                cb.patchRel32Here(d8a);
                cb.patchRel32Here(d8b);
                cb.patchRel32Here(d8c);
                cb.b(0x66);
                cb.b(0x48);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movq %xmm0, %rax
                cb.storeIdxR64(R_R10, R_R9, R_RAX);
                const dce8 = cb.jmpRel32();
                cb.patchRel32Here(d4a);
                cb.patchRel32Here(d4b);
                cb.patchRel32Here(d4c);
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(dce1);
                cb.patchRel32Here(dce8);
                return false;
            }
            try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
            // Index tag must be i32 or u32 (skip check when static scalar proves it).
            const set_idx_static_int = s16.b >= func.param_count and
                s16.b < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(s16.b) and
                (func.predecoded.entry_tags[s16.b] == .i32 or func.predecoded.entry_tags[s16.b] == .u32);
            if (!set_idx_static_int) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                const oi = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(oi);
            }
            cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
            cb.cmpR32Mem(R_R9, R_R10, OFF_SCE_VIEW_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
            cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            if (is_imm) {
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                const k4a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                const k4b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
                const k1a = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.patchRel32Here(k1a);
                cb.movImm32z(R_RAX, @bitCast(s16.imm32));
                cb.storeIdxU8(R_R10, R_R9, R_RAX);
                const k_end = cb.jmpRel32();
                cb.patchRel32Here(k4a);
                cb.patchRel32Here(k4b);
                cb.movImm32z(R_RAX, @bitCast(s16.imm32));
                cb.storeIdxR32(R_R10, R_R9, R_RAX);
                cb.patchRel32Here(k_end);
                return false;
            }
            const sdst: i32 = @as(i32, s16.dst) * 8;
            // I32 / U32
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
            const k4a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
            const k4b = cb.jccRel32(CC_E);
            // F64
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            const k8f = cb.jccRel32(CC_E);
            // F32
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            const k4f = cb.jccRel32(CC_E);
            // U8 / I8
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
            const k1a = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            // 1B int
            cb.patchRel32Here(k1a);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti1 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(ti1);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.storeIdxU8(R_R10, R_R9, R_RAX);
            const ke1 = cb.jmpRel32();
            // 4B int
            cb.patchRel32Here(k4a);
            cb.patchRel32Here(k4b);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti4 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.patchRel32Here(ti4);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.storeIdxR32(R_R10, R_R9, R_RAX);
            const ke4 = cb.jmpRel32();
            // F32 (+qNaN canon)
            cb.patchRel32Here(k4f);
            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR32(R_RAX, R_VALS, sdst);
            cb.canonF32EaxToMem(R_R10, R_R9);
            const ke4f = cb.jmpRel32();
            // F64 (+qNaN canon)
            cb.patchRel32Here(k8f);
            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
            cb.loadR64(R_RAX, R_VALS, sdst);
            cb.canonF64RaxToMem(R_R10, R_R9);
            cb.patchRel32Here(ke1);
            cb.patchRel32Here(ke4);
            cb.patchRel32Here(ke4f);
            return false;
        },
        regtypes.OP_WARM_PURE_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.cmpR32R32(R_RAX, R_R9);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                    cb.aluR32Mem(opb, R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const sa_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sa_i);
                    cb.loadU8z(R_R9, R_TAGS, @intCast(s16.b));
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.i32));
                    const sb_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(sb_i);
                    const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                    cb.loadR32(R_R9, R_VALS, sb);
                    cb.aluR32Imm(7, R_R9, lim);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .trap_shift);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.movR32R32(R_CL_SCRATCH, R_R9);
                    const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                    cb.shiftR32Cl(ext, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.b(0xF7); cb.b(0xD0); // not %eax
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.int_wrap) => {
                    switch (s16.imm32) {
                        8, -8, 16, -16, 32, -32 => {},
                        else => {
                            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                            return true;
                        },
                    }
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(iw_i);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    switch (s16.imm32) {
                        8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                        else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.math_binary) => {
                    if (@as(u32, @bitCast(s16.imm32)) != @intFromEnum(bc.MathBinaryOp.imul)) {
                        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                        return true;
                    }
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.imulR32Mem(R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    return false;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        regtypes.OP_COLD_SIDECAR => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            switch (s16.op) {
                @intFromEnum(Op.neg_i32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.negR32(R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.neg_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.aluR32Imm(6, R_RAX, @bitCast(@as(u32, 0x8000_0000)));
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.canonF32Xmm0AndStore(sdst);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                    return false;
                },
                @intFromEnum(Op.div_i32), @intFromEnum(Op.rem_i32) => {
                    const is_rem = (s16.op == @intFromEnum(Op.rem_i32));
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_R9, R_VALS, sb);
                    cb.testR32R32(R_R9, R_R9);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.aluR32Imm(7, R_RAX, -2147483648);
                    const not_min = cb.jccRel32(CC_NE);
                    cb.aluR32Imm(7, R_R9, -1);
                    const not_m1 = cb.jccRel32(CC_NE);
                    if (is_rem) cb.xorR32R32(R_RAX, R_RAX);
                    const min_done = cb.jmpRel32();
                    cb.patchRel32Here(not_min);
                    cb.patchRel32Here(not_m1);
                    cb.b(0x99); // cdq
                    cb.idivR32(R_R9);
                    if (is_rem) cb.movR32R32(R_RAX, R_RDX);
                    cb.patchRel32Here(min_done);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.super_arith2) => {
                    const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                    const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
                    const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
                    const both_t0 = ((s16.extra >> 9) & 1) != 0;
                    const is_f64_0 = (ak0 == .add_f64 or ak0 == .sub_f64 or ak0 == .mul_f64);
                    const is_f64_1 = (ak1 == .add_f64 or ak1 == .sub_f64 or ak1 == .mul_f64);
                    if (is_f64_0 and is_f64_1) {
                        const sz: i32 = @as(i32, @intCast(s16.imm32)) * 8;
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        if (!both_t0) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(s16.imm32), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        }
                        cb.sseSdMem(0x10, 0, R_VALS, sa);
                        cb.emitSseArithStepF64(ak0, 0, sb);
                        if (both_t0) {
                            cb.emitSseArithStepF64RR(ak1, 0, 0);
                        } else if (lhs_is_t0) {
                            cb.emitSseArithStepF64(ak1, 0, sz);
                        } else {
                            cb.sseSdMem(0x10, 1, R_VALS, sz);
                            cb.emitSseArithStepF64RR(ak1, 1, 0);
                            cb.sseSdRR(0x10, 0, 1);
                        }
                        cb.canonF64Xmm0AndStore(sdst);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        return false;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.super_br_if_cmp_i32) => {
                    const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                    const invert = ((s16.extra >> 8) & 1) != 0;
                    if (s16.dst == 0xFFFF and (kind == .eq_strict or kind == .ne_strict)) {
                        const want_eq = (kind == .eq_strict) != invert;
                        cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
                        cb.loadU8z(R_R11, R_TAGS, @intCast(s16.b));
                        cb.cmpR32R32(R_R10, R_R11);
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.@"null"));
                        const is_nu = cb.jccRel32(CC_BE);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.bool));
                        const is_i32_a = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.i32));
                        const is_i32_b = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_R10, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                        cb.patchRel32Here(is_i32_a);
                        cb.patchRel32Here(is_i32_b);
                        cb.loadR32(R_R9, R_VALS, sa);
                        cb.aluR32Mem(0x3B, R_R9, R_VALS, sb);
                        const take_cmp = cb.jccRel32(if (want_eq) CC_E else CC_NE);
                        const ft1 = cb.jmpRel32();
                        cb.patchRel32Here(is_nu);
                        const take_nu = if (want_eq) cb.jmpRel32() else 0;
                        cb.patchRel32Here(ft1);
                        // Fallthrough -> pc + 1
                        const next_pc = pc + 1;
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                        cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
                        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
                        try cb.emitDeoptTgtJcc(alloc, CC_A, pc, bs, bc_cost, next_pc);
                        const ft_end = cb.jmpRel32();
                        cb.patchRel32Here(take_cmp);
                        if (want_eq) cb.patchRel32Here(take_nu);
                        try cb.emitBranchEnd(alloc, fn_idx, blocks, pc, bs, bc_cost, @intCast(s16.imm32));
                        cb.patchRel32Here(ft_end);
                        return true;
                    }
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
                @intFromEnum(Op.bit_not) => {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(a_i);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.b(0xF7); cb.b(0xD0); // not %eax
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.int_wrap) => {
                    switch (s16.imm32) {
                        8, -8, 16, -16, 32, -32 => {},
                        else => {
                            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                            return true;
                        },
                    }
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(iw_i);
                    cb.loadR32(R_RAX, R_VALS, sa);
                    switch (s16.imm32) {
                        8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                        -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                        -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                        else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                    }
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    return false;
                },
                @intFromEnum(Op.math_binary) => {
                    if (@as(u32, @bitCast(s16.imm32)) != @intFromEnum(bc.MathBinaryOp.imul)) {
                        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                        return true;
                    }
                    cb.loadR32(R_RAX, R_VALS, sa);
                    cb.imulR32Mem(R_RAX, R_VALS, sb);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                    const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                    const lhs_d = if (rev) sb else sa;
                    const rhs_d = if (rev) sa else sb;
                    cb.sseSsMem(0x10, 0, R_VALS, lhs_d);
                    cb.xorR32R32(R_RAX, R_RAX);
                    cb.ucomissMem(0, R_VALS, rhs_d);
                    // On x86 ucomiss, NaN sets CF=1,PF=1,ZF=1 so seta (0x97) / setae (0x93) return false for NaN!
                    cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                    cb.storeR64(R_VALS, sdst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    return false;
                },
                else => {
                    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
                    return true;
                },
            }
        },
        @intFromEnum(Op.vec_field_get) => {
            const imm_u: u32 = @bitCast(ins.imm32);
            if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0 and ins.b <= 3) {
                const vkind: u8 = @truncate(imm_u);
                const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                const exp_tag: u8 = 17 + vkind;
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x0F);
                cb.b(0x2E);
                cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B);
                cb.b(0x07); // jnp +7
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0xEB);
                cb.b(0x04); // jmp +4
                cb.b(0x66);
                cb.b(0x0F);
                cb.b(0x7E);
                cb.b(0xC0); // movd %xmm0, %eax
                cb.storeR64(R_VALS, ddst, R_RAX);
                if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                }
                return false;
            }
            if (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da + @as(i32, ins.b) * 4);
                // Canonicalize NaN -> 0x7fc00000 and zero-extend into 64-bit `vals[dst]`.
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                cb.b(0x7B); cb.b(0x05); // jnp +5
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        @intFromEnum(Op.vec_op) => {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) != 0) {
                const extra = func.predecoded.fused_stream[pc].extra;
                const dv: u8 = @truncate(extra);
                const a0v: u8 = @truncate(extra >> 8);
                const a1v: u8 = @truncate(extra >> 16);
                if ((vkind == rt_mod.vec_math.VEC_KIND_VEC3F or vkind == rt_mod.vec_math.VEC_KIND_VEC4F) and
                    (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL) and
                    ins.b >= 2 and dv != NO_REG8 and a0v != NO_REG8 and a1v != NO_REG8)
                {
                    const exp_tag: u8 = if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), exp_tag);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    cb.testMem64Imm32(R_VALS, (@as(i32, ins.a) + 1) * 8 + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                    // SSE2 packed addps/subps/mulps on 16B-aligned `fs.vregs` (zero FMA!)
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    // movaps xmm0, [r10 + a0v*16]
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x28);
                    cb.modrmDisp(0, R_R10, @as(i32, a0v) * 16);
                    // addps/subps/mulps xmm0, [r10 + a1v*16]
                    const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(ps_op);
                    cb.modrmDisp(0, R_R10, @as(i32, a1v) * 16);
                    // Canonicalize NaN lanes -> 0x7fc00000: xmm1 = (xmm0 == xmm0) mask; blend
                    cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                    cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0 (EQ -> all-1s if ordered)
                    cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                    cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                    cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                    cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                    // movaps [r10 + dv*16], xmm0
                    cb.rexOpt(0, 0, 0, R_R10, false);
                    cb.b(0x0F);
                    cb.b(0x29);
                    cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                    if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    }
                    // vals[dst] = VREG_INLINE_BIT | (fs.cur_vreg_base + dv)
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7)); // or rax, r9
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), exp_tag);
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC3F and ins.b >= 3 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..3) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec3f));
                    }
                    return false;
                } else if (base_op == rt_mod.vec_math.VEC_OP_VEC4F and ins.b >= 4 and dv != NO_REG8) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 3), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                    cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                    inline for (0..4) |lane| {
                        cb.loadR32(R_RAX, R_VALS, da + @as(i32, lane) * 8);
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0); // movd %eax, %xmm0
                        cb.b(0x0F); cb.b(0x2E); cb.b(0xC0); // ucomiss %xmm0, %xmm0
                        cb.b(0x7B); cb.b(0x05); // jnp +5
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.storeR32(R_R10, @as(i32, dv) * 16 + @as(i32, lane) * 4, R_RAX);
                    }
                    cb.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                    if (dv != 0) cb.aluR64Imm(0, R_RAX, dv);
                    cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                    cb.rexOpt(1, R_R9, 0, R_RAX, true);
                    cb.b(0x09);
                    cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if ((op_u & regtypes.VEC_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec4f));
                    }
                    return false;
                } else if (dv != NO_REG8 and (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL or
                    base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 or
                    base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS))
                {
                    const a2v: u8 = @truncate(extra >> 24);
                    const Sse = struct {
                        fn loadPs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x28);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storePs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x29);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opPsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn loadSs(c: *StencilCodeBuf, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x10);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn storeSs(c: *StencilCodeBuf, base: u8, disp: i32, xr: u8) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(0x11);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn opSsMem(c: *StencilCodeBuf, op_b: u8, xr: u8, base: u8, disp: i32) void {
                            c.b(0xF3);
                            c.rexOpt(0, xr, 0, base, false);
                            c.b(0x0F);
                            c.b(op_b);
                            c.modrmDisp(xr, base, disp);
                        }
                        fn canonXmm0(c: *StencilCodeBuf) void {
                            c.ssePsRR(0x28, 1, 0); // movaps xmm1, xmm0
                            c.b(0x0F); c.b(0xC2); c.b(0xC8); c.b(0x00); // cmpps xmm1, xmm0, 0
                            c.ssePsRR(0x54, 0, 1); // andps xmm0, xmm1
                            c.movImm32z(R_RAX, types.CANON_NAN_F32);
                            c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xD0); // movd xmm2, eax
                            c.shufPsRR(2, 2, 0x00);
                            c.ssePsRR(0x55, 1, 2); // andnps xmm1, xmm2
                            c.ssePsRR(0x56, 0, 1); // orps xmm0, xmm1
                        }
                        fn matColMulVec(c: *StencilCodeBuf, a0_off: i32, v_x: u8, out_disp: i32) void {
                            c.ssePsRR(0x28, 0, v_x);
                            c.shufPsRR(0, 0, 0x00);
                            opPsMem(c, 0x59, 0, R_R10, a0_off + 0);
                            c.ssePsRR(0x28, 1, v_x);
                            c.shufPsRR(1, 1, 0x55);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 16);
                            c.ssePsRR(0x58, 0, 1);
                            c.ssePsRR(0x28, 1, v_x);
                            c.shufPsRR(1, 1, 0xAA);
                            opPsMem(c, 0x59, 1, R_R10, a0_off + 32);
                            c.ssePsRR(0x28, 2, v_x);
                            c.shufPsRR(2, 2, 0xFF);
                            opPsMem(c, 0x59, 2, R_R10, a0_off + 48);
                            c.ssePsRR(0x58, 1, 2);
                            c.ssePsRR(0x58, 0, 1);
                            canonXmm0(c);
                            storePs(c, R_R10, out_disp, 0);
                        }
                        inline fn packDst(c: *StencilCodeBuf, d_v: u8, d_off: i32, dst_reg: u16, op_flags: u32, tag: ValTag) void {
                            c.loadR64(R_RAX, R_FS, OFF_FS_CUR_VREG_BASE);
                            if (d_v != 0) c.aluR64Imm(0, R_RAX, d_v);
                            c.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                            c.rexOpt(1, R_R9, 0, R_RAX, true);
                            c.b(0x09);
                            c.b(0xC0 | ((R_R9 & 7) << 3) | (R_RAX & 7));
                            c.storeR64(R_VALS, d_off, R_RAX);
                            if ((op_flags & regtypes.VEC_IMM_STATIC_DST) == 0) {
                                c.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(tag));
                            }
                        }
                    };
                    if (base_op == rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (dv < a0v or @as(u16, dv) >= @as(u16, a0v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16);
                        Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4_MUL and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                        (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.mat4f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        inline for (0..4) |col| {
                            Sse.loadPs(cb, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            Sse.matColMulVec(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                        dv != a0v and dv != a1v)
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        Sse.loadPs(cb, 4, R_R10, @as(i32, a0v) * 16); // xmm4 = q
                        Sse.loadPs(cb, 5, R_R10, @as(i32, a1v) * 16); // xmm5 = v
                        // q x v -> xmm0
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 5); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 3, 5); cb.shufPsRR(3, 3, 0xC9);
                        cb.ssePsRR(0x59, 2, 3);
                        cb.ssePsRR(0x5C, 0, 2);
                        // t = (q x v) * 2.0, saved to dst slot
                        cb.movImm32z(R_RAX, 0x4000_0000); // 2.0f
                        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD8); // movd xmm3, eax
                        cb.shufPsRR(3, 3, 0x00);
                        cb.ssePsRR(0x59, 0, 3);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        // q x t -> xmm0 (xmm3 = t)
                        cb.ssePsRR(0x28, 3, 0);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xC9);
                        cb.ssePsRR(0x59, 2, 1);
                        cb.ssePsRR(0x5C, 0, 2);
                        // r = (v + t * q.w) + (q x t)
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xFF);
                        cb.ssePsRR(0x59, 3, 2);
                        cb.ssePsRR(0x58, 5, 3);
                        cb.ssePsRR(0x58, 0, 5);
                        Sse.canonXmm0(cb);
                        Sse.storePs(cb, R_R10, @as(i32, dv) * 16, 0);
                        cb.storeImm32_32(R_R10, @as(i32, dv) * 16 + 12, 0);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .vec3f);
                        return false;
                    } else if (base_op == rt_mod.vec_math.VEC_OP_MAT4F_TRS and ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                        (@as(u16, dv) + 4 <= a0v or @as(u16, dv) >= @as(u16, a0v) + 1) and
                        (@as(u16, dv) + 4 <= a1v or @as(u16, dv) >= @as(u16, a1v) + 1) and
                        (@as(u16, dv) + 4 <= a2v or @as(u16, dv) >= @as(u16, a2v) + 1))
                    {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.quatf));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 2), @intFromEnum(ValTag.vec3f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 12, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.testMem64Imm32(R_VALS, da + 20, 0x8000_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_op_vreg);
                        cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                        const tb: i32 = @as(i32, a0v) * 16;
                        const qb: i32 = @as(i32, a1v) * 16;
                        const sb: i32 = @as(i32, a2v) * 16;
                        const db_v: i32 = @as(i32, dv) * 16;
                        // xmm4 = q, xmm5 = q + q (x2, y2, z2, w2)
                        Sse.loadPs(cb, 4, R_R10, qb);
                        cb.ssePsRR(0x28, 5, 4);
                        cb.ssePsRR(0x58, 5, 4);
                        // Store q*q2 temp products in [dv+0..64] temporarily? Better: compute directly into xmm0..3!
                        // Helper: mul2(xr, q_lane, q2_lane) = q[q_lane] * (q[q2_lane] + q[q2_lane])
                        const Trs = struct {
                            inline fn mul2(c: *StencilCodeBuf, xr: u8, qbase: i32, la: i32, lb: i32) void {
                                Sse.loadSs(c, xr, R_R10, qbase + lb * 4);
                                c.sseSsRR(0x58, xr, xr);
                                Sse.opSsMem(c, 0x59, xr, R_R10, qbase + la * 4);
                            }
                            inline fn oneSubSum(c: *StencilCodeBuf, qbase: i32, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                // xmm0 = 1.0 - (q[a0]*q2[a1] + q[b0]*q2[b1])
                                mul2(c, 1, qbase, a0, a1);
                                mul2(c, 2, qbase, b0, b1);
                                c.sseSsRR(0x58, 1, 2);
                                c.movImm32z(R_RAX, 0x3F80_0000);
                                c.b(0x66); c.b(0x0F); c.b(0x6E); c.b(0xC0); // movd xmm0, eax
                                c.sseSsRR(0x5C, 0, 1);
                            }
                            inline fn sumOrSub(c: *StencilCodeBuf, qbase: i32, is_sub: bool, a0: i32, a1: i32, b0: i32, b1: i32) void {
                                mul2(c, 0, qbase, a0, a1);
                                mul2(c, 1, qbase, b0, b1);
                                c.sseSsRR(if (is_sub) 0x5C else 0x58, 0, 1);
                            }
                            inline fn scaleStore(c: *StencilCodeBuf, sbase: i32, slane: i32, ddisp: i32) void {
                                Sse.opSsMem(c, 0x59, 0, R_R10, sbase + slane * 4);
                                Sse.storeSs(c, R_R10, ddisp, 0);
                            }
                        };
                        // c0 = ((1-(yy+zz))*sx, (xy+wz)*sx, (xz-wy)*sx, 0)
                        Trs.oneSubSum(cb, qb, 1, 1, 2, 2); Trs.scaleStore(cb, sb, 0, db_v + 0);
                        Trs.sumOrSub(cb, qb, false, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 0, db_v + 4);
                        Trs.sumOrSub(cb, qb, true, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 0, db_v + 8);
                        cb.storeImm32_32(R_R10, db_v + 12, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 0); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 0, 0);
                        // c1 = ((xy-wz)*sy, (1-(xx+zz))*sy, (yz+wx)*sy, 0)
                        Trs.sumOrSub(cb, qb, true, 0, 1, 3, 2); Trs.scaleStore(cb, sb, 1, db_v + 16);
                        Trs.oneSubSum(cb, qb, 0, 0, 2, 2); Trs.scaleStore(cb, sb, 1, db_v + 20);
                        Trs.sumOrSub(cb, qb, false, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 1, db_v + 24);
                        cb.storeImm32_32(R_R10, db_v + 28, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 16); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 16, 0);
                        // c2 = ((xz+wy)*sz, (yz-wx)*sz, (1-(xx+yy))*sz, 0)
                        Trs.sumOrSub(cb, qb, false, 0, 2, 3, 1); Trs.scaleStore(cb, sb, 2, db_v + 32);
                        Trs.sumOrSub(cb, qb, true, 1, 2, 3, 0); Trs.scaleStore(cb, sb, 2, db_v + 36);
                        Trs.oneSubSum(cb, qb, 0, 0, 1, 1); Trs.scaleStore(cb, sb, 2, db_v + 40);
                        cb.storeImm32_32(R_R10, db_v + 44, 0);
                        Sse.loadPs(cb, 0, R_R10, db_v + 32); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 32, 0);
                        // c3 = (t.x, t.y, t.z, 1.0)
                        Sse.loadPs(cb, 0, R_R10, tb); Sse.canonXmm0(cb); Sse.storePs(cb, R_R10, db_v + 48, 0);
                        cb.storeImm32_32(R_R10, db_v + 60, 0x3F80_0000);
                        Sse.packDst(cb, dv, ddst, ins.dst, op_u, .mat4f);
                        return false;
                    }
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .vec_op_vreg);
                return true;
            }
            if (base_op == rt_mod.vec_math.VEC_OP_VEC2F and ins.b >= 2) {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.loadR32(R_RAX, R_VALS, da);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.movR32R32(R_R9, R_RAX);
                cb.loadR32(R_RAX, R_VALS, da + 8);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
                cb.b(0x0F); cb.b(0x2E); cb.b(0xC0);
                cb.b(0x7B); cb.b(0x05);
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.storeR32(R_VALS, ddst, R_R9);
                cb.storeR32(R_VALS, ddst + 4, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b >= 2 and
                (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL))
            {
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
                // movq xmm0, [r13 + da]; movq xmm1, [r13 + da + 8]
                cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da);
                cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
                const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                cb.b(0x0F); cb.b(ps_op); cb.b(0xC1); // addps/subps/mulps xmm0, xmm1
                cb.b(0x0F); cb.b(0x28); cb.b(0xC8); // movaps xmm1, xmm0
                cb.b(0x0F); cb.b(0xC2); cb.b(0xC8); cb.b(0x00); // cmpps xmm1, xmm0, 0
                cb.b(0x0F); cb.b(0x54); cb.b(0xC1); // andps xmm0, xmm1
                cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xD0); // movd xmm2, eax
                cb.b(0x0F); cb.b(0xC6); cb.b(0xD2); cb.b(0x00); // shufps xmm2, xmm2, 0
                cb.b(0x0F); cb.b(0x55); cb.b(0xCA); // andnps xmm1, xmm2
                cb.b(0x0F); cb.b(0x56); cb.b(0xC1); // orps xmm0, xmm1
                cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        regtypes.OP_VEC_MOV => {
            const packed_v: u32 = @bitCast(ins.imm32);
            const dv: u16 = @truncate(packed_v);
            if (dv != reg_file_mod.NO_VREG) {
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                // Check if tag in [vec3f..mat4f] (18..21); if not, do scalar copy.
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
                const sc1 = cb.jccRel32(CC_B);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const sc2 = cb.jccRel32(CC_A);
                // Wide vector: must be inline vreg handle, else cold exit.
                cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .vec_mov_vreg);
                cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
                cb.loadR64(R_CL_SCRATCH, R_FS, OFF_FS_CUR_VREG_BASE);
                cb.loadR64(R_R11, R_VALS, da);
                cb.b(0x49); cb.b(0xD1); cb.b(0xE3); // shl r11, 1
                cb.b(0x49); cb.b(0xD1); cb.b(0xEB); // shr r11, 1
                cb.b(0x49); cb.b(0x29); cb.b(0xCB); // sub r11, rcx
                cb.b(0x49); cb.b(0xC1); cb.b(0xE3); cb.b(0x04); // shl r11, 4
                cb.b(0x4D); cb.b(0x01); cb.b(0xD3); // add r11, r10
                cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, 0);
                cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16);
                cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
                const not_mat4 = cb.jccRel32(CC_NE);
                inline for (1..4) |k| {
                    cb.rexOpt(0, 0, 0, R_R11, false); cb.b(0x0F); cb.b(0x28); cb.modrmDisp(0, R_R11, @as(i32, k) * 16);
                    cb.rexOpt(0, 0, 0, R_R10, false); cb.b(0x0F); cb.b(0x29); cb.modrmDisp(0, R_R10, @as(i32, dv) * 16 + @as(i32, k) * 16);
                }
                cb.patchRel32Here(not_mat4);
                if (dv != 0) cb.aluR64Imm(0, R_CL_SCRATCH, dv);
                cb.movImm64(R_R9, reg_file_mod.VREG_INLINE_BIT);
                cb.rexOpt(1, R_R9, 0, R_CL_SCRATCH, true);
                cb.b(0x09);
                cb.b(0xC0 | ((R_R9 & 7) << 3) | (R_CL_SCRATCH & 7));
                cb.storeR64(R_VALS, ddst, R_CL_SCRATCH);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                const done_wide = cb.jmpRel32();
                cb.patchRel32Here(sc1);
                cb.patchRel32Here(sc2);
                cb.loadR64(R_R9, R_VALS, da);
                cb.storeR64(R_VALS, ddst, R_R9);
                cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                cb.patchRel32Here(done_wide);
                return false;
            }
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.vec3f));
            const non_w1 = cb.jccRel32(CC_B);
            cb.b(0x83); cb.b(0xF8); cb.b(@intFromEnum(ValTag.mat4f));
            const non_w2 = cb.jccRel32(CC_A);
            cb.testMem64Imm32(R_VALS, da + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .vec_mov_vreg);
            cb.patchRel32Here(non_w1);
            cb.patchRel32Here(non_w2);
            cb.loadR64(R_R9, R_VALS, da);
            cb.storeR64(R_VALS, ddst, R_R9);
            cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
            return false;
        },
        regtypes.OP_ARRAY_GET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(ti_ok);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
            cb.loadR64(R_R10, R_VALS, sa);
            cb.loadR32(R_R11, R_VALS, sb);
            const g_ret_po = cb.leaRipRel(R_R9);
            cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_R9);
            cb.jmpRel32Off(cb.thunk_arr_span_get);
            cb.patchRel32Here(g_ret_po);
            cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.storeR64(R_VALS, sdst, R_RAX);
            cb.storeU8(R_TAGS, @intCast(s16.dst), R_R10);
            return false;
        },
        regtypes.OP_ARRAY_SET_IC => {
            const s16 = func.predecoded.fused_stream[pc];
            const sa: i32 = @as(i32, s16.a) * 8;
            const sb: i32 = @as(i32, s16.b) * 8;
            const sdst: i32 = @as(i32, s16.dst) * 8;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ti_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(ti_ok);
            const s_ret_po = cb.leaRipRel(R_RAX);
            cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
            // Pack r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
            cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
            cb.shlR64Imm8(R_R10, 40);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
            cb.shlR64Imm8(R_RAX, 32);
            cb.orR64R64(R_R10, R_RAX);
            cb.loadR32(R_R11, R_VALS, sb);
            cb.orR64R64(R_R11, R_R10);
            cb.loadR64(R_R10, R_VALS, sa);
            cb.loadR64(R_RAX, R_VALS, sdst);
            cb.jmpRel32Off(cb.thunk_arr_span_set);
            cb.patchRel32Here(s_ret_po);
            cb.testR32R32(R_R11, R_R11);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            return false;
        },
        @intFromEnum(Op.str_len) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.string));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            return false;
        },
        @intFromEnum(Op.str_char_code_at), @intFromEnum(Op.str_view_byte_at) => {
            const is_char = (opc == @intFromEnum(Op.str_char_code_at));
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.string));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.string_obj));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            if (is_char) {
                cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_OBJ_BYTES_LEN);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            }
            cb.loadR32(R_R9, R_VALS, db);
            cb.cmpR64Mem(R_R9, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R10, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), if (is_char) @intFromEnum(ValTag.i32) else @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.array_push) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
            cb.aluR64Imm(7, R_RAX, 6); // i32
            const pk_i32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 3); // bool
            const pk_bool = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 1); // u8
            const pk_u8 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 7); // u32
            const pk_u32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 8); // f32
            const pk_f32 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 11); // f64
            const pk_f64 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 12); // packed_ref
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            // packed_ref push (matches execArrayPushTypedLeaf + canWriteEdgeLeaf)
            cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.cmpR64Mem(R_R9, R_R10, OFF_OBJ_EDGES_LEN);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
            const pref_null = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            // Generational barrier: allow only young parent or already-remembered old parent.
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
            const pref_ok = cb.jccRel32(CC_E);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_IN_REM_SET, 0);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            const pref_store = cb.jmpRel32();
            cb.patchRel32Here(pref_null);
            cb.xorR32R32(R_RAX, R_RAX);
            cb.patchRel32Here(pref_ok);
            cb.patchRel32Here(pref_store);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_EDGES_PTR);
            cb.storeIdxR64(R_R11, R_R9, R_RAX);
            const pd_pref = cb.jmpRel32();
            // f64 push
            cb.patchRel32Here(pk_f64);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 3);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.canonF64RaxToMem(R_R11, R_R9);
            const pd_f64 = cb.jmpRel32();
            // f32 push
            cb.patchRel32Here(pk_f32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.canonF32EaxToMem(R_R11, R_R9);
            const pd_f32 = cb.jmpRel32();
            // u32 push
            cb.patchRel32Here(pk_u32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pd_u32 = cb.jmpRel32();
            // u8 push
            cb.patchRel32Here(pk_u8);
            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            const pu8_ok = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.patchRel32Here(pu8_ok);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pd_u8 = cb.jmpRel32();
            // bool push
            cb.patchRel32Here(pk_bool);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.bool));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR64(R_RAX, R_VALS, db);
            cb.testR64R64(R_RAX, R_RAX);
            cb.setccR8(0x95, R_RAX);
            cb.andR32Imm32(R_RAX, 1);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pd_bool = cb.jmpRel32();
            // i32 push
            cb.patchRel32Here(pk_i32);
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.b), @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.leaR64(R_R11, R_R9, 1);
            cb.shlR64Imm8(R_R11, 2);
            cb.cmpR64Mem(R_R11, R_R10, OFF_OBJ_BYTES_LEN);
            try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadR32(R_RAX, R_VALS, db);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            cb.patchRel32Here(pd_pref);
            cb.patchRel32Here(pd_f64);
            cb.patchRel32Here(pd_f32);
            cb.patchRel32Here(pd_u32);
            cb.patchRel32Here(pd_u8);
            cb.patchRel32Here(pd_bool);
            cb.aluR32Imm(0, R_R9, 1);
            cb.storeR32(R_R10, OFF_OBJ_AUX_U32, R_R9);
            cb.storeR64(R_VALS, ddst, R_R9);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            return false;
        },
        @intFromEnum(Op.array_pop) => {
            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR64(R_R10, R_VALS, da);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            cb.loadR32(R_R9, R_R10, OFF_OBJ_AUX_U32);
            cb.testR32R32(R_R9, R_R9);
            try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
            cb.aluR32Imm(5, R_R9, 1); // last = len - 1
            cb.loadR64(R_RAX, R_R10, OFF_OBJ_AUX_U64);
            cb.aluR64Imm(7, R_RAX, 12);
            const pop_k12 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 6);
            const pop_k6 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 7);
            const pop_k7 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 8);
            const pop_k8 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 11);
            const pop_k11 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 1);
            const pop_k1 = cb.jccRel32(CC_E);
            cb.aluR64Imm(7, R_RAX, 3);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
            // bool (3)
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R11, R_R9);
            cb.testR32R32(R_RAX, R_RAX);
            cb.setccR8(0x95, R_RAX);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pop_done_3 = cb.jmpRel32();
            // u8 (1)
            cb.patchRel32Here(pop_k1);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxU8z(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxU8(R_R11, R_R9, R_RAX);
            const pop_done_1 = cb.jmpRel32();
            // f64 (11)
            cb.patchRel32Here(pop_k11);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR64(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR64(R_R11, R_R9, R_RAX);
            const pop_done_11 = cb.jmpRel32();
            // i32 (6) / u32 (7) / f32 (8)
            cb.patchRel32Here(pop_k6);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_6 = cb.jmpRel32();
            cb.patchRel32Here(pop_k7);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_7 = cb.jmpRel32();
            cb.patchRel32Here(pop_k8);
            cb.loadR64(R_R11, R_R10, OFF_OBJ_BYTES_PTR);
            cb.loadIdxR32(R_RAX, R_R11, R_R9);
            cb.storeR64(R_VALS, ddst, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
            cb.xorR32R32(R_RAX, R_RAX);
            cb.storeIdxR32(R_R11, R_R9, R_RAX);
            const pop_done_8 = cb.jmpRel32();
            // packed_ref (12)
            cb.patchRel32Here(pop_k12);
            if (func.predecoded.is_pure_scalar_frame or !func.predecoded.may_hold_ref.isSet(ins.dst)) {
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            } else {
                cb.loadR64(R_R11, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R11, R_R9);
                cb.testR64R64(R_RAX, R_RAX);
                const pop_null = cb.jccRel32(CC_E);
                cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                cb.xorR32R32(R_RAX, R_RAX);
                cb.storeIdxR64(R_R11, R_R9, R_RAX);
                const pop_nonnull_done = cb.jmpRel32();
                cb.patchRel32Here(pop_null);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                cb.patchRel32Here(pop_nonnull_done);
            }
            cb.patchRel32Here(pop_done_3);
            cb.patchRel32Here(pop_done_1);
            cb.patchRel32Here(pop_done_11);
            cb.patchRel32Here(pop_done_6);
            cb.patchRel32Here(pop_done_7);
            cb.patchRel32Here(pop_done_8);
            cb.storeR32(R_R10, OFF_OBJ_AUX_U32, R_R9);
            return false;
        },
        @intFromEnum(Op.array_new) => {
            // Inline empty PACKED_REF array (`kind == 12`, `elem_count == 0`, `edges_cap = 10`) nursery bump.
            if (ins.b == 0 and ins.imm32 == 12 and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(ins.dst)) {
                const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
                const edges_cap: usize = 10;
                const layout_total: usize = comptime std.mem.alignForward(usize, hdr_size + edges_cap * @sizeOf(?*gc_mod.GcObject), 8);
                cb.cmpMem8Imm8(R_FS, OFF_FS_CUR_PURE, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.loadR64(R_RAX, R_FS, OFF_FS_NURSERY_CUR);
                cb.leaR64(R_R9, R_RAX, @intCast(layout_total));
                cb.cmpR64Mem(R_R9, R_FS, OFF_FS_EFF_NURSERY_LIMIT);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
                // Zero-fill entire GcObject header + 10 edge slots.
                cb.xorR32R32(R_R10, R_R10);
                cb.movR64R64(R_R11, R_RAX);
                const z_top = cb.pos;
                cb.storeR64(R_R11, 0, R_R10);
                cb.aluR64Imm(0, R_R11, 8);
                cb.cmpR64R64(R_R11, R_R9);
                cb.b(0x72); // jb rel8
                const z_rel8: i8 = @intCast(@as(isize, @intCast(z_top)) - @as(isize, @intCast(cb.pos + 1)));
                cb.b(@bitCast(z_rel8));
                // Populate unique non-compact id from `fs.vm.rt.gc.next_id`.
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.loadR64(R_R10, R_R10, OFF_VM_RT);
                cb.loadR64(R_R11, R_R10, OFF_RT_GC_NEXT_ID);
                cb.storeR64(R_RAX, OFF_OBJ_ID, R_R11);
                cb.aluR64Imm(0, R_R11, 1);
                cb.storeR64(R_R10, OFF_RT_GC_NEXT_ID, R_R11);
                // Initialize non-zero GcObject fields (matches `allocNurseryFullFast`).
                cb.storeImm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                cb.storeImm8(R_RAX, OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
                cb.storeImm8(R_RAX, OFF_OBJ_COLOR, @intFromEnum(gc_mod.MarkColor.white));
                cb.storeImm8(R_RAX, OFF_OBJ_ALLOC_MODE, @intFromEnum(gc_mod.AllocMode.nursery));
                cb.storeImm32_64(R_RAX, OFF_OBJ_SCALARS_PTR, 8);
                cb.leaR64(R_R10, R_RAX, @intCast(hdr_size));
                cb.storeR64(R_RAX, OFF_OBJ_EDGES_PTR, R_R10);
                cb.storeImm32_64(R_RAX, OFF_OBJ_EDGES_LEN, @intCast(edges_cap));
                cb.storeImm32_64(R_RAX, OFF_OBJ_BYTES_PTR, 8);
                cb.storeImm32_64(R_RAX, OFF_OBJ_AUX_U64, 12);
                cb.storeImm32_64(R_RAX, OFF_OBJ_APPROX_BYTES, @intCast(layout_total));
                // Commit nursery bump + young list append + fast_alloc_count.
                cb.storeR64(R_FS, OFF_FS_NURSERY_CUR, R_R9);
                cb.loadR64(R_R9, R_FS, OFF_FS_YOUNG_PTR);
                cb.loadR64(R_R10, R_FS, OFF_FS_YOUNG_LEN);
                cb.storeIdxR64(R_R9, R_R10, R_RAX);
                cb.aluR64Imm(0, R_R10, 1);
                cb.storeR64(R_FS, OFF_FS_YOUNG_LEN, R_R10);
                cb.loadR32(R_R10, R_FS, OFF_FS_FAST_ALLOC_COUNT);
                cb.aluR32Imm(0, R_R10, 1);
                cb.storeR32(R_FS, OFF_FS_FAST_ALLOC_COUNT, R_R10);
                cb.storeR64(R_VALS, ddst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.array));
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
        @intFromEnum(Op.field_get), @intFromEnum(Op.field_set) => {
            const is_set = (opc == @intFromEnum(Op.field_set));
            const miss_slot: IslandSlot = if (is_set) .field_set_miss else .field_get_miss;
            // Polymorphic layout-uniform CompactObj8 cluster inline fast path (handles base-class fields across subclasses).
            const fidx: usize = ins.b;
            const ClusterSig = struct { word_offset: u16, is_edge: u8, tag_byte: u8 };
            var best_sig: ClusterSig = .{ .word_offset = 0, .is_edge = 0, .tag_byte = 0 };
            var best_tids: [8]u32 = @splat(0);
            var best_cnt: usize = 0;
            for (mod.compact_descs) |*cand| {
                if (!cand.eligible or fidx >= cand.fields.len) continue;
                const fm = cand.fields[fidx];
                const sig = ClusterSig{
                    .word_offset = fm.word_offset,
                    .is_edge = fm.is_edge,
                    .tag_byte = @intFromEnum(fm.static_tag),
                };
                var tids: [8]u32 = @splat(0);
                var cnt: usize = 0;
                for (mod.compact_descs) |*d| {
                    if (!d.eligible or fidx >= d.fields.len) continue;
                    const dfm = d.fields[fidx];
                    if (dfm.word_offset == sig.word_offset and dfm.is_edge == sig.is_edge and @intFromEnum(dfm.static_tag) == sig.tag_byte) {
                        if (cnt < tids.len) {
                            tids[cnt] = @as(u32, d.type_id16) | (@as(u32, d.shape) << 24);
                            cnt += 1;
                        }
                    }
                }
                if (cnt > best_cnt) {
                    best_cnt = cnt;
                    best_sig = sig;
                    best_tids = tids;
                }
            }
            if (best_cnt > 0 and (!is_set or best_sig.is_edge != 0 or best_sig.tag_byte != @intFromEnum(ValTag.@"undefined"))) {
                try cb.emitCheckManagedRefTagSafe(alloc, ins.a, pc, bs, bc_cost, miss_slot);
                cb.loadR64(R_R10, R_VALS, da);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, miss_slot);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, miss_slot);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                var hits: [8]u32 = undefined;
                for (0..best_cnt) |ci| {
                    cb.aluR32Imm(7, R_RAX, @bitCast(best_tids[ci]));
                    hits[ci] = cb.jccRel32(CC_E);
                }
                try cb.emitColdJmp(alloc, pc, bs, bc_cost, miss_slot);
                for (0..best_cnt) |ci| cb.patchRel32Here(hits[ci]);
                const woff_disp: i32 = @as(i32, best_sig.word_offset) * 8;
                if (!is_set) {
                    cb.loadR64(R_RAX, R_R10, woff_disp);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    if (best_sig.is_edge != 0) {
                        cb.movImm32z(R_R9, best_sig.tag_byte);
                        cb.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
                        cb.testR64R64(R_RAX, R_RAX);
                        cb.cmovccR32R32(0x44, R_R9, R_R11);
                        cb.storeU8(R_TAGS, @intCast(ins.dst), R_R9);
                    } else {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), best_sig.tag_byte);
                    }
                    return false;
                }
                if (best_sig.is_edge != 0) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.dst));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                    const is_n = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, best_sig.tag_byte);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                    cb.loadR64(R_R11, R_VALS, ddst);
                    const have_c = cb.jmpRel32();
                    cb.patchRel32Here(is_n);
                    cb.xorR32R32(R_R11, R_R11);
                    cb.patchRel32Here(have_c);
                    cb.testMem8Imm8(R_R10, 2, 0x01);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                    cb.cmpMem8Imm8(R_FS, OFF_FS_MAJOR_MARKING, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .write_barrier_slow);
                    cb.storeR64(R_R10, woff_disp, R_R11);
                    return false;
                }
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), best_sig.tag_byte);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
                if (best_sig.tag_byte == @intFromEnum(ValTag.f64)) {
                    cb.sseSdMem(0x10, 0, R_VALS, ddst);
                    cb.ucomisdRR(0, 0);
                    const nn = cb.jccRel32(0x8B);
                    cb.movImm64(R_RAX, types.CANON_NAN_F64);
                    const nd = cb.jmpRel32();
                    cb.patchRel32Here(nn);
                    cb.loadR64(R_RAX, R_VALS, ddst);
                    cb.patchRel32Here(nd);
                } else if (best_sig.tag_byte == @intFromEnum(ValTag.f32)) {
                    cb.sseSsMem(0x10, 0, R_VALS, ddst);
                    cb.ucomissRR(0, 0);
                    const nn = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    const nd = cb.jmpRel32();
                    cb.patchRel32Here(nn);
                    cb.loadR32(R_RAX, R_VALS, ddst);
                    cb.patchRel32Here(nd);
                } else if (best_sig.tag_byte == @intFromEnum(ValTag.i32) or best_sig.tag_byte == @intFromEnum(ValTag.u32)) {
                    cb.loadR32(R_RAX, R_VALS, ddst);
                } else {
                    cb.loadR64(R_RAX, R_VALS, ddst);
                }
                cb.storeR64(R_R10, woff_disp, R_RAX);
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, miss_slot);
            return true;
        },
        @intFromEnum(Op.map_get) => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .map_get_slow);
            return true;
        },
        @intFromEnum(Op.set_has) => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .set_has_slow);
            return true;
        },
        @intFromEnum(Op.byte_op) => {
            const bc_mod = rt_mod.binary_codec;
            const s16 = func.predecoded.fused_stream[pc];
            const bop: u16 = @truncate(@as(u32, @bitCast(s16.imm32)));
            const is_write = switch (bop) {
                bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8,
                bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE,
                bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE,
                bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => true,
                else => false,
            };
            const width: u32 = switch (bop) {
                bc_mod.BYTE_OP_READ_U8, bc_mod.BYTE_OP_READ_I8, bc_mod.BYTE_OP_WRITE_U8, bc_mod.BYTE_OP_WRITE_I8 => 1,
                bc_mod.BYTE_OP_READ_U16_LE, bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_LE, bc_mod.BYTE_OP_READ_I16_BE,
                bc_mod.BYTE_OP_WRITE_U16_LE, bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_LE, bc_mod.BYTE_OP_WRITE_I16_BE,
                => 2,
                bc_mod.BYTE_OP_READ_I32_LE, bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_LE, bc_mod.BYTE_OP_READ_U32_BE,
                bc_mod.BYTE_OP_READ_F32_LE, bc_mod.BYTE_OP_READ_F32_BE,
                bc_mod.BYTE_OP_WRITE_I32_LE, bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_LE, bc_mod.BYTE_OP_WRITE_U32_BE,
                bc_mod.BYTE_OP_WRITE_F32_LE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => 4,
                else => 0,
            };
            const is_be = switch (bop) {
                bc_mod.BYTE_OP_READ_U16_BE, bc_mod.BYTE_OP_READ_I16_BE,
                bc_mod.BYTE_OP_READ_I32_BE, bc_mod.BYTE_OP_READ_U32_BE, bc_mod.BYTE_OP_READ_F32_BE,
                bc_mod.BYTE_OP_WRITE_U16_BE, bc_mod.BYTE_OP_WRITE_I16_BE,
                bc_mod.BYTE_OP_WRITE_I32_BE, bc_mod.BYTE_OP_WRITE_U32_BE, bc_mod.BYTE_OP_WRITE_F32_BE,
                => true,
                else => false,
            };
            const is_f32 = (bop == bc_mod.BYTE_OP_READ_F32_LE or bop == bc_mod.BYTE_OP_READ_F32_BE or
                bop == bc_mod.BYTE_OP_WRITE_F32_LE or bop == bc_mod.BYTE_OP_WRITE_F32_BE);
            const is_signed = (bop == bc_mod.BYTE_OP_READ_I8 or bop == bc_mod.BYTE_OP_READ_I16_LE or
                bop == bc_mod.BYTE_OP_READ_I16_BE or bop == bc_mod.BYTE_OP_READ_I32_LE or bop == bc_mod.BYTE_OP_READ_I32_BE);
            if (width != 0 and (!is_write or s16.b != 0xFFFF)) {
                // Validate cursor tag (`byte_reader` or `byte_writer`) and resolve `ByteCursorSlot` in `vm.rt.byte_cursors`.
                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_reader));
                const ok_br = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.byte_writer));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.patchRel32Here(ok_br);
                cb.loadR64(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                cb.movR64R64(R_R9, R_RAX);
                cb.shrR64Imm8(R_R9, 32); // gen
                cb.testR32R32(R_R9, R_R9);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                cb.movR32R32(R_RAX, R_RAX); // idx (zero-ext)
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.loadR64(R_R11, R_R10, OFF_VM_RT);
                cb.cmpR64Mem(R_RAX, R_R11, OFF_RT_BC_SLOTS_LEN);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .byte_op_slow);
                cb.loadR64(R_R11, R_R11, OFF_RT_BC_SLOTS_PTR);
                cb.imulR64Imm(R_RAX, R_RAX, @sizeOf(bc_mod.ByteCursorSlot));
                cb.addR64R64(R_R11, R_RAX); // %r11 = *ByteCursorSlot
                cb.cmpR32Mem(R_R9, R_R11, OFF_BCS_GEN);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.cmpMem8Imm8(R_R11, OFF_BCS_BACKING, @intFromEnum(bc_mod.BackingKind.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                if (is_write) {
                    cb.cmpMem8Imm8(R_R11, OFF_BCS_IS_WRITER, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                }
                // Resolve `slot.scratch_handle` in `vm.scratch_cache[hash]`. (%r10 = vm, %r11 = slot)
                cb.loadR64(R_RAX, R_R11, OFF_BCS_SCRATCH_HANDLE);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                cb.movR64R64(R_R9, R_RAX);
                cb.shrR64Imm8(R_R9, 5);
                cb.xorR64R64(R_R9, R_RAX);
                cb.andR32Imm32(R_R9, 31);
                cb.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
                cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                cb.addR64R64(R_R10, R_R9); // %r10 = *ScratchCacheEntry
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, values.SCRATCH_ELEM_U8);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                if (is_write) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .byte_op_slow);
                    // Validate argument tag BEFORE mutating bytes or cursor offset.
                    if (is_f32) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.f32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        const ok_u = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .byte_op_slow);
                        cb.patchRel32Here(ok_u);
                    }
                }
                // Check `u64(slot.offset) + width <= u64(view.len)`.
                cb.loadR32(R_R9, R_R11, OFF_BCS_OFFSET); // zero-ext u32 -> u64
                cb.leaR64(R_RAX, R_R9, @intCast(width));
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_VIEW_LEN);
                // Note: OFF_SCE_VIEW_LEN is u32, compare 32-bit after 64-bit overflow check!
                cb.loadR32(R_RAX, R_R10, OFF_SCE_VIEW_LEN);
                cb.movqXmmFromGpr(0, R_RAX);
                cb.leaR64(R_RAX, R_R9, @intCast(width));
                cb.movqXmmFromGpr(1, R_R11); // save slot ptr in xmm1
                cb.movqGprFromXmm(R_R11, 0); // r11 = view.len (zero-ext u64)
                cb.cmpR64R64(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .byte_op_slow);
                cb.movqGprFromXmm(R_R11, 1); // restore slot ptr
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR); // r10 = view.ptr, r9 = offset
                if (is_write) {
                    cb.loadR32(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                    if (is_f32) {
                        cb.movdXmmFromGpr(0, R_RAX);
                        cb.ucomissRR(0, 0);
                        const nf_ok = cb.jccRel32(0x8B); // jnp
                        cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                        cb.patchRel32Here(nf_ok);
                    }
                    switch (width) {
                        1 => cb.storeIdxU8Scale(R_R10, R_R9, 0, R_RAX),
                        2 => {
                            if (is_be) cb.rolR16Imm8(R_RAX, 8);
                            cb.storeIdxU16Scale(R_R10, R_R9, 0, R_RAX);
                        },
                        4 => {
                            if (is_be) cb.bswapR32(R_RAX);
                            cb.storeIdxR32Scale(R_R10, R_R9, 0, R_RAX);
                        },
                        else => unreachable,
                    }
                    cb.aluR32Imm(0, R_R9, @intCast(width));
                    cb.storeR32(R_R11, OFF_BCS_OFFSET, R_R9);
                    return false;
                }
                switch (width) {
                    1 => {
                        if (is_signed) cb.loadIdxI8Scale(R_RAX, R_R10, R_R9, 0) else cb.loadIdxU8Scale(R_RAX, R_R10, R_R9, 0);
                    },
                    2 => {
                        cb.loadIdxU16Scale(R_RAX, R_R10, R_R9, 0);
                        if (is_be) cb.rolR16Imm8(R_RAX, 8);
                        if (is_signed) cb.movsxI16R32(R_RAX, R_RAX);
                    },
                    4 => {
                        cb.loadIdxR32Scale(R_RAX, R_R10, R_R9, 0);
                        if (is_be) cb.bswapR32(R_RAX);
                        if (is_f32) {
                            cb.movdXmmFromGpr(0, R_RAX);
                            cb.ucomissRR(0, 0);
                            const rf_ok = cb.jccRel32(0x8B); // jnp
                            cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                            cb.patchRel32Here(rf_ok);
                        }
                    },
                    else => unreachable,
                }
                cb.aluR32Imm(0, R_R9, @intCast(width));
                cb.storeR32(R_R11, OFF_BCS_OFFSET, R_R9);
                if (s16.dst != 0xFFFF) {
                    const out_tag: ValTag = if (is_f32) .f32 else if (is_signed) .i32 else .u32;
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(out_tag));
                }
                return false;
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .byte_op_slow);
            return true;
        },
        regtypes.OP_FASTCALL_BUILTIN => {
            const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
            const host_info = probeHostHookLayout();
            const emitHostCheck = struct {
                fn go(c: *StencilCodeBuf, al: std.mem.Allocator, hi: HotHookCheckInfo, bpc: usize, b_s: u16, b_c: u16) !void {
                    c.loadR64(R_R10, R_FS, OFF_FS_VM);
                    c.cmpMem8Imm8(R_R10, hi.off, hi.null_val);
                    try c.emitColdJcc(al, CC_NE, bpc, b_s, b_c, .fastcall_builtin);
                }
            }.go;
            switch (fc_id) {
                @intFromEnum(regtypes.FastCallId.math_sqrt) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.sseSdMem(0x10, 0, R_VALS, da);
                    cb.sqrtsdRR(0, 0);
                    cb.canonF64Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_abs) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR64(R_RAX, R_VALS, da);
                    cb.movImm64(R_R9, 0x7FFF_FFFF_FFFF_FFFF);
                    cb.andR64R64(R_RAX, R_R9);
                    cb.movqXmmFromGpr(0, R_RAX);
                    cb.canonF64Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_imul) => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(a_i);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a + 1));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const b_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(b_i);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.imulR32Mem(R_RAX, R_VALS, da + 8);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_clz32) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const a_i = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.patchRel32Here(a_i);
                    cb.loadR32(R_R9, R_VALS, da);
                    cb.testR32R32(R_R9, R_R9);
                    const nz = cb.jccRel32(CC_NE);
                    cb.movImm32z(R_RAX, 32);
                    const done = cb.jmpRel32();
                    cb.patchRel32Here(nz);
                    cb.bsrR32R32(R_RAX, R_R9);
                    cb.aluR32Imm(6, R_RAX, 31);
                    cb.patchRel32Here(done);
                    cb.storeR64(R_VALS, ddst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.math_fround) => if (ins.b >= 1) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                    const is_f64 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                    const is_f32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR32(R_R9, R_VALS, da);
                    cb.cvtsi2ssR32(0, R_R9);
                    const d_i = cb.jmpRel32();
                    cb.patchRel32Here(is_f32);
                    cb.sseSsMem(0x10, 0, R_VALS, da);
                    const d_f32 = cb.jmpRel32();
                    cb.patchRel32Here(is_f64);
                    cb.sseSdMem(0x10, 0, R_VALS, da);
                    cb.cvtsd2ssRR(0, 0);
                    cb.patchRel32Here(d_i);
                    cb.patchRel32Here(d_f32);
                    cb.canonF32Xmm0AndStore(ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec2f) => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.loadR32(R_RAX, R_VALS, da);
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.ucomissRR(0, 0);
                    const ok0 = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.patchRel32Here(ok0);
                    cb.movR32R32(R_R9, R_RAX);
                    cb.loadR32(R_RAX, R_VALS, da + 8);
                    cb.movdXmmFromGpr(0, R_RAX);
                    cb.ucomissRR(0, 0);
                    const ok1 = cb.jccRel32(0x8B);
                    cb.movImm32z(R_RAX, types.CANON_NAN_F32);
                    cb.patchRel32Here(ok1);
                    cb.storeR32(R_VALS, ddst, R_R9);
                    cb.storeR32(R_VALS, ddst + 4, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                @intFromEnum(regtypes.FastCallId.vec_add),
                @intFromEnum(regtypes.FastCallId.vec_sub),
                @intFromEnum(regtypes.FastCallId.vec_mul),
                => if (ins.b >= 2) {
                    try emitHostCheck(cb, alloc, host_info, pc, bs, bc_cost);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .fastcall_builtin);
                    cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da);
                    cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da + 8);
                    const ps_op: u8 = if (fc_id == @intFromEnum(regtypes.FastCallId.vec_add)) 0x58 else if (fc_id == @intFromEnum(regtypes.FastCallId.vec_sub)) 0x5C else 0x59;
                    cb.ssePsRR(ps_op, 0, 1);
                    cb.canonVec4XmmInPlace(0);
                    cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, ddst);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    return false;
                },
                else => {},
            }
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .fastcall_builtin);
            return true;
        },
        @intFromEnum(Op.macro_arith_f32),
        @intFromEnum(Op.macro_arith_f64),
        @intFromEnum(Op.macro_vec_math),
        => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
            return true;
        },
        else => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
    }
}

pub fn stencilOpcodeSupported(opc: u8) bool {
    return switch (opc) {
        @intFromEnum(Op.nop),
        @intFromEnum(Op.fuel),
        regtypes.OP_CONST_I32_SS,
        regtypes.OP_CONST_U32_SS,
        regtypes.OP_CONST_F32_SS,
        regtypes.OP_CONST_BOOL_SS,
        regtypes.OP_CONST_F64_SS,
        regtypes.OP_MOV_SS,
        @intFromEnum(Op.const_i32),
        @intFromEnum(Op.const_u32),
        @intFromEnum(Op.const_bool),
        @intFromEnum(Op.const_undef),
        @intFromEnum(Op.const_null),
        @intFromEnum(Op.const_f64),
        @intFromEnum(Op.mov),
        @intFromEnum(Op.assert_non_null),
        regtypes.OP_ADD_I32_SS,
        regtypes.OP_SUB_I32_SS,
        regtypes.OP_MUL_I32_SS,
        regtypes.OP_NEG_I32_SS,
        regtypes.OP_ADD_I32_IMM_SS,
        regtypes.OP_SUB_I32_IMM_SS,
        regtypes.OP_MUL_I32_IMM_SS,
        regtypes.OP_BIT_AND_I32_SS,
        regtypes.OP_BIT_OR_I32_SS,
        regtypes.OP_BIT_XOR_I32_SS,
        regtypes.OP_SHL_I32_SS,
        regtypes.OP_SHR_I32_SS,
        regtypes.OP_USHR_I32_SS,
        regtypes.OP_CONV_I32_TO_U32_SS,
        regtypes.OP_VEC_MOV,
        regtypes.OP_FASTCALL_BUILTIN,
        regtypes.OP_BOOL_NOT_SS,
        regtypes.OP_LT_I32_SS,
        regtypes.OP_LE_I32_SS,
        regtypes.OP_GT_I32_SS,
        regtypes.OP_GE_I32_SS,
        @intFromEnum(Op.add_i32),
        @intFromEnum(Op.sub_i32),
        @intFromEnum(Op.mul_i32),
        @intFromEnum(Op.lt_i32),
        @intFromEnum(Op.le_i32),
        @intFromEnum(Op.gt_i32),
        @intFromEnum(Op.ge_i32),
        @intFromEnum(Op.bool_not),
        regtypes.OP_ADD_F64_SS,
        regtypes.OP_SUB_F64_SS,
        regtypes.OP_MUL_F64_SS,
        regtypes.OP_DIV_F64_SS,
        regtypes.OP_ADD_F32_SS,
        regtypes.OP_SUB_F32_SS,
        regtypes.OP_MUL_F32_SS,
        regtypes.OP_DIV_F32_SS,
        regtypes.OP_NEG_F64_SS,
        regtypes.OP_FMUL_FADD_F64_SS,
        regtypes.OP_FMUL_FSUB_F64_SS,
        regtypes.OP_FMUL_FADD_F32_SS,
        regtypes.OP_FMUL_FSUB_F32_SS,
        regtypes.OP_LT_F64_SS,
        regtypes.OP_LE_F64_SS,
        regtypes.OP_GT_F64_SS,
        regtypes.OP_GE_F64_SS,
        @intFromEnum(Op.const_f32),
        @intFromEnum(Op.int_wrap),
        @intFromEnum(Op.lt_u32),
        @intFromEnum(Op.add_f64),
        @intFromEnum(Op.sub_f64),
        @intFromEnum(Op.mul_f64),
        @intFromEnum(Op.div_f64),
        @intFromEnum(Op.neg_f64),
        @intFromEnum(Op.lt_f64),
        @intFromEnum(Op.le_f64),
        @intFromEnum(Op.gt_f64),
        @intFromEnum(Op.ge_f64),
        @intFromEnum(Op.add_f32),
        @intFromEnum(Op.sub_f32),
        @intFromEnum(Op.mul_f32),
        @intFromEnum(Op.div_f32),
        regtypes.OP_WARM_PURE_SIDECAR,
        @intFromEnum(Op.strict_eq),
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        regtypes.OP_BR_IF_NULL_FAST,
        regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_NEW_COMPACT8_FAST,
        regtypes.OP_FIELD_GET_COMPACT_SCALAR,
        regtypes.OP_FIELD_GET_COMPACT_REF,
        regtypes.OP_FIELD_SET_COMPACT_SCALAR,
        regtypes.OP_FIELD_SET_COMPACT_REF,
        @intFromEnum(Op.mark_init),
        regtypes.OP_ARRAY_GET_I32_IC_SS,
        regtypes.OP_ARRAY_GET_F64_IC_SS,
        regtypes.OP_ARRAY_GET_BOOL_IC_SS,
        regtypes.OP_ARRAY_GET_PACKED_REF_IC,
        regtypes.OP_ARRAY_SET_I32_IC_SS,
        regtypes.OP_ARRAY_SET_F64_IC_SS,
        regtypes.OP_ARRAY_SET_BOOL_IC_SS,
        regtypes.OP_SCRATCH_GET_SS,
        regtypes.OP_SCRATCH_SET_SS,
        regtypes.OP_CALL_INTRA_SCALAR_FAST,
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_host),
        @intFromEnum(Op.ret),
        regtypes.OP_SUPER_ADD_I32_IMM_SS,
        @intFromEnum(Op.super_add_i32_imm),
        @intFromEnum(Op.super_inc_local_i32),
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS,
        @intFromEnum(Op.super_sub_mul_i32_imm),
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS,
        regtypes.OP_SUPER_ARITH2_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        @intFromEnum(Op.super_br_if_lt_i32),
        @intFromEnum(Op.super_br_if_cmp_i32),
        @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.vec_op),
        @intFromEnum(Op.vec_field_get),
        @intFromEnum(Op.math_unary),
        @intFromEnum(Op.math_binary),
        @intFromEnum(Op.super_field_get_ic_arith),
        @intFromEnum(Op.super_field_inc_ic),
        @intFromEnum(Op.array_len),
        @intFromEnum(Op.array_new),
        @intFromEnum(Op.array_push),
        @intFromEnum(Op.array_pop),
        @intFromEnum(Op.field_get),
        @intFromEnum(Op.field_set),
        regtypes.OP_MACRO_ARITH_I32_SS,
        regtypes.OP_ARRAY_SWAP_I32_IC,
        @intFromEnum(Op.conv_scalar),
        @intFromEnum(Op.super_br_if_eq_imm),
        @intFromEnum(Op.macro_branch_loop),
        @intFromEnum(Op.scratch_span_get),
        @intFromEnum(Op.scratch_span_set),
        @intFromEnum(Op.gc_safepoint),
        => true,
        else => false,
    };
}

fn inst8BranchTarget(f: *const bc.VerifiedFunction, pc: usize, ins: Inst8) ?struct { tgt: ?usize, exit_pc: ?usize, is_terminator: bool } {
    switch (ins.op) {
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        regtypes.OP_BR_IF_NULL_FAST,
        regtypes.OP_BR_IF_NOT_NULL_FAST,
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        @intFromEnum(Op.super_br_if_lt_i32),
        => return .{
            .tgt = if (ins.imm32 >= 0) @intCast(ins.imm32) else null,
            .exit_pc = null,
            .is_terminator = true,
        },
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (ins.imm32 >= 0) @intCast(@as(u32, @bitCast(ins.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_for_inc_lt_backedge),
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        => {
            const s16 = f.predecoded.fused_stream[pc];
            return .{
                .tgt = if (s16.imm32 >= 0) @intCast(@as(u32, @bitCast(s16.imm32)) & 0x3FFF) else null,
                .exit_pc = @intCast((s16.extra >> 16) & 0x3FFF),
                .is_terminator = true,
            };
        },
        @intFromEnum(Op.super_br_if_cmp_i32),
        @intFromEnum(Op.super_fuel_br_if_cmp),
        @intFromEnum(Op.super_br_if_eq_imm),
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
                @intFromEnum(Op.super_br_if_cmp_i32),
                @intFromEnum(Op.br),
                @intFromEnum(Op.cond_br),
                => .{
                    .tgt = if (s16.imm32 >= 0) @intCast(s16.imm32) else null,
                    .exit_pc = null,
                    .is_terminator = true,
                },
                @intFromEnum(Op.guard_fn_id),
                @intFromEnum(Op.guard_shape),
                => .{ .tgt = s16.dst, .exit_pc = null, .is_terminator = false },
                @intFromEnum(Op.call_host),
                @intFromEnum(Op.call_direct),
                @intFromEnum(Op.call_method),
                @intFromEnum(Op.call_hot),
                @intFromEnum(Op.call_vtable),
                @intFromEnum(Op.call_indirect),
                @intFromEnum(Op.throw_exc),
                @intFromEnum(Op.ret),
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
        @intFromEnum(Op.guard_fn_id),
        @intFromEnum(Op.guard_shape),
        => return .{
            .tgt = f.predecoded.fused_stream[pc].dst,
            .exit_pc = null,
            .is_terminator = false,
        },
        @intFromEnum(Op.call_direct),
        @intFromEnum(Op.call_method),
        @intFromEnum(Op.call_hot),
        @intFromEnum(Op.call_vtable),
        @intFromEnum(Op.call_indirect),
        @intFromEnum(Op.call_host),
        regtypes.OP_CALL_INTRA_SCALAR_FAST,
        @intFromEnum(Op.ret),
        @intFromEnum(Op.throw_exc),
        => return .{ .tgt = null, .exit_pc = null, .is_terminator = true },
        else => return null,
    }
}

pub fn stencilFnShouldCompile(f: *const bc.VerifiedFunction) bool {
    if (f.predecoded.has_tile_program) return false;
    const ops = f.predecoded.inst8_stream;
    if (!f.predecoded.has_inst8 or ops.len == 0) return false;
    if (ops.len > 16384) return false;
    var has_back = false;
    var has_init_only = false;
    for (ops, 0..) |ins, pc| {
        if (inst8BranchTarget(f, pc, ins)) |info| {
            if (info.tgt) |t| {
                if (t <= pc) {
                    has_back = true;
                    break;
                }
            }
        }
        if (ins.op == @intFromEnum(Op.global_set) or ins.op == @intFromEnum(Op.env_new)) {
            has_init_only = true;
        }
    }
    return has_back or !has_init_only;
}

// ============================================================================
// Stencil 2.0: O(N) Natural Loop Register Pinning + Preheader Hoist + Lazy NaN
// ============================================================================

const NaturalLoop = struct {
    hdr_pc: usize,
    latch_pc: usize,
};

const HoistKind = enum(u8) {
    none = 0,
    vregs_base = 1,
    arr_i32 = 2,
    arr_f64 = 3,
    arr_bool = 4,
    scratch_f32 = 5,
    scratch_i32 = 6,
    scratch_f64 = 7,
    scratch_u8 = 8,
    arr_or_scratch_i32 = 9,
    arr_or_scratch_f32 = 10,
    arr_or_scratch_f64 = 11,
    arr_or_scratch_bool = 12,
    scratch_bool = 13,
};

const LoopPinPlan = struct {
    hdr_pc: usize,
    latch_pc: usize,
    gprs: [6]PinnedGpr = undefined,
    gpr_len: u8 = 0,
    xmms: [12]PinnedXmm = undefined,
    xmm_len: u8 = 0,
    gpr_slot: [256]i8 = @splat(-1),
    xmm_slot: [256]i8 = @splat(-1),
    hoist_kind: HoistKind = .none,
    hoist_reg: u8 = NO_REG8,
    hoist_mut: bool = false,
    hoist2_kind: HoistKind = .none,
    hoist2_reg: u8 = NO_REG8,
    hoist2_mut: bool = false,
    dirty_gpr_mask: u16 = 0,
    dirty_xmm_mask: u16 = 0,
    unwashed_nan_mask: u16 = 0,
    uses_cl_shift: bool = false,
    uses_vregs: bool = false,
    // Track non-pinned wide-vector vreg indices written without per-op canon inside loop.
    dirty_vregs: [32]u8 = @splat(NO_REG8),
    dirty_vreg_len: u8 = 0,
    pack_bc: [16]u8 = @splat(NO_REG8),
    pack_vidx: [16]u8 = @splat(NO_REG8),
    pack_tag: [16]u8 = @splat(0),
    pack_len: u8 = 0,
    // Loop-invariant wide-vector bc_regs to verify (tag + VREG_INLINE_BIT) once in preheader.
    inv_vreg_bc: [16]u8 = @splat(NO_REG8),
    inv_vreg_tag: [16]u8 = @splat(0),
    inv_vreg_len: u8 = 0,
    // Unique vreg slot & tag per bc_reg inside straight-line wide-vector loops.
    vreg_slot: [256]u8 = @splat(NO_REG8),
    vreg_tag: [256]u8 = @splat(0),

    fn getGpr(self: *const LoopPinPlan, bc_reg: u16) ?*const PinnedGpr {
        if (bc_reg >= 256) return null;
        const idx = self.gpr_slot[bc_reg];
        if (idx < 0) return null;
        return &self.gprs[@intCast(idx)];
    }
    fn getGprMut(self: *LoopPinPlan, bc_reg: u16) ?*PinnedGpr {
        if (bc_reg >= 256) return null;
        const idx = self.gpr_slot[bc_reg];
        if (idx < 0) return null;
        return &self.gprs[@intCast(idx)];
    }
    fn getXmm(self: *const LoopPinPlan, bc_reg: u16) ?*const PinnedXmm {
        if (bc_reg >= 256) return null;
        const idx = self.xmm_slot[bc_reg];
        if (idx < 0) return null;
        return &self.xmms[@intCast(idx)];
    }
    fn getXmmMut(self: *LoopPinPlan, bc_reg: u16) ?*PinnedXmm {
        if (bc_reg >= 256) return null;
        const idx = self.xmm_slot[bc_reg];
        if (idx < 0) return null;
        return &self.xmms[@intCast(idx)];
    }
    fn markDirtyGpr(self: *LoopPinPlan, bc_reg: u16) void {
        if (self.getGprMut(bc_reg)) |g| {
            g.dirty = true;
            self.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys));
        }
    }
    fn markDirtyXmm(self: *LoopPinPlan, bc_reg: u16, may_produce_nan: bool) void {
        if (self.getXmmMut(bc_reg)) |x| {
            x.dirty = true;
            const bit = @as(u16, 1) << @intCast(x.phys);
            self.dirty_xmm_mask |= bit;
            if (may_produce_nan) {
                x.unwashed = true;
                self.unwashed_nan_mask |= bit;
            }
        }
    }
    fn markDirtyVreg(self: *LoopPinPlan, v_idx: u8) void {
        if (v_idx == NO_REG8) return;
        var i: usize = 0;
        while (i < self.dirty_vreg_len) : (i += 1) {
            if (self.dirty_vregs[i] == v_idx) return;
        }
        if (self.dirty_vreg_len < self.dirty_vregs.len) {
            self.dirty_vregs[self.dirty_vreg_len] = v_idx;
            self.dirty_vreg_len += 1;
        }
    }
    fn recordPack(self: *LoopPinPlan, bc_reg: u8, v_idx: u8, tag: u8) void {
        var i: usize = 0;
        while (i < self.pack_len) : (i += 1) {
            if (self.pack_bc[i] == bc_reg) {
                self.pack_vidx[i] = v_idx;
                self.pack_tag[i] = tag;
                return;
            }
        }
        if (self.pack_len < self.pack_bc.len) {
            self.pack_bc[self.pack_len] = bc_reg;
            self.pack_vidx[self.pack_len] = v_idx;
            self.pack_tag[self.pack_len] = tag;
            self.pack_len += 1;
        }
    }
    fn snapshotFlushPlan(self: *const LoopPinPlan) FlushPlan {
        return .{
            .gprs = self.gprs,
            .gpr_len = self.gpr_len,
            .xmms = self.xmms,
            .xmm_len = self.xmm_len,
            .dirty_gpr_mask = self.dirty_gpr_mask,
            .dirty_xmm_mask = self.dirty_xmm_mask,
            .xmm_unwashed_nan_mask = self.unwashed_nan_mask,
            .has_vregs_base_r10 = (self.hoist_kind == .vregs_base),
            .dirty_vregs = self.dirty_vregs,
            .dirty_vreg_len = self.dirty_vreg_len,
            .pack_bc = self.pack_bc,
            .pack_vidx = self.pack_vidx,
            .pack_tag = self.pack_tag,
            .pack_len = self.pack_len,
        };
    }
    fn scratchGpr(self: *const LoopPinPlan, fallback_idx: u8) u8 {
        if (self.hoist_kind == .none) {
            return if (fallback_idx == 0) R_R10 else R_R11;
        }
        // Pick an unpinned GPR from LOOP_GPR_POOL if available.
        var taken: u16 = 0;
        var i: usize = 0;
        while (i < self.gpr_len) : (i += 1) taken |= (@as(u16, 1) << @intCast(self.gprs[i].phys));
        if (self.uses_cl_shift) taken |= (@as(u16, 1) << R_CL_SCRATCH);
        var found: u8 = 0;
        for (LOOP_GPR_POOL) |p| {
            if ((taken & (@as(u16, 1) << @intCast(p))) == 0) {
                if (found == fallback_idx) return p;
                found += 1;
            }
        }
        return R_R9; // caller must verify hasFreeScratchGpr when hoist_kind != .none!
    }
    fn freeScratchGprCount(self: *const LoopPinPlan) usize {
        if (self.hoist_kind == .none) return 2;
        var taken: u16 = 0;
        var i: usize = 0;
        while (i < self.gpr_len) : (i += 1) taken |= (@as(u16, 1) << @intCast(self.gprs[i].phys));
        if (self.uses_cl_shift) taken |= (@as(u16, 1) << R_CL_SCRATCH);
        var free_cnt: usize = 0;
        for (LOOP_GPR_POOL) |p| {
            if ((taken & (@as(u16, 1) << @intCast(p))) == 0) free_cnt += 1;
        }
        return free_cnt;
    }
};

fn isLoopBodyOpSupported(f: *const bc.VerifiedFunction, pc: usize, ins: Inst8) bool {
    const opc = ins.op;
    return switch (opc) {
        @intFromEnum(Op.nop),
        @intFromEnum(Op.fuel),
        regtypes.OP_CONST_I32_SS,
        regtypes.OP_CONST_U32_SS,
        regtypes.OP_CONST_BOOL_SS,
        regtypes.OP_CONST_F32_SS,
        regtypes.OP_CONST_F64_SS,
        regtypes.OP_MOV_SS,
        regtypes.OP_ADD_I32_SS,
        regtypes.OP_SUB_I32_SS,
        regtypes.OP_MUL_I32_SS,
        regtypes.OP_NEG_I32_SS,
        regtypes.OP_ADD_I32_IMM_SS,
        regtypes.OP_SUB_I32_IMM_SS,
        regtypes.OP_MUL_I32_IMM_SS,
        regtypes.OP_BIT_AND_I32_SS,
        regtypes.OP_BIT_OR_I32_SS,
        regtypes.OP_BIT_XOR_I32_SS,
        regtypes.OP_SHL_I32_SS,
        regtypes.OP_SHR_I32_SS,
        regtypes.OP_USHR_I32_SS,
        regtypes.OP_BOOL_NOT_SS,
        regtypes.OP_LT_I32_SS,
        regtypes.OP_LE_I32_SS,
        regtypes.OP_GT_I32_SS,
        regtypes.OP_GE_I32_SS,
        regtypes.OP_ADD_F64_SS,
        regtypes.OP_SUB_F64_SS,
        regtypes.OP_MUL_F64_SS,
        regtypes.OP_DIV_F64_SS,
        regtypes.OP_NEG_F64_SS,
        regtypes.OP_LT_F64_SS,
        regtypes.OP_LE_F64_SS,
        regtypes.OP_GT_F64_SS,
        regtypes.OP_GE_F64_SS,
        regtypes.OP_ADD_F32_SS,
        regtypes.OP_SUB_F32_SS,
        regtypes.OP_MUL_F32_SS,
        regtypes.OP_DIV_F32_SS,
        regtypes.OP_FMUL_FADD_F64_SS,
        regtypes.OP_FMUL_FSUB_F64_SS,
        regtypes.OP_FMUL_FADD_F32_SS,
        regtypes.OP_FMUL_FSUB_F32_SS,
        regtypes.OP_SUPER_ADD_I32_IMM_SS,
        regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS,
        regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS,
        regtypes.OP_SUPER_ARITH2_SS,
        regtypes.OP_MACRO_ARITH_I32_SS,
        regtypes.OP_SUPER_FOR_INC1_LT_I32_SS,
        regtypes.OP_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS,
        regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS,
        regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS,
        @intFromEnum(Op.macro_branch_loop),
        @intFromEnum(Op.br),
        @intFromEnum(Op.cond_br),
        regtypes.OP_BR_IF_LT_I32_FAST,
        regtypes.OP_BR_IF_LE_I32_FAST,
        regtypes.OP_BR_IF_EQ_I32_FAST,
        regtypes.OP_BR_IF_NE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
        regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
        regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
        regtypes.OP_BR_IF_LT_U32_FAST,
        regtypes.OP_BR_IF_LE_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
        regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
        regtypes.OP_BR_IF_LT_F64_SS,
        regtypes.OP_BR_IF_NLT_F64_SS,
        regtypes.OP_FUEL_BR_IF_LT_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
        regtypes.OP_BR_IF_LE_F64_SS,
        regtypes.OP_BR_IF_NLE_F64_SS,
        regtypes.OP_FUEL_BR_IF_LE_F64_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
        regtypes.OP_BR_IF_LT_F32_SS,
        regtypes.OP_BR_IF_NLT_F32_SS,
        regtypes.OP_FUEL_BR_IF_LT_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
        regtypes.OP_BR_IF_LE_F32_SS,
        regtypes.OP_BR_IF_NLE_F32_SS,
        regtypes.OP_FUEL_BR_IF_LE_F32_SS,
        regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
        @intFromEnum(Op.super_br_if_lt_i32),
        regtypes.OP_ARRAY_GET_I32_IC_SS,
        regtypes.OP_ARRAY_GET_F64_IC_SS,
        regtypes.OP_ARRAY_GET_BOOL_IC_SS,
        regtypes.OP_ARRAY_GET_PACKED_REF_IC,
        regtypes.OP_ARRAY_SET_I32_IC_SS,
        regtypes.OP_ARRAY_SET_F64_IC_SS,
        regtypes.OP_ARRAY_SET_BOOL_IC_SS,
        regtypes.OP_ARRAY_SWAP_I32_IC,
        regtypes.OP_SCRATCH_GET_SS,
        regtypes.OP_SCRATCH_SET_SS,
        regtypes.OP_CONV_I32_TO_U32_SS,
        regtypes.OP_FIELD_GET_COMPACT_SCALAR,
        regtypes.OP_FIELD_GET_COMPACT_REF,
        regtypes.OP_FIELD_SET_COMPACT_SCALAR,
        regtypes.OP_ARRAY_GET_IC,
        regtypes.OP_ARRAY_SET_IC,
        @intFromEnum(Op.mov),
        @intFromEnum(Op.array_len),
        @intFromEnum(Op.super_br_if_eq_imm),
        => true,
        @intFromEnum(Op.int_wrap) => blk: {
            break :blk switch (ins.imm32) {
                8, -8, 16, -16, 32, -32 => true,
                else => false,
            };
        },
        regtypes.OP_WARM_PURE_SIDECAR => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk switch (s16.op) {
                @intFromEnum(Op.bit_and),
                @intFromEnum(Op.bit_or),
                @intFromEnum(Op.bit_xor),
                @intFromEnum(Op.bit_not),
                @intFromEnum(Op.shl_i32),
                @intFromEnum(Op.shr_i32),
                @intFromEnum(Op.ushr_i32),
                => true,
                @intFromEnum(Op.int_wrap) => switch (s16.imm32) {
                    8, -8, 16, -16, 32, -32 => true,
                    else => false,
                },
                @intFromEnum(Op.math_binary) => (@as(u32, @bitCast(s16.imm32)) == @intFromEnum(bc.MathBinaryOp.imul)),
                else => false,
            };
        },
        regtypes.OP_COLD_SIDECAR => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk switch (s16.op) {
                @intFromEnum(Op.neg_f32),
                @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32),
                @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => true,
                else => false,
            };
        },
        @intFromEnum(Op.super_field_get_ic_arith) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const has_imm = ((s16.extra >> 24) & 1) != 0;
            const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
            break :blk !has_imm and switch (ak) {
                .add_f64, .sub_f64, .mul_f64, .add_i32, .sub_i32, .mul_i32 => true,
                else => false,
            };
        },
        @intFromEnum(Op.scratch_span_get) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
            break :blk (s16.extra & super_mod.SCRATCH_GET_EXTRA_FUSED_IDX) == 0 and (!const_idx or s16.imm32 >= 0);
        },
        @intFromEnum(Op.scratch_span_set) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            break :blk s16.extra == 0 or s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
        },
        regtypes.OP_FASTCALL_BUILTIN => blk: {
            const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
            break :blk switch (fc_id) {
                @intFromEnum(regtypes.FastCallId.math_sqrt),
                @intFromEnum(regtypes.FastCallId.math_abs),
                @intFromEnum(regtypes.FastCallId.math_clz32),
                @intFromEnum(regtypes.FastCallId.math_fround),
                => ins.b >= 1,
                @intFromEnum(regtypes.FastCallId.math_imul) => ins.b >= 2,
                else => false,
            };
        },
        @intFromEnum(Op.vec_field_get) => blk: {
            const imm_u: u32 = @bitCast(ins.imm32);
            break :blk ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) != 0 and ins.b <= 3) or
                (imm_u == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b <= 1);
        },
        @intFromEnum(Op.vec_op) => blk: {
            const op_u: u32 = @bitCast(ins.imm32);
            const base_op: u8 = @truncate(op_u & 0xFF);
            const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
            if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                break :blk (base_op == rt_mod.vec_math.VEC_OP_VEC2F and ins.b >= 2) or
                    (vkind == rt_mod.vec_math.VEC_KIND_VEC2F and ins.b >= 2 and
                    (base_op == rt_mod.vec_math.VEC_OP_ADD or base_op == rt_mod.vec_math.VEC_OP_SUB or base_op == rt_mod.vec_math.VEC_OP_MUL));
            }
            const extra = f.predecoded.fused_stream[pc].extra;
            const dv: u8 = @truncate(extra);
            const a0v: u8 = @truncate(extra >> 8);
            const a1v: u8 = @truncate(extra >> 16);
            const a2v: u8 = @truncate(extra >> 24);
            if (dv == NO_REG8) break :blk false;
            break :blk switch (base_op) {
                rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => (vkind == rt_mod.vec_math.VEC_KIND_VEC3F or vkind == rt_mod.vec_math.VEC_KIND_VEC4F) and ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8,
                rt_mod.vec_math.VEC_OP_VEC3F => ins.b >= 3,
                rt_mod.vec_math.VEC_OP_VEC4F => ins.b >= 4,
                rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and dv != a0v and dv != a1v,
                rt_mod.vec_math.VEC_OP_MAT4F_TRS => ins.b >= 3 and a0v != NO_REG8 and a1v != NO_REG8 and a2v != NO_REG8 and
                    (@as(u16, dv) + 4 <= a0v or @as(u16, dv) >= @as(u16, a0v) + 1) and
                    (@as(u16, dv) + 4 <= a1v or @as(u16, dv) >= @as(u16, a1v) + 1) and
                    (@as(u16, dv) + 4 <= a2v or @as(u16, dv) >= @as(u16, a2v) + 1),
                rt_mod.vec_math.VEC_OP_MAT4_MUL => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                    (@as(u16, dv) + 4 <= a0v or dv >= @as(u16, a0v) + 4) and
                    (@as(u16, dv) + 4 <= a1v or dv >= @as(u16, a1v) + 4),
                rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => ins.b >= 2 and a0v != NO_REG8 and a1v != NO_REG8 and
                    (dv < a0v or @as(u16, dv) >= @as(u16, a0v) + 4),
                else => false,
            };
        },
        regtypes.OP_VEC_MOV => blk: {
            const dv: u16 = @truncate(@as(u32, @bitCast(ins.imm32)));
            break :blk dv != reg_file_mod.NO_VREG and dv < 255;
        },
        @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
            break :blk switch (kind) {
                .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32, .lt_f32, .le_f32, .gt_f32, .ge_f32 => true,
                .lt_f64, .le_f64, .gt_f64, .ge_f64 => (s16.extra & regtypes.CMP_EXTRA_STATIC_F64) != 0,
                else => false,
            };
        },
        @intFromEnum(Op.math_unary) => blk: {
            const mop: u32 = @bitCast(f.predecoded.fused_stream[pc].imm32);
            break :blk mop == @intFromEnum(bc.MathUnaryOp.sqrt) or mop == @intFromEnum(bc.MathUnaryOp.abs) or mop == @intFromEnum(bc.MathUnaryOp.clz32);
        },
        @intFromEnum(Op.math_binary) => (@as(u32, @bitCast(f.predecoded.fused_stream[pc].imm32)) == @intFromEnum(bc.MathBinaryOp.imul)),
        @intFromEnum(Op.conv_scalar) => blk: {
            const s16 = f.predecoded.fused_stream[pc];
            const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
            break :blk s16.extra != 0 and (conv == .checked_to_f64 or conv == .checked_to_f32 or conv == .checked_to_i32);
        },
        else => false,
    };
}

fn findInnermostLoops(alloc: std.mem.Allocator, f: *const bc.VerifiedFunction) ![]NaturalLoop {
    const ops = f.predecoded.inst8_stream;
    var loops: std.ArrayList(NaturalLoop) = .empty;
    errdefer loops.deinit(alloc);

    // 1. Collect all raw backward edges hdr <= latch.
    var raw: std.ArrayList(NaturalLoop) = .empty;
    defer raw.deinit(alloc);
    for (ops, 0..) |ins, pc| {
        if (inst8BranchTarget(f, pc, ins)) |info| {
            if (info.tgt) |t| {
                if (t <= pc and pc < ops.len) {
                    try raw.append(alloc, .{ .hdr_pc = t, .latch_pc = pc });
                }
            }
        }
    }
    if (raw.items.len == 0) return loops.toOwnedSlice(alloc);

    // 2. Keep innermost loops that are single-entry, non-overlapping, handler-free, and op-eligible.
    for (raw.items, 0..) |cand, ci| {
        var has_nested = false;
        for (raw.items, 0..) |other, oi| {
            if (oi == ci) continue;
            if (other.hdr_pc >= cand.hdr_pc and other.latch_pc <= cand.latch_pc and
                (other.hdr_pc > cand.hdr_pc or other.latch_pc < cand.latch_pc))
            {
                has_nested = true;
                break;
            }
        }
        if (has_nested) continue;
        // Skip overlaps with already accepted loops.
        var overlaps = false;
        for (loops.items) |acc| {
            if (cand.hdr_pc <= acc.latch_pc and cand.latch_pc >= acc.hdr_pc) {
                overlaps = true;
                break;
            }
        }
        if (overlaps) continue;
        // Reject loops containing exception handlers.
        var has_handler = false;
        for (f.predecoded.fused_handlers) |h| {
            if (h.handler_pc >= cand.hdr_pc and h.handler_pc <= cand.latch_pc) {
                has_handler = true;
                break;
            }
        }
        if (has_handler) continue;
        // Reject external jumps into the middle (hdr_pc .. latch_pc].
        var multi_entry = false;
        for (ops, 0..) |ins, pc| {
            if (pc >= cand.hdr_pc and pc <= cand.latch_pc) continue;
            if (inst8BranchTarget(f, pc, ins)) |info| {
                if (info.tgt) |t| {
                    if (t > cand.hdr_pc and t <= cand.latch_pc) multi_entry = true;
                }
                if (info.exit_pc) |epc| {
                    if (epc > cand.hdr_pc and epc <= cand.latch_pc) multi_entry = true;
                }
            }
            if (multi_entry) break;
        }
        if (multi_entry) continue;
        // Verify all loop-body ops are supported in our pinned loop emitter.
        var all_ok = true;
        var lpc = cand.hdr_pc;
        while (lpc <= cand.latch_pc) : (lpc += 1) {
            if (!isLoopBodyOpSupported(f, lpc, ops[lpc])) {
                all_ok = false;
                break;
            }
        }
        if (!all_ok) continue;
        try loops.append(alloc, cand);
    }
    return loops.toOwnedSlice(alloc);
}

fn buildLoopPinPlan(f: *const bc.VerifiedFunction, loop: NaturalLoop, is_tgt: []const bool) ?LoopPinPlan {
    const ops = f.predecoded.inst8_stream;
    var plan = LoopPinPlan{ .hdr_pc = loop.hdr_pc, .latch_pc = loop.latch_pc };
    var kinds: [256]PinKind = @splat(.none);
    var freq: [256]u32 = @splat(0);
    var written: [256]bool = @splat(false);
    var live_in: [256]bool = @splat(false);
    var arr_freq: [256]u32 = @splat(0);
    var arr_kind: [256]HoistKind = @splat(.none);
    var arr_mut: [256]bool = @splat(false);
    var local_scratch_ek: [256]u8 = @splat(0xFF);
    const mergeScratchEk = struct {
        fn merge(tbl: *[256]u8, r: usize, ek: u8) void {
            if (r >= 256) return;
            if (tbl[r] == 0xFF) {
                tbl[r] = ek;
            } else if (tbl[r] != ek) {
                tbl[r] = 0xFE;
            }
        }
    }.merge;
    const intScratchHoistKind = struct {
        fn get(ek: u8) ?HoistKind {
            return switch (ek) {
                values.SCRATCH_ELEM_U8 => .scratch_u8,
                values.SCRATCH_ELEM_I32 => .scratch_i32,
                values.SCRATCH_ELEM_BOOL => .scratch_bool,
                else => null,
            };
        }
    }.get;
    for (f.predecoded.fused_stream) |s| {
        if (s.dst >= 256 or s.dst < f.param_count) continue;
        if (s.op == @intFromEnum(Op.scratch_alloc_span) or s.op == @intFromEnum(Op.scratch_alloc_read_span)) {
            mergeScratchEk(&local_scratch_ek, s.dst, @truncate(s.b));
        } else switch (s.op) {
            @intFromEnum(Op.scratch_span_set),
            @intFromEnum(Op.array_set),
            @intFromEnum(Op.field_set),
            @intFromEnum(Op.env_set),
            @intFromEnum(Op.global_set),
            @intFromEnum(Op.br),
            @intFromEnum(Op.cond_br),
            @intFromEnum(Op.fuel),
            @intFromEnum(Op.ret),
            @intFromEnum(Op.scratch_rewind),
            @intFromEnum(Op.throw_exc),
            @intFromEnum(Op.console_log),
            @intFromEnum(Op.guard_fn_id),
            @intFromEnum(Op.guard_shape),
            @intFromEnum(Op.macro_branch_loop),
            @intFromEnum(Op.super_br_if_cmp_i32),
            @intFromEnum(Op.super_fuel_br_if_cmp),
            @intFromEnum(Op.super_br_if_eq_imm),
            @intFromEnum(Op.scratch_write),
            @intFromEnum(Op.map_set),
            @intFromEnum(Op.set_add),
            => {},
            else => local_scratch_ek[s.dst] = 0xFE,
        }
    }
    // Also infer element kinds for parameter ScratchSpans (Bug 1C) from unambiguous writes in unfused_stream.
    {
        var last_def_ek: [256]u8 = @splat(0xFF);
        for (f.predecoded.unfused_stream) |u| {
            const uop: Op = @enumFromInt(u.op);
            switch (uop) {
                .br, .cond_br, .ret, .throw_exc => {
                    @memset(&last_def_ek, 0xFF);
                },
                .int_wrap => if (u.dst < 256) {
                    last_def_ek[u.dst] = switch (u.imm32) {
                        -8 => values.SCRATCH_ELEM_U8,
                        8 => values.SCRATCH_ELEM_I8,
                        -16 => values.SCRATCH_ELEM_U16,
                        16 => values.SCRATCH_ELEM_I16,
                        else => 0xFF,
                    };
                },
                .const_bool => if (u.dst < 256) { last_def_ek[u.dst] = values.SCRATCH_ELEM_BOOL; },
                .const_f32, .add_f32, .sub_f32, .mul_f32, .div_f32, .neg_f32, .f32_round => if (u.dst < 256) {
                    last_def_ek[u.dst] = values.SCRATCH_ELEM_F32;
                },
                .const_f64, .add_f64, .sub_f64, .mul_f64, .div_f64, .neg_f64 => if (u.dst < 256) {
                    last_def_ek[u.dst] = values.SCRATCH_ELEM_F64;
                },
                .scratch_span_set => if (u.a < f.param_count and u.a < 256 and u.dst < 256) {
                    const dek = last_def_ek[u.dst];
                    if (dek != 0xFF) mergeScratchEk(&local_scratch_ek, u.a, dek);
                },
                else => {
                    if (u.dst < 256) last_def_ek[u.dst] = 0xFF;
                },
            }
        }
    }

    const staticScalarKind = struct {
        fn get(func: *const bc.VerifiedFunction, r: u16) PinKind {
            if (r >= 256 or r < func.param_count or r >= func.predecoded.entry_tags.len) return .none;
            if (!func.predecoded.is_static_scalar.isSet(r)) return .none;
            return switch (func.predecoded.entry_tags[r]) {
                .i32 => .i32,
                .u32 => .u32,
                .f32 => .f32,
                .f64 => .f64,
                .bool => .bool_v,
                else => .none,
            };
        }
    }.get;
    const markKind = struct {
        fn set(ks: *[256]PinKind, fq: *[256]u32, r: usize, k: PinKind) void {
            if (r >= 256) return;
            fq[r] +|= 1;
            if (ks[r] == .none) {
                ks[r] = k;
            } else if (ks[r] != k) {
                ks[r] = .conflict;
            }
        }
    }.set;
    // Live straight-line vreg slot/tag tracking for Pass 1 (while `plan.vreg_slot`/`plan.vreg_tag`
    // keep the loop-ENTRY slot/tag so `emitPinnedLoop` starts with the right source slot even if
    // a register like r50 is overwritten with a different vector type later in the loop!).
    var live_vslot: [256]u8 = @splat(NO_REG8);
    var live_vtag: [256]u8 = @splat(0);

    const markArr = struct {
        fn set(af: *[256]u32, ak: *[256]HoistKind, am: *[256]bool, r: usize, k: HoistKind, is_mut: bool) void {
            if (r >= 256) return;
            af[r] +|= 1;
            if (is_mut) am[r] = true;
            if (ak[r] == .none) {
                ak[r] = k;
            } else if (ak[r] != k) {
                af[r] = 0;
            }
        }
    }.set;

    var pc = loop.hdr_pc;
    while (pc <= loop.latch_pc) : (pc += 1) {
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        switch (ins.op) {
            @intFromEnum(Op.nop), @intFromEnum(Op.fuel), @intFromEnum(Op.br) => {},
            regtypes.OP_CONST_I32_SS => {
                markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_CONST_U32_SS => {
                markKind(&kinds, &freq, ins.dst, .u32);
                written[ins.dst] = true;
            },
            regtypes.OP_CONST_BOOL_SS => {
                markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            regtypes.OP_CONST_F32_SS => {
                markKind(&kinds, &freq, ins.dst, .f32);
                written[ins.dst] = true;
            },
            regtypes.OP_CONST_F64_SS => {
                markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_MOV_SS => {
                // Propagate only if source kind is known/consistent (consulting static entry_tags); otherwise conflict.
                const staticKind = struct {
                    fn get(func: *const bc.VerifiedFunction, r: u16) PinKind {
                        if (r >= 256 or r < func.param_count or r >= func.predecoded.entry_tags.len) return .none;
                        if (!func.predecoded.is_static_scalar.isSet(r)) return .none;
                        return switch (func.predecoded.entry_tags[r]) {
                            .i32 => .i32,
                            .u32 => .u32,
                            .f32 => .f32,
                            .f64 => .f64,
                            .bool => .bool_v,
                            else => .none,
                        };
                    }
                }.get;
                var sk = kinds[ins.a];
                if (sk == .none) sk = staticKind(f, ins.a);
                var dk = kinds[ins.dst];
                if (dk == .none) dk = staticKind(f, ins.dst);
                const k = if (sk != .none and sk != .conflict) sk else dk;
                if (k == .none or k == .conflict) {
                    kinds[ins.a] = .conflict;
                    kinds[ins.dst] = .conflict;
                } else {
                    markKind(&kinds, &freq, ins.a, k);
                    markKind(&kinds, &freq, ins.dst, k);
                }
                written[ins.dst] = true;
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS => {
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                plan.uses_cl_shift = true;
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_NEG_I32_SS, regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS, regtypes.OP_MUL_I32_IMM_SS,
            regtypes.OP_SUPER_ADD_I32_IMM_SS, regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                const is_u32_out = (s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0;
                const ak_in: PinKind = if (kinds[ins.a] == .u32 or (kinds[ins.a] == .none and staticScalarKind(f, ins.a) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, ins.a, ak_in);
                markKind(&kinds, &freq, ins.dst, if (is_u32_out) .u32 else .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_BOOL_NOT_SS => {
                markKind(&kinds, &freq, ins.a, .bool_v);
                markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            @intFromEnum(Op.cond_br) => {
                // cond_br tests 64-bit vals[a] != 0; compatible with bool/i32/u32.
                if (kinds[ins.a] == .none) markKind(&kinds, &freq, ins.a, .bool_v)
                else if (kinds[ins.a].isGpr()) freq[ins.a] +|= 1
                else kinds[ins.a] = .conflict;
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
            @intFromEnum(Op.super_br_if_lt_i32) => {
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                if (ins.op == @intFromEnum(Op.super_br_if_lt_i32) and ins.dst != NO_REG8) {
                    kinds[ins.dst] = .conflict;
                    written[ins.dst] = true;
                }
            },
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST => {
                markKind(&kinds, &freq, ins.a, .u32);
                markKind(&kinds, &freq, ins.b, .u32);
            },
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
                markKind(&kinds, &freq, ins.dst, .i32);
                markKind(&kinds, &freq, ins.a, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
                markKind(&kinds, &freq, ins.dst, .i32);
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS => {
                const gk: PinKind = if (((s16.extra >> 30) & 1) != 0) .u32 else .i32;
                markKind(&kinds, &freq, s16.dst, gk);
                markKind(&kinds, &freq, s16.a, gk);
                written[s16.dst] = true;
            },
            regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
                const gk: PinKind = if (((s16.extra >> 30) & 1) != 0) .u32 else .i32;
                markKind(&kinds, &freq, s16.dst, gk);
                written[s16.dst] = true;
            },
            @intFromEnum(Op.macro_branch_loop) => {
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
                markKind(&kinds, &freq, s16.a, .i32);
                if (sub != .br_if_lt_imm_i32) markKind(&kinds, &freq, s16.b, .i32);
                if (sub == .fuel_inc_lt_br_i32) written[s16.a] = true;
            },
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64);
                markKind(&kinds, &freq, ins.b, .f64);
                markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_NEG_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64);
                markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                markKind(&kinds, &freq, ins.a, .f64);
                markKind(&kinds, &freq, ins.b, .f64);
                if ((z_u & 0x200) == 0) markKind(&kinds, &freq, z_u & 0xFF, .f64);
                markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
                markKind(&kinds, &freq, ins.a, .f32);
                markKind(&kinds, &freq, ins.b, .f32);
                markKind(&kinds, &freq, ins.dst, .f32);
                written[ins.dst] = true;
            },
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                markKind(&kinds, &freq, ins.a, .f32);
                markKind(&kinds, &freq, ins.b, .f32);
                if ((z_u & 0x200) == 0) markKind(&kinds, &freq, z_u & 0xFF, .f32);
                markKind(&kinds, &freq, ins.dst, .f32);
                written[ins.dst] = true;
            },
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64);
                markKind(&kinds, &freq, ins.b, .f64);
                markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS => {
                markKind(&kinds, &freq, ins.a, .f64);
                markKind(&kinds, &freq, ins.b, .f64);
            },
            regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
            regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS => {
                markKind(&kinds, &freq, ins.a, .f32);
                markKind(&kinds, &freq, ins.b, .f32);
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                const k: PinKind = switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => .i32,
                    .add_f32, .sub_f32, .mul_f32 => .f32,
                    .add_f64, .sub_f64, .mul_f64 => .f64,
                };
                const chk_u32 = (s16.extra & (super_mod.SUPER_ARITH_EXTRA_U32_OUT | super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT)) != 0;
                if (k == .i32) {
                    const ak_a: PinKind = if (kinds[s16.a] == .u32 or (kinds[s16.a] == .none and staticScalarKind(f, s16.a) == .u32)) .u32 else .i32;
                    const ak_b: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                    markKind(&kinds, &freq, s16.a, ak_a);
                    markKind(&kinds, &freq, s16.b, ak_b);
                    markKind(&kinds, &freq, s16.dst, if (chk_u32) .u32 else .i32);
                } else {
                    if (chk_u32) {
                        kinds[s16.dst] = .conflict;
                    } else {
                        markKind(&kinds, &freq, s16.dst, k);
                    }
                    markKind(&kinds, &freq, s16.a, k);
                    markKind(&kinds, &freq, s16.b, k);
                }
                written[s16.dst] = true;
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                const k: PinKind = switch (ak0) {
                    .add_i32, .sub_i32, .mul_i32 => .i32,
                    .add_f32, .sub_f32, .mul_f32 => .f32,
                    .add_f64, .sub_f64, .mul_f64 => .f64,
                };
                markKind(&kinds, &freq, s16.a, k);
                markKind(&kinds, &freq, s16.b, k);
                markKind(&kinds, &freq, @intCast(s16.imm32), k);
                markKind(&kinds, &freq, s16.dst, k);
                written[s16.dst] = true;
            },
            regtypes.OP_MACRO_ARITH_I32_SS => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                if (sub == .shl_add_i32) plan.uses_cl_shift = true;
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.b, .i32);
                if (sub == .madd_i32 or sub == .msub_i32 or sub == .shl_add_i32 or sub == .clamp_i32) {
                    markKind(&kinds, &freq, bc.unpackMacroRegC(ins.imm32), .i32);
                }
                markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_GET_I32_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, false);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, true);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32);
            },
            regtypes.OP_ARRAY_GET_F64_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_f64, false);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .f64);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_F64_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_f64, true);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .f64);
            },
            regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_bool, false);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .bool_v);
                written[ins.dst] = true;
            },
            regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_bool, true);
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .bool_v);
            },
            regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.b, .i32);
                kinds[ins.dst] = .conflict;
                written[ins.dst] = true;
            },
            regtypes.OP_FIELD_GET_COMPACT_REF => {
                kinds[ins.a] = .conflict;
                kinds[ins.dst] = .conflict;
                written[ins.dst] = true;
            },
            @intFromEnum(Op.int_wrap) => {
                const dk: PinKind = if (ins.imm32 == -8 or ins.imm32 == -16 or ins.imm32 == -32) .u32 else .i32;
                markKind(&kinds, &freq, ins.a, dk);
                markKind(&kinds, &freq, ins.dst, dk);
                written[ins.dst] = true;
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tb: u8 = @truncate((imm_u >> 16) & 0x7F);
                kinds[ins.a] = .conflict;
                if (tb == @intFromEnum(ValTag.f64)) {
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (tb == @intFromEnum(ValTag.f32)) {
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (tb == @intFromEnum(ValTag.i32)) {
                    markKind(&kinds, &freq, ins.dst, .i32);
                } else if (tb == @intFromEnum(ValTag.u32)) {
                    markKind(&kinds, &freq, ins.dst, .u32);
                } else if (tb == @intFromEnum(ValTag.bool)) {
                    markKind(&kinds, &freq, ins.dst, .bool_v);
                } else {
                    kinds[ins.dst] = .conflict;
                }
                written[ins.dst] = true;
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tb: u8 = @truncate((imm_u >> 16) & 0x7F);
                kinds[ins.a] = .conflict;
                if (tb == @intFromEnum(ValTag.f64)) {
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (tb == @intFromEnum(ValTag.f32)) {
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (tb == @intFromEnum(ValTag.i32)) {
                    markKind(&kinds, &freq, ins.dst, .i32);
                } else if (tb == @intFromEnum(ValTag.u32)) {
                    markKind(&kinds, &freq, ins.dst, .u32);
                } else if (tb == @intFromEnum(ValTag.bool)) {
                    markKind(&kinds, &freq, ins.dst, .bool_v);
                } else {
                    kinds[ins.dst] = .conflict;
                }
            },
            regtypes.OP_CONV_I32_TO_U32_SS => {
                markKind(&kinds, &freq, ins.a, .i32);
                markKind(&kinds, &freq, ins.dst, .u32);
                written[ins.dst] = true;
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32) => {
                        markKind(&kinds, &freq, s16.a, .f32);
                        markKind(&kinds, &freq, s16.dst, .f32);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                        markKind(&kinds, &freq, s16.a, .f32);
                        markKind(&kinds, &freq, s16.b, .f32);
                        markKind(&kinds, &freq, s16.dst, .bool_v);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        markKind(&kinds, &freq, s16.a, .f64);
                        markKind(&kinds, &freq, s16.b, .f64);
                        markKind(&kinds, &freq, s16.dst, .bool_v);
                        written[s16.dst] = true;
                    },
                    else => {},
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                kinds[s16.a] = .conflict;
                const pk: PinKind = if (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64) .f64 else .i32;
                markKind(&kinds, &freq, s16.b, pk);
                markKind(&kinds, &freq, s16.dst, pk);
                written[s16.dst] = true;
            },
            @intFromEnum(Op.scratch_span_get) => {
                kinds[s16.a] = .conflict;
                const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                if (!const_idx) {
                    const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                    markKind(&kinds, &freq, s16.b, ik);
                }
                written[s16.dst] = true;
            },
            @intFromEnum(Op.scratch_span_set) => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik);
                if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
                    arr_freq[s16.a] +|= 1;
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                const imm_u: u32 = @bitCast(ins.imm32);
                if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    kinds[ins.a] = .conflict;
                    markKind(&kinds, &freq, ins.dst, .f32);
                    written[ins.dst] = true;
                } else {
                    plan.uses_vregs = true;
                    const vkind: u8 = @truncate(imm_u);
                    const av: u8 = @truncate((imm_u >> 8) & 0xFF);
                    kinds[ins.a] = .conflict;
                    if (plan.vreg_slot[ins.a] == NO_REG8 and !written[ins.a]) plan.vreg_slot[ins.a] = av;
                    if (plan.vreg_tag[ins.a] == 0 and !written[ins.a]) plan.vreg_tag[ins.a] = 17 + vkind;
                    if (live_vslot[ins.a] == NO_REG8) live_vslot[ins.a] = av;
                    if (live_vtag[ins.a] == 0) live_vtag[ins.a] = 17 + vkind;
                    if (!written[ins.a]) {
                        var found_inv = false;
                        var ii: usize = 0;
                        while (ii < plan.inv_vreg_len) : (ii += 1) {
                            if (plan.inv_vreg_bc[ii] == ins.a) { found_inv = true; break; }
                        }
                        if (!found_inv and plan.inv_vreg_len < plan.inv_vreg_bc.len) {
                            plan.inv_vreg_bc[plan.inv_vreg_len] = ins.a;
                            plan.inv_vreg_tag[plan.inv_vreg_len] = 17 + vkind;
                            plan.inv_vreg_len += 1;
                        }
                    }
                    markKind(&kinds, &freq, ins.dst, .f32);
                    written[ins.dst] = true;
                }
            },
            @intFromEnum(Op.vec_op) => {
                const op_u: u32 = @bitCast(ins.imm32);
                const base_op: u8 = @truncate(op_u & 0xFF);
                const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
                if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                    if (base_op == rt_mod.vec_math.VEC_OP_VEC2F) {
                        markKind(&kinds, &freq, ins.a, .f32);
                        markKind(&kinds, &freq, ins.a + 1, .f32);
                    } else if (vkind == rt_mod.vec_math.VEC_KIND_VEC2F) {
                        kinds[ins.a] = .conflict;
                        kinds[ins.a + 1] = .conflict;
                    }
                    kinds[ins.dst] = .conflict;
                    written[ins.dst] = true;
                    continue;
                }
                plan.uses_vregs = true;
                const dv: u8 = @truncate(s16.extra);
                const a0v: u8 = @truncate(s16.extra >> 8);
                const a1v: u8 = @truncate(s16.extra >> 16);
                const a2v: u8 = @truncate(s16.extra >> 24);
                const addInv = struct {
                    fn add(p: *LoopPinPlan, lvs: *[256]u8, lvt: *[256]u8, wr: *const [256]bool, bc_r: u16, tag_v: u8, slot_v: u8) void {
                        if (bc_r >= 256) return;
                        if (lvs[bc_r] == NO_REG8) lvs[bc_r] = slot_v;
                        if (lvt[bc_r] == 0) lvt[bc_r] = tag_v;
                        if (wr[bc_r]) return;
                        if (p.vreg_slot[bc_r] == NO_REG8) p.vreg_slot[bc_r] = slot_v;
                        if (p.vreg_tag[bc_r] == 0) p.vreg_tag[bc_r] = tag_v;
                        var ii: usize = 0;
                        while (ii < p.inv_vreg_len) : (ii += 1) {
                            if (p.inv_vreg_bc[ii] == @as(u8, @intCast(bc_r))) return;
                        }
                        if (p.inv_vreg_len < p.inv_vreg_bc.len) {
                            p.inv_vreg_bc[p.inv_vreg_len] = @intCast(bc_r);
                            p.inv_vreg_tag[p.inv_vreg_len] = tag_v;
                            p.inv_vreg_len += 1;
                        }
                    }
                }.add;
                var dst_vt: u8 = 0;
                switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F => {
                        markKind(&kinds, &freq, ins.a, .f32);
                        markKind(&kinds, &freq, ins.a + 1, .f32);
                        markKind(&kinds, &freq, ins.a + 2, .f32);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec3f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_VEC4F => {
                        markKind(&kinds, &freq, ins.a, .f32);
                        markKind(&kinds, &freq, ins.a + 1, .f32);
                        markKind(&kinds, &freq, ins.a + 2, .f32);
                        markKind(&kinds, &freq, ins.a + 3, .f32);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => {
                        const t: u8 = if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, t, a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, t, a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = t;
                        plan.recordPack(@intCast(ins.dst), dv, t);
                    },
                    rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.quatf), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.vec3f), a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec3f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.vec3f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.quatf), a1v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 2, @intFromEnum(ValTag.vec3f), a2v);
                        inline for (0..4) |col| plan.markDirtyVreg(dv + @as(u8, col));
                        dst_vt = @intFromEnum(ValTag.mat4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_MUL => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.mat4f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.mat4f), a1v);
                        inline for (0..4) |col| plan.markDirtyVreg(dv + @as(u8, col));
                        dst_vt = @intFromEnum(ValTag.mat4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => {
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a, @intFromEnum(ValTag.mat4f), a0v);
                        addInv(&plan, &live_vslot, &live_vtag, &written, ins.a + 1, @intFromEnum(ValTag.vec4f), a1v);
                        plan.markDirtyVreg(dv);
                        dst_vt = @intFromEnum(ValTag.vec4f);
                        plan.recordPack(@intCast(ins.dst), dv, dst_vt);
                    },
                    else => {},
                }
                kinds[ins.dst] = .conflict;
                live_vslot[ins.dst] = dv;
                live_vtag[ins.dst] = dst_vt;
                written[ins.dst] = true;
            },
            regtypes.OP_VEC_MOV => {
                plan.uses_vregs = true;
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                kinds[ins.a] = .conflict;
                kinds[ins.dst] = .conflict;
                if (!written[ins.a] and plan.vreg_slot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                    plan.vreg_slot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                }
                if (live_vslot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                    live_vslot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                }
                const src_vt = live_vtag[ins.a];
                if (src_vt == @intFromEnum(ValTag.mat4f)) {
                    inline for (0..4) |k| plan.markDirtyVreg(dv + @as(u8, k));
                } else {
                    plan.markDirtyVreg(dv);
                }
                if (src_vt != 0) {
                    plan.recordPack(@intCast(ins.dst), dv, src_vt);
                }
                live_vslot[ins.dst] = dv;
                live_vtag[ins.dst] = src_vt;
                written[ins.dst] = true;
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                        const pk: PinKind = if (kinds[s16.a] == .u32 and kinds[s16.b] == .u32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, pk);
                        markKind(&kinds, &freq, s16.b, pk);
                        markKind(&kinds, &freq, s16.dst, pk);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.bit_not) => {
                        const pk: PinKind = if (kinds[s16.a] == .u32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, pk);
                        markKind(&kinds, &freq, s16.dst, pk);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                        plan.uses_cl_shift = true;
                        markKind(&kinds, &freq, s16.a, .i32);
                        markKind(&kinds, &freq, s16.b, .i32);
                        markKind(&kinds, &freq, s16.dst, .i32);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.int_wrap) => {
                        const dk: PinKind = if (s16.imm32 == -8 or s16.imm32 == -16 or s16.imm32 == -32) .u32 else .i32;
                        markKind(&kinds, &freq, s16.a, dk);
                        markKind(&kinds, &freq, s16.dst, dk);
                        written[s16.dst] = true;
                    },
                    @intFromEnum(Op.math_binary) => {
                        markKind(&kinds, &freq, s16.a, .i32);
                        markKind(&kinds, &freq, s16.b, .i32);
                        markKind(&kinds, &freq, s16.dst, .i32);
                        written[s16.dst] = true;
                    },
                    else => {},
                }
            },
            @intFromEnum(Op.mov) => {
                const staticKind = struct {
                    fn get(func: *const bc.VerifiedFunction, r: u16) PinKind {
                        if (r >= 256 or r < func.param_count or r >= func.predecoded.entry_tags.len) return .none;
                        if (!func.predecoded.is_static_scalar.isSet(r)) return .none;
                        return switch (func.predecoded.entry_tags[r]) {
                            .i32 => .i32,
                            .u32 => .u32,
                            .f32 => .f32,
                            .f64 => .f64,
                            .bool => .bool_v,
                            else => .none,
                        };
                    }
                }.get;
                var sk = kinds[ins.a];
                if (sk == .none) sk = staticKind(f, ins.a);
                if (sk != .none and sk != .conflict and (kinds[ins.dst] == .none or kinds[ins.dst] == sk)) {
                    markKind(&kinds, &freq, ins.a, sk);
                    markKind(&kinds, &freq, ins.dst, sk);
                } else {
                    kinds[ins.a] = .conflict;
                    kinds[ins.dst] = .conflict;
                }
                written[ins.dst] = true;
            },
            @intFromEnum(Op.array_len) => {
                kinds[ins.a] = .conflict;
                markKind(&kinds, &freq, ins.dst, .u32);
                written[ins.dst] = true;
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const is_null = (s16.extra & 1) != 0;
                if (is_null) {
                    kinds[s16.a] = .conflict;
                } else {
                    const is_u32 = (s16.extra & 4) != 0;
                    markKind(&kinds, &freq, s16.a, if (is_u32) .u32 else .i32);
                }
            },
            regtypes.OP_ARRAY_GET_IC => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik);
                written[s16.dst] = true;
            },
            regtypes.OP_ARRAY_SET_IC => {
                kinds[s16.a] = .conflict;
                const ik: PinKind = if (kinds[s16.b] == .u32 or (kinds[s16.b] == .none and staticScalarKind(f, s16.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, s16.b, ik);
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                kinds[ins.a] = .conflict;
                if (ins.imm32 == 0) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .arr_i32, true);
                } else if (ins.imm32 == 1) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_i32, true);
                }
                markKind(&kinds, &freq, ins.b, .i32);
                markKind(&kinds, &freq, ins.dst, .i32);
            },
            regtypes.OP_SCRATCH_GET_SS => {
                kinds[ins.a] = .conflict;
                if (ins.imm32 != 0) {
                    const ik: PinKind = if (ins.imm32 == regtypes.SCRATCH_GET_SS_STATIC_U32_IDX) .u32 else .i32;
                    markKind(&kinds, &freq, ins.b, ik);
                } else {
                    kinds[ins.b] = .conflict;
                }
                // Pass 2 below propagates downstream usage of `ins.dst` to `arr_kind[ins.a]`!
                written[ins.dst] = true;
            },
            regtypes.OP_SCRATCH_SET_SS => {
                kinds[ins.a] = .conflict;
                const ik: PinKind = if (kinds[ins.b] == .u32 or (kinds[ins.b] == .none and staticScalarKind(f, ins.b) == .u32)) .u32 else .i32;
                markKind(&kinds, &freq, ins.b, ik);
                const vt_b: u8 = @intCast(ins.imm32);
                if (vt_b == @intFromEnum(ValTag.f32)) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f32, true);
                    markKind(&kinds, &freq, ins.dst, .f32);
                } else if (vt_b == @intFromEnum(ValTag.f64)) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f64, true);
                    markKind(&kinds, &freq, ins.dst, .f64);
                } else if (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)) {
                    if (intScratchHoistKind(local_scratch_ek[ins.a])) |hk_int| {
                        markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, hk_int, true);
                    } else {
                        arr_freq[ins.a] = 0;
                    }
                    markKind(&kinds, &freq, ins.dst, if (vt_b == @intFromEnum(ValTag.u32)) .u32 else .i32);
                } else {
                    kinds[ins.dst] = .conflict;
                }
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt),
                    @intFromEnum(regtypes.FastCallId.math_abs),
                    => {
                        markKind(&kinds, &freq, ins.a, .f64);
                        markKind(&kinds, &freq, ins.dst, .f64);
                    },
                    @intFromEnum(regtypes.FastCallId.math_imul) => {
                        markKind(&kinds, &freq, ins.a, .i32);
                        markKind(&kinds, &freq, ins.a + 1, .i32);
                        markKind(&kinds, &freq, ins.dst, .i32);
                    },
                    @intFromEnum(regtypes.FastCallId.math_clz32) => {
                        markKind(&kinds, &freq, ins.a, .i32);
                        markKind(&kinds, &freq, ins.dst, .i32);
                    },
                    @intFromEnum(regtypes.FastCallId.math_fround) => {
                        kinds[ins.a] = .conflict;
                        markKind(&kinds, &freq, ins.dst, .f32);
                    },
                    else => kinds[ins.dst] = .conflict,
                }
                written[ins.dst] = true;
            },
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                const ck: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                const pk: PinKind = switch (ck) {
                    .lt_i32, .le_i32, .gt_i32, .ge_i32 => .i32,
                    .lt_u32, .le_u32, .gt_u32, .ge_u32 => .u32,
                    .lt_f32, .le_f32, .gt_f32, .ge_f32 => .f32,
                    .lt_f64, .le_f64, .gt_f64, .ge_f64 => .f64,
                    else => .conflict,
                };
                markKind(&kinds, &freq, s16.a, pk);
                markKind(&kinds, &freq, s16.b, pk);
                if (s16.dst != 0xFFFF) {
                    kinds[s16.dst] = .conflict;
                    written[s16.dst] = true;
                }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.clz32)) {
                    markKind(&kinds, &freq, s16.a, .i32);
                    markKind(&kinds, &freq, s16.dst, .i32);
                } else {
                    markKind(&kinds, &freq, s16.a, .f64);
                    markKind(&kinds, &freq, s16.dst, .f64);
                }
                written[s16.dst] = true;
            },
            @intFromEnum(Op.math_binary) => {
                markKind(&kinds, &freq, s16.a, .i32);
                markKind(&kinds, &freq, s16.b, .i32);
                markKind(&kinds, &freq, s16.dst, .i32);
                written[s16.dst] = true;
            },
            @intFromEnum(Op.conv_scalar) => {
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                if (conv == .checked_to_f64) {
                    markKind(&kinds, &freq, s16.dst, .f64);
                } else if (conv == .checked_to_f32) {
                    markKind(&kinds, &freq, s16.dst, .f32);
                } else {
                    markKind(&kinds, &freq, s16.dst, .i32);
                }
                written[s16.dst] = true;
            },
            else => {
                if (ins.dst != NO_REG8) {
                    kinds[ins.dst] = .conflict;
                    written[ins.dst] = true;
                }
            },
        }
    }

    // Pass 2: Infer `OP_SCRATCH_GET_SS` / `OP_ARRAY_GET_IC` / `OP_ARRAY_SET_IC` span/array element kinds
    // and back-propagate wide-vector tags across `OP_VEC_MOV` so loop-invariant inputs (qStep/parentTrs/acc)
    // are validated once in the preheader!
    var pc2 = loop.hdr_pc;
    while (pc2 <= loop.latch_pc) : (pc2 += 1) {
        const ins = ops[pc2];
        const s16 = f.predecoded.fused_stream[pc2];
        if (ins.op == regtypes.OP_SCRATCH_GET_SS) {
            const dk = kinds[ins.dst];
            if (dk == .f32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f32, false);
                freq[ins.dst] +|= 1;
            } else if (dk == .f64) {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_f64, false);
                freq[ins.dst] +|= 1;
            } else if (dk == .i32 or dk == .u32) {
                if (intScratchHoistKind(local_scratch_ek[ins.a])) |hk_int| {
                    markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, hk_int, false);
                }
                freq[ins.dst] +|= 1;
            } else if (dk == .bool_v) {
                markArr(&arr_freq, &arr_kind, &arr_mut, ins.a, .scratch_bool, false);
                freq[ins.dst] +|= 1;
            } else if (dk == .none) {
                kinds[ins.dst] = .conflict;
            }
        } else if (ins.op == @intFromEnum(Op.scratch_span_get)) {
            var dk = kinds[s16.dst];
            if (dk == .none and s16.dst >= f.param_count and s16.dst < f.predecoded.entry_tags.len and f.predecoded.is_static_scalar.isSet(s16.dst)) {
                dk = switch (f.predecoded.entry_tags[s16.dst]) {
                    .f32 => .f32,
                    .f64 => .f64,
                    .i32 => .i32,
                    .u32 => .u32,
                    .bool => .bool_v,
                    else => .none,
                };
            }
            if (dk == .f32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f32, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .f64) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f64, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .i32 or dk == .u32) {
                if (intScratchHoistKind(local_scratch_ek[s16.a])) |hk_int| {
                    markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, hk_int, false);
                }
                freq[s16.dst] +|= 1;
            } else if (dk == .bool_v) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_bool, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .none) {
                kinds[s16.dst] = .conflict;
            }
        } else if (ins.op == @intFromEnum(Op.scratch_span_set)) {
            if (s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
                if (intScratchHoistKind(local_scratch_ek[s16.a])) |hk_int| {
                    markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, hk_int, true);
                } else if (arr_kind[s16.a] != .none) {
                    arr_mut[s16.a] = true;
                }
            } else {
                var vk = kinds[s16.dst];
                if (vk == .none and s16.dst >= f.param_count and s16.dst < f.predecoded.entry_tags.len and f.predecoded.is_static_scalar.isSet(s16.dst)) {
                    vk = switch (f.predecoded.entry_tags[s16.dst]) {
                        .f32 => .f32,
                        .f64 => .f64,
                        .i32 => .i32,
                        .u32 => .u32,
                        .bool => .bool_v,
                        else => .none,
                    };
                }
                if (vk == .f32) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f32, true);
                } else if (vk == .f64) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_f64, true);
                } else if (vk == .i32 or vk == .u32) {
                    if (intScratchHoistKind(local_scratch_ek[s16.a])) |hk_int| {
                        markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, hk_int, true);
                    }
                } else if (vk == .bool_v) {
                    markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .scratch_bool, true);
                }
            }
        } else if (ins.op == regtypes.OP_ARRAY_GET_IC) {
            const dk = kinds[s16.dst];
            if (dk == .f32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f32, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .f64) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f64, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .i32 or dk == .u32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_i32, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .bool_v) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_bool, false);
                freq[s16.dst] +|= 1;
            } else if (dk == .none) {
                kinds[s16.dst] = .conflict;
            }
        } else if (ins.op == regtypes.OP_ARRAY_SET_IC) {
            var vk = kinds[s16.dst];
            if (vk == .none and s16.dst >= f.param_count and s16.dst < f.predecoded.entry_tags.len and f.predecoded.is_static_scalar.isSet(s16.dst)) {
                vk = switch (f.predecoded.entry_tags[s16.dst]) {
                    .i32 => .i32,
                    .u32 => .u32,
                    .f32 => .f32,
                    .f64 => .f64,
                    .bool => .bool_v,
                    else => .none,
                };
            }
            if (vk == .f32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f32, true);
            } else if (vk == .f64) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_f64, true);
            } else if (vk == .i32 or vk == .u32) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_i32, true);
            } else if (vk == .bool_v) {
                markArr(&arr_freq, &arr_kind, &arr_mut, s16.a, .arr_or_scratch_bool, true);
            }
        }
    }
    if (plan.uses_vregs) {
        var bpc = loop.latch_pc;
        while (true) {
            const ins = ops[bpc];
            if (ins.op == regtypes.OP_VEC_MOV) {
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const dvt = live_vtag[ins.dst];
                if (dvt != 0) {
                    if (live_vtag[ins.a] == 0) live_vtag[ins.a] = dvt;
                    var written_before = false;
                    var spc = loop.hdr_pc;
                    while (spc < bpc) : (spc += 1) {
                        if (ops[spc].dst == ins.a) { written_before = true; break; }
                    }
                    if (!written_before) {
                        if (plan.vreg_tag[ins.a] == 0) plan.vreg_tag[ins.a] = dvt;
                        if (plan.vreg_slot[ins.a] == NO_REG8 and ins.a < f.predecoded.vreg_map.len and f.predecoded.vreg_map[ins.a] < 255) {
                            plan.vreg_slot[ins.a] = @intCast(f.predecoded.vreg_map[ins.a]);
                        }
                        var found_inv = false;
                        var ii: usize = 0;
                        while (ii < plan.inv_vreg_len) : (ii += 1) {
                            if (plan.inv_vreg_bc[ii] == ins.a) { found_inv = true; break; }
                        }
                        if (!found_inv and plan.inv_vreg_len < plan.inv_vreg_bc.len) {
                            plan.inv_vreg_bc[plan.inv_vreg_len] = ins.a;
                            plan.inv_vreg_tag[plan.inv_vreg_len] = dvt;
                            plan.inv_vreg_len += 1;
                        }
                    }
                    if (dvt == @intFromEnum(ValTag.mat4f)) {
                        inline for (0..4) |k| plan.markDirtyVreg(dv + @as(u8, k));
                    } else {
                        plan.markDirtyVreg(dv);
                    }
                    plan.recordPack(@intCast(ins.dst), dv, dvt);
                }
            }
            if (bpc == loop.hdr_pc) break;
            bpc -= 1;
        }
    }

    // Invalidate any hoist candidate written inside the loop.
    for (0..256) |r| {
        if (written[r]) arr_freq[r] = 0;
    }

    // Pick top-2 hoist candidates: #1 in (%r10 = data_ptr, %r11 = len), #2 in (%xmm14 = data_ptr2, %xmm15 = len2).
    if (plan.uses_vregs) {
        plan.hoist_kind = .vregs_base;
    } else {
        var best_arr_freq: u32 = 0;
        var best_arr_reg: u8 = NO_REG8;
        for (0..256) |r| {
            if (arr_freq[r] > best_arr_freq and arr_kind[r] != .none) {
                best_arr_freq = arr_freq[r];
                best_arr_reg = @intCast(r);
            }
        }
        if (best_arr_reg != NO_REG8) {
            plan.hoist_kind = arr_kind[best_arr_reg];
            plan.hoist_reg = best_arr_reg;
            plan.hoist_mut = arr_mut[best_arr_reg];
            // Pick 2nd invariant array/span (must be used >= 2 times to amortize preheader check!).
            var best2_freq: u32 = 1;
            var best2_reg: u8 = NO_REG8;
            for (0..256) |r| {
                if (r == best_arr_reg) continue;
                if (arr_freq[r] > best2_freq and arr_kind[r] != .none and arr_kind[r] != .vregs_base) {
                    best2_freq = arr_freq[r];
                    best2_reg = @intCast(r);
                }
            }
            if (best2_reg != NO_REG8) {
                plan.hoist2_kind = arr_kind[best2_reg];
                plan.hoist2_reg = best2_reg;
                plan.hoist2_mut = arr_mut[best2_reg];
            }
        }
    }
    // Verify OP_MOV_SS / Op.mov kind consistency across the full loop (fix #608 #2).
    var mov_changed = true;
    while (mov_changed) {
        mov_changed = false;
        var mpc = loop.hdr_pc;
        while (mpc <= loop.latch_pc) : (mpc += 1) {
            const mins = ops[mpc];
            if (mins.op == regtypes.OP_MOV_SS or mins.op == @intFromEnum(Op.mov)) {
                if (kinds[mins.a] != kinds[mins.dst] or kinds[mins.a] == .none or kinds[mins.a] == .conflict) {
                    if (kinds[mins.a] != .conflict) {
                        kinds[mins.a] = .conflict;
                        mov_changed = true;
                    }
                    if (kinds[mins.dst] != .conflict) {
                        kinds[mins.dst] = .conflict;
                        mov_changed = true;
                    }
                }
            }
        }
    }

    // Clear any OP_SCRATCH_GET_SS / scratch_span_get / OP_ARRAY_GET_IC dst whose span/arr was NOT selected as hoisted.
    pc2 = loop.hdr_pc;
    while (pc2 <= loop.latch_pc) : (pc2 += 1) {
        const ins = ops[pc2];
        if (ins.op == regtypes.OP_SCRATCH_GET_SS) {
            const ok1 = (plan.hoist_reg == ins.a and
                (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool));
            const ok2 = (plan.hoist2_reg == ins.a and
                (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool));
            if (!ok1 and !ok2) kinds[ins.dst] = .conflict;
        } else if (ins.op == @intFromEnum(Op.scratch_span_get)) {
            const s16 = f.predecoded.fused_stream[pc2];
            const ok1 = (plan.hoist_reg == s16.a and
                (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool));
            const ok2 = (plan.hoist2_reg == s16.a and
                (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool));
            if (!ok1 and !ok2) kinds[s16.dst] = .conflict;
        } else if (ins.op == regtypes.OP_ARRAY_GET_IC) {
            const s16 = f.predecoded.fused_stream[pc2];
            const ok1 = (plan.hoist_reg == s16.a and
                (plan.hoist_kind == .arr_or_scratch_i32 or plan.hoist_kind == .arr_or_scratch_f32 or plan.hoist_kind == .arr_or_scratch_f64 or plan.hoist_kind == .arr_or_scratch_bool));
            const ok2 = (plan.hoist2_reg == s16.a and
                (plan.hoist2_kind == .arr_or_scratch_i32 or plan.hoist2_kind == .arr_or_scratch_f32 or plan.hoist2_kind == .arr_or_scratch_f64 or plan.hoist2_kind == .arr_or_scratch_bool));
            if (!ok1 and !ok2) kinds[s16.dst] = .conflict;
        }
    }

    // Rank Top-6 GPRs (leaving >= 1 scratch GPR if hoisting uses %r10/%r11).
    const isStaticOk = struct {
        fn check(func: *const bc.VerifiedFunction, r: u8, k: PinKind) bool {
            return r >= func.param_count and
                r < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(r) and
                func.predecoded.entry_tags[r] == k.toValTag();
        }
    }.check;
    // Conservative live-in detection across loop body (marks any reg read before an unconditional write).
    var li_pc = loop.hdr_pc;
    var li_written: [256]bool = @splat(false);
    while (li_pc <= loop.latch_pc) : (li_pc += 1) {
        if (li_pc != loop.hdr_pc and li_pc < is_tgt.len and is_tgt[li_pc]) {
            @memset(&li_written, false);
        }
        const lins = ops[li_pc];
        const ls16 = f.predecoded.fused_stream[li_pc];
        // Read operands (a, b, and extra/dst when read) before marking dst written.
        const markRead = struct {
            fn m(li: *[256]bool, wr: *const [256]bool, r: u16) void {
                if (r < 256 and !wr[r]) li[r] = true;
            }
        }.m;
        if (lins.op == regtypes.OP_COLD_SIDECAR) {
            markRead(&live_in, &li_written, ls16.a);
            if (ls16.op != @intFromEnum(Op.neg_f32)) markRead(&live_in, &li_written, ls16.b);
        } else if (lins.op == @intFromEnum(Op.scratch_span_get)) {
            markRead(&live_in, &li_written, ls16.a);
            if ((ls16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) == 0) {
                markRead(&live_in, &li_written, ls16.b);
            }
        } else if (lins.op == @intFromEnum(Op.scratch_span_set)) {
            markRead(&live_in, &li_written, ls16.a);
            markRead(&live_in, &li_written, ls16.b);
            if (ls16.extra != super_mod.SCRATCH_SET_EXTRA_IMM_INT) {
                markRead(&live_in, &li_written, ls16.dst);
            }
        } else if (lins.op == regtypes.OP_WARM_PURE_SIDECAR) {
            markRead(&live_in, &li_written, ls16.a);
            if (ls16.op != @intFromEnum(Op.bit_not) and ls16.op != @intFromEnum(Op.int_wrap)) {
                markRead(&live_in, &li_written, ls16.b);
            }
        } else if (lins.op == @intFromEnum(Op.super_field_get_ic_arith) or
            lins.op == @intFromEnum(Op.super_br_if_cmp_i32) or
            lins.op == @intFromEnum(Op.super_fuel_br_if_cmp) or
            lins.op == @intFromEnum(Op.math_unary) or
            lins.op == @intFromEnum(Op.math_binary) or
            lins.op == @intFromEnum(Op.conv_scalar) or
            lins.op == regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS or
            lins.op == regtypes.OP_SUPER_ARITH2_SS or
            lins.op == regtypes.OP_ARRAY_GET_IC or
            lins.op == regtypes.OP_ARRAY_SET_IC)
        {
            markRead(&live_in, &li_written, ls16.a);
            markRead(&live_in, &li_written, ls16.b);
            if (lins.op == regtypes.OP_SUPER_ARITH2_SS) markRead(&live_in, &li_written, @intCast(@as(u32, @bitCast(ls16.imm32)) & 0xFF));
            if (lins.op == regtypes.OP_ARRAY_SET_IC) markRead(&live_in, &li_written, ls16.dst);
        } else {
            if (lins.op != regtypes.OP_CONST_I32_SS and lins.op != regtypes.OP_CONST_U32_SS and
                lins.op != regtypes.OP_CONST_BOOL_SS and lins.op != regtypes.OP_CONST_F32_SS and
                lins.op != regtypes.OP_CONST_F64_SS and lins.op != @intFromEnum(Op.nop) and
                lins.op != @intFromEnum(Op.fuel) and lins.op != @intFromEnum(Op.br))
            {
                markRead(&live_in, &li_written, lins.a);
                markRead(&live_in, &li_written, lins.b);
            }
            if (lins.op == regtypes.OP_SUPER_FOR_INC1_LT_I32_SS or
                lins.op == regtypes.OP_FOR_INC_STRIDE_LT_I32_SS or
                lins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS or
                lins.op == regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS or
                lins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS or
                lins.op == regtypes.OP_ARRAY_SET_I32_IC_SS or
                lins.op == regtypes.OP_ARRAY_SET_F64_IC_SS or
                lins.op == regtypes.OP_ARRAY_SET_BOOL_IC_SS or
                lins.op == regtypes.OP_SCRATCH_SET_SS or
                lins.op == regtypes.OP_FIELD_SET_COMPACT_SCALAR or
                lins.op == regtypes.OP_ARRAY_SWAP_I32_IC)
            {
                markRead(&live_in, &li_written, lins.dst);
            }
            if (lins.op == regtypes.OP_FMUL_FADD_F64_SS or lins.op == regtypes.OP_FMUL_FSUB_F64_SS or
                lins.op == regtypes.OP_FMUL_FADD_F32_SS or lins.op == regtypes.OP_FMUL_FSUB_F32_SS)
            {
                const z_u: u32 = @bitCast(lins.imm32);
                if ((z_u & 0x200) == 0) markRead(&live_in, &li_written, @intCast(z_u & 0xFF));
            }
        }
        if (lins.op == regtypes.OP_COLD_SIDECAR or lins.op == regtypes.OP_WARM_PURE_SIDECAR or lins.op == @intFromEnum(Op.scratch_span_get)) {
            if (ls16.dst < 256) li_written[ls16.dst] = true;
        } else switch (lins.op) {
            @intFromEnum(Op.nop),
            @intFromEnum(Op.fuel),
            @intFromEnum(Op.br),
            @intFromEnum(Op.cond_br),
            @intFromEnum(Op.gc_safepoint),
            @intFromEnum(Op.super_br_if_eq_imm),
            @intFromEnum(Op.macro_branch_loop),
            regtypes.OP_BR_IF_NULL_FAST,
            regtypes.OP_BR_IF_NOT_NULL_FAST,
            regtypes.OP_BR_IF_LT_I32_FAST,
            regtypes.OP_BR_IF_LE_I32_FAST,
            regtypes.OP_BR_IF_EQ_I32_FAST,
            regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_EQ_I32_FAST,
            regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
            regtypes.OP_BR_IF_LT_U32_FAST,
            regtypes.OP_BR_IF_LE_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_U32_FAST,
            regtypes.OP_FUEL_BR_IF_LE_U32_FAST,
            regtypes.OP_BR_IF_LT_F64_SS,
            regtypes.OP_BR_IF_NLT_F64_SS,
            regtypes.OP_FUEL_BR_IF_LT_F64_SS,
            regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS,
            regtypes.OP_BR_IF_NLE_F64_SS,
            regtypes.OP_FUEL_BR_IF_LE_F64_SS,
            regtypes.OP_FUEL_BR_IF_NLE_F64_SS,
            regtypes.OP_BR_IF_LT_F32_SS,
            regtypes.OP_BR_IF_NLT_F32_SS,
            regtypes.OP_FUEL_BR_IF_LT_F32_SS,
            regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
            regtypes.OP_BR_IF_LE_F32_SS,
            regtypes.OP_BR_IF_NLE_F32_SS,
            regtypes.OP_FUEL_BR_IF_LE_F32_SS,
            regtypes.OP_FUEL_BR_IF_NLE_F32_SS,
            regtypes.OP_ARRAY_SET_I32_IC_SS,
            regtypes.OP_ARRAY_SET_F64_IC_SS,
            regtypes.OP_ARRAY_SET_BOOL_IC_SS,
            regtypes.OP_SCRATCH_SET_SS,
            regtypes.OP_FIELD_SET_COMPACT_SCALAR,
            regtypes.OP_FIELD_SET_COMPACT_REF,
            regtypes.OP_ARRAY_SET_IC,
            regtypes.OP_ARRAY_SWAP_I32_IC,
            => {},
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                if (ls16.dst < 256) li_written[ls16.dst] = true;
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                if (ls16.dst < 256) li_written[ls16.dst] = true;
            },
            else => {
                if (lins.dst != NO_REG8) li_written[lins.dst] = true;
            },
        }
    }

    const max_gprs: usize = if (plan.uses_cl_shift) 4 else if (plan.hoist_kind != .none) 5 else 6;
    var gpr_used: [256]bool = @splat(false);
    var gpr_pool_idx: usize = 0;
    while (plan.gpr_len < max_gprs and gpr_pool_idx < LOOP_GPR_POOL.len) {
        const phys = LOOP_GPR_POOL[gpr_pool_idx];
        gpr_pool_idx += 1;
        if (plan.uses_cl_shift and phys == R_CL_SCRATCH) continue;
        var best_f: u32 = 1; // pin only regs used >= 2 times in loop!
        var best_r: i32 = -1;
        for (0..256) |r| {
            if (gpr_used[r] or !kinds[r].isGpr()) continue;
            // P2-1: Never pin ref-capable or unguarded non-static dynamic regs (0-trip flush corrupts 64-bit values).
            if (f.predecoded.may_hold_ref.isSet(r)) continue;
            if (!live_in[r] and !isStaticOk(f, @intCast(r), kinds[r])) continue;
            if (freq[r] > best_f) {
                best_f = freq[r];
                best_r = @intCast(r);
            }
        }
        if (best_r < 0) break;
        const ru: u8 = @intCast(best_r);
        gpr_used[ru] = true;
        plan.gpr_slot[ru] = @intCast(plan.gpr_len);
        const li = live_in[ru];
        plan.gprs[plan.gpr_len] = .{
            .bc_reg = ru,
            .phys = phys,
            .kind = kinds[ru],
            .live_in = li,
            .needs_guard = li and !isStaticOk(f, ru, kinds[ru]),
        };
        plan.gpr_len += 1;
    }

    // Rank Top-12 XMMs (`%xmm4..%xmm15`, reserving xmm4/xmm5 for vregs; hoist2 lives in LoopFrameState L1d!).
    var xmm_used: [256]bool = @splat(false);
    for (LOOP_XMM_POOL) |phys| {
        if (plan.uses_vregs and phys < 6) continue;
        var best_f: u32 = 1;
        var best_r: i32 = -1;
        for (0..256) |r| {
            if (xmm_used[r] or !kinds[r].isXmmScalar()) continue;
            // P2-1: Never pin ref-capable or unguarded non-static dynamic regs (0-trip flush corrupts 64-bit values).
            if (f.predecoded.may_hold_ref.isSet(r)) continue;
            if (!live_in[r] and !isStaticOk(f, @intCast(r), kinds[r])) continue;
            if (freq[r] > best_f) {
                best_f = freq[r];
                best_r = @intCast(r);
            }
        }
        if (best_r < 0) break;
        const ru: u8 = @intCast(best_r);
        xmm_used[ru] = true;
        plan.xmm_slot[ru] = @intCast(plan.xmm_len);
        const li = live_in[ru];
        plan.xmms[plan.xmm_len] = .{
            .bc_reg = ru,
            .phys = phys,
            .kind = kinds[ru],
            .live_in = li,
            .needs_guard = li and !isStaticOk(f, ru, kinds[ru]),
        };
        plan.xmm_len += 1;
    }

    // Require at least 1 pinned register or hoist to justify preheader setup.
    if (plan.gpr_len == 0 and plan.xmm_len == 0 and plan.hoist_kind == .none) return null;
    // Mark all written pinned regs dirty conservatively so EVERY loop-exit/cold-exit flush is 100% sound.
    for (0..plan.gpr_len) |gi| {
        const g = &plan.gprs[gi];
        if (written[g.bc_reg]) {
            g.dirty = true;
            plan.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys));
        }
    }
    for (0..plan.xmm_len) |xi| {
        const x = &plan.xmms[xi];
        if (written[x.bc_reg]) {
            x.dirty = true;
            plan.dirty_xmm_mask |= (@as(u16, 1) << @intCast(x.phys));
            // Conservative: mark unwashed only if written by a float op below (updated per-op during emit)!
        }
    }
    return plan;
}

fn emitPinnedLoopLoadGpr(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst: u8, bc_reg: u16) void {
    if (plan.getGpr(bc_reg)) |g| {
        cb.movR32R32(dst, g.phys);
    } else {
        cb.loadR32(dst, R_VALS, @as(i32, bc_reg) * 8);
    }
}

fn emitPinnedLoopStoreGpr(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src: u8) void {
    if (plan.getGprMut(bc_reg)) |g| {
        cb.movR32R32(g.phys, src);
        g.dirty = true;
        plan.dirty_gpr_mask |= (@as(u16, 1) << @intCast(g.phys));
    } else {
        cb.storeR64(R_VALS, @as(i32, bc_reg) * 8, src);
    }
}

fn emitPinnedLoopLoadF64(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst_xmm: u8, bc_reg: u16) void {
    if (plan.getXmm(bc_reg)) |x| {
        if (dst_xmm != x.phys) cb.sseSdRR(0x10, dst_xmm, x.phys);
    } else {
        cb.sseSdMem(0x10, dst_xmm, R_VALS, @as(i32, bc_reg) * 8);
    }
}

fn emitPinnedLoopLoadF32(cb: *StencilCodeBuf, plan: *const LoopPinPlan, dst_xmm: u8, bc_reg: u16) void {
    if (plan.getXmm(bc_reg)) |x| {
        if (dst_xmm != x.phys) cb.sseSsRR(0x10, dst_xmm, x.phys);
    } else {
        cb.sseSsMem(0x10, dst_xmm, R_VALS, @as(i32, bc_reg) * 8);
    }
}

fn emitPinnedLoopStoreF64(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src_xmm: u8, may_nan: bool) void {
    if (plan.getXmmMut(bc_reg)) |x| {
        if (x.phys != src_xmm) cb.sseSdRR(0x10, x.phys, src_xmm);
        x.dirty = true;
        const bit = @as(u16, 1) << @intCast(x.phys);
        plan.dirty_xmm_mask |= bit;
        if (may_nan) {
            x.unwashed = true;
            plan.unwashed_nan_mask |= bit;
        }
    } else {
        // Unpinned spill to vals[] MUST canonicalize NaN!
        if (may_nan) cb.canonF64XmmInPlace(src_xmm);
        cb.sseSdStore(R_VALS, @as(i32, bc_reg) * 8, src_xmm);
    }
}

fn emitPinnedLoopStoreF32(cb: *StencilCodeBuf, plan: *LoopPinPlan, bc_reg: u16, src_xmm: u8, may_nan: bool) void {
    if (plan.getXmmMut(bc_reg)) |x| {
        if (x.phys != src_xmm) cb.sseSsRR(0x10, x.phys, src_xmm);
        x.dirty = true;
        const bit = @as(u16, 1) << @intCast(x.phys);
        plan.dirty_xmm_mask |= bit;
        if (may_nan) {
            x.unwashed = true;
            plan.unwashed_nan_mask |= bit;
        }
    } else {
        if (may_nan) cb.canonF32XmmInPlace(src_xmm);
        cb.movdGprFromXmm(R_RAX, src_xmm);
        cb.storeR64(R_VALS, @as(i32, bc_reg) * 8, R_RAX);
    }
}

fn emitPinnedLoopScratchCacheResolve(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *const LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    const_idx: ?u32,
    check_idx_tag: bool,
    require_mut: bool,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    // Save hoisted (r10, r11) in volatile xmm2/xmm3 (canonF32/F64InPlace(0) only touches xmm0 & rax!).
    if (plan.hoist_kind != .none) {
        cb.movqXmmFromGpr(2, R_R10);
        cb.movqXmmFromGpr(3, R_R11);
    }
    cb.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8);
    cb.testR64R64(R_RAX, R_RAX);
    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.movR64R64(R_R11, R_RAX);
    cb.shrR64Imm8(R_R11, 5);
    cb.xorR64R64(R_R11, R_RAX);
    cb.andR32Imm32(R_R11, 31);
    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
    cb.addR64R64(R_R10, R_R11);
    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    if (require_mut) {
        cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    }
    if (const_idx) |ci| {
        cb.movImm32z(R_R11, ci);
    } else {
        if (check_idx_tag and plan.getGpr(idx_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(idx_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ok_i = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok_i);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_R11, idx_reg);
    }
    cb.cmpR32Mem(R_R11, R_R10, OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
}

fn emitPinnedLoopScratchGetInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    dst_reg: u16,
    const_idx: ?u32,
    check_idx_tag: bool,
    write_tag: bool,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    try emitPinnedLoopScratchCacheResolve(cb, alloc, plan, span_reg, idx_reg, const_idx, check_idx_tag, false, pc, cur_blk_start, cur_blk_cost);
    if (plan.getXmm(dst_reg)) |xd| {
        if (xd.kind == .f64) {
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.sseSdIdx(0x10, xd.phys, R_R10, R_R11, 3);
            plan.markDirtyXmm(dst_reg, false);
            if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f64));
        } else {
            cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.sseSsIdx(0x10, xd.phys, R_R10, R_R11, 2);
            plan.markDirtyXmm(dst_reg, false);
            if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f32));
        }
    } else if (plan.getGpr(dst_reg) != null) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.loadIdxU8z(R_R11, R_R10, R_R11);
        cb.xorR32R32(R_RAX, R_RAX);
        cb.testR32R32(R_R11, R_R11);
        cb.setccR8(0x95, R_RAX);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.bool));
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_i8);
        cb.loadIdxI8Scale(R_RAX, R_R10, R_R11, 0);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.loadIdxU8z(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_u32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        emitPinnedLoopStoreGpr(cb, plan, dst_reg, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
    } else {
        const sdst: i32 = @as(i32, dst_reg) * 8;
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        const k_f64 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        const k_f32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.loadIdxU8z(R_R11, R_R10, R_R11);
        cb.xorR32R32(R_RAX, R_RAX);
        cb.testR32R32(R_R11, R_R11);
        cb.setccR8(0x95, R_RAX);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.bool));
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_i8);
        cb.loadIdxI8Scale(R_RAX, R_R10, R_R11, 0);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.loadIdxU8z(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_f64);
        cb.loadIdxR64(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f64));
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.i32));
        const e5 = cb.jmpRel32();
        cb.patchRel32Here(k_u32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
        const e6 = cb.jmpRel32();
        cb.patchRel32Here(k_f32);
        cb.loadIdxR32(R_RAX, R_R10, R_R11);
        cb.storeR64(R_VALS, sdst, R_RAX);
        if (write_tag) cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.f32));
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
        cb.patchRel32Here(e5);
        cb.patchRel32Here(e6);
    }
    if (plan.hoist_kind != .none) {
        cb.movqGprFromXmm(R_R10, 2);
        cb.movqGprFromXmm(R_R11, 3);
    }
}

fn emitPinnedLoopScratchSetInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    plan: *const LoopPinPlan,
    span_reg: u16,
    idx_reg: u16,
    val_reg: u16,
    imm_int: ?u32,
    check_idx_tag: bool,
    check_val_tag: bool,
    val_tag_hint: ?u8,
    pc: usize,
    cur_blk_start: u16,
    cur_blk_cost: u16,
) !void {
    try emitPinnedLoopScratchCacheResolve(cb, alloc, plan, span_reg, idx_reg, null, check_idx_tag, true, pc, cur_blk_start, cur_blk_cost);
    if (imm_int) |imm_u| {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        const k_bool = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        cb.patchRel32Here(k_i32);
        cb.movImm32z(R_RAX, imm_u);
        cb.storeIdxR32(R_R10, R_R11, R_RAX);
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_bool);
        cb.movImm32z(R_RAX, if (imm_u != 0) 1 else 0);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.patchRel32Here(k_i8);
        cb.movImm32z(R_RAX, imm_u & 0xFF);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
    } else if (val_tag_hint == @intFromEnum(ValTag.f64)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF64(cb, plan, 0, val_reg);
        cb.canonF64XmmInPlace(0);
        cb.sseSdStoreIdx(R_R10, R_R11, 3, 0);
    } else if (val_tag_hint == @intFromEnum(ValTag.f32)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF32(cb, plan, 0, val_reg);
        cb.canonF32XmmInPlace(0);
        cb.sseSsStoreIdx(R_R10, R_R11, 2, 0);
    } else {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        const k_f64 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        const k_f32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k_i32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k_u32 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k_u8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        const k_i8 = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.bool));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.testR32R32(R_RAX, R_RAX);
        cb.setccR8(0x95, R_RAX);
        cb.andR32Imm32(R_RAX, 1);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e1 = cb.jmpRel32();
        cb.patchRel32Here(k_u8);
        cb.patchRel32Here(k_i8);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            const ok1 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok1);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.storeIdxU8(R_R10, R_R11, R_RAX);
        const e2 = cb.jmpRel32();
        cb.patchRel32Here(k_i32);
        cb.patchRel32Here(k_u32);
        if (check_val_tag and plan.getGpr(val_reg) == null) {
            cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
            const ok4 = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
            cb.patchRel32Here(ok4);
        }
        emitPinnedLoopLoadGpr(cb, plan, R_RAX, val_reg);
        cb.storeIdxR32(R_R10, R_R11, R_RAX);
        const e3 = cb.jmpRel32();
        cb.patchRel32Here(k_f32);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f32));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF32(cb, plan, 0, val_reg);
        cb.canonF32XmmInPlace(0);
        cb.sseSsStoreIdx(R_R10, R_R11, 2, 0);
        const e4 = cb.jmpRel32();
        cb.patchRel32Here(k_f64);
        if (check_val_tag and plan.getXmm(val_reg) == null) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f64));
            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
        }
        emitPinnedLoopLoadF64(cb, plan, 0, val_reg);
        cb.canonF64XmmInPlace(0);
        cb.sseSdStoreIdx(R_R10, R_R11, 3, 0);
        cb.patchRel32Here(e1);
        cb.patchRel32Here(e2);
        cb.patchRel32Here(e3);
        cb.patchRel32Here(e4);
    }
    if (plan.hoist_kind != .none) {
        cb.movqGprFromXmm(R_R10, 2);
        cb.movqGprFromXmm(R_R11, 3);
    }
}

fn emitLoopBranchOutOrIn(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    blocks: []const BlockMeta,
    loop: NaturalLoop,
    bc_pc: usize,
    bs: u16,
    bc_cost: u16,
    tgt_pc: usize,
    flush_idx: u32,
) !void {
    if (tgt_pc >= loop.hdr_pc and tgt_pc <= loop.latch_pc) {
        // Intra-loop branch or backedge: ZERO flush, ZERO shuffle, ZERO NaN wash!
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
        cb.aluR64Imm(0, R_RAX, tgt_cost);
        cb.cmpR64Mem(R_RAX, R_FS, OFF_FS_PHYS_LIMIT);
        try cb.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        if (tgt_pc == loop.hdr_pc) {
            // Jump directly to `loop_body_hdr` (skip preheader reload!)
            const po = cb.jmpRel32();
            try cb.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx | 0x8000_0000, .tgt_pc = @intCast(tgt_pc) });
        } else {
            try cb.emitBcJmp(alloc, fn_idx, tgt_pc);
        }
    } else {
        // Exiting loop -> cold_buf flush trailer (flushes dirty GPRs & XMMs + lazy +qNaN wash!)
        const po = cb.jmpRel32();
        try cb.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = bs,
            .blk_cost = bc_cost,
            .slot = .deopt_tgt,
            .deopt_tgt_pc = @intCast(blocks[tgt_pc].phys_cost),
            .flush_plan_idx = flush_idx,
            .jump_to_bc_fn = fn_idx,
            .jump_to_bc_pc = @intCast(tgt_pc),
        });
    }
}

fn emitLoopCondBranch(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    blocks: []const BlockMeta,
    loop: NaturalLoop,
    bc_pc: usize,
    bs: u16,
    bc_cost: u16,
    take_cc: u8,
    tgt_pc: usize,
    flush_idx: u32,
) !void {
    const take_off = cb.jccRel32(take_cc);
    try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, bc_pc, bs, bc_cost, bc_pc + 1, flush_idx);
    cb.patchRel32Here(take_off);
    try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, bc_pc, bs, bc_cost, tgt_pc, flush_idx);
}

fn emitPinnedLoop(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    f: *const bc.VerifiedFunction,
    loop: NaturalLoop,
    plan_in: LoopPinPlan,
    is_tgt: []const bool,
    is_leader: []const bool,
    pc_offs: []u64,
    hdr_body_offs: *std.AutoHashMapUnmanaged(u64, u32),
) !void {
    var plan = plan_in;
    const ops = f.predecoded.inst8_stream;
    const blocks = f.predecoded.fused_blocks;

    // Pre-scan float/vec ops to populate conservative `unwashed_nan_mask` for exit flush stubs.
    var scan_pc = loop.hdr_pc;
    while (scan_pc <= loop.latch_pc) : (scan_pc += 1) {
        const ins = ops[scan_pc];
        const s16 = f.predecoded.fused_stream[scan_pc];
        switch (ins.op) {
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS,
            regtypes.OP_NEG_F64_SS, regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS,
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS,
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                if (plan.getXmm(ins.dst)) |x| {
                    plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                }
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                if (ak != .add_i32 and ak != .sub_i32 and ak != .mul_i32) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                if (ak0 != .add_i32 and ak0 != .sub_i32 and ak0 != .mul_i32) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.conv_scalar) => {
                if (plan.getXmm(s16.dst)) |x| {
                    plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.sqrt) or mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            regtypes.OP_COLD_SIDECAR => {
                if (s16.op == @intFromEnum(Op.neg_f32)) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                if (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64) {
                    if (plan.getXmm(s16.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                if ((@as(u32, @bitCast(ins.imm32)) & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    if (plan.getXmm(ins.dst)) |x| {
                        plan.unwashed_nan_mask |= (@as(u16, 1) << @intCast(x.phys));
                    }
                }
            },
            else => {},
        }
    }

    // Fixed-point propagation of `unwashed_nan_mask` across OP_MOV_SS / Op.mov (fix #608 #1).
    var nan_changed = true;
    while (nan_changed) {
        nan_changed = false;
        scan_pc = loop.hdr_pc;
        while (scan_pc <= loop.latch_pc) : (scan_pc += 1) {
            const mins = ops[scan_pc];
            if (mins.op == regtypes.OP_MOV_SS or mins.op == @intFromEnum(Op.mov)) {
                if (plan.getXmm(mins.a)) |xa| {
                    if ((plan.unwashed_nan_mask & (@as(u16, 1) << @intCast(xa.phys))) != 0) {
                        if (plan.getXmm(mins.dst)) |xd| {
                            const dbit = @as(u16, 1) << @intCast(xd.phys);
                            if ((plan.unwashed_nan_mask & dbit) == 0) {
                                plan.unwashed_nan_mask |= dbit;
                                nan_changed = true;
                            }
                        }
                    }
                }
            }
        }
    }

    // Reserve FlushPlan index now (and update with final masks after emit).
    const flush_idx: u32 = @intCast(cb.flush_plans.items.len);
    try cb.flush_plans.append(alloc, plan.snapshotFlushPlan());
    // Preheader uses NO active flush plan (nothing pinned is loaded yet until end of preheader!).
    const saved_active_fp = cb.active_flush_plan_idx;
    cb.active_flush_plan_idx = std.math.maxInt(u32);
    defer cb.active_flush_plan_idx = saved_active_fp;

    // 1. PREHEADER (entry point for `all_pc_offsets[fi][hdr_pc]`!)
    while ((cb.pos & 15) != 0) cb.b(0x90);
    const hdr_bs: u16 = @intCast(loop.hdr_pc);
    const hdr_cost: u16 = blocks[loop.hdr_pc].phys_cost;
    pc_offs[loop.hdr_pc] = (@as(u64, hdr_bs) << 48) | (@as(u64, hdr_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));

    // Guard & hoist arr0/span0 into %r10 (data_ptr) and %r11d (len).
    // On guard miss, fall back cleanly to `.deopt_mid` (unfused interpreter, guaranteed no infinite loop!).
    switch (plan.hoist_kind) {
        .none => {},
        .vregs_base => {
            // Require inline vreg frame (`cur_vreg_stride > 0`) and validate loop-invariant vector operands ONCE.
            cb.cmpMem32Imm32(R_FS, OFF_FS_CUR_VREG_STRIDE, 0);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            var ii: usize = 0;
            while (ii < plan.inv_vreg_len) : (ii += 1) {
                const vbc = plan.inv_vreg_bc[ii];
                const vtg = plan.inv_vreg_tag[ii];
                cb.cmpMem8Imm8(R_TAGS, @intCast(vbc), vtg);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_VALS, @as(i32, vbc) * 8 + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR64(R_R10, R_FS, OFF_FS_VREGS);
        },
        .arr_i32, .arr_f64, .arr_bool => {
            const want_kind: i32 = switch (plan.hoist_kind) {
                .arr_i32 => 6,
                .arr_f64 => 11,
                else => 3,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist_reg), @intFromEnum(ValTag.array));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
        },
        .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => {
            const want_kind: i32 = switch (plan.hoist_kind) {
                .arr_or_scratch_i32 => 6,
                .arr_or_scratch_f32 => 8,
                .arr_or_scratch_bool => 3,
                else => 11,
            };
            const want_ek: u8 = switch (plan.hoist_kind) {
                .arr_or_scratch_i32 => values.SCRATCH_ELEM_I32,
                .arr_or_scratch_f32 => values.SCRATCH_ELEM_F32,
                .arr_or_scratch_bool => values.SCRATCH_ELEM_BOOL,
                else => values.SCRATCH_ELEM_F64,
            };
            const shift_amt: u8 = if (plan.hoist_kind == .arr_or_scratch_f64) 3 else if (plan.hoist_kind == .arr_or_scratch_bool) 0 else 2;
            cb.loadU8z(R_RAX, R_TAGS, @intCast(plan.hoist_reg));
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
            const is_arr = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
            const is_span = cb.jccRel32(CC_E);
            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.scratch_span));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            // ScratchSpan preheader check
            cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.movR64R64(R_R11, R_RAX);
            cb.shrR64Imm8(R_R11, 5);
            cb.xorR64R64(R_R11, R_RAX);
            cb.andR32Imm32(R_R11, 31);
            cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
            cb.loadR64(R_R10, R_FS, OFF_FS_VM);
            cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
            cb.addR64R64(R_R10, R_R11);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, want_ek);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            const hoist_done1 = cb.jmpRel32();
            // Managed Span<T> / ReadSpan<T> (`span_obj`) preheader check
            cb.patchRel32Here(is_span);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
            try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
            try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_R9, R_R10, OFF_OBJ_SCALARS_PTR);
            cb.loadR64(R_RAX, R_R9, 8); // scalars[1]: bit 0 = live, bit 1 = mutable
            cb.testR32Imm32(R_RAX, if (plan.hoist_mut) 3 else 1);
            if (plan.hoist_mut) {
                cb.andR32Imm32(R_RAX, 3);
                cb.aluR32Imm(7, R_RAX, 3);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            } else {
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR64(R_R9, R_R9, 0); // scalars[0]: start | (len << 32)
            cb.movR32R32(R_R11, R_R9); // start (zero-ext 64-bit)
            cb.shrR64Imm8(R_R9, 32); // len (zero-ext 64-bit)
            cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
            cb.loadR64(R_R10, R_R10, 0); // backing GcArray
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            // Overflow-safe check: start + len <= arr.aux_u32 (xmm0 unused in preheader!)
            cb.movqXmmFromGpr(0, R_R11);
            cb.movR64R64(R_RAX, R_R11);
            cb.addR64R64(R_RAX, R_R9);
            cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
            cb.cmpR64R64(R_RAX, R_R11);
            try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.movqGprFromXmm(R_R11, 0);
            if (shift_amt != 0) cb.shlR64Imm8(R_R11, shift_amt);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            cb.addR64R64(R_R10, R_R11);
            cb.movR64R64(R_R11, R_R9);
            const hoist_done = cb.jmpRel32();
            // GcArray preheader check
            cb.patchRel32Here(is_arr);
            cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_R10, R_R10);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, want_kind);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
            cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            cb.patchRel32Here(hoist_done1);
            cb.patchRel32Here(hoist_done);
        },
        .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => {
            const want_ek: u8 = switch (plan.hoist_kind) {
                .scratch_f32 => values.SCRATCH_ELEM_F32,
                .scratch_i32 => values.SCRATCH_ELEM_I32,
                .scratch_f64 => values.SCRATCH_ELEM_F64,
                .scratch_bool => values.SCRATCH_ELEM_BOOL,
                else => values.SCRATCH_ELEM_U8,
            };
            cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist_reg), @intFromEnum(ValTag.scratch_span));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist_reg) * 8);
            cb.testR64R64(R_RAX, R_RAX);
            try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.movR64R64(R_R11, R_RAX);
            cb.shrR64Imm8(R_R11, 5);
            cb.xorR64R64(R_R11, R_RAX);
            cb.andR32Imm32(R_R11, 31);
            cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
            cb.loadR64(R_R10, R_FS, OFF_FS_VM);
            cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
            cb.addR64R64(R_R10, R_R11);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
            cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, want_ek);
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            if (plan.hoist_mut) {
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
            }
            cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
            cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
        },
    }

    // Secondary invariant array/span preheader hoist stored in LoopFrameState L1d slots (0 XMM<->GPR crossing!).
    if (plan.hoist2_kind != .none) {
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST1_PTR, R_R10);
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST1_LEN, R_R11);
        switch (plan.hoist2_kind) {
            .arr_i32, .arr_f64, .arr_bool => {
                const wk: i32 = if (plan.hoist2_kind == .arr_i32) 6 else if (plan.hoist2_kind == .arr_f64) 11 else 3;
                cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist2_reg), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
            },
            .arr_or_scratch_i32, .arr_or_scratch_f32, .arr_or_scratch_f64, .arr_or_scratch_bool => {
                const wk: i32 = switch (plan.hoist2_kind) {
                    .arr_or_scratch_i32 => 6,
                    .arr_or_scratch_f32 => 8,
                    .arr_or_scratch_bool => 3,
                    else => 11,
                };
                const wek: u8 = switch (plan.hoist2_kind) {
                    .arr_or_scratch_i32 => values.SCRATCH_ELEM_I32,
                    .arr_or_scratch_f32 => values.SCRATCH_ELEM_F32,
                    .arr_or_scratch_bool => values.SCRATCH_ELEM_BOOL,
                    else => values.SCRATCH_ELEM_F64,
                };
                const sh2: u8 = if (plan.hoist2_kind == .arr_or_scratch_f64) 3 else if (plan.hoist2_kind == .arr_or_scratch_bool) 0 else 2;
                cb.loadU8z(R_RAX, R_TAGS, @intCast(plan.hoist2_reg));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
                const h2_arr = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
                const h2_sp = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movR64R64(R_R11, R_RAX);
                cb.shrR64Imm8(R_R11, 5);
                cb.xorR64R64(R_R11, R_RAX);
                cb.andR32Imm32(R_R11, 31);
                cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                cb.addR64R64(R_R10, R_R11);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, wek);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                const h2_d1 = cb.jmpRel32();
                cb.patchRel32Here(h2_sp);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_SCALARS_LEN, 2);
                try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_EDGES_LEN, 1);
                try cb.emitColdJcc(alloc, CC_B, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_R9, R_R10, OFF_OBJ_SCALARS_PTR);
                cb.loadR64(R_RAX, R_R9, 8);
                if (plan.hoist2_mut) {
                    cb.andR32Imm32(R_RAX, 3);
                    cb.aluR32Imm(7, R_RAX, 3);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                } else {
                    cb.testR32Imm32(R_RAX, 1);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR64(R_R9, R_R9, 0);
                cb.movR32R32(R_R11, R_R9);
                cb.shrR64Imm8(R_R9, 32);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadR64(R_R10, R_R10, 0);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movqXmmFromGpr(0, R_R11);
                cb.movR64R64(R_RAX, R_R11);
                cb.addR64R64(R_RAX, R_R9);
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.cmpR64R64(R_RAX, R_R11);
                try cb.emitColdJcc(alloc, CC_A, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movqGprFromXmm(R_R11, 0);
                if (sh2 != 0) cb.shlR64Imm8(R_R11, sh2);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                cb.addR64R64(R_R10, R_R11);
                cb.movR64R64(R_R11, R_R9);
                const h2_d2 = cb.jmpRel32();
                cb.patchRel32Here(h2_arr);
                cb.loadR64(R_R10, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, wk);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                cb.patchRel32Here(h2_d1);
                cb.patchRel32Here(h2_d2);
            },
            .scratch_f32, .scratch_i32, .scratch_f64, .scratch_u8, .scratch_bool => {
                const wek: u8 = switch (plan.hoist2_kind) {
                    .scratch_f32 => values.SCRATCH_ELEM_F32,
                    .scratch_i32 => values.SCRATCH_ELEM_I32,
                    .scratch_f64 => values.SCRATCH_ELEM_F64,
                    .scratch_bool => values.SCRATCH_ELEM_BOOL,
                    else => values.SCRATCH_ELEM_U8,
                };
                cb.cmpMem8Imm8(R_TAGS, @intCast(plan.hoist2_reg), @intFromEnum(ValTag.scratch_span));
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_VALS, @as(i32, plan.hoist2_reg) * 8);
                cb.testR64R64(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.movR64R64(R_R11, R_RAX);
                cb.shrR64Imm8(R_R11, 5);
                cb.xorR64R64(R_R11, R_RAX);
                cb.andR32Imm32(R_R11, 31);
                cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                cb.addR64R64(R_R10, R_R11);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_KIND, wek);
                try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                if (plan.hoist2_mut) {
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
                }
                cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
            },
            else => unreachable,
        }
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST2_PTR, R_R10);
        cb.storeR64(R_FS, OFF_FS_STENCIL_HOIST2_LEN, R_R11);
        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
    }

    // Load pinned GPRs and XMMs from vals[] with dynamic-tag preheader guards (Fix #1).
    var gi: usize = 0;
    while (gi < plan.gpr_len) : (gi += 1) {
        const g = plan.gprs[gi];
        if (g.needs_guard) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(g.bc_reg), @intFromEnum(g.kind.toValTag()));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        }
        cb.loadR32(g.phys, R_VALS, @as(i32, g.bc_reg) * 8);
    }
    var xi: usize = 0;
    while (xi < plan.xmm_len) : (xi += 1) {
        const x = plan.xmms[xi];
        if (x.needs_guard) {
            cb.cmpMem8Imm8(R_TAGS, @intCast(x.bc_reg), @intFromEnum(x.kind.toValTag()));
            try cb.emitColdJcc(alloc, CC_NE, loop.hdr_pc, hdr_bs, hdr_cost, .deopt_mid);
        }
        if (x.kind == .f64) {
            cb.sseSdMem(0x10, x.phys, R_VALS, @as(i32, x.bc_reg) * 8);
        } else if (x.kind == .f32) {
            cb.sseSsMem(0x10, x.phys, R_VALS, @as(i32, x.bc_reg) * 8);
        }
    }

    // 2. LOOP BODY (backedge jumps straight here — 0 shuffle, 0 reload, 0 NaN wash!)
    cb.active_flush_plan_idx = flush_idx;
    const body_hdr_off: u32 = @intCast(cb.pos);
    try hdr_body_offs.put(alloc, (@as(u64, fn_idx) << 32) | @as(u64, loop.hdr_pc), body_hdr_off);

    const sc0 = plan.scratchGpr(0);
    var cur_blk_start: u16 = hdr_bs;
    var cur_blk_cost: u16 = hdr_cost;
    var prev_ended = true;
    const isStaticIntReg = struct {
        fn check(func: *const bc.VerifiedFunction, r: u16) bool {
            return r >= func.param_count and
                r < func.predecoded.entry_tags.len and
                func.predecoded.is_static_scalar.isSet(r) and
                (func.predecoded.entry_tags[r] == .i32 or func.predecoded.entry_tags[r] == .u32);
        }
    }.check;
    // Dynamic straight-line vreg slot/tag map (seeded from loop-entry `plan.vreg_slot`/`vreg_tag`).
    var cur_vslot: [256]u8 = plan.vreg_slot;
    var cur_vtag: [256]u8 = plan.vreg_tag;

    var pc = loop.hdr_pc;
    while (pc <= loop.latch_pc) : (pc += 1) {
        if (!prev_ended and is_tgt[pc]) {
            if (cur_blk_cost > blocks[pc].phys_cost) {
                cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost));
                cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
            }
            cur_blk_start = @intCast(pc);
            cur_blk_cost = blocks[pc].phys_cost;
        } else if (is_leader[pc]) {
            cur_blk_start = @intCast(pc);
            cur_blk_cost = blocks[pc].phys_cost;
        }
        // Record interior pc_off for intra-loop jump patching (cleared to maxInt after patching!).
        if (pc > loop.hdr_pc) {
            pc_offs[pc] = (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
        }
        const ins = ops[pc];
        const s16 = f.predecoded.fused_stream[pc];
        prev_ended = false;
        switch (ins.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost),
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_F32_SS => {
                const u: u32 = @bitCast(ins.imm32);
                if (ins.op == regtypes.OP_CONST_F32_SS) {
                    cb.movImm32z(R_RAX, u);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, false);
                } else {
                    cb.movImm32z(R_RAX, u);
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                }
            },
            regtypes.OP_CONST_BOOL_SS => {
                cb.movImm32z(R_RAX, if (ins.imm32 != 0) 1 else 0);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_CONST_F64_SS => {
                const bits = mod.const_pool_f64[@intCast(ins.imm32)];
                cb.movImm64(R_RAX, bits);
                cb.movqXmmFromGpr(0, R_RAX);
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
            },
            regtypes.OP_MOV_SS => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const is_f32 = (plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?).kind == .f32;
                        if (is_f32) {
                            emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
                        }
                    } else if (plan.getGpr(ins.dst) != null or plan.getGpr(ins.a) != null) {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                    } else {
                        cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                }
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, regtypes.OP_MUL_I32_SS,
            regtypes.OP_BIT_AND_I32_SS, regtypes.OP_BIT_OR_I32_SS, regtypes.OP_BIT_XOR_I32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                if (plan.getGpr(ins.b)) |gb| {
                    switch (ins.op) {
                        regtypes.OP_ADD_I32_SS => cb.addR32RR(R_RAX, gb.phys),
                        regtypes.OP_SUB_I32_SS => cb.subR32R32(R_RAX, gb.phys),
                        regtypes.OP_MUL_I32_SS => cb.imulR32RR(R_RAX, gb.phys),
                        regtypes.OP_BIT_AND_I32_SS => cb.andR32RR(R_RAX, gb.phys),
                        regtypes.OP_BIT_OR_I32_SS => cb.orR32RR(R_RAX, gb.phys),
                        else => cb.xorR32RR(R_RAX, gb.phys),
                    }
                } else {
                    const db: i32 = @as(i32, ins.b) * 8;
                    switch (ins.op) {
                        regtypes.OP_ADD_I32_SS => cb.aluR32Mem(0x03, R_RAX, R_VALS, db),
                        regtypes.OP_SUB_I32_SS => cb.aluR32Mem(0x2B, R_RAX, R_VALS, db),
                        regtypes.OP_MUL_I32_SS => cb.imulR32Mem(R_RAX, R_VALS, db),
                        regtypes.OP_BIT_AND_I32_SS => cb.aluR32Mem(0x23, R_RAX, R_VALS, db),
                        regtypes.OP_BIT_OR_I32_SS => cb.aluR32Mem(0x0B, R_RAX, R_VALS, db),
                        else => cb.aluR32Mem(0x33, R_RAX, R_VALS, db),
                    }
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_NEG_I32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.negR32(R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUPER_ADD_I32_IMM_SS => {
                var emitted_in_place = false;
                if (plan.getGpr(ins.dst)) |gd| {
                    if (ins.dst == ins.a and (ins.op != regtypes.OP_SUPER_ADD_I32_IMM_SS or (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) == 0)) {
                        cb.aluR32Imm(0, gd.phys, ins.imm32);
                        plan.markDirtyGpr(ins.dst);
                        emitted_in_place = true;
                    }
                }
                if (!emitted_in_place) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(0, R_RAX, ins.imm32);
                    if (ins.op == regtypes.OP_SUPER_ADD_I32_IMM_SS and (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                        cb.testR32R32(R_RAX, R_RAX);
                        try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    }
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                }
            },
            regtypes.OP_SUB_I32_IMM_SS => {
                if (ins.b == 0) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_MUL_I32_IMM_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.imulR32Imm(R_RAX, ins.imm32);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_SUB_MUL_I32_IMM_SS => {
                const kind = s16.extra & 3;
                if (kind == 0) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.aluR32Imm(5, R_RAX, ins.imm32);
                } else if (kind == 1) {
                    cb.movImm32z(R_RAX, @bitCast(ins.imm32));
                    if (plan.getGpr(ins.a)) |ga| cb.subR32R32(R_RAX, ga.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.a) * 8);
                } else {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                    cb.imulR32Imm(R_RAX, ins.imm32);
                }
                if ((s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0) {
                    cb.testR32R32(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SHL_I32_SS, regtypes.OP_SHR_I32_SS, regtypes.OP_USHR_I32_SS => {
                const lim: i32 = if (ins.imm32 > 0) ins.imm32 else 32;
                emitPinnedLoopLoadGpr(cb, &plan, R_CL_SCRATCH, ins.b);
                cb.aluR32Imm(7, R_CL_SCRATCH, lim);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                const ext: u8 = if (ins.op == regtypes.OP_SHL_I32_SS) 4 else if (ins.op == regtypes.OP_SHR_I32_SS) 7 else 5;
                cb.shiftR32Cl(ext, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_BOOL_NOT_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR32R32(sc0, sc0);
                cb.setccR8(0x94, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                cb.xorR32R32(R_RAX, R_RAX);
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                const scc: u8 = switch (ins.op) {
                    regtypes.OP_LT_I32_SS => 0x9C,
                    regtypes.OP_LE_I32_SS => 0x9E,
                    regtypes.OP_GT_I32_SS => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            // LAZY +qNaN STRICT ZERO-FMA FLOAT ARITHMETIC (0 ucomisd/ucomiss inside loop!)
            regtypes.OP_ADD_F64_SS, regtypes.OP_SUB_F64_SS, regtypes.OP_MUL_F64_SS, regtypes.OP_DIV_F64_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F64_SS => 0x58,
                    regtypes.OP_SUB_F64_SS => 0x5C,
                    regtypes.OP_MUL_F64_SS => 0x59,
                    else => 0x5E,
                };
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, ins.b) * 8);
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_ADD_F32_SS, regtypes.OP_SUB_F32_SS, regtypes.OP_MUL_F32_SS, regtypes.OP_DIV_F32_SS => {
                const opb: u8 = switch (ins.op) {
                    regtypes.OP_ADD_F32_SS => 0x58,
                    regtypes.OP_SUB_F32_SS => 0x5C,
                    regtypes.OP_MUL_F32_SS => 0x59,
                    else => 0x5E,
                };
                emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSsRR(opb, 0, xb.phys) else cb.sseSsMem(opb, 0, R_VALS, @as(i32, ins.b) * 8);
                emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_NEG_F64_SS => {
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                cb.movImm64(R_RAX, 0x8000_0000_0000_0000);
                cb.movqXmmFromGpr(1, R_RAX);
                cb.ssePdRR(0x57, 0, 1); // xorpd xmm0, xmm1 (preserves -0.0 <-> +0.0 & Inf!)
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F64_SS, regtypes.OP_FMUL_FSUB_F64_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F64_SS;
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSdRR(0x59, 0, xb.phys) else cb.sseSdMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSdRR(if (is_add) 0x58 else 0x5C, 0, xz.phys) else cb.sseSdMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, @as(i32, z_reg) * 8);
                } else {
                    emitPinnedLoopLoadF64(cb, &plan, 1, z_reg);
                    cb.sseSdRR(if (is_add) 0x58 else 0x5C, 1, 0);
                    cb.sseSdRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_FMUL_FADD_F32_SS, regtypes.OP_FMUL_FSUB_F32_SS => {
                const z_u: u32 = @bitCast(ins.imm32);
                const z_reg: u16 = @intCast(z_u & 0xFF);
                const is_add = ins.op == regtypes.OP_FMUL_FADD_F32_SS;
                emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                if (plan.getXmm(ins.b)) |xb| cb.sseSsRR(0x59, 0, xb.phys) else cb.sseSsMem(0x59, 0, R_VALS, @as(i32, ins.b) * 8);
                if ((z_u & 0x200) != 0) {
                    cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, 0);
                } else if ((z_u & 0x100) != 0) {
                    if (plan.getXmm(z_reg)) |xz| cb.sseSsRR(if (is_add) 0x58 else 0x5C, 0, xz.phys) else cb.sseSsMem(if (is_add) 0x58 else 0x5C, 0, R_VALS, @as(i32, z_reg) * 8);
                } else {
                    emitPinnedLoopLoadF32(cb, &plan, 1, z_reg);
                    cb.sseSsRR(if (is_add) 0x58 else 0x5C, 1, 0);
                    cb.sseSsRR(0x10, 0, 1);
                }
                emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
            },
            regtypes.OP_LT_F64_SS, regtypes.OP_LE_F64_SS, regtypes.OP_GT_F64_SS, regtypes.OP_GE_F64_SS => {
                const is_lt_le = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_LE_F64_SS);
                const is_strict = (ins.op == regtypes.OP_LT_F64_SS or ins.op == regtypes.OP_GT_F64_SS);
                cb.xorR32R32(R_RAX, R_RAX);
                emitPinnedLoopLoadF64(cb, &plan, 0, if (is_lt_le) ins.b else ins.a);
                const rhs_r: u16 = if (is_lt_le) ins.a else ins.b;
                if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                cb.setccR8(if (is_strict) 0x97 else 0x93, R_RAX);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_SUPER_LOCAL_ARITH_MOV_SS => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra)));
                const chk_u32 = (s16.extra & super_mod.SUPER_ARITH_EXTRA_CHECKED_U32_OUT) != 0;
                switch (ak) {
                    .add_i32, .sub_i32, .mul_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| {
                            if (ak == .add_i32) cb.addR32RR(R_RAX, gb.phys) else if (ak == .sub_i32) cb.subR32R32(R_RAX, gb.phys) else cb.imulR32RR(R_RAX, gb.phys);
                        } else {
                            const sb: i32 = @as(i32, s16.b) * 8;
                            if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, sb) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb) else cb.imulR32Mem(R_RAX, R_VALS, sb);
                        }
                        if (chk_u32) {
                            cb.testR32R32(R_RAX, R_RAX);
                            try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                        }
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const opb: u8 = if (ak == .add_f32) 0x58 else if (ak == .sub_f32) 0x5C else 0x59;
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSsRR(opb, 0, xb.phys) else cb.sseSsMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                        emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    },
                }
            },
            regtypes.OP_SUPER_ARITH2_SS => {
                const ak0: ArithKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xF)));
                const ak1: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 4) & 0xF)));
                const lhs_is_t0 = ((s16.extra >> 8) & 1) != 0;
                const both_t0 = ((s16.extra >> 9) & 1) != 0;
                const sz_reg: u16 = @intCast(s16.imm32);
                switch (ak0) {
                    .add_i32, .sub_i32, .mul_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| {
                            if (ak0 == .add_i32) cb.addR32RR(R_RAX, gb.phys) else if (ak0 == .sub_i32) cb.subR32R32(R_RAX, gb.phys) else cb.imulR32RR(R_RAX, gb.phys);
                        } else {
                            const sb: i32 = @as(i32, s16.b) * 8;
                            if (ak0 == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, sb) else if (ak0 == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, sb) else cb.imulR32Mem(R_RAX, R_VALS, sb);
                        }
                        if (both_t0) {
                            if (ak1 == .add_i32) cb.addR32RR(R_RAX, R_RAX) else if (ak1 == .sub_i32) cb.xorR32R32(R_RAX, R_RAX) else cb.imulR32RR(R_RAX, R_RAX);
                        } else if (lhs_is_t0) {
                            if (plan.getGpr(sz_reg)) |gz| {
                                if (ak1 == .add_i32) cb.addR32RR(R_RAX, gz.phys) else if (ak1 == .sub_i32) cb.subR32R32(R_RAX, gz.phys) else cb.imulR32RR(R_RAX, gz.phys);
                            } else {
                                if (ak1 == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, sz_reg) * 8) else if (ak1 == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, sz_reg) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, sz_reg) * 8);
                            }
                        } else {
                            emitPinnedLoopLoadGpr(cb, &plan, sc0, sz_reg);
                            if (ak1 == .add_i32) cb.addR32RR(sc0, R_RAX) else if (ak1 == .sub_i32) cb.subR32R32(sc0, R_RAX) else cb.imulR32RR(sc0, R_RAX);
                            cb.movR32R32(R_RAX, sc0);
                        }
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    .add_f32, .sub_f32, .mul_f32 => {
                        const op0: u8 = if (ak0 == .add_f32) 0x58 else if (ak0 == .sub_f32) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f32) 0x58 else if (ak1 == .sub_f32) 0x5C else 0x59;
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSsRR(op0, 0, xb.phys) else cb.sseSsMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSsRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSsRR(op1, 0, xz.phys) else cb.sseSsMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF32(cb, &plan, 1, sz_reg);
                            cb.sseSsRR(op1, 1, 0);
                            cb.sseSsRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    .add_f64, .sub_f64, .mul_f64 => {
                        const op0: u8 = if (ak0 == .add_f64) 0x58 else if (ak0 == .sub_f64) 0x5C else 0x59;
                        const op1: u8 = if (ak1 == .add_f64) 0x58 else if (ak1 == .sub_f64) 0x5C else 0x59;
                        emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                        if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(op0, 0, xb.phys) else cb.sseSdMem(op0, 0, R_VALS, @as(i32, s16.b) * 8);
                        if (both_t0) {
                            cb.sseSdRR(op1, 0, 0);
                        } else if (lhs_is_t0) {
                            if (plan.getXmm(sz_reg)) |xz| cb.sseSdRR(op1, 0, xz.phys) else cb.sseSdMem(op1, 0, R_VALS, @as(i32, sz_reg) * 8);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 1, sz_reg);
                            cb.sseSdRR(op1, 1, 0);
                            cb.sseSdRR(0x10, 0, 1);
                        }
                        emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    },
                }
            },
            regtypes.OP_MACRO_ARITH_I32_SS => {
                const sub: bc.MacroArithI32 = @enumFromInt(bc.unpackMacroSub(ins.imm32));
                const reg_c: u16 = bc.unpackMacroRegC(ins.imm32);
                const imm29: i32 = bc.unpackMacroImm29(ins.imm32);
                switch (sub) {
                    .madd_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .msub_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        if (plan.getGpr(reg_c)) |gc| cb.subR32R32(R_RAX, gc.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .add_mul_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.imulR32Imm(R_RAX, imm29);
                    },
                    .mul_add_imm_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.b) * 8);
                        cb.aluR32Imm(0, R_RAX, imm29);
                    },
                    .scale_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .scale_sub_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.imulR32Imm(R_RAX, imm29);
                        if (plan.getGpr(ins.b)) |gb| cb.subR32R32(R_RAX, gb.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, ins.b) * 8);
                    },
                    .shl_add_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_CL_SCRATCH, ins.b);
                        cb.aluR32Imm(7, R_CL_SCRATCH, 32);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        cb.shiftR32Cl(4, R_RAX);
                        if (plan.getGpr(reg_c)) |gc| cb.addR32RR(R_RAX, gc.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, reg_c) * 8);
                    },
                    .clamp_i32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4C, R_RAX, sc0);
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, reg_c);
                        cb.cmpR32R32(R_RAX, sc0);
                        cb.cmovccR32R32(0x4F, R_RAX, sc0);
                    },
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            // HOISTED ARRAY & SCRATCH-SPAN INDEXED LOAD/STORE (2-3 instructions when hoisted!)
            regtypes.OP_ARRAY_GET_I32_IC_SS, regtypes.OP_ARRAY_GET_F64_IC_SS, regtypes.OP_ARRAY_GET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_GET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_GET_F64_IC_SS) .arr_f64 else .arr_bool;
                const use_h1 = plan.hoist_kind == hk and plan.hoist_reg == ins.a;
                const use_h2 = !use_h1 and plan.hoist2_kind == hk and plan.hoist2_reg == ins.a;
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (hk == .arr_i32) {
                        cb.loadIdxR32(R_RAX, R_R10, sc0);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    } else if (hk == .arr_f64) {
                        cb.sseSdIdx(0x10, 0, R_R10, sc0, 3);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    } else {
                        cb.loadIdxU8z(R_RAX, R_R10, sc0);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const want_kind: i32 = if (hk == .arr_i32) 6 else if (hk == .arr_f64) 11 else 3;
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.testMem64Imm32(R_RAX, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem8Imm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem64Imm32(R_RAX, OFF_OBJ_AUX_U64, want_kind);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpR32Mem(sc0, R_RAX, OFF_OBJ_AUX_U32);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR64(R_RAX, R_RAX, OFF_OBJ_BYTES_PTR);
                    if (hk == .arr_i32) {
                        cb.loadIdxR32(R_RAX, R_RAX, sc0);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    } else if (hk == .arr_f64) {
                        cb.sseSdIdx(0x10, 0, R_RAX, sc0, 3);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, false);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    } else {
                        cb.loadIdxU8z(R_RAX, R_RAX, sc0);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        if (ins.imm32 == 0) cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    }
                }
            },
            regtypes.OP_ARRAY_SET_I32_IC_SS, regtypes.OP_ARRAY_SET_F64_IC_SS, regtypes.OP_ARRAY_SET_BOOL_IC_SS => {
                const hk: HoistKind = if (ins.op == regtypes.OP_ARRAY_SET_I32_IC_SS) .arr_i32 else if (ins.op == regtypes.OP_ARRAY_SET_F64_IC_SS) .arr_f64 else .arr_bool;
                const use_h1 = plan.hoist_kind == hk and plan.hoist_reg == ins.a;
                const use_h2 = !use_h1 and plan.hoist2_kind == hk and plan.hoist2_reg == ins.a;
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (hk == .arr_i32) {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                    } else if (hk == .arr_f64) {
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                        cb.canonF64XmmInPlace(0);
                        cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                    } else {
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        cb.storeIdxU8(R_R10, sc0, R_RAX);
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const want_kind: i32 = if (hk == .arr_i32) 6 else if (hk == .arr_f64) 11 else 3;
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.testMem64Imm32(R_RAX, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem8Imm8(R_RAX, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem64Imm32(R_RAX, OFF_OBJ_AUX_U64, want_kind);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpR32Mem(sc0, R_RAX, OFF_OBJ_AUX_U32);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR64(R_RAX, R_RAX, OFF_OBJ_BYTES_PTR);
                    if (hk == .arr_i32) {
                        if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                        cb.movR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.storeIdxR32(R_R10, sc0, R_RAX);
                        if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                    } else if (hk == .arr_f64) {
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                        cb.canonF64XmmInPlace(0);
                        cb.sseSdStoreIdx(R_RAX, sc0, 3, 0);
                    } else {
                        if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                        cb.movR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                        cb.testR32R32(R_RAX, R_RAX);
                        cb.setccR8(0x95, R_RAX);
                        cb.storeIdxU8(R_R10, sc0, R_RAX);
                        if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                    }
                }
            },
            regtypes.OP_ARRAY_SWAP_I32_IC => {
                const use_h1 = plan.hoist_reg == ins.a and plan.hoist_mut and
                    ((ins.imm32 == 0 and plan.hoist_kind == .arr_i32) or
                        (ins.imm32 == 1 and plan.hoist_kind == .scratch_i32) or
                        ((ins.imm32 == 0 or ins.imm32 == 1 or ins.imm32 == 3) and plan.hoist_kind == .arr_or_scratch_i32));
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and plan.hoist2_mut and
                    ((ins.imm32 == 0 and plan.hoist2_kind == .arr_i32) or
                        (ins.imm32 == 1 and plan.hoist2_kind == .scratch_i32) or
                        ((ins.imm32 == 0 or ins.imm32 == 1 or ins.imm32 == 3) and plan.hoist2_kind == .arr_or_scratch_i32));
                if (use_h1 or use_h2) {
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else if (ins.imm32 == 0) {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 6);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.cmpMem32Imm32(R_R10, OFF_OBJ_AUX_U32_2, 0);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR32(R_R11, R_R10, OFF_OBJ_AUX_U32);
                    cb.loadR64(R_R10, R_R10, OFF_OBJ_BYTES_PTR);
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                } else if (ins.imm32 == 1) {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.scratch_span));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_RAX, R_RAX);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movR64R64(R_R11, R_RAX);
                    cb.shrR64Imm8(R_R11, 5);
                    cb.xorR64R64(R_R11, R_RAX);
                    cb.andR32Imm32(R_R11, 31);
                    cb.imulR64Imm(R_R11, R_R11, @sizeOf(interp.ScratchCacheEntry));
                    cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                    cb.leaR64(R_R10, R_R10, OFF_VM_SCRATCH_CACHE);
                    cb.addR64R64(R_R10, R_R11);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_HANDLE);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR64(R_RAX, R_FS, OFF_FS_SC_EPOCH);
                    cb.cmpR64Mem(R_RAX, R_R10, OFF_SCE_EPOCH);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadU8z(R_RAX, R_R10, OFF_SCE_VIEW_KIND);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
                    const ok_i32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
                    const ok_u32 = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.patchRel32Here(ok_i32);
                    cb.patchRel32Here(ok_u32);
                    cb.cmpMem8Imm8(R_R10, OFF_SCE_VIEW_MUT, 0);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadR32(R_R11, R_R10, OFF_SCE_VIEW_LEN);
                    cb.loadR64(R_R10, R_R10, OFF_SCE_VIEW_PTR);
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.loadIdxR32(R_RAX, R_R10, sc0);
                    cb.movdXmmFromGpr(0, R_RAX);
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.cmpR32R32(R_RAX, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                    cb.movdXmmFromGpr(1, R_RAX);
                    cb.loadIdxR32(R_RAX, R_R10, R_RAX);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    cb.movdGprFromXmm(sc0, 1);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeIdxR32(R_R10, sc0, R_RAX);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .deopt_mid);
                }
            },
            regtypes.OP_SCRATCH_GET_SS => {
                const use_h1 = plan.hoist_reg == ins.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8);
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (ins.imm32 == 0 and !isStaticIntReg(f, ins.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ok_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ok_i);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .scratch_f32 => {
                            if (plan.getXmm(ins.dst)) |xd| {
                                cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                plan.markDirtyXmm(ins.dst, false);
                            } else {
                                cb.sseSsIdx(0x10, 0, R_R10, sc0, 2);
                                cb.movdGprFromXmm(R_RAX, 0);
                                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                            }
                        },
                        .scratch_i32 => {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        },
                        .scratch_f64 => {
                            if (plan.getXmm(ins.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(ins.dst, false);
                            } else {
                                cb.loadIdxR64(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                            }
                        },
                        else => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    try emitPinnedLoopScratchGetInline(cb, alloc, &plan, ins.a, ins.b, ins.dst, null, ins.imm32 == 0 and !isStaticIntReg(f, ins.b), false, pc, cur_blk_start, cur_blk_cost);
                }
            },
            regtypes.OP_SCRATCH_SET_SS => {
                const use_h1 = plan.hoist_reg == ins.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8);
                const use_h2 = !use_h1 and plan.hoist2_reg == ins.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    // `predecode.zig` guarantees `ins.b` is statically i32/u32 and `ins.dst` is statically scalar!
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .scratch_f32 => {
                            emitPinnedLoopLoadF32(cb, &plan, 0, ins.dst);
                            cb.canonF32XmmInPlace(0);
                            cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                        },
                        .scratch_i32 => {
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                            cb.storeIdxR32(R_R10, sc0, R_RAX);
                        },
                        .scratch_f64 => {
                            emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                            cb.canonF64XmmInPlace(0);
                            cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                        },
                        else => {
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                            cb.storeIdxU8(R_R10, sc0, R_RAX);
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const vt_b: u8 = @intCast(ins.imm32);
                    try emitPinnedLoopScratchSetInline(cb, alloc, &plan, ins.a, ins.b, ins.dst, null, false, false, vt_b, pc, cur_blk_start, cur_blk_cost);
                }
            },
            regtypes.OP_CONV_I32_TO_U32_SS => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                cb.testR32R32(R_RAX, R_RAX);
                try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_COLD_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.neg_f32) => {
                        emitPinnedLoopLoadF32(cb, &plan, 0, s16.a);
                        cb.movImm32z(R_RAX, 0x8000_0000);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.ssePsRR(0x57, 0, 1); // xorps xmm0, xmm1
                        emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    },
                    @intFromEnum(Op.lt_f32), @intFromEnum(Op.le_f32), @intFromEnum(Op.gt_f32), @intFromEnum(Op.ge_f32) => {
                        const rev = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.le_f32));
                        const strict = (s16.op == @intFromEnum(Op.lt_f32) or s16.op == @intFromEnum(Op.gt_f32));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        emitPinnedLoopLoadF32(cb, &plan, 0, lhs_r);
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rhs_r)) |xr| cb.ucomissRR(0, xr.phys) else cb.ucomissMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    @intFromEnum(Op.le_f64), @intFromEnum(Op.gt_f64), @intFromEnum(Op.ge_f64) => {
                        const rev = (s16.op == @intFromEnum(Op.le_f64));
                        const strict = (s16.op == @intFromEnum(Op.gt_f64));
                        const lhs_r = if (rev) s16.b else s16.a;
                        const rhs_r = if (rev) s16.a else s16.b;
                        emitPinnedLoopLoadF64(cb, &plan, 0, lhs_r);
                        cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rhs_r)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rhs_r) * 8);
                        cb.setccR8(if (strict) 0x97 else 0x93, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    },
                    else => unreachable,
                }
            },
            @intFromEnum(Op.super_field_get_ic_arith) => {
                const ak: ArithKind = @enumFromInt(@as(u8, @truncate((s16.extra >> 8) & 0xFF)));
                const lhs_is_field = ((s16.extra >> 16) & 1) != 0;
                const is_f64 = (ak == .add_f64 or ak == .sub_f64 or ak == .mul_f64);
                const want_tag: ValTag = if (is_f64) .f64 else .i32;
                const fidx: usize = @intCast(s16.imm32);
                const f_sc: u8 = if (plan.hoist_kind == .none) R_R11 else sc0;
                var matched_descs: usize = 0;
                for (mod.compact_descs) |d| {
                    if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                        matched_descs += 1;
                    }
                }
                if (matched_descs == 0) {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                } else {
                    if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.aluR32Imm(7, R_RAX, 15);
                    try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.movImm32z(f_sc, 0xC3E0);
                    cb.btR32R32(f_sc, R_RAX);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    const rhs_pinned_match = if (is_f64)
                        (if (plan.getXmm(s16.b)) |xb| xb.kind == .f64 else false)
                    else
                        (if (plan.getGpr(s16.b)) |gb| gb.kind == .i32 else false);
                    if (!rhs_pinned_match) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(want_tag));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    }
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                    try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR32(R_RAX, R_R10, 0);
                    cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                    var done_jmps: [16]u32 = undefined;
                    var done_len: usize = 0;
                    for (mod.compact_descs) |d| {
                        if (fidx < d.fields.len and d.fields[fidx].is_edge == 0 and d.fields[fidx].static_tag == want_tag) {
                            const tid_sh: u32 = @truncate(d.header_word & 0xFF00_FFFF);
                            const off_b: i32 = @as(i32, d.fields[fidx].word_offset) * 8;
                            cb.aluR32Imm(7, R_RAX, @bitCast(tid_sh));
                            const miss = cb.jccRel32(CC_NE);
                            if (is_f64) {
                                cb.sseSdMem(0x10, 0, R_R10, off_b);
                            } else {
                                cb.loadR32(R_RAX, R_R10, off_b);
                            }
                            if (done_len < done_jmps.len) {
                                done_jmps[done_len] = cb.jmpRel32();
                                done_len += 1;
                            }
                            cb.patchRel32Here(miss);
                        }
                    }
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    for (done_jmps[0..done_len]) |dj| cb.patchRel32Here(dj);
                    if (is_f64) {
                        const opb: u8 = if (ak == .add_f64) 0x58 else if (ak == .sub_f64) 0x5C else 0x59;
                        if (lhs_is_field) {
                            if (plan.getXmm(s16.b)) |xb| cb.sseSdRR(opb, 0, xb.phys) else cb.sseSdMem(opb, 0, R_VALS, @as(i32, s16.b) * 8);
                            emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                        } else {
                            emitPinnedLoopLoadF64(cb, &plan, 1, s16.b);
                            cb.sseSdRR(opb, 1, 0);
                            emitPinnedLoopStoreF64(cb, &plan, s16.dst, 1, true);
                        }
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                    } else {
                        if (lhs_is_field) {
                            if (ak == .add_i32) {
                                if (plan.getGpr(s16.b)) |gb| cb.addR32RR(R_RAX, gb.phys) else cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            } else if (ak == .sub_i32) {
                                if (plan.getGpr(s16.b)) |gb| cb.subR32R32(R_RAX, gb.phys) else cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            } else {
                                if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                            }
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        } else {
                            emitPinnedLoopLoadGpr(cb, &plan, f_sc, s16.b);
                            if (ak == .add_i32) cb.addR32RR(f_sc, R_RAX) else if (ak == .sub_i32) cb.subR32R32(f_sc, R_RAX) else cb.imulR32RR(f_sc, R_RAX);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, f_sc);
                        }
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    }
                    if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                }
            },
            @intFromEnum(Op.mov) => {
                if (ins.dst != ins.a) {
                    if (plan.getXmm(ins.dst) != null or plan.getXmm(ins.a) != null) {
                        const xm = plan.getXmm(ins.dst) orelse plan.getXmm(ins.a).?;
                        if (xm.kind == .f32) {
                            emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                        } else if (xm.kind == .f64) {
                            emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                            emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
                            cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                        } else {
                            cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                            cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                        }
                    } else if (plan.getGpr(ins.dst) != null or plan.getGpr(ins.a) != null) {
                        const gm = plan.getGpr(ins.dst) orelse plan.getGpr(ins.a).?;
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(gm.kind.toValTag()));
                    } else {
                        cb.loadR64(R_RAX, R_VALS, @as(i32, ins.a) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                        cb.storeU8(R_TAGS, @intCast(ins.dst), R_RAX);
                    }
                }
            },
            @intFromEnum(Op.array_len) => {
                if (ins.a == plan.hoist_reg and plan.hoist_kind != .none and plan.hoist_kind != .vregs_base) {
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_R11);
                } else if (ins.a == plan.hoist2_reg and plan.hoist2_kind != .none and plan.hoist2_kind != .vregs_base) {
                    cb.loadR64(R_RAX, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                } else {
                    if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                    cb.testR64R64(R_R10, R_R10);
                    try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.loadR32(R_RAX, R_R10, OFF_OBJ_AUX_U32);
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                    if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                }
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
            },
            regtypes.OP_ARRAY_GET_IC => {
                const use_h1 = s16.a == plan.hoist_reg and
                    (plan.hoist_kind == .arr_or_scratch_i32 or plan.hoist_kind == .arr_or_scratch_f32 or plan.hoist_kind == .arr_or_scratch_f64 or plan.hoist_kind == .arr_or_scratch_bool);
                const use_h2 = !use_h1 and s16.a == plan.hoist2_reg and
                    (plan.hoist2_kind == .arr_or_scratch_i32 or plan.hoist2_kind == .arr_or_scratch_f32 or plan.hoist2_kind == .arr_or_scratch_f64 or plan.hoist2_kind == .arr_or_scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .arr_or_scratch_f64 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR64(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        },
                        .arr_or_scratch_f32 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR32(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                        },
                        .arr_or_scratch_bool => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        },
                        else => {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    const g_ret_po = cb.leaRipRel(R_RAX);
                    cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                    cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                    emitPinnedLoopLoadGpr(cb, &plan, R_R11, s16.b);
                    cb.jmpRel32Off(cb.thunk_arr_span_get);
                    cb.patchRel32Here(g_ret_po);
                    cb.testR32R32(R_R11, R_R11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeU8(R_TAGS, @intCast(s16.dst), R_R10);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                }
            },
            regtypes.OP_ARRAY_SET_IC => {
                const use_h1 = s16.a == plan.hoist_reg and
                    (plan.hoist_kind == .arr_or_scratch_i32 or plan.hoist_kind == .arr_or_scratch_f32 or plan.hoist_kind == .arr_or_scratch_f64 or plan.hoist_kind == .arr_or_scratch_bool);
                const use_h2 = !use_h1 and s16.a == plan.hoist2_reg and
                    (plan.hoist2_kind == .arr_or_scratch_i32 or plan.hoist2_kind == .arr_or_scratch_f32 or plan.hoist2_kind == .arr_or_scratch_f64 or plan.hoist2_kind == .arr_or_scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .arr_or_scratch_f64 => {
                            const match = if (plan.getXmm(s16.dst)) |xd| xd.kind == .f64 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadF64(cb, &plan, 0, s16.dst);
                            cb.canonF64XmmInPlace(0);
                            cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                        },
                        .arr_or_scratch_f32 => {
                            const match = if (plan.getXmm(s16.dst)) |xd| xd.kind == .f32 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadF32(cb, &plan, 0, s16.dst);
                            cb.canonF32XmmInPlace(0);
                            cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                        },
                        .arr_or_scratch_bool => {
                            const match = if (plan.getGpr(s16.dst)) |gd| gd.kind == .bool_v else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.dst);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            cb.andR32Imm32(R_RAX, 1);
                            cb.storeIdxU8(R_R10, sc0, R_RAX);
                        },
                        else => {
                            const match = if (plan.getGpr(s16.dst)) |gd| gd.kind == .i32 else false;
                            if (!match) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            }
                            emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.dst);
                            cb.storeIdxR32(R_R10, sc0, R_RAX);
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    if (plan.hoist_kind != .none) {
                        cb.movqXmmFromGpr(2, R_R10);
                        cb.movqXmmFromGpr(3, R_R11);
                    }
                    if (plan.getGpr(s16.b) == null) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ti_ok = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ti_ok);
                    }
                    const s_ret_po = cb.leaRipRel(R_RAX);
                    cb.storeR64(R_FS, OFF_FS_STENCIL_RET, R_RAX);
                    // Pass value & tag directly in regs without polluting vals[s16.dst] with unwashed NaNs/f32 high bits!
                    cb.loadU8z(R_R10, R_TAGS, @intCast(s16.a));
                    cb.shlR64Imm8(R_R10, 40);
                    if (plan.getGpr(s16.dst)) |gd| {
                        cb.movImm32z(R_RAX, @intFromEnum(gd.kind.toValTag()));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        cb.movR32R32(R_RAX, gd.phys);
                    } else if (plan.getXmm(s16.dst)) |xd| {
                        cb.movImm32z(R_RAX, if (xd.kind == .f64) @intFromEnum(ValTag.f64) else @intFromEnum(ValTag.f32));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        if (xd.kind == .f64) {
                            cb.movqGprFromXmm(R_RAX, xd.phys);
                        } else {
                            cb.movdGprFromXmm(R_RAX, xd.phys); // zero-extends upper 32 bits
                        }
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
                        cb.shlR64Imm8(R_RAX, 32);
                        cb.orR64R64(R_R10, R_RAX);
                        emitPinnedLoopLoadGpr(cb, &plan, R_R11, s16.b);
                        cb.orR64R64(R_R11, R_R10);
                        cb.loadR64(R_R10, R_VALS, @as(i32, s16.a) * 8);
                        cb.loadR64(R_RAX, R_VALS, @as(i32, s16.dst) * 8);
                    }
                    cb.jmpRel32Off(cb.thunk_arr_span_set);
                    cb.patchRel32Here(s_ret_po);
                    cb.testR32R32(R_R11, R_R11);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (plan.hoist_kind != .none) {
                        cb.movqGprFromXmm(R_R10, 2);
                        cb.movqGprFromXmm(R_R11, 3);
                    }
                }
            },
            @intFromEnum(Op.super_br_if_eq_imm) => {
                const is_null = (s16.extra & 1) != 0;
                const invert = (s16.extra & 2) != 0;
                const is_u32 = (s16.extra & 4) != 0;
                if (is_null) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.@"null"));
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32), flush_idx);
                } else {
                    const want_tag: u8 = if (is_u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32);
                    const imm_cmp: i32 = if (is_u32) @bitCast(@as(u32, s16.b)) else @as(i32, @as(i16, @bitCast(s16.b)));
                    const pinned_match = if (plan.getGpr(s16.a)) |ga| (ga.kind == .u32) == is_u32 else false;
                    if (pinned_match) {
                        cb.aluR32Imm(7, plan.getGpr(s16.a).?.phys, imm_cmp);
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_NE else CC_E, @intCast(s16.imm32), flush_idx);
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        cb.aluR32Imm(7, R_RAX, want_tag);
                        const tag_miss = cb.jccRel32(CC_NE);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        cb.aluR32Imm(7, R_RAX, imm_cmp);
                        const take_off = cb.jccRel32(if (invert) CC_NE else CC_E);
                        const no_take_off = cb.jmpRel32();
                        cb.patchRel32Here(tag_miss);
                        const tag_miss_jmp = if (invert) cb.jmpRel32() else 0;
                        cb.patchRel32Here(no_take_off);
                        try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, pc + 1, flush_idx);
                        cb.patchRel32Here(take_off);
                        if (invert) cb.patchRel32Here(tag_miss_jmp);
                        try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(s16.imm32), flush_idx);
                    }
                }
                prev_ended = true;
            },
            regtypes.OP_ARRAY_GET_PACKED_REF_IC => {
                const arr_sc: u8 = if (plan.hoist_kind == .none) R_R11 else sc0;
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.testMem64Imm32(R_R10, OFF_OBJ_ID + 4, 0x8000_0000);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem8Imm8(R_R10, OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.cmpMem64Imm32(R_R10, OFF_OBJ_AUX_U64, 12);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                emitPinnedLoopLoadGpr(cb, &plan, arr_sc, ins.b);
                cb.cmpR32Mem(arr_sc, R_R10, OFF_OBJ_AUX_U32);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                cb.loadR64(R_R10, R_R10, OFF_OBJ_EDGES_PTR);
                cb.loadIdxR64(R_RAX, R_R10, arr_sc);
                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                cb.testR64R64(R_RAX, R_RAX);
                const ref_nz = cb.jccRel32(CC_NE);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                const ref_done = cb.jmpRel32();
                cb.patchRel32Here(ref_nz);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.ref));
                cb.patchRel32Here(ref_done);
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_GET_COMPACT_REF => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                cb.testR64R64(R_RAX, R_RAX);
                const ref_nz = cb.jccRel32(CC_NE);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.@"null"));
                const ref_done = cb.jmpRel32();
                cb.patchRel32Here(ref_nz);
                cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
                cb.patchRel32Here(ref_done);
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_WARM_PURE_SIDECAR => {
                switch (s16.op) {
                    @intFromEnum(Op.bit_and), @intFromEnum(Op.bit_or), @intFromEnum(Op.bit_xor) => {
                        const ga = plan.getGpr(s16.a);
                        const gb = plan.getGpr(s16.b);
                        if (ga == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ta_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ta_i);
                        }
                        if (gb == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const tb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(tb_i);
                        }
                        const any_u32_pinned = (if (ga) |g| g.kind == .u32 else false) or (if (gb) |g| g.kind == .u32 else false);
                        if (any_u32_pinned or (ga != null and gb != null)) {
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), if (any_u32_pinned) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
                        } else {
                            if (ga == null) {
                                cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            } else {
                                cb.movImm32z(R_RAX, @intFromEnum(ValTag.i32));
                            }
                            if (gb == null) {
                                cb.cmpMem8Imm8(R_TAGS, @intCast(s16.b), @intFromEnum(ValTag.u32));
                                const b_nu = cb.jccRel32(CC_NE);
                                cb.movImm32z(R_RAX, @intFromEnum(ValTag.u32));
                                cb.patchRel32Here(b_nu);
                            }
                            cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        const opb: u8 = if (s16.op == @intFromEnum(Op.bit_and)) 0x23 else if (s16.op == @intFromEnum(Op.bit_or)) 0x0B else 0x33;
                        if (gb) |g| {
                            if (s16.op == @intFromEnum(Op.bit_and)) cb.andR32RR(R_RAX, g.phys) else if (s16.op == @intFromEnum(Op.bit_or)) cb.orR32RR(R_RAX, g.phys) else cb.xorR32RR(R_RAX, g.phys);
                        } else {
                            cb.aluR32Mem(opb, R_RAX, R_VALS, @as(i32, s16.b) * 8);
                        }
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.bit_not) => {
                        const ga = plan.getGpr(s16.a);
                        if (ga == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ta_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ta_i);
                            cb.storeU8(R_TAGS, @intCast(s16.dst), R_RAX);
                        } else {
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), if (ga.?.kind == .u32) @intFromEnum(ValTag.u32) else @intFromEnum(ValTag.i32));
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        cb.b(0xF7); cb.b(0xD0); // not %eax
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.shl_i32), @intFromEnum(Op.shr_i32), @intFromEnum(Op.ushr_i32) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const sa_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(sa_i);
                        }
                        if (plan.getGpr(s16.b) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const sb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(sb_i);
                        }
                        const lim: i32 = if (s16.imm32 > 0) s16.imm32 else 32;
                        emitPinnedLoopLoadGpr(cb, &plan, R_CL_SCRATCH, s16.b);
                        cb.aluR32Imm(7, R_CL_SCRATCH, lim);
                        try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .trap_shift);
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        const ext: u8 = if (s16.op == @intFromEnum(Op.shl_i32)) 4 else if (s16.op == @intFromEnum(Op.shr_i32)) 7 else 5;
                        cb.shiftR32Cl(ext, R_RAX);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(Op.int_wrap) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const iw_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(iw_i);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        switch (s16.imm32) {
                            8 => { cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                            -8 => { cb.andR32Imm32(R_RAX, 0xFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                            16 => { cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); },
                            -16 => { cb.andR32Imm32(R_RAX, 0xFFFF); cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); },
                            -32 => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)),
                            else => cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)),
                        }
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    },
                    @intFromEnum(Op.math_binary) => {
                        if (plan.getGpr(s16.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ma_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ma_i);
                        }
                        if (plan.getGpr(s16.b) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const mb_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(mb_i);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                        if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                        emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                    },
                    else => unreachable,
                }
            },
            @intFromEnum(Op.int_wrap) => {
                if (plan.getGpr(ins.a) == null) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    const iw_ok = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.patchRel32Here(iw_ok);
                }
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                switch (ins.imm32) {
                    8 => {
                        cb.b(0x0F); cb.b(0xBE); cb.b(0xC0); // movsbl %al, %eax
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    -8 => {
                        cb.andR32Imm32(R_RAX, 0xFF);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                    },
                    16 => {
                        cb.b(0x0F); cb.b(0xBF); cb.b(0xC0); // movswl %ax, %eax
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    -16 => {
                        cb.andR32Imm32(R_RAX, 0xFFFF);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
                    },
                    -32 => cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32)),
                    else => cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32)),
                }
                emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
            },
            regtypes.OP_FIELD_GET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                const skip_tag = (imm_u & (1 << 23)) != 0;
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                // Safe tag check without clobbering R_R9!
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_get_miss);
                if (tag_byte == @intFromEnum(ValTag.f64)) {
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSdMem(0x10, xd.phys, R_R10, @as(i32, ins.b) * 8);
                        plan.markDirtyXmm(ins.dst, false);
                    } else {
                        cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                    if (plan.getXmm(ins.dst)) |xd| {
                        cb.sseSsMem(0x10, xd.phys, R_R10, @as(i32, ins.b) * 8);
                        plan.markDirtyXmm(ins.dst, false);
                    } else {
                        cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                        cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    }
                } else {
                    cb.loadR64(R_RAX, R_R10, @as(i32, ins.b) * 8);
                    emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                }
                if (!skip_tag) cb.storeImm8(R_TAGS, @intCast(ins.dst), tag_byte);
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            regtypes.OP_FIELD_SET_COMPACT_SCALAR => {
                const imm_u: u32 = @bitCast(ins.imm32);
                const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
                const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                cb.aluR32Imm(7, R_RAX, 15);
                try cb.emitColdJcc(alloc, CC_A, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.movImm32z(sc0, 0xC3E0);
                cb.btR32R32(sc0, R_RAX);
                try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.loadR64(R_R10, R_VALS, @as(i32, ins.a) * 8);
                cb.testR64R64(R_R10, R_R10);
                try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
                try cb.emitColdJcc(alloc, CC_B, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                cb.loadR32(R_RAX, R_R10, 0);
                cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
                cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                const val_pinned_match = if (plan.getXmm(ins.dst)) |xd|
                    @intFromEnum(xd.kind.toValTag()) == tag_byte
                else if (plan.getGpr(ins.dst)) |gd|
                    @intFromEnum(gd.kind.toValTag()) == tag_byte
                else
                    false;
                if (!val_pinned_match) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.dst), tag_byte);
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .field_set_miss);
                }
                if (tag_byte == @intFromEnum(ValTag.f64)) {
                    emitPinnedLoopLoadF64(cb, &plan, 0, ins.dst);
                    cb.canonF64XmmInPlace(0);
                    cb.sseSdStore(R_R10, @as(i32, ins.b) * 8, 0);
                } else if (tag_byte == @intFromEnum(ValTag.f32)) {
                    emitPinnedLoopLoadF32(cb, &plan, 0, ins.dst);
                    cb.canonF32XmmInPlace(0);
                    cb.movdGprFromXmm(R_RAX, 0);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                } else if (tag_byte == @intFromEnum(ValTag.i32) or tag_byte == @intFromEnum(ValTag.u32)) {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                } else {
                    emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.dst);
                    cb.storeR64(R_R10, @as(i32, ins.b) * 8, R_RAX);
                }
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
            },
            @intFromEnum(Op.scratch_span_get) => {
                const use_h1 = plan.hoist_reg == s16.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool);
                const use_h2 = !use_h1 and plan.hoist2_reg == s16.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool);
                if (use_h1 or use_h2) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    const const_idx = (s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (const_idx) {
                        cb.movImm32z(sc0, @bitCast(s16.imm32));
                    } else {
                        if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_i = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                            cb.patchRel32Here(ok_i);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.b);
                    }
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    switch (hk_use) {
                        .scratch_f32 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSsIdx(0x10, xd.phys, R_R10, sc0, 2);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.sseSsIdx(0x10, 0, R_R10, sc0, 2);
                                cb.movdGprFromXmm(R_RAX, 0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                        },
                        .scratch_f64 => {
                            if (plan.getXmm(s16.dst)) |xd| {
                                cb.sseSdIdx(0x10, xd.phys, R_R10, sc0, 3);
                                plan.markDirtyXmm(s16.dst, false);
                            } else {
                                cb.loadIdxR64(R_RAX, R_R10, sc0);
                                cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                            }
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                        },
                        .scratch_bool => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            cb.testR32R32(R_RAX, R_RAX);
                            cb.setccR8(0x95, R_RAX);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                        },
                        .scratch_i32 => {
                            cb.loadIdxR32(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                        },
                        else => {
                            cb.loadIdxU8z(R_RAX, R_R10, sc0);
                            emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                            cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32));
                        },
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else {
                    const const_idx_opt: ?u32 = if ((s16.extra & super_mod.SCRATCH_GET_EXTRA_CONST_IDX) != 0) @bitCast(s16.imm32) else null;
                    const static_dst = (s16.extra & 1) != 0;
                    try emitPinnedLoopScratchGetInline(cb, alloc, &plan, s16.a, s16.b, s16.dst, const_idx_opt, !isStaticIntReg(f, s16.b), !static_dst, pc, cur_blk_start, cur_blk_cost);
                }
            },
            @intFromEnum(Op.scratch_span_set) => {
                const use_h1 = plan.hoist_reg == s16.a and
                    (plan.hoist_kind == .scratch_f32 or plan.hoist_kind == .scratch_i32 or plan.hoist_kind == .scratch_f64 or plan.hoist_kind == .scratch_u8 or plan.hoist_kind == .scratch_bool);
                const use_h2 = !use_h1 and plan.hoist2_reg == s16.a and
                    (plan.hoist2_kind == .scratch_f32 or plan.hoist2_kind == .scratch_i32 or plan.hoist2_kind == .scratch_f64 or plan.hoist2_kind == .scratch_u8 or plan.hoist2_kind == .scratch_bool);
                const is_imm = s16.extra == super_mod.SCRATCH_SET_EXTRA_IMM_INT;
                if ((use_h1 or use_h2) and (is_imm or s16.extra == 0)) {
                    const hk_use = if (use_h1) plan.hoist_kind else plan.hoist2_kind;
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST2_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST2_LEN);
                    }
                    if (plan.getGpr(s16.b) == null and !isStaticIntReg(f, s16.b)) {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const ok_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ok_i);
                    }
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.b);
                    cb.cmpR32R32(sc0, R_R11);
                    try cb.emitColdJcc(alloc, CC_AE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    if (is_imm) {
                        const imm_u: u32 = @bitCast(s16.imm32);
                        switch (hk_use) {
                            .scratch_bool => {
                                cb.movImm32z(R_RAX, if (imm_u != 0) 1 else 0);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_u8 => {
                                cb.movImm32z(R_RAX, imm_u & 0xFF);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_i32 => {
                                cb.movImm32z(R_RAX, imm_u);
                                cb.storeIdxR32(R_R10, sc0, R_RAX);
                            },
                            else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure),
                        }
                    } else {
                        switch (hk_use) {
                            .scratch_f32 => {
                                if (plan.getXmm(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadF32(cb, &plan, 0, s16.dst);
                                cb.canonF32XmmInPlace(0);
                                cb.sseSsStoreIdx(R_R10, sc0, 2, 0);
                            },
                            .scratch_f64 => {
                                if (plan.getXmm(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadF64(cb, &plan, 0, s16.dst);
                                cb.canonF64XmmInPlace(0);
                                cb.sseSdStoreIdx(R_R10, sc0, 3, 0);
                            },
                            .scratch_bool => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.dst);
                                cb.testR32R32(R_RAX, R_RAX);
                                cb.setccR8(0x95, R_RAX);
                                cb.andR32Imm32(R_RAX, 1);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                            .scratch_i32 => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                }
                                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.dst);
                                cb.storeIdxR32(R_R10, sc0, R_RAX);
                            },
                            else => {
                                if (plan.getGpr(s16.dst) == null) {
                                    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
                                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                                    const ok_u = cb.jccRel32(CC_E);
                                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                                    cb.patchRel32Here(ok_u);
                                }
                                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.dst);
                                cb.storeIdxU8(R_R10, sc0, R_RAX);
                            },
                        }
                    }
                    if (use_h2) {
                        cb.loadR64(R_R10, R_FS, OFF_FS_STENCIL_HOIST1_PTR);
                        cb.loadR64(R_R11, R_FS, OFF_FS_STENCIL_HOIST1_LEN);
                    }
                } else if (is_imm or s16.extra == 0) {
                    const imm_opt: ?u32 = if (is_imm) @bitCast(s16.imm32) else null;
                    try emitPinnedLoopScratchSetInline(cb, alloc, &plan, s16.a, s16.b, s16.dst, imm_opt, !isStaticIntReg(f, s16.b), true, null, pc, cur_blk_start, cur_blk_cost);
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                }
            },
            regtypes.OP_FASTCALL_BUILTIN => {
                const fc_id: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const host_info = probeHostHookLayout();
                if (plan.hoist_kind != .none) cb.movqXmmFromGpr(3, R_R10);
                cb.loadR64(R_R10, R_FS, OFF_FS_VM);
                cb.cmpMem8Imm8(R_R10, host_info.off, host_info.null_val);
                try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                if (plan.hoist_kind != .none) cb.movqGprFromXmm(R_R10, 3);
                switch (fc_id) {
                    @intFromEnum(regtypes.FastCallId.math_sqrt) => {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                        cb.sqrtsdRR(0, 0);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    @intFromEnum(regtypes.FastCallId.math_abs) => {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f64));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                        }
                        emitPinnedLoopLoadF64(cb, &plan, 0, ins.a);
                        cb.movImm64(R_RAX, 0x7FFF_FFFF_FFFF_FFFF);
                        cb.movqXmmFromGpr(1, R_RAX);
                        cb.ssePdRR(0x54, 0, 1);
                        emitPinnedLoopStoreF64(cb, &plan, ins.dst, 0, true);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f64));
                    },
                    @intFromEnum(regtypes.FastCallId.math_imul) => {
                        if (plan.getGpr(ins.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_a = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_a);
                        }
                        if (plan.getGpr(ins.a + 1) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a + 1));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_b = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_b);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, R_RAX, ins.a);
                        if (plan.getGpr(ins.a + 1)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, ins.a + 1) * 8);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(regtypes.FastCallId.math_clz32) => {
                        if (plan.getGpr(ins.a) == null) {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            const ok_a = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.patchRel32Here(ok_a);
                        }
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                        cb.testR32R32(sc0, sc0);
                        const nz = cb.jccRel32(CC_NE);
                        cb.movImm32z(R_RAX, 32);
                        const done = cb.jmpRel32();
                        cb.patchRel32Here(nz);
                        cb.bsrR32R32(R_RAX, sc0);
                        cb.aluR32Imm(6, R_RAX, 31);
                        cb.patchRel32Here(done);
                        emitPinnedLoopStoreGpr(cb, &plan, ins.dst, R_RAX);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.i32));
                    },
                    @intFromEnum(regtypes.FastCallId.math_fround) => {
                        if (plan.getXmm(ins.a)) |xa| {
                            if (xa.kind == .f32) {
                                if (xa.phys != 0) cb.sseSsRR(0x10, 0, xa.phys);
                            } else {
                                cb.cvtsd2ssRR(0, xa.phys);
                            }
                        } else if (plan.getGpr(ins.a)) |ga| {
                            if (ga.kind == .i32) {
                                cb.cvtsi2ssR32(0, ga.phys);
                            } else {
                                try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            }
                        } else {
                            cb.loadU8z(R_RAX, R_TAGS, @intCast(ins.a));
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                            const is_f64 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                            const is_f32 = cb.jccRel32(CC_E);
                            cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin);
                            cb.loadR32(sc0, R_VALS, @as(i32, ins.a) * 8);
                            cb.cvtsi2ssR32(0, sc0);
                            const di = cb.jmpRel32();
                            cb.patchRel32Here(is_f32);
                            cb.sseSsMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8);
                            const df = cb.jmpRel32();
                            cb.patchRel32Here(is_f64);
                            cb.sseSdMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8);
                            cb.cvtsd2ssRR(0, 0);
                            cb.patchRel32Here(di);
                            cb.patchRel32Here(df);
                        }
                        emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    },
                    else => try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .fastcall_builtin),
                }
            },
            @intFromEnum(Op.vec_field_get) => {
                const imm_u: u32 = @bitCast(ins.imm32);
                if ((imm_u & regtypes.VEC_FIELD_IMM_VREG_BIT) == 0) {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                    try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    cb.sseSsMem(0x10, 0, R_VALS, @as(i32, ins.a) * 8 + @as(i32, ins.b) * 4);
                    emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                } else {
                    const av: i32 = @intCast((imm_u >> 8) & 0xFF);
                    cb.sseSsMem(0x10, 0, R_R10, av * 16 + @as(i32, ins.b) * 4);
                    emitPinnedLoopStoreF32(cb, &plan, ins.dst, 0, true);
                    if ((imm_u & regtypes.VEC_FIELD_IMM_STATIC_DST) == 0) {
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.f32));
                    }
                }
            },
            @intFromEnum(Op.vec_op) => {
                const op_u: u32 = @bitCast(ins.imm32);
                const base_op: u8 = @truncate(op_u & 0xFF);
                const vkind: u8 = @truncate((op_u >> 8) & 0xFF);
                if ((op_u & regtypes.VEC_IMM_VREG_PACKED) == 0) {
                    const da_l: i32 = @as(i32, ins.a) * 8;
                    const dd_l: i32 = @as(i32, ins.dst) * 8;
                    if (base_op == rt_mod.vec_math.VEC_OP_VEC2F) {
                        if (plan.getXmm(ins.a) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        if (plan.getXmm(ins.a + 1) == null) {
                            cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.f32));
                            try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                        emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, dd_l, 0);
                        emitPinnedLoopLoadF32(cb, &plan, 0, ins.a + 1);
                        cb.canonF32XmmInPlace(0);
                        cb.sseSsStore(R_VALS, dd_l + 4, 0);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    } else {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a + 1), @intFromEnum(ValTag.vec2f));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.b(0xF3); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(0, R_VALS, da_l);
                        cb.b(0xF3); cb.rexOpt(0, 1, 0, R_VALS, false); cb.b(0x0F); cb.b(0x7E); cb.modrmDisp(1, R_VALS, da_l + 8);
                        const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                        cb.ssePsRR(ps_op, 0, 1);
                        cb.canonVec4XmmInPlace(0);
                        cb.b(0x66); cb.rexOpt(0, 0, 0, R_VALS, false); cb.b(0x0F); cb.b(0xD6); cb.modrmDisp(0, R_VALS, dd_l);
                        cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.vec2f));
                    }
                    continue;
                }
                const dv: u8 = @truncate(s16.extra);
                const a0v: u8 = @truncate(s16.extra >> 8);
                const a1v: u8 = @truncate(s16.extra >> 16);
                const a2v: u8 = @truncate(s16.extra >> 24);
                const VSse = struct {
                    inline fn matCol(c: *StencilCodeBuf, a0_off: i32, v_x: u8, out_disp: i32) void {
                        c.ssePsRR(0x28, 0, v_x); c.shufPsRR(0, 0, 0x00); c.ssePsMem(0x59, 0, R_R10, a0_off + 0);
                        c.ssePsRR(0x28, 1, v_x); c.shufPsRR(1, 1, 0x55); c.ssePsMem(0x59, 1, R_R10, a0_off + 16);
                        c.ssePsRR(0x58, 0, 1);
                        c.ssePsRR(0x28, 1, v_x); c.shufPsRR(1, 1, 0xAA); c.ssePsMem(0x59, 1, R_R10, a0_off + 32);
                        c.ssePsRR(0x28, 2, v_x); c.shufPsRR(2, 2, 0xFF); c.ssePsMem(0x59, 2, R_R10, a0_off + 48);
                        c.ssePsRR(0x58, 1, 2);
                        c.ssePsRR(0x58, 0, 1);
                        c.ssePsStore(R_R10, out_disp, 0);
                    }
                    inline fn mul2(c: *StencilCodeBuf, xr: u8, qbase: i32, la: i32, lb: i32) void {
                        c.sseSsMem(0x10, xr, R_R10, qbase + lb * 4);
                        c.sseSsRR(0x58, xr, xr);
                        c.sseSsMem(0x59, xr, R_R10, qbase + la * 4);
                    }
                    inline fn oneSubSum(c: *StencilCodeBuf, dst_x: u8, qbase: i32, a0: i32, a1: i32, b0: i32, b1: i32) void {
                        mul2(c, 1, qbase, a0, a1);
                        mul2(c, 2, qbase, b0, b1);
                        c.sseSsRR(0x58, 1, 2);
                        c.movImm32z(R_RAX, 0x3F80_0000);
                        c.movdXmmFromGpr(dst_x, R_RAX);
                        c.sseSsRR(0x5C, dst_x, 1);
                    }
                    inline fn sumOrSub(c: *StencilCodeBuf, dst_x: u8, qbase: i32, is_sub: bool, a0: i32, a1: i32, b0: i32, b1: i32) void {
                        mul2(c, dst_x, qbase, a0, a1);
                        mul2(c, 1, qbase, b0, b1);
                        c.sseSsRR(if (is_sub) 0x5C else 0x58, dst_x, 1);
                    }
                    inline fn packVec3Store(c: *StencilCodeBuf, sbase: i32, slane: i32, ddisp: i32) void {
                        c.sseSsMem(0x10, 1, R_R10, sbase + slane * 4);
                        c.shufPsRR(1, 1, 0x00);
                        c.ssePsRR(0x57, 3, 3);
                        c.ssePsRR(0x14, 0, 4);
                        c.ssePsRR(0x14, 5, 3);
                        c.ssePsRR(0x16, 0, 5);
                        c.ssePsRR(0x59, 0, 1);
                        c.ssePsStore(R_R10, ddisp, 0);
                    }
                };
                switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F => {
                        emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                        emitPinnedLoopLoadF32(cb, &plan, 1, ins.a + 1);
                        emitPinnedLoopLoadF32(cb, &plan, 2, ins.a + 2);
                        cb.ssePsRR(0x57, 3, 3);
                        cb.ssePsRR(0x14, 0, 1);
                        cb.ssePsRR(0x14, 2, 3);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_VEC4F => {
                        emitPinnedLoopLoadF32(cb, &plan, 0, ins.a);
                        emitPinnedLoopLoadF32(cb, &plan, 1, ins.a + 1);
                        emitPinnedLoopLoadF32(cb, &plan, 2, ins.a + 2);
                        emitPinnedLoopLoadF32(cb, &plan, 3, ins.a + 3);
                        cb.ssePsRR(0x14, 0, 1);
                        cb.ssePsRR(0x14, 2, 3);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => {
                        const ps_op: u8 = if (base_op == rt_mod.vec_math.VEC_OP_ADD) 0x58 else if (base_op == rt_mod.vec_math.VEC_OP_SUB) 0x5C else 0x59;
                        cb.ssePsMem(0x28, 0, R_R10, @as(i32, a0v) * 16);
                        cb.ssePsMem(ps_op, 0, R_R10, @as(i32, a1v) * 16);
                        if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) {
                            cb.ssePsRR(0x57, 1, 1);
                            cb.ssePsRR(0x28, 2, 0);
                            cb.shufPsRR(2, 2, 0x0A);
                            cb.ssePsRR(0x14, 2, 1);
                            cb.ssePsRR(0x16, 0, 2);
                        }
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => {
                        cb.ssePsMem(0x28, 4, R_R10, @as(i32, a0v) * 16);
                        cb.ssePsMem(0x28, 5, R_R10, @as(i32, a1v) * 16);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 5); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 3, 5); cb.shufPsRR(3, 3, 0xC9);
                        cb.ssePsRR(0x59, 2, 3);
                        cb.ssePsRR(0x5C, 0, 2);
                        cb.movImm32z(R_RAX, 0x4000_0000);
                        cb.movdXmmFromGpr(3, R_RAX);
                        cb.shufPsRR(3, 3, 0x00);
                        cb.ssePsRR(0x59, 0, 3);
                        cb.ssePsRR(0x28, 3, 0);
                        cb.ssePsRR(0x28, 0, 4); cb.shufPsRR(0, 0, 0xC9);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xD2);
                        cb.ssePsRR(0x59, 0, 1);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xD2);
                        cb.ssePsRR(0x28, 1, 3); cb.shufPsRR(1, 1, 0xC9);
                        cb.ssePsRR(0x59, 2, 1);
                        cb.ssePsRR(0x5C, 0, 2);
                        cb.ssePsRR(0x28, 2, 4); cb.shufPsRR(2, 2, 0xFF);
                        cb.ssePsRR(0x59, 3, 2);
                        cb.ssePsRR(0x58, 5, 3);
                        cb.ssePsRR(0x58, 0, 5);
                        cb.ssePsRR(0x57, 1, 1);
                        cb.ssePsRR(0x28, 2, 0);
                        cb.shufPsRR(2, 2, 0x0A);
                        cb.ssePsRR(0x14, 2, 1);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS => {
                        const tb: i32 = @as(i32, a0v) * 16;
                        const qb: i32 = @as(i32, a1v) * 16;
                        const sb: i32 = @as(i32, a2v) * 16;
                        const db_v: i32 = @as(i32, dv) * 16;
                        VSse.oneSubSum(cb, 0, qb, 1, 1, 2, 2);
                        VSse.sumOrSub(cb, 4, qb, false, 0, 1, 3, 2);
                        VSse.sumOrSub(cb, 5, qb, true, 0, 2, 3, 1);
                        VSse.packVec3Store(cb, sb, 0, db_v + 0);
                        VSse.sumOrSub(cb, 0, qb, true, 0, 1, 3, 2);
                        VSse.oneSubSum(cb, 4, qb, 0, 0, 2, 2);
                        VSse.sumOrSub(cb, 5, qb, false, 1, 2, 3, 0);
                        VSse.packVec3Store(cb, sb, 1, db_v + 16);
                        VSse.sumOrSub(cb, 0, qb, false, 0, 2, 3, 1);
                        VSse.sumOrSub(cb, 4, qb, true, 1, 2, 3, 0);
                        VSse.oneSubSum(cb, 5, qb, 0, 0, 1, 1);
                        VSse.packVec3Store(cb, sb, 2, db_v + 32);
                        cb.ssePsMem(0x28, 0, R_R10, tb);
                        cb.ssePsRR(0x28, 2, 0);
                        cb.shufPsRR(2, 2, 0x0A);
                        cb.movImm32z(R_RAX, 0x3F80_0000);
                        cb.movdXmmFromGpr(1, R_RAX);
                        cb.ssePsRR(0x14, 2, 1);
                        cb.ssePsRR(0x16, 0, 2);
                        cb.ssePsStore(R_R10, db_v + 48, 0);
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_MUL => {
                        inline for (0..4) |col| {
                            cb.ssePsMem(0x28, 4, R_R10, @as(i32, a1v) * 16 + @as(i32, col) * 16);
                            VSse.matCol(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16 + @as(i32, col) * 16);
                        }
                    },
                    rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => {
                        cb.ssePsMem(0x28, 4, R_R10, @as(i32, a1v) * 16);
                        VSse.matCol(cb, @as(i32, a0v) * 16, 4, @as(i32, dv) * 16);
                    },
                    else => unreachable,
                }
                const dst_vt: u8 = switch (base_op) {
                    rt_mod.vec_math.VEC_OP_VEC3F, rt_mod.vec_math.VEC_OP_QUAT_ROTATE_VEC3 => @intFromEnum(ValTag.vec3f),
                    rt_mod.vec_math.VEC_OP_VEC4F, rt_mod.vec_math.VEC_OP_MAT4_TRANSFORM_VEC4 => @intFromEnum(ValTag.vec4f),
                    rt_mod.vec_math.VEC_OP_ADD, rt_mod.vec_math.VEC_OP_SUB, rt_mod.vec_math.VEC_OP_MUL => if (vkind == rt_mod.vec_math.VEC_KIND_VEC3F) @intFromEnum(ValTag.vec3f) else @intFromEnum(ValTag.vec4f),
                    rt_mod.vec_math.VEC_OP_MAT4F_TRS, rt_mod.vec_math.VEC_OP_MAT4_MUL => @intFromEnum(ValTag.mat4f),
                    else => 0,
                };
                if (ins.dst < 256) {
                    cur_vslot[ins.dst] = dv;
                    cur_vtag[ins.dst] = dst_vt;
                }
            },
            regtypes.OP_VEC_MOV => {
                const dv: u8 = @truncate(@as(u32, @bitCast(ins.imm32)));
                const sv = cur_vslot[ins.a];
                const svt = cur_vtag[ins.a];
                if (sv != NO_REG8 and svt != 0) {
                    if (sv != dv) {
                        cb.ssePsMem(0x28, 0, R_R10, @as(i32, sv) * 16);
                        cb.ssePsStore(R_R10, @as(i32, dv) * 16, 0);
                        if (svt == @intFromEnum(ValTag.mat4f)) {
                            inline for (1..4) |k| {
                                cb.ssePsMem(0x28, 0, R_R10, @as(i32, sv + @as(u8, k)) * 16);
                                cb.ssePsStore(R_R10, @as(i32, dv + @as(u8, k)) * 16, 0);
                            }
                        }
                    }
                    if (ins.dst < 256) {
                        cur_vslot[ins.dst] = dv;
                        cur_vtag[ins.dst] = svt;
                    }
                    // Deferred handle pack handled by `emitFlushPlan` via `plan.recordPack`!
                } else {
                    try cb.emitColdJmp(alloc, pc, cur_blk_start, cur_blk_cost, .vec_mov_vreg);
                }
            },
            @intFromEnum(Op.math_unary) => {
                const mop: u32 = @bitCast(s16.imm32);
                if (mop == @intFromEnum(bc.MathUnaryOp.sqrt)) {
                    if (plan.getXmm(s16.a) == null) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .math_unary_slow);
                    }
                    emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                    cb.sqrtsdRR(0, 0);
                    emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else if (mop == @intFromEnum(bc.MathUnaryOp.abs)) {
                    if (plan.getXmm(s16.a) == null) {
                        cb.cmpMem8Imm8(R_TAGS, @intCast(s16.a), @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .math_unary_slow);
                    }
                    emitPinnedLoopLoadF64(cb, &plan, 0, s16.a);
                    cb.movImm64(R_RAX, 0x7FFF_FFFF_FFFF_FFFF);
                    cb.movqXmmFromGpr(1, R_RAX);
                    cb.ssePdRR(0x54, 0, 1); // andpd xmm0, xmm1
                    emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else {
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.a);
                    cb.testR32R32(sc0, sc0);
                    const nz = cb.jccRel32(CC_NE);
                    cb.movImm32z(R_RAX, 32);
                    const cd = cb.jmpRel32();
                    cb.patchRel32Here(nz);
                    cb.bsrR32R32(R_RAX, sc0);
                    cb.aluR32Imm(6, R_RAX, 31);
                    cb.patchRel32Here(cd);
                    emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                }
            },
            @intFromEnum(Op.math_binary) => {
                emitPinnedLoopLoadGpr(cb, &plan, R_RAX, s16.a);
                if (plan.getGpr(s16.b)) |gb| cb.imulR32RR(R_RAX, gb.phys) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, s16.b) * 8);
                emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
            },
            @intFromEnum(Op.conv_scalar) => {
                const conv: bc.ConvCode = @enumFromInt(@as(u32, @intCast(s16.imm32)));
                if (conv == .checked_to_f64) {
                    if (plan.getGpr(s16.a)) |ga| {
                        if (ga.kind == .u32) {
                            cb.movR32R32(R_RAX, ga.phys);
                            cb.cvtsi2sdR64(0, R_RAX);
                        } else {
                            cb.cvtsi2sdR32(0, ga.phys);
                        }
                    } else if (plan.getXmm(s16.a)) |xa| {
                        if (xa.kind == .f64) {
                            if (xa.phys != 0) cb.sseSdRR(0x10, 0, xa.phys);
                        } else {
                            cb.cvtss2sdRR(0, xa.phys);
                        }
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const is_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                        const is_u = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        const cd1 = cb.jmpRel32();
                        cb.patchRel32Here(is_u);
                        cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2sdR64(0, R_RAX);
                        const cd2 = cb.jmpRel32();
                        cb.patchRel32Here(is_i);
                        cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2sdR32(0, sc0);
                        cb.patchRel32Here(cd1);
                        cb.patchRel32Here(cd2);
                    }
                    emitPinnedLoopStoreF64(cb, &plan, s16.dst, 0, true);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
                } else if (conv == .checked_to_f32) {
                    if (plan.getGpr(s16.a)) |ga| {
                        cb.cvtsi2ssR32(0, ga.phys);
                    } else if (plan.getXmm(s16.a)) |xa| {
                        if (xa.kind == .f32) {
                            if (xa.phys != 0) cb.sseSsRR(0x10, 0, xa.phys);
                        } else {
                            cb.cvtsd2ssRR(0, xa.phys);
                            cb.movdGprFromXmm(R_RAX, 0);
                            cb.andR32Imm32(R_RAX, 0x7F80_0000);
                            cb.aluR32Imm(7, R_RAX, 0x7F80_0000);
                            try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        const is_i = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                        const is_f64 = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.sseSsMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        const cd1 = cb.jmpRel32();
                        cb.patchRel32Here(is_f64);
                        cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsd2ssRR(0, 0);
                        cb.movdGprFromXmm(R_RAX, 0);
                        cb.andR32Imm32(R_RAX, 0x7F80_0000);
                        cb.aluR32Imm(7, R_RAX, 0x7F80_0000);
                        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        const cd2 = cb.jmpRel32();
                        cb.patchRel32Here(is_i);
                        cb.loadR32(sc0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvtsi2ssR32(0, sc0);
                        cb.patchRel32Here(cd1);
                        cb.patchRel32Here(cd2);
                    }
                    emitPinnedLoopStoreF32(cb, &plan, s16.dst, 0, true);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
                } else {
                    // checked_to_i32: fast path for pinned/tagged f32 or f64
                    if (plan.getXmm(s16.a)) |xa| {
                        if (xa.kind == .f32) cb.cvttss2siR32(R_RAX, xa.phys) else cb.cvttsd2siR32(R_RAX, xa.phys);
                        cb.aluR32Imm(7, R_RAX, -2147483648);
                        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                    } else if (plan.getGpr(s16.a)) |ga| {
                        cb.movR32R32(R_RAX, ga.phys);
                        if (ga.kind == .u32) {
                            cb.testR32R32(R_RAX, R_RAX);
                            try cb.emitColdJcc(alloc, CC_L, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        }
                    } else {
                        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.a));
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
                        const is_f32 = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
                        const is_f64 = cb.jccRel32(CC_E);
                        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                        try cb.emitColdJcc(alloc, CC_NE, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.loadR32(R_RAX, R_VALS, @as(i32, s16.a) * 8);
                        const ci_d1 = cb.jmpRel32();
                        cb.patchRel32Here(is_f64);
                        cb.sseSdMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvttsd2siR32(R_RAX, 0);
                        cb.aluR32Imm(7, R_RAX, -2147483648);
                        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        const ci_d2 = cb.jmpRel32();
                        cb.patchRel32Here(is_f32);
                        cb.sseSsMem(0x10, 0, R_VALS, @as(i32, s16.a) * 8);
                        cb.cvttss2siR32(R_RAX, 0);
                        cb.aluR32Imm(7, R_RAX, -2147483648);
                        try cb.emitColdJcc(alloc, CC_E, pc, cur_blk_start, cur_blk_cost, .cold_pure);
                        cb.patchRel32Here(ci_d1);
                        cb.patchRel32Here(ci_d2);
                    }
                    emitPinnedLoopStoreGpr(cb, &plan, s16.dst, R_RAX);
                    if (s16.extra == 0) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32));
                }
            },
            // LOOP BRANCHES & BACKEDGES (0 shuffle, 0 wash on backedge!)
            @intFromEnum(Op.br) => {
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            @intFromEnum(Op.cond_br) => {
                if (plan.getGpr(ins.a)) |ga| cb.testR32R32(ga.phys, ga.phys) else cb.cmpMem64Imm32(R_VALS, @as(i32, ins.a) * 8, 0);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_NE, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_BR_IF_NE_I32_FAST,
            regtypes.OP_FUEL_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST,
            regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_BR_IF_LE_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LE_U32_FAST => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_I32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_LE_I32_FAST or
                    ins.op == regtypes.OP_FUEL_BR_IF_EQ_I32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_NE_I32_FAST or
                    ins.op == regtypes.OP_FUEL_BR_IF_LT_U32_FAST or ins.op == regtypes.OP_FUEL_BR_IF_LE_U32_FAST)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                const cc: u8 = switch (ins.op) {
                    regtypes.OP_BR_IF_LT_I32_FAST, regtypes.OP_FUEL_BR_IF_LT_I32_FAST => CC_L,
                    regtypes.OP_BR_IF_LE_I32_FAST, regtypes.OP_FUEL_BR_IF_LE_I32_FAST => CC_LE,
                    regtypes.OP_BR_IF_EQ_I32_FAST, regtypes.OP_FUEL_BR_IF_EQ_I32_FAST => CC_E,
                    regtypes.OP_BR_IF_NE_I32_FAST, regtypes.OP_FUEL_BR_IF_NE_I32_FAST => CC_NE,
                    regtypes.OP_BR_IF_LT_U32_FAST, regtypes.OP_FUEL_BR_IF_LT_U32_FAST => CC_B,
                    else => CC_BE,
                };
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_BR_IF_LT_F64_SS, regtypes.OP_BR_IF_NLT_F64_SS, regtypes.OP_FUEL_BR_IF_LT_F64_SS, regtypes.OP_FUEL_BR_IF_NLT_F64_SS,
            regtypes.OP_BR_IF_LE_F64_SS, regtypes.OP_BR_IF_NLE_F64_SS, regtypes.OP_FUEL_BR_IF_LE_F64_SS, regtypes.OP_FUEL_BR_IF_NLE_F64_SS => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                const is_le = (ins.op == regtypes.OP_BR_IF_LE_F64_SS or ins.op == regtypes.OP_BR_IF_NLE_F64_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
                const is_inv = (ins.op == regtypes.OP_BR_IF_NLT_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F64_SS or
                    ins.op == regtypes.OP_BR_IF_NLE_F64_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F64_SS);
                emitPinnedLoopLoadF64(cb, &plan, 0, ins.b);
                if (plan.getXmm(ins.a)) |xa| cb.ucomisdRR(0, xa.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, ins.a) * 8);
                const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_BR_IF_LT_F32_SS, regtypes.OP_BR_IF_NLT_F32_SS, regtypes.OP_FUEL_BR_IF_LT_F32_SS, regtypes.OP_FUEL_BR_IF_NLT_F32_SS,
            regtypes.OP_BR_IF_LE_F32_SS, regtypes.OP_BR_IF_NLE_F32_SS, regtypes.OP_FUEL_BR_IF_LE_F32_SS, regtypes.OP_FUEL_BR_IF_NLE_F32_SS => {
                if (ins.op == regtypes.OP_FUEL_BR_IF_LT_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS)
                {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                }
                const is_le = (ins.op == regtypes.OP_BR_IF_LE_F32_SS or ins.op == regtypes.OP_BR_IF_NLE_F32_SS or
                    ins.op == regtypes.OP_FUEL_BR_IF_LE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
                const is_inv = (ins.op == regtypes.OP_BR_IF_NLT_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLT_F32_SS or
                    ins.op == regtypes.OP_BR_IF_NLE_F32_SS or ins.op == regtypes.OP_FUEL_BR_IF_NLE_F32_SS);
                emitPinnedLoopLoadF32(cb, &plan, 0, ins.b);
                if (plan.getXmm(ins.a)) |xa| cb.ucomissRR(0, xa.phys) else cb.ucomissMem(0, R_VALS, @as(i32, ins.a) * 8);
                const cc: u8 = if (is_le) (if (is_inv) CC_B else CC_AE) else (if (is_inv) CC_BE else CC_A);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_SUPER_FOR_INC1_LT_I32_SS => {
                const idx_r = if (plan.getGpr(ins.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(ins.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, ins.dst) * 8);
                cb.aluR32Imm(0, idx_r, 1);
                if (plan.getGpr(ins.dst)) |_| plan.markDirtyGpr(ins.dst) else cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, idx_r);
                try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (plan.getGpr(ins.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, ins.a) * 8);
                try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_FOR_INC_STRIDE_LT_I32_SS, regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS => {
                const idx_r = if (plan.getGpr(ins.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(ins.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, ins.dst) * 8);
                if (plan.getGpr(ins.b)) |gb| cb.addR32RR(idx_r, gb.phys) else cb.aluR32Mem(0x03, idx_r, R_VALS, @as(i32, ins.b) * 8);
                if (plan.getGpr(ins.dst)) |_| plan.markDirtyGpr(ins.dst) else cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, idx_r);
                if (ins.op == regtypes.OP_FUEL_FOR_INC_STRIDE_LT_I32_SS) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (plan.getGpr(ins.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, ins.a) * 8);
                const is_gt = ((s16.extra >> 31) & 1) != 0;
                const is_eq = ((s16.extra >> 14) & 1) != 0;
                const cc: u8 = if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L);
                const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
                const take_off = cb.jccRel32(cc);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, exit_pc, flush_idx);
                cb.patchRel32Here(take_off);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, @intCast(ins.imm32), flush_idx);
                prev_ended = true;
            },
            regtypes.OP_SUPER_FOR_INC_LT_BACKEDGE_SS, regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS => {
                const is_imm = ins.op == regtypes.OP_SUPER_FOR_INC_IMM_BACKEDGE_SS;
                const is_u32 = ((s16.extra >> 30) & 1) != 0;
                const is_gt = ((s16.extra >> 31) & 1) != 0;
                const is_eq = ((s16.extra >> 14) & 1) != 0;
                const has_fuel = ((s16.extra >> 15) & 1) != 0;
                const step_i32: i32 = @as(i16, @bitCast(s16.b));
                const idx_r = if (plan.getGpr(s16.dst)) |gd| gd.phys else sc0;
                if (plan.getGpr(s16.dst) == null) cb.loadR32(idx_r, R_VALS, @as(i32, s16.dst) * 8);
                cb.aluR32Imm(0, idx_r, step_i32);
                if (plan.getGpr(s16.dst)) |_| plan.markDirtyGpr(s16.dst) else cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, idx_r);
                if (has_fuel) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                if (is_imm) {
                    const bound_imm: i32 = if (is_u32) @bitCast(@as(u32, s16.a)) else @as(i32, @as(i16, @bitCast(s16.a)));
                    cb.aluR32Imm(7, idx_r, bound_imm);
                } else {
                    if (plan.getGpr(s16.a)) |ga| cb.cmpR32R32(idx_r, ga.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, s16.a) * 8);
                }
                const cc: u8 = if (is_u32)
                    (if (is_gt) (if (is_eq) CC_AE else CC_A) else (if (is_eq) CC_BE else CC_B))
                else
                    (if (is_gt) (if (is_eq) CC_GE else CC_G) else (if (is_eq) CC_LE else CC_L));
                const exit_pc: usize = @intCast((s16.extra >> 16) & 0x3FFF);
                const tgt_pc: usize = @intCast(s16.imm32);
                const take_off = cb.jccRel32(cc);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, exit_pc, flush_idx);
                cb.patchRel32Here(take_off);
                try emitLoopBranchOutOrIn(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, tgt_pc, flush_idx);
                prev_ended = true;
            },
            @intFromEnum(Op.macro_branch_loop) => {
                const sub: bc.MacroBranchLoop = @enumFromInt(bc.unpackMacroSub(s16.imm32));
                const tgt_pc: usize = s16.dst;
                if (sub == .fuel_inc_lt_br_i32) {
                    try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                    const idx_r = if (plan.getGpr(s16.a)) |ga| ga.phys else sc0;
                    if (plan.getGpr(s16.a) == null) cb.loadR32(idx_r, R_VALS, @as(i32, s16.a) * 8);
                    cb.aluR32Imm(0, idx_r, bc.unpackMacroImm29(s16.imm32));
                    if (plan.getGpr(s16.a)) |_| plan.markDirtyGpr(s16.a) else cb.storeR64(R_VALS, @as(i32, s16.a) * 8, idx_r);
                    if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(idx_r, gb.phys) else cb.aluR32Mem(0x3B, idx_r, R_VALS, @as(i32, s16.b) * 8);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, tgt_pc, flush_idx);
                } else {
                    emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.a);
                    if (sub == .br_if_lt_imm_i32) {
                        cb.aluR32Imm(7, sc0, bc.unpackMacroImm29(s16.imm32));
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, tgt_pc, flush_idx);
                    } else {
                        if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, s16.b) * 8);
                        const cc: u8 = switch (sub) {
                            .br_if_lt_i32 => CC_L,
                            .br_if_le_i32 => CC_LE,
                            .br_if_ge_i32 => CC_GE,
                            .br_if_gt_i32 => CC_G,
                            .br_if_eq_i32 => CC_E,
                            else => CC_NE,
                        };
                        try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, cc, tgt_pc, flush_idx);
                    }
                }
                prev_ended = true;
            },
            @intFromEnum(Op.super_br_if_lt_i32) => {
                emitPinnedLoopLoadGpr(cb, &plan, sc0, ins.a);
                if (ins.dst != NO_REG8) cb.xorR32R32(R_RAX, R_RAX);
                if (plan.getGpr(ins.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, ins.b) * 8);
                if (ins.dst != NO_REG8) {
                    cb.setccR8(0x9C, R_RAX);
                    cb.storeR64(R_VALS, @as(i32, ins.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.bool));
                    cb.testR32R32(R_RAX, R_RAX);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_NE, @intCast(ins.imm32), flush_idx);
                } else {
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, CC_L, @intCast(ins.imm32), flush_idx);
                }
                prev_ended = true;
            },
            @intFromEnum(Op.super_br_if_cmp_i32), @intFromEnum(Op.super_fuel_br_if_cmp) => {
                const kind: super_mod.CmpKind = @enumFromInt(@as(u8, @truncate(s16.extra & 0xFF)));
                const invert = ((s16.extra >> 8) & 1) != 0;
                if (ins.op == @intFromEnum(Op.super_fuel_br_if_cmp)) try cb.emitFuelCheck(alloc, pc, cur_blk_start, cur_blk_cost);
                var take_cc: u8 = CC_L;
                var set_cc: u8 = 0x9C;
                switch (kind) {
                    .lt_i32, .le_i32, .gt_i32, .ge_i32, .lt_u32, .le_u32, .gt_u32, .ge_u32 => {
                        emitPinnedLoopLoadGpr(cb, &plan, sc0, s16.a);
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getGpr(s16.b)) |gb| cb.cmpR32R32(sc0, gb.phys) else cb.aluR32Mem(0x3B, sc0, R_VALS, @as(i32, s16.b) * 8);
                        take_cc = switch (kind) {
                            .lt_i32 => if (invert) CC_GE else CC_L,
                            .le_i32 => if (invert) CC_G else CC_LE,
                            .gt_i32 => if (invert) CC_LE else CC_G,
                            .ge_i32 => if (invert) CC_L else CC_GE,
                            .lt_u32 => if (invert) CC_AE else CC_B,
                            .le_u32 => if (invert) CC_A else CC_BE,
                            .gt_u32 => if (invert) CC_BE else CC_A,
                            else => if (invert) CC_B else CC_AE,
                        };
                        set_cc = switch (kind) {
                            .lt_i32 => 0x9C, .le_i32 => 0x9E, .gt_i32 => 0x9F, .ge_i32 => 0x9D,
                            .lt_u32 => 0x92, .le_u32 => 0x96, .gt_u32 => 0x97, else => 0x93,
                        };
                    },
                    .lt_f64, .le_f64, .gt_f64, .ge_f64 => {
                        const rev = (kind == .lt_f64 or kind == .le_f64);
                        const strict = (kind == .lt_f64 or kind == .gt_f64);
                        emitPinnedLoopLoadF64(cb, &plan, 0, if (rev) s16.b else s16.a);
                        const rr = if (rev) s16.a else s16.b;
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rr)) |xr| cb.ucomisdRR(0, xr.phys) else cb.ucomisdMem(0, R_VALS, @as(i32, rr) * 8);
                        set_cc = if (strict) 0x97 else 0x93;
                        take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                    },
                    .lt_f32, .le_f32, .gt_f32, .ge_f32 => {
                        const rev = (kind == .lt_f32 or kind == .le_f32);
                        const strict = (kind == .lt_f32 or kind == .gt_f32);
                        emitPinnedLoopLoadF32(cb, &plan, 0, if (rev) s16.b else s16.a);
                        const rr = if (rev) s16.a else s16.b;
                        if (s16.dst != 0xFFFF) cb.xorR32R32(R_RAX, R_RAX);
                        if (plan.getXmm(rr)) |xr| cb.ucomissRR(0, xr.phys) else cb.ucomissMem(0, R_VALS, @as(i32, rr) * 8);
                        set_cc = if (strict) 0x97 else 0x93;
                        take_cc = if (strict) (if (invert) CC_BE else CC_A) else (if (invert) CC_B else CC_AE);
                    },
                    else => unreachable,
                }
                if (s16.dst != 0xFFFF) {
                    cb.setccR8(set_cc, R_RAX);
                    cb.storeR64(R_VALS, @as(i32, s16.dst) * 8, R_RAX);
                    cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool));
                    cb.testR32R32(R_RAX, R_RAX);
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, if (invert) CC_E else CC_NE, @intCast(s16.imm32), flush_idx);
                } else {
                    try emitLoopCondBranch(cb, alloc, fn_idx, blocks, loop, pc, cur_blk_start, cur_blk_cost, take_cc, @intCast(s16.imm32), flush_idx);
                }
                prev_ended = true;
            },
            else => unreachable,
        }
    }

    // Update FlushPlan with final exact dirty/unwashed masks recorded during emission!
    cb.flush_plans.items[flush_idx] = plan.snapshotFlushPlan();
}

fn stencilCompileModule(
    cache: *StencilCache,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
) !void {
    const fn_count = mod.functions.len;
    if (fn_count == 0) return;

    const fn_eligible = try alloc.alloc(bool, fn_count);
    defer alloc.free(fn_eligible);
    var compiled_count: u32 = 0;
    for (mod.functions, 0..) |*f, i| {
        fn_eligible[i] = stencilFnShouldCompile(f);
        if (fn_eligible[i]) compiled_count += 1;
    }
    cache.total_fns = @intCast(fn_count);
    cache.compiled_fns = compiled_count;
    if (compiled_count == 0) return;

    const entries = try alloc.alloc(StencilFnEntry, fn_count);
    errdefer alloc.free(entries);
    for (entries) |*e| e.* = .{};

    // Allocate 1 flat pc_offsets buffer across the entire module (eliminates per-fn alloc churn!).
    const all_pc_offsets = try alloc.alloc([]u64, fn_count);
    defer alloc.free(all_pc_offsets);
    var total_inst_est: usize = 0;
    var max_ops_len: usize = 0;
    for (mod.functions, 0..) |f, i| {
        if (fn_eligible[i]) {
            const olen = f.predecoded.inst8_stream.len;
            total_inst_est += olen;
            if (olen > max_ops_len) max_ops_len = olen;
        }
    }
    const flat_po: []u64 = if (total_inst_est > 0) try alloc.alloc(u64, total_inst_est) else &.{};
    errdefer if (flat_po.len > 0) alloc.free(flat_po);
    if (flat_po.len > 0) @memset(flat_po, std.math.maxInt(u64));
    var flat_cur: usize = 0;
    for (mod.functions, 0..) |f, i| {
        if (fn_eligible[i]) {
            const olen = f.predecoded.inst8_stream.len;
            all_pc_offsets[i] = flat_po[flat_cur .. flat_cur + olen];
            entries[i].pc_offsets = all_pc_offsets[i];
            flat_cur += olen;
        } else {
            all_pc_offsets[i] = &.{};
        }
    }

    // Reuse single scratch buffers for is_tgt / is_leader across all functions.
    const scratch_tgt: []bool = if (max_ops_len > 0) try alloc.alloc(bool, max_ops_len) else &.{};
    defer if (scratch_tgt.len > 0) alloc.free(scratch_tgt);
    const scratch_ldr: []bool = if (max_ops_len > 0) try alloc.alloc(bool, max_ops_len) else &.{};
    defer if (scratch_ldr.len > 0) alloc.free(scratch_ldr);

    // Reserve a tight RW slab (dual-region: thunks + fast_buf + cold_buf), growing 2x only on overflow.
    var slab_bytes = @max(SLAB_DEFAULT_BYTES, @min(@as(usize, 8 * 1024 * 1024), ISLAND_BYTES + 1024 + total_inst_est * 96 + 4096));
    while (true) {
        var slab = StencilSlab.allocRw(slab_bytes) orelse return error.OutOfMemory;
        var slab_owned = true;
        errdefer if (slab_owned) slab.free();

        populateSlabIsland(slab.ptr);

        var cb = StencilCodeBuf{ .buf = slab.ptr[0 .. slab.size - (if (builtin.target.os.tag == .windows) @as(usize, 64) else 0)], .pos = ISLAND_BYTES };
        defer cb.deinit(alloc);
        try cb.cold_fixups.ensureTotalCapacity(alloc, total_inst_est / 2 + 32);
        try cb.bc_fixups.ensureTotalCapacity(alloc, total_inst_est / 4 + 16);
        try cb.self_fixups.ensureTotalCapacity(alloc, total_inst_est / 8 + 16);
        cb.emitLeafThunks();

        var hdr_body_offs: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer hdr_body_offs.deinit(alloc);

        var loop_interior_ranges: std.ArrayList(struct { fi: usize, hdr: usize, latch: usize }) = .empty;
        defer loop_interior_ranges.deinit(alloc);

        const slab_base_addr = @intFromPtr(slab.ptr);
        const hook_info = probeHotHookLayout();
        try cb.emitCallRetThunks(alloc, mod, epoch, hook_info);
        var bcache = BlockCache{};

        // Phase 1: Emit HOT straight-line `fast_buf` for all eligible functions (0 cold trailers interleaved!).
        for (mod.functions, 0..) |*f, fi| {
            if (!fn_eligible[fi]) continue;
            const ops = f.predecoded.inst8_stream;
            const blocks = f.predecoded.fused_blocks;
            const pc_offs = all_pc_offsets[fi];
            @memset(pc_offs, std.math.maxInt(u64));

            const is_tgt = scratch_tgt[0..ops.len];
            const is_leader = scratch_ldr[0..ops.len];
            @memset(is_tgt, false);
            @memset(is_leader, false);
            is_tgt[0] = true;
            is_leader[0] = true;
            for (f.predecoded.fused_handlers) |h| {
                if (h.handler_pc < ops.len) {
                    is_tgt[h.handler_pc] = true;
                    is_leader[h.handler_pc] = true;
                }
            }
            for (ops, 0..) |ins, pc_scan| {
                if (inst8BranchTarget(f, pc_scan, ins)) |info| {
                    if (info.tgt) |t| {
                        if (t < ops.len) {
                            is_tgt[t] = true;
                            is_leader[t] = true;
                        }
                    }
                    if (info.exit_pc) |epc| {
                        if (epc < ops.len) {
                            is_tgt[epc] = true;
                            is_leader[epc] = true;
                        }
                    }
                    if (info.is_terminator and pc_scan + 1 < ops.len) is_leader[pc_scan + 1] = true;
                }
            }

            const loops = try findInnermostLoops(alloc, f);
            defer alloc.free(loops);

            while ((cb.pos & 15) != 0) cb.b(0x90);
            entries[fi].slab_base = slab.ptr;

            var cur_blk_start: u16 = 0;
            var cur_blk_cost: u16 = blocks[0].phys_cost;
            var prev_ended = true;

            var pc: usize = 0;
            while (pc < ops.len) {
                var matched_loop: ?NaturalLoop = null;
                for (loops) |lp| {
                    if (lp.hdr_pc == pc) {
                        matched_loop = lp;
                        break;
                    }
                }
                if (matched_loop) |lp| {
                    if (buildLoopPinPlan(f, lp, is_tgt)) |plan| {
                        try emitPinnedLoop(&cb, alloc, mod, @intCast(fi), f, lp, plan, is_tgt, is_leader, pc_offs, &hdr_body_offs);
                        try loop_interior_ranges.append(alloc, .{ .fi = fi, .hdr = lp.hdr_pc, .latch = lp.latch_pc });
                        if (cb.overflow) break;
                        pc = lp.latch_pc + 1;
                        prev_ended = true;
                        continue;
                    }
                }
                if (!prev_ended and is_tgt[pc]) {
                    if (cur_blk_cost > blocks[pc].phys_cost) {
                        cb.loadR64(R_RAX, R_FS, OFF_FS_PHYS_OPS);
                        cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost - blocks[pc].phys_cost));
                        cb.storeR64(R_FS, OFF_FS_PHYS_OPS, R_RAX);
                    }
                    cur_blk_start = @intCast(pc);
                    cur_blk_cost = blocks[pc].phys_cost;
                } else if (is_leader[pc]) {
                    cur_blk_start = @intCast(pc);
                    cur_blk_cost = blocks[pc].phys_cost;
                }
                if (prev_ended or is_tgt[pc] or is_leader[pc]) bcache.clear();
                pc_offs[pc] = if (bcache.has_any)
                    std.math.maxInt(u64)
                else
                    (@as(u64, cur_blk_start) << 48) | (@as(u64, cur_blk_cost) << 32) | @as(u64, @as(u32, @intCast(cb.pos)));
                prev_ended = try stencilEmitInst(&cb, alloc, mod, epoch, hook_info, @intCast(fi), f, pc, cur_blk_start, cur_blk_cost, ops[pc], all_pc_offsets, fn_eligible, &bcache);
                if (cb.overflow) break;
                pc += 1;
            }
            if (cb.overflow) break;
        }

        if (cb.overflow) {
            if (slab_bytes >= 8 * 1024 * 1024) return error.OutOfMemory;
            slab.free();
            slab_owned = false;
            slab_bytes *= 2;
            continue;
        }

        // Phase 2: Emit COLD buffer region (deduplicated trailers + shared per-loop FlushPlan stubs!).
        while ((cb.pos & 15) != 0) cb.b(0x90);
        const cold_start = cb.pos;
        const fast_bytes: u64 = @intCast(cold_start - ISLAND_BYTES);
        var cold_dedup: std.AutoHashMapUnmanaged(ColdTrailerKey, u32) = .empty;
        defer cold_dedup.deinit(alloc);
        try cold_dedup.ensureTotalCapacity(alloc, @intCast(@min(@as(usize, 16384), cb.cold_fixups.items.len + 16)));
        const FlushFix = struct { patch_off: u32, fp_idx: u32 };
        var shared_flush_fixups: std.ArrayList(FlushFix) = .empty;
        defer shared_flush_fixups.deinit(alloc);
        const shared_flush_used = try alloc.alloc(bool, cb.flush_plans.items.len);
        defer alloc.free(shared_flush_used);
        @memset(shared_flush_used, false);

        for (cb.cold_fixups.items) |fix| {
            const key = ColdTrailerKey{
                .bc_pc = fix.bc_pc,
                .blk_start = fix.blk_start,
                .blk_cost = fix.blk_cost,
                .slot = fix.slot,
                .set_deopt_tgt = fix.set_deopt_tgt,
                .deopt_tgt_pc = fix.deopt_tgt_pc,
                .flush_plan_idx = fix.flush_plan_idx,
                .jump_to_bc_fn = fix.jump_to_bc_fn,
                .jump_to_bc_pc = fix.jump_to_bc_pc,
            };
            const trailer_pos: usize = if (cold_dedup.get(key)) |existing|
                existing
            else blk: {
                const tp: u32 = @intCast(cb.pos);
                if (fix.flush_plan_idx != std.math.maxInt(u32) and fix.jump_to_bc_fn == std.math.maxInt(u32)) {
                    cb.storeImm32_64(R_FS, OFF_FS_BLK_START, fix.blk_start);
                    cb.storeImm32_64(R_FS, OFF_FS_BLK_COST, fix.blk_cost);
                    if (fix.set_deopt_tgt) {
                        cb.storeImm32_64(R_FS, OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
                    }
                    cb.loadR64(R_IP, R_FS, OFF_FS_OPS_BASE);
                    const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
                    if (disp != 0) cb.leaR64(R_IP, R_IP, disp);
                    const sf_idx = try cb.emitMovImm64SelfFixup(alloc, R_RAX);
                    cb.self_fixups.items[sf_idx].exact_off = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
                    cb.movqXmmFromGpr(3, R_RAX);
                    const jmp_po = cb.jmpRel32();
                    try shared_flush_fixups.append(alloc, .{ .patch_off = jmp_po, .fp_idx = fix.flush_plan_idx });
                    shared_flush_used[fix.flush_plan_idx] = true;
                } else {
                    try cb.emitColdTrailer(alloc, fix);
                }
                if (cb.overflow) break;
                try cold_dedup.put(alloc, key, tp);
                break :blk tp;
            };
            const rel: i64 = @as(i64, @intCast(trailer_pos)) - (@as(i64, fix.patch_off) + 4);
            std.mem.writeInt(i32, cb.buf[fix.patch_off..][0..4], @intCast(rel), .little);
        }

        if (!cb.overflow) {
            const shared_flush_offs = try alloc.alloc(u32, cb.flush_plans.items.len);
            defer alloc.free(shared_flush_offs);
            @memset(shared_flush_offs, 0);
            for (cb.flush_plans.items, 0..) |*fp, fpi| {
                if (!shared_flush_used[fpi]) continue;
                shared_flush_offs[fpi] = @intCast(cb.pos);
                cb.emitFlushPlan(fp);
                cb.movqGprFromXmm(R_RAX, 3);
                cb.jmpReg(R_RAX);
                if (cb.overflow) break;
            }
            if (!cb.overflow) {
                for (shared_flush_fixups.items) |sff| {
                    const tgt = shared_flush_offs[sff.fp_idx];
                    const rel: i64 = @as(i64, tgt) - (@as(i64, sff.patch_off) + 4);
                    std.mem.writeInt(i32, cb.buf[sff.patch_off..][0..4], @intCast(rel), .little);
                }
            }
        }

        if (cb.overflow) {
            if (slab_bytes >= 8 * 1024 * 1024) return error.OutOfMemory;
            slab.free();
            slab_owned = false;
            slab_bytes *= 2;
            continue;
        }

        const cold_end = cb.pos;
        const cold_bytes: u64 = @intCast(cold_end - cold_start);
        slab.code_end = cold_end;

        // Patch all direct bytecode branch rel32 jumps (supports backedge -> body_hdr via bit 31!).
        for (cb.bc_fixups.items) |bf| {
            const is_body_hdr = (bf.tgt_fn_idx & 0x8000_0000) != 0;
            const real_fn = bf.tgt_fn_idx & 0x7FFF_FFFF;
            const tgt_off: u32 = if (is_body_hdr)
                hdr_body_offs.get((@as(u64, real_fn) << 32) | @as(u64, bf.tgt_pc)) orelse return error.OutOfMemory
            else
                @truncate(all_pc_offsets[real_fn][bf.tgt_pc]);
            if (tgt_off == std.math.maxInt(u32)) return error.OutOfMemory;
            const rel: i64 = @as(i64, tgt_off) - (@as(i64, bf.patch_off) + 4);
            std.mem.writeInt(i32, cb.buf[bf.patch_off..][0..4], @intCast(rel), .little);
        }

        // Mask interior PCs of pinned loops so external resume (deopt/breakpoint) never skips preheader!
        for (loop_interior_ranges.items) |lr| {
            var k = lr.hdr + 1;
            while (k <= lr.latch) : (k += 1) {
                all_pc_offsets[lr.fi][k] = std.math.maxInt(u64);
            }
        }

        // Populate per-function entry offset table inside slab (for dynamic call_vtable / thunk_call_intra).
        for (0..fn_count) |fi| {
            const entry_off: u32 = if (fn_eligible[fi] and all_pc_offsets[fi].len > 0) @truncate(all_pc_offsets[fi][0]) else std.math.maxInt(u32);
            std.mem.writeInt(u32, cb.buf[cb.fn_table_off + fi * 4 ..][0..4], entry_off, .little);
        }

        // Patch all self return absolute addresses
        for (cb.self_fixups.items) |sf| {
            std.mem.writeInt(u64, cb.buf[sf.patch_off..][0..8], slab_base_addr + sf.exact_off, .little);
        }

        // Phase 3 of strict W^X: transition RW -> RX (never RWX!) + Win64 SEH registration!
        if (!slab.makeRx()) {
            return error.OutOfMemory;
        }

        try cache.slabs.append(alloc, slab);
        slab_owned = false;
        cache.entries = entries;
        cache.flat_pc_offsets = flat_po;
        cache.fast_code_bytes = fast_bytes;
        cache.cold_code_bytes = cold_bytes;
        return;
    }
}

test "StencilCodeBuf modrmDisp and modrmSib encodings for preserve_none base registers" {
    var storage: [64]u8 = @splat(0);
    const expectBytes = struct {
        fn check(buf: []u8, expected: []const u8, comptime emit: fn (*StencilCodeBuf) void) !void {
            var cb = StencilCodeBuf{ .buf = buf };
            emit(&cb);
            try std.testing.expect(!cb.overflow);
            try std.testing.expectEqualSlices(u8, expected, buf[0..cb.pos]);
        }
    }.check;

    // [r12+0]: REX.WB=0x49, 8B, ModRM(00, rax, 4)=0x04, SIB=0x24
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x04, 0x24 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 0); }
    }.f);
    // [r12+16]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB=0x24, disp8=0x10
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0x24, 0x10 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 12, 16); }
    }.f);
    // [r13+0]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 0); }
    }.f);
    // [r13+24]: REX.WB=0x49, 8B, ModRM(01, rax, 5)=0x45, disp8=0x18
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x45, 0x18 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 13, 24); }
    }.f);
    // [r13+rax*8+0]: REX.WB=0x49, 8B, ModRM(01, rax, 4)=0x44, SIB(scale=3, idx=0, base=5)=0xC5, disp8=0x00
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x44, 0xC5, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxR64(R_RAX, 13, R_RAX); }
    }.f);
    // [rbp+0]: REX.W=0x48, 8B, ModRM(01, rax, 5)=0x45, disp8=0x00
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x45, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 5, 0); }
    }.f);
    // [r14+rax*1]: REX.B=0x41, 0F B6, ModRM(00, rax, 4)=0x04, SIB(scale=0, idx=0, base=6)=0x06
    try expectBytes(&storage, &.{ 0x41, 0x0F, 0xB6, 0x04, 0x06 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadIdxU8z(R_RAX, 14, R_RAX); }
    }.f);
    // [r15+0]: REX.WB=0x49, 8B, ModRM(00, rax, 7)=0x07
    try expectBytes(&storage, &.{ 0x49, 0x8B, 0x07 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 15, 0); }
    }.f);
    // [rdi+32]: REX.W=0x48, 8B, ModRM(01, rax, 7)=0x47, disp8=0x20
    try expectBytes(&storage, &.{ 0x48, 0x8B, 0x47, 0x20 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.loadR64(R_RAX, 7, 32); }
    }.f);
}

test "StencilCodeBuf REX SSE2 xmm8..xmm15, rsi..rbx, and btsq encodings" {
    var storage: [64]u8 = @splat(0);
    const expectBytes = struct {
        fn check(buf: []u8, expected: []const u8, comptime emit: fn (*StencilCodeBuf) void) !void {
            var cb = StencilCodeBuf{ .buf = buf };
            emit(&cb);
            try std.testing.expect(!cb.overflow);
            try std.testing.expectEqualSlices(u8, expected, buf[0..cb.pos]);
        }
    }.check;

    // movsd xmm11, xmm8: F2 45 0F 10 D8
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x10, 0xD8 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdRR(0x10, 11, 8); }
    }.f);
    // addsd xmm9, xmm10: F2 45 0F 58 CA
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x58, 0xCA }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdRR(0x58, 9, 10); }
    }.f);
    // movss xmm10, [r13 + 0]: F3 45 0F 10 55 00
    try expectBytes(&storage, &.{ 0xF3, 0x45, 0x0F, 0x10, 0x55, 0x00 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSsMem(0x10, 10, R_VALS, 0); }
    }.f);
    // movsd [r13 + 16], xmm8: F2 45 0F 11 45 10
    try expectBytes(&storage, &.{ 0xF2, 0x45, 0x0F, 0x11, 0x45, 0x10 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.sseSdStore(R_VALS, 16, 8); }
    }.f);
    // movl %ebx, %esi: 89 DE
    try expectBytes(&storage, &.{ 0x89, 0xDE }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.movR32R32(R_RSI, R_RBX); }
    }.f);
    // movl %r8d, %r9d: 45 89 C8
    try expectBytes(&storage, &.{ 0x45, 0x89, 0xC8 }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.movR32R32(R_R8, R_R9); }
    }.f);
    // movl %eax, (%r10, %r11, 4): 43 89 04 9A
    try expectBytes(&storage, &.{ 0x43, 0x89, 0x04, 0x9A }, struct {
        fn f(cb: *StencilCodeBuf) void { cb.storeIdxR32(R_R10, R_R11, R_RAX); }
    }.f);
}

test "StencilSlab Win64 SEH lifecycle and W^X transition" {
    if (comptime !STENCIL_ENABLED_PLATFORM) return;
    var slab = StencilSlab.allocRw(SLAB_DEFAULT_BYTES) orelse return error.OutOfMemory;
    defer slab.free();
    try std.testing.expect(slab.size >= SLAB_DEFAULT_BYTES);
    // Write a tiny `ret` stub right after the island and transition RW -> RX.
    slab.ptr[ISLAND_BYTES] = 0xC3;
    slab.code_end = ISLAND_BYTES + 1;
    try std.testing.expect(slab.makeRx());
    if (builtin.target.os.tag == .windows) {
        try std.testing.expect(slab.seh_registered);
        try std.testing.expect(slab.seh_table != null);
    }
}

test "Step 3.0 VmCallFrame slimming and lazy vreg_side on pure-scalar calls" {
    if (@sizeOf(usize) == 8) {
        try std.testing.expect(@sizeOf(call_frames_mod.VmCallFrame) <= 120);
    }
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();

    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 1, .a = 0, .b = 0 },
        .{ .op = .ret, .a = 1 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 21 },
        .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 0 },
        .{ .op = .ret, .a = 1 },
    };
    var fid0: [32]u8 = @splat(0);
    fid0[0] = 91;
    var fid1: [32]u8 = @splat(0);
    fid1[0] = 92;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x31),
        .abi_hash = @splat(0x33),
        .static_schema_hash = @splat(0x32),
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 2, .ops = &callee_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 2, .ops = &caller_ops },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x33)));
    defer mod.deinit();

    const inst = try interp.VmInstance.create(rt, &mod, &rt.capabilities, .{ .semantic_fuel = 1000, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    defer inst.destroy();
    const out = inst.callFunction(fid1, &.{}, .{ .semantic_fuel = 1000, .enable_stencil = STENCIL_ENABLED_PLATFORM }, null);
    try std.testing.expectEqual(types.OutcomeStatus.ok, out.status);
    try std.testing.expectEqual(@as(i32, 42), out.value.asI32());
    try std.testing.expectEqual(@as(usize, 0), inst.call_frames.vreg_side.len);
}

test "Guardrail #1 nan-escape-bitcast parity across unfused, vm-fast, and stencil" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Constant pool exercises: -0.0, +0.0, +Inf, -Inf, payloaded qNaN+, qNaN-, sNaN
    const consts = [_]u64{
        0x8000_0000_0000_0000, // 0: -0.0
        0x0000_0000_0000_0000, // 1: +0.0
        0x7FF0_0000_0000_0000, // 2: +Inf
        0xFFF0_0000_0000_0000, // 3: -Inf
        0x7FF8_0000_0000_1234, // 4: payloaded +qNaN
        0xFFF8_0000_0000_5678, // 5: payloaded -qNaN
        0x7FF0_0000_0000_0001, // 6: sNaN
        0xBFF0_0000_0000_0000, // 7: -1.0
    };
    var prog = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0: entry fuel
        .{ .op = .const_f64, .dst = 1, .imm32 = 0 }, // 1: -0.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 1 }, // 2: +0.0
        .{ .op = .const_f64, .dst = 3, .imm32 = 2 }, // 3: +Inf
        .{ .op = .const_f64, .dst = 4, .imm32 = 3 }, // 4: -Inf
        .{ .op = .const_f64, .dst = 5, .imm32 = 7 }, // 5: -1.0
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 }, // 6
        .{ .op = .const_i32, .dst = 7, .imm32 = 4 }, // 7
        .{ .op = .const_i32, .dst = 8, .imm32 = 1 }, // 8
        // 9..11: mode 0 (0.0 / 0.0 inside loop, mid-loop break at i == 2)
        .{ .op = .const_i32, .dst = 9, .imm32 = 0 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 30 },
        // 12..14: mode 1 (-0.0 preserved through loop)
        .{ .op = .const_i32, .dst = 9, .imm32 = 1 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 39 },
        // 15..17: mode 2 (-Inf + Inf)
        .{ .op = .const_i32, .dst = 9, .imm32 = 2 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 46 },
        // 18..20: mode 3 (Math.sqrt(-1))
        .{ .op = .const_i32, .dst = 9, .imm32 = 3 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 48 },
        // 21..23: mode 4 (payloaded +qNaN + 0.0)
        .{ .op = .const_i32, .dst = 9, .imm32 = 4 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 50 },
        // 24..26: mode 5 (payloaded -qNaN + 0.0)
        .{ .op = .const_i32, .dst = 9, .imm32 = 5 },
        .{ .op = .strict_eq, .dst = 10, .a = 0, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 53 },
        // 27..29: mode 6 (sNaN + 0.0, default)
        .{ .op = .const_f64, .dst = 11, .imm32 = 6 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 30..38: mode 0 loop (0.0/0.0 with mid-loop break at i == 2)
        .{ .op = .fuel, .a = 2 },
        .{ .op = .div_f64, .dst = 1, .a = 2, .b = 2 },
        .{ .op = .const_i32, .dst = 9, .imm32 = 2 },
        .{ .op = .strict_eq, .dst = 10, .a = 6, .b = 9, .imm32 = 0 },
        .{ .op = .cond_br, .a = 10, .imm32 = 56 },
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 },
        .{ .op = .lt_i32, .dst = 10, .a = 6, .b = 7 },
        .{ .op = .cond_br, .a = 10, .imm32 = 30 },
        .{ .op = .br, .imm32 = 56 },
        // 39..45: mode 1 loop (-0.0 * +1.0 preserved)
        .{ .op = .fuel, .a = 2 },
        .{ .op = .mul_f64, .dst = 11, .a = 5, .b = 5 },
        .{ .op = .mul_f64, .dst = 1, .a = 1, .b = 11 },
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 8 },
        .{ .op = .lt_i32, .dst = 10, .a = 6, .b = 7 },
        .{ .op = .cond_br, .a = 10, .imm32 = 39 },
        .{ .op = .br, .imm32 = 56 },
        // 46..47: mode 2 (-Inf + Inf)
        .{ .op = .add_f64, .dst = 1, .a = 4, .b = 3 },
        .{ .op = .br, .imm32 = 56 },
        // 48..49: mode 3 (sqrt(-1))
        .{ .op = .math_unary, .dst = 1, .a = 5, .imm32 = @intFromEnum(bc.MathUnaryOp.sqrt) },
        .{ .op = .br, .imm32 = 56 },
        // 50..52: mode 4 (payloaded +qNaN + 0.0)
        .{ .op = .const_f64, .dst = 11, .imm32 = 4 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 53..55: mode 5 (payloaded -qNaN + 0.0)
        .{ .op = .const_f64, .dst = 11, .imm32 = 5 },
        .{ .op = .add_f64, .dst = 1, .a = 11, .b = 2 },
        .{ .op = .br, .imm32 = 56 },
        // 56..57: bitcast exit
        .{ .op = .conv_scalar, .dst = 12, .a = 1, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) },
        .{ .op = .ret, .a = 12 },
    };

    var fid: [32]u8 = @splat(0);
    fid[0] = 99;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x41),
        .abi_hash = @splat(0x43),
        .static_schema_hash = @splat(0x42),
        .const_pool_f64 = &consts,
        .functions = &.{
            .{ .function_id = fid, .param_count = 1, .reg_count = 13, .ops = &prog },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x43)));
    defer mod.deinit();

    const expected = [_]u64{
        0x7FF8_0000_0000_0000, // mode 0: 0.0 / 0.0 mid-loop break
        0x8000_0000_0000_0000, // mode 1: -0.0 preserved
        0x7FF8_0000_0000_0000, // mode 2: -Inf + Inf
        0x7FF8_0000_0000_0000, // mode 3: sqrt(-1)
        0x7FF8_0000_0000_0000, // mode 4: payloaded +qNaN
        0x7FF8_0000_0000_0000, // mode 5: payloaded -qNaN
        0x7FF8_0000_0000_0000, // mode 6: sNaN
    };
    for (expected, 0..) |exp_bits, mode| {
        const arg = [_]types.TypedVal{types.TypedVal.fromI32(@intCast(mode))};
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &arg, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_ft.status);
        try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
        try std.testing.expectEqual(exp_bits, r_un.value.asU64());
        try std.testing.expectEqual(exp_bits, r_ft.value.asU64());
        try std.testing.expectEqual(exp_bits, r_st.value.asU64());
    }
}

test "Dynamic-tag loop pin guard rejects i32 in Math.abs loop" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Function taking dynamic `x` (param 0) and calling Math.abs(x) twice inside a 2-iter loop.
    // Without preheader dynamic-tag guard, `x` gets pinned to XMM as .f64 and corrupts i32 -7 bits!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 }, // 1: i = 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 2 }, // 2: limit = 2
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 }, // 3: step = 1
        .{ .op = .const_f64, .dst = 4, .imm32 = 0 }, // 4: acc = 0.0
        // loop hdr (pc=5)
        .{ .op = .fuel, .a = 2 }, // 5
        .{ .op = .math_unary, .dst = 5, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.abs) }, // 6
        .{ .op = .math_unary, .dst = 6, .a = 0, .imm32 = @intFromEnum(bc.MathUnaryOp.abs) }, // 7
        .{ .op = .add_f64, .dst = 4, .a = 5, .b = 6 }, // 8
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 }, // 9
        .{ .op = .lt_i32, .dst = 7, .a = 1, .b = 2 }, // 10
        .{ .op = .cond_br, .a = 7, .imm32 = 5 }, // 11
        .{ .op = .ret, .a = 4 }, // 12
    };
    const consts = [_]u64{0x0000_0000_0000_0000};
    var fid: [32]u8 = @splat(0);
    fid[0] = 107;
    const mod_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x51),
        .abi_hash = @splat(0x53),
        .static_schema_hash = @splat(0x52),
        .const_pool_f64 = &consts,
        .functions = &.{
            .{ .function_id = fid, .param_count = 1, .reg_count = 8, .ops = &ops },
        },
    });
    defer alloc.free(mod_bytes);
    var mod = try bc.verifyAndPredecode(alloc, mod_bytes, @as([32]u8, @splat(0x53)));
    defer mod.deinit();

    const cases = [_]types.TypedVal{
        types.TypedVal.fromI32(-7),
        .{ .tag = .f64, .payload = @bitCast(@as(f64, -7.5)) },
    };
    for (cases) |arg_val| {
        const args = [_]types.TypedVal{arg_val};
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(r_un.status, r_ft.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(r_un.value.tag, r_ft.value.tag);
        try std.testing.expectEqual(r_un.value.tag, r_st.value.tag);
        if (r_un.status == .ok) {
            try std.testing.expectEqual(r_un.value.payload, r_ft.value.payload);
            try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
        }
    }
}

test "BlockCache forbids mid-block resume after GcObject miss in mixed CompactObj8 module" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // fn 0(obj): two consecutive `obj.f0 += 1` in the same basic block.
    // Module contains 1 CompactObj8-eligible class (tid 201, 1 scalar field) and
    // 1 non-compact GcObject class (tid 202, 9 scalar fields).
    // Passing a tid-202 GcObject must NOT resume mid-block into an unchecked CompactObj8 store!
    const bump_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 1 }, // 1
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0, .imm32 = 0 }, // 2
        .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 }, // 3
        .{ .op = .field_set, .dst = 3, .a = 0, .b = 0, .imm32 = 0 }, // 4
        .{ .op = .field_get, .dst = 4, .a = 0, .b = 0, .imm32 = 0 }, // 5
        .{ .op = .add_i32, .dst = 5, .a = 4, .b = 1 }, // 6
        .{ .op = .field_set, .dst = 5, .a = 0, .b = 0, .imm32 = 0 }, // 7
        .{ .op = .field_get, .dst = 6, .a = 0, .b = 0, .imm32 = 0 }, // 8
        .{ .op = .ret, .a = 6 }, // 9
    };
    const driver_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 1, .imm32 = 40 }, // 1
        .{ .op = .new_obj, .dst = 2, .imm32 = 202 }, // 2: >7-field GcObject
        .{ .op = .field_set, .dst = 1, .a = 2, .b = 0, .imm32 = 0 }, // 3
        .{ .op = .mov, .dst = 3, .a = 2 }, // 4
        .{ .op = .call_direct, .dst = 4, .a = 3, .b = 1, .imm32 = 0 }, // 5 -> fn 0
        .{ .op = .ret, .a = 4 }, // 6
    };
    var fid0: [32]u8 = @splat(0);
    fid0[0] = 108;
    var fid1: [32]u8 = @splat(0);
    fid1[0] = 109;
    const bytes = try bc.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x61),
        .abi_hash = @splat(0x62),
        .static_schema_hash = @splat(0x63),
        .type_table = &.{
            .{ .numeric_type_id = 201, .kind = .class, .scalar_fields = 1, .ref_fields = 0 },
            .{ .numeric_type_id = 202, .kind = .class, .scalar_fields = 9, .ref_fields = 0 },
        },
        .functions = &.{
            .{ .function_id = fid0, .param_count = 1, .reg_count = 8, .ops = &bump_ops },
            .{ .function_id = fid1, .param_count = 0, .reg_count = 6, .ops = &driver_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x62)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_ft = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid1, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_un.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_ft.status);
    try std.testing.expectEqual(types.OutcomeStatus.ok, r_st.status);
    try std.testing.expectEqual(@as(i32, 42), r_un.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_ft.value.asI32());
    try std.testing.expectEqual(@as(i32, 42), r_st.value.asI32());
}

test "Stencil leaf thunks preserve Win64 SEH zero RSP drift" {
    var buf: [4096]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    cb.emitLeafThunks();
    try std.testing.expect(!cb.overflow);
    try std.testing.expect(cb.pos > 0);
    const code = buf[0..cb.pos];
    // Zero `push %r9` (41 51), `pop %r9` (41 59), and trailing `ret` (C3).
    var i: usize = 0;
    while (i + 1 < code.len) : (i += 1) {
        try std.testing.expect(!(code[i] == 0x41 and (code[i + 1] == 0x51 or code[i + 1] == 0x59)));
    }
    try std.testing.expect(code[code.len - 1] != 0xC3);
    try std.testing.expect(code.len >= 6);
    try std.testing.expectEqual(@as(u8, 0xFF), code[code.len - 6]);
    try std.testing.expectEqual(@as(u8, 0xA7), code[code.len - 5]);
}

test "Pinned-loop div_f64 + mov + bits_f64_to_u64 washes -qNaN to +qNaN" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    const consts = [_]u64{0x0000_0000_0000_0000};
    // Loop with NO strict_eq so emitPinnedLoop pins it; div_f64 0/0 produces -qNaN on x86-64.
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_f64, .dst = 0, .imm32 = 0 }, // 1: 0.0
        .{ .op = .const_f64, .dst = 2, .imm32 = 0 }, // 2: acc = 0.0
        .{ .op = .const_i32, .dst = 3, .imm32 = 0 }, // 3: i = 0
        .{ .op = .const_i32, .dst = 4, .imm32 = 3 }, // 4: limit = 3
        .{ .op = .const_i32, .dst = 5, .imm32 = 1 }, // 5: step = 1
        // loop hdr (pc=6)
        .{ .op = .fuel, .a = 2 }, // 6
        .{ .op = .div_f64, .dst = 6, .a = 0, .b = 0 }, // 7: 0.0 / 0.0 -> -qNaN
        .{ .op = .mov, .dst = 2, .a = 6 }, // 8: copy into pinned acc
        .{ .op = .add_i32, .dst = 3, .a = 3, .b = 5 }, // 9
        .{ .op = .lt_i32, .dst = 7, .a = 3, .b = 4 }, // 10
        .{ .op = .cond_br, .a = 7, .imm32 = 6 }, // 11
        .{ .op = .conv_scalar, .dst = 8, .a = 2, .imm32 = @intFromEnum(bc.ConvCode.bits_f64_to_u64) }, // 12
        .{ .op = .ret, .a = 8 }, // 13
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 110;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x71),
        .abi_hash = @splat(0x72),
        .static_schema_hash = @splat(0x73),
        .const_pool_f64 = &consts,
        .functions = &.{.{ .function_id = fid, .param_count = 0, .reg_count = 9, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x72)));
    defer mod.deinit();

    const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
    const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
    const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &.{}, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_un.value.asU64());
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_ft.value.asU64());
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), r_st.value.asU64());
}

test "Pinned-loop unpinned bit_and guards u64 and promotes u32|i32 tags" {
    const alloc = std.testing.allocator;
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const vm_eval = @import("eval-bridge.zig");

    // Fill all 6 GPR slots with hotter i32 regs (r2..r7) so param 0 & param 1 stay unpinned!
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 }, // 0
        .{ .op = .const_i32, .dst = 2, .imm32 = 0 }, // 1: i
        .{ .op = .const_i32, .dst = 3, .imm32 = 2 }, // 2: lim
        .{ .op = .const_i32, .dst = 4, .imm32 = 1 }, // 3: one
        .{ .op = .const_i32, .dst = 5, .imm32 = 0 }, // 4: h0
        .{ .op = .const_i32, .dst = 6, .imm32 = 0 }, // 5: h1
        .{ .op = .const_i32, .dst = 7, .imm32 = 0 }, // 6: h2
        .{ .op = .const_i32, .dst = 8, .imm32 = 0 }, // 7: h3
        // loop hdr (pc=8)
        .{ .op = .fuel, .a = 2 }, // 8
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 4 }, // 9
        .{ .op = .add_i32, .dst = 5, .a = 5, .b = 4 }, // 10
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 4 }, // 11
        .{ .op = .add_i32, .dst = 6, .a = 6, .b = 4 }, // 12
        .{ .op = .add_i32, .dst = 7, .a = 7, .b = 4 }, // 13
        .{ .op = .add_i32, .dst = 7, .a = 7, .b = 4 }, // 14
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 4 }, // 15
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 4 }, // 16
        .{ .op = .bit_and, .dst = 9, .a = 0, .b = 1 }, // 17: unpinned bit_and!
        .{ .op = .add_i32, .dst = 2, .a = 2, .b = 4 }, // 18
        .{ .op = .lt_i32, .dst = 10, .a = 2, .b = 3 }, // 19
        .{ .op = .cond_br, .a = 10, .imm32 = 8 }, // 20
        .{ .op = .ret, .a = 9 }, // 21
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 111;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0x81),
        .abi_hash = @splat(0x82),
        .static_schema_hash = @splat(0x83),
        .functions = &.{.{ .function_id = fid, .param_count = 2, .reg_count = 11, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0x82)));
    defer mod.deinit();

    const cases = [_][2]types.TypedVal{
        .{
            .{ .tag = .u64, .payload = 0x1_0000_0005 },
            .{ .tag = .u64, .payload = 0x1_FFFF_FFFF },
        },
        .{
            .{ .tag = .u32, .payload = 0x8000_0005 },
            types.TypedVal.fromI32(-1),
        },
    };
    for (cases) |args| {
        const r_un = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = false, .enable_stencil = false });
        const r_ft = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = false });
        const r_st = vm_eval.eval_bytecode(rt, &mod, fid, &args, &rt.capabilities, .{ .semantic_fuel = 10000, .use_superinstructions = true, .enable_stencil = STENCIL_ENABLED_PLATFORM });
        try std.testing.expectEqual(r_un.status, r_ft.status);
        try std.testing.expectEqual(r_un.status, r_st.status);
        try std.testing.expectEqual(r_un.value.tag, r_ft.value.tag);
        try std.testing.expectEqual(r_un.value.tag, r_st.value.tag);
        try std.testing.expectEqual(r_un.value.payload, r_ft.value.payload);
        try std.testing.expectEqual(r_un.value.payload, r_st.value.payload);
    }
}

test "RF P2-4: StencilCodeBuf ssePsRR/shufPsRR/sseSsRR emit REX prefix for xmm8..xmm15" {
    var buf: [64]u8 = @splat(0);
    var cb = StencilCodeBuf{ .buf = &buf, .pos = 0 };
    cb.ssePsRR(0x58, 8, 9); // addps xmm8, xmm9 -> 45 0F 58 C1
    cb.shufPsRR(10, 11, 0xE4); // shufps xmm10, xmm11, 0xE4 -> 45 0F C6 D3 E4
    cb.sseSsRR(0x59, 12, 13); // mulss xmm12, xmm13 -> F3 45 0F 59 E5
    try std.testing.expectEqualSlices(u8, &.{ 0x45, 0x0F, 0x58, 0xC1, 0x45, 0x0F, 0xC6, 0xD3, 0xE4, 0xF3, 0x45, 0x0F, 0x59, 0xE5 }, buf[0..cb.pos]);
}
