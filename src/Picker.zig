//! Fuzzy finder over the files tracked by git, modelled on Telescope's
//! git_files with its default settings.
const Picker = @This();

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;
const fzy = @import("fzy.zig");
const input = @import("input.zig");
const Key = input.Key;
const ctrl = input.ctrl;

const max_preview = 256 * 1024;

gpa: Allocator,
io: Io,
/// Top of the git work tree; `files` are relative to it.
root: []u8,
/// Backing memory of `files`.
listing: []u8,
files: std.ArrayList([]const u8) = .empty,

query: std.ArrayList(u8) = .empty,
/// Best match first.
matches: std.ArrayList(Match) = .empty,
selected: usize = 0,
/// Like Telescope, starts in insert mode, and escape leads to normal mode.
insert: bool = true,
/// The previous key was a 'g' in normal mode.
pending_g: bool = false,
scratch: fzy.Scratch = .{},

/// First match in view, and sizes of the panes; managed by display.zig.
scroll: usize = 0,
height: usize = 1,
preview_height: usize = 1,

preview_text: std.ArrayList(u8) = .empty,
/// The file that `preview_text` belongs to.
preview_file: ?usize = null,
preview_top: usize = 0,

pub const Match = struct { file: usize, score: f64 };

pub const Result = enum { open, close, accept };

/// Lists the files with git. Fails with error.NotAGitDirectory outside a
/// work tree.
pub fn init(gpa: Allocator, io: Io) !Picker {
    const top = try git(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, null);
    defer gpa.free(top);
    const trimmed = mem.trimEnd(u8, top, "\n");
    if (trimmed.len == 0) return error.NotAGitDirectory; // bare repository
    const root = try gpa.dupe(u8, trimmed);
    errdefer gpa.free(root);
    const listing = try git(gpa, io, &.{
        "git", "ls-files", "--exclude-standard", "--cached", "-z",
    }, root);
    return initListing(gpa, io, root, listing);
}

/// Takes ownership of `root`, and of `listing`: file names ending in NUL.
fn initListing(gpa: Allocator, io: Io, root: []u8, listing: []u8) !Picker {
    var p: Picker = .{ .gpa = gpa, .io = io, .root = root, .listing = listing };
    errdefer {
        gpa.free(listing);
        p.files.deinit(gpa);
        p.matches.deinit(gpa);
    }
    var it = mem.tokenizeScalar(u8, listing, 0);
    while (it.next()) |file| try p.files.append(gpa, file);
    try p.update();
    return p;
}

fn git(gpa: Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) ![]u8 {
    const result = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
    });
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);
    if (!result.term.success()) return error.NotAGitDirectory;
    return result.stdout;
}

pub fn deinit(p: *Picker) void {
    const gpa = p.gpa;
    gpa.free(p.root);
    gpa.free(p.listing);
    p.files.deinit(gpa);
    p.query.deinit(gpa);
    p.matches.deinit(gpa);
    p.scratch.deinit(gpa);
    p.preview_text.deinit(gpa);
}

/// Name of the selected file relative to `root`.
pub fn selectedFile(p: *const Picker) ?[]const u8 {
    if (p.matches.items.len == 0) return null;
    return p.files.items[p.matches.items[p.selected].file];
}

/// Match and rank all files against the query.
fn update(p: *Picker) !void {
    p.matches.clearRetainingCapacity();
    p.selected = 0;
    p.scroll = 0;
    for (p.files.items, 0..) |file, i| {
        if (!fzy.hasMatch(p.query.items, file)) continue;
        const score = try fzy.score(p.gpa, &p.scratch, p.query.items, file, null);
        try p.matches.append(p.gpa, .{ .file = i, .score = score });
    }
    // Without a query everything scores the same, and git's order is kept.
    if (p.query.items.len > 0) mem.sort(Match, p.matches.items, p.*, better);
}

fn better(p: Picker, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return p.files.items[a.file].len < p.files.items[b.file].len;
}

/// The list is drawn with the best match at the bottom, so up means worse.
/// Wraps around at both ends.
fn move(p: *Picker, up: bool) void {
    const len = p.matches.items.len;
    if (len == 0) return;
    p.selected = if (up) (p.selected + 1) % len else (p.selected + len - 1) % len;
}

pub fn feed(p: *Picker, k: Key) !Result {
    const second_g = p.pending_g and k == 'g';
    p.pending_g = false;
    switch (k) {
        input.enter => return if (p.matches.items.len > 0) .accept else .open,
        ctrl('c') => return .close,
        ctrl('n'), input.down => p.move(false),
        ctrl('p'), input.up => p.move(true),
        ctrl('u') => p.preview_top -|= @max(p.preview_height / 2, 1),
        ctrl('d') => p.preview_top += @max(p.preview_height / 2, 1),
        input.page_up => p.selected = @min(p.selected + p.height, p.matches.items.len -| 1),
        input.page_down => p.selected -|= p.height,
        else => if (p.insert) try p.insertKey(k) else switch (k) {
            input.esc => return .close,
            'i', 'a', 'A' => p.insert = true,
            'j' => p.move(false),
            'k' => p.move(true),
            'G' => p.selected = 0,
            'g' => if (second_g) {
                p.selected = p.matches.items.len -| 1;
            } else {
                p.pending_g = true;
            },
            else => {},
        },
    }
    return .open;
}

fn insertKey(p: *Picker, k: Key) !void {
    const query = &p.query;
    switch (k) {
        input.esc => {
            p.insert = false;
            return;
        },
        input.backspace => {
            while (query.pop()) |byte| if (byte & 0xc0 != 0x80) break;
        },
        ctrl('w') => {
            const trimmed = mem.trimEnd(u8, query.items, " ");
            const space = mem.findScalarLast(u8, trimmed, ' ');
            query.shrinkRetainingCapacity(if (space) |i| i + 1 else 0);
        },
        else => {
            if (k < 0x20 or k > 0x10ffff) return;
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(k, &buf) catch return;
            try query.appendSlice(p.gpa, buf[0..len]);
        },
    }
    try p.update();
}

/// Offsets in `file` that the query matched, for highlighting.
pub fn positions(p: *Picker, file: []const u8, buf: []usize) ![]const usize {
    if (p.query.items.len > buf.len) return &.{};
    const out = buf[0..p.query.items.len];
    _ = try fzy.score(p.gpa, &p.scratch, p.query.items, file, out);
    return out;
}

/// The start of the selected file, loaded when first asked for.
pub fn preview(p: *Picker) ![]const u8 {
    const file = if (p.matches.items.len > 0) p.matches.items[p.selected].file else null;
    if (file != p.preview_file) {
        p.preview_file = file;
        p.preview_top = 0;
        p.preview_text.clearRetainingCapacity();
        if (file) |i| p.loadPreview(p.files.items[i]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                p.preview_text.clearRetainingCapacity();
                try p.preview_text.print(p.gpa, "Cannot preview: {t}", .{err});
            },
        };
    }
    const lines = mem.countScalar(u8, p.preview_text.items, '\n') + 1;
    p.preview_top = @min(p.preview_top, lines - 1);
    return p.preview_text.items;
}

fn loadPreview(p: *Picker, file: []const u8) !void {
    const path = try std.fs.path.join(p.gpa, &.{ p.root, file });
    defer p.gpa.free(path);
    const cwd = Io.Dir.cwd();
    // Check first: opening a pipe would block, and submodules are directories.
    const stat = try cwd.statFile(p.io, path, .{});
    if (stat.kind != .file) return error.NotARegularFile;
    const f = try cwd.openFile(p.io, path, .{});
    defer f.close(p.io);
    try p.preview_text.resize(p.gpa, @intCast(@min(stat.size, max_preview)));
    const n = try f.readPositionalAll(p.io, p.preview_text.items, 0);
    p.preview_text.shrinkRetainingCapacity(n);
    if (mem.findScalar(u8, p.preview_text.items, 0) != null) return error.BinaryFile;
}

/// A picker over fixed names, for tests.
pub fn initTest(names: []const u8) !Picker {
    const gpa = std.testing.allocator;
    const root = try gpa.dupe(u8, "/nonexistent");
    errdefer gpa.free(root);
    return initListing(gpa, std.testing.io, root, try gpa.dupe(u8, names));
}

test "filter, move and accept" {
    const expectEqualStrings = std.testing.expectEqualStrings;
    var p = try initTest("README.md\x00src/domain.zig\x00src/main.zig\x00a/main.zig\x00");
    defer p.deinit();
    try expectEqualStrings("README.md", p.selectedFile().?);
    _ = try p.feed(input.down); // wraps to the worst match
    try expectEqualStrings("a/main.zig", p.selectedFile().?);

    for ("main") |k| _ = try p.feed(k);
    try std.testing.expectEqual(3, p.matches.items.len);
    try expectEqualStrings("a/main.zig", p.selectedFile().?);
    _ = try p.feed(input.up);
    try expectEqualStrings("src/main.zig", p.selectedFile().?);
    try std.testing.expectEqual(.accept, try p.feed(input.enter));

    for ("zzz") |k| _ = try p.feed(k);
    try std.testing.expectEqual(null, p.selectedFile());
    try std.testing.expectEqual(.open, try p.feed(input.enter));
    _ = try p.feed(ctrl('w'));
    try std.testing.expectEqual(4, p.matches.items.len);

    try std.testing.expectEqual(.open, try p.feed(input.esc));
    for ("gg") |k| _ = try p.feed(k);
    try expectEqualStrings("a/main.zig", p.selectedFile().?);
    try std.testing.expectEqual(.close, try p.feed(input.esc));
}
