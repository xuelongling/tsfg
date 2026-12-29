// SPDX-License-Identifier: MIT
//! x86-64 Stencil 2.0 code buffer, SSE2 assembler, fixups, and intra-module thunks.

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
const sx = @import("stencil-x64.zig");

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
const BlockCache = sx.BlockCache;
const IslandSlot = sx.IslandSlot;
const HotHookCheckInfo = sx.HotHookCheckInfo;
const PinKind = sx.PinKind;
const PinnedGpr = sx.PinnedGpr;
const PinnedXmm = sx.PinnedXmm;
const FlushPlan = sx.FlushPlan;
const ColdTrailerKey = sx.ColdTrailerKey;
const ColdExitFixup = sx.ColdExitFixup;
const BcJumpFixup = sx.BcJumpFixup;
const SelfAddrFixup = sx.SelfAddrFixup;
const next_pc_u16 = sx.next_pc_u16;
const probeHotHookLayout = sx.probeHotHookLayout;
const probeHostHookLayout = sx.probeHostHookLayout;
const ISLAND_BYTES = sx.ISLAND_BYTES;
const SLAB_DEFAULT_BYTES = sx.SLAB_DEFAULT_BYTES;
const LOOP_GPR_POOL = sx.LOOP_GPR_POOL;
const LOOP_XMM_POOL = sx.LOOP_XMM_POOL;
const R_RAX = sx.R_RAX;
const R_CL_SCRATCH = sx.R_CL_SCRATCH;
const R_RCX_TMP = sx.R_RCX_TMP;
const R_RDX = sx.R_RDX;
const R_RBX = sx.R_RBX;
const R_RSI = sx.R_RSI;
const R_FS = sx.R_FS;
const R_R8 = sx.R_R8;
const R_R9 = sx.R_R9;
const R_R10 = sx.R_R10;
const R_R11 = sx.R_R11;
const R_IP = sx.R_IP;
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
const CC_GE = sx.CC_GE;
const CC_LE = sx.CC_LE;
const CC_G = sx.CC_G;

pub const StencilCodeBuf = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,
    cold_fixups: std.ArrayList(ColdExitFixup) = .empty,
    flush_plans: std.ArrayList(FlushPlan) = .empty,
    bc_fixups: std.ArrayList(BcJumpFixup) = .empty,
    self_fixups: std.ArrayList(SelfAddrFixup) = .empty,
    ras_call_fixups: std.ArrayList(sx.RasCallFixup) = .empty,
    ras_miss_fixups: std.ArrayList(sx.RasMissFixup) = .empty,
    active_flush_plan_idx: u32 = std.math.maxInt(u32),
    thunk_arr_span_get: u32 = std.math.maxInt(u32),
    thunk_arr_span_set: u32 = std.math.maxInt(u32),
    thunk_gcobj_field_get: u32 = std.math.maxInt(u32),
    thunk_gcobj_field_set: u32 = std.math.maxInt(u32),
    thunk_call_intra: u32 = std.math.maxInt(u32),
    thunk_ret_intra: u32 = std.math.maxInt(u32),
    fn_table_off: u32 = 0,
    fast_entry_table_off: u32 = 0,
    vm_resume_ras_guard_off: u32 = 0,
    vm_resume_ras_body_off: u32 = 0,
    vm_resume_ras_end: u32 = 0,
    resume_entry_helper_off: u32 = 0,
    resume_entry_helper_end: u32 = 0,
    ras_exit_fast_off: u32 = 0,
    ras_exit_stub_off: u32 = 0,
    ras_exit_stub_end: u32 = 0,
    ras_exit_desc_stub_off: u32 = 0,
    ras_exit_desc_stub_end: u32 = 0,
    ras_miss_desc_stub_off: u32 = 0,
    ras_miss_desc_stub_end: u32 = 0,
    norm_exit_desc_stub_off: u32 = 0,
    norm_exit_desc_stub_rsp_end: u32 = 0,
    norm_exit_desc_stub_end: u32 = 0,
    fix_ncold_calls: u32 = std.math.maxInt(u32),
    fix_ncold_descs: u32 = std.math.maxInt(u32),
    fix_rcold_calls: u32 = std.math.maxInt(u32),
    fix_rcold_descs: u32 = std.math.maxInt(u32),
    fix_rmiss_calls: u32 = std.math.maxInt(u32),
    fix_rmiss_descs: u32 = std.math.maxInt(u32),
    ras_step_shift: u8 = 0,
    in_ras: bool = false,
    ras_fn_idx: u32 = 0,
    ras_eligible: []const bool = &.{},
    fn_returns_ref: []const bool = &.{},
    fn_inline_ok: []const bool = &.{},
    fn_inline_cost: []const u16 = &.{},
    fn_inline_fuel: []const u16 = &.{},
    fn_inline_writes: []const u8 = &.{},
    inline_depth: u8 = 0,
    inline_active: [4]u32 = @splat(0xFFFF_FFFF),
    inline_mode: bool = false,
    inline_reg_base: u16 = 0,
    inline_bc_fixups: ?*std.ArrayList(BcJumpFixup) = null,
    inline_ret_jmps: ?*std.ArrayList(u32) = null,

    pub fn deinit(self: *StencilCodeBuf, alloc: std.mem.Allocator) void {
        self.cold_fixups.deinit(alloc);
        self.flush_plans.deinit(alloc);
        self.bc_fixups.deinit(alloc);
        self.self_fixups.deinit(alloc);
        self.ras_call_fixups.deinit(alloc);
        self.ras_miss_fixups.deinit(alloc);
    }

    pub inline fn b(self: *StencilCodeBuf, v: u8) void {
        const p = self.pos;
        if (p < self.buf.len) self.buf.ptr[p] = v else self.overflow = true;
        self.pos = p + 1;
    }

    pub inline fn i32le(self: *StencilCodeBuf, v: i32) void {
        const p = self.pos;
        if (p + 4 <= self.buf.len) std.mem.writeInt(i32, self.buf.ptr[p..][0..4], v, .little) else self.overflow = true;
        self.pos = p + 4;
    }

    pub inline fn u32le(self: *StencilCodeBuf, v: u32) void {
        const p = self.pos;
        if (p + 4 <= self.buf.len) std.mem.writeInt(u32, self.buf.ptr[p..][0..4], v, .little) else self.overflow = true;
        self.pos = p + 4;
    }

    pub inline fn u64le(self: *StencilCodeBuf, v: u64) void {
        const p = self.pos;
        if (p + 8 <= self.buf.len) std.mem.writeInt(u64, self.buf.ptr[p..][0..8], v, .little) else self.overflow = true;
        self.pos = p + 8;
    }

    inline fn put(self: *StencilCodeBuf, bytes: []const u8) void {
        const p = self.pos;
        if (p + bytes.len <= self.buf.len) @memcpy(self.buf.ptr[p..][0..bytes.len], bytes) else self.overflow = true;
        self.pos = p + bytes.len;
    }

    inline fn writeDispFast(ptr: [*]u8, pos: usize, reg: u8, base: u8, disp: i32) usize {
        const p = pos;
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        if (base_lo == 4) {
            if (disp == 0) { ptr[p] = (reg_lo << 3) | 4; ptr[p + 1] = 0x24; return p + 2; }
            if (disp >= -128 and disp <= 127) { ptr[p] = 0x40 | (reg_lo << 3) | 4; ptr[p + 1] = 0x24; ptr[p + 2] = @bitCast(@as(i8, @intCast(disp))); return p + 3; }
            ptr[p] = 0x80 | (reg_lo << 3) | 4; ptr[p + 1] = 0x24; std.mem.writeInt(i32, ptr[p + 2 ..][0..4], disp, .little); return p + 6;
        }
        if (disp == 0) {
            if (base_lo == 5) { ptr[p] = 0x40 | (reg_lo << 3) | 5; ptr[p + 1] = 0; return p + 2; }
            ptr[p] = (reg_lo << 3) | base_lo; return p + 1;
        }
        if (disp >= -128 and disp <= 127) { ptr[p] = 0x40 | (reg_lo << 3) | base_lo; ptr[p + 1] = @bitCast(@as(i8, @intCast(disp))); return p + 2; }
        ptr[p] = 0x80 | (reg_lo << 3) | base_lo; std.mem.writeInt(i32, ptr[p + 1 ..][0..4], disp, .little); return p + 5;
    }

    pub inline fn rexOpt(self: *StencilCodeBuf, w: u1, reg: u8, idx: u8, rm: u8, force: bool) void {
        const v: u8 = 0x40 | (@as(u8, w) << 3) | ((reg >> 3) << 2) | ((idx >> 3) << 1) | (rm >> 3);
        if (force or v != 0x40) self.b(v);
    }

    pub inline fn modrmDisp(self: *StencilCodeBuf, reg: u8, base: u8, disp: i32) void {
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        if (base_lo == 4) {
            // %rsp / %r12 require SIB byte 0x24 (scale=0, index=4 [none], base=4).
            if (disp == 0) {
                self.b((reg_lo << 3) | 4); self.b(0x24);
            } else if (disp >= -128 and disp <= 127) {
                self.b(0x40 | (reg_lo << 3) | 4); self.b(0x24); self.b(@bitCast(@as(i8, @intCast(disp))));
            } else {
                self.b(0x80 | (reg_lo << 3) | 4); self.b(0x24);
                self.i32le(disp);
            }
            return;
        }
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 must use Mod 01 + disp8=0x00 (Mod 00 rm=5 is RIP-relative).
                self.b(0x40 | (reg_lo << 3) | base_lo); self.b(0x00);
            } else {
                self.b((reg_lo << 3) | base_lo);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | base_lo); self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | base_lo);
            self.i32le(disp);
        }
    }

    pub inline fn modrmSibDisp(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void {
        std.debug.assert(idx != 4);
        const reg_lo = reg & 7;
        const base_lo = base & 7;
        const sib: u8 = (@as(u8, scale_shift) << 6) | ((idx & 7) << 3) | base_lo;
        if (disp == 0) {
            if (base_lo == 5) {
                // %rbp / %r13 with disp=0 in SIB form must use Mod 01 + disp8=0x00.
                self.b(0x40 | (reg_lo << 3) | 4); self.b(sib); self.b(0x00);
            } else {
                self.b((reg_lo << 3) | 4); self.b(sib);
            }
        } else if (disp >= -128 and disp <= 127) {
            self.b(0x40 | (reg_lo << 3) | 4); self.b(sib); self.b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.b(0x80 | (reg_lo << 3) | 4); self.b(sib);
            self.i32le(disp);
        }
    }

    pub inline fn modrmSib(self: *StencilCodeBuf, reg: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.modrmSibDisp(reg, base, idx, scale_shift, 0);
    }

    // GPR moves / loads / stores (single bounds check per insn)
    inline fn memOp(self: *StencilCodeBuf, w: u1, op_b: u8, reg: u8, base: u8, disp: i32, force: bool) void {
        const p = self.pos;
        if (p + 8 <= self.buf.len) {
            const ptr = self.buf.ptr;
            var q = p;
            const rex: u8 = 0x40 | (@as(u8, w) << 3) | ((reg >> 3) << 2) | (base >> 3);
            if (force or rex != 0x40) { ptr[q] = rex; q += 1; }
            ptr[q] = op_b; q += 1;
            self.pos = writeDispFast(ptr, q, reg, base, disp);
        } else {
            self.overflow = true; self.pos = p + 8;
        }
    }
    pub fn loadR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void { self.memOp(1, 0x8B, dst, base, disp, true); }
    pub fn storeR64(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void { self.memOp(1, 0x89, src, base, disp, true); }
    pub fn loadR32(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void { self.memOp(0, 0x8B, dst, base, disp, false); }
    pub fn storeR32(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void { self.memOp(0, 0x89, src, base, disp, false); }
    pub fn storeU8(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void { self.memOp(0, 0x88, src, base, disp, src >= 4); }
    pub fn leaR64(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void { self.memOp(1, 0x8D, dst, base, disp, true); }
    pub fn storeR16(self: *StencilCodeBuf, base: u8, disp: i32, src: u8) void {
        self.b(0x66); self.memOp(0, 0x89, src, base, disp, false);
    }
    pub fn loadU8z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        const p = self.pos;
        if (p + 9 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            const rex: u8 = 0x40 | ((dst >> 3) << 2) | (base >> 3);
            if (rex != 0x40) { ptr[q] = rex; q += 1; }
            ptr[q] = 0x0F; ptr[q + 1] = 0xB6; q += 2;
            self.pos = writeDispFast(ptr, q, dst, base, disp);
        } else { self.overflow = true; self.pos = p + 9; }
    }
    pub fn loadU16z(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void {
        const p = self.pos;
        if (p + 9 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            const rex: u8 = 0x40 | ((dst >> 3) << 2) | (base >> 3);
            if (rex != 0x40) { ptr[q] = rex; q += 1; }
            ptr[q] = 0x0F; ptr[q + 1] = 0xB7; q += 2;
            self.pos = writeDispFast(ptr, q, dst, base, disp);
        } else { self.overflow = true; self.pos = p + 9; }
    }
    pub fn storeImm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        const p = self.pos;
        if (p + 9 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            if (base >= 8) { ptr[q] = 0x41; q += 1; }
            ptr[q] = 0xC6; q = writeDispFast(ptr, q + 1, 0, base, disp); ptr[q] = imm; self.pos = q + 1;
        } else { self.overflow = true; self.pos = p + 9; }
    }
    pub fn storeImm16(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void {
        self.b(0x66); self.rexOpt(0, 0, 0, base, false); self.b(0xC7); self.modrmDisp(0, base, disp);
        self.b(@truncate(imm)); self.b(@truncate(imm >> 8));
    }
    pub fn storeImm32_64(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
        const p = self.pos;
        if (p + 12 <= self.buf.len) {
            const ptr = self.buf.ptr; ptr[p] = 0x48 | (base >> 3); ptr[p + 1] = 0xC7;
            const q = writeDispFast(ptr, p + 2, 0, base, disp);
            std.mem.writeInt(i32, ptr[q..][0..4], imm, .little); self.pos = q + 4;
        } else { self.overflow = true; self.pos = p + 12; }
    }
    pub fn storeImm32_32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        const p = self.pos;
        if (p + 12 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            if (base >= 8) { ptr[q] = 0x41; q += 1; }
            ptr[q] = 0xC7; q = writeDispFast(ptr, q + 1, 0, base, disp);
            std.mem.writeInt(u32, ptr[q..][0..4], imm, .little); self.pos = q + 4;
        } else { self.overflow = true; self.pos = p + 12; }
    }
    pub fn movImm32z(self: *StencilCodeBuf, dst: u8, imm: u32) void {
        if (imm == 0) { self.xorR32R32(dst, dst); return; }
        const p = self.pos;
        if (p + 6 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            if (dst >= 8) { ptr[q] = 0x41; q += 1; }
            ptr[q] = 0xB8 | (dst & 7); std.mem.writeInt(u32, ptr[q + 1 ..][0..4], imm, .little); self.pos = q + 5;
        } else { self.overflow = true; self.pos = p + 6; }
    }
    pub fn movImm64(self: *StencilCodeBuf, dst: u8, imm: u64) void {
        const p = self.pos;
        if (p + 10 <= self.buf.len) {
            const ptr = self.buf.ptr; ptr[p] = 0x48 | (dst >> 3); ptr[p + 1] = 0xB8 | (dst & 7);
            std.mem.writeInt(u64, ptr[p + 2 ..][0..8], imm, .little); self.pos = p + 10;
        } else { self.overflow = true; self.pos = p + 10; }
    }
    pub fn movR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        const p = self.pos;
        if (p + 3 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            const rex: u8 = 0x40 | ((src >> 3) << 2) | (dst >> 3);
            if (rex != 0x40) { ptr[q] = rex; q += 1; }
            ptr[q] = 0x89; ptr[q + 1] = 0xC0 | ((src & 7) << 3) | (dst & 7); self.pos = q + 2;
        } else { self.overflow = true; self.pos = p + 3; }
    }
    pub fn movR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void {
        if (dst == src) return;
        const p = self.pos;
        if (p + 3 <= self.buf.len) {
            const ptr = self.buf.ptr;
            ptr[p] = 0x48 | ((src >> 3) << 2) | (dst >> 3);
            ptr[p + 1] = 0x89; ptr[p + 2] = 0xC0 | ((src & 7) << 3) | (dst & 7); self.pos = p + 3;
        } else { self.overflow = true; self.pos = p + 3; }
    }
    pub fn leaR64Idx(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2, disp: i32) void { self.rexOpt(1, dst, idx, base, true); self.b(0x8D); self.modrmSibDisp(dst, base, idx, scale_shift, disp); }
    pub fn cmpMem16Imm(self: *StencilCodeBuf, base: u8, disp: i32, imm: u16) void { self.b(0x66); self.rexOpt(0, 0, 0, base, false); self.b(0x81); self.modrmDisp(7, base, disp); self.b(@truncate(imm)); self.b(@truncate(imm >> 8)); }
    pub fn loadIdxR32(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void { self.rexOpt(0, dst, idx, base, false); self.b(0x8B); self.modrmSib(dst, base, idx, 2); }
    pub fn loadIdxR64(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void { self.rexOpt(1, dst, idx, base, true); self.b(0x8B); self.modrmSib(dst, base, idx, 3); }
    pub fn loadIdxU8z(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8) void { self.rexOpt(0, dst, idx, base, false); self.b(0x0F); self.b(0xB6); self.modrmSib(dst, base, idx, 0); }
    pub fn storeIdxR32(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void { self.rexOpt(0, src, idx, base, false); self.b(0x89); self.modrmSib(src, base, idx, 2); }
    pub fn storeIdxR64(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void { self.rexOpt(1, src, idx, base, true); self.b(0x89); self.modrmSib(src, base, idx, 3); }
    pub fn storeIdxU8(self: *StencilCodeBuf, base: u8, idx: u8, src: u8) void { self.rexOpt(0, src, idx, base, src >= 4); self.b(0x88); self.modrmSib(src, base, idx, 0); }

    // ALU (fast single-bounds-check encoders for hottest ops)
    pub fn aluR32Mem(self: *StencilCodeBuf, op_byte: u8, dst: u8, base: u8, disp: i32) void { self.memOp(0, op_byte, dst, base, disp, false); }
    pub fn aluR32Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        const p = self.pos;
        if (p + 7 <= self.buf.len) {
            const ptr = self.buf.ptr; var q = p;
            if (dst >= 8) { ptr[q] = 0x41; q += 1; }
            if (imm >= -128 and imm <= 127) { ptr[q] = 0x83; ptr[q + 1] = 0xC0 | (ext << 3) | (dst & 7); ptr[q + 2] = @bitCast(@as(i8, @intCast(imm))); self.pos = q + 3; } else { ptr[q] = 0x81; ptr[q + 1] = 0xC0 | (ext << 3) | (dst & 7); std.mem.writeInt(i32, ptr[q + 2 ..][0..4], imm, .little); self.pos = q + 6; }
        } else { self.overflow = true; self.pos = p + 7; }
    }
    pub fn aluR64Imm(self: *StencilCodeBuf, ext: u8, dst: u8, imm: i32) void {
        const p = self.pos;
        if (p + 7 <= self.buf.len) {
            const ptr = self.buf.ptr; ptr[p] = 0x48 | (dst >> 3);
            if (imm >= -128 and imm <= 127) { ptr[p + 1] = 0x83; ptr[p + 2] = 0xC0 | (ext << 3) | (dst & 7); ptr[p + 3] = @bitCast(@as(i8, @intCast(imm))); self.pos = p + 4; } else { ptr[p + 1] = 0x81; ptr[p + 2] = 0xC0 | (ext << 3) | (dst & 7); std.mem.writeInt(i32, ptr[p + 3 ..][0..4], imm, .little); self.pos = p + 7; }
        } else { self.overflow = true; self.pos = p + 7; }
    }
    pub fn addR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(1, src, 0, dst, true); self.b(0x01); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn addR64Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void { self.memOp(1, 0x03, dst, base, disp, true); }
    pub fn subR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(0, src, 0, dst, false); self.b(0x29); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn imulR32Mem(self: *StencilCodeBuf, dst: u8, base: u8, disp: i32) void { self.rexOpt(0, dst, 0, base, false); self.b(0x0F); self.b(0xAF); self.modrmDisp(dst, base, disp); }
    pub fn imulR32Imm(self: *StencilCodeBuf, dst: u8, imm: i32) void { self.rexOpt(0, dst, 0, dst, false); if (imm >= -128 and imm <= 127) { self.b(0x6B); self.b(0xC0 | ((dst & 7) << 3) | (dst & 7)); self.b(@bitCast(@as(i8, @intCast(imm)))); } else { self.b(0x69); self.b(0xC0 | ((dst & 7) << 3) | (dst & 7)); self.i32le(imm); } }
    pub fn imulR64Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void { self.rexOpt(1, dst, 0, src, true); if (imm >= -128 and imm <= 127) { self.b(0x6B); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); self.b(@bitCast(@as(i8, @intCast(imm)))); } else { self.b(0x69); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); self.i32le(imm); } }
    pub fn negR32(self: *StencilCodeBuf, r: u8) void { self.rexOpt(0, 0, 0, r, false); self.b(0xF7); self.b(0xD8 | (r & 7)); }
    pub fn xorR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(0, src, 0, dst, false); self.b(0x31); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn xorR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(1, src, 0, dst, true); self.b(0x31); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn orR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(1, src, 0, dst, true); self.b(0x09); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn andR64R64(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(1, src, 0, dst, true); self.b(0x21); self.b(0xC0 | ((src & 7) << 3) | (dst & 7)); }
    pub fn btR64R64(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void { self.rexOpt(1, bit_r, 0, base_r, true); self.b(0x0F); self.b(0xA3); self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7)); }
    pub fn jmpIsland(self: *StencilCodeBuf, slot: IslandSlot) void { self.b(0xE9); self.i32le(@intCast(@as(i64, @intCast(@as(usize, @intFromEnum(slot)) * 16)) - (@as(i64, @intCast(self.pos)) + 4))); }
    pub fn loadIdxR64Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void { self.rexOpt(1, dst, idx, base, true); self.b(0x8B); self.modrmSib(dst, base, idx, scale_shift); }
    pub fn loadIdxR32Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void { self.rexOpt(0, dst, idx, base, false); self.b(0x8B); self.modrmSib(dst, base, idx, scale_shift); }
    pub fn loadIdxU8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void { self.rexOpt(0, dst, idx, base, false); self.b(0x0F); self.b(0xB6); self.modrmSib(dst, base, idx, scale_shift); }
    pub fn loadIdxI8Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void { self.rexOpt(0, dst, idx, base, false); self.b(0x0F); self.b(0xBE); self.modrmSib(dst, base, idx, scale_shift); }
    pub fn loadIdxU16Scale(self: *StencilCodeBuf, dst: u8, base: u8, idx: u8, scale_shift: u2) void { self.rexOpt(0, dst, idx, base, false); self.b(0x0F); self.b(0xB7); self.modrmSib(dst, base, idx, scale_shift); }
    pub fn storeIdxR32Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void { self.rexOpt(0, src, idx, base, false); self.b(0x89); self.modrmSib(src, base, idx, scale_shift); }
    pub fn storeIdxU16Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void { self.b(0x66); self.rexOpt(0, src, idx, base, false); self.b(0x89); self.modrmSib(src, base, idx, scale_shift); }
    pub fn bswapR32(self: *StencilCodeBuf, r: u8) void { self.rexOpt(0, 0, 0, r, false); self.b(0x0F); self.b(0xC8 | (r & 7)); }
    pub fn rolR16Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void { self.b(0x66); self.rexOpt(0, 0, 0, r, false); self.b(0xC1); self.b(0xC0 | (r & 7)); self.b(imm); }
    pub fn movsxI8R32(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(0, dst, 0, src, src >= 4); self.b(0x0F); self.b(0xBE); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); }
    pub fn movsxI16R32(self: *StencilCodeBuf, dst: u8, src: u8) void { self.rexOpt(0, dst, 0, src, false); self.b(0x0F); self.b(0xBF); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); }
    pub fn storeIdxU8Scale(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, src: u8) void { self.rexOpt(0, src, idx, base, src >= 4); self.b(0x88); self.modrmSib(src, base, idx, scale_shift); }
    pub fn andR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void { self.aluR32Imm(4, r, @bitCast(imm)); }
    pub fn cmpR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void { self.rexOpt(0, b_r, 0, a, false); self.b(0x39); self.b(0xC0 | ((b_r & 7) << 3) | (a & 7)); }
    pub fn cmpR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void { self.rexOpt(1, b_r, 0, a, true); self.b(0x39); self.b(0xC0 | ((b_r & 7) << 3) | (a & 7)); }
    pub fn cmpR64Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void { self.memOp(1, 0x3B, a, base, disp, true); }
    pub fn cmpR32Mem(self: *StencilCodeBuf, a: u8, base: u8, disp: i32) void { self.memOp(0, 0x3B, a, base, disp, false); }
    pub fn cmpMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: i32) void {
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
    pub fn cmpMem32Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x81);
        self.modrmDisp(7, base, disp);
        self.u32le(imm);
    }
    pub fn cmpMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0x80);
        self.modrmDisp(7, base, disp);
        self.b(imm);
    }
    pub fn testR64R64(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(1, b_r, 0, a, true);
        self.b(0x85); self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn testR32R32(self: *StencilCodeBuf, a: u8, b_r: u8) void {
        self.rexOpt(0, b_r, 0, a, false);
        self.b(0x85); self.b(0xC0 | ((b_r & 7) << 3) | (a & 7));
    }
    pub fn testMem64Imm32(self: *StencilCodeBuf, base: u8, disp: i32, imm: u32) void {
        // 32-bit operand width prevents imm32 sign-extension (e.g. 0x8000_0000 -> 0xFFFF_FFFF_8000_0000)
        // from bleeding into the adjacent 32-bit field (such as GcObject.type_id).
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xF7);
        self.modrmDisp(0, base, disp);
        self.u32le(imm);
    }
    pub fn testR32Imm32(self: *StencilCodeBuf, r: u8, imm: u32) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xF7); self.b(0xC0 | (r & 7));
        self.u32le(imm);
    }
    pub fn testMem8Imm8(self: *StencilCodeBuf, base: u8, disp: i32, imm: u8) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xF6);
        self.modrmDisp(0, base, disp);
        self.b(imm);
    }
    pub fn btR32R32(self: *StencilCodeBuf, base_r: u8, bit_r: u8) void {
        self.rexOpt(0, bit_r, 0, base_r, false);
        self.b(0x0F); self.b(0xA3); self.b(0xC0 | ((bit_r & 7) << 3) | (base_r & 7));
    }
    pub fn shrR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1); self.b(0xE8 | (r & 7)); self.b(imm);
    }
    pub fn shlR64Imm8(self: *StencilCodeBuf, r: u8, imm: u8) void {
        self.rexOpt(1, 0, 0, r, true);
        self.b(0xC1); self.b(0xE0 | (r & 7)); self.b(imm);
    }
    pub fn shiftR32Cl(self: *StencilCodeBuf, ext: u8, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xD3); self.b(0xC0 | (ext << 3) | (r & 7));
    }
    pub fn setccR8(self: *StencilCodeBuf, set_cc: u8, dst: u8) void {
        self.rexOpt(0, 0, 0, dst, dst >= 4);
        self.b(0x0F); self.b(set_cc); self.b(0xC0 | (dst & 7));
    }
    pub fn cmovccR32R32(self: *StencilCodeBuf, cmov_cc: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(cmov_cc); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn jmpReg(self: *StencilCodeBuf, r: u8) void {
        self.rexOpt(0, 0, 0, r, false);
        self.b(0xFF); self.b(0xE0 | (r & 7));
    }
    pub fn jmpMem64(self: *StencilCodeBuf, base: u8, disp: i32) void {
        self.rexOpt(0, 0, 0, base, false);
        self.b(0xFF);
        self.modrmDisp(4, base, disp);
    }
    pub fn leaRipRel(self: *StencilCodeBuf, dst: u8) u32 {
        self.rexOpt(1, dst, 0, 0, true);
        self.b(0x8D); self.b(0x05 | ((dst & 7) << 3));
        const po: u32 = @intCast(self.pos);
        self.i32le(0);
        return po;
    }
    pub fn jmpRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE9);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    pub fn callRel32Off(self: *StencilCodeBuf, tgt_off: u32) void {
        self.b(0xE8);
        const rel: i64 = @as(i64, tgt_off) - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
    pub fn retInsn(self: *StencilCodeBuf) void {
        self.b(0xC3);
    }

    // Full REX-aware SSE2 encoders (zero AVX, zero FMA, x86_64_v2-safe, xmm0..xmm15!)
    pub fn ssePsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn ssePsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F);
        self.b(0x29); // movaps [base+disp], xmm
        self.modrmDisp(xmm, base, disp);
    }
    pub fn ssePsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(op_byte); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn shufPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0xC6); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); self.b(imm);
    }
    pub fn cmpPsRR(self: *StencilCodeBuf, dst: u8, src: u8, imm: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0xC2); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); self.b(imm);
    }
    pub fn ssePdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0x66);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(op_byte); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn sseSdMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSdIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F); self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSdStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSdStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F); self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSdRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(op_byte); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn ucomisdRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.b(0x66);
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F); self.b(0x2E); self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    pub fn ucomisdMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsMem(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, disp: i32) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(op_byte);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsIdx(self: *StencilCodeBuf, op_byte: u8, xmm: u8, base: u8, idx: u8, scale_shift: u2) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F); self.b(op_byte);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSsStore(self: *StencilCodeBuf, base: u8, disp: i32, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(0x11);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn sseSsStoreIdx(self: *StencilCodeBuf, base: u8, idx: u8, scale_shift: u2, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, idx, base, false);
        self.b(0x0F); self.b(0x11);
        self.modrmSib(xmm, base, idx, scale_shift);
    }
    pub fn sseSsRR(self: *StencilCodeBuf, op_byte: u8, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(op_byte); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn ucomissRR(self: *StencilCodeBuf, a: u8, b_x: u8) void {
        self.rexOpt(0, a, 0, b_x, false);
        self.b(0x0F); self.b(0x2E); self.b(0xC0 | ((a & 7) << 3) | (b_x & 7));
    }
    pub fn ucomissMem(self: *StencilCodeBuf, xmm: u8, base: u8, disp: i32) void {
        self.rexOpt(0, xmm, 0, base, false);
        self.b(0x0F); self.b(0x2E);
        self.modrmDisp(xmm, base, disp);
    }
    pub fn movqXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F); self.b(0x6E); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movqGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F); self.b(0x7E); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movdXmmFromGpr(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F); self.b(0x6E); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn movdGprFromXmm(self: *StencilCodeBuf, gpr: u8, xmm: u8) void {
        self.b(0x66);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F); self.b(0x7E); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2sdR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F); self.b(0x2A); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2sdR64(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF2);
        self.rexOpt(1, xmm, 0, gpr, true);
        self.b(0x0F); self.b(0x2A); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsi2ssR32(self: *StencilCodeBuf, xmm: u8, gpr: u8) void {
        self.b(0xF3);
        self.rexOpt(0, xmm, 0, gpr, false);
        self.b(0x0F); self.b(0x2A); self.b(0xC0 | ((xmm & 7) << 3) | (gpr & 7));
    }
    pub fn cvtsd2ssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0x5A); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn cvtss2sdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0x5A); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn cvttss2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F); self.b(0x2C); self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    pub fn cvttsd2siR32(self: *StencilCodeBuf, dst: u8, xmm: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, xmm, false);
        self.b(0x0F); self.b(0x2C); self.b(0xC0 | ((dst & 7) << 3) | (xmm & 7));
    }
    pub fn sqrtsdRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF2);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0x51); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn sqrtssRR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.b(0xF3);
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0x51); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn addR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x01); self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn andR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x21); self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn orR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x09); self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn xorR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, src, 0, dst, false);
        self.b(0x31); self.b(0xC0 | ((src & 7) << 3) | (dst & 7));
    }
    pub fn imulR32RR(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0xAF); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn imulR32R32Imm(self: *StencilCodeBuf, dst: u8, src: u8, imm: i32) void {
        self.rexOpt(0, dst, 0, src, false);
        if (imm >= -128 and imm <= 127) {
            self.b(0x6B); self.b(0xC0 | ((dst & 7) << 3) | (src & 7)); self.b(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.b(0x69); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
            self.i32le(imm);
        }
    }
    pub fn bsrR32R32(self: *StencilCodeBuf, dst: u8, src: u8) void {
        self.rexOpt(0, dst, 0, src, false);
        self.b(0x0F); self.b(0xBD); self.b(0xC0 | ((dst & 7) << 3) | (src & 7));
    }
    pub fn idivR32(self: *StencilCodeBuf, divisor: u8) void {
        self.rexOpt(0, 0, 0, divisor, false);
        self.b(0xF7); self.b(0xF8 | (divisor & 7));
    }
    pub fn pushR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x50 | (r & 7));
    }
    pub fn popR64(self: *StencilCodeBuf, r: u8) void {
        if (r >= 8) self.b(0x41);
        self.b(0x58 | (r & 7));
    }
    pub fn canonF64XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomisdRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm64(R_RAX, types.CANON_NAN_F64);
        self.movqXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    pub fn canonF32XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
        self.ucomissRR(xr, xr);
        self.b(0x7B); // jnp rel8
        const j_off = self.pos;
        self.b(0);
        self.movImm32z(R_RAX, types.CANON_NAN_F32);
        self.movdXmmFromGpr(xr, R_RAX);
        if (j_off < self.buf.len) self.buf[j_off] = @intCast(self.pos - (j_off + 1));
    }
    pub fn canonVec4XmmInPlace(self: *StencilCodeBuf, xr: u8) void {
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
    pub fn emitFlushPlan(self: *StencilCodeBuf, plan: *const FlushPlan) void {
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
            if (!plan.has_vregs_base_r10) self.loadR64(vr, R_FS, sx.OFF_FS_VREGS);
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
                self.loadR64(R_R9, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                var pi: usize = 0;
                while (pi < plan.pack_len) : (pi += 1) {
                    const pbc = plan.pack_bc[pi];
                    if (pbc == NO_REG8) continue;
                    self.movR64R64(R_RAX, R_R9);
                    if (plan.pack_vidx[pi] != 0) self.aluR64Imm(0, R_RAX, plan.pack_vidx[pi]);
                    self.b(0x48); self.b(0x0F); self.b(0xBA); self.b(0xE8);
                    self.b(63); // btsq $63, %rax
                    self.storeR64(R_VALS, @as(i32, pbc) * 8, R_RAX); self.storeImm8(R_TAGS, @intCast(pbc), plan.pack_tag[pi]);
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
                self.loadR64(R_RAX, R_FS, sx.OFF_FS_CUR_VREG_BASE);
                if (x.v_idx != 0) self.aluR64Imm(0, R_RAX, x.v_idx);
                // btsq $63, %rax (sets VREG_INLINE_BIT with zero scratch register clobber!)
                self.b(0x48); self.b(0x0F); self.b(0xBA); self.b(0xE8); self.b(63);
                self.storeR64(R_VALS, @as(i32, x.bc_reg) * 8, R_RAX);
                self.storeImm8(R_TAGS, @intCast(x.bc_reg), @intFromEnum(x.kind.toValTag()));
            }
        }
    }
    pub fn canonF64Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF64XmmInPlace(0);
        self.sseSdStore(R_VALS, dst_disp, 0);
    }
    pub fn canonF32Xmm0AndStore(self: *StencilCodeBuf, dst_disp: i32) void {
        self.canonF32XmmInPlace(0);
        self.movdGprFromXmm(R_RAX, 0);
        self.storeR64(R_VALS, dst_disp, R_RAX);
    }
    pub fn emitSseArithStepF64(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdMem(opb, xmm, R_VALS, disp);
    }
    pub fn emitSseArithStepF32(self: *StencilCodeBuf, ak: ArithKind, xmm: u8, disp: i32) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsMem(opb, xmm, R_VALS, disp);
    }
    pub fn emitSseArithStepF64RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f64 => 0x58,
            .sub_f64 => 0x5C,
            else => 0x59,
        };
        self.sseSdRR(opb, dst, src);
    }
    pub fn emitSseArithStepF32RR(self: *StencilCodeBuf, ak: ArithKind, dst: u8, src: u8) void {
        const opb: u8 = switch (ak) {
            .add_f32 => 0x58,
            .sub_f32 => 0x5C,
            else => 0x59,
        };
        self.sseSsRR(opb, dst, src);
    }
    pub fn emitMovImm64SelfFixup(self: *StencilCodeBuf, alloc: std.mem.Allocator, dst: u8) !usize {
        self.rexOpt(1, 0, 0, dst, true);
        self.b(0xB8 | (dst & 7));
        const po: u32 = @intCast(self.pos);
        self.u64le(0);
        try self.self_fixups.append(alloc, .{ .patch_off = po, .exact_off = 0 });
        return self.self_fixups.items.len - 1;
    }
    pub fn canonF64RaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movq %rax, %xmm0; ucomisd %xmm0, %xmm0; jnp +10; movabsq $CANON_NAN_F64, %rax
        self.b(0x66); self.b(0x48); self.b(0x0F); self.b(0x6E); self.b(0xC0); self.b(0x66); self.b(0x0F); self.b(0x2E);
        self.b(0xC0); self.b(0x7B); self.b(0x0A);
        self.movImm64(R_RAX, types.CANON_NAN_F64); self.storeIdxR64(base, idx, R_RAX);
    }
    pub fn canonF32EaxToMem(self: *StencilCodeBuf, base: u8, idx: u8) void {
        // movd %eax, %xmm0; ucomiss %xmm0, %xmm0; jnp +5; movl $CANON_NAN_F32, %eax
        self.b(0x66); self.b(0x0F); self.b(0x6E); self.b(0xC0); self.b(0x0F); self.b(0x2E); self.b(0xC0); self.b(0x7B);
        self.b(0x05);
        self.movImm32z(R_RAX, types.CANON_NAN_F32); self.storeIdxR32(base, idx, R_RAX);
    }

    pub fn emitLeafThunks(self: *StencilCodeBuf) void {
        self.emitLeafThunksFiltered(true, true, true);
    }

    pub fn emitLeafThunksFiltered(self: *StencilCodeBuf, need_arr: bool, need_obj_get: bool, need_obj_set: bool) void {
        if (!need_arr and !need_obj_get and !need_obj_set) return;
        while ((self.pos & 15) != 0) self.b(0x90);
        const C = struct {
            const meta = blk: {
                @setEvalBranchQuota(500_000);
                var tmp: [4096]u8 = @splat(0);
                var tc = StencilCodeBuf{ .buf = tmp[0..], .pos = 0 };
                tc.emitLeafThunksUncached();
                if (tc.overflow or tc.pos > tmp.len) @compileError("leaf thunks exceed 4096 B");
                break :blk .{
                    .len = tc.pos,
                    .off_arr_get = tc.thunk_arr_span_get,
                    .off_arr_set = tc.thunk_arr_span_set,
                    .off_obj_get = tc.thunk_gcobj_field_get,
                    .off_obj_set = tc.thunk_gcobj_field_set,
                };
            };
            const bytes: [meta.len]u8 = blk: {
                @setEvalBranchQuota(500_000);
                var tmp: [4096]u8 = @splat(0);
                var tc = StencilCodeBuf{ .buf = tmp[0..], .pos = 0 };
                tc.emitLeafThunksUncached();
                break :blk tmp[0..meta.len].*;
            };
        };
        if (need_arr) {
            while ((self.pos & 15) != 0) self.b(0x90);
            const ab = C.bytes[C.meta.off_arr_get..C.meta.off_obj_get];
            const base: u32 = @intCast(self.pos);
            self.put(ab);
            self.thunk_arr_span_get = base;
            self.thunk_arr_span_set = base + (C.meta.off_arr_set - C.meta.off_arr_get);
        }
        if (need_obj_get) {
            while ((self.pos & 15) != 0) self.b(0x90);
            const gb = C.bytes[C.meta.off_obj_get..C.meta.off_obj_set];
            self.thunk_gcobj_field_get = @intCast(self.pos);
            self.put(gb);
        }
        if (need_obj_set) {
            while ((self.pos & 15) != 0) self.b(0x90);
            const sb = C.bytes[C.meta.off_obj_set..C.meta.len];
            self.thunk_gcobj_field_set = @intCast(self.pos);
            self.put(sb);
        }
    }

    fn emitLeafThunksUncached(self: *StencilCodeBuf) void {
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
        self.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m2 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const g_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const g_m3 = self.jccRel32(CC_NE);
        // Span<T> / ReadSpan<T>
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const g_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, 2);
        const g_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, 1);
        const g_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, sx.OFF_OBJ_SCALARS_PTR);
        self.testMem64Imm32(R_R11, 8, 1); // live bit
        const g_m7 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, 0); // start | (len << 32)
        self.movR32R32(R_R11, R_RAX); // start (zero-ext)
        self.movqXmmFromGpr(1, R_R11); // xmm1 = start
        self.shrR64Imm8(R_RAX, 32); // len (zero-ext)
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const g_m8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const g_m9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m10 = self.jccRel32(CC_NE);
        // Check idx < len
        self.movqGprFromXmm(R_R11, 0);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m11 = self.jccRel32(CC_AE);
        // Check start + len <= arr.aux_u32
        self.movqGprFromXmm(R_R11, 1);
        self.addR64R64(R_RAX, R_R11); self.loadR32(R_R11, R_R10, sx.OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const g_m12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11
        self.movqGprFromXmm(R_R11, 1);
        self.movqGprFromXmm(R_RAX, 0);
        self.addR64R64(R_R11, R_RAX);
        const g_have_arr = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(g_is_arr);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const g_m13 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, sx.OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const g_m14 = self.jccRel32(CC_AE);
        // Have validated (%r10 = arr, %r11 = eff_idx)
        self.patchRel32Here(g_have_arr);
        self.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64);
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
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR); self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.ref)); self.movImm32z(R_R11, @intFromEnum(ValTag.@"null"));
        self.testR64R64(R_RAX, R_RAX);
        self.cmovccR32R32(0x44, R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // i32
        self.patchRel32Here(gk_i32);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.i32)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(gk_u32);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(gk_f32);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxR32(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f32)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(gk_f64);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxR64(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.f64)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // u8 -> u32
        self.patchRel32Here(gk_u8);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxU8z(R_RAX, R_R10, R_R11);
        self.movImm32z(R_R10, @intFromEnum(ValTag.u32)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(gk_bool);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR); self.loadIdxU8z(R_R11, R_R10, R_R11); self.xorR32R32(R_RAX, R_RAX);
        self.testR32R32(R_R11, R_R11);
        self.setccR8(0x95, R_RAX);
        self.movImm32z(R_R10, @intFromEnum(ValTag.bool)); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ g_m1, g_m2, g_m3, g_m4, g_m5, g_m6, g_m7, g_m8, g_m9, g_m10, g_m11, g_m12, g_m13, g_m14, g_m15 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);

        // 2. thunk_arr_span_set:
        //    In:  %r10 = container_raw, %rax = val_raw,
        //         %r11 = idx:u32 | (val_tag:u8 << 32) | (container_tag:u8 << 40)
        //    Out: %r11d = 0 (hit) | 1 (miss/OOB/type-mismatch/frozen)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_arr_span_set = @intCast(self.pos);
        self.movqXmmFromGpr(1, R_R11); // xmm1 = packed (idx | val_tag<<32 | c_tag<<40)
        self.testR64R64(R_R10, R_R10);
        const s_m1 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const s_m2 = self.jccRel32(CC_NE);
        self.movqXmmFromGpr(0, R_RAX); // xmm0 = val_raw
        // Extract container_tag -> %rax
        self.movR64R64(R_RAX, R_R11); self.shrR64Imm8(R_RAX, 40); self.andR32Imm32(R_RAX, 0xFF);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.array));
        const s_is_arr = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.span));
        const s_m3 = self.jccRel32(CC_NE);
        // Span<T> (must be live AND mutable; do NOT require backing aux_u32_2 == 0)
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.span_obj));
        const s_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, sx.OFF_OBJ_SCALARS_LEN, 2);
        const s_m5 = self.jccRel32(CC_B);
        self.cmpMem64Imm32(R_R10, sx.OFF_OBJ_EDGES_LEN, 1);
        const s_m6 = self.jccRel32(CC_B);
        self.loadR64(R_R11, R_R10, sx.OFF_OBJ_SCALARS_PTR); self.loadR64(R_RAX, R_R11, 8); self.andR32Imm32(R_RAX, 3);
        self.aluR32Imm(7, R_RAX, 3); // live && mutable
        const s_m7 = self.jccRel32(CC_NE);
        // Save %r9 (may hold pinned loop GPR) in LoopFrameState — zero RSP drift!
        self.storeR64(R_FS, sx.OFF_FS_STENCIL_SAVE_R9, R_R9);
        self.loadR64(R_R9, R_R11, 0); // start | (len << 32)
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR);
        self.loadR64(R_R10, R_R10, 0); // backing GcArray
        self.testR64R64(R_R10, R_R10);
        const s_sm8 = self.jccRel32(CC_E);
        self.testMem64Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const s_sm9 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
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
        self.loadR32(R_R11, R_R10, sx.OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_RAX, R_R11);
        const s_sm12 = self.jccRel32(CC_A);
        // eff_idx = start + idx -> %r11, restore %r9
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); self.addR64R64(R_R11, R_R9); self.loadR64(R_R9, R_FS, sx.OFF_FS_STENCIL_SAVE_R9);
        const s_have_arr = self.jmpRel32();
        inline for (.{ s_sm8, s_sm9, s_sm10, s_sm11, s_sm12 }) |sm| {
            self.patchRel32Here(sm);
        }
        self.loadR64(R_R9, R_FS, sx.OFF_FS_STENCIL_SAVE_R9);
        const s_sm_out = self.jmpRel32();
        // GcArray path
        self.patchRel32Here(s_is_arr);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.array_backing));
        const s_m13 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R10, sx.OFF_OBJ_AUX_U32_2, 0);
        const s_m14 = self.jccRel32(CC_NE);
        self.movqGprFromXmm(R_R11, 1);
        self.movR32R32(R_R11, R_R11); // idx
        self.loadR32(R_RAX, R_R10, sx.OFF_OBJ_AUX_U32);
        self.cmpR64R64(R_R11, R_RAX);
        const s_m15 = self.jccRel32(CC_AE);
        // Have (%r10 = arr, %r11 = eff_idx, xmm0 = val_raw, xmm1 = packed val_tag<<32)
        self.patchRel32Here(s_have_arr);
        self.loadR64(R_RAX, R_R10, sx.OFF_OBJ_AUX_U64); self.aluR64Imm(7, R_RAX, 6);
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
        self.aluR64Imm(7, R_RAX, 12);
        const sk_pref = self.jccRel32(CC_E);
        const s_m16 = self.jmpRel32();
        // packed_ref (12) — accepts null or any managed ref (0xC3E0) with generational write barrier!
        self.patchRel32Here(sk_pref);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0);
        const s_mp1 = self.jccRel32(CC_NE);
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_EDGES_LEN);
        const s_mp2 = self.jccRel32(CC_AE);
        self.storeR64(R_FS, sx.OFF_FS_STENCIL_SAVE_R9, R_R11); // save eff_idx (covers Span start + idx!)
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
        const s_pn = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, 15);
        const s_mp3 = self.jccRel32(CC_A);
        self.movImm32z(R_R11, 0xC3E0);
        self.btR32R32(R_R11, R_RAX);
        const s_mp4 = self.jccRel32(CC_AE);
        self.movqGprFromXmm(R_RAX, 0); // child ptr
        self.testR64R64(R_RAX, R_RAX);
        const s_mp5 = self.jccRel32(CC_E);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
        const s_pok = self.jccRel32(CC_E);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_IN_REM_SET, 0);
        const s_mp6 = self.jccRel32(CC_E);
        const s_pstore = self.jmpRel32();
        self.patchRel32Here(s_pn);
        self.xorR32R32(R_RAX, R_RAX);
        self.patchRel32Here(s_pok); self.patchRel32Here(s_pstore);
        self.loadR64(R_R11, R_FS, sx.OFF_FS_STENCIL_SAVE_R9); self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR);
        self.storeIdxR64(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // i32
        self.patchRel32Here(sk_i32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mi = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // u32
        self.patchRel32Here(sk_u32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_mu = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR32(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // f64
        self.patchRel32Here(sk_f64);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f64));
        const s_mf64 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF64RaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // f32
        self.patchRel32Here(sk_f32);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.f32));
        const s_mf32 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.canonF32EaxToMem(R_R10, R_R11);
        self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // u8 (accepts u32 or i32? Match runtime `valToByte`: truncate u32/i32!)
        self.patchRel32Here(sk_u8);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.u32));
        const s_u8_ok = self.jccRel32(CC_E);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.i32));
        const s_mu8 = self.jccRel32(CC_NE);
        self.patchRel32Here(s_u8_ok);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxU8(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // bool
        self.patchRel32Here(sk_bool);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 32); self.andR32Imm32(R_RAX, 0xFF); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.bool));
        const s_mb = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_R10, sx.OFF_OBJ_BYTES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.testR64R64(R_RAX, R_RAX);
        self.setccR8(0x95, R_RAX);
        self.andR32Imm32(R_RAX, 1); self.storeIdxU8(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);
        // miss
        inline for (.{ s_m1, s_m2, s_m3, s_m4, s_m5, s_m6, s_m7, s_sm_out, s_m13, s_m14, s_m15, s_m16, s_mp1, s_mp2, s_mp3, s_mp4, s_mp5, s_mp6, s_mi, s_mu, s_mf64, s_mf32, s_mu8, s_mb }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm32z(R_R11, 1);
        self.jmpMem64(R_FS, sx.OFF_FS_STENCIL_RET);

        // ------------------------------------------------------------------
        // 3. thunk_gcobj_field_get (pure leaf: touches only %rax, %r10, %r11, %xmm0!)
        //    In:  %r10 = obj (known non-null, non-compact)
        //         %r11d = fidx:u16 | (can_ref:u8 << 16)
        //    Out: %r11d = 0 (hit: %rax = val_raw, %r10d = val_tag) | 1 (miss)
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_gcobj_field_get = @intCast(self.pos);
        self.movqXmmFromGpr(0, R_R11);
        self.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const fg_m1 = self.jccRel32(CC_AE);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.class_instance));
        const fg_m2 = self.jccRel32(CC_NE);
        self.testMem8Imm8(R_R10, sx.OFF_OBJ_DETACHED, gc_mod.DETACHED_SCALARS);
        const fg_m2b = self.jccRel32(CC_NE);
        self.movR32R32(R_RAX, R_R11);
        self.andR32Imm32(R_RAX, 0xFFFF); // fidx
        self.leaR64Idx(R_R11, R_RAX, R_RAX, 0, 3); // 2 * fidx + 3
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_SCALARS_LEN);
        const fg_m3 = self.jccRel32(CC_A);
        // field_ptr = %r10 + 120 + fidx * 16
        self.shlR64Imm8(R_RAX, 4); self.leaR64(R_R11, R_R10, 120); self.addR64R64(R_R11, R_RAX);
        self.loadU8z(R_RAX, R_R11, 0); // tag
        self.aluR32Imm(7, R_RAX, 23);
        const fg_bad_tag = self.jccRel32(CC_A);
        self.aluR32Imm(7, R_RAX, 15);
        const fg_not_ref1 = self.jccRel32(CC_A);
        self.movImm32z(R_R11, 0xC3E0);
        self.btR32R32(R_R11, R_RAX);
        const fg_not_ref2 = self.jccRel32(CC_AE);
        // Managed ref field!
        self.movqGprFromXmm(R_R11, 0);
        self.b(0x41); self.b(0xF7); self.b(0xC3); self.u32le(0x0001_0000); // test $0x10000, %r11d
        const fg_m4 = self.jccRel32(CC_E);
        self.andR32Imm32(R_R11, 0xFFFF); self.leaR64(R_R11, R_R11, 1);
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_EDGES_LEN);
        const fg_no_edge = self.jccRel32(CC_A);
        self.aluR64Imm(5, R_R11, 1); self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR); self.loadIdxR64(R_R11, R_R10, R_R11);
        self.testR64R64(R_R11, R_R11);
        const fg_null_edge = self.jccRel32(CC_E);
        self.movR32R32(R_R10, R_RAX); // val_tag
        self.movR64R64(R_RAX, R_R11); // edge ptr
        self.xorR32R32(R_R11, R_R11); self.retInsn();
        self.patchRel32Here(fg_no_edge); self.patchRel32Here(fg_null_edge);
        self.xorR32R32(R_RAX, R_RAX); self.movImm32z(R_R10, @intFromEnum(ValTag.@"null")); self.xorR32R32(R_R11, R_R11);
        self.retInsn();
        // Non-ref scalar field!
        self.patchRel32Here(fg_not_ref1); self.patchRel32Here(fg_not_ref2);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
        const fg_m5 = self.jccRel32(CC_AE);
        self.movqGprFromXmm(R_R11, 0);
        self.andR32Imm32(R_R11, 0xFFFF); self.shlR64Imm8(R_R11, 4); self.addR64R64(R_R11, R_R10); self.movR32R32(R_R10, R_RAX);
        self.loadR64(R_RAX, R_R11, 128); self.xorR32R32(R_R11, R_R11); self.retInsn();
        // Uninitialized / bad tag -> undefined
        self.patchRel32Here(fg_bad_tag);
        self.xorR32R32(R_RAX, R_RAX); self.movImm32z(R_R10, @intFromEnum(ValTag.@"undefined")); self.xorR32R32(R_R11, R_R11);
        self.retInsn();
        inline for (.{ fg_m1, fg_m2, fg_m2b, fg_m3, fg_m4, fg_m5 }) |m| self.patchRel32Here(m);
        self.movImm32z(R_R11, 1); self.retInsn();

        // ------------------------------------------------------------------
        // 4. thunk_gcobj_field_set (pure leaf: touches only %rax, %r10, %r11, %xmm0, %xmm1!)
        //    In:  %r10 = obj (known non-null, non-compact)
        //         %rax = val_raw
        //         %r11d = fidx:u16 | (val_tag:u8 << 16)
        //    Out: %r11d = 0 (hit) | 1 (miss)
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_gcobj_field_set = @intCast(self.pos);
        self.movqXmmFromGpr(0, R_RAX); // xmm0 = val_raw
        self.movqXmmFromGpr(1, R_R11); // xmm1 = fidx | (val_tag << 16)
        self.cmpMem32Imm32(R_R10, sx.OFF_OBJ_ID + 4, 0x8000_0000);
        const fs_m1 = self.jccRel32(CC_AE);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_KIND, @intFromEnum(gc_mod.ObjectKind.class_instance));
        const fs_m2 = self.jccRel32(CC_NE);
        self.testMem8Imm8(R_R10, sx.OFF_OBJ_DETACHED, gc_mod.DETACHED_SCALARS);
        const fs_m2b = self.jccRel32(CC_NE);
        self.movR32R32(R_RAX, R_R11);
        self.andR32Imm32(R_RAX, 0xFFFF); // fidx
        self.leaR64Idx(R_R11, R_RAX, R_RAX, 0, 3);
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_SCALARS_LEN);
        const fs_m3 = self.jccRel32(CC_A);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 16);
        self.andR32Imm32(R_RAX, 0xFF); // val_tag
        self.aluR32Imm(7, R_RAX, 15);
        const fs_not_ref1 = self.jccRel32(CC_A);
        self.movImm32z(R_R11, 0xC3E0);
        self.btR32R32(R_R11, R_RAX);
        const fs_not_ref2 = self.jccRel32(CC_AE);
        // Managed ref store!
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.leaR64(R_R11, R_R11, 1);
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_EDGES_LEN);
        const fs_m4 = self.jccRel32(CC_A);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0);
        const fs_m5 = self.jccRel32(CC_NE);
        self.movqGprFromXmm(R_R11, 0); // child
        self.testR64R64(R_R11, R_R11);
        const fs_null_child = self.jccRel32(CC_E);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_GEN, @intFromEnum(gc_mod.Generation.young));
        const fs_parent_ok = self.jccRel32(CC_E);
        self.cmpMem8Imm8(R_R10, sx.OFF_OBJ_IN_REM_SET, 0);
        const fs_m6 = self.jccRel32(CC_E);
        self.patchRel32Here(fs_parent_ok);
        // Extract child.getExistingStableId() -> %rax (save val_tag in xmm2? NO, don't touch xmm2! Read tag from xmm1 later!)
        self.loadR32(R_RAX, R_R11, sx.OFF_OBJ_ID + 4); self.aluR32Imm(7, R_RAX, @bitCast(@as(u32, 0xC000_0000)));
        const fs_child_full = self.jccRel32(CC_B);
        self.andR32Imm32(R_RAX, 0x3FFF_FFFE);
        self.aluR32Imm(7, R_RAX, 0x3FFF_FFFE); // ext sentinel -> miss to runtime lookup
        const fs_m7 = self.jccRel32(CC_E);
        self.testR32R32(R_RAX, R_RAX);
        const fs_cid_zero = self.jccRel32(CC_E);
        self.b(0x0D); self.u32le(0xC000_0000); // or $0xC0000000, %eax
        self.shlR64Imm8(R_RAX, 32);
        const fs_have_id1 = self.jmpRel32();
        self.patchRel32Here(fs_cid_zero);
        self.xorR32R32(R_RAX, R_RAX);
        const fs_have_id2 = self.jmpRel32();
        self.patchRel32Here(fs_child_full);
        self.loadR64(R_RAX, R_R11, sx.OFF_OBJ_ID);
        const fs_have_id3 = self.jmpRel32();
        self.patchRel32Here(fs_null_child);
        self.xorR32R32(R_RAX, R_RAX);
        self.patchRel32Here(fs_have_id1); self.patchRel32Here(fs_have_id2); self.patchRel32Here(fs_have_id3);
        // Store edges[fidx] = child (from xmm0) and scalars[1+2*fidx] = (val_tag, stable_id)
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.shlR64Imm8(R_R11, 4); self.addR64R64(R_R11, R_R10);
        self.storeR64(R_R11, 128, R_RAX); // stable_id
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 16); self.andR32Imm32(R_RAX, 0xFF);
        self.storeR64(R_R11, 120, R_RAX); // val_tag
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.loadR64(R_R10, R_R10, sx.OFF_OBJ_EDGES_PTR);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeIdxR64(R_R10, R_R11, R_RAX); self.xorR32R32(R_R11, R_R11); self.retInsn();
        // Non-ref scalar store (plus fast null edge-clear when val_tag == ValTag.null!).
        self.patchRel32Here(fs_not_ref1); self.patchRel32Here(fs_not_ref2);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.@"null"));
        const fs_not_null = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_MAJOR_MARKING, 0);
        const fs_m10 = self.jccRel32(CC_NE);
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.leaR64(R_RAX, R_R11, 1);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_OBJ_EDGES_LEN);
        const fs_null_no_edge = self.jccRel32(CC_A);
        self.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR);
        self.b(0x4A); self.b(0xC7); self.b(0x04); self.b(0xD8); self.u32le(0); // movq $0, (%rax,%r11,8)
        self.patchRel32Here(fs_null_no_edge);
        self.shlR64Imm8(R_R11, 4); self.addR64R64(R_R11, R_R10); self.storeImm32_64(R_R11, 120, @intFromEnum(ValTag.@"null"));
        self.storeImm32_64(R_R11, 128, 0); self.xorR32R32(R_R11, R_R11); self.retInsn();
        self.patchRel32Here(fs_not_null);
        self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
        const fs_m8 = self.jccRel32(CC_AE);
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.leaR64(R_R11, R_R11, 1);
        self.cmpR64Mem(R_R11, R_R10, sx.OFF_OBJ_EDGES_LEN);
        const fs_no_edge = self.jccRel32(CC_A);
        self.aluR64Imm(5, R_R11, 1); self.loadR64(R_RAX, R_R10, sx.OFF_OBJ_EDGES_PTR); self.loadIdxR64(R_RAX, R_RAX, R_R11);
        self.testR64R64(R_RAX, R_RAX);
        const fs_m9 = self.jccRel32(CC_NE);
        self.patchRel32Here(fs_no_edge);
        self.movqGprFromXmm(R_R11, 1);
        self.andR32Imm32(R_R11, 0xFFFF); self.shlR64Imm8(R_R11, 4); self.addR64R64(R_R11, R_R10);
        self.movqGprFromXmm(R_RAX, 1);
        self.shrR64Imm8(R_RAX, 16); self.andR32Imm32(R_RAX, 0xFF); self.storeR64(R_R11, 120, R_RAX);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeR64(R_R11, 128, R_RAX); self.xorR32R32(R_R11, R_R11); self.retInsn();
        inline for (.{ fs_m1, fs_m2, fs_m2b, fs_m3, fs_m4, fs_m5, fs_m6, fs_m7, fs_m8, fs_m9, fs_m10 }) |m| self.patchRel32Here(m);
        self.movImm32z(R_R11, 1); self.retInsn();
    }

    pub fn emitCallRetThunks(self: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64, hook_info: HotHookCheckInfo, need_call: bool) !void {
        // Reserve 4-byte-per-function entry offset table + fast_entry offset table inside slab (patched after Phase 1).
        while ((self.pos & 15) != 0) self.b(0x90);
        self.fn_table_off = @intCast(self.pos);
        const tbl_bytes = mod.functions.len * 4;
        if (self.pos + tbl_bytes <= self.buf.len) @memset(self.buf[self.pos..][0..tbl_bytes], 0xFF) else self.overflow = true;
        self.pos += tbl_bytes;
        while ((self.pos & 15) != 0) self.b(0x90);
        self.fast_entry_table_off = @intCast(self.pos);
        if (self.pos + tbl_bytes <= self.buf.len) @memset(self.buf[self.pos..][0..tbl_bytes], 0xFF) else self.overflow = true;
        self.pos += tbl_bytes;

        if (need_call) {
            // ------------------------------------------------------------------
            // thunk_call_intra (entered via `jmp` from stencilEmitInst; %rsi..%rbx free!)
        //   Caller pre-filled: fs.callee_idx, fs.arg_base, fs.argc, fs.dst,
        //                      fs.blk_start, fs.blk_cost
        //   Regs in: %r8d = call_pc, %r9 = caller_ret_addr
        //   Handles BOTH pure-scalar AND ref/OOP/vtable-IC intra-module calls!
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_call_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_VREGS_EVER_ACTIVE, 0);
        const c_m1 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM); self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const c_m2 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, @intFromPtr(mod));
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_CUR_MOD);
        const c_m3 = self.jccRel32(CC_NE);
        self.movImm64(R_RAX, epoch);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CODE_EPOCH);
        const c_m4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, sx.OFF_VM_HOT_PATCHES, 0);
        const c_m5 = self.jccRel32(CC_NE);
        self.loadR32(R_RAX, R_R10, sx.OFF_VM_DEPTH);
        self.cmpR32Mem(R_RAX, R_FS, sx.OFF_FS_DEPTH_LIMIT);
        const c_m6 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_CF_SP);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CF_FRAMES_LEN);
        const c_m7 = self.jccRel32(CC_AE);

        // Lookup slab entry offset: fn_table[callee_idx]
        self.loadR32(R_RDX, R_FS, sx.OFF_FS_CALLEE_IDX); self.aluR32Imm(7, R_RDX, @intCast(mod.functions.len));
        const c_m8 = self.jccRel32(CC_AE);
        const tbl_fix = try self.emitMovImm64SelfFixup(alloc, R_RSI);
        self.self_fixups.items[tbl_fix].exact_off = self.fn_table_off;
        self.loadIdxR32Scale(R_RBX, R_RSI, R_RDX, 2); // %ebx = callee_entry_off
        self.aluR32Imm(7, R_RBX, -1);
        const c_m9 = self.jccRel32(CC_E);

        // %rsi = &mod.functions[callee_idx]
        self.movR64R64(R_RAX, R_RDX);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(bc.VerifiedFunction));
        self.movImm64(R_RSI, @intFromPtr(mod.functions.ptr)); self.addR64R64(R_RSI, R_RAX);

        // Require vreg_stride == 0, has_uninit_nonparam_scalars == 0, argc == param_count
        self.cmpMem16Imm(R_RSI, sx.OFF_FN_VREG_STRIDE, 0);
        const c_m10 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_RSI, sx.OFF_FN_HAS_UNINIT_NONPARAM, 0);
        const c_m11 = self.jccRel32(CC_NE);
        self.loadU16z(R_RCX_TMP, R_FS, sx.OFF_FS_ARGC); self.loadU16z(R_RAX, R_RSI, sx.OFF_FN_PARAM_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_RAX);
        const c_m12 = self.jccRel32(CC_NE);

        // Check budget: fs.phys_ops + fs.blk_cost + callee_blocks[0].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_BLK_PTR); self.loadU16z(R_RAX, R_RAX, @offsetOf(BlockMeta, "phys_cost"));
        self.loadR64(R_R11, R_FS, sx.OFF_FS_BLK_COST); self.addR64R64(R_RAX, R_R11);
        self.addR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        const c_m13 = self.jccRel32(CC_A);

        // Check reg_file.sp + aligned_rc <= reg_file.scalars.len
        self.loadU16z(R_RAX, R_RSI, sx.OFF_FN_REG_COUNT); self.aluR32Imm(0, R_RAX, 1);
        self.andR32Imm32(R_RAX, 0xFFFF_FFFE); // aligned_rc
        self.loadR64(R_R11, R_R10, sx.OFF_VM_REG_SP); // callee_base_sp
        self.addR64R64(R_RAX, R_R11); // new_sp
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_REG_SCALARS_LEN);
        const c_m14 = self.jccRel32(CC_A);

        // Check ActiveRegFrame capacity if not elidable pure frame
        // xmm0 = callee_base_sp, xmm1 = new_sp
        self.movqXmmFromGpr(0, R_R11);
        self.movqXmmFromGpr(1, R_RAX);
        self.loadU8z(R_RAX, R_RSI, sx.OFF_FN_PURE_FRAME); self.testR32R32(R_RAX, R_RAX);
        const c_chk_af = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, sx.OFF_FN_CAN_ELIDE_AF); self.testR32R32(R_RAX, R_RAX);
        const c_chk_af2 = self.jccRel32(CC_E);
        self.movImm64(R_RAX, epoch); self.aluR64Imm(7, R_RAX, 1);
        const c_af_ok = self.jccRel32(CC_E);
        self.patchRel32Here(c_chk_af); self.patchRel32Here(c_chk_af2);
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_REG_FRAMES_LEN);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_REG_FRAMES_CAP);
        const c_m15 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_af_ok);

        // Compute c_vals (%xmm2) and c_tags (%xmm3) and verify arg refs fit in call_ready_ref_mask.masks[0]!
        self.movR64R64(R_RAX, R_R11); self.shlR64Imm8(R_RAX, 3);
        self.addR64Mem(R_RAX, R_R10, sx.OFF_VM_REG_SCALARS_PTR); // c_vals
        self.movqXmmFromGpr(2, R_RAX);
        self.addR64Mem(R_R11, R_R10, sx.OFF_VM_REG_TAGS_PTR); // c_tags
        self.movqXmmFromGpr(3, R_R11);
        // Save %r8 (call_pc) & %r9 (ret_addr) inside xmm0/xmm1 high? Use stack? No, save %r8/%r9 in fs? No, keep %r8/%r9 untouched:
        // Copy loop uses %rax (val/tmp), %rcx (k), %r11 (src_off -> dst), %r10 (vm).
        self.loadU16z(R_R11, R_FS, sx.OFF_FS_ARG_BASE); self.loadU16z(R_RCX_TMP, R_FS, sx.OFF_FS_ARGC);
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
        self.movR64R64(R_RAX, R_R11); self.addR64R64(R_RAX, R_RCX_TMP); self.loadIdxR64Scale(R_RAX, R_VALS, R_RAX, 3);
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
        self.cmpMem8Imm8(R_RSI, sx.OFF_FN_PURE_FRAME, 0);
        const c_m16 = self.jccRel32(CC_NE);
        self.aluR32Imm(7, R_RCX_TMP, 64);
        const c_m17 = self.jccRel32(CC_AE);
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_CALL_READY_MASK);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const c_m18 = self.jccRel32(CC_AE);
        self.patchRel32Here(c_arg_next1); self.patchRel32Here(c_arg_next2); self.patchRel32Here(c_arg_next3);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_back = self.jccRel32(CC_NE);
        {
            const rel: i64 = @as(i64, c_arg_loop) - (@as(i64, c_back) + 4);
            std.mem.writeInt(i32, self.buf[c_back..][0..4], @intCast(rel), .little);
        }
        self.patchRel32Here(c_args_done);

        // Reload %r10 = vm (all checks passed -> COMMIT!)
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM);
        self.movqGprFromXmm(R_RAX, 1); // new_sp
        self.storeR64(R_R10, sx.OFF_VM_REG_SP, R_RAX);
        // fs.phys_ops += fs.blk_cost
        self.loadR64(R_RAX, R_FS, sx.OFF_FS_BLK_COST); self.addR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        self.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);

        // Seed c_tags[argc .. callee.reg_count - 1] from callee.entry_tags, zero-filling past entry_tags.len.
        self.loadU16z(R_RCX_TMP, R_FS, sx.OFF_FS_ARGC); self.loadU16z(R_R11, R_RSI, sx.OFF_FN_REG_COUNT);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tags_done = self.jccRel32(CC_AE);
        self.movqXmmFromGpr(1, R_R11); // xmm1 (new_sp) is dead after OFF_VM_REG_SP store
        self.loadR64(R_R10, R_RSI, sx.OFF_FN_ENTRY_TAGS_LEN);
        self.cmpR64R64(R_R10, R_R11);
        self.b(0x4D); self.b(0x0F); self.b(0x42); self.b(0xDA); // cmovb %r10, %r11
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_ENTRY_TAGS_PTR); // src tags
        self.movqGprFromXmm(R_RDX, 3); // dst c_tags
        const c_tq_chk = @as(u32, @intCast(self.pos));
        self.leaR64(R_R10, R_RCX_TMP, 8);
        self.cmpR32R32(R_R10, R_R11);
        const c_tq_done = self.jccRel32(CC_A);
        self.loadIdxR64Scale(R_R10, R_RAX, R_RCX_TMP, 0);
        self.rexOpt(1, R_R10, R_RCX_TMP, R_RDX, true); self.b(0x89); self.modrmSib(R_R10, R_RDX, R_RCX_TMP, 0);
        self.aluR32Imm(0, R_RCX_TMP, 8);
        self.patchBackRel32(self.jmpRel32(), c_tq_chk);
        self.patchRel32Here(c_tq_done);
        self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tbyte_skip = self.jccRel32(CC_AE);
        const c_tag_loop = @as(u32, @intCast(self.pos));
        self.loadIdxU8Scale(R_R10, R_RAX, R_RCX_TMP, 0); self.storeIdxU8Scale(R_RDX, R_RCX_TMP, 0, R_R10);
        self.aluR32Imm(0, R_RCX_TMP, 1); self.cmpR32R32(R_RCX_TMP, R_R11);
        self.patchBackRel32(self.jccRel32(CC_B), c_tag_loop);
        self.patchRel32Here(c_tbyte_skip);
        self.movqGprFromXmm(R_R11, 1); self.cmpR32R32(R_RCX_TMP, R_R11);
        const c_tzero_skip = self.jccRel32(CC_AE);
        self.xorR32R32(R_RAX, R_RAX);
        const c_tz_loop = @as(u32, @intCast(self.pos));
        self.storeIdxU8Scale(R_RDX, R_RCX_TMP, 0, R_RAX);
        self.aluR32Imm(0, R_RCX_TMP, 1); self.cmpR32R32(R_RCX_TMP, R_R11);
        self.patchBackRel32(self.jccRel32(CC_B), c_tz_loop);
        self.patchRel32Here(c_tzero_skip); self.patchRel32Here(c_tags_done);
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM);

        // Populate VmCallFrame at frames[cf_sp]
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_CF_SP);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(call_frames_mod.VmCallFrame));
        self.addR64Mem(R_RAX, R_R10, sx.OFF_VM_CF_FRAMES);
        self.movqGprFromXmm(R_R11, 0);
        self.storeR64(R_RAX, sx.OFF_CF_SP_RESTORE, R_R11); self.storeImm8(R_RAX, sx.OFF_CF_WAS_OVERLAPPED, 0);
        self.movImm64(R_R11, @intFromPtr(mod)); self.storeR64(R_RAX, sx.OFF_CF_CALLER_MOD, R_R11);
        self.loadR64(R_R11, R_FS, sx.OFF_FS_CUR_FUNC); self.storeR64(R_RAX, sx.OFF_CF_CALLER_FUNC, R_R11);
        self.loadR32(R_R11, R_FS, sx.OFF_FS_CUR_FN_IDX); self.storeR32(R_RAX, sx.OFF_CF_CALLER_FN_IDX, R_R11);
        self.loadR64(R_R11, R_FS, sx.OFF_FS_OPS_BASE); self.movR32R32(R_RCX_TMP, R_R8);
        self.leaR64Idx(R_R11, R_R11, R_RCX_TMP, 3, 8); // return_ip = ops_base + (call_pc + 1) * 8
        self.storeR64(R_RAX, sx.OFF_CF_RETURN_IP, R_R11); self.storeR32(R_RAX, sx.OFF_CF_CALL_PC, R_R8);
        self.loadU16z(R_R11, R_FS, sx.OFF_FS_DST); self.storeR16(R_RAX, sx.OFF_CF_DST_REG, R_R11);
        self.loadR64(R_R11, R_FS, sx.OFF_FS_CUR_BASE_SP); self.storeR64(R_RAX, sx.OFF_CF_CALLER_BASE_SP, R_R11);
        self.storeR64(R_RAX, sx.OFF_CF_CALLER_SCALARS, R_VALS); self.storeR64(R_RAX, sx.OFF_CF_CALLER_TAGS, R_TAGS);
        self.loadU16z(R_R11, R_FS, sx.OFF_FS_CUR_REG_COUNT); self.storeR16(R_RAX, sx.OFF_CF_CALLER_REG_CNT, R_R11);
        self.loadR64(R_R11, R_FS, sx.OFF_FS_CUR_FRAME_IDX); self.storeR64(R_RAX, sx.OFF_CF_CALLER_FRAME_IDX, R_R11);
        self.loadU8z(R_R11, R_FS, sx.OFF_FS_CUR_PURE); self.storeU8(R_RAX, sx.OFF_CF_CALLER_PURE, R_R11);
        self.loadR64(R_R11, R_R10, sx.OFF_VM_BORROWS_LEN); self.storeR64(R_RAX, sx.OFF_CF_BORROW_MARK, R_R11);
        self.loadR64(R_R11, R_R10, sx.OFF_VM_BVS_LEN); self.storeR64(R_RAX, sx.OFF_CF_BV_MARK, R_R11);
        self.storeImm32_32(R_RAX, sx.OFF_CF_HOT_SLOT, 0xFFFF_FFFF); self.storeR64(R_RAX, sx.OFF_CF_STENCIL_RET, R_R9);
        self.movImm64(R_R11, epoch); self.storeR64(R_RAX, sx.OFF_CF_STENCIL_EPOCH, R_R11);

        // Push ActiveRegFrame iff not elidable pure frame
        self.loadU8z(R_RCX_TMP, R_RSI, sx.OFF_FN_PURE_FRAME); self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af1 = self.jccRel32(CC_E);
        self.loadU8z(R_RCX_TMP, R_RSI, sx.OFF_FN_CAN_ELIDE_AF); self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_push_af2 = self.jccRel32(CC_E);
        self.movImm64(R_R11, epoch); self.aluR64Imm(7, R_R11, 1);
        const c_push_af3 = self.jccRel32(CC_NE);
        // Elided pure frame!
        self.storeImm8(R_RAX, sx.OFF_CF_PUSHED_AF, 0); self.storeImm32_64(R_FS, sx.OFF_FS_CUR_FRAME_IDX, -1);
        self.storeImm8(R_FS, sx.OFF_FS_CUR_PURE, 1); self.leaR64(R_R11, R_RSI, sx.OFF_FN_MAY_HOLD_REF);
        self.storeR64(R_FS, sx.OFF_FS_CUR_MASK, R_R11);
        const c_af_done = self.jmpRel32();
        // Push ActiveRegFrame (inline_mask_idx = 0xFFFF)
        self.patchRel32Here(c_push_af1); self.patchRel32Here(c_push_af2); self.patchRel32Here(c_push_af3);
        self.storeImm8(R_RAX, sx.OFF_CF_PUSHED_AF, 1); self.loadR64(R_RDX, R_R10, sx.OFF_VM_REG_FRAMES_LEN);
        self.storeR64(R_FS, sx.OFF_FS_CUR_FRAME_IDX, R_RDX); self.leaR64(R_R11, R_RDX, 1);
        self.storeR64(R_R10, sx.OFF_VM_REG_FRAMES_LEN, R_R11);
        self.imulR64Imm(R_RDX, R_RDX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RDX, R_R10, sx.OFF_VM_REG_FRAMES_PTR);
        self.movqGprFromXmm(R_R11, 0); // callee_base_sp
        self.storeR64(R_RDX, sx.OFF_AF_BASE, R_R11); self.loadU8z(R_RCX_TMP, R_RSI, sx.OFF_FN_PURE_FRAME);
        self.storeU8(R_RDX, sx.OFF_AF_PURE, R_RCX_TMP); self.storeU8(R_FS, sx.OFF_FS_CUR_PURE, R_RCX_TMP);
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const c_af_p = self.jccRel32(CC_NE);
        self.leaR64(R_R11, R_RSI, sx.OFF_FN_CALL_READY_MASK);
        const c_af_m = self.jmpRel32();
        self.patchRel32Here(c_af_p);
        self.leaR64(R_R11, R_RSI, sx.OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(c_af_m);
        self.storeR64(R_RDX, sx.OFF_AF_MASK, R_R11); self.storeR64(R_FS, sx.OFF_FS_CUR_MASK, R_R11); self.xorR32R32(R_R11, R_R11);
        self.storeR64(R_RDX, sx.OFF_AF_OVERFLOW, R_R11); self.storeImm8(R_RDX, sx.OFF_AF_IS_OVERFLOW, 0);
        self.storeR64(R_RDX, sx.OFF_AF_VREG_BASE, R_R11); self.storeR16(R_RDX, sx.OFF_AF_VREG_STRIDE, R_R11);
        self.loadU16z(R_R11, R_RSI, sx.OFF_FN_REG_COUNT); self.storeR16(R_RDX, sx.OFF_AF_REG_COUNT, R_R11);
        self.storeImm16(R_RDX, sx.OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        self.patchRel32Here(c_af_done);

        // Increment cf_sp & depth
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_CF_SP); self.aluR64Imm(0, R_RAX, 1); self.storeR64(R_R10, sx.OFF_VM_CF_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, sx.OFF_VM_DEPTH); self.aluR32Imm(0, R_RAX, 1); self.storeR32(R_R10, sx.OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 and fs metadata to callee!
        self.movqGprFromXmm(R_VALS, 2);
        self.movqGprFromXmm(R_TAGS, 3);
        self.storeR64(R_FS, sx.OFF_FS_SCALARS, R_VALS); self.storeR64(R_FS, sx.OFF_FS_TAGS, R_TAGS);
        self.movqGprFromXmm(R_RAX, 0);
        self.storeR64(R_FS, sx.OFF_FS_CUR_BASE_SP, R_RAX); self.loadR32(R_RDX, R_FS, sx.OFF_FS_CALLEE_IDX);
        self.cmpR32Mem(R_RDX, R_FS, sx.OFF_FS_CUR_FN_IDX);
        const c_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, sx.OFF_FS_CUR_FN_IDX, R_RDX); self.storeR64(R_FS, sx.OFF_FS_CUR_FUNC, R_RSI);
        self.loadU16z(R_RAX, R_RSI, sx.OFF_FN_REG_COUNT); self.storeR16(R_FS, sx.OFF_FS_CUR_REG_COUNT, R_RAX);
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_INST8_PTR); self.storeR64(R_FS, sx.OFF_FS_OPS_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_FUSED_PTR); self.storeR64(R_FS, sx.OFF_FS_SIDE16_BASE, R_RAX);
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_AIC_PTR); self.storeR64(R_FS, sx.OFF_FS_ARRAY_ICS, R_RAX);
        self.loadR64(R_RAX, R_RSI, sx.OFF_FN_BLK_PTR); self.storeR64(R_FS, sx.OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(c_same_fn);

        // Jump straight to slab_base + callee_entry_off!
        const base_fix = try self.emitMovImm64SelfFixup(alloc, R_RAX);
        self.self_fixups.items[base_fix].exact_off = 0;
        self.movR32R32(R_RBX, R_RBX); self.addR64R64(R_RAX, R_RBX);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.call_push
        inline for (.{ c_m1, c_m2, c_m3, c_m4, c_m5, c_m6, c_m7, c_m8, c_m9, c_m10, c_m11, c_m12, c_m13, c_m14, c_m15, c_m16, c_m17, c_m18 }) |m| {
            self.patchRel32Here(m);
        }
        self.movImm64(R_RAX, @intFromPtr(mod)); self.storeR64(R_FS, sx.OFF_FS_CALLEE_MOD, R_RAX);
        self.storeImm32_32(R_FS, sx.OFF_FS_HOT_SLOT, 0xFFFF_FFFF); self.storeImm8(R_FS, sx.OFF_FS_OVERLAP, 0);
        self.storeImm8(R_FS, sx.OFF_FS_PREPEND_ENV, 0); self.storeImm32_64(R_FS, sx.OFF_FS_ENV_OBJ, 0);
            self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE); self.movR32R32(R_R8, R_R8); self.leaR64Idx(R_IP, R_IP, R_R8, 3, 0);
            self.jmpIsland(.call_push);
        }

        // ------------------------------------------------------------------
        // thunk_ret_intra (entered via `jmp` from Op.ret; handles scalar & ref/OOP frames!)
        //   Caller pre-filled: fs.ret_raw, fs.ret_tag, fs.phys_ops (+= bc_cost),
        //                      fs.blk_start, fs.blk_cost
        //   Reg in: %edx = ret_pc
        // ------------------------------------------------------------------
        while ((self.pos & 15) != 0) self.b(0x90);
        self.thunk_ret_intra = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_VREGS_EVER_ACTIVE, 0);
        const r_mv = self.jccRel32(CC_NE);
        self.loadU8z(R_RAX, R_FS, sx.OFF_FS_RET_TAG); self.aluR32Imm(7, R_RAX, @intFromEnum(ValTag.vec3f));
        const r_m0 = self.jccRel32(CC_AE);
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM); self.loadR64(R_R9, R_R10, sx.OFF_VM_CF_SP);
        self.cmpR64Mem(R_R9, R_FS, sx.OFF_FS_ENTRY_CF_SP);
        const r_m1 = self.jccRel32(CC_BE);
        self.aluR64Imm(5, R_R9, 1); // next_sp
        self.imulR64Imm(R_RAX, R_R9, @sizeOf(call_frames_mod.VmCallFrame));
        self.loadR64(R_R11, R_R10, sx.OFF_VM_CF_FRAMES);
        self.addR64R64(R_R11, R_RAX); // %r11 = &cf
        self.cmpMem8Imm8(R_R11, sx.OFF_CF_WAS_OVERLAPPED, 0);
        const r_m2 = self.jccRel32(CC_NE);
        self.cmpMem32Imm32(R_R11, sx.OFF_CF_HOT_SLOT, 0xFFFF_FFFF);
        const r_m3 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_STENCIL_RET); self.testR64R64(R_RAX, R_RAX);
        const r_m4 = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_STENCIL_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_CODE_EPOCH);
        const r_m5 = self.jccRel32(CC_NE);
        self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const r_m6 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_CALLER_MOD);
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_CUR_MOD);
        const r_m7 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_BV_MARK);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_BVS_LEN);
        const r_m8 = self.jccRel32(CC_NE);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_BORROW_MARK);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_VM_BORROWS_LEN);
        const r_m9 = self.jccRel32(CC_NE);

        // If pushed_active_frame != 0, require top ActiveRegFrame.inline_mask_idx == 0xFFFF
        self.cmpMem8Imm8(R_R11, sx.OFF_CF_PUSHED_AF, 0);
        const r_no_pop_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_REG_FRAMES_LEN); self.aluR64Imm(5, R_RAX, 1);
        self.imulR64Imm(R_RAX, R_RAX, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RAX, R_R10, sx.OFF_VM_REG_FRAMES_PTR); self.cmpMem16Imm(R_RAX, sx.OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m10 = self.jccRel32(CC_NE);
        self.patchRel32Here(r_no_pop_af);

        // Check caller ActiveRegFrame (if caller_frame_idx != -1) has inline_mask_idx == 0xFFFF
        self.loadR64(R_RSI, R_R11, sx.OFF_CF_CALLER_FRAME_IDX); self.aluR64Imm(7, R_RSI, -1);
        const r_c_pure = self.jccRel32(CC_E);
        self.imulR64Imm(R_RSI, R_RSI, @sizeOf(reg_file_mod.ActiveRegFrame));
        self.addR64Mem(R_RSI, R_R10, sx.OFF_VM_REG_FRAMES_PTR); // %rsi = caller ActiveRegFrame*
        self.cmpMem16Imm(R_RSI, sx.OFF_AF_INLINE_MASK_IDX, 0xFFFF);
        const r_m11 = self.jccRel32(CC_NE);
        self.loadR64(R_RBX, R_RSI, sx.OFF_AF_MASK); // %rbx = caller_mask*
        const r_have_cmask = self.jmpRel32();
        self.patchRel32Here(r_c_pure);
        self.xorR32R32(R_RSI, R_RSI); // null => pure caller frame
        self.loadR64(R_RBX, R_R11, sx.OFF_CF_CALLER_FUNC); self.leaR64(R_RBX, R_RBX, sx.OFF_FN_MAY_HOLD_REF);
        self.patchRel32Here(r_have_cmask);

        // If returning non-null managed ref, require non-pure caller & dst_reg bit set in caller_mask!
        self.loadR64(R_RAX, R_FS, sx.OFF_FS_RET_RAW); self.testR64R64(R_RAX, R_RAX);
        const r_ref_ok1 = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_FS, sx.OFF_FS_RET_TAG); self.aluR32Imm(7, R_RAX, 15);
        const r_ref_ok2 = self.jccRel32(CC_A);
        self.movImm32z(R_RCX_TMP, 0xC3E0);
        self.btR32R32(R_RCX_TMP, R_RAX);
        const r_ref_ok3 = self.jccRel32(CC_AE); // not ref
        self.testR64R64(R_RSI, R_RSI);
        const r_m12 = self.jccRel32(CC_E); // ref returned into pure frame -> ret_state!
        self.loadU16z(R_RCX_TMP, R_R11, sx.OFF_CF_DST_REG); self.movR32R32(R_RAX, R_RCX_TMP);
        self.shrR64Imm8(R_RAX, 6); // word_idx
        self.andR32Imm32(R_RCX_TMP, 63); // bit_idx
        self.loadIdxR64Scale(R_RAX, R_RBX, R_RAX, 3);
        self.btR64R64(R_RAX, R_RCX_TMP);
        const r_m13 = self.jccRel32(CC_AE); // dst slot not in caller_mask -> ret_state promotes!
        self.patchRel32Here(r_ref_ok1); self.patchRel32Here(r_ref_ok2); self.patchRel32Here(r_ref_ok3);

        // Check caller next_blk budget: fs.phys_ops + caller_blocks[call_pc + 1].phys_cost <= fs.phys_limit
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_CALLER_FUNC); self.loadR64(R_RAX, R_RAX, sx.OFF_FN_BLK_PTR);
        self.loadR32(R_RCX_TMP, R_R11, sx.OFF_CF_CALL_PC); self.aluR32Imm(0, R_RCX_TMP, 1);
        self.leaR64Idx(R_RAX, R_RAX, R_RCX_TMP, 2, @offsetOf(BlockMeta, "phys_cost")); self.loadU16z(R_RAX, R_RAX, 0);
        self.addR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS);
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        const r_m14 = self.jccRel32(CC_A);

        // COMMIT POP!
        self.loadR64(R_R9, R_R10, sx.OFF_VM_CF_SP); self.aluR64Imm(5, R_R9, 1); self.storeR64(R_R10, sx.OFF_VM_CF_SP, R_R9);
        self.cmpMem8Imm8(R_R11, sx.OFF_CF_PUSHED_AF, 0);
        const r_skip_dec_af = self.jccRel32(CC_E);
        self.loadR64(R_RAX, R_R10, sx.OFF_VM_REG_FRAMES_LEN); self.aluR64Imm(5, R_RAX, 1);
        self.storeR64(R_R10, sx.OFF_VM_REG_FRAMES_LEN, R_RAX);
        self.patchRel32Here(r_skip_dec_af);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_SP_RESTORE); self.storeR64(R_R10, sx.OFF_VM_REG_SP, R_RAX);
        self.loadR32(R_RAX, R_R10, sx.OFF_VM_DEPTH); self.aluR32Imm(5, R_RAX, 1); self.storeR32(R_R10, sx.OFF_VM_DEPTH, R_RAX);

        // Switch %r13/%r14 to caller frame & write return value!
        self.loadR64(R_VALS, R_R11, sx.OFF_CF_CALLER_SCALARS); self.loadR64(R_TAGS, R_R11, sx.OFF_CF_CALLER_TAGS);
        self.loadU16z(R_R9, R_R11, sx.OFF_CF_DST_REG); self.loadR64(R_RAX, R_FS, sx.OFF_FS_RET_RAW);
        self.storeIdxR64(R_VALS, R_R9, R_RAX); self.loadU8z(R_RAX, R_FS, sx.OFF_FS_RET_TAG); self.storeIdxU8(R_TAGS, R_R9, R_RAX);

        // Restore fs pointers + caller_mask + caller_pure
        self.storeR64(R_FS, sx.OFF_FS_SCALARS, R_VALS); self.storeR64(R_FS, sx.OFF_FS_TAGS, R_TAGS);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_CALLER_BASE_SP); self.storeR64(R_FS, sx.OFF_FS_CUR_BASE_SP, R_RAX);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_CALLER_FRAME_IDX); self.storeR64(R_FS, sx.OFF_FS_CUR_FRAME_IDX, R_RAX);
        self.storeR64(R_FS, sx.OFF_FS_CUR_MASK, R_RBX); self.testR64R64(R_RSI, R_RSI);
        const r_set_p = self.jccRel32(CC_E);
        self.loadU8z(R_RAX, R_RSI, sx.OFF_AF_PURE); self.storeU8(R_FS, sx.OFF_FS_CUR_PURE, R_RAX);
        const r_set_pd = self.jmpRel32();
        self.patchRel32Here(r_set_p);
        self.storeImm8(R_FS, sx.OFF_FS_CUR_PURE, 1);
        self.patchRel32Here(r_set_pd);

        // Restore caller func fields iff caller_fn_idx != cur_fn_idx
        self.loadR32(R_R9, R_R11, sx.OFF_CF_CALLER_FN_IDX);
        self.cmpR32Mem(R_R9, R_FS, sx.OFF_FS_CUR_FN_IDX);
        const r_same_fn = self.jccRel32(CC_E);
        self.storeR32(R_FS, sx.OFF_FS_CUR_FN_IDX, R_R9); self.loadR64(R_R10, R_R11, sx.OFF_CF_CALLER_FUNC);
        self.storeR64(R_FS, sx.OFF_FS_CUR_FUNC, R_R10); self.loadU16z(R_RAX, R_R11, sx.OFF_CF_CALLER_REG_CNT);
        self.storeR16(R_FS, sx.OFF_FS_CUR_REG_COUNT, R_RAX); self.loadR64(R_RAX, R_R10, sx.OFF_FN_INST8_PTR);
        self.storeR64(R_FS, sx.OFF_FS_OPS_BASE, R_RAX); self.loadR64(R_RAX, R_R10, sx.OFF_FN_FUSED_PTR);
        self.storeR64(R_FS, sx.OFF_FS_SIDE16_BASE, R_RAX); self.loadR64(R_RAX, R_R10, sx.OFF_FN_AIC_PTR);
        self.storeR64(R_FS, sx.OFF_FS_ARRAY_ICS, R_RAX); self.loadR64(R_RAX, R_R10, sx.OFF_FN_BLK_PTR);
        self.storeR64(R_FS, sx.OFF_FS_BLOCKS, R_RAX);
        self.patchRel32Here(r_same_fn);
        self.loadR64(R_RAX, R_R11, sx.OFF_CF_STENCIL_RET);
        self.jmpReg(R_RAX);

        // Miss trampoline -> IslandSlot.ret_state
        inline for (.{ r_mv, r_m0, r_m1, r_m2, r_m3, r_m4, r_m5, r_m6, r_m7, r_m8, r_m9, r_m10, r_m11, r_m12, r_m13, r_m14 }) |m| {
            self.patchRel32Here(m);
        }
        self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE); self.movR32R32(R_RDX, R_RDX); self.leaR64Idx(R_IP, R_IP, R_RDX, 3, 0);
        self.jmpIsland(.ret_state);
    }

    // Shared cold-exit descriptor unpacker (SEH kind=4 until rsp restored, then kind=0).
    pub fn emitNormExitDescStub(self: *StencilCodeBuf, alloc: std.mem.Allocator) !void {
        while ((self.pos & 15) != 0) self.b(0x90);
        self.norm_exit_desc_stub_off = @intCast(self.pos);
        self.loadR64(R_R10, 4, 0); // ret_addr = calls_start + idx*5 + 5
        self.fix_ncold_calls = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.b(0x49); self.b(0x29); self.b(0xC2); // sub %rax, %r10
        self.movR32R32(R_R10, R_R10);
        self.movImm32z(R_R11, 0xCCCC_CCCD);
        self.b(0x4D); self.b(0x0F); self.b(0xAF); self.b(0xD3); // imul %r11, %r10
        self.shrR64Imm8(R_R10, 34); // idx = delta / 5
        self.fix_ncold_descs = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.loadIdxR64Scale(R_R10, R_RAX, R_R10, 3); // d = u64[idx]
        // d: bc_pc:14 | bs:14 << 14 | bc_cost:15 << 28 | slot:5 << 43 | set_deopt:1 << 48 | deopt_pc:14 << 49
        self.movR64R64(R_R11, R_R10); self.shrR64Imm8(R_R11, 14); self.andR32Imm32(R_R11, 0x3FFF);
        self.storeR64(R_FS, sx.OFF_FS_BLK_START, R_R11);
        self.movR64R64(R_R11, R_R10); self.shrR64Imm8(R_R11, 28); self.andR32Imm32(R_R11, 0x7FFF);
        self.storeR64(R_FS, sx.OFF_FS_BLK_COST, R_R11);
        self.b(0x49); self.b(0x0F); self.b(0xBA); self.b(0xE2); self.b(48); // btq $48, %r10
        const skip_d = self.jccRel32(CC_AE); // jnc
        self.movR64R64(R_R11, R_R10); self.shrR64Imm8(R_R11, 49); self.andR32Imm32(R_R11, 0x3FFF);
        self.storeR64(R_FS, sx.OFF_FS_DEOPT_TGT_PC, R_R11);
        self.patchRel32Here(skip_d);
        self.movR32R32(R_R11, R_R10); self.andR32Imm32(R_R11, 0x3FFF);
        self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE); self.leaR64Idx(R_IP, R_IP, R_R11, 3, 0);
        self.shrR64Imm8(R_R10, 43); self.andR32Imm32(R_R10, 0x1F); self.shlR64Imm8(R_R10, 4);
        const isl_fix = try self.emitMovImm64SelfFixup(alloc, R_RAX);
        self.self_fixups.items[isl_fix].exact_off = 0;
        self.addR64R64(R_RAX, R_R10);
        self.aluR64Imm(0, 4, 8); // add $8, %rsp (discard call ret_addr)
        self.norm_exit_desc_stub_rsp_end = @intCast(self.pos);
        self.jmpReg(R_RAX);
        self.norm_exit_desc_stub_end = @intCast(self.pos);
    }

    pub fn emitRasExitDescStub(self: *StencilCodeBuf, alloc: std.mem.Allocator) !void {
        while ((self.pos & 15) != 0) self.b(0x90);
        self.ras_exit_desc_stub_off = @intCast(self.pos);
        self.loadR64(R_R10, 4, 0); // ret_addr = rcalls_start + idx*5 + 5
        self.fix_rcold_calls = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.b(0x49); self.b(0x29); self.b(0xC2); // sub %rax, %r10
        self.movR32R32(R_R10, R_R10);
        self.movImm32z(R_R11, 0xCCCC_CCCD);
        self.b(0x4D); self.b(0x0F); self.b(0xAF); self.b(0xD3); // imul %r11, %r10
        self.shrR64Imm8(R_R10, 34); // idx = delta / 5
        self.fix_rcold_descs = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.loadIdxR64Scale(R_R10, R_RAX, R_R10, 3); // d = u64[idx]
        // d: fn_idx:16 | bc_pc:14 << 16 | bs:14 << 30 | bc_cost:15 << 44 | slot:5 << 59 (set_deopt=0)
        self.movR32R32(R_RAX, R_R10); self.andR32Imm32(R_RAX, 0xFFFF);
        self.movR64R64(R_RDX, R_R10); self.shrR64Imm8(R_RDX, 16); self.andR32Imm32(R_RDX, 0x3FFF);
        self.movR64R64(R_RCX_TMP, R_R10); self.shrR64Imm8(R_RCX_TMP, 30); self.andR32Imm32(R_RCX_TMP, 0x3FFF);
        self.movR64R64(R_R11, R_R10); self.shrR64Imm8(R_R11, 44); self.andR32Imm32(R_R11, 0x7FFF);
        self.shlR64Imm8(R_R11, 16); self.orR64R64(R_RCX_TMP, R_R11);
        self.shrR64Imm8(R_R10, 59); self.shlR64Imm8(R_R10, 32); self.orR64R64(R_RCX_TMP, R_R10);
        // Keep the 8 B return address pushed by `call ras_exit_desc_stub`: `ras_exit_fast`/`ras_exit_stub` expect `call`'s 8 B slot (104+8=112).
        self.jmpRel32Off(self.ras_exit_fast_off);
        self.ras_exit_desc_stub_end = @intCast(self.pos);
    }

    // Compact RAS call-miss unpacker (SEH kind=0 leaf: preserves `call`'s 8 B return slot for `ras_exit_fast`/`ras_exit_stub`).
    // w0: fn_idx:16 | bc_pc:14<<16 | bs:14<<30 | bc_cost:15<<44 | is_dyn:1<<59
    // w1: target_idx:16 | arg_base:16<<16 | argc:16<<32 | dst:16<<48
    pub fn emitRasMissDescStub(self: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule) !void {
        while ((self.pos & 15) != 0) self.b(0x90);
        self.ras_miss_desc_stub_off = @intCast(self.pos);
        self.movR32R32(R_R9, R_RAX); // preserve dynamic target_idx (%eax) in %r9d!
        self.loadR64(R_R10, 4, 0);
        self.fix_rmiss_calls = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.b(0x49); self.b(0x29); self.b(0xC2); // sub %rax, %r10
        self.movR32R32(R_R10, R_R10);
        self.movImm32z(R_R11, 0xCCCC_CCCD);
        self.b(0x4D); self.b(0x0F); self.b(0xAF); self.b(0xD3); // imul %r11, %r10
        self.shrR64Imm8(R_R10, 34); // idx = delta / 5
        self.shlR64Imm8(R_R10, 4); // idx * 16
        self.fix_rmiss_descs = @intCast(try self.emitMovImm64SelfFixup(alloc, R_RAX));
        self.addR64R64(R_R10, R_RAX); // %r10 = &desc[idx]
        self.movImm64(R_RAX, @intFromPtr(mod)); self.storeR64(R_FS, sx.OFF_FS_CALLEE_MOD, R_RAX);
        self.loadR64(R_RDX, R_R10, 0); // w0
        self.loadR64(R_RCX_TMP, R_R10, 8); // w1
        self.b(0x48); self.b(0x0F); self.b(0xBA); self.b(0xE2); self.b(59); // btq $59, %rdx (is_dyn)
        const is_dyn_j = self.jccRel32(CC_B);
        self.movR32R32(R_R9, R_RCX_TMP); self.andR32Imm32(R_R9, 0xFFFF); // static target_idx
        self.patchRel32Here(is_dyn_j);
        self.storeR32(R_FS, sx.OFF_FS_CALLEE_IDX, R_R9);
        self.storeImm32_32(R_FS, sx.OFF_FS_HOT_SLOT, 0xFFFF_FFFF);
        self.shrR64Imm8(R_RCX_TMP, 16); self.storeR16(R_FS, sx.OFF_FS_ARG_BASE, R_RCX_TMP);
        self.shrR64Imm8(R_RCX_TMP, 16); self.storeR16(R_FS, sx.OFF_FS_ARGC, R_RCX_TMP);
        self.shrR64Imm8(R_RCX_TMP, 16); self.storeR16(R_FS, sx.OFF_FS_DST, R_RCX_TMP);
        self.storeImm8(R_FS, sx.OFF_FS_OVERLAP, 0); self.storeImm8(R_FS, sx.OFF_FS_PREPEND_ENV, 0);
        self.storeImm32_64(R_FS, sx.OFF_FS_ENV_OBJ, 0);
        // Unpack w0 (%rdx) into ras_exit_fast ABI: %eax=fn_idx, %edx=bc_pc, %rcx=bs|(bc_cost<<16)|(call_push<<32)
        self.movR32R32(R_RAX, R_RDX); self.andR32Imm32(R_RAX, 0xFFFF);
        self.movR64R64(R_RCX_TMP, R_RDX); self.shrR64Imm8(R_RCX_TMP, 30); self.andR32Imm32(R_RCX_TMP, 0x3FFF);
        self.movR64R64(R_R11, R_RDX); self.shrR64Imm8(R_R11, 44); self.andR32Imm32(R_R11, 0x7FFF);
        self.shlR64Imm8(R_R11, 16); self.orR64R64(R_RCX_TMP, R_R11);
        self.movImm64(R_R11, @as(u64, @intFromEnum(IslandSlot.call_push)) << 32); self.orR64R64(R_RCX_TMP, R_R11);
        self.shrR64Imm8(R_RDX, 16); self.andR32Imm32(R_RDX, 0x3FFF);
        self.jmpRel32Off(self.ras_exit_fast_off);
        self.ras_miss_desc_stub_end = @intCast(self.pos);
    }

    pub fn emitCallRel32Batch(self: *StencilCodeBuf, tgt_off: u32, count: usize) void {
        const bytes = count * 5;
        if (self.pos + bytes > self.buf.len) { self.overflow = true; self.pos += bytes; return; }
        var p = self.pos;
        const t: i64 = @intCast(tgt_off);
        const ptr = self.buf.ptr;
        for (0..count) |_| {
            ptr[p] = 0xE8;
            std.mem.writeInt(i32, ptr[p + 1 ..][0..4], @intCast(t - (@as(i64, @intCast(p)) + 5)), .little);
            p += 5;
        }
        self.pos = p;
    }
    pub fn emitU64Batch(self: *StencilCodeBuf, items: anytype) void {
        const bytes = items.len * 8;
        if (self.pos + bytes > self.buf.len) { self.overflow = true; self.pos += bytes; return; }
        var p = self.pos;
        const ptr = self.buf.ptr;
        for (items) |cf| {
            std.mem.writeInt(u64, ptr[p..][0..8], cf.desc, .little);
            p += 8;
        }
        self.pos = p;
    }
    // Branch fixup helpers
    pub fn jmpRel32(self: *StencilCodeBuf) u32 {
        const p = self.pos;
        if (p + 5 <= self.buf.len) { self.buf.ptr[p] = 0xE9; std.mem.writeInt(i32, self.buf.ptr[p + 1 ..][0..4], 0, .little); } else self.overflow = true;
        self.pos = p + 5; return @intCast(p + 1);
    }
    pub fn jccRel32(self: *StencilCodeBuf, cc: u8) u32 {
        const p = self.pos;
        if (p + 6 <= self.buf.len) { self.buf.ptr[p] = 0x0F; self.buf.ptr[p + 1] = cc; std.mem.writeInt(i32, self.buf.ptr[p + 2 ..][0..4], 0, .little); } else self.overflow = true;
        self.pos = p + 6; return @intCast(p + 2);
    }
    pub fn patchRel32Here(self: *StencilCodeBuf, patch_off: u32) void {
        if (patch_off + 4 <= self.buf.len) {
            const rel: i64 = @as(i64, @intCast(self.pos)) - (@as(i64, patch_off) + 4);
            std.mem.writeInt(i32, self.buf[patch_off..][0..4], @intCast(rel), .little);
        }
    }
    pub fn emitColdJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jccRel32(cc);
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
            .in_ras = self.in_ras,
            .ras_fn_idx = self.ras_fn_idx,
        });
    }
    pub fn emitColdJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, blk_start: u16, blk_cost: u16, slot: IslandSlot) !void {
        const po = self.jmpRel32();
        try self.cold_fixups.append(alloc, .{
            .patch_off = po,
            .bc_pc = @intCast(bc_pc),
            .blk_start = blk_start,
            .blk_cost = blk_cost,
            .slot = slot,
            .flush_plan_idx = self.active_flush_plan_idx,
            .in_ras = self.in_ras,
            .ras_fn_idx = self.ras_fn_idx,
        });
    }
    pub fn emitDeoptTgtJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, bc_pc: usize, blk_start: u16, blk_cost: u16, tgt_pc: usize) !void {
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
            .in_ras = self.in_ras,
            .ras_fn_idx = self.ras_fn_idx,
        });
    }
    pub fn emitRasCallFixup(self: *StencilCodeBuf, alloc: std.mem.Allocator, tgt_fn_idx: u32) !void {
        self.b(0xE8);
        const po: u32 = @intCast(self.pos);
        self.i32le(0);
        try self.ras_call_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = tgt_fn_idx });
    }
    pub fn emitRasMissJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, fix: sx.RasMissFixup) !void {
        var f = fix;
        f.patch_off = self.jccRel32(cc);
        try self.ras_miss_fixups.append(alloc, f);
    }
    pub fn emitRasMissJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, fix: sx.RasMissFixup) !void {
        var f = fix;
        f.patch_off = self.jmpRel32();
        try self.ras_miss_fixups.append(alloc, f);
    }
    pub fn addMem32Imm8Fs(self: *StencilCodeBuf, disp: i32, imm: u8) void {
        self.b(0x83); self.b(0x87);
        self.i32le(disp);
        self.b(imm);
    }
    pub fn subMem32Imm8Fs(self: *StencilCodeBuf, disp: i32, imm: u8) void {
        self.b(0x83); self.b(0xAF);
        self.i32le(disp);
        self.b(imm);
    }
    pub fn emitRasExitCall(self: *StencilCodeBuf, fn_idx: u32, bc_pc: u32, bs: u16, bc_cost: u16, slot: IslandSlot, set_deopt: bool, deopt_tgt_pc: u32) void {
        self.movImm32z(R_RAX, fn_idx); self.movImm32z(R_RDX, bc_pc);
        const packed_rcx: u64 = @as(u64, bs) | (@as(u64, bc_cost) << 16) | (@as(u64, @intFromEnum(slot)) << 32) | (if (set_deopt) @as(u64, 1) << 40 else 0);
        self.movImm64(R_RCX_TMP, packed_rcx);
        if (set_deopt) {
            self.movImm32z(R_R8, deopt_tgt_pc);
        }
        self.callRel32Off(self.ras_exit_fast_off);
    }
    inline fn patchBackRel32(self: *StencilCodeBuf, patch_off: u32, tgt_off: u32) void {
        if (!self.overflow and patch_off + 4 <= self.buf.len) {
            std.mem.writeInt(i32, self.buf[patch_off..][0..4], @intCast(@as(i64, tgt_off) - (@as(i64, patch_off) + 4)), .little);
        }
    }
    pub fn emitSeedEntryTags(self: *StencilCodeBuf, base_disp: i32, start: usize, rcnt: usize, entry_tags: []const ValTag) void {
        if (start >= rcnt) return;
        const et: []const u8 = @ptrCast(entry_tags);
        const copy_end: usize = @min(et.len, rcnt);
        const z_start: usize = @max(start, copy_end);
        if (rcnt - start <= 80) {
            var k: usize = start;
            while (k + 8 <= copy_end) : (k += 8) {
                const q = std.mem.readInt(u64, et[k..][0..8], .little);
                if (q == 0) self.storeImm32_64(R_TAGS, base_disp + @as(i32, @intCast(k)), 0) else { self.movImm64(R_RAX, q); self.storeR64(R_TAGS, base_disp + @as(i32, @intCast(k)), R_RAX); }
            }
            if (k + 4 <= copy_end) { self.storeImm32_32(R_TAGS, base_disp + @as(i32, @intCast(k)), std.mem.readInt(u32, et[k..][0..4], .little)); k += 4; }
            while (k < copy_end) : (k += 1) self.storeImm8(R_TAGS, base_disp + @as(i32, @intCast(k)), et[k]);
            var z: usize = z_start;
            while (z + 8 <= rcnt) : (z += 8) self.storeImm32_64(R_TAGS, base_disp + @as(i32, @intCast(z)), 0);
            if (z + 4 <= rcnt) { self.storeImm32_32(R_TAGS, base_disp + @as(i32, @intCast(z)), 0); z += 4; }
            while (z < rcnt) : (z += 1) self.storeImm8(R_TAGS, base_disp + @as(i32, @intCast(z)), 0);
            return;
        }
        if (start < copy_end) {
            self.movImm64(R_RAX, @intFromPtr(et.ptr + start)); self.leaR64(R_RDX, R_TAGS, base_disp + @as(i32, @intCast(start)));
            self.movImm32z(R_RCX_TMP, @intCast(copy_end - start)); self.aluR32Imm(7, R_RCX_TMP, 8);
            const skip_q = self.jccRel32(CC_B); const qlp: u32 = @intCast(self.pos);
            self.loadR64(R_R10, R_RAX, 0); self.storeR64(R_RDX, 0, R_R10); self.aluR64Imm(0, R_RAX, 8);
            self.aluR64Imm(0, R_RDX, 8); self.aluR32Imm(5, R_RCX_TMP, 8); self.aluR32Imm(7, R_RCX_TMP, 8);
            self.patchBackRel32(self.jccRel32(CC_AE), qlp); self.patchRel32Here(skip_q);
            self.testR32R32(R_RCX_TMP, R_RCX_TMP); const skip_b = self.jccRel32(CC_E); const blp: u32 = @intCast(self.pos);
            self.loadU8z(R_R10, R_RAX, 0); self.storeU8(R_RDX, 0, R_R10); self.aluR64Imm(0, R_RAX, 1);
            self.aluR64Imm(0, R_RDX, 1); self.aluR32Imm(5, R_RCX_TMP, 1);
            self.patchBackRel32(self.jccRel32(CC_NE), blp); self.patchRel32Here(skip_b);
        }
        if (z_start < rcnt) {
            if (rcnt - z_start <= 48) {
                var z: usize = z_start;
                while (z + 8 <= rcnt) : (z += 8) self.storeImm32_64(R_TAGS, base_disp + @as(i32, @intCast(z)), 0);
                if (z + 4 <= rcnt) { self.storeImm32_32(R_TAGS, base_disp + @as(i32, @intCast(z)), 0); z += 4; }
                while (z < rcnt) : (z += 1) self.storeImm8(R_TAGS, base_disp + @as(i32, @intCast(z)), 0);
            } else {
                self.leaR64(R_RDX, R_TAGS, base_disp + @as(i32, @intCast(z_start))); self.movImm32z(R_RCX_TMP, @intCast(rcnt - z_start));
                self.xorR32R32(R_RAX, R_RAX); self.aluR32Imm(7, R_RCX_TMP, 8);
                const skip_zq = self.jccRel32(CC_B); const zqlp: u32 = @intCast(self.pos);
                self.storeR64(R_RDX, 0, R_RAX); self.aluR64Imm(0, R_RDX, 8); self.aluR32Imm(5, R_RCX_TMP, 8); self.aluR32Imm(7, R_RCX_TMP, 8);
                self.patchBackRel32(self.jccRel32(CC_AE), zqlp); self.patchRel32Here(skip_zq);
                self.testR32R32(R_RCX_TMP, R_RCX_TMP); const skip_zb = self.jccRel32(CC_E); const zblp: u32 = @intCast(self.pos);
                self.storeU8(R_RDX, 0, R_RAX); self.aluR64Imm(0, R_RDX, 1); self.aluR32Imm(5, R_RCX_TMP, 1);
                self.patchBackRel32(self.jccRel32(CC_NE), zblp); self.patchRel32Here(skip_zb);
            }
        }
    }
    pub fn emitRasProlog(self: *StencilCodeBuf, fi: u32, func: *const bc.VerifiedFunction) void {
        // EXACT 4-byte prolog for Win64 SEH UWOP_ALLOC_SMALL 40: `48 83 EC 28`
        self.b(0x48); self.b(0x83); self.b(0xEC); self.b(40);
        // Save caller_fn_idx|call_pc (%r8), dst_reg (%r9d), callee_fn_idx ($fi), caller_vals (%r13), caller_tags (%r14)
        self.storeR64(4, 0, R_R8); self.storeR32(4, 8, R_R9); self.storeImm32_32(4, 12, fi); self.storeR64(4, 16, R_VALS);
        self.storeR64(4, 24, R_TAGS);
        // Switch R_VALS (%r13) & R_TAGS (%r14) to callee window (%r10 / %r11)
        self.movR64R64(R_VALS, R_R10); self.movR64R64(R_TAGS, R_R11);
        // Seed entry_tags[param_count .. reg_count - 1], zero-filling past truncated entry_tags.len.
        self.emitSeedEntryTags(0, func.param_count, func.reg_count, func.predecoded.entry_tags);
    }
    pub fn emitRasThunks(self: *StencilCodeBuf, alloc: std.mem.Allocator, mod: *const bc.VerifiedModule, epoch: u64, hook_info: HotHookCheckInfo) !void {
        // 1. Leaf entry guard for `vm_resume_ras_root_shared` (%eax = body_off, %r12..%r15/%rdi untouched on bail!)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.vm_resume_ras_guard_off = @intCast(self.pos);
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_VREGS_EVER_ACTIVE, 0);
        const g1 = self.jccRel32(CC_NE);
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM); self.cmpMem8Imm8(R_R10, hook_info.off, hook_info.null_val);
        const g2 = self.jccRel32(CC_NE);
        self.movImm64(R_RCX_TMP, @intFromPtr(mod));
        self.cmpR64Mem(R_RCX_TMP, R_FS, sx.OFF_FS_CUR_MOD);
        const g3 = self.jccRel32(CC_NE);
        self.movImm64(R_RCX_TMP, epoch);
        self.cmpR64Mem(R_RCX_TMP, R_R10, sx.OFF_VM_CODE_EPOCH);
        const g4 = self.jccRel32(CC_NE);
        self.cmpMem64Imm32(R_R10, sx.OFF_VM_HOT_PATCHES, 0);
        const g5 = self.jccRel32(CC_NE);
        const g_ok = self.jmpRel32();
        inline for (.{ g1, g2, g3, g4, g5 }) |gm| self.patchRel32Here(gm);
        self.jmpIsland(.dispatch_bridge);
        self.patchRel32Here(g_ok);

        // 2. `vm_resume_ras_root_shared` body (SEH RasRange kind=1: sub $40, %rsp)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.vm_resume_ras_body_off = @intCast(self.pos);
        self.b(0x48); self.b(0x83); self.b(0xEC);
        self.b(40); // sub $40, %rsp (rsp % 16 == 0)
        self.storeR64(4, 0, R_IP); // save R_IP (%r12)
        self.leaR64(R_RCX_TMP, 4, 40); self.storeR64(R_FS, sx.OFF_FS_RAS_ROOT_RSP, R_RCX_TMP);
        // Compute fs.ras_max_depth = 1 + min(depth_limit - vm.depth, cf_len - cf_sp, (avail_bytes >> (step_shift+3)) -| 1, 128)
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM); self.loadR32(R_RCX_TMP, R_FS, sx.OFF_FS_DEPTH_LIMIT);
        self.loadR32(R_RDX, R_R10, sx.OFF_VM_DEPTH); self.subR32R32(R_RCX_TMP, R_RDX);
        const k_zero1 = self.jccRel32(CC_BE);
        self.loadR64(R_RDX, R_R10, sx.OFF_VM_CF_FRAMES_LEN);
        self.b(0x49); self.b(0x2B); self.b(0x92); self.i32le(sx.OFF_VM_CF_SP); // sub cf_sp, %rdx
        const k_zero2 = self.jccRel32(CC_BE);
        self.cmpR64R64(R_RDX, R_RCX_TMP); self.cmovccR32R32(0x42, R_RCX_TMP, R_RDX); // cmovb %edx, %ecx
        self.loadR64(R_RDX, R_R10, sx.OFF_VM_REG_FRAMES_CAP);
        self.b(0x49); self.b(0x2B); self.b(0x92); self.i32le(sx.OFF_VM_REG_FRAMES_LEN); // sub frames.len, %rdx
        const k_zero_af = self.jccRel32(CC_BE);
        self.cmpR64R64(R_RDX, R_RCX_TMP); self.cmovccR32R32(0x42, R_RCX_TMP, R_RDX); // cmovb %edx, %ecx
        var k_zero3: u32 = 0;
        if (self.ras_step_shift != 0) {
            const byte_shift: u8 = self.ras_step_shift + 3;
            self.loadR64(R_RDX, R_R10, sx.OFF_VM_REG_SCALARS_LEN); self.shlR64Imm8(R_RDX, 3);
            self.addR64Mem(R_RDX, R_R10, sx.OFF_VM_REG_SCALARS_PTR);
            self.b(0x4C); self.b(0x29); self.b(0xEA); // sub %r13, %rdx
            k_zero3 = self.jccRel32(CC_BE);
            self.shrR64Imm8(R_RDX, byte_shift);
            self.aluR32Imm(5, R_RDX, 1); // reserve 1 frame for root itself
            const k_zero4 = self.jccRel32(CC_BE);
            self.cmpR64R64(R_RDX, R_RCX_TMP);
            self.cmovccR32R32(0x42, R_RCX_TMP, R_RDX);
            const k_step_ok = self.jmpRel32();
            self.patchRel32Here(k_zero4);
            self.xorR32R32(R_RCX_TMP, R_RCX_TMP);
            self.patchRel32Here(k_step_ok);
        }
        self.aluR32Imm(7, R_RCX_TMP, 128); self.movImm32z(R_RDX, 128);
        self.cmovccR32R32(0x47, R_RCX_TMP, R_RDX); // cmova %edx, %ecx
        self.testR32R32(R_RCX_TMP, R_RCX_TMP);
        const k_zero5 = self.jccRel32(CC_E);
        self.aluR32Imm(0, R_RCX_TMP, 1);
        const k_set = self.jmpRel32();
        self.patchRel32Here(k_zero1); self.patchRel32Here(k_zero2); self.patchRel32Here(k_zero_af);
        if (self.ras_step_shift != 0) self.patchRel32Here(k_zero3);
        self.patchRel32Here(k_zero5);
        self.xorR32R32(R_RCX_TMP, R_RCX_TMP);
        self.patchRel32Here(k_set);
        self.storeR32(R_FS, sx.OFF_FS_RAS_MAX_DEPTH, R_RCX_TMP);
        const call_reh_po = @as(u32, @intCast(self.pos));
        self.b(0xE8);
        const call_reh_rel = @as(u32, @intCast(self.pos));
        self.i32le(0);
        _ = call_reh_po;
        // Back from Op.ret: (%rax = ret_raw, %dl = ret_tag)
        self.storeR64(R_FS, sx.OFF_FS_RET_RAW, R_RAX); self.storeU8(R_FS, sx.OFF_FS_RET_TAG, R_RDX);
        self.xorR32R32(R_RCX_TMP, R_RCX_TMP); self.storeR32(R_FS, sx.OFF_FS_RAS_DEPTH, R_RCX_TMP);
        self.storeR64(R_FS, sx.OFF_FS_RAS_ROOT_RSP, R_RCX_TMP); self.storeR32(R_FS, sx.OFF_FS_RAS_MAX_DEPTH, R_RCX_TMP);
        self.loadR64(R_IP, 4, 0);
        self.b(0x48); self.b(0x83); self.b(0xC4);
        self.b(40); // add $40, %rsp
        self.jmpIsland(.ret_state);
        self.vm_resume_ras_end = @intCast(self.pos);

        // 3. `resume_entry_helper` (SEH RasRange kind=1: sub $40, %rsp)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.resume_entry_helper_off = @intCast(self.pos);
        {
            const rel: i64 = @as(i64, self.resume_entry_helper_off) - (@as(i64, call_reh_rel) + 4);
            std.mem.writeInt(i32, self.buf[call_reh_rel..][0..4], @intCast(rel), .little);
        }
        self.b(0x48); self.b(0x83); self.b(0xEC);
        self.b(40); // sub $40, %rsp
        self.loadR32(R_RCX_TMP, R_FS, sx.OFF_FS_CUR_FN_IDX); self.storeR32(4, 0, R_RCX_TMP);
        self.storeImm32_32(4, 4, 0xFFFF_FFFF); // call_pc sentinel
        self.storeImm32_32(4, 8, 0xFFFF); // dst_reg = 0xFFFF sentinel
        self.storeR32(4, 12, R_RCX_TMP); // callee_fn_idx = cur_fn_idx
        self.storeR64(4, 16, R_VALS); self.storeR64(4, 24, R_TAGS); self.storeImm32_32(R_FS, sx.OFF_FS_RAS_DEPTH, 1);
        const sbase_fix = try self.emitMovImm64SelfFixup(alloc, R_R10);
        self.self_fixups.items[sbase_fix].exact_off = 0;
        self.movR32R32(R_RAX, R_RAX); self.addR64R64(R_RAX, R_R10);
        self.jmpReg(R_RAX);
        self.resume_entry_helper_end = @intCast(self.pos);

        // 4a. `ras_exit_fast` leaf bypass for `ras_depth == 1` (zero C call, zero 104 B frame, SEH kind=0!)
        // In: %eax = leaf_fn_idx, %edx = bc_pc, %rcx = bs|(bc<<16)|(slot<<32)|(set_deopt<<40), %r8d = deopt_tgt_pc
        while ((self.pos & 15) != 0) self.b(0x90);
        self.ras_exit_fast_off = @intCast(self.pos);
        self.b(0x83); self.b(0xBF);
        self.i32le(sx.OFF_FS_RAS_DEPTH);
        self.b(1); // cmpl $1, sx.OFF_FS_RAS_DEPTH(%rdi)
        const slow_mat_jcc = self.jccRel32(CC_A);
        // Save leaf_fn_idx (%eax) & bc_pc (%edx) & packed (%rcx) into LoopFrameState / regs and jump cleanly.
        self.storeR64(R_FS, sx.OFF_FS_SCALARS, R_VALS); self.storeR64(R_FS, sx.OFF_FS_TAGS, R_TAGS);
        // bs (u16) -> fs.blk_start (u64)
        self.b(0x44); self.b(0x0F); self.b(0xB7); self.b(0xC9); // movzwl %cx, %r9d
        self.storeR64(R_FS, sx.OFF_FS_BLK_START, R_R9);
        // bc_cost (u16) -> fs.blk_cost (u64)
        self.movR32R32(R_R9, R_RCX_TMP); self.shrR64Imm8(R_R9, 16); self.storeR64(R_FS, sx.OFF_FS_BLK_COST, R_R9);
        // if (set_deopt) fs.deopt_tgt_pc = deopt_tgt_pc
        self.b(0x48); self.b(0x0F); self.b(0xBA); self.b(0xE1); self.b(40); // btq $40, %rcx
        const skip_deopt = self.jccRel32(CC_B);
        const skip_deopt_nc = self.jmpRel32();
        self.patchRel32Here(skip_deopt);
        self.movR32R32(R_R8, R_R8); self.storeR64(R_FS, sx.OFF_FS_DEOPT_TGT_PC, R_R8);
        self.patchRel32Here(skip_deopt_nc);
        // R_IP = ops_base + bc_pc * 8
        self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE); self.movR32R32(R_RDX, R_RDX); self.leaR64Idx(R_IP, R_IP, R_RDX, 3, 0);
        // Compute island addr = slab_base + ((rcx >> 32) & 0xFF) * 16
        self.shrR64Imm8(R_RCX_TMP, 32); self.andR32Imm32(R_RCX_TMP, 0xFF); self.shlR64Imm8(R_RCX_TMP, 4);
        const isl_fix = try self.emitMovImm64SelfFixup(alloc, R_R10);
        self.self_fixups.items[isl_fix].exact_off = 0;
        self.addR64R64(R_R10, R_RCX_TMP);
        // Reset RAS state & unwind %rsp to root_rsp (16k + 8!)
        self.loadR64(4, R_FS, sx.OFF_FS_RAS_ROOT_RSP); self.xorR32R32(R_RAX, R_RAX);
        self.storeR32(R_FS, sx.OFF_FS_RAS_DEPTH, R_RAX); self.storeR64(R_FS, sx.OFF_FS_RAS_ROOT_RSP, R_RAX);
        self.storeR32(R_FS, sx.OFF_FS_RAS_MAX_DEPTH, R_RAX);
        self.jmpReg(R_R10);

        // 4b. `ras_exit_stub` (SEH RasRange kind=2: sub $104, %rsp)
        while ((self.pos & 15) != 0) self.b(0x90);
        self.ras_exit_stub_off = @intCast(self.pos);
        self.patchRel32Here(slow_mat_jcc); self.b(0x48); self.b(0x83); self.b(0xEC);
        self.b(104); // sub $104, %rsp (rsp % 16 == 0: 32B shadow + 64B RasExitInfo + 8B align)
        self.leaR64(R_R9, 4, 112); // cur_rsp = fast_entry %rsp
        self.storeR64(4, 32 + 0, R_R9); self.storeR64(4, 32 + 8, R_VALS); self.storeR64(4, 32 + 16, R_TAGS);
        self.storeR32(4, 32 + 24, R_RAX); // leaf_fn_idx
        self.storeR32(4, 32 + 28, R_RDX); // bc_pc
        self.storeR32(4, 32 + 32, R_RCX_TMP); // blk_start | (blk_cost << 16)
        self.shrR64Imm8(R_RCX_TMP, 32);
        self.storeU8(4, 32 + 36, R_RCX_TMP); // slot
        self.shrR64Imm8(R_RCX_TMP, 8);
        self.storeU8(4, 32 + 37, R_RCX_TMP); // set_deopt
        self.storeR32(4, 32 + 40, R_R8); // deopt_tgt_pc
        self.xorR32R32(R_R9, R_R9);
        self.storeR64(4, 32 + 48, R_R9); // out_root_rsp
        self.storeR64(4, 32 + 56, R_FS); // saved_fs
        if (builtin.target.os.tag == .windows) {
            self.movR64R64(R_RCX_TMP, R_FS); // arg 0 = fs
            self.leaR64(R_RDX, 4, 32); // arg 1 = &info
        } else {
            self.leaR64(R_RSI, 4, 32); // arg 1 = &info (arg 0 %rdi already fs!)
        }
        self.movImm64(R_RAX, @intFromPtr(&sx.materializeRasFramesToVm));
        self.b(0xFF);
        self.b(0xD0); // call *%rax
        self.loadR64(R_FS, 4, 32 + 56); self.loadR64(R_VALS, 4, 32 + 8); self.loadR64(R_TAGS, 4, 32 + 16);
        self.loadR32(R_RDX, 4, 32 + 28); // bc_pc (zero-ext)
        self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE); self.leaR64Idx(R_IP, R_IP, R_RDX, 3, 0);
        self.loadR64(4, 4, 32 + 48); // %rsp = out_root_rsp (16k + 8!)
        self.jmpReg(R_RAX);
        self.ras_exit_stub_end = @intCast(self.pos);
    }
    pub fn emitBcJmp(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jmpRel32();
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }
    pub fn emitBcJcc(self: *StencilCodeBuf, alloc: std.mem.Allocator, cc: u8, fn_idx: u32, tgt_pc: usize) !void {
        const po = self.jccRel32(cc);
        try self.bc_fixups.append(alloc, .{ .patch_off = po, .tgt_fn_idx = fn_idx, .tgt_pc = @intCast(tgt_pc) });
    }

    // Common guard helpers
    pub fn emitCheckManagedRefTagSafe(self: *StencilCodeBuf, alloc: std.mem.Allocator, tag_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadU8z(R_RAX, R_TAGS, @intCast(tag_reg)); self.aluR32Imm(7, R_RAX, 15);
        try self.emitColdJcc(alloc, CC_A, bc_pc, bs, bc_cost, miss_slot);
        self.movImm32z(R_R9, 0xC3E0);
        self.btR32R32(R_R9, R_RAX);
        try self.emitColdJcc(alloc, CC_AE, bc_pc, bs, bc_cost, miss_slot); // jnc (CF==0) -> miss!
    }

    pub fn emitCheckCompactHeader(self: *StencilCodeBuf, alloc: std.mem.Allocator, obj_reg: u8, tid_and_shape: u32, bc_pc: usize, bs: u16, bc_cost: u16, miss_slot: IslandSlot) !void {
        self.loadR64(R_R10, R_VALS, @as(i32, obj_reg) * 8); self.testR64R64(R_R10, R_R10);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, miss_slot);
        self.cmpMem32Imm32(R_R10, 4, 0xC000_0000);
        try self.emitColdJcc(alloc, CC_B, bc_pc, bs, bc_cost, miss_slot);
        self.loadR32(R_RAX, R_R10, 0); self.andR32Imm32(R_RAX, 0xFF00_FFFF); self.aluR32Imm(7, R_RAX, @bitCast(tid_and_shape));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, miss_slot);
    }

    pub fn emitFuelCheck(self: *StencilCodeBuf, alloc: std.mem.Allocator, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        self.cmpMem8Imm8(R_FS, sx.OFF_FS_FUEL_ENABLED, 0);
        const skip_off = self.jccRel32(CC_E);
        self.testR64R64(R_FUEL, R_FUEL);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .trap_fuel);
        self.aluR64Imm(5, R_FUEL, 1); // subq $1, %r15
        self.patchRel32Here(skip_off);
    }

    pub fn emitScratchLookup(self: *StencilCodeBuf, alloc: std.mem.Allocator, span_reg: u8, bc_pc: usize, bs: u16, bc_cost: u16) !void {
        // Expects tags[span_reg] == .scratch_span (16), resolves &vm.scratch_cache[way] into %r10
        self.cmpMem8Imm8(R_TAGS, @intCast(span_reg), @intFromEnum(ValTag.scratch_span));
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_VALS, @as(i32, span_reg) * 8); self.testR64R64(R_RAX, R_RAX);
        try self.emitColdJcc(alloc, CC_E, bc_pc, bs, bc_cost, .cold_pure);
        self.movR64R64(R_R9, R_RAX); self.shrR64Imm8(R_R9, 5); self.xorR64R64(R_R9, R_RAX); self.andR32Imm32(R_R9, 31);
        self.imulR64Imm(R_R9, R_R9, @sizeOf(interp.ScratchCacheEntry));
        self.loadR64(R_R10, R_FS, sx.OFF_FS_VM); self.leaR64(R_R10, R_R10, sx.OFF_VM_SCRATCH_CACHE); self.addR64R64(R_R10, R_R9);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_SCE_HANDLE);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
        self.loadR64(R_RAX, R_FS, sx.OFF_FS_SC_EPOCH);
        self.cmpR64Mem(R_RAX, R_R10, sx.OFF_SCE_EPOCH);
        try self.emitColdJcc(alloc, CC_NE, bc_pc, bs, bc_cost, .cold_pure);
    }

    pub fn emitBranchEnd(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, tgt_pc: usize) !void {
        // addq $bc_cost, fs.phys_ops -> %rax; cmpq fs.phys_limit, %rax; ja deopt_tgt; jmp tgt_pc
        const tgt_cost: i32 = @intCast(blocks[tgt_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX); self.aluR64Imm(0, R_RAX, tgt_cost);
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, tgt_pc);
        try self.emitBcJmp(alloc, fn_idx, tgt_pc);
    }

    pub fn emitCondBranch(self: *StencilCodeBuf, alloc: std.mem.Allocator, fn_idx: u32, blocks: []const BlockMeta, bc_pc: usize, bs: u16, bc_cost: u16, take_cc: u8, tgt_pc: usize) !void {
        // Assumes flags set by preceding cmp/test such that `take_cc` means take branch to tgt_pc!
        const take_off = self.jccRel32(take_cc);
        // Fallthrough -> bc_pc + 1
        const next_pc = bc_pc + 1;
        const next_cost: i32 = @intCast(blocks[next_pc].phys_cost);
        self.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); self.aluR64Imm(0, R_RAX, @intCast(bc_cost));
        self.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX); self.aluR64Imm(0, R_RAX, next_cost);
        self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
        try self.emitDeoptTgtJcc(alloc, CC_A, bc_pc, bs, bc_cost, next_pc);
        const ft_end = self.jmpRel32();
        self.patchRel32Here(take_off);
        try self.emitBranchEnd(alloc, fn_idx, blocks, bc_pc, bs, bc_cost, tgt_pc);
        self.patchRel32Here(ft_end);
    }

    pub fn emitColdTrailer(self: *StencilCodeBuf, alloc: std.mem.Allocator, fix: ColdExitFixup) !void {
        // Dirty-Register Flush Contract: flush ALL dirty pinned GPRs & XMMs (with +qNaN wash!)
        // BEFORE handing control to any exit/deopt/trap/OSR/breakpoint/yield/call/target handler.
        if (fix.flush_plan_idx != std.math.maxInt(u32)) {
            self.emitFlushPlan(&self.flush_plans.items[fix.flush_plan_idx]);
        }
        if (fix.jump_to_bc_fn != std.math.maxInt(u32)) {
            // Loop-exit flush stub: update blk_start/phys_ops & jump straight to target bytecode PC!
            self.loadR64(R_RAX, R_FS, sx.OFF_FS_PHYS_OPS); self.aluR64Imm(0, R_RAX, @intCast(fix.blk_cost));
            self.storeR64(R_FS, sx.OFF_FS_PHYS_OPS, R_RAX);
            self.aluR64Imm(0, R_RAX, @intCast(fix.deopt_tgt_pc)); // stores tgt_cost when jump_to_bc_fn != max
            self.cmpR64Mem(R_RAX, R_FS, sx.OFF_FS_PHYS_LIMIT);
            const deopt_po = self.jccRel32(CC_A);
            try self.bc_fixups.append(alloc, .{ .patch_off = self.jmpRel32(), .tgt_fn_idx = fix.jump_to_bc_fn, .tgt_pc = fix.jump_to_bc_pc });
            self.patchRel32Here(deopt_po);
            if (fix.in_ras) {
                self.emitRasExitCall(fix.ras_fn_idx, fix.bc_pc, fix.blk_start, fix.blk_cost, .deopt_tgt, true, fix.jump_to_bc_pc);
                return;
            }
            self.storeImm32_64(R_FS, sx.OFF_FS_BLK_START, fix.blk_start);
            self.storeImm32_64(R_FS, sx.OFF_FS_BLK_COST, fix.blk_cost);
            self.storeImm32_64(R_FS, sx.OFF_FS_DEOPT_TGT_PC, @intCast(fix.jump_to_bc_pc));
            self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE);
            const disp_d: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
            if (disp_d != 0) self.leaR64(R_IP, R_IP, disp_d);
            const island_d: i64 = @intCast(@as(usize, @intFromEnum(IslandSlot.deopt_tgt)) * 16);
            self.b(0xE9);
            const rel_d: i64 = island_d - (@as(i64, @intCast(self.pos)) + 4);
            self.i32le(@intCast(rel_d));
            return;
        }
        if (fix.in_ras) {
            self.emitRasExitCall(fix.ras_fn_idx, fix.bc_pc, fix.blk_start, fix.blk_cost, fix.slot, fix.set_deopt_tgt, fix.deopt_tgt_pc);
            return;
        }
        self.storeImm32_64(R_FS, sx.OFF_FS_BLK_START, fix.blk_start); self.storeImm32_64(R_FS, sx.OFF_FS_BLK_COST, fix.blk_cost);
        if (fix.set_deopt_tgt) {
            self.storeImm32_64(R_FS, sx.OFF_FS_DEOPT_TGT_PC, @intCast(fix.deopt_tgt_pc));
        }
        self.loadR64(R_IP, R_FS, sx.OFF_FS_OPS_BASE);
        const disp: i32 = @intCast(fix.bc_pc * @sizeOf(Inst8));
        if (disp != 0) self.leaR64(R_IP, R_IP, disp);
        const island_off: i64 = @intCast(@as(usize, @intFromEnum(fix.slot)) * 16);
        self.b(0xE9);
        const rel: i64 = island_off - (@as(i64, @intCast(self.pos)) + 4);
        self.i32le(@intCast(rel));
    }
};
