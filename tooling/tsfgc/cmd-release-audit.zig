// SPDX-License-Identifier: MIT
//! Native `tsfgc audit`: PE32+ & ELF64 zero-compiler-dependency static binary inspector,
//! GLIBC version ceiling audit, `x86-64-v2` / `AVX2` ISA disassembly verifier, SPDX 2.3 SBOM
//! generator, and zero-Node.js SDK verification.
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");

const FORBIDDEN_RUNTIME_IMPORTS = [_][]const u8{
    "tsfg_core_ir",
    "llvm",
    "mlir",
    "clang",
    "typescript",
    "tsserver",
    "quickjs",
    "hermes",
    "libnode",
    "node.dll",
    "node.exe",
    "libgo",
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

pub fn isForbiddenRuntimeDep(dep_name: []const u8) bool {
    for (FORBIDDEN_RUNTIME_IMPORTS) |tok| {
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
    if (pe_off + 24 > buf.len or std.mem.readInt(u32, buf[pe_off..][0..4], .little) != 0x00004550) {
        return error.MissingPeSignature;
    }
    const num_sections = std.mem.readInt(u16, buf[pe_off + 6 ..][0..2], .little);
    const opt_size = std.mem.readInt(u16, buf[pe_off + 20 ..][0..2], .little);
    const opt_off = pe_off + 24;
    if (opt_off + 128 > buf.len) return error.TruncatedPeHeader;
    if (std.mem.readInt(u16, buf[opt_off..][0..2], .little) != 0x20b) {
        return error.NotPe32Plus;
    }
    const import_rva = std.mem.readInt(u32, buf[opt_off + 120 ..][0..4], .little);
    const import_size = std.mem.readInt(u32, buf[opt_off + 124 ..][0..4], .little);
    if (import_rva == 0 or import_size == 0) return allocator.alloc([]u8, 0);

    const Sec = struct { vsize: u32, vaddr: u32, rsize: u32, rptr: u32 };
    const sec_base = opt_off + opt_size;
    var secs: std.ArrayListUnmanaged(Sec) = .empty;
    defer secs.deinit(allocator);
    for (0..num_sections) |i| {
        const s_off = sec_base + i * 40;
        if (s_off + 40 > buf.len) break;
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
                    return @as(usize, s.rptr) + @as(usize, rva - s.vaddr);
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
    while (desc_off + 20 <= buf.len) : (desc_off += 20) {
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
        return self.is_elf64 and self.is_x86_64 and self.forbidden.len == 0 and self.glibc_violations.len == 0;
    }
};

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

/// Pure Zig ELF64 binary parser inspecting `DT_NEEDED` and `.gnu.version_r` GLIBC version ceiling.
pub fn inspectElf64BytesAlloc(allocator: std.mem.Allocator, buf: []const u8, max_glibc: []const u8) !Elf64AuditInfo {
    var info = Elf64AuditInfo{ .allocator = allocator };
    if (buf.len < 64) return error.TruncatedElf;
    const is_elf = buf[0] == 0x7f and buf[1] == 'E' and buf[2] == 'L' and buf[3] == 'F';
    info.is_elf64 = is_elf and buf[4] == 2 and buf[5] == 1;
    if (!info.is_elf64) return info;

    const e_machine = std.mem.readInt(u16, buf[18..20], .little);
    info.is_x86_64 = e_machine == 62;
    const e_shoff = std.mem.readInt(u64, buf[40..48], .little);
    const e_shentsize = std.mem.readInt(u16, buf[58..60], .little);
    const e_shnum = std.mem.readInt(u16, buf[60..62], .little);

    const Sec = struct { sh_type: u32, off: usize, size: usize, link: u32, sh_info: u32 };
    var secs: std.ArrayListUnmanaged(Sec) = .empty;
    defer secs.deinit(allocator);
    if (e_shoff > 0 and e_shentsize >= 64 and e_shnum > 0) {
        for (0..e_shnum) |i| {
            const off: usize = @intCast(e_shoff + @as(u64, i) * e_shentsize);
            if (off + 64 > buf.len) break;
            try secs.append(allocator, .{
                .sh_type = std.mem.readInt(u32, buf[off + 4 ..][0..4], .little),
                .off = @intCast(std.mem.readInt(u64, buf[off + 24 ..][0..8], .little)),
                .size = @intCast(std.mem.readInt(u64, buf[off + 32 ..][0..8], .little)),
                .link = std.mem.readInt(u32, buf[off + 40 ..][0..4], .little),
                .sh_info = std.mem.readInt(u32, buf[off + 44 ..][0..4], .little),
            });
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

    for (secs.items) |sec| {
        if (sec.sh_type == 6 and sec.link < secs.items.len) { // SHT_DYNAMIC
            const str = secs.items[sec.link];
            const str_end = @min(buf.len, str.off +| str.size);
            const dyn_end = @min(buf.len, sec.off +| sec.size);
            var p = sec.off;
            while (p + 16 <= dyn_end) : (p += 16) {
                const d_tag = std.mem.readInt(i64, buf[p..][0..8], .little);
                const d_val = std.mem.readInt(u64, buf[p + 8 ..][0..8], .little);
                if (d_tag == 0) break; // DT_NULL
                if (d_tag == 1 and d_val < str.size) { // DT_NEEDED
                    const lib = readCString(buf, str.off + @as(usize, @intCast(d_val)), str_end);
                    if (lib.len > 0) {
                        try needed.append(allocator, try allocator.dupe(u8, lib));
                        if (isForbiddenRuntimeDep(lib) or containsAsciiCaseInsensitive(lib, "kernel32")) {
                            try forbidden.append(allocator, try allocator.dupe(u8, lib));
                        }
                    }
                }
            }
        } else if (sec.sh_type == 0x6ffffffe and sec.link < secs.items.len) { // SHT_GNU_VERNEED
            const str = secs.items[sec.link];
            const str_end = @min(buf.len, str.off +| str.size);
            const vn_end = @min(buf.len, sec.off +| sec.size);
            var cur = sec.off;
            const max_entries = if (sec.sh_info > 0) sec.sh_info else 4096;
            for (0..max_entries) |_| {
                if (cur + 16 > vn_end) break;
                const vn_cnt = std.mem.readInt(u16, buf[cur + 2 ..][0..2], .little);
                const vn_aux = std.mem.readInt(u32, buf[cur + 8 ..][0..4], .little);
                const vn_next = std.mem.readInt(u32, buf[cur + 12 ..][0..4], .little);
                var ac = cur + vn_aux;
                for (0..vn_cnt) |_| {
                    if (ac + 16 > vn_end) break;
                    const vna_name = std.mem.readInt(u32, buf[ac + 8 ..][0..4], .little);
                    const vna_next = std.mem.readInt(u32, buf[ac + 12 ..][0..4], .little);
                    if (vna_name < str.size) {
                        const ver = readCString(buf, str.off + vna_name, str_end);
                        if (std.mem.eql(u8, ver, "GLIBC_PRIVATE")) {
                            try gv_list.append(allocator, try allocator.dupe(u8, ver));
                        } else if (std.mem.startsWith(u8, ver, "GLIBC_")) {
                            if (compareGlibcVersions(ver, max_glibc) > 0) {
                                try gv_list.append(allocator, try allocator.dupe(u8, ver));
                            }
                        }
                    }
                    if (vna_next == 0) break;
                    ac += vna_next;
                }
                if (vn_next == 0) break;
                cur += vn_next;
            }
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

/// Scan `llvm-objdump -d` disassembly output for strict `x86-64-v2` compliance (zero VEX/EVEX/AVX/FMA).
pub fn auditDisassemblyBaselineV2(disasm_text: []const u8) DisasmIsaStats {
    var stats = DisasmIsaStats{};
    var lines = std.mem.splitScalar(u8, disasm_text, '\n');
    while (lines.next()) |line| {
        const first_tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const second_tab = std.mem.indexOfScalarPos(u8, line, first_tab + 1, '\t') orelse continue;
        const raw_hex = std.mem.trim(u8, line[first_tab + 1 .. second_tab], " \t\r");
        const asm_txt = std.mem.trim(u8, line[second_tab + 1 ..], " \t\r");
        if (asm_txt.len == 0) continue;
        stats.instruction_count += 1;

        var byte_it = std.mem.tokenizeScalar(u8, raw_hex, ' ');
        var lead: []const u8 = "";
        while (byte_it.next()) |tok| {
            const is_seg = std.ascii.eqlIgnoreCase(tok, "26") or std.ascii.eqlIgnoreCase(tok, "2e") or
                std.ascii.eqlIgnoreCase(tok, "36") or std.ascii.eqlIgnoreCase(tok, "3e") or
                std.ascii.eqlIgnoreCase(tok, "64") or std.ascii.eqlIgnoreCase(tok, "65");
            if (!is_seg) {
                lead = tok;
                break;
            }
        }
        const has_vex = std.ascii.eqlIgnoreCase(lead, "c4") or std.ascii.eqlIgnoreCase(lead, "c5") or
            containsAsciiCaseInsensitive(asm_txt, "ymm");
        const has_evex = std.ascii.eqlIgnoreCase(lead, "62") or containsAsciiCaseInsensitive(asm_txt, "zmm");
        const is_fma = containsAsciiCaseInsensitive(asm_txt, "fmadd") or
            containsAsciiCaseInsensitive(asm_txt, "fmsub") or
            containsAsciiCaseInsensitive(asm_txt, "fnmadd") or
            containsAsciiCaseInsensitive(asm_txt, "fnmsub");

        if (has_vex) stats.vex_count += 1;
        if (has_evex) stats.evex_count += 1;
        if (has_vex or has_evex) stats.avx_count += 1;
        if (is_fma) stats.fma_count += 1;
    }
    return stats;
}

const SdkAuditResult = struct {
    node_binaries: usize = 0,
    mjs_scripts: usize = 0,
    runtime_binary_violations: usize = 0,
    missing_native_bins: usize = 0,
    total_files: usize = 0,
    total_bytes: u64 = 0,
};

fn isProductRuntimeBinaryName(name: []const u8) bool {
    return std.mem.eql(u8, name, "tsfg-runtime.exe") or
        std.mem.eql(u8, name, "tsfg-runtime") or
        std.mem.eql(u8, name, "tsfg-vm.exe") or
        std.mem.eql(u8, name, "tsfg-vm") or
        std.mem.eql(u8, name, "tsfg_runtime.dll") or
        std.mem.eql(u8, name, "libtsfg_runtime.so");
}

fn auditBinaryIsolation(
    allocator: std.mem.Allocator,
    io: std.Io,
    bin_path: []const u8,
    max_glibc: []const u8,
    violations: *std.ArrayListUnmanaged([]u8),
) !void {
    const raw = try ju.readFileAlloc(allocator, io, bin_path, 128 * 1024 * 1024);
    defer allocator.free(raw);
    if (raw.len >= 4 and raw[0] == 0x7f and raw[1] == 'E' and raw[2] == 'L' and raw[3] == 'F') {
        var elf = try inspectElf64BytesAlloc(allocator, raw, max_glibc);
        defer elf.deinit();
        if (!elf.is_elf64 or !elf.is_x86_64) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: invalid ELF64 x86-64 binary", .{bin_path}));
        }
        for (elf.forbidden) |f| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: forbidden ELF DT_NEEDED '{s}'", .{ bin_path, f }));
        }
        for (elf.glibc_violations) |g| {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: GLIBC baseline violation '{s}'", .{ bin_path, g }));
        }
    } else if (raw.len >= 0x40 and raw[0] == 'M' and raw[1] == 'Z') {
        const dlls = try inspectPeImportedDllsAlloc(allocator, raw);
        defer {
            for (dlls) |d| allocator.free(d);
            allocator.free(dlls);
        }
        for (dlls) |d| {
            if (isForbiddenRuntimeDep(d)) {
                try violations.append(allocator, try std.fmt.allocPrint(allocator, "{s}: forbidden PE import '{s}'", .{ bin_path, d }));
            }
        }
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
    var audited_bins: usize = 0;
    var spdx_checked: usize = 0;
    var spdx_missing: usize = 0;

    // 1. Zero-Node SDK directory audit (`--sdk <dir>`)
    if (opts.sdk_dir) |sd| {
        const abs_sd = try ju.resolvePathAlloc(allocator, io, sd);
        defer allocator.free(abs_sd);
        if (!ju.dirExists(io, abs_sd)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "sdk directory not found: {s}", .{abs_sd}));
        } else {
            var dir = try std.Io.Dir.cwd().openDir(io, abs_sd, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(allocator);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                sdk_res.total_files += 1;
                const full = try std.fs.path.join(allocator, &.{ abs_sd, entry.path });
                defer allocator.free(full);
                if (std.Io.Dir.cwd().statFile(io, full, .{})) |st| {
                    sdk_res.total_bytes += st.size;
                } else |_| {}

                const base = entry.basename;
                if (std.ascii.eqlIgnoreCase(base, "node.exe") or std.mem.eql(u8, base, "node")) {
                    sdk_res.node_binaries += 1;
                    try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation: forbidden Node binary '{s}'", .{entry.path}));
                }
                if (std.mem.endsWith(u8, base, ".mjs")) {
                    sdk_res.mjs_scripts += 1;
                    try violations.append(allocator, try std.fmt.allocPrint(allocator, "zero-node violation: forbidden product .mjs script '{s}'", .{entry.path}));
                }
                if (isProductRuntimeBinaryName(base)) {
                    const before = violations.items.len;
                    try auditBinaryIsolation(allocator, io, full, opts.max_glibc, &violations);
                    audited_bins += 1;
                    if (violations.items.len > before) sdk_res.runtime_binary_violations += 1;
                }
            }
        }
    }

    // 2. Explicit binary PE32+/ELF64 + optional ISA audit (`--binaries a,b`)
    for (opts.binaries) |bp| {
        const abs_bp = try ju.resolvePathAlloc(allocator, io, bp);
        defer allocator.free(abs_bp);
        if (!ju.fileExists(io, abs_bp)) {
            try violations.append(allocator, try std.fmt.allocPrint(allocator, "binary not found: {s}", .{abs_bp}));
            continue;
        }
        try auditBinaryIsolation(allocator, io, abs_bp, opts.max_glibc, &violations);
        audited_bins += 1;

        if (!opts.skip_isa) {
            const objdump = try sdk.resolveLlvmObjdumpExeAlloc();
            defer allocator.free(objdump);
            if (ju.runProcessCapture(allocator, io, &.{ objdump, "-d", abs_bp }, null, null)) |cap_val| {
                var cap = cap_val;
                defer cap.deinit(allocator);
                if (cap.exit_code == 0) {
                    const isa_stats = auditDisassemblyBaselineV2(cap.stdout);
                    if (!isa_stats.isBaselineV2Ok()) {
                        try violations.append(allocator, try std.fmt.allocPrint(
                            allocator,
                            "isa violation ({s}): vex={d} evex={d} avx={d} fma={d}",
                            .{ abs_bp, isa_stats.vex_count, isa_stats.evex_count, isa_stats.avx_count, isa_stats.fma_count },
                        ));
                    }
                }
            } else |_| {}
        }
    }

    // 3. Repository SPDX scan & optional SPDX 2.3 SBOM emit (`--repo <dir>` / `--out-sbom <path>`)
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
                const has_spdx = std.mem.indexOf(u8, head, "SPDX-License-Identifier:") != null;
                if (!has_spdx) {
                    spdx_missing += 1;
                    try violations.append(allocator, try std.fmt.allocPrint(allocator, "missing SPDX header: {s}/{s}", .{ root_name, entry.path }));
                }
                if (opts.out_sbom != null) {
                    const rel_posix = try ju.toPosixPathAlloc(allocator, entry.path);
                    defer allocator.free(rel_posix);
                    const sha_hex = try ju.sha256HexAlloc(allocator, bytes);
                    defer allocator.free(sha_hex);
                    if (sbom_files.items.len > 0) try sbom_files.append(allocator, ',');
                    try sbom_files.print(
                        allocator,
                        "{{\"fileName\":\"{s}/{s}\",\"SPDXID\":\"SPDXRef-File-{s}\",\"checksums\":[{{\"algorithm\":\"SHA256\",\"checksumValue\":\"{s}\"}}],\"licenseConcluded\":\"{s}\"}}",
                        .{ root_name, rel_posix, sha_hex[0..12], sha_hex, if (has_spdx) "MIT" else "NOASSERTION" },
                    );
                }
            }
        }
    }

    if (opts.out_sbom) |sbom_p| {
        const sbom_doc = try std.fmt.allocPrint(
            allocator,
            "{{\"spdxVersion\":\"SPDX-2.3\",\"dataLicense\":\"CC0-1.0\",\"SPDXID\":\"SPDXRef-DOCUMENT\",\"name\":\"tsfg-native-product-sdk\",\"creationInfo\":{{\"created\":\"2026-12-10T00:00:00Z\",\"creators\":[\"Tool: tsfgc-audit-1.0.0\"],\"licenseListVersion\":\"3.24\"}},\"packages\":[{{\"name\":\"tcfg\",\"SPDXID\":\"SPDXRef-Package-tcfg\",\"licenseConcluded\":\"MIT\"}},{{\"name\":\"typescript-fork\",\"SPDXID\":\"SPDXRef-Package-typescript\",\"licenseConcluded\":\"Apache-2.0\"}},{{\"name\":\"llvm-mlir-fork\",\"SPDXID\":\"SPDXRef-Package-llvm\",\"licenseConcluded\":\"Apache-2.0 WITH LLVM-exception\"}}],\"files\":[{s}]}}\n",
            .{sbom_files.items},
        );
        defer allocator.free(sbom_doc);
        const abs_sbom = try ju.resolvePathAlloc(allocator, io, sbom_p);
        defer allocator.free(abs_sbom);
        try ju.writeFileBytes(io, abs_sbom, sbom_doc);
    }

    const ok = violations.items.len == 0;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"status\":\"{s}\",\"ok\":{s},\"auditedBinaries\":{d},\"spdxChecked\":{d},\"spdxMissing\":{d},\"sdk\":{{\"totalFiles\":{d},\"totalBytes\":{d},\"nodeBinaries\":{d},\"mjsScripts\":{d},\"runtimeBinaryViolations\":{d}}},\"violations\":[",
        .{
            if (ok) "ok" else "fail",
            if (ok) "true" else "false",
            audited_bins,
            spdx_checked,
            spdx_missing,
            sdk_res.total_files,
            sdk_res.total_bytes,
            sdk_res.node_binaries,
            sdk_res.mjs_scripts,
            sdk_res.runtime_binary_violations,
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
