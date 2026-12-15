// SPDX-License-Identifier: MIT
//! Phase 6 S12 CLI Commands for Signed Production Live-Patch Archives (`.tpak`):
//!   - `tsfgc keygen [--out-priv <ed25519.key>] [--out-pub <ed25519.pub>] [--seed <64-hex>] [--json]`
//!   - `tsfgc pack-patch <mod.tbc>... [--input <mod.tbc>...] --signing-key <ed25519.key>
//!        [--epoch <N>] [--base-hash <hex|sha256:...>] [--base-tmeta <file.tmeta>]
//!        [--tmeta <patch.tmeta>] [--platform <pc|android|ios|console|all>]
//!        [--native <patch.so|dll>] [--module-name <name>] [--slot-map <fn:slot[:fid],...>]
//!        -o <out.tpak> [--json]`
//!   - `tsfgc verify-patch <patch.tpak> --public-key <ed25519.pub|64-hex>
//!        [--base-hash <hex|sha256:...>] [--base-tmeta <file.tmeta>] [--min-epoch <N>]
//!        [--no-verify-bytecode] [--json]`
//! Also accepts `tsfgc tpak <keygen|pack|verify> ...` aliases.
const std = @import("std");
const rt = @import("tsfg_runtime");
const ju = @import("json-util.zig");

const bc = rt.bytecode;
const tpak = rt.hot_reload.tpak_loader;
const Ed25519 = tpak.Ed25519;

pub const TPAK_HELP_TEXT =
    "Usage:\n" ++
    "  tsfgc keygen [--out-priv <ed25519.key>] [--out-pub <ed25519.pub>] [--seed <64-hex>] [--json]\n" ++
    "  tsfgc pack-patch [<mod.tbc> ...] [--input <mod.tbc>] --signing-key <ed25519.key> [--epoch N] [--base-hash <hex|sha256:...>] [--base-tmeta <shipped.tmeta>] [--tmeta <patch.tmeta>] [--platform pc|android|ios|console|all] [--native <patch.so|dll>] [--module-name <name>] [--slot-map fn:slot[:fid],...] -o <out.tpak> [--json]\n" ++
    "  tsfgc verify-patch <patch.tpak> --public-key <ed25519.pub|64-hex> [--base-hash <hex|sha256:...>] [--base-tmeta <shipped.tmeta>] [--min-epoch N] [--no-verify-bytecode] [--json]\n";

pub const TpakCliOpts = struct {
    subcmd: []const u8,
    raw_args: []const []const u8,
};

pub const SlotMapSpec = struct {
    module_name: ?[]const u8 = null,
    fn_name: []const u8,
    slot_id: u32,
    function_id: u32,
};

pub fn parseHex32(raw_in: []const u8) !([32]u8) {
    var s = std.mem.trim(u8, raw_in, " \t\r\n");
    if (std.mem.startsWith(u8, s, "sha256:")) s = s[7..];
    if (std.mem.startsWith(u8, s, "hex:")) s = s[4..];
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) s = s[2..];
    if (s.len != 64) return error.InvalidHexLength;
    var out: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, s);
    return out;
}

pub fn loadKeyPairFromBytes(raw: []const u8) !Ed25519.KeyPair {
    if (raw.len == 64) {
        const sk = try Ed25519.SecretKey.fromBytes(raw[0..64].*);
        return Ed25519.KeyPair.fromSecretKey(sk);
    }
    if (raw.len == 32) {
        return Ed25519.KeyPair.generateDeterministic(raw[0..32].*);
    }
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "hex:")) trimmed = trimmed[4..];
    if (trimmed.len == 128) {
        var sk_bytes: [64]u8 = undefined;
        _ = try std.fmt.hexToBytes(&sk_bytes, trimmed);
        const sk = try Ed25519.SecretKey.fromBytes(sk_bytes);
        return Ed25519.KeyPair.fromSecretKey(sk);
    }
    if (trimmed.len == 64) {
        var seed: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&seed, trimmed);
        return Ed25519.KeyPair.generateDeterministic(seed);
    }
    return error.InvalidKeyFormat;
}

pub fn loadPublicKeyFromSpec(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) ![32]u8 {
    // Allow inline 64-char hex public key directly on CLI or file path containing raw 32B / 64-hex text
    if (parseHex32(spec)) |pk| {
        _ = try tpak.validatePublicKeyBytes(pk);
        return pk;
    } else |_| {}
    const bytes = try ju.readFileAlloc(allocator, io, spec, 4096);
    defer allocator.free(bytes);
    if (bytes.len == 32) {
        const pk: [32]u8 = bytes[0..32].*;
        _ = try tpak.validatePublicKeyBytes(pk);
        return pk;
    }
    const pk = try parseHex32(bytes);
    _ = try tpak.validatePublicKeyBytes(pk);
    return pk;
}

fn parsePlatformFlags(raw: []const u8) !u16 {
    if (std.mem.eql(u8, raw, "all") or std.mem.eql(u8, raw, "wx-safe")) return 0;
    if (std.mem.eql(u8, raw, "pc") or std.mem.eql(u8, raw, "windows") or std.mem.eql(u8, raw, "linux") or std.mem.eql(u8, raw, "macos")) {
        return tpak.TPAK_PLATFORM_PC;
    }
    if (std.mem.eql(u8, raw, "android")) return tpak.TPAK_PLATFORM_ANDROID;
    if (std.mem.eql(u8, raw, "ios")) return tpak.TPAK_PLATFORM_IOS;
    if (std.mem.eql(u8, raw, "console") or std.mem.eql(u8, raw, "switch") or std.mem.eql(u8, raw, "ps5") or std.mem.eql(u8, raw, "xbox")) {
        return tpak.TPAK_PLATFORM_CONSOLE;
    }
    return error.InvalidPlatform;
}

fn parseSlotMapEntries(allocator: std.mem.Allocator, raw: []const u8, out: *std.ArrayListUnmanaged(SlotMapSpec)) !void {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |tok_raw| {
        const tok = std.mem.trim(u8, tok_raw, " \t");
        if (tok.len == 0) continue;
        var mod_opt: ?[]const u8 = null;
        var rest = tok;
        if (std.mem.indexOf(u8, tok, "::")) |sep| {
            const m = tok[0..sep];
            if (m.len == 0) return error.InvalidSlotMap;
            mod_opt = m;
            rest = tok[sep + 2 ..];
        }
        var parts = std.mem.splitScalar(u8, rest, ':');
        const fname = parts.next() orelse return error.InvalidSlotMap;
        const slot_s = parts.next() orelse return error.InvalidSlotMap;
        const fid_s = parts.next();
        if (fname.len == 0) return error.InvalidSlotMap;
        const slot_id = try std.fmt.parseInt(u32, slot_s, 10);
        const fid = if (fid_s) |fs| try std.fmt.parseInt(u32, fs, 10) else slot_id;
        try out.append(allocator, .{ .module_name = mod_opt, .fn_name = fname, .slot_id = slot_id, .function_id = fid });
    }
}

fn writePrivateKeyFile(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    const perm: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
        std.Io.File.Permissions.fromMode(0o600)
    else
        .default_file;
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .permissions = perm });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    if (@hasDecl(std.Io.File.Permissions, "fromMode")) {
        file.setPermissions(io, perm) catch {};
    }
}

fn isSlotIdReserved(entries_slice: []const tpak.TpakBuildEntry, slot_maps_slice: []const SlotMapSpec, mod_name: []const u8, id: u32) bool {
    for (slot_maps_slice) |sm| {
        if (sm.module_name != null and !std.mem.eql(u8, sm.module_name.?, mod_name)) continue;
        if (sm.slot_id == id or sm.function_id == id) return true;
    }
    for (entries_slice) |e| {
        if (!std.mem.eql(u8, e.module_name, mod_name)) continue;
        if (e.slot_id == id or e.function_id == id) return true;
    }
    return false;
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
}

pub const OutputSink = struct {
    io: std.Io,
    stdout_capture: ?*std.ArrayListUnmanaged(u8) = null,
    stderr_capture: ?*std.ArrayListUnmanaged(u8) = null,

    fn writeOut(self: OutputSink, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (self.stdout_capture) |buf| {
            try buf.appendSlice(allocator, bytes);
        } else {
            try ju.writeStdout(self.io, bytes);
        }
    }

    fn writeErr(self: OutputSink, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (self.stderr_capture) |buf| {
            try buf.appendSlice(allocator, bytes);
        } else {
            try ju.writeStderr(self.io, bytes);
        }
    }
};

fn writeJsonErr(allocator: std.mem.Allocator, sink: OutputSink, cmd: []const u8, code: []const u8, detail: []const u8) !u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":false,\"command\":");
    try ju.appendJsonString(&out, allocator, cmd);
    try out.appendSlice(allocator, ",\"error\":");
    try ju.appendJsonString(&out, allocator, code);
    try out.appendSlice(allocator, ",\"detail\":");
    try ju.appendJsonString(&out, allocator, detail);
    try out.appendSlice(allocator, "}\n");
    try sink.writeErr(allocator, out.items);
    return 2;
}

/// Master dispatcher for `keygen`, `pack-patch`, `verify-patch`, and `tpak <keygen|pack|verify>`.
pub fn runTpakCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    subcmd: []const u8,
    raw_args: []const []const u8,
) !u8 {
    return runTpakCommandSink(allocator, .{ .io = io }, subcmd, raw_args);
}

pub fn runTpakCommandSink(
    allocator: std.mem.Allocator,
    sink: OutputSink,
    subcmd: []const u8,
    raw_args: []const []const u8,
) !u8 {
    if (std.mem.eql(u8, subcmd, "tpak")) {
        if (raw_args.len == 0 or isHelp(raw_args[0])) {
            try sink.writeOut(allocator, TPAK_HELP_TEXT);
            return 0;
        }
        const act = raw_args[0];
        const rest = raw_args[1..];
        if (std.mem.eql(u8, act, "keygen")) return runKeygenArgsSink(allocator, sink, rest);
        if (std.mem.eql(u8, act, "pack") or std.mem.eql(u8, act, "pack-patch")) return runPackPatchArgsSink(allocator, sink, rest);
        if (std.mem.eql(u8, act, "verify") or std.mem.eql(u8, act, "verify-patch")) return runVerifyPatchArgsSink(allocator, sink, rest);
        return writeJsonErr(allocator, sink, "tpak", "unknown-subcommand", act);
    }
    if (std.mem.eql(u8, subcmd, "keygen")) return runKeygenArgsSink(allocator, sink, raw_args);
    if (std.mem.eql(u8, subcmd, "pack-patch")) return runPackPatchArgsSink(allocator, sink, raw_args);
    if (std.mem.eql(u8, subcmd, "verify-patch")) return runVerifyPatchArgsSink(allocator, sink, raw_args);
    return writeJsonErr(allocator, sink, subcmd, "unknown-subcommand", subcmd);
}

pub fn runKeygenArgs(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    return runKeygenArgsSink(allocator, .{ .io = io }, argv);
}

pub fn runKeygenArgsSink(allocator: std.mem.Allocator, sink: OutputSink, argv: []const []const u8) !u8 {
    const io = sink.io;
    var out_priv: ?[]const u8 = null;
    var out_pub: ?[]const u8 = null;
    var seed_hex: ?[]const u8 = null;
    var json_out = true;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (isHelp(a)) {
            try sink.writeOut(allocator, TPAK_HELP_TEXT);
            return 0;
        } else if (std.mem.eql(u8, a, "--out-priv") or std.mem.eql(u8, a, "--priv") or std.mem.eql(u8, a, "--signing-key")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "keygen", "missing-value", a);
            i += 1;
            out_priv = argv[i];
        } else if (std.mem.eql(u8, a, "--out-pub") or std.mem.eql(u8, a, "--pub") or std.mem.eql(u8, a, "--public-key")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "keygen", "missing-value", a);
            i += 1;
            out_pub = argv[i];
        } else if (std.mem.eql(u8, a, "--seed")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "keygen", "missing-value", a);
            i += 1;
            seed_hex = argv[i];
        } else if (std.mem.eql(u8, a, "--json")) {
            json_out = true;
        } else {
            return writeJsonErr(allocator, sink, "keygen", "unknown-option", a);
        }
    }

    const kp: Ed25519.KeyPair = if (seed_hex) |sh| blk: {
        const seed = parseHex32(sh) catch return writeJsonErr(allocator, sink, "keygen", "invalid-seed", sh);
        break :blk Ed25519.KeyPair.generateDeterministic(seed) catch return writeJsonErr(allocator, sink, "keygen", "weak-seed", sh);
    } else Ed25519.KeyPair.generate(io);

    const priv_hex = std.fmt.bytesToHex(kp.secret_key.toBytes(), .lower);
    const pub_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);

    if (out_priv) |pp| {
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{priv_hex});
        defer allocator.free(line);
        try writePrivateKeyFile(io, pp, line);
    }
    if (out_pub) |pubp| {
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{pub_hex});
        defer allocator.free(line);
        try ju.writeFileBytes(io, pubp, line);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    if (json_out) {
        try out.print(allocator, "{{\"ok\":true,\"command\":\"keygen\",\"publicKeyHex\":\"{s}\"", .{pub_hex});
        if (out_priv) |pp| {
            try out.appendSlice(allocator, ",\"privateKeyPath\":");
            try ju.appendJsonPath(&out, allocator, pp);
        }
        if (out_pub) |pubp| {
            try out.appendSlice(allocator, ",\"publicKeyPath\":");
            try ju.appendJsonPath(&out, allocator, pubp);
        }
        try out.appendSlice(allocator, "}\n");
    }
    try sink.writeOut(allocator, out.items);
    return 0;
}

pub fn runPackPatchArgs(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    return runPackPatchArgsSink(allocator, .{ .io = io }, argv);
}

pub fn runPackPatchArgsSink(allocator: std.mem.Allocator, sink: OutputSink, argv: []const []const u8) !u8 {
    const io = sink.io;
    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer input_files.deinit(allocator);
    var slot_maps: std.ArrayListUnmanaged(SlotMapSpec) = .empty;
    defer slot_maps.deinit(allocator);

    var signing_key_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var epoch: u64 = 1;
    var base_hash_raw: ?[]const u8 = null;
    var base_tmeta_path: ?[]const u8 = null;
    var tmeta_path: ?[]const u8 = null;
    var native_path: ?[]const u8 = null;
    var module_name_override: ?[]const u8 = null;
    var platform_flags: u16 = 0;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (isHelp(a)) {
            try sink.writeOut(allocator, TPAK_HELP_TEXT);
            return 0;
        } else if (std.mem.eql(u8, a, "--input") or std.mem.eql(u8, a, "--tbc")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            try input_files.append(allocator, argv[i]);
        } else if (std.mem.eql(u8, a, "--signing-key") or std.mem.eql(u8, a, "--key") or std.mem.eql(u8, a, "--priv")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            signing_key_path = argv[i];
        } else if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--out")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            out_path = argv[i];
        } else if (std.mem.eql(u8, a, "--epoch") or std.mem.eql(u8, a, "--patch-seq")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            epoch = std.fmt.parseInt(u64, argv[i], 10) catch return writeJsonErr(allocator, sink, "pack-patch", "invalid-epoch", argv[i]);
        } else if (std.mem.eql(u8, a, "--base-hash")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            base_hash_raw = argv[i];
        } else if (std.mem.eql(u8, a, "--base-tmeta")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            base_tmeta_path = argv[i];
        } else if (std.mem.eql(u8, a, "--tmeta")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            tmeta_path = argv[i];
        } else if (std.mem.eql(u8, a, "--native")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            native_path = argv[i];
        } else if (std.mem.eql(u8, a, "--platform")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            platform_flags |= parsePlatformFlags(argv[i]) catch return writeJsonErr(allocator, sink, "pack-patch", "invalid-platform", argv[i]);
        } else if (std.mem.eql(u8, a, "--module-name")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            module_name_override = argv[i];
        } else if (std.mem.eql(u8, a, "--slot-map")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "pack-patch", "missing-value", a);
            i += 1;
            parseSlotMapEntries(allocator, argv[i], &slot_maps) catch return writeJsonErr(allocator, sink, "pack-patch", "invalid-slot-map", argv[i]);
        } else if (std.mem.eql(u8, a, "--json")) {
            // default JSON output
        } else if (!std.mem.startsWith(u8, a, "-")) {
            try input_files.append(allocator, a);
        } else {
            return writeJsonErr(allocator, sink, "pack-patch", "unknown-option", a);
        }
    }

    if (input_files.items.len == 0) return writeJsonErr(allocator, sink, "pack-patch", "missing-input", "at least one .tbc input is required");
    const key_file = signing_key_path orelse return writeJsonErr(allocator, sink, "pack-patch", "missing-signing-key", "--signing-key is required");
    const dst_path = out_path orelse return writeJsonErr(allocator, sink, "pack-patch", "missing-out", "-o / --out is required");

    const key_raw = ju.readFileAlloc(allocator, io, key_file, 4096) catch return writeJsonErr(allocator, sink, "pack-patch", "key-read-failed", key_file);
    defer allocator.free(key_raw);
    const kp = loadKeyPairFromBytes(key_raw) catch return writeJsonErr(allocator, sink, "pack-patch", "invalid-signing-key", key_file);

    var base_hash: [32]u8 = [_]u8{0} ** 32;
    if (base_hash_raw) |bhr| {
        base_hash = parseHex32(bhr) catch return writeJsonErr(allocator, sink, "pack-patch", "invalid-base-hash", bhr);
    } else if (base_tmeta_path) |btp| {
        const bt_bytes = ju.readFileAlloc(allocator, io, btp, 4 * 1024 * 1024) catch return writeJsonErr(allocator, sink, "pack-patch", "base-tmeta-read-failed", btp);
        defer allocator.free(bt_bytes);
        base_hash = tpak.computeSha256(bt_bytes);
    }

    const tmeta_bytes: []u8 = if (tmeta_path) |tp|
        (ju.readFileAlloc(allocator, io, tp, 4 * 1024 * 1024) catch return writeJsonErr(allocator, sink, "pack-patch", "tmeta-read-failed", tp))
    else
        &.{};
    defer if (tmeta_bytes.len > 0) allocator.free(tmeta_bytes);

    const native_bytes: []u8 = if (native_path) |np|
        (ju.readFileAlloc(allocator, io, np, 8 * 1024 * 1024) catch return writeJsonErr(allocator, sink, "pack-patch", "native-read-failed", np))
    else
        &.{};
    defer if (native_bytes.len > 0) allocator.free(native_bytes);

    // Load & statically verify every input `.tbc` module before packing!
    var loaded_tbc: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (loaded_tbc.items) |b| allocator.free(b);
        loaded_tbc.deinit(allocator);
    }
    var verified_mods: std.ArrayListUnmanaged(bc.VerifiedModule) = .empty;
    defer {
        for (verified_mods.items) |*vm_m| vm_m.deinit();
        verified_mods.deinit(allocator);
    }
    var entries: std.ArrayListUnmanaged(tpak.TpakBuildEntry) = .empty;
    defer entries.deinit(allocator);

    for (input_files.items) |raw_in_spec| {
        var explicit_mod_name: ?[]const u8 = null;
        var in_path: []const u8 = raw_in_spec;
        if (!ju.fileExists(io, raw_in_spec)) {
            if (std.mem.indexOfScalar(u8, raw_in_spec, '=')) |eq_idx| {
                if (eq_idx > 0 and eq_idx + 1 < raw_in_spec.len) {
                    explicit_mod_name = raw_in_spec[0..eq_idx];
                    in_path = raw_in_spec[eq_idx + 1 ..];
                }
            }
        }
        const raw_bc = ju.readFileAlloc(allocator, io, in_path, bc.MAX_BYTES) catch return writeJsonErr(allocator, sink, "pack-patch", "tbc-read-failed", in_path);
        loaded_tbc.append(allocator, raw_bc) catch |err| {
            allocator.free(raw_bc);
            return err;
        };

        var vmod = bc.verifyAndPredecode(allocator, raw_bc, null) catch return writeJsonErr(allocator, sink, "pack-patch", "tbc-verify-failed", in_path);
        verified_mods.append(allocator, vmod) catch |err| {
            vmod.deinit();
            return err;
        };
        const mod_ptr = &verified_mods.items[verified_mods.items.len - 1];
        const mod_name = explicit_mod_name orelse module_name_override orelse std.fs.path.basename(in_path);

        var next_auto_slot: u32 = 0;
        for (mod_ptr.functions, 0..) |f, fi| {
            if (!f.is_exported) continue;
            const fname = if (f.name.len > 0) f.name else "entry";
            var slot_id: u32 = 0;
            var fid: u32 = 0;
            var matched_explicit = false;
            for (slot_maps.items) |sm| {
                if (sm.module_name != null and std.mem.eql(u8, sm.module_name.?, mod_name) and std.mem.eql(u8, sm.fn_name, fname)) {
                    slot_id = sm.slot_id;
                    fid = sm.function_id;
                    matched_explicit = true;
                    break;
                }
            }
            if (!matched_explicit) {
                for (slot_maps.items) |sm| {
                    if (sm.module_name == null and std.mem.eql(u8, sm.fn_name, fname)) {
                        slot_id = sm.slot_id;
                        fid = sm.function_id;
                        matched_explicit = true;
                        break;
                    }
                }
            }
            if (!matched_explicit) {
                while (isSlotIdReserved(entries.items, slot_maps.items, mod_name, next_auto_slot)) : (next_auto_slot += 1) {}
                slot_id = next_auto_slot;
                fid = next_auto_slot;
                next_auto_slot += 1;
            }
            try entries.append(allocator, .{
                .slot_id = slot_id,
                .function_id = fid,
                .patch_fn_idx = @intCast(fi),
                .param_count = f.param_count,
                .entry_flags = tpak.TPAK_ENTRY_FLAG_EXPORT | tpak.TPAK_ENTRY_FLAG_HAS_REDIRECT_SLOT,
                .sig_hash = tpak.sigHash64FromDigest(f.sig_hash),
                .sig_sha256 = f.sig_hash,
                .module_name = mod_name,
                .fn_name = fname,
                .bytecode_bytes = raw_bc,
            });
        }
    }

    if (entries.items.len == 0) {
        return writeJsonErr(allocator, sink, "pack-patch", "no-exported-functions", "input .tbc modules contain zero exported functions");
    }

    const tpak_bytes = tpak.encodeTpakAlloc(allocator, .{
        .patch_epoch = epoch,
        .flags = platform_flags,
        .base_build_hash = base_hash,
        .entries = entries.items,
        .tmeta_json = tmeta_bytes,
        .native_payload = native_bytes,
    }, kp) catch |err| {
        return writeJsonErr(allocator, sink, "pack-patch", @errorName(err), dst_path);
    };
    defer allocator.free(tpak_bytes);

    // Self-verify with `verifyStrict` BEFORE writing `dst_path` so failed builds never leave corrupt artifacts on disk.
    var check = tpak.verifyAndParseTpak(allocator, tpak_bytes, kp.public_key.toBytes(), base_hash, 0) catch |err| {
        return writeJsonErr(allocator, sink, "pack-patch", @errorName(err), dst_path);
    };
    defer check.deinit(allocator);

    try ju.writeFileBytes(io, dst_path, tpak_bytes);

    const content_hex = std.fmt.bytesToHex(check.content_sha256, .lower);
    const base_hex = std.fmt.bytesToHex(check.base_build_hash, .lower);
    const pub_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"ok\":true,\"command\":\"pack-patch\",\"formatVersion\":{d},\"patchEpoch\":{d},\"entryCount\":{d},\"moduleCount\":{d},\"totalBytes\":{d},\"baseBuildHash\":\"sha256:{s}\",\"contentSha256\":\"sha256:{s}\",\"publicKeyHex\":\"{s}\",\"outPath\":",
        .{
            check.header.format_version,
            check.header.patch_epoch,
            check.entries.len,
            check.module_count,
            tpak_bytes.len,
            base_hex,
            content_hex,
            pub_hex,
        },
    );
    try ju.appendJsonPath(&out, allocator, dst_path);
    try out.appendSlice(allocator, "}\n");
    try sink.writeOut(allocator, out.items);
    return 0;
}

pub fn runVerifyPatchArgs(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    return runVerifyPatchArgsSink(allocator, .{ .io = io }, argv);
}

pub fn runVerifyPatchArgsSink(allocator: std.mem.Allocator, sink: OutputSink, argv: []const []const u8) !u8 {
    const io = sink.io;
    var tpak_path: ?[]const u8 = null;
    var pubkey_spec: ?[]const u8 = null;
    var base_hash_raw: ?[]const u8 = null;
    var base_tmeta_path: ?[]const u8 = null;
    var min_epoch: u64 = 0;
    var verify_bc = true;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (isHelp(a)) {
            try sink.writeOut(allocator, TPAK_HELP_TEXT);
            return 0;
        } else if (std.mem.eql(u8, a, "--input")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "verify-patch", "missing-value", a);
            i += 1;
            tpak_path = argv[i];
        } else if (std.mem.eql(u8, a, "--public-key") or std.mem.eql(u8, a, "--pub") or std.mem.eql(u8, a, "--pubkey")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "verify-patch", "missing-value", a);
            i += 1;
            pubkey_spec = argv[i];
        } else if (std.mem.eql(u8, a, "--base-hash")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "verify-patch", "missing-value", a);
            i += 1;
            base_hash_raw = argv[i];
        } else if (std.mem.eql(u8, a, "--base-tmeta")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "verify-patch", "missing-value", a);
            i += 1;
            base_tmeta_path = argv[i];
        } else if (std.mem.eql(u8, a, "--min-epoch")) {
            if (i + 1 >= argv.len) return writeJsonErr(allocator, sink, "verify-patch", "missing-value", a);
            i += 1;
            min_epoch = std.fmt.parseInt(u64, argv[i], 10) catch return writeJsonErr(allocator, sink, "verify-patch", "invalid-min-epoch", argv[i]);
        } else if (std.mem.eql(u8, a, "--no-verify-bytecode")) {
            verify_bc = false;
        } else if (std.mem.eql(u8, a, "--verify-bytecode") or std.mem.eql(u8, a, "--json")) {
            // defaults enabled
        } else if (!std.mem.startsWith(u8, a, "-") and tpak_path == null) {
            tpak_path = a;
        } else {
            return writeJsonErr(allocator, sink, "verify-patch", "unknown-option", a);
        }
    }

    const in_file = tpak_path orelse return writeJsonErr(allocator, sink, "verify-patch", "missing-input", ".tpak file path is required");
    const pk_spec = pubkey_spec orelse return writeJsonErr(allocator, sink, "verify-patch", "missing-public-key", "--public-key is required");

    const pk = loadPublicKeyFromSpec(allocator, io, pk_spec) catch return writeJsonErr(allocator, sink, "verify-patch", "invalid-public-key", pk_spec);

    var expected_base: ?[32]u8 = null;
    if (base_hash_raw) |bhr| {
        expected_base = parseHex32(bhr) catch return writeJsonErr(allocator, sink, "verify-patch", "invalid-base-hash", bhr);
    } else if (base_tmeta_path) |btp| {
        const bt_bytes = ju.readFileAlloc(allocator, io, btp, 4 * 1024 * 1024) catch return writeJsonErr(allocator, sink, "verify-patch", "base-tmeta-read-failed", btp);
        defer allocator.free(bt_bytes);
        expected_base = tpak.computeSha256(bt_bytes);
    }

    const raw = ju.readFileAlloc(allocator, io, in_file, tpak.TPAK_MAX_SIZE) catch return writeJsonErr(allocator, sink, "verify-patch", "tpak-read-failed", in_file);
    defer allocator.free(raw);

    var parsed = tpak.verifyAndParseTpak(allocator, raw, pk, expected_base, min_epoch) catch |err| {
        return writeJsonErr(allocator, sink, "verify-patch", @errorName(err), in_file);
    };
    defer parsed.deinit(allocator);

    if (verify_bc) {
        for (parsed.entries) |ent| {
            const slice = parsed.bytecode_section[ent.bytecode_offset .. ent.bytecode_offset + ent.bytecode_len];
            var vmod = bc.verifyAndPredecode(allocator, slice, null) catch {
                return writeJsonErr(allocator, sink, "verify-patch", "BytecodeVerifyFailed", ent.fn_name);
            };
            defer vmod.deinit();
            if (ent.patch_fn_idx >= vmod.functions.len) {
                return writeJsonErr(allocator, sink, "verify-patch", "SlotBindingMismatch", ent.fn_name);
            }
            const vfn = &vmod.functions[ent.patch_fn_idx];
            if (vfn.param_count != ent.param_count or
                !std.mem.eql(u8, &vfn.sig_hash, &ent.sig_sha256) or
                ent.sig_hash != tpak.sigHash64FromDigest(ent.sig_sha256))
            {
                return writeJsonErr(allocator, sink, "verify-patch", "SlotBindingMismatch", ent.fn_name);
            }
        }
    }

    const content_hex = std.fmt.bytesToHex(parsed.content_sha256, .lower);
    const base_hex = std.fmt.bytesToHex(parsed.base_build_hash, .lower);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(
        allocator,
        "{{\"ok\":true,\"command\":\"verify-patch\",\"formatVersion\":{d},\"patchEpoch\":{d},\"flags\":{d},\"entryCount\":{d},\"moduleCount\":{d},\"totalBytes\":{d},\"hasMetadata\":{},\"hasNative\":{},\"baseBuildHash\":\"sha256:{s}\",\"contentSha256\":\"sha256:{s}\",\"entries\":[",
        .{
            parsed.header.format_version,
            parsed.header.patch_epoch,
            parsed.header.flags,
            parsed.entries.len,
            parsed.module_count,
            raw.len,
            parsed.metadata_section.len > 0,
            parsed.native_section.len > 0,
            base_hex,
            content_hex,
        },
    );
    for (parsed.entries, 0..) |ent, idx| {
        if (idx > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"module\":");
        try ju.appendJsonString(&out, allocator, ent.module_name);
        try out.appendSlice(allocator, ",\"fn\":");
        try ju.appendJsonString(&out, allocator, ent.fn_name);
        try out.print(
            allocator,
            ",\"slotId\":{d},\"functionId\":{d},\"patchFnIdx\":{d},\"paramCount\":{d},\"bytecodeLen\":{d}}}",
            .{ ent.slot_id, ent.function_id, ent.patch_fn_idx, ent.param_count, ent.bytecode_len },
        );
    }
    try out.appendSlice(allocator, "]}\n");
    try sink.writeOut(allocator, out.items);
    return 0;
}

// ============================================================================
// Unit Tests: `keygen`, `pack-patch`, `verify-patch`, Tamper & W^X Rejection
// ============================================================================
test "S12 CLI cmd-tpak: keygen -> pack-patch -> verify-patch -> tamper / downgrade / W^X rejection" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var cap_out: std.ArrayListUnmanaged(u8) = .empty;
    defer cap_out.deinit(alloc);
    var cap_err: std.ArrayListUnmanaged(u8) = .empty;
    defer cap_err.deinit(alloc);
    const sink = OutputSink{ .io = io, .stdout_capture = &cap_out, .stderr_capture = &cap_err };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(tmp_abs);

    const priv_path = try std.fs.path.join(alloc, &.{ tmp_abs, "release.key" });
    defer alloc.free(priv_path);
    const pub_path = try std.fs.path.join(alloc, &.{ tmp_abs, "release.pub" });
    defer alloc.free(pub_path);
    const tbc_path = try std.fs.path.join(alloc, &.{ tmp_abs, "patch.tbc" });
    defer alloc.free(tbc_path);
    const tmeta_path = try std.fs.path.join(alloc, &.{ tmp_abs, "patch.tmeta" });
    defer alloc.free(tmeta_path);
    const nat_path = try std.fs.path.join(alloc, &.{ tmp_abs, "patch.so" });
    defer alloc.free(nat_path);
    const tpak_path = try std.fs.path.join(alloc, &.{ tmp_abs, "hotfix.tpak" });
    defer alloc.free(tpak_path);
    const bad_tpak_path = try std.fs.path.join(alloc, &.{ tmp_abs, "tampered.tpak" });
    defer alloc.free(bad_tpak_path);

    // 1. Deterministic `keygen`
    const seed_hex = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20";
    try std.testing.expectEqual(@as(u8, 0), try runKeygenArgsSink(alloc, sink, &.{
        "--seed", seed_hex, "--out-priv", priv_path, "--out-pub", pub_path, "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_out.items, "\"command\":\"keygen\"") != null);

    // 2. Write valid `.tbc`, `.tmeta`, and dummy `.so`
    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .const_i32, .dst = 1, .imm32 = 42 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1 },
        .{ .op = .ret, .a = 2 },
    };
    const fns = [_]bc.RawFnSpec{.{
        .function_id = [_]u8{0x55} ** 32,
        .param_count = 1,
        .reg_count = 3,
        .is_exported = true,
        .name = "damage",
        .sig_hash = [_]u8{0xab} ** 32,
        .ops = &ops,
    }};
    const raw_tbc = try bc.encodeModule(alloc, .{
        .module_id = [_]u8{0x11} ** 32,
        .abi_hash = [_]u8{0x22} ** 32,
        .static_schema_hash = [_]u8{0} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
    defer alloc.free(raw_tbc);
    try ju.writeFileBytes(io, tbc_path, raw_tbc);
    try ju.writeFileBytes(io, tmeta_path, "{\"components\":[]}");
    try ju.writeFileBytes(io, nat_path, "FAKE_ELF_PAYLOAD");

    const base_hex = "sha256:4242424242424242424242424242424242424242424242424242424242424242";

    // 3. W^X reject: `--platform ios --native ...` MUST fail with exit code 2
    cap_err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 2), try runPackPatchArgsSink(alloc, sink, &.{
        tbc_path, "--signing-key", priv_path, "--epoch", "3", "--base-hash", base_hex,
        "--platform", "ios", "--native", nat_path, "-o", tpak_path,
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_err.items, "NativeSectionForbidden") != null);

    // 4. Valid `pack-patch` (bytecode + `.tmeta`, iOS W^X-safe)
    cap_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runPackPatchArgsSink(alloc, sink, &.{
        tbc_path, "--signing-key", priv_path, "--epoch", "3", "--base-hash", base_hex,
        "--tmeta", tmeta_path, "--platform", "ios", "--slot-map", "damage:0:0", "-o", tpak_path, "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_out.items, "\"patchEpoch\":3") != null);

    // 5. Valid `verify-patch` passes; `--min-epoch 3` anti-downgrade fails
    cap_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runVerifyPatchArgsSink(alloc, sink, &.{
        tpak_path, "--public-key", pub_path, "--base-hash", base_hex, "--min-epoch", "2", "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_out.items, "\"fn\":\"damage\"") != null);

    cap_err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 2), try runVerifyPatchArgsSink(alloc, sink, &.{
        tpak_path, "--public-key", pub_path, "--base-hash", base_hex, "--min-epoch", "3", "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_err.items, "DowngradeRejected") != null);

    // 6. Flip 1 byte in `.tpak` -> `verify-patch` rejects with exit code 2
    const bytes = try ju.readFileAlloc(alloc, io, tpak_path, tpak.TPAK_MAX_SIZE);
    defer alloc.free(bytes);
    bytes[bytes.len - 5] ^= 0x01;
    try ju.writeFileBytes(io, bad_tpak_path, bytes);
    cap_err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 2), try runVerifyPatchArgsSink(alloc, sink, &.{
        bad_tpak_path, "--public-key", pub_path, "--base-hash", base_hex, "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_err.items, "InvalidSignature") != null);
}

test "S12 CLI cmd-tpak regressions: --slot-map auto-slot skip, verify-patch sig_hash check, and 0600 key mode" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var cap_out: std.ArrayListUnmanaged(u8) = .empty;
    defer cap_out.deinit(alloc);
    var cap_err: std.ArrayListUnmanaged(u8) = .empty;
    defer cap_err.deinit(alloc);
    const sink = OutputSink{ .io = io, .stdout_capture = &cap_out, .stderr_capture = &cap_err };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(tmp_abs);

    const priv_path = try std.fs.path.join(alloc, &.{ tmp_abs, "priv.key" });
    defer alloc.free(priv_path);
    const pub_path = try std.fs.path.join(alloc, &.{ tmp_abs, "pub.key" });
    defer alloc.free(pub_path);
    const tbc_path = try std.fs.path.join(alloc, &.{ tmp_abs, "multi.tbc" });
    defer alloc.free(tbc_path);
    const tpak_path = try std.fs.path.join(alloc, &.{ tmp_abs, "multi.tpak" });
    defer alloc.free(tpak_path);
    const bad_sig_path = try std.fs.path.join(alloc, &.{ tmp_abs, "bad_sig.tpak" });
    defer alloc.free(bad_sig_path);

    const seed_hex = "1112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f30";
    try std.testing.expectEqual(@as(u8, 0), try runKeygenArgsSink(alloc, sink, &.{
        "--seed", seed_hex, "--out-priv", priv_path, "--out-pub", pub_path, "--json",
    }));
    if (@hasDecl(std.Io.File.Permissions, "toMode")) {
        const st = try std.Io.Dir.cwd().statFile(io, priv_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }

    const ops = [_]bc.RawOpSpec{
        .{ .op = .fuel, .a = 1 },
        .{ .op = .ret, .a = 0 },
    };
    // Unmapped export `alpha` precedes explicitly mapped `beta:0:0`: `alpha` must skip slot 0 -> slot 1!
    const fns = [_]bc.RawFnSpec{
        .{
            .function_id = [_]u8{0x01} ** 32,
            .param_count = 1,
            .reg_count = 2,
            .is_exported = true,
            .name = "alpha",
            .sig_hash = [_]u8{0xa1} ** 32,
            .ops = &ops,
        },
        .{
            .function_id = [_]u8{0x02} ** 32,
            .param_count = 1,
            .reg_count = 2,
            .is_exported = true,
            .name = "beta",
            .sig_hash = [_]u8{0xb2} ** 32,
            .ops = &ops,
        },
    };
    const raw_tbc = try bc.encodeModule(alloc, .{
        .module_id = [_]u8{0x33} ** 32,
        .abi_hash = [_]u8{0x44} ** 32,
        .static_schema_hash = [_]u8{0} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
    defer alloc.free(raw_tbc);
    try ju.writeFileBytes(io, tbc_path, raw_tbc);

    cap_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runPackPatchArgsSink(alloc, sink, &.{
        tbc_path, "--signing-key", priv_path, "--epoch", "1", "--slot-map", "beta:0:0", "-o", tpak_path, "--json",
    }));
    cap_out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try runVerifyPatchArgsSink(alloc, sink, &.{
        tpak_path, "--public-key", pub_path, "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_out.items, "\"fn\":\"alpha\",\"slotId\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, cap_out.items, "\"fn\":\"beta\",\"slotId\":0") != null);

    // Craft a validly signed `.tpak` whose manifest sig_sha256 disagrees with vfn.sig_hash -> verify-patch rejects!
    const key_raw = try ju.readFileAlloc(alloc, io, priv_path, 4096);
    defer alloc.free(key_raw);
    const kp = try loadKeyPairFromBytes(key_raw);
    const wrong_sig = [_]u8{0xff} ** 32;
    const bad_entries = [_]tpak.TpakBuildEntry{.{
        .slot_id = 0,
        .function_id = 0,
        .patch_fn_idx = 0,
        .param_count = 1,
        .sig_hash = tpak.sigHash64FromDigest(wrong_sig),
        .sig_sha256 = wrong_sig,
        .module_name = "multi.tbc",
        .fn_name = "alpha",
        .bytecode_bytes = raw_tbc,
    }};
    const bad_tpak = try tpak.encodeTpakAlloc(alloc, .{
        .patch_epoch = 2,
        .entries = &bad_entries,
    }, kp);
    defer alloc.free(bad_tpak);
    try ju.writeFileBytes(io, bad_sig_path, bad_tpak);

    cap_err.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 2), try runVerifyPatchArgsSink(alloc, sink, &.{
        bad_sig_path, "--public-key", pub_path, "--json",
    }));
    try std.testing.expect(std.mem.indexOf(u8, cap_err.items, "SlotBindingMismatch") != null);
}

