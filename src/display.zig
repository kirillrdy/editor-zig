//! How text maps to terminal cells, and drawing a frame.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Editor = @import("Editor.zig");

const tab_width = 8;

/// One character of text: `len` bytes drawn as `width` cells. Bytes that are
/// not valid UTF-8 count as one character each.
pub const Char = struct { len: usize, width: usize, cp: ?u21 };

/// `text` must not be empty. `col` is the column it will be drawn at.
pub fn charAt(text: []const u8, col: usize) Char {
    const bad: Char = .{ .len = 1, .width = 1, .cp = null };
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return bad;
    if (text.len < len) return bad;
    const cp = std.unicode.utf8Decode(text[0..len]) catch return bad;
    const width: usize = switch (cp) {
        '\t' => tab_width - col % tab_width,
        0...8, 10...0x1f, 0x7f => 2, // drawn as ^X
        0x80...0x9f => return .{ .len = len, .width = 1, .cp = null },
        0x300...0x36f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2069 => 0,
        0x20d0...0x20ff, 0xfe00...0xfe0f, 0xfeff => 0,
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3 => 2,
        0xf900...0xfaff, 0xfe30...0xfe6f, 0xff00...0xff60, 0xffe0...0xffe6 => 2,
        0x1f300...0x1f64f, 0x1f680...0x1f6ff, 0x1f900...0x1f9ff => 2,
        0x20000...0x3fffd => 2,
        else => 1,
    };
    return .{ .len = len, .width = width, .cp = cp };
}

pub fn textWidth(text: []const u8) usize {
    var i: usize = 0;
    var col: usize = 0;
    while (i < text.len) {
        const c = charAt(text[i..], col);
        i += c.len;
        col += c.width;
    }
    return col;
}

/// Append the part of `text` that is visible in columns left..left+cols.
fn drawText(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8, left: usize, cols: usize) !void {
    const right = left + cols;
    var i: usize = 0;
    var col: usize = 0;
    while (i < text.len and col < right) {
        const c = charAt(text[i..], col);
        const next = col + c.width;
        if (c.cp == '\t' or (c.width > 0 and (col < left or next > right))) {
            // Tabs, and characters cut by the screen edge, become blanks.
            const visible = @min(next, right) -| @max(col, left);
            try out.appendNTimes(gpa, ' ', visible);
        } else if (col >= left) {
            if (c.cp) |cp| switch (cp) {
                0...0x1f, 0x7f => try out.appendSlice(gpa, &.{ '^', @as(u8, @intCast(cp)) ^ 0x40 }),
                // Invisible direction controls could reorder the whole screen.
                0x200e, 0x200f, 0x202a...0x202e, 0x2060...0x2069 => {},
                else => try out.appendSlice(gpa, text[i..][0..c.len]),
            } else try out.append(gpa, '?');
        }
        i += c.len;
        col = next;
    }
}

/// Width of the line number column, including the space after it. Zero when
/// the window is too narrow to spare the room.
fn gutterWidth(line_count: usize, cols: usize) usize {
    const width = @max(std.fmt.count("{d}", .{line_count}), 3) + 1;
    return if (cols >= width + 10) @intCast(width) else 0;
}

/// Scroll so the cursor is visible, then draw the whole screen into `out`.
pub fn render(ed: *Editor, out: *std.ArrayList(u8), gpa: Allocator, rows: usize, cols: usize) !void {
    const text = ed.text.items;
    const gutter = gutterWidth(mem.countScalar(u8, text, '\n') + 1, cols);
    const text_cols = cols - gutter;
    const height = @max(rows, 3) - 2;
    ed.height = height;

    const line_start = ed.lineStart(ed.cursor);
    const line = mem.countScalar(u8, text[0..line_start], '\n');
    const col = ed.column(ed.cursor);
    if (line < ed.top) ed.top = line;
    if (line >= ed.top + height) ed.top = line - height + 1;
    if (col < ed.left) ed.left = col;
    if (col >= ed.left + text_cols) ed.left = col - text_cols + 1;

    try out.appendSlice(gpa, "\x1b[?25l\x1b[H");

    var start: ?usize = line_start;
    for (ed.top..line) |_| start = ed.lineStart(start.? - 1);
    for (ed.top..ed.top + height) |row| {
        if (start) |s| {
            if (gutter > 0) {
                // Distance from the cursor, or the real number on its own line.
                const number = if (row == line) line + 1 else @max(row, line) - @min(row, line);
                if (row != line) try out.appendSlice(gpa, "\x1b[2m");
                try out.print(gpa, "{d: >[1]} ", .{ number, gutter - 1 });
                if (row != line) try out.appendSlice(gpa, "\x1b[m");
            }
            const end = ed.lineEnd(s);
            try drawText(out, gpa, text[s..end], ed.left, text_cols);
            start = if (end < text.len) end + 1 else null;
        } else try out.append(gpa, '~');
        try out.appendSlice(gpa, "\x1b[K\r\n");
    }

    // Status bar.
    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(gpa);
    try status.print(gpa, " {s}{s}  {d}:{d}", .{
        ed.path orelse "[No Name]",
        if (ed.modified()) " [+]" else "",
        line + 1,
        col + 1,
    });
    try out.appendSlice(gpa, "\x1b[7m");
    try drawText(out, gpa, status.items, 0, cols);
    try out.appendNTimes(gpa, ' ', cols -| textWidth(status.items));
    try out.appendSlice(gpa, "\x1b[m\r\n");

    // Message or command line.
    var cur_row = line - ed.top + 1;
    var cur_col = gutter + col - ed.left + 1;
    switch (ed.mode) {
        .command => {
            const width = 1 + textWidth(ed.cmd.items);
            const scroll = (width + 1) -| cols;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            try buf.append(gpa, ed.prompt);
            try buf.appendSlice(gpa, ed.cmd.items);
            try drawText(out, gpa, buf.items, scroll, cols);
            cur_row = height + 2;
            cur_col = width - scroll + 1;
        },
        .insert => try drawText(out, gpa, "-- INSERT --", 0, cols),
        .normal => try drawText(out, gpa, ed.message.items, 0, cols),
    }
    // Clear the rest of the line, place the cursor, pick bar or block shape.
    try out.print(gpa, "\x1b[K\x1b[{d};{d}H\x1b[{d} q\x1b[?25h", .{
        cur_row, cur_col, @as(u8, if (ed.mode == .insert) 6 else 2),
    });
}

test drawText {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, usize, usize, []const u8 }{
        .{ "hello", 0, 3, "hel" },
        .{ "hello", 2, 10, "llo" },
        .{ "a\tb", 0, 80, "a       b" },
        .{ "a\tb", 4, 80, "    b" },
        .{ "\x1b[31m\xff", 0, 80, "^[[31m?" },
        .{ "日本", 1, 3, " 本" },
        .{ "日本", 0, 3, "日 " },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try drawText(&out, gpa, case[0], case[1], case[2]);
        try std.testing.expectEqualStrings(case[3], out.items);
    }
}

test "relative line numbers" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(gpa, "a\nb\nc\nd");
    for ("jj") |k| try ed.feed(k);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try render(&ed, &out, gpa, 7, 20);
    try std.testing.expect(mem.startsWith(u8, out.items, "\x1b[?25l\x1b[H" ++
        "\x1b[2m  2 \x1b[ma\x1b[K\r\n" ++
        "\x1b[2m  1 \x1b[mb\x1b[K\r\n" ++
        "  3 c\x1b[K\r\n" ++
        "\x1b[2m  1 \x1b[md\x1b[K\r\n" ++
        "~\x1b[K\r\n"));
    try std.testing.expect(mem.find(u8, out.items, "\x1b[3;5H") != null);

    // Too narrow for numbers.
    out.clearRetainingCapacity();
    try render(&ed, &out, gpa, 7, 8);
    try std.testing.expect(mem.startsWith(u8, out.items, "\x1b[?25l\x1b[Ha\x1b[K\r\n"));
    try std.testing.expect(mem.find(u8, out.items, "\x1b[3;1H") != null);
}
