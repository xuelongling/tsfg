// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 inline nursery allocation, array, GcObject field, scratch span,
//! and bounded GcObject/loop callee inline emitters.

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
const types = @import("types.zig");
const interp = @import("interpreter.zig");
const dispatch_fast = @import("dispatch-fast.zig");
const helpers = @import("dispatch-fast-helpers.zig");
const sx = @import("stencil-x64.zig");

const Op = types.Op;
const ValTag = types.ValTag;
const Inst8 = predecode.Inst8;
const NO_REG8 = predecode.NO_REG8;
const BlockMeta = predecode.BlockMeta;
const LoopFrameState = dispatch_fast.LoopFrameState;
const StencilCodeBuf = sx.StencilCodeBuf;
const BlockCache = sx.BlockCache;
const IslandSlot = sx.IslandSlot;
const R_RAX = sx.R_RAX;
const R_RCX_TMP = sx.R_RCX_TMP;
const R_RDX = sx.R_RDX;
const R_RSI = sx.R_RSI;
const R_FS = sx.R_FS;
const R_R8 = sx.R_R8;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_VALS = sx.R_VALS;
const R_TAGS = sx.R_TAGS;
const R_FUEL = sx.R_FUEL;
const CC_E = sx.CC_E;
const CC_NE = sx.CC_NE;
const CC_B = sx.CC_B;
const CC_AE = sx.CC_AE;
const CC_BE = sx.CC_BE;
const CC_A = sx.CC_A;
const CC_L = sx.CC_L;
const CC_LE = sx.CC_LE;

// BlockCache tag bits (CompactObj8 uses bit 23 = 0x0080_0000; bits 20..22 are otherwise 0).
pub const BCACHE_GCOBJ_BIT: u32 = 0x0040_0000;
pub const BCACHE_ARRAY_BIT: u32 = 0x0020_0000;
pub const BCACHE_SCRATCH_BIT: u32 = 0x0010_0000;

comptime {
    if (std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8) != 112) {
        @compileError("Expected GcObject inline class_instance scalars at offset 112");
    }
    if (@offsetOf(interp.ScratchCacheEntry, "view") == 0 and @sizeOf(interp.ScratchCacheEntry) == 0) {
        @compileError("Invalid ScratchCacheEntry");
    }
}

/// Straight-line SSE2 zeroing (`pxor %xmm0, %xmm0` + unaligned `movdqu`, zero AVX/VEX/FMA).
/// `base_reg` holds the start address (untouched); `total_bytes` must be a multiple of 8.
pub fn emitSse2ZeroRange(cb: *StencilCodeBuf, base_reg: u8, total_bytes: usize, end_reg: u8) void {
    if (total_bytes <= 8) {
        cb.xorR32R32(R_R10, R_R10);
        if (total_bytes == 8) cb.storeR64(base_reg, 0, R_R10);
        return;
    }
    if (total_bytes <= 256) {
        // pxor %xmm0, %xmm0 (66 0F EF C0)
        cb.b(0x66); cb.b(0x0F); cb.b(0xEF); cb.b(0xC0);
        var off: usize = 0;
        while (off + 16 <= total_bytes) : (off += 16) {
            // movdqu [base_reg + off], %xmm0 (F3 [REX] 0F 7F modrm)
            cb.b(0xF3); cb.rexOpt(0, 0, 0, base_reg, false); cb.b(0x0F); cb.b(0x7F); cb.modrmDisp(0, base_reg, @intCast(off));
        }
        if (off < total_bytes) {
            cb.xorR32R32(R_R10, R_R10);
            cb.storeR64(base_reg, @intCast(off), R_R10);
        }
        return;
    }
    cb.xorR32R32(R_R10, R_R10);
    cb.movR64R64(R_R11, base_reg);
    const z_top = cb.pos;
    cb.storeR64(R_R11, 0, R_R10);
    cb.aluR64Imm(0, R_R11, 8);
    cb.cmpR64R64(R_R11, end_reg);
    cb.b(0x72); // jb rel8
    const z_rel8: i8 = @intCast(@as(isize, @intCast(z_top)) - @as(isize, @intCast(cb.pos + 1)));
    cb.b(@bitCast(z_rel8));
}

/// Safe nursery refill & minor-GC slow path called only when `nursery_cur + need_bytes > eff_nursery_limit`.
/// Returns 1 if inline bump can now be retried safely, 0 to fall back to `.dispatch_bridge`.
pub fn stencilNurseryRefillOrGc(
    fs: *LoopFrameState,
    cur_vals: [*]u64,
    cur_tags: [*]ValTag,
    cur_fn_idx: u32,
    cur_rsp: usize,
    need_bytes: usize,
) callconv(.c) u8 {
    @setRuntimeSafety(false);
    _ = cur_tags;
    const vm = fs.vm;
    const gc = &vm.rt.gc;
    const mod = fs.cur_mod;
    if (vm.hot_dispatch_hook != null or
        vm.code_version_epoch != 1 or
        vm.total_hot_patches != 0 or
        mod != vm.mod or
        gc.gc_stress_mode or
        vm.limits.gc_stress_interval != 0 or
        gc.major_marking_active or
        gc.max_heap_bytes < gc_mod.nursery_mod.NURSERY_MIN_CHUNK_BYTES or
        need_bytes > gc.nursery.maxObjBytes(gc.max_heap_bytes))
    {
        return 0;
    }

    helpers.flushVmNurseryCursor(vm, fs);
    if (gc.stats.live_bytes +| need_bytes > gc.max_heap_bytes and
        gc.young_bytes < gc.young_gc_threshold and
        gc.young.items.len < gc.young_gc_object_threshold)
    {
        return 0;
    }

    if (gc.young_bytes >= gc.young_gc_threshold or gc.young.items.len >= gc.young_gc_object_threshold) {
        // Avoid thrashing 2 MB minor GCs & prematurely promoting large live graphs (e.g. awfy-havlak).
        if ((gc.stats.live_bytes -| gc.young_bytes) > gc.young_gc_threshold *| 2) return 0;
        const orig_frames_len = vm.reg_file.frames.items.len;
        const orig_sp = vm.reg_file.sp;
        const scalars_base = @intFromPtr(vm.reg_file.scalars.ptr);
        const ras_depth = if (cur_rsp != 0) fs.ras_depth else 0;
        const extra_frames: usize = if (ras_depth > 1) ras_depth - 1 else 0;

        if (extra_frames > 0) {
            vm.reg_file.frames.ensureTotalCapacity(vm.rt.allocator, orig_frames_len + extra_frames) catch return 0;
            const frames_ptr: [*]const sx.RasCpuFrame = @ptrFromInt(cur_rsp);
            var i: usize = extra_frames;
            while (i > 0) {
                i -= 1;
                const rf = &frames_ptr[i];
                const callee_vals: usize = if (i > 0) frames_ptr[i - 1].caller_scalars else @intFromPtr(cur_vals);
                if (callee_vals < scalars_base) {
                    vm.reg_file.frames.items.len = orig_frames_len;
                    return 0;
                }
                const cfn_idx: usize = if (i == 0) cur_fn_idx else rf.callee_fn_idx;
                if (cfn_idx >= mod.functions.len) {
                    vm.reg_file.frames.items.len = orig_frames_len;
                    return 0;
                }
                const cfn = &mod.functions[cfn_idx];
                const cbase: usize = (callee_vals - scalars_base) >> 3;
                if (cbase + cfn.reg_count > vm.reg_file.scalars.len) {
                    vm.reg_file.frames.items.len = orig_frames_len;
                    return 0;
                }
                const cfn_mask: *const predecode.RefBitSet = if (cfn.predecoded.is_pure_scalar_frame)
                    &cfn.predecoded.may_hold_ref
                else
                    &cfn.predecoded.call_ready_ref_mask;
                vm.reg_file.frames.appendAssumeCapacity(.{
                    .base = cbase,
                    .may_hold_ref = cfn_mask,
                    .overflow = null,
                    .reg_count = cfn.reg_count,
                    .inline_mask_idx = 0xFFFF,
                    .is_pure_scalar_frame = cfn.predecoded.is_pure_scalar_frame,
                    .is_overflow = false,
                });
            }
        }
        const widen_idx: ?usize = if (fs.cur_frame_idx < orig_frames_len and
            !vm.reg_file.frames.items[fs.cur_frame_idx].is_pure_scalar_frame)
            fs.cur_frame_idx
        else
            null;
        const orig_cur_mask = if (widen_idx) |wi| vm.reg_file.frames.items[wi].may_hold_ref else undefined;
        const orig_inline_idx: u16 = if (widen_idx) |wi| vm.reg_file.frames.items[wi].inline_mask_idx else 0xFFFF;
        const has_inline_mask = orig_inline_idx != 0xFFFF and orig_inline_idx < vm.reg_file.inline_masks.items.len;
        const orig_inline_mask = if (has_inline_mask) vm.reg_file.inline_masks.items[orig_inline_idx] else undefined;
        if (widen_idx) |wi| {
            vm.reg_file.frames.items[wi].may_hold_ref = &fs.cur_func.predecoded.call_ready_ref_mask;
            if (has_inline_mask) vm.reg_file.inline_masks.items[orig_inline_idx].setUnion(fs.cur_func.predecoded.call_ready_ref_mask);
        }
        defer {
            if (widen_idx) |wi| {
                vm.reg_file.frames.items[wi].may_hold_ref = orig_cur_mask;
                if (has_inline_mask) vm.reg_file.inline_masks.items[orig_inline_idx] = orig_inline_mask;
            }
            vm.reg_file.frames.items.len = orig_frames_len;
            vm.reg_file.sp = orig_sp;
        }
        gc.collectMinor() catch return 0;
    }

    if (gc.young_bytes +| need_bytes >= gc.young_gc_threshold or
        gc.young.items.len >= gc.young_gc_object_threshold or
        gc.stats.live_bytes +| need_bytes > gc.max_heap_bytes)
    {
        helpers.refreshVmNurseryCursor(vm, fs);
        return 0;
    }

    const min_cap = @min(gc.young_gc_object_threshold, @max(gc.young.items.len + 512, gc.young.capacity * 2));
    if (gc.young.capacity < min_cap) {
        gc.young.ensureTotalCapacity(gc.allocator, min_cap) catch return 0;
    }
    if (gc.nursery.cur_base == null or gc.nursery.cap -| gc.nursery.cursor < need_bytes) {
        _ = gc.nursery.alloc(gc.allocator, gc.max_heap_bytes, need_bytes) catch return 0;
        gc.nursery.cursor -= need_bytes;
    }
    helpers.refreshVmNurseryCursor(vm, fs);
    return if (fs.nursery_cur +| need_bytes <= fs.eff_nursery_limit) 1 else 0;
}

/// Emits a call to `stencilNurseryRefillOrGc` preserving `R_FS`, `R_VALS`, `R_TAGS`, `R_FUEL`.
/// On return, `%al == 1` means retry the inline bump; `%al == 0` means bail to cold path.
fn emitNurseryRefillCall(cb: *StencilCodeBuf, cur_fn_idx: u32, need_bytes: usize) void {
    const is_win = builtin.target.os.tag == .windows;
    if (is_win) {
        const sub_bytes: u8 = if (cb.in_ras) 64 else 56;
        cb.b(0x48); cb.b(0x83); cb.b(0xEC); cb.b(sub_bytes);
        if (cb.in_ras) {
            cb.leaR64(R_RAX, 4, @intCast(sub_bytes));
            cb.storeR64(4, 32, R_RAX);
        } else {
            cb.storeImm32_64(4, 32, 0);
        }
        cb.movImm64(R_RAX, @intCast(need_bytes));
        cb.storeR64(4, 40, R_RAX);
        cb.movR64R64(R_RCX_TMP, R_FS);
        cb.movR64R64(R_RDX, R_VALS);
        cb.movR64R64(R_R8, R_TAGS);
        cb.movImm32z(R_R9, cur_fn_idx);
        cb.movImm64(R_RAX, @intFromPtr(&stencilNurseryRefillOrGc));
        cb.b(0xFF); cb.b(0xD0); // call *%rax
        cb.b(0x48); cb.b(0x83); cb.b(0xC4); cb.b(sub_bytes);
    } else {
        const sub_bytes: u8 = if (cb.in_ras) 16 else 8;
        cb.b(0x48); cb.b(0x83); cb.b(0xEC); cb.b(sub_bytes);
        cb.storeR64(4, 0, R_FS);
        if (cb.in_ras) {
            cb.leaR64(R_R8, 4, @intCast(sub_bytes));
        } else {
            cb.xorR32R32(R_R8, R_R8);
        }
        cb.movR64R64(R_RSI, R_VALS);
        cb.movR64R64(R_RDX, R_TAGS);
        cb.movImm32z(R_RCX_TMP, cur_fn_idx);
        cb.movImm64(R_R9, @intCast(need_bytes));
        cb.movImm64(R_RAX, @intFromPtr(&stencilNurseryRefillOrGc));
        cb.b(0xFF); cb.b(0xD0); // call *%rax
        cb.loadR64(R_FS, 4, 0);
        cb.b(0x48); cb.b(0x83); cb.b(0xC4); cb.b(sub_bytes);
    }
}

pub fn emitCompact8AllocInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    desc: *const predecode.VmCompactClassDesc,
    dst_reg: u8,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const ab: usize = desc.alloc_bytes;
    if (ab > 248 or ab < 16) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .alloc_compact_slow);
        return;
    }
    const ddst: i32 = @as(i32, dst_reg) * 8;
    const retry_lbl = cb.pos;
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_NURSERY_CUR);
    cb.leaR64(R_R9, R_RAX, @intCast(ab));
    cb.cmpR64Mem(R_R9, R_FS, sx.OFF_FS_EFF_NURSERY_LIMIT);
    const need_refill = cb.jccRel32(CC_A);
    cb.movImm64(R_R10, desc.header_word);
    cb.storeR64(R_RAX, 0, R_R10);
    if (ab <= 64) {
        cb.xorR32R32(R_R10, R_R10);
        var off: usize = 8;
        while (off < ab) : (off += 8) cb.storeR64(R_RAX, @intCast(off), R_R10);
    } else {
        // Zero [rax+8 .. rax+ab) with SSE2 unaligned stores (zero loop branches).
        cb.b(0x66); cb.b(0x0F); cb.b(0xEF); cb.b(0xC0); // pxor xmm0, xmm0
        var off: usize = 8;
        while (off + 16 <= ab) : (off += 16) {
            cb.b(0xF3); cb.rexOpt(0, 0, 0, R_RAX, false); cb.b(0x0F); cb.b(0x7F); cb.modrmDisp(0, R_RAX, @intCast(off));
        }
        if (off < ab) {
            cb.xorR32R32(R_R10, R_R10);
            cb.storeR64(R_RAX, @intCast(off), R_R10);
        }
    }
    cb.storeR64(R_FS, sx.OFF_FS_NURSERY_CUR, R_R9);
    cb.loadR64(R_R9, R_FS, sx.OFF_FS_YOUNG_PTR); cb.loadR64(R_R10, R_FS, sx.OFF_FS_YOUNG_LEN);
    cb.storeIdxR64(R_R9, R_R10, R_RAX); cb.aluR64Imm(0, R_R10, 1); cb.storeR64(R_FS, sx.OFF_FS_YOUNG_LEN, R_R10);
    cb.loadR32(R_R10, R_FS, sx.OFF_FS_FAST_ALLOC_COUNT); cb.aluR32Imm(0, R_R10, 1); cb.storeR32(R_FS, sx.OFF_FS_FAST_ALLOC_COUNT, R_R10);
    cb.storeR64(R_VALS, ddst, R_RAX); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.ref));
    const ok_done = cb.jmpRel32();

    cb.patchRel32Here(need_refill);
    emitNurseryRefillCall(cb, fn_idx, ab);
    cb.b(0x84); cb.b(0xC0); // test %al, %al
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .alloc_compact_slow);
    const back = cb.jmpRel32();
    const rel: i64 = @as(i64, @intCast(retry_lbl)) - (@as(i64, back) + 4);
    std.mem.writeInt(i32, cb.buf[back..][0..4], @intCast(rel), .little);
    cb.patchRel32Here(ok_done);
}

fn emitGcObjNurseryBumpCore(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    obj_kind: gc_mod.ObjectKind,
    type_id: u32,
    scalars_cap: usize,
    edges_cap: usize,
    bytes_cap: usize,
    aux_u32: u32,
    aux_u64: u32,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
    const scalars_bytes: usize = scalars_cap * 8;
    const edges_bytes: usize = edges_cap * @sizeOf(?*gc_mod.GcObject);
    const layout_total: usize = std.mem.alignForward(usize, hdr_size + scalars_bytes + edges_bytes + bytes_cap, 8);
    if (!cb.in_ras) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_CUR_PURE, 0);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    }
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);

    const retry_lbl = cb.pos;
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_NURSERY_CUR);
    cb.leaR64(R_R9, R_RAX, @intCast(layout_total));
    cb.cmpR64Mem(R_R9, R_FS, sx.OFF_FS_EFF_NURSERY_LIMIT);
    const need_refill = cb.jccRel32(CC_A);

    emitSse2ZeroRange(cb, R_RAX, layout_total, R_R9);
    cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM);
    cb.loadR64(R_R10, R_R10, sx.OFF_VM_RT);
    cb.loadR64(R_R11, R_R10, sx.OFF_RT_GC_NEXT_ID);
    cb.storeR64(R_RAX, sx.OFF_OBJ_ID, R_R11);
    cb.aluR64Imm(0, R_R11, 1);
    cb.storeR64(R_R10, sx.OFF_RT_GC_NEXT_ID, R_R11);
    if (type_id != 0) {
        cb.movImm32z(R_R10, type_id);
        cb.storeR64(R_RAX, sx.OFF_OBJ_TYPE_ID, R_R10);
    }
    comptime { if (@intFromEnum(gc_mod.Generation.young) != 0 or @intFromEnum(gc_mod.MarkColor.white) != 0 or @intFromEnum(gc_mod.AllocMode.nursery) != 0) @compileError("Expected zeroed nursery defaults"); }
    cb.storeImm8(R_RAX, sx.OFF_OBJ_KIND, @intFromEnum(obj_kind));
    if (scalars_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size));
        cb.storeR64(R_RAX, sx.OFF_OBJ_SCALARS_PTR, R_R10);
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_SCALARS_LEN, @intCast(scalars_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_SCALARS_PTR, 8);
    }
    if (edges_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size + scalars_bytes));
        cb.storeR64(R_RAX, sx.OFF_OBJ_EDGES_PTR, R_R10);
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_EDGES_LEN, @intCast(edges_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_EDGES_PTR, 8);
    }
    if (bytes_cap > 0) {
        cb.leaR64(R_R10, R_RAX, @intCast(hdr_size + scalars_bytes + edges_bytes));
        cb.storeR64(R_RAX, sx.OFF_OBJ_BYTES_PTR, R_R10);
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_BYTES_LEN, @intCast(bytes_cap));
    } else {
        cb.storeImm32_64(R_RAX, sx.OFF_OBJ_BYTES_PTR, 8);
    }
    if (aux_u32 != 0) cb.storeImm32_32(R_RAX, sx.OFF_OBJ_AUX_U32, aux_u32);
    if (aux_u64 != 0) cb.storeImm32_64(R_RAX, sx.OFF_OBJ_AUX_U64, @intCast(aux_u64));
    cb.storeImm32_64(R_RAX, sx.OFF_OBJ_APPROX_BYTES, @intCast(layout_total));
    cb.storeR64(R_FS, sx.OFF_FS_NURSERY_CUR, R_R9);
    cb.loadR64(R_R9, R_FS, sx.OFF_FS_YOUNG_PTR);
    cb.loadR64(R_R10, R_FS, sx.OFF_FS_YOUNG_LEN);
    cb.storeIdxR64(R_R9, R_R10, R_RAX);
    cb.aluR64Imm(0, R_R10, 1);
    cb.storeR64(R_FS, sx.OFF_FS_YOUNG_LEN, R_R10);
    cb.loadR32(R_R10, R_FS, sx.OFF_FS_FAST_ALLOC_COUNT);
    cb.aluR32Imm(0, R_R10, 1);
    cb.storeR32(R_FS, sx.OFF_FS_FAST_ALLOC_COUNT, R_R10);
    const ok_done = cb.jmpRel32();

    cb.patchRel32Here(need_refill);
    emitNurseryRefillCall(cb, fn_idx, layout_total);
    cb.b(0x84); cb.b(0xC0); // test %al, %al
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    const back = cb.jmpRel32();
    const rel: i64 = @as(i64, @intCast(retry_lbl)) - (@as(i64, back) + 4);
    std.mem.writeInt(i32, cb.buf[back..][0..4], @intCast(rel), .little);
    cb.patchRel32Here(ok_done);
}

pub fn emitGcObjNurseryBump(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    obj_kind: gc_mod.ObjectKind,
    type_id: u32,
    scalars_cap: usize,
    edges_cap: usize,
    bytes_cap: usize,
    aux_u64: u32,
    dst_reg: u16,
    dst_tag: ValTag,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    try emitGcObjNurseryBumpCore(cb, alloc, fn_idx, obj_kind, type_id, scalars_cap, edges_cap, bytes_cap, 0, aux_u64, pc, bs, bc_cost);
    cb.storeR64(R_VALS, @as(i32, dst_reg) * 8, R_RAX);
    cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(dst_tag));
}

pub fn emitArrayNewInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    arg_base: u16,
    elem_count: u16,
    kind_i32: i32,
    dst_reg: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !bool {
    if (func.predecoded.is_pure_scalar_frame or !func.predecoded.may_hold_ref.isSet(dst_reg) or kind_i32 < 0 or kind_i32 > 12 or elem_count > 16) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
        return true;
    }
    const k: u32 = @intCast(kind_i32);
    const hdr_size: usize = comptime std.mem.alignForward(usize, @sizeOf(gc_mod.GcObject), 8);
    if (elem_count == 0) {
        const sc: usize = if (k == 0) 8 else 0;
        const ec: usize = if (k == 12) 10 else if (k == 0) 4 else 0;
        const bc_cap: usize = if (k >= 1 and k <= 8) 16 else if (k >= 9 and k <= 11) 32 else 0;
        try emitGcObjNurseryBump(cb, alloc, fn_idx, .array_backing, 0, sc, ec, bc_cap, k, dst_reg, .array, pc, bs, bc_cost);
        return false;
    }
    // Inline non-empty array literals (`1 <= elem_count <= 16`) for common packed kinds (`12, 6, 7, 8, 11, 3, 1`).
    switch (k) {
        12 => {
            // Validate ALL args BEFORE bumping nursery so bail is side-effect free!
            for (0..elem_count) |i| {
                const r = arg_base + @as(u16, @intCast(i));
                cb.loadU8z(R_RAX, R_TAGS, @intCast(r));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
                const ok_n = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref));
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.cmpMem64Imm32(R_VALS, @as(i32, r) * 8, 0);
                try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
                cb.patchRel32Here(ok_n);
            }
            const ec: usize = @max(@as(usize, elem_count), 10);
            try emitGcObjNurseryBumpCore(cb, alloc, fn_idx, .array_backing, 0, 0, ec, 0, elem_count, 12, pc, bs, bc_cost);
            for (0..elem_count) |i| {
                const r = arg_base + @as(u16, @intCast(i));
                cb.loadU8z(R_R9, R_TAGS, @intCast(r));
                cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.@"null"));
                const is_n = cb.jccRel32(CC_E);
                cb.loadR64(R_R10, R_VALS, @as(i32, r) * 8);
                cb.storeR64(R_RAX, @intCast(hdr_size + i * 8), R_R10);
                cb.patchRel32Here(is_n);
            }
            cb.storeR64(R_VALS, @as(i32, dst_reg) * 8, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.array));
            return false;
        },
        1, 3, 6, 7, 8, 11 => {
            const min_cap: usize = if (k == 1 or k == 3) 16 else 4;
            const stride: usize = if (k == 1 or k == 3) 1 else if (k == 11) 8 else 4;
            const want_tag: ValTag = switch (k) {
                3 => .bool,
                6 => .i32,
                7, 1 => .u32,
                8 => .f32,
                else => .f64,
            };
            for (0..elem_count) |i| {
                const r = arg_base + @as(u16, @intCast(i));
                if (k == 1) {
                    cb.loadU8z(R_RAX, R_TAGS, @intCast(r));
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
                    const ok_u = cb.jccRel32(CC_E);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                    cb.patchRel32Here(ok_u);
                } else {
                    cb.cmpMem8Imm8(R_TAGS, @intCast(r), @intFromEnum(want_tag));
                    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                }
            }
            const cap_bytes: usize = @max(@as(usize, elem_count), min_cap) * stride;
            try emitGcObjNurseryBumpCore(cb, alloc, fn_idx, .array_backing, 0, 0, 0, cap_bytes, elem_count, k, pc, bs, bc_cost);
            for (0..elem_count) |i| {
                const r = arg_base + @as(u16, @intCast(i));
                const disp: i32 = @intCast(hdr_size + i * stride);
                switch (k) {
                    1 => {
                        cb.loadR32(R_R10, R_VALS, @as(i32, r) * 8);
                        cb.storeU8(R_RAX, disp, R_R10);
                    },
                    3 => {
                        cb.loadR64(R_R10, R_VALS, @as(i32, r) * 8);
                        cb.testR64R64(R_R10, R_R10);
                        cb.setccR8(0x95, R_R10);
                        cb.storeU8(R_RAX, disp, R_R10);
                    },
                    6, 7 => {
                        cb.loadR32(R_R10, R_VALS, @as(i32, r) * 8);
                        cb.storeR32(R_RAX, disp, R_R10);
                    },
                    8 => {
                        cb.sseSsMem(0x10, 0, R_VALS, @as(i32, r) * 8);
                        cb.ucomissRR(0, 0);
                        const ok_f = cb.jccRel32(0x8B); // jnp
                        cb.movImm32z(R_R10, types.CANON_NAN_F32);
                        const d_f = cb.jmpRel32();
                        cb.patchRel32Here(ok_f);
                        cb.loadR32(R_R10, R_VALS, @as(i32, r) * 8);
                        cb.patchRel32Here(d_f);
                        cb.storeR32(R_RAX, disp, R_R10);
                    },
                    else => {
                        cb.sseSdMem(0x10, 0, R_VALS, @as(i32, r) * 8);
                        cb.ucomisdRR(0, 0);
                        const ok_d = cb.jccRel32(0x8B); // jnp
                        cb.movImm64(R_R10, types.CANON_NAN_F64);
                        const d_d = cb.jmpRel32();
                        cb.patchRel32Here(ok_d);
                        cb.loadR64(R_R10, R_VALS, @as(i32, r) * 8);
                        cb.patchRel32Here(d_d);
                        cb.storeR64(R_RAX, disp, R_R10);
                    },
                }
            }
            cb.storeR64(R_VALS, @as(i32, dst_reg) * 8, R_RAX);
            cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.array));
            return false;
        },
        else => {
            try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
            return true;
        },
    }
}

pub fn emitNewObjInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    s16: predecode.PredecodedInst,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !bool {
    const fc: usize = @max(@as(usize, s16.a) + @as(usize, s16.b), 1);
    if (fc <= 16 and !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(s16.dst)) {
        const tid: u32 = @bitCast(s16.imm32);
        const obj_kind: gc_mod.ObjectKind = if (s16.extra == regtypes.NEW_OBJ_EXTRA_VALUE_BOX)
            .value_box
        else if (s16.extra == regtypes.NEW_OBJ_EXTRA_CLASS)
            .class_instance
        else if (mod.findTypeEntry(tid)) |te|
            (if (te.kind == .value or te.kind == .struct_lit or te.kind == .tuple) .value_box else .class_instance)
        else
            .class_instance;
        try emitGcObjNurseryBump(cb, alloc, fn_idx, obj_kind, tid, 1 + 2 * fc, fc, 0, 0, s16.dst, .ref, pc, bs, bc_cost);
        return false;
    }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    return true;
}

pub inline fn recordGcObjCache(bcache: *BlockCache, obj_reg: u8, need_sl: u32) bool {
    const prev = bcache.obj_tid_shape[obj_reg];
    if ((prev & BCACHE_GCOBJ_BIT) != 0 and (prev & 0xFFFF) >= need_sl) return true;
    const best_sl = if ((prev & BCACHE_GCOBJ_BIT) != 0) @max(prev & 0xFFFF, need_sl) else need_sl;
    bcache.obj_tid_shape[obj_reg] = BCACHE_GCOBJ_BIT | best_sl;
    bcache.has_any = true;
    return false;
}

fn emitGcObjHdrGuard(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    obj_reg: u8,
    need_sl: u32,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    miss_slot: IslandSlot,
    bcache: ?*BlockCache,
    already_non_compact: bool,
) !bool {
    const cached = if (bcache) |bc_p| recordGcObjCache(bc_p, obj_reg, need_sl) else false;
    if (!cached) {
        if (!already_non_compact) {
            cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
            try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, miss_slot);
        }
        comptime {
            if (sx.OFF_OBJ_DETACHED <= sx.OFF_OBJ_KIND or sx.OFF_OBJ_DETACHED - sx.OFF_OBJ_KIND > 7) @compileError("detached_mask must share qword with kind");
        }
        const hdr_mask: u64 = 0xFF | (@as(u64, gc_mod.DETACHED_SCALARS) << @intCast((sx.OFF_OBJ_DETACHED - sx.OFF_OBJ_KIND) * 8));
        cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_KIND); cb.movImm64(R_R11, hdr_mask); cb.andR64R64(R_RAX, R_R11);
        cb.aluR64Imm(7, R_RAX, @intFromEnum(gc_mod.ObjectKind.class_instance));
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, miss_slot);
        cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_SCALARS_LEN, need_sl);
        try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, miss_slot);
    }
    return cached;
}

/// Inline scalar-only GcObject field load into `R_RAX` (i32) or `xmm0` (f64) — zero leaf thunk overhead!
inline fn jccRel8(cb: *StencilCodeBuf, cc_low: u8) u32 {
    cb.b(0x70 | (cc_low & 0x0F));
    const off: u32 = @intCast(cb.pos);
    cb.b(0);
    return off;
}
inline fn jmpRel8(cb: *StencilCodeBuf) u32 {
    cb.b(0xEB);
    const off: u32 = @intCast(cb.pos);
    cb.b(0);
    return off;
}
inline fn patchRel8Here(cb: *StencilCodeBuf, off: u32) void {
    if (cb.overflow or off >= cb.buf.len) return;
    const rel: isize = @as(isize, @intCast(cb.pos)) - @as(isize, @intCast(off + 1));
    std.debug.assert(rel >= -128 and rel <= 127);
    cb.buf[off] = @bitCast(@as(i8, @intCast(rel)));
}
inline fn cmpMem64Imm(cb: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
    if (imm <= 127) {
        cb.rexOpt(1, 0, 0, base, true);
        cb.b(0x83);
        cb.modrmDisp(7, base, disp);
        cb.b(@intCast(imm));
    } else {
        cb.cmpMem64Imm32(base, disp, @bitCast(imm));
    }
}

pub fn emitGcObjFieldGetScalar(cb: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, fidx: usize, want_tag: ValTag, pc: usize, bs: u16, bc_cost: u16, bcache: ?*BlockCache, already_non_compact: bool) !void {
    _ = try emitGcObjHdrGuard(cb, alloc, obj_reg, @intCast(2 * fidx + 3), pc, bs, bc_cost, .dispatch_bridge, bcache, already_non_compact);
    cb.cmpMem8Imm8(R_R10, @intCast(120 + fidx * 16), @intFromEnum(want_tag));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    const val_disp: i32 = @intCast(128 + fidx * 16);
    if (want_tag == .f64) cb.sseSdMem(0x10, 0, R_R10, val_disp) else cb.loadR32(R_RAX, R_R10, val_disp);
}

/// Single-pass in-place GcObject i32 field read-modify-write (`obj.fidx op= rhs`) — zero leaf thunk calls!
pub fn emitGcObjFieldIncI32(cb: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, fidx: usize, ak: super_mod.ArithKind, has_imm: bool, rhs_b: u16, pc: usize, bs: u16, bc_cost: u16, bcache: ?*BlockCache, already_non_compact: bool) !void {
    _ = try emitGcObjHdrGuard(cb, alloc, obj_reg, @intCast(2 * fidx + 3), pc, bs, bc_cost, .dispatch_bridge, bcache, already_non_compact);
    cb.cmpMem8Imm8(R_R10, @intCast(120 + fidx * 16), @intFromEnum(ValTag.i32));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const no_edge = jccRel8(cb, CC_B);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.cmpMem64Imm32(R_R11, @intCast(fidx * 8), 0);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    patchRel8Here(cb, no_edge);
    const val_disp: i32 = @intCast(128 + fidx * 16);
    cb.loadR32(R_RAX, R_R10, val_disp);
    if (has_imm) {
        const oimm: i32 = @as(i16, @bitCast(rhs_b));
        if (ak == .add_i32) cb.aluR32Imm(0, R_RAX, oimm) else if (ak == .sub_i32) cb.aluR32Imm(5, R_RAX, oimm) else cb.imulR32Imm(R_RAX, oimm);
    } else {
        if (ak == .add_i32) cb.aluR32Mem(0x03, R_RAX, R_VALS, @as(i32, rhs_b) * 8) else if (ak == .sub_i32) cb.aluR32Mem(0x2B, R_RAX, R_VALS, @as(i32, rhs_b) * 8) else cb.imulR32Mem(R_RAX, R_VALS, @as(i32, rhs_b) * 8);
    }
    cb.storeR64(R_R10, val_disp, R_RAX);
}

pub fn emitGcObjFieldGet(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    obj_reg: u8,
    dst_reg: u8,
    fidx: usize,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    bcache: ?*BlockCache,
    already_non_compact: bool,
) !void {
    const ddst: i32 = @as(i32, dst_reg) * 8;
    const can_ref = !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(dst_reg);
    const need_sl: u32 = @intCast(2 * fidx + 3);
    const tag_disp: i32 = @intCast(120 + fidx * 16);
    const val_disp: i32 = @intCast(128 + fidx * 16);
    const edge_disp: i32 = @intCast(fidx * 8);
    _ = try emitGcObjHdrGuard(cb, alloc, obj_reg, need_sl, pc, bs, bc_cost, .field_get_miss, bcache, already_non_compact);
    cb.loadU8z(R_RAX, R_R10, tag_disp);
    if (!can_ref) {
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64)); const nr_hi = jccRel8(cb, CC_A);
        cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX);
        const done_fsc = jmpRel8(cb);
        patchRel8Here(cb, nr_hi);
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .field_get_miss);
        cb.aluR32Imm(7, R_RAX, 23); const bad_tag2 = jccRel8(cb, CC_A);
        cb.aluR32Imm(7, R_RAX, 15); const not_ref1 = jccRel8(cb, CC_A);
        cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_get_miss);
        patchRel8Here(cb, not_ref1);
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_get_miss);
        cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX);
        const done_sc2 = jmpRel8(cb);
        patchRel8Here(cb, bad_tag2);
        cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"undefined"));
        patchRel8Here(cb, done_fsc); patchRel8Here(cb, done_sc2);
        return;
    }
    // Check `.ref` first with zero taken branches on object link/field chains!
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); const not_ref_fast = jccRel8(cb, CC_NE);
    const ref_load_off: u32 = @intCast(cb.pos);
    cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const no_edge = jccRel8(cb, CC_B);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadR64(R_R11, R_R11, edge_disp); cb.testR64R64(R_R11, R_R11);
    const null_edge = jccRel8(cb, CC_E);
    cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX);
    const done_ref = cb.jmpRel32();
    patchRel8Here(cb, no_edge); patchRel8Here(cb, null_edge);
    cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"null"));
    const done_null = jmpRel8(cb);
    patchRel8Here(cb, not_ref_fast);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64)); const hi_tag = jccRel8(cb, CC_A);
    cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX);
    const done_fast_sc = jmpRel8(cb);
    patchRel8Here(cb, hi_tag);
    cb.aluR32Imm(7, R_RAX, 23); const bad_tag = jccRel8(cb, CC_A);
    cb.aluR32Imm(7, R_RAX, 15); const not_ref_hi = jccRel8(cb, CC_A);
    cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX); const ref_slow_hit = jccRel8(cb, CC_B);
    patchRel8Here(cb, not_ref_hi);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_get_miss);
    cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, ddst, R_R11); cb.storeU8(R_TAGS, @intCast(dst_reg), R_RAX);
    const done_sc = jmpRel8(cb);
    if (!cb.overflow and ref_slow_hit < cb.buf.len) {
        const rel: isize = @as(isize, @intCast(ref_load_off)) - @as(isize, @intCast(ref_slow_hit + 1));
        std.debug.assert(rel >= -128 and rel <= 127);
        cb.buf[ref_slow_hit] = @bitCast(@as(i8, @intCast(rel)));
    }
    patchRel8Here(cb, bad_tag);
    cb.storeImm32_64(R_VALS, ddst, 0); cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"undefined"));
    cb.patchRel32Here(done_ref); patchRel8Here(cb, done_null); patchRel8Here(cb, done_fast_sc); patchRel8Here(cb, done_sc);
}

pub fn emitGcObjFieldSet(
    cb: *StencilCodeBuf, alloc: std.mem.Allocator, func: *const bc.VerifiedFunction,
    obj_reg: u8, dst_reg: u8, fidx: usize, pc: usize, bs: u16, bc_cost: u16,
    bcache: ?*BlockCache, already_non_compact: bool,
) !void {
    const ddst: i32 = @as(i32, dst_reg) * 8;
    const need_sl: u32 = @intCast(2 * fidx + 3);
    const tag_disp: i32 = @intCast(120 + fidx * 16);
    const val_disp: i32 = @intCast(128 + fidx * 16);
    const edge_disp: i32 = @intCast(fidx * 8);
    const static_sc_tag: ?ValTag = if (dst_reg >= func.param_count and dst_reg < func.predecoded.entry_tags.len and func.predecoded.is_static_scalar.isSet(dst_reg))
        switch (func.predecoded.entry_tags[dst_reg]) { .bool, .i32, .u32, .f32, .f64 => func.predecoded.entry_tags[dst_reg], else => null }
    else null;
    const can_ref = !func.predecoded.is_pure_scalar_frame and func.predecoded.may_hold_ref.isSet(dst_reg);
    _ = try emitGcObjHdrGuard(cb, alloc, obj_reg, need_sl, pc, bs, bc_cost, .field_set_miss, bcache, already_non_compact);
    if (static_sc_tag) |st| {
        cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const no_e = jccRel8(cb, CC_B);
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.cmpMem64Imm32(R_R11, edge_disp, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
        patchRel8Here(cb, no_e);
        cb.storeImm32_64(R_R10, tag_disp, @intFromEnum(st)); cb.loadR64(R_R11, R_VALS, ddst); cb.storeR64(R_R10, val_disp, R_R11);
        return;
    }
    cb.loadU8z(R_RAX, R_TAGS, @intCast(dst_reg));
    if (!can_ref) {
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null")); const not_null = jccRel8(cb, CC_NE);
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
        cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const null_no_edge = jccRel8(cb, CC_B);
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeImm32_64(R_R11, edge_disp, 0);
        patchRel8Here(cb, null_no_edge);
        cb.storeImm32_64(R_R10, tag_disp, @intFromEnum(ValTag.@"null")); cb.storeImm32_64(R_R10, val_disp, 0);
        const done_null = jmpRel8(cb);
        patchRel8Here(cb, not_null);
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64)); const sc_f = jccRel8(cb, CC_BE);
        cb.aluR32Imm(7, R_RAX, 15); const sc_h = jccRel8(cb, CC_A);
        cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_set_miss);
        patchRel8Here(cb, sc_h);
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_set_miss);
        patchRel8Here(cb, sc_f);
        cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const sc_ne = jccRel8(cb, CC_B);
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.cmpMem64Imm32(R_R11, edge_disp, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
        patchRel8Here(cb, sc_ne);
        cb.storeR64(R_R10, tag_disp, R_RAX); cb.loadR64(R_R11, R_VALS, ddst); cb.storeR64(R_R10, val_disp, R_R11);
        patchRel8Here(cb, done_null);
        return;
    }
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); const not_ref = cb.jccRel32(CC_NE);
    const ref_load_off: usize = cb.pos;
    cb.loadR64(R_R11, R_VALS, ddst);
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); const call_th1 = jccRel8(cb, CC_NE);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); const parent_ok = jccRel8(cb, CC_E);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_IN_REM_SET, 0); const call_th2 = jccRel8(cb, CC_E);
    patchRel8Here(cb, parent_ok);
    cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .field_set_miss);
    cb.testR64R64(R_R11, R_R11); const ref_is_null = jccRel8(cb, CC_E);
    cb.cmpMem32Imm32(R_R11, sx.OFF_OBJ_ID + 4, 0x8000_0000); const call_th3 = jccRel8(cb, CC_AE);
    cb.storeR64(R_R10, tag_disp, R_RAX); cb.loadR64(R_RAX, R_R11, sx.OFF_OBJ_ID); cb.storeR64(R_R10, val_disp, R_RAX);
    cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeR64(R_RAX, edge_disp, R_R11);
    const ref_inl_done = jmpRel8(cb);
    patchRel8Here(cb, ref_is_null);
    cb.storeR64(R_R10, tag_disp, R_RAX); cb.storeImm32_64(R_R10, val_disp, 0);
    cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeImm32_64(R_RAX, edge_disp, 0);
    const ref_null_done = jmpRel8(cb);
    patchRel8Here(cb, call_th1); patchRel8Here(cb, call_th2); patchRel8Here(cb, call_th3);
    cb.movR32R32(R_R11, R_RAX); cb.shlR64Imm8(R_R11, 16); if (fidx != 0) cb.aluR32Imm(1, R_R11, @intCast(fidx));
    cb.loadR64(R_RAX, R_VALS, ddst); cb.callRel32Off(cb.thunk_gcobj_field_set); cb.testR32R32(R_R11, R_R11);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
    patchRel8Here(cb, ref_inl_done); patchRel8Here(cb, ref_null_done);
    const done_ref = cb.jmpRel32();
    cb.patchRel32Here(not_ref);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null")); const not_null = jccRel8(cb, CC_NE);
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
    cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const null_no_edge = jccRel8(cb, CC_B);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeImm32_64(R_R11, edge_disp, 0);
    patchRel8Here(cb, null_no_edge);
    cb.storeImm32_64(R_R10, tag_disp, @intFromEnum(ValTag.@"null")); cb.storeImm32_64(R_R10, val_disp, 0);
    const done_null = jmpRel8(cb);
    patchRel8Here(cb, not_null);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64)); const sc_fast = jccRel8(cb, CC_BE);
    cb.aluR32Imm(7, R_RAX, 15); const sc1 = jccRel8(cb, CC_A);
    cb.movImm32z(R_R11, 0xC3E0); cb.btR32R32(R_R11, R_RAX);
    const ref_slow_hit = cb.jccRel32(CC_B);
    if (!cb.overflow and ref_slow_hit + 4 <= cb.buf.len) std.mem.writeInt(i32, cb.buf[ref_slow_hit..][0..4], @intCast(@as(isize, @intCast(ref_load_off)) - @as(isize, @intCast(ref_slow_hit + 4))), .little);
    patchRel8Here(cb, sc1);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f)); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .field_set_miss);
    patchRel8Here(cb, sc_fast);
    cmpMem64Imm(cb, R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const sc_no_edge = jccRel8(cb, CC_B);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.cmpMem64Imm32(R_R11, edge_disp, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .field_set_miss);
    patchRel8Here(cb, sc_no_edge);
    cb.storeR64(R_R10, tag_disp, R_RAX); cb.loadR64(R_R11, R_VALS, ddst); cb.storeR64(R_R10, val_disp, R_R11);
    cb.patchRel32Here(done_ref); patchRel8Here(cb, done_null);
}

pub fn emitArrayPushInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    arr_reg: u8,
    val_reg: u8,
    dst_reg: u8,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    bcache: *BlockCache,
) !void {
    const da: i32 = @as(i32, arr_reg) * 8;
    const db: i32 = @as(i32, val_reg) * 8;
    const ddst: i32 = @as(i32, dst_reg) * 8;
    const cached_ok = (bcache.obj_tid_shape[arr_reg] & BCACHE_ARRAY_BIT) != 0;
    if (cached_ok) {
        cb.loadR64(R_R10, R_VALS, da);
    } else {
        cb.cmpMem8Imm8(R_TAGS, @intCast(arr_reg), @intFromEnum(ValTag.array));
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        cb.loadR64(R_R10, R_VALS, da);
        cb.testR64R64(R_R10, R_R10);
        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
        cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32_2, 0);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        bcache.obj_tid_shape[arr_reg] = BCACHE_ARRAY_BIT;
        bcache.has_any = true;
    }
    // Check packed_ref (12) FIRST (hottest in awfy-storage/deltablue), then i32 (6), f64 (11), bool (3), u8 (1), u32 (7), f32 (8).
    cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64);
    cb.aluR64Imm(7, R_RAX, 12); const pk_pref = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 6); const pk_i32 = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 11); const pk_f64 = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 3); const pk_bool = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 1); const pk_u8 = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 7); const pk_u32 = cb.jccRel32(CC_E);
    cb.aluR64Imm(7, R_RAX, 8); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.canonF32EaxToMem(R_R11, R_R9); const pd_f32 = cb.jmpRel32();
    cb.patchRel32Here(pk_u32); cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.u32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxR32(R_R11, R_R9, R_RAX); const pd_u32 = cb.jmpRel32();
    cb.patchRel32Here(pk_u8); cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); const pu8_ok = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge); cb.patchRel32Here(pu8_ok);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxU8(R_R11, R_R9, R_RAX); const pd_u8 = cb.jmpRel32();
    cb.patchRel32Here(pk_bool); cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.bool)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR64(R_RAX, R_VALS, db); cb.testR64R64(R_RAX, R_RAX); cb.setccR8(0x95, R_RAX); cb.andR32Imm32(R_RAX, 1); cb.storeIdxU8(R_R11, R_R9, R_RAX); const pd_bool = cb.jmpRel32();
    cb.patchRel32Here(pk_f64); cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.f64)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 3); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR64(R_RAX, R_VALS, db); cb.canonF64RaxToMem(R_R11, R_R9); const pd_f64 = cb.jmpRel32();
    cb.patchRel32Here(pk_i32); cb.cmpMem8Imm8(R_TAGS, @intCast(val_reg), @intFromEnum(ValTag.i32)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.leaR64(R_R11, R_R9, 1); cb.shlR64Imm8(R_R11, 2); cb.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_BYTES_LEN); try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR); cb.loadR32(R_RAX, R_VALS, db); cb.storeIdxR32(R_R11, R_R9, R_RAX); const pd_i32 = cb.jmpRel32();
    cb.patchRel32Here(pk_pref); cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32); cb.cmpR64Mem(R_R9, R_R10, sx.OFF_OBJ_EDGES_LEN); try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadU8z(R_RAX, R_TAGS, @intCast(val_reg)); cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null")); const pref_null = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.ref)); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_RAX, R_VALS, db); cb.testR64R64(R_RAX, R_RAX); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young)); const pref_ok = cb.jccRel32(CC_E);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_IN_REM_SET, 0); try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    const pref_store = cb.jmpRel32(); cb.patchRel32Here(pref_null); cb.xorR32R32(R_RAX, R_RAX); cb.patchRel32Here(pref_ok); cb.patchRel32Here(pref_store);
    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.storeIdxR64(R_R11, R_R9, R_RAX);
    cb.patchRel32Here(pd_f32); cb.patchRel32Here(pd_u32); cb.patchRel32Here(pd_u8); cb.patchRel32Here(pd_bool); cb.patchRel32Here(pd_f64); cb.patchRel32Here(pd_i32);
    cb.aluR32Imm(0, R_R9, 1);
    cb.storeR32(R_R10, sx.OFF_OBJ_AUX_U32, R_R9);
    cb.storeR64(R_VALS, ddst, R_R9);
    cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.u32));
}

pub fn emitArrayPopInline(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    arr_reg: u16,
    dst_reg: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    const da: i32 = @as(i32, arr_reg) * 8;
    const ddst: i32 = @as(i32, dst_reg) * 8;
    cb.cmpMem8Imm8(R_TAGS, @intCast(arr_reg), @intFromEnum(ValTag.array));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R10, R_VALS, da);
    cb.testR64R64(R_R10, R_R10);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32_2, 0);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_R9, R_R10, sx.OFF_OBJ_AUX_U32);
    cb.testR32R32(R_R9, R_R9);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.aluR32Imm(5, R_R9, 1);
    cb.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64);
    const spec = [_]struct { k: i32, w: u8, tag: ValTag }{
        .{ .k = 6, .w = 4, .tag = .i32 }, .{ .k = 11, .w = 8, .tag = .f64 },
        .{ .k = 3, .w = 1, .tag = .bool }, .{ .k = 1, .w = 1, .tag = .u32 },
        .{ .k = 7, .w = 4, .tag = .u32 }, .{ .k = 8, .w = 4, .tag = .f32 },
    };
    cb.aluR64Imm(7, R_RAX, 12);
    const pop_k12 = cb.jccRel32(CC_E);
    var k_jccs: [spec.len]u32 = undefined;
    inline for (spec, 0..) |s, si| {
        cb.aluR64Imm(7, R_RAX, s.k);
        k_jccs[si] = cb.jccRel32(CC_E);
    }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    var done_jccs: [spec.len]u32 = undefined;
    inline for (spec, 0..) |s, si| {
        cb.patchRel32Here(k_jccs[si]);
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_BYTES_PTR);
        if (s.w == 1) { cb.loadIdxU8z(R_RAX, R_R11, R_R9); } else if (s.w == 4) { cb.loadIdxR32(R_RAX, R_R11, R_R9); } else { cb.loadIdxR64(R_RAX, R_R11, R_R9); }
        if (s.tag == .bool) { cb.testR32R32(R_RAX, R_RAX); cb.setccR8(0x95, R_RAX); }
        cb.storeR64(R_VALS, ddst, R_RAX);
        cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(s.tag));
        cb.xorR32R32(R_RAX, R_RAX);
        if (s.w == 1) { cb.storeIdxU8(R_R11, R_R9, R_RAX); } else if (s.w == 4) { cb.storeIdxR32(R_R11, R_R9, R_RAX); } else { cb.storeIdxR64(R_R11, R_R9, R_RAX); }
        done_jccs[si] = cb.jmpRel32();
    }
    cb.patchRel32Here(pop_k12);
    if (func.predecoded.is_pure_scalar_frame or !func.predecoded.may_hold_ref.isSet(dst_reg)) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
    } else {
        cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR);
        cb.loadIdxR64(R_RAX, R_R11, R_R9);
        cb.testR64R64(R_RAX, R_RAX);
        const pop_null = cb.jccRel32(CC_E);
        if (!cb.in_ras) {
            cb.cmpMem8Imm8(R_FS, sx.OFF_FS_CUR_PURE, 0);
            try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        }
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
        cb.storeR64(R_VALS, ddst, R_RAX);
        cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.ref));
        cb.xorR32R32(R_RAX, R_RAX);
        cb.storeIdxR64(R_R11, R_R9, R_RAX);
        const pop_nonnull_done = cb.jmpRel32();
        cb.patchRel32Here(pop_null);
        cb.storeR64(R_VALS, ddst, R_RAX);
        cb.storeImm8(R_TAGS, @intCast(dst_reg), @intFromEnum(ValTag.@"null"));
        cb.patchRel32Here(pop_nonnull_done);
    }
    for (done_jccs) |dj| cb.patchRel32Here(dj);
    cb.storeR32(R_R10, sx.OFF_OBJ_AUX_U32, R_R9);
}

pub fn emitArrayLen(cb: *StencilCodeBuf, alloc: std.mem.Allocator, ins: Inst8, pc: usize, bs: u16, bc_cost: u16) !void {
    const da: i32 = @as(i32, ins.a) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
    cb.cmpMem8Imm8(R_TAGS, @intCast(ins.a), @intFromEnum(ValTag.array));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R10, R_VALS, da);
    cb.testR64R64(R_R10, R_R10);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_RAX, R_R10, sx.OFF_OBJ_AUX_U32);
    cb.storeR64(R_VALS, ddst, R_RAX);
    cb.storeImm8(R_TAGS, @intCast(ins.dst), @intFromEnum(ValTag.u32));
}

pub fn emitScratchGetSs(cb: *StencilCodeBuf, alloc: std.mem.Allocator, ins: Inst8, pc: usize, bs: u16, bc_cost: u16) !void {
    const db: i32 = @as(i32, ins.b) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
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
    cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8); const is_u8 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32); const is_4b_a = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32); const is_4b_b = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32); const is_4b_c = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64); const is_8b_a = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I64); const is_8b_b = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U64); const is_8b_c = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL); try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
    cb.loadIdxU8z(R_R9, R_R10, R_R9); cb.xorR32R32(R_RAX, R_RAX); cb.testR32R32(R_R9, R_R9); cb.setccR8(0x95, R_RAX); cb.storeR64(R_VALS, ddst, R_RAX); const end_bool = cb.jmpRel32();
    cb.patchRel32Here(is_u8); cb.loadIdxU8z(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX); const end_u8 = cb.jmpRel32();
    cb.patchRel32Here(is_8b_a); cb.patchRel32Here(is_8b_b); cb.patchRel32Here(is_8b_c); cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX); const end_8b = cb.jmpRel32();
    cb.patchRel32Here(is_4b_a); cb.patchRel32Here(is_4b_b); cb.patchRel32Here(is_4b_c); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, ddst, R_RAX);
    cb.patchRel32Here(end_bool); cb.patchRel32Here(end_u8); cb.patchRel32Here(end_8b);
}

pub fn emitScratchSetSs(cb: *StencilCodeBuf, alloc: std.mem.Allocator, ins: Inst8, pc: usize, bs: u16, bc_cost: u16) !void {
    const db: i32 = @as(i32, ins.b) * 8;
    const ddst: i32 = @as(i32, ins.dst) * 8;
    try cb.emitScratchLookup(alloc, ins.a, pc, bs, bc_cost);
    cb.cmpMem8Imm8(R_R10, sx.OFF_SCE_VIEW_MUT, 0);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
    cb.loadR32(R_R9, R_VALS, db);
    cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
    const vt_b: u8 = @intCast(ins.imm32);
    if (vt_b == @intFromEnum(ValTag.i32) or vt_b == @intFromEnum(ValTag.u32)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k1a = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k4a = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k4b = cb.jccRel32(CC_E);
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
        return;
    } else if (vt_b == @intFromEnum(ValTag.f32)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.loadR32(R_RAX, R_VALS, ddst);
        cb.canonF32EaxToMem(R_R10, R_R9);
        return;
    } else if (vt_b == @intFromEnum(ValTag.f64)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.loadR64(R_RAX, R_VALS, ddst);
        cb.canonF64RaxToMem(R_R10, R_R9);
        return;
    } else if (vt_b == @intFromEnum(ValTag.bool)) {
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.loadR64(R_R11, R_VALS, ddst);
        cb.xorR32R32(R_RAX, R_RAX);
        cb.testR64R64(R_R11, R_R11);
        cb.setccR8(0x95, R_RAX);
        cb.storeIdxU8(R_R10, R_R9, R_RAX);
        return;
    }
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
}

pub fn emitScratchSpanGet(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    pc: usize,
    bs: u16,
    bc_cost: u16,
    bcache: *BlockCache,
) !bool {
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
    cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
    const sdst: i32 = @as(i32, s16.dst) * 8;
    // Fast order: U8 (queens!) -> I32 -> U32 -> F64 -> F32 -> I8 -> BOOL
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8); const k_u8 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32); const k_i32 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32); const k_u32 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64); const k_f64 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32); const k_f32 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8); const k_i8 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_BOOL); const k_bool = cb.jccRel32(CC_E);
    try cb.emitColdJmp(alloc, pc, bs, bc_cost, .cold_pure);
    cb.patchRel32Here(k_bool); cb.loadIdxU8z(R_R9, R_R10, R_R9); cb.xorR32R32(R_RAX, R_RAX); cb.testR32R32(R_R9, R_R9); cb.setccR8(0x95, R_RAX); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.bool)); const ke_bool = cb.jmpRel32();
    cb.patchRel32Here(k_i8); cb.loadIdxI8Scale(R_RAX, R_R10, R_R9, 0); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); const ke_i8 = cb.jmpRel32();
    cb.patchRel32Here(k_u8); cb.loadIdxU8z(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); const ke_u8 = cb.jmpRel32();
    cb.patchRel32Here(k_f64); cb.loadIdxR64(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64)); const ke_f64 = cb.jmpRel32();
    cb.patchRel32Here(k_i32); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.i32)); const ke_i32 = cb.jmpRel32();
    cb.patchRel32Here(k_u32); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.u32)); const ke_u32 = cb.jmpRel32();
    cb.patchRel32Here(k_f32); cb.loadIdxR32(R_RAX, R_R10, R_R9); cb.storeR64(R_VALS, sdst, R_RAX);
    if (!static_dst) cb.storeImm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
    cb.patchRel32Here(ke_bool); cb.patchRel32Here(ke_i8); cb.patchRel32Here(ke_u8); cb.patchRel32Here(ke_f64); cb.patchRel32Here(ke_i32); cb.patchRel32Here(ke_u32);
    if (s16.a < 256 and s16.dst < 256 and s16.a != s16.dst) {
        bcache.obj_tid_shape[s16.a] = BCACHE_SCRATCH_BIT;
        bcache.has_any = true;
    }
    return false;
}

pub fn emitScratchSpanSet(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    func: *const bc.VerifiedFunction,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !bool {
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
        cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
        try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
        cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC8); // movd %eax, %xmm1
        cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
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
        cb.patchRel32Here(s1a); cb.patchRel32Here(s1b);
        cb.loadIdxU8z(R_RAX, R_R10, R_R9);
        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
        const sld1 = cb.jmpRel32();
        cb.patchRel32Here(s8a); cb.patchRel32Here(s8b); cb.patchRel32Here(s8c);
        cb.loadIdxR64(R_RAX, R_R10, R_R9);
        cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
        const sld8 = cb.jmpRel32();
        cb.patchRel32Here(s4a); cb.patchRel32Here(s4b); cb.patchRel32Here(s4c);
        cb.loadIdxR32(R_RAX, R_R10, R_R9);
        cb.b(0x66); cb.b(0x0F); cb.b(0x6E); cb.b(0xC0);
        cb.patchRel32Here(sld1); cb.patchRel32Here(sld8);
        try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
        cb.cmpMem8Imm8(R_R10, sx.OFF_SCE_VIEW_MUT, 0);
        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
        cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.b));
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const odi = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.patchRel32Here(odi);
        cb.loadR32(R_R9, R_VALS, @as(i32, s16.b) * 8);
        cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
        try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
        cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
        cb.b(0x66); cb.b(0x41); cb.b(0x0F); cb.b(0x7E); cb.b(0xCB); // movd %xmm1, %r11d
        cb.cmpR32R32(R_RAX, R_R11);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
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
        cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
        cb.storeIdxU8(R_R10, R_R9, R_RAX);
        const dce1 = cb.jmpRel32();
        cb.patchRel32Here(d8a); cb.patchRel32Here(d8b); cb.patchRel32Here(d8c);
        cb.b(0x66); cb.b(0x48); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
        cb.storeIdxR64(R_R10, R_R9, R_RAX);
        const dce8 = cb.jmpRel32();
        cb.patchRel32Here(d4a); cb.patchRel32Here(d4b); cb.patchRel32Here(d4c);
        cb.b(0x66); cb.b(0x0F); cb.b(0x7E); cb.b(0xC0);
        cb.storeIdxR32(R_R10, R_R9, R_RAX);
        cb.patchRel32Here(dce1); cb.patchRel32Here(dce8);
        return false;
    }
    try cb.emitScratchLookup(alloc, @intCast(s16.a), pc, bs, bc_cost);
    cb.cmpMem8Imm8(R_R10, sx.OFF_SCE_VIEW_MUT, 0);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .cold_pure);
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
    cb.cmpR32Mem(R_R9, R_R10, sx.OFF_SCE_VIEW_LEN);
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .cold_pure);
    cb.loadU8z(R_RAX, R_R10, sx.OFF_SCE_VIEW_KIND);
    cb.loadR64(R_R10, R_R10, sx.OFF_SCE_VIEW_PTR);
    if (is_imm) {
        // Fast order: U8 first (queens!), then I32/U32/I8.
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
        const k1a = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
        const k4a = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
        const k4b = cb.jccRel32(CC_E);
        cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
        try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
        cb.patchRel32Here(k1a);
        cb.movImm32z(R_RAX, @bitCast(s16.imm32));
        cb.storeIdxU8(R_R10, R_R9, R_RAX);
        const k_end = cb.jmpRel32();
        cb.patchRel32Here(k4a); cb.patchRel32Here(k4b);
        cb.movImm32z(R_RAX, @bitCast(s16.imm32));
        cb.storeIdxR32(R_R10, R_R9, R_RAX);
        cb.patchRel32Here(k_end);
        return false;
    }
    const sdst: i32 = @as(i32, s16.dst) * 8;
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U8);
    const k1a = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I32);
    const k4a = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_U32);
    const k4b = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F64);
    const k8f = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_F32);
    const k4f = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, values.SCRATCH_ELEM_I8);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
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
    cb.patchRel32Here(k4a); cb.patchRel32Here(k4b);
    cb.loadU8z(R_RAX, R_TAGS, @intCast(s16.dst));
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
    const ti4 = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
    cb.patchRel32Here(ti4);
    cb.loadR32(R_RAX, R_VALS, sdst);
    cb.storeIdxR32(R_R10, R_R9, R_RAX);
    const ke4 = cb.jmpRel32();
    cb.patchRel32Here(k4f);
    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f32));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
    cb.loadR32(R_RAX, R_VALS, sdst);
    cb.canonF32EaxToMem(R_R10, R_R9);
    const ke4f = cb.jmpRel32();
    cb.patchRel32Here(k8f);
    cb.cmpMem8Imm8(R_TAGS, @intCast(s16.dst), @intFromEnum(ValTag.f64));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .cold_pure);
    cb.loadR64(R_RAX, R_VALS, sdst);
    cb.canonF64RaxToMem(R_R10, R_R9);
    cb.patchRel32Here(ke1); cb.patchRel32Here(ke4); cb.patchRel32Here(ke4f);
    return false;
}

/// Bounded inliner for small acyclic read-only or single-receiver GcObject leaf methods
/// (e.g. `richards` `isTaskHoldingOrWaiting`/`isWaitingWithPacket`/`setRunning`/`setPacketPending`,
/// `deltablue` `Strength.*`/`Constraint.*`). Bails strictly BEFORE any write on any guard miss.
pub fn tryEmitInlineGcObjCallee(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    caller_fn_idx: u32,
    caller: *const bc.VerifiedFunction,
    target_idx: u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    caller_bc_cost: u16,
    bail_jmps: *std.ArrayList(u32),
) !bool {
    bail_jmps.clearRetainingCapacity();
    if (!cb.in_ras or cb.inline_depth >= 2 or target_idx == caller_fn_idx) return false;
    if (target_idx >= mod.functions.len) return false;
    const callee = &mod.functions[target_idx];
    if (!callee.predecoded.has_inst8 or callee.predecoded.vreg_stride != 0 or callee.predecoded.has_uninit_nonparam_scalars) return false;
    if (callee.handlers.len != 0 or callee.predecoded.fused_handlers.len != 0 or callee.reg_count > 64) return false;
    if (argc != callee.param_count or argc == 0) return false;
    if (cb.fn_returns_ref[target_idx] and dst != 0xFFFF and dst != NO_REG8 and
        (caller.predecoded.is_pure_scalar_frame or !caller.predecoded.call_ready_ref_mask.isSet(dst)))
    {
        return false;
    }
    const ops = callee.predecoded.inst8_stream;
    const blocks = callee.predecoded.fused_blocks;
    if (ops.len == 0 or ops.len > 28) return false;

    // Validate strict subset: acyclic CFG, only Op.field_get/Op.field_set(bool/i32/u32)/scalar/branch/ret!
    // For Op.field_set: require receiver == param 0, value is static bool/i32/u32 const or param, and NO branch before it.
    var max_fuel: [29]u16 = @splat(0);
    var max_cost: [29]u16 = @splat(0);
    var reachable: [29]bool = @splat(false);
    reachable[0] = true;
    max_cost[0] = blocks[0].phys_cost;
    var best_fuel: u16 = 0;
    var best_cost: u16 = 0;
    var saw_ret = false;
    var saw_gobj_op = false;
    var saw_field_get = false;
    var max_fidx_need: u32 = 0;
    var need_r0_write = false;
    var write_fidxs: [8]u16 = @splat(0);
    var write_fidx_cnt: u8 = 0;
    var any_branch = false;
    var unsafe_val_regs: u64 = 0;
    var is_lbl: [29]bool = @splat(false);

    for (ops, 0..) |ci, cpc| {
        var is_term = false;
        var tgt_opt: ?usize = null;
        var is_fuel = false;
        var is_ret = false;
        switch (ci.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => is_fuel = true,
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS, regtypes.OP_CONST_BOOL_SS,
            @intFromEnum(Op.const_i32), @intFromEnum(Op.const_u32), @intFromEnum(Op.const_bool),
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS, @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32),
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS,
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS,
            @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32),
            regtypes.OP_BOOL_NOT_SS, @intFromEnum(Op.bool_not),
            => {
                if (ci.dst == 0) return false;
                unsafe_val_regs &= ~(@as(u64, 1) << @intCast(ci.dst));
            },
            @intFromEnum(Op.const_undef), @intFromEnum(Op.const_null), regtypes.OP_MOV_SS, @intFromEnum(Op.mov),
            => {
                if (ci.dst == 0) return false;
                unsafe_val_regs |= (@as(u64, 1) << @intCast(ci.dst));
            },
            @intFromEnum(Op.field_get) => {
                if (ci.a != 0 or ci.dst == 0 or ci.b > 15 or need_r0_write) return false;
                saw_gobj_op = true; saw_field_get = true;
                unsafe_val_regs |= (@as(u64, 1) << @intCast(ci.dst));
                const need_sl: u32 = @intCast(2 * @as(usize, ci.b) + 3);
                if (need_sl > max_fidx_need) max_fidx_need = need_sl;
            },
            @intFromEnum(Op.field_set) => {
                if (any_branch or ci.a != 0 or ci.b > 15) return false;
                if (callee.predecoded.may_hold_ref.isSet(ci.dst)) return false;
                if ((unsafe_val_regs & (@as(u64, 1) << @intCast(ci.dst))) != 0) return false;
                saw_gobj_op = true; need_r0_write = true;
                const need_sl: u32 = @intCast(2 * @as(usize, ci.b) + 3);
                if (need_sl > max_fidx_need) max_fidx_need = need_sl;
                if (write_fidx_cnt >= 8) return false;
                write_fidxs[write_fidx_cnt] = ci.b; write_fidx_cnt += 1;
            },
            @intFromEnum(Op.br) => {
                if (need_r0_write or ci.imm32 < 0) return false;
                const t: usize = @intCast(ci.imm32);
                if (t <= cpc or t >= ops.len) return false;
                tgt_opt = t; is_term = true; any_branch = true; is_lbl[t] = true;
            },
            @intFromEnum(Op.cond_br) => {
                if (need_r0_write or ci.imm32 < 0) return false;
                const t: usize = @intCast(ci.imm32);
                if (t <= cpc or t >= ops.len) return false;
                tgt_opt = t; any_branch = true; is_lbl[t] = true;
            },
            @intFromEnum(Op.ret) => {
                saw_ret = true; is_ret = true; is_term = true;
            },
            else => return false,
        }
        if (reachable[cpc]) {
            const nf: u16 = max_fuel[cpc] + @as(u16, @intFromBool(is_fuel));
            if (is_ret) {
                if (nf > best_fuel) best_fuel = nf;
                if (max_cost[cpc] > best_cost) best_cost = max_cost[cpc];
            } else {
                if (tgt_opt) |t| {
                    reachable[t] = true;
                    const tc = max_cost[cpc] + blocks[t].phys_cost;
                    if (nf > max_fuel[t]) max_fuel[t] = nf;
                    if (tc > max_cost[t]) max_cost[t] = tc;
                }
                if (!is_term and cpc + 1 < ops.len) {
                    const np = cpc + 1;
                    const nc = max_cost[cpc] + (if (tgt_opt != null) blocks[np].phys_cost else 0);
                    reachable[np] = true;
                    if (nf > max_fuel[np]) max_fuel[np] = nf;
                    if (nc > max_cost[np]) max_cost[np] = nc;
                }
            }
        }
    }
    if (!saw_ret or !saw_gobj_op) return false;

    const caller_aligned: i32 = @intCast((@as(usize, caller.reg_count) + 1) & ~@as(usize, 1));
    const callee_aligned: i32 = @intCast((@as(usize, callee.reg_count) + 1) & ~@as(usize, 1));
    const base_reg: i32 = caller_aligned;
    const base_v: i32 = base_reg * 8;
    const snap_pos = cb.pos;

    // Pre-entry guards (zero mutations before ALL guards pass!)
    cb.loadR32(R_RAX, R_FS, sx.OFF_FS_RAS_DEPTH);
    cb.cmpR32Mem(R_RAX, R_FS, sx.OFF_FS_RAS_MAX_DEPTH);
    try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
    if (best_fuel > 0) {
        cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
        const sf = cb.jccRel32(CC_E);
        cb.movImm32z(R_RAX, @intCast(best_fuel));
        cb.cmpR64R64(R_FUEL, R_RAX);
        try bail_jmps.append(alloc, cb.jccRel32(CC_B));
        cb.patchRel32Here(sf);
    }
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
    cb.aluR64Imm(0, R_RAX, @as(i32, @intCast(caller_bc_cost)) + @as(i32, @intCast(best_cost)));
    cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
    try bail_jmps.append(alloc, cb.jccRel32(CC_A));
    if (cb.ras_step_shift == 0 or callee_aligned > (@as(i32, 1) << @intCast(cb.ras_step_shift))) {
        cb.leaR64(R_R10, R_VALS, caller_aligned * 8);
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_VM);
        cb.loadR64(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_LEN);
        cb.shlR64Imm8(R_RCX_TMP, 3);
        cb.addR64Mem(R_RCX_TMP, R_RAX, sx.OFF_VM_REG_SCALARS_PTR);
        cb.leaR64(R_RDX, R_R10, callee_aligned * 8);
        cb.cmpR64R64(R_RDX, R_RCX_TMP);
        try bail_jmps.append(alloc, cb.jccRel32(CC_A));
    }
    // Validate arg 0 is non-null non-compact `.class_instance`, `!DETACHED_SCALARS`, `scalars.len >= max_fidx_need`!
    cb.loadU8z(R_RAX, R_TAGS, @intCast(arg_base));
    cb.aluR32Imm(7, R_RAX, 15);
    try bail_jmps.append(alloc, cb.jccRel32(CC_A));
    cb.movImm32z(R_R9, 0xC3E0);
    cb.btR32R32(R_R9, R_RAX);
    try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
    cb.loadR64(R_R10, R_VALS, @as(i32, arg_base) * 8);
    cb.testR64R64(R_R10, R_R10);
    try bail_jmps.append(alloc, cb.jccRel32(CC_E));
    cb.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
    try bail_jmps.append(alloc, cb.jccRel32(CC_AE));
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.class_instance));
    try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
    cb.testMem8Imm8(R_R10, sx.OFF_OBJ_DETACHED, gc_mod.DETACHED_SCALARS);
    try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, @intCast(max_fidx_need));
    try bail_jmps.append(alloc, cb.jccRel32(CC_B));

    // Pre-check all arg refs fit callee mask (if non-pure caller).
    if (!caller.predecoded.is_pure_scalar_frame and argc > 1) {
        const c_pure = callee.predecoded.is_pure_scalar_frame;
        var k: u16 = 1;
        while (k < argc) : (k += 1) {
            const cr = arg_base + k;
            const caller_may_ref = cr >= 64 or caller.predecoded.call_ready_ref_mask.isSet(cr);
            const callee_accepts = !c_pure and k < 64 and callee.predecoded.call_ready_ref_mask.isSet(k);
            if (caller_may_ref and !callee_accepts) {
                cb.loadR64(R_RAX, R_VALS, @as(i32, cr) * 8);
                cb.testR64R64(R_RAX, R_RAX);
                const ok1 = cb.jccRel32(CC_E);
                cb.loadU8z(R_RAX, R_TAGS, @intCast(cr));
                cb.aluR32Imm(7, R_RAX, 15);
                const ok2 = cb.jccRel32(CC_A);
                cb.movImm32z(R_RCX_TMP, 0xC3E0);
                cb.btR32R32(R_RCX_TMP, R_RAX);
                try bail_jmps.append(alloc, cb.jccRel32(CC_B));
                cb.patchRel32Here(ok1);
                cb.patchRel32Here(ok2);
            }
        }
    }

    // For mutating callees, pre-verify every written field's edge slot is null (so scalar write never clears a live edge)!
    if (write_fidx_cnt > 0) {
        for (write_fidxs[0..write_fidx_cnt]) |wf| {
            cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(@as(usize, wf) + 1));
            const no_e = cb.jccRel32(CC_B);
            cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR);
            cb.cmpMem64Imm32(R_R11, @intCast(@as(usize, wf) * 8), 0);
            try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
            cb.patchRel32Here(no_e);
        }
    }

    // Copy args + seed entry tags; validate field_set value tags BEFORE mutating R_FUEL/phys_ops/object.
    var ak: u16 = 0;
    while (ak < argc) : (ak += 1) {
        const sr: i32 = @intCast(arg_base + ak); const dr: i32 = base_reg + ak;
        cb.loadR64(R_RAX, R_VALS, sr * 8); cb.storeR64(R_VALS, dr * 8, R_RAX);
        cb.loadU8z(R_RAX, R_TAGS, sr); cb.storeU8(R_TAGS, dr, R_RAX);
    }
    cb.emitSeedEntryTags(base_reg, argc, callee.reg_count, callee.predecoded.entry_tags);
    if (need_r0_write) {
        for (ops) |ci| {
            if (ci.op == @intFromEnum(Op.field_set)) {
                cb.loadU8z(R_RAX, R_TAGS, base_reg + @as(i32, ci.dst));
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.bool)); const ok_b = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32)); const ok_i = cb.jccRel32(CC_E);
                cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32)); try bail_jmps.append(alloc, cb.jccRel32(CC_NE));
                cb.patchRel32Here(ok_b); cb.patchRel32Here(ok_i);
            }
        }
    }
    // Preserve R_FUEL (R_R8) & phys_ops (R_RDX) so mid-body field_get bails never double-charge!
    if (saw_field_get) {
        cb.movR64R64(R_R8, R_FUEL);
        cb.loadR64(R_RDX, R_FS, sx.OFF_FS_PHYS_OPS);
    }
    if (caller_bc_cost != 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(caller_bc_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    }
    var pc_offs: [29]u32 = @splat(0);
    const LocalFix = struct { patch_off: u32, tgt_pc: u32 };
    var local_fixes: std.ArrayList(LocalFix) = .empty; defer local_fixes.deinit(alloc);
    var ret_jmps: std.ArrayList(u32) = .empty; defer ret_jmps.deinit(alloc);
    var mid_bails: std.ArrayList(u32) = .empty; defer mid_bails.deinit(alloc);
    var cur_blk_cost: u16 = blocks[0].phys_cost;
    var prev_term = true;
    var ok = true;

    for (ops, 0..) |ci, cpc| {
        if (is_lbl[cpc]) {
            if (!prev_term) {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
                cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost));
                cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
            }
            cur_blk_cost = blocks[cpc].phys_cost;
        }
        pc_offs[cpc] = @intCast(cb.pos);
        prev_term = false;
        const da: i32 = base_v + @as(i32, ci.a) * 8;
        const db: i32 = base_v + @as(i32, ci.b) * 8;
        const dd: i32 = base_v + @as(i32, ci.dst) * 8;
        const ta: i32 = base_reg + @as(i32, ci.a);
        const td: i32 = base_reg + @as(i32, ci.dst);
        switch (ci.op) {
            @intFromEnum(Op.nop) => {},
            @intFromEnum(Op.fuel) => {
                cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
                const sf = cb.jccRel32(CC_E);
                cb.aluR64Imm(5, R_FUEL, 1);
                cb.patchRel32Here(sf);
            },
            regtypes.OP_CONST_I32_SS, regtypes.OP_CONST_U32_SS => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32));
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            regtypes.OP_CONST_BOOL_SS => cb.storeImm32_64(R_VALS, dd, if (ci.imm32 != 0) 1 else 0),
            @intFromEnum(Op.const_i32) => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32));
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.i32));
            },
            @intFromEnum(Op.const_u32) => {
                cb.movImm32z(R_RAX, @bitCast(ci.imm32));
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.u32));
            },
            @intFromEnum(Op.const_bool) => {
                cb.storeImm32_64(R_VALS, dd, if (ci.imm32 != 0) 1 else 0);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            @intFromEnum(Op.const_undef) => {
                cb.storeImm32_64(R_VALS, dd, 0);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"undefined"));
            },
            @intFromEnum(Op.const_null) => {
                cb.storeImm32_64(R_VALS, dd, 0);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"null"));
            },
            regtypes.OP_MOV_SS => if (ci.dst != ci.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.mov) => if (ci.dst != ci.a) {
                cb.loadR64(R_RAX, R_VALS, da);
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.loadU8z(R_RAX, R_TAGS, ta);
                cb.storeU8(R_TAGS, td, R_RAX);
            },
            regtypes.OP_ADD_I32_SS, regtypes.OP_SUB_I32_SS => {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Mem(if (ci.op == regtypes.OP_ADD_I32_SS) 0x03 else 0x2B, R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.add_i32), @intFromEnum(Op.sub_i32) => {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Mem(if (ci.op == @intFromEnum(Op.add_i32)) 0x03 else 0x2B, R_RAX, R_VALS, db);
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.i32));
            },
            regtypes.OP_ADD_I32_IMM_SS, regtypes.OP_SUB_I32_IMM_SS => {
                cb.loadR32(R_RAX, R_VALS, da);
                cb.aluR32Imm(if (ci.op == regtypes.OP_ADD_I32_IMM_SS) 0 else 5, R_RAX, ci.imm32);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            regtypes.OP_LT_I32_SS, regtypes.OP_LE_I32_SS, regtypes.OP_GT_I32_SS, regtypes.OP_GE_I32_SS => {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.loadR32(R_R9, R_VALS, da);
                cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
                const scc: u8 = switch (ci.op) {
                    regtypes.OP_LT_I32_SS => 0x9C,
                    regtypes.OP_LE_I32_SS => 0x9E,
                    regtypes.OP_GT_I32_SS => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.lt_i32), @intFromEnum(Op.le_i32), @intFromEnum(Op.gt_i32), @intFromEnum(Op.ge_i32) => {
                cb.xorR32R32(R_RAX, R_RAX);
                cb.loadR32(R_R9, R_VALS, da);
                cb.aluR32Mem(0x3B, R_R9, R_VALS, db);
                const scc: u8 = switch (ci.op) {
                    @intFromEnum(Op.lt_i32) => 0x9C,
                    @intFromEnum(Op.le_i32) => 0x9E,
                    @intFromEnum(Op.gt_i32) => 0x9F,
                    else => 0x9D,
                };
                cb.setccR8(scc, R_RAX);
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            regtypes.OP_BOOL_NOT_SS => {
                cb.loadR64(R_R9, R_VALS, da);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR64R64(R_R9, R_R9);
                cb.setccR8(0x94, R_RAX);
                cb.storeR64(R_VALS, dd, R_RAX);
            },
            @intFromEnum(Op.bool_not) => {
                cb.loadR64(R_R9, R_VALS, da);
                cb.xorR32R32(R_RAX, R_RAX);
                cb.testR64R64(R_R9, R_R9);
                cb.setccR8(0x94, R_RAX);
                cb.storeR64(R_VALS, dd, R_RAX);
                cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.bool));
            },
            @intFromEnum(Op.field_get) => {
                const fidx: usize = ci.b;
                const tag_disp: i32 = @intCast(120 + fidx * 16);
                const val_disp: i32 = @intCast(128 + fidx * 16);
                const edge_disp: i32 = @intCast(fidx * 8);
                const can_ref = !callee.predecoded.is_pure_scalar_frame and callee.predecoded.may_hold_ref.isSet(ci.dst);
                cb.loadR64(R_R10, R_VALS, base_v);
                cb.loadU8z(R_RAX, R_R10, tag_disp);
                cb.aluR32Imm(7, R_RAX, 23);
                const bad_t = cb.jccRel32(CC_A);
                cb.aluR32Imm(7, R_RAX, 15);
                const nr1 = cb.jccRel32(CC_A);
                cb.movImm32z(R_R11, 0xC3E0);
                cb.btR32R32(R_R11, R_RAX);
                const nr2 = cb.jccRel32(CC_AE);
                if (!can_ref) {
                    if (need_r0_write) { ok = false; break; }
                    try mid_bails.append(alloc, cb.jmpRel32());
                } else {
                    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, @intCast(fidx + 1)); const no_e = cb.jccRel32(CC_B);
                    cb.loadR64(R_R11, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadR64(R_R11, R_R11, edge_disp);
                    cb.testR64R64(R_R11, R_R11); const null_e = cb.jccRel32(CC_E);
                    cb.storeR64(R_VALS, dd, R_R11); cb.storeU8(R_TAGS, td, R_RAX); const dr = cb.jmpRel32();
                    cb.patchRel32Here(no_e); cb.patchRel32Here(null_e);
                    cb.storeImm32_64(R_VALS, dd, 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"null")); const dn = cb.jmpRel32();
                    cb.patchRel32Here(nr1); cb.patchRel32Here(nr2);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
                    if (need_r0_write) { ok = false; break; }
                    try mid_bails.append(alloc, cb.jccRel32(CC_AE));
                    cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, dd, R_R11); cb.storeU8(R_TAGS, td, R_RAX); const ds = cb.jmpRel32();
                    cb.patchRel32Here(bad_t);
                    cb.storeImm32_64(R_VALS, dd, 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"undefined"));
                    cb.patchRel32Here(dr); cb.patchRel32Here(dn); cb.patchRel32Here(ds);
                }
                if (!can_ref) {
                    cb.patchRel32Here(nr1); cb.patchRel32Here(nr2);
                    cb.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
                    try mid_bails.append(alloc, cb.jccRel32(CC_AE));
                    cb.loadR64(R_R11, R_R10, val_disp); cb.storeR64(R_VALS, dd, R_R11); cb.storeU8(R_TAGS, td, R_RAX); const ds2 = cb.jmpRel32();
                    cb.patchRel32Here(bad_t);
                    cb.storeImm32_64(R_VALS, dd, 0); cb.storeImm8(R_TAGS, td, @intFromEnum(ValTag.@"undefined"));
                    cb.patchRel32Here(ds2);
                }
            },
            @intFromEnum(Op.field_set) => {
                const fidx: usize = ci.b;
                const tag_disp: i32 = @intCast(120 + fidx * 16); const val_disp: i32 = @intCast(128 + fidx * 16);
                cb.loadR64(R_R10, R_VALS, base_v);
                cb.loadU8z(R_RAX, R_TAGS, td); cb.storeR64(R_R10, tag_disp, R_RAX);
                cb.loadR64(R_R11, R_VALS, dd); cb.storeR64(R_R10, val_disp, R_R11);
            },
            @intFromEnum(Op.br) => {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(ci.imm32) });
                prev_term = true;
            },
            @intFromEnum(Op.cond_br) => {
                cb.cmpMem64Imm32(R_VALS, da, 0); const take_po = cb.jccRel32(CC_NE);
                const saved_cost = cur_blk_cost;
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                cur_blk_cost = if (cpc + 1 < blocks.len) blocks[cpc + 1].phys_cost else 0;
                const ft_end = cb.jmpRel32();
                cb.patchRel32Here(take_po);
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(saved_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                try local_fixes.append(alloc, .{ .patch_off = cb.jmpRel32(), .tgt_pc = @intCast(ci.imm32) });
                cb.patchRel32Here(ft_end); prev_term = true;
            },
            @intFromEnum(Op.ret) => {
                cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); cb.aluR64Imm(0, R_RAX, @intCast(cur_blk_cost)); cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
                if (dst != 0xFFFF and dst != NO_REG8) {
                    if (ci.a == NO_REG8) {
                        cb.storeImm32_64(R_VALS, @as(i32, dst) * 8, 0); cb.storeImm8(R_TAGS, @intCast(dst), @intFromEnum(ValTag.@"undefined"));
                    } else {
                        cb.loadR64(R_RAX, R_VALS, da); cb.storeR64(R_VALS, @as(i32, dst) * 8, R_RAX);
                        cb.loadU8z(R_RAX, R_TAGS, ta); cb.storeU8(R_TAGS, @intCast(dst), R_RAX);
                    }
                }
                if (cpc + 1 < ops.len) try ret_jmps.append(alloc, cb.jmpRel32());
                prev_term = true;
            },
            else => { ok = false; break; },
        }
    }
    if (!ok) { cb.pos = snap_pos; bail_jmps.clearRetainingCapacity(); return false; }
    for (local_fixes.items) |lf| {
        if (lf.tgt_pc >= ops.len) { cb.pos = snap_pos; bail_jmps.clearRetainingCapacity(); return false; }
        if (!cb.overflow and lf.patch_off + 4 <= cb.buf.len) {
            const rel: i64 = @as(i64, pc_offs[lf.tgt_pc]) - (@as(i64, lf.patch_off) + 4);
            std.mem.writeInt(i32, cb.buf[lf.patch_off..][0..4], @intCast(rel), .little);
        }
    }
    for (ret_jmps.items) |rj| cb.patchRel32Here(rj);
    if (mid_bails.items.len > 0) {
        const skip_restore = cb.jmpRel32();
        for (mid_bails.items) |mb| cb.patchRel32Here(mb);
        cb.movR64R64(R_FUEL, R_R8);
        cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RDX);
        try bail_jmps.append(alloc, cb.jmpRel32());
        cb.patchRel32Here(skip_restore);
    }
    return true;
}

/// Self-contained pure read-only 2-pointer CompactObj8 list-chasing loop inliner (e.g. `awfy-list` `isShorterThan`).
/// Matches exact pattern:
///   while (y != null) { if (x == null) return true; x = x.next; y = y.next; } return false;
/// Preserves EXACT `Op.fuel` decrement & `phys_ops` accounting on every iteration!
pub fn tryEmitInlineCompactPairChase(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    caller_fn_idx: u32,
    caller: *const bc.VerifiedFunction,
    target_idx: u32,
    arg_base: u16,
    argc: u16,
    dst: u16,
    caller_pc: usize,
    caller_bs: u16,
    caller_bc_cost: u16,
) !bool {
    if (!cb.in_ras or target_idx == caller_fn_idx or target_idx >= mod.functions.len) return false;
    if (argc != 2 or dst == 0xFFFF or dst == NO_REG8) return false;
    const callee = &mod.functions[target_idx];
    const ops = callee.predecoded.inst8_stream;
    const blocks = callee.predecoded.fused_blocks;
    // Exact 13-op shape matching `isShorterThan(x, y)`.
    if (callee.param_count != 2 or ops.len != 13 or callee.handlers.len != 0 or callee.predecoded.fused_handlers.len != 0) return false;
    if (ops[0].op != @intFromEnum(Op.fuel) or ops[1].op != @intFromEnum(Op.mov) or ops[2].op != @intFromEnum(Op.mov)) return false;
    if (ops[1].a != 0 or ops[2].a != 1) return false;
    const xr = ops[1].dst;
    const yr = ops[2].dst;
    if (ops[3].op != @intFromEnum(Op.fuel)) return false;
    const s4 = callee.predecoded.fused_stream[4];
    const s5 = callee.predecoded.fused_stream[5];
    if (s4.op != @intFromEnum(Op.super_br_if_eq_imm) or s5.op != @intFromEnum(Op.super_br_if_eq_imm)) return false;
    if ((s4.extra & 1) == 0 or (s4.extra & 2) != 0 or s4.a != yr or s4.imm32 != 11) return false;
    // awfy-list pc=5 has extra=3 (is_null=1, invert=2): x !== null -> goto 8, fallthrough 6 returns true.
    if ((s5.extra & 1) == 0 or (s5.extra & 2) == 0 or s5.a != xr or s5.imm32 != 8) return false;
    if (ops[6].op != regtypes.OP_CONST_BOOL_SS or ops[6].imm32 == 0 or ops[7].op != @intFromEnum(Op.ret) or ops[7].a != ops[6].dst) return false;
    if (ops[8].op != regtypes.OP_FIELD_GET_COMPACT_REF or ops[9].op != regtypes.OP_FIELD_GET_COMPACT_REF) return false;
    if (ops[8].a != xr or ops[8].dst != xr or ops[9].a != yr or ops[9].dst != yr) return false;
    if (ops[8].imm32 != ops[9].imm32 or ops[8].b != ops[9].b) return false;
    if (ops[10].op != @intFromEnum(Op.br) or ops[10].imm32 != 3) return false;
    if (ops[11].op != regtypes.OP_CONST_BOOL_SS or ops[11].imm32 != 0 or ops[12].op != @intFromEnum(Op.ret) or ops[12].a != ops[11].dst) return false;

    const imm_u: u32 = @bitCast(ops[8].imm32);
    const tid_and_shape: u32 = imm_u & 0xFF00_FFFF;
    const tag_byte: u8 = @truncate((imm_u >> 16) & 0x7F);
    const woff_disp: i32 = @as(i32, ops[8].b) * 8;
    const entry_cost: u32 = @as(u32, caller_bc_cost) + blocks[0].phys_cost;
    const loop_cost: u32 = blocks[3].phys_cost;
    const miss_fix = sx.RasMissFixup{
        .patch_off = 0,
        .fn_idx = caller_fn_idx,
        .bc_pc = @intCast(caller_pc),
        .blk_start = caller_bs,
        .blk_cost = caller_bc_cost,
        .target_idx = target_idx,
        .arg_base = arg_base,
        .argc = argc,
        .dst = dst,
    };

    // Guard ras_depth & initial phys_ops budget before entering loop (zero mutations!).
    cb.loadR32(R_RAX, R_FS, sx.OFF_FS_RAS_DEPTH);
    cb.cmpR32Mem(R_RAX, R_FS, sx.OFF_FS_RAS_MAX_DEPTH);
    try cb.emitRasMissJcc(alloc, CC_AE, miss_fix);
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
    cb.aluR64Imm(0, R_RAX, @intCast(entry_cost));
    cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
    try cb.emitRasMissJcc(alloc, CC_A, miss_fix);

    // Guard arg tags are either `null` or `tag_byte` (CompactObj8 ref)!
    cb.loadU8z(R_R9, R_TAGS, @intCast(arg_base));
    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.@"null"));
    const a0_null = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_R9, tag_byte);
    try cb.emitRasMissJcc(alloc, CC_NE, miss_fix);
    cb.loadR64(R_R10, R_VALS, @as(i32, arg_base) * 8);
    const a0_done = cb.jmpRel32();
    cb.patchRel32Here(a0_null);
    cb.xorR32R32(R_R10, R_R10);
    cb.patchRel32Here(a0_done);

    cb.loadU8z(R_R9, R_TAGS, @intCast(arg_base + 1));
    cb.aluR32Imm(7, R_R9, @intFromEnum(ValTag.@"null"));
    const a1_null = cb.jccRel32(CC_E);
    cb.aluR32Imm(7, R_R9, tag_byte);
    try cb.emitRasMissJcc(alloc, CC_NE, miss_fix);
    cb.loadR64(R_R11, R_VALS, @as(i32, arg_base + 1) * 8);
    const a1_done = cb.jmpRel32();
    cb.patchRel32Here(a1_null);
    cb.xorR32R32(R_R11, R_R11);
    cb.patchRel32Here(a1_done);

    // Entry fuel (1) check: if fuel_enabled && R_FUEL == 0 -> bail to direct call so exact r01-t-fuel fires!
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
    const skip_ef = cb.jccRel32(CC_E);
    cb.testR64R64(R_FUEL, R_FUEL);
    try cb.emitRasMissJcc(alloc, CC_E, miss_fix);
    cb.patchRel32Here(skip_ef);

    // Pre-verify loop fuel/phys_ops cleanly: run chasing loop in %r10 (x) and %r11 (y) with ZERO R_VALS traffic!
    // Count iterations in %esi? Wait: preserve exact fuel & phys_ops if we bail on compact-header mismatch!
    // Use %r8 = x_cur, %r9 = y_cur, %esi = iter_count (max fuel/phys_ops check happens per iteration or upfront).
    // Even simpler: keep %r10=x, %r11=y, %rcx=iter_cnt=0, %rax=scratch.
    // On any unexpected header or fuel exhaustion: bail BEFORE committing fuel/phys_ops?
    // Every iteration decrements %r15 by 1 and adds loop_cost to %rdx only if header matches;
    // since chase is 100% read-only, save initial %r15 in %r8 before loop!
    cb.movR64R64(R_R8, R_FUEL);
    cb.movR64R64(R_RDX, R_RAX); // running phys_ops
    // Deduct entry fuel if enabled.
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
    const sf0 = cb.jccRel32(CC_E);
    cb.aluR64Imm(5, R_FUEL, 1);
    cb.patchRel32Here(sf0);

    const lp_top = cb.pos;
    // Loop fuel check (ops[3].op == fuel)
    cb.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
    const skip_lf = cb.jccRel32(CC_E);
    cb.testR64R64(R_FUEL, R_FUEL);
    const bail_fuel = cb.jccRel32(CC_E);
    cb.aluR64Imm(5, R_FUEL, 1);
    cb.patchRel32Here(skip_lf);

    // Check y == null -> return false
    cb.testR64R64(R_R11, R_R11);
    const ret_false = cb.jccRel32(CC_E);
    // Check x == null -> return true
    cb.testR64R64(R_R10, R_R10);
    const ret_true = cb.jccRel32(CC_E);
    // Check both are CompactObj8 with matching tid_and_shape
    cb.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
    const bail_h1 = cb.jccRel32(CC_B);
    cb.loadR32(R_RAX, R_R10, 0);
    cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
    cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
    const bail_h2 = cb.jccRel32(CC_NE);
    cb.cmpMem32Imm32(R_R11, 4, 0xC000_0000);
    const bail_h3 = cb.jccRel32(CC_B);
    cb.loadR32(R_RAX, R_R11, 0);
    cb.andR32Imm32(R_RAX, 0xFF00_FFFF);
    cb.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
    const bail_h4 = cb.jccRel32(CC_NE);
    // Advance phys_ops & check limit
    cb.aluR64Imm(0, R_RDX, @intCast(loop_cost));
    cb.cmpR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_LIMIT);
    const bail_po = cb.jccRel32(CC_A);
    // Pointer chase in GPRs!
    cb.loadR64(R_R10, R_R10, woff_disp);
    cb.loadR64(R_R11, R_R11, woff_disp);
    const back_jmp = cb.jmpRel32();
    const back_rel: i64 = @as(i64, @intCast(lp_top)) - (@as(i64, back_jmp) + 4);
    std.mem.writeInt(i32, cb.buf[back_jmp..][0..4], @intCast(back_rel), .little);

    // Return true / false
    cb.patchRel32Here(ret_true);
    cb.storeImm32_64(R_VALS, @as(i32, dst) * 8, 1);
    const rt_done = cb.jmpRel32();
    cb.patchRel32Here(ret_false);
    cb.storeImm32_64(R_VALS, @as(i32, dst) * 8, 0);
    cb.patchRel32Here(rt_done);
    cb.storeImm8(R_TAGS, @intCast(dst), @intFromEnum(ValTag.bool));
    cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RDX);
    const ok_end = cb.jmpRel32();

    // Bail handler: restore R_FUEL (%r15) cleanly and fall back to normal direct RAS call!
    cb.patchRel32Here(bail_fuel);
    cb.patchRel32Here(bail_h1);
    cb.patchRel32Here(bail_h2);
    cb.patchRel32Here(bail_h3);
    cb.patchRel32Here(bail_h4);
    cb.patchRel32Here(bail_po);
    cb.movR64R64(R_FUEL, R_R8);
    try cb.emitRasMissJmp(alloc, miss_fix);
    cb.patchRel32Here(ok_end);

    const next_pc = caller_pc + 1;
    if (next_pc < caller.predecoded.fused_blocks.len) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        cb.aluR64Imm(0, R_RAX, @intCast(caller.predecoded.fused_blocks[next_pc].phys_cost));
        cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try cb.emitRasMissJcc(alloc, CC_A, .{
            .patch_off = 0,
            .fn_idx = caller_fn_idx,
            .bc_pc = @intCast(next_pc),
            .blk_start = @intCast(next_pc),
            .blk_cost = caller.predecoded.fused_blocks[next_pc].phys_cost,
            .target_idx = 0,
            .arg_base = 0,
            .argc = 0,
            .dst = 0,
            .is_post_deopt = true,
            .deopt_tgt_pc = @intCast(next_pc),
        });
    }
    return true;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "stencil-x64-alloc: inline array_new (empty & non-empty PACKED_REF/I32/F64/BOOL/ANY), refill, minor GC, and OOM" {
    if (!sx.STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const vm_eval = @import("eval-bridge.zig");

    // 1. Non-empty PACKED_I32, PACKED_F64, PACKED_BOOL, PACKED_REF, empty ANY, and loop refill across tiny nursery.
    const ops_arr = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 11 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 22 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 33 },
        .{ .op = .array_new, .dst = 3, .a = 0, .b = 3, .imm32 = 6 }, // i32[3]
        .{ .op = .const_i32, .dst = 4, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 5, .imm32 = 2 },
        .{ .op = .array_get, .dst = 6, .a = 3, .b = 4 },
        .{ .op = .array_get, .dst = 7, .a = 3, .b = 5 },
        .{ .op = .add_i32, .dst = 8, .a = 6, .b = 7 },
        .{ .op = .array_new, .dst = 9, .a = 0, .b = 0, .imm32 = 0 }, // boxed ANY[]
        .{ .op = .array_len, .dst = 10, .a = 9 },
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 10 },
        .{ .op = .const_bool, .dst = 11, .imm32 = 1 },
        .{ .op = .const_bool, .dst = 12, .imm32 = 0 },
        .{ .op = .array_new, .dst = 13, .a = 11, .b = 2, .imm32 = 3 }, // bool[2]
        .{ .op = .array_len, .dst = 14, .a = 13 },
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 14 },
        .{ .op = .const_null, .dst = 15 },
        .{ .op = .array_new, .dst = 16, .a = 15, .b = 1, .imm32 = 12 }, // PACKED_REF[1]
        .{ .op = .array_len, .dst = 17, .a = 16 },
        .{ .op = .add_i32, .dst = 8, .a = 8, .b = 17 },
        .{ .op = .ret, .a = 8 },
    };
    const ops_gc_loop = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 600 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 },
        .{ .op = .array_new, .dst = 4, .a = 0, .b = 0, .imm32 = 12 }, // 192B each -> ~115KB total, exceeds 64KB chunk
        .{ .op = .const_null, .dst = 5 },
        .{ .op = .array_push, .dst = 6, .a = 4, .b = 5 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 },
        .{ .op = .lt_i32, .dst = 7, .a = 1, .b = 2 },
        .{ .op = .cond_br, .a = 7, .imm32 = 4 },
        .{ .op = .ret, .a = 1 },
    };
    var f0: [32]u8 = @splat(0); f0[0] = 91;
    var f1: [32]u8 = @splat(0); f1[0] = 92;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE1),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .functions = &.{
            .{ .function_id = f0, .param_count = 0, .reg_count = 18, .ops = &ops_arr },
            .{ .function_id = f1, .param_count = 0, .reg_count = 8, .ops = &ops_gc_loop },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE2)));
    defer mod.deinit();

    // Parity check (ref vs stencil)
    const rt = try rt_mod.R06Runtime.create(alloc, 4 * 1024 * 1024, 4096);
    defer rt.destroy();
    const r0_ref = vm_eval.eval_bytecode(rt, &mod, f0, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .enable_stencil = false });
    const r0_st = vm_eval.eval_bytecode(rt, &mod, f0, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 47), r0_st.value.asI32());
    try std.testing.expectEqual(r0_ref.value.asI32(), r0_st.value.asI32());
    try std.testing.expectEqual(r0_ref.fuel_consumed, r0_st.fuel_consumed);

    // Loop refill + minor GC trigger test (small heap forces minor GC via stencilNurseryRefillOrGc!)
    const rt_sm = try rt_mod.R06Runtime.create(alloc, 128 * 1024, 4096);
    defer rt_sm.destroy();
    rt_sm.gc.young_gc_threshold = 32 * 1024;
    const r1 = vm_eval.eval_bytecode(rt_sm, &mod, f1, &.{}, &rt_sm.capabilities, .{ .semantic_fuel = 5000, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, r1.status);
    try std.testing.expectEqual(@as(i32, 600), r1.value.asI32());
    try std.testing.expect(rt_sm.gc.stats.minor_collections > 0);

    // OOM trap check on tiny max_heap_bytes (retain allocated arrays so minor GC cannot reclaim them)
    const ops_oom = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .array_new, .dst = 0, .a = 0, .b = 0, .imm32 = 12 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 200 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1 },
        .{ .op = .fuel, .a = 2 },
        .{ .op = .array_new, .dst = 4, .a = 0, .b = 0, .imm32 = 12 },
        .{ .op = .array_push, .dst = 5, .a = 0, .b = 4 },
        .{ .op = .add_i32, .dst = 1, .a = 1, .b = 3 },
        .{ .op = .lt_i32, .dst = 6, .a = 1, .b = 2 },
        .{ .op = .cond_br, .a = 6, .imm32 = 5 },
        .{ .op = .ret, .a = 1 },
    };
    var f2: [32]u8 = @splat(0); f2[0] = 94;
    const oom_bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE7),
        .abi_hash = @splat(0xE2),
        .static_schema_hash = @splat(0xE3),
        .functions = &.{.{ .function_id = f2, .param_count = 0, .reg_count = 7, .ops = &ops_oom }},
    });
    defer alloc.free(oom_bytes);
    var oom_mod = try bc.verifyAndPredecode(alloc, oom_bytes, @as([32]u8, @splat(0xE2)));
    defer oom_mod.deinit();
    const rt_oom = try rt_mod.R06Runtime.create(alloc, 8192, 4096);
    defer rt_oom.destroy();
    const r_oom = vm_eval.eval_bytecode(rt_oom, &oom_mod, f2, &.{}, &rt_oom.capabilities, .{ .semantic_fuel = 5000, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.execution_abort, r_oom.status);
}

test "stencil-x64-alloc: GcObject field fast path (BlockCache, DETACHED_SCALARS, old->young barrier, major marking)" {
    if (!sx.STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const vm_eval = @import("eval-bridge.zig");
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 10 },
        .{ .op = .field_set, .a = 0, .b = 0, .dst = 1 },
        .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 },
        .{ .op = .field_get, .dst = 3, .a = 0, .b = 0 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 3 },
        .{ .op = .ret, .a = 4 },
    };
    var f0: [32]u8 = @splat(0); f0[0] = 93;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE4),
        .abi_hash = @splat(0xE5),
        .static_schema_hash = @splat(0xE6),
        .functions = &.{.{ .function_id = f0, .param_count = 1, .reg_count = 5, .ops = &ops }},
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE5)));
    defer mod.deinit();

    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const obj = try rt.gc.alloc(1, .class_instance, 5, 2);
    const args = [_]types.TypedVal{types.TypedVal.fromManaged(.ref, obj)};
    const r_ok = vm_eval.eval_bytecode(rt, &mod, f0, &args, &rt.capabilities, .{ .semantic_fuel = 100, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 20), r_ok.value.asI32());

    const rt_det = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt_det.destroy();
    const obj2 = try rt_det.gc.alloc(1, .class_instance, 5, 2);
    obj2.detached_mask |= gc_mod.DETACHED_SCALARS;
    const args2 = [_]types.TypedVal{types.TypedVal.fromManaged(.ref, obj2)};
    const r_det_ref = vm_eval.eval_bytecode(rt_det, &mod, f0, &args2, &rt_det.capabilities, .{ .semantic_fuel = 100, .enable_stencil = false });
    const r_det_st = vm_eval.eval_bytecode(rt_det, &mod, f0, &args2, &rt_det.capabilities, .{ .semantic_fuel = 100, .enable_stencil = true });
    try std.testing.expectEqual(r_det_ref.value.asI32(), r_det_st.value.asI32());
}

test "stencil-x64-alloc: closure Op.call_indirect RAS fast path & exact fuel parity" {
    if (!sx.STENCIL_ENABLED_PLATFORM) return;
    const alloc = std.testing.allocator;
    const vm_eval = @import("eval-bridge.zig");
    const callee_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const caller_ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .make_closure, .dst = 0, .a = 0xFFFF, .imm32 = 0 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 17 },
        .{ .op = .const_i32, .dst = 2, .imm32 = 25 },
        .{ .op = .call_indirect, .dst = 3, .a = 0, .b = 2 },
        .{ .op = .ret, .a = 3 },
    };
    var f0: [32]u8 = @splat(0); f0[0] = 95;
    var f1: [32]u8 = @splat(0); f1[0] = 96;
    const bytes = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xE8), .abi_hash = @splat(0xE9), .static_schema_hash = @splat(0xEA),
        .functions = &.{
            .{ .function_id = f0, .param_count = 2, .reg_count = 3, .ops = &callee_ops },
            .{ .function_id = f1, .param_count = 0, .reg_count = 4, .ops = &caller_ops },
        },
    });
    defer alloc.free(bytes);
    var mod = try bc.verifyAndPredecode(alloc, bytes, @as([32]u8, @splat(0xE9)));
    defer mod.deinit();
    try std.testing.expectEqual(regtypes.OP_COLD_SIDECAR, mod.functions[1].predecoded.inst8_stream[4].op);
    try std.testing.expectEqual(@intFromEnum(Op.call_indirect), mod.functions[1].predecoded.fused_stream[4].op);
    const rt = try rt_mod.R06Runtime.create(alloc, 1024 * 1024, 4096);
    defer rt.destroy();
    const ref_ok = vm_eval.eval_bytecode(rt, &mod, f1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .enable_stencil = false });
    const st_ok = vm_eval.eval_bytecode(rt, &mod, f1, &.{}, &rt.capabilities, .{ .semantic_fuel = 100, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 42), st_ok.value.asI32());
    try std.testing.expectEqual(ref_ok.fuel_consumed, st_ok.fuel_consumed);
    const exact = vm_eval.eval_bytecode(rt, &mod, f1, &.{}, &rt.capabilities, .{ .semantic_fuel = st_ok.fuel_consumed, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, exact.status);
    const short = vm_eval.eval_bytecode(rt, &mod, f1, &.{}, &rt.capabilities, .{ .semantic_fuel = st_ok.fuel_consumed - 1, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.trap, short.status);
    try std.testing.expectEqualStrings("r01-t-fuel", short.code);
    // Captured-env closure (param_count == argc + 1) + mid-body GcObj bail + mov-into-field_set rejection.
    const env_cal = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .field_get, .dst = 2, .a = 0, .b = 0 }, .{ .op = .add_i32, .dst = 3, .a = 2, .b = 1 }, .{ .op = .ret, .a = 3 } };
    const env_invoke = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .call_indirect, .dst = 2, .a = 0, .b = 1 }, .{ .op = .ret, .a = 2 } };
    const bail_cal = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .field_get, .dst = 1, .a = 0, .b = 0 }, .{ .op = .ret, .a = 1 } };
    const bail_main = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .call_direct, .dst = 1, .a = 0, .b = 1, .imm32 = 2 }, .{ .op = .const_i32, .dst = 2, .imm32 = 42 }, .{ .op = .ret, .a = 2 } };
    const mov_cal = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .mov, .dst = 2, .a = 1 }, .{ .op = .field_set, .a = 0, .b = 0, .dst = 2 }, .{ .op = .ret, .a = 2 } };
    const mov_main = [_]bc.RawOpSpec{ .{ .op = .fuel, .a = 1 }, .{ .op = .call_direct, .dst = 3, .a = 0, .b = 3, .imm32 = 4 }, .{ .op = .ret, .a = 3 } };
    var g0: [32]u8 = @splat(0); g0[0] = 100; var g1: [32]u8 = @splat(0); g1[0] = 101;
    var g2: [32]u8 = @splat(0); g2[0] = 102; var g3: [32]u8 = @splat(0); g3[0] = 103;
    var g4: [32]u8 = @splat(0); g4[0] = 104; var g5: [32]u8 = @splat(0); g5[0] = 105;
    const b2 = try bc.encodeModule(alloc, .{
        .module_id = @splat(0xEB), .abi_hash = @splat(0xEC), .static_schema_hash = @splat(0xED),
        .functions = &.{
            .{ .function_id = g0, .param_count = 2, .reg_count = 4, .ops = &env_cal },
            .{ .function_id = g1, .param_count = 2, .reg_count = 3, .ops = &env_invoke },
            .{ .function_id = g2, .param_count = 1, .reg_count = 2, .ops = &bail_cal },
            .{ .function_id = g3, .param_count = 1, .reg_count = 3, .ops = &bail_main },
            .{ .function_id = g4, .param_count = 3, .reg_count = 3, .ops = &mov_cal },
            .{ .function_id = g5, .param_count = 3, .reg_count = 4, .ops = &mov_main },
        },
    });
    defer alloc.free(b2);
    var m2 = try bc.verifyAndPredecode(alloc, b2, @as([32]u8, @splat(0xEC)));
    defer m2.deinit();
    const env_o = try rt.gc.alloc(1, .class_instance, 3, 1); env_o.scalars[1] = @intFromEnum(ValTag.i32); env_o.scalars[2] = 40;
    const cl_o = try rt.gc.alloc(1, .closure_obj, 2, 1); cl_o.scalars[0] = 0; cl_o.scalars[1] = @intFromPtr(&m2); cl_o.aux_u32 = 0; cl_o.edges[0] = env_o;
    const er_ref = vm_eval.eval_bytecode(rt, &m2, g1, &.{ types.TypedVal.fromManaged(.closure, cl_o), types.TypedVal.fromI32(2) }, &rt.capabilities, .{ .semantic_fuel = 50, .enable_stencil = false });
    const er_st = vm_eval.eval_bytecode(rt, &m2, g1, &.{ types.TypedVal.fromManaged(.closure, cl_o), types.TypedVal.fromI32(2) }, &rt.capabilities, .{ .semantic_fuel = 50, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 42), er_st.value.asI32());
    try std.testing.expectEqual(er_ref.fuel_consumed, er_st.fuel_consumed);
    const er_sh = vm_eval.eval_bytecode(rt, &m2, g1, &.{ types.TypedVal.fromManaged(.closure, cl_o), types.TypedVal.fromI32(2) }, &rt.capabilities, .{ .semantic_fuel = er_st.fuel_consumed - 1, .enable_stencil = true });
    try std.testing.expectEqualStrings("r01-t-fuel", er_sh.code);
    const vo = try rt.gc.alloc(1, .class_instance, 3, 1); vo.scalars[1] = @intFromEnum(ValTag.vec3f); vo.scalars[2] = 0;
    const br_ref = vm_eval.eval_bytecode(rt, &m2, g3, &.{types.TypedVal.fromManaged(.ref, vo)}, &rt.capabilities, .{ .semantic_fuel = 50, .enable_stencil = false });
    const br_st = vm_eval.eval_bytecode(rt, &m2, g3, &.{types.TypedVal.fromManaged(.ref, vo)}, &rt.capabilities, .{ .semantic_fuel = 50, .enable_stencil = true });
    try std.testing.expectEqual(@as(i32, 42), br_st.value.asI32());
    try std.testing.expectEqual(br_ref.fuel_consumed, br_st.fuel_consumed);
    const br_sh = vm_eval.eval_bytecode(rt, &m2, g3, &.{types.TypedVal.fromManaged(.ref, vo)}, &rt.capabilities, .{ .semantic_fuel = br_st.fuel_consumed - 1, .enable_stencil = true });
    try std.testing.expectEqualStrings("r01-t-fuel", br_sh.code);
    const dst_o = try rt.gc.alloc(1, .class_instance, 3, 1); const child_o = try rt.gc.alloc(1, .class_instance, 3, 1);
    const mr_st = vm_eval.eval_bytecode(rt, &m2, g5, &.{ types.TypedVal.fromManaged(.ref, dst_o), types.TypedVal.fromManaged(.ref, child_o), types.TypedVal.fromI32(7) }, &rt.capabilities, .{ .semantic_fuel = 50, .enable_stencil = true });
    try std.testing.expectEqual(types.OutcomeStatus.ok, mr_st.status);
    try std.testing.expectEqual(@as(?*gc_mod.GcObject, child_o), dst_o.edges[0]);
    try std.testing.expectEqual(@as(u64, @intFromEnum(ValTag.ref)), dst_o.scalars[1]);
}

/// Fast-path `Op.call_indirect` for unpatched same-module closures (`call *%rbx` with optional `env` in slot 0).
pub fn emitRasClosureCall(
    cb: *StencilCodeBuf,
    alloc: std.mem.Allocator,
    mod: *const bc.VerifiedModule,
    epoch: u64,
    hook_info: sx.HotHookCheckInfo,
    fn_idx: u32,
    func: *const bc.VerifiedFunction,
    cl_reg: u8,
    arg_base: u16,
    argc: u16,
    dst: u16,
    pc: usize,
    bs: u16,
    bc_cost: u16,
) !void {
    if (!cb.in_ras) {
        try cb.emitColdJmp(alloc, pc, bs, bc_cost, .dispatch_bridge);
        return;
    }
    const blocks = func.predecoded.fused_blocks;
    const caller_aligned: i32 = @intCast((@as(usize, func.reg_count) + 1) & ~@as(usize, 1));
    cb.loadR64(R_R10, R_FS, sx.OFF_FS_VM);
    cb.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.movImm64(R_RAX, @intFromPtr(mod));
    cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_CUR_MOD);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.movImm64(R_RAX, epoch);
    cb.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CODE_EPOCH);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem64Imm32(R_R10, sx.OFF_VM_HOT_PATCHES, 0);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_TAGS, @intCast(cl_reg), @intFromEnum(ValTag.closure));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R10, R_VALS, @as(i32, cl_reg) * 8);
    cb.testR64R64(R_R10, R_R10);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.closure_obj));
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, 2);
    try cb.emitColdJcc(alloc, CC_B, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR64(R_R9, R_R10, sx.OFF_OBJ_SCALARS_PTR);
    cb.movImm64(R_RAX, @intFromPtr(mod));
    cb.cmpR64Mem(R_RAX, R_R9, 8);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.loadR32(R_RAX, R_R10, sx.OFF_OBJ_AUX_U32);
    cb.aluR32Imm(7, R_RAX, @intCast(mod.functions.len));
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
    const fet_fix = try cb.emitMovImm64SelfFixup(alloc, R_RSI);
    cb.self_fixups.items[fet_fix].exact_off = cb.fast_entry_table_off;
    cb.loadIdxR32Scale(sx.R_RBX, R_RSI, R_RAX, 2);
    cb.aluR32Imm(7, sx.R_RBX, -1);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.movR64R64(R_RDX, R_RAX);
    cb.imulR64Imm(R_RDX, R_RDX, @sizeOf(bc.VerifiedFunction));
    cb.movImm64(R_RSI, @intFromPtr(mod.functions.ptr));
    cb.addR64R64(R_RSI, R_RDX);
    // Support both exact argc match (env_off=0) and captured-env closures (param_count == argc + 1, env_off=1).
    cb.loadU16z(R_RCX_TMP, R_RSI, sx.OFF_FN_PARAM_COUNT);
    cb.movR64R64(R_R11, R_RCX_TMP);
    cb.aluR64Imm(5, R_R11, @intCast(argc));
    cb.aluR32Imm(7, R_R11, 1);
    try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    cb.xorR32R32(R_RDX, R_RDX);
    cb.testR32R32(R_R11, R_R11);
    const no_env_chk = cb.jccRel32(CC_E);
    cb.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, 1);
    const no_env_edge = cb.jccRel32(CC_B);
    cb.loadR64(R_RDX, R_R10, sx.OFF_OBJ_EDGES_PTR); cb.loadR64(R_RDX, R_RDX, 0);
    cb.testR64R64(R_RDX, R_RDX);
    const env_is_null = cb.jccRel32(CC_E);
    cb.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0);
    try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
    cb.testMem64Imm32(R_RSI, sx.OFF_FN_CALL_READY_MASK, 1);
    try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    cb.patchRel32Here(no_env_chk); cb.patchRel32Here(no_env_edge); cb.patchRel32Here(env_is_null);
    cb.storeR64(R_FS, sx.OFF_FS_STENCIL_SAVE_R9, R_RDX);
    if (dst != 0xFFFF and dst != NO_REG8 and (func.predecoded.is_pure_scalar_frame or !func.predecoded.call_ready_ref_mask.isSet(dst))) {
        cb.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0);
        try cb.emitColdJcc(alloc, CC_E, pc, bs, bc_cost, .dispatch_bridge);
    }
    if (!func.predecoded.is_pure_scalar_frame and argc > 0) {
        var k: u16 = 0;
        while (k < argc) : (k += 1) {
            const creg = arg_base + k;
            if (creg >= 64 or func.predecoded.call_ready_ref_mask.isSet(creg)) {
                cb.loadR64(R_RDX, R_VALS, @as(i32, creg) * 8); cb.testR64R64(R_RDX, R_RDX);
                const ok_z = cb.jccRel32(CC_E);
                cb.loadU8z(R_RDX, R_TAGS, @intCast(creg)); cb.aluR32Imm(7, R_RDX, 15);
                const ok_hi = cb.jccRel32(CC_A);
                cb.movImm32z(R_RCX_TMP, 0xC3E0); cb.btR32R32(R_RCX_TMP, R_RDX);
                const ok_nr = cb.jccRel32(CC_AE);
                cb.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0);
                try cb.emitColdJcc(alloc, CC_NE, pc, bs, bc_cost, .dispatch_bridge);
                cb.leaR64(R_RCX_TMP, R_R11, @intCast(k));
                if (k >= 63) {
                    cb.aluR32Imm(7, R_RCX_TMP, 64);
                    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                }
                cb.loadR64(R_RAX, R_RSI, sx.OFF_FN_CALL_READY_MASK);
                cb.btR64R64(R_RAX, R_RCX_TMP);
                try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
                cb.patchRel32Here(ok_z); cb.patchRel32Here(ok_hi); cb.patchRel32Here(ok_nr);
            }
        }
    }
    cb.loadR32(R_RCX_TMP, R_FS, sx.OFF_FS_RAS_DEPTH);
    cb.cmpR32Mem(R_RCX_TMP, R_FS, sx.OFF_FS_RAS_MAX_DEPTH);
    try cb.emitColdJcc(alloc, CC_AE, pc, bs, bc_cost, .dispatch_bridge);
    cb.leaR64(R_R10, R_VALS, caller_aligned * 8);
    if (cb.ras_step_shift == 0) {
        cb.loadU16z(R_RDX, R_RSI, sx.OFF_FN_REG_COUNT);
        cb.aluR32Imm(0, R_RDX, 1);
        cb.andR32Imm32(R_RDX, 0xFFFF_FFFE);
        cb.shlR64Imm8(R_RDX, 3);
        cb.addR64R64(R_RDX, R_R10);
        cb.loadR64(R_R9, R_FS, sx.OFF_FS_VM);
        cb.loadR64(R_RCX_TMP, R_R9, sx.OFF_VM_REG_SCALARS_LEN);
        cb.shlR64Imm8(R_RCX_TMP, 3);
        cb.addR64Mem(R_RCX_TMP, R_R9, sx.OFF_VM_REG_SCALARS_PTR);
        cb.cmpR64R64(R_RDX, R_RCX_TMP);
        try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    }
    cb.loadR64(R_RDX, R_RSI, sx.OFF_FN_BLK_PTR);
    cb.loadU16z(R_RDX, R_RDX, @offsetOf(BlockMeta, "phys_cost"));
    cb.aluR64Imm(0, R_RDX, @intCast(bc_cost));
    cb.addR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_OPS);
    cb.cmpR64Mem(R_RDX, R_FS, sx.OFF_FS_PHYS_LIMIT);
    try cb.emitColdJcc(alloc, CC_A, pc, bs, bc_cost, .dispatch_bridge);
    const sb_fix = try cb.emitMovImm64SelfFixup(alloc, R_RSI);
    cb.self_fixups.items[sb_fix].exact_off = 0;
    cb.movR32R32(sx.R_RBX, sx.R_RBX);
    cb.addR64R64(sx.R_RBX, R_RSI);
    cb.movR32R32(R_R9, R_R11);
    cb.leaR64(R_R11, R_TAGS, caller_aligned);
    cb.testR32R32(R_R9, R_R9);
    const no_env_copy = cb.jccRel32(CC_E);
    cb.loadR64(R_RAX, R_FS, sx.OFF_FS_STENCIL_SAVE_R9); cb.storeR64(R_R10, 0, R_RAX);
    cb.testR64R64(R_RAX, R_RAX); const env_null_tag = cb.jccRel32(CC_E);
    cb.storeImm8(R_R11, 0, @intFromEnum(ValTag.ref)); const env_tag_done = cb.jmpRel32();
    cb.patchRel32Here(env_null_tag); cb.storeImm8(R_R11, 0, @intFromEnum(ValTag.@"null"));
    cb.patchRel32Here(env_tag_done);
    cb.aluR64Imm(0, R_R10, 8); cb.aluR64Imm(0, R_R11, 1);
    cb.patchRel32Here(no_env_copy);
    var k: u16 = 0;
    while (k < argc) : (k += 1) {
        const sr: i32 = @intCast(arg_base + k);
        cb.loadR64(R_RAX, R_VALS, sr * 8);
        cb.storeR64(R_R10, @as(i32, k) * 8, R_RAX);
        if (arg_base + k >= func.param_count and arg_base + k < func.predecoded.entry_tags.len and func.predecoded.is_static_scalar.isSet(arg_base + k)) {
            cb.storeImm8(R_R11, @intCast(k), @intFromEnum(func.predecoded.entry_tags[arg_base + k]));
        } else {
            cb.loadU8z(R_RAX, R_TAGS, sr);
            cb.storeU8(R_R11, @intCast(k), R_RAX);
        }
    }
    cb.leaR64(R_R10, R_VALS, caller_aligned * 8);
    cb.leaR64(R_R11, R_TAGS, caller_aligned);
    cb.movImm64(R_R8, @as(u64, fn_idx) | (@as(u64, @intCast(pc)) << 32));
    cb.movImm32z(R_R9, dst);
    cb.addMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1);
    if (bc_cost != 0) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        cb.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        cb.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
    }
    cb.b(0xFF); cb.b(0xD3); // call *%rbx
    cb.subMem32Imm8Fs(sx.OFF_FS_RAS_DEPTH, 1);
    if (dst != 0xFFFF and dst != NO_REG8) {
        cb.storeR64(R_VALS, @as(i32, dst) * 8, R_RAX);
        cb.storeU8(R_TAGS, @intCast(dst), R_RDX);
    }
    const next_pc = pc + 1;
    if (next_pc < blocks.len) {
        cb.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        cb.aluR64Imm(0, R_RAX, @intCast(blocks[next_pc].phys_cost));
        cb.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try cb.emitRasMissJcc(alloc, CC_A, .{
            .patch_off = 0, .fn_idx = fn_idx, .bc_pc = @intCast(next_pc), .blk_start = @intCast(next_pc),
            .blk_cost = blocks[next_pc].phys_cost, .target_idx = 0, .arg_base = 0, .argc = 0, .dst = 0,
            .is_post_deopt = true, .deopt_tgt_pc = @intCast(next_pc),
        });
    }
}
