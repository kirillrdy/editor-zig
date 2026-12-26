//! Finds the declarations in Zig source, with the parser from the standard
//! library. Reports the same symbols as the zls language server.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Ast = std.zig.Ast;

/// Named like the kinds in the language server protocol.
pub const Kind = enum { Function, Constant, Variable, Field, EnumMember, Method };

pub const Symbol = struct {
    /// Points into the source.
    name: []const u8,
    kind: Kind,
    /// Where the name is in the source.
    offset: usize,
};

/// Symbols in source order; the caller owns the slice. Source with syntax
/// errors gives whatever the parser could make sense of.
pub fn find(gpa: Allocator, source: [:0]const u8) Allocator.Error![]Symbol {
    // Offsets in the tree are 32 bits.
    if (source.len >= std.math.maxInt(u32)) return &.{};
    var tree: Ast = try .parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);

    var found: std.ArrayList(Symbol) = .empty;
    errdefer found.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root) {
            try addMembers(gpa, &found, &tree, tree.rootDecls(), .keyword_struct);
            continue;
        }
        var container_buf: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&container_buf, node)) |container| {
            const kind = tree.tokenTag(container.ast.main_token);
            try addMembers(gpa, &found, &tree, container.ast.members, kind);
            continue;
        }
        // Function declarations contain a prototype, so this finds both.
        if (tree.nodeTag(node) == .fn_decl) continue;
        var proto_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buf, node) orelse continue;
        if (proto.name_token) |name| try add(gpa, &found, &tree, name, .Function);
    }
    mem.sort(Symbol, found.items, {}, struct {
        fn before(_: void, a: Symbol, b: Symbol) bool {
            return a.offset < b.offset;
        }
    }.before);
    return found.toOwnedSlice(gpa);
}

/// Add the variables, fields and tests directly inside a container.
fn addMembers(
    gpa: Allocator,
    found: *std.ArrayList(Symbol),
    tree: *const Ast,
    members: []const Ast.Node.Index,
    container: std.zig.Token.Tag,
) !void {
    for (members) |node| {
        if (tree.fullVarDecl(node)) |decl| {
            const mutable = tree.tokenTag(decl.ast.mut_token) == .keyword_var;
            try add(gpa, found, tree, decl.ast.mut_token + 1, if (mutable) .Variable else .Constant);
        } else if (tree.fullContainerField(node)) |full| {
            var field = full;
            if (container == .keyword_opaque) continue;
            if (container != .keyword_struct) field.convertToNonTupleLike(tree);
            if (field.ast.tuple_like) continue;
            const kind: Kind = if (container == .keyword_enum) .EnumMember else .Field;
            try add(gpa, found, tree, field.ast.main_token, kind);
        } else if (tree.nodeTag(node) == .test_decl) {
            const name = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse continue;
            try add(gpa, found, tree, name, .Method);
        }
    }
}

fn add(gpa: Allocator, found: *std.ArrayList(Symbol), tree: *const Ast, token: Ast.TokenIndex, kind: Kind) !void {
    const offset = tree.tokenStart(token);
    var name = tree.tokenSlice(token);
    switch (tree.tokenTag(token)) {
        .identifier => {},
        .string_literal => {
            // Drop the quotes, unless that leaves outer blanks or nothing.
            const inner = name[1 .. name.len - 1];
            const trimmed = mem.trim(u8, inner, &std.ascii.whitespace);
            if (inner.len > 0 and inner.len == trimmed.len) name = inner;
        },
        else => return,
    }
    // tokenSlice points into tree.source, which is the caller's source.
    try found.append(gpa, .{ .name = name, .kind = kind, .offset = offset });
}

test find {
    const gpa = std.testing.allocator;
    const source =
        \\const a = 1;
        \\var b: u8 = 2;
        \\x: u8,
        \\const E = enum { one, two };
        \\const U = union(enum) { none, some: u8 };
        \\const T = struct { u8, u16 };
        \\extern fn c(n: u8) void;
        \\pub fn f(cb: *const fn (u8) void) void {
        \\    const local = 1;
        \\    const S = struct {
        \\        y: u8,
        \\        fn g() void {}
        \\    };
        \\}
        \\test "a name" {}
        \\test f {}
        \\test {}
    ;
    const symbols = try find(gpa, source);
    defer gpa.free(symbols);
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    for (symbols) |s| {
        try std.testing.expect(mem.startsWith(u8, mem.trimStart(u8, source[s.offset..], "\""), s.name));
        try actual.print(gpa, "{s} {t}\n", .{ s.name, s.kind });
    }
    try std.testing.expectEqualStrings(
        \\a Constant
        \\b Variable
        \\x Field
        \\E Constant
        \\one EnumMember
        \\two EnumMember
        \\U Constant
        \\none Field
        \\some Field
        \\T Constant
        \\c Function
        \\f Function
        \\y Field
        \\g Function
        \\a name Method
        \\f Method
        \\
    , actual.items);
}

test "broken source is safe" {
    const gpa = std.testing.allocator;
    const whole = @embedFile("symbols.zig");
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..300) |_| {
        // Cut a random piece out.
        const a = random.uintLessThan(usize, whole.len);
        const b = @min(whole.len, a + random.uintLessThan(usize, 200));
        const source = try mem.concatWithSentinel(gpa, u8, &.{ whole[0..a], whole[b..] }, 0);
        defer gpa.free(source);
        gpa.free(try find(gpa, source));
    }
}
