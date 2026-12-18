// SPDX-License-Identifier: MIT
//! Zig Runtime `.tsfgabi` validator, DataLayout verifier, and runtime ABI handshake.
const std = @import("std");
const id = @import("identity.zig");

pub const AbiError = id.EnvelopeError || error{
    UnsupportedCallingConvention,
    WrongTarget,
    WrongTriple,
    WrongDataLayout,
    AbiHashMismatch,
    ForbiddenAbiType,
    InvalidLayout,
    InvalidHandleLayout,
    OutOfMemory,
};

pub const TargetInfo = struct {
    llvmDataLayout: []const u8,
    pointerBits: u32,
    target: []const u8,
    triple: []const u8,
};

pub const HandleField = struct {
    name: []const u8,
    offset: u32,
    type: []const u8,
};

pub const HandleLayout = struct {
    @"align": u32,
    fields: []const HandleField,
    size: u32,
    stride: u32,
};

pub const AbiField = struct {
    name: []const u8,
    offset: u32,
    readonly: bool,
    type: []const u8,
};

pub const PaddingInterval = struct {
    end: u32,
    start: u32,
};

pub const AbiType = struct {
    @"align": u32,
    byteSize: u32,
    fields: []const AbiField = &.{},
    id: []const u8,
    kind: []const u8,
    name: []const u8,
    padding: []const PaddingInterval = &.{},
    sourcePath: []const u8 = "",
    stride: u32,
    underlyingType: ?[]const u8 = null,
    tagType: ?[]const u8 = null,
    payloadOffset: ?u32 = null,
    payloadSize: ?u32 = null,
    payloadAlign: ?u32 = null,
    elementType: ?[]const u8 = null,
    targetTypeId: ?[]const u8 = null,
    returnType: ?[]const u8 = null,
    signatureHash: ?[]const u8 = null,
};

pub const AbiParam = struct {
    extension: []const u8,
    location: []const u8,
    mode: []const u8,
    name: []const u8,
    semanticKind: []const u8,
    slot: u32,
    type: []const u8,
};

pub const AbiReturn = struct {
    extension: []const u8,
    mode: []const u8,
    register: []const u8,
    type: []const u8,
};

pub const AbiFunction = struct {
    callingConvention: []const u8,
    functionId: []const u8,
    name: []const u8,
    params: []const AbiParam,
    returnClass: AbiReturn,
    signatureHash: []const u8,
    sourcePath: []const u8,
    symbol: []const u8,
};

pub const AbiPayload = struct {
    abiHash: []const u8,
    callingConvention: []const u8,
    functions: []const AbiFunction,
    handleLayout: HandleLayout,
    target: TargetInfo,
    types: []const AbiType,
};

pub const VerifiedAbi = struct {
    arena: std.heap.ArenaAllocator,
    payload: AbiPayload,

    pub fn deinit(self: *VerifiedAbi) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findType(self: *const VerifiedAbi, name: []const u8) ?*const AbiType {
        for (self.payload.types) |*t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }

    pub fn verifyHandshake(self: *const VerifiedAbi, expected_abi_hash: []const u8, expected_triple: []const u8) AbiError!void {
        if (!std.mem.eql(u8, self.payload.target.triple, expected_triple)) return error.WrongTriple;
        if (!std.mem.eql(u8, self.payload.abiHash, expected_abi_hash)) return error.AbiHashMismatch;
    }
};

fn isForbiddenKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "any") or
        std.mem.eql(u8, kind, "bare_gc_ref") or
        std.mem.eql(u8, kind, "closure_env") or
        std.mem.eql(u8, kind, "js_object") or
        std.mem.eql(u8, kind, "managed_string") or
        std.mem.eql(u8, kind, "unspecialized_generic");
}

fn scalarSizeAlign(name: []const u8, pointer_bits: u32) ?[2]u32 {
    if (std.mem.eql(u8, name, "void")) return .{ 0, 1 };
    if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "i8") or std.mem.eql(u8, name, "u8")) return .{ 1, 1 };
    if (std.mem.eql(u8, name, "i16") or std.mem.eql(u8, name, "u16") or std.mem.eql(u8, name, "f16")) return .{ 2, 2 };
    if (std.mem.eql(u8, name, "i32") or std.mem.eql(u8, name, "u32") or std.mem.eql(u8, name, "f32")) return .{ 4, 4 };
    if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "f64")) return .{ 8, 8 };
    if (std.mem.eql(u8, name, "isize") or std.mem.eql(u8, name, "usize")) {
        const ptr_bytes: u32 = pointer_bits / 8;
        return .{ ptr_bytes, ptr_bytes };
    }
    if (std.mem.eql(u8, name, "v128")) return .{ 16, 16 };
    return null;
}

pub const TargetAbiProfile = struct {
    target: []const u8,
    triple: []const u8,
    datalayout: []const u8,
    calling_convention: []const u8,
    pointer_bits: u32,
};

fn hasAndroidApi24PlusSuffix(rest: []const u8) bool {
    if (rest.len == 0) return true;
    var api: u32 = 0;
    for (rest) |c| {
        if (c < '0' or c > '9') return false;
        api = std.math.mul(u32, api, 10) catch return false;
        api = std.math.add(u32, api, c - '0') catch return false;
    }
    return api >= 24;
}

fn isAndroidArm64Alias(name: []const u8) bool {
    if (std.mem.eql(u8, name, id.ANDROID_ARM64_TARGET)) return true;
    inline for (.{ "aarch64-linux-android", "aarch64-unknown-linux-android" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) {
            if (hasAndroidApi24PlusSuffix(name[prefix.len..])) return true;
        }
    }
    return false;
}

pub fn resolveTargetAbiProfile(target_name: []const u8) ?TargetAbiProfile {
    if (std.mem.eql(u8, target_name, id.WINDOWS_X64_TARGET) or
        std.mem.eql(u8, target_name, id.WINDOWS_X64_TRIPLE))
    {
        return .{
            .target = id.WINDOWS_X64_TARGET,
            .triple = id.WINDOWS_X64_TRIPLE,
            .datalayout = id.WINDOWS_X64_DATALAYOUT,
            .calling_convention = "win64_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.LINUX_X64_TARGET) or
        std.mem.eql(u8, target_name, id.LINUX_X64_TRIPLE))
    {
        return .{
            .target = id.LINUX_X64_TARGET,
            .triple = id.LINUX_X64_TRIPLE,
            .datalayout = id.LINUX_X64_DATALAYOUT,
            .calling_convention = "sysv_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.WASM32_WEB_TARGET) or
        std.mem.eql(u8, target_name, id.WASM32_WEB_TRIPLE))
    {
        return .{
            .target = id.WASM32_WEB_TARGET,
            .triple = id.WASM32_WEB_TRIPLE,
            .datalayout = id.WASM32_WEB_DATALAYOUT,
            .calling_convention = "wasm32_c",
            .pointer_bits = 32,
        };
    }
    if (std.mem.eql(u8, target_name, id.LINUX_ARM64_TARGET) or
        std.mem.eql(u8, target_name, "linux-arm64") or
        std.mem.eql(u8, target_name, id.LINUX_ARM64_TRIPLE) or
        std.mem.eql(u8, target_name, "aarch64-linux-gnu"))
    {
        return .{
            .target = id.LINUX_ARM64_TARGET,
            .triple = id.LINUX_ARM64_TRIPLE,
            .datalayout = id.ARM64_ELF_DATALAYOUT,
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.LINUX_ARM64_MUSL_TARGET) or
        std.mem.eql(u8, target_name, id.LINUX_ARM64_MUSL_TRIPLE) or
        std.mem.eql(u8, target_name, "aarch64-linux-musl"))
    {
        return .{
            .target = id.LINUX_ARM64_MUSL_TARGET,
            .triple = id.LINUX_ARM64_MUSL_TRIPLE,
            .datalayout = id.ARM64_ELF_DATALAYOUT,
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
        };
    }
    if (isAndroidArm64Alias(target_name)) {
        return .{
            .target = id.ANDROID_ARM64_TARGET,
            .triple = id.ANDROID_ARM64_TRIPLE,
            .datalayout = id.ARM64_ELF_DATALAYOUT,
            .calling_convention = "aapcs64_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.MACOS_ARM64_TARGET) or
        std.mem.startsWith(u8, target_name, "aarch64-apple-darwin") or
        std.mem.startsWith(u8, target_name, "arm64-apple-darwin") or
        std.mem.startsWith(u8, target_name, "aarch64-apple-macosx") or
        std.mem.startsWith(u8, target_name, "arm64-apple-macosx"))
    {
        return .{
            .target = id.MACOS_ARM64_TARGET,
            .triple = id.MACOS_ARM64_TRIPLE,
            .datalayout = id.ARM64_MACHO_DATALAYOUT,
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.IOS_ARM64_SIM_TARGET) or
        std.mem.eql(u8, target_name, "aarch64-ios-simulator") or
        std.mem.eql(u8, target_name, "aarch64-apple-ios-simulator") or
        std.mem.eql(u8, target_name, "arm64-apple-ios-simulator") or
        ((std.mem.startsWith(u8, target_name, "aarch64-apple-ios") or
            std.mem.startsWith(u8, target_name, "arm64-apple-ios")) and
            std.mem.endsWith(u8, target_name, "-simulator")))
    {
        return .{
            .target = id.IOS_ARM64_SIM_TARGET,
            .triple = id.IOS_ARM64_SIM_TRIPLE,
            .datalayout = id.ARM64_MACHO_DATALAYOUT,
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
        };
    }
    if (std.mem.eql(u8, target_name, id.IOS_ARM64_TARGET) or
        std.mem.eql(u8, target_name, "aarch64-ios") or
        std.mem.startsWith(u8, target_name, "aarch64-apple-ios") or
        std.mem.startsWith(u8, target_name, "arm64-apple-ios"))
    {
        return .{
            .target = id.IOS_ARM64_TARGET,
            .triple = id.IOS_ARM64_TRIPLE,
            .datalayout = id.ARM64_MACHO_DATALAYOUT,
            .calling_convention = "darwin_arm64_c",
            .pointer_bits = 64,
        };
    }
    return null;
}

fn alignForwardCheckedU32(val: u32, alignment: u32) ?u32 {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return null;
    const mask = alignment - 1;
    const bumped = std.math.add(u32, val, mask) catch return null;
    return bumped & ~mask;
}

pub fn validateAbiEnvelope(allocator: std.mem.Allocator, bytes: []const u8) AbiError!VerifiedAbi {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const env = try id.verifyEnvelope(a, bytes, "tsfg.abi", 1, "1", id.SCHEMA_ABI, 4194304, 32);
    const parsed = std.json.parseFromSlice(AbiPayload, a, env.value.payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedJson;

    const p = parsed.value;
    const profile = resolveTargetAbiProfile(p.target.target) orelse return error.WrongTarget;
    if (!std.mem.eql(u8, p.target.target, profile.target)) return error.WrongTarget;
    if (!std.mem.eql(u8, p.callingConvention, profile.calling_convention)) return error.UnsupportedCallingConvention;
    for (p.functions) |f| {
        if (!std.mem.eql(u8, f.callingConvention, profile.calling_convention)) {
            return error.UnsupportedCallingConvention;
        }
    }
    if (!std.mem.eql(u8, p.target.triple, profile.triple)) return error.WrongTriple;
    if (!std.mem.eql(u8, p.target.llvmDataLayout, profile.datalayout) or p.target.pointerBits != profile.pointer_bits) {
        return error.WrongDataLayout;
    }
    if (!id.isValidDigest(p.abiHash)) return error.AbiHashMismatch;
    if (p.handleLayout.size != @sizeOf(id.ResourceHandle) or p.handleLayout.@"align" != @alignOf(id.ResourceHandle)) {
        return error.InvalidHandleLayout;
    }

    const ptr_bytes: u32 = profile.pointer_bits / 8;
    const span_bytes: u32 = ptr_bytes * 2;
    const span_align: u32 = ptr_bytes;

    var verified = VerifiedAbi{ .arena = arena, .payload = p };

    // Re-verify every type's layout against the target's exact DataLayout rules (32-bit or 64-bit)
    for (p.types) |t| {
        if (isForbiddenKind(t.kind)) return error.ForbiddenAbiType;
        if (!id.isValidDigest(t.id)) return error.InvalidLayout;
        if (t.@"align" == 0 or !std.math.isPowerOfTwo(t.@"align") or t.byteSize != t.stride) {
            return error.InvalidLayout;
        }
        if (std.mem.eql(u8, t.kind, "scalar")) {
            const sa = scalarSizeAlign(t.name, profile.pointer_bits) orelse return error.InvalidLayout;
            if (t.byteSize != sa[0] or t.@"align" != sa[1]) return error.InvalidLayout;
        } else if (std.mem.eql(u8, t.kind, "struct")) {
            var off: u32 = 0;
            var max_a: u32 = 1;
            for (t.fields) |f| {
                const ft = verified.findType(f.type) orelse return error.InvalidLayout;
                const aligned = alignForwardCheckedU32(off, ft.@"align") orelse return error.InvalidLayout;
                if (f.offset != aligned) return error.InvalidLayout;
                off = std.math.add(u32, aligned, ft.byteSize) catch return error.InvalidLayout;
                max_a = @max(max_a, ft.@"align");
            }
            const total = alignForwardCheckedU32(off, max_a) orelse return error.InvalidLayout;
            if (t.@"align" != max_a or t.byteSize != total) return error.InvalidLayout;
        } else if (std.mem.eql(u8, t.kind, "handle")) {
            if (t.byteSize != 8 or t.@"align" != 4) return error.InvalidHandleLayout;
        } else if (std.mem.eql(u8, t.kind, "span") or std.mem.eql(u8, t.kind, "read_span") or std.mem.eql(u8, t.kind, "string_view")) {
            if (t.byteSize != span_bytes or t.@"align" != span_align) return error.InvalidLayout;
        } else if (std.mem.eql(u8, t.kind, "fn_ptr") or std.mem.eql(u8, t.kind, "function_entry")) {
            if (t.byteSize != ptr_bytes or t.@"align" != ptr_bytes) return error.InvalidLayout;
        }
    }

    return verified;
}

/// Runtime ABI handshake helper usable by generated Zig bindings & C/Zig hosts.
pub fn verifyAbiHandshakeRaw(
    expected_hash: []const u8,
    actual_hash: []const u8,
    expected_triple: []const u8,
    actual_triple: []const u8,
) bool {
    return std.mem.eql(u8, expected_hash, actual_hash) and std.mem.eql(u8, expected_triple, actual_triple);
}

test "r04-abi runtime handshake accepts exact match and rejects mismatch" {
    const h = id.SCHEMA_ABI;
    try std.testing.expect(verifyAbiHandshakeRaw(h, h, id.TARGET_TRIPLE, id.TARGET_TRIPLE));
    try std.testing.expect(!verifyAbiHandshakeRaw(h, id.SCHEMA_TMETA, id.TARGET_TRIPLE, id.TARGET_TRIPLE));
    try std.testing.expect(!verifyAbiHandshakeRaw(h, h, id.TARGET_TRIPLE, "x86_64-unknown-linux-gnu"));
    try std.testing.expect(verifyAbiHandshakeRaw(h, h, id.WASM32_WEB_TRIPLE, id.WASM32_WEB_TRIPLE));
}

test "wasm32-web 32-bit ABI target profile and layout validation" {
    const prof = resolveTargetAbiProfile("wasm32-web").?;
    try std.testing.expectEqual(@as(u32, 32), prof.pointer_bits);
    try std.testing.expectEqualStrings("wasm32_c", prof.calling_convention);
    try std.testing.expectEqualStrings(id.WASM32_WEB_TRIPLE, prof.triple);
    try std.testing.expectEqualStrings(id.WASM32_WEB_DATALAYOUT, prof.datalayout);

    const usz32 = scalarSizeAlign("usize", 32).?;
    try std.testing.expectEqual(@as(u32, 4), usz32[0]);
    try std.testing.expectEqual(@as(u32, 4), usz32[1]);
    const isz32 = scalarSizeAlign("isize", 32).?;
    try std.testing.expectEqual(@as(u32, 4), isz32[0]);
    try std.testing.expectEqual(@as(u32, 4), isz32[1]);
    const usz64 = scalarSizeAlign("usize", 64).?;
    try std.testing.expectEqual(@as(u32, 8), usz64[0]);

    const alloc = std.testing.allocator;
    const i32_id = id.typeIdScalar("i32");
    const usize_id = id.typeIdScalar("usize");
    const sv_id = id.typeIdStringView();
    const h_id = id.typeIdHandle(&i32_id);
    const sp_id = id.typeIdSpan(true, &i32_id);
    const sig = id.signatureHash("i32", &.{"i32"});
    const fn_id = id.typeIdFnPtr(&sig);
    const abi_hash = id.abiHashFromCanonical("wasm32-web-test-core");

    const payload = try std.fmt.allocPrint(
        alloc,
        "{{\"abiHash\":\"{s}\",\"callingConvention\":\"wasm32_c\",\"functions\":[],\"handleLayout\":{{\"align\":4,\"fields\":[],\"size\":8,\"stride\":8}},\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":32,\"target\":\"wasm32-web\",\"triple\":\"wasm32-unknown-unknown\"}},\"types\":[{{\"align\":4,\"byteSize\":4,\"id\":\"{s}\",\"kind\":\"scalar\",\"name\":\"usize\",\"stride\":4}},{{\"align\":4,\"byteSize\":8,\"id\":\"{s}\",\"kind\":\"string_view\",\"name\":\"StringView\",\"stride\":8}},{{\"align\":4,\"byteSize\":8,\"id\":\"{s}\",\"kind\":\"span\",\"name\":\"Span<i32>\",\"stride\":8}},{{\"align\":4,\"byteSize\":8,\"id\":\"{s}\",\"kind\":\"handle\",\"name\":\"Handle<i32>\",\"stride\":8}},{{\"align\":4,\"byteSize\":4,\"id\":\"{s}\",\"kind\":\"fn_ptr\",\"name\":\"FunctionEntry\",\"stride\":4}}]}}",
        .{ abi_hash, id.WASM32_WEB_DATALAYOUT, usize_id, sv_id, sp_id, h_id, fn_id },
    );
    defer alloc.free(payload);

    const p_hash = id.payloadHash("tsfg.abi", "1", payload);
    const env_obj = id.RawEnvelope{
        .family = "tsfg.abi",
        .payload = payload,
        .payloadHash = &p_hash,
        .schemaHash = id.SCHEMA_ABI,
        .version = 1,
    };
    const env_json = try std.json.Stringify.valueAlloc(alloc, env_obj, .{});
    defer alloc.free(env_json);
    const env_lf = try std.fmt.allocPrint(alloc, "{s}\n", .{env_json});
    defer alloc.free(env_lf);

    var verified = try validateAbiEnvelope(alloc, env_lf);
    defer verified.deinit();
    try verified.verifyHandshake(&abi_hash, id.WASM32_WEB_TRIPLE);
    try std.testing.expectEqual(@as(u32, 8), verified.findType("StringView").?.byteSize);
    try std.testing.expectEqual(@as(u32, 4), verified.findType("StringView").?.@"align");
    try std.testing.expectEqual(@as(u32, 4), verified.findType("FunctionEntry").?.byteSize);
}

test "abi validator rejects per-function callingConvention mismatch and struct u32 layout overflow" {
    const alloc = std.testing.allocator;
    const abi_hash = id.abiHashFromCanonical("abi-hardening-test");
    const fn_id = id.functionId("m.ts", "f", "i32", &.{"i32"});
    const sig_hash = id.signatureHash("i32", &.{"i32"});

    // 1. Function with mismatched callingConvention (`win64_c` inside `wasm32-web` payload) MUST fail
    const bad_cc_payload = try std.fmt.allocPrint(
        alloc,
        "{{\"abiHash\":\"{s}\",\"callingConvention\":\"wasm32_c\",\"functions\":[{{\"callingConvention\":\"win64_c\",\"functionId\":\"{s}\",\"name\":\"f\",\"params\":[],\"returnClass\":{{\"extension\":\"none\",\"mode\":\"direct\",\"register\":\"r0\",\"type\":\"i32\"}},\"signatureHash\":\"{s}\",\"sourcePath\":\"m.ts\",\"symbol\":\"f\"}}],\"handleLayout\":{{\"align\":4,\"fields\":[],\"size\":8,\"stride\":8}},\"target\":{{\"llvmDataLayout\":\"{s}\",\"pointerBits\":32,\"target\":\"wasm32-web\",\"triple\":\"wasm32-unknown-unknown\"}},\"types\":[]}}",
        .{ abi_hash, fn_id, sig_hash, id.WASM32_WEB_DATALAYOUT },
    );
    defer alloc.free(bad_cc_payload);
    const bad_cc_hash = id.payloadHash("tsfg.abi", "1", bad_cc_payload);
    const bad_cc_env = try std.json.Stringify.valueAlloc(alloc, id.RawEnvelope{
        .family = "tsfg.abi",
        .payload = bad_cc_payload,
        .payloadHash = &bad_cc_hash,
        .schemaHash = id.SCHEMA_ABI,
        .version = 1,
    }, .{});
    defer alloc.free(bad_cc_env);
    const bad_cc_lf = try std.fmt.allocPrint(alloc, "{s}\n", .{bad_cc_env});
    defer alloc.free(bad_cc_lf);
    try std.testing.expectError(error.UnsupportedCallingConvention, validateAbiEnvelope(alloc, bad_cc_lf));

    // 2. Checked u32 alignment overflow returns null cleanly (no panic)
    try std.testing.expectEqual(@as(?u32, null), alignForwardCheckedU32(std.math.maxInt(u32) - 2, 8));
    try std.testing.expectEqual(@as(?u32, null), alignForwardCheckedU32(16, 0));
    try std.testing.expectEqual(@as(?u32, null), alignForwardCheckedU32(16, 3));
    try std.testing.expectEqual(@as(?u32, 16), alignForwardCheckedU32(9, 8));
}

test "abi v1.3.0 target profiles cover linux-aarch64-gnu, android-arm64, macos-arm64, ios-arm64, and ios-arm64-sim" {
    const linux_arm64 = resolveTargetAbiProfile("linux-aarch64-gnu").?;
    try std.testing.expectEqualStrings("aapcs64_c", linux_arm64.calling_convention);
    try std.testing.expectEqualStrings(id.LINUX_ARM64_TRIPLE, linux_arm64.triple);
    try std.testing.expectEqualStrings(id.ARM64_ELF_DATALAYOUT, linux_arm64.datalayout);
    try std.testing.expectEqual(@as(u32, 64), linux_arm64.pointer_bits);

    const android_arm64 = resolveTargetAbiProfile("android-arm64").?;
    try std.testing.expectEqualStrings("aapcs64_c", android_arm64.calling_convention);
    try std.testing.expectEqualStrings(id.ANDROID_ARM64_TRIPLE, android_arm64.triple);
    try std.testing.expectEqualStrings(id.ARM64_ELF_DATALAYOUT, android_arm64.datalayout);

    const macos_arm64 = resolveTargetAbiProfile("macos-arm64").?;
    try std.testing.expectEqualStrings("darwin_arm64_c", macos_arm64.calling_convention);
    try std.testing.expectEqualStrings(id.MACOS_ARM64_TRIPLE, macos_arm64.triple);
    try std.testing.expectEqualStrings(id.ARM64_MACHO_DATALAYOUT, macos_arm64.datalayout);

    const ios_arm64 = resolveTargetAbiProfile("ios-arm64").?;
    try std.testing.expectEqualStrings("darwin_arm64_c", ios_arm64.calling_convention);
    try std.testing.expectEqualStrings(id.IOS_ARM64_TRIPLE, ios_arm64.triple);
    try std.testing.expectEqualStrings(id.ARM64_MACHO_DATALAYOUT, ios_arm64.datalayout);

    const ios_sim = resolveTargetAbiProfile("ios-arm64-sim").?;
    try std.testing.expectEqualStrings("darwin_arm64_c", ios_sim.calling_convention);
    try std.testing.expectEqualStrings(id.IOS_ARM64_SIM_TRIPLE, ios_sim.triple);
    try std.testing.expectEqualStrings(id.ARM64_MACHO_DATALAYOUT, ios_sim.datalayout);

    // linux-aarch64-musl + canonical triple aliases
    const linux_musl = resolveTargetAbiProfile("linux-aarch64-musl").?;
    try std.testing.expectEqualStrings("aapcs64_c", linux_musl.calling_convention);
    try std.testing.expectEqualStrings(id.LINUX_ARM64_MUSL_TRIPLE, linux_musl.triple);
    try std.testing.expectEqualStrings(id.ARM64_ELF_DATALAYOUT, linux_musl.datalayout);
    try std.testing.expectEqualStrings(id.LINUX_ARM64_MUSL_TARGET, resolveTargetAbiProfile("aarch64-unknown-linux-musl").?.target);

    // Android API 24+ and arm64-apple-* triple aliases
    try std.testing.expectEqualStrings(id.ANDROID_ARM64_TARGET, resolveTargetAbiProfile("aarch64-unknown-linux-android24").?.target);
    try std.testing.expectEqualStrings(id.ANDROID_ARM64_TARGET, resolveTargetAbiProfile("aarch64-unknown-linux-android34").?.target);
    try std.testing.expectEqualStrings(id.ANDROID_ARM64_TARGET, resolveTargetAbiProfile("aarch64-unknown-linux-android").?.target);
    try std.testing.expectEqual(@as(?TargetAbiProfile, null), resolveTargetAbiProfile("aarch64-unknown-linux-android21"));
    try std.testing.expectEqual(@as(?TargetAbiProfile, null), resolveTargetAbiProfile("aarch64-linux-android23"));
    try std.testing.expectEqualStrings(id.MACOS_ARM64_TARGET, resolveTargetAbiProfile("arm64-apple-macosx13.0.0").?.target);
    try std.testing.expectEqualStrings(id.MACOS_ARM64_TARGET, resolveTargetAbiProfile("arm64-apple-darwin").?.target);
    try std.testing.expectEqualStrings(id.IOS_ARM64_TARGET, resolveTargetAbiProfile("arm64-apple-ios16.0").?.target);
    try std.testing.expectEqualStrings(id.IOS_ARM64_SIM_TARGET, resolveTargetAbiProfile("arm64-apple-ios16.0-simulator").?.target);
}
