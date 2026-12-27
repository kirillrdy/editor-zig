//! The characters in the window. display.zig draws for terminals, so this
//! understands the few escape sequences that it uses.
const Grid = @This();

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const display = @import("../display.zig");

cells: []Cell = &.{},
rows: usize = 0,
cols: usize = 0,
/// Where the cursor is, counting from 0. The column is `cols` after a
/// character in the last one.
x: usize = 0,
y: usize = 0,
/// The cursor is a line between characters.
bar: bool = false,
style: Style = .{},
inverse: bool = false,

pub const Style = packed struct(u30) {
    fg: enum(u2) { default, blue, rgb } = .default,
    rgb: u24 = 0,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
};

/// Without padding, so that cells can be compared quickly.
pub const Cell = packed struct(u128) {
    cp: u21 = ' ',
    /// Combine with `cp`; 0 for none.
    marks: u42 = 0,
    width: enum(u2) { narrow, wide, tail } = .narrow,
    style: Style = .{},
    inverse: bool = false,
    rest: u32 = 0,

    pub fn getMarks(cell: *const Cell, buf: *[2]u21) []const u21 {
        buf.* = .{ @truncate(cell.marks), @truncate(cell.marks >> 21) };
        return buf[0 .. @as(usize, @intFromBool(buf[0] != 0)) + @intFromBool(buf[1] != 0)];
    }
};

pub fn deinit(g: *Grid, gpa: Allocator) void {
    gpa.free(g.cells);
}

pub fn resize(g: *Grid, gpa: Allocator, rows: usize, cols: usize) !void {
    if (rows == g.rows and cols == g.cols) return;
    const cells = try gpa.alloc(Cell, rows * cols);
    @memset(cells, .{});
    gpa.free(g.cells);
    g.* = .{ .cells = cells, .rows = rows, .cols = cols };
}

pub fn row(g: *const Grid, y: usize) []Cell {
    return g.cells[y * g.cols ..][0..g.cols];
}

/// Take over what display.render made.
pub fn draw(g: *Grid, frame: []const u8) void {
    g.style = .{};
    g.inverse = false;
    var i: usize = 0;
    while (i < frame.len) switch (frame[i]) {
        0x1b => {
            // ESC [ parameters final
            const start = @min(i + 2, frame.len);
            var end = start;
            while (end < frame.len and frame[end] < 0x40) end += 1;
            if (end == frame.len) return;
            g.sequence(frame[start..end], frame[end]);
            i = end + 1;
        },
        '\r' => {
            g.x = 0;
            i += 1;
        },
        '\n' => {
            g.y = @min(g.y + 1, g.rows - 1);
            i += 1;
        },
        else => {
            const c = display.charAt(frame[i..], 0);
            g.put(c.cp orelse '?', c.width);
            i += c.len;
        },
    };
}

fn put(g: *Grid, cp: u21, width: usize) void {
    const line = g.row(g.y);
    if (width == 0) {
        if (g.x == 0) return;
        const before = &line[if (g.x > 1 and line[g.x - 1].width == .tail) g.x - 2 else g.x - 1];
        if (before.marks == 0) {
            before.marks = cp;
        } else if (before.marks >> 21 == 0) before.marks |= @as(u42, cp) << 21;
        return;
    }
    if (g.x + width > g.cols) return;
    // Half of a wide character cannot stay.
    if (line[g.x].width == .tail) line[g.x - 1] = .{ .style = line[g.x - 1].style, .inverse = line[g.x - 1].inverse };
    const next = g.x + width;
    if (next < g.cols and line[next].width == .tail) line[next] = .{ .style = line[next].style, .inverse = line[next].inverse };
    line[g.x] = .{ .cp = cp, .width = if (width == 2) .wide else .narrow, .style = g.style, .inverse = g.inverse };
    if (width == 2) line[g.x + 1] = .{ .width = .tail, .style = g.style, .inverse = g.inverse };
    g.x = next;
}

fn sequence(g: *Grid, text: []const u8, final: u8) void {
    var params: [8]usize = @splat(0);
    var count: usize = 0;
    var it = mem.splitAny(u8, mem.trimEnd(u8, text, " "), ";");
    while (it.next()) |param| {
        if (count == params.len) break;
        params[count] = std.fmt.parseInt(usize, param, 10) catch 0;
        count += 1;
    }
    switch (final) {
        'H' => {
            g.y = @min(params[0] -| 1, g.rows - 1);
            g.x = @min(params[1] -| 1, g.cols - 1);
        },
        'G' => g.x = @min(params[0] -| 1, g.cols - 1),
        'K' => @memset(g.row(g.y)[@min(g.x, g.cols)..], .{}),
        'q' => g.bar = params[0] == 6,
        'm' => {
            var i: usize = 0;
            while (i < count) : (i += 1) switch (params[i]) {
                0 => {
                    g.style = .{};
                    g.inverse = false;
                },
                1 => g.style.bold = true,
                2 => g.style.dim = true,
                3 => g.style.italic = true,
                4 => g.style.underline = true,
                7 => g.inverse = true,
                22 => {
                    g.style.bold = false;
                    g.style.dim = false;
                },
                34 => {
                    g.style.fg = .blue;
                    g.style.rgb = 0;
                },
                38 => {
                    // 38;2;R;G;B
                    if (i + 4 >= count) return;
                    g.style.fg = .rgb;
                    g.style.rgb = @truncate(params[i + 2] << 16 | params[i + 3] << 8 | params[i + 4]);
                    i += 4;
                },
                39 => {
                    g.style.fg = .default;
                    g.style.rgb = 0;
                },
                else => {},
            };
        },
        else => {}, // showing and hiding the cursor
    }
}

fn expectRow(g: *const Grid, y: usize, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (g.row(y)) |*cell| {
        if (cell.width == .tail) continue;
        var buf: [4]u8 = undefined;
        try text.appendSlice(gpa, buf[0..try std.unicode.utf8Encode(cell.cp, &buf)]);
        var marks: [2]u21 = undefined;
        for (cell.getMarks(&marks)) |mark| try text.appendSlice(gpa, buf[0..try std.unicode.utf8Encode(mark, &buf)]);
    }
    try std.testing.expectEqualStrings(expected, text.items);
}

test "sequences" {
    const gpa = std.testing.allocator;
    var g: Grid = .{};
    defer g.deinit(gpa);
    try g.resize(gpa, 3, 6);
    g.draw("\x1b[?25l\x1b[Habcdefgh\x1b[K\r\n\x1b[0;1;38;2;1;2;3mx\x1b[22;39my\x1b[7mz\x1b[m\x1b[K\r\n漢e\u{301}\x1b[K");
    try expectRow(&g, 0, "abcdef");
    try expectRow(&g, 1, "xyz   ");
    try expectRow(&g, 2, "漢e\u{301}   ");
    const line = g.row(1);
    try std.testing.expectEqual(Style{ .fg = .rgb, .rgb = 0x010203, .bold = true }, line[0].style);
    try std.testing.expectEqual(Style{}, line[1].style);
    try std.testing.expect(line[2].inverse and !line[3].inverse);

    // Writing over half of a wide character.
    g.draw("\x1b[3;2H.\x1b[1;5H漢\x1b[2;3H\x1b[6 q");
    try expectRow(&g, 2, " .e\u{301}   ");
    try expectRow(&g, 0, "abcd漢");
    try std.testing.expect(g.bar and g.x == 2 and g.y == 1);
    g.draw("\x1b[1;6H漢\x1b[1;5H.\x1b[9;9H\x1b[3");
    try expectRow(&g, 0, "abcd. ");
}
