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
    value_struct,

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

    pub fn isFlatFieldType(self: HostType) bool {
        return switch (self) {
            .bool, .u8, .i8, .u16, .i16, .i32, .u32, .i64, .u64, .f32, .f64, .string, .vec2f => true,
            else => false,
        };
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
            .value_struct => "void*",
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

pub const StructField = struct {
    name: []const u8,
    ty: HostType,
    slot_index: usize = 0,
};

pub const StructDecl = struct {
    name: []const u8,
    fields: []StructField,
    has_string_field: bool = false,
    is_type_alias: bool = false,
};

pub const ParamDecl = struct {
    name: []const u8,
    ty: HostType,
    struct_name: ?[]const u8 = null,
};

pub const FnDecl = struct {
    name: []const u8,
    params: []ParamDecl,
    ret: HostType,
    ret_struct_name: ?[]const u8 = null,

    pub fn canUseFastEvalI32(self: FnDecl) bool {
        if (self.params.len > 2) return false;
        for (self.params) |p| {
            switch (p.ty) {
                .i8, .u8, .i16, .u16, .i32 => {},
                else => return false,
            }
        }
        return switch (self.ret) {
            .void, .bool, .i8, .u8, .i16, .u16, .i32, .u32 => true,
            else => false,
        };
    }
};

pub const CppGenOpts = struct {
    namespace: ?[]const u8 = null,
    class_name: ?[]const u8 = null,
    emit_exports: bool = false,
    exports_class: ?[]const u8 = null,
    exports_prefix: ?[]const u8 = null,
};

pub const CGenOpts = struct {
    prefix: ?[]const u8 = null,
    emit_exports: bool = false,
    exports_prefix: ?[]const u8 = null,
};

pub const ParsedSpec = struct {
    allocator: std.mem.Allocator,
    consts: []ConstDecl,
    enums: []EnumDecl,
    structs: []StructDecl = &.{},
    functions: []FnDecl,
    exports: []FnDecl = &.{},

    pub fn findStruct(self: *const ParsedSpec, name: []const u8) ?*const StructDecl {
        for (self.structs) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    pub fn deinit(self: *ParsedSpec) void {
        self.allocator.free(self.consts);
        for (self.enums) |e| {
            self.allocator.free(e.members);
        }
        self.allocator.free(self.enums);
        for (self.structs) |s| {
            self.allocator.free(s.fields);
        }
        self.allocator.free(self.structs);
        for (self.functions) |f| {
            self.allocator.free(f.params);
        }
        self.allocator.free(self.functions);
        for (self.exports) |f| {
            self.allocator.free(f.params);
        }
        self.allocator.free(self.exports);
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

const ParsedType = struct {
    ty: HostType,
    struct_name: ?[]const u8 = null,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    error_msg: ?[]u8 = null,
    known_structs: std.ArrayListUnmanaged(StructDecl) = .empty,

    fn findKnownStruct(self: *const Parser, name: []const u8) ?*const StructDecl {
        for (self.known_structs.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    fn clearError(self: *Parser) void {
        if (self.error_msg) |m| {
            self.allocator.free(m);
            self.error_msg = null;
        }
    }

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

    fn parseTypeEx(self: *Parser, allow_structs: bool) error{ ParseError, OutOfMemory }!ParsedType {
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
            return .{ .ty = if (is_read) .read_scratch_span_u8 else .scratch_span_u8 };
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
            return .{ .ty = switch (elem) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => return self.fail(tok.line, "unsupported Array element type", .{}),
            } };
        }

        const base_opt: ?HostType = if (std.mem.eql(u8, tok.text, "void"))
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
            null;

        if (base_opt == null) {
            if (allow_structs and self.findKnownStruct(tok.text) != null) {
                if (self.peek().kind == .lbracket and self.peekAt(1).kind == .rbracket) {
                    return self.fail(tok.line, "unsupported struct array type '{s}[]'", .{tok.text});
                }
                return .{ .ty = .value_struct, .struct_name = tok.text };
            }
            return self.fail(tok.line, "unsupported host type '{s}'", .{tok.text});
        }
        const base = base_opt.?;

        // Optional array suffix `[]`
        if (self.peek().kind == .lbracket and self.peekAt(1).kind == .rbracket) {
            _ = self.advance();
            _ = self.advance();
            return .{ .ty = switch (base) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => return self.fail(tok.line, "unsupported array type '{s}[]'", .{tok.text}),
            } };
        }
        return .{ .ty = base };
    }

    fn parseType(self: *Parser) !HostType {
        return (try self.parseTypeEx(false)).ty;
    }

    fn parseFlatStructDecl(self: *Parser, is_type_alias: bool) !?StructDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) {
            return null;
        }
        _ = self.advance();

        if (is_type_alias) {
            if (self.peek().kind != .eq) {
                return null;
            }
            _ = self.advance();
            if (self.peek().kind != .lbrace) {
                return null;
            }
        } else {
            if (self.peek().kind != .lbrace) {
                return null;
            }
        }

        // Capture balanced brace range so any unsupported member can bail out cleanly.
        const brace_start = self.pos;
        _ = self.advance(); // consume '{'
        var fields: std.ArrayListUnmanaged(StructField) = .empty;
        errdefer fields.deinit(self.allocator);
        var has_string = false;
        var valid = true;

        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            if (isIdent(self.peek(), "readonly") and self.peekAt(1).kind == .ident) {
                _ = self.advance();
            }
            const fname = self.peek();
            if (fname.kind != .ident) {
                valid = false;
                break;
            }
            _ = self.advance();
            if (self.peek().kind != .colon) {
                valid = false;
                break;
            }
            _ = self.advance();
            const fty = self.parseType() catch {
                self.clearError();
                valid = false;
                break;
            };
            if (!fty.isFlatFieldType()) {
                valid = false;
                break;
            }
            // Reject union/intersection/complex suffixes like `i32 | null`
            const after = self.peek().kind;
            if (after != .semi and after != .comma and after != .rbrace and after != .ident) {
                valid = false;
                break;
            }
            if (fty == .string) has_string = true;
            try fields.append(self.allocator, .{ .name = fname.text, .ty = fty, .slot_index = fields.items.len });
            if (self.peek().kind == .semi or self.peek().kind == .comma) {
                _ = self.advance();
            }
        }

        if (!valid or self.peek().kind != .rbrace or fields.items.len == 0) {
            fields.deinit(self.allocator);
            self.pos = brace_start;
            self.skipBalanced(.lbrace, .rbrace);
            if (self.peek().kind == .semi) _ = self.advance();
            return null;
        }
        _ = self.advance(); // consume '}'

        // Reject `export type Foo = { ... } | ...`, `{ ... } & ...`, `{ ... }[]`
        if (is_type_alias) {
            const after_brace = self.peek().kind;
            if (after_brace == .lbracket or after_brace == .other) {
                fields.deinit(self.allocator);
                return null;
            }
        }
        if (self.peek().kind == .semi) _ = self.advance();

        if (self.findKnownStruct(name_tok.text) != null) {
            fields.deinit(self.allocator);
            return null;
        }
        // Compute runtime field slot indices matching compiler ground truth:
        // - `interface` uses source declaration order (layout_class.go)
        // - `type Name = { ... }` (ast.KindTypeLiteral) sorts fields ASCII-lexicographically (type_resolve.go)
        if (is_type_alias) {
            for (fields.items, 0..) |*fld, i| {
                var rank: usize = 0;
                for (fields.items, 0..) |other, j| {
                    const ord = std.mem.order(u8, other.name, fld.name);
                    if (ord == .lt or (ord == .eq and j < i)) rank += 1;
                }
                fld.slot_index = rank;
            }
        }
        return StructDecl{
            .name = name_tok.text,
            .fields = try fields.toOwnedSlice(self.allocator),
            .has_string_field = has_string,
            .is_type_alias = is_type_alias,
        };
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
            const ptype = try self.parseTypeEx(true);
            try params.append(self.allocator, .{
                .name = pname.text,
                .ty = ptype.ty,
                .struct_name = ptype.struct_name,
            });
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

    fn isSupportedExportParam(ty: HostType) bool {
        return ty.isFlatFieldType() or ty == .value_struct;
    }

    fn isSupportedExportReturn(self: *const Parser, pt: ParsedType) bool {
        if (pt.ty == .void or pt.ty.isFlatFieldType()) return true;
        if (pt.ty == .value_struct) {
            if (pt.struct_name) |sn| {
                if (self.findKnownStruct(sn)) |st| {
                    return !st.has_string_field;
                }
            }
        }
        return false;
    }

    fn parseExportFunction(self: *Parser) !?FnDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) {
            self.skipToStmtEnd();
            return null;
        }
        _ = self.advance();

        // Skip generic exported functions like `export function foo<T>(...)`
        if (self.peek().kind == .langle or self.peek().kind != .lparen) {
            self.skipToStmtEnd();
            return null;
        }
        const paren_start = self.pos;
        _ = self.advance(); // consume '('

        var params: std.ArrayListUnmanaged(ParamDecl) = .empty;
        errdefer params.deinit(self.allocator);
        var valid = true;

        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            const pname = self.peek();
            if (pname.kind != .ident) {
                valid = false;
                break;
            }
            _ = self.advance();
            if (self.peek().kind != .colon) {
                valid = false;
                break;
            }
            _ = self.advance();
            const ptype = self.parseTypeEx(true) catch {
                self.clearError();
                valid = false;
                break;
            };
            if (!isSupportedExportParam(ptype.ty)) {
                valid = false;
                break;
            }
            if (self.peek().kind != .comma and self.peek().kind != .rparen) {
                valid = false;
                break;
            }
            try params.append(self.allocator, .{
                .name = pname.text,
                .ty = ptype.ty,
                .struct_name = ptype.struct_name,
            });
            if (self.peek().kind == .comma) {
                _ = self.advance();
            } else {
                break;
            }
        }

        if (!valid or self.peek().kind != .rparen) {
            params.deinit(self.allocator);
            self.pos = paren_start;
            self.skipToStmtEnd();
            return null;
        }
        _ = self.advance(); // consume ')'

        var ret = ParsedType{ .ty = .void, .struct_name = null };
        if (self.peek().kind == .colon) {
            _ = self.advance();
            ret = self.parseTypeEx(true) catch {
                self.clearError();
                params.deinit(self.allocator);
                self.skipToStmtEnd();
                return null;
            };
            if (!self.isSupportedExportReturn(ret) or
                (self.peek().kind != .lbrace and self.peek().kind != .semi and self.peek().kind != .eof))
            {
                params.deinit(self.allocator);
                self.skipToStmtEnd();
                return null;
            }
        }

        if (self.peek().kind == .lbrace) {
            self.skipBalanced(.lbrace, .rbrace);
        } else if (self.peek().kind == .semi) {
            _ = self.advance();
        }
        return FnDecl{
            .name = name_tok.text,
            .params = try params.toOwnedSlice(self.allocator),
            .ret = ret.ty,
            .ret_struct_name = ret.struct_name,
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
        var exports: std.ArrayListUnmanaged(FnDecl) = .empty;
        errdefer {
            for (exports.items) |f| self.allocator.free(f.params);
            exports.deinit(self.allocator);
        }
        errdefer {
            for (self.known_structs.items) |s| self.allocator.free(s.fields);
            self.known_structs.deinit(self.allocator);
        }

        // Pre-pass: collect all flat `interface Name { ... }` and `type Name = { ... }`
        // declarations so forward references and arbitrary `--input` ordering resolve cleanly.
        self.pos = 0;
        while (self.peek().kind != .eof) {
            const tok = self.peek();
            if (tok.kind == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
                continue;
            }
            const preceded_by_dot_or_import = self.pos > 0 and (std.mem.eql(u8, self.tokens[self.pos - 1].text, ".") or isIdent(self.tokens[self.pos - 1], "import"));
            if (!preceded_by_dot_or_import and isIdent(tok, "interface") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lbrace) {
                _ = self.advance();
                if (try self.parseFlatStructDecl(false)) |sdecl| {
                    try self.known_structs.append(self.allocator, sdecl);
                }
                continue;
            }
            if (!preceded_by_dot_or_import and isIdent(tok, "type") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq and self.peekAt(3).kind == .lbrace) {
                _ = self.advance();
                if (try self.parseFlatStructDecl(true)) |sdecl| {
                    try self.known_structs.append(self.allocator, sdecl);
                }
                continue;
            }
            _ = self.advance();
        }
        self.pos = 0;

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
                    const fdecl = try self.parseDeclareFunction();
                    var dup = false;
                    for (functions.items) |ex| {
                        if (std.mem.eql(u8, ex.name, fdecl.name)) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) {
                        self.allocator.free(fdecl.params);
                    } else {
                        try functions.append(self.allocator, fdecl);
                    }
                } else if (isIdent(next, "const") and isIdent(self.peekAt(1), "enum")) {
                    _ = self.advance();
                    _ = self.advance();
                    const edecl = try self.parseExportEnum();
                    var dup = false;
                    for (enums.items) |ex| {
                        if (std.mem.eql(u8, ex.name, edecl.name)) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) {
                        self.allocator.free(edecl.members);
                    } else {
                        try enums.append(self.allocator, edecl);
                    }
                } else if (isIdent(next, "const")) {
                    _ = self.advance();
                    if (try self.parseExportConst()) |cdecl| {
                        var dup = false;
                        for (consts.items) |ex| {
                            if (std.mem.eql(u8, ex.name, cdecl.name)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) try consts.append(self.allocator, cdecl);
                    }
                } else if (isIdent(next, "enum")) {
                    _ = self.advance();
                    const edecl = try self.parseExportEnum();
                    var dup = false;
                    for (enums.items) |ex| {
                        if (std.mem.eql(u8, ex.name, edecl.name)) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) {
                        self.allocator.free(edecl.members);
                    } else {
                        try enums.append(self.allocator, edecl);
                    }
                } else if (isIdent(next, "interface") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lbrace) {
                    _ = self.advance();
                    if (try self.parseFlatStructDecl(false)) |sdecl| {
                        try self.known_structs.append(self.allocator, sdecl);
                    }
                } else if (isIdent(next, "type") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq and self.peekAt(3).kind == .lbrace) {
                    _ = self.advance();
                    if (try self.parseFlatStructDecl(true)) |sdecl| {
                        try self.known_structs.append(self.allocator, sdecl);
                    }
                } else if (isIdent(next, "function")) {
                    _ = self.advance();
                    if (try self.parseExportFunction()) |fdecl| {
                        var dup = false;
                        for (exports.items) |ex| {
                            if (std.mem.eql(u8, ex.name, fdecl.name)) {
                                dup = true;
                                break;
                            }
                        }
                        if (dup) {
                            self.allocator.free(fdecl.params);
                        } else {
                            try exports.append(self.allocator, fdecl);
                        }
                    }
                }
                continue;
            }
            const preceded_by_dot_or_import = self.pos > 0 and (std.mem.eql(u8, self.tokens[self.pos - 1].text, ".") or isIdent(self.tokens[self.pos - 1], "import"));
            if (!preceded_by_dot_or_import and isIdent(tok, "interface") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lbrace) {
                _ = self.advance();
                if (try self.parseFlatStructDecl(false)) |sdecl| {
                    try self.known_structs.append(self.allocator, sdecl);
                }
                continue;
            }
            if (!preceded_by_dot_or_import and isIdent(tok, "type") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq and self.peekAt(3).kind == .lbrace) {
                _ = self.advance();
                if (try self.parseFlatStructDecl(true)) |sdecl| {
                    try self.known_structs.append(self.allocator, sdecl);
                }
                continue;
            }
            if (isIdent(tok, "declare") and isIdent(self.peekAt(1), "function")) {
                _ = self.advance();
                _ = self.advance();
                const fdecl = try self.parseDeclareFunction();
                var dup = false;
                for (functions.items) |ex| {
                    if (std.mem.eql(u8, ex.name, fdecl.name)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) {
                    self.allocator.free(fdecl.params);
                } else {
                    try functions.append(self.allocator, fdecl);
                }
                continue;
            }
            _ = self.advance();
        }

        return .{
            .allocator = self.allocator,
            .consts = try consts.toOwnedSlice(self.allocator),
            .enums = try enums.toOwnedSlice(self.allocator),
            .structs = try self.known_structs.toOwnedSlice(self.allocator),
            .functions = try functions.toOwnedSlice(self.allocator),
            .exports = try exports.toOwnedSlice(self.allocator),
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
        "alignas",   "alignof",  "and",        "and_eq",   "asm",       "auto",
        "bitand",    "bitor",    "bool",       "break",    "case",      "catch",
        "char",      "char8_t",  "char16_t",   "char32_t", "class",     "co_await",
        "co_return", "co_yield", "compl",      "concept",  "const",     "consteval",
        "constexpr", "constinit","continue",   "decltype", "default",   "delete",
        "do",        "double",   "else",       "enum",     "explicit",  "export",
        "extern",    "false",    "final",      "float",    "for",       "friend",
        "goto",      "if",       "inline",     "int",      "long",      "mutable",
        "namespace", "new",      "noexcept",   "not",      "not_eq",    "nullptr",
        "operator",  "or",       "or_eq",      "override", "private",   "protected",
        "public",    "register", "requires",   "restrict", "return",    "short",
        "signed",    "sizeof",   "static",     "struct",   "switch",    "template",
        "this",      "thread_local", "throw",  "true",     "try",       "typedef",
        "typeid",    "typename", "union",      "unsigned", "using",     "virtual",
        "void",      "volatile", "wchar_t",    "while",    "xor",       "xor_eq",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn isScriptExportsReserved(name: []const u8) bool {
    const reserved = [_][]const u8{
        "bind",        "bindAll",     "reset",     "eng",
        "mod",         "bound_count", "last_status", "kExportCount",
        "kInvalidFn",  "decodeReturnString",
    };
    for (reserved) |r| {
        if (std.mem.eql(u8, name, r)) return true;
    }
    return false;
}

fn appendSanitizedIdent(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    for (name) |c| {
        try out.append(allocator, if (c == '$') '_' else c);
    }
    if (isCKeyword(name)) try out.append(allocator, '_');
}

fn appendSanitizedExportMethodName(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    for (name) |c| {
        try out.append(allocator, if (c == '$') '_' else c);
    }
    if (isCKeyword(name) or isScriptExportsReserved(name)) try out.append(allocator, '_');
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

fn matchesExportFilter(name: []const u8, filter_prefix: ?[]const u8) bool {
    const pfx = filter_prefix orelse return true;
    if (pfx.len == 0) return true;
    return std.mem.startsWith(u8, name, pfx);
}

fn cppFieldDefault(ty: HostType) []const u8 {
    return switch (ty) {
        .bool => "false",
        .u8, .u16, .u32 => "0u",
        .i8, .i16, .i32 => "0",
        .i64 => "0LL",
        .u64 => "0ULL",
        .f32 => "0.0f",
        .f64 => "0.0",
        .string => "{}",
        .vec2f => "{0.0f, 0.0f}",
        else => "0",
    };
}

fn appendCppValBoxExpr(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    ty: HostType,
    expr: []const u8,
) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_bool({s})", .{expr}),
        .u8, .u16 => try out.print(allocator, "tsfg_val_u32(static_cast<uint32_t>({s}))", .{expr}),
        .i8, .i16 => try out.print(allocator, "tsfg_val_i32(static_cast<int32_t>({s}))", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "tsfg_val_u64({s})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_vec2f({s}.x, {s}.y)", .{ expr, expr }),
        else => try out.appendSlice(allocator, "tsfg_val_undef()"),
    }
}

fn appendCppValUnboxExpr(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    ty: HostType,
    expr: []const u8,
) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_as_bool({s})", .{expr}),
        .u8 => try out.print(allocator, "static_cast<uint8_t>(tsfg_val_as_u32({s}))", .{expr}),
        .i8 => try out.print(allocator, "static_cast<int8_t>(tsfg_val_as_i32({s}))", .{expr}),
        .u16 => try out.print(allocator, "static_cast<uint16_t>(tsfg_val_as_u32({s}))", .{expr}),
        .i16 => try out.print(allocator, "static_cast<int16_t>(tsfg_val_as_i32({s}))", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_as_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_as_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_as_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "tsfg_val_as_u64({s})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_as_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_as_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_as_vec2f({s})", .{expr}),
        else => try out.appendSlice(allocator, "0"),
    }
}

fn appendCValBoxExpr(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    ty: HostType,
    expr: []const u8,
) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_bool({s})", .{expr}),
        .u8, .u16 => try out.print(allocator, "tsfg_val_u32((uint32_t){s})", .{expr}),
        .i8, .i16 => try out.print(allocator, "tsfg_val_i32((int32_t){s})", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "tsfg_val_u64({s})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_vec2f({s}.x, {s}.y)", .{ expr, expr }),
        else => try out.appendSlice(allocator, "tsfg_val_undef()"),
    }
}

fn appendCValUnboxExpr(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    ty: HostType,
    expr: []const u8,
) !void {
    switch (ty) {
        .bool => try out.print(allocator, "tsfg_val_as_bool({s})", .{expr}),
        .u8 => try out.print(allocator, "(uint8_t)tsfg_val_as_u32({s})", .{expr}),
        .i8 => try out.print(allocator, "(int8_t)tsfg_val_as_i32({s})", .{expr}),
        .u16 => try out.print(allocator, "(uint16_t)tsfg_val_as_u32({s})", .{expr}),
        .i16 => try out.print(allocator, "(int16_t)tsfg_val_as_i32({s})", .{expr}),
        .i32 => try out.print(allocator, "tsfg_val_as_i32({s})", .{expr}),
        .u32 => try out.print(allocator, "tsfg_val_as_u32({s})", .{expr}),
        .i64 => try out.print(allocator, "tsfg_val_as_i64({s})", .{expr}),
        .u64 => try out.print(allocator, "tsfg_val_as_u64({s})", .{expr}),
        .f32 => try out.print(allocator, "tsfg_val_as_f32({s})", .{expr}),
        .f64 => try out.print(allocator, "tsfg_val_as_f64({s})", .{expr}),
        .vec2f => try out.print(allocator, "tsfg_val_as_vec2f({s})", .{expr}),
        else => try out.appendSlice(allocator, "0"),
    }
}

/// Generate a self-contained C++20/17 header for `tsfgc bindgen --lang cpp`.
pub fn generateCppHeaderAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    namespace: ?[]const u8,
    class_name: ?[]const u8,
) ![]u8 {
    return generateCppHeaderWithOptionsAlloc(allocator, spec, input_label, .{
        .namespace = namespace,
        .class_name = class_name,
    });
}

/// Generate a self-contained C++20/17 header with optional bidirectional ScriptExports (`--exports`).
pub fn generateCppHeaderWithOptionsAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    opts: CppGenOpts,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const cls = opts.class_name orelse "HostBindings";
    const exp_cls = opts.exports_class orelse "ScriptExports";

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
    if (opts.namespace) |ns_raw| {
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

    // Flat value struct views
    if (spec.structs.len > 0) {
        try out.appendSlice(allocator, "// Shared flat value structs\n");
        for (spec.structs) |st| {
            try out.print(allocator, "struct {s} {{\n", .{st.name});
            for (st.fields) |fld| {
                try out.appendSlice(allocator, "    ");
                if (fld.ty == .string) {
                    try out.appendSlice(allocator, "std::string_view ");
                } else if (fld.ty == .vec2f) {
                    try out.appendSlice(allocator, "Vec2f ");
                } else {
                    try out.print(allocator, "{s} ", .{fld.ty.cTypeName()});
                }
                try appendSanitizedIdent(&out, allocator, fld.name);
                if (fld.ty == .string or fld.ty == .vec2f) {
                    try out.print(allocator, "{s};\n", .{cppFieldDefault(fld.ty)});
                } else {
                    try out.print(allocator, " = {s};\n", .{cppFieldDefault(fld.ty)});
                }
            }
            try out.appendSlice(allocator, "};\n\n");
        }
    }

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
        \\        void decodeObj(void* s) {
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
        \\
        \\        void decode(const TsfgVal* args, uint32_t argc, uint32_t idx) {
        \\            if (args == nullptr || idx >= argc || args[idx].tag != TSFG_TAG_STRING || args[idx].payload == 0) {
        \\                view = std::string_view();
        \\                return;
        \\            }
        \\            decodeObj(tsfg_val_as_ptr(args[idx]));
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
        try out.appendSlice(allocator, "    static int32_t trampoline_");
        try appendSanitizedIdent(&out, allocator, f.name);
        try out.appendSlice(
            allocator,
            "(\n" ++
                "        TsfgEngineHandle eng,\n" ++
                "        void* env_obj,\n" ++
                "        const TsfgVal* args,\n" ++
                "        uint32_t argc,\n" ++
                "        TsfgVal* out_val) {\n" ++
                "        (void)env_obj;\n" ++
                "        (void)args;\n" ++
                "        (void)argc;\n" ++
                "        Host* host = static_cast<Host*>(tsfg_engine_get_user_data(eng));\n" ++
                "        if (!host) {\n" ++
                "            if (out_val) *out_val = tsfg_val_undef();\n" ++
                "            tsfg_rt_set_trap(eng, TSFG_TRAP_INVALID_HANDLE);\n" ++
                "            return TSFG_TRAP_INVALID_HANDLE;\n" ++
                "        }\n",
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
                .value_struct => {
                    const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                    try out.print(allocator, "        {s} p{d}{{}};\n", .{ st.name, idx });
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.ty == .string) {
                            try out.print(allocator, "        StringArg p{d}_f{d}_str;\n", .{ idx, fi });
                        }
                    }
                    try out.print(allocator, "        if (args != nullptr && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n", .{ idx, idx, idx });
                    try out.print(allocator, "            void* p{d}_obj = tsfg_val_as_ptr(args[{d}]);\n", .{ idx, idx });
                    try out.print(allocator, "            if (p{d}_obj != nullptr) {{\n", .{idx});
                    for (st.fields, 0..) |fld, fi| {
                        const slot = fld.slot_index;
                        if (fld.ty == .string) {
                            try out.print(allocator, "                p{d}_f{d}_str.decodeObj(tsfg_rt_obj_get_ref(p{d}_obj, {d}u));\n", .{ idx, fi, idx, slot });
                            try out.print(allocator, "                p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.print(allocator, " = p{d}_f{d}_str.view;\n", .{ idx, fi });
                        } else {
                            try out.print(allocator, "                {{\n                    TsfgVal fv = tsfg_val_undef();\n                    fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(p{d}_obj, {d}u));\n                    fv.payload = tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                    p{d}.", .{ idx, 1 + 2 * slot, idx, 1 + 2 * slot + 1, idx });
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, " = ");
                            try appendCppValUnboxExpr(&out, allocator, fld.ty, "fv");
                            try out.appendSlice(allocator, ";\n                }\n");
                        }
                    }
                    try out.appendSlice(allocator, "            }\n        }\n");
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
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => "        void* ret = ",
            .scratch_span_u8, .read_scratch_span_u8 => "        const uint64_t ret = ",
        };
        try out.print(allocator, "{s}host->", .{call_prefix});
        try appendSanitizedIdent(&out, allocator, f.name);
        try out.append(allocator, '(');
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
            .value_struct => {
                try out.appendSlice(allocator, "        if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n");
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
            "        if (tsfg_rt_register_host_fn(eng, \"{s}\", &trampoline_",
            .{f.name},
        );
        try appendSanitizedIdent(&out, allocator, f.name);
        try out.appendSlice(allocator, ") != 0) return false;\n");
    }
    try out.appendSlice(allocator, "        return true;\n    }\n");
    try out.appendSlice(allocator, "};\n");

    // Bidirectional strongly-typed ScriptExports invoker (`--exports`)
    if (opts.emit_exports) {
        var filtered: std.ArrayListUnmanaged(FnDecl) = .empty;
        defer filtered.deinit(allocator);
        for (spec.exports) |ex| {
            if (matchesExportFilter(ex.name, opts.exports_prefix)) {
                try filtered.append(allocator, ex);
            }
        }

        try out.print(allocator, "\nstruct {s} {{\n", .{exp_cls});
        try out.print(allocator, "    static constexpr uint32_t kExportCount = {d}u;\n", .{filtered.items.len});
        try out.appendSlice(allocator, "    static constexpr uint32_t kInvalidFn = 0xFFFFFFFFu;\n\n");
        try out.appendSlice(allocator, "    TsfgEngineHandle eng = nullptr;\n");
        try out.appendSlice(allocator, "    TsfgModuleHandle mod = nullptr;\n");
        try out.appendSlice(allocator, "    uint32_t bound_count = 0u;\n");
        try out.appendSlice(allocator, "    int32_t last_status = 0;\n");
        for (filtered.items) |ex| {
            try out.appendSlice(allocator, "    uint32_t fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.appendSlice(allocator, " = kInvalidFn;\n");
        }
        try out.appendSlice(allocator, "\n    bool bind(TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n");
        try out.appendSlice(allocator, "        this->eng = e;\n");
        try out.appendSlice(allocator, "        this->mod = m;\n");
        try out.appendSlice(allocator, "        this->bound_count = 0u;\n");
        try out.appendSlice(allocator, "        this->last_status = 0;\n");
        for (filtered.items) |ex| {
            try out.appendSlice(allocator, "        this->fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.appendSlice(allocator, " = kInvalidFn;\n");
        }
        try out.appendSlice(allocator, "        if (!e || !m) return false;\n");
        if (filtered.items.len > 0) {
            try out.appendSlice(allocator, "        uint32_t idx = 0u;\n");
            for (filtered.items) |ex| {
                try out.print(allocator, "        if (tsfg_module_find_export(m, \"{s}\", &idx) == 0) {{ this->fn_", .{ex.name});
                try appendSanitizedIdent(&out, allocator, ex.name);
                try out.appendSlice(allocator, " = idx; ++this->bound_count; }\n");
            }
        }
        try out.appendSlice(allocator, "        return kExportCount == 0u || this->bound_count > 0u;\n");
        try out.appendSlice(allocator, "    }\n\n");
        try out.appendSlice(allocator, "    bool bindAll(TsfgEngineHandle e, TsfgModuleHandle m) noexcept {\n");
        try out.appendSlice(allocator, "        return bind(e, m) && this->bound_count == kExportCount;\n");
        try out.appendSlice(allocator, "    }\n\n");
        try out.appendSlice(allocator, "    void reset() noexcept {\n");
        try out.appendSlice(allocator, "        (void)bind(nullptr, nullptr);\n");
        try out.appendSlice(allocator, "    }\n\n");

        for (filtered.items) |ex| {
            try out.appendSlice(allocator, "    bool has_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.appendSlice(allocator, "() const noexcept { return this->fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.appendSlice(allocator, " != kInvalidFn; }\n");
        }

        // String return decode helper
        var any_str_ret = false;
        for (filtered.items) |ex| {
            if (ex.ret == .string) {
                any_str_ret = true;
                break;
            }
        }
        if (any_str_ret) {
            try out.appendSlice(allocator,
                \\
                \\    static std::string decodeReturnString(TsfgVal v) {
                \\        if (v.tag != TSFG_TAG_STRING || v.payload == 0) return {};
                \\        void* s = tsfg_val_as_ptr(v);
                \\        if (!s) return {};
                \\        char sbuf[256];
                \\        const size_t need = tsfg_rt_string_copy_utf8_lossy(
                \\            s, reinterpret_cast<uint8_t*>(sbuf), sizeof(sbuf));
                \\        if (need <= sizeof(sbuf)) return std::string(sbuf, need);
                \\        std::string res(need, '\0');
                \\        tsfg_rt_string_copy_utf8_lossy(s, reinterpret_cast<uint8_t*>(res.data()), need);
                \\        return res;
                \\    }
                \\
            );
        }

        for (filtered.items) |ex| {
            try out.append(allocator, '\n');
            try out.appendSlice(allocator, "    ");
            switch (ex.ret) {
                .void => try out.appendSlice(allocator, "void "),
                .string => try out.appendSlice(allocator, "std::string "),
                .vec2f => try out.appendSlice(allocator, "Vec2f "),
                .value_struct => try out.print(allocator, "{s} ", .{ex.ret_struct_name.?}),
                else => try out.print(allocator, "{s} ", .{ex.ret.cTypeName()}),
            }
            try appendSanitizedExportMethodName(&out, allocator, ex.name);
            try out.append(allocator, '(');
            for (ex.params, 0..) |p, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                switch (p.ty) {
                    .string => try out.appendSlice(allocator, "std::string_view "),
                    .vec2f => try out.appendSlice(allocator, "Vec2f "),
                    .value_struct => try out.print(allocator, "const {s}& ", .{p.struct_name.?}),
                    else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
                }
                try appendSanitizedIdent(&out, allocator, p.name);
            }
            try out.appendSlice(allocator, ") {\n");

            const default_ret_stmt: []const u8 = switch (ex.ret) {
                .void => "return;",
                .bool => "return false;",
                .u8, .u16, .u32 => "return 0u;",
                .i8, .i16, .i32 => "return 0;",
                .i64 => "return 0LL;",
                .u64 => "return 0ULL;",
                .f32 => "return 0.0f;",
                .f64 => "return 0.0;",
                .vec2f => "return Vec2f{0.0f, 0.0f};",
                .string => "return std::string();",
                .value_struct => "return {};",
                else => "return 0;",
            };

            try out.appendSlice(allocator, "        if (!this->eng || !this->mod || this->fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.print(
                allocator,
                " == kInvalidFn) {{\n" ++
                    "            this->last_status = -1;\n" ++
                    "            {s}\n" ++
                    "        }}\n",
                .{default_ret_stmt},
            );

            if (ex.canUseFastEvalI32()) {
                try out.appendSlice(allocator, "        int32_t tsfg__i32_out = 0;\n");
                try out.appendSlice(allocator, "        this->last_status = tsfg_module_eval_i32(this->mod, this->fn_");
                try appendSanitizedIdent(&out, allocator, ex.name);
                if (ex.params.len >= 1) {
                    try out.appendSlice(allocator, ", static_cast<int32_t>(");
                    try appendSanitizedIdent(&out, allocator, ex.params[0].name);
                    try out.append(allocator, ')');
                } else {
                    try out.appendSlice(allocator, ", 0");
                }
                if (ex.params.len >= 2) {
                    try out.appendSlice(allocator, ", static_cast<int32_t>(");
                    try appendSanitizedIdent(&out, allocator, ex.params[1].name);
                    try out.append(allocator, ')');
                } else {
                    try out.appendSlice(allocator, ", 0");
                }
                try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
                switch (ex.ret) {
                    .void => {},
                    .bool => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return tsfg__i32_out != 0;\n", .{default_ret_stmt}),
                    .u32 => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<uint32_t>(tsfg__i32_out);\n", .{default_ret_stmt}),
                    else => try out.print(allocator, "        if (this->last_status != 0) {s}\n        return static_cast<{s}>(tsfg__i32_out);\n", .{ default_ret_stmt, ex.ret.cTypeName() }),
                }
                try out.appendSlice(allocator, "    }\n");
                continue;
            }

            var has_managed_arg = false;
            for (ex.params) |p| {
                if (p.ty == .string or p.ty == .value_struct) {
                    has_managed_arg = true;
                    break;
                }
            }

            if (ex.params.len > 0) {
                try out.print(allocator, "        alignas(8) TsfgVal tsfg__args[{d}] = {{}};\n", .{ex.params.len});
                if (has_managed_arg) {
                    try out.print(
                        allocator,
                        "        tsfg_rt_clear_trap_if_idle(this->eng);\n" ++
                            "        bool tsfg__alloc_err = false;\n" ++
                            "        ::tsfg::ScopedShadowFrame tsfg__sf(this->eng, tsfg__args, {d}u);\n",
                        .{ex.params.len},
                    );
                }
                for (ex.params, 0..) |p, idx| {
                    var pname_buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer pname_buf.deinit(allocator);
                    try appendSanitizedIdent(&pname_buf, allocator, p.name);
                    const pname = pname_buf.items;

                    switch (p.ty) {
                        .string => {
                            try out.print(
                                allocator,
                                "        {{\n" ++
                                    "            void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n" ++
                                    "                this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size()));\n" ++
                                    "            if (!tsfg__sobj) tsfg__alloc_err = true;\n" ++
                                    "            tsfg__args[{d}] = tsfg_val_string(tsfg__sobj);\n" ++
                                    "        }}\n",
                                .{ pname, pname, pname, idx },
                            );
                        },
                        .value_struct => {
                            const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                            try out.print(
                                allocator,
                                "        {{\n            void* tsfg__obj = tsfg_rt_alloc_obj(this->eng, 1ULL, {d}u, {d}u);\n" ++
                                    "            if (!tsfg__obj) tsfg__alloc_err = true;\n" ++
                                    "            tsfg__args[{d}] = tsfg_val_ref(tsfg__obj);\n" ++
                                    "            if (tsfg__obj != nullptr) {{\n",
                                .{ 1 + 2 * st.fields.len, st.fields.len, idx },
                            );
                            for (st.fields) |fld| {
                                const slot = fld.slot_index;
                                var fname_buf: std.ArrayListUnmanaged(u8) = .empty;
                                defer fname_buf.deinit(allocator);
                                try appendSanitizedIdent(&fname_buf, allocator, fld.name);
                                const fexpr = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ pname, fname_buf.items });
                                defer allocator.free(fexpr);

                                if (fld.ty == .string) {
                                    try out.print(
                                        allocator,
                                        "                {{\n" ++
                                            "                    void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n" ++
                                            "                        this->eng, reinterpret_cast<const uint8_t*>({s}.data() ? {s}.data() : \"\"), static_cast<uint32_t>({s}.size()));\n" ++
                                            "                    if (!tsfg__sobj) tsfg__alloc_err = true;\n" ++
                                            "                    tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n" ++
                                            "                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(tsfg__sobj ? TSFG_TAG_STRING : TSFG_TAG_NULL));\n" ++
                                            "                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(reinterpret_cast<uintptr_t>(tsfg__sobj)));\n" ++
                                            "                    tsfg_rt_obj_set_ref(this->eng, tsfg__obj, {d}u, tsfg__sobj);\n" ++
                                            "                }}\n",
                                        .{ fexpr, fexpr, fexpr, idx, 1 + 2 * slot, 1 + 2 * slot + 1, slot },
                                    );
                                } else {
                                    try out.appendSlice(allocator, "                {\n                    const TsfgVal tsfg__fv = ");
                                    try appendCppValBoxExpr(&out, allocator, fld.ty, fexpr);
                                    try out.print(
                                        allocator,
                                        ";\n                    tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n" ++
                                            "                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, static_cast<uint64_t>(tsfg__fv.tag));\n" ++
                                            "                    tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, tsfg__fv.payload);\n" ++
                                            "                }}\n",
                                        .{ idx, 1 + 2 * slot, 1 + 2 * slot + 1 },
                                    );
                                }
                            }
                            try out.appendSlice(allocator, "            }\n        }\n");
                        },
                        else => {
                            try out.print(allocator, "        tsfg__args[{d}] = ", .{idx});
                            try appendCppValBoxExpr(&out, allocator, p.ty, pname);
                            try out.appendSlice(allocator, ";\n");
                        },
                    }
                }
                if (has_managed_arg) {
                    try out.print(
                        allocator,
                        "        const int32_t tsfg__trap_after = tsfg_rt_get_trap(this->eng);\n" ++
                            "        if (tsfg__alloc_err || tsfg__trap_after != TSFG_TRAP_NONE) {{\n" ++
                            "            this->last_status = (tsfg__trap_after == TSFG_TRAP_OOM) ? 3 : 2;\n" ++
                            "            {s}\n" ++
                            "        }}\n",
                        .{default_ret_stmt},
                    );
                }
            }

            try out.appendSlice(allocator, "        TsfgVal tsfg__ret = tsfg_val_undef();\n");
            try out.appendSlice(allocator, "        this->last_status = tsfg_module_call_idx(this->mod, this->fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            if (ex.params.len > 0) {
                try out.print(allocator, ", tsfg__args, {d}u, &tsfg__ret);\n", .{ex.params.len});
            } else {
                try out.appendSlice(allocator, ", nullptr, 0u, &tsfg__ret);\n");
            }

            switch (ex.ret) {
                .void => {},
                .string => try out.appendSlice(allocator, "        if (this->last_status != 0) return {};\n        return decodeReturnString(tsfg__ret);\n"),
                .value_struct => {
                    const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                    try out.print(allocator, "        {s} tsfg__out_s{{}};\n", .{st.name});
                    try out.appendSlice(allocator, "        if (this->last_status != 0 || tsfg__ret.tag != TSFG_TAG_REF || tsfg__ret.payload == 0) return tsfg__out_s;\n");
                    try out.appendSlice(allocator, "        void* tsfg__ret_obj = tsfg_val_as_ptr(tsfg__ret);\n");
                    try out.appendSlice(allocator, "        if (!tsfg__ret_obj) return tsfg__out_s;\n");
                    for (st.fields) |fld| {
                        const slot = fld.slot_index;
                        try out.print(
                            allocator,
                            "        {{\n            TsfgVal tsfg__fv = tsfg_val_undef();\n            tsfg__fv.tag = static_cast<uint16_t>(tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u));\n            tsfg__fv.payload = tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n            tsfg__out_s.",
                            .{ 1 + 2 * slot, 1 + 2 * slot + 1 },
                        );
                        try appendSanitizedIdent(&out, allocator, fld.name);
                        try out.appendSlice(allocator, " = ");
                        try appendCppValUnboxExpr(&out, allocator, fld.ty, "tsfg__fv");
                        try out.appendSlice(allocator, ";\n        }\n");
                    }
                    try out.appendSlice(allocator, "        return tsfg__out_s;\n");
                },
                else => {
                    try out.print(allocator, "        if (this->last_status != 0) {s}\n        return ", .{default_ret_stmt});
                    try appendCppValUnboxExpr(&out, allocator, ex.ret, "tsfg__ret");
                    try out.appendSlice(allocator, ";\n");
                },
            }
            try out.appendSlice(allocator, "    }\n");
        }
        try out.appendSlice(allocator, "};\n");
    }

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
    return generateCHeaderWithOptionsAlloc(allocator, spec, input_label, .{
        .prefix = prefix,
    });
}

/// Generate a clean C99 header with optional bidirectional `<Prefix>ScriptExports` (`--exports`).
pub fn generateCHeaderWithOptionsAlloc(
    allocator: std.mem.Allocator,
    spec: *const ParsedSpec,
    input_label: []const u8,
    opts: CGenOpts,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const pfx = try appendPrefixVariants(allocator, opts.prefix);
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

    // Flat value struct views
    if (spec.structs.len > 0) {
        try out.appendSlice(allocator, "/* Shared flat value structs */\n");
        for (spec.structs) |st| {
            try out.print(allocator, "typedef struct {s} {{\n", .{st.name});
            for (st.fields) |fld| {
                try out.appendSlice(allocator, "    ");
                if (fld.ty == .string) {
                    try out.print(allocator, "{s}StrView ", .{pfx.pascal});
                } else {
                    try out.print(allocator, "{s} ", .{fld.ty.cTypeName()});
                }
                try appendSanitizedIdent(&out, allocator, fld.name);
                try out.appendSlice(allocator, ";\n");
            }
            try out.print(allocator, "}} {s};\n\n", .{st.name});
        }
    }

    // Typed C vtable
    try out.print(allocator, "typedef struct {s}HostVtable {{\n", .{pfx.pascal});
    if (spec.functions.len == 0) {
        try out.appendSlice(allocator, "    int _unused;\n");
    } else {
        for (spec.functions) |f| {
            try out.appendSlice(allocator, "    ");
            switch (f.ret) {
                .string => try out.print(allocator, "{s}StrView", .{pfx.pascal}),
                .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void*"),
                .scratch_span_u8, .read_scratch_span_u8 => try out.appendSlice(allocator, "uint64_t"),
                else => try out.appendSlice(allocator, f.ret.cTypeName()),
            }
            try out.appendSlice(allocator, " (*");
            try appendSanitizedIdent(&out, allocator, f.name);
            try out.appendSlice(allocator, ")(void* tsfg__user_data");
            for (f.params) |p| {
                try out.appendSlice(allocator, ", ");
                switch (p.ty) {
                    .string => try out.print(allocator, "{s}StrView ", .{pfx.pascal}),
                    .arr_u8, .scratch_span_u8, .read_scratch_span_u8 => try out.print(allocator, "{s}ByteSlice ", .{pfx.pascal}),
                    .value_struct => try out.print(allocator, "const {s}* ", .{p.struct_name.?}),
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
        var f_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer f_ident_buf.deinit(allocator);
        try appendSanitizedIdent(&f_ident_buf, allocator, f.name);
        const f_ident = f_ident_buf.items;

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
            .{ pfx.snake, f_ident, pfx.pascal, pfx.pascal, f_ident },
        );

        var has_scratch_param = false;
        var heap_buf_names: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (heap_buf_names.items) |bn| allocator.free(bn);
            heap_buf_names.deinit(allocator);
        }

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
                .vec2f => try out.print(allocator, "    TsfgVec2f p{d} = {{ 0.0f, 0.0f }};\n    if (args != NULL && argc > {d}u) p{d} = tsfg_val_as_vec2f(args[{d}]);\n", .{ idx, idx, idx, idx }),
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
                    for (heap_buf_names.items) |prev_bn| {
                        try out.print(allocator, "                    if ({s}) free({s});\n", .{ prev_bn, prev_bn });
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
                    try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_hbuf", .{idx}));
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
                    for (heap_buf_names.items) |prev_bn| {
                        try out.print(allocator, "                        if ({s}) free({s});\n", .{ prev_bn, prev_bn });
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
                    try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_hbuf", .{idx}));
                },
                .scratch_span_u8, .read_scratch_span_u8 => {
                    has_scratch_param = true;
                    try out.print(allocator, "    {s}ByteSlice p{d} = {s}_decode_scratch_span(eng, args, argc, {d}u);\n", .{ pfx.pascal, idx, pfx.snake, idx });
                },
                .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64 => {
                    try out.print(allocator, "    void* p{d} = (args != NULL && argc > {d}u && (args[{d}].tag == TSFG_TAG_ARRAY || args[{d}].tag == TSFG_TAG_SPAN)) ? tsfg_val_as_ptr(args[{d}]) : NULL;\n", .{ idx, idx, idx, idx, idx });
                },
                .value_struct => {
                    const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                    try out.print(allocator, "    {s} p{d};\n    memset(&p{d}, 0, sizeof(p{d}));\n", .{ st.name, idx, idx, idx });
                    for (st.fields, 0..) |fld, fi| {
                        if (fld.ty == .string) {
                            try out.print(allocator, "    char p{d}_f{d}_sbuf[256];\n", .{ idx, fi });
                            try out.print(allocator, "    char* p{d}_f{d}_hbuf = NULL;\n", .{ idx, fi });
                            try out.print(allocator, "    p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, ".data = \"\";\n");
                        }
                    }
                    try out.print(allocator, "    if (args != NULL && argc > {d}u && args[{d}].tag == TSFG_TAG_REF && args[{d}].payload != 0) {{\n", .{ idx, idx, idx });
                    try out.print(allocator, "        void* p{d}_obj = tsfg_val_as_ptr(args[{d}]);\n", .{ idx, idx });
                    try out.print(allocator, "        if (p{d}_obj != NULL) {{\n", .{idx});
                    for (st.fields, 0..) |fld, fi| {
                        const slot = fld.slot_index;
                        if (fld.ty == .string) {
                            try out.print(allocator, "            void* s_f{d} = tsfg_rt_obj_get_ref(p{d}_obj, {d}u);\n", .{ fi, idx, slot });
                            try out.print(allocator, "            if (s_f{d}) {{\n", .{fi});
                            try out.print(allocator, "                size_t need = tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_sbuf, sizeof(p{d}_f{d}_sbuf));\n", .{ fi, idx, fi, idx, fi });
                            try out.print(allocator, "                if (need <= sizeof(p{d}_f{d}_sbuf)) {{\n", .{ idx, fi });
                            try out.print(allocator, "                    p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.print(allocator, ".data = p{d}_f{d}_sbuf;\n", .{ idx, fi });
                            try out.print(allocator, "                    p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, ".len = (uint32_t)need;\n");
                            try out.appendSlice(allocator, "                } else {\n");
                            try out.print(allocator, "                    p{d}_f{d}_hbuf = (char*)malloc(need);\n", .{ idx, fi });
                            try out.print(allocator, "                    if (!p{d}_f{d}_hbuf) {{\n", .{ idx, fi });
                            for (heap_buf_names.items) |prev_bn| {
                                try out.print(allocator, "                        if ({s}) free({s});\n", .{ prev_bn, prev_bn });
                            }
                            try out.appendSlice(allocator,
                                "                        if (out_val) *out_val = tsfg_val_undef();\n" ++
                                    "                        tsfg_rt_set_trap(eng, TSFG_TRAP_OOM);\n" ++
                                    "                        return TSFG_TRAP_OOM;\n" ++
                                    "                    }\n",
                            );
                            try out.print(allocator, "                    tsfg_rt_string_copy_utf8_lossy(s_f{d}, (uint8_t*)p{d}_f{d}_hbuf, need);\n", .{ fi, idx, fi });
                            try out.print(allocator, "                    p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.print(allocator, ".data = p{d}_f{d}_hbuf;\n", .{ idx, fi });
                            try out.print(allocator, "                    p{d}.", .{idx});
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, ".len = (uint32_t)need;\n");
                            try out.appendSlice(allocator, "                }\n            }\n");
                            try heap_buf_names.append(allocator, try std.fmt.allocPrint(allocator, "p{d}_f{d}_hbuf", .{ idx, fi }));
                        } else {
                            try out.print(
                                allocator,
                                "            {{\n                TsfgVal fv = tsfg_val_undef();\n                fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                fv.payload = tsfg_rt_obj_get_scalar(p{d}_obj, {d}u);\n                p{d}.",
                                .{ idx, 1 + 2 * slot, idx, 1 + 2 * slot + 1, idx },
                            );
                            try appendSanitizedIdent(&out, allocator, fld.name);
                            try out.appendSlice(allocator, " = ");
                            try appendCValUnboxExpr(&out, allocator, fld.ty, "fv");
                            try out.appendSlice(allocator, ";\n            }\n");
                        }
                    }
                    try out.appendSlice(allocator, "        }\n    }\n");
                },
                .void => {},
            }
        }

        if (has_scratch_param) {
            try out.appendSlice(allocator, "    if (tsfg_rt_get_trap(eng) != TSFG_TRAP_NONE) {\n");
            for (heap_buf_names.items) |bn| {
                try out.print(allocator, "        if ({s}) free({s});\n", .{ bn, bn });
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
            .arr_u8, .arr_u64, .arr_i32, .arr_u32, .arr_i64, .arr_f32, .arr_f64, .value_struct => try out.appendSlice(allocator, "void* ret = "),
            .scratch_span_u8, .read_scratch_span_u8 => try out.appendSlice(allocator, "uint64_t ret = "),
            else => try out.print(allocator, "{s} ret = ", .{f.ret.cTypeName()}),
        }
        try out.print(allocator, "ctx->vtable->{s}(user_data", .{f_ident});
        for (f.params, 0..) |p, idx| {
            if (p.ty == .value_struct) {
                try out.print(allocator, ", &p{d}", .{idx});
            } else {
                try out.print(allocator, ", p{d}", .{idx});
            }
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
            .value_struct => {
                try out.appendSlice(allocator, "    if (out_val) *out_val = ret ? tsfg_val_ref(ret) : tsfg_val_null();\n");
            },
            .scratch_span_u8, .read_scratch_span_u8 => {
                try out.appendSlice(allocator, "    if (out_val) *out_val = tsfg_val_scratch_span(ret);\n");
            },
        }

        // Free any heap fallbacks AFTER return string allocation has copied ret.data.
        for (heap_buf_names.items) |bn| {
            try out.print(allocator, "    if ({s}) free({s});\n", .{ bn, bn });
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
        var f_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer f_ident_buf.deinit(allocator);
        try appendSanitizedIdent(&f_ident_buf, allocator, f.name);
        const f_ident = f_ident_buf.items;

        try out.print(
            allocator,
            "    if (ctx->vtable->{s}) {{\n" ++
                "        if (tsfg_rt_register_host_fn(eng, \"{s}\", {s}_trampoline_{s}) != 0) return -1;\n" ++
                "    }}\n",
            .{ f_ident, f.name, pfx.snake, f_ident },
        );
    }
    try out.appendSlice(allocator, "    return 0;\n}\n\n");

    // Bidirectional C99 ScriptExports handle + typed call wrappers (`--exports`)
    if (opts.emit_exports) {
        var filtered: std.ArrayListUnmanaged(FnDecl) = .empty;
        defer filtered.deinit(allocator);
        for (spec.exports) |ex| {
            if (matchesExportFilter(ex.name, opts.exports_prefix)) {
                try filtered.append(allocator, ex);
            }
        }

        try out.print(allocator, "#define {s}_EXPORT_FN_COUNT {d}u\n", .{ pfx.upper, filtered.items.len });
        try out.print(allocator, "#define {s}_INVALID_FN_IDX 0xFFFFFFFFu\n\n", .{pfx.upper});

        try out.print(allocator, "typedef struct {s}ScriptExports {{\n", .{pfx.pascal});
        try out.appendSlice(allocator, "    TsfgEngineHandle eng;\n");
        try out.appendSlice(allocator, "    TsfgModuleHandle mod;\n");
        try out.appendSlice(allocator, "    uint32_t bound_count;\n");
        for (filtered.items) |ex| {
            try out.appendSlice(allocator, "    uint32_t fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.appendSlice(allocator, ";\n");
        }
        try out.print(allocator, "}} {s}ScriptExports;\n\n", .{pfx.pascal});

        try out.print(
            allocator,
            "static inline int32_t {s}_bind_exports(TsfgEngineHandle eng, TsfgModuleHandle mod, {s}ScriptExports* out) {{\n" ++
                "    if (!out) return -1;\n" ++
                "    out->eng = eng;\n" ++
                "    out->mod = mod;\n" ++
                "    out->bound_count = 0u;\n",
            .{ pfx.snake, pfx.pascal },
        );
        for (filtered.items) |ex| {
            try out.appendSlice(allocator, "    out->fn_");
            try appendSanitizedIdent(&out, allocator, ex.name);
            try out.print(allocator, " = {s}_INVALID_FN_IDX;\n", .{pfx.upper});
        }
        try out.appendSlice(allocator, "    if (!eng || !mod) return -1;\n");
        if (filtered.items.len > 0) {
            try out.appendSlice(allocator, "    uint32_t idx = 0u;\n");
            for (filtered.items) |ex| {
                try out.print(allocator, "    if (tsfg_module_find_export(mod, \"{s}\", &idx) == 0) {{ out->fn_", .{ex.name});
                try appendSanitizedIdent(&out, allocator, ex.name);
                try out.appendSlice(allocator, " = idx; out->bound_count += 1u; }\n");
            }
        }
        try out.appendSlice(allocator, "    return 0;\n}\n\n");

        for (filtered.items) |ex| {
            var ex_ident_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer ex_ident_buf.deinit(allocator);
            try appendSanitizedIdent(&ex_ident_buf, allocator, ex.name);
            const ex_ident = ex_ident_buf.items;

            try out.print(allocator, "static inline int32_t {s}_call_{s}(const {s}ScriptExports* tsfg__exp", .{ pfx.snake, ex_ident, pfx.pascal });
            for (ex.params) |p| {
                try out.appendSlice(allocator, ", ");
                switch (p.ty) {
                    .string => try out.print(allocator, "{s}StrView ", .{pfx.pascal}),
                    .value_struct => try out.print(allocator, "const {s}* ", .{p.struct_name.?}),
                    else => try out.print(allocator, "{s} ", .{p.ty.cTypeName()}),
                }
                try appendSanitizedIdent(&out, allocator, p.name);
            }
            switch (ex.ret) {
                .void => {},
                .string => try out.appendSlice(allocator, ", char* tsfg__out_buf, size_t tsfg__out_cap, size_t* tsfg__out_len"),
                .value_struct => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret_struct_name.?}),
                else => try out.print(allocator, ", {s}* tsfg__out_ret", .{ex.ret.cTypeName()}),
            }
            try out.appendSlice(allocator, ") {\n");
            try out.print(allocator, "    if (!tsfg__exp || !tsfg__exp->eng || !tsfg__exp->mod || tsfg__exp->fn_{s} == {s}_INVALID_FN_IDX) return -1;\n", .{ ex_ident, pfx.upper });

            if (ex.canUseFastEvalI32()) {
                try out.appendSlice(allocator, "    int32_t tsfg__i32_out = 0;\n");
                try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_eval_i32(tsfg__exp->mod, tsfg__exp->fn_{s}", .{ex_ident});
                if (ex.params.len >= 1) {
                    try out.appendSlice(allocator, ", (int32_t)");
                    try appendSanitizedIdent(&out, allocator, ex.params[0].name);
                } else {
                    try out.appendSlice(allocator, ", 0");
                }
                if (ex.params.len >= 2) {
                    try out.appendSlice(allocator, ", (int32_t)");
                    try appendSanitizedIdent(&out, allocator, ex.params[1].name);
                } else {
                    try out.appendSlice(allocator, ", 0");
                }
                try out.appendSlice(allocator, ", &tsfg__i32_out);\n");
                switch (ex.ret) {
                    .void => {},
                    .bool => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (tsfg__i32_out != 0);\n"),
                    .u32 => try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = (uint32_t)tsfg__i32_out;\n"),
                    else => try out.print(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) *tsfg__out_ret = ({s})tsfg__i32_out;\n", .{ex.ret.cTypeName()}),
                }
                try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
                continue;
            }

            var has_managed_arg = false;
            for (ex.params) |p| {
                if (p.ty == .string or p.ty == .value_struct) {
                    has_managed_arg = true;
                    break;
                }
            }

            if (ex.params.len > 0) {
                try out.print(allocator, "    TsfgVal tsfg__args[{d}];\n    memset(tsfg__args, 0, sizeof(tsfg__args));\n", .{ex.params.len});
                if (has_managed_arg) {
                    try out.appendSlice(allocator,
                        "    tsfg_rt_clear_trap_if_idle(tsfg__exp->eng);\n" ++
                            "    bool tsfg__alloc_err = false;\n" ++
                            "    TsfgAotShadowFrame tsfg__sf;\n" ++
                            "    tsfg__sf.code_id = 0u;\n" ++
                            "    tsfg__sf.pc_offset = 0u;\n" ++
                            "    tsfg__sf.reserved = 0u;\n" ++
                            "    tsfg__sf.frame_mem = (uint8_t*)tsfg__args;\n" ++
                            "    tsfg__sf.frame_len = sizeof(tsfg__args);\n" ++
                            "    tsfg__sf.prev = NULL;\n" ++
                            "    tsfg_rt_push_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n",
                    );
                }
                for (ex.params, 0..) |p, idx| {
                    var pname_buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer pname_buf.deinit(allocator);
                    try appendSanitizedIdent(&pname_buf, allocator, p.name);
                    const pname = pname_buf.items;

                    switch (p.ty) {
                        .string => {
                            try out.print(
                                allocator,
                                "    {{\n" ++
                                    "        void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n" ++
                                    "            tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len);\n" ++
                                    "        if (!tsfg__sobj) tsfg__alloc_err = true;\n" ++
                                    "        tsfg__args[{d}] = tsfg_val_string(tsfg__sobj);\n" ++
                                    "    }}\n",
                                .{ pname, pname, pname, idx },
                            );
                        },
                        .value_struct => {
                            const st = spec.findStruct(p.struct_name.?) orelse unreachable;
                            try out.print(
                                allocator,
                                "    if ({s} != NULL) {{\n" ++
                                    "        void* tsfg__obj = tsfg_rt_alloc_obj(tsfg__exp->eng, 1ULL, {d}u, {d}u);\n" ++
                                    "        if (!tsfg__obj) tsfg__alloc_err = true;\n" ++
                                    "        tsfg__args[{d}] = tsfg_val_ref(tsfg__obj);\n" ++
                                    "        if (tsfg__obj != NULL) {{\n",
                                .{ pname, 1 + 2 * st.fields.len, st.fields.len, idx },
                            );
                            for (st.fields) |fld| {
                                const slot = fld.slot_index;
                                var fname_buf: std.ArrayListUnmanaged(u8) = .empty;
                                defer fname_buf.deinit(allocator);
                                try appendSanitizedIdent(&fname_buf, allocator, fld.name);
                                const fexpr = try std.fmt.allocPrint(allocator, "{s}->{s}", .{ pname, fname_buf.items });
                                defer allocator.free(fexpr);

                                if (fld.ty == .string) {
                                    try out.print(
                                        allocator,
                                        "            {{\n" ++
                                            "                void* tsfg__sobj = tsfg_rt_alloc_string_utf8(\n" ++
                                            "                    tsfg__exp->eng, (const uint8_t*)({s}.data ? {s}.data : \"\"), {s}.len);\n" ++
                                            "                if (!tsfg__sobj) tsfg__alloc_err = true;\n" ++
                                            "                tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n" ++
                                            "                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)(tsfg__sobj ? TSFG_TAG_STRING : TSFG_TAG_NULL));\n" ++
                                            "                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)(uintptr_t)tsfg__sobj);\n" ++
                                            "                tsfg_rt_obj_set_ref(tsfg__exp->eng, tsfg__obj, {d}u, tsfg__sobj);\n" ++
                                            "            }}\n",
                                        .{ fexpr, fexpr, fexpr, idx, 1 + 2 * slot, 1 + 2 * slot + 1, slot },
                                    );
                                } else {
                                    try out.appendSlice(allocator, "            {\n                TsfgVal tsfg__fv = ");
                                    try appendCValBoxExpr(&out, allocator, fld.ty, fexpr);
                                    try out.print(
                                        allocator,
                                        ";\n                tsfg__obj = tsfg_val_as_ptr(tsfg__args[{d}]);\n" ++
                                            "                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, (uint64_t)tsfg__fv.tag);\n" ++
                                            "                tsfg_rt_obj_set_scalar(tsfg__obj, {d}u, tsfg__fv.payload);\n" ++
                                            "            }}\n",
                                        .{ idx, 1 + 2 * slot, 1 + 2 * slot + 1 },
                                    );
                                }
                            }
                            try out.appendSlice(allocator, "        }\n    } else {\n");
                            try out.print(allocator, "        tsfg__args[{d}] = tsfg_val_null();\n    }}\n", .{idx});
                        },
                        else => {
                            try out.print(allocator, "    tsfg__args[{d}] = ", .{idx});
                            try appendCValBoxExpr(&out, allocator, p.ty, pname);
                            try out.appendSlice(allocator, ";\n");
                        },
                    }
                }
                if (has_managed_arg) {
                    try out.appendSlice(allocator,
                        "    int32_t tsfg__trap_after = tsfg_rt_get_trap(tsfg__exp->eng);\n" ++
                            "    if (tsfg__alloc_err || tsfg__trap_after != TSFG_TRAP_NONE) {\n" ++
                            "        tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n" ++
                            "        return (tsfg__trap_after == TSFG_TRAP_OOM) ? 3 : 2;\n" ++
                            "    }\n",
                    );
                }
            }

            try out.appendSlice(allocator, "    TsfgVal tsfg__ret = tsfg_val_undef();\n");
            if (ex.params.len > 0) {
                try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_call_idx(tsfg__exp->mod, tsfg__exp->fn_{s}, tsfg__args, {d}u, &tsfg__ret);\n", .{ ex_ident, ex.params.len });
            } else {
                try out.print(allocator, "    int32_t tsfg__rc = tsfg_module_call_idx(tsfg__exp->mod, tsfg__exp->fn_{s}, NULL, 0u, &tsfg__ret);\n", .{ex_ident});
            }

            switch (ex.ret) {
                .void => {},
                .string => {
                    try out.appendSlice(allocator,
                        "    if (tsfg__rc == 0) {\n" ++
                            "        size_t tsfg__need = 0u;\n" ++
                            "        if (tsfg__ret.tag == TSFG_TAG_STRING && tsfg__ret.payload != 0) {\n" ++
                            "            void* tsfg__s_obj = tsfg_val_as_ptr(tsfg__ret);\n" ++
                            "            if (tsfg__s_obj) {\n" ++
                            "                size_t tsfg__copy_cap = (tsfg__out_buf != NULL && tsfg__out_cap > 0u) ? (tsfg__out_cap - 1u) : 0u;\n" ++
                            "                tsfg__need = tsfg_rt_string_copy_utf8_lossy(tsfg__s_obj, (uint8_t*)tsfg__out_buf, tsfg__copy_cap);\n" ++
                            "                if (tsfg__out_buf != NULL && tsfg__out_cap > 0u) {\n" ++
                            "                    tsfg__out_buf[tsfg__need < tsfg__out_cap ? tsfg__need : (tsfg__out_cap - 1u)] = '\\0';\n" ++
                            "                }\n" ++
                            "            }\n" ++
                            "        } else if (tsfg__out_buf != NULL && tsfg__out_cap > 0u) {\n" ++
                            "            tsfg__out_buf[0] = '\\0';\n" ++
                            "        }\n" ++
                            "        if (tsfg__out_len != NULL) *tsfg__out_len = tsfg__need;\n" ++
                            "    }\n",
                    );
                },
                .value_struct => {
                    const st = spec.findStruct(ex.ret_struct_name.?) orelse unreachable;
                    try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {\n");
                    try out.appendSlice(allocator, "        memset(tsfg__out_ret, 0, sizeof(*tsfg__out_ret));\n");
                    try out.appendSlice(allocator, "        if (tsfg__ret.tag == TSFG_TAG_REF && tsfg__ret.payload != 0) {\n");
                    try out.appendSlice(allocator, "            void* tsfg__ret_obj = tsfg_val_as_ptr(tsfg__ret);\n");
                    try out.appendSlice(allocator, "            if (tsfg__ret_obj != NULL) {\n");
                    for (st.fields) |fld| {
                        const slot = fld.slot_index;
                        try out.print(
                            allocator,
                            "                {{\n                    TsfgVal tsfg__fv = tsfg_val_undef();\n                    tsfg__fv.tag = (uint16_t)tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n                    tsfg__fv.payload = tsfg_rt_obj_get_scalar(tsfg__ret_obj, {d}u);\n                    tsfg__out_ret->",
                            .{ 1 + 2 * slot, 1 + 2 * slot + 1 },
                        );
                        try appendSanitizedIdent(&out, allocator, fld.name);
                        try out.appendSlice(allocator, " = ");
                        try appendCValUnboxExpr(&out, allocator, fld.ty, "tsfg__fv");
                        try out.appendSlice(allocator, ";\n                }\n");
                    }
                    try out.appendSlice(allocator, "            }\n        }\n    }\n");
                },
                else => {
                    try out.appendSlice(allocator, "    if (tsfg__rc == 0 && tsfg__out_ret != NULL) {\n        *tsfg__out_ret = ");
                    try appendCValUnboxExpr(&out, allocator, ex.ret, "tsfg__ret");
                    try out.appendSlice(allocator, ";\n    }\n");
                },
            }

            if (ex.params.len > 0 and has_managed_arg) {
                try out.appendSlice(allocator, "    tsfg_rt_pop_shadow_frame(tsfg__exp->eng, &tsfg__sf);\n");
            }
            try out.appendSlice(allocator, "    return tsfg__rc;\n}\n\n");
        }
    }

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

    var combined: std.ArrayListUnmanaged(u8) = .empty;
    defer combined.deinit(allocator);

    const first_src = ju.readFileAlloc(allocator, io, abs_in, 16 * 1024 * 1024) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc bindgen: failed to read input '{s}': {s}\n", .{ opts.input_path, @errorName(err) });
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    defer allocator.free(first_src);
    const first_clean = if (first_src.len >= 3 and first_src[0] == 0xEF and first_src[1] == 0xBB and first_src[2] == 0xBF) first_src[3..] else first_src;
    try combined.appendSlice(allocator, first_clean);

    for (opts.extra_inputs) |extra_in| {
        const abs_extra = try ju.resolvePathAlloc(allocator, io, extra_in);
        defer allocator.free(abs_extra);
        const extra_src = ju.readFileAlloc(allocator, io, abs_extra, 16 * 1024 * 1024) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "tsfgc bindgen: failed to read input '{s}': {s}\n", .{ extra_in, @errorName(err) });
            defer allocator.free(msg);
            try ju.writeStderr(io, msg);
            return 2;
        };
        defer allocator.free(extra_src);
        const extra_clean = if (extra_src.len >= 3 and extra_src[0] == 0xEF and extra_src[1] == 0xBB and extra_src[2] == 0xBF) extra_src[3..] else extra_src;
        try combined.append(allocator, '\n');
        try combined.appendSlice(allocator, extra_clean);
    }

    var spec = switch (try parseHostSourceAlloc(allocator, combined.items)) {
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

    var exported_count: usize = 0;
    if (opts.exports) {
        for (spec.exports) |ex| {
            if (matchesExportFilter(ex.name, opts.exports_prefix)) exported_count += 1;
        }
    }

    const input_base = std.fs.path.basename(abs_in);
    const generated = if (std.mem.eql(u8, opts.lang, "cpp"))
        try generateCppHeaderWithOptionsAlloc(allocator, &spec, input_base, .{
            .namespace = opts.namespace,
            .class_name = opts.class_name,
            .emit_exports = opts.exports,
            .exports_class = opts.exports_class,
            .exports_prefix = opts.exports_prefix,
        })
    else if (std.mem.eql(u8, opts.lang, "c"))
        try generateCHeaderWithOptionsAlloc(allocator, &spec, input_base, .{
            .prefix = opts.prefix,
            .emit_exports = opts.exports,
            .exports_prefix = opts.exports_prefix,
        })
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
        ",\"constants\":{d},\"enums\":{d},\"structs\":{d},\"functions\":{d},\"exports\":{d},\"bytes\":{d}}}\n",
        .{ spec.consts.len, spec.enums.len, spec.structs.len, spec.functions.len, exported_count, generated.len },
    );
    try ju.writeStdout(io, summary.items);
    return 0;
}
