//! Draws the grid and the cursor into the pixels of a window. The text is
//! kept without the cursor, so that a frame of its animation only has to copy
//! the lines where it is, and where it was.
const Renderer = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cursor = @import("Cursor.zig");
const Grid = @import("Grid.zig");
const Library = @import("font/Library.zig");
const Buffer = @import("wayland.zig").Buffer;
const config = @import("config.zig");

gpa: Allocator,
library: *Library,
/// The text, without the cursor.
pixels: []u32 = &.{},
width: usize = 0,
height: usize = 0,
/// What `pixels` shows.
cells: []Grid.Cell = &.{},
rows: usize = 0,
cols: usize = 0,
/// Goes up with every change; zero is never used.
clock: u64 = 1,
/// When each line changed, preceded by when everything did. The lists of
/// buffers have the same order, with zero for lines the cursor is on.
versions: std.ArrayList(u64) = .empty,
/// The same for what the window shows.
shown: std.ArrayList(u64) = .empty,

pub fn deinit(r: *Renderer) void {
    r.gpa.free(r.pixels);
    r.gpa.free(r.cells);
    r.versions.deinit(r.gpa);
    r.shown.deinit(r.gpa);
}

/// Start over, for a new size of the window or the font.
pub fn reset(r: *Renderer, width: usize, height: usize, rows: usize, cols: usize) !void {
    const pixels = try r.gpa.alloc(u32, width * height);
    r.gpa.free(r.pixels);
    r.pixels = pixels;
    const cells = try r.gpa.alloc(Grid.Cell, rows * cols);
    r.gpa.free(r.cells);
    r.cells = cells;
    try r.versions.resize(r.gpa, rows + 1);
    r.width = width;
    r.height = height;
    r.rows = rows;
    r.cols = cols;
    r.clock += 1;
    @memset(r.pixels, config.background);
    @memset(r.cells, .{});
    @memset(r.versions.items, r.clock);
}

/// Take over the lines that changed.
pub fn update(r: *Renderer, grid: *const Grid) !void {
    for (0..r.rows) |y| {
        const new = grid.row(y);
        const old = r.cells[y * r.cols ..][0..r.cols];
        if (std.mem.eql(u128, @ptrCast(new), @ptrCast(old))) continue;
        try r.drawRow(new, y);
        @memcpy(old, new);
        r.clock += 1;
        r.versions.items[1 + y] = r.clock;
    }
}

const Look = struct { fg: u24, bg: u24 };

fn look(cell: Grid.Cell) Look {
    var result: Look = .{
        .fg = switch (cell.style.fg) {
            .default => config.foreground,
            .blue => config.blue,
            .rgb => cell.style.rgb,
        },
        .bg = config.background,
    };
    if (cell.inverse) std.mem.swap(u24, &result.fg, &result.bg);
    if (cell.style.dim) result.fg = mix(result.bg, result.fg, 140);
    return result;
}

fn glyphOf(r: *Renderer, cell: Grid.Cell) !?*const Library.Glyph {
    if (cell.width == .tail or cell.cp <= ' ') return null;
    var buf: [2]u21 = undefined;
    return try r.library.glyph(.{
        .cp = cell.cp,
        .cluster = if (cell.marks == 0) 0 else @truncate(std.hash.int(@as(u64, cell.marks))),
        .bold = cell.style.bold,
        .italic = cell.style.italic,
        .wide = cell.width == .wide,
    }, cell.getMarks(&buf));
}

fn drawRow(r: *Renderer, cells: []const Grid.Cell, y: usize) !void {
    const m = r.library.metrics;
    const top = y * m.height;
    const canvas: Canvas = .{ .pixels = r.pixels, .width = r.width, .top = top, .bottom = @min(top + m.height, r.height) };
    for (cells, 0..) |cell, x| canvas.fill(x * m.width, top, (x + 1) * m.width, top + m.height, look(cell).bg);
    for (cells, 0..) |cell, x| {
        const fg = look(cell).fg;
        const left = x * m.width;
        if (try r.glyphOf(cell)) |glyph| canvas.drawGlyph(glyph, left, top, fg, null);
        if (cell.style.underline) canvas.fill(left, top + m.underline, left + m.width, top + m.underline + m.line, fg);
    }
}

pub const CursorView = struct {
    at: *const Cursor,
    /// Only an outline shows where it is when others have the keyboard.
    focused: bool,
    /// The cell under it, unless it is between characters.
    under: ?struct { x: usize, y: usize },
};

/// Bring a buffer up to date. Returns the first and last row of pixels that
/// differ from what the window shows, or null if none do.
pub fn present(r: *Renderer, b: *Buffer, cursor: CursorView) !?[2]usize {
    const m = r.library.metrics;
    const count = r.versions.items.len;
    var top: usize = std.math.maxInt(usize);
    var bottom: usize = 0;
    for ([_]*std.ArrayList(u64){ &b.rows, &r.shown }) |list| {
        if (list.items.len == count and list.items[0] == r.versions.items[0]) continue;
        try list.resize(r.gpa, count);
        @memset(list.items, 0);
        list.items[0] = r.versions.items[0];
        if (list == &b.rows) {
            @memcpy(b.pixels()[0..r.pixels.len], r.pixels);
            @memcpy(list.items, r.versions.items);
        } else {
            top = 0;
            bottom = r.height;
        }
    }

    const quad: Quad = .init(cursor.at.positions());
    const first = std.math.lossyCast(usize, @max(0, quad.top - 1)) / m.height;
    const last = std.math.lossyCast(usize, @max(0, quad.bottom + 1)) / m.height;
    for (r.versions.items[1..], b.rows.items[1..], r.shown.items[1..], 0..) |version, *drawn, *shown, y| {
        const start = y * m.height;
        const end = @min(start + m.height, r.height);
        if (drawn.* != version) {
            const from = start * r.width;
            const to = end * r.width;
            @memcpy(b.pixels()[from..to], r.pixels[from..to]);
            drawn.* = version;
        }
        const has_cursor = y >= first and y <= last;
        if (shown.* != version or has_cursor) {
            top = @min(top, start);
            bottom = @max(bottom, end);
        }
        shown.* = version;
        if (has_cursor) {
            drawn.* = 0;
            shown.* = 0;
        }
    }

    const canvas: Canvas = .{ .pixels = b.pixels(), .width = r.width, .top = 0, .bottom = r.height };
    if (cursor.focused) {
        canvas.fillQuad(quad, config.cursor);
        if (cursor.under) |at| if (at.y < r.rows and at.x < r.cols) {
            const cell = r.cells[at.y * r.cols + at.x];
            if (try r.glyphOf(cell)) |glyph|
                canvas.drawGlyph(glyph, at.x * m.width, at.y * m.height, config.background, &quad);
        };
    } else {
        const left: usize = @intFromFloat(@max(0, quad.left));
        const right: usize = @intFromFloat(@max(0, quad.right));
        const quad_top: usize = @intFromFloat(@max(0, quad.top));
        const quad_bottom: usize = @intFromFloat(@max(0, quad.bottom));
        canvas.fill(left, quad_top, right, quad_top + m.line, config.cursor);
        canvas.fill(left, quad_bottom -| m.line, right, quad_bottom, config.cursor);
        canvas.fill(left, quad_top, left + m.line, quad_bottom, config.cursor);
        canvas.fill(right -| m.line, quad_top, right, quad_bottom, config.cursor);
    }
    return if (top < bottom) .{ top, bottom } else null;
}

/// The outline around the corners of the cursor.
const Quad = struct {
    /// Lines through two corners each: x, y and distance; positive inside.
    edges: [4][3]f32 = undefined,
    len: usize = 0,
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    fn init(points: [4]Cursor.Point) Quad {
        var q: Quad = .{ .left = points[0][0], .right = points[0][0], .top = points[0][1], .bottom = points[0][1] };
        for (points[1..]) |p| {
            q.left = @min(q.left, p[0]);
            q.right = @max(q.right, p[0]);
            q.top = @min(q.top, p[1]);
            q.bottom = @max(q.bottom, p[1]);
        }
        // Corners move independently and can end up inside of the others, so
        // only lines with everything on one side count.
        for (points, 0..) |a, i| for (points, 0..) |b, j| {
            const dx = b[0] - a[0];
            const dy = b[1] - a[1];
            const length = @sqrt(dx * dx + dy * dy);
            if (i == j or length < 0.01) continue;
            const edge: [3]f32 = .{ -dy / length, dx / length, (dy * a[0] - dx * a[1]) / length };
            const is_outside = for (points) |p| {
                if (distance(edge, p[0], p[1]) < -0.01) break true;
            } else false;
            if (is_outside) continue;
            const is_known = for (q.edges[0..q.len]) |known| {
                if (@abs(known[0] - edge[0]) + @abs(known[1] - edge[1]) < 0.001) break true;
            } else false;
            if (is_known or q.len == q.edges.len) continue;
            q.edges[q.len] = edge;
            q.len += 1;
        };
        return q;
    }

    fn distance(edge: [3]f32, x: f32, y: f32) f32 {
        return edge[0] * x + edge[1] * y + edge[2];
    }

    /// How much of a pixel is inside, from 0 to 1.
    fn coverage(q: *const Quad, x: usize, y: usize) f32 {
        if (q.len < 3) return 0;
        const center_x = @as(f32, @floatFromInt(x)) + 0.5;
        const center_y = @as(f32, @floatFromInt(y)) + 0.5;
        // Without this, sharp corners would reach too far.
        var least: f32 = @min(1, 0.5 + @min(center_x - q.left, q.right - center_x, center_y - q.top, q.bottom - center_y));
        for (q.edges[0..q.len]) |edge| least = @min(least, distance(edge, center_x, center_y) + 0.5);
        return @max(0, least);
    }

    /// The pixels in a row which are inside by at least `depth`.
    fn span(q: *const Quad, y: usize, depth: f32, width: usize) [2]usize {
        const center_y = @as(f32, @floatFromInt(y)) + 0.5;
        if (@min(center_y - q.top, q.bottom - center_y) < depth) return .{ 0, 0 };
        var left: f32 = q.left + depth;
        var right: f32 = q.right - depth;
        for (q.edges[0..q.len]) |edge| {
            const rest = edge[1] * center_y + edge[2] - depth;
            if (@abs(edge[0]) < 0.0001) {
                if (rest < 0) return .{ 0, 0 };
            } else if (edge[0] > 0) {
                left = @max(left, -rest / edge[0]);
            } else right = @min(right, -rest / edge[0]);
        }
        const start = std.math.lossyCast(usize, @ceil(left - 0.5));
        const end = std.math.lossyCast(usize, @floor(right - 0.5) + 1);
        return .{ @min(start, width), @min(end, width) };
    }
};

/// Nothing is drawn outside of its rows.
const Canvas = struct {
    pixels: []u32,
    width: usize,
    top: usize,
    bottom: usize,

    fn fill(c: Canvas, left: usize, top: usize, right: usize, bottom: usize, color: u24) void {
        const start = @min(left, c.width);
        const end = @max(start, @min(right, c.width));
        for (@min(top, c.bottom)..@max(@min(top, c.bottom), @min(bottom, c.bottom))) |y|
            @memset(c.pixels[y * c.width ..][start..end], color);
    }

    fn fillQuad(c: Canvas, q: Quad, color: u24) void {
        if (q.len < 3) return;
        const first = std.math.lossyCast(usize, @floor(q.top - 1));
        const last = @min(std.math.lossyCast(usize, @ceil(q.bottom + 1)), c.bottom);
        for (@min(first, last)..last) |y| {
            const start, const end = q.span(y, -0.5, c.width);
            if (start >= end) continue;
            // The middle needs no blending.
            var inner_start, var inner_end = q.span(y, 0.5, c.width);
            if (inner_start >= inner_end) {
                inner_start = end;
                inner_end = end;
            }
            const line = c.pixels[y * c.width ..][0..c.width];
            for (start..inner_start) |x| blend(&line[x], color, q.coverage(x, y));
            @memset(line[inner_start..inner_end], color);
            for (inner_end..@max(inner_end, end)) |x| blend(&line[x], color, q.coverage(x, y));
        }
    }

    /// `inside` limits it to the cursor.
    fn drawGlyph(c: Canvas, glyph: *const Library.Glyph, cell_left: usize, cell_top: usize, color: u24, inside: ?*const Quad) void {
        const m = glyph.mask;
        const left = @as(isize, @intCast(cell_left)) + m.left;
        const top = @as(isize, @intCast(cell_top)) + m.top;
        const skip_x: usize = @intCast(@max(0, -left));
        const skip_y: usize = @intCast(@max(0, @as(isize, @intCast(c.top)) - top));
        const end_x: usize = @intCast(std.math.clamp(@as(isize, @intCast(c.width)) - left, 0, @as(isize, @intCast(m.width))));
        const end_y: usize = @intCast(std.math.clamp(@as(isize, @intCast(c.bottom)) - top, 0, @as(isize, @intCast(m.height))));
        if (skip_x >= end_x) return;
        for (@min(skip_y, end_y)..end_y) |glyph_y| {
            const y: usize = @intCast(top + @as(isize, @intCast(glyph_y)));
            const x: usize = @intCast(left + @as(isize, @intCast(skip_x)));
            const out = c.pixels[y * c.width + x ..][0 .. end_x - skip_x];
            if (glyph.picture) |picture| {
                for (out, picture[glyph_y * m.width ..][skip_x..end_x], x..) |*to, pixel, at| {
                    if (inside == null or inside.?.coverage(at, y) > 0.5) to.* = over(@truncate(to.*), pixel);
                }
            } else for (out, m.coverage[glyph_y * m.width ..][skip_x..end_x], x..) |*to, alpha, at| {
                if (alpha == 0) continue;
                if (inside) |quad| {
                    blend(to, color, quad.coverage(at, y) * @as(f32, @floatFromInt(alpha)) / 255);
                } else to.* = if (alpha == 255) color else mix(@truncate(to.*), color, alpha);
            }
        }
    }
};

fn blend(pixel: *u32, color: u24, covered: f32) void {
    pixel.* = mix(@truncate(pixel.*), color, @intFromFloat(@round(std.math.clamp(covered, 0, 1) * 255)));
}

fn mix(under: u24, color: u24, alpha: u8) u24 {
    // Two channels at a time, with room for the products between them.
    const a: u32 = @as(u32, alpha) + (alpha >> 7);
    const red_blue = ((under & 0xFF00FF) * (256 - a) + (color & 0xFF00FF) * a) >> 8 & 0xFF00FF;
    const green = (@as(u32, under & 0xFF00) * (256 - a) + @as(u32, color & 0xFF00) * a) >> 8 & 0xFF00;
    return @truncate(red_blue | green);
}

/// Draws a pixel with premultiplied alpha over another.
fn over(under: u24, p: [4]u8) u24 {
    const covered = mix(under, 0, p[3]);
    var out: u24 = 0;
    for (0..3) |i| {
        const shift: u5 = @intCast(16 - i * 8);
        out |= @as(u24, @as(u8, @truncate(covered >> shift)) +| p[i]) << shift;
    }
    return out;
}

test "quads" {
    var pixels: [20 * 20]u32 = undefined;
    const canvas: Canvas = .{ .pixels = &pixels, .width = 20, .top = 0, .bottom = 20 };
    // Whole pixels are filled exactly.
    @memset(&pixels, 0);
    canvas.fillQuad(.init(.{ .{ 3, 2 }, .{ 8, 2 }, .{ 8, 12 }, .{ 3, 12 } }), 0xFFFFFF);
    for (0..20) |y| for (0..20) |x| {
        const inside = x >= 3 and x < 8 and y >= 2 and y < 12;
        try std.testing.expectEqual(@as(u32, if (inside) 0xFFFFFF else 0), pixels[y * 20 + x]);
    };
    // Any shape and place is safe, and has about the right area.
    var random: std.Random.DefaultPrng = .init(1);
    const rand = random.random();
    for (0..2000) |_| {
        var points: [4]Cursor.Point = undefined;
        for (&points) |*p| for (p) |*v| {
            v.* = rand.float(f32) * 60 - 20;
        };
        @memset(&pixels, 0);
        const quad: Quad = .init(points);
        canvas.fillQuad(quad, 0xFFFFFF);
        for (0..20) |y| for (0..20) |x| {
            const expected = quad.coverage(x, y) * 255;
            const actual: f32 = @floatFromInt(pixels[y * 20 + x] & 0xFF);
            try std.testing.expectApproxEqAbs(expected, actual, 3);
        };
    }
    canvas.fillQuad(.init(@splat(.{ 5, 5 })), 0xFFFFFF);
}
