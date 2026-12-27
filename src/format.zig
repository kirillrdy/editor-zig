//! Formats source code: Zig with the standard library, Nix with nixfmt.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;
const Ast = std.zig.Ast;
const Language = @import("syntax.zig").Language;

/// Owned by the caller.
pub const Result = union(enum) {
    text: []u8,
    /// Why it could not be formatted, for the user.
    problem: []u8,
};

/// Null if there is no formatter for the file.
pub fn run(gpa: Allocator, io: Io, path: []const u8, text: []const u8) Allocator.Error!?Result {
    if (mem.trim(u8, text, " \t\r\n").len == 0) return null;
    return switch (Language.of(path)) {
        .none => null,
        .zig => try formatZig(gpa, text, if (mem.endsWith(u8, path, ".zon")) .zon else .zig),
        .nix => nixfmt(gpa, io, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => .{ .problem = try gpa.dupe(u8, "nixfmt is not installed") },
            else => .{ .problem = try std.fmt.allocPrint(gpa, "cannot run nixfmt: {t}", .{err}) },
        },
    };
}

fn formatZig(gpa: Allocator, text: []const u8, mode: Ast.Mode) Allocator.Error!Result {
    const source = try gpa.dupeSentinel(u8, text, 0);
    defer gpa.free(source);
    var tree: Ast = try .parse(gpa, source, .{ .mode = mode });
    defer tree.deinit(gpa);
    if (tree.errors.len == 0) return .{ .text = try tree.renderAlloc(gpa) };

    const first = tree.errors[0];
    const at = tree.tokenLocation(0, first.token);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.print("{d}:{d}: ", .{ at.line + 1, at.column + 1 + tree.errorOffset(first) }) catch
        return error.OutOfMemory;
    tree.renderError(first, &out.writer) catch return error.OutOfMemory;
    return .{ .problem = try out.toOwnedSlice() };
}

fn nixfmt(gpa: Allocator, io: Io, text: []const u8) !Result {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "nixfmt", "-" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    // It reads everything before it writes anything. If it quits early, its
    // exit code tells.
    child.stdin.?.writeStreamingAll(io, text) catch {};
    child.stdin.?.close(io);
    child.stdin = null;

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var readers: Io.File.MultiReader = undefined;
    readers.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();
    // The editor waits for this, so not forever.
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    while (readers.fill(64, deadline)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try readers.checkAnyError();
    const term = try child.wait(io);
    if (!term.success()) return .{ .problem = try summary(gpa, readers.reader(1).buffered()) };
    // Better no formatting than no text.
    if (readers.reader(0).buffered().len == 0) return error.NoOutput;
    return .{ .text = try readers.toOwnedSlice(0) };
}

/// The errors of nixfmt on one line, without the source code that it quotes.
fn summary(gpa: Allocator, errors: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = mem.tokenizeAny(u8, errors, "\r\n");
    while (lines.next()) |line| {
        const quote = mem.trimStart(u8, line, " 0123456789");
        if (quote.len == 0 or quote[0] == '|') continue;
        if (out.items.len > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, mem.cutPrefix(u8, line, "<stdin>:") orelse line);
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "nixfmt failed");
    return out.toOwnedSlice(gpa);
}

/// Where the character at `offset` in `old` went in `new`, its formatted
/// version. Those differ in blanks, and a few commas and brackets.
pub fn mapOffset(old: []const u8, new: []const u8, offset: usize) usize {
    var i = skipBlanks(old, 0);
    var j = skipBlanks(new, 0);
    while (i < offset and i < old.len and j < new.len) {
        const next_i = skipBlanks(old, i + 1);
        const next_j = skipBlanks(new, j + 1);
        if (old[i] != new[j]) {
            if (next_j < new.len and new[next_j] == old[i]) {
                j = next_j; // added
                continue;
            }
            if (next_i < old.len and old[next_i] == new[j]) {
                i = next_i; // removed
                continue;
            }
        }
        // Stay at the end of a line, instead of going to the next one.
        if (next_i > offset) {
            j = @min(j + 1, new.len);
            break;
        }
        i = next_i;
        j = next_j;
    }
    while (j < new.len and new[j] & 0xc0 == 0x80) j -= 1;
    return j;
}

fn skipBlanks(text: []const u8, start: usize) usize {
    return mem.findNonePos(u8, text, start, " \t\r\n") orelse text.len;
}

test mapOffset {
    const old = "f(a,\n  b );\n\nc é=1;";
    const new = "f(\n    a,\n    b,\n);\n\nc é = 1;";
    for ("fabc=1") |c| {
        const from = mem.findScalar(u8, old, c).?;
        try std.testing.expectEqual(mem.findScalar(u8, new, c).?, mapOffset(old, new, from));
    }
    try std.testing.expectEqual(new.len, mapOffset(old, new, old.len));
    try std.testing.expectEqual(0, mapOffset("a", "", 1));
    try std.testing.expectEqual(0, mapOffset("", "a", 0));
}

fn expectFormat(path: []const u8, text: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    switch ((try run(gpa, std.testing.io, path, text)).?) {
        inline else => |actual| {
            defer gpa.free(actual);
            if (mem.eql(u8, actual, "nixfmt is not installed")) return error.SkipZigTest;
            try std.testing.expectEqualStrings(expected, actual);
        },
    }
}

test "zig" {
    try expectFormat("a.zig", "const a=1;", "const a = 1;\n");
    try expectFormat("a.zon", ".{.a=1}", ".{ .a = 1 }\n");
    try expectFormat("a.zig", "\nconst a=1", "2:10: expected ';' after declaration");
    try std.testing.expectEqual(null, try run(std.testing.allocator, std.testing.io, "a.txt", "a"));
    try std.testing.expectEqual(null, try run(std.testing.allocator, std.testing.io, "a.zig", " \n"));
}

test "nix" {
    try expectFormat("a.nix", "{a=1;}", "{ a = 1; }\n");
    // More than fits in a pipe.
    const gpa = std.testing.allocator;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    try long.appendSlice(gpa, "[\n");
    for (0..10_000) |_| try long.appendSlice(gpa, "  { a = 1; }\n");
    try long.appendSlice(gpa, "]\n");
    try expectFormat("a.nix", long.items, long.items);
}

test summary {
    const text = try summary(std.testing.allocator, "<stdin>:1:5:\n  |\n1 | {a=1\n  |     ^\nunexpected end\nexpecting ';'\n\n");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("1:5: unexpected end expecting ';'", text);
}
