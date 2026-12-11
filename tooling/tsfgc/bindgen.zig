// SPDX-License-Identifier: MIT
//! Native `tsfgc bindgen`: Zero-Node TypeScript Host Bridge -> C++ / C99 Binding Generator.
//! Parses standalone `.d.ts` files AND full host bridge `.ts` files (ignoring comments,
//! decorators, and non-declaration body statements) to emit strongly-typed RC3 host headers
//! calling `tsfg_engine_get_user_data`, `tsfg_rt_register_host_fn`, `tsfg_rt_alloc_string_utf8`,
//! `tsfg_rt_string_copy_utf8_lossy`, `tsfg_rt_scratch_span_bytes`, `tsfg_rt_byte_array_data`,
//! `tsfg_rt_array_copy_u8`, and `tsfg_val_helpers.h`.
const std = @import("std");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");

pub const HostType = enum {
    void,
    bool,
    u8,
    i8,
    u16,
    i16,
    i32,
    u32,
    i64,
    u64,
    f32,
    f64,
    string,
    vec2f,
    arr_u8,
    arr_u64,
    arr_i32,
    arr_u32,
    arr_i64,
    arr_f32,
    arr_f64,
    scratch_span_u8,
    read_scratch_span_u8,

    pub fn isScalarInt(self: HostType) bool {
        return switch (self) {
            .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64 => true,
            else => false,
        };
    }

    pub fn isUnsigned(self: HostType) bool {
        return switch (self) {
            .u8, .u16, .u32, .u64 => true,
            else => false,
        };
    }

    pub fn is64Bit(self: HostType) bool {
        return self == .i64 or self == .u64;
    }

    pub fn isFloat(self: HostType) bool {
        return self == .f32 or self == .f64;
    }

    pub fn cTypeName(self: HostType) []const u8 {
        return switch (self) {
            .void => "void",
            .bool => "bool",
            .u8 => "uint8_t",
            .i8 => "int8_t",
            .u16 => "uint16_t",
            .i16 => "int16_t",
            .i32 => "int32_t",
            .u32 => "uint32_t",
            .i64 => "int64_t",
            .u64 => "uint64_t",
            .f32 => "float",
            .f64 => "double",
            .string => "const char*",
            .vec2f => "TsfgVec2f",
            .arr_u8 => "const uint8_t*",
            .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => "void*",
            .scratch_span_u8, .read_scratch_span_u8 => "const uint8_t*",
        };
    }
};

pub const ConstDecl = struct {
    name: []const u8,
    ty: ?HostType,
    raw_value: []const u8,
    is_negative: bool = false,
    is_float: bool = false,
    is_bool: bool = false,
    is_hex: bool = false,
};

pub const EnumMember = struct {
    name: []const u8,
    value: i64,
    raw_value: ?[]const u8 = null,
};

pub const EnumDecl = struct {
    name: []const u8,
    members: []EnumMember,
};

pub const ParamDecl = struct {
    name: []const u8,
    ty: HostType,
};

pub const FnDecl = struct {
    name: []const u8,
    params: []ParamDecl,
    ret: HostType,
};

pub const ParsedSpec = struct {
    allocator: std.mem.Allocator,
    consts: []ConstDecl,
    enums: []EnumDecl,
    functions: []FnDecl,

    pub fn deinit(self: *ParsedSpec) void {
        self.allocator.free(self.consts);
        for (self.enums) |e| {
            self.allocator.free(e.members);
        }
        self.allocator.free(self.enums);
        for (self.functions) |f| {
            self.allocator.free(f.params);
        }
        self.allocator.free(self.functions);
        self.* = undefined;
    }
};

const TokKind = enum {
    ident,
    number,
    string,
    decorator,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    langle,
    rangle,
    colon,
    semi,
    comma,
    eq,
    minus,
    plus,
    other,
    eof,
};

const Token = struct {
    kind: TokKind,
    text: []const u8,
    line: u32,
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}

fn isIdentContinue(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

fn tokenizeAlloc(allocator: std.mem.Allocator, src_raw: []const u8) ![]Token {
    // Strip UTF-8 BOM if present
    const src = if (src_raw.len >= 3 and src_raw[0] == 0xEF and src_raw[1] == 0xBB and src_raw[2] == 0xBF)
        src_raw[3..]
    else
        src_raw;

    var tokens: std.ArrayListUnmanaged(Token) = .empty;
    errdefer tokens.deinit(allocator);

    var i: usize = 0;
    var line: u32 = 1;
    while (i < src.len) {
        const c = src[i];
        // Whitespace
        if (c == ' ' or c == '\t' or c == '\r' or c == 0x0b or c == 0x0c) {
            i += 1;
            continue;
        }
        if (c == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        // Line comment //
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        // Block comment /* ... */
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len) {
                if (src[i] == '\n') line += 1;
                if (src[i] == '*' and src[i + 1] == '/') {
                    i += 2;
                    break;
                }
                i += 1;
            } else {
                i = src.len;
            }
            continue;
        }
        // String literals "..." or '...'
        if (c == '"' or c == '\'') {
            const quote = c;
            const start = i;
            const tok_line = line;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    if (src[i + 1] == '\n') line += 1;
                    i += 2;
                    continue;
                }
                if (src[i] == '\n') line += 1;
                if (src[i] == quote) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            try tokens.append(allocator, .{ .kind = .string, .text = src[start..i], .line = tok_line });
            continue;
        }
        // Template literal `...`
        if (c == '`') {
            const start = i;
            const tok_line = line;
            i += 1;
            var interp_depth: u32 = 0;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    if (src[i + 1] == '\n') line += 1;
                    i += 2;
                    continue;
                }
                if (src[i] == '\n') line += 1;
                if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    interp_depth += 1;
                    i += 2;
                    continue;
                }
                if (interp_depth > 0) {
                    if (src[i] == '{') {
                        interp_depth += 1;
                    } else if (src[i] == '}') {
                        interp_depth -= 1;
                    }
                    i += 1;
                    continue;
                }
                if (src[i] == '`') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            try tokens.append(allocator, .{ .kind = .string, .text = src[start..i], .line = tok_line });
            continue;
        }
        // Decorator @ident
        if (c == '@') {
            const start = i;
            const tok_line = line;
            i += 1;
            while (i < src.len and isIdentContinue(src[i])) : (i += 1) {}
            try tokens.append(allocator, .{ .kind = .decorator, .text = src[start..i], .line = tok_line });
            continue;
        }
        // Identifier or keyword
        if (isIdentStart(c)) {
            const start = i;
            const tok_line = line;
            i += 1;
            while (i < src.len and isIdentContinue(src[i])) : (i += 1) {}
            try tokens.append(allocator, .{ .kind = .ident, .text = src[start..i], .line = tok_line });
            continue;
        }
        // Number literal (hex/bin/oct/dec/float)
        if ((c >= '0' and c <= '9') or (c == '.' and i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9')) {
            const start = i;
            const tok_line = line;
            if (c == '0' and i + 1 < src.len and (src[i + 1] == 'x' or src[i + 1] == 'X' or
                src[i + 1] == 'b' or src[i + 1] == 'B' or src[i + 1] == 'o' or src[i + 1] == 'O'))
            {
                i += 2;
                while (i < src.len and (std.ascii.isHex(src[i]) or src[i] == '_')) : (i += 1) {}
            } else {
                while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                if (i < src.len and src[i] == '.') {
                    i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
                if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                    i += 1;
                    if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
            }
            try tokens.append(allocator, .{ .kind = .number, .text = src[start..i], .line = tok_line });
            continue;
        }
        // Single-char punctuation
        const kind: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            '<' => .langle,
            '>' => .rangle,
            ':' => .colon,
            ';' => .semi,
            ',' => .comma,
            '=' => .eq,
            '-' => .minus,
            '+' => .plus,
            else => .other,
        };
        try tokens.append(allocator, .{ .kind = kind, .text = src[i .. i + 1], .line = line });
        i += 1;
    }
    try tokens.append(allocator, .{ .kind = .eof, .text = "", .line = line });
    return tokens.toOwnedSlice(allocator);
}

const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    error_msg: ?[]u8 = null,

    fn peek(self: *const Parser) Token {
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        const idx = self.pos + offset;
        if (idx >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[idx];
    }

    fn advance(self: *Parser) Token {
        const t = self.tokens[self.pos];
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return t;
    }

    fn isIdent(tok: Token, name: []const u8) bool {
        return tok.kind == .ident and std.mem.eql(u8, tok.text, name);
    }

    fn fail(self: *Parser, line: u32, comptime fmt: []const u8, args: anytype) error{ ParseError, OutOfMemory } {
        if (self.error_msg) |old| self.allocator.free(old);
        const detail = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(detail);
        self.error_msg = try std.fmt.allocPrint(self.allocator, "line {d}: {s}", .{ line, detail });
        return error.ParseError;
    }

    fn skipBalanced(self: *Parser, open_k: TokKind, close_k: TokKind) void {
        if (self.peek().kind != open_k) return;
        _ = self.advance();
        var depth: usize = 1;
        while (self.peek().kind != .eof and depth > 0) {
            const k = self.advance().kind;
            if (k == open_k) {
                depth += 1;
            } else if (k == close_k) {
                depth -= 1;
            }
        }
    }

    fn skipDecorators(self: *Parser) void {
        while (self.peek().kind == .decorator) {
            _ = self.advance();
            if (self.peek().kind == .lparen) {
                self.skipBalanced(.lparen, .rparen);
            }
        }
    }

    fn skipToStmtEnd(self: *Parser) void {
        while (self.peek().kind != .eof) {
            const k = self.peek().kind;
            if (k == .semi) {
                _ = self.advance();
                return;
            }
            if (k == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
                return;
            }
            if (k == .lparen) {
                self.skipBalanced(.lparen, .rparen);
                continue;
            }
            if (k == .lbracket) {
                self.skipBalanced(.lbracket, .rbracket);
                continue;
            }
            _ = self.advance();
        }
    }

    fn parseType(self: *Parser) !HostType {
        const tok = self.peek();
        if (tok.kind != .ident) {
            return self.fail(tok.line, "expected type name, got '{s}'", .{tok.text});
        }
        _ = self.advance();

        // Generic span / array types: ScratchSpan<u8>, ReadScratchSpan<u8>, Array<T>
        if (std.mem.eql(u8, tok.text, "ScratchSpan") or std.mem.eql(u8, tok.text, "ReadScratchSpan")) {
            const is_read = std.mem.eql(u8, tok.text, "ReadScratchSpan");
            if (self.peek().kind != .langle) {
                return self.fail(self.peek().line, "expected '<u8>' after '{s}'", .{tok.text});
            }
            _ = self.advance();
            const inner = self.peek();
            if (!isIdent(inner, "u8")) {
                return self.fail(inner.line, "unsupported scratch span element type '{s}' (expected 'u8')", .{inner.text});
            }
            _ = self.advance();
            if (self.peek().kind != .rangle) {
                return self.fail(self.peek().line, "expected '>' closing '{s}<u8>'", .{tok.text});
            }
            _ = self.advance();
            return if (is_read) .read_scratch_span_u8 else .scratch_span_u8;
        }

        if (std.mem.eql(u8, tok.text, "Array")) {
            if (self.peek().kind != .langle) {
                return self.fail(self.peek().line, "expected '<T>' after 'Array'", .{});
            }
            _ = self.advance();
            const elem = try self.parseType();
            if (self.peek().kind != .rangle) {
                return self.fail(self.peek().line, "expected '>' closing Array<T>", .{});
            }
            _ = self.advance();
            return switch (elem) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => self.fail(tok.line, "unsupported Array element type", .{}),
            };
        }

        const base: HostType = if (std.mem.eql(u8, tok.text, "void"))
            .void
        else if (std.mem.eql(u8, tok.text, "bool") or std.mem.eql(u8, tok.text, "boolean"))
            .bool
        else if (std.mem.eql(u8, tok.text, "u8"))
            .u8
        else if (std.mem.eql(u8, tok.text, "i8"))
            .i8
        else if (std.mem.eql(u8, tok.text, "u16"))
            .u16
        else if (std.mem.eql(u8, tok.text, "i16"))
            .i16
        else if (std.mem.eql(u8, tok.text, "i32"))
            .i32
        else if (std.mem.eql(u8, tok.text, "u32"))
            .u32
        else if (std.mem.eql(u8, tok.text, "i64"))
            .i64
        else if (std.mem.eql(u8, tok.text, "u64"))
            .u64
        else if (std.mem.eql(u8, tok.text, "f32"))
            .f32
        else if (std.mem.eql(u8, tok.text, "f64"))
            .f64
        else if (std.mem.eql(u8, tok.text, "string"))
            .string
        else if (std.mem.eql(u8, tok.text, "Vec2f"))
            .vec2f
        else
            return self.fail(tok.line, "unsupported host type '{s}'", .{tok.text});

        // Optional array suffix `[]`
        if (self.peek().kind == .lbracket and self.peekAt(1).kind == .rbracket) {
            _ = self.advance();
            _ = self.advance();
            return switch (base) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => self.fail(tok.line, "unsupported array type '{s}[]'", .{tok.text}),
            };
        }
        return base;
    }

    fn parseDeclareFunction(self: *Parser) !FnDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) {
            return self.fail(name_tok.line, "expected function name after 'declare function'", .{});
        }
        _ = self.advance();

        if (self.peek().kind != .lparen) {
            return self.fail(self.peek().line, "expected '(' after function name '{s}'", .{name_tok.text});
        }
        _ = self.advance();

        var params: std.ArrayListUnmanaged(ParamDecl) = .empty;
        errdefer params.deinit(self.allocator);

        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            const pname = self.peek();
            if (pname.kind != .ident) {
                return self.fail(pname.line, "expected parameter name in '{s}', got '{s}'", .{ name_tok.text, pname.text });
            }
            _ = self.advance();
            if (self.peek().kind != .colon) {
                return self.fail(self.peek().line, "expected ':' after parameter '{s}' in '{s}'", .{ pname.text, name_tok.text });
            }
            _ = self.advance();
            const ptype = try self.parseType();
            try params.append(self.allocator, .{ .name = pname.text, .ty = ptype });
            if (self.peek().kind == .comma) {
                _ = self.advance();
            } else {
                break;
            }
        }
        if (self.peek().kind != .rparen) {
            return self.fail(self.peek().line, "expected ')' closing parameters of '{s}'", .{name_tok.text});
        }
        _ = self.advance();

        var ret: HostType = .void;
        if (self.peek().kind == .colon) {
            _ = self.advance();
            ret = try self.parseType();
        }
        if (self.peek().kind == .semi) {
            _ = self.advance();
        }
        return .{
            .name = name_tok.text,
            .params = try params.toOwnedSlice(self.allocator),
            .ret = ret,
        };
    }

    fn parseExportConst(self: *Parser) !?ConstDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) {
            self.skipToStmtEnd();
            return null;
        }
        _ = self.advance();

        var explicit_ty: ?HostType = null;
        if (self.peek().kind == .colon) {
            _ = self.advance();
            explicit_ty = self.parseType() catch {
                // Non-primitive exported const type (e.g. object/record) — ignore gracefully
                if (self.error_msg) |m| {
                    self.allocator.free(m);
                    self.error_msg = null;
                }
                self.skipToStmtEnd();
                return null;
            };
        }

        if (self.peek().kind != .eq) {
            self.skipToStmtEnd();
            return null;
        }
        _ = self.advance();

        var is_negative = false;
        if (self.peek().kind == .minus) {
            is_negative = true;
            _ = self.advance();
        } else if (self.peek().kind == .plus) {
            _ = self.advance();
        }

        const val_tok = self.peek();
        if (val_tok.kind == .number) {
            // Check next token: must be `;` or EOF or a new top-level keyword (not an operator like `+` or `(`)
            const after = self.peekAt(1);
            if (after.kind != .semi and after.kind != .eof and after.kind != .ident and after.kind != .decorator) {
                self.skipToStmtEnd();
                return null;
            }
            _ = self.advance();
            if (self.peek().kind == .semi) _ = self.advance();
            const is_hex = val_tok.text.len >= 2 and val_tok.text[0] == '0' and
                (val_tok.text[1] == 'x' or val_tok.text[1] == 'X');
            const is_bin_or_oct = val_tok.text.len >= 2 and val_tok.text[0] == '0' and
                (val_tok.text[1] == 'b' or val_tok.text[1] == 'B' or val_tok.text[1] == 'o' or val_tok.text[1] == 'O');
            const is_float = !is_hex and !is_bin_or_oct and (std.mem.indexOfAny(u8, val_tok.text, ".eE") != null);
            return ConstDecl{
                .name = name_tok.text,
                .ty = explicit_ty,
                .raw_value = val_tok.text,
                .is_negative = is_negative,
                .is_float = is_float,
                .is_bool = false,
                .is_hex = is_hex,
            };
        }
        if (!is_negative and val_tok.kind == .ident and
            (std.mem.eql(u8, val_tok.text, "true") or std.mem.eql(u8, val_tok.text, "false")))
        {
            _ = self.advance();
            if (self.peek().kind == .semi) _ = self.advance();
            return ConstDecl{
                .name = name_tok.text,
                .ty = explicit_ty orelse .bool,
                .raw_value = val_tok.text,
                .is_bool = true,
            };
        }

        // Non-literal exported const (e.g. function call, array, object) — skip cleanly
        self.skipToStmtEnd();
        return null;
    }

    fn parseIntLiteral(raw: []const u8, negative: bool) !i64 {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        for (raw) |c| {
            if (c == '_') continue;
            if (len >= buf.len) return error.Overflow;
            buf[len] = c;
            len += 1;
        }
        const cleaned = buf[0..len];
        const mag = std.fmt.parseInt(u64, cleaned, 0) catch return error.InvalidLiteral;
        if (negative) {
            if (mag == 9223372036854775808) return std.math.minInt(i64);
            if (mag > 9223372036854775807) return error.Overflow;
            return -@as(i64, @intCast(mag));
        }
        if (mag > 9223372036854775807) return error.Overflow;
        return @intCast(mag);
    }

    fn parseExportEnum(self: *Parser) !EnumDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) {
            return self.fail(name_tok.line, "expected enum name after 'export enum'", .{});
        }
        _ = self.advance();
        if (self.peek().kind != .lbrace) {
            return self.fail(self.peek().line, "expected '{{' opening enum '{s}'", .{name_tok.text});
        }
        _ = self.advance();

        var members: std.ArrayListUnmanaged(EnumMember) = .empty;
        errdefer members.deinit(self.allocator);
        var next_val: i64 = 0;

        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            const mname = self.peek();
            if (mname.kind != .ident) {
                return self.fail(mname.line, "expected enum member name in '{s}', got '{s}'", .{ name_tok.text, mname.text });
            }
            _ = self.advance();

            var val = next_val;
            var raw_opt: ?[]const u8 = null;
            if (self.peek().kind == .eq) {
                _ = self.advance();
                var neg = false;
                if (self.peek().kind == .minus) {
                    neg = true;
                    _ = self.advance();
                } else if (self.peek().kind == .plus) {
                    _ = self.advance();
                }
                const vtok = self.peek();
                if (vtok.kind != .number) {
                    return self.fail(vtok.line, "expected numeric initializer for enum member '{s}.{s}'", .{ name_tok.text, mname.text });
                }
                _ = self.advance();
                val = parseIntLiteral(vtok.text, neg) catch {
                    return self.fail(vtok.line, "invalid integer literal '{s}' in enum '{s}.{s}'", .{ vtok.text, name_tok.text, mname.text });
                };
                if (!neg and vtok.text.len >= 2 and vtok.text[0] == '0' and (vtok.text[1] == 'x' or vtok.text[1] == 'X')) {
                    raw_opt = vtok.text;
                }
            }
            try members.append(self.allocator, .{
                .name = mname.text,
                .value = val,
                .raw_value = raw_opt,
            });
            next_val = val + 1;

            if (self.peek().kind == .comma) {
                _ = self.advance();
            }
        }
        if (self.peek().kind != .rbrace) {
            return self.fail(self.peek().line, "expected '}}' closing enum '{s}'", .{name_tok.text});
        }
        _ = self.advance();

        return .{
            .name = name_tok.text,
            .members = try members.toOwnedSlice(self.allocator),
        };
    }

    fn parseAll(self: *Parser) !ParsedSpec {
        var consts: std.ArrayListUnmanaged(ConstDecl) = .empty;
        errdefer consts.deinit(self.allocator);
        var enums: std.ArrayListUnmanaged(EnumDecl) = .empty;
        errdefer {
            for (enums.items) |e| self.allocator.free(e.members);
            enums.deinit(self.allocator);
        }
        var functions: std.ArrayListUnmanaged(FnDecl) = .empty;
        errdefer {
            for (functions.items) |f| self.allocator.free(f.params);
            functions.deinit(self.allocator);
        }

        while (self.peek().kind != .eof) {
            self.skipDecorators();
            const tok = self.peek();
            if (tok.kind == .eof) break;
            if (tok.kind == .semi) {
                _ = self.advance();
                continue;
            }
            if (tok.kind == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
                continue;
            }
            if (isIdent(tok, "export")) {
                _ = self.advance();
                self.skipDecorators();
                const next = self.peek();
                if (isIdent(next, "declare") and isIdent(self.peekAt(1), "function")) {
                    _ = self.advance();
                    _ = self.advance();
                    try functions.append(self.allocator, try self.parseDeclareFunction());
                } else if (isIdent(next, "const") and isIdent(self.peekAt(1), "enum")) {
                    _ = self.advance();
                    _ = self.advance();
                    try enums.append(self.allocator, try self.parseExportEnum());
                } else if (isIdent(next, "const")) {
                    _ = self.advance();
                    if (try self.parseExportConst()) |cdecl| {
                        try consts.append(self.allocator, cdecl);
                    }
                } else if (isIdent(next, "enum")) {
                    _ = self.advance();
                    try enums.append(self.allocator, try self.parseExportEnum());
                }
                continue;
            }
            if (isIdent(tok, "declare") and isIdent(self.peekAt(1), "function")) {
                _ = self.advance();
                _ = self.advance();
                try functions.append(self.allocator, try self.parseDeclareFunction());
                continue;
            }
            _ = self.advance();
        }

        return .{
            .allocator = self.allocator,
            .consts = try consts.toOwnedSlice(self.allocator),
            .enums = try enums.toOwnedSlice(self.allocator),
            .functions = try functions.toOwnedSlice(self.allocator),
        };
    }
};

pub const ParseOutcome = union(enum) {
    ok: ParsedSpec,
    err: []u8,
};

pub fn parseHostSourceAlloc(allocator: std.mem.Allocator, source: []const u8) !ParseOutcome {
    const tokens = try tokenizeAlloc(allocator, source);
    defer allocator.free(tokens);

    var parser = Parser{
        .allocator = allocator,
        .tokens = tokens,
    };
    const spec = parser.parseAll() catch |err| switch (err) {
        error.ParseError => {
            const msg = parser.error_msg orelse try allocator.dupe(u8, "parse error");
            return .{ .err = msg };
        },
        else => |e| {
            if (parser.error_msg) |m| allocator.free(m);
            return e;
        },
    };
    return .{ .ok = spec };
}

fn isCKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "auto",     "break",    "case",      "char",     "const",    "continue",
        "default",  "do",       "double",    "else",     "enum",     "extern",
        "float",    "for",      "goto",      "if",       "inline",   "int",
        "long",     "register", "restrict",  "return",   "short",    "signed",
        "sizeof",   "static",   "struct",    "switch",   "typedef",  "union",
        "unsigned", "void",     "volatile",  "while",    "class",    "namespace",
        "template", "typename", "new",       "delete",   "operator", "private",
        "public",   "protected", "virtual",  "override", "final",    "this",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn appendSanitizedIdent(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    try out.appendSlice(allocator, name);
    if (isCKeyword(name)) try out.append(allocator, '_');
}

fn inferConstType(c: ConstDecl) HostType {
    if (c.ty) |t| return t;
    if (c.is_bool) return .bool;
    if (c.is_float) return .f64;
    if (c.is_negative) return .i32;
    return .u32;
}

fn appendCleanedNumeric(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, raw: []const u8) !void {
    for (raw) |ch| {
        if (ch != '_') try out.append(allocator, ch);
    }
}

fn appendConstLiteral(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, c: ConstDecl, ty: HostType) !void {
    if (c.is_bool) {
        try out.appendSlice(allocator, c.raw_value);
        return;
    }
    if (c.is_negative) try out.append(allocator, '-');

    const is_bin = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'b' or c.raw_value[1] == 'B');
    const is_oct = c.raw_value.len >= 3 and c.raw_value[0] == '0' and (c.raw_value[1] == 'o' or c.raw_value[1] == 'O');
    var normalized_int = false;
    if (is_bin or is_oct or (c.is_hex and ty.isFloat())) {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        for (c.raw_value[2..]) |ch| {
            if (ch == '_') continue;
            if (len < buf.len) {
                buf[len] = ch;
                len += 1;
            }
        }
        const base: u8 = if (is_bin) 2 else if (is_oct) 8 else 16;
        if (std.fmt.parseInt(u64, buf[0..len], base)) |val| {
            if (ty.isFloat()) {
                try out.print(allocator, "{d}", .{val});
            } else if (is_bin) {
                try out.print(allocator, "0x{x}", .{val});
            } else {
                try out.print(allocator, "{d}", .{val});
            }
            normalized_int = true;
        } else |_| {}
    }
    if (!normalized_int) {
        try appendCleanedNumeric(out, allocator, c.raw_value);
    }

    if (ty == .f32) {
        if (!c.is_float) try out.appendSlice(allocator, ".0f") else try out.append(allocator, 'f');
    } else if (ty == .f64) {
        if (!c.is_float) try out.appendSlice(allocator, ".0");
    } else if (ty == .u64) {
        try out.appendSlice(allocator, "ULL");
    } else if (ty == .i64) {
        try out.appendSlice(allocator, "LL");
    } else if (ty.isUnsigned()) {
        try out.append(allocator, 'u');
    }
}

fn appendPrefixVariants(
    allocator: std.mem.Allocator,
    raw_prefix: ?[]const u8,
) !struct { snake: []u8, pascal: []u8, upper: []u8 } {
    const base = std.mem.trimEnd(u8, raw_prefix orelse "tsfg", "_");
    const effective = if (base.len > 0) base else "tsfg";

    var snake: std.ArrayListUnmanaged(u8) = .empty;
    errdefer snake.deinit(allocator);
    var pascal: std.ArrayListUnmanaged(u8) = .empty;
    errdefer pascal.deinit(allocator);
    var upper: std.ArrayListUnmanaged(u8) = .empty;
    errdefer upper.deinit(allocator);

    var cap_next = true;
    for (effective) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try snake.append(allocator, std.ascii.toLower(ch));
            try upper.append(allocator, std.ascii.toUpper(ch));
            if (cap_next) {
                try pascal.append(allocator, std.ascii.toUpper(ch));
                cap_next = false;
            } else {
                try pascal.append(allocator, ch);
            }
        } else {
            try snake.append(allocator, '_');
            try upper.append(allocator, '_');
            cap_next = true;
        }
    }
    return .{
        .snake = try snake.toOwnedSlice(allocator),
        .pascal = try pascal.toOwnedSlice(allocator),
        .upper = try upper.toOwnedSlice(allocator),
    };
}

/// Generate a self-contained C++20/17 header for `tsfgc bindgen --lang cpp`.
pub fn generateCppHeaderAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    namespace: ?[]const u8,
    class_name: ?[]const u8,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const cls = class_name orelse "HostBindings";

    try out.appendSlice(allocator, "// SPDX-License-Identifier: MIT\n");
    try out.print(allocator, "// Auto-generated by `tsfgc bindgen --lang cpp` from {s}. DO NOT EDIT.\n", .{input_label});
    try out.appendSlice(allocator, "#pragma once\n\n");
    try out.appendSlice(allocator, "#include <cstddef>\n");
    try out.appendSlice(allocator, "#include <cstdint>\n");
    try out.appendSlice(allocator, "#include <cstring>\n");
    try out.appendSlice(allocator, "#include <string>\n");
    try out.appendSlice(allocator, "#include <string_view>\n");
    try out.appendSlice(allocator, "#include <vector>\n\n");
    try out.appendSlice(allocator, "#include \"tsfg_runtime.h\"\n");
    try out.appendSlice(allocator, "#include \"tsfg_val_helpers.h\"\n\n");

    // Open optional nested namespace(s) (split on "::")
    var ns_parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ns_parts.deinit(allocator);
    if (namespace) |ns_raw| {
        const trimmed = std.mem.trim(u8, ns_raw, " \t:");
        if (trimmed.len > 0) {
            var it = std.mem.splitSequence(u8, trimmed, "::");
            while (it.next()) |seg| {
                if (seg.len > 0) {
                    try ns_parts.append(allocator, seg);
                    try out.print(allocator, "namespace {s} {{\n", .{seg});
                }
            }
            try out.append(allocator, '\n');
        }
    }

    // Exported constants
    if (spec.consts.len > 0) {
        try out.appendSlice(allocator, "// Shared constants\n");
        for (spec.consts) |c| {
            const ty = inferConstType(c);
            try out.print(allocator, "constexpr {s} {s} = ", .{ ty.cTypeName(), c.name });
            try appendConstLiteral(&out, allocator, c, ty);
            try out.appendSlice(allocator, ";\n");
        }
        try out.append(allocator, '\n');
    }

    // Exported enums
    if (spec.enums.len > 0) {
        try out.appendSlice(allocator, "// Shared enums\n");
        for (spec.enums) |e| {
            try out.print(allocator, "namespace {s} {{\n", .{e.name});
            for (e.members) |m| {
                if (m.raw_value) |rv| {
                    try out.print(allocator, "constexpr int32_t {s} = ", .{m.name});
                    try appendCleanedNumeric(&out, allocator, rv);
                    try out.appendSlice(allocator, ";\n");
                } else {
                    try out.print(allocator, "constexpr int32_t {s} = {d};\n", .{ m.name, m.value });
                }
            }
            try out.print(allocator, "}} // namespace {s}\n\n", .{e.name});
        }
    }

    // Helper value types
    try out.appendSlice(allocator, "using Vec2f = ::TsfgVec2f;\n\n");
    try out.appendSlice(allocator, "struct ByteSlice {\n");
    try out.appendSlice(allocator, "    const uint8_t* data = nullptr;\n");
    try out.appendSlice(allocator, "    uint32_t len = 0;\n");
    try out.appendSlice(allocator, "};\n\n");

    // HostBindings template
    try out.print(allocator, "template <typename Host>\nstruct {s} {{\n", .{cls});
    try out.print(allocator, "    static constexpr uint32_t kFunctionCount = {d}u;\n\n", .{spec.functions.len});

    // Unmarshaling helpers (stack fast-path + heap fallback)
    try out.appendSlice(allocator,
        \\    struct StringArg {
        \\        char stack_buf[256];
        \\        std::string heap_buf;
        \\        std::string_view view;
        \\
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            if (args == nullptr || idx >= argc || args[idx].tag != TSFG_TAG_STRING || args[idx].payload == 0) {
        \\                view = std::string_view();
        \\                return;
        \\            }
        \\            void* s = tsfg_val_as_ptr(args[idx]);
        \\            if (!s) {
        \\                view = std::string_view();
        \\                return;
        \\            }
        \\            const size_t need = tsfg_rt_string_copy_utf8_lossy(
        \\                s, reinterpret_cast<uint8_t*>(stack_buf), sizeof(stack_buf));
        \\            if (need <= sizeof(stack_buf)) {
        \\                view = std::string_view(stack_buf, need);
        \\            } else {
        \\                heap_buf.resize(need);
        \\                tsfg_rt_string_copy_utf8_lossy(
        \\                    s, reinterpret_cast<uint8_t*>(heap_buf.data()), need);
        \\                view = std::string_view(heap_buf.data(), need);
        \\            }
        \\        }
        \\    };
        \\
        \\    struct ByteArrayArg {
        \\        uint8_t stack_buf[4096];
        \\        std::vector<uint8_t> heap_buf;
        \\        ByteSlice slice;
        \\
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            slice = ByteSlice{nullptr, 0u};
        \\            if (args == nullptr || idx >= argc || (args[idx].tag != TSFG_TAG_ARRAY && args[idx].tag != TSFG_TAG_SPAN) || args[idx].payload == 0) {
        \\                return;
        \\            }
        \\            void* arr = tsfg_val_as_ptr(args[idx]);
        \\            if (!arr) return;
        \\            uint32_t direct_len = 0u;
        \\            const uint8_t* direct = tsfg_rt_byte_array_data(arr, &direct_len);
        \\            if (direct != nullptr) {
        \\                slice = ByteSlice{direct, direct_len};
        \\                return;
        \\            }
        \\            const size_t total = tsfg_rt_array_copy_u8(arr, stack_buf, sizeof(stack_buf));
        \\            if (total == 0) return;
        \\            if (total <= sizeof(stack_buf)) {
        \\                slice = ByteSlice{stack_buf, static_cast<uint32_t>(total)};
        \\            } else {
        \\                heap_buf.resize(total);
        \\                tsfg_rt_array_copy_u8(arr, heap_buf.data(), total);
        \\                slice = ByteSlice{heap_buf.data(), static_cast<uint32_t>(total)};
        \\            }
        \\        }
        \\    };
        \\
        \\    static ByteSlice decodeScratchSpan(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\        if (args == nullptr || idx >= argc || args[idx].tag != TSFG_TAG_SCRATCH_SPAN) {
        \\            return ByteSlice{nullptr, 0u};
        \\        }
        \\        uint32_t len = 0u;
        \\        const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);
        \\        if (!ptr) {
        \\            return ByteSlice{nullptr, 0u};
        \\        }
        \\        return ByteSlice{ptr, len};
        \\    }
        \\
        \\
    );

    // Emit trampoline for each declared function
    for (spec.functions) |f| {
        try out.print(
            allocator,
            "    static int32_t trampoline_{s}(\n" ++
                "        TsfgEngineHandle eng,\n" ++
                "        void* env_obj,\n" ++
                "        const TsfgVal* args,\n" ++
                "        uint32_t argc,\n" ++
                "        TsfgVal* out_val) {{\n" ++
                "        (void)env_obj;\n" ++
                "        (void)args;\n" ++
                "        (void)argc;\n" ++
                "        Host* host = static_cast<Host*>(tsfg_engine_get_user_data(eng));\n" ++
                "        if (!host) {{\n" ++
                "            if (out_val) *out_val = tsfg_val_undef();\n" ++
                "            tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n" ++
                "            return TSFG_TRAP_INVALID_HANDLE;\n" ++
                "        }}\n",
            .{f.name},
        );

        var has_scratch_param = false;
        for (f.params, 0..) |p, idx| {
            switch (p.ty) {
                .bool => try out.print(allocator, "        const bool p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_bool(args[{d}]) : false;\n", .{ idx, idx, idx }),
                .u8 => try out.print(allocator, "        const uint8_t p{d} = static_cast<uint8_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
                .i8 => try out.print(allocator, "        const int8_t p{d} = static_cast<int8_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
                .u16 => try out.print(allocator, "        const uint16_t p{d} = static_cast<uint16_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
                .i16 => try out.print(allocator, "        const int16_t p{d} = static_cast<int16_t>((args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
                .i32 => try out.print(allocator, "        const int32_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0;\n", .{ idx, idx, idx }),
                .u32 => try out.print(allocator, "        const uint32_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
                .i64 => try out.print(allocator, "        const int64_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0;\n", .{ idx, idx, idx }),
                .u64 => try out.print(allocator, "        const uint64_t p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_u64(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
                .f32 => try out.print(allocator, "        const float p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
                .f64 => try out.print(allocator, "        const double p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
                .vec2f => try out.print(allocator, "        const Vec2f p{d} = (args != nullptr && argc > {d}u) ? tsfg_val_as_vec2f(args[{d}]) : Vec2f{{0.0f, 0.0f}};\n", .{ idx, idx, idx }),
                .string => try out.print(allocator, "        StringArg p{d}_buf;\n        p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
                .arr_u8 => try out.print(allocator, "        ByteArrayArg p{d}_buf;\n        p{d}_buf.decode(args, argc, {d}u);\n", .{ idx, idx, idx }),
                .scratch_span_u8, .read_scratch_span_u8 => {
                    has_scratch_param = true;
                    try out.print(allocator, "        const ByteSlice p{d} = decodeScratchSpan(eng, args, argc, {d}u);\n", .{ idx, idx });
                },
                .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                    try out.print(allocator, "        void* p{d} = (args != nullptr && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : nullptr;\n", .{ idx, idx, idx, idx, idx });
                },
                .void => {},
            }
        }
        if (has_scratch_param) {
            try out.appendSlice(allocator,
                "        if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) {\n" ++
                    "            if (out_val) *out_val = tsfg_val_undef();\n" ++
                    "            return tsfg_rt_get_trap(eng);\n" ++
                    "        }\n",
            );
        }

        // Invoke host->fn(...) and box return value
        const call_prefix = switch (f.ret) {
            .void => "        ",
            .bool => "        const bool ret = ",
            .u8 => "        const uint8_t ret = ",
            .i8 => "        const int8_t ret = ",
            .u16 => "        const uint16_t ret = ",
            .i16 => "        const int16_t ret = ",
            .i32 => "        const int32_t ret = ",
            .u32 => "        const uint32_t ret = ",
            .i64 => "        const int64_t ret = ",
            .u64 => "        const uint64_t ret = ",
            .f32 => "        const float ret = ",
            .f64 => "        const double ret = ",
            .vec2f => "        const Vec2f ret = ",
            .string => "        const std::string ret = ",
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => "        void* ret = ",
            .scratch_span_u8, .read_scratch_span_u8 => "        const uint64_t ret = ",
        };
        try out.print(allocator, "{s}host->{s}(", .{ call_prefix, f.name });
        for (f.params, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            switch (p.ty) {
                .string => try out.print(allocator, "p{d}_buf.view", .{idx}),
                .arr_u8 => try out.print(allocator, "p{d}_buf.slice", .{idx}),
                else => try out.print(allocator, "p{d}", .{idx}),
            }
        }
        try out.appendSlice(allocator, ");\n");

        switch (f.ret) {
            .void => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_undef();\n"),
            .bool => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_bool(ret);\n"),
            .u8 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(static_cast<uint32_t>(ret));\n"),
            .i8 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(static_cast<int32_t>(ret));\n"),
            .u16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(static_cast<uint32_t>(ret));\n"),
            .i16 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(static_cast<int32_t>(ret));\n"),
            .i32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i32(ret);\n"),
            .u32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u32(ret);\n"),
            .i64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_i64(ret);\n"),
            .u64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_u64(ret);\n"),
            .f32 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f32(ret);\n"),
            .f64 => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_f64(ret);\n"),
            .vec2f => try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
            .string => try out.appendSlice(allocator,
                "        void* ret_str = tsfg_rt_alloc_string_utf8(\n" ++
                    "            eng,\n" ++
                    "            reinterpret_cast<const uint8_t*>(ret.data()),\n" ++
                    "            static_cast<uint32_t>(ret.size()));\n" ++
                    "        if (out_val) *out_val = tsfg_val_string(ret_str);\n",
            ),
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n");
            },
            .scratch_span_u8, .read_scratch_span_u8 => {
                try out.appendSlice(allocator, "        if (out_val) *out_val = tsfg_val_scratch_span(ret);\n");
            },
        }
        try out.appendSlice(allocator, "        return tsfg_rt_get_trap(eng);\n    }\n\n");
    }

    // registerAll
    try out.appendSlice(allocator, "    static bool registerAll(TsfgEngineHandle eng) {\n");
    try out.appendSlice(allocator, "        if (!eng) return false;\n");
    for (spec.functions) |f| {
        try out.print(
            allocator,
            "        if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_{s}) != 0) return false;\n",
            .{ f.name, f.name },
        );
    }
    try out.appendSlice(allocator, "        return true;\n    }\n");
    try out.appendSlice(allocator, "};\n");

    // Close namespace(s) in reverse order
    if (ns_parts.items.len > 0) {
        try out.append(allocator, '\n');
        var idx = ns_parts.items.len;
        while (idx > 0) {
            idx -= 1;
            try out.print(allocator, "}} // namespace {s}\n", .{ns_parts.items[idx]});
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Generate a clean C99 header with typed vtable and registration helper (`--lang c`).
pub fn generateCHeaderAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    prefix: ?[]const u8,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const pfx = try appendPrefixVariants(allocator, prefix);
    defer allocator.free(pfx.snake);
    defer allocator.free(pfx.pascal);
    defer allocator.free(pfx.upper);

    try out.appendSlice(allocator, "/* SPDX-License-Identifier: MIT */\n");
    try out.print(allocator, "/* Auto-generated by `tsfgc bindgen --lang c` from {s}. DO NOT EDIT. */\n", .{input_label});
    try out.print(allocator, "#ifndef TSFG_BINDGEN_{s}_H\n#define TSFG_BINDGEN_{s}_H\n\n", .{ pfx.upper, pfx.upper });
    try out.appendSlice(allocator, "#include <stdbool.h>\n");
    try out.appendSlice(allocator, "#include <stddef.h>\n");
    try out.appendSlice(allocator, "#include <stdint.h>\n");
    try out.appendSlice(allocator, "#include <stdlib.h>\n\n");
    try out.appendSlice(allocator, "#include \"tsfg_runtime.h\"\n");
    try out.appendSlice(allocator, "#include \"tsfg_val_helpers.h\"\n\n");
    try out.appendSlice(allocator, "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");

    // Shared constants
    if (spec.consts.len > 0) {
        try out.appendSlice(allocator, "/* Shared constants */\n");
        for (spec.consts) |c| {
            const ty = inferConstType(c);
            if (ty == .bool) {
                try out.print(allocator, "#define {s} {s}\n", .{ c.name, c.raw_value });
            } else {
                try out.print(allocator, "#define {s} (({s})(", .{ c.name, ty.cTypeName() });
                try appendConstLiteral(&out, allocator, c, ty);
                try out.appendSlice(allocator, "))\n");
            }
        }
        try out.append(allocator, '\n');
    }

    // Shared enums
    if (spec.enums.len > 0) {
        try out.appendSlice(allocator, "/* Shared enums */\n");
        for (spec.enums) |e| {
            try out.print(allocator, "enum {s} {{\n", .{e.name});
            for (e.members, 0..) |m, idx| {
                const comma = if (idx + 1 < e.members.len) "," else "";
                if (m.raw_value) |rv| {
                    try out.print(allocator, "    {s}_{s} = ", .{ e.name, m.name });
                    try appendCleanedNumeric(&out, allocator, rv);
                    try out.print(allocator, "{s}\n", .{comma});
                } else {
                    try out.print(allocator, "    {s}_{s} = {d}{s}\n", .{ e.name, m.name, m.value, comma });
                }
            }
            try out.appendSlice(allocator, "};\n\n");
        }
    }

    try out.print(allocator, "#define {s}_HOST_FN_COUNT {d}u\n\n", .{ pfx.upper, spec.functions.len });

    try out.print(
        allocator,
        "typedef struct {s}StrView {{\n" ++
            "    const char* data;\n" ++
            "    uint32_t len;\n" ++
            "}} {s}StrView;\n\n" ++
            "typedef struct {s}ByteSlice {{\n" ++
            "    const uint8_t* data;\n" ++
            "    uint32_t len;\n" ++
            "}} {s}ByteSlice;\n\n",
        .{ pfx.pascal, pfx.pascal, pfx.pascal, pfx.pascal },
    );

    // Typed C vtable
    try out.print(allocator, "typedef struct {s}HostVtable {{\n", .{pfx.pascal});
    if (spec.functions.len == 0) {
        try out.appendSlice(allocator, "    int _unused;\n");
    } else {
        for (spec.functions) |f| {
            try out.appendSlice(allocator, "    ");
            switch (f.ret) {
                .string => try out.print(allocator, "{s}StrView", .{pfx.pascal}),
                .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.appendSlice(allocator, "void*"),
                .scratch_span_u8, .read_scratch_span_u8 => try out.appendSlice(allocator, "uint64_t"),
                else => try out.appendSlice(allocator, f.ret.cTypeName()),
            }
            try out.print(allocator, " (*{s})(void* user_data", .{f.name});
            for (f.params) |p| {
                try out.appendSlice(allocator, ", ");
                switch (p.ty) {
                    .string => try out.print(allocator, "{s}StrView ", .{pfx.pascal}),
                    .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "{s}ByteSlice ", .{pfx.pascal}),
                    else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
                }
                try appendSanitizedIdent(&out, allocator, p.name);
            }
            try out.appendSlice(allocator, ");\n");
        }
    }
    try out.print(
        allocator,
        "}} {s}HostVtable;\n\n" ++
            "typedef struct {s}HostContext {{\n" ++
            "    const {s}HostVtable* vtable;\n" ++
            "    void* user_data;\n" ++
            "}} {s}HostContext;\n\n",
        .{ pfx.pascal, pfx.pascal, pfx.pascal, pfx.pascal },
    );

    // Helper for scratch span decode in C99
    try out.print(
        allocator,
        "static inline {s}ByteSlice {s}_decode_scratch_span(TsfgEngineHandle eng, const TsfgVal* args, uint32_t argc, uint32_t idx) {{\n" ++
            "    {s}ByteSlice s = {{ NULL, 0u }};\n" ++
            "    if (args != NULL && idx < argc && args[idx].tag == TSFG_TAG_SCRATCH_SPAN) {{\n" ++
            "        uint32_t len = 0u;\n" ++
            "        const uint8_t* ptr = tsfg_rt_scratch_span_bytes(eng, args[idx].payload, &len);\n" ++
            "        if (ptr) {{ s.data = ptr; s.len = len; }}\n" ++
            "    }}\n" ++
            "    return s;\n" ++
            "}}\n\n",
        .{ pfx.pascal, pfx.snake, pfx.pascal },
    );

    // Emit C trampolines
    for (spec.functions) |f| {
        try out.print(
            allocator,
            "static int32_t {s}_trampoline_{s}(\n" ++
                "    TsfgEngineHandle eng,\n" ++
                "    void* env_obj,\n" ++
                "    const TsfgVal* args,\n" ++
                "    uint32_t argc,\n" ++
                "    TsfgVal* out_val) {{\n" ++
                "    (void)env_obj;\n" ++
                "    (void)args;\n" ++
                "    (void)argc;\n" ++
                "    const {s}HostContext* ctx = (const {s}HostContext*)tsfg_engine_get_user_data(eng);\n" ++
                "    if (!ctx || !ctx->vtable || !ctx->vtable->{s}) {{\n" ++
                "        if (out_val) *out_val = tsfg_val_undef();\n" ++
                "        tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n" ++
                "        return TSFG_TRAP_INVALID_HANDLE;\n" ++
                "    }}\n" ++
                "    void* user_data = ctx->user_data;\n",
            .{ pfx.snake, f.name, pfx.pascal, pfx.pascal, f.name },
        );

        var has_scratch_param = false;
        for (f.params, 0..) |p, idx| {
            switch (p.ty) {
                .bool => try out.print(allocator, "    bool p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_bool(args[{d}]) : false;\n", .{ idx, idx, idx }),
                .u8 => try out.print(allocator, "    uint8_t p{d} = (uint8_t)((args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
                .i8 => try out.print(allocator, "    int8_t p{d} = (int8_t)((args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
                .u16 => try out.print(allocator, "    uint16_t p{d} = (uint16_t)((args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u);\n", .{ idx, idx, idx }),
                .i16 => try out.print(allocator, "    int16_t p{d} = (int16_t)((args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0);\n", .{ idx, idx, idx }),
                .i32 => try out.print(allocator, "    int32_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_i32(args[{d}]) : 0;\n", .{ idx, idx, idx }),
                .u32 => try out.print(allocator, "    uint32_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_u32(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
                .i64 => try out.print(allocator, "    int64_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_i64(args[{d}]) : 0;\n", .{ idx, idx, idx }),
                .u64 => try out.print(allocator, "    uint64_t p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_u64(args[{d}]) : 0u;\n", .{ idx, idx, idx }),
                .f32 => try out.print(allocator, "    float p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f32(args[{d}]) : 0.0f;\n", .{ idx, idx, idx }),
                .f64 => try out.print(allocator, "    double p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_f64(args[{d}]) : 0.0;\n", .{ idx, idx, idx }),
                .vec2f => try out.print(allocator, "    TsfgVec2f p{d} = (args != NULL && argc > {d}u) ? tsfg_val_as_vec2f(args[{d}]) : (TsfgVec2f){{ 0.0f, 0.0f }};\n", .{ idx, idx, idx }),
                .string => {
                    try out.print(allocator, "    char p{d}_sbuf[256];\n", .{idx});
                    try out.print(allocator, "    char* p{d}_hbuf = NULL;\n", .{idx});
                    try out.print(allocator, "    {s}StrView p{d} = {{ \"\", 0u }};\n", .{ pfx.pascal, idx });
                    try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_STRING && args[{d}].payload != 0) {{\n", .{ idx, idx, idx });
                    try out.print(allocator, "        void* s_obj = tsfg_val_as_ptr(args[{d}]);\n", .{idx});
                    try out.appendSlice(allocator, "        if (s_obj) {\n");
                    try out.print(allocator, "            size_t need = tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_sbuf, sizeof(p{d}_sbuf));\n", .{ idx, idx });
                    try out.print(allocator, "            if (need <= sizeof(p{d}_sbuf)) {{\n", .{idx});
                    try out.print(allocator, "                p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)need;\n", .{ idx, idx, idx });
                    try out.appendSlice(allocator, "            } else {\n");
                    try out.print(allocator, "                p{d}_hbuf = (char*)malloc(need);\n", .{idx});
                    try out.print(allocator, "                if (!p{d}_hbuf) {{\n", .{idx});
                    for (f.params[0..idx], 0..) |prev_p, prev_idx| {
                        if (prev_p.ty == .string or prev_p.ty == .arr_u8) {
                            try out.print(allocator, "                    if (p{d}_hbuf) free(p{d}_hbuf);\n", .{ prev_idx, prev_idx });
                        }
                    }
                    try out.appendSlice(allocator,
                        "                    if (out_val) *out_val = tsfg_val_undef();\n" ++
                            "                    tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n" ++
                            "                    return TSFG_TRAP_OOM;\n" ++
                            "                }\n",
                    );
                    try out.print(allocator, "                tsfg_rt_string_copy_utf8_lossy(s_obj, (uint8_t*)p{d}_hbuf, need);\n", .{idx});
                    try out.print(allocator, "                p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)need;\n", .{ idx, idx, idx });
                    try out.appendSlice(allocator, "            }\n        }\n    }\n");
                },
                .arr_u8 => {
                    try out.print(allocator, "    uint8_t p{d}_sbuf[4096];\n", .{idx});
                    try out.print(allocator, "    uint8_t* p{d}_hbuf = NULL;\n", .{idx});
                    try out.print(allocator, "    {s}ByteSlice p{d} = {{ NULL, 0u }};\n", .{ pfx.pascal, idx });
                    try out.print(allocator, "    if (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN) && args[{d}].payload != 0) {{\n", .{ idx, idx, idx, idx });
                    try out.print(allocator, "        void* arr_obj = tsfg_val_as_ptr(args[{d}]);\n", .{idx});
                    try out.appendSlice(allocator, "        if (arr_obj) {\n");
                    try out.appendSlice(allocator, "            uint32_t dlen = 0u;\n");
                    try out.appendSlice(allocator, "            const uint8_t* direct = tsfg_rt_byte_array_data(arr_obj, &dlen);\n");
                    try out.appendSlice(allocator, "            if (direct) {\n");
                    try out.print(allocator, "                p{d}.data = direct; p{d}.len = dlen;\n", .{ idx, idx });
                    try out.appendSlice(allocator, "            } else {\n");
                    try out.print(allocator, "                size_t total = tsfg_rt_array_copy_u8(arr_obj, p{d}_sbuf, sizeof(p{d}_sbuf));\n", .{ idx, idx });
                    try out.print(allocator, "                if (total > 0 && total <= sizeof(p{d}_sbuf)) {{\n", .{idx});
                    try out.print(allocator, "                    p{d}.data = p{d}_sbuf; p{d}.len = (uint32_t)total;\n", .{ idx, idx, idx });
                    try out.print(allocator, "                }} else if (total > sizeof(p{d}_sbuf)) {{\n", .{idx});
                    try out.print(allocator, "                    p{d}_hbuf = (uint8_t*)malloc(total);\n", .{idx});
                    try out.print(allocator, "                    if (!p{d}_hbuf) {{\n", .{idx});
                    for (f.params[0..idx], 0..) |prev_p, prev_idx| {
                        if (prev_p.ty == .string or prev_p.ty == .arr_u8) {
                            try out.print(allocator, "                        if (p{d}_hbuf) free(p{d}_hbuf);\n", .{ prev_idx, prev_idx });
                        }
                    }
                    try out.appendSlice(allocator,
                        "                        if (out_val) *out_val = tsfg_val_undef();\n" ++
                            "                        tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n" ++
                            "                        return TSFG_TRAP_OOM;\n" ++
                            "                    }\n",
                    );
                    try out.print(allocator, "                    tsfg_rt_array_copy_u8(arr_obj, p{d}_hbuf, total);\n", .{idx});
                    try out.print(allocator, "                    p{d}.data = p{d}_hbuf; p{d}.len = (uint32_t)total;\n", .{ idx, idx, idx });
                    try out.appendSlice(allocator, "                }\n            }\n        }\n    }\n");
                },
                .scratch_span_u8, .read_scratch_span_u8 => {
                    has_scratch_param = true;
                    try out.print(allocator, "    {s}ByteSlice p{d} = {s}_decode_scratch_span(eng, args, argc, {d}u);\n", .{ pfx.pascal, idx, pfx.snake, idx });
                },
                .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                    try out.print(allocator, "    void* p{d} = (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : NULL;\n", .{ idx, idx, idx, idx, idx });
                },
                .void => {},
            }
        }

        if (has_scratch_param) {
            try out.appendSlice(allocator, "    if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) {\n");
            for (f.params, 0..) |p, idx| {
                if (p.ty == .string or p.ty == .arr_u8) {
                    try out.print(allocator, "        if (p{d}_hbuf) free(p{d}_hbuf);\n", .{ idx, idx });
                }
            }
            try out.appendSlice(allocator,
                "        if (out_val) *out_val = tsfg_val_undef();\n" ++
                    "        return tsfg_rt_get_trap(eng);\n" ++
                    "    }\n",
            );
        }

        // Call vtable function
        try out.appendSlice(allocator, "    ");
        switch (f.ret) {
            .void => {},
            .string => try out.print(allocator, "{s}StrView ret = ", .{pfx.pascal}),
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => try out.appendSlice(allocator, "void* ret = "),
            .scratch_span_u8, .read_scratch_span_u8 => try out.appendSlice(allocator, "uint64_t ret = "),
            else => try out.print(allocator, "{s} ret = ", .{f.ret.cTypeName()}),
        }
        try out.print(allocator, "ctx->vtable->{s}(user_data", .{f.name});
        for (f.params, 0..) |_, idx| {
            try out.print(allocator, ", p{d}", .{idx});
        }
        try out.appendSlice(allocator, ");\n");

        // Box return BEFORE freeing argument heap buffers (a callback may return a slice of an input StrView).
        switch (f.ret) {
            .void => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_undef();\n"),
            .bool => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_bool(ret);\n"),
            .u8 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32((uint32_t)ret);\n"),
            .i8 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32((int32_t)ret);\n"),
            .u16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32((uint32_t)ret);\n"),
            .i16 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32((int32_t)ret);\n"),
            .i32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i32(ret);\n"),
            .u32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u32(ret);\n"),
            .i64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_i64(ret);\n"),
            .u64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_u64(ret);\n"),
            .f32 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f32(ret);\n"),
            .f64 => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_f64(ret);\n"),
            .vec2f => try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_vec2f(ret.x, ret.y);\n"),
            .string => try out.appendSlice(allocator,
                "    void* ret_str = tsfg_rt_alloc_string_utf8(eng, (const uint8_t*)(ret.data ? ret.data : \"\"), ret.len);\n" ++
                    "    if (out_val) *out_val = tsfg_val_string(ret_str);\n",
            ),
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_array(ret) : tsfg_val_null();\n");
            },
            .scratch_span_u8, .read_scratch_span_u8 => {
                try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_scratch_span(ret);\n");
            },
        }

        // Free any heap fallbacks AFTER return string allocation has copied ret.data.
        for (f.params, 0..) |p, idx| {
            if (p.ty == .string or p.ty == .arr_u8) {
                try out.print(allocator, "    if (p{d}_hbuf) free(p{d}_hbuf);\n", .{ idx, idx });
            }
        }
        try out.appendSlice(allocator, "    return tsfg_rt_get_trap(eng);\n}\n\n");
    }

    // Registration function (per-engine context, zero global mutable state)
    try out.print(
        allocator,
        "static inline int32_t {s}_register_host_vtable(TsfgEngineHandle eng, {s}HostContext* ctx) {{\n" ++
            "    if (!eng || !ctx || !ctx->vtable) return -1;\n" ++
            "    tsfg_engine_set_user_data(eng, ctx);\n",
        .{ pfx.snake, pfx.pascal },
    );
    for (spec.functions) |f| {
        try out.print(
            allocator,
            "    if (ctx->vtable->{s}) {{\n" ++
                "        if (tsfg_rt_register_host_fn(eng, \"{s}\", {s}_trampoline_{s}) != 0) return -1;\n" ++
                "    }}\n",
            .{ f.name, f.name, pfx.snake, f.name },
        );
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");
    try out.appendSlice(allocator, "#ifdef __cplusplus\n}\n#endif\n\n");
    try out.print(allocator, "#endif /* TSFG_BINDGEN_{s}_H */\n", .{pfx.upper});

    return out.toOwnedSlice(allocator);
}

pub fn runBindgenCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.BindgenOpts,
) !u8 {
    const abs_in = try ju.resolvePathAlloc(allocator, io, opts.input_path);
    defer allocator.free(abs_in);
    const abs_out = try ju.resolvePathAlloc(allocator, io, opts.output_path);
    defer allocator.free(abs_out);

    const src = ju.readFileAlloc(allocator, io, abs_in, 16 * 1024 * 1024) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc bindgen: failed to read input '{s}': {s}\n", .{ opts.input_path, @errorName(err) });
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    defer allocator.free(src);

    var spec = switch (try parseHostSourceAlloc(allocator, src)) {
        .ok => |s| s,
        .err => |msg| {
            defer allocator.free(msg);
            const full = try std.fmt.allocPrint(allocator, "tsfgc bindgen: parse error in '{s}': {s}\n", .{ opts.input_path, msg });
            defer allocator.free(full);
            try ju.writeStderr(io, full);
            return 2;
        },
    };
    defer spec.deinit();

    const input_base = std.fs.path.basename(abs_in);
    const generated = if (std.mem.eql(u8, opts.lang, "cpp"))
        try generateCppHeaderAlloc(allocator, &spec, input_base, opts.namespace, opts.class_name)
    else if (std.mem.eql(u8, opts.lang, "c"))
        try generateCHeaderAlloc(allocator, &spec, input_base, opts.prefix)
    else {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc bindgen: unsupported --lang '{s}' (expected 'c' or 'cpp')\n", .{opts.lang});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    defer allocator.free(generated);

    try ju.writeFileBytes(io, abs_out, generated);

    var summary: std.ArrayListUnmanaged(u8) = .empty;
    defer summary.deinit(allocator);
    try summary.appendSlice(allocator, "{\"status\":\"ok\",\"lang\":");
    try ju.appendJsonString(&summary, allocator, opts.lang);
    try summary.appendSlice(allocator, ",\"input\":");
    try ju.appendJsonString(&summary, allocator, abs_in);
    try summary.appendSlice(allocator, ",\"output\":");
    try ju.appendJsonString(&summary, allocator, abs_out);
    try summary.print(
        allocator,
        ",\"constants\":{d},\"enums\":{d},\"functions\":{d},\"bytes\":{d}}}\n",
        .{ spec.consts.len, spec.enums.len, spec.functions.len, generated.len },
    );
    try ju.writeStdout(io, summary.items);
    return 0;
}
