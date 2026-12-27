//! Fuzzy finder, modelled on Telescope with its default settings. Finds files
//! tracked by git (git_files), symbols in the text (lsp_document_symbols),
//! errors in the text (diagnostics), places that a language server found
//! (lsp_references and such), files that were opened (buffers), or lines that
//! Grep.zig finds (grep_string, live_grep).
const Picker = @This();

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;
const Diagnostics = @import("Diagnostics.zig");
const fzy = @import("fzy.zig");
const input = @import("input.zig");
const Key = input.Key;
const ctrl = input.ctrl;
const symbols = @import("symbols.zig");
const syntax = @import("syntax.zig");

const max_preview = 256 * 1024;
/// More, because the place to show can be anywhere in the file.
const max_location_preview = 16 * 1024 * 1024;

gpa: Allocator,
io: Io,
source: Source,
/// Backing memory of `items`.
listing: []u8,
/// What the query is matched against: file names, "name Kind" for symbols,
/// messages for problems, or labels made by the caller for locations.
items: std.ArrayList([]const u8) = .empty,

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
/// The item that the preview was last set up for.
preview_item: ?usize = null,
preview_top: usize = 0,

pub const Source = union(enum) {
    /// Top of the git work tree; the items are relative to it.
    files: []u8,
    symbols: struct {
        /// The editor's text, which cannot change while the picker is open.
        text: []const u8,
        /// Position in `text` of each item.
        offsets: []usize,
    },
    problems: struct {
        /// Like for symbols.
        text: []const u8,
        language: syntax.Language,
        list: []Problem,
    },
    locations: Locations,
    grep: Search,

    fn deinit(source: Source, gpa: Allocator) void {
        switch (source) {
            .files => |root| gpa.free(root),
            .symbols => |s| gpa.free(s.offsets),
            .problems => |s| gpa.free(s.list),
            .locations => |l| l.arena.deinit(),
            .grep => |g| {
                g.strings.deinit();
                g.results.deinit();
            },
        }
    }
};

pub const Problem = struct {
    offset: usize,
    severity: Diagnostics.Severity,
    /// Counting from 0, in bytes.
    line: usize,
    column: usize,
};

pub const Location = struct {
    /// Absolute.
    path: []const u8,
    line: usize,
    /// In bytes from the start of the line.
    offset: usize,
};

pub const Locations = struct {
    /// Owns all of this.
    arena: std.heap.ArenaAllocator,
    title: []const u8,
    list: []const Location,
    /// The file in the editor, whose text may not be saved yet. The text
    /// cannot change while the picker is open.
    current_path: []const u8,
    current_text: []const u8,
};

pub const Search = struct {
    /// The query is what to search for, instead of a filter for the results.
    live: bool,
    /// What to search for otherwise.
    word: []const u8,
    title: []const u8,
    /// The working directory, which results are relative to.
    dir: []const u8,
    /// Like in `Locations`.
    current_path: []const u8,
    current_text: []const u8,
    /// Owns all of the above, except the text.
    strings: std.heap.ArenaAllocator,

    /// Tells Grep.zig to search.
    wanted: bool = true,
    /// The results are still those of the previous search. They stay until
    /// there are new ones, so that the list does not flicker while typing.
    stale: bool = true,
    /// Enter was pressed before there were results.
    accept_first: bool = false,
    list: std.ArrayList(Location) = .empty,
    /// There were too many results.
    truncated: bool = false,
    /// Owns `list` and the items of the picker.
    results: std.heap.ArenaAllocator,
};

/// A line that was found. The path is relative.
pub const Result = struct { path: []const u8, line: usize, offset: usize, text: []const u8 };

/// Longer ones, as in minified files, would only be slow.
const max_result_text = 1000;

pub const Match = struct { item: usize, score: f64 };

pub const Action = enum { open, close, accept };

/// Lists files with git. Fails with error.NotAGitDirectory outside a
/// work tree.
pub fn initFiles(gpa: Allocator, io: Io) !Picker {
    const top = try git(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, null);
    defer gpa.free(top);
    const trimmed = mem.trimEnd(u8, top, "\n");
    if (trimmed.len == 0) return error.NotAGitDirectory; // bare repository
    const root = try gpa.dupe(u8, trimmed);
    errdefer gpa.free(root);
    const listing = try git(gpa, io, &.{
        "git", "ls-files", "--exclude-standard", "--cached", "-z",
    }, root);
    errdefer gpa.free(listing);
    return initListing(gpa, io, .{ .files = root }, listing);
}

/// Lists the declarations in `text`, which is Zig source and must stay
/// unchanged while the picker exists. Fails with error.NoSymbols if there
/// are none.
pub fn initSymbols(gpa: Allocator, io: Io, text: []const u8) !Picker {
    const source = try mem.concatWithSentinel(gpa, u8, &.{text}, 0);
    defer gpa.free(source);
    const found = try symbols.find(gpa, source);
    defer gpa.free(found);
    if (found.len == 0) return error.NoSymbols;

    const offsets = try gpa.alloc(usize, found.len);
    errdefer gpa.free(offsets);
    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(gpa);
    for (found, offsets) |symbol, *offset| {
        offset.* = symbol.offset;
        try listing.print(gpa, "{s} {t}\x00", .{ symbol.name, symbol.kind });
    }
    const owned = try listing.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return initListing(gpa, io, .{ .symbols = .{ .text = text, .offsets = offsets } }, owned);
}

/// Lists errors and warnings in `text`, which must stay unchanged while the
/// picker exists. `found` must be in order of position.
pub fn initProblems(gpa: Allocator, io: Io, text: []const u8, language: syntax.Language, found: []const Diagnostics.Item) !Picker {
    const sorted = try gpa.dupe(Diagnostics.Item, found);
    defer gpa.free(sorted);
    mem.sort(Diagnostics.Item, sorted, {}, moreSevere);

    const list = try gpa.alloc(Problem, sorted.len);
    errdefer gpa.free(list);
    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(gpa);
    for (sorted, list) |item, *problem| {
        const before = text[0..item.start];
        problem.* = .{
            .offset = item.start,
            .severity = item.severity,
            .line = mem.countScalar(u8, before, '\n'),
            .column = before.len - if (mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0,
        };
        const start = listing.items.len;
        const message = mem.trim(u8, item.message, " \t\r\n");
        // Empty items would be skipped.
        try listing.appendSlice(gpa, if (message.len > 0) message else "(no message)");
        mem.replaceScalar(u8, listing.items[start..], '\n', ' ');
        mem.replaceScalar(u8, listing.items[start..], 0, ' ');
        try listing.append(gpa, 0);
    }
    const owned = try listing.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return initListing(gpa, io, .{ .problems = .{ .text = text, .language = language, .list = list } }, owned);
}

fn moreSevere(_: void, a: Diagnostics.Item, b: Diagnostics.Item) bool {
    return @backingInt(a.severity) < @backingInt(b.severity);
}

/// `labels` has one item for each location. Takes over `locations` if it
/// succeeds.
pub fn initLocations(gpa: Allocator, io: Io, locations: Locations, labels: []const []const u8) !Picker {
    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(gpa);
    for (labels) |label| {
        const start = listing.items.len;
        try listing.appendSlice(gpa, label);
        // NUL separates the items.
        mem.replaceScalar(u8, listing.items[start..], 0, ' ');
        try listing.append(gpa, 0);
    }
    const owned = try listing.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return initListing(gpa, io, .{ .locations = locations }, owned);
}

/// Takes over `search` if it succeeds. The results come later.
pub fn initSearch(gpa: Allocator, io: Io, search: Search) !Picker {
    return initListing(gpa, io, .{ .grep = search }, &.{});
}

pub fn clearResults(p: *Picker) void {
    const g = &p.source.grep;
    p.items.clearRetainingCapacity();
    p.matches.clearRetainingCapacity();
    p.selected = 0;
    p.scroll = 0;
    p.preview_item = null;
    g.list = .empty;
    g.truncated = false;
    g.stale = false;
    _ = g.results.reset(.retain_capacity);
}

/// Shows up after `refresh`.
pub fn addResult(p: *Picker, result: Result) !void {
    const g = &p.source.grep;
    const arena = g.results.allocator();
    const text = mem.trim(u8, result.text, " \t\r");
    const label = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{
        result.path, result.line + 1, result.offset + 1, text[0..@min(text.len, max_result_text)],
    });
    try g.list.append(arena, .{
        .path = try std.fs.path.resolve(arena, &.{ g.dir, result.path }),
        .line = result.line,
        .offset = result.offset,
    });
    try p.items.append(p.gpa, label);
}

/// Match new results, and keep the selection.
pub fn refresh(p: *Picker) !void {
    const old = if (p.selected > 0) p.selectedItem() else null;
    const scroll = p.scroll;
    try p.update();
    const item = old orelse return;
    for (p.matches.items, 0..) |match, i| if (match.item == item) {
        p.selected = i;
        p.scroll = scroll;
        return;
    };
}

/// `listing` holds the items, each ending in NUL. On success the picker owns
/// `source` and `listing`.
fn initListing(gpa: Allocator, io: Io, source: Source, listing: []u8) !Picker {
    var p: Picker = .{ .gpa = gpa, .io = io, .source = source, .listing = listing };
    errdefer {
        p.items.deinit(gpa);
        p.matches.deinit(gpa);
    }
    var it = mem.tokenizeScalar(u8, listing, 0);
    while (it.next()) |item| try p.items.append(gpa, item);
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
    p.source.deinit(gpa);
    gpa.free(p.listing);
    p.items.deinit(gpa);
    p.query.deinit(gpa);
    p.matches.deinit(gpa);
    p.scratch.deinit(gpa);
    p.preview_text.deinit(gpa);
}

/// Index of the selected item.
pub fn selectedItem(p: *const Picker) ?usize {
    if (p.matches.items.len == 0) return null;
    return p.matches.items[p.selected].item;
}

const Query = struct { kind: []const u8 = "", pattern: []const u8 };

/// ":function: abc" limits "abc" to functions when finding symbols, and
/// ":error: abc" to errors when finding problems.
fn splitQuery(p: *const Picker) Query {
    const query = p.query.items;
    if (p.source == .grep and p.source.grep.live) return .{ .pattern = "" };
    if ((p.source == .symbols or p.source == .problems) and query.len > 2 and query[0] == ':') {
        if (mem.findAnyPos(u8, query, 2, ": ")) |end|
            return .{ .kind = query[1..end], .pattern = mem.trimStart(u8, query[end + 1 ..], " ") };
    }
    return .{ .pattern = query };
}

/// Splits the item of a symbol into its name and kind.
pub fn splitSymbol(item: []const u8) struct { []const u8, []const u8 } {
    return mem.cutScalarLast(u8, item, ' ').?;
}

/// What the kind in the query is compared with.
fn itemKind(p: *const Picker, index: usize) []const u8 {
    return switch (p.source) {
        .symbols => splitSymbol(p.items.items[index])[1],
        .problems => |s| @tagName(s.list[index].severity),
        .files, .locations, .grep => "",
    };
}

/// Match and rank all items against the query.
fn update(p: *Picker) !void {
    p.matches.clearRetainingCapacity();
    p.selected = 0;
    p.scroll = 0;
    const query = p.splitQuery();
    for (p.items.items, 0..) |item, i| {
        if (query.kind.len > 0 and
            std.ascii.findIgnoreCase(p.itemKind(i), query.kind) == null) continue;
        if (!fzy.hasMatch(query.pattern, item)) continue;
        const score = try fzy.score(p.gpa, &p.scratch, query.pattern, item, null);
        try p.matches.append(p.gpa, .{ .item = i, .score = score });
    }
    // Without a pattern everything scores the same, and the order is kept.
    if (query.pattern.len > 0) mem.sort(Match, p.matches.items, p.*, better);
}

fn better(p: Picker, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return p.items.items[a.item].len < p.items.items[b.item].len;
}

/// The list is drawn with the best match at the bottom, so up means worse.
/// Wraps around at both ends.
fn move(p: *Picker, up: bool) void {
    const len = p.matches.items.len;
    if (len == 0) return;
    p.selected = if (up) (p.selected + 1) % len else (p.selected + len - 1) % len;
}

pub fn feed(p: *Picker, k: Key) !Action {
    if (p.source == .grep) p.source.grep.accept_first = false;
    const second_g = p.pending_g and k == 'g';
    p.pending_g = false;
    switch (k) {
        input.enter => if (p.source == .grep and p.source.grep.stale) {
            // What is selected now is not what was asked for.
            p.source.grep.accept_first = true;
        } else return if (p.matches.items.len > 0) .accept else .open,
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
    if (p.source == .grep and p.source.grep.live) {
        p.source.grep.wanted = true;
        p.source.grep.stale = true;
    }
    try p.update();
}

/// Offsets in `item` that the query matched, for highlighting.
pub fn positions(p: *Picker, item: []const u8, buf: []usize) ![]const usize {
    // A live search can be a regex, but like Telescope we do not care.
    const is_live = p.source == .grep and p.source.grep.live;
    const pattern = if (is_live) p.query.items else p.splitQuery().pattern;
    if (pattern.len > buf.len or !fzy.hasMatch(pattern, item)) return &.{};
    const out = buf[0..pattern.len];
    _ = try fzy.score(p.gpa, &p.scratch, pattern, item, out);
    return out;
}

pub const Preview = struct {
    text: []const u8,
    /// Line of `text` to point out.
    line: ?usize = null,
    language: syntax.Language,
};

/// The start of the selected file, or the text around the selected symbol.
pub fn preview(p: *Picker) !Preview {
    const item = p.selectedItem();
    const changed = item != p.preview_item;
    p.preview_item = item;
    var result: Preview = .{ .text = "", .language = .zig };
    if (item) |i| switch (p.source) {
        .files => {
            if (changed) try p.loadFile(p.source.files, p.items.items[i], max_preview);
            result.text = p.preview_text.items;
            result.language = .of(p.items.items[i]);
            if (changed) p.preview_top = 0;
        },
        .symbols => |s| {
            const line = mem.countScalar(u8, s.text[0..s.offsets[i]], '\n');
            result.text = s.text;
            result.line = line;
            if (changed) p.preview_top = line -| p.preview_height / 2;
        },
        .problems => |s| {
            result.text = s.text;
            result.line = s.list[i].line;
            result.language = s.language;
            if (changed) p.preview_top = s.list[i].line -| p.preview_height / 2;
        },
        .locations => |l| try p.previewLocation(&result, l.list[i], l.current_path, l.current_text, changed),
        .grep => |g| try p.previewLocation(&result, g.list.items[i], g.current_path, g.current_text, changed),
    };
    p.preview_top = @min(p.preview_top, mem.countScalar(u8, result.text, '\n'));
    return result;
}

fn previewLocation(
    p: *Picker,
    result: *Preview,
    location: Location,
    current_path: []const u8,
    current_text: []const u8,
    changed: bool,
) !void {
    result.text = if (mem.eql(u8, location.path, current_path)) current_text else text: {
        if (changed) try p.loadFile("/", location.path, max_location_preview);
        break :text p.preview_text.items;
    };
    result.line = location.line;
    result.language = .of(location.path);
    if (changed) p.preview_top = location.line -| p.preview_height / 2;
}

/// Load `preview_text`, with a message instead if that fails.
fn loadFile(p: *Picker, dir: []const u8, file: []const u8, limit: usize) !void {
    p.readFile(dir, file, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            p.preview_text.clearRetainingCapacity();
            try p.preview_text.print(p.gpa, "Cannot preview: {t}", .{err});
        },
    };
}

fn readFile(p: *Picker, dir: []const u8, file: []const u8, limit: usize) !void {
    const path = try std.fs.path.resolve(p.gpa, &.{ dir, file });
    defer p.gpa.free(path);
    const cwd = Io.Dir.cwd();
    // Check first: opening a pipe would block, and submodules are directories.
    const stat = try cwd.statFile(p.io, path, .{});
    if (stat.kind != .file) return error.NotARegularFile;
    const f = try cwd.openFile(p.io, path, .{});
    defer f.close(p.io);
    try p.preview_text.resize(p.gpa, @intCast(@min(stat.size, limit)));
    const n = try f.readPositionalAll(p.io, p.preview_text.items, 0);
    p.preview_text.shrinkRetainingCapacity(n);
    if (mem.findScalar(u8, p.preview_text.items, 0) != null) return error.BinaryFile;
}

/// A picker over fixed names, for tests.
pub fn initTest(names: []const u8) !Picker {
    const gpa = std.testing.allocator;
    const root = try gpa.dupe(u8, "/nonexistent");
    errdefer gpa.free(root);
    const listing = try gpa.dupe(u8, names);
    errdefer gpa.free(listing);
    return initListing(gpa, std.testing.io, .{ .files = root }, listing);
}

fn expectSelected(expected: []const u8, p: *const Picker) !void {
    try std.testing.expectEqualStrings(expected, p.items.items[p.selectedItem().?]);
}

test "locations" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const list = try arena.allocator().dupe(Location, &.{
        .{ .path = "/x/a", .line = 1, .offset = 0 },
        .{ .path = "/nonexistent/b", .line = 7, .offset = 2 },
    });
    var p: Picker = try .initLocations(gpa, std.testing.io, .{
        .arena = arena,
        .title = "T",
        .list = list,
        .current_path = "/x/a",
        .current_text = "one\ntwo",
    }, &.{ "a:2:1: two", "b:8:3: \x00 x" });
    defer p.deinit();
    try std.testing.expectEqual(2, p.matches.items.len);
    try std.testing.expectEqualStrings("one\ntwo", (try p.preview()).text);
    try std.testing.expectEqual(1, (try p.preview()).line);
    _ = try p.feed(input.up);
    try std.testing.expect(mem.startsWith(u8, (try p.preview()).text, "Cannot preview"));
    for (":x") |k| _ = try p.feed(k); // not a filter for kinds
    try expectSelected("b:8:3:   x", &p);
}

test "problems" {
    const text = "one\ntwo three\n";
    var p: Picker = try .initProblems(std.testing.allocator, std.testing.io, text, .none, &.{
        .{ .start = 0, .end = 3, .severity = .warning, .message = "unused" },
        .{ .start = 4, .end = 4, .severity = .hint, .message = "\n" },
        .{ .start = 8, .end = 9, .severity = .@"error", .message = "bad\nthing\x00" },
        .{ .start = 14, .end = 14, .severity = .@"error", .message = "end" },
    });
    defer p.deinit();
    // The most severe come first, then in order of position.
    try std.testing.expectEqual(4, p.matches.items.len);
    try expectSelected("bad thing ", &p);
    try std.testing.expectEqual(1, p.source.problems.list[0].line);
    try std.testing.expectEqual(4, p.source.problems.list[0].column);
    try std.testing.expectEqual(2, p.source.problems.list[1].line);
    try std.testing.expectEqualStrings("(no message)", p.items.items[3]);
    try std.testing.expectEqual(1, (try p.preview()).line);
    for (":warn: ") |k| _ = try p.feed(k);
    try std.testing.expectEqual(1, p.matches.items.len);
    try expectSelected("unused", &p);
}

test "symbols" {
    const text = "const Foo = struct {\n    food: u8,\n};\nfn foo() void {}\n";
    var p: Picker = try .initSymbols(std.testing.allocator, std.testing.io, text);
    defer p.deinit();
    try expectSelected("Foo Constant", &p);
    for ("foo") |k| _ = try p.feed(k);
    try std.testing.expectEqual(3, p.matches.items.len);
    _ = try p.feed(ctrl('w'));
    for (":func: f") |k| _ = try p.feed(k);
    try std.testing.expectEqual(1, p.matches.items.len);
    try expectSelected("foo Function", &p);
    try std.testing.expectEqual(3, (try p.preview()).line);
    try std.testing.expectError(error.NoSymbols, initSymbols(std.testing.allocator, std.testing.io, "// hi"));
}

test "filter, move and accept" {
    var p = try initTest("README.md\x00src/domain.zig\x00src/main.zig\x00a/main.zig\x00");
    defer p.deinit();
    try expectSelected("README.md", &p);
    _ = try p.feed(input.down); // wraps to the worst match
    try expectSelected("a/main.zig", &p);

    for ("main") |k| _ = try p.feed(k);
    try std.testing.expectEqual(3, p.matches.items.len);
    try expectSelected("a/main.zig", &p);
    _ = try p.feed(input.up);
    try expectSelected("src/main.zig", &p);
    try std.testing.expectEqual(.accept, try p.feed(input.enter));

    for ("zzz") |k| _ = try p.feed(k);
    try std.testing.expectEqual(null, p.selectedItem());
    try std.testing.expectEqual(.open, try p.feed(input.enter));
    _ = try p.feed(ctrl('w'));
    try std.testing.expectEqual(4, p.matches.items.len);

    try std.testing.expectEqual(.open, try p.feed(input.esc));
    for ("gg") |k| _ = try p.feed(k);
    try expectSelected("a/main.zig", &p);
    try std.testing.expectEqual(.close, try p.feed(input.esc));
}
