// SPDX-License-Identifier: MIT
//! Per-Module Shared Global Blocks (`ModuleGlobalBlock` & `ModuleGlobalTable`).
//! Eliminates VM vs AOT global split-brain and multi-`hot-dll`/`hot-so` slot `0` collisions:
//!   - Every logical module owns ONE GC-rooted `ModuleGlobalBlock` shared directly by both its
//!     VM functions (`@interpreted` / `.tbc`) and native AOT functions (`hot-dll`/`hot-so`/static).
//!   - Global slot addresses encode `(block_idx << 16) | local_slot`, giving each logical module
//!     an isolated `[0..65535]` local global address space while Block 0 (`base_offset = 0`)
//!     preserves 100% backward compatibility with direct `tsfg_rt_global_get/set(eng, slot)` callers.
//!   - `ModuleGlobalTable.visitRoots` is registered ONCE on `GenGc` so moving young-gen GC
//!     updates every managed `*GcObject` in every module global block in place with zero double-visit.
const std = @import("std");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");

pub const TsfgVal = core_rt.TsfgVal;

/// Stride separating per-module global slot ranges in flat `u32` encoded global slot space.
/// `encoded_slot = (block_idx << GLOBAL_BLOCK_SHIFT) | local_slot`.
pub const GLOBAL_BLOCK_SHIFT: u5 = 16;
pub const GLOBAL_BLOCK_STRIDE: u32 = @as(u32, 1) << GLOBAL_BLOCK_SHIFT;
pub const GLOBAL_LOCAL_MASK: u32 = GLOBAL_BLOCK_STRIDE - 1;
/// Strict 16-bit block index partition preventing VM vs process-global AOT global aliasing:
///   - `0`: engine default static/legacy block (`$default`)
///   - `1..32767`: per-engine VM `.tbc` modules (`allocBlock`)
///   - `32768..65534`: process-global AOT `hot-dll`/`hot-so` modules (`ensureBlockAtIndex`)
pub const VM_BLOCK_IDX_MIN: u32 = 1;
pub const VM_BLOCK_IDX_MAX: u32 = 32767;
pub const AOT_BLOCK_IDX_MIN: u32 = 32768;
pub const AOT_BLOCK_IDX_MAX: u32 = 65534;
pub const MAX_GLOBAL_SLOTS_PER_BLOCK: usize = 65535;

/// Single GC-rooted global storage block shared by VM and AOT code of one logical module.
pub const ModuleGlobalBlock = struct {
    block_idx: u32,
    base_offset: u32,
    module_key: [32]u8 = [_]u8{0} ** 32,
    has_key: bool = false,
    name: []u8 = &.{},
    slots: std.ArrayListUnmanaged(TsfgVal) = .empty,
    init_flags: std.ArrayListUnmanaged(bool) = .empty,
    refcount: u32 = 1,
    active: bool = true,

    pub fn deinit(self: *ModuleGlobalBlock, allocator: std.mem.Allocator) void {
        self.slots.deinit(allocator);
        self.init_flags.deinit(allocator);
        if (self.name.len > 0) allocator.free(self.name);
        self.name = &.{};
        self.active = false;
    }

    pub fn ensureCapacitySlots(self: *ModuleGlobalBlock, allocator: std.mem.Allocator, min_slots: usize) !void {
        if (min_slots > MAX_GLOBAL_SLOTS_PER_BLOCK) return error.GlobalSlotLimitExceeded;
        if (min_slots <= self.slots.items.len and min_slots <= self.init_flags.items.len) return;
        if (min_slots > self.slots.items.len) {
            const old_len = self.slots.items.len;
            try self.slots.resize(allocator, min_slots);
            @memset(self.slots.items[old_len..min_slots], TsfgVal.undef());
        }
        if (min_slots > self.init_flags.items.len) {
            const old_len = self.init_flags.items.len;
            try self.init_flags.resize(allocator, min_slots);
            @memset(self.init_flags.items[old_len..min_slots], false);
        }
    }

    pub fn isInitialized(self: *const ModuleGlobalBlock, local_slot: u32) bool {
        const idx: usize = local_slot;
        return idx < self.init_flags.items.len and idx < self.slots.items.len and self.init_flags.items[idx];
    }

    pub fn get(self: *const ModuleGlobalBlock, local_slot: u32) ?TsfgVal {
        const idx: usize = local_slot;
        if (idx >= self.init_flags.items.len or idx >= self.slots.items.len) return null;
        if (!self.init_flags.items[idx]) return null;
        return self.slots.items[idx];
    }

    pub fn set(self: *ModuleGlobalBlock, allocator: std.mem.Allocator, local_slot: u32, val: TsfgVal) !void {
        const idx: usize = local_slot;
        const needed = idx + 1;
        try self.ensureCapacitySlots(allocator, needed);
        self.slots.items[idx] = val;
        self.init_flags.items[idx] = true;
    }

    pub fn clear(self: *ModuleGlobalBlock) void {
        @memset(self.slots.items, TsfgVal.undef());
        @memset(self.init_flags.items, false);
    }
};

/// Engine-wide table owning all per-module `ModuleGlobalBlock` instances and one GC root hook.
pub const ModuleGlobalTable = struct {
    allocator: std.mem.Allocator,
    blocks: std.AutoHashMapUnmanaged(u32, *ModuleGlobalBlock) = .empty,
    next_block_idx: u32 = VM_BLOCK_IDX_MIN,
    gc_hook_attached: bool = false,
    cached_idx: u32 = 0,
    cached_blk: ?*ModuleGlobalBlock = null,

    pub fn init(allocator: std.mem.Allocator) !ModuleGlobalTable {
        var table = ModuleGlobalTable{
            .allocator = allocator,
        };
        errdefer table.deinit(null);
        // Always pre-create Block 0 (`base_offset = 0`) for static AOT / legacy direct callers.
        _ = try table.ensureBlockAtIndex(0, 0, null, "$default");
        return table;
    }

    pub fn attachGcHook(self: *ModuleGlobalTable, gen_gc: *gc.GenGc) !void {
        if (self.gc_hook_attached) return;
        try gen_gc.registerHandleHook(.{
            .ctx = self,
            .visit_fn = &visitRoots,
        });
        self.gc_hook_attached = true;
    }

    pub fn detachGcHook(self: *ModuleGlobalTable, gen_gc: *gc.GenGc) void {
        if (!self.gc_hook_attached) return;
        gen_gc.unregisterHandleHook(self);
        self.gc_hook_attached = false;
    }

    pub fn deinit(self: *ModuleGlobalTable, gen_gc: ?*gc.GenGc) void {
        if (gen_gc) |g| self.detachGcHook(g);
        var it = self.blocks.valueIterator();
        while (it.next()) |bp| {
            bp.*.deinit(self.allocator);
            self.allocator.destroy(bp.*);
        }
        self.blocks.deinit(self.allocator);
        self.blocks = .empty;
        self.cached_blk = null;
    }

    pub fn defaultBlock(self: *ModuleGlobalTable) *ModuleGlobalBlock {
        return self.blocks.get(0).?;
    }

    pub inline fn blockByIndex(self: *const ModuleGlobalTable, block_idx: u32) ?*ModuleGlobalBlock {
        if (self.cached_blk) |cb| {
            if (self.cached_idx == block_idx and cb.active) return cb;
        }
        const blk = self.blocks.get(block_idx) orelse return null;
        if (!blk.active) return null;
        const mut_self: *ModuleGlobalTable = @constCast(self);
        mut_self.cached_idx = block_idx;
        mut_self.cached_blk = blk;
        return blk;
    }

    /// Decode a flat `encoded_slot` (`(block_idx << 16) | local_slot`) into `(block_idx, local_slot)`.
    pub inline fn decodeSlot(encoded_slot: u32) struct { block_idx: u32, local_slot: u32 } {
        return .{
            .block_idx = encoded_slot >> GLOBAL_BLOCK_SHIFT,
            .local_slot = encoded_slot & GLOBAL_LOCAL_MASK,
        };
    }

    /// Encode `(block_idx, local_slot)` into a flat `u32` slot address.
    pub inline fn encodeSlot(block_idx: u32, local_slot: u32) u32 {
        return (block_idx << GLOBAL_BLOCK_SHIFT) | (local_slot & GLOBAL_LOCAL_MASK);
    }

    /// Find an existing active block by `module_key`, falling back to logical `name` ONLY when `module_key == null`.
    pub fn findBlock(self: *const ModuleGlobalTable, module_key: ?[32]u8, name: []const u8) ?*ModuleGlobalBlock {
        var it = self.blocks.valueIterator();
        if (module_key) |k| {
            while (it.next()) |bp| {
                const blk = bp.*;
                if (!blk.active) continue;
                if (blk.has_key and std.mem.eql(u8, &blk.module_key, &k)) return blk;
            }
            return null;
        }
        if (name.len == 0) return null;
        while (it.next()) |bp| {
            const blk = bp.*;
            if (!blk.active) continue;
            if (blk.name.len > 0 and std.mem.eql(u8, blk.name, name)) return blk;
        }
        return null;
    }

    /// Ensure a `ModuleGlobalBlock` exists at explicit `block_idx` (used for Block 0 and
    /// cross-engine shared dynamic libraries whose DLL shim holds a fixed `base_offset`).
    /// Rejects explicit collisions against live unrelated blocks and `min_slots > 65535`.
    pub fn ensureBlockAtIndex(
        self: *ModuleGlobalTable,
        block_idx: u32,
        min_slots: usize,
        module_key: ?[32]u8,
        name: []const u8,
    ) !*ModuleGlobalBlock {
        if (block_idx > AOT_BLOCK_IDX_MAX) return error.InvalidGlobalBlockIndex;
        if (min_slots > MAX_GLOBAL_SLOTS_PER_BLOCK) return error.GlobalSlotLimitExceeded;

        if (self.blocks.get(block_idx)) |existing| {
            if (block_idx != 0 and existing.active) {
                const same_module = if (module_key) |k|
                    (existing.has_key and std.mem.eql(u8, &existing.module_key, &k))
                else if (existing.has_key)
                    false
                else
                    (name.len > 0 and existing.name.len > 0 and std.mem.eql(u8, existing.name, name));
                if (!same_module) return error.GlobalBlockCollision;
            }
            if (min_slots > 0) try existing.ensureCapacitySlots(self.allocator, min_slots);
            if (existing.name.len == 0 and name.len > 0) {
                existing.name = try self.allocator.dupe(u8, name);
            }
            if (!existing.has_key) {
                if (module_key) |k| {
                    existing.module_key = k;
                    existing.has_key = true;
                }
            }
            existing.active = true;
            if (block_idx != 0) existing.refcount +|= 1;
            if (block_idx >= VM_BLOCK_IDX_MIN and block_idx <= VM_BLOCK_IDX_MAX and block_idx >= self.next_block_idx) {
                self.next_block_idx = if (block_idx == VM_BLOCK_IDX_MAX) VM_BLOCK_IDX_MIN else block_idx + 1;
            }
            return existing;
        }

        const blk = try self.allocator.create(ModuleGlobalBlock);
        errdefer self.allocator.destroy(blk);
        const dup_name: []u8 = if (name.len > 0) try self.allocator.dupe(u8, name) else &.{};
        errdefer if (dup_name.len > 0) self.allocator.free(dup_name);

        blk.* = .{
            .block_idx = block_idx,
            .base_offset = block_idx << GLOBAL_BLOCK_SHIFT,
            .module_key = module_key orelse [_]u8{0} ** 32,
            .has_key = module_key != null,
            .name = dup_name,
            .refcount = 1,
            .active = true,
        };
        errdefer blk.deinit(self.allocator);
        if (min_slots > 0) try blk.ensureCapacitySlots(self.allocator, min_slots);

        try self.blocks.put(self.allocator, block_idx, blk);
        if (block_idx >= VM_BLOCK_IDX_MIN and block_idx <= VM_BLOCK_IDX_MAX and block_idx >= self.next_block_idx) {
            self.next_block_idx = if (block_idx == VM_BLOCK_IDX_MAX) VM_BLOCK_IDX_MIN else block_idx + 1;
        }
        return blk;
    }

    /// Allocate a brand-new isolated VM `ModuleGlobalBlock` strictly within `[1..32767]`.
    pub fn allocBlock(
        self: *ModuleGlobalTable,
        min_slots: usize,
        module_key: ?[32]u8,
        name: []const u8,
    ) !*ModuleGlobalBlock {
        if (min_slots > MAX_GLOBAL_SLOTS_PER_BLOCK) return error.GlobalSlotLimitExceeded;
        const vm_span: u32 = VM_BLOCK_IDX_MAX - VM_BLOCK_IDX_MIN + 1;
        var candidate = self.next_block_idx;
        if (candidate < VM_BLOCK_IDX_MIN or candidate > VM_BLOCK_IDX_MAX) {
            candidate = VM_BLOCK_IDX_MIN;
        }
        var probes: u32 = 0;
        while (probes < vm_span) : (probes += 1) {
            if (!self.blocks.contains(candidate)) {
                self.next_block_idx = if (candidate == VM_BLOCK_IDX_MAX) VM_BLOCK_IDX_MIN else candidate + 1;
                return self.ensureBlockAtIndex(candidate, min_slots, module_key, name);
            }
            candidate = if (candidate == VM_BLOCK_IDX_MAX) VM_BLOCK_IDX_MIN else candidate + 1;
        }
        return error.GlobalBlockExhausted;
    }

    /// Look up an existing active block by `module_key`/`name` (incrementing `refcount` for shared
    /// VM + AOT logical module ownership), or allocate a fresh isolated VM block.
    pub fn acquireOrCreateSharedBlock(
        self: *ModuleGlobalTable,
        min_slots: usize,
        module_key: ?[32]u8,
        name: []const u8,
    ) !*ModuleGlobalBlock {
        if (min_slots > MAX_GLOBAL_SLOTS_PER_BLOCK) return error.GlobalSlotLimitExceeded;
        if (self.findBlock(module_key, name)) |existing| {
            if (min_slots > 0) try existing.ensureCapacitySlots(self.allocator, min_slots);
            if (existing.block_idx != 0) existing.refcount +|= 1;
            return existing;
        }
        return self.allocBlock(min_slots, module_key, name);
    }

    /// Decrement refcount on a non-default block; destroys storage when no module references remain.
    pub fn releaseBlock(self: *ModuleGlobalTable, block_idx: u32) void {
        if (block_idx == 0) return; // Block 0 lives for the lifetime of TsfgEngine.
        const blk = self.blocks.get(block_idx) orelse return;
        if (blk.refcount > 1) {
            blk.refcount -= 1;
            return;
        }
        if (self.cached_blk == blk or self.cached_idx == block_idx) {
            self.cached_blk = null;
            self.cached_idx = 0;
        }
        _ = self.blocks.remove(block_idx);
        blk.deinit(self.allocator);
        self.allocator.destroy(blk);
    }

    /// Direct flat read using an encoded global slot (`(block_idx << 16) | local_slot`).
    pub fn getEncoded(self: *const ModuleGlobalTable, encoded_slot: u32) ?TsfgVal {
        const d = decodeSlot(encoded_slot);
        const blk = self.blockByIndex(d.block_idx) orelse return null;
        return blk.get(d.local_slot);
    }

    /// Direct flat write using an encoded global slot (`(block_idx << 16) | local_slot`).
    pub fn setEncoded(self: *ModuleGlobalTable, encoded_slot: u32, val: TsfgVal) !void {
        const d = decodeSlot(encoded_slot);
        const blk = self.blockByIndex(d.block_idx) orelse
            try self.ensureBlockAtIndex(d.block_idx, @as(usize, d.local_slot) + 1, null, "");
        try blk.set(self.allocator, d.local_slot, val);
    }

    pub fn activeBlockCount(self: *const ModuleGlobalTable) usize {
        return self.blocks.count();
    }

    /// Single `GenGc` root visitor updating every managed `*GcObject` in all live `ModuleGlobalBlock`s.
    pub fn visitRoots(
        ctx: *anyopaque,
        updater: *const fn (*gc.GenGc, *?*gc.GcObject) gc.GcError!void,
        gc_inst: *gc.GenGc,
    ) gc.GcError!void {
        const self: *ModuleGlobalTable = @ptrCast(@alignCast(ctx));
        var it = self.blocks.valueIterator();
        while (it.next()) |bp| {
            const blk = bp.*;
            if (!blk.active) continue;
            for (blk.slots.items, 0..) |*slot_val, i| {
                if (i < blk.init_flags.items.len and !blk.init_flags.items[i]) continue;
                if (slot_val.isManaged()) {
                    var ptr = slot_val.asGcPtr();
                    if (ptr != null) {
                        try updater(gc_inst, &ptr);
                        slot_val.* = slot_val.withGcPtr(ptr);
                    }
                }
            }
        }
    }
};
