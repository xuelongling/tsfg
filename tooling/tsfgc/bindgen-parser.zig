// SPDX-License-Identifier: MIT
//! Tokenizer and parser for `tsfgc bindgen` (`.d.ts` and `.ts` host bridge declarations,
//! flat structs, `@value` classes, `FixedArray<T, N>`, and unboxed `@value` tagged unions).
const std = @import("std");
const bg = @import("bindgen.zig");

const HostType = bg.HostType;
const TypeRef = bg.TypeRef;
const ConstDecl = bg.ConstDecl;
const EnumMember = bg.EnumMember;
const EnumDecl = bg.EnumDecl;
const StructField = bg.StructField;
const StructDecl = bg.StructDecl;
const TaggedUnionVariant = bg.TaggedUnionVariant;
const TaggedUnionDecl = bg.TaggedUnionDecl;
const ParamDecl = bg.ParamDecl;
const FnDecl = bg.FnDecl;
const ParsedSpec = bg.ParsedSpec;

pub const ParseOutcome = union(enum) {
    ok: ParsedSpec,
    err: []u8,
};

const TokKind = bg.TokKind;
const Token = bg.Token;
const tokenizeAlloc = bg.tokenizeAlloc;
const stripQuotes = bg.stripQuotes;
const sanitizeMemberNameAlloc = bg.sanitizeMemberNameAlloc;
const capitalizeAlloc = bg.capitalizeAlloc;
const parseIntLiteral = bg.parseIntLiteral;

const ParsedType = struct {
    ty: HostType,
    struct_name: ?[]const u8 = null,
    type_ref: TypeRef,
};

fn hasName(comptime T: type, items: []const T, name: []const u8) bool {
    for (items) |it| {
        if (std.mem.eql(u8, it.name, name)) return true;
    }
    return false;
}

const DecoratorFlags = struct {
    is_value: bool = false,
    is_component: bool = false,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    type_arena: std.heap.ArenaAllocator,
    tokens: []const Token,
    pos: usize = 0,
    error_msg: ?[]u8 = null,
    known_structs: std.ArrayListUnmanaged(StructDecl) = .empty,
    known_unions: std.ArrayListUnmanaged(TaggedUnionDecl) = .empty,

    fn findStruct(self: *const Parser, name: []const u8) ?*const StructDecl {
        for (self.known_structs.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    fn findUnion(self: *const Parser, name: []const u8) ?*const TaggedUnionDecl {
        for (self.known_unions.items) |*u| {
            if (std.mem.eql(u8, u.name, name)) return u;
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
        return if (idx >= self.tokens.len) self.tokens[self.tokens.len - 1] else self.tokens[idx];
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
        self.clearError();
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
            if (k == open_k) depth += 1 else if (k == close_k) depth -= 1;
        }
    }

    fn consumeDecorators(self: *Parser) DecoratorFlags {
        var flags = DecoratorFlags{};
        while (self.peek().kind == .decorator) {
            const dec = self.advance();
            if (std.mem.eql(u8, dec.text, "@value")) flags.is_value = true;
            if (std.mem.eql(u8, dec.text, "@component")) flags.is_component = true;
            if (self.peek().kind == .lparen) self.skipBalanced(.lparen, .rparen);
        }
        return flags;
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

    fn skipFieldInitializer(self: *Parser) void {
        while (self.peek().kind != .eof and self.peek().kind != .semi and self.peek().kind != .comma and self.peek().kind != .rbrace) {
            const k = self.peek().kind;
            if (k == .lparen) {
                self.skipBalanced(.lparen, .rparen);
            } else if (k == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
            } else if (k == .lbracket) {
                self.skipBalanced(.lbracket, .rbracket);
            } else {
                _ = self.advance();
            }
        }
    }

    fn parsePrimitiveBase(text: []const u8) ?HostType {
        if (std.mem.eql(u8, text, "void")) return .void;
        if (std.mem.eql(u8, text, "bool") or std.mem.eql(u8, text, "boolean")) return .bool;
        if (std.mem.eql(u8, text, "u8")) return .u8;
        if (std.mem.eql(u8, text, "i8")) return .i8;
        if (std.mem.eql(u8, text, "u16")) return .u16;
        if (std.mem.eql(u8, text, "i16")) return .i16;
        if (std.mem.eql(u8, text, "i32")) return .i32;
        if (std.mem.eql(u8, text, "u32")) return .u32;
        if (std.mem.eql(u8, text, "i64")) return .i64;
        if (std.mem.eql(u8, text, "u64")) return .u64;
        if (std.mem.eql(u8, text, "f32")) return .f32;
        if (std.mem.eql(u8, text, "f64")) return .f64;
        if (std.mem.eql(u8, text, "string")) return .string;
        if (std.mem.eql(u8, text, "Vec2f")) return .vec2f;
        return null;
    }

    fn parseTypeEx(self: *Parser, allow_structs: bool, allow_inline: bool) error{ ParseError, OutOfMemory }!ParsedType {
        const tok = self.peek();
        if (tok.kind != .ident) {
            return self.fail(tok.line, "expected type name, got '{s}'", .{tok.text});
        }
        _ = self.advance();

        if (std.mem.eql(u8, tok.text, "ScratchSpan") or std.mem.eql(u8, tok.text, "ReadScratchSpan")) {
            const is_read = std.mem.eql(u8, tok.text, "ReadScratchSpan");
            if (self.peek().kind != .langle) return self.fail(self.peek().line, "expected '<u8>' after '{s}'", .{tok.text});
            _ = self.advance();
            const inner = self.peek();
            if (!isIdent(inner, "u8")) return self.fail(inner.line, "unsupported scratch span element type '{s}' (expected 'u8')", .{inner.text});
            _ = self.advance();
            if (self.peek().kind != .rangle) return self.fail(self.peek().line, "expected '>' closing '{s}<u8>'", .{tok.text});
            _ = self.advance();
            const ty: HostType = if (is_read) .read_scratch_span_u8 else .scratch_span_u8;
            return .{ .ty = ty, .type_ref = .{ .ty = ty } };
        }

        if (std.mem.eql(u8, tok.text, "Handle")) {
            if (self.peek().kind != .langle) return self.fail(self.peek().line, "expected '<T>' after 'Handle'", .{});
            self.skipBalanced(.langle, .rangle);
            return .{ .ty = .handle, .type_ref = .{ .ty = .handle } };
        }

        if (std.mem.eql(u8, tok.text, "FixedArray")) {
            if (!allow_inline) return self.fail(tok.line, "FixedArray<T, N> is only supported in value/struct field contexts", .{});
            if (self.peek().kind != .langle) return self.fail(self.peek().line, "expected '<T, N>' after 'FixedArray'", .{});
            _ = self.advance();
            const elem = try self.parseTypeEx(true, true);
            if (!elem.ty.isPureValueScalar() and elem.ty != .fixed_array and elem.ty != .value_struct and elem.ty != .tagged_union) {
                return self.fail(tok.line, "unsupported FixedArray element type", .{});
            }
            if (elem.ty == .value_struct) {
                if (self.findStruct(elem.struct_name.?)) |st| {
                    if (!st.isPureValue()) return self.fail(tok.line, "FixedArray element struct '{s}' must be pure-value", .{st.name});
                }
            }
            if (self.peek().kind != .comma) return self.fail(self.peek().line, "expected ',' before FixedArray length N", .{});
            _ = self.advance();
            const len_tok = self.peek();
            if (len_tok.kind != .number) return self.fail(len_tok.line, "expected positive integer length in FixedArray<T, N>, got '{s}'", .{len_tok.text});
            _ = self.advance();
            const len_i64 = parseIntLiteral(len_tok.text, false) catch return self.fail(len_tok.line, "invalid FixedArray length '{s}'", .{len_tok.text});
            if (len_i64 < 1 or len_i64 > bg.MAX_FIXED_ARRAY_LEN) {
                return self.fail(len_tok.line, "FixedArray length {d} out of range (1..{d})", .{ len_i64, bg.MAX_FIXED_ARRAY_LEN });
            }
            if (self.peek().kind != .rangle) return self.fail(self.peek().line, "expected '>' closing FixedArray<T, N>", .{});
            _ = self.advance();
            const elem_ptr = try self.type_arena.allocator().create(TypeRef);
            elem_ptr.* = elem.type_ref;
            return .{
                .ty = .fixed_array,
                .type_ref = .{ .ty = .fixed_array, .elem = elem_ptr, .array_len = @intCast(len_i64) },
            };
        }

        if (std.mem.eql(u8, tok.text, "Array")) {
            if (self.peek().kind != .langle) return self.fail(self.peek().line, "expected '<T>' after 'Array'", .{});
            _ = self.advance();
            const elem = try self.parseType();
            if (self.peek().kind != .rangle) return self.fail(self.peek().line, "expected '>' closing Array<T>", .{});
            _ = self.advance();
            const arr_ty: HostType = switch (elem) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => return self.fail(tok.line, "unsupported Array element type", .{}),
            };
            return .{ .ty = arr_ty, .type_ref = .{ .ty = arr_ty } };
        }

        const base = parsePrimitiveBase(tok.text) orelse {
            if (allow_structs and self.findStruct(tok.text) != null) {
                if (self.peek().kind == .lbracket and self.peekAt(1).kind == .rbracket) {
                    return self.fail(tok.line, "unsupported struct array type '{s}[]'", .{tok.text});
                }
                return .{ .ty = .value_struct, .struct_name = tok.text, .type_ref = .{ .ty = .value_struct, .type_name = tok.text } };
            }
            if (allow_inline and self.findUnion(tok.text) != null) {
                return .{ .ty = .tagged_union, .struct_name = tok.text, .type_ref = .{ .ty = .tagged_union, .type_name = tok.text } };
            }
            return self.fail(tok.line, "unsupported host type '{s}'", .{tok.text});
        };

        if (self.peek().kind == .lbracket and self.peekAt(1).kind == .rbracket) {
            _ = self.advance();
            _ = self.advance();
            const arr_ty: HostType = switch (base) {
                .u8 => .arr_u8,
                .u64 => .arr_u64,
                .i32 => .arr_i32,
                .u32 => .arr_u32,
                .i64 => .arr_i64,
                .f32 => .arr_f32,
                .f64 => .arr_f64,
                else => return self.fail(tok.line, "unsupported array type '{s}[]'", .{tok.text}),
            };
            return .{ .ty = arr_ty, .type_ref = .{ .ty = arr_ty } };
        }
        return .{ .ty = base, .type_ref = .{ .ty = base } };
    }

    fn parseType(self: *Parser) !HostType {
        return (try self.parseTypeEx(false, false)).ty;
    }

    fn parseStructFieldsInBraces(self: *Parser, is_class: bool, allow_disc_lit: bool) !?struct {
        fields: []StructField,
        has_string: bool,
        has_inline: bool,
        disc_field: ?[]const u8,
        disc_lit: ?[]const u8,
    } {
        if (self.peek().kind != .lbrace) return null;
        const brace_start = self.pos;
        _ = self.advance();
        var fields: std.ArrayListUnmanaged(StructField) = .empty;
        errdefer fields.deinit(self.allocator);
        var has_string = false;
        var has_inline = false;
        var disc_field: ?[]const u8 = null;
        var disc_lit: ?[]const u8 = null;
        var valid = true;

        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            if (isIdent(self.peek(), "readonly") and self.peekAt(1).kind == .ident) _ = self.advance();
            if (is_class and (isIdent(self.peek(), "public") or isIdent(self.peek(), "private") or isIdent(self.peek(), "protected"))) {
                if (self.peekAt(1).kind == .ident) _ = self.advance();
            }
            const fname = self.peek();
            if (fname.kind != .ident) {
                valid = false;
                break;
            }
            _ = self.advance();
            if (self.peek().kind == .other and std.mem.eql(u8, self.peek().text, "!")) _ = self.advance();
            if (self.peek().kind != .colon) {
                valid = false;
                break;
            }
            _ = self.advance();

            // Literal discriminant field: e.g. `kind: "circle"` or `tag: 1`
            if (allow_disc_lit and (self.peek().kind == .string or self.peek().kind == .number)) {
                const ltok = self.advance();
                const lit_text = if (ltok.kind == .string) stripQuotes(ltok.text) else ltok.text;
                if (self.peek().kind == .eq) {
                    _ = self.advance();
                    self.skipFieldInitializer();
                }
                if (disc_field == null) {
                    disc_field = fname.text;
                    disc_lit = lit_text;
                }
                try fields.append(self.allocator, .{
                    .name = fname.text,
                    .ty = .u8,
                    .slot_index = fields.items.len,
                    .is_discriminant_literal = true,
                });
                if (self.peek().kind == .semi or self.peek().kind == .comma) _ = self.advance();
                continue;
            }

            const pty = self.parseTypeEx(true, true) catch {
                self.clearError();
                valid = false;
                break;
            };
            const fty = pty.ty;
            if (!fty.isFlatFieldType() and fty != .fixed_array and fty != .value_struct and fty != .tagged_union) {
                valid = false;
                break;
            }
            if (fty == .value_struct) {
                if (self.findStruct(pty.struct_name.?)) |dep| {
                    if (!dep.isPureValue()) {
                        valid = false;
                        break;
                    }
                }
                has_inline = true;
            }
            if (fty == .fixed_array or fty == .tagged_union or fty == .handle) has_inline = true;
            if (self.peek().kind == .eq) {
                _ = self.advance();
                self.skipFieldInitializer();
            }
            const after = self.peek().kind;
            if (after != .semi and after != .comma and after != .rbrace and after != .ident) {
                valid = false;
                break;
            }
            if (fty == .string) has_string = true;
            try fields.append(self.allocator, .{
                .name = fname.text,
                .ty = fty,
                .type_ref = pty.type_ref,
                .slot_index = fields.items.len,
            });
            if (self.peek().kind == .semi or self.peek().kind == .comma) _ = self.advance();
        }

        if (!valid or self.peek().kind != .rbrace or fields.items.len == 0) {
            fields.deinit(self.allocator);
            self.pos = brace_start;
            self.skipBalanced(.lbrace, .rbrace);
            if (self.peek().kind == .semi) _ = self.advance();
            return null;
        }
        _ = self.advance();
        return .{
            .fields = try fields.toOwnedSlice(self.allocator),
            .has_string = has_string,
            .has_inline = has_inline,
            .disc_field = disc_field,
            .disc_lit = disc_lit,
        };
    }

    fn parseFlatStructDecl(self: *Parser, is_type_alias: bool, is_class: bool, dec: DecoratorFlags) !?StructDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) return null;
        _ = self.advance();
        if (is_type_alias) {
            if (self.peek().kind != .eq) return null;
            _ = self.advance();
        }
        if (self.peek().kind != .lbrace) return null;

        const body = (try self.parseStructFieldsInBraces(is_class, dec.is_value or is_class or !is_type_alias)) orelse return null;
        if (is_type_alias and (self.peek().kind == .lbracket or self.peek().kind == .pipe or self.peek().kind == .other)) {
            self.allocator.free(body.fields);
            return null;
        }
        if (self.peek().kind == .semi) _ = self.advance();
        if (self.findStruct(name_tok.text) != null) {
            self.allocator.free(body.fields);
            return null;
        }

        if (is_type_alias) {
            for (body.fields, 0..) |*fld, i| {
                var rank: usize = 0;
                for (body.fields, 0..) |other, j| {
                    const ord = std.mem.order(u8, other.name, fld.name);
                    if (ord == .lt or (ord == .eq and j < i)) rank += 1;
                }
                fld.slot_index = rank;
            }
        }
        return StructDecl{
            .name = name_tok.text,
            .fields = body.fields,
            .has_string_field = body.has_string,
            .is_type_alias = is_type_alias,
            .is_value_type = dec.is_value or dec.is_component,
            .has_inline_layout = body.has_inline,
        };
    }

    fn parseTaggedUnionAlias(self: *Parser) !?TaggedUnionDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident or self.peekAt(1).kind != .eq) return null;
        const start_pos = self.pos;
        _ = self.advance(); // name
        _ = self.advance(); // '='
        if (self.peek().kind == .pipe) _ = self.advance(); // optional leading '|'

        const ta = self.type_arena.allocator();
        var variants: std.ArrayListUnmanaged(TaggedUnionVariant) = .empty;
        errdefer variants.deinit(self.allocator);
        var synthetic: std.ArrayListUnmanaged(StructDecl) = .empty;
        errdefer {
            for (synthetic.items) |s| self.allocator.free(s.fields);
            synthetic.deinit(self.allocator);
        }
        var disc_field: ?[]const u8 = null;
        var ok = true;

        while (true) {
            const t = self.peek();
            if (t.kind == .ident) {
                if (std.mem.eql(u8, t.text, "null") or std.mem.eql(u8, t.text, "undefined")) {
                    ok = false;
                    break;
                }
                const st = self.findStruct(t.text) orelse {
                    ok = false;
                    break;
                };
                if (!st.isPureValue()) {
                    ok = false;
                    break;
                }
                _ = self.advance();
                const mem_name = try sanitizeMemberNameAlloc(ta, st.name);
                const tag_name = try capitalizeAlloc(ta, st.name);
                try variants.append(self.allocator, .{
                    .member_name = mem_name,
                    .struct_name = st.name,
                    .tag_name = tag_name,
                    .tag_value = @intCast(variants.items.len),
                });
            } else if (t.kind == .lbrace) {
                const body = (try self.parseStructFieldsInBraces(false, true)) orelse {
                    ok = false;
                    break;
                };
                if (body.has_string or body.disc_field == null or body.disc_lit == null) {
                    self.allocator.free(body.fields);
                    ok = false;
                    break;
                }
                if (disc_field == null) {
                    disc_field = body.disc_field;
                } else if (!std.mem.eql(u8, disc_field.?, body.disc_field.?)) {
                    self.allocator.free(body.fields);
                    ok = false;
                    break;
                }
                const cap_lit = try capitalizeAlloc(ta, body.disc_lit.?);
                const syn_name = try std.fmt.allocPrint(ta, "{s}_{s}", .{ name_tok.text, cap_lit });
                const mem_name = try sanitizeMemberNameAlloc(ta, body.disc_lit.?);
                try synthetic.append(self.allocator, .{
                    .name = syn_name,
                    .fields = body.fields,
                    .has_string_field = false,
                    .is_value_type = true,
                    .has_inline_layout = true,
                    .is_synthetic_variant = true,
                });
                try variants.append(self.allocator, .{
                    .member_name = mem_name,
                    .struct_name = syn_name,
                    .tag_name = cap_lit,
                    .tag_value = @intCast(variants.items.len),
                });
            } else {
                ok = false;
                break;
            }
            if (self.peek().kind == .pipe) {
                _ = self.advance();
                continue;
            }
            break;
        }

        if (!ok or variants.items.len < 2 or self.findUnion(name_tok.text) != null or self.findStruct(name_tok.text) != null) {
            variants.deinit(self.allocator);
            for (synthetic.items) |s| self.allocator.free(s.fields);
            synthetic.deinit(self.allocator);
            self.pos = start_pos;
            return null;
        }
        // Disambiguate colliding member names if needed.
        for (variants.items, 0..) |*v, vi| {
            for (variants.items[0..vi]) |prev| {
                if (std.mem.eql(u8, prev.member_name, v.member_name)) {
                    v.member_name = try std.fmt.allocPrint(ta, "v{d}", .{vi});
                    break;
                }
            }
        }
        for (synthetic.items) |s| {
            if (self.findStruct(s.name) == null) {
                try self.known_structs.append(self.allocator, s);
            } else {
                self.allocator.free(s.fields);
            }
        }
        synthetic.deinit(self.allocator);
        if (self.peek().kind == .semi) _ = self.advance();
        return TaggedUnionDecl{
            .name = name_tok.text,
            .variants = try variants.toOwnedSlice(self.allocator),
            .discriminant_field = disc_field,
        };
    }

    fn parseDeclareFunction(self: *Parser) !FnDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) return self.fail(name_tok.line, "expected function name after 'declare function'", .{});
        _ = self.advance();
        if (self.peek().kind != .lparen) return self.fail(self.peek().line, "expected '(' after function name '{s}'", .{name_tok.text});
        _ = self.advance();

        var params: std.ArrayListUnmanaged(ParamDecl) = .empty;
        errdefer params.deinit(self.allocator);
        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            const pname = self.peek();
            if (pname.kind != .ident) return self.fail(pname.line, "expected parameter name in '{s}', got '{s}'", .{ name_tok.text, pname.text });
            _ = self.advance();
            if (self.peek().kind != .colon) return self.fail(self.peek().line, "expected ':' after parameter '{s}' in '{s}'", .{ pname.text, name_tok.text });
            _ = self.advance();
            const ptype = try self.parseTypeEx(true, false);
            try params.append(self.allocator, .{ .name = pname.text, .ty = ptype.ty, .struct_name = ptype.struct_name });
            if (self.peek().kind == .comma) _ = self.advance() else break;
        }
        if (self.peek().kind != .rparen) return self.fail(self.peek().line, "expected ')' closing parameters of '{s}'", .{name_tok.text});
        _ = self.advance();
        var ret: HostType = .void;
        if (self.peek().kind == .colon) {
            _ = self.advance();
            ret = try self.parseType();
        }
        if (self.peek().kind == .semi) _ = self.advance();
        return .{ .name = name_tok.text, .params = try params.toOwnedSlice(self.allocator), .ret = ret };
    }

    fn isSupportedExportReturn(self: *const Parser, pt: ParsedType) bool {
        if (pt.ty == .void or (pt.ty.isFlatFieldType() and pt.ty != .handle)) return true;
        if (pt.ty == .value_struct) {
            if (pt.struct_name) |sn| {
                if (self.findStruct(sn)) |st| return st.isPureValue() and st.isFlatMarshalable();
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
        if (self.peek().kind != .lparen) {
            self.skipToStmtEnd();
            return null;
        }
        const paren_start = self.pos;
        _ = self.advance();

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
            const ptype = self.parseTypeEx(true, false) catch {
                self.clearError();
                valid = false;
                break;
            };
            const ok_param = (ptype.ty.isFlatFieldType() and ptype.ty != .handle) or
                (ptype.ty == .value_struct and if (self.findStruct(ptype.struct_name.?)) |st| st.isFlatMarshalable() else false);
            if (!ok_param or (self.peek().kind != .comma and self.peek().kind != .rparen)) {
                valid = false;
                break;
            }
            try params.append(self.allocator, .{ .name = pname.text, .ty = ptype.ty, .struct_name = ptype.struct_name });
            if (self.peek().kind == .comma) _ = self.advance() else break;
        }
        if (!valid or self.peek().kind != .rparen) {
            params.deinit(self.allocator);
            self.pos = paren_start;
            self.skipToStmtEnd();
            return null;
        }
        _ = self.advance();

        var ret = ParsedType{ .ty = .void, .type_ref = .{ .ty = .void } };
        if (self.peek().kind == .colon) {
            _ = self.advance();
            ret = self.parseTypeEx(true, false) catch {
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
        if (self.peek().kind == .lbrace) self.skipBalanced(.lbrace, .rbrace) else if (self.peek().kind == .semi) _ = self.advance();
        return FnDecl{ .name = name_tok.text, .params = try params.toOwnedSlice(self.allocator), .ret = ret.ty, .ret_struct_name = ret.struct_name };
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
                self.clearError();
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
        } else if (self.peek().kind == .plus) _ = self.advance();

        const val_tok = self.peek();
        if (val_tok.kind == .number) {
            const after = self.peekAt(1);
            if (after.kind != .semi and after.kind != .eof and after.kind != .ident and after.kind != .decorator) {
                self.skipToStmtEnd();
                return null;
            }
            _ = self.advance();
            if (self.peek().kind == .semi) _ = self.advance();
            const is_hex = val_tok.text.len >= 2 and val_tok.text[0] == '0' and (val_tok.text[1] == 'x' or val_tok.text[1] == 'X');
            const is_bin_oct = val_tok.text.len >= 2 and val_tok.text[0] == '0' and
                (val_tok.text[1] == 'b' or val_tok.text[1] == 'B' or val_tok.text[1] == 'o' or val_tok.text[1] == 'O');
            const is_float = !is_hex and !is_bin_oct and std.mem.indexOfAny(u8, val_tok.text, ".eE") != null;
            return ConstDecl{ .name = name_tok.text, .ty = explicit_ty, .raw_value = val_tok.text, .is_negative = is_negative, .is_float = is_float, .is_hex = is_hex };
        }
        if (!is_negative and val_tok.kind == .ident and (std.mem.eql(u8, val_tok.text, "true") or std.mem.eql(u8, val_tok.text, "false"))) {
            _ = self.advance();
            if (self.peek().kind == .semi) _ = self.advance();
            return ConstDecl{ .name = name_tok.text, .ty = explicit_ty orelse .bool, .raw_value = val_tok.text, .is_bool = true };
        }
        self.skipToStmtEnd();
        return null;
    }

    fn parseExportEnum(self: *Parser) !EnumDecl {
        const name_tok = self.peek();
        if (name_tok.kind != .ident) return self.fail(name_tok.line, "expected enum name after 'export enum'", .{});
        _ = self.advance();
        if (self.peek().kind != .lbrace) return self.fail(self.peek().line, "expected '{{' opening enum '{s}'", .{name_tok.text});
        _ = self.advance();

        var members: std.ArrayListUnmanaged(EnumMember) = .empty;
        errdefer members.deinit(self.allocator);
        var next_val: i64 = 0;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            const mname = self.peek();
            if (mname.kind != .ident) return self.fail(mname.line, "expected enum member name in '{s}', got '{s}'", .{ name_tok.text, mname.text });
            _ = self.advance();
            var val = next_val;
            var raw_opt: ?[]const u8 = null;
            if (self.peek().kind == .eq) {
                _ = self.advance();
                var neg = false;
                if (self.peek().kind == .minus) {
                    neg = true;
                    _ = self.advance();
                } else if (self.peek().kind == .plus) _ = self.advance();
                const vtok = self.peek();
                if (vtok.kind != .number) return self.fail(vtok.line, "expected numeric initializer for enum member '{s}.{s}'", .{ name_tok.text, mname.text });
                _ = self.advance();
                val = parseIntLiteral(vtok.text, neg) catch return self.fail(vtok.line, "invalid integer literal '{s}' in enum '{s}.{s}'", .{ vtok.text, name_tok.text, mname.text });
                if (!neg and vtok.text.len >= 2 and vtok.text[0] == '0' and (vtok.text[1] == 'x' or vtok.text[1] == 'X')) raw_opt = vtok.text;
            }
            try members.append(self.allocator, .{ .name = mname.text, .value = val, .raw_value = raw_opt });
            next_val = val + 1;
            if (self.peek().kind == .comma) _ = self.advance();
        }
        if (self.peek().kind != .rbrace) return self.fail(self.peek().line, "expected '}}' closing enum '{s}'", .{name_tok.text});
        _ = self.advance();
        return .{ .name = name_tok.text, .members = try members.toOwnedSlice(self.allocator) };
    }

    fn precededByDotOrImport(self: *const Parser) bool {
        return self.pos > 0 and (std.mem.eql(u8, self.tokens[self.pos - 1].text, ".") or isIdent(self.tokens[self.pos - 1], "import"));
    }

    fn tryParseStructOrClass(self: *Parser, tok: Token, dec: DecoratorFlags) !bool {
        if (isIdent(tok, "interface") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lbrace) {
            _ = self.advance();
            if (try self.parseFlatStructDecl(false, false, dec)) |sd| try self.known_structs.append(self.allocator, sd);
            return true;
        }
        if (isIdent(tok, "type") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq and self.peekAt(3).kind == .lbrace) {
            _ = self.advance();
            if (try self.parseFlatStructDecl(true, false, dec)) |sd| try self.known_structs.append(self.allocator, sd);
            return true;
        }
        if ((dec.is_value or dec.is_component) and isIdent(tok, "class") and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .lbrace) {
            _ = self.advance();
            if (try self.parseFlatStructDecl(false, true, dec)) |sd| try self.known_structs.append(self.allocator, sd);
            return true;
        }
        return false;
    }

    fn collectStructsAndClasses(self: *Parser, rounds: usize) !void {
        var r: usize = 0;
        while (r < rounds) : (r += 1) {
            self.pos = 0;
            while (self.peek().kind != .eof) {
                const dec = self.consumeDecorators();
                const tok = self.peek();
                if (tok.kind == .eof) break;
                if (tok.kind == .lbrace) {
                    self.skipBalanced(.lbrace, .rbrace);
                    continue;
                }
                if (isIdent(tok, "export")) {
                    _ = self.advance();
                    const edec = self.consumeDecorators();
                    const merged = DecoratorFlags{ .is_value = dec.is_value or edec.is_value, .is_component = dec.is_component or edec.is_component };
                    if (try self.tryParseStructOrClass(self.peek(), merged)) continue;
                    continue;
                }
                if (!self.precededByDotOrImport() and try self.tryParseStructOrClass(tok, dec)) continue;
                _ = self.advance();
            }
        }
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

        // Pre-pass fixed-point: collect structs/classes and unboxed `@value` tagged unions
        // to arbitrary nesting depth (e.g. union -> struct -> union -> struct).
        var round: usize = 0;
        while (round < 8) : (round += 1) {
            const prev_structs = self.known_structs.items.len;
            const prev_unions = self.known_unions.items.len;

            try self.collectStructsAndClasses(1);

            self.pos = 0;
            while (self.peek().kind != .eof) {
                _ = self.consumeDecorators();
                const tok = self.peek();
                if (tok.kind == .eof) break;
                if (tok.kind == .lbrace) {
                    self.skipBalanced(.lbrace, .rbrace);
                    continue;
                }
                if (isIdent(tok, "type") and !self.precededByDotOrImport() and self.peekAt(1).kind == .ident and self.peekAt(2).kind == .eq) {
                    _ = self.advance();
                    if (try self.parseTaggedUnionAlias()) |ud| {
                        try self.known_unions.append(self.allocator, ud);
                        continue;
                    }
                }
                _ = self.advance();
            }

            if (self.known_structs.items.len == prev_structs and self.known_unions.items.len == prev_unions) break;
        }

        // Main pass: constants, enums, declare functions, and exported functions.
        self.pos = 0;
        while (self.peek().kind != .eof) {
            const dec = self.consumeDecorators();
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
                const edec = self.consumeDecorators();
                const next = self.peek();
                if (isIdent(next, "declare") and isIdent(self.peekAt(1), "function")) {
                    _ = self.advance();
                    _ = self.advance();
                    const fd = try self.parseDeclareFunction();
                    if (hasName(FnDecl, functions.items, fd.name)) self.allocator.free(fd.params) else try functions.append(self.allocator, fd);
                } else if (isIdent(next, "const") and isIdent(self.peekAt(1), "enum")) {
                    _ = self.advance();
                    _ = self.advance();
                    const ed = try self.parseExportEnum();
                    if (hasName(EnumDecl, enums.items, ed.name)) self.allocator.free(ed.members) else try enums.append(self.allocator, ed);
                } else if (isIdent(next, "const")) {
                    _ = self.advance();
                    if (try self.parseExportConst()) |cd| {
                        if (!hasName(ConstDecl, consts.items, cd.name)) try consts.append(self.allocator, cd);
                    }
                } else if (isIdent(next, "enum")) {
                    _ = self.advance();
                    const ed = try self.parseExportEnum();
                    if (hasName(EnumDecl, enums.items, ed.name)) self.allocator.free(ed.members) else try enums.append(self.allocator, ed);
                } else if (try self.tryParseStructOrClass(next, .{ .is_value = dec.is_value or edec.is_value, .is_component = dec.is_component or edec.is_component })) {
                    // already collected
                } else if (isIdent(next, "function")) {
                    _ = self.advance();
                    if (try self.parseExportFunction()) |fd| {
                        if (hasName(FnDecl, exports.items, fd.name)) self.allocator.free(fd.params) else try exports.append(self.allocator, fd);
                    }
                }
                continue;
            }
            if (!self.precededByDotOrImport() and try self.tryParseStructOrClass(tok, dec)) continue;
            if (isIdent(tok, "declare") and isIdent(self.peekAt(1), "function")) {
                _ = self.advance();
                _ = self.advance();
                const fd = try self.parseDeclareFunction();
                if (hasName(FnDecl, functions.items, fd.name)) self.allocator.free(fd.params) else try functions.append(self.allocator, fd);
                continue;
            }
            _ = self.advance();
        }

        bg.computeValueLayouts(self.known_structs.items, self.known_unions.items);

        return .{
            .allocator = self.allocator,
            .type_arena = self.type_arena,
            .consts = try consts.toOwnedSlice(self.allocator),
            .enums = try enums.toOwnedSlice(self.allocator),
            .structs = try self.known_structs.toOwnedSlice(self.allocator),
            .tagged_unions = try self.known_unions.toOwnedSlice(self.allocator),
            .functions = try functions.toOwnedSlice(self.allocator),
            .exports = try exports.toOwnedSlice(self.allocator),
        };
    }
};

pub fn parseHostSourceAlloc(allocator: std.mem.Allocator, source: []const u8) !ParseOutcome {
    const tokens = try tokenizeAlloc(allocator, source);
    defer allocator.free(tokens);

    var parser = Parser{
        .allocator = allocator,
        .type_arena = std.heap.ArenaAllocator.init(allocator),
        .tokens = tokens,
    };
    const spec = parser.parseAll() catch |err| switch (err) {
        error.ParseError => {
            for (parser.known_structs.items) |s| allocator.free(s.fields);
            parser.known_structs.deinit(allocator);
            for (parser.known_unions.items) |u| allocator.free(u.variants);
            parser.known_unions.deinit(allocator);
            parser.type_arena.deinit();
            const msg = parser.error_msg orelse try allocator.dupe(u8, "parse error");
            return .{ .err = msg };
        },
        else => |e| {
            parser.clearError();
            for (parser.known_structs.items) |s| allocator.free(s.fields);
            parser.known_structs.deinit(allocator);
            for (parser.known_unions.items) |u| allocator.free(u.variants);
            parser.known_unions.deinit(allocator);
            parser.type_arena.deinit();
            return e;
        },
    };
    return .{ .ok = spec };
}
