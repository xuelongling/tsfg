// SPDX-License-Identifier: MIT

const std = @import("std");
const gc_mod = @import("../gen-gc.zig");
const core_rt = @import("../tsfg-core-runtime.zig");
const values = @import("values.zig");
const string_ops = @import("string-ops.zig");
const array_ops = @import("array-ops.zig");

const GcObject = gc_mod.GcObject;
const RootFrame = gc_mod.RootFrame;
const RootSlot = gc_mod.RootSlot;
const RuntimeError = values.RuntimeError;
const TsfgVal = values.TsfgVal;
const R06Runtime = core_rt.R06Runtime;
const TAG_ARRAY = values.TAG_ARRAY;
const TAG_DELETED_SLOT = values.TAG_DELETED_SLOT;
const hashTsfgVal = values.hashTsfgVal;
const sameValueZero = values.sameValueZero;
const packMeta = values.packMeta;
const unpackVal = values.unpackVal;

const BUCKET_EMPTY: u32 = 0;
const BUCKET_TOMB: u32 = 0xFFFFFFFF;
pub const BUCKET_SLOT_MASK: u32 = 0x00FF_FFFF;

/// Swift/Rattle-style 32-byte static `TypeLayoutWitness` descriptor for unboxed generic containers (`T6-5`).
pub const TypeLayoutWitness = extern struct {
    elem_size: u32,
    elem_align: u16,
    val_tag: u16,
    eq_kind: u8, // 0 = sameValueZero, 1 = i32_exact, 2 = u64_bits, 3 = gc_ref_id, 4 = string_wtf8
    is_gc_ref: u8,
    reserved_u16: u16 = 0,
    reserved_u32: u32 = 0,
    hash_seed: u64 = 0,
    ptr_bitmap: u64 = 0,

    comptime {
        if (@sizeOf(TypeLayoutWitness) != 32) @compileError("TypeLayoutWitness must be 32 bytes");
    }
};

pub const WITNESS_I32 = TypeLayoutWitness{ .elem_size = 4, .elem_align = 4, .val_tag = values.TAG_I32, .eq_kind = 1, .is_gc_ref = 0, .hash_seed = 0x1111_2222_3333_4444 };
pub const WITNESS_F64 = TypeLayoutWitness{ .elem_size = 8, .elem_align = 8, .val_tag = values.TAG_F64, .eq_kind = 0, .is_gc_ref = 0 };
pub const WITNESS_REF = TypeLayoutWitness{ .elem_size = 8, .elem_align = 8, .val_tag = values.TAG_REF, .eq_kind = 3, .is_gc_ref = 1, .ptr_bitmap = 1 };
pub const WITNESS_STRING = TypeLayoutWitness{ .elem_size = 8, .elem_align = 8, .val_tag = values.TAG_STRING, .eq_kind = 4, .is_gc_ref = 1, .ptr_bitmap = 1 };

/// SwissTable-style 8-bit `h2` fingerprint mapped to `1..254` (never `0x00` EMPTY or `0xFF` TOMB).
pub inline fn h2FromHash(full_hash: u64) u8 {
    const raw: u8 = @truncate(full_hash >> 56);
    return if (raw == 0) 1 else if (raw == 0xFF) 0xFE else raw;
}

pub inline fn packBucket(h2: u8, slot_zero_based: usize) u32 {
    std.debug.assert(slot_zero_based + 1 <= BUCKET_SLOT_MASK);
    return (@as(u32, h2) << 24) | @as(u32, @intCast(slot_zero_based + 1));
}

pub inline fn bucketH2Matches(b: u32, h2: u8) bool {
    return @as(u8, @truncate(b >> 24)) == h2;
}

pub inline fn bucketSlotIndex(b: u32) usize {
    return @as(usize, b & BUCKET_SLOT_MASK) - 1;
}

inline fn readBucket(bytes: []const u8, idx: usize) u32 {
    return std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
}
inline fn writeBucket(bytes: []u8, idx: usize, val: u32) void {
    std.mem.writeInt(u32, bytes[idx * 4 ..][0..4], val, .little);
}
inline fn zeroBytesFast(bytes: []u8) void {
    if (bytes.len >= 8 and (@intFromPtr(bytes.ptr) & 7) == 0 and (bytes.len & 7) == 0) {
        gc_mod.nursery_mod.zeroAlignedBytes8(@alignCast(bytes.ptr), bytes.len);
    } else {
        @memset(bytes, 0);
    }
}

pub fn allocMap(rt: *R06Runtime) RuntimeError!*GcObject {
    const init_cap: usize = 4;
    const init_buckets: usize = 8;
    const obj = try rt.gc.allocFull(0, .map_obj, init_cap * 4, init_cap * 2, init_buckets * 4);
    obj.aux_u32 = 0; // live size
    obj.aux_u32_2 = 0; // entries_used
    obj.aux_u64 = 0; // tombstones
    return obj;
}

pub fn mapSize(map_obj: *const GcObject) u32 {
    return map_obj.aux_u32;
}

pub inline fn hashI32Key(key_i32: i32) u64 {
    const f: f64 = @floatFromInt(key_i32);
    const norm_bits: u64 = if (key_i32 == 0) 0 else @bitCast(f);
    return values.hashU64(norm_bits ^ 0x1111_2222_3333_4444);
}

pub inline fn hashRefKey(key_tag: u16, key_obj: ?*const GcObject) u64 {
    if (key_obj) |obj| {
        if (key_tag == values.TAG_STRING) return string_ops.stringHash(obj);
        return values.hashU64(obj.getExistingStableId() ^ (@as(u64, key_tag) << 56));
    }
    return values.hashU64(key_tag);
}

pub inline fn mapFindSlotRef(map_obj: *const GcObject, key_tag: u16, key_obj: *const GcObject) ?usize {
    const bcount = map_obj.bytes.len / 4;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const target_id = key_obj.getExistingStableId();
    if (target_id == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashU64(target_id ^ (@as(u64, key_tag) << 56));
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    const sc = map_obj.scalars;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(map_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const ktag: u16 = @truncate(sc[4 * slot]);
            if (ktag == key_tag and sc[4 * slot + 1] == target_id) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub inline fn mapFindSlotI32(map_obj: *const GcObject, key_i32: i32) ?usize {
    const bcount = map_obj.bytes.len / 4;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = hashI32Key(key_i32);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    const sc = map_obj.scalars;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(map_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[4 * slot];
            const ktag: u16 = @truncate(meta);
            if (ktag == values.TAG_I32) {
                if (@as(i32, @bitCast(@as(u32, @truncate(sc[4 * slot + 1])))) == key_i32) return slot;
            } else if (ktag != TAG_DELETED_SLOT) {
                const k = unpackVal(meta, sc[4 * slot + 1], map_obj.edges[2 * slot]);
                if (sameValueZero(k, TsfgVal.fromI32(key_i32))) return slot;
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn mapFindSlot(map_obj: *const GcObject, key: TsfgVal) ?usize {
    if (key.tag == values.TAG_I32) return mapFindSlotI32(map_obj, key.asI32());
    const bcount = map_obj.bytes.len / 4;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    if (key.tag != values.TAG_STRING and key.isManaged()) {
        if (key.asGcPtr()) |ko| {
            if (ko.getExistingStableId() == 0) return null;
        }
    }
    const mask = bcount - 1;
    const full_hash = hashTsfgVal(key);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(map_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const k = unpackVal(map_obj.scalars[4 * slot], map_obj.scalars[4 * slot + 1], map_obj.edges[2 * slot]);
            if (k.tag != TAG_DELETED_SLOT and sameValueZero(k, key)) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub fn mapGetI32(map_obj: *const GcObject, key_i32: i32) RuntimeError!TsfgVal {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    const slot = mapFindSlotI32(map_obj, key_i32) orelse return TsfgVal.undef();
    return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
}

pub fn mapHasI32(map_obj: *const GcObject, key_i32: i32) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    return mapFindSlotI32(map_obj, key_i32) != null;
}

pub fn mapSetI32(rt: *R06Runtime, map_slot: *?*GcObject, key_i32: i32, val_in: TsfgVal) RuntimeError!void {
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;
    if (mapFindSlotI32(m, key_i32)) |slot| {
        m.scalars[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
        if (val_in.isManaged()) {
            const vc = val_in.asGcPtr();
            m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
            try rt.gc.writeEdge(m, 2 * slot + 1, vc);
        } else {
            m.scalars[4 * slot + 3] = val_in.payload;
            if (m.edges[2 * slot + 1] != null) try rt.gc.writeEdge(m, 2 * slot + 1, null);
        }
        return;
    }
    const cap = m.edges.len / 2;
    const bcount = m.bytes.len / 4;
    var k_gc: ?*GcObject = null;
    var v_gc = val_in.asGcPtr();
    if (m.aux_u32_2 >= cap or (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
    }
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;
    const slot: usize = m.aux_u32_2;
    m.scalars[4 * slot + 0] = values.TAG_I32;
    m.scalars[4 * slot + 1] = @as(u32, @bitCast(key_i32));
    if (m.edges[2 * slot] != null) try rt.gc.writeEdge(m, 2 * slot, null);
    m.scalars[4 * slot + 2] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const vc = val.asGcPtr();
        m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
        try rt.gc.writeEdge(m, 2 * slot + 1, vc);
    } else {
        m.scalars[4 * slot + 3] = val.payload;
        if (m.edges[2 * slot + 1] != null) try rt.gc.writeEdge(m, 2 * slot + 1, null);
    }
    const cur_bcount = m.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = hashI32Key(key_i32);
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(m.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and m.aux_u64 > 0) m.aux_u64 -= 1;
            writeBucket(m.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    m.aux_u32 += 1;
    m.aux_u32_2 += 1;
}

pub fn mapGetRef(map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    if (key_obj == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapGet(map_obj, kv);
    }
    const slot = mapFindSlotRef(map_obj, key_tag, key_obj.?) orelse return TsfgVal.undef();
    return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
}

pub fn mapHasRef(map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    if (key_obj == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapHas(map_obj, kv);
    }
    return mapFindSlotRef(map_obj, key_tag, key_obj.?) != null;
}

pub fn mapSetRef(rt: *R06Runtime, map_slot: *?*GcObject, key_tag: u16, key_obj_in: ?*GcObject, val_in: TsfgVal) RuntimeError!void {
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;
    if (key_obj_in == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj_in) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapSet(rt, map_slot, kv, val_in);
    }
    if (mapFindSlotRef(m, key_tag, key_obj_in.?)) |slot| {
        m.scalars[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
        if (val_in.isManaged()) {
            const vc = val_in.asGcPtr();
            m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
            try rt.gc.writeEdge(m, 2 * slot + 1, vc);
        } else {
            m.scalars[4 * slot + 3] = val_in.payload;
            if (m.edges[2 * slot + 1] != null) try rt.gc.writeEdge(m, 2 * slot + 1, null);
        }
        return;
    }
    const cap = m.edges.len / 2;
    const bcount = m.bytes.len / 4;
    var k_gc: ?*GcObject = key_obj_in;
    var v_gc = val_in.asGcPtr();
    if (m.aux_u32_2 >= cap or (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
    }
    const kc = k_gc.?;
    const kc_id = rt.gc.getOrAssignStableId(kc);
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;
    const slot: usize = m.aux_u32_2;
    m.scalars[4 * slot + 0] = key_tag;
    m.scalars[4 * slot + 1] = kc_id;
    try rt.gc.writeEdge(m, 2 * slot, kc);
    m.scalars[4 * slot + 2] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const vc = val.asGcPtr();
        m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
        try rt.gc.writeEdge(m, 2 * slot + 1, vc);
    } else {
        m.scalars[4 * slot + 3] = val.payload;
        if (m.edges[2 * slot + 1] != null) try rt.gc.writeEdge(m, 2 * slot + 1, null);
    }
    const cur_bcount = m.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = values.hashU64(kc_id ^ (@as(u64, key_tag) << 56));
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(m.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and m.aux_u64 > 0) m.aux_u64 -= 1;
            writeBucket(m.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    m.aux_u32 += 1;
    m.aux_u32_2 += 1;
}

pub fn mapGet(map_obj: *const GcObject, key: TsfgVal) RuntimeError!TsfgVal {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    const slot = mapFindSlot(map_obj, key) orelse return TsfgVal.undef();
    return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
}

pub fn mapHas(map_obj: *const GcObject, key: TsfgVal) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    return mapFindSlot(map_obj, key) != null;
}

pub fn mapDelete(rt: *R06Runtime, map_obj: *GcObject, key: TsfgVal) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    const bcount = map_obj.bytes.len / 4;
    if (bcount == 0 or map_obj.aux_u32 == 0) return false;
    if (key.tag != values.TAG_STRING and key.isManaged()) {
        if (key.asGcPtr()) |ko| {
            if (ko.getExistingStableId() == 0) return false;
        }
    }
    const mask = bcount - 1;
    const del_hash = hashTsfgVal(key);
    const h2 = h2FromHash(del_hash);
    var h: usize = @intCast(del_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(map_obj.bytes, h);
        if (b == BUCKET_EMPTY) return false;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const k = unpackVal(map_obj.scalars[4 * slot], map_obj.scalars[4 * slot + 1], map_obj.edges[2 * slot]);
            if (k.tag != TAG_DELETED_SLOT and sameValueZero(k, key)) {
                writeBucket(map_obj.bytes, h, BUCKET_TOMB);
                map_obj.scalars[4 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                map_obj.scalars[4 * slot + 1] = 0;
                map_obj.scalars[4 * slot + 2] = 0;
                map_obj.scalars[4 * slot + 3] = 0;
                try rt.gc.writeEdge(map_obj, 2 * slot, null);
                try rt.gc.writeEdge(map_obj, 2 * slot + 1, null);
                map_obj.aux_u32 -= 1;
                map_obj.aux_u64 += 1;
                return true;
            }
        }
        h = (h + 1) & mask;
    }
    return false;
}

pub fn mapClear(rt: *R06Runtime, map_obj: *GcObject) RuntimeError!void {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    zeroBytesFast(map_obj.bytes);
    @memset(map_obj.scalars, 0);
    for (0..map_obj.edges.len) |i| {
        try rt.gc.writeEdge(map_obj, i, null);
    }
    map_obj.aux_u32 = 0;
    map_obj.aux_u32_2 = 0;
    map_obj.aux_u64 = 0;
}

fn mapRehashAndGrow(rt: *R06Runtime, map_slot: *?*GcObject, k_pin: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
    const m0 = map_slot.* orelse return error.InvalidObject;
    const old_cap = m0.edges.len / 2;
    const live = m0.aux_u32;
    var new_cap = @max(old_cap, 4);
    if (live * 2 >= new_cap) new_cap *= 2;
    var new_buckets: usize = 8;
    while (new_buckets < new_cap * 2) new_buckets *= 2;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = m0 },
        .{ .kind = .nullable_ref, .ptr = k_pin.* },
        .{ .kind = .nullable_ref, .ptr = v_pin.* },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, new_cap * 4, new_cap * 2, new_buckets * 4);
    const m = pin[0].ptr.?;
    map_slot.* = m;
    k_pin.* = pin[1].ptr;
    v_pin.* = pin[2].ptr;

    // Compact live entries in-place & rebuild open-addressing hash buckets
    zeroBytesFast(m.bytes);
    const mask = new_buckets - 1;
    var write_slot: usize = 0;
    const old_used: usize = m.aux_u32_2;
    for (0..old_used) |r| {
        const k = unpackVal(m.scalars[4 * r], m.scalars[4 * r + 1], m.edges[2 * r]);
        if (k.tag == TAG_DELETED_SLOT) continue;
        if (write_slot != r) {
            m.scalars[4 * write_slot + 0] = m.scalars[4 * r + 0];
            m.scalars[4 * write_slot + 1] = m.scalars[4 * r + 1];
            m.scalars[4 * write_slot + 2] = m.scalars[4 * r + 2];
            m.scalars[4 * write_slot + 3] = m.scalars[4 * r + 3];
            const ke = m.edges[2 * r];
            const ve = m.edges[2 * r + 1];
            try rt.gc.writeEdge(m, 2 * write_slot, ke);
            try rt.gc.writeEdge(m, 2 * write_slot + 1, ve);
            m.scalars[4 * r] = 0;
            m.scalars[4 * r + 1] = 0;
            m.scalars[4 * r + 2] = 0;
            m.scalars[4 * r + 3] = 0;
            try rt.gc.writeEdge(m, 2 * r, null);
            try rt.gc.writeEdge(m, 2 * r + 1, null);
        }
        const rh = hashTsfgVal(k);
        var h: usize = @intCast(rh & mask);
        while (readBucket(m.bytes, h) != BUCKET_EMPTY) h = (h + 1) & mask;
        writeBucket(m.bytes, h, packBucket(h2FromHash(rh), write_slot));
        write_slot += 1;
    }
    m.aux_u32 = @intCast(write_slot);
    m.aux_u32_2 = @intCast(write_slot);
    m.aux_u64 = 0;
    return m;
}

pub fn mapSet(rt: *R06Runtime, map_slot: *?*GcObject, key_in: TsfgVal, val_in: TsfgVal) RuntimeError!void {
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;

    // Fast update if key already exists
    if (mapFindSlot(m, key_in)) |slot| {
        m.scalars[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
        if (val_in.isManaged()) {
            const vc = val_in.asGcPtr();
            m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
            try rt.gc.writeEdge(m, 2 * slot + 1, vc);
        } else {
            m.scalars[4 * slot + 3] = val_in.payload;
            try rt.gc.writeEdge(m, 2 * slot + 1, null);
        }
        return;
    }

    const cap = m.edges.len / 2;
    const bcount = m.bytes.len / 4;
    var k_gc = key_in.asGcPtr();
    var v_gc = val_in.asGcPtr();
    if (m.aux_u32_2 >= cap or (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
    }
    const key = if (key_in.isManaged()) key_in.withGcPtr(k_gc) else key_in;
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

    const slot: usize = m.aux_u32_2;
    m.scalars[4 * slot + 0] = packMeta(key.tag, key.flags, key.aux);
    if (key.isManaged()) {
        const kc = key.asGcPtr();
        m.scalars[4 * slot + 1] = if (kc) |c| rt.gc.getOrAssignStableId(c) else 0;
        try rt.gc.writeEdge(m, 2 * slot, kc);
    } else {
        m.scalars[4 * slot + 1] = key.payload;
        try rt.gc.writeEdge(m, 2 * slot, null);
    }
    m.scalars[4 * slot + 2] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const vc = val.asGcPtr();
        m.scalars[4 * slot + 3] = if (vc) |c| c.getExistingStableId() else 0;
        try rt.gc.writeEdge(m, 2 * slot + 1, vc);
    } else {
        m.scalars[4 * slot + 3] = val.payload;
        try rt.gc.writeEdge(m, 2 * slot + 1, null);
    }

    const cur_bcount = m.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = hashTsfgVal(key);
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(m.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and m.aux_u64 > 0) m.aux_u64 -= 1;
            writeBucket(m.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    m.aux_u32 += 1;
    m.aux_u32_2 += 1;
}

/// Snapshot live `Map<K,V>` entries in insertion order as a dense GC `Array<[K, V]>`.
pub fn mapEntriesArray(rt: *R06Runtime, map_slot: *?*GcObject) RuntimeError!*GcObject {
    const m0 = map_slot.* orelse return error.InvalidObject;
    if (m0.kind != .map_obj) return error.InvalidObject;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = m0 },
        .{ .kind = .nullable_ref, .ptr = null }, // out_arr
        .{ .kind = .nullable_ref, .ptr = null }, // key_gc
        .{ .kind = .nullable_ref, .ptr = null }, // val_gc
        .{ .kind = .nullable_ref, .ptr = null }, // pair_arr
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    const out0 = try array_ops.allocArray(rt, 0, m0.aux_u32);
    pin[1].ptr = out0;

    const used: usize = pin[0].ptr.?.aux_u32_2;
    for (0..used) |r| {
        const m = pin[0].ptr.?;
        const k0 = unpackVal(m.scalars[4 * r], m.scalars[4 * r + 1], m.edges[2 * r]);
        if (k0.tag == TAG_DELETED_SLOT) continue;
        const v0 = unpackVal(m.scalars[4 * r + 2], m.scalars[4 * r + 3], m.edges[2 * r + 1]);
        pin[2].ptr = k0.asGcPtr();
        pin[3].ptr = v0.asGcPtr();

        const pair0 = try array_ops.allocArray(rt, 0, 2);
        pin[4].ptr = pair0;
        const k1 = if (k0.isManaged()) k0.withGcPtr(pin[2].ptr) else k0;
        _ = try array_ops.arrayPush(rt, &pin[4].ptr, k1);
        const v1 = if (v0.isManaged()) v0.withGcPtr(pin[3].ptr) else v0;
        _ = try array_ops.arrayPush(rt, &pin[4].ptr, v1);

        const pair_val = TsfgVal.fromManaged(TAG_ARRAY, pin[4].ptr.?);
        _ = try array_ops.arrayPush(rt, &pin[1].ptr, pair_val);
        pin[2].ptr = null;
        pin[3].ptr = null;
        pin[4].ptr = null;
    }
    map_slot.* = pin[0].ptr;
    return pin[1].ptr.?;
}

// ------------------------------------------------------------------------
// Managed Hash-Indexed `Set<T>` under GenGc (`.set_obj`)
// ------------------------------------------------------------------------
pub fn allocSet(rt: *R06Runtime) RuntimeError!*GcObject {
    const init_cap: usize = 4;
    const init_buckets: usize = 8;
    const obj = try rt.gc.allocFull(0, .set_obj, init_cap * 2, init_cap, init_buckets * 4);
    obj.aux_u32 = 0; // live size
    obj.aux_u32_2 = 0; // entries_used
    obj.aux_u64 = 0; // tombstones
    return obj;
}

pub fn setSize(set_obj: *const GcObject) u32 {
    return set_obj.aux_u32;
}

pub inline fn setFindSlotI32(set_obj: *const GcObject, val_i32: i32) ?usize {
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = hashI32Key(val_i32);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    const sc = set_obj.scalars;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[2 * slot];
            const etag: u16 = @truncate(meta);
            if (etag == values.TAG_I32) {
                if (@as(i32, @bitCast(@as(u32, @truncate(sc[2 * slot + 1])))) == val_i32) return slot;
            } else if (etag != TAG_DELETED_SLOT) {
                const elem = unpackVal(meta, sc[2 * slot + 1], set_obj.edges[slot]);
                if (sameValueZero(elem, TsfgVal.fromI32(val_i32))) return slot;
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn setFindSlot(set_obj: *const GcObject, val: TsfgVal) ?usize {
    if (val.tag == values.TAG_I32) return setFindSlotI32(set_obj, val.asI32());
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    if (val.tag != values.TAG_STRING and val.isManaged()) {
        if (val.asGcPtr()) |vo| {
            if (vo.getExistingStableId() == 0) return null;
        }
    }
    const mask = bcount - 1;
    const full_hash = hashTsfgVal(val);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const elem = unpackVal(set_obj.scalars[2 * slot], set_obj.scalars[2 * slot + 1], set_obj.edges[slot]);
            if (elem.tag != TAG_DELETED_SLOT and sameValueZero(elem, val)) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub fn setHasI32(set_obj: *const GcObject, val_i32: i32) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    return setFindSlotI32(set_obj, val_i32) != null;
}

pub fn setAddI32(rt: *R06Runtime, set_slot: *?*GcObject, val_i32: i32) RuntimeError!void {
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    if (setFindSlotI32(s, val_i32) != null) return;
    const cap = s.edges.len;
    const bcount = s.bytes.len / 4;
    var v_gc: ?*GcObject = null;
    if (s.aux_u32_2 >= cap or (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
    }
    const slot: usize = s.aux_u32_2;
    s.scalars[2 * slot + 0] = values.TAG_I32;
    s.scalars[2 * slot + 1] = @as(u32, @bitCast(val_i32));
    if (s.edges[slot] != null) try rt.gc.writeEdge(s, slot, null);
    const cur_bcount = s.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = hashI32Key(val_i32);
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(s.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and s.aux_u64 > 0) s.aux_u64 -= 1;
            writeBucket(s.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

pub inline fn setFindSlotRef(set_obj: *const GcObject, val_tag: u16, val_obj: *const GcObject) ?usize {
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const target_id = val_obj.getExistingStableId();
    if (target_id == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashU64(target_id ^ (@as(u64, val_tag) << 56));
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    const sc = set_obj.scalars;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const etag: u16 = @truncate(sc[2 * slot]);
            if (etag == val_tag and sc[2 * slot + 1] == target_id) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub fn setHasRef(set_obj: *const GcObject, val_tag: u16, val_obj: ?*GcObject) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    if (val_obj == null or val_tag == values.TAG_STRING or !gc_mod.isManagedValTag(val_tag)) {
        const vv: TsfgVal = if (val_obj) |o| TsfgVal.fromManaged(val_tag, o) else .{ .tag = if (val_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return setHas(set_obj, vv);
    }
    return setFindSlotRef(set_obj, val_tag, val_obj.?) != null;
}

pub fn setAddRef(rt: *R06Runtime, set_slot: *?*GcObject, val_tag: u16, val_obj_in: ?*GcObject) RuntimeError!void {
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    if (val_obj_in == null or val_tag == values.TAG_STRING or !gc_mod.isManagedValTag(val_tag)) {
        const vv: TsfgVal = if (val_obj_in) |o| TsfgVal.fromManaged(val_tag, o) else .{ .tag = if (val_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return setAdd(rt, set_slot, vv);
    }
    if (setFindSlotRef(s, val_tag, val_obj_in.?) != null) return;
    const cap = s.edges.len;
    const bcount = s.bytes.len / 4;
    var v_gc: ?*GcObject = val_obj_in;
    if (s.aux_u32_2 >= cap or (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
    }
    const vc = v_gc.?;
    const vc_id = rt.gc.getOrAssignStableId(vc);
    const slot: usize = s.aux_u32_2;
    s.scalars[2 * slot + 0] = val_tag;
    s.scalars[2 * slot + 1] = vc_id;
    try rt.gc.writeEdge(s, slot, vc);
    const cur_bcount = s.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = values.hashU64(vc_id ^ (@as(u64, val_tag) << 56));
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(s.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and s.aux_u64 > 0) s.aux_u64 -= 1;
            writeBucket(s.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

pub fn setHas(set_obj: *const GcObject, val: TsfgVal) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    return setFindSlot(set_obj, val) != null;
}

pub fn setDelete(rt: *R06Runtime, set_obj: *GcObject, val: TsfgVal) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return false;
    if (val.tag != values.TAG_STRING and val.isManaged()) {
        if (val.asGcPtr()) |vo| {
            if (vo.getExistingStableId() == 0) return false;
        }
    }
    const mask = bcount - 1;
    const del_hash = hashTsfgVal(val);
    const h2 = h2FromHash(del_hash);
    var h: usize = @intCast(del_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return false;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const elem = unpackVal(set_obj.scalars[2 * slot], set_obj.scalars[2 * slot + 1], set_obj.edges[slot]);
            if (elem.tag != TAG_DELETED_SLOT and sameValueZero(elem, val)) {
                writeBucket(set_obj.bytes, h, BUCKET_TOMB);
                set_obj.scalars[2 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                set_obj.scalars[2 * slot + 1] = 0;
                try rt.gc.writeEdge(set_obj, slot, null);
                set_obj.aux_u32 -= 1;
                set_obj.aux_u64 += 1;
                return true;
            }
        }
        h = (h + 1) & mask;
    }
    return false;
}

pub fn setClear(rt: *R06Runtime, set_obj: *GcObject) RuntimeError!void {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    zeroBytesFast(set_obj.bytes);
    @memset(set_obj.scalars, 0);
    for (0..set_obj.edges.len) |i| {
        try rt.gc.writeEdge(set_obj, i, null);
    }
    set_obj.aux_u32 = 0;
    set_obj.aux_u32_2 = 0;
    set_obj.aux_u64 = 0;
}

fn setRehashAndGrow(rt: *R06Runtime, set_slot: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
    const s0 = set_slot.* orelse return error.InvalidObject;
    const old_cap = s0.edges.len;
    const live = s0.aux_u32;
    var new_cap = @max(old_cap, 4);
    if (live * 2 >= new_cap) new_cap *= 2;
    var new_buckets: usize = 8;
    while (new_buckets < new_cap * 2) new_buckets *= 2;

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = s0 },
        .{ .kind = .nullable_ref, .ptr = v_pin.* },
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    _ = try rt.gc.resizePayload(&pin[0].ptr, new_cap * 2, new_cap, new_buckets * 4);
    const s = pin[0].ptr.?;
    set_slot.* = s;
    v_pin.* = pin[1].ptr;

    zeroBytesFast(s.bytes);
    const mask = new_buckets - 1;
    var write_slot: usize = 0;
    const old_used: usize = s.aux_u32_2;
    for (0..old_used) |r| {
        const elem = unpackVal(s.scalars[2 * r], s.scalars[2 * r + 1], s.edges[r]);
        if (elem.tag == TAG_DELETED_SLOT) continue;
        if (write_slot != r) {
            s.scalars[2 * write_slot + 0] = s.scalars[2 * r + 0];
            s.scalars[2 * write_slot + 1] = s.scalars[2 * r + 1];
            const ve = s.edges[r];
            try rt.gc.writeEdge(s, write_slot, ve);
            s.scalars[2 * r] = 0;
            s.scalars[2 * r + 1] = 0;
            try rt.gc.writeEdge(s, r, null);
        }
        const rh = hashTsfgVal(elem);
        var h: usize = @intCast(rh & mask);
        while (readBucket(s.bytes, h) != BUCKET_EMPTY) h = (h + 1) & mask;
        writeBucket(s.bytes, h, packBucket(h2FromHash(rh), write_slot));
        write_slot += 1;
    }
    s.aux_u32 = @intCast(write_slot);
    s.aux_u32_2 = @intCast(write_slot);
    s.aux_u64 = 0;
    return s;
}

pub fn setAdd(rt: *R06Runtime, set_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!void {
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    if (setFindSlot(s, val_in) != null) return;

    const cap = s.edges.len;
    const bcount = s.bytes.len / 4;
    var v_gc = val_in.asGcPtr();
    if (s.aux_u32_2 >= cap or (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
    }
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

    const slot: usize = s.aux_u32_2;
    s.scalars[2 * slot + 0] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const vc = val.asGcPtr();
        s.scalars[2 * slot + 1] = if (vc) |c| rt.gc.getOrAssignStableId(c) else 0;
        try rt.gc.writeEdge(s, slot, vc);
    } else {
        s.scalars[2 * slot + 1] = val.payload;
        try rt.gc.writeEdge(s, slot, null);
    }

    const cur_bcount = s.bytes.len / 4;
    const mask = cur_bcount - 1;
    const ins_hash = hashTsfgVal(val);
    const h2 = h2FromHash(ins_hash);
    var h: usize = @intCast(ins_hash & mask);
    while (true) {
        const b = readBucket(s.bytes, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) {
            if (b == BUCKET_TOMB and s.aux_u64 > 0) s.aux_u64 -= 1;
            writeBucket(s.bytes, h, packBucket(h2, slot));
            break;
        }
        h = (h + 1) & mask;
    }
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

/// Snapshot live `Set<T>` values in insertion order as a dense GC `Array<T>`.
pub fn setValuesArray(rt: *R06Runtime, set_slot: *?*GcObject) RuntimeError!*GcObject {
    const s0 = set_slot.* orelse return error.InvalidObject;
    if (s0.kind != .set_obj) return error.InvalidObject;

    var all_i32 = true;
    const init_used: usize = s0.aux_u32_2;
    for (0..init_used) |r| {
        const etag: u16 = @truncate(s0.scalars[2 * r]);
        if (etag == TAG_DELETED_SLOT) continue;
        if (etag != values.TAG_I32) {
            all_i32 = false;
            break;
        }
    }

    var pin = [_]RootSlot{
        .{ .kind = .live_ref, .ptr = s0 },
        .{ .kind = .nullable_ref, .ptr = null }, // out_arr
    };
    var frame = RootFrame{ .slots = &pin };
    rt.gc.pushRootFrame(&frame);
    defer rt.gc.popRootFrame(&frame);

    if (all_i32) {
        const live_cnt = s0.aux_u32;
        const out_pk = try array_ops.allocPackedArray(rt, 6, live_cnt, live_cnt);
        const s_fresh = pin[0].ptr.?;
        var widx: usize = 0;
        const used_fresh: usize = s_fresh.aux_u32_2;
        for (0..used_fresh) |r| {
            const etag: u16 = @truncate(s_fresh.scalars[2 * r]);
            if (etag == TAG_DELETED_SLOT) continue;
            const iv: i32 = @bitCast(@as(u32, @truncate(s_fresh.scalars[2 * r + 1])));
            std.mem.writeInt(i32, out_pk.bytes[widx * 4 ..][0..4], iv, .little);
            widx += 1;
        }
        set_slot.* = s_fresh;
        return out_pk;
    }

    const out0 = try array_ops.allocArray(rt, 0, s0.aux_u32);
    pin[1].ptr = out0;

    const used: usize = pin[0].ptr.?.aux_u32_2;
    for (0..used) |r| {
        const s = pin[0].ptr.?;
        const elem = unpackVal(s.scalars[2 * r], s.scalars[2 * r + 1], s.edges[r]);
        if (elem.tag == TAG_DELETED_SLOT) continue;
        _ = try array_ops.arrayPush(rt, &pin[1].ptr, elem);
    }
    set_slot.* = pin[0].ptr;
    return pin[1].ptr.?;
}


/// Witness-driven unboxed generic Map lookup (`T6-5` `TypeLayoutWitness` fast path).
pub fn mapGetByWitness(map_obj: *const GcObject, witness: *const TypeLayoutWitness, key_bits: u64, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    return switch (witness.eq_kind) {
        1 => mapGetI32(map_obj, @bitCast(@as(u32, @truncate(key_bits)))),
        3 => mapGetRef(map_obj, witness.val_tag, key_obj),
        else => mapGet(map_obj, if (witness.is_gc_ref != 0 and key_obj != null) TsfgVal.fromManaged(witness.val_tag, key_obj.?) else .{ .tag = witness.val_tag, .payload = key_bits }),
    };
}

/// Witness-driven unboxed generic Set membership query (`T6-5` `TypeLayoutWitness` fast path).
pub fn setHasByWitness(set_obj: *const GcObject, witness: *const TypeLayoutWitness, val_bits: u64, val_obj: ?*GcObject) RuntimeError!bool {
    return switch (witness.eq_kind) {
        1 => setHasI32(set_obj, @bitCast(@as(u32, @truncate(val_bits)))),
        3 => setHasRef(set_obj, witness.val_tag, val_obj),
        else => setHas(set_obj, if (witness.is_gc_ref != 0 and val_obj != null) TsfgVal.fromManaged(witness.val_tag, val_obj.?) else .{ .tag = witness.val_tag, .payload = val_bits }),
    };
}
