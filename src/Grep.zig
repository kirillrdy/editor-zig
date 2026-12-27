//! Searches files with ripgrep for the picker. Never blocks: main.zig polls the
//! pipe, and calls `receive` and `update`.
const Grep = @This();

const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const Io = std.Io;
const Allocator = mem.Allocator;
const Editor = @import("Editor.zig");
const input = @import("input.zig");
const Lsp = @import("Lsp.zig");
const Picker = @import("Picker.zig");

const max_results = 10_000;

gpa: Allocator,
io: Io,
/// The search that is running.
child: ?std.process.Child = null,
incoming: std.ArrayList(u8) = .empty,

pub fn init(gpa: Allocator, io: Io) Grep {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(grep: *Grep) void {
    grep.stop();
    grep.incoming.deinit(grep.gpa);
}

fn stop(grep: *Grep) void {
    if (grep.child) |*child| child.kill(grep.io);
    grep.child = null;
    grep.incoming.clearRetainingCapacity();
}

pub fn pollFd(grep: *const Grep) posix.pollfd {
    return .{
        .fd = if (grep.child) |child| child.stdout.?.handle else -1,
        .events = posix.POLL.IN,
        .revents = 0,
    };
}

fn searchPicker(ed: *Editor) ?*Picker {
    const picker = if (ed.picker) |*p| p else return null;
    return if (picker.source == .grep) picker else null;
}

/// Start a search if the picker needs one, and stop one that it does not.
pub fn update(grep: *Grep, ed: *Editor) !void {
    const picker = searchPicker(ed) orelse return grep.stop();
    const source = &picker.source.grep;
    const pattern = if (source.live) picker.query.items else source.word;
    if (!source.wanted) return;
    source.wanted = false;

    grep.stop();
    if (pattern.len == 0) return picker.clearResults();
    grep.launch(pattern, source.live) catch |err| {
        grep.stop();
        ed.closePicker();
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => try ed.say("Searching needs ripgrep (rg)", .{}),
            else => try ed.say("Cannot run rg: {t}", .{err}),
        }
    };
}

fn launch(grep: *Grep, pattern: []const u8, regex: bool) !void {
    grep.child = try std.process.spawn(grep.io, .{
        .argv = &.{
            "rg",              "--no-config",
            "--color=never",   "--no-heading",
            "--with-filename", "--null",
            "--line-number",   "--column",
            "--smart-case",    if (regex) "--no-fixed-strings" else "--fixed-strings",
            "--",              pattern,
        },
        // Not a pipe, which rg would search instead of the files.
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    try Lsp.setNonBlocking(grep.child.?.stdout.?.handle);
}

/// Pass on what rg has found so far.
pub fn receive(grep: *Grep, ed: *Editor) !void {
    const picker = searchPicker(ed) orelse return grep.stop();
    const child = if (grep.child) |*c| c else return;
    var done = false;
    // Not everything at once, so that keys are still handled in between.
    for (0..16) |_| {
        const space = try grep.incoming.addManyAsSlice(grep.gpa, 64 * 1024);
        const result = posix.read(child.stdout.?.handle, space);
        const n = result catch 0;
        grep.incoming.shrinkRetainingCapacity(grep.incoming.items.len - space.len + n);
        if (result) |_| {
            done = n == 0;
        } else |err| {
            done = err != error.WouldBlock;
            break;
        }
        if (done) break;
    }
    const full = try grep.passOn(picker);
    if (full or done) grep.stop();
    const source = &picker.source.grep;
    if (source.accept_first and !source.stale) {
        source.accept_first = false;
        if (picker.matches.items.len > 0) try ed.feed(input.enter);
    }
}

/// Move complete lines to the picker. Returns whether it has enough.
fn passOn(grep: *Grep, picker: *Picker) !bool {
    const bytes = grep.incoming.items;
    const len = if (mem.findScalarLast(u8, bytes, '\n')) |i| i + 1 else 0;
    // Even without results: the search may have ended.
    const source = &picker.source.grep;
    if (source.stale and (len > 0 or bytes.len == 0)) picker.clearResults();
    var lines = mem.splitScalar(u8, bytes[0..len], '\n');
    while (lines.next()) |line| {
        const result = parse(line) orelse continue;
        if (source.list.items.len == max_results) {
            source.truncated = true;
            break;
        }
        try picker.addResult(result);
    }
    try picker.refresh();
    try grep.incoming.replaceRange(grep.gpa, 0, len, "");
    return source.truncated;
}

/// Null for anything that is not a match, such as notes about binary files.
fn parse(line: []const u8) ?Picker.Result {
    const path, const rest = mem.cutScalar(u8, line, 0) orelse return null;
    const line_number, const rest2 = mem.cutScalar(u8, rest, ':') orelse return null;
    const column, const text = mem.cutScalar(u8, rest2, ':') orelse return null;
    return .{
        .path = path,
        .line = (std.fmt.parseInt(usize, line_number, 10) catch return null) -| 1,
        .offset = (std.fmt.parseInt(usize, column, 10) catch return null) -| 1,
        .text = text,
    };
}

test parse {
    const result = parse("a:b.zig\x0012:3:  x: y").?;
    try std.testing.expectEqualStrings("a:b.zig", result.path);
    try std.testing.expectEqual(11, result.line);
    try std.testing.expectEqual(2, result.offset);
    try std.testing.expectEqualStrings("  x: y", result.text);
    for ([_][]const u8{ "", "\x00", "a\x001", "a\x001:x:", "binary file matches" }) |line|
        try std.testing.expectEqual(null, parse(line));
}

test "results reach the picker" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    var grep: Grep = .init(gpa, std.testing.io);
    defer grep.deinit();
    for ("Lab") |k| try ed.feed(k);
    const picker = &ed.picker.?;

    // Half a line waits for the rest.
    try grep.incoming.appendSlice(gpa, "x\x001:1:a.b\ny\x002:3:  a\xffb \r\nz\x00");
    try std.testing.expect(!try grep.passOn(picker));
    try std.testing.expectEqual(2, picker.matches.items.len);
    try std.testing.expectEqualStrings("y:2:3: a\xffb", picker.items.items[1]);
    try ed.feed(input.up);
    try grep.incoming.appendSlice(gpa, "5:1:ab\n");
    _ = try grep.passOn(picker);
    try std.testing.expectEqual(3, picker.matches.items.len);
    try std.testing.expectEqual(1, picker.selected);
    _ = try picker.preview();

    // A new search replaces the results only once it has any, or ends.
    try ed.feed('c');
    try grep.incoming.appendSlice(gpa, "q");
    _ = try grep.passOn(picker);
    try std.testing.expectEqual(3, picker.matches.items.len);
    grep.incoming.clearRetainingCapacity();
    _ = try grep.passOn(picker);
    try std.testing.expectEqual(0, picker.matches.items.len);

    // Enter waits for the new results.
    for ("d\r") |k| try ed.feed(k);
    try std.testing.expect(ed.picker != null and picker.source.grep.accept_first);
    try ed.feed('e');
    try std.testing.expect(!picker.source.grep.accept_first);

    for (0..max_results + 1) |_| try grep.incoming.appendSlice(gpa, "x\x001:1:ab\n");
    try std.testing.expect(try grep.passOn(picker));
    try std.testing.expectEqual(max_results, picker.matches.items.len);
}
