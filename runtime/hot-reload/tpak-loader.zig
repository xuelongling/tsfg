// SPDX-License-Identifier: MIT
//! Phase 6 S12: Signed Production Live-Patch Archive (`.tpak`, magic `0x4B415054` `"TPAK"`),
//! Fail-Closed Cold-Mount Loader, Dual-Slot Rollback (`active_tpak` / `last_known_good_tpak`),
//! and W^X-Safe Comptime `PatchRedirectTable` Slot Trampolines.
//!
//! Fail-closed verification order (zero live mutations on any failure):
//!   1. Header magic/version/ABI/bounds/overflow & W^X platform enforcement (zero panics)
//!   2. Cofactorless RFC 8032 `Ed25519.Verifier.verifyStrict` over canonical archive bytes
//!   3. Monotonic `patch_epoch > active_epoch` anti-downgrade & `base_build_hash` match
//!   4. Content SHA-256 + per-section SHA-256 + per-entry `.tbc` SHA-256 verification
//!   5. Full `bc.verifyAndPredecode` static bytecode verification + arity/signature checks
//!   6. Quiescent atomic dual-slot commit (`active_tpak` -> `last_known_good_tpak`) & rollback.
const std = @import("std");
const builtin = @import("builtin");
const bc = @import("../tsfg-bytecode.zig");
const vm = @import("../tsfg-vm.zig");
const rt_mod = @import("../tsfg-core-runtime.zig");
const host_types = @import("../core/host-types.zig");
const types = @import("types.zig");
const cross_tier = @import("cross-tier.zig");
const reclaim = @import("reclaim.zig");
const manager = @import("manager.zig");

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

const HotReloadRuntime = manager.HotReloadRuntime;
const OwnedBcModule = types.OwnedBcModule;
const SlotDescriptor = types.SlotDescriptor;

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

fn isZero32(buf: [32]u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

fn validateUtf8Name(name: []const u8) bool {
    if (name.len == 0 or name.len > TPAK_MAX_NAME_LEN) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    return std.mem.indexOfScalar(u8, name, 0) == null;
}

fn checkWxPolicy(flags: u16, native_len: usize) TpakError!void {
    if (native_len == 0 and (flags & host_types.TSFG_TPAK_FLAG_HAS_NATIVE) == 0) return;
    const forbidden = host_types.TSFG_TPAK_PLATFORM_IOS | host_types.TSFG_TPAK_PLATFORM_CONSOLE;
    if ((flags & forbidden) != 0 or builtin.os.tag == .ios) return error.NativeSectionForbidden;
}

fn appendIntLe(comptime T: type, list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, v: T) TpakError!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    list.appendSlice(allocator, &buf) catch return error.OutOfMemory;
}

fn readIntLe(comptime T: type, bytes: []const u8, off: usize) T {
    return std.mem.readInt(T, bytes[off .. off + @sizeOf(T)][0..@sizeOf(T)], .little);
}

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

    const e_offs = allocator.alloc(u32, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_offs);
    const e_lens = allocator.alloc(u32, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_lens);
    const e_shas = allocator.alloc([32]u8, input.entries.len) catch return error.OutOfMemory;
    defer allocator.free(e_shas);

    for (input.entries, 0..) |ent, idx| {
        if (!validateUtf8Name(ent.module_name) or !validateUtf8Name(ent.fn_name)) return error.InvalidFormat;
        if (ent.bytecode_bytes.len == 0 or ent.bytecode_bytes.len > TPAK_MAX_SIZE) return error.InvalidFormat;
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

    var seen_slots = std.AutoHashMapUnmanaged(u32, void).empty;
    defer seen_slots.deinit(allocator);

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
        const e_bc_end = std.math.add(usize, e_bc_off, e_bc_len) catch return error.InvalidFormat;
        if (e_bc_end > bc_slice.len) return error.InvalidFormat;
        if (!std.mem.eql(u8, &computeSha256(bc_slice[e_bc_off..e_bc_end]), &e_sha256)) return error.DigestMismatch;
        if (slot_id != TPAK_NO_SLOT) {
            const gop = seen_slots.getOrPut(allocator, slot_id) catch return error.OutOfMemory;
            if (gop.found_existing) return error.InvalidFormat;
        }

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

// ============================================================================
// Dual-Slot Mounted State & W^X-Safe Comptime `PatchRedirectTable` Trampolines
// ============================================================================
pub const TrampolineTable = *const [MAX_PATCH_REDIRECT_SLOTS]host_types.TsfgHotNativeFn;

pub const PatchRedirectBinding = struct {
    table_ptr: [*]?*anyopaque,
    descriptors: [*]const host_types.TsfgPatchRedirectEntry,
    slot_count: u32,
    trampolines: TrampolineTable,
};

pub const TpakMountedModule = struct {
    bc_offset: u32,
    bc_len: u32,
    owned_mod: *OwnedBcModule,
    vm_inst: *vm.VmInstance,
};

pub const TpakSlotBinding = struct {
    slot_id: u32,
    function_id: u32,
    module_idx: u32,
    patch_fn_idx: u32,
    param_count: u16,
    sig_hash: u64,
    bc_fn_id: [32]u8,
};

pub const TpakSlot = struct {
    patch_epoch: u64,
    content_sha256: [32]u8,
    base_build_hash: [32]u8,
    modules: []TpakMountedModule,
    bindings: []TpakSlotBinding,
    tmeta_json: ?[]u8 = null,

    pub fn findRedirectSlot(self: *const TpakSlot, slot_id: u32) ?TpakSlotBinding {
        for (self.bindings) |b| if (b.slot_id == slot_id) return b;
        return null;
    }

    pub fn redirectSlotCount(self: *const TpakSlot) u32 {
        var count: u32 = 0;
        for (self.bindings) |b| if (b.slot_id != TPAK_NO_SLOT) {
            count += 1;
        };
        return count;
    }

    pub fn deinit(self: *TpakSlot, allocator: std.mem.Allocator) void {
        for (self.modules) |m| {
            m.vm_inst.destroy();
            m.owned_mod.release(allocator);
        }
        if (self.modules.len > 0) allocator.free(self.modules);
        if (self.bindings.len > 0) allocator.free(self.bindings);
        if (self.tmeta_json) |tm| allocator.free(tm);
        allocator.destroy(self);
    }
};

fn makeHrSlotTrampoline(comptime slot_idx: u32) host_types.TsfgHotNativeFn {
    return struct {
        fn call(eng_raw: ?*anyopaque, _: ?*anyopaque, args: ?[*]const rt_mod.TsfgVal, argc: u32, out_val: ?*rt_mod.TsfgVal) callconv(.c) i32 {
            return dispatchStandaloneHrSlot(eng_raw, slot_idx, args, argc, out_val);
        }
    }.call;
}

pub const HR_SLOT_TRAMPOLINES: [MAX_PATCH_REDIRECT_SLOTS]host_types.TsfgHotNativeFn = blk: {
    var arr: [MAX_PATCH_REDIRECT_SLOTS]host_types.TsfgHotNativeFn = undefined;
    for (0..MAX_PATCH_REDIRECT_SLOTS) |i| arr[i] = makeHrSlotTrampoline(@intCast(i));
    break :blk arr;
};

fn dispatchStandaloneHrSlot(eng_raw: ?*anyopaque, slot_idx: u32, args_ptr: ?[*]const rt_mod.TsfgVal, argc: u32, out_val: ?*rt_mod.TsfgVal) i32 {
    if (out_val) |ov| ov.* = rt_mod.TsfgVal.undef();
    const hr: *HotReloadRuntime = @ptrCast(@alignCast(eng_raw orelse return 13));
    const slot = hr.tpak.active_tpak orelse return 13;
    const binding = slot.findRedirectSlot(slot_idx) orelse return 13;
    const m = slot.modules[binding.module_idx];
    var stack_args: [64]vm.TypedVal = undefined;
    const n: usize = @min(@as(usize, argc), stack_args.len);
    if (args_ptr) |ap| for (0..n) |i| {
        stack_args[i] = vm.TypedVal.fromTsfgVal(ap[i]);
    };
    const res = m.vm_inst.callFunctionInModuleReentrant(&m.owned_mod.mod, binding.patch_fn_idx, stack_args[0..n], .{}, null);
    if (res.status == .ok) {
        if (out_val) |ov| ov.* = res.value.toTsfgVal();
        return 0;
    }
    hr.tpak.recordCrashSentinelTrap();
    return if (res.status == .managed_exception) 1 else 13;
}

pub const TpakManager = struct {
    pinned_pubkey: ?[32]u8 = null,
    pinned_base_hash: ?[32]u8 = null,
    redirect_binding: ?PatchRedirectBinding = null,
    active_tpak: ?*TpakSlot = null,
    last_known_good_tpak: ?*TpakSlot = null,
    base_cell_descs: std.AutoHashMapUnmanaged(u32, *SlotDescriptor) = .empty,
    mount_count: u32 = 0,
    rollback_count: u32 = 0,
    reject_count: u32 = 0,
    crash_sentinel_traps: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn deinit(self: *TpakManager, hr: *HotReloadRuntime) void {
        if (self.redirect_binding) |rb| {
            resetRedirectTableLocked(rb);
            self.redirect_binding = null;
        }
        if (self.active_tpak) |slot| {
            slot.deinit(hr.allocator);
            self.active_tpak = null;
        }
        if (self.last_known_good_tpak) |lkg| {
            lkg.deinit(hr.allocator);
            self.last_known_good_tpak = null;
        }
        var it = self.base_cell_descs.valueIterator();
        while (it.next()) |dp| _ = dp.*.destroyOwned(hr.allocator, &hr.rt.gc);
        self.base_cell_descs.deinit(hr.allocator);
        self.base_cell_descs = .empty;
    }

    pub fn setPublicKey(self: *TpakManager, hr: *HotReloadRuntime, pubkey: ?[32]u8) TpakError!void {
        if (pubkey) |pk| _ = Ed25519.PublicKey.fromBytes(pk) catch return error.InvalidPublicKey;
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        self.pinned_pubkey = pubkey;
    }

    pub fn setBaseBuildHash(self: *TpakManager, hr: *HotReloadRuntime, base_hash: ?[32]u8) void {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        self.pinned_base_hash = base_hash;
    }

    pub fn bindRedirectTable(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        table_ptr: ?[*]?*anyopaque,
        descriptors: ?[*]const host_types.TsfgPatchRedirectEntry,
        slot_count: u32,
        trampolines_opt: ?TrampolineTable,
    ) TpakError!void {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        if (table_ptr == null or descriptors == null or slot_count == 0) {
            if (self.redirect_binding) |prev| resetRedirectTableLocked(prev);
            self.redirect_binding = null;
            return;
        }
        if (slot_count > MAX_PATCH_REDIRECT_SLOTS) return error.SlotBindingMismatch;
        const binding = PatchRedirectBinding{
            .table_ptr = table_ptr.?,
            .descriptors = descriptors.?,
            .slot_count = slot_count,
            .trampolines = trampolines_opt orelse &HR_SLOT_TRAMPOLINES,
        };
        self.redirect_binding = binding;
        if (self.active_tpak) |act| applyRedirectTableLocked(binding, act) else resetRedirectTableLocked(binding);
    }

    pub fn recordCrashSentinelTrap(self: *TpakManager) void {
        _ = self.crash_sentinel_traps.fetchAdd(1, .acq_rel);
    }

    pub fn getStatus(self: *const TpakManager, hr: *HotReloadRuntime) host_types.TsfgTpakStatus {
        hr.publish_lock.lock();
        defer hr.publish_lock.unlock();
        var st = host_types.TsfgTpakStatus{
            .struct_size = @sizeOf(host_types.TsfgTpakStatus),
            .has_public_key = if (self.pinned_pubkey != null) 1 else 0,
            .has_active_tpak = if (self.active_tpak != null) 1 else 0,
            .has_last_known_good = if (self.last_known_good_tpak != null) 1 else 0,
            .mount_count = self.mount_count,
            .rollback_count = self.rollback_count,
            .reject_count = self.reject_count,
            .crash_sentinel_traps = self.crash_sentinel_traps.load(.acquire),
        };
        if (self.active_tpak) |act| {
            st.active_epoch = act.patch_epoch;
            st.active_entry_count = @intCast(act.bindings.len);
            st.active_redirect_slots = act.redirectSlotCount();
            st.active_content_sha256 = act.content_sha256;
        }
        if (self.last_known_good_tpak) |lkg| st.last_known_good_epoch = lkg.patch_epoch;
        if (self.pinned_base_hash) |bh| st.pinned_base_build_hash = bh;
        return st;
    }

    /// Cold-mount a signed `.tpak` archive fail-closed (zero live mutation on any failure).
    pub fn mountTpak(
        self: *TpakManager,
        hr: *HotReloadRuntime,
        tpak_bytes: []const u8,
        explicit_pubkey: ?[32]u8,
        is_cold_mount: bool,
    ) TpakError!void {
        if (!is_cold_mount) {
            self.recordReject(hr);
            return error.NotColdMount;
        }

        var pubkey: [32]u8 = undefined;
        var expected_base_hash: ?[32]u8 = null;
        var active_epoch: u64 = 0;
        var redirect_snapshot: ?PatchRedirectBinding = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            if (hr.stopped) {
                self.reject_count += 1;
                return error.ExecutionBusy;
            }
            if (explicit_pubkey) |epk| {
                if (self.pinned_pubkey) |ppk| {
                    if (!std.mem.eql(u8, &ppk, &epk)) {
                        self.reject_count += 1;
                        return error.InvalidPublicKey;
                    }
                }
                pubkey = epk;
            } else if (self.pinned_pubkey) |ppk| {
                pubkey = ppk;
            } else {
                self.reject_count += 1;
                return error.NoPublicKey;
            }
            expected_base_hash = self.pinned_base_hash;
            if (self.active_tpak) |act| active_epoch = act.patch_epoch;
            redirect_snapshot = self.redirect_binding;
        }

        var parsed = verifyAndParseTpak(hr.allocator, tpak_bytes, pubkey, expected_base_hash, active_epoch) catch |err| {
            self.recordReject(hr);
            return err;
        };
        defer parsed.deinit(hr.allocator);

        if (redirect_snapshot) |rb| {
            validateRedirectContracts(rb, parsed.entries) catch |err| {
                self.recordReject(hr);
                return err;
            };
        }

        const new_slot = buildMountedSlot(hr, &parsed) catch |err| {
            self.recordReject(hr);
            return err;
        };
        var committed = false;
        errdefer if (!committed) new_slot.deinit(hr.allocator);

        const cell_descs = buildCellDescriptorsForSlot(hr, new_slot) catch |err| {
            self.recordReject(hr);
            return err;
        };
        errdefer {
            for (cell_descs) |cd| if (cd) |d| {
                _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
            };
            hr.allocator.free(cell_descs);
        }

        var evicted_lkg: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();

            for (new_slot.bindings, 0..) |b, i| {
                const new_desc = cell_descs[i] orelse continue;
                if (hr.cells.get(b.function_id) == null) {
                    _ = new_desc.destroyOwned(hr.allocator, &hr.rt.gc);
                    cell_descs[i] = null;
                    continue;
                }
                if (!self.base_cell_descs.contains(b.function_id)) {
                    self.base_cell_descs.ensureUnusedCapacity(hr.allocator, 1) catch {
                        self.reject_count += 1;
                        return error.OutOfMemory;
                    };
                }
            }

            const ep = hr.global_epoch.fetchAdd(1, .acq_rel) + 1;
            for (new_slot.bindings, 0..) |b, i| {
                const new_desc = cell_descs[i] orelse continue;
                const cell = hr.cells.get(b.function_id) orelse continue;
                const old_desc = cell.current.load(.acquire);
                if (!self.base_cell_descs.contains(b.function_id)) {
                    self.base_cell_descs.putAssumeCapacity(b.function_id, old_desc);
                } else {
                    retireCellDescLocked(hr, old_desc, ep);
                }
                cell.current.store(new_desc, .release);
                cross_tier.mirrorToAttachedVmLocked(hr, b.function_id, new_desc);
                cell_descs[i] = null;
            }

            evicted_lkg = self.last_known_good_tpak;
            self.last_known_good_tpak = self.active_tpak;
            self.active_tpak = new_slot;
            committed = true;
            self.crash_sentinel_traps.store(0, .release);
            self.mount_count += 1;
            if (self.redirect_binding) |rb| applyRedirectTableLocked(rb, new_slot);
        }
        hr.allocator.free(cell_descs);
        if (evicted_lkg) |old| old.deinit(hr.allocator);
        _ = reclaim.reclaimRetired(hr);
    }

    /// Atomically roll back `active_tpak` to `last_known_good_tpak` (or unpatched base).
    pub fn rollbackTpak(self: *TpakManager, hr: *HotReloadRuntime, is_quiescent: bool) TpakError!void {
        if (!is_quiescent) return error.ExecutionBusy;

        var target_prev: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            if (self.active_tpak == null) return error.NoRollbackSlot;
            target_prev = self.last_known_good_tpak;
        }

        const restored_descs: []?*SlotDescriptor = if (target_prev) |prev|
            try buildCellDescriptorsForSlot(hr, prev)
        else
            &.{};
        defer if (restored_descs.len > 0) {
            for (restored_descs) |cd| if (cd) |d| {
                _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
            };
            hr.allocator.free(restored_descs);
        };

        var old_active: ?*TpakSlot = null;
        {
            hr.publish_lock.lock();
            defer hr.publish_lock.unlock();
            old_active = self.active_tpak orelse return error.NoRollbackSlot;
            const prev = self.last_known_good_tpak;
            self.active_tpak = prev;
            self.last_known_good_tpak = null;
            self.crash_sentinel_traps.store(0, .release);
            self.rollback_count += 1;

            const ep = hr.global_epoch.fetchAdd(1, .acq_rel) + 1;
            if (prev) |p_slot| {
                for (old_active.?.bindings) |ob| {
                    var in_prev = false;
                    for (p_slot.bindings) |pb| if (pb.function_id == ob.function_id) {
                        in_prev = true;
                        break;
                    };
                    if (!in_prev) {
                        if (self.base_cell_descs.fetchRemove(ob.function_id)) |kv| {
                            restoreBaseCellLocked(hr, ob.function_id, kv.value, ep);
                        }
                    }
                }
                for (p_slot.bindings, 0..) |pb, i| {
                    if (i >= restored_descs.len) break;
                    const rdesc = restored_descs[i] orelse continue;
                    if (hr.cells.get(pb.function_id)) |cell| {
                        retireCellDescLocked(hr, cell.current.load(.acquire), ep);
                        cell.current.store(rdesc, .release);
                        cross_tier.mirrorToAttachedVmLocked(hr, pb.function_id, rdesc);
                        restored_descs[i] = null;
                    }
                }
                if (self.redirect_binding) |rb| applyRedirectTableLocked(rb, p_slot);
            } else {
                var it = self.base_cell_descs.iterator();
                while (it.next()) |kv| restoreBaseCellLocked(hr, kv.key_ptr.*, kv.value_ptr.*, ep);
                self.base_cell_descs.clearRetainingCapacity();
                if (self.redirect_binding) |rb| resetRedirectTableLocked(rb);
            }
        }
        _ = reclaim.reclaimRetired(hr);
        if (old_active) |oa| oa.deinit(hr.allocator);
    }

    fn recordReject(self: *TpakManager, hr: *HotReloadRuntime) void {
        hr.publish_lock.lock();
        self.reject_count += 1;
        hr.total_rejections += 1;
        hr.publish_lock.unlock();
    }
};

fn validateRedirectContracts(rb: PatchRedirectBinding, entries: []const TpakManifestEntry) TpakError!void {
    for (entries) |ent| {
        if (ent.slot_id == TPAK_NO_SLOT) continue;
        if (ent.slot_id >= rb.slot_count or ent.slot_id >= MAX_PATCH_REDIRECT_SLOTS) return error.SlotBindingMismatch;
        const desc = rb.descriptors[ent.slot_id];
        if (desc.param_count != ent.param_count) return error.SlotBindingMismatch;
        if (desc.sig_hash != 0 and ent.sig_hash != 0 and desc.sig_hash != ent.sig_hash) return error.SlotBindingMismatch;
        if (desc.fn_name) |dn| {
            const expected_name = std.mem.span(dn);
            if (expected_name.len > 0 and !std.mem.eql(u8, expected_name, ent.fn_name)) return error.SlotBindingMismatch;
        }
    }
}

fn buildMountedSlot(hr: *HotReloadRuntime, parsed: *const TpakParsedView) TpakError!*TpakSlot {
    var mounted_mods: std.ArrayListUnmanaged(TpakMountedModule) = .empty;
    errdefer {
        for (mounted_mods.items) |m| {
            m.vm_inst.destroy();
            m.owned_mod.release(hr.allocator);
        }
        mounted_mods.deinit(hr.allocator);
    }

    const bindings = hr.allocator.alloc(TpakSlotBinding, parsed.entries.len) catch return error.OutOfMemory;
    errdefer hr.allocator.free(bindings);

    for (parsed.entries, 0..) |ent, idx| {
        var mod_idx: ?u32 = null;
        for (mounted_mods.items, 0..) |m, mi| {
            if (m.bc_offset == ent.bytecode_offset and m.bc_len == ent.bytecode_len) {
                mod_idx = @intCast(mi);
                break;
            }
        }
        const resolved_idx: u32 = if (mod_idx) |mi| mi else blk: {
            const bc_slice = parsed.bytecode_section[ent.bytecode_offset .. ent.bytecode_offset + ent.bytecode_len];
            const owned_mod = hr.allocator.create(OwnedBcModule) catch return error.OutOfMemory;
            owned_mod.* = .{
                .mod = bc.verifyAndPredecode(hr.allocator, bc_slice, null) catch {
                    hr.allocator.destroy(owned_mod);
                    return error.BytecodeVerifyFailed;
                },
            };
            const vm_inst = vm.VmInstance.create(hr.rt, &owned_mod.mod, &hr.caps, .{}) catch {
                owned_mod.release(hr.allocator);
                return error.OutOfMemory;
            };
            const mi: u32 = @intCast(mounted_mods.items.len);
            mounted_mods.append(hr.allocator, .{
                .bc_offset = ent.bytecode_offset,
                .bc_len = ent.bytecode_len,
                .owned_mod = owned_mod,
                .vm_inst = vm_inst,
            }) catch {
                vm_inst.destroy();
                owned_mod.release(hr.allocator);
                return error.OutOfMemory;
            };
            break :blk mi;
        };

        const m = mounted_mods.items[resolved_idx];
        if (ent.patch_fn_idx >= m.owned_mod.mod.functions.len) return error.BytecodeVerifyFailed;
        const vfn = &m.owned_mod.mod.functions[ent.patch_fn_idx];
        if (vfn.param_count != ent.param_count) return error.SlotBindingMismatch;
        if (!isZero32(ent.sig_sha256) and !std.mem.eql(u8, &vfn.sig_hash, &ent.sig_sha256)) return error.SlotBindingMismatch;

        bindings[idx] = .{
            .slot_id = ent.slot_id,
            .function_id = ent.function_id,
            .module_idx = resolved_idx,
            .patch_fn_idx = ent.patch_fn_idx,
            .param_count = ent.param_count,
            .sig_hash = ent.sig_hash,
            .bc_fn_id = vfn.function_id,
        };
    }

    const tmeta_copy: ?[]u8 = if (parsed.metadata_section.len > 0)
        (hr.allocator.dupe(u8, parsed.metadata_section) catch return error.OutOfMemory)
    else
        null;
    errdefer if (tmeta_copy) |tm| hr.allocator.free(tm);

    const new_slot = hr.allocator.create(TpakSlot) catch return error.OutOfMemory;
    errdefer hr.allocator.destroy(new_slot);

    const mods_owned = mounted_mods.toOwnedSlice(hr.allocator) catch return error.OutOfMemory;
    new_slot.* = .{
        .patch_epoch = parsed.header.patch_epoch,
        .content_sha256 = parsed.content_sha256,
        .base_build_hash = parsed.base_build_hash,
        .modules = mods_owned,
        .bindings = bindings,
        .tmeta_json = tmeta_copy,
    };
    return new_slot;
}

fn retireCellDescLocked(hr: *HotReloadRuntime, desc: *SlotDescriptor, epoch: u64) void {
    desc.retired_epoch = epoch;
    desc.retired = true;
    hr.retired.append(hr.allocator, desc) catch {};
}

fn restoreBaseCellLocked(hr: *HotReloadRuntime, fid: u32, base_desc: *SlotDescriptor, epoch: u64) void {
    if (hr.cells.get(fid)) |cell| {
        retireCellDescLocked(hr, cell.current.load(.acquire), epoch);
        cell.current.store(base_desc, .release);
        cross_tier.mirrorToAttachedVmLocked(hr, fid, base_desc);
    } else {
        _ = base_desc.destroyOwned(hr.allocator, &hr.rt.gc);
    }
}

fn buildCellDescriptorsForSlot(hr: *HotReloadRuntime, slot: *const TpakSlot) TpakError![]?*SlotDescriptor {
    const out = hr.allocator.alloc(?*SlotDescriptor, slot.bindings.len) catch return error.OutOfMemory;
    @memset(out, null);
    errdefer {
        for (out) |cd| if (cd) |d| {
            _ = d.destroyOwned(hr.allocator, &hr.rt.gc);
        };
        hr.allocator.free(out);
    }

    hr.publish_lock.lock();
    defer hr.publish_lock.unlock();

    for (slot.bindings, 0..) |b, i| {
        const cell = hr.cells.get(b.function_id) orelse continue;
        const old_desc = cell.current.load(.acquire);
        const m = slot.modules[b.module_idx];
        m.owned_mod.retain();
        const desc = hr.allocator.create(SlotDescriptor) catch {
            m.owned_mod.release(hr.allocator);
            return error.OutOfMemory;
        };
        desc.* = .{
            .function_id = b.function_id,
            .code_version = old_desc.code_version + 1,
            .tier = .bytecode,
            .is_base = false,
            .kind = old_desc.kind,
            .is_exported = old_desc.is_exported,
            .native_abi = .none,
            .signature_hash = old_desc.signature_hash,
            .effect_hash = old_desc.effect_hash,
            .capture_layout_hash = old_desc.capture_layout_hash,
            .static_schema_hash = hr.static_state.schema_hash,
            .bc_module = &m.owned_mod.mod,
            .bc_module_owned = m.owned_mod,
            .bc_fn_id = b.bc_fn_id,
            .bc_fn_idx = b.patch_fn_idx,
        };
        out[i] = desc;
    }
    return out;
}

fn resetRedirectTableLocked(rb: PatchRedirectBinding) void {
    for (0..rb.slot_count) |i| {
        @atomicStore(?*anyopaque, &rb.table_ptr[i], rb.descriptors[i].original_fn_ptr, .release);
    }
}

fn applyRedirectTableLocked(rb: PatchRedirectBinding, slot: *const TpakSlot) void {
    resetRedirectTableLocked(rb);
    for (slot.bindings) |b| {
        if (b.slot_id != TPAK_NO_SLOT and b.slot_id < rb.slot_count and b.slot_id < MAX_PATCH_REDIRECT_SLOTS) {
            const tramp_ptr: ?*anyopaque = @ptrFromInt(@intFromPtr(rb.trampolines[b.slot_id]));
            @atomicStore(?*anyopaque, &rb.table_ptr[b.slot_id], tramp_ptr, .release);
        }
    }
}
