const Completion = @This();

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const fzy = @import("fzy.zig");

arena: std.heap.ArenaAllocator,
items: []const Item,
incomplete: bool = false,
word_start: usize,

matches: std.ArrayList(Match) = .empty,
selected: usize = 0,
scroll: usize = 0,
scratch: fzy.Scratch = .{},

pub const Item = struct {
    label: []const u8,
    kind: []const u8,
    detail: []const u8,
    filter: []const u8,
    sort: []const u8,
    insert: []const u8,
    start: usize,
    after: usize,
};

pub const Match = struct { item: usize, score: f64 };

pub fn deinit(c: *Completion) void {
    const gpa = c.arena.child_allocator;
    c.matches.deinit(gpa);
    c.scratch.deinit(gpa);
    c.arena.deinit();
}

pub fn selectedItem(c: *const Completion) Item {
    return c.items[c.matches.items[c.selected].item];
}

pub fn filter(c: *Completion, text: []const u8, cursor: usize) Allocator.Error!void {
    const gpa = c.arena.child_allocator;
    c.matches.clearRetainingCapacity();
    c.selected = 0;
    c.scroll = 0;
    for (c.items, 0..) |item, i| {
        if (item.start > cursor) continue;
        const typed = text[item.start..cursor];
        if (typed.len > 0) {
            if (item.filter.len == 0) continue;
            if (std.ascii.toLower(item.filter[0]) != std.ascii.toLower(typed[0])) continue;
            if (!fzy.hasMatch(typed, item.filter)) continue;
        }
        const score = try fzy.score(gpa, &c.scratch, typed, item.filter, null);
        try c.matches.append(gpa, .{ .item = i, .score = score });
    }
    mem.sort(Match, c.matches.items, c.items, better);

    if (c.matches.items.len == 1) {
        const item = c.selectedItem();
        if (item.after == 0 and mem.eql(u8, item.insert, text[item.start..cursor]))
            c.matches.clearRetainingCapacity();
    }
}

fn better(items: []const Item, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return switch (mem.order(u8, items[a.item].sort, items[b.item].sort)) {
        .lt => true,
        .gt => false,
        .eq => mem.lessThan(u8, items[a.item].label, items[b.item].label),
    };
}

pub fn move(c: *Completion, down: bool) void {
    const len = c.matches.items.len;
    c.selected = if (down) (c.selected + 1) % len else (c.selected + len - 1) % len;
}

pub fn initTest(labels: []const []const u8, start: usize) !Completion {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    errdefer arena.deinit();
    const items = try arena.allocator().alloc(Item, labels.len);
    for (items, labels) |*item, label| item.* = .{
        .label = label,
        .kind = "Function",
        .detail = "fn () void",
        .filter = label,
        .sort = label,
        .insert = label,
        .start = start,
        .after = 0,
    };
    return .{ .arena = arena, .items = items, .word_start = start };
}

test filter {
    const labels: []const []const u8 = &.{ "print", "sprint", "point", "Pin", "panic" };
    var c: Completion = try .initTest(labels, 2);
    defer c.deinit();
    try c.filter("a.", 2);
    try std.testing.expectEqual(5, c.matches.items.len);
    try std.testing.expectEqualStrings("Pin", c.selectedItem().label);
    try c.filter("a.pi", 4);
    try std.testing.expectEqual(4, c.matches.items.len);
    try std.testing.expectEqualStrings("Pin", c.selectedItem().label);
    try c.filter("a.pr", 4);
    try std.testing.expectEqual(1, c.matches.items.len);
    try c.filter("a.print", 7);
    try std.testing.expectEqual(0, c.matches.items.len);
}
