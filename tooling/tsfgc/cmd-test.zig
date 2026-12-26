// SPDX-License-Identifier: MIT
//! Native `tsfgc test` deterministic test runner (Spec §3.4).
//! Discovers and executes `@test`, `@test_dual_tier` (VM === AOT parity), `@max_fuel(N)`,
//! `@max_alloc_bytes(N)`, and `@property_test(runs = K)` with deterministic PRNG and shrinking.
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const aot_mod = @import("aot-linker.zig");
const compile_run = @import("cmd-compile-run.zig");
const inspector = @import("dap/vm-inspector.zig");
const pkg_mod = @import("pkg-manager.zig");
const fuzz = @import("cmd-test-fuzz.zig");

pub const TestParam = struct {
    name: []const u8,
    type_name: []const u8,
    fuzz_kind: ?fuzz.FuzzParamKind = null,
};

pub const TestCase = struct {
    name: []const u8,
    file_path: []const u8,
    line: u32,
    dual_tier: bool = false,
    max_fuel: ?u64 = null,
    max_alloc_bytes: ?u64 = null,
    is_property_test: bool = false,
    property_runs: u32 = fuzz.DEFAULT_RUNS,
    ret_type: []const u8 = "void",
    params: []TestParam = &.{},
};

pub const ParsedTestFile = struct {
    allocator: std.mem.Allocator,
    tests: []TestCase,

    pub fn deinit(self: *ParsedTestFile) void {
        for (self.tests) |tc| {
            self.allocator.free(tc.params);
        }
        self.allocator.free(self.tests);
        self.* = undefined;
    }
};

pub const FuelCompareMode = enum {
    exact,
    aot_le_vm,
    skip,
};

pub const ExecutionMetrics = struct {
    status: rt.vm.OutcomeStatus,
    val_tag: rt.bytecode.ValTag = .@"undefined",
    val_bits: u64 = 0,
    bool_val: bool = false,
    trap_code: []const u8 = "",
    trap_code_buf: [64]u8 = [_]u8{0} ** 64,
    trap_code_len: u8 = 0,
    trap_line: u32 = 0,
    fuel_consumed: u64 = 0,
    has_fuel: bool = true,
    alloc_bytes: u64 = 0,
    gc_alloc_count: u64 = 0,
    output_digest: u64 = 0,

    pub fn trapCode(self: *const ExecutionMetrics) []const u8 {
        if (self.trap_code.len > 0) return self.trap_code;
        return self.trap_code_buf[0..self.trap_code_len];
    }

    pub fn setTrapCodeCopy(self: *ExecutionMetrics, code: []const u8) void {
        const n: usize = @min(code.len, self.trap_code_buf.len);
        @memcpy(self.trap_code_buf[0..n], code[0..n]);
        self.trap_code_len = @intCast(n);
        self.trap_code = "";
    }
};

pub const ThresholdViolationKind = enum {
    max_fuel_exceeded,
    max_alloc_bytes_exceeded,
};

pub const ThresholdViolation = struct {
    kind: ThresholdViolationKind,
    limit: u64,
    actual: u64,
};

pub fn checkResourceThresholds(
    metrics: ExecutionMetrics,
    max_fuel: ?u64,
    max_alloc_bytes: ?u64,
) ?ThresholdViolation {
    if (max_fuel) |limit| {
        if (metrics.fuel_consumed > limit) {
            return .{ .kind = .max_fuel_exceeded, .limit = limit, .actual = metrics.fuel_consumed };
        }
    }
    if (max_alloc_bytes) |limit| {
        if (metrics.alloc_bytes > limit) {
            return .{ .kind = .max_alloc_bytes_exceeded, .limit = limit, .actual = metrics.alloc_bytes };
        }
    }
    return null;
}

pub const DualTierMismatchKind = enum {
    status_mismatch,
    value_tag_mismatch,
    value_bits_mismatch,
    output_mismatch,
    trap_code_mismatch,
    trap_line_mismatch,
    fuel_mismatch,
};

pub const DualTierMismatch = struct {
    kind: DualTierMismatchKind,
    vm_val: u64 = 0,
    aot_val: u64 = 0,
};

pub fn compareDualTier(
    vm: ExecutionMetrics,
    aot: ExecutionMetrics,
    fuel_mode: FuelCompareMode,
) ?DualTierMismatch {
    if (vm.status != aot.status) {
        return .{ .kind = .status_mismatch, .vm_val = @intFromEnum(vm.status), .aot_val = @intFromEnum(aot.status) };
    }
    if (vm.status == .ok) {
        if (vm.val_tag != aot.val_tag) {
            return .{ .kind = .value_tag_mismatch, .vm_val = @intFromEnum(vm.val_tag), .aot_val = @intFromEnum(aot.val_tag) };
        }
        if (vm.val_bits != aot.val_bits) {
            return .{ .kind = .value_bits_mismatch, .vm_val = vm.val_bits, .aot_val = aot.val_bits };
        }
        if (vm.output_digest != aot.output_digest) {
            return .{ .kind = .output_mismatch, .vm_val = vm.output_digest, .aot_val = aot.output_digest };
        }
    } else {
        if (!std.mem.eql(u8, vm.trapCode(), aot.trapCode())) {
            return .{ .kind = .trap_code_mismatch };
        }
        if (vm.trap_line > 0 and aot.trap_line > 0 and vm.trap_line != aot.trap_line) {
            return .{ .kind = .trap_line_mismatch, .vm_val = vm.trap_line, .aot_val = aot.trap_line };
        }
    }
    if (vm.has_fuel and aot.has_fuel) {
        switch (fuel_mode) {
            .exact => if (vm.fuel_consumed != aot.fuel_consumed) {
                return .{ .kind = .fuel_mismatch, .vm_val = vm.fuel_consumed, .aot_val = aot.fuel_consumed };
            },
            .aot_le_vm => if (aot.fuel_consumed > vm.fuel_consumed) {
                return .{ .kind = .fuel_mismatch, .vm_val = vm.fuel_consumed, .aot_val = aot.fuel_consumed };
            },
            .skip => {},
        }
    }
    return null;
}

fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

fn parseU64Cleaned(raw: []const u8) ?u64 {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (raw) |c| {
        if (c == '_' or c == ' ' or c == '\t') continue;
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return null;
    return std.fmt.parseInt(u64, buf[0..n], 0) catch null;
}

const TokKind = enum { ident, number, decorator, lparen, rparen, lbrace, rbrace, colon, comma, eq, semi, other, eof };
const Tok = struct { kind: TokKind, text: []const u8, line: u32 };

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}
fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

fn tokenizeAlloc(allocator: std.mem.Allocator, src: []const u8) ![]Tok {
    var toks: std.ArrayListUnmanaged(Tok) = .empty;
    errdefer toks.deinit(allocator);
    var i: usize = 0;
    var line: u32 = 1;
    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len) {
                if (src[i] == '\n') line += 1;
                if (src[i] == '*' and src[i + 1] == '/') {
                    i += 2;
                    break;
                }
                i += 1;
            } else i = src.len;
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') {
            const q = c;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    if (src[i + 1] == '\n') line += 1;
                    i += 2;
                    continue;
                }
                if (src[i] == '\n') line += 1;
                if (src[i] == q) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (c == '@') {
            const s = i;
            i += 1;
            while (i < src.len and isIdentCont(src[i])) : (i += 1) {}
            try toks.append(allocator, .{ .kind = .decorator, .text = src[s..i], .line = line });
            continue;
        }
        if (isIdentStart(c)) {
            const s = i;
            i += 1;
            while (i < src.len and isIdentCont(src[i])) : (i += 1) {}
            try toks.append(allocator, .{ .kind = .ident, .text = src[s..i], .line = line });
            continue;
        }
        if (c >= '0' and c <= '9') {
            const s = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            try toks.append(allocator, .{ .kind = .number, .text = src[s..i], .line = line });
            continue;
        }
        const k: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            ':' => .colon,
            ',' => .comma,
            '=' => .eq,
            ';' => .semi,
            else => .other,
        };
        try toks.append(allocator, .{ .kind = k, .text = src[i .. i + 1], .line = line });
        i += 1;
    }
    try toks.append(allocator, .{ .kind = .eof, .text = "", .line = line });
    return toks.toOwnedSlice(allocator);
}

fn parsePropertyRuns(toks: []const Tok, pos: *usize) u32 {
    if (toks[pos.*].kind != .lparen) return fuzz.DEFAULT_RUNS;
    pos.* += 1;
    var runs: u32 = fuzz.DEFAULT_RUNS;
    var depth: usize = 1;
    while (toks[pos.*].kind != .eof and depth > 0) {
        const t = toks[pos.*];
        if (t.kind == .lparen) {
            depth += 1;
            pos.* += 1;
        } else if (t.kind == .rparen) {
            depth -= 1;
            pos.* += 1;
        } else if (t.kind == .ident and std.mem.eql(u8, t.text, "runs") and
            (toks[pos.* + 1].kind == .eq or toks[pos.* + 1].kind == .colon) and
            toks[pos.* + 2].kind == .number)
        {
            if (parseU64Cleaned(toks[pos.* + 2].text)) |v| {
                if (v >= 1 and v <= std.math.maxInt(u32)) runs = @intCast(v);
            }
            pos.* += 3;
        } else if (depth == 1 and t.kind == .number) {
            if (parseU64Cleaned(t.text)) |v| {
                if (v >= 1 and v <= std.math.maxInt(u32)) runs = @intCast(v);
            }
            pos.* += 1;
        } else {
            pos.* += 1;
        }
    }
    return runs;
}

fn parseSingleU64Arg(toks: []const Tok, pos: *usize) ?u64 {
    if (toks[pos.*].kind != .lparen) return null;
    pos.* += 1;
    var val: ?u64 = null;
    var depth: usize = 1;
    while (toks[pos.*].kind != .eof and depth > 0) {
        const t = toks[pos.*];
        if (t.kind == .lparen) {
            depth += 1;
        } else if (t.kind == .rparen) {
            depth -= 1;
        } else if (val == null and t.kind == .number) {
            val = parseU64Cleaned(t.text);
        }
        pos.* += 1;
    }
    return val;
}

/// Discover decorated `@test`, `@test_dual_tier`, `@max_fuel`, `@max_alloc_bytes`, and
/// `@property_test` functions in a TypeScript source file.
pub fn parseTestFileAlloc(allocator: std.mem.Allocator, file_path: []const u8, source: []const u8) !ParsedTestFile {
    const toks = try tokenizeAlloc(allocator, source);
    defer allocator.free(toks);

    var cases: std.ArrayListUnmanaged(TestCase) = .empty;
    errdefer {
        for (cases.items) |tc| allocator.free(tc.params);
        cases.deinit(allocator);
    }

    const Pending = struct {
        active: bool = false,
        dual_tier: bool = false,
        max_fuel: ?u64 = null,
        max_alloc_bytes: ?u64 = null,
        is_property_test: bool = false,
        property_runs: u32 = fuzz.DEFAULT_RUNS,
    };
    var pend = Pending{};
    var brace_depth: usize = 0;
    var i: usize = 0;
    while (toks[i].kind != .eof) {
        const t = toks[i];
        if (t.kind == .lbrace) {
            brace_depth += 1;
            i += 1;
            continue;
        }
        if (t.kind == .rbrace) {
            if (brace_depth > 0) brace_depth -= 1;
            i += 1;
            continue;
        }
        if (brace_depth > 0) {
            i += 1;
            continue;
        }
        if (t.kind == .decorator) {
            i += 1;
            if (std.mem.eql(u8, t.text, "@test")) {
                pend.active = true;
            } else if (std.mem.eql(u8, t.text, "@test_dual_tier")) {
                pend.active = true;
                pend.dual_tier = true;
            } else if (std.mem.eql(u8, t.text, "@max_fuel")) {
                pend.max_fuel = parseSingleU64Arg(toks, &i);
            } else if (std.mem.eql(u8, t.text, "@max_alloc_bytes")) {
                pend.max_alloc_bytes = parseSingleU64Arg(toks, &i);
            } else if (std.mem.eql(u8, t.text, "@property_test")) {
                pend.active = true;
                pend.is_property_test = true;
                pend.property_runs = parsePropertyRuns(toks, &i);
            } else if (toks[i].kind == .lparen) {
                _ = parseSingleU64Arg(toks, &i);
            }
            continue;
        }
        if (t.kind == .ident and std.mem.eql(u8, t.text, "export")) {
            i += 1;
            continue;
        }
        if (t.kind == .ident and std.mem.eql(u8, t.text, "function") and pend.active) {
            i += 1;
            if (toks[i].kind != .ident) {
                pend = .{};
                continue;
            }
            const name_tok = toks[i];
            i += 1;
            var params: std.ArrayListUnmanaged(TestParam) = .empty;
            errdefer params.deinit(allocator);
            if (toks[i].kind == .lparen) {
                i += 1;
                while (toks[i].kind != .rparen and toks[i].kind != .eof) {
                    if (toks[i].kind == .ident and toks[i + 1].kind == .colon and toks[i + 2].kind == .ident) {
                        const pn = toks[i].text;
                        const pt = toks[i + 2].text;
                        try params.append(allocator, .{
                            .name = pn,
                            .type_name = pt,
                            .fuzz_kind = fuzz.FuzzParamKind.fromTypeName(pt),
                        });
                        i += 3;
                        while (toks[i].kind != .comma and toks[i].kind != .rparen and toks[i].kind != .eof) : (i += 1) {}
                        if (toks[i].kind == .comma) i += 1;
                    } else {
                        i += 1;
                    }
                }
                if (toks[i].kind == .rparen) i += 1;
            }
            var ret_type: []const u8 = "void";
            if (toks[i].kind == .colon and toks[i + 1].kind == .ident) {
                ret_type = toks[i + 1].text;
                i += 2;
            }
            try cases.append(allocator, .{
                .name = name_tok.text,
                .file_path = file_path,
                .line = name_tok.line,
                .dual_tier = pend.dual_tier,
                .max_fuel = pend.max_fuel,
                .max_alloc_bytes = pend.max_alloc_bytes,
                .is_property_test = pend.is_property_test,
                .property_runs = pend.property_runs,
                .ret_type = ret_type,
                .params = try params.toOwnedSlice(allocator),
            });
            pend = .{};
            continue;
        }
        if (pend.active and t.kind != .ident) {
            pend = .{};
        }
        i += 1;
    }

    return .{ .allocator = allocator, .tests = try cases.toOwnedSlice(allocator) };
}

pub const TestOutcome = struct {
    name: []const u8,
    file_path: []const u8,
    passed: bool,
    dual_tier: bool = false,
    is_property_test: bool = false,
    runs_executed: u32 = 1,
    fuel_consumed: u64 = 0,
    alloc_bytes: u64 = 0,
    seed: u64 = 0,
    counterexample: ?[]u8 = null,
    shrink_steps: usize = 0,
    failure_reason: ?[]u8 = null,

    pub fn deinit(self: *TestOutcome, allocator: std.mem.Allocator) void {
        if (self.counterexample) |c| allocator.free(c);
        if (self.failure_reason) |r| allocator.free(r);
    }
};

fn execVmOnce(
    allocator: std.mem.Allocator,
    mod: *rt.bytecode.VerifiedModule,
    fn_idx: usize,
    init_fids: []const [32]u8,
    raw_args: []const []const u8,
    fuel_limit: u64,
) !ExecutionMetrics {
    const runtime = try rt.core_rt.R06Runtime.create(allocator, 32 * 1024 * 1024, 65536);
    defer runtime.destroy();

    var call_args: std.ArrayListUnmanaged(rt.vm.TypedVal) = .empty;
    defer call_args.deinit(allocator);
    for (raw_args) |tok| {
        try call_args.append(allocator, try inspector.parseVmArgToken(runtime, tok));
    }

    runtime.gc.flushAotNurseryAccounting();
    const live_before = runtime.gc.stats.live_bytes;
    const young_before = runtime.gc.young_bytes;
    const obj_before = runtime.gc.next_id;

    var str_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer str_buf.deinit(allocator);
    const res = rt.vm.eval_bytecode_with_inits(
        runtime,
        mod,
        init_fids,
        mod.functions[fn_idx].function_id,
        call_args.items,
        &runtime.capabilities,
        .{
            .semantic_fuel = fuel_limit,
            .physical_instructions = @max(@as(u64, 10_000_000), fuel_limit *| 64),
            .use_superinstructions = true,
        },
        &str_buf,
    );
    runtime.gc.flushAotNurseryAccounting();
    const live_delta = runtime.gc.stats.live_bytes -| live_before;
    const young_delta = runtime.gc.young_bytes -| young_before;
    const obj_delta = runtime.gc.next_id -| obj_before;
    const est_obj_bytes = obj_delta * @sizeOf(rt.gc.GcObject);
    const alloc_bytes: u64 = @max(@max(live_delta, young_delta), est_obj_bytes);

    var trap_line: u32 = 0;
    if (res.status != .ok) {
        if (mod.lookupDebugLoc(res.fail_fn_idx, res.fail_pc)) |loc| trap_line = loc.line;
    }
    return .{
        .status = res.status,
        .val_tag = res.value.tag,
        .val_bits = res.value.payload,
        .bool_val = res.value.tag == .bool and res.value.payload != 0,
        .trap_code = res.code,
        .trap_line = trap_line,
        .fuel_consumed = res.fuel_consumed,
        .has_fuel = true,
        .alloc_bytes = alloc_bytes,
        .gc_alloc_count = res.gc_alloc_delta,
        .output_digest = fnv1a64(str_buf.items),
    };
}

fn parseAotJsonMetrics(allocator: std.mem.Allocator, stdout: []const u8) !ExecutionMetrics {
    const split = ju.splitStdoutJsonLine(stdout);
    const body = std.mem.trim(u8, split.json_line, " \t\r\n");
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        return .{ .status = .invalid_request, .trap_code = "aot-json-parse-error", .has_fuel = false };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .status = .invalid_request, .trap_code = "aot-json-invalid", .has_fuel = false };
    const o = parsed.value.object;
    const st_s = if (o.get("status")) |sv| (if (sv == .string) sv.string else "error") else "error";
    const status: rt.vm.OutcomeStatus = if (std.mem.eql(u8, st_s, "ok"))
        .ok
    else if (std.mem.eql(u8, st_s, "trap"))
        .trap
    else if (std.mem.eql(u8, st_s, "managed_exception") or std.mem.eql(u8, st_s, "exception"))
        .managed_exception
    else if (std.mem.eql(u8, st_s, "execution_abort"))
        .execution_abort
    else
        .invalid_request;
    const tag_num: u64 = if (o.get("tag")) |tv| (if (tv == .integer and tv.integer >= 0) @intCast(tv.integer) else 0) else 0;
    const tag: rt.bytecode.ValTag = std.enums.fromInt(rt.bytecode.ValTag, @as(u8, @truncate(tag_num))) orelse .@"undefined";
    const bool_val = if (o.get("bool")) |bv| (if (bv == .bool) bv.bool else false) else false;
    var val_bits: u64 = 0;
    switch (tag) {
        .bool => val_bits = if (bool_val) 1 else 0,
        .i32 => if (o.get("i32")) |iv| if (iv == .integer) {
            val_bits = @as(u32, @bitCast(@as(i32, @truncate(iv.integer))));
        },
        .u32 => if (o.get("u32")) |uv| if (uv == .integer) {
            val_bits = @as(u32, @truncate(@as(u64, @intCast(uv.integer))));
        },
        .i64 => if (o.get("i64Str")) |sv| if (sv == .string) {
            if (std.fmt.parseInt(i64, sv.string, 10)) |iv| val_bits = @bitCast(iv) else |_| {}
        },
        .u64 => if (o.get("u64Str")) |sv| if (sv == .string) {
            if (std.fmt.parseInt(u64, sv.string, 10)) |uv| val_bits = uv else |_| {}
        },
        .f32 => if (o.get("f32Bits")) |sv| if (sv == .string) {
            if (std.fmt.parseInt(u32, sv.string, 16)) |fb| val_bits = fb else |_| {}
        },
        .f64 => if (o.get("f64Bits")) |sv| if (sv == .string) {
            if (std.fmt.parseInt(u64, sv.string, 16)) |fb| val_bits = fb else |_| {}
        },
        else => {},
    }
    const fuel_val: ?u64 = if (o.get("fuelConsumed")) |fv| (if (fv == .integer and fv.integer >= 0) @intCast(fv.integer) else null) else null;
    const trap_line: u32 = if (o.get("trapLine")) |lv| (if (lv == .integer and lv.integer >= 0) @intCast(lv.integer) else 0) else 0;
    const out_str = if (o.get("str")) |sv| (if (sv == .string) sv.string else "") else "";
    var out_m = ExecutionMetrics{
        .status = status,
        .val_tag = tag,
        .val_bits = val_bits,
        .bool_val = bool_val,
        .trap_line = trap_line,
        .fuel_consumed = fuel_val orelse 0,
        .has_fuel = fuel_val != null,
        .output_digest = fnv1a64(out_str),
    };
    if (o.get("code")) |cv| {
        if (cv == .string) out_m.setTrapCodeCopy(cv.string);
    }
    return out_m;
}

fn execAotOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    entry: []const u8,
    raw_args: []const []const u8,
    fuel_limit: u64,
) !ExecutionMetrics {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ exe_path, "--entry", entry });
    var args_joined: ?[]u8 = null;
    defer if (args_joined) |aj| allocator.free(aj);
    if (raw_args.len > 0) {
        args_joined = try std.mem.join(allocator, ",", raw_args);
        try argv.appendSlice(allocator, &.{ "--args", args_joined.? });
    }
    const fuel_str = try std.fmt.allocPrint(allocator, "{d}", .{fuel_limit});
    defer allocator.free(fuel_str);
    try argv.appendSlice(allocator, &.{ "--fuel", fuel_str });

    var cap = try ju.runProcessCapture(allocator, io, argv.items, null, null);
    defer cap.deinit(allocator);
    return parseAotJsonMetrics(allocator, cap.stdout);
}

fn collectTestFilesAlloc(allocator: std.mem.Allocator, io: std.Io, abs_path: []const u8) ![][]u8 {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    if (std.mem.endsWith(u8, abs_path, ".ts")) {
        try out.append(allocator, try allocator.dupe(u8, abs_path));
        return out.toOwnedSlice(allocator);
    }
    var dir = std.Io.Dir.cwd().openDir(io, abs_path, .{ .iterate = true }) catch return out.toOwnedSlice(allocator);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".test.ts") or std.mem.endsWith(u8, entry.name, "_test.ts")) {
            try out.append(allocator, try std.fs.path.join(allocator, &.{ abs_path, entry.name }));
        }
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(allocator);
}

fn matchesFilter(tc: TestCase, filter: ?[]const u8) bool {
    const f = filter orelse return true;
    if (f.len == 0) return true;
    return std.mem.indexOf(u8, tc.name, f) != null or std.mem.indexOf(u8, tc.file_path, f) != null;
}

fn isCasePassing(m: ExecutionMetrics) bool {
    if (m.status != .ok) return false;
    if (m.val_tag == .bool and !m.bool_val) return false;
    return true;
}

fn runPropertyCase(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod: *rt.bytecode.VerifiedModule,
    fn_idx: usize,
    init_fids: []const [32]u8,
    aot_exe: ?[]const u8,
    tc: TestCase,
    base_seed: u64,
    runs: u32,
    fuel_limit: u64,
) !TestOutcome {
    var kinds: std.ArrayListUnmanaged(fuzz.FuzzParamKind) = .empty;
    defer kinds.deinit(allocator);
    for (tc.params) |p| {
        const k = p.fuzz_kind orelse return .{
            .name = tc.name,
            .file_path = tc.file_path,
            .passed = false,
            .is_property_test = true,
            .seed = base_seed,
            .failure_reason = try std.fmt.allocPrint(allocator, "unsupported @property_test parameter type '{s}' for '{s}'", .{ p.type_name, p.name }),
        };
        try kinds.append(allocator, k);
    }
    const first_is_seed = tc.params.len > 0 and std.mem.eql(u8, tc.params[0].name, "seed") and kinds.items[0] == .u64;

    const EvalCtx = struct {
        alloc: std.mem.Allocator,
        io: std.Io,
        mod: *rt.bytecode.VerifiedModule,
        fn_idx: usize,
        init_fids: []const [32]u8,
        aot_exe: ?[]const u8,
        fuel_mode: FuelCompareMode,
        tc: TestCase,
        fuel_limit: u64,
        in_shrink: bool = false,
        last_reason: ?[]u8 = null,
        last_metrics: ExecutionMetrics = .{ .status = .ok },

        fn evalFails(self: *@This(), vals: []const fuzz.FuzzVal) !bool {
            var cli_args = try self.alloc.alloc([]u8, vals.len);
            defer {
                for (cli_args) |s| self.alloc.free(s);
                self.alloc.free(cli_args);
            }
            for (vals, 0..) |v, vi| cli_args[vi] = try v.formatCliArgAlloc(self.alloc);
            const vm_m = try execVmOnce(self.alloc, self.mod, self.fn_idx, self.init_fids, cli_args, self.fuel_limit);
            if (!self.in_shrink) self.last_metrics = vm_m;
            if (!isCasePassing(vm_m)) {
                self.last_metrics = vm_m;
                if (self.last_reason) |old| self.alloc.free(old);
                self.last_reason = try std.fmt.allocPrint(self.alloc, "{s}", .{if (vm_m.status != .ok) vm_m.trap_code else "assertion_returned_false"});
                return true;
            }
            if (checkResourceThresholds(vm_m, self.tc.max_fuel, self.tc.max_alloc_bytes)) |viol| {
                self.last_metrics = vm_m;
                if (self.last_reason) |old| self.alloc.free(old);
                self.last_reason = try std.fmt.allocPrint(self.alloc, "{s}:{d}>{d}", .{ @tagName(viol.kind), viol.actual, viol.limit });
                return true;
            }
            if (self.aot_exe) |exe| {
                const aot_m = try execAotOnce(self.alloc, self.io, exe, self.tc.name, cli_args, self.fuel_limit);
                if (compareDualTier(vm_m, aot_m, self.fuel_mode)) |mm| {
                    self.last_metrics = vm_m;
                    if (self.last_reason) |old| self.alloc.free(old);
                    self.last_reason = try std.fmt.allocPrint(self.alloc, "dual_tier_{s}", .{@tagName(mm.kind)});
                    return true;
                }
            }
            return false;
        }
    };

    const aot_fuel_mode: FuelCompareMode = .aot_le_vm;
    var ctx = EvalCtx{
        .alloc = allocator,
        .io = io,
        .mod = mod,
        .fn_idx = fn_idx,
        .init_fids = init_fids,
        .aot_exe = aot_exe,
        .fuel_mode = aot_fuel_mode,
        .tc = tc,
        .fuel_limit = fuel_limit,
    };
    defer if (ctx.last_reason) |r| allocator.free(r);

    var peak_fuel: u64 = 0;
    var peak_alloc: u64 = 0;
    var r: u32 = 0;
    while (r < runs) : (r += 1) {
        const inputs = try fuzz.generateInputsAlloc(allocator, kinds.items, first_is_seed, base_seed, r);
        defer allocator.free(inputs);
        if (try ctx.evalFails(inputs)) {
            const orig_reason = if (ctx.last_reason) |lr| try allocator.dupe(u8, lr) else try allocator.dupe(u8, "property_failed");
            ctx.in_shrink = true;
            const shrunk = try fuzz.shrinkCounterexample(allocator, inputs, first_is_seed, &ctx, EvalCtx.evalFails);
            defer allocator.free(shrunk.minimal);
            const ce = try fuzz.formatArgsListAlloc(allocator, shrunk.minimal);
            return .{
                .name = tc.name,
                .file_path = tc.file_path,
                .passed = false,
                .dual_tier = aot_exe != null,
                .is_property_test = true,
                .runs_executed = r + 1,
                .fuel_consumed = ctx.last_metrics.fuel_consumed,
                .alloc_bytes = ctx.last_metrics.alloc_bytes,
                .seed = fuzz.deriveRunSeed(base_seed, r),
                .counterexample = ce,
                .shrink_steps = shrunk.shrink_steps,
                .failure_reason = orig_reason,
            };
        }
        peak_fuel = @max(peak_fuel, ctx.last_metrics.fuel_consumed);
        peak_alloc = @max(peak_alloc, ctx.last_metrics.alloc_bytes);
    }

    return .{
        .name = tc.name,
        .file_path = tc.file_path,
        .passed = true,
        .dual_tier = aot_exe != null,
        .is_property_test = true,
        .runs_executed = runs,
        .fuel_consumed = peak_fuel,
        .alloc_bytes = peak_alloc,
        .seed = base_seed,
    };
}

pub fn runTestCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.TestOpts,
) !u8 {
    const abs_target = try ju.resolvePathAlloc(allocator, io, opts.path);
    defer allocator.free(abs_target);
    if (!ju.fileExists(io, abs_target) and !ju.dirExists(io, abs_target)) {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc test: path not found '{s}'\n", .{opts.path});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    const files = try collectTestFilesAlloc(allocator, io, abs_target);
    defer {
        for (files) |f| allocator.free(f);
        allocator.free(files);
    }
    if (files.len == 0) {
        try ju.writeStderr(io, "tsfgc test: no .ts test files found\n");
        return 2;
    }

    var outcomes: std.ArrayListUnmanaged(TestOutcome) = .empty;
    defer {
        for (outcomes.items) |*o| o.deinit(allocator);
        outcomes.deinit(allocator);
    }
    var owned_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned_names.items) |s| allocator.free(s);
        owned_names.deinit(allocator);
    }

    const base_seed = opts.seed orelse fuzz.DEFAULT_SEED;
    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var aot_run_dir: ?[]u8 = null;
    defer if (aot_run_dir) |td| {
        std.Io.Dir.cwd().deleteTree(io, td) catch {};
        allocator.free(td);
    };

    var passed_count: usize = 0;
    var failed_count: usize = 0;

    for (files) |fpath| {
        const src = try ju.readFileAlloc(allocator, io, fpath, 8 * 1024 * 1024);
        defer allocator.free(src);
        var parsed = try parseTestFileAlloc(allocator, fpath, src);
        defer parsed.deinit();

        var selected: std.ArrayListUnmanaged(TestCase) = .empty;
        defer selected.deinit(allocator);
        var need_aot = false;
        for (parsed.tests) |tc| {
            if (!matchesFilter(tc, opts.filter)) continue;
            if (tc.dual_tier or opts.dual_tier) need_aot = true;
            try selected.append(allocator, tc);
        }
        if (selected.items.len == 0) continue;

        var deps_ctx = pkg_mod.discoverEnclosingProjectDeps(allocator, io, fpath) catch return 2;
        defer if (deps_ctx) |*d| d.deinit();

        var pending = try fe.beginCompile(.{
            .project_root = if (deps_ctx) |*d| d.project_root else std.fs.path.dirname(fpath),
            .root_file = fpath,
            .package_dts = if (deps_ctx) |*d| d.virtual_files else &.{},
            .prefer_binary_hir = true,
        });
        errdefer pending.deinit(allocator);
        if (pending.in_flight) bridge.preload();
        var fe_res = try fe.finishCompile(&pending);
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return 2;
        }

        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA | core_mod.EmitFlags.RELEASE_O2,
            .bytecode_version = 3,
        });
        defer core_out.deinit();
        if (core_out.status != 0 or core_out.bytecode.len == 0) {
            try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc test: bytecode compile failed\n");
            return 2;
        }
        var mod = try rt.bytecode.verifyAndPredecode(allocator, core_out.bytecode, null);
        defer mod.deinit();

        var init_fids: std.ArrayListUnmanaged([32]u8) = .empty;
        defer init_fids.deinit(allocator);
        for (mod.functions) |f| {
            if (compile_run.isNonEmptyModuleInit(&f)) try init_fids.append(allocator, f.function_id);
        }

        var aot_art: ?aot_mod.AotArtifact = null;
        defer if (aot_art) |*a| a.deinit();
        const aot_profile_name = "release-patchable";
        const fuel_mode: FuelCompareMode = if (std.mem.eql(u8, aot_profile_name, "release-patchable") or
            std.mem.eql(u8, aot_profile_name, "release") or
            std.mem.eql(u8, aot_profile_name, "release-lto")) .aot_le_vm else .exact;
        if (need_aot) {
            if (aot_run_dir == null) {
                const tb = try sdk.tempDirAlloc("tsfg-test");
                defer allocator.free(tb);
                const ts: u64 = @intCast(@max(@as(i96, 0), std.Io.Timestamp.now(io, .real).toNanoseconds()));
                aot_run_dir = try std.fmt.allocPrint(allocator, "{s}/run_{d}_{d}", .{ tb, ts, rt.platform.currentProcessId() });
                try std.Io.Dir.cwd().createDirPath(io, aot_run_dir.?);
            }
            aot_art = aot_mod.compileAotArtifact(allocator, io, sdk, &fe, &bridge, .{
                .ts_file = fpath,
                .entry = selected.items[0].name,
                .mode = "exe",
                .profile = aot_profile_name,
                .emit_pdb = false,
                .out_dir = aot_run_dir.?,
            }) catch null;
        }

        for (selected.items) |tc| {
            const name_copy = try allocator.dupe(u8, tc.name);
            try owned_names.append(allocator, name_copy);
            const file_copy = try allocator.dupe(u8, tc.file_path);
            try owned_names.append(allocator, file_copy);
            const fn_idx = compile_run.resolveEntryFnIndex(&mod, tc.name) orelse {
                try outcomes.append(allocator, .{
                    .name = name_copy,
                    .file_path = file_copy,
                    .passed = false,
                    .failure_reason = try allocator.dupe(u8, "exported_test_fn_not_found"),
                });
                failed_count += 1;
                continue;
            };
            const fuel_limit: u64 = if (tc.max_fuel) |mf| @max(mf *| 4, 100_000) else 1_000_000;
            const use_dual = tc.dual_tier or opts.dual_tier;
            if (use_dual and aot_art == null) {
                try outcomes.append(allocator, .{
                    .name = name_copy,
                    .file_path = file_copy,
                    .passed = false,
                    .dual_tier = true,
                    .failure_reason = try allocator.dupe(u8, "aot_compile_failed"),
                });
                failed_count += 1;
                continue;
            }
            const aot_exe: ?[]const u8 = if (use_dual) aot_art.?.out_path else null;
            var outcome: TestOutcome = undefined;
            if (tc.is_property_test) {
                const eff_runs = opts.runs orelse tc.property_runs;
                outcome = try runPropertyCase(allocator, io, &mod, fn_idx, init_fids.items, aot_exe, tc, base_seed, eff_runs, fuel_limit);
            } else {
                const vm_m = try execVmOnce(allocator, &mod, fn_idx, init_fids.items, &.{}, fuel_limit);
                var reason: ?[]u8 = null;
                if (!isCasePassing(vm_m)) {
                    reason = try std.fmt.allocPrint(allocator, "{s}", .{if (vm_m.status != .ok) vm_m.trap_code else "assertion_returned_false"});
                } else if (checkResourceThresholds(vm_m, tc.max_fuel, tc.max_alloc_bytes)) |viol| {
                    reason = try std.fmt.allocPrint(allocator, "{s}: actual={d} limit={d}", .{ @tagName(viol.kind), viol.actual, viol.limit });
                } else if (aot_exe) |exe| {
                    const aot_m = try execAotOnce(allocator, io, exe, tc.name, &.{}, fuel_limit);
                    if (compareDualTier(vm_m, aot_m, fuel_mode)) |mm| {
                        reason = try std.fmt.allocPrint(allocator, "dual_tier_{s}: vm={d} aot={d}", .{ @tagName(mm.kind), mm.vm_val, mm.aot_val });
                    }
                }
                outcome = .{
                    .name = name_copy,
                    .file_path = file_copy,
                    .passed = reason == null,
                    .dual_tier = use_dual,
                    .fuel_consumed = vm_m.fuel_consumed,
                    .alloc_bytes = vm_m.alloc_bytes,
                    .seed = base_seed,
                    .failure_reason = reason,
                };
            }
            outcome.name = name_copy;
            outcome.file_path = file_copy;
            if (outcome.passed) passed_count += 1 else failed_count += 1;
            try outcomes.append(allocator, outcome);
        }
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    if (opts.json) {
        try buf.print(allocator, "{{\"status\":\"{s}\",\"passed\":{d},\"failed\":{d},\"seed\":{d},\"tests\":[", .{
            if (failed_count == 0) "ok" else "fail", passed_count, failed_count, base_seed,
        });
        for (outcomes.items, 0..) |o, idx| {
            if (idx > 0) try buf.append(allocator, ',');
            try buf.appendSlice(allocator, "{\"name\":");
            try ju.appendJsonString(&buf, allocator, o.name);
            try buf.appendSlice(allocator, ",\"file\":");
            try ju.appendJsonString(&buf, allocator, o.file_path);
            try buf.print(allocator, ",\"passed\":{s},\"dualTier\":{s},\"property\":{s},\"runs\":{d},\"fuel\":{d},\"allocBytes\":{d},\"seed\":{d}", .{
                if (o.passed) "true" else "false",
                if (o.dual_tier) "true" else "false",
                if (o.is_property_test) "true" else "false",
                o.runs_executed,
                o.fuel_consumed,
                o.alloc_bytes,
                o.seed,
            });
            if (o.counterexample) |ce| {
                try buf.appendSlice(allocator, ",\"counterexample\":");
                try ju.appendJsonString(&buf, allocator, ce);
                try buf.print(allocator, ",\"shrinkSteps\":{d}", .{o.shrink_steps});
            }
            if (o.failure_reason) |r| {
                try buf.appendSlice(allocator, ",\"reason\":");
                try ju.appendJsonString(&buf, allocator, r);
            }
            try buf.append(allocator, '}');
        }
        try buf.appendSlice(allocator, "]}\n");
    } else {
        for (outcomes.items) |o| {
            try buf.print(allocator, "[{s}] {s} (fuel={d}, allocBytes={d}", .{
                if (o.passed) "PASS" else "FAIL", o.name, o.fuel_consumed, o.alloc_bytes,
            });
            if (o.is_property_test) try buf.print(allocator, ", runs={d}, seed={d}", .{ o.runs_executed, o.seed });
            try buf.append(allocator, ')');
            if (o.failure_reason) |r| try buf.print(allocator, " - {s}", .{r});
            if (o.counterexample) |ce| try buf.print(allocator, " [min counterexample: {s}, shrinks={d}, seed={d}]", .{ ce, o.shrink_steps, o.seed });
            try buf.append(allocator, '\n');
        }
        try buf.print(allocator, "Summary: {d} passed, {d} failed\n", .{ passed_count, failed_count });
    }
    try ju.writeStdout(io, buf.items);
    return if (failed_count == 0) 0 else 2;
}

test "cmd-test parses all test decorators and enforces fuel/alloc/dual-tier checks" {
    const alloc = std.testing.allocator;
    const src =
        \\// @test export function commentedOut(): void {}
        \\@test
        \\@max_fuel(1_000)
        \\@max_alloc_bytes(0)
        \\export function testZeroAlloc(): void {}
        \\@test_dual_tier
        \\export function testParity(): i32 { return 42; }
        \\@property_test(runs = 50)
        \\export function propCommutative(a: i32, b: i32): bool { return a + b === b + a; }
        \\@property_test({ runs: 75 })
        \\export function propObjStyle(x: u32): bool { return x >= 0; }
    ;
    var parsed = try parseTestFileAlloc(alloc, "sample.test.ts", src);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 4), parsed.tests.len);
    try std.testing.expectEqualStrings("testZeroAlloc", parsed.tests[0].name);
    try std.testing.expectEqual(@as(?u64, 1000), parsed.tests[0].max_fuel);
    try std.testing.expectEqual(@as(?u64, 0), parsed.tests[0].max_alloc_bytes);
    try std.testing.expect(parsed.tests[1].dual_tier);
    try std.testing.expect(parsed.tests[2].is_property_test);
    try std.testing.expectEqual(@as(u32, 50), parsed.tests[2].property_runs);
    try std.testing.expectEqual(@as(usize, 2), parsed.tests[2].params.len);
    try std.testing.expectEqual(@as(u32, 75), parsed.tests[3].property_runs);

    // Threshold enforcement
    const ok_m = ExecutionMetrics{ .status = .ok, .val_tag = .i32, .val_bits = 42, .fuel_consumed = 100, .alloc_bytes = 0 };
    try std.testing.expect(checkResourceThresholds(ok_m, 100, 0) == null);
    try std.testing.expectEqual(ThresholdViolationKind.max_fuel_exceeded, checkResourceThresholds(ok_m, 99, null).?.kind);
    const alloc_m = ExecutionMetrics{ .status = .ok, .fuel_consumed = 10, .alloc_bytes = 64 };
    try std.testing.expectEqual(ThresholdViolationKind.max_alloc_bytes_exceeded, checkResourceThresholds(alloc_m, null, 32).?.kind);

    // Dual-tier mismatch detection
    const aot_ok = ExecutionMetrics{ .status = .ok, .val_tag = .i32, .val_bits = 42, .fuel_consumed = 100 };
    try std.testing.expect(compareDualTier(ok_m, aot_ok, .exact) == null);
    const aot_bad_val = ExecutionMetrics{ .status = .ok, .val_tag = .i32, .val_bits = 99, .fuel_consumed = 100 };
    try std.testing.expectEqual(DualTierMismatchKind.value_bits_mismatch, compareDualTier(ok_m, aot_bad_val, .exact).?.kind);
    const aot_bad_fuel = ExecutionMetrics{ .status = .ok, .val_tag = .i32, .val_bits = 42, .fuel_consumed = 120 };
    try std.testing.expectEqual(DualTierMismatchKind.fuel_mismatch, compareDualTier(ok_m, aot_bad_fuel, .exact).?.kind);
    try std.testing.expectEqual(DualTierMismatchKind.fuel_mismatch, compareDualTier(ok_m, aot_bad_fuel, .aot_le_vm).?.kind);
    const aot_less_fuel = ExecutionMetrics{ .status = .ok, .val_tag = .i32, .val_bits = 42, .fuel_consumed = 80 };
    try std.testing.expect(compareDualTier(ok_m, aot_less_fuel, .aot_le_vm) == null);
    const vm_trap = ExecutionMetrics{ .status = .trap, .trap_code = "r01-t-div-zero", .trap_line = 12, .fuel_consumed = 5 };
    const aot_trap_diff = ExecutionMetrics{ .status = .trap, .trap_code = "r01-t-bounds", .trap_line = 12, .fuel_consumed = 5 };
    try std.testing.expectEqual(DualTierMismatchKind.trap_code_mismatch, compareDualTier(vm_trap, aot_trap_diff, .exact).?.kind);

    // Owned trap_code copy survives JSON deinit and matches VM trap code
    const aot_trap_json = "{\"status\":\"trap\",\"code\":\"r01-t-div-zero\",\"trapLine\":12,\"fuelConsumed\":5}\n";
    const parsed_aot = try parseAotJsonMetrics(alloc, aot_trap_json);
    try std.testing.expectEqualStrings("r01-t-div-zero", parsed_aot.trapCode());
    try std.testing.expect(compareDualTier(vm_trap, parsed_aot, .exact) == null);

    // End-to-end in-process execVmOnce check with synthetic TSFGR05B v3 bytecode
    var fn_id = [_]u8{0} ** 32;
    fn_id[0] = 0x55;
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 5 },
        .{ .op = .const_i32, .dst = 0, .imm32 = 42, .start = 6, .end = 10 },
        .{ .op = .ret, .a = 0, .start = 11, .end = 15 },
    };
    const fns = [_]rt.bytecode.RawFnSpec{.{ .function_id = fn_id, .param_count = 0, .reg_count = 1, .is_exported = true, .name = "testRet42", .ops = &ops }};
    const tbc = try rt.bytecode.encodeModule(alloc, .{
        .module_id = [_]u8{1} ** 32,
        .abi_hash = [_]u8{2} ** 32,
        .static_schema_hash = [_]u8{3} ** 32,
        .functions = &fns,
        .force_v3 = true,
    });
    defer alloc.free(tbc);
    var vmod = try rt.bytecode.verifyAndPredecode(alloc, tbc, null);
    defer vmod.deinit();
    const vm_res = try execVmOnce(alloc, &vmod, 0, &.{}, &.{}, 1000);
    try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, vm_res.status);
    try std.testing.expectEqual(@as(u64, 42), vm_res.val_bits);
    try std.testing.expectEqual(@as(u64, 1), vm_res.fuel_consumed);
    try std.testing.expectEqual(@as(u64, 0), vm_res.alloc_bytes);
    try std.testing.expect(checkResourceThresholds(vm_res, 1, 0) == null);
    try std.testing.expectEqual(ThresholdViolationKind.max_fuel_exceeded, checkResourceThresholds(vm_res, 0, 0).?.kind);
}
