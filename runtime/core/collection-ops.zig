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
inline fn readBucketPtr(bptr: [*]const u8, idx: usize) u32 {
    return std.mem.readInt(u32, bptr[idx * 4 ..][0..4], .little);
}
inline fn writeBucketPtr(bptr: [*]u8, idx: usize, val: u32) void {
    std.mem.writeInt(u32, bptr[idx * 4 ..][0..4], val, .little);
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
    const obj = rt.gc.allocNurseryFullFast(0, .map_obj, init_cap * 4, init_cap * 2, init_buckets * 4) orelse
        try rt.gc.allocFull(0, .map_obj, init_cap * 4, init_cap * 2, init_buckets * 4);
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

inline fn stableIdOf(gc_opt: ?*const gc_mod.GenGc, obj: *const GcObject) u64 {
    return if (gc_opt) |g| g.getExistingStableId(obj) else obj.getExistingStableId();
}

pub inline fn hashRefKeyWithGc(gc_opt: ?*const gc_mod.GenGc, key_tag: u16, key_obj: ?*const GcObject) u64 {
    if (key_obj) |obj| {
        if (key_tag == values.TAG_STRING) return string_ops.stringHash(obj);
        return values.hashU64(stableIdOf(gc_opt, obj) ^ (@as(u64, key_tag) << 56));
    }
    return values.hashU64(key_tag);
}

pub inline fn hashRefKey(key_tag: u16, key_obj: ?*const GcObject) u64 {
    return hashRefKeyWithGc(null, key_tag, key_obj);
}

const ProbeResult = union(enum) {
    found: usize,
    insert: usize,
    full,
};

inline fn writeEdgeChecked(rt: *R06Runtime, parent: *GcObject, edge_idx: usize, child: ?*GcObject) RuntimeError!void {
    if (!rt.gc.writeEdgeFast(parent, edge_idx, child)) return error.OutOfMemory;
}

/// Fast edge store for non-compact `map_obj`/`set_obj` containers with proven `edge_idx < parent.edges.len`.
/// Preserves full generational remembered-set and Major-GC SATB barriers.
inline fn writeCollEdge(rt: *R06Runtime, parent: *GcObject, edge_idx: usize, child: ?*GcObject) RuntimeError!void {
    @setRuntimeSafety(false);
    if (!rt.gc.major_marking_active and (parent.generation == .young or child == null or parent.in_remembered_set)) {
        parent.edges.ptr[edge_idx] = child;
        return;
    }
    return writeEdgeChecked(rt, parent, edge_idx, child);
}

inline fn findEmptyBucket(bytes: []const u8, full_hash: u64) ?usize {
    @setRuntimeSafety(false);
    const bcount = bytes.len >> 2;
    if (bcount == 0) return null;
    const mask = bcount - 1;
    const bptr = bytes.ptr;
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY or b == BUCKET_TOMB) return h;
        h = (h + 1) & mask;
    }
    return null;
}

inline fn clearBucketOnDelete(bytes: []u8, h: usize, mask: usize) bool {
    // If the next bucket is EMPTY, no linear-probe chain crosses `h`, so restoring EMPTY avoids a tombstone.
    if (readBucket(bytes, (h + 1) & mask) == BUCKET_EMPTY) {
        writeBucket(bytes, h, BUCKET_EMPTY);
        return false;
    }
    writeBucket(bytes, h, BUCKET_TOMB);
    return true;
}

inline fn hashMapEntryForRehash(gc_ptr: *const gc_mod.GenGc, m: *const GcObject, r: usize) u64 {
    const meta = m.scalars[4 * r];
    const ktag: u16 = @truncate(meta);
    if (ktag == values.TAG_I32) {
        return hashI32Key(@bitCast(@as(u32, @truncate(m.scalars[4 * r + 1]))));
    }
    if (ktag != values.TAG_STRING and gc_mod.isManagedValTag(ktag)) {
        if (m.edges[2 * r] != null) {
            return values.hashU64(m.scalars[4 * r + 1] ^ (@as(u64, ktag) << 56));
        }
        return values.hashU64(ktag);
    }
    return values.hashTsfgValWithGc(gc_ptr, unpackVal(meta, m.scalars[4 * r + 1], m.edges[2 * r]));
}

inline fn hashSetEntryForRehash(gc_ptr: *const gc_mod.GenGc, s: *const GcObject, r: usize) u64 {
    const meta = s.scalars[2 * r];
    const etag: u16 = @truncate(meta);
    if (etag == values.TAG_I32) {
        return hashI32Key(@bitCast(@as(u32, @truncate(s.scalars[2 * r + 1]))));
    }
    if (etag != values.TAG_STRING and gc_mod.isManagedValTag(etag)) {
        if (s.edges[r] != null) {
            return values.hashU64(s.scalars[2 * r + 1] ^ (@as(u64, etag) << 56));
        }
        return values.hashU64(etag);
    }
    return values.hashTsfgValWithGc(gc_ptr, unpackVal(meta, s.scalars[2 * r + 1], s.edges[r]));
}

inline fn mapProbeRef(map_obj: *const GcObject, key_tag: u16, target_id: u64, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return .{ .insert = h };
    if (map_obj.aux_u64 == 0) {
        if (bucketH2Matches(b0, h2)) {
            const slot0: usize = bucketSlotIndex(b0);
            if (@as(u16, @truncate(sc[4 * slot0])) == key_tag and sc[4 * slot0 + 1] == target_id) return .{ .found = slot0 };
        }
        var probes: usize = 1;
        h = (h + 1) & mask;
        while (probes < bcount) : (probes += 1) {
            const b = readBucketPtr(bptr, h);
            if (b == BUCKET_EMPTY) return .{ .insert = h };
            if (bucketH2Matches(b, h2)) {
                const slot: usize = bucketSlotIndex(b);
                if (@as(u16, @truncate(sc[4 * slot])) == key_tag and sc[4 * slot + 1] == target_id) return .{ .found = slot };
            }
            h = (h + 1) & mask;
        }
        return .full;
    }
    var first_tomb: ?usize = null;
    if (b0 == BUCKET_TOMB) {
        first_tomb = h;
    } else if (bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        if (@as(u16, @truncate(sc[4 * slot0])) == key_tag and sc[4 * slot0 + 1] == target_id) return .{ .found = slot0 };
    }
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[4 * slot])) == key_tag and sc[4 * slot + 1] == target_id) return .{ .found = slot };
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn mapProbeI32(map_obj: *const GcObject, key_i32: i32, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    const key_bits: u32 = @bitCast(key_i32);
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (!no_tomb and b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[4 * slot];
            const ktag: u16 = @truncate(meta);
            if (ktag == values.TAG_I32) {
                if (@as(u32, @truncate(sc[4 * slot + 1])) == key_bits) return .{ .found = slot };
            } else if (ktag != TAG_DELETED_SLOT) {
                const k = unpackVal(meta, sc[4 * slot + 1], map_obj.edges.ptr[2 * slot]);
                if (sameValueZero(k, TsfgVal.fromI32(key_i32))) return .{ .found = slot };
            }
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn mapProbeGeneric(gc_ptr: *const gc_mod.GenGc, map_obj: *const GcObject, key: TsfgVal, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (!no_tomb and b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const k = unpackVal(sc[4 * slot], sc[4 * slot + 1], map_obj.edges.ptr[2 * slot]);
            if (k.tag != TAG_DELETED_SLOT and values.sameValueZeroWithGc(gc_ptr, k, key)) return .{ .found = slot };
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn mapProbeStr(map_obj: *const GcObject, key_str: *const GcObject, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (!no_tomb and b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[4 * slot])) == values.TAG_STRING) {
                if (map_obj.edges.ptr[2 * slot]) |ks| {
                    if (string_ops.stringEquals(ks, key_str)) return .{ .found = slot };
                }
            }
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn mapFindSlotStr(map_obj: *const GcObject, key_str: *const GcObject) ?usize {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = string_ops.stringHash(key_str);
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return null;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[4 * slot])) == values.TAG_STRING) {
                if (map_obj.edges.ptr[2 * slot]) |ks| {
                    if (string_ops.stringEquals(ks, key_str)) return slot;
                }
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

inline fn writeMapValueSlot(rt: *R06Runtime, m: *GcObject, slot: usize, val_in: TsfgVal) RuntimeError!void {
    @setRuntimeSafety(false);
    const sc = m.scalars.ptr;
    sc[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
    if (val_in.isManaged()) {
        const vc = val_in.asGcPtr();
        sc[4 * slot + 3] = if (vc) |c| rt.gc.getExistingStableId(c) else 0;
        try writeCollEdge(rt, m, 2 * slot + 1, vc);
    } else {
        sc[4 * slot + 3] = val_in.payload;
        if (m.edges.ptr[2 * slot + 1] != null) try writeCollEdge(rt, m, 2 * slot + 1, null);
    }
}

/// Writes value into a freshly appended slot whose edge slot is guaranteed `null`.
inline fn writeNewMapValueSlot(rt: *R06Runtime, m: *GcObject, slot: usize, val_in: TsfgVal) RuntimeError!void {
    @setRuntimeSafety(false);
    const sc = m.scalars.ptr;
    sc[4 * slot + 2] = packMeta(val_in.tag, val_in.flags, val_in.aux);
    if (val_in.isManaged()) {
        const vc = val_in.asGcPtr();
        sc[4 * slot + 3] = if (vc) |c| rt.gc.getExistingStableId(c) else 0;
        if (vc != null) try writeCollEdge(rt, m, 2 * slot + 1, vc);
    } else {
        sc[4 * slot + 3] = val_in.payload;
    }
}

pub inline fn mapFindSlotRefGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key_tag: u16, key_obj: *const GcObject) ?usize {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const target_id = stableIdOf(gc_opt, key_obj);
    if (target_id == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashU64(target_id ^ (@as(u64, key_tag) << 56));
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return null;
    if (b0 != BUCKET_TOMB and bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        if (@as(u16, @truncate(sc[4 * slot0])) == key_tag and sc[4 * slot0 + 1] == target_id) return slot0;
    }
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return null;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[4 * slot])) == key_tag and sc[4 * slot + 1] == target_id) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub inline fn mapFindSlotRef(map_obj: *const GcObject, key_tag: u16, key_obj: *const GcObject) ?usize {
    return mapFindSlotRefGc(null, map_obj, key_tag, key_obj);
}

pub inline fn mapFindSlotI32(map_obj: *const GcObject, key_i32: i32) ?usize {
    @setRuntimeSafety(false);
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = hashI32Key(key_i32);
    const h2 = h2FromHash(full_hash);
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    const key_bits: u32 = @bitCast(key_i32);
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return null;
    if (b0 != BUCKET_TOMB and bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        const meta0 = sc[4 * slot0];
        const ktag0: u16 = @truncate(meta0);
        if (ktag0 == values.TAG_I32) {
            if (@as(u32, @truncate(sc[4 * slot0 + 1])) == key_bits) return slot0;
        } else if (ktag0 != TAG_DELETED_SLOT) {
            const k = unpackVal(meta0, sc[4 * slot0 + 1], map_obj.edges.ptr[2 * slot0]);
            if (sameValueZero(k, TsfgVal.fromI32(key_i32))) return slot0;
        }
    }
    const no_tomb = (map_obj.aux_u64 == 0);
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return null;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[4 * slot];
            const ktag: u16 = @truncate(meta);
            if (ktag == values.TAG_I32) {
                if (@as(u32, @truncate(sc[4 * slot + 1])) == key_bits) return slot;
            } else if (ktag != TAG_DELETED_SLOT) {
                const k = unpackVal(meta, sc[4 * slot + 1], map_obj.edges.ptr[2 * slot]);
                if (sameValueZero(k, TsfgVal.fromI32(key_i32))) return slot;
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn mapFindSlotGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key: TsfgVal) ?usize {
    if (key.tag == values.TAG_I32) return mapFindSlotI32(map_obj, key.asI32());
    if (key.tag == values.TAG_STRING) {
        if (key.asGcPtr()) |ks| return mapFindSlotStr(map_obj, ks);
    } else if (key.isManaged()) {
        if (key.asGcPtr()) |ko| return mapFindSlotRefGc(gc_opt, map_obj, key.tag, ko);
    }
    const bcount = map_obj.bytes.len / 4;
    if (bcount == 0 or map_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashTsfgValWithGc(gc_opt, key);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(map_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const k = unpackVal(map_obj.scalars[4 * slot], map_obj.scalars[4 * slot + 1], map_obj.edges[2 * slot]);
            if (k.tag != TAG_DELETED_SLOT and values.sameValueZeroWithGc(gc_opt, k, key)) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn mapFindSlot(map_obj: *const GcObject, key: TsfgVal) ?usize {
    return mapFindSlotGc(null, map_obj, key);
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
    @setRuntimeSafety(false);
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;
    const full_hash = hashI32Key(key_i32);
    const h2 = h2FromHash(full_hash);
    const bcount = m.bytes.len >> 2;
    const cap = m.edges.len >> 1;

    if (m.aux_u32 == 0 and m.aux_u64 == 0 and bcount > 0 and cap > 0) {
        const sc = m.scalars.ptr;
        sc[0] = values.TAG_I32;
        sc[1] = @as(u32, @bitCast(key_i32));
        try writeNewMapValueSlot(rt, m, 0, val_in);
        writeBucketPtr(m.bytes.ptr, @intCast(full_hash & (bcount - 1)), packBucket(h2, 0));
        m.aux_u32 = 1;
        m.aux_u32_2 = 1;
        return;
    }

    var ins_bucket: ?usize = null;
    if (bcount > 0) {
        switch (mapProbeI32(m, key_i32, full_hash)) {
            .found => |slot| {
                try writeMapValueSlot(rt, m, slot, val_in);
                return;
            },
            .insert => |b_idx| ins_bucket = b_idx,
            .full => ins_bucket = null,
        }
    }

    var k_gc: ?*GcObject = null;
    var v_gc = val_in.asGcPtr();
    if (ins_bucket == null or m.aux_u32_2 >= cap or (m.aux_u64 != 0 and (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7)) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
        ins_bucket = findEmptyBucket(m.bytes, full_hash) orelse return error.OutOfMemory;
    }
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;
    const slot: usize = m.aux_u32_2;
    const sc = m.scalars.ptr;
    sc[4 * slot + 0] = values.TAG_I32;
    sc[4 * slot + 1] = @as(u32, @bitCast(key_i32));
    try writeNewMapValueSlot(rt, m, slot, val);
    const b_idx = ins_bucket.?;
    if (m.aux_u64 != 0 and readBucketPtr(m.bytes.ptr, b_idx) == BUCKET_TOMB) m.aux_u64 -= 1;
    writeBucketPtr(m.bytes.ptr, b_idx, packBucket(h2, slot));
    m.aux_u32 += 1;
    m.aux_u32_2 += 1;
}

pub fn mapGetRefGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    if (key_obj == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapGetGc(gc_opt, map_obj, kv);
    }
    const slot = mapFindSlotRefGc(gc_opt, map_obj, key_tag, key_obj.?) orelse return TsfgVal.undef();
    return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
}

pub fn mapGetRef(map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    return mapGetRefGc(null, map_obj, key_tag, key_obj);
}

pub fn mapHasRefGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    if (key_obj == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapHasGc(gc_opt, map_obj, kv);
    }
    return mapFindSlotRefGc(gc_opt, map_obj, key_tag, key_obj.?) != null;
}

pub fn mapHasRef(map_obj: *const GcObject, key_tag: u16, key_obj: ?*GcObject) RuntimeError!bool {
    return mapHasRefGc(null, map_obj, key_tag, key_obj);
}

pub fn mapSetRef(rt: *R06Runtime, map_slot: *?*GcObject, key_tag: u16, key_obj_in: ?*GcObject, val_in: TsfgVal) RuntimeError!void {
    @setRuntimeSafety(false);
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;
    if (key_obj_in == null or key_tag == values.TAG_STRING or !gc_mod.isManagedValTag(key_tag)) {
        const kv: TsfgVal = if (key_obj_in) |o| TsfgVal.fromManaged(key_tag, o) else .{ .tag = if (key_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return mapSet(rt, map_slot, kv, val_in);
    }
    const bcount = m.bytes.len >> 2;
    const cap = m.edges.len >> 1;
    const existing_id = rt.gc.getExistingStableId(key_obj_in.?);
    if (m.aux_u32 == 0 and m.aux_u64 == 0 and bcount > 0 and cap > 0) {
        const kc = key_obj_in.?;
        const kc_id = if (existing_id != 0) existing_id else rt.gc.getOrAssignStableId(kc);
        const fh = values.hashU64(kc_id ^ (@as(u64, key_tag) << 56));
        const sc = m.scalars.ptr;
        sc[0] = key_tag;
        sc[1] = kc_id;
        try writeCollEdge(rt, m, 0, kc);
        try writeNewMapValueSlot(rt, m, 0, val_in);
        writeBucketPtr(m.bytes.ptr, @intCast(fh & (bcount - 1)), packBucket(h2FromHash(fh), 0));
        m.aux_u32 = 1;
        m.aux_u32_2 = 1;
        return;
    }
    var full_hash: u64 = 0;
    var ins_bucket: ?usize = null;
    if (existing_id != 0 and bcount > 0) {
        full_hash = values.hashU64(existing_id ^ (@as(u64, key_tag) << 56));
        switch (mapProbeRef(m, key_tag, existing_id, full_hash)) {
            .found => |slot| {
                try writeMapValueSlot(rt, m, slot, val_in);
                return;
            },
            .insert => |b_idx| ins_bucket = b_idx,
            .full => ins_bucket = null,
        }
    }

    var k_gc: ?*GcObject = key_obj_in;
    var v_gc = val_in.asGcPtr();
    if (bcount == 0 or m.aux_u32_2 >= cap or (m.aux_u64 != 0 and (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) or (existing_id != 0 and ins_bucket == null)) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
        ins_bucket = null;
    }
    const kc = k_gc.?;
    const kc_id = if (existing_id != 0) existing_id else rt.gc.getOrAssignStableId(kc);
    if (existing_id == 0) {
        full_hash = values.hashU64(kc_id ^ (@as(u64, key_tag) << 56));
    }
    const b_idx = ins_bucket orelse (findEmptyBucket(m.bytes, full_hash) orelse return error.OutOfMemory);
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;
    const slot: usize = m.aux_u32_2;
    const sc = m.scalars.ptr;
    sc[4 * slot + 0] = key_tag;
    sc[4 * slot + 1] = kc_id;
    try writeCollEdge(rt, m, 2 * slot, kc);
    try writeNewMapValueSlot(rt, m, slot, val);
    if (m.aux_u64 != 0 and readBucketPtr(m.bytes.ptr, b_idx) == BUCKET_TOMB) m.aux_u64 -= 1;
    writeBucketPtr(m.bytes.ptr, b_idx, packBucket(h2FromHash(full_hash), slot));
    m.aux_u32 += 1;
    m.aux_u32_2 += 1;
}

pub fn mapGetGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key: TsfgVal) RuntimeError!TsfgVal {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    const slot = mapFindSlotGc(gc_opt, map_obj, key) orelse return TsfgVal.undef();
    return unpackVal(map_obj.scalars[4 * slot + 2], map_obj.scalars[4 * slot + 3], map_obj.edges[2 * slot + 1]);
}

pub fn mapGet(map_obj: *const GcObject, key: TsfgVal) RuntimeError!TsfgVal {
    return mapGetGc(null, map_obj, key);
}

pub fn mapHasGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, key: TsfgVal) RuntimeError!bool {
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    return mapFindSlotGc(gc_opt, map_obj, key) != null;
}

pub fn mapHas(map_obj: *const GcObject, key: TsfgVal) RuntimeError!bool {
    return mapHasGc(null, map_obj, key);
}

pub fn mapDelete(rt: *R06Runtime, map_obj: *GcObject, key: TsfgVal) RuntimeError!bool {
    @setRuntimeSafety(false);
    if (map_obj.kind != .map_obj) return error.InvalidObject;
    const bcount = map_obj.bytes.len >> 2;
    if (bcount == 0 or map_obj.aux_u32 == 0) return false;
    const mask = bcount - 1;
    const del_hash = blk: {
        if (key.tag == values.TAG_I32) break :blk hashI32Key(key.asI32());
        if (key.tag == values.TAG_STRING) {
            if (key.asGcPtr()) |ks| break :blk string_ops.stringHash(ks);
        } else if (key.isManaged()) {
            if (key.asGcPtr()) |ko| {
                const tid = rt.gc.getExistingStableId(ko);
                if (tid == 0) return false;
                break :blk values.hashU64(tid ^ (@as(u64, key.tag) << 56));
            }
        }
        break :blk values.hashTsfgValWithGc(&rt.gc, key);
    };
    const h2 = h2FromHash(del_hash);
    var h: usize = @intCast(del_hash & mask);
    var probes: usize = 0;
    const bptr = map_obj.bytes.ptr;
    const sc = map_obj.scalars.ptr;
    const ed = map_obj.edges.ptr;
    const no_tomb = (map_obj.aux_u64 == 0);
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return false;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[4 * slot];
            const ktag: u16 = @truncate(meta);
            const matched = blk: {
                if (ktag == TAG_DELETED_SLOT) break :blk false;
                if (key.tag == values.TAG_I32 and ktag == values.TAG_I32) {
                    break :blk @as(i32, @bitCast(@as(u32, @truncate(sc[4 * slot + 1])))) == key.asI32();
                }
                if (key.tag == values.TAG_STRING and ktag == values.TAG_STRING) {
                    if (key.asGcPtr()) |ks| {
                        if (ed[2 * slot]) |es| break :blk string_ops.stringEquals(es, ks);
                        break :blk false;
                    }
                }
                if (key.tag != values.TAG_STRING and key.isManaged() and ktag == key.tag) {
                    if (key.asGcPtr()) |ko| break :blk sc[4 * slot + 1] == rt.gc.getExistingStableId(ko);
                }
                const k = unpackVal(meta, sc[4 * slot + 1], ed[2 * slot]);
                break :blk values.sameValueZeroWithGc(&rt.gc, k, key);
            };
            if (matched) {
                if (clearBucketOnDelete(map_obj.bytes, h, mask)) map_obj.aux_u64 += 1;
                sc[4 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                sc[4 * slot + 1] = 0;
                sc[4 * slot + 2] = 0;
                sc[4 * slot + 3] = 0;
                if (ed[2 * slot] != null) try writeCollEdge(rt, map_obj, 2 * slot, null);
                if (ed[2 * slot + 1] != null) try writeCollEdge(rt, map_obj, 2 * slot + 1, null);
                map_obj.aux_u32 -= 1;
                if (map_obj.aux_u32 == 0) {
                    zeroBytesFast(map_obj.bytes);
                    map_obj.aux_u32_2 = 0;
                    map_obj.aux_u64 = 0;
                }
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
        if (map_obj.edges[i] != null) try writeEdgeChecked(rt, map_obj, i, null);
    }
    map_obj.aux_u32 = 0;
    map_obj.aux_u32_2 = 0;
    map_obj.aux_u64 = 0;
}

noinline fn mapRehashAndGrow(rt: *R06Runtime, map_slot: *?*GcObject, k_pin: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
    const m0 = map_slot.* orelse return error.InvalidObject;
    const old_cap = m0.edges.len / 2;
    const old_buckets = m0.bytes.len / 4;
    const live = m0.aux_u32;
    var new_cap = @max(old_cap, 4);
    if (live * 2 >= new_cap) {
        // Use 4x growth for mid-size maps (8..2048) to cut repeated detached heap realloc/rehash churn
        // (e.g. 4->8->32->128->512->2048->8192 instead of 11 resizes), reverting to 2x above 2048.
        new_cap = if (new_cap >= 8 and new_cap <= 2048) new_cap * 4 else new_cap * 2;
    }
    if (new_cap > BUCKET_SLOT_MASK) return error.OutOfMemory;
    var new_buckets: usize = 8;
    while (new_buckets < new_cap * 2) new_buckets *= 2;

    var m: *GcObject = m0;
    if (new_cap != old_cap or new_buckets != old_buckets) {
        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = m0 },
            .{ .kind = .nullable_ref, .ptr = k_pin.* },
            .{ .kind = .nullable_ref, .ptr = v_pin.* },
        };
        var frame = RootFrame{ .slots = &pin };
        rt.gc.pushRootFrame(&frame);
        defer rt.gc.popRootFrame(&frame);

        _ = try rt.gc.resizePayload(&pin[0].ptr, new_cap * 4, new_cap * 2, new_buckets * 4);
        m = pin[0].ptr.?;
        map_slot.* = m;
        k_pin.* = pin[1].ptr;
        v_pin.* = pin[2].ptr;
    }

    // Compact live entries in-place & rebuild open-addressing hash buckets
    zeroBytesFast(m.bytes);
    const mask = new_buckets - 1;
    var write_slot: usize = 0;
    const old_used: usize = m.aux_u32_2;
    @setRuntimeSafety(false);
    const bptr = m.bytes.ptr;
    const sc = m.scalars.ptr;
    const ed = m.edges.ptr;
    if (m.aux_u32 == m.aux_u32_2) {
        for (0..old_used) |r| {
            const ktag: u16 = @truncate(sc[4 * r]);
            const rh = if (ktag == values.TAG_REF and ed[2 * r] != null)
                values.hashU64(sc[4 * r + 1] ^ (@as(u64, values.TAG_REF) << 56))
            else if (ktag == values.TAG_I32)
                hashI32Key(@bitCast(@as(u32, @truncate(sc[4 * r + 1]))))
            else
                hashMapEntryForRehash(&rt.gc, m, r);
            var h: usize = @intCast(rh & mask);
            while (readBucketPtr(bptr, h) != BUCKET_EMPTY) h = (h + 1) & mask;
            writeBucketPtr(bptr, h, packBucket(h2FromHash(rh), r));
        }
        write_slot = old_used;
    } else for (0..old_used) |r| {
        const ktag: u16 = @truncate(sc[4 * r]);
        if (ktag == TAG_DELETED_SLOT) continue;
        const rh = hashMapEntryForRehash(&rt.gc, m, r);
        if (write_slot != r) {
            sc[4 * write_slot + 0] = sc[4 * r + 0];
            sc[4 * write_slot + 1] = sc[4 * r + 1];
            sc[4 * write_slot + 2] = sc[4 * r + 2];
            sc[4 * write_slot + 3] = sc[4 * r + 3];
            const ke = ed[2 * r];
            const ve = ed[2 * r + 1];
            if (ed[2 * write_slot] != ke) try writeCollEdge(rt, m, 2 * write_slot, ke);
            if (ed[2 * write_slot + 1] != ve) try writeCollEdge(rt, m, 2 * write_slot + 1, ve);
            sc[4 * r] = 0;
            sc[4 * r + 1] = 0;
            sc[4 * r + 2] = 0;
            sc[4 * r + 3] = 0;
            if (ke != null) try writeCollEdge(rt, m, 2 * r, null);
            if (ve != null) try writeCollEdge(rt, m, 2 * r + 1, null);
        }
        var h: usize = @intCast(rh & mask);
        while (readBucketPtr(bptr, h) != BUCKET_EMPTY) h = (h + 1) & mask;
        writeBucketPtr(bptr, h, packBucket(h2FromHash(rh), write_slot));
        write_slot += 1;
    }
    m.aux_u32 = @intCast(write_slot);
    m.aux_u32_2 = @intCast(write_slot);
    m.aux_u64 = 0;
    return m;
}

pub fn mapSet(rt: *R06Runtime, map_slot: *?*GcObject, key_in: TsfgVal, val_in: TsfgVal) RuntimeError!void {
    @setRuntimeSafety(false);
    var m = map_slot.* orelse return error.InvalidObject;
    if (m.kind != .map_obj) return error.InvalidObject;
    if (key_in.tag == values.TAG_I32) return mapSetI32(rt, map_slot, key_in.asI32(), val_in);
    if (key_in.tag != values.TAG_STRING and key_in.isManaged()) {
        if (key_in.asGcPtr()) |ko| return mapSetRef(rt, map_slot, key_in.tag, ko, val_in);
    }

    const cap = m.edges.len >> 1;
    const bcount = m.bytes.len >> 2;
    const key_str: ?*GcObject = if (key_in.tag == values.TAG_STRING) key_in.asGcPtr() else null;
    if (key_str) |ks| {
        if (m.aux_u32 == 0 and m.aux_u64 == 0 and bcount > 0 and cap > 0) {
            const sh = string_ops.stringHash(ks);
            const sc = m.scalars.ptr;
            sc[0] = packMeta(values.TAG_STRING, key_in.flags, key_in.aux);
            sc[1] = ks.id;
            try writeCollEdge(rt, m, 0, ks);
            try writeNewMapValueSlot(rt, m, 0, val_in);
            writeBucketPtr(m.bytes.ptr, @intCast(sh & (bcount - 1)), packBucket(h2FromHash(sh), 0));
            m.aux_u32 = 1;
            m.aux_u32_2 = 1;
            return;
        }
    }
    const ins_hash0 = if (key_str) |ks|
        string_ops.stringHash(ks)
    else
        values.hashTsfgValWithGc(&rt.gc, key_in);
    var ins_bucket: ?usize = null;
    if (bcount > 0) {
        if (m.aux_u32 == 0 and m.aux_u64 == 0) {
            ins_bucket = @intCast(ins_hash0 & (bcount - 1));
        } else {
            const pr = if (key_str) |ks|
                mapProbeStr(m, ks, ins_hash0)
            else
                mapProbeGeneric(&rt.gc, m, key_in, ins_hash0);
            switch (pr) {
                .found => |slot| {
                    try writeMapValueSlot(rt, m, slot, val_in);
                    return;
                },
                .insert => |b_idx| ins_bucket = b_idx,
                .full => ins_bucket = null,
            }
        }
    }

    var k_gc = key_in.asGcPtr();
    var v_gc = val_in.asGcPtr();
    var did_grow = false;
    if (ins_bucket == null or m.aux_u32_2 >= cap or (m.aux_u64 != 0 and (@as(u64, m.aux_u32) + m.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7)) {
        m = try mapRehashAndGrow(rt, map_slot, &k_gc, &v_gc);
        did_grow = true;
    }
    const key = if (key_in.isManaged()) key_in.withGcPtr(k_gc) else key_in;
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

    const slot: usize = m.aux_u32_2;
    const sc = m.scalars.ptr;
    sc[4 * slot + 0] = packMeta(key.tag, key.flags, key.aux);
    if (key.isManaged()) {
        const kc = key.asGcPtr();
        sc[4 * slot + 1] = if (kc) |c| (if (key.tag == values.TAG_STRING) c.id else rt.gc.getOrAssignStableId(c)) else 0;
        if (kc != null) try writeCollEdge(rt, m, 2 * slot, kc);
    } else {
        sc[4 * slot + 1] = key.payload;
    }
    try writeNewMapValueSlot(rt, m, slot, val);

    const ins_hash = if (did_grow) (if (key.tag == values.TAG_STRING and k_gc != null) string_ops.stringHash(k_gc.?) else values.hashTsfgValWithGc(&rt.gc, key)) else ins_hash0;
    const b_idx = if (!did_grow and ins_bucket != null) ins_bucket.? else (findEmptyBucket(m.bytes, ins_hash) orelse return error.OutOfMemory);
    if (m.aux_u64 != 0 and readBucketPtr(m.bytes.ptr, b_idx) == BUCKET_TOMB) m.aux_u64 -= 1;
    writeBucketPtr(m.bytes.ptr, b_idx, packBucket(h2FromHash(ins_hash), slot));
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
    const init_cap: usize = 2;
    const init_buckets: usize = 4;
    const obj = rt.gc.allocNurseryFullFast(0, .set_obj, init_cap * 2, init_cap, init_buckets * 4) orelse
        try rt.gc.allocFull(0, .set_obj, init_cap * 2, init_cap, init_buckets * 4);
    obj.aux_u32 = 0; // live size
    obj.aux_u32_2 = 0; // entries_used
    obj.aux_u64 = 0; // tombstones
    return obj;
}

pub fn setSize(set_obj: *const GcObject) u32 {
    return set_obj.aux_u32;
}

inline fn setProbeRef(set_obj: *const GcObject, val_tag: u16, target_id: u64, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return .{ .insert = h };
    if (set_obj.aux_u64 == 0) {
        if (bucketH2Matches(b0, h2)) {
            const slot0: usize = bucketSlotIndex(b0);
            if (@as(u16, @truncate(sc[2 * slot0])) == val_tag and sc[2 * slot0 + 1] == target_id) return .{ .found = slot0 };
        }
        var probes: usize = 1;
        h = (h + 1) & mask;
        while (probes < bcount) : (probes += 1) {
            const b = readBucketPtr(bptr, h);
            if (b == BUCKET_EMPTY) return .{ .insert = h };
            if (bucketH2Matches(b, h2)) {
                const slot: usize = bucketSlotIndex(b);
                if (@as(u16, @truncate(sc[2 * slot])) == val_tag and sc[2 * slot + 1] == target_id) return .{ .found = slot };
            }
            h = (h + 1) & mask;
        }
        return .full;
    }
    var first_tomb: ?usize = null;
    if (b0 == BUCKET_TOMB) {
        first_tomb = h;
    } else if (bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        if (@as(u16, @truncate(sc[2 * slot0])) == val_tag and sc[2 * slot0 + 1] == target_id) return .{ .found = slot0 };
    }
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[2 * slot])) == val_tag and sc[2 * slot + 1] == target_id) return .{ .found = slot };
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn setProbeI32(set_obj: *const GcObject, val_i32: i32, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    const val_bits: u32 = @bitCast(val_i32);
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    const no_tomb = (set_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (!no_tomb and b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[2 * slot];
            const etag: u16 = @truncate(meta);
            if (etag == values.TAG_I32) {
                if (@as(u32, @truncate(sc[2 * slot + 1])) == val_bits) return .{ .found = slot };
            } else if (etag != TAG_DELETED_SLOT) {
                const elem = unpackVal(meta, sc[2 * slot + 1], set_obj.edges.ptr[slot]);
                if (sameValueZero(elem, TsfgVal.fromI32(val_i32))) return .{ .found = slot };
            }
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn setProbeGeneric(gc_ptr: *const gc_mod.GenGc, set_obj: *const GcObject, val: TsfgVal, full_hash: u64) ProbeResult {
    @setRuntimeSafety(false);
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    const no_tomb = (set_obj.aux_u64 == 0);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (!no_tomb and b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const elem = unpackVal(sc[2 * slot], sc[2 * slot + 1], set_obj.edges.ptr[slot]);
            if (elem.tag != TAG_DELETED_SLOT and values.sameValueZeroWithGc(gc_ptr, elem, val)) return .{ .found = slot };
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

pub inline fn setFindSlotI32(set_obj: *const GcObject, val_i32: i32) ?usize {
    @setRuntimeSafety(false);
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = hashI32Key(val_i32);
    const h2 = h2FromHash(full_hash);
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    const val_bits: u32 = @bitCast(val_i32);
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return null;
    if (b0 != BUCKET_TOMB and bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        const meta0 = sc[2 * slot0];
        const etag0: u16 = @truncate(meta0);
        if (etag0 == values.TAG_I32) {
            if (@as(u32, @truncate(sc[2 * slot0 + 1])) == val_bits) return slot0;
        } else if (etag0 != TAG_DELETED_SLOT) {
            const elem = unpackVal(meta0, sc[2 * slot0 + 1], set_obj.edges.ptr[slot0]);
            if (sameValueZero(elem, TsfgVal.fromI32(val_i32))) return slot0;
        }
    }
    const no_tomb = (set_obj.aux_u64 == 0);
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return null;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[2 * slot];
            const etag: u16 = @truncate(meta);
            if (etag == values.TAG_I32) {
                if (@as(u32, @truncate(sc[2 * slot + 1])) == val_bits) return slot;
            } else if (etag != TAG_DELETED_SLOT) {
                const elem = unpackVal(meta, sc[2 * slot + 1], set_obj.edges.ptr[slot]);
                if (sameValueZero(elem, TsfgVal.fromI32(val_i32))) return slot;
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

inline fn setProbeStr(set_obj: *const GcObject, val_str: *const GcObject, full_hash: u64) ProbeResult {
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0) return .full;
    const mask = bcount - 1;
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var first_tomb: ?usize = null;
    var probes: usize = 0;
    const sc = set_obj.scalars;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return .{ .insert = first_tomb orelse h };
        if (b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = h;
        } else if (bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const etag: u16 = @truncate(sc[2 * slot]);
            if (etag == values.TAG_STRING) {
                if (set_obj.edges[slot]) |es| {
                    if (string_ops.stringEquals(es, val_str)) return .{ .found = slot };
                }
            }
        }
        h = (h + 1) & mask;
    }
    return if (first_tomb) |t| .{ .insert = t } else .full;
}

inline fn setFindSlotStr(set_obj: *const GcObject, val_str: *const GcObject) ?usize {
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = string_ops.stringHash(val_str);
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
            if (etag == values.TAG_STRING) {
                if (set_obj.edges[slot]) |es| {
                    if (string_ops.stringEquals(es, val_str)) return slot;
                }
            }
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn setFindSlotGc(gc_opt: ?*const gc_mod.GenGc, set_obj: *const GcObject, val: TsfgVal) ?usize {
    if (val.tag == values.TAG_I32) return setFindSlotI32(set_obj, val.asI32());
    if (val.tag == values.TAG_STRING) {
        if (val.asGcPtr()) |vs| return setFindSlotStr(set_obj, vs);
    } else if (val.isManaged()) {
        if (val.asGcPtr()) |vo| return setFindSlotRefGc(gc_opt, set_obj, val.tag, vo);
    }
    const bcount = set_obj.bytes.len / 4;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashTsfgValWithGc(gc_opt, val);
    const h2 = h2FromHash(full_hash);
    var h: usize = @intCast(full_hash & mask);
    var probes: usize = 0;
    while (probes < bcount) : (probes += 1) {
        const b = readBucket(set_obj.bytes, h);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const elem = unpackVal(set_obj.scalars[2 * slot], set_obj.scalars[2 * slot + 1], set_obj.edges[slot]);
            if (elem.tag != TAG_DELETED_SLOT and values.sameValueZeroWithGc(gc_opt, elem, val)) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

fn setFindSlot(set_obj: *const GcObject, val: TsfgVal) ?usize {
    return setFindSlotGc(null, set_obj, val);
}

pub fn setHasI32(set_obj: *const GcObject, val_i32: i32) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    return setFindSlotI32(set_obj, val_i32) != null;
}

pub fn setAddI32(rt: *R06Runtime, set_slot: *?*GcObject, val_i32: i32) RuntimeError!void {
    @setRuntimeSafety(false);
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    const full_hash = hashI32Key(val_i32);
    const h2 = h2FromHash(full_hash);
    const bcount = s.bytes.len >> 2;
    const cap = s.edges.len;

    if (s.aux_u32 == 0 and s.aux_u64 == 0 and bcount > 0 and cap > 0) {
        const sc = s.scalars.ptr;
        sc[0] = values.TAG_I32;
        sc[1] = @as(u32, @bitCast(val_i32));
        writeBucketPtr(s.bytes.ptr, @intCast(full_hash & (bcount - 1)), packBucket(h2, 0));
        s.aux_u32 = 1;
        s.aux_u32_2 = 1;
        return;
    }

    var ins_bucket: ?usize = null;
    if (bcount > 0) {
        switch (setProbeI32(s, val_i32, full_hash)) {
            .found => return,
            .insert => |b_idx| ins_bucket = b_idx,
            .full => ins_bucket = null,
        }
    }

    var v_gc: ?*GcObject = null;
    if (ins_bucket == null or s.aux_u32_2 >= cap or (s.aux_u64 != 0 and (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7)) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
        ins_bucket = findEmptyBucket(s.bytes, full_hash) orelse return error.OutOfMemory;
    }
    const slot: usize = s.aux_u32_2;
    const sc = s.scalars.ptr;
    sc[2 * slot + 0] = values.TAG_I32;
    sc[2 * slot + 1] = @as(u32, @bitCast(val_i32));
    const b_idx = ins_bucket.?;
    if (s.aux_u64 != 0 and readBucketPtr(s.bytes.ptr, b_idx) == BUCKET_TOMB) s.aux_u64 -= 1;
    writeBucketPtr(s.bytes.ptr, b_idx, packBucket(h2, slot));
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

pub inline fn setFindSlotRefGc(gc_opt: ?*const gc_mod.GenGc, set_obj: *const GcObject, val_tag: u16, val_obj: *const GcObject) ?usize {
    @setRuntimeSafety(false);
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0 or set_obj.aux_u32 == 0) return null;
    const target_id = stableIdOf(gc_opt, val_obj);
    if (target_id == 0) return null;
    const mask = bcount - 1;
    const full_hash = values.hashU64(target_id ^ (@as(u64, val_tag) << 56));
    const h2 = h2FromHash(full_hash);
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    var h: usize = @intCast(full_hash & mask);
    const b0 = readBucketPtr(bptr, h);
    if (b0 == BUCKET_EMPTY) return null;
    if (b0 != BUCKET_TOMB and bucketH2Matches(b0, h2)) {
        const slot0: usize = bucketSlotIndex(b0);
        if (@as(u16, @truncate(sc[2 * slot0])) == val_tag and sc[2 * slot0 + 1] == target_id) return slot0;
    }
    const no_tomb = (set_obj.aux_u64 == 0);
    var probes: usize = 1;
    h = (h + 1) & mask;
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return null;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            if (@as(u16, @truncate(sc[2 * slot])) == val_tag and sc[2 * slot + 1] == target_id) return slot;
        }
        h = (h + 1) & mask;
    }
    return null;
}

pub inline fn setFindSlotRef(set_obj: *const GcObject, val_tag: u16, val_obj: *const GcObject) ?usize {
    return setFindSlotRefGc(null, set_obj, val_tag, val_obj);
}

pub fn setHasRefGc(gc_opt: ?*const gc_mod.GenGc, set_obj: *const GcObject, val_tag: u16, val_obj: ?*GcObject) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    if (val_obj == null or val_tag == values.TAG_STRING or !gc_mod.isManagedValTag(val_tag)) {
        const vv: TsfgVal = if (val_obj) |o| TsfgVal.fromManaged(val_tag, o) else .{ .tag = if (val_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return setHasGc(gc_opt, set_obj, vv);
    }
    return setFindSlotRefGc(gc_opt, set_obj, val_tag, val_obj.?) != null;
}

pub fn setHasRef(set_obj: *const GcObject, val_tag: u16, val_obj: ?*GcObject) RuntimeError!bool {
    return setHasRefGc(null, set_obj, val_tag, val_obj);
}

pub fn setAddRef(rt: *R06Runtime, set_slot: *?*GcObject, val_tag: u16, val_obj_in: ?*GcObject) RuntimeError!void {
    @setRuntimeSafety(false);
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    if (val_obj_in == null or val_tag == values.TAG_STRING or !gc_mod.isManagedValTag(val_tag)) {
        const vv: TsfgVal = if (val_obj_in) |o| TsfgVal.fromManaged(val_tag, o) else .{ .tag = if (val_tag == values.TAG_NULL) values.TAG_NULL else values.TAG_UNDEFINED };
        return setAdd(rt, set_slot, vv);
    }
    const bcount = s.bytes.len >> 2;
    const cap = s.edges.len;
    const existing_id = rt.gc.getExistingStableId(val_obj_in.?);
    if (s.aux_u32 == 0 and s.aux_u64 == 0 and bcount > 0 and cap > 0) {
        const vc = val_obj_in.?;
        const vc_id = if (existing_id != 0) existing_id else rt.gc.getOrAssignStableId(vc);
        const fh = values.hashU64(vc_id ^ (@as(u64, val_tag) << 56));
        const sc = s.scalars.ptr;
        sc[0] = val_tag;
        sc[1] = vc_id;
        try writeCollEdge(rt, s, 0, vc);
        writeBucketPtr(s.bytes.ptr, @intCast(fh & (bcount - 1)), packBucket(h2FromHash(fh), 0));
        s.aux_u32 = 1;
        s.aux_u32_2 = 1;
        return;
    }
    var full_hash: u64 = 0;
    var ins_bucket: ?usize = null;
    if (existing_id != 0 and bcount > 0) {
        full_hash = values.hashU64(existing_id ^ (@as(u64, val_tag) << 56));
        switch (setProbeRef(s, val_tag, existing_id, full_hash)) {
            .found => return,
            .insert => |b_idx| ins_bucket = b_idx,
            .full => ins_bucket = null,
        }
    }

    var v_gc: ?*GcObject = val_obj_in;
    if (bcount == 0 or s.aux_u32_2 >= cap or (s.aux_u64 != 0 and (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7) or (existing_id != 0 and ins_bucket == null)) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
        ins_bucket = null;
    }
    const vc = v_gc.?;
    const vc_id = if (existing_id != 0) existing_id else rt.gc.getOrAssignStableId(vc);
    if (existing_id == 0) {
        full_hash = values.hashU64(vc_id ^ (@as(u64, val_tag) << 56));
    }
    const b_idx = ins_bucket orelse (findEmptyBucket(s.bytes, full_hash) orelse return error.OutOfMemory);
    const slot: usize = s.aux_u32_2;
    const sc = s.scalars.ptr;
    sc[2 * slot + 0] = val_tag;
    sc[2 * slot + 1] = vc_id;
    try writeCollEdge(rt, s, slot, vc);
    if (s.aux_u64 != 0 and readBucketPtr(s.bytes.ptr, b_idx) == BUCKET_TOMB) s.aux_u64 -= 1;
    writeBucketPtr(s.bytes.ptr, b_idx, packBucket(h2FromHash(full_hash), slot));
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

pub fn setHasGc(gc_opt: ?*const gc_mod.GenGc, set_obj: *const GcObject, val: TsfgVal) RuntimeError!bool {
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    return setFindSlotGc(gc_opt, set_obj, val) != null;
}

pub fn setHas(set_obj: *const GcObject, val: TsfgVal) RuntimeError!bool {
    return setHasGc(null, set_obj, val);
}

pub fn setDelete(rt: *R06Runtime, set_obj: *GcObject, val: TsfgVal) RuntimeError!bool {
    @setRuntimeSafety(false);
    if (set_obj.kind != .set_obj) return error.InvalidObject;
    const bcount = set_obj.bytes.len >> 2;
    if (bcount == 0 or set_obj.aux_u32 == 0) return false;
    const mask = bcount - 1;
    const del_hash = blk: {
        if (val.tag == values.TAG_I32) break :blk hashI32Key(val.asI32());
        if (val.tag == values.TAG_STRING) {
            if (val.asGcPtr()) |vs| break :blk string_ops.stringHash(vs);
        } else if (val.isManaged()) {
            if (val.asGcPtr()) |vo| {
                const tid = rt.gc.getExistingStableId(vo);
                if (tid == 0) return false;
                break :blk values.hashU64(tid ^ (@as(u64, val.tag) << 56));
            }
        }
        break :blk values.hashTsfgValWithGc(&rt.gc, val);
    };
    const h2 = h2FromHash(del_hash);
    var h: usize = @intCast(del_hash & mask);
    var probes: usize = 0;
    const bptr = set_obj.bytes.ptr;
    const sc = set_obj.scalars.ptr;
    const ed = set_obj.edges.ptr;
    const no_tomb = (set_obj.aux_u64 == 0);
    while (probes < bcount) : (probes += 1) {
        const b = readBucketPtr(bptr, h);
        if (b == BUCKET_EMPTY) return false;
        if ((no_tomb or b != BUCKET_TOMB) and bucketH2Matches(b, h2)) {
            const slot: usize = bucketSlotIndex(b);
            const meta = sc[2 * slot];
            const etag: u16 = @truncate(meta);
            const matched = blk: {
                if (etag == TAG_DELETED_SLOT) break :blk false;
                if (val.tag == values.TAG_I32 and etag == values.TAG_I32) {
                    break :blk @as(i32, @bitCast(@as(u32, @truncate(sc[2 * slot + 1])))) == val.asI32();
                }
                if (val.tag == values.TAG_STRING and etag == values.TAG_STRING) {
                    if (val.asGcPtr()) |vs| {
                        if (ed[slot]) |es| break :blk string_ops.stringEquals(es, vs);
                        break :blk false;
                    }
                }
                if (val.tag != values.TAG_STRING and val.isManaged() and etag == val.tag) {
                    if (val.asGcPtr()) |vo| break :blk sc[2 * slot + 1] == rt.gc.getExistingStableId(vo);
                }
                const elem = unpackVal(meta, sc[2 * slot + 1], ed[slot]);
                break :blk values.sameValueZeroWithGc(&rt.gc, elem, val);
            };
            if (matched) {
                if (clearBucketOnDelete(set_obj.bytes, h, mask)) set_obj.aux_u64 += 1;
                sc[2 * slot] = packMeta(TAG_DELETED_SLOT, 0, 0);
                sc[2 * slot + 1] = 0;
                if (ed[slot] != null) try writeCollEdge(rt, set_obj, slot, null);
                set_obj.aux_u32 -= 1;
                if (set_obj.aux_u32 == 0) {
                    zeroBytesFast(set_obj.bytes);
                    set_obj.aux_u32_2 = 0;
                    set_obj.aux_u64 = 0;
                }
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
        if (set_obj.edges[i] != null) try writeEdgeChecked(rt, set_obj, i, null);
    }
    set_obj.aux_u32 = 0;
    set_obj.aux_u32_2 = 0;
    set_obj.aux_u64 = 0;
}

noinline fn setRehashAndGrow(rt: *R06Runtime, set_slot: *?*GcObject, v_pin: *?*GcObject) RuntimeError!*GcObject {
    const s0 = set_slot.* orelse return error.InvalidObject;
    const old_cap = s0.edges.len;
    const old_buckets = s0.bytes.len / 4;
    const live = s0.aux_u32;
    var new_cap = @max(old_cap, 4);
    if (live * 2 >= new_cap) {
        // Use 4x growth for mid-size maps (8..2048) to cut repeated detached heap realloc/rehash churn
        // (e.g. 4->8->32->128->512->2048->8192 instead of 11 resizes), reverting to 2x above 2048.
        new_cap = if (new_cap >= 8 and new_cap <= 2048) new_cap * 4 else new_cap * 2;
    }
    if (new_cap > BUCKET_SLOT_MASK) return error.OutOfMemory;
    var new_buckets: usize = 8;
    while (new_buckets < new_cap * 2) new_buckets *= 2;

    var s: *GcObject = s0;
    if (new_cap != old_cap or new_buckets != old_buckets) {
        var pin = [_]RootSlot{
            .{ .kind = .live_ref, .ptr = s0 },
            .{ .kind = .nullable_ref, .ptr = v_pin.* },
        };
        var frame = RootFrame{ .slots = &pin };
        rt.gc.pushRootFrame(&frame);
        defer rt.gc.popRootFrame(&frame);

        _ = try rt.gc.resizePayload(&pin[0].ptr, new_cap * 2, new_cap, new_buckets * 4);
        s = pin[0].ptr.?;
        set_slot.* = s;
        v_pin.* = pin[1].ptr;
    }

    zeroBytesFast(s.bytes);
    const mask = new_buckets - 1;
    var write_slot: usize = 0;
    const old_used: usize = s.aux_u32_2;
    @setRuntimeSafety(false);
    const bptr = s.bytes.ptr;
    const sc = s.scalars.ptr;
    const ed = s.edges.ptr;
    if (s.aux_u32 == s.aux_u32_2) {
        for (0..old_used) |r| {
            const etag: u16 = @truncate(sc[2 * r]);
            const rh = if (etag == values.TAG_I32)
                hashI32Key(@bitCast(@as(u32, @truncate(sc[2 * r + 1]))))
            else if (etag == values.TAG_REF and ed[r] != null)
                values.hashU64(sc[2 * r + 1] ^ (@as(u64, values.TAG_REF) << 56))
            else
                hashSetEntryForRehash(&rt.gc, s, r);
            var h: usize = @intCast(rh & mask);
            while (readBucketPtr(bptr, h) != BUCKET_EMPTY) h = (h + 1) & mask;
            writeBucketPtr(bptr, h, packBucket(h2FromHash(rh), r));
        }
        write_slot = old_used;
    } else for (0..old_used) |r| {
        const etag: u16 = @truncate(sc[2 * r]);
        if (etag == TAG_DELETED_SLOT) continue;
        const rh = hashSetEntryForRehash(&rt.gc, s, r);
        if (write_slot != r) {
            sc[2 * write_slot + 0] = sc[2 * r + 0];
            sc[2 * write_slot + 1] = sc[2 * r + 1];
            const ve = ed[r];
            if (ed[write_slot] != ve) try writeCollEdge(rt, s, write_slot, ve);
            sc[2 * r] = 0;
            sc[2 * r + 1] = 0;
            if (ve != null) try writeCollEdge(rt, s, r, null);
        }
        var h: usize = @intCast(rh & mask);
        while (readBucketPtr(bptr, h) != BUCKET_EMPTY) h = (h + 1) & mask;
        writeBucketPtr(bptr, h, packBucket(h2FromHash(rh), write_slot));
        write_slot += 1;
    }
    s.aux_u32 = @intCast(write_slot);
    s.aux_u32_2 = @intCast(write_slot);
    s.aux_u64 = 0;
    return s;
}

pub fn setAdd(rt: *R06Runtime, set_slot: *?*GcObject, val_in: TsfgVal) RuntimeError!void {
    @setRuntimeSafety(false);
    var s = set_slot.* orelse return error.InvalidObject;
    if (s.kind != .set_obj) return error.InvalidObject;
    if (val_in.tag == values.TAG_I32) return setAddI32(rt, set_slot, val_in.asI32());
    if (val_in.tag != values.TAG_STRING and val_in.isManaged()) {
        if (val_in.asGcPtr()) |vo| return setAddRef(rt, set_slot, val_in.tag, vo);
    }

    const cap = s.edges.len;
    const bcount = s.bytes.len >> 2;
    const val_str: ?*GcObject = if (val_in.tag == values.TAG_STRING) val_in.asGcPtr() else null;
    if (val_str) |vs| {
        if (s.aux_u32 == 0 and s.aux_u64 == 0 and bcount > 0 and cap > 0) {
            const sh = string_ops.stringHash(vs);
            const sc = s.scalars.ptr;
            sc[0] = packMeta(values.TAG_STRING, val_in.flags, val_in.aux);
            sc[1] = vs.id;
            try writeCollEdge(rt, s, 0, vs);
            writeBucketPtr(s.bytes.ptr, @intCast(sh & (bcount - 1)), packBucket(h2FromHash(sh), 0));
            s.aux_u32 = 1;
            s.aux_u32_2 = 1;
            return;
        }
    }
    const ins_hash0 = if (val_str) |vs|
        string_ops.stringHash(vs)
    else
        values.hashTsfgValWithGc(&rt.gc, val_in);
    var ins_bucket: ?usize = null;
    if (bcount > 0) {
        if (s.aux_u32 == 0 and s.aux_u64 == 0) {
            ins_bucket = @intCast(ins_hash0 & (bcount - 1));
        } else {
            const pr = if (val_str) |vs|
                setProbeStr(s, vs, ins_hash0)
            else
                setProbeGeneric(&rt.gc, s, val_in, ins_hash0);
            switch (pr) {
                .found => return,
                .insert => |b_idx| ins_bucket = b_idx,
                .full => ins_bucket = null,
            }
        }
    }

    var v_gc = val_in.asGcPtr();
    var did_grow = false;
    if (ins_bucket == null or s.aux_u32_2 >= cap or (s.aux_u64 != 0 and (@as(u64, s.aux_u32) + s.aux_u64 + 1) * 10 >= @as(u64, bcount) * 7)) {
        s = try setRehashAndGrow(rt, set_slot, &v_gc);
        did_grow = true;
    }
    const val = if (val_in.isManaged()) val_in.withGcPtr(v_gc) else val_in;

    const slot: usize = s.aux_u32_2;
    const sc = s.scalars.ptr;
    sc[2 * slot + 0] = packMeta(val.tag, val.flags, val.aux);
    if (val.isManaged()) {
        const vc = val.asGcPtr();
        sc[2 * slot + 1] = if (vc) |c| (if (val.tag == values.TAG_STRING) c.id else rt.gc.getOrAssignStableId(c)) else 0;
        if (vc != null) try writeCollEdge(rt, s, slot, vc);
    } else {
        sc[2 * slot + 1] = val.payload;
    }

    const ins_hash = if (did_grow) (if (val.tag == values.TAG_STRING and v_gc != null) string_ops.stringHash(v_gc.?) else values.hashTsfgValWithGc(&rt.gc, val)) else ins_hash0;
    const b_idx = if (!did_grow and ins_bucket != null) ins_bucket.? else (findEmptyBucket(s.bytes, ins_hash) orelse return error.OutOfMemory);
    if (s.aux_u64 != 0 and readBucketPtr(s.bytes.ptr, b_idx) == BUCKET_TOMB) s.aux_u64 -= 1;
    writeBucketPtr(s.bytes.ptr, b_idx, packBucket(h2FromHash(ins_hash), slot));
    s.aux_u32 += 1;
    s.aux_u32_2 += 1;
}

/// Snapshot live `Set<T>` values in insertion order as a dense GC `Array<T>`.
pub fn setValuesArray(rt: *R06Runtime, set_slot: *?*GcObject) RuntimeError!*GcObject {
    @setRuntimeSafety(false);
    const s0 = set_slot.* orelse return error.InvalidObject;
    if (s0.kind != .set_obj) return error.InvalidObject;
    const live_cnt = s0.aux_u32;
    if (live_cnt == 0) {
        if (rt.gc.allocNurseryFullFast(0, .array_backing, 0, 0, 4 * 4)) |out_empty| {
            out_empty.aux_u32 = 0;
            out_empty.aux_u32_2 = 0;
            out_empty.aux_u64 = 6;
            return out_empty;
        }
        return array_ops.allocPackedArray(rt, 6, 0, 0);
    }

    const init_used: usize = s0.aux_u32_2;
    const sc = s0.scalars.ptr;
    const dense = (live_cnt == init_used);
    if (dense and live_cnt == 1 and @as(u16, @truncate(sc[0])) == values.TAG_I32) {
        if (rt.gc.allocNurseryFullFast(0, .array_backing, 0, 0, 4 * 4)) |out_one| {
            out_one.aux_u32 = 1;
            out_one.aux_u32_2 = 0;
            out_one.aux_u64 = 6;
            std.mem.writeInt(u32, out_one.bytes.ptr[0..4], @truncate(sc[1]), .little);
            return out_one;
        }
    }

    var all_i32 = true;
    if (dense) {
        for (0..init_used) |r| {
            if (@as(u16, @truncate(sc[2 * r])) != values.TAG_I32) {
                all_i32 = false;
                break;
            }
        }
    } else {
        for (0..init_used) |r| {
            const etag: u16 = @truncate(sc[2 * r]);
            if (etag == TAG_DELETED_SLOT) continue;
            if (etag != values.TAG_I32) {
                all_i32 = false;
                break;
            }
        }
    }

    if (all_i32) {
        const cap_elems: usize = @max(@as(usize, live_cnt), 4);
        if (rt.gc.allocNurseryFullFast(0, .array_backing, 0, 0, cap_elems * 4)) |out_pk| {
            out_pk.aux_u32 = live_cnt;
            out_pk.aux_u32_2 = 0;
            out_pk.aux_u64 = 6;
            const out_ptr = out_pk.bytes.ptr;
            if (dense) {
                for (0..init_used) |r| {
                    std.mem.writeInt(u32, out_ptr[r * 4 ..][0..4], @truncate(sc[2 * r + 1]), .little);
                }
            } else {
                var widx: usize = 0;
                for (0..init_used) |r| {
                    if (@as(u16, @truncate(sc[2 * r])) == TAG_DELETED_SLOT) continue;
                    std.mem.writeInt(u32, out_ptr[widx * 4 ..][0..4], @truncate(sc[2 * r + 1]), .little);
                    widx += 1;
                }
            }
            return out_pk;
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


/// Witness-driven unboxed generic Map lookup (`ext_c8_ids`-aware variant).
pub fn mapGetByWitnessGc(gc_opt: ?*const gc_mod.GenGc, map_obj: *const GcObject, witness: *const TypeLayoutWitness, key_bits: u64, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    return switch (witness.eq_kind) {
        1 => mapGetI32(map_obj, @bitCast(@as(u32, @truncate(key_bits)))),
        3 => mapGetRefGc(gc_opt, map_obj, witness.val_tag, key_obj),
        else => mapGetGc(gc_opt, map_obj, if (witness.is_gc_ref != 0 and key_obj != null) TsfgVal.fromManaged(witness.val_tag, key_obj.?) else .{ .tag = witness.val_tag, .payload = key_bits }),
    };
}

/// Witness-driven unboxed generic Map lookup (`T6-5` `TypeLayoutWitness` fast path).
pub fn mapGetByWitness(map_obj: *const GcObject, witness: *const TypeLayoutWitness, key_bits: u64, key_obj: ?*GcObject) RuntimeError!TsfgVal {
    return mapGetByWitnessGc(null, map_obj, witness, key_bits, key_obj);
}

/// Witness-driven unboxed generic Set membership query (`ext_c8_ids`-aware variant).
pub fn setHasByWitnessGc(gc_opt: ?*const gc_mod.GenGc, set_obj: *const GcObject, witness: *const TypeLayoutWitness, val_bits: u64, val_obj: ?*GcObject) RuntimeError!bool {
    return switch (witness.eq_kind) {
        1 => setHasI32(set_obj, @bitCast(@as(u32, @truncate(val_bits)))),
        3 => setHasRefGc(gc_opt, set_obj, witness.val_tag, val_obj),
        else => setHasGc(gc_opt, set_obj, if (witness.is_gc_ref != 0 and val_obj != null) TsfgVal.fromManaged(witness.val_tag, val_obj.?) else .{ .tag = witness.val_tag, .payload = val_bits }),
    };
}

/// Witness-driven unboxed generic Set membership query (`T6-5` `TypeLayoutWitness` fast path).
pub fn setHasByWitness(set_obj: *const GcObject, witness: *const TypeLayoutWitness, val_bits: u64, val_obj: ?*GcObject) RuntimeError!bool {
    return setHasByWitnessGc(null, set_obj, witness, val_bits, val_obj);
}

test "collection-ops i32 Map/Set fast paths, collisions, tombstones, resize, and setValuesArray" {
    const rt = try R06Runtime.create(std.testing.allocator, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    // Map<i32, i32>
    var m_slot: ?*GcObject = try allocMap(rt);
    try std.testing.expectEqual(@as(u32, 0), mapSize(m_slot.?));
    try std.testing.expectEqual(values.TAG_UNDEFINED, (try mapGetI32(m_slot.?, 42)).tag);
    try std.testing.expect(!(try mapHasI32(m_slot.?, 42)));

    for (0..128) |i| {
        const k: i32 = @intCast(i);
        try mapSetI32(rt, &m_slot, k, TsfgVal.fromI32(k * 3 + 1));
    }
    try std.testing.expectEqual(@as(u32, 128), mapSize(m_slot.?));
    // In-place overwrite
    try mapSetI32(rt, &m_slot, 0, TsfgVal.fromI32(999));
    try std.testing.expectEqual(@as(i32, 999), (try mapGetI32(m_slot.?, 0)).asI32());
    // Delete odd keys (creates tombstones), verify even keys survive & re-insert reuses tombstones
    for (0..128) |i| {
        if ((i & 1) == 1) {
            try std.testing.expect(try mapDelete(rt, m_slot.?, TsfgVal.fromI32(@intCast(i))));
        }
    }
    try std.testing.expectEqual(@as(u32, 64), mapSize(m_slot.?));
    for (0..128) |i| {
        const k: i32 = @intCast(i);
        if ((i & 1) == 0) {
            const exp: i32 = if (i == 0) 999 else k * 3 + 1;
            try std.testing.expectEqual(exp, (try mapGetI32(m_slot.?, k)).asI32());
        } else {
            try std.testing.expect(!(try mapHasI32(m_slot.?, k)));
        }
    }
    for (0..128) |i| {
        if ((i & 1) == 1) {
            const k: i32 = @intCast(i);
            try mapSetI32(rt, &m_slot, k, TsfgVal.fromI32(-k));
        }
    }
    try std.testing.expectEqual(@as(u32, 128), mapSize(m_slot.?));
    for (0..128) |i| {
        const k: i32 = @intCast(i);
        const exp: i32 = if (i == 0) 999 else if ((i & 1) == 0) k * 3 + 1 else -k;
        try std.testing.expectEqual(exp, (try mapGetI32(m_slot.?, k)).asI32());
    }
    // Delete all -> resets aux_u32_2 & aux_u64
    for (0..128) |i| {
        try std.testing.expect(try mapDelete(rt, m_slot.?, TsfgVal.fromI32(@intCast(i))));
    }
    try std.testing.expectEqual(@as(u32, 0), m_slot.?.aux_u32);
    try std.testing.expectEqual(@as(u32, 0), m_slot.?.aux_u32_2);
    try std.testing.expectEqual(@as(u64, 0), m_slot.?.aux_u64);

    // Set<i32> + setValuesArray (empty / single / dense / tombstones / mixed)
    var s_slot: ?*GcObject = try allocSet(rt);
    const empty_arr = try setValuesArray(rt, &s_slot);
    try std.testing.expectEqual(@as(u32, 0), empty_arr.aux_u32);
    try std.testing.expectEqual(@as(u64, 6), empty_arr.aux_u64);

    try setAddI32(rt, &s_slot, 77);
    const one_arr = try setValuesArray(rt, &s_slot);
    try std.testing.expectEqual(@as(u32, 1), one_arr.aux_u32);
    try std.testing.expectEqual(@as(i32, 77), std.mem.readInt(i32, one_arr.bytes[0..4], .little));

    for (0..64) |i| try setAddI32(rt, &s_slot, @intCast(i));
    try std.testing.expectEqual(@as(u32, 65), setSize(s_slot.?));
    const dense_arr = try setValuesArray(rt, &s_slot);
    try std.testing.expectEqual(@as(u32, 65), dense_arr.aux_u32);
    try std.testing.expectEqual(@as(i32, 77), std.mem.readInt(i32, dense_arr.bytes[0..4], .little));

    try std.testing.expect(try setDelete(rt, s_slot.?, TsfgVal.fromI32(77)));
    try std.testing.expect(!(try setHasI32(s_slot.?, 77)));
    const tomb_arr = try setValuesArray(rt, &s_slot);
    try std.testing.expectEqual(@as(u32, 64), tomb_arr.aux_u32);
    try std.testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, tomb_arr.bytes[0..4], .little));

    // Mixed Set triggers generic Array path
    const str_v = try string_ops.allocStringUtf8(rt, "mix");
    try setAdd(rt, &s_slot, TsfgVal.fromManaged(values.TAG_STRING, str_v));
    const mixed_arr = try setValuesArray(rt, &s_slot);
    try std.testing.expectEqual(@as(u32, 65), mixed_arr.aux_u32);
    try std.testing.expectEqual(@as(u64, 0), mixed_arr.aux_u64);
}

test "collection-ops CompactObj8 ref keys, id29==0 miss, resize, and Major-GC SATB/remembered-set barriers" {
    const rt = try R06Runtime.create(std.testing.allocator, 4 * 1024 * 1024, 4096);
    defer rt.destroy();

    const h_map = try rt.handles.create(try allocMap(rt));
    const h_set = try rt.handles.create(try allocSet(rt));

    // Promote containers to old generation so writes exercise remembered-set & SATB barriers.
    try rt.gc.collectMinor();
    try rt.gc.collectMinor();
    try std.testing.expectEqual(gc_mod.Generation.old, (try rt.handles.resolve(h_map, null)).generation);
    try std.testing.expectEqual(gc_mod.Generation.old, (try rt.handles.resolve(h_set, null)).generation);

    // Fresh CompactObj8 with id29 == 0 MUST instantly miss without assigning an ID.
    const fresh_c8 = try rt.gc.allocCompact8(1, false, 1, 0);
    try std.testing.expectEqual(@as(u64, 0), rt.gc.getExistingStableId(fresh_c8));
    const h_fresh = try rt.handles.create(fresh_c8);
    try std.testing.expectEqual(values.TAG_UNDEFINED, (try mapGetRefGc(&rt.gc, try rt.handles.resolve(h_map, null), values.TAG_REF, try rt.handles.resolve(h_fresh, null))).tag);
    try std.testing.expect(!(try setHasRefGc(&rt.gc, try rt.handles.resolve(h_set, null), values.TAG_REF, try rt.handles.resolve(h_fresh, null))));
    try std.testing.expectEqual(@as(u64, 0), rt.gc.getExistingStableId(try rt.handles.resolve(h_fresh, null)));

    // Insert 40 CompactObj8 keys (forces multiple resizes), including old-gen SATB marking test.
    var key_handles: [40]values.ResourceHandle = undefined;
    for (0..40) |i| {
        const c8 = try rt.gc.allocCompact8(1, false, 1, 0);
        key_handles[i] = try rt.handles.create(c8);
    }
    var m_slot: ?*GcObject = try rt.handles.resolve(h_map, null);
    var s_slot: ?*GcObject = try rt.handles.resolve(h_set, null);
    for (0..20) |i| {
        const ko = try rt.handles.resolve(key_handles[i], null);
        try mapSetRef(rt, &m_slot, values.TAG_REF, ko, TsfgVal.fromI32(@intCast(i * 10)));
        try setAddRef(rt, &s_slot, values.TAG_REF, ko);
    }
    try std.testing.expect((try rt.handles.resolve(h_map, null)).in_remembered_set);
    try std.testing.expect((try rt.handles.resolve(h_set, null)).in_remembered_set);

    // Promote first 20 keys, begin incremental Major-GC marking, then resize + delete + overwrite.
    try rt.gc.collectMinor();
    try rt.gc.collectMinor();
    try rt.gc.beginMajorMark();
    try std.testing.expect(rt.gc.major_marking_active);

    // Allocate an old-gen white child to verify SATB retains it on overwrite/compaction.
    const old_val = try rt.gc.allocFull(9, .class_instance, 1, 0, 0);
    old_val.scalars[0] = 0xBEEF;
    const h_old_val = try rt.handles.create(old_val);
    try rt.gc.collectMinor();
    try rt.gc.collectMinor();
    const val0_ptr = try rt.handles.resolve(h_old_val, null);
    try std.testing.expectEqual(gc_mod.Generation.old, val0_ptr.generation);
    val0_ptr.setColor(.white);

    m_slot = try rt.handles.resolve(h_map, null);
    s_slot = try rt.handles.resolve(h_set, null);
    try mapSetRef(rt, &m_slot, values.TAG_REF, try rt.handles.resolve(key_handles[0], null), TsfgVal.fromManaged(values.TAG_REF, val0_ptr));
    try std.testing.expect(val0_ptr.getColor() == .gray);

    // Delete key 1 -> force compaction during resize when adding keys 20..39 under active SATB.
    try std.testing.expect(try mapDelete(rt, m_slot.?, TsfgVal.fromManaged(values.TAG_REF, try rt.handles.resolve(key_handles[1], null))));
    try std.testing.expect(try setDelete(rt, s_slot.?, TsfgVal.fromManaged(values.TAG_REF, try rt.handles.resolve(key_handles[1], null))));
    for (20..40) |i| {
        const ko = try rt.handles.resolve(key_handles[i], null);
        try mapSetRef(rt, &m_slot, values.TAG_REF, ko, TsfgVal.fromI32(@intCast(i * 10)));
        try setAddRef(rt, &s_slot, values.TAG_REF, ko);
    }
    try rt.gc.collectMajorFull();

    // Verify all 39 surviving entries remain exact after full Major GC.
    const m_final = try rt.handles.resolve(h_map, null);
    const s_final = try rt.handles.resolve(h_set, null);
    try std.testing.expectEqual(@as(u32, 39), mapSize(m_final));
    try std.testing.expectEqual(@as(u32, 39), setSize(s_final));
    try std.testing.expectEqual(@as(u64, 0xBEEF), (try mapGetRefGc(&rt.gc, m_final, values.TAG_REF, try rt.handles.resolve(key_handles[0], null))).asGcPtr().?.scalars[0]);
    try std.testing.expect(!(try setHasRefGc(&rt.gc, s_final, values.TAG_REF, try rt.handles.resolve(key_handles[1], null))));
    for (2..40) |i| {
        const ko = try rt.handles.resolve(key_handles[i], null);
        try std.testing.expectEqual(@as(i32, @intCast(i * 10)), (try mapGetRefGc(&rt.gc, m_final, values.TAG_REF, ko)).asI32());
        try std.testing.expect(try setHasRefGc(&rt.gc, s_final, values.TAG_REF, ko));
    }
}
