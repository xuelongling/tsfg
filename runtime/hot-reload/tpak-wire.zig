// SPDX-License-Identifier: MIT
//! Phase 6 S12: Canonical `.tpak` Binary Wire Codec, Ed25519 Key/Signature Verification,
//! Strict Header Flag & W^X Policy Enforcement, and Fail-Closed Archive Parser.
const std = @import("std");
const builtin = @import("builtin");
const host_types = @import("../core/host-types.zig");

pub const Ed25519 = std.crypto.sign.Ed25519;
pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub const TPAK_MAGIC: [4]u8 = .{ 'T', 'P', 'A', 'K' }; // 0x4B415054 little-endian
pub const TPAK_MAGIC_U32: u32 = host_types.TSFG_TPAK_MAGIC;
pub const TPAK_FORMAT_VERSION: u16 = host_types.TSFG_TPAK_FORMAT_VERSION;
pub const TPAK_RUNTIME_ABI_VERSION: u32 = 1;
pub const TPAK_HEADER_SIZE: usize = 64;
pub const TPAK_SIG_SIZE: usize = 64;
pub const TPAK_MANIFEST_HEADER_SIZE: usize = 168; // 5*32B digests + 2*u32 counts
pub const TPAK_MIN_SIZE: usize = TPAK_HEADER_SIZE + TPAK_SIG_SIZE + TPAK_MANIFEST_HEADER_SIZE;
pub const TPAK_MAX_SIZE: usize = 16 * 1024 * 1024;
pub const TPAK_MAX_ENTRIES: u32 = 4096;
pub const TPAK_MAX_MODULES: u32 = 256;
pub const TPAK_MAX_NAME_LEN: u16 = 256;
pub const TPAK_NO_SLOT: u32 = host_types.TSFG_TPAK_NO_SLOT;
pub const TPAK_DOMAIN_SEP: []const u8 = "TSFG-TPAK-V1";
pub const MAX_PATCH_REDIRECT_SLOTS: usize = 256;

pub const TPAK_ENTRY_FLAG_HAS_REDIRECT_SLOT: u16 = 0x0001;
pub const TPAK_ENTRY_FLAG_ECS_SYSTEM: u16 = 0x0002;
pub const TPAK_ENTRY_FLAG_EXPORT: u16 = 0x0004;
pub const TPAK_ENTRY_FLAG_NATIVE_SYMBOL: u16 = 0x0008;

pub const TPAK_PLATFORM_PC: u16 = host_types.TSFG_TPAK_PLATFORM_PC;
pub const TPAK_PLATFORM_ANDROID: u16 = host_types.TSFG_TPAK_PLATFORM_ANDROID;
pub const TPAK_PLATFORM_IOS: u16 = host_types.TSFG_TPAK_PLATFORM_IOS;
pub const TPAK_PLATFORM_CONSOLE: u16 = host_types.TSFG_TPAK_PLATFORM_CONSOLE;

pub const TPAK_KNOWN_HEADER_FLAGS: u16 =
    host_types.TSFG_TPAK_FLAG_HAS_BYTECODE |
    host_types.TSFG_TPAK_FLAG_HAS_METADATA |
    host_types.TSFG_TPAK_FLAG_HAS_NATIVE |
    TPAK_PLATFORM_PC |
    TPAK_PLATFORM_ANDROID |
    TPAK_PLATFORM_IOS |
    TPAK_PLATFORM_CONSOLE;

pub const TpakError = error{
    InvalidFormat,
    UnsupportedVersion,
    UnsupportedAbiVersion,
    NoPublicKey,
    InvalidPublicKey,
    InvalidSignature,
    BaseBuildHashMismatch,
    DowngradeRejected,
    DigestMismatch,
    NativeSectionForbidden,
    BytecodeVerifyFailed,
    SlotBindingMismatch,
    NotColdMount,
    NoRollbackSlot,
    ExecutionBusy,
    OutOfMemory,
};

pub const TpakHeader = struct {
    format_version: u16,
    flags: u16,
    patch_epoch: u64,
    min_runtime_abi_version: u32,
    total_size: u32,
    manifest_offset: u32,
    manifest_len: u32,
    bytecode_offset: u32,
    bytecode_len: u32,
    metadata_offset: u32,
    metadata_len: u32,
    native_offset: u32,
    native_len: u32,
    entry_count: u32,
    reserved: u32,
};

pub const TpakManifestEntry = struct {
    slot_id: u32,
    function_id: u32,
    patch_fn_idx: u32,
    param_count: u16,
    entry_flags: u16,
    sig_hash: u64,
    sig_sha256: [32]u8,
    bytecode_offset: u32,
    bytecode_len: u32,
    entry_sha256: [32]u8,
    module_name: []const u8,
    fn_name: []const u8,
};

pub const TpakParsedView = struct {
    header: TpakHeader,
    signature: [TPAK_SIG_SIZE]u8,
    base_build_hash: [32]u8,
    content_sha256: [32]u8,
    bytecode_sha256: [32]u8,
    metadata_sha256: [32]u8,
    native_sha256: [32]u8,
    module_count: u32,
    entries: []TpakManifestEntry,
    bytecode_section: []const u8,
    metadata_section: []const u8,
    native_section: []const u8,

    pub fn deinit(self: *TpakParsedView, allocator: std.mem.Allocator) void {
        if (self.entries.len > 0) allocator.free(self.entries);
        self.entries = &.{};
    }
};

pub const TpakBuildEntry = struct {
    slot_id: u32 = TPAK_NO_SLOT,
    function_id: u32 = 0,
    patch_fn_idx: u32 = 0,
    param_count: u16 = 0,
    entry_flags: u16 = TPAK_ENTRY_FLAG_EXPORT,
    sig_hash: u64 = 0,
    sig_sha256: [32]u8 = [_]u8{0} ** 32,
    module_name: []const u8,
    fn_name: []const u8,
    bytecode_bytes: []const u8,
};

pub const TpakBuildInput = struct {
    patch_epoch: u64 = 1,
    flags: u16 = 0,
    min_runtime_abi_version: u32 = TPAK_RUNTIME_ABI_VERSION,
    base_build_hash: [32]u8 = [_]u8{0} ** 32,
    entries: []const TpakBuildEntry,
    tmeta_json: []const u8 = &.{},
    native_payload: []const u8 = &.{},
};

pub fn computeSha256(data: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(data);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn sigHash64FromDigest(sig_sha256: [32]u8) u64 {
    return std.mem.readInt(u64, sig_sha256[0..8], .little);
}

pub fn isZero32(buf: [32]u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

/// Strictly validates an Ed25519 public key at pin/load time: rejects non-canonical,
/// off-curve, identity (`[1,0,...]`), all-zero (`[0]*32`), and small-order keys.
pub fn validatePublicKeyBytes(pubkey: [32]u8) TpakError!Ed25519.PublicKey {
    const pk = Ed25519.PublicKey.fromBytes(pubkey) catch return error.InvalidPublicKey;
    const pt = Ed25519.Curve.fromBytes(pubkey) catch return error.InvalidPublicKey;
    pt.clearCofactor().rejectIdentity() catch return error.InvalidPublicKey;
    return pk;
}

fn validateUtf8Name(name: []const u8) bool {
    if (name.len == 0 or name.len > TPAK_MAX_NAME_LEN) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    return std.mem.indexOfScalar(u8, name, 0) == null;
}

pub fn isWxStrictHost() bool {
    return switch (builtin.os.tag) {
        .ios, .tvos, .watchos, .visionos, .ps4, .ps5 => true,
        else => false,
    };
}

pub fn checkWxPolicy(flags: u16, native_len: usize) TpakError!void {
    if ((flags & ~TPAK_KNOWN_HEADER_FLAGS) != 0) return error.InvalidFormat;
    if (native_len == 0 and (flags & host_types.TSFG_TPAK_FLAG_HAS_NATIVE) == 0) return;
    const forbidden = TPAK_PLATFORM_IOS | TPAK_PLATFORM_CONSOLE;
    if ((flags & forbidden) != 0 or isWxStrictHost()) return error.NativeSectionForbidden;
}

fn appendIntLe(comptime T: type, list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, v: T) TpakError!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    list.appendSlice(allocator, &buf) catch return error.OutOfMemory;
}

fn readIntLe(comptime T: type, bytes: []const u8, off: usize) T {
    return std.mem.readInt(T, bytes[off .. off + @sizeOf(T)][0..@sizeOf(T)], .little);
}

const ModIdKey = struct {
    module_name: []const u8,
    id: u32,
};

const ModIdKeyContext = struct {
    pub fn hash(_: @This(), k: ModIdKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.module_name);
        h.update(&[_]u8{0});
        var id_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &id_buf, k.id, .little);
        h.update(&id_buf);
        return h.final();
    }

    pub fn eql(_: @This(), a: ModIdKey, b: ModIdKey) bool {
        return a.id == b.id and std.mem.eql(u8, a.module_name, b.module_name);
    }
};

const ModIdSet = std.HashMapUnmanaged(ModIdKey, void, ModIdKeyContext, std.hash_map.default_max_load_percentage);

/// Encode and deterministically Ed25519-sign a canonical `.tpak` archive.
pub fn encodeTpakAlloc(
    allocator: std.mem.Allocator,
    input: TpakBuildInput,
    key_pair: Ed25519.KeyPair,
) TpakError![]u8 {
    if (input.patch_epoch == 0) return error.InvalidFormat;
    if (input.min_runtime_abi_version == 0 or input.min_runtime_abi_version > TPAK_RUNTIME_ABI_VERSION) {
        return error.UnsupportedAbiVersion;
    }
    if (input.entries.len > TPAK_MAX_ENTRIES) return error.InvalidFormat;
    if ((input.flags & ~TPAK_KNOWN_HEADER_FLAGS) != 0) return error.InvalidFormat;

    var flags: u16 = input.flags & ~(host_types.TSFG_TPAK_FLAG_HAS_BYTECODE |
        host_types.TSFG_TPAK_FLAG_HAS_METADATA |
        host_types.TSFG_TPAK_FLAG_HAS_NATIVE);
    if (input.native_payload.len > 0) flags |= host_types.TSFG_TPAK_FLAG_HAS_NATIVE;
    try checkWxPolicy(flags, input.native_payload.len);

    const UniqueSlice = struct { bytes: []const u8, offset: u32, len: u32, sha: [32]u8 };
    var unique_mods: std.ArrayListUnmanaged(UniqueSlice) = .empty;
    defer unique_mods.deinit(allocator);
    var bc_section: std.ArrayListUnmanaged(u8) = .empty;
    defer bc_section.deinit(allocator);

    var seen_slots: ModIdSet = .empty;
    defer seen_slots.deinit(allocator);
    var seen_fids: ModIdSet = .empty;
    defer seen_fids.deinit(allocator);

    const e_offs = allocator.alloc(u32, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_offs);
    const e_lens = allocator.alloc(u32, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_lens);
    const e_shas = allocator.alloc([32]u8, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_shas);

    for (input.entries, 0..) |ent, idx| {
        if (!validateUtf8Name(ent.module_name) or !validateUtf8Name(ent.fn_name)) return error.InvalidFormat;
        if (ent.bytecode_bytes.len == 0 or ent.bytecode_bytes.len > TPAK_MAX_SIZE) return error.InvalidFormat;
        if (ent.slot_id != TPAK_NO_SLOT) {
            const gop = seen_slots.getOrPut(allocator, .{ .module_name = ent.module_name, .id = ent.slot_id }) catch return error.OutOfMemory;
            if (gop.found_existing) return error.InvalidFormat;
        }
        {
            const fgop = seen_fids.getOrPut(allocator, .{ .module_name = ent.module_name, .id = ent.function_id }) catch return error.OutOfMemory;
            if (fgop.found_existing) return error.InvalidFormat;
        }
        var found: ?usize = null;
        for (unique_mods.items, 0..) |um, ui| {
            if (std.mem.eql(u8, um.bytes, ent.bytecode_bytes)) {
                found = ui;
                break;
            }
        }
        if (found) |ui| {
            e_offs[idx] = unique_mods.items[ui].offset;
            e_lens[idx] = unique_mods.items[ui].len;
            e_shas[idx] = unique_mods.items[ui].sha;
        } else {
            if (unique_mods.items.len >= TPAK_MAX_MODULES) return error.InvalidFormat;
            const off: u32 = @intCast(bc_section.items.len);
            const len_u32: u32 = @intCast(ent.bytecode_bytes.len);
            const sha = computeSha256(ent.bytecode_bytes);
            bc_section.appendSlice(allocator, ent.bytecode_bytes) catch return error.OutOfMemory;
            unique_mods.append(allocator, .{ .bytes = ent.bytecode_bytes, .offset = off, .len = len_u32, .sha = sha }) catch return error.OutOfMemory;
            e_offs[idx] = off;
            e_lens[idx] = len_u32;
            e_shas[idx] = sha;
        }
    }

    if (bc_section.items.len > 0) flags |= host_types.TSFG_TPAK_FLAG_HAS_BYTECODE;
    if (input.tmeta_json.len > 0) flags |= host_types.TSFG_TPAK_FLAG_HAS_METADATA;

    const bc_sha = computeSha256(bc_section.items);
    const meta_sha = computeSha256(input.tmeta_json);
    const native_sha = computeSha256(input.native_payload);
    var ch = Sha256.init(.{});
    ch.update(bc_section.items);
    ch.update(input.tmeta_json);
    ch.update(input.native_payload);
    var content_sha: [32]u8 = undefined;
    ch.final(&content_sha);

    var manifest: std.ArrayListUnmanaged(u8) = .empty;
    defer manifest.deinit(allocator);
    manifest.appendSlice(allocator, &input.base_build_hash) catch return error.OutOfMemory;
    manifest.appendSlice(allocator, &content_sha) catch return error.OutOfMemory;
    manifest.appendSlice(allocator, &bc_sha) catch return error.OutOfMemory;
    manifest.appendSlice(allocator, &meta_sha) catch return error.OutOfMemory;
    manifest.appendSlice(allocator, &native_sha) catch return error.OutOfMemory;
    try appendIntLe(u32, &manifest, allocator, @intCast(input.entries.len));
    try appendIntLe(u32, &manifest, allocator, @intCast(unique_mods.items.len));

    for (input.entries, 0..) |ent, idx| {
        const eflags = ent.entry_flags | if (ent.slot_id != TPAK_NO_SLOT) TPAK_ENTRY_FLAG_HAS_REDIRECT_SLOT else 0;
        try appendIntLe(u32, &manifest, allocator, ent.slot_id);
        try appendIntLe(u32, &manifest, allocator, ent.function_id);
        try appendIntLe(u32, &manifest, allocator, ent.patch_fn_idx);
        try appendIntLe(u16, &manifest, allocator, ent.param_count);
        try appendIntLe(u16, &manifest, allocator, eflags);
        try appendIntLe(u64, &manifest, allocator, ent.sig_hash);
        manifest.appendSlice(allocator, &ent.sig_sha256) catch return error.OutOfMemory;
        try appendIntLe(u32, &manifest, allocator, e_offs[idx]);
        try appendIntLe(u32, &manifest, allocator, e_lens[idx]);
        manifest.appendSlice(allocator, &e_shas[idx]) catch return error.OutOfMemory;
        try appendIntLe(u16, &manifest, allocator, @intCast(ent.module_name.len));
        try appendIntLe(u16, &manifest, allocator, @intCast(ent.fn_name.len));
        manifest.appendSlice(allocator, ent.module_name) catch return error.OutOfMemory;
        manifest.appendSlice(allocator, ent.fn_name) catch return error.OutOfMemory;
    }

    const m_off: usize = TPAK_HEADER_SIZE + TPAK_SIG_SIZE;
    var cursor: usize = std.math.add(usize, m_off, manifest.items.len) catch return error.InvalidFormat;
    const bc_off: usize = if (bc_section.items.len > 0) cursor else 0;
    cursor = std.math.add(usize, cursor, bc_section.items.len) catch return error.InvalidFormat;
    const meta_off: usize = if (input.tmeta_json.len > 0) cursor else 0;
    cursor = std.math.add(usize, cursor, input.tmeta_json.len) catch return error.InvalidFormat;
    const nat_off: usize = if (input.native_payload.len > 0) cursor else 0;
    cursor = std.math.add(usize, cursor, input.native_payload.len) catch return error.InvalidFormat;
    if (cursor > TPAK_MAX_SIZE) return error.InvalidFormat;

    const out = allocator.alloc(u8, cursor) catch return error.OutOfMemory;
    errdefer allocator.free(out);
    @memset(out[0..m_off], 0);

    @memcpy(out[0..4], &TPAK_MAGIC);
    std.mem.writeInt(u16, out[4..6], TPAK_FORMAT_VERSION, .little);
    std.mem.writeInt(u16, out[6..8], flags, .little);
    std.mem.writeInt(u64, out[8..16], input.patch_epoch, .little);
    std.mem.writeInt(u32, out[16..20], input.min_runtime_abi_version, .little);
    std.mem.writeInt(u32, out[20..24], @intCast(cursor), .little);
    std.mem.writeInt(u32, out[24..28], @intCast(m_off), .little);
    std.mem.writeInt(u32, out[28..32], @intCast(manifest.items.len), .little);
    std.mem.writeInt(u32, out[32..36], @intCast(bc_off), .little);
    std.mem.writeInt(u32, out[36..40], @intCast(bc_section.items.len), .little);
    std.mem.writeInt(u32, out[40..44], @intCast(meta_off), .little);
    std.mem.writeInt(u32, out[44..48], @intCast(input.tmeta_json.len), .little);
    std.mem.writeInt(u32, out[48..52], @intCast(nat_off), .little);
    std.mem.writeInt(u32, out[52..56], @intCast(input.native_payload.len), .little);
    std.mem.writeInt(u32, out[56..60], @intCast(input.entries.len), .little);
    std.mem.writeInt(u32, out[60..64], 0, .little);

    @memcpy(out[m_off .. m_off + manifest.items.len], manifest.items);
    if (bc_section.items.len > 0) @memcpy(out[bc_off .. bc_off + bc_section.items.len], bc_section.items);
    if (input.tmeta_json.len > 0) @memcpy(out[meta_off .. meta_off + input.tmeta_json.len], input.tmeta_json);
    if (input.native_payload.len > 0) @memcpy(out[nat_off .. nat_off + input.native_payload.len], input.native_payload);

    // Deterministic RFC 8032 Ed25519 signature over `DOMAIN || Header[0..64] || Body[128..total]`.
    const sign_buf = allocator.alloc(u8, TPAK_DOMAIN_SEP.len + TPAK_HEADER_SIZE + (cursor - m_off)) catch return error.OutOfMemory;
    defer allocator.free(sign_buf);
    @memcpy(sign_buf[0..TPAK_DOMAIN_SEP.len], TPAK_DOMAIN_SEP);
    @memcpy(sign_buf[TPAK_DOMAIN_SEP.len .. TPAK_DOMAIN_SEP.len + TPAK_HEADER_SIZE], out[0..TPAK_HEADER_SIZE]);
    @memcpy(sign_buf[TPAK_DOMAIN_SEP.len + TPAK_HEADER_SIZE ..], out[m_off..]);

    const sig = key_pair.sign(sign_buf, null) catch return error.InvalidSignature;
    const sig_bytes = sig.toBytes();
    @memcpy(out[TPAK_HEADER_SIZE .. TPAK_HEADER_SIZE + TPAK_SIG_SIZE], &sig_bytes);
    return out;
}

fn validateSectionRange(
    off_u32: u32,
    len_u32: u32,
    flag_set: bool,
    cursor: *usize,
    total_len: usize,
) TpakError!struct { start: usize, end: usize } {
    const off: usize = off_u32;
    const len: usize = len_u32;
    if (len == 0) {
        if (flag_set or off != 0) return error.InvalidFormat;
        return .{ .start = 0, .end = 0 };
    }
    if (!flag_set or off != cursor.*) return error.InvalidFormat;
    const end = std.math.add(usize, off, len) catch return error.InvalidFormat;
    if (end > total_len) return error.InvalidFormat;
    cursor.* = end;
    return .{ .start = off, .end = end };
}

/// Fail-closed, zero-panic `.tpak` header/Ed25519 `verifyStrict`/anti-downgrade/SHA-256 parser.
pub fn verifyAndParseTpak(
    allocator: std.mem.Allocator,
    tpak_bytes: []const u8,
    expected_pubkey: [32]u8,
    expected_base_hash: ?[32]u8,
    min_exclusive_epoch: u64,
) TpakError!TpakParsedView {
    if (tpak_bytes.len < TPAK_MIN_SIZE or tpak_bytes.len > TPAK_MAX_SIZE) return error.InvalidFormat;
    if (!std.mem.eql(u8, tpak_bytes[0..4], &TPAK_MAGIC)) return error.InvalidFormat;

    const header = TpakHeader{
        .format_version = readIntLe(u16, tpak_bytes, 4),
        .flags = readIntLe(u16, tpak_bytes, 6),
        .patch_epoch = readIntLe(u64, tpak_bytes, 8),
        .min_runtime_abi_version = readIntLe(u32, tpak_bytes, 16),
        .total_size = readIntLe(u32, tpak_bytes, 20),
        .manifest_offset = readIntLe(u32, tpak_bytes, 24),
        .manifest_len = readIntLe(u32, tpak_bytes, 28),
        .bytecode_offset = readIntLe(u32, tpak_bytes, 32),
        .bytecode_len = readIntLe(u32, tpak_bytes, 36),
        .metadata_offset = readIntLe(u32, tpak_bytes, 40),
        .metadata_len = readIntLe(u32, tpak_bytes, 44),
        .native_offset = readIntLe(u32, tpak_bytes, 48),
        .native_len = readIntLe(u32, tpak_bytes, 52),
        .entry_count = readIntLe(u32, tpak_bytes, 56),
        .reserved = readIntLe(u32, tpak_bytes, 60),
    };

    if (header.format_version != TPAK_FORMAT_VERSION) return error.UnsupportedVersion;
    if (header.min_runtime_abi_version == 0 or header.min_runtime_abi_version > TPAK_RUNTIME_ABI_VERSION) {
        return error.UnsupportedAbiVersion;
    }
    if (header.patch_epoch == 0 or header.reserved != 0 or header.total_size != tpak_bytes.len) return error.InvalidFormat;
    if (header.entry_count > TPAK_MAX_ENTRIES or header.manifest_offset != TPAK_HEADER_SIZE + TPAK_SIG_SIZE) return error.InvalidFormat;
    if (header.manifest_len < TPAK_MANIFEST_HEADER_SIZE) return error.InvalidFormat;

    try checkWxPolicy(header.flags, header.native_len);

    var cursor: usize = std.math.add(usize, header.manifest_offset, header.manifest_len) catch return error.InvalidFormat;
    if (cursor > tpak_bytes.len) return error.InvalidFormat;
    const bc_range = try validateSectionRange(header.bytecode_offset, header.bytecode_len, (header.flags & host_types.TSFG_TPAK_FLAG_HAS_BYTECODE) != 0, &cursor, tpak_bytes.len);
    const meta_range = try validateSectionRange(header.metadata_offset, header.metadata_len, (header.flags & host_types.TSFG_TPAK_FLAG_HAS_METADATA) != 0, &cursor, tpak_bytes.len);
    const nat_range = try validateSectionRange(header.native_offset, header.native_len, (header.flags & host_types.TSFG_TPAK_FLAG_HAS_NATIVE) != 0, &cursor, tpak_bytes.len);
    if (cursor != tpak_bytes.len) return error.InvalidFormat;

    // Cofactorless Ed25519 `verifyStrict` BEFORE trusting manifest or allocating entry arrays.
    const pk = Ed25519.PublicKey.fromBytes(expected_pubkey) catch return error.InvalidPublicKey;
    const pt = Ed25519.Curve.fromBytes(expected_pubkey) catch return error.InvalidSignature;
    pt.clearCofactor().rejectIdentity() catch return error.InvalidSignature;
    const sig_bytes: [TPAK_SIG_SIZE]u8 = tpak_bytes[TPAK_HEADER_SIZE .. TPAK_HEADER_SIZE + TPAK_SIG_SIZE].*;
    const sig = Ed25519.Signature.fromBytes(sig_bytes);
    var verifier = sig.verifier(pk) catch return error.InvalidSignature;
    verifier.update(TPAK_DOMAIN_SEP);
    verifier.update(tpak_bytes[0..TPAK_HEADER_SIZE]);
    verifier.update(tpak_bytes[TPAK_HEADER_SIZE + TPAK_SIG_SIZE ..]);
    verifier.verifyStrict() catch return error.InvalidSignature;

    if (header.patch_epoch <= min_exclusive_epoch) return error.DowngradeRejected;

    const m_bytes = tpak_bytes[header.manifest_offset .. header.manifest_offset + header.manifest_len];
    const base_build_hash: [32]u8 = m_bytes[0..32].*;
    const content_sha256: [32]u8 = m_bytes[32..64].*;
    const bytecode_sha256: [32]u8 = m_bytes[64..96].*;
    const metadata_sha256: [32]u8 = m_bytes[96..128].*;
    const native_sha256: [32]u8 = m_bytes[128..160].*;
    const m_entry_count = readIntLe(u32, m_bytes, 160);
    const m_module_count = readIntLe(u32, m_bytes, 164);

    if (m_entry_count != header.entry_count or m_module_count > TPAK_MAX_MODULES) return error.InvalidFormat;
    if (expected_base_hash) |ebh| {
        if (!std.mem.eql(u8, &base_build_hash, &ebh)) return error.BaseBuildHashMismatch;
    }

    const bc_slice = tpak_bytes[bc_range.start..bc_range.end];
    const meta_slice = tpak_bytes[meta_range.start..meta_range.end];
    const nat_slice = tpak_bytes[nat_range.start..nat_range.end];

    if (!std.mem.eql(u8, &computeSha256(bc_slice), &bytecode_sha256)) return error.DigestMismatch;
    if (!std.mem.eql(u8, &computeSha256(meta_slice), &metadata_sha256)) return error.DigestMismatch;
    if (!std.mem.eql(u8, &computeSha256(nat_slice), &native_sha256)) return error.DigestMismatch;
    var ch = Sha256.init(.{});
    ch.update(bc_slice);
    ch.update(meta_slice);
    ch.update(nat_slice);
    var actual_content: [32]u8 = undefined;
    ch.final(&actual_content);
    if (!std.mem.eql(u8, &actual_content, &content_sha256)) return error.DigestMismatch;

    const entries = allocator.alloc(TpakManifestEntry, m_entry_count) catch return error.OutOfMemory;
    errdefer allocator.free(entries);

    var seen_slots: ModIdSet = .empty;
    defer seen_slots.deinit(allocator);
    var seen_fids: ModIdSet = .empty;
    defer seen_fids.deinit(allocator);
    var seen_mods = std.AutoHashMapUnmanaged(u64, void).empty;
    defer seen_mods.deinit(allocator);

    var pos: usize = TPAK_MANIFEST_HEADER_SIZE;
    for (0..m_entry_count) |i| {
        const fixed_end = std.math.add(usize, pos, 100) catch return error.InvalidFormat;
        if (fixed_end > m_bytes.len) return error.InvalidFormat;

        const slot_id = readIntLe(u32, m_bytes, pos);
        const function_id = readIntLe(u32, m_bytes, pos + 4);
        const patch_fn_idx = readIntLe(u32, m_bytes, pos + 8);
        const param_count = readIntLe(u16, m_bytes, pos + 12);
        const entry_flags = readIntLe(u16, m_bytes, pos + 14);
        const sig_hash = readIntLe(u64, m_bytes, pos + 16);
        const sig_sha256: [32]u8 = m_bytes[pos + 24 .. pos + 56][0..32].*;
        const e_bc_off = readIntLe(u32, m_bytes, pos + 56);
        const e_bc_len = readIntLe(u32, m_bytes, pos + 60);
        const e_sha256: [32]u8 = m_bytes[pos + 64 .. pos + 96][0..32].*;
        const mod_name_len = readIntLe(u16, m_bytes, pos + 96);
        const fn_name_len = readIntLe(u16, m_bytes, pos + 98);
        pos = fixed_end;

        const mod_end = std.math.add(usize, pos, mod_name_len) catch return error.InvalidFormat;
        const fn_end = std.math.add(usize, mod_end, fn_name_len) catch return error.InvalidFormat;
        if (fn_end > m_bytes.len) return error.InvalidFormat;
        const mod_name = m_bytes[pos..mod_end];
        const fn_name = m_bytes[mod_end..fn_end];
        pos = fn_end;

        if (!validateUtf8Name(mod_name) or !validateUtf8Name(fn_name)) return error.InvalidFormat;
        if (e_bc_len == 0) return error.InvalidFormat;
        if (sig_hash != sigHash64FromDigest(sig_sha256)) return error.SlotBindingMismatch;
        const e_bc_end = std.math.add(usize, e_bc_off, e_bc_len) catch return error.InvalidFormat;
        if (e_bc_end > bc_slice.len) return error.InvalidFormat;
        if (!std.mem.eql(u8, &computeSha256(bc_slice[e_bc_off..e_bc_end]), &e_sha256)) return error.DigestMismatch;
        if (slot_id != TPAK_NO_SLOT) {
            const gop = seen_slots.getOrPut(allocator, .{ .module_name = mod_name, .id = slot_id }) catch return error.OutOfMemory;
            if (gop.found_existing) return error.InvalidFormat;
        }
        {
            const fgop = seen_fids.getOrPut(allocator, .{ .module_name = mod_name, .id = function_id }) catch return error.OutOfMemory;
            if (fgop.found_existing) return error.InvalidFormat;
        }
        const mod_key: u64 = (@as(u64, e_bc_off) << 32) | @as(u64, e_bc_len);
        _ = seen_mods.getOrPut(allocator, mod_key) catch return error.OutOfMemory;

        entries[i] = .{
            .slot_id = slot_id,
            .function_id = function_id,
            .patch_fn_idx = patch_fn_idx,
            .param_count = param_count,
            .entry_flags = entry_flags,
            .sig_hash = sig_hash,
            .sig_sha256 = sig_sha256,
            .bytecode_offset = e_bc_off,
            .bytecode_len = e_bc_len,
            .entry_sha256 = e_sha256,
            .module_name = mod_name,
            .fn_name = fn_name,
        };
    }
    if (pos != m_bytes.len) return error.InvalidFormat;
    if (seen_mods.count() != m_module_count) return error.InvalidFormat;

    return .{
        .header = header,
        .signature = sig_bytes,
        .base_build_hash = base_build_hash,
        .content_sha256 = content_sha256,
        .bytecode_sha256 = bytecode_sha256,
        .metadata_sha256 = metadata_sha256,
        .native_sha256 = native_sha256,
        .module_count = m_module_count,
        .entries = entries,
        .bytecode_section = bc_slice,
        .metadata_section = meta_slice,
        .native_section = nat_slice,
    };
}
