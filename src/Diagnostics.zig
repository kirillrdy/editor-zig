//! Errors and warnings from the language server for the current file.
const Diagnostics = @This();

const std = @import("std");
const mem = std.mem;

/// Owns the items and their messages.
arena: std.heap.ArenaAllocator,
/// In order of position.
items: []Item,

pub const Severity = enum {
    @"error",
    warning,
    information,
    hint,

    pub fn sign(severity: Severity) u8 {
        return switch (severity) {
            .@"error" => 'E',
            .warning => 'W',
            .information => 'I',
            .hint => 'H',
        };
    }

    /// Escape sequence for the kanagawa color.
    pub fn code(severity: Severity) []const u8 {
        return switch (severity) {
            .@"error" => "\x1b[0;38;2;232;36;36m", // samuraiRed
            .warning => "\x1b[0;38;2;255;158;59m", // roninYellow
            .information => "\x1b[0;38;2;101;133;148m", // dragonBlue
            .hint => "\x1b[0;38;2;106;149;137m", // waveAqua1
        };
    }
};

pub const Item = struct {
    /// Offsets in the text.
    start: usize,
    end: usize,
    severity: Severity,
    message: []const u8,

    fn before(_: void, a: Item, b: Item) bool {
        if (a.start != b.start) return a.start < b.start;
        return @backingInt(a.severity) < @backingInt(b.severity);
    }

    fn same(a: Item, b: Item) bool {
        return a.start == b.start and a.end == b.end and mem.eql(u8, a.message, b.message);
    }
};

/// Takes over `arena`, which `items` must come from. Drops duplicates: zls
/// finds some errors both by itself and by building.
pub fn init(arena: std.heap.ArenaAllocator, items: []Item) Diagnostics {
    mem.sort(Item, items, {}, Item.before);
    var len: usize = 0;
    outer: for (items) |item| {
        for (items[0..len]) |kept| if (item.same(kept)) continue :outer;
        items[len] = item;
        len += 1;
    }
    return .{ .arena = arena, .items = items[0..len] };
}

pub fn deinit(d: *Diagnostics) void {
    d.arena.deinit();
}

/// Keep everything in place when `old` bytes at `pos` become `new` bytes.
pub fn shift(d: *Diagnostics, pos: usize, old: usize, new: usize) void {
    for (d.items) |*item| {
        if (item.start >= pos + old) {
            item.start = item.start - old + new;
        } else if (item.start > pos) item.start = pos;

        if (item.end > pos) {
            item.end = if (item.end >= pos + old) item.end - old + new else pos;
        }
        item.end = @max(item.end, item.start);
    }
}

/// The items that start in start..end, end included: the ones of one line.
pub fn inLine(d: *const Diagnostics, start: usize, end: usize) []const Item {
    var from: usize = 0;
    while (from < d.items.len and d.items[from].start < start) from += 1;
    var to = from;
    while (to < d.items.len and d.items[to].start <= end) to += 1;
    return d.items[from..to];
}

pub fn worst(items: []const Item) ?Item {
    if (items.len == 0) return null;
    var result = items[0];
    for (items[1..]) |item| {
        if (@backingInt(item.severity) < @backingInt(result.severity)) result = item;
    }
    return result;
}

test Diagnostics {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const items = try arena.allocator().dupe(Item, &.{
        .{ .start = 10, .end = 14, .severity = .warning, .message = "b" },
        .{ .start = 2, .end = 4, .severity = .hint, .message = "a" },
        .{ .start = 10, .end = 14, .severity = .warning, .message = "b" },
        .{ .start = 12, .end = 12, .severity = .@"error", .message = "c" },
    });
    var d: Diagnostics = .init(arena, items);
    defer d.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(3, d.items.len);
    try std.testing.expectEqualStrings("a", d.items[0].message);
    try expectEqual(2, d.inLine(5, 12).len);
    try expectEqual(0, d.inLine(5, 9).len);
    try std.testing.expectEqualStrings("c", worst(d.inLine(5, 12)).?.message);

    d.shift(5, 0, 3); // insert before
    try expectEqual(13, d.items[1].start);
    try expectEqual(17, d.items[1].end);
    d.shift(14, 1, 0); // delete inside
    try expectEqual(13, d.items[1].start);
    try expectEqual(16, d.items[1].end);
    d.shift(0, 100, 0); // delete everything
    for (d.items) |item| {
        try expectEqual(0, item.start);
        try expectEqual(0, item.end);
    }
}
