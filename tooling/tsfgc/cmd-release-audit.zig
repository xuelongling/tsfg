// SPDX-License-Identifier: MIT
//! Native `tsfgc audit`: PE32+ & ELF64 zero-compiler-dependency static binary inspector,
//! GLIBC version ceiling audit, streaming `x86-64-v2` / `AVX2` ISA disassembly verifier,
//! SPDX 2.3 SBOM generator, runtime source isolation check, and zero-Node.js SDK verification.
const std = @import("std");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");

const FORBIDDEN_RUNTIME_IMPORTS = [_][]const u8{
    "tsfg_core_ir",
    "tsfg-frontend",
    "tsfg_frontend",
    "llvm",
    "mlir",
    "clang",
    "typescript",
    "tsserver",
    "tsc.js",
    "quickjs",
    "hermes",
    "libnode",
    "node.dll",
    "node.exe",
    "libgo",
};

const FORBIDDEN_ELF_EXTRA_IMPORTS = [_][]const u8{
    "kernel32",
    "msvcrt",
    "ucrtbase",
    "ntdll",
};

const NON_AVX_V_MNEMONICS = [_][]const u8{
    "verr",
    "verw",
    "vmcall",
    "vmclear",
    "vmfunc",
    "vmlaunch",
    "vmptrld",
    "vmptrst",
    "vmread",
    "vmresume",
    "vmwrite",
    "vmxoff",
    "vmxon",
};

fn containsAsciiCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

fn startsWithAsciiCaseInsensitive(haystack: []const u8, prefix: []const u8) bool {
    if (prefix.len > haystack.len) return false;
    for (0..prefix.len) |i| {
        if (std.ascii.toLower(haystack[i]) != std.ascii.toLower(prefix[i])) return false;
    }
    return true;
}

pub fn isForbiddenRuntimeDep(dep_name: []const u8) bool {
    for (FORBIDDEN_RUNTIME_IMPORTS) |tok| {
        if (containsAsciiCaseInsensitive(dep_name, tok)) return true;
    }
    return false;
}

fn isForbiddenElfDep(dep_name: []const u8) bool {
    if (isForbiddenRuntimeDep(dep_name)) return true;
    for (FORBIDDEN_ELF_EXTRA_IMPORTS) |tok| {
        if (containsAsciiCaseInsensitive(dep_name, tok)) return true;
    }
    return false;
}

/// Pure Zig PE32+ (x64) Import Directory Table parser (zero external tool dependencies).
pub fn inspectPeImportedDllsAlloc(allocator: std.mem.Allocator, buf: []const u8) ![][]u8 {
    if (buf.len < 0x40 or std.mem.readInt(u16, buf[0..2], .little) != 0x5a4d) {
        return error.MissingMzHeader;
    }
    const pe_off: usize = std.mem.readInt(u32, buf[0x3c..0x40], .little);
    if (pe_off +| 24 > buf.len or std.mem.readInt(u32, buf[pe_off..][0..4], .little) != 0x00004550) {
        return error.MissingPeSignature;
    }
    const num_sections = std.mem.readInt(u16, buf[pe_off + 6 ..][0..2], .little);
    const opt_size = std.mem.readInt(u16, buf[pe_off + 20 ..][0..2], .little);
    const opt_off = pe_off + 24;
    if (opt_off +| 128 > buf.len) return error.TruncatedPeHeader;
    if (std.mem.readInt(u16, buf[opt_off..][0..2], .little) != 0x20b) {
        return error.NotPe32Plus;
    }
    const import_rva = std.mem.readInt(u32, buf[opt_off + 120 ..][0..4], .little);
    const import_size = std.mem.readInt(u32, buf[opt_off + 124 ..][0..4], .little);
    if (import_rva == 0 or import_size == 0) return allocator.alloc([]u8, 0);

    const Sec = struct { vsize: u32, vaddr: u32, rsize: u32, rptr: u32 };
    const sec_base = opt_off +| opt_size;
    var secs: std.ArrayListUnmanaged(Sec) = .empty;
    defer secs.deinit(allocator);
    for (0..num_sections) |i| {
        const s_off = sec_base +| i * 40;
        if (s_off +| 40 > buf.len) break;
        try secs.append(allocator, .{
            .vsize = std.mem.readInt(u32, buf[s_off + 8 ..][0..4], .little),
            .vaddr = std.mem.readInt(u32, buf[s_off + 12 ..][0..4], .little),
            .rsize = std.mem.readInt(u32, buf[s_off + 16 ..][0..4], .little),
            .rptr = std.mem.readInt(u32, buf[s_off + 20 ..][0..4], .little),
        });
    }

    const rvaToOff = struct {
        fn map(list: []const Sec, rva: u32) ?usize {
            for (list) |s| {
                const span = @max(s.vsize, s.rsize);
                if (rva >= s.vaddr and rva < s.vaddr +| span) {
                    return @as(usize, s.rptr) +| @as(usize, rva - s.vaddr);
                }
            }
            return null;
        }
    }.map;

    var dlls: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (dlls.items) |d| allocator.free(d);
        dlls.deinit(allocator);
    }

    var desc_off = rvaToOff(secs.items, import_rva) orelse return dlls.toOwnedSlice(allocator);
    var safety: usize = 0;
    while (desc_off +| 20 <= buf.len and safety < 8192) : ({
        desc_off += 20;
        safety += 1;
    }) {
        const name_rva = std.mem.readInt(u32, buf[desc_off + 12 ..][0..4], .little);
        const first_thunk = std.mem.readInt(u32, buf[desc_off + 16 ..][0..4], .little);
        if (name_rva == 0 and first_thunk == 0) break;
        const name_off = rvaToOff(secs.items, name_rva) orelse continue;
        const cstr = readCString(buf, name_off, buf.len);
        if (cstr.len == 0) continue;
        var dup = false;
        for (dlls.items) |existing| {
            if (std.mem.eql(u8, existing, cstr)) {
                dup = true;
                break;
            }
        }
        if (!dup) try dlls.append(allocator, try allocator.dupe(u8, cstr));
    }
    return dlls.toOwnedSlice(allocator);
}

pub const Elf64AuditInfo = struct {
    allocator: std.mem.Allocator,
    is_elf64: bool = false,
    is_x86_64: bool = false,
    is_aarch64: bool = false,
    is_android: bool = false,
    phdr_table_truncated: bool = false,
    shdr_table_truncated: bool = false,
    has_pt_dynamic: bool = false,
    dynamic_table_malformed: bool = false,
    pt_load_count: usize = 0,
    min_pt_load_align: u64 = 0,
    max_pt_load_align: u64 = 0,
    pt_load_power_of_two_ok: bool = true,
    pt_load_congruence_ok: bool = true,
    pt_load_bounds_ok: bool = true,
    all_pt_load_16kb_aligned: bool = false,
    needed: [][]u8 = &.{},
    forbidden: [][]u8 = &.{},
    glibc_violations: [][]u8 = &.{},

    pub fn deinit(self: *Elf64AuditInfo) void {
        for (self.needed) |s| self.allocator.free(s);
        if (self.needed.len > 0) self.allocator.free(self.needed);
        for (self.forbidden) |s| self.allocator.free(s);
        if (self.forbidden.len > 0) self.allocator.free(self.forbidden);
        for (self.glibc_violations) |s| self.allocator.free(s);
        if (self.glibc_violations.len > 0) self.allocator.free(self.glibc_violations);
        self.* = undefined;
    }

    pub fn isOk(self: *const Elf64AuditInfo) bool {
        return self.is_elf64 and
            (self.is_x86_64 or self.is_aarch64) and
            !self.phdr_table_truncated and
            !self.shdr_table_truncated and
            !self.dynamic_table_malformed and
            self.pt_load_bounds_ok and
            self.forbidden.len == 0 and
            self.glibc_violations.len == 0;
    }
};

pub const MH_MAGIC_64: u32 = 0xfeedfacf;
pub const CPU_TYPE_X86_64: u32 = 0x01000007;
pub const CPU_TYPE_ARM64: u32 = 0x0100000c;
pub const MH_OBJECT: u32 = 1;
pub const MH_EXECUTE: u32 = 2;
pub const MH_DYLIB: u32 = 6;
pub const LC_LOAD_DYLIB: u32 = 0x0c;
pub const LC_CODE_SIGNATURE: u32 = 0x1d;
pub const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
pub const LC_BUILD_VERSION: u32 = 0x32;
pub const LC_LOAD_WEAK_DYLIB: u32 = 0x80000018;
pub const LC_REEXPORT_DYLIB: u32 = 0x8000001f;
pub const LC_LOAD_UPWARD_DYLIB: u32 = 0x80000023;
pub const PLATFORM_MACOS: u32 = 1;
pub const PLATFORM_IOS: u32 = 2;
pub const PLATFORM_IOSSIMULATOR: u32 = 7;
pub const CSMAGIC_EMBEDDED_SIGNATURE: u32 = 0xfade0cc0;
pub const CSMAGIC_CODEDIRECTORY: u32 = 0xfade0c02;

pub const MachO64AuditInfo = struct {
    allocator: std.mem.Allocator,
    is_macho64: bool = false,
    cputype: u32 = 0,
    is_arm64: bool = false,
    is_x86_64: bool = false,
    filetype: u32 = 0,
    load_commands_truncated: bool = false,
    has_code_signature: bool = false,
    code_signature_count: u32 = 0,
    code_signature_offset: u32 = 0,
    code_signature_size: u32 = 0,
    code_signature_valid_superblob: bool = false,
    has_build_version: bool = false,
    platform: u32 = 0,
    minos_major: u16 = 0,
    minos_minor: u8 = 0,
    sdk_major: u16 = 0,
    sdk_minor: u8 = 0,
    dylibs: [][]u8 = &.{},
    forbidden: [][]u8 = &.{},

    pub fn deinit(self: *MachO64AuditInfo) void {
        for (self.dylibs) |s| self.allocator.free(s);
        if (self.dylibs.len > 0) self.allocator.free(self.dylibs);
        for (self.forbidden) |s| self.allocator.free(s);
        if (self.forbidden.len > 0) self.allocator.free(self.forbidden);
        self.* = undefined;
    }

    pub fn platformName(self: *const MachO64AuditInfo) []const u8 {
        return switch (self.platform) {
            PLATFORM_MACOS => "macos",
            PLATFORM_IOS => "ios",
            PLATFORM_IOSSIMULATOR => "iossimulator",
            else => "unknown",
        };
    }

    pub fn requiresCodeSignature(self: *const MachO64AuditInfo) bool {
        return self.is_arm64 and (self.filetype == MH_EXECUTE or self.filetype == MH_DYLIB);
    }

    pub fn isOk(self: *const MachO64AuditInfo) bool {
        if (!self.is_macho64 or (!self.is_arm64 and !self.is_x86_64)) return false;
        if (self.load_commands_truncated) return false;
        if (self.code_signature_count > 1) return false;
        if (self.forbidden.len != 0) return false;
        if (self.requiresCodeSignature()) {
            if (!self.has_code_signature or self.code_signature_count != 1 or self.code_signature_size == 0 or !self.code_signature_valid_superblob) return false;
        }
        return true;
    }
};

fn isValidCodeSignatureSuperBlob(buf: []const u8, dataoff: u32, datasize: u32) bool {
    if (datasize < 12) return false;
    const sig_start: u64 = dataoff;
    const sig_end: u64 = sig_start + @as(u64, datasize);
    if (sig_end > buf.len) return false;
    const base: usize = @intCast(sig_start);
    const sb_magic = std.mem.readInt(u32, buf[base..][0..4], .big);
    if (sb_magic != CSMAGIC_EMBEDDED_SIGNATURE) return false;
    const sb_len = std.mem.readInt(u32, buf[base + 4 ..][0..4], .big);
    const sb_count = std.mem.readInt(u32, buf[base + 8 ..][0..4], .big);
    if (sb_len < 12 or sb_len > datasize) return false;
    if (sb_count == 0 or sb_count > 1024) return false;
    const index_table_end = @as(u64, 12) + (@as(u64, sb_count) * 8);
    if (index_table_end > sb_len) return false;
    var has_code_directory = false;
    for (0..@as(usize, sb_count)) |bi| {
        const idx_off = base + 12 + bi * 8;
        const blob_rel_off = std.mem.readInt(u32, buf[idx_off + 4 ..][0..4], .big);
        if (@as(u64, blob_rel_off) < index_table_end or (@as(u64, blob_rel_off) + 8) > sb_len) {
            return false;
        }
        const blob_abs = base + @as(usize, blob_rel_off);
        const sub_magic = std.mem.readInt(u32, buf[blob_abs..][0..4], .big);
        const sub_len = std.mem.readInt(u32, buf[blob_abs + 4 ..][0..4], .big);
        if (sub_len < 8 or (@as(u64, blob_rel_off) + @as(u64, sub_len)) > sb_len) {
            return false;
        }
        if (sub_magic == CSMAGIC_CODEDIRECTORY) {
            if (sub_len < 44) return false;
            has_code_directory = true;
        }
    }
    return has_code_directory;
}

pub fn inspectMachO64BytesAlloc(allocator: std.mem.Allocator, buf: []const u8) !MachO64AuditInfo {
    var info = MachO64AuditInfo{ .allocator = allocator };
    if (buf.len < 32) return error.TruncatedMachO;
    const magic = std.mem.readInt(u32, buf[0..4], .little);
    if (magic != MH_MAGIC_64) return info;

    info.is_macho64 = true;
    info.cputype = std.mem.readInt(u32, buf[4..8], .little);
    info.is_arm64 = info.cputype == CPU_TYPE_ARM64;
    info.is_x86_64 = info.cputype == CPU_TYPE_X86_64;
    info.filetype = std.mem.readInt(u32, buf[12..16], .little);
    const ncmds = std.mem.readInt(u32, buf[16..20], .little);
    const sizeofcmds = std.mem.readInt(u32, buf[20..24], .little);

    var dylibs: std.ArrayListUnmanaged([]u8) = .empty;
    var forbidden: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (dylibs.items) |s| allocator.free(s);
        dylibs.deinit(allocator);
        for (forbidden.items) |s| allocator.free(s);
        forbidden.deinit(allocator);
    }

    const declared_cmds_end = @as(u64, 32) + @as(u64, sizeofcmds);
    if (declared_cmds_end > buf.len or ncmds > 4096) {
        info.load_commands_truncated = true;
    }
    const cmds_end: usize = @intCast(@min(@as(u64, buf.len), declared_cmds_end));
    var off: usize = 32;
    const cap_cmds: usize = @min(@as(usize, ncmds), 4096);
    for (0..cap_cmds) |_| {
        if (off +| 8 > cmds_end) {
            info.load_commands_truncated = true;
            break;
        }
        const cmd = std.mem.readInt(u32, buf[off..][0..4], .little);
        const cmdsize = std.mem.readInt(u32, buf[off + 4 ..][0..4], .little);
        if (cmdsize < 8 or (@as(u64, off) + @as(u64, cmdsize)) > cmds_end) {
            info.load_commands_truncated = true;
            break;
        }

        if (cmd == LC_CODE_SIGNATURE) {
            info.has_code_signature = true;
            info.code_signature_count +|= 1;
            info.code_signature_valid_superblob = false;
            if (cmdsize < 16) {
                info.load_commands_truncated = true;
            } else {
                const dataoff = std.mem.readInt(u32, buf[off + 8 ..][0..4], .little);
                const datasize = std.mem.readInt(u32, buf[off + 12 ..][0..4], .little);
                info.code_signature_offset = dataoff;
                info.code_signature_size = datasize;
                info.code_signature_valid_superblob = isValidCodeSignatureSuperBlob(buf, dataoff, datasize);
            }
        } else if (cmd == LC_BUILD_VERSION) {
            if (cmdsize < 24) {
                info.load_commands_truncated = true;
            } else {
                info.has_build_version = true;
                info.platform = std.mem.readInt(u32, buf[off + 8 ..][0..4], .little);
                const minos = std.mem.readInt(u32, buf[off + 12 ..][0..4], .little);
                const sdk_v = std.mem.readInt(u32, buf[off + 16 ..][0..4], .little);
                info.minos_major = @intCast((minos >> 16) & 0xffff);
                info.minos_minor = @intCast((minos >> 8) & 0xff);
                info.sdk_major = @intCast((sdk_v >> 16) & 0xffff);
                info.sdk_minor = @intCast((sdk_v >> 8) & 0xff);
            }
        } else if (cmd == LC_LOAD_DYLIB or cmd == LC_LOAD_WEAK_DYLIB or cmd == LC_REEXPORT_DYLIB or
            cmd == LC_LOAD_UPWARD_DYLIB or cmd == LC_LAZY_LOAD_DYLIB)
        {
            if (cmdsize < 24) {
                info.load_commands_truncated = true;
            } else {
                const name_off = std.mem.readInt(u32, buf[off + 8 ..][0..4], .little);
                if (name_off >= 24 and name_off < cmdsize) {
                    const lib = readCString(buf, off +| name_off, off +| cmdsize);
                    if (lib.len > 0) {
                        try appendUniqueStr(allocator, &dylibs, lib);
                        if (isForbiddenRuntimeDep(lib)) {
                            try appendUniqueStr(allocator, &forbidden, lib);
                        }
                    }
                } else {
                    info.load_commands_truncated = true;
                }
            }
        }
        off += cmdsize;
    }

    info.dylibs = try dylibs.toOwnedSlice(allocator);
    info.forbidden = try forbidden.toOwnedSlice(allocator);
    return info;
}

pub fn compareGlibcVersions(a: []const u8, b: []const u8) i32 {
    const sa = if (std.mem.startsWith(u8, a, "GLIBC_")) a[6..] else a;
    const sb = if (std.mem.startsWith(u8, b, "GLIBC_")) b[6..] else b;
    var ia = std.mem.splitScalar(u8, sa, '.');
    var ib = std.mem.splitScalar(u8, sb, '.');
    while (true) {
        const ta = ia.next();
        const tb = ib.next();
        if (ta == null and tb == null) return 0;
        const na: i32 = if (ta) |t| std.fmt.parseInt(i32, t, 10) catch 0 else 0;
        const nb: i32 = if (tb) |t| std.fmt.parseInt(i32, t, 10) catch 0 else 0;
        if (na != nb) return na - nb;
    }
}

fn appendUniqueStr(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]u8), val: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, val)) return;
    }
    try list.append(allocator, try allocator.dupe(u8, val));
}

const ElfPtLoad = struct {
    offset: u64,
    vaddr: u64,
    filesz: u64,
};

const MappedVaddr = struct {
    off: usize,
    seg_end: usize,
};

fn mapElfVaddrToFile(loads: []const ElfPtLoad, vaddr: u64, buf_len: usize) ?MappedVaddr {
    for (loads) |seg| {
        const seg_vend = std.math.add(u64, seg.vaddr, seg.filesz) catch std.math.maxInt(u64);
        if (vaddr >= seg.vaddr and vaddr < seg_vend) {
            const delta = vaddr - seg.vaddr;
            const file_off = std.math.add(u64, seg.offset, delta) catch return null;
            const seg_fend = std.math.add(u64, seg.offset, seg.filesz) catch return null;
            if (file_off >= buf_len) return null;
            return .{
                .off = @intCast(file_off),
                .seg_end = @intCast(@min(seg_fend, @as(u64, buf_len))),
            };
        }
    }
    return null;
}

fn parseVerneedTable(
    allocator: std.mem.Allocator,
    buf: []const u8,
    vn_start: usize,
    vn_end: usize,
    max_entries: usize,
    str_off: usize,
    str_end: usize,
    max_glibc: []const u8,
    forbidden: *std.ArrayListUnmanaged([]u8),
    gv_list: *std.ArrayListUnmanaged([]u8),
) !void {
    const str_size = if (str_end > str_off) str_end - str_off else 0;
    var cur = vn_start;
    for (0..max_entries) |_| {
        if (cur +| 16 > vn_end) break;
        const vn_cnt = @min(@as(usize, std.mem.readInt(u16, buf[cur + 2 ..][0..2], .little)), 4096);
        const vn_file = std.mem.readInt(u32, buf[cur + 4 ..][0..4], .little);
        const vn_aux = std.mem.readInt(u32, buf[cur + 8 ..][0..4], .little);
        const vn_next = std.mem.readInt(u32, buf[cur + 12 ..][0..4], .little);
        if (vn_file < str_size) {
            const file_name = readCString(buf, str_off +| vn_file, str_end);
            if (file_name.len > 0 and isForbiddenElfDep(file_name)) {
                try appendUniqueStr(allocator, forbidden, file_name);
            }
        }
        var ac = cur +| vn_aux;
        for (0..vn_cnt) |_| {
            if (ac +| 16 > vn_end) break;
            const vna_name = std.mem.readInt(u32, buf[ac + 8 ..][0..4], .little);
            const vna_next = std.mem.readInt(u32, buf[ac + 12 ..][0..4], .little);
            if (vna_name < str_size) {
                const ver = readCString(buf, str_off +| vna_name, str_end);
                if (std.mem.eql(u8, ver, "GLIBC_PRIVATE")) {
                    try appendUniqueStr(allocator, gv_list, ver);
                } else if (std.mem.startsWith(u8, ver, "GLIBC_")) {
                    if (compareGlibcVersions(ver, max_glibc) > 0) {
                        try appendUniqueStr(allocator, gv_list, ver);
                    }
                }
            }
            if (vna_next == 0) break;
            const next_ac = std.math.add(usize, ac, vna_next) catch break;
            if (next_ac <= ac) break;
            ac = next_ac;
        }
        if (vn_next == 0) break;
        const next_cur = std.math.add(usize, cur, vn_next) catch break;
        if (next_cur <= cur) break;
        cur = next_cur;
    }
}

/// Pure Zig ELF64 binary parser inspecting program headers (`PT_LOAD` 16 KB alignment,
/// power-of-2, `p_offset % p_align == p_vaddr % p_align` congruence, and segment bounds),
/// `PT_DYNAMIC` (works even when section headers are stripped), `SHT_DYNAMIC`, and
/// `DT_VERNEED` / `SHT_GNU_VERNEED` for forbidden dependencies and GLIBC ceiling compliance.
pub fn inspectElf64BytesAlloc(allocator: std.mem.Allocator, buf: []const u8, max_glibc: []const u8) !Elf64AuditInfo {
    var info = Elf64AuditInfo{ .allocator = allocator };
    if (buf.len < 64) return error.TruncatedElf;
    const is_elf = buf[0] == 0x7f and buf[1] == 'E' and buf[2] == 'L' and buf[3] == 'F';
    info.is_elf64 = is_elf and buf[4] == 2 and buf[5] == 1;
    if (!info.is_elf64) return info;

    const e_machine = std.mem.readInt(u16, buf[18..20], .little);
    info.is_x86_64 = e_machine == 62;
    info.is_aarch64 = e_machine == 183;
    const e_phoff = std.mem.readInt(u64, buf[32..40], .little);
    const e_shoff = std.mem.readInt(u64, buf[40..48], .little);
    const e_phentsize = std.mem.readInt(u16, buf[54..56], .little);
    const e_phnum = std.mem.readInt(u16, buf[56..58], .little);
    const e_shentsize = std.mem.readInt(u16, buf[58..60], .little);
    const e_shnum = std.mem.readInt(u16, buf[60..62], .little);

    var pt_loads: std.ArrayListUnmanaged(ElfPtLoad) = .empty;
    defer pt_loads.deinit(allocator);
    var pt_dyn_off: u64 = 0;
    var pt_dyn_filesz: u64 = 0;

    // Inspect ELF64 program headers for PT_LOAD 16 KB (0x4000) page alignment & PT_DYNAMIC.
    if (e_phnum > 0) {
        if (e_phoff == 0 or e_phentsize < 56 or e_phnum > 4096) {
            info.phdr_table_truncated = true;
        } else {
            const table_bytes = std.math.mul(u64, @as(u64, e_phnum), @as(u64, e_phentsize)) catch std.math.maxInt(u64);
            const table_end = std.math.add(u64, e_phoff, table_bytes) catch std.math.maxInt(u64);
            if (table_end > buf.len) {
                info.phdr_table_truncated = true;
            } else {
                var all_16kb = true;
                for (0..@as(usize, e_phnum)) |i| {
                    const off: usize = @intCast(e_phoff + (@as(u64, i) * @as(u64, e_phentsize)));
                    const p_type = std.mem.readInt(u32, buf[off..][0..4], .little);
                    if (p_type == 1) { // PT_LOAD
                        const p_offset = std.mem.readInt(u64, buf[off + 8 ..][0..8], .little);
                        const p_vaddr = std.mem.readInt(u64, buf[off + 16 ..][0..8], .little);
                        const p_filesz = std.mem.readInt(u64, buf[off + 32 ..][0..8], .little);
                        const p_align = std.mem.readInt(u64, buf[off + 48 ..][0..8], .little);
                        if (info.pt_load_count == 0 or p_align < info.min_pt_load_align) {
                            info.min_pt_load_align = p_align;
                        }
                        if (p_align > info.max_pt_load_align) {
                            info.max_pt_load_align = p_align;
                        }
                        const is_pow2_16kb = p_align >= 0x4000 and (p_align & (p_align - 1)) == 0;
                        const mod_align: u64 = if (p_align >= 0x4000) p_align else 0x4000;
                        const congruent_16kb = (p_offset % mod_align) == (p_vaddr % mod_align);
                        const seg_end = std.math.add(u64, p_offset, p_filesz) catch std.math.maxInt(u64);
                        const bounds_ok = seg_end <= buf.len;
                        if (!is_pow2_16kb) {
                            info.pt_load_power_of_two_ok = false;
                            all_16kb = false;
                        }
                        if (!congruent_16kb) {
                            info.pt_load_congruence_ok = false;
                            all_16kb = false;
                        }
                        if (!bounds_ok) {
                            info.pt_load_bounds_ok = false;
                            all_16kb = false;
                        }
                        try pt_loads.append(allocator, .{ .offset = p_offset, .vaddr = p_vaddr, .filesz = p_filesz });
                        info.pt_load_count += 1;
                    } else if (p_type == 2) { // PT_DYNAMIC
                        const p_offset = std.mem.readInt(u64, buf[off + 8 ..][0..8], .little);
                        const p_filesz = std.mem.readInt(u64, buf[off + 32 ..][0..8], .little);
                        info.has_pt_dynamic = true;
                        pt_dyn_off = p_offset;
                        pt_dyn_filesz = p_filesz;
                        const dyn_seg_end = std.math.add(u64, p_offset, p_filesz) catch std.math.maxInt(u64);
                        if (dyn_seg_end > buf.len) {
                            info.dynamic_table_malformed = true;
                        }
                    }
                }
                info.all_pt_load_16kb_aligned = (info.pt_load_count > 0 and all_16kb);
            }
        }
    }

    const Sec = struct { sh_type: u32, off: usize, size: usize, link: u32, sh_info: u32 };
    var secs: std.ArrayListUnmanaged(Sec) = .empty;
    defer secs.deinit(allocator);
    if (e_shnum > 0) {
        if (e_shoff == 0 or e_shentsize < 64 or e_shnum > 4096) {
            info.shdr_table_truncated = true;
        } else {
            const sh_bytes = std.math.mul(u64, @as(u64, e_shnum), @as(u64, e_shentsize)) catch std.math.maxInt(u64);
            const sh_end = std.math.add(u64, e_shoff, sh_bytes) catch std.math.maxInt(u64);
            if (sh_end > buf.len) {
                info.shdr_table_truncated = true;
            } else {
                const cap_shnum = @min(@as(usize, e_shnum), 4096);
                for (0..cap_shnum) |i| {
                    const off: usize = @intCast(e_shoff + (@as(u64, i) * @as(u64, e_shentsize)));
                    const raw_off = std.mem.readInt(u64, buf[off + 24 ..][0..8], .little);
                    const raw_size = std.mem.readInt(u64, buf[off + 32 ..][0..8], .little);
                    try secs.append(allocator, .{
                        .sh_type = std.mem.readInt(u32, buf[off + 4 ..][0..4], .little),
                        .off = @intCast(@min(raw_off, @as(u64, buf.len))),
                        .size = @intCast(@min(raw_size, @as(u64, buf.len))),
                        .link = std.mem.readInt(u32, buf[off + 40 ..][0..4], .little),
                        .sh_info = std.mem.readInt(u32, buf[off + 44 ..][0..4], .little),
                    });
                }
            }
        }
    }

    var needed: std.ArrayListUnmanaged([]u8) = .empty;
    var forbidden: std.ArrayListUnmanaged([]u8) = .empty;
    var gv_list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (needed.items) |s| allocator.free(s);
        needed.deinit(allocator);
        for (forbidden.items) |s| allocator.free(s);
        forbidden.deinit(allocator);
        for (gv_list.items) |s| allocator.free(s);
        gv_list.deinit(allocator);
    }

    // 1. Parse PT_DYNAMIC directly (immune to stripped section headers where e_shoff=0, e_shnum=0).
    if (info.has_pt_dynamic and !info.dynamic_table_malformed) {
        var dyn_needed_offs: std.ArrayListUnmanaged(u64) = .empty;
        defer dyn_needed_offs.deinit(allocator);
        var strtab_vaddr: ?u64 = null;
        var strsz: ?u64 = null;
        var verneed_vaddr: ?u64 = null;
        var verneed_num: u64 = 0;

        const dyn_start: usize = @intCast(pt_dyn_off);
        const dyn_end: usize = @intCast(pt_dyn_off + pt_dyn_filesz);
        var p = dyn_start;
        while (p +| 16 <= dyn_end) : (p += 16) {
            const d_tag = std.mem.readInt(i64, buf[p..][0..8], .little);
            const d_val = std.mem.readInt(u64, buf[p + 8 ..][0..8], .little);
            if (d_tag == 0) break; // DT_NULL
            switch (d_tag) {
                1 => try dyn_needed_offs.append(allocator, d_val), // DT_NEEDED
                5 => strtab_vaddr = d_val, // DT_STRTAB
                10 => strsz = d_val, // DT_STRSZ
                0x6ffffffe => verneed_vaddr = d_val, // DT_VERNEED
                0x6fffffff => verneed_num = d_val, // DT_VERNEEDNUM
                else => {},
            }
        }

        if (dyn_needed_offs.items.len > 0 or verneed_vaddr != null) {
            if (strtab_vaddr) |sva| {
                if (mapElfVaddrToFile(pt_loads.items, sva, buf.len)) |str_map| {
                    const str_end: usize = if (strsz) |ssz|
                        @min(buf.len, str_map.off +| @as(usize, @intCast(@min(ssz, @as(u64, buf.len)))))
                    else
                        str_map.seg_end;
                    const str_size: u64 = if (str_end > str_map.off) @as(u64, str_end - str_map.off) else 0;
                    for (dyn_needed_offs.items) |noff| {
                        if (noff >= str_size) {
                            info.dynamic_table_malformed = true;
                            continue;
                        }
                        const lib = readCString(buf, str_map.off +| @as(usize, @intCast(noff)), str_end);
                        if (lib.len > 0) {
                            try appendUniqueStr(allocator, &needed, lib);
                            if (std.mem.eql(u8, lib, "liblog.so") or std.mem.eql(u8, lib, "libandroid.so") or std.mem.eql(u8, lib, "libc.so")) {
                                info.is_android = true;
                            }
                            if (isForbiddenElfDep(lib)) {
                                try appendUniqueStr(allocator, &forbidden, lib);
                            }
                        }
                    }
                    if (verneed_vaddr) |vva| {
                        if (mapElfVaddrToFile(pt_loads.items, vva, buf.len)) |vn_map| {
                            const max_entries: usize = if (verneed_num > 0) @intCast(@min(verneed_num, 4096)) else 4096;
                            try parseVerneedTable(
                                allocator,
                                buf,
                                vn_map.off,
                                vn_map.seg_end,
                                max_entries,
                                str_map.off,
                                str_end,
                                max_glibc,
                                &forbidden,
                                &gv_list,
                            );
                        } else {
                            info.dynamic_table_malformed = true;
                        }
                    }
                } else {
                    info.dynamic_table_malformed = true;
                }
            } else {
                info.dynamic_table_malformed = true;
            }
        }
    }

    // 2. Also inspect section headers (SHT_DYNAMIC / SHT_GNU_VERNEED) when present.
    for (secs.items) |sec| {
        if (sec.sh_type == 6 and sec.link < secs.items.len) { // SHT_DYNAMIC
            const str = secs.items[sec.link];
            const str_end = @min(buf.len, str.off +| str.size);
            const dyn_end = @min(buf.len, sec.off +| sec.size);
            var p = sec.off;
            while (p +| 16 <= dyn_end) : (p += 16) {
                const d_tag = std.mem.readInt(i64, buf[p..][0..8], .little);
                const d_val = std.mem.readInt(u64, buf[p + 8 ..][0..8], .little);
                if (d_tag == 0) break; // DT_NULL
                if (d_tag == 1 and d_val < str.size) { // DT_NEEDED
                    const lib = readCString(buf, str.off +| @as(usize, @intCast(d_val)), str_end);
                    if (lib.len > 0) {
                        try appendUniqueStr(allocator, &needed, lib);
                        if (std.mem.eql(u8, lib, "liblog.so") or std.mem.eql(u8, lib, "libandroid.so") or std.mem.eql(u8, lib, "libc.so")) {
                            info.is_android = true;
                        }
                        if (isForbiddenElfDep(lib)) {
                            try appendUniqueStr(allocator, &forbidden, lib);
                        }
                    }
                }
            }
        } else if (sec.sh_type == 0x6ffffffe and sec.link < secs.items.len) { // SHT_GNU_VERNEED
            const str = secs.items[sec.link];
            const str_end = @min(buf.len, str.off +| str.size);
            const vn_end = @min(buf.len, sec.off +| sec.size);
            const max_entries: usize = if (sec.sh_info > 0) @min(@as(usize, sec.sh_info), 4096) else 4096;
            try parseVerneedTable(
                allocator,
                buf,
                sec.off,
                vn_end,
                max_entries,
                str.off,
                str_end,
                max_glibc,
                &forbidden,
                &gv_list,
            );
        }
    }

    info.needed = try needed.toOwnedSlice(allocator);
    info.forbidden = try forbidden.toOwnedSlice(allocator);
    info.glibc_violations = try gv_list.toOwnedSlice(allocator);
    return info;
}

fn readCString(buf: []const u8, start: usize, limit: usize) []const u8 {
    if (start >= limit or start >= buf.len) return "";
    const max = @min(limit, buf.len);
    var end = start;
    while (end < max and buf[end] != 0) : (end += 1) {}
    return buf[start..end];
}

pub const DisasmIsaStats = struct {
    instruction_count: usize = 0,
    vex_count: usize = 0,
    evex_count: usize = 0,
    avx_count: usize = 0,
    fma_count: usize = 0,

    pub fn isBaselineV2Ok(self: DisasmIsaStats) bool {
        return self.instruction_count > 0 and self.vex_count == 0 and self.evex_count == 0 and self.avx_count == 0 and self.fma_count == 0;
    }
};

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn operandsContainRegPrefixDigits(operands: []const u8, prefix: []const u8) bool {
    if (operands.len < prefix.len + 1) return false;
    var i: usize = 0;
    while (i + prefix.len < operands.len) : (i += 1) {
        if (startsWithAsciiCaseInsensitive(operands[i..], prefix)) {
            const after = operands[i + prefix.len];
            if (!std.ascii.isDigit(after)) continue;
            const prev_ok = i == 0 or !isWordChar(operands[i - 1]);
            var end = i + prefix.len + 1;
            while (end < operands.len and std.ascii.isDigit(operands[end])) : (end += 1) {}
            const next_ok = end == operands.len or !isWordChar(operands[end]);
            if (prev_ok and next_ok) return true;
        }
    }
    return false;
}

fn operandsContainOpmaskK(operands: []const u8) bool {
    if (operands.len < 2) return false;
    var i: usize = 0;
    while (i + 1 < operands.len) : (i += 1) {
        if ((operands[i] == 'k' or operands[i] == 'K') and operands[i + 1] >= '0' and operands[i + 1] <= '7') {
            const prev_ok = i == 0 or operands[i - 1] == '%' or !isWordChar(operands[i - 1]);
            const next_ok = i + 2 == operands.len or !isWordChar(operands[i + 2]);
            if (prev_ok and next_ok) return true;
        }
    }
    return false;
}

fn isNonAvxVMnemonic(mnemonic: []const u8) bool {
    for (NON_AVX_V_MNEMONICS) |m| {
        if (std.ascii.eqlIgnoreCase(mnemonic, m)) return true;
    }
    return false;
}

fn isFmaMnemonic(mnemonic: []const u8) bool {
    return startsWithAsciiCaseInsensitive(mnemonic, "vfmadd") or
        startsWithAsciiCaseInsensitive(mnemonic, "fmadd") or
        startsWithAsciiCaseInsensitive(mnemonic, "vfmsub") or
        startsWithAsciiCaseInsensitive(mnemonic, "fmsub") or
        startsWithAsciiCaseInsensitive(mnemonic, "vfnmadd") or
        startsWithAsciiCaseInsensitive(mnemonic, "fnmadd") or
        startsWithAsciiCaseInsensitive(mnemonic, "vfnmsub") or
        startsWithAsciiCaseInsensitive(mnemonic, "fnmsub");
}

fn isHexByteToken(tok: []const u8) bool {
    return tok.len == 2 and std.ascii.isHex(tok[0]) and std.ascii.isHex(tok[1]);
}

fn classifyDisasmLine(stats: *DisasmIsaStats, line: []const u8) void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return;
    const addr = std.mem.trim(u8, line[0..colon], " \t\r");
    if (addr.len == 0) return;
    for (addr) |c| {
        if (!std.ascii.isHex(c)) return;
    }

    const after_colon = std.mem.trimStart(u8, line[colon + 1 ..], " \t");
    const sep_tab = std.mem.indexOfScalar(u8, after_colon, '\t') orelse return;
    const raw_hex = std.mem.trim(u8, after_colon[0..sep_tab], " \t\r");
    var asm_txt = std.mem.trim(u8, after_colon[sep_tab + 1 ..], " \t\r");
    if (raw_hex.len < 2 or asm_txt.len == 0) return;
    if (std.mem.indexOfScalar(u8, asm_txt, '#')) |hash_idx| {
        asm_txt = std.mem.trim(u8, asm_txt[0..hash_idx], " \t\r");
    }
    if (asm_txt.len == 0) return;

    var byte_it = std.mem.tokenizeScalar(u8, raw_hex, ' ');
    var lead: []const u8 = "";
    var hex_byte_count: usize = 0;
    while (byte_it.next()) |tok| {
        if (!isHexByteToken(tok)) return;
        hex_byte_count += 1;
        if (lead.len == 0) {
            const is_seg = std.ascii.eqlIgnoreCase(tok, "26") or std.ascii.eqlIgnoreCase(tok, "2e") or
                std.ascii.eqlIgnoreCase(tok, "36") or std.ascii.eqlIgnoreCase(tok, "3e") or
                std.ascii.eqlIgnoreCase(tok, "64") or std.ascii.eqlIgnoreCase(tok, "65");
            if (!is_seg) lead = tok;
        }
    }
    if (hex_byte_count == 0) return;

    stats.instruction_count += 1;

    var mnemonic_end: usize = 0;
    while (mnemonic_end < asm_txt.len and asm_txt[mnemonic_end] != ' ' and asm_txt[mnemonic_end] != '\t') : (mnemonic_end += 1) {}
    const mnemonic = asm_txt[0..mnemonic_end];
    const operands = std.mem.trim(u8, asm_txt[mnemonic_end..], " \t");

    const uses_ymm = operandsContainRegPrefixDigits(operands, "ymm");
    const uses_zmm = operandsContainRegPrefixDigits(operands, "zmm") or operandsContainOpmaskK(operands);
    const has_evex = std.ascii.eqlIgnoreCase(lead, "62") or uses_zmm;
    const has_vex = std.ascii.eqlIgnoreCase(lead, "c4") or std.ascii.eqlIgnoreCase(lead, "c5") or uses_ymm;
    const is_avx_mnem = mnemonic.len >= 2 and (mnemonic[0] == 'v' or mnemonic[0] == 'V') and
        std.ascii.isAlphabetic(mnemonic[1]) and !isNonAvxVMnemonic(mnemonic);
    const is_avx = has_vex or has_evex or is_avx_mnem;
    const is_fma = isFmaMnemonic(mnemonic);

    if (has_vex) stats.vex_count += 1;
    if (has_evex) stats.evex_count += 1;
    if (is_avx) stats.avx_count += 1;
    if (is_fma) stats.fma_count += 1;
}

/// Scan `llvm-objdump -d` disassembly output for strict `x86-64-v2` compliance (zero VEX/EVEX/AVX/FMA).
pub fn auditDisassemblyBaselineV2(disasm_text: []const u8) DisasmIsaStats {
    var stats = DisasmIsaStats{};
    var lines = std.mem.splitScalar(u8, disasm_text, '\n');
    while (lines.next()) |line| {
        classifyDisasmLine(&stats, line);
    }
    return stats;
}

/// Stream-parse `llvm-objdump -d <bin_path>` line-by-line with O(1) memory (zero truncation risk).
fn auditBinaryIsaStreaming(
    allocator: std.mem.Allocator,
    io: std.Io,
    objdump_exe: []const u8,
    bin_path: []const u8,
    violations: *std.ArrayListUnmanaged([]u8),
) !bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ objdump_exe, "-d", bin_path },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| {
        try violations.append(allocator, try std.fmt.allocPrint(
            allocator,
            "isa audit failed ({s}): failed to invoke '{s}' ({s})",
            .{ bin_path, objdump_exe, @errorName(err) },
        ));
        return false;
    };
    errdefer child.kill(io);

    var stats = DisasmIsaStats{};
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(allocator);
    var chunk: [65536]u8 = undefined;

    const sout = child.stdout.?;
    while (true) {
        const n = sout.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => {
                child.kill(io);
                try violations.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "isa audit failed ({s}): stdout read error ({s})",
                    .{ bin_path, @errorName(err) },
                ));
                return false;
            },
        };
        if (n == 0) break;
        const data = chunk[0..n];
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| {
            if (line_buf.items.len > 0) {
                try line_buf.appendSlice(allocator, data[start..nl]);
                classifyDisasmLine(&stats, line_buf.items);
                line_buf.clearRetainingCapacity();
            } else {
                classifyDisasmLine(&stats, data[start..nl]);
            }
            start = nl + 1;
        }
        if (start < data.len) {
            try line_buf.appendSlice(allocator, data[start..]);
        }
    }
    if (line_buf.items.len > 0) {
        classifyDisasmLine(&stats, line_buf.items);
    }

    const term = child.wait(io) catch |err| {
        try violations.append(allocator, try std.fmt.allocPrint(
            allocator,
            "isa audit failed ({s}): wait error ({s})",
            .{ bin_path, @errorName(err) },
        ));
        return false;
    };
    const exit_code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };
    if (exit_code != 0) {
        try violations.append(allocator, try std.fmt.allocPrint(
            allocator,
            "isa audit failed ({s}): llvm-objdump exited with code {d}",
            .{ bin_path, exit_code },
        ));
        return false;
    }
    if (stats.instruction_count == 0) {
        try violations.append(allocator, try std.fmt.allocPrint(
            allocator,
            "isa audit failed ({s}): llvm-objdump decoded 0 instructions",
            .{bin_path},
        ));
        return false;
    }
    if (!stats.isBaselineV2Ok()) {
        try violations.append(allocator, try std.fmt.allocPrint(
            allocator,
            "isa violation ({s}): vex={d} evex={d} avx={d} fma={d} (instructions={d})",
            .{ bin_path, stats.vex_count, stats.evex_count, stats.avx_count, stats.fma_count, stats.instruction_count },
        ));
        return false;
    }
    return true;
}

const SdkAuditResult = struct {
    node_binaries: usize = 0,
    mjs_scripts: usize = 0,
    runtime_binary_violations: usize = 0,
    missing_native_bins: usize = 0,
    missing_descriptors: usize = 0,
    isa_checked: usize = 0,
    total_files: usize = 0,
    total_bytes: u64 = 0,
    aot_toolchain_files: usize = 0,
    aot_toolchain_bytes: u64 = 0,
    package_kind: []const u8 = "sdk-monolith",
};

fn readManifestPackageKindAlloc(allocator: std.mem.Allocator, io: std.Io, root_dir: []const u8) !?[]u8 {
    const mf_path = try std.fs.path.join(allocator, &.{ root_dir, "sdk-manifest.json" });
    defer allocator.free(mf_path);
    const raw = ju.readFileAlloc(allocator, io, mf_path, 4 * 1024 * 1024) catch return null;
    defer allocator.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const pk = parsed.value.object.get("packageKind") orelse return null;
    if (pk != .string or pk.string.len == 0) return null;
    return try allocator.dupe(u8, pk.string);
}

fn isProductRuntimeBinaryName(name: []const u8) bool {
    return std.mem.eql(u8, name, "tsfg-runtime.exe") or
        std.mem.eql(u8, name, "tsfg-runtime") or
        std.mem.eql(u8, name, "tsfg-vm.exe") or
        std.mem.eql(u8, name, "tsfg-vm") or
        std.mem.eql(u8, name, "tsfg_runtime.dll") or
        std.mem.eql(u8, name, "libtsfg_runtime.so") or
        std.mem.eql(u8, name, "libtsfg_runtime.dylib");
}

fn isForbiddenNodeArtifact(base: []const u8, rel_path: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(base, "node.exe") or
        std.mem.eql(u8, base, "node") or
        std.ascii.eqlIgnoreCase(base, "node.dll") or
        std.mem.eql(u8, base, "libnode.so") or
        std.mem.startsWith(u8, base, "libnode.so.") or
        std.ascii.eqlIgnoreCase(base, "npm.cmd") or
        std.mem.eql(u8, base, "npm") or
        std.ascii.eqlIgnoreCase(base, "npx.cmd") or
        std.mem.eql(u8, base, "npx") or
        std.ascii.eqlIgnoreCase(base, "tsfgc.cmd") or
        std.ascii.eqlIgnoreCase(base, "tsfgc.bat") or
        std.ascii.eqlIgnoreCase(base, "tsfgc.ps1"))
    {
        return true;
    }
    if (containsAsciiCaseInsensitive(rel_path, "toolchain\\node\\") or
        containsAsciiCaseInsensitive(rel_path, "toolchain/node/"))
    {
        return true;
    }
    return false;
}

fn endsWithAsciiIgnoreCase(hay: []const u8, suffix: []const u8) bool {
    if (hay.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(hay[hay.len - suffix.len ..], suffix);
}

fn expectedMachOPlatformTag(raw: []const u8) ?u32 {
    if (std.mem.eql(u8, raw, "macos")) return PLATFORM_MACOS;
    if (std.mem.eql(u8, raw, "ios")) return PLATFORM_IOS;
    if (std.mem.eql(u8, raw, "ios-sim") or std.mem.eql(u8, raw, "iossimulator")) return PLATFORM_IOSSIMULATOR;
    return null;
}

fn auditBinaryIsolation(
    allocator: std.mem.Allocator,
    io: std.Io,
    bin_path: []const u8,
    max_glibc: []const u8,
    require_16kb_align: bool,
    expect_macho_platform: ?[]const u8,
    violations: *std.ArrayListUnmanaged([]u8),
) !bool {
    const raw = try ju.readFileAlloc(allocator, io, bin_path, 128 * 1024 * 1024);
    defer allocator.free(raw);
    if (raw.len >= 4 and raw[0] == 0x7f and raw[1] == 'E' and raw[2] == 'L' and raw[3] == 'F') {
        var elf = inspectElf64BytesAlloc(allocator, raw, max_glibc) catch |err| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: malformed/truncated ELF64 ({s})", .{ bin_path, @errorName(err) }));
            return false;
        };
        defer elf.deinit();
        if (!elf.is_elf64 or (!elf.is_x86_64 and !elf.is_aarch64)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: invalid ELF64 (expected x86-64 or aarch64)", .{bin_path}));
        }
        if (elf.phdr_table_truncated) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: truncated/malformed ELF64 program header table", .{bin_path}));
        }
        if (elf.shdr_table_truncated) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: truncated/malformed ELF64 section header table", .{bin_path}));
        }
        if (elf.dynamic_table_malformed) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: malformed/unmappable ELF64 PT_DYNAMIC metadata", .{bin_path}));
        }
        if (!elf.pt_load_bounds_ok) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: ELF64 PT_LOAD segment extends beyond file bounds", .{bin_path}));
        }
        if (expect_macho_platform) |exp_str| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: --expect-macho-platform '{s}' requires Mach-O 64 binary but got ELF64", .{ bin_path, exp_str }));
        }
        for (elf.forbidden) |f| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: forbidden ELF dependency '{s}'", .{ bin_path, f }));
        }
        for (elf.glibc_violations) |g| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: GLIBC baseline violation '{s}'", .{ bin_path, g }));
        }
        if (require_16kb_align) {
            if (elf.pt_load_count == 0) {
                try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: Android 16 KB PT_LOAD alignment violation (no PT_LOAD segments present)", .{bin_path}));
            } else if (!elf.all_pt_load_16kb_aligned) {
                try violations.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "{s}: Android 16 KB PT_LOAD alignment violation (min p_align=0x{x}, pow2={s}, congruence={s}, bounds={s})",
                    .{
                        bin_path,
                        elf.min_pt_load_align,
                        if (elf.pt_load_power_of_two_ok) "ok" else "fail",
                        if (elf.pt_load_congruence_ok) "ok" else "fail",
                        if (elf.pt_load_bounds_ok) "ok" else "fail",
                    },
                ));
            }
        } else if (elf.is_android and elf.pt_load_count > 0 and !elf.all_pt_load_16kb_aligned) {
            try violations.append(allocator, try std.fmt.allocPrint(
                allocator,
                "{s}: Android 16 KB PT_LOAD alignment violation (min p_align=0x{x}, pow2={s}, congruence={s}, bounds={s})",
                .{
                    bin_path,
                    elf.min_pt_load_align,
                    if (elf.pt_load_power_of_two_ok) "ok" else "fail",
                    if (elf.pt_load_congruence_ok) "ok" else "fail",
                    if (elf.pt_load_bounds_ok) "ok" else "fail",
                },
            ));
        }
        return elf.is_x86_64;
    } else if (raw.len >= 4 and std.mem.readInt(u32, raw[0..4], .little) == MH_MAGIC_64) {
        var macho = inspectMachO64BytesAlloc(allocator, raw) catch |err| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: malformed/truncated Mach-O 64 ({s})", .{ bin_path, @errorName(err) }));
            return false;
        };
        defer macho.deinit();
        if (require_16kb_align) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: --require-16kb-align requires ELF64 binary but got Mach-O 64", .{bin_path}));
        }
        if (!macho.is_macho64 or (!macho.is_arm64 and !macho.is_x86_64)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: invalid Mach-O 64 (expected arm64 or x86_64)", .{bin_path}));
        }
        if (macho.load_commands_truncated) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: truncated/malformed Mach-O 64 load commands", .{bin_path}));
        }
        if (macho.code_signature_count > 1) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: duplicate Mach-O LC_CODE_SIGNATURE commands ({d})", .{ bin_path, macho.code_signature_count }));
        }
        for (macho.forbidden) |f| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: forbidden Mach-O dylib dependency '{s}'", .{ bin_path, f }));
        }
        if (macho.requiresCodeSignature() and (!macho.has_code_signature or macho.code_signature_count != 1 or macho.code_signature_size == 0 or !macho.code_signature_valid_superblob)) {
            try violations.append(allocator, try std.fmt.allocPrint(
                allocator,
                "{s}: Mach-O ARM64 binary missing valid LC_CODE_SIGNATURE (has={s}, count={d}, size={d}, superblob={s})",
                .{
                    bin_path,
                    if (macho.has_code_signature) "true" else "false",
                    macho.code_signature_count,
                    macho.code_signature_size,
                    if (macho.code_signature_valid_superblob) "true" else "false",
                },
            ));
        }
        if (expect_macho_platform) |exp_str| {
            if (expectedMachOPlatformTag(exp_str)) |exp_tag| {
                if (!macho.has_build_version or macho.platform != exp_tag) {
                    try violations.append(allocator, try std.fmt.allocPrint(
                        allocator,
                        "{s}: Mach-O LC_BUILD_VERSION platform mismatch (got '{s}'/{d}, expected '{s}'/{d})",
                        .{ bin_path, macho.platformName(), macho.platform, exp_str, exp_tag },
                    ));
                }
            }
        }
        return false;
    } else if (raw.len >= 2 and raw[0] == 'M' and raw[1] == 'Z') {
        const dlls = inspectPeImportedDllsAlloc(allocator, raw) catch |err| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: malformed/truncated PE binary ({s})", .{ bin_path, @errorName(err) }));
            return false;
        };
        defer {
            for (dlls) |d| allocator.free(d);
            allocator.free(dlls);
        }
        if (expect_macho_platform) |exp_str| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: --expect-macho-platform '{s}' requires Mach-O 64 binary but got PE32+", .{ bin_path, exp_str }));
        }
        if (require_16kb_align) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: --require-16kb-align requires ELF64 binary but got PE32+", .{bin_path}));
        }
        for (dlls) |d| {
            if (isForbiddenRuntimeDep(d)) {
                try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: forbidden PE import '{s}'", .{ bin_path, d }));
            }
        }
        return true;
    }
    try violations.append(allocator, try std.fmt.allocPrint(
        allocator,
        "{s}: unrecognized or truncated binary format (size={d}; expected ELF64, Mach-O 64, or PE32+)",
        .{ bin_path, raw.len },
    ));
    return false;
}

fn extractSpdxLicense(head: []const u8) ?[]const u8 {
    const tag = "SPDX-License-Identifier:";
    const pos = std.mem.indexOf(u8, head, tag) orelse return null;
    var rest = head[pos + tag.len ..];
    if (std.mem.indexOfAny(u8, rest, "\r\n")) |eol| rest = rest[0..eol];
    if (std.mem.indexOf(u8, rest, "-->")) |end_c| rest = rest[0..end_c];
    if (std.mem.indexOf(u8, rest, "*/")) |end_c| rest = rest[0..end_c];
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn checkRuntimeSourceIsolation(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
    bytes: []const u8,
    violations: *std.ArrayListUnmanaged([]u8),
) !void {
    const forbidden_imports = [_][]const u8{
        "@import(\"tsfg_core_ir",
        "@cInclude(\"tsfg_core_ir.h\")",
        "compiler/core-ir",
        "tooling/tsfgc",
    };
    for (forbidden_imports) |pat| {
        if (std.mem.indexOf(u8, bytes, pat) != null) {
            try violations.append(allocator, try std.fmt.allocPrint(
                allocator,
                "runtime isolation violation: runtime/{s} references '{s}'",
                .{ rel_path, pat },
            ));
        }
    }
}

fn auditAotToolchainDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_tc: []const u8,
    sdk_res: *SdkAuditResult,
    violations: *std.ArrayListUnmanaged([]u8),
) !void {
    if (!ju.dirExists(io, abs_tc)) {
        try violations.append(allocator, try std.fmt.allocPrint(allocator, "aot toolchain directory not found: {s}", .{abs_tc}));
        return;
    }
    var has_linker = false;
    var has_manifest = false;
    var dir = try std.Io.Dir.cwd().openDir(io, abs_tc, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const base = entry.basename;
        if (entry.kind == .sym_link) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "aot-toolchain symlink violation: forbidden symlink '{s}'", .{entry.path}));
            if (isForbiddenNodeArtifact(base, entry.path)) {
                sdk_res.node_binaries += 1;
            }
            if (endsWithAsciiIgnoreCase(base, ".mjs") or endsWithAsciiIgnoreCase(base, ".cjs")) {
                sdk_res.mjs_scripts += 1;
            }
            continue;
        }
        if (entry.kind != .file) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "aot-toolchain layout violation: forbidden non-regular entry '{s}' ({s})", .{ entry.path, @tagName(entry.kind) }));
            continue;
        }
        sdk_res.aot_toolchain_files += 1;
        const full = try std.fs.path.join(allocator, &.{ abs_tc, entry.path });
        defer allocator.free(full);
        if (std.Io.Dir.cwd().statFile(io, full, .{})) |st| {
            sdk_res.aot_toolchain_bytes += st.size;
            if (st.nlink > 1) {
                try violations.append(allocator, try std.fmt.allocPrint(allocator, "aot-toolchain hardlink violation: forbidden hardlink '{s}' (nlink={d})", .{ entry.path, st.nlink }));
            }
        } else |err| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "aot-toolchain layout violation: failed to stat '{s}' ({s})", .{ entry.path, @errorName(err) }));
        }

        if (std.mem.eql(u8, base, "lld-link.exe") or std.mem.eql(u8, base, "lld-link") or
            std.mem.eql(u8, base, "ld.lld") or std.mem.eql(u8, base, "ld.lld.exe") or
            std.mem.eql(u8, base, "ld64.lld"))
        {
            has_linker = true;
        }
        if (std.mem.eql(u8, base, "sdk-manifest.json")) has_manifest = true;
        if (isForbiddenNodeArtifact(base, entry.path)) {
            sdk_res.node_binaries += 1;
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation (aot-toolchain): forbidden Node artifact '{s}'", .{entry.path}));
        }
        if (endsWithAsciiIgnoreCase(base, ".mjs") or endsWithAsciiIgnoreCase(base, ".cjs")) {
            sdk_res.mjs_scripts += 1;
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation (aot-toolchain): forbidden product JS module '{s}'", .{entry.path}));
        }
    }
    if (!has_linker) {
        sdk_res.missing_native_bins += 1;
        try violations.append(allocator, try allocator.dupe(u8, "aot-toolchain layout violation: missing native LLD linker (lld-link / ld.lld / ld64.lld)"));
    }
    if (!has_manifest) {
        try violations.append(allocator, try allocator.dupe(u8, "aot-toolchain layout violation: missing sdk-manifest.json"));
    }
}

pub fn runAuditCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.AuditOpts,
) !u8 {
    var violations: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (violations.items) |v| allocator.free(v);
        violations.deinit(allocator);
    }

    var sdk_res = SdkAuditResult{};
    var detected_pkg_kind: ?[]u8 = null;
    defer if (detected_pkg_kind) |k| allocator.free(k);
    var audited_bins: usize = 0;
    var spdx_checked: usize = 0;
    var spdx_missing: usize = 0;

    var objdump_cached: ?[]u8 = null;
    defer if (objdump_cached) |p| allocator.free(p);

    // 1. Zero-Node SDK directory audit (`--sdk <dir>`)
    if (opts.sdk_dir) |sd| {
        const abs_sd = try ju.resolvePathAlloc(allocator, io, sd);
        defer allocator.free(abs_sd);
        if (!ju.dirExists(io, abs_sd)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk directory not found: {s}", .{abs_sd}));
        } else {
            detected_pkg_kind = try readManifestPackageKindAlloc(allocator, io, abs_sd);
            if (detected_pkg_kind) |pk| sdk_res.package_kind = pk;

            if (std.mem.eql(u8, sdk_res.package_kind, "aot-toolchain")) {
                try auditAotToolchainDir(allocator, io, abs_sd, &sdk_res, &violations);
                sdk_res.total_files = sdk_res.aot_toolchain_files;
                sdk_res.total_bytes = sdk_res.aot_toolchain_bytes;
            } else {
                const is_lightweight = std.mem.eql(u8, sdk_res.package_kind, "sdk-lightweight");
                var has_tsfgc = false;
                var has_frontend = false;
                var has_core_ir = false;
                var has_runtime_exe = false;
                var has_vm_exe = false;
                var has_runtime_shared = false;
                var has_runtime_static = false;
                var has_runtime_h = false;
                var has_val_helpers_h = false;
                var has_cmake_cfg = false;
                var has_pkg_config = false;
                var has_zig_helper = false;

                var dir = try std.Io.Dir.cwd().openDir(io, abs_sd, .{ .iterate = true });
                defer dir.close(io);
                var walker = try dir.walk(allocator);
                defer walker.deinit();
                while (try walker.next(io)) |entry| {
                    if (entry.kind == .directory) continue;
                    const base = entry.basename;
                    if (entry.kind == .sym_link) {
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk symlink violation: forbidden symlink '{s}'", .{entry.path}));
                        if (isForbiddenNodeArtifact(base, entry.path)) {
                            sdk_res.node_binaries += 1;
                        }
                        if (endsWithAsciiIgnoreCase(base, ".mjs") or endsWithAsciiIgnoreCase(base, ".cjs")) {
                            sdk_res.mjs_scripts += 1;
                        }
                        continue;
                    }
                    if (entry.kind != .file) {
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk layout violation: forbidden non-regular entry '{s}' ({s})", .{ entry.path, @tagName(entry.kind) }));
                        continue;
                    }
                    sdk_res.total_files += 1;
                    const full = try std.fs.path.join(allocator, &.{ abs_sd, entry.path });
                    defer allocator.free(full);
                    if (std.Io.Dir.cwd().statFile(io, full, .{})) |st| {
                        sdk_res.total_bytes += st.size;
                        if (st.nlink > 1) {
                            try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk hardlink violation: forbidden hardlink '{s}' (nlink={d})", .{ entry.path, st.nlink }));
                        }
                    } else |err| {
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk layout violation: failed to stat '{s}' ({s})", .{ entry.path, @errorName(err) }));
                    }

                    if (std.mem.eql(u8, base, "tsfgc.exe") or std.mem.eql(u8, base, "tsfgc")) has_tsfgc = true;
                    if (std.mem.eql(u8, base, "tsfg-frontend.exe") or std.mem.eql(u8, base, "tsfg-frontend")) has_frontend = true;
                    if (std.mem.eql(u8, base, "tsfg_core_ir.dll") or std.mem.eql(u8, base, "libtsfg_core_ir.so") or std.mem.eql(u8, base, "libtsfg_core_ir.dylib")) has_core_ir = true;
                    if (std.mem.eql(u8, base, "tsfg-runtime.exe") or std.mem.eql(u8, base, "tsfg-runtime")) has_runtime_exe = true;
                    if (std.mem.eql(u8, base, "tsfg-vm.exe") or std.mem.eql(u8, base, "tsfg-vm")) has_vm_exe = true;
                    if (std.mem.eql(u8, base, "tsfg_runtime.dll") or std.mem.eql(u8, base, "libtsfg_runtime.so") or std.mem.eql(u8, base, "libtsfg_runtime.dylib")) has_runtime_shared = true;
                    if (std.mem.eql(u8, base, "tsfg_runtime.lib") or std.mem.eql(u8, base, "libtsfg_runtime.a")) has_runtime_static = true;
                    if (std.mem.eql(u8, base, "tsfg_runtime.h")) has_runtime_h = true;
                    if (std.mem.eql(u8, base, "tsfg_val_helpers.h")) has_val_helpers_h = true;
                    if (std.mem.eql(u8, base, "tsfgConfig.cmake")) has_cmake_cfg = true;
                    if (std.mem.eql(u8, base, "tsfg.pc")) has_pkg_config = true;
                    if (std.mem.eql(u8, base, "tsfg_sdk.zig")) has_zig_helper = true;

                    if (isForbiddenNodeArtifact(base, entry.path)) {
                        sdk_res.node_binaries += 1;
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation: forbidden Node artifact '{s}'", .{entry.path}));
                    }
                    if (endsWithAsciiIgnoreCase(base, ".mjs") or endsWithAsciiIgnoreCase(base, ".cjs")) {
                        sdk_res.mjs_scripts += 1;
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation: forbidden product JS module '{s}'", .{entry.path}));
                    }
                    if (isProductRuntimeBinaryName(base)) {
                        const before = violations.items.len;
                        const is_x86_64_bin = try auditBinaryIsolation(
                            allocator,
                            io,
                            full,
                            opts.max_glibc,
                            opts.require_16kb_align,
                            opts.expect_macho_platform,
                            &violations,
                        );
                        audited_bins += 1;
                        if (!opts.skip_isa and is_x86_64_bin) {
                            if (objdump_cached == null) objdump_cached = try sdk.resolveLlvmObjdumpExeAlloc();
                            _ = try auditBinaryIsaStreaming(allocator, io, objdump_cached.?, full, &violations);
                            sdk_res.isa_checked += 1;
                        }
                        if (violations.items.len > before) sdk_res.runtime_binary_violations += 1;
                    }
                }

                const required_checks = [_]struct { ok: bool, label: []const u8 }{
                    .{ .ok = has_tsfgc, .label = "tsfgc(.exe)" },
                    .{ .ok = has_frontend, .label = "tsfg-frontend(.exe)" },
                    .{ .ok = has_core_ir or is_lightweight, .label = "tsfg_core_ir(.dll/.so/.dylib)" },
                    .{ .ok = has_runtime_exe or is_lightweight, .label = "tsfg-runtime(.exe)" },
                    .{ .ok = has_vm_exe or is_lightweight, .label = "tsfg-vm(.exe)" },
                    .{ .ok = has_runtime_shared or (is_lightweight and has_runtime_static), .label = "tsfg_runtime(.dll/.so/.dylib/.a/.lib)" },
                };
                for (required_checks) |req| {
                    if (!req.ok) {
                        sdk_res.missing_native_bins += 1;
                        try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk layout violation: missing required native binary '{s}'", .{req.label}));
                    }
                }
                if (!has_runtime_h) {
                    try violations.append(allocator, try allocator.dupe(u8, "sdk layout violation: missing required header include/tsfg_runtime.h"));
                }
                if (!has_val_helpers_h) {
                    try violations.append(allocator, try allocator.dupe(u8, "sdk layout violation: missing required header include/tsfg_val_helpers.h"));
                }
                if (is_lightweight) {
                    const desc_checks = [_]struct { ok: bool, label: []const u8 }{
                        .{ .ok = has_cmake_cfg, .label = "cmake/tsfgConfig.cmake" },
                        .{ .ok = has_pkg_config, .label = "lib/pkgconfig/tsfg.pc" },
                        .{ .ok = has_zig_helper, .label = "zig/tsfg_sdk.zig" },
                    };
                    for (desc_checks) |dc| {
                        if (!dc.ok) {
                            sdk_res.missing_descriptors += 1;
                            try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk layout violation: missing native build descriptor '{s}'", .{dc.label}));
                        }
                    }
                }
            }
        }
    }

    // 1b. Optional split AOT toolchain directory audit (`--aot-toolchain <dir>`)
    if (opts.aot_toolchain_dir) |atd| {
        const abs_atd = try ju.resolvePathAlloc(allocator, io, atd);
        defer allocator.free(abs_atd);
        try auditAotToolchainDir(allocator, io, abs_atd, &sdk_res, &violations);
    }

    // 2. Explicit binary PE32+/ELF64/Mach-O 64 + streaming ISA audit (`--binaries a,b`)
    for (opts.binaries) |bp| {
        const abs_bp = try ju.resolvePathAlloc(allocator, io, bp);
        defer allocator.free(abs_bp);
        if (!ju.fileExists(io, abs_bp)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "binary not found: {s}", .{abs_bp}));
            continue;
        }
        const is_x86_64_bin = try auditBinaryIsolation(
            allocator,
            io,
            abs_bp,
            opts.max_glibc,
            opts.require_16kb_align,
            opts.expect_macho_platform,
            &violations,
        );
        audited_bins += 1;

        if (!opts.skip_isa and is_x86_64_bin) {
            if (objdump_cached == null) objdump_cached = try sdk.resolveLlvmObjdumpExeAlloc();
            _ = try auditBinaryIsaStreaming(allocator, io, objdump_cached.?, abs_bp, &violations);
            sdk_res.isa_checked += 1;
        }
    }

    // 3. Repository SPDX scan, runtime isolation check & optional SPDX 2.3 SBOM emit (`--repo` / `--out-sbom`)
    var sbom_files: std.ArrayListUnmanaged(u8) = .empty;
    defer sbom_files.deinit(allocator);
    if (opts.repo_dir) |rd| {
        const abs_rd = try ju.resolvePathAlloc(allocator, io, rd);
        defer allocator.free(abs_rd);
        const scan_roots = [_][]const u8{ "compiler", "runtime", "tooling", "include", "eng" };
        for (scan_roots) |root_name| {
            const sub = try std.fs.path.join(allocator, &.{ abs_rd, root_name });
            defer allocator.free(sub);
            if (!ju.dirExists(io, sub)) continue;
            var dir = std.Io.Dir.cwd().openDir(io, sub, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var walker = try dir.walk(allocator);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (std.mem.indexOf(u8, entry.path, "node_modules") != null or
                    std.mem.indexOf(u8, entry.path, ".zig-cache") != null or
                    std.mem.indexOf(u8, entry.path, "zig-out") != null) continue;
                const is_src = std.mem.endsWith(u8, entry.basename, ".zig") or
                    std.mem.endsWith(u8, entry.basename, ".h") or
                    std.mem.endsWith(u8, entry.basename, ".cpp") or
                    std.mem.endsWith(u8, entry.basename, ".hpp") or
                    std.mem.endsWith(u8, entry.basename, ".mjs");
                if (!is_src) continue;

                const full = try std.fs.path.join(allocator, &.{ sub, entry.path });
                defer allocator.free(full);
                const bytes = ju.readFileAlloc(allocator, io, full, 8 * 1024 * 1024) catch continue;
                defer allocator.free(bytes);
                spdx_checked += 1;

                const head = bytes[0..@min(bytes.len, 256)];
                const spdx_id = extractSpdxLicense(head);
                if (spdx_id == null) {
                    spdx_missing += 1;
                    try violations.append(allocator, try std.fmt.allocPrint(allocator, "missing SPDX header: {s}/{s}", .{ root_name, entry.path }));
                }
                if (std.mem.eql(u8, root_name, "runtime") and std.mem.endsWith(u8, entry.basename, ".zig")) {
                    try checkRuntimeSourceIsolation(allocator, entry.path, bytes, &violations);
                }
                if (opts.out_sbom != null) {
                    const rel_posix = try ju.toPosixPathAlloc(allocator, entry.path);
                    defer allocator.free(rel_posix);
                    const full_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root_name, rel_posix });
                    defer allocator.free(full_rel);
                    const sha_hex = try ju.sha256HexAlloc(allocator, bytes);
                    defer allocator.free(sha_hex);
                    if (sbom_files.items.len > 0) try sbom_files.append(allocator, ',');
                    try sbom_files.appendSlice(allocator, "{\"fileName\":");
                    try ju.appendJsonString(&sbom_files, allocator, full_rel);
                    try sbom_files.print(
                        allocator,
                        ",\"SPDXID\":\"SPDXRef-File-{s}\",\"checksums\":[{{\"algorithm\":\"SHA256\",\"checksumValue\":\"{s}\"}}],\"licenseConcluded\":",
                        .{ sha_hex[0..12], sha_hex },
                    );
                    try ju.appendJsonString(&sbom_files, allocator, spdx_id orelse "NOASSERTION");
                    try sbom_files.append(allocator, '}');
                }
            }
        }
    }

    if (opts.out_sbom) |sbom_p| {
        const sbom_doc = try std.fmt.allocPrint(
            allocator,
            "{{\"spdxVersion\":\"SPDX-2.3\",\"dataLicense\":\"CC0-1.0\",\"SPDXID\":\"SPDXRef-DOCUMENT\",\"name\":\"tsfg-native-product-sdk\",\"documentNamespace\":\"https://tsfg.dev/spdx/tsfg-native-product-sdk-1.0.0\",\"creationInfo\":{{\"created\":\"2026-12-10T00:00:00Z\",\"creators\":[\"Tool: tsfgc-audit-1.0.0\"],\"licenseListVersion\":\"3.24\"}},\"packages\":[{{\"name\":\"tcfg\",\"SPDXID\":\"SPDXRef-Package-tcfg\",\"licenseConcluded\":\"MIT\"}},{{\"name\":\"typescript-fork\",\"SPDXID\":\"SPDXRef-Package-typescript\",\"licenseConcluded\":\"Apache-2.0\"}},{{\"name\":\"llvm-mlir-fork\",\"SPDXID\":\"SPDXRef-Package-llvm\",\"licenseConcluded\":\"Apache-2.0 WITH LLVM-exception\"}}],\"files\":[{s}]}}\n",
            .{sbom_files.items},
        );
        defer allocator.free(sbom_doc);
        const abs_sbom = try ju.resolvePathAlloc(allocator, io, sbom_p);
        defer allocator.free(abs_sbom);
        if (std.fs.path.dirname(abs_sbom)) |pdir| {
            if (pdir.len > 0) try std.Io.Dir.cwd().createDirPath(io, pdir);
        }
        try ju.writeFileBytes(io, abs_sbom, sbom_doc);
    }

    const ok = violations.items.len == 0;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"{s}\",\"ok\":{s},\"auditedBinaries\":{d},\"isaChecked\":{d},\"spdxChecked\":{d},\"spdxMissing\":{d},\"sdk\":{{\"packageKind\":",
        .{
            if (ok) "ok" else "fail",
            if (ok) "true" else "false",
            audited_bins,
            sdk_res.isa_checked,
            spdx_checked,
            spdx_missing,
        },
    );
    try ju.appendJsonString(&out, allocator, sdk_res.package_kind);
    try out.print(
        allocator,
        ",\"totalFiles\":{d},\"totalBytes\":{d},\"nodeBinaries\":{d},\"mjsScripts\":{d},\"missingNativeBins\":{d},\"missingDescriptors\":{d},\"runtimeBinaryViolations\":{d},\"aotToolchainFiles\":{d},\"aotToolchainBytes\":{d}}},\"violations\":[",
        .{
            sdk_res.total_files,
            sdk_res.total_bytes,
            sdk_res.node_binaries,
            sdk_res.mjs_scripts,
            sdk_res.missing_native_bins,
            sdk_res.missing_descriptors,
            sdk_res.runtime_binary_violations,
            sdk_res.aot_toolchain_files,
            sdk_res.aot_toolchain_bytes,
        },
    );
    for (violations.items, 0..) |v, i| {
        if (i > 0) try out.append(allocator, ',');
        try ju.appendJsonString(&out, allocator, v);
    }
    try out.appendSlice(allocator, "]}\n");
    try ju.writeStdout(io, out.items);
    return if (ok) 0 else 2;
}

test "ISA baseline classifier supports LLVM 22 and GNU objdump formats, strips comments, and checks AVX/EVEX" {
    const sample =
        "0000000140001000 <.text>:\n" ++
        "140001000: 55                          \tpushq\t%rbp\n" ++
        "    1000:\t48 89 e5             \tmovq\t%rsp, %rbp # ymm0 comment must be ignored\n" ++
        "140001003: 0f 00 e0                    \tverr\t%ax\n" ++
        "140001006: 0f 01 c1                    \tvmcall\n" ++
        "140001009: c3                          \tretq\n";
    const s_ok = auditDisassemblyBaselineV2(sample);
    try std.testing.expect(s_ok.isBaselineV2Ok());
    try std.testing.expectEqual(@as(usize, 5), s_ok.instruction_count);

    const avx_and_evex =
        "0000000000002000 <bad_avx>:\n" ++
        "    2000:\t62 f1 7c 48 58 c1    \tvaddps\t%zmm1, %zmm0, %zmm0 {%k1}\n" ++
        "    2006:\tc5 f8 77             \tvzeroupper\n";
    const s_bad = auditDisassemblyBaselineV2(avx_and_evex);
    try std.testing.expect(!s_bad.isBaselineV2Ok());
    try std.testing.expectEqual(@as(usize, 1), s_bad.evex_count);
    try std.testing.expectEqual(@as(usize, 1), s_bad.vex_count);
    try std.testing.expectEqual(@as(usize, 2), s_bad.avx_count);

    try std.testing.expect(isForbiddenRuntimeDep("tsfg_core_ir.dll"));
    try std.testing.expect(isForbiddenRuntimeDep("tsfg-frontend.exe"));
    try std.testing.expect(isForbiddenRuntimeDep("libgo.so.21"));
    try std.testing.expect(isForbiddenElfDep("KERNEL32.dll"));
    try std.testing.expect(isForbiddenElfDep("ucrtbase.dll"));
    try std.testing.expect(isForbiddenNodeArtifact("tsfgc.cmd", "bin/tsfgc.cmd"));
    try std.testing.expect(isForbiddenNodeArtifact("libnode.so.115", "lib/libnode.so.115"));
    try std.testing.expectEqualStrings("MIT", extractSpdxLicense("// SPDX-License-Identifier: MIT\n").?);
    try std.testing.expectEqualStrings("Apache-2.0", extractSpdxLicense("/* SPDX-License-Identifier: Apache-2.0 */\n").?);
}
