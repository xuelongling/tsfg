// SPDX-License-Identifier: MIT
//! Engine-Wide Unified Cross-Tier Function-Cell Registry (`CrossTierRegistry`).
//! First-class subsystem owned directly by `TsfgEngine` (independent of `HotReloadRuntime.attached_vm`):
//!   - Allocates monotonic non-overlapping engine-wide `[cell_base, cell_base + fn_count)` ID ranges
//!     for EVERY loaded VM bytecode module AND EVERY loaded AOT `hot-dll`/`hot-so` module.
//!   - Maps every global `fn_id` -> `CrossTierFnCell` (`tier: .vm | .aot`, `module_id`, `local_fn_idx`,
//!     VM/AOT target handles, shared `global_block_idx`, `env_param_shift`, `param_count`, `sig_hash`).
//!   - Eliminates VM closure -> AOT `call_indirect` `TRAP_INVALID_HANDLE` and allows closures &
//!     function references to cross AOT <-> VM <-> VM module boundaries seamlessly.
const std = @import("std");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const gc = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const globals_mod = @import("module-globals.zig");

pub const TsfgHotNativeFn = core_rt.TsfgHotNativeFn;
pub const ModuleGlobalBlock = globals_mod.ModuleGlobalBlock;
pub const ModuleGlobalTable = globals_mod.ModuleGlobalTable;

/// Bit 31 tags global engine cell IDs stored in closure headers (`cl_obj.scalars[0]`).
pub const GLOBAL_CELL_TAG_BIT: u32 = 0x8000_0000;
pub const GLOBAL_CELL_ID_MASK: u32 = 0x7FFF_FFFF;

/// Non-overlapping monotonic cell-ID spaces within a `TsfgEngine`:
///   - `0x0000_0000 .. 0x0FFF_FFFF`: Static AOT bootstrap (`tsfg_aot_bootstrap`) & R09 base slots
///   - `0x1000_0000 .. 0x1FFF_FFFF`: Dynamic ad-hoc closures / runtime-registered cells
///   - `0x2000_0000 .. 0x2FFF_FFFF`: Dynamic AOT `hot-dll`/`hot-so` modules
///   - `0x3000_0000 .. 0x6FFF_FFFF`: Loaded VM `.tbc` modules
pub const DYNAMIC_CELL_BASE: u32 = 0x1000_0000;
pub const AOT_MODULE_CELL_BASE: u32 = 0x2000_0000;
pub const VM_MODULE_CELL_BASE: u32 = 0x3000_0000;
pub const CELL_ID_LIMIT: u32 = 0x7000_0000;

pub const TierKind = enum(u8) {
    vm = 0,
    aot = 1,
};

pub const CrossTierFnCell = struct {
    fn_id: u32,
    tier: TierKind,
    module_id: u32 = 0,
    local_fn_idx: u32 = 0,
    vm_mod: ?*const bc.VerifiedModule = null,
    vm_inst: ?*vm.VmInstance = null,
    aot_fn_ptr: ?TsfgHotNativeFn = null,
    global_block_idx: u32 = 0,
    env_param_shift: bool = false,
    param_count: u16 = 0,
    sig_hash: [32]u8 = [_]u8{0} ** 32,
    active: bool = true,
};

pub const ModuleRegistration = struct {
    module_id: u32,
    cell_base: u32,
    fn_count: u32,
    global_block: *ModuleGlobalBlock,
};

pub const ModuleCellRange = struct {
    module_id: u32,
    tier: TierKind,
    cell_base: u32,
    fn_count: u32,
    global_block_idx: u32,
    vm_mod: ?*const bc.VerifiedModule = null,
    vm_inst: ?*vm.VmInstance = null,
};

/// Engine-wide unified function-cell & module-global registry owned by `TsfgEngine`.
pub const CrossTierRegistry = struct {
    allocator: std.mem.Allocator,
    globals: ModuleGlobalTable,
    cells: std.AutoHashMapUnmanaged(u32, CrossTierFnCell) = .empty,
    modules: std.AutoHashMapUnmanaged(u32, ModuleCellRange) = .empty,
    /// Reverse index from `(VerifiedModule ptr, local_fn_idx)` -> global `fn_id` for O(1) closure registration.
    vm_fn_lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    next_module_id: u32 = 1,
    next_dynamic_cell_id: u32 = DYNAMIC_CELL_BASE,
    next_aot_cell_base: u32 = AOT_MODULE_CELL_BASE,
    next_vm_cell_base: u32 = VM_MODULE_CELL_BASE,
    generation: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) !CrossTierRegistry {
        const globals = try ModuleGlobalTable.init(allocator);
        return .{
            .allocator = allocator,
            .globals = globals,
        };
    }

    pub fn attachGcHooks(self: *CrossTierRegistry, gen_gc: *gc.GenGc) !void {
        try self.globals.attachGcHook(gen_gc);
    }

    pub fn deinit(self: *CrossTierRegistry, gen_gc: ?*gc.GenGc) void {
        self.cells.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        self.vm_fn_lookup.deinit(self.allocator);
        self.globals.deinit(gen_gc);
        self.cells = .empty;
        self.modules = .empty;
        self.vm_fn_lookup = .empty;
    }

    inline fn vmFnKey(mod_ptr: *const bc.VerifiedModule, local_fn_idx: u32) u64 {
        const ptr_bits: u64 = @intFromPtr(mod_ptr);
        return (ptr_bits *% 0x9e3779b97f4a7c15) ^ (@as(u64, local_fn_idx) *% 0xbf58476d1ce4e5b9);
    }

    fn allocModuleId(self: *CrossTierRegistry) u32 {
        const id = self.next_module_id;
        self.next_module_id +|= 1;
        return id;
    }

    /// Inspect a verified bytecode function to determine whether register `r0` carries a
    /// compiler-synthesized lexical environment pointer (`parentEnvReg == 0`).
    pub fn fnExpectsEnvParam(f: *const bc.VerifiedFunction) bool {
        if (f.param_count == 0) return false;
        const op_env_get = @intFromEnum(bc.Op.env_get);
        const op_env_set = @intFromEnum(bc.Op.env_set);
        const op_env_new = @intFromEnum(bc.Op.env_new);
        const op_make_closure = @intFromEnum(bc.Op.make_closure);
        for (f.unfused_ops, 0..) |ins, pc| {
            if (ins.op == op_env_get and ins.a == 0) return true;
            if (ins.op == op_env_set and ins.a == 0) return true;
            if (ins.op == op_make_closure and ins.a == 0) return true;
            if (ins.op == op_env_new and ins.b == 0 and (pc == 1 or ins.imm32 != 0)) return true;
        }
        return false;
    }

    fn findCollisionEnd(self: *const CrossTierRegistry, base: u32, count: u32) ?u32 {
        const end = base +| count;
        var max_end: u32 = 0;
        var mod_it = self.modules.valueIterator();
        while (mod_it.next()) |m| {
            const m_span = @max(m.fn_count, 1);
            const m_end = m.cell_base +| m_span;
            if (base < m_end and m.cell_base < end) {
                if (m_end > max_end) max_end = m_end;
            }
        }
        if (max_end > base) return max_end;
        const cell_count = self.cells.count();
        if (cell_count == 0) return null;
        if (cell_count < count) {
            var cell_it = self.cells.keyIterator();
            while (cell_it.next()) |k| {
                const cid = k.*;
                if (cid >= base and cid < end) {
                    const next_end = cid +| 1;
                    if (next_end > max_end) max_end = next_end;
                }
            }
        } else {
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                if (self.cells.contains(base + i)) {
                    max_end = base + i + 1;
                }
            }
        }
        return if (max_end > base) max_end else null;
    }

    /// Reserve a collision-free `[base, base + max(fn_count, 1))` cell range inside `[floor, ceiling)`.
    /// Never overwrites live module ranges or cells on wrap-around and returns `error.CellRangeExhausted`
    /// if the partition cannot satisfy `fn_count`.
    pub fn reserveRange(self: *const CrossTierRegistry, cursor: *u32, floor: u32, ceiling: u32, fn_count: u32) !u32 {
        if (ceiling <= floor) return error.CellRangeExhausted;
        const capacity = ceiling - floor;
        const effective_count = @max(fn_count, 1);
        if (effective_count > capacity) return error.CellRangeExhausted;
        const pad_span = std.math.add(u32, effective_count, 16) catch effective_count;
        const step_span = @min(pad_span, capacity);

        var start = cursor.*;
        if (start < floor or start >= ceiling or ceiling - start < effective_count) {
            start = floor;
        }
        var candidate = start;
        var wrapped = false;
        while (true) {
            if (ceiling - candidate >= effective_count) {
                if (self.findCollisionEnd(candidate, effective_count)) |coll_end| {
                    if (coll_end >= ceiling or ceiling - coll_end < effective_count) {
                        if (wrapped) return error.CellRangeExhausted;
                        wrapped = true;
                        candidate = floor;
                    } else {
                        candidate = coll_end;
                    }
                    if (wrapped and candidate >= start) return error.CellRangeExhausted;
                    continue;
                }
                const next = candidate +| step_span;
                cursor.* = if (next >= ceiling) floor else next;
                return candidate;
            }
            if (wrapped) return error.CellRangeExhausted;
            wrapped = true;
            candidate = floor;
            if (candidate >= start) return error.CellRangeExhausted;
        }
    }

    pub fn bumpGeneration(self: *CrossTierRegistry) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    pub fn lookup(self: *const CrossTierRegistry, raw_fn_id: u32) ?CrossTierFnCell {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const cell = self.cells.get(clean_id) orelse return null;
        if (!cell.active) return null;
        return cell;
    }

    pub fn lookupPtr(self: *CrossTierRegistry, raw_fn_id: u32) ?*CrossTierFnCell {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const cell = self.cells.getPtr(clean_id) orelse return null;
        if (!cell.active) return null;
        return cell;
    }

    /// Register or update a single AOT native function cell at explicit `fn_id`
    /// (used by `tsfg_rt_register_hot_native`, `tsfg_aot_bootstrap`, and `loadHotLibraryEx`).
    pub fn registerAotCell(
        self: *CrossTierRegistry,
        raw_fn_id: u32,
        fn_ptr: ?TsfgHotNativeFn,
        module_id: u32,
        local_fn_idx: u32,
        global_block_idx: u32,
        env_param_shift: bool,
        param_count: u16,
    ) !void {
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const fp = fn_ptr orelse {
            if (self.cells.remove(clean_id)) {
                self.bumpGeneration();
            }
            return;
        };
        if (self.cells.getPtr(clean_id)) |existing| {
            if (existing.active and
                existing.tier == .aot and
                existing.aot_fn_ptr == fp and
                existing.module_id == module_id and
                existing.local_fn_idx == local_fn_idx and
                existing.global_block_idx == global_block_idx and
                existing.env_param_shift == env_param_shift and
                existing.param_count == param_count)
            {
                return;
            }
        }
        try self.cells.put(self.allocator, clean_id, .{
            .fn_id = clean_id,
            .tier = .aot,
            .module_id = module_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = null,
            .vm_inst = null,
            .aot_fn_ptr = fp,
            .global_block_idx = global_block_idx,
            .env_param_shift = env_param_shift,
            .param_count = param_count,
            .active = true,
        });
        self.bumpGeneration();
    }

    /// Register a single VM bytecode function cell at explicit `fn_id`.
    pub fn registerVmCell(
        self: *CrossTierRegistry,
        raw_fn_id: u32,
        module_id: u32,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
        local_fn_idx: u32,
        global_block_idx: u32,
        env_param_shift: bool,
    ) !void {
        if (local_fn_idx >= vm_mod.functions.len) return error.InvalidFunctionIndex;
        const clean_id = raw_fn_id & GLOBAL_CELL_ID_MASK;
        const f = &vm_mod.functions[local_fn_idx];
        try self.cells.put(self.allocator, clean_id, .{
            .fn_id = clean_id,
            .tier = .vm,
            .module_id = module_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
            .aot_fn_ptr = null,
            .global_block_idx = global_block_idx,
            .env_param_shift = env_param_shift,
            .param_count = f.param_count,
            .sig_hash = f.sig_hash,
            .active = true,
        });
        try self.vm_fn_lookup.put(self.allocator, vmFnKey(vm_mod, local_fn_idx), clean_id);
        self.bumpGeneration();
    }

    /// Allocate a monotonic engine-wide `cell_base` range + isolated (or shared) `ModuleGlobalBlock`
    /// for a loaded VM `.tbc` module, bind `vm_inst.cell_base` & `vm_inst.shared_globals`, and
    /// register every function `0..vm_mod.functions.len-1` in `CrossTierRegistry`.
    pub fn registerVmModule(
        self: *CrossTierRegistry,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
        shared_block_opt: ?*ModuleGlobalBlock,
        module_name: []const u8,
    ) !ModuleRegistration {
        const fn_count: u32 = @intCast(vm_mod.functions.len);
        const cell_base = try self.reserveRange(&self.next_vm_cell_base, VM_MODULE_CELL_BASE, CELL_ID_LIMIT, fn_count);
        const mod_id = self.allocModuleId();

        const gblock = if (shared_block_opt) |sb| blk: {
            try sb.ensureCapacitySlots(self.allocator, vm_mod.global_count);
            if (sb.block_idx != 0) sb.refcount +|= 1;
            break :blk sb;
        } else try self.globals.allocBlock(vm_mod.global_count, vm_mod.module_id, module_name);
        var module_registered = false;
        errdefer if (!module_registered) self.globals.releaseBlock(gblock.block_idx);

        // Bind VM instance to engine-wide cell base & shared ModuleGlobalBlock!
        vm_inst.cell_base = cell_base;
        vm_inst.has_engine_cell_base = true;
        vm_inst.shared_globals = gblock;

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .vm,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block_idx = gblock.block_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
        });
        module_registered = true;
        errdefer self.unregisterModule(mod_id);

        for (0..vm_mod.functions.len) |i| {
            const local_idx: u32 = @intCast(i);
            const cid = cell_base + local_idx;
            const expects_env = fnExpectsEnvParam(&vm_mod.functions[local_idx]);
            try self.registerVmCell(cid, mod_id, vm_mod, vm_inst, local_idx, gblock.block_idx, expects_env);
        }

        return .{
            .module_id = mod_id,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block = gblock,
        };
    }

    /// Bind a companion VM `.tbc` module onto an EXISTING AOT module's `cell_base` and
    /// `ModuleGlobalBlock` (used for `@interpreted` functions and `"vm"` `.tpkg` companion bytecode).
    /// Any slot `cell_base + i` NOT already occupied by an `.aot` function is registered as `.vm`!
    /// Existing `.aot` slots remain `.aot` (with `env_param_shift`/`param_count`/`sig_hash` populated
    /// from companion metadata) so VM -> AOT calls route natively through `vmToAotThunk`!
    pub fn bindCompanionVmModule(
        self: *CrossTierRegistry,
        aot_cell_base: u32,
        global_block: *ModuleGlobalBlock,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: *vm.VmInstance,
    ) !ModuleRegistration {
        const mod_id = self.allocModuleId();
        const fn_count: u32 = @intCast(vm_mod.functions.len);
        try global_block.ensureCapacitySlots(self.allocator, vm_mod.global_count);
        if (global_block.block_idx != 0) global_block.refcount +|= 1;
        var module_registered = false;
        errdefer if (!module_registered) self.globals.releaseBlock(global_block.block_idx);

        vm_inst.cell_base = aot_cell_base;
        vm_inst.has_engine_cell_base = true;
        vm_inst.shared_globals = global_block;

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .vm,
            .cell_base = aot_cell_base,
            .fn_count = fn_count,
            .global_block_idx = global_block.block_idx,
            .vm_mod = vm_mod,
            .vm_inst = vm_inst,
        });
        module_registered = true;
        errdefer self.unregisterModule(mod_id);

        for (0..vm_mod.functions.len) |i| {
            const local_idx: u32 = @intCast(i);
            const cid = aot_cell_base + local_idx;
            const f = &vm_mod.functions[local_idx];
            const expects_env = fnExpectsEnvParam(f);
            if (self.cells.getPtr(cid)) |existing| {
                if (existing.active and existing.tier == .aot) {
                    existing.env_param_shift = expects_env;
                    existing.param_count = f.param_count;
                    existing.sig_hash = f.sig_hash;
                    continue;
                }
            }
            try self.registerVmCell(cid, mod_id, vm_mod, vm_inst, local_idx, global_block.block_idx, expects_env);
        }

        return .{
            .module_id = mod_id,
            .cell_base = aot_cell_base,
            .fn_count = fn_count,
            .global_block = global_block,
        };
    }

    /// Reserve an AOT module's registration with explicit or auto-allocated `cell_base` & `ModuleGlobalBlock`.
    pub fn registerAotModule(
        self: *CrossTierRegistry,
        explicit_cell_base: ?u32,
        fn_count: u32,
        explicit_block_idx: ?u32,
        global_count: usize,
        module_key: ?[32]u8,
        module_name: []const u8,
    ) !ModuleRegistration {
        const cell_base = if (explicit_cell_base) |ecb|
            ecb
        else
            try self.reserveRange(&self.next_aot_cell_base, AOT_MODULE_CELL_BASE, VM_MODULE_CELL_BASE, fn_count);
        const mod_id = self.allocModuleId();
        const gblock = if (explicit_block_idx) |bidx|
            try self.globals.ensureBlockAtIndex(bidx, global_count, module_key, module_name)
        else
            try self.globals.allocBlock(global_count, module_key, module_name);
        errdefer self.globals.releaseBlock(gblock.block_idx);

        try self.modules.put(self.allocator, mod_id, .{
            .module_id = mod_id,
            .tier = .aot,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block_idx = gblock.block_idx,
        });

        return .{
            .module_id = mod_id,
            .cell_base = cell_base,
            .fn_count = fn_count,
            .global_block = gblock,
        };
    }

    /// Register or reuse a dynamic VM bytecode closure cell (e.g. from a patched module without a `cell_base`).
    /// Associates the cell with its owning registered `module_id` so `unregisterModule` purges it cleanly.
    pub fn registerOrReuseVmClosure(
        self: *CrossTierRegistry,
        vm_mod: *const bc.VerifiedModule,
        vm_inst: ?*vm.VmInstance,
        local_fn_idx: u32,
        global_block_idx: u32,
    ) !u32 {
        if (local_fn_idx >= vm_mod.functions.len) return error.InvalidFunctionIndex;
        const key = vmFnKey(vm_mod, local_fn_idx);
        if (self.vm_fn_lookup.get(key)) |existing_id| {
            if (self.cells.get(existing_id)) |c| {
                if (c.active and c.vm_mod == vm_mod and c.local_fn_idx == local_fn_idx) {
                    return existing_id;
                }
            }
        }
        var owner_mod_id: u32 = 0;
        var eff_inst = vm_inst;
        var eff_gblock = global_block_idx;
        var mod_it = self.modules.valueIterator();
        while (mod_it.next()) |m| {
            if (m.vm_mod == vm_mod or (vm_inst != null and m.vm_inst == vm_inst)) {
                owner_mod_id = m.module_id;
                if (eff_inst == null) eff_inst = m.vm_inst;
                if (eff_gblock == 0) eff_gblock = m.global_block_idx;
                break;
            }
        }
        const cid = try self.allocDynamicCellId();
        const f = &vm_mod.functions[local_fn_idx];
        try self.cells.put(self.allocator, cid, .{
            .fn_id = cid,
            .tier = .vm,
            .module_id = owner_mod_id,
            .local_fn_idx = local_fn_idx,
            .vm_mod = vm_mod,
            .vm_inst = eff_inst,
            .aot_fn_ptr = null,
            .global_block_idx = eff_gblock,
            .env_param_shift = fnExpectsEnvParam(f),
            .param_count = f.param_count,
            .sig_hash = f.sig_hash,
            .active = true,
        });
        errdefer _ = self.cells.remove(cid);
        try self.vm_fn_lookup.put(self.allocator, key, cid);
        self.bumpGeneration();
        return cid;
    }

    /// Register a dynamic standalone AOT function cell and return its monotonic engine-wide ID.
    pub fn registerDynamicAotCell(
        self: *CrossTierRegistry,
        fn_ptr: TsfgHotNativeFn,
        global_block_idx: u32,
        env_param_shift: bool,
        param_count: u16,
    ) !u32 {
        const cid = try self.allocDynamicCellId();
        try self.registerAotCell(cid, fn_ptr, 0, 0, global_block_idx, env_param_shift, param_count);
        return cid;
    }

    fn allocDynamicCellId(self: *CrossTierRegistry) !u32 {
        const span = AOT_MODULE_CELL_BASE - DYNAMIC_CELL_BASE;
        var candidate = self.next_dynamic_cell_id;
        if (candidate < DYNAMIC_CELL_BASE or candidate >= AOT_MODULE_CELL_BASE) {
            candidate = DYNAMIC_CELL_BASE;
        }
        var probes: u32 = 0;
        while (probes < span) : (probes += 1) {
            if (!self.cells.contains(candidate)) {
                const next = candidate + 1;
                self.next_dynamic_cell_id = if (next >= AOT_MODULE_CELL_BASE) DYNAMIC_CELL_BASE else next;
                return candidate;
            }
            candidate += 1;
            if (candidate >= AOT_MODULE_CELL_BASE) candidate = DYNAMIC_CELL_BASE;
        }
        return error.CellIdExhausted;
    }

    /// Rebind an already-registered module's `ModuleGlobalBlock` at resolution time (e.g. when a
    /// static module loads after a `.tpak` archive was mounted), atomically updating `vm_inst.shared_globals`,
    /// cell `global_block_idx`, and block refcounts without mutating globals during execution.
    pub fn rebindModuleGlobals(self: *CrossTierRegistry, module_id: u32, new_block_idx: u32) !void {
        if (module_id == 0) return;
        const range_ptr = self.modules.getPtr(module_id) orelse return;
        if (range_ptr.global_block_idx == new_block_idx) return;
        const new_block = self.globals.blockByIndex(new_block_idx) orelse return error.InvalidGlobalBlock;
        if (range_ptr.vm_mod) |vm_mod| {
            try new_block.ensureCapacitySlots(self.allocator, vm_mod.global_count);
        }
        const old_block_idx = range_ptr.global_block_idx;
        if (new_block_idx != 0) new_block.refcount +|= 1;
        range_ptr.global_block_idx = new_block_idx;
        if (range_ptr.vm_inst) |inst| {
            inst.shared_globals = new_block;
        }
        var it = self.cells.valueIterator();
        while (it.next()) |c| {
            if (c.module_id == module_id) {
                c.global_block_idx = new_block_idx;
            }
        }
        if (old_block_idx != 0) {
            self.globals.releaseBlock(old_block_idx);
        }
        self.bumpGeneration();
    }

    /// Unregister all cells owned by `module_id` (including dynamic VM closure cells referencing
    /// its `VerifiedModule`/`VmInstance`) and release its `ModuleGlobalBlock` reference.
    pub fn unregisterModule(self: *CrossTierRegistry, module_id: u32) void {
        if (module_id == 0) return;
        const range = self.modules.fetchRemove(module_id) orelse return;
        const info = range.value;
        while (true) {
            var batch: [64]u32 = undefined;
            var n: usize = 0;
            var it = self.cells.valueIterator();
            while (it.next()) |c| {
                const owned = (c.module_id == module_id) or
                    (info.vm_mod != null and c.vm_mod == info.vm_mod) or
                    (info.vm_inst != null and c.vm_inst == info.vm_inst);
                if (owned) {
                    batch[n] = c.fn_id;
                    n += 1;
                    if (n == batch.len) break;
                }
            }
            if (n == 0) break;
            for (batch[0..n]) |cid| {
                if (self.cells.fetchRemove(cid)) |kv| {
                    if (kv.value.vm_mod) |vm_m| {
                        const k = vmFnKey(vm_m, kv.value.local_fn_idx);
                        if (self.vm_fn_lookup.get(k)) |mapped_id| {
                            if (mapped_id == cid) _ = self.vm_fn_lookup.remove(k);
                        }
                    }
                }
            }
        }
        if (info.vm_inst) |inst| {
            inst.shared_globals = null;
            inst.has_engine_cell_base = false;
            inst.cell_base = 0;
        }
        self.globals.releaseBlock(info.global_block_idx);
        self.bumpGeneration();
    }

    pub fn activeCellCount(self: *const CrossTierRegistry) usize {
        return self.cells.count();
    }
};
