//! The editor state: text, cursor, modes, undo history and key handling.
//! Knows nothing about the terminal, so it can be tested by feeding it keys.
const Editor = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const display = @import("display.zig");
const format = @import("format.zig");
const input = @import("input.zig");
const Completion = @import("Completion.zig");
const Diagnostics = @import("Diagnostics.zig");
const Picker = @import("Picker.zig");
const syntax = @import("syntax.zig");
const Key = input.Key;
const ctrl = input.ctrl;

const max_count = 99_999;

gpa: Allocator,
io: Io,

/// The whole file, with '\n' between lines and no newline after the last one.
text: std.ArrayList(u8) = .empty,
/// Byte offset into `text`, always at the start of a character.
cursor: usize = 0,
/// Column that j and k try to stay in.
goal_col: usize = 0,
keep_goal: bool = false,

path: ?[]u8 = null,
/// Whether to write a newline after the last line.
final_newline: bool = true,
/// The file was loaded with no bytes at all, as opposed to one empty line.
loaded_empty: bool = true,

mode: Mode = .normal,
/// The line was just started, and holds nothing but automatic indentation.
only_indent: bool = false,
/// Between paste_start and paste_end, when keys collect in `paste`.
pasting: bool = false,
paste: std.ArrayList(u8) = .empty,
message: std.ArrayList(u8) = .empty,
quit: bool = false,

/// Scroll position (line and column), and text height; managed by display.zig.
top: usize = 0,
left: usize = 0,
height: usize = 22,

/// Goes up with every change to the text, so that others can tell.
edit_count: usize = 0,

/// The completion menu, if open. Only in insert mode.
completion: ?Completion = null,
/// Tells Lsp.zig to ask for completions at the cursor.
completion_wanted: bool = false,
/// Start of the word that completions were asked for, until they arrive.
completion_word: ?usize = null,
/// Characters that open the menu; set by Lsp.zig.
completion_triggers: []const u8 = "",

/// Errors and warnings to show; set by Lsp.zig.
diagnostics: ?Diagnostics = null,
/// Newer ones that arrived in insert mode. They are held back until it ends,
/// because half-typed code is full of errors.
new_diagnostics: ?Diagnostics = null,
/// Goes up whenever the file is saved.
save_count: usize = 0,

/// Tells Lsp.zig to look something up about the name at the cursor.
lookup_wanted: ?Lookup = null,

/// Places that were jumped away from, for Ctrl-O and Ctrl-I.
jumps: std.ArrayList(Jump) = .empty,
/// Which of `jumps` we are at; the end of the list if not on the way back.
jump_index: usize = 0,

/// Files that were opened, in that order, with the cursor position they were
/// left at. The current one is only added when it is left, or when needed.
buffers: std.ArrayList(Picker.Location) = .empty,
/// Which of `buffers` was open before the current one.
alternate: ?usize = null,

/// Command line: `prompt` is ':' or '/'.
prompt: u8 = ':',
cmd: std.ArrayList(u8) = .empty,
search: std.ArrayList(u8) = .empty,
/// Whether `search` only matches whole words (set by `*`).
search_word: bool = false,

/// Set exactly while the mode is `.picker`.
picker: ?Picker = null,

/// Partially typed normal mode command: [op_count] op [count] prefix.
op: Key = 0,
op_count: usize = 0,
count: usize = 0,
prefix: Key = 0,

register: std.ArrayList(u8) = .empty,
register_linewise: bool = false,
/// Goes up whenever something is copied, so that others can tell.
copy_count: usize = 0,

undo_stack: std.ArrayList(Group) = .empty,
redo_stack: std.ArrayList(Group) = .empty,
/// Whether new edits join the last undo group.
group_open: bool = false,
next_id: usize = 1,
saved_id: usize = 0,

/// Keys of the current command, and of the last one that changed the text.
recording: std.ArrayList(Key) = .empty,
last_change: std.ArrayList(Key) = .empty,
recording_id: usize = 0,
repeatable: bool = true,
replaying: bool = false,

pub const Lookup = enum { definition, references, implementation };

pub const Mode = enum { normal, insert, command, picker };

const Jump = struct {
    /// Null for text without a file name.
    path: ?[]u8,
    line: usize,
    /// In bytes from the start of the line.
    offset: usize,
};

const Edit = struct {
    pos: usize,
    removed: []u8,
    inserted: std.ArrayList(u8),
};

/// Edits that are undone together.
const Group = struct {
    id: usize,
    cursor: usize,
    edits: std.ArrayList(Edit) = .empty,

    fn deinit(group: *Group, gpa: Allocator) void {
        for (group.edits.items) |*e| {
            gpa.free(e.removed);
            e.inserted.deinit(gpa);
        }
        group.edits.deinit(gpa);
    }
};

pub fn init(gpa: Allocator, io: Io) Editor {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(ed: *Editor) void {
    const gpa = ed.gpa;
    clearGroups(&ed.undo_stack, gpa);
    clearGroups(&ed.redo_stack, gpa);
    ed.undo_stack.deinit(gpa);
    ed.redo_stack.deinit(gpa);
    ed.text.deinit(gpa);
    ed.message.deinit(gpa);
    ed.cmd.deinit(gpa);
    ed.search.deinit(gpa);
    ed.paste.deinit(gpa);
    ed.register.deinit(gpa);
    ed.recording.deinit(gpa);
    ed.last_change.deinit(gpa);
    if (ed.path) |p| gpa.free(p);
    if (ed.picker) |*p| p.deinit();
    ed.closeCompletion();
    ed.clearDiagnostics();
    for (ed.jumps.items) |jump| if (jump.path) |p| gpa.free(p);
    ed.jumps.deinit(gpa);
    for (ed.buffers.items) |buffer| gpa.free(buffer.path);
    ed.buffers.deinit(gpa);
}

fn clearGroups(stack: *std.ArrayList(Group), gpa: Allocator) void {
    for (stack.items) |*g| g.deinit(gpa);
    stack.clearRetainingCapacity();
}

pub fn say(ed: *Editor, comptime fmt: []const u8, args: anytype) !void {
    ed.message.clearRetainingCapacity();
    try ed.message.print(ed.gpa, fmt, args);
}

// ---------------------------------------------------------------- files

/// Replace the current file with the one at `path`, dropping its undo
/// history. A missing file is fine. On error nothing changes.
pub fn open(ed: *Editor, path: []const u8) !void {
    const gpa = ed.gpa;
    const bytes = try ed.load(path);
    errdefer if (bytes) |b| gpa.free(b);
    if (try ed.rememberBuffer()) |i| ed.alternate = i;
    const new_path = try gpa.dupe(u8, path);

    if (ed.path) |old| gpa.free(old);
    ed.path = new_path;
    ed.text.deinit(gpa);
    ed.text = if (bytes) |b| .fromOwnedSlice(b) else .empty;
    const len = ed.text.items.len;
    ed.edit_count += 1;
    ed.closeCompletion();
    ed.clearDiagnostics();
    ed.loaded_empty = len == 0;
    ed.final_newline = len == 0 or ed.text.items[len - 1] == '\n';
    if (len > 0 and ed.final_newline) ed.text.shrinkRetainingCapacity(len - 1);

    clearGroups(&ed.undo_stack, gpa);
    clearGroups(&ed.redo_stack, gpa);
    ed.group_open = false;
    ed.saved_id = ed.stateId();
    ed.cursor = 0;
    ed.goal_col = 0;
    ed.top = 0;
    ed.left = 0;

    if (bytes == null) return ed.say("\"{s}\" [New]", .{path});
    try ed.say("\"{s}\" {d} lines", .{ path, ed.lineCount() });
}

/// Null if the file does not exist.
fn load(ed: *Editor, path: []const u8) !?[]u8 {
    const cwd = Io.Dir.cwd();
    const stat = cwd.statFile(ed.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.NotARegularFile;
    return try cwd.readFileAlloc(ed.io, path, ed.gpa, .unlimited);
}

/// <Space>f: pick one of the files tracked by git.
fn pickFile(ed: *Editor) !void {
    ed.picker = Picker.initFiles(ed.gpa, ed.io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAGitDirectory => return ed.say("Not in a git directory", .{}),
        else => return ed.say("Cannot run git: {t}", .{err}),
    };
    ed.mode = .picker;
}

/// <Space>s: pick one of the declarations in the text.
fn pickSymbol(ed: *Editor) !void {
    if (!mem.endsWith(u8, ed.path orelse "", ".zig"))
        return ed.say("Symbols are only available for Zig files", .{});
    ed.picker = Picker.initSymbols(ed.gpa, ed.io, ed.text.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSymbols => return ed.say("No symbols", .{}),
    };
    ed.mode = .picker;
}

/// <Space>d: pick one of the errors and warnings in the text.
fn pickProblem(ed: *Editor) !void {
    const items = if (ed.diagnostics) |d| d.items else &.{};
    if (items.len == 0) return ed.say("No diagnostics found", .{});
    const language: syntax.Language = .of(ed.path orelse "");
    ed.picker = try .initProblems(ed.gpa, ed.io, ed.text.items, language, items);
    ed.mode = .picker;
}

/// Put the current file and position in `buffers`. Returns its index, or null
/// for text without a file name.
fn rememberBuffer(ed: *Editor) !?usize {
    const path = ed.path orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(ed.io, &buf) catch return null;
    const full = try std.fs.path.resolve(ed.gpa, &.{ buf[0..n], path });
    const start = ed.lineStart(ed.cursor);
    var buffer: Picker.Location = .{
        .path = full,
        .line = mem.countScalar(u8, ed.text.items[0..start], '\n'),
        .offset = ed.cursor - start,
    };
    for (ed.buffers.items, 0..) |*old, i| if (mem.eql(u8, old.path, full)) {
        ed.gpa.free(full);
        buffer.path = old.path;
        old.* = buffer;
        return i;
    };
    errdefer ed.gpa.free(full);
    try ed.buffers.append(ed.gpa, buffer);
    return ed.buffers.items.len - 1;
}

/// <Space>b: pick one of the files that were opened.
fn pickBuffer(ed: *Editor) !void {
    const current = try ed.rememberBuffer();
    const count = ed.buffers.items.len;
    if (count == 0) return ed.say("No buffers found", .{});
    var arena: std.heap.ArenaAllocator = .init(ed.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // `buffers` changes when the picked file opens.
    const list = try a.dupe(Picker.Location, ed.buffers.items);
    const labels = try a.alloc([]const u8, count);
    for (list, labels, 0..) |*buffer, *label, i| {
        buffer.path = try a.dupe(u8, buffer.path);
        const is_current = i == current;
        label.* = try std.fmt.allocPrint(a, "{d: >[5]} {c}{c} {s}:{d}", .{
            i + 1,
            @as(u8, if (is_current) '%' else if (i == ed.alternate) '#' else ' '),
            @as(u8, if (is_current and ed.modified()) '+' else ' '),
            ed.relativePath(buffer.path),
            buffer.line + 1,
            std.fmt.count("{d}", .{count}),
        });
    }
    try ed.pickLocation(.{
        .arena = arena,
        .title = "Buffers",
        .list = list,
        .current_path = if (current) |i| list[i].path else "",
        .current_text = ed.text.items,
    }, labels);
}

/// Ctrl-G: pick one of the lines with the word at the cursor.
fn pickWord(ed: *Editor) !void {
    const word = ed.wordAtCursor() orelse return ed.say("No word under the cursor", .{});
    try ed.pickSearch(word);
}

/// The word at the cursor, or else the next one in the line, or else whatever
/// is not blank there.
fn wordAtCursor(ed: *const Editor) ?[]const u8 {
    const text = ed.text.items;
    const line_end = ed.lineEnd(ed.cursor);
    var start = ed.cursor;
    while (start < line_end and !isWordChar(text[start])) start += 1;
    if (start < line_end) {
        var end = start;
        while (end < line_end and isWordChar(text[end])) end += 1;
        return text[ed.wordStart(start)..end];
    }
    const rest = mem.trimStart(u8, text[ed.cursor..line_end], " \t");
    if (rest.len == 0) return null;
    return rest[0 .. mem.findAny(u8, rest, " \t") orelse rest.len];
}

/// Lines with `word`, or with whatever the user types if that is null.
fn pickSearch(ed: *Editor, word: ?[]const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(ed.io, &buf) catch |err|
        return ed.say("Cannot search here: {t}", .{err});
    var strings: std.heap.ArenaAllocator = .init(ed.gpa);
    errdefer strings.deinit();
    const a = strings.allocator();
    const dir = try a.dupe(u8, buf[0..n]);
    const search: Picker.Search = .{
        .live = word == null,
        .word = try a.dupe(u8, word orelse ""),
        .title = if (word) |w| try std.fmt.allocPrint(a, "Find Word ({s})", .{w}) else "Live Grep",
        .dir = dir,
        .current_path = if (ed.path) |path| try std.fs.path.resolve(a, &.{ dir, path }) else "",
        .current_text = ed.text.items,
        .strings = strings,
        .results = .init(ed.gpa),
    };
    ed.picker = try .initSearch(ed.gpa, ed.io, search);
    ed.mode = .picker;
}

pub fn closePicker(ed: *Editor) void {
    ed.picker.?.deinit();
    ed.picker = null;
    ed.mode = .normal;
}

fn pickerKey(ed: *Editor, k: Key) !void {
    const picker = &ed.picker.?;
    const result = try picker.feed(k);
    if (result == .open) return;
    defer ed.closePicker();
    if (result != .accept) return;
    const item = picker.selectedItem().?;
    switch (picker.source) {
        .files => |root| {
            const full = try std.fs.path.join(ed.gpa, &.{ root, picker.items.items[item] });
            defer ed.gpa.free(full);
            _ = try ed.jumpToFile(full);
        },
        .locations => |l| try ed.goTo(l.list[item]),
        .grep => |g| try ed.goTo(g.list.items[item]),
        .symbols => |s| {
            try ed.pushJump();
            ed.placeCursor(s.offsets[item]);
        },
        .problems => |s| {
            try ed.pushJump();
            ed.placeCursor(s.list[item].offset);
        },
    }
}

/// Let the user pick one of several places. Takes over `locations` if it
/// succeeds.
pub fn pickLocation(ed: *Editor, locations: Picker.Locations, labels: []const []const u8) !void {
    ed.picker = try .initLocations(ed.gpa, ed.io, locations, labels);
    ed.mode = .picker;
}

/// Jump to a place, in this file or another.
pub fn goTo(ed: *Editor, location: Picker.Location) !void {
    if (!try ed.jumpToFile(location.path)) return;
    ed.placeCursor(ed.jumpOffset(.{ .path = null, .line = location.line, .offset = location.offset }));
}

/// Switch to the file with this absolute path, if it is not the current one,
/// and remember where we were. Returns false, with a message, if that fails.
pub fn jumpToFile(ed: *Editor, full: []const u8) !bool {
    if (ed.isCurrentFile(full)) {
        try ed.pushJump();
        return true;
    }
    if (!try ed.mayLeave()) return false;
    try ed.pushJump();
    return ed.tryOpen(ed.relativePath(full));
}

/// The part of an absolute path below the working directory, if it is there.
pub fn relativePath(ed: *const Editor, full: []const u8) []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(ed.io, &buf) catch return full;
    const rest = mem.cutPrefix(u8, full, buf[0..n]) orelse return full;
    return if (rest.len > 1 and rest[0] == '/') rest[1..] else full;
}

fn mayLeave(ed: *Editor) !bool {
    if (ed.modified()) try ed.say("Unsaved changes (:w first)", .{});
    return !ed.modified();
}

fn tryOpen(ed: *Editor, path: []const u8) !bool {
    ed.open(path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ed.say("Cannot open \"{s}\": {t}", .{ path, err });
            return false;
        },
    };
    return true;
}

/// Move the cursor, and center its line unless that was in view already.
pub fn placeCursor(ed: *Editor, pos: usize) void {
    ed.cursor = pos;
    ed.clampCursor();
    const line = mem.countScalar(u8, ed.text.items[0..ed.cursor], '\n');
    if (line < ed.top or line >= ed.top + ed.height) ed.top = line -| ed.height / 2;
    ed.goal_col = ed.column(ed.cursor);
}

/// Start of a line, counting from 0. The last line if there are fewer.
pub fn lineOffset(ed: *const Editor, line: usize) usize {
    return ed.linesAway(0, line, .down) orelse 0;
}

// ---------------------------------------------------------------- jumps

fn addJump(ed: *Editor) !void {
    const start = ed.lineStart(ed.cursor);
    const path = if (ed.path) |p| try ed.gpa.dupe(u8, p) else null;
    errdefer if (path) |p| ed.gpa.free(p);
    try ed.jumps.append(ed.gpa, .{
        .path = path,
        .line = mem.countScalar(u8, ed.text.items[0..start], '\n'),
        .offset = ed.cursor - start,
    });
}

/// Remember the current place before jumping away from it.
fn pushJump(ed: *Editor) !void {
    while (ed.jumps.items.len > ed.jump_index) {
        if (ed.jumps.pop().?.path) |p| ed.gpa.free(p);
    }
    if (ed.jumps.items.len >= 100) {
        if (ed.jumps.orderedRemove(0).path) |p| ed.gpa.free(p);
    }
    try ed.addJump();
    ed.jump_index = ed.jumps.items.len;
}

fn samePath(a: ?[]const u8, b: ?[]const u8) bool {
    return mem.eql(u8, a orelse "", b orelse "");
}

/// Go to the closest older or newer place that is not where we are.
fn travel(ed: *Editor, older: bool) !void {
    if (older and ed.jump_index == ed.jumps.items.len) {
        // So that we can come back here.
        try ed.addJump();
    }
    var i = ed.jump_index;
    while (if (older) i > 0 else i + 1 < ed.jumps.items.len) {
        i = if (older) i - 1 else i + 1;
        const jump = ed.jumps.items[i];
        const same_file = samePath(jump.path, ed.path);
        if (same_file) {
            const target = ed.jumpOffset(jump);
            if (target == ed.cursor) continue;
            ed.placeCursor(target);
        } else {
            const path = jump.path orelse continue;
            if (!try ed.mayLeave() or !try ed.tryOpen(path)) return;
            ed.placeCursor(ed.jumpOffset(jump));
        }
        ed.jump_index = i;
        return;
    }
    try ed.say("No {s} place to go to", .{if (older) "older" else "newer"});
}

/// The text may have changed since, so this can be off, but always valid.
fn jumpOffset(ed: *const Editor, jump: Jump) usize {
    const start = ed.lineOffset(jump.line);
    const end = @min(start + jump.offset, ed.lineEnd(start));
    var pos = start;
    while (ed.next(pos) <= end and pos < end) pos = ed.next(pos);
    // As in normal mode, not past the last character.
    return if (pos > start and pos == ed.lineEnd(start)) ed.prev(pos) else pos;
}

fn isCurrentFile(ed: *Editor, path: []const u8) bool {
    const cwd = Io.Dir.cwd();
    var a: [std.fs.max_path_bytes]u8 = undefined;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const current = ed.path orelse return false;
    const a_len = cwd.realPathFile(ed.io, current, &a) catch return false;
    const b_len = cwd.realPathFile(ed.io, path, &b) catch return false;
    return mem.eql(u8, a[0..a_len], b[0..b_len]);
}

fn lineCount(ed: *Editor) usize {
    if (ed.text.items.len == 0 and ed.loaded_empty) return 0;
    return mem.countScalar(u8, ed.text.items, '\n') + 1;
}

/// Write to a temporary file and rename it into place, so a crash or a full
/// disk never leaves a half-written file behind.
fn writeTo(ed: *Editor, path: []const u8, force: bool) !void {
    const cwd = Io.Dir.cwd();
    const io = ed.io;

    // Follow symlinks, so that the link's target is replaced and not the link.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_path = if (cwd.realPathFile(io, path, &buf)) |n| buf[0..n] else |err| switch (err) {
        error.FileNotFound => path,
        else => return err,
    };
    const old: ?Io.File.Stat = cwd.statFile(io, real_path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (old) |stat| {
        if (stat.kind != .file) return error.NotARegularFile;
        // Renaming would happily replace a read-only file.
        if (!force) try cwd.access(io, real_path, .{ .write = true });
    }

    var atomic = try cwd.createFileAtomic(io, real_path, .{ .replace = true });
    defer atomic.deinit(io);
    if (old) |stat| try atomic.file.setPermissions(io, stat.permissions);
    try atomic.file.writeStreamingAll(io, ed.text.items);
    if (ed.final_newline and !(ed.text.items.len == 0 and ed.loaded_empty))
        try atomic.file.writeStreamingAll(io, "\n");
    try atomic.file.sync(io);
    try atomic.replace(io);
}

/// The :w command. Returns whether the file was written.
fn save(ed: *Editor, arg: []const u8, force: bool) !bool {
    const is_current = arg.len == 0 or (ed.path != null and mem.eql(u8, arg, ed.path.?));
    const path = if (is_current) ed.path orelse {
        try ed.say("No file name", .{});
        return false;
    } else arg;

    if (!is_current and !force) {
        if (Io.Dir.cwd().access(ed.io, path, .{})) {
            try ed.say("\"{s}\" exists (add ! to overwrite)", .{path});
            return false;
        } else |err| if (err != error.FileNotFound) {
            try ed.say("Cannot write \"{s}\": {t}", .{ path, err });
            return false;
        }
    }
    // A copy under another name is written as it is.
    const problem = if (is_current or ed.path == null) try ed.formatText(path) else null;
    defer if (problem) |p| ed.gpa.free(p);
    ed.writeTo(path, force) catch |err| {
        try ed.say("Cannot write \"{s}\": {t}", .{ path, err });
        return false;
    };
    try ed.say("\"{s}\" {d} lines written", .{ path, ed.lineCount() });
    if (problem) |p| try ed.message.print(ed.gpa, ", not formatted: {s}", .{p});

    if (ed.path == null) ed.path = try ed.gpa.dupe(u8, path);
    if (mem.eql(u8, path, ed.path.?)) {
        ed.saved_id = ed.stateId();
        ed.save_count += 1;
    }
    return true;
}

/// Format the text, as one change that can be undone. If that is not possible,
/// leaves it alone and returns why, owned by the caller.
fn formatText(ed: *Editor, path: []const u8) !?[]u8 {
    const gpa = ed.gpa;
    const old = ed.text.items;
    const result = try format.run(gpa, ed.io, path, old) orelse return null;
    const formatted = switch (result) {
        .problem => |problem| return problem,
        .text => |text| text,
    };
    defer gpa.free(formatted);
    ed.final_newline = mem.endsWith(u8, formatted, "\n");
    const new = formatted[0 .. formatted.len - @intFromBool(ed.final_newline)];
    if (mem.eql(u8, old, new)) return null;

    const cursor = format.mapOffset(old, new, ed.cursor);
    // Replace only what is different.
    const start = mem.findDiff(u8, old, new).?;
    var same: usize = 0;
    while (same < @min(old.len, new.len) - start and
        old[old.len - 1 - same] == new[new.len - 1 - same]) same += 1;
    ed.group_open = false;
    ed.repeatable = false;
    try ed.replace(start, old.len - same - start, new[start .. new.len - same]);
    ed.group_open = false;
    ed.cursor = cursor;
    ed.clampCursor();
    return null;
}

// ---------------------------------------------------------------- edits and undo

/// Change the text without recording it for undo.
fn splice(ed: *Editor, pos: usize, len: usize, bytes: []const u8) !void {
    try ed.text.replaceRange(ed.gpa, pos, len, bytes);
    ed.edit_count += 1;
    if (ed.diagnostics) |*d| d.shift(pos, len, bytes.len);
    if (ed.new_diagnostics) |*d| d.shift(pos, len, bytes.len);
}

/// Identifies the current text: equal ids mean equal text.
fn stateId(ed: *const Editor) usize {
    const last = ed.undo_stack.last() orelse return 0;
    return last.id;
}

pub fn modified(ed: *const Editor) bool {
    return ed.stateId() != ed.saved_id;
}

/// Every change to the text goes through here. `bytes` must not point into
/// `text`.
fn replace(ed: *Editor, pos: usize, len: usize, bytes: []const u8) !void {
    if (len == 0 and bytes.len == 0) return;
    const gpa = ed.gpa;
    clearGroups(&ed.redo_stack, gpa);
    if (!ed.group_open) {
        try ed.undo_stack.append(gpa, .{ .id = ed.next_id, .cursor = ed.cursor });
        ed.next_id += 1;
        ed.group_open = true;
    }
    const edits = &ed.undo_stack.items[ed.undo_stack.items.len - 1].edits;

    // Typing extends the previous edit instead of adding one per character.
    const last: ?*Edit = edits.lastPtr();
    if (len == 0 and last != null and last.?.pos + last.?.inserted.items.len == pos) {
        try last.?.inserted.appendSlice(gpa, bytes);
    } else {
        const removed = try gpa.dupe(u8, ed.text.items[pos..][0..len]);
        errdefer gpa.free(removed);
        var inserted: std.ArrayList(u8) = .empty;
        errdefer inserted.deinit(gpa);
        try inserted.appendSlice(gpa, bytes);
        try edits.append(gpa, .{ .pos = pos, .removed = removed, .inserted = inserted });
    }
    try ed.splice(pos, len, bytes);
}

fn undo(ed: *Editor) !void {
    try ed.redo_stack.ensureUnusedCapacity(ed.gpa, 1);
    const group = ed.undo_stack.pop() orelse return ed.say("Already at oldest change", .{});
    var i = group.edits.items.len;
    while (i > 0) {
        i -= 1;
        const e = group.edits.items[i];
        try ed.splice(e.pos, e.inserted.items.len, e.removed);
    }
    ed.cursor = group.cursor;
    ed.redo_stack.appendAssumeCapacity(group);
}

fn redo(ed: *Editor) !void {
    try ed.undo_stack.ensureUnusedCapacity(ed.gpa, 1);
    const group = ed.redo_stack.pop() orelse return ed.say("Already at newest change", .{});
    for (group.edits.items) |e|
        try ed.splice(e.pos, e.removed.len, e.inserted.items);
    ed.cursor = @min(group.edits.items[0].pos, ed.text.items.len);
    ed.undo_stack.appendAssumeCapacity(group);
}

// ---------------------------------------------------------------- text positions

pub fn lineStart(ed: *const Editor, pos: usize) usize {
    const newline = mem.findScalarLast(u8, ed.text.items[0..pos], '\n') orelse return 0;
    return newline + 1;
}

/// Offset of the newline that ends the line, or the end of the text.
pub fn lineEnd(ed: *const Editor, pos: usize) usize {
    return mem.findScalarPos(u8, ed.text.items, pos, '\n') orelse ed.text.items.len;
}

fn firstNonBlank(ed: *const Editor, pos: usize) usize {
    const end = ed.lineEnd(pos);
    var i = ed.lineStart(pos);
    while (i < end and (ed.text.items[i] == ' ' or ed.text.items[i] == '\t')) i += 1;
    return i;
}

/// Start of the character after the one at `pos`.
fn next(ed: *const Editor, pos: usize) usize {
    if (pos >= ed.text.items.len) return ed.text.items.len;
    return pos + display.charAt(ed.text.items[pos..], 0).len;
}

/// Start of the character that ends just before `pos`.
fn prev(ed: *const Editor, pos: usize) usize {
    var i = pos -| 1;
    while (i > 0 and pos - i < 4 and ed.text.items[i] & 0xc0 == 0x80) i -= 1;
    return if (ed.next(i) == pos) i else pos -| 1;
}

/// Screen column of `pos` within its line.
pub fn column(ed: *const Editor, pos: usize) usize {
    return display.textWidth(ed.text.items[ed.lineStart(pos)..pos]);
}

/// The character in the line starting at `start` that covers column `goal`.
fn atColumn(ed: *const Editor, start: usize, goal: usize) usize {
    const end = ed.lineEnd(start);
    var i = start;
    var col: usize = 0;
    while (i < end) {
        const c = display.charAt(ed.text.items[i..end], col);
        if (col + c.width > goal) break;
        i += c.len;
        col += c.width;
    }
    return i;
}

/// Start of the line `n` lines below (or above) `pos`, stopping at the ends
/// of the text. Null if there is no line in that direction.
fn linesAway(ed: *const Editor, pos: usize, n: usize, dir: enum { up, down }) ?usize {
    const from = ed.lineStart(pos);
    var start = from;
    for (0..n) |_| switch (dir) {
        .up => start = if (start == 0) break else ed.lineStart(start - 1),
        .down => {
            const end = ed.lineEnd(start);
            if (end == ed.text.items.len) break;
            start = end + 1;
        },
    };
    return if (start == from) null else start;
}

/// In normal mode the cursor sits on a character, not after the last one.
fn clampCursor(ed: *Editor) void {
    ed.cursor = @min(ed.cursor, ed.text.items.len);
    const start = ed.lineStart(ed.cursor);
    if (ed.cursor > start and ed.cursor == ed.lineEnd(ed.cursor)) ed.cursor = ed.prev(ed.cursor);
}

// ---------------------------------------------------------------- words

const Class = enum { blank, word, punct };

/// `big` selects the W/B/E notion of a word: anything between blanks.
fn class(ed: *const Editor, i: usize, big: bool) Class {
    return switch (ed.text.items[i]) {
        ' ', '\t', '\n', '\r' => .blank,
        'a'...'z', 'A'...'Z', '0'...'9', '_', 0x80...0xff => .word,
        else => if (big) .word else .punct,
    };
}

fn wordForward(ed: *const Editor, pos: usize, big: bool) usize {
    const text = ed.text.items;
    var i = pos;
    if (i < text.len) {
        const c = ed.class(i, big);
        if (c != .blank) while (i < text.len and ed.class(i, big) == c) : (i += 1) {};
    }
    while (i < text.len and ed.class(i, big) == .blank) : (i += 1) {
        // An empty line counts as a word.
        if (text[i] == '\n' and (i + 1 == text.len or text[i + 1] == '\n')) return i + 1;
    }
    return i;
}

fn wordBackward(ed: *const Editor, pos: usize, big: bool) usize {
    const text = ed.text.items;
    var i = pos;
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and ed.class(i, big) == .blank) : (i -= 1) {
        if (text[i] == '\n' and text[i - 1] == '\n') return i;
    }
    const c = ed.class(i, big);
    while (i > 0 and ed.class(i - 1, big) == c) i -= 1;
    return i;
}

/// Last character of the word at `i`.
fn wordEndAt(ed: *const Editor, pos: usize, big: bool) usize {
    const text = ed.text.items;
    var i = pos;
    const c = ed.class(i, big);
    while (i < text.len and ed.class(i, big) == c) i += 1;
    return ed.prev(i);
}

fn wordEnd(ed: *const Editor, pos: usize, big: bool) usize {
    const text = ed.text.items;
    var i = ed.next(pos);
    while (i < text.len and ed.class(i, big) == .blank) i += 1;
    if (i >= text.len) {
        // No more words: go to the last character, or the empty last line.
        const last = if (mem.endsWith(u8, text, "\n")) text.len else ed.prev(text.len);
        return @max(pos, last);
    }
    return ed.wordEndAt(i, big);
}

// ---------------------------------------------------------------- motions

const Motion = struct {
    /// Null if the motion failed, which cancels the command.
    pos: ?usize,
    kind: enum { exclusive, inclusive, linewise } = .exclusive,
};

/// Returns null if `k` is not a motion. `n` is the count, 1 if not `given`.
fn motion(ed: *Editor, k: Key, n: usize, given: bool) !?Motion {
    const text = ed.text.items;
    var pos = ed.cursor;
    switch (k) {
        'h', input.left, input.backspace => {
            const start = ed.lineStart(pos);
            for (0..n) |_| pos = if (pos > start) ed.prev(pos) else break;
            return .{ .pos = pos };
        },
        'l', ' ', input.right => {
            const end = ed.lineEnd(pos);
            for (0..n) |_| pos = if (pos < end) ed.next(pos) else break;
            return .{ .pos = pos };
        },
        'j', 'k', input.down, input.up => {
            ed.keep_goal = true;
            const down = k == 'j' or k == input.down;
            const start = ed.linesAway(pos, n, if (down) .down else .up) orelse
                return .{ .pos = null };
            return .{ .pos = ed.atColumn(start, ed.goal_col), .kind = .linewise };
        },
        '0', input.home => return .{ .pos = ed.lineStart(pos) },
        '^' => return .{ .pos = ed.firstNonBlank(pos) },
        '$', input.end => {
            ed.keep_goal = true;
            ed.goal_col = std.math.maxInt(usize);
            if (n > 1) pos = ed.linesAway(pos, n - 1, .down) orelse pos;
            return .{ .pos = ed.lineEnd(pos) };
        },
        'w', 'W' => {
            const big = k == 'W';
            if (ed.op == 'c' and pos < text.len and ed.class(pos, big) != .blank) {
                // cw leaves the space after the word alone.
                pos = ed.wordEndAt(pos, big);
                for (1..n) |_| pos = ed.wordEnd(pos, big);
                return .{ .pos = pos, .kind = .inclusive };
            }
            for (0..n) |_| pos = ed.wordForward(pos, big);
            if (ed.op != 0) {
                // dw on the last word of a line does not join the next line.
                const start = ed.lineStart(pos);
                if (start > ed.cursor and pos <= ed.firstNonBlank(pos)) pos = start - 1;
            }
            return .{ .pos = pos };
        },
        'b', 'B' => {
            for (0..n) |_| pos = ed.wordBackward(pos, k == 'B');
            return .{ .pos = pos };
        },
        'e', 'E' => {
            if (text.len == 0) return .{ .pos = null };
            for (0..n) |_| pos = ed.wordEnd(pos, k == 'E');
            return .{ .pos = pos, .kind = if (pos < text.len) .inclusive else .exclusive };
        },
        'G' => {
            const line = if (given)
                ed.linesAway(0, n - 1, .down) orelse 0
            else
                ed.lineStart(text.len);
            return .{ .pos = ed.firstNonBlank(line), .kind = .linewise };
        },
        'n', 'N' => {
            for (0..n) |_| pos = try ed.find(pos, k == 'n') orelse return .{ .pos = null };
            return .{ .pos = pos };
        },
        '*' => {
            const word = ed.wordAtCursor() orelse {
                try ed.say("No word under the cursor", .{});
                return .{ .pos = null };
            };
            ed.search.clearRetainingCapacity();
            try ed.search.appendSlice(ed.gpa, word);
            ed.search_word = isWordChar(word[0]);
            pos = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
            for (0..n) |_| pos = try ed.find(pos, true) orelse return .{ .pos = null };
            return .{ .pos = pos };
        },
        else => return null,
    }
}

/// f, F, t and T.
fn findChar(ed: *const Editor, how: Key, target: Key, n: usize) Motion {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(target, &buf) catch return .{ .pos = null };
    const needle = buf[0..len];
    const text = ed.text.items;
    var pos = ed.cursor;
    if (how == 'f' or how == 't') {
        const end = ed.lineEnd(pos);
        for (0..n) |_| {
            const from = ed.next(pos);
            if (from >= end) return .{ .pos = null };
            pos = mem.findPos(u8, text[0..end], from, needle) orelse return .{ .pos = null };
        }
        return .{ .pos = if (how == 't') ed.prev(pos) else pos, .kind = .inclusive };
    }
    const start = ed.lineStart(pos);
    for (0..n) |_| {
        const found = mem.findLast(u8, text[start..pos], needle) orelse return .{ .pos = null };
        pos = start + found;
    }
    return .{ .pos = if (how == 'T') ed.next(pos) else pos };
}

/// Next match of the last search from `pos`, wrapping around the text.
fn find(ed: *Editor, pos: usize, forward: bool) !?usize {
    const text = ed.text.items;
    const pattern = ed.search.items;
    if (pattern.len == 0) {
        try ed.say("No previous search", .{});
        return null;
    }
    const found = if (forward)
        findForward(text, pattern, @min(pos + 1, text.len), ed.search_word) orelse
            findForward(text, pattern, 0, ed.search_word)
    else
        findBackward(text, pattern, @min(text.len, pos + pattern.len - 1), ed.search_word) orelse
            findBackward(text, pattern, text.len, ed.search_word);
    if (found == null) try ed.say("Not found: {s}", .{pattern});
    return found;
}

fn findForward(text: []const u8, pattern: []const u8, from: usize, whole_word: bool) ?usize {
    var i = from;
    while (mem.findPos(u8, text, i, pattern)) |found| {
        if (!whole_word or isWholeWord(text, found, pattern.len)) return found;
        i = found + 1;
    }
    return null;
}

fn findBackward(text: []const u8, pattern: []const u8, end: usize, whole_word: bool) ?usize {
    var limit = end;
    while (mem.findLast(u8, text[0..limit], pattern)) |found| {
        if (!whole_word or isWholeWord(text, found, pattern.len)) return found;
        limit = found + pattern.len - 1;
    }
    return null;
}

fn isWholeWord(text: []const u8, pos: usize, len: usize) bool {
    return (pos == 0 or !isWordChar(text[pos - 1])) and
        (pos + len == text.len or !isWordChar(text[pos + len]));
}

// ---------------------------------------------------------------- operators

/// Move to the motion's target, or apply the pending operator up to it.
fn applyMotion(ed: *Editor, m: Motion) !void {
    const op = ed.op;
    ed.clearPending();
    const target = m.pos orelse return;
    if (op == 0) {
        ed.cursor = target;
        return ed.clampCursor();
    }
    ed.keep_goal = false;
    const a = @min(ed.cursor, target);
    const b = @max(ed.cursor, target);
    switch (m.kind) {
        .linewise => try ed.operateLines(op, a, b),
        .exclusive => try ed.operateChars(op, a, b),
        .inclusive => try ed.operateChars(op, a, ed.next(b)),
    }
}

fn operateChars(ed: *Editor, op: Key, a: usize, b: usize) !void {
    if (a < b) {
        try ed.yank(a, b, false);
        if (op != 'y') try ed.replace(a, b - a, "");
        ed.cursor = a;
    }
    if (op == 'c') ed.mode = .insert else ed.clampCursor();
}

/// Operate on all lines from the one containing `a` to the one containing `b`.
fn operateLines(ed: *Editor, op: Key, a: usize, b: usize) !void {
    const start = ed.lineStart(a);
    const end = ed.lineEnd(b);
    try ed.yank(start, end, true);
    switch (op) {
        'y' => ed.cursor = a,
        'c' => {
            try ed.replace(start, end - start, "");
            ed.cursor = start;
            ed.mode = .insert;
        },
        else => {
            // Remove one newline too: the one after, or before the last line.
            const from = if (end == ed.text.items.len) start -| 1 else start;
            const to = if (end == ed.text.items.len) end else end + 1;
            try ed.replace(from, to - from, "");
            ed.cursor = ed.firstNonBlank(@min(start, ed.text.items.len));
        },
    }
    if (op != 'c') ed.clampCursor();
}

fn yank(ed: *Editor, a: usize, b: usize, linewise: bool) !void {
    ed.register.clearRetainingCapacity();
    try ed.register.appendSlice(ed.gpa, ed.text.items[a..b]);
    ed.register_linewise = linewise;
    ed.copy_count += 1;
}

fn put(ed: *Editor, after: bool, n: usize) !void {
    const reg = ed.register.items;
    if (reg.len == 0 and !ed.register_linewise) return;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(ed.gpa);

    if (ed.register_linewise) {
        const pos = if (after) ed.lineEnd(ed.cursor) else ed.lineStart(ed.cursor);
        for (0..n) |_| {
            if (after) try bytes.append(ed.gpa, '\n');
            try bytes.appendSlice(ed.gpa, reg);
            if (!after) try bytes.append(ed.gpa, '\n');
        }
        try ed.replace(pos, 0, bytes.items);
        ed.cursor = ed.firstNonBlank(if (after) pos + 1 else pos);
    } else {
        const pos = if (after and ed.cursor < ed.lineEnd(ed.cursor)) ed.next(ed.cursor) else ed.cursor;
        for (0..n) |_| try bytes.appendSlice(ed.gpa, reg);
        try ed.replace(pos, 0, bytes.items);
        const multiline = mem.findScalar(u8, reg, '\n') != null;
        ed.cursor = if (multiline) pos else ed.prev(pos + bytes.items.len);
    }
    ed.clampCursor();
}

fn replaceChars(ed: *Editor, k: Key, n: usize) !void {
    if (k == input.esc or k > 0x10ffff) return;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(if (k == input.enter) '\n' else k, &buf) catch return;
    const line_end = ed.lineEnd(ed.cursor);
    var end = ed.cursor;
    for (0..n) |_| {
        if (end >= line_end) return;
        end = ed.next(end);
    }
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(ed.gpa);
    // Like vim, r<Enter> inserts a single newline whatever the count.
    for (0..if (k == input.enter) 1 else n) |_| try bytes.appendSlice(ed.gpa, buf[0..len]);
    const start = ed.cursor;
    try ed.replace(start, end - start, bytes.items);
    ed.cursor = start + bytes.items.len - if (k == input.enter) 0 else len;
    ed.clampCursor();
}

fn joinLines(ed: *Editor, n: usize) !void {
    for (0..@max(n, 2) - 1) |_| {
        const end = ed.lineEnd(ed.cursor);
        if (end == ed.text.items.len) break;
        const after = ed.firstNonBlank(end + 1);
        const text = ed.text.items;
        const no_space = after == ed.lineEnd(after) or text[after] == ')' or
            end == ed.lineStart(end) or text[end - 1] == ' ' or text[end - 1] == '\t';
        try ed.replace(end, after - end, if (no_space) "" else " ");
        ed.cursor = end;
    }
    ed.clampCursor();
}

// ---------------------------------------------------------------- keys

fn clearPending(ed: *Editor) void {
    ed.op = 0;
    ed.op_count = 0;
    ed.count = 0;
    ed.prefix = 0;
}

/// Whether the next key starts a new command.
fn idle(ed: *const Editor) bool {
    return ed.mode == .normal and !ed.pasting and ed.op == 0 and ed.count == 0 and ed.prefix == 0;
}

/// Handle one key press.
pub fn feed(ed: *Editor, k: Key) Allocator.Error!void {
    ed.lookup_wanted = null;
    if (!ed.replaying) {
        if (ed.idle()) {
            ed.recording.clearRetainingCapacity();
            ed.recording_id = ed.stateId();
            ed.repeatable = true;
        }
        try ed.recording.append(ed.gpa, k);
        ed.message.clearRetainingCapacity();
    }
    ed.keep_goal = false;

    if (ed.pasting) {
        if (k != input.paste_end) return ed.pasteKey(k);
        ed.pasting = false;
        try ed.finishPaste();
    } else if (k == input.paste_start) {
        ed.pasting = true;
        ed.closeCompletion();
        ed.paste.clearRetainingCapacity();
    } else switch (ed.mode) {
        .normal => try ed.normalKey(k),
        .insert => try ed.insertKey(k),
        .command => try ed.commandKey(k),
        .picker => try ed.pickerKey(k),
    }

    ed.showDiagnostics();
    if (!ed.keep_goal) ed.goal_col = ed.column(ed.cursor);
    if (ed.idle()) {
        ed.group_open = false;
        if (!ed.replaying and ed.repeatable and ed.stateId() != ed.recording_id)
            mem.swap(std.ArrayList(Key), &ed.recording, &ed.last_change);
    }
}

fn pasteKey(ed: *Editor, k: Key) !void {
    if (k > 0x10ffff or (k < 0x20 and k != input.enter and k != '\n' and k != '\t')) return;
    // Terminals send line breaks as \r, \n or both.
    const items = ed.paste.items;
    if (k == '\n' and items.len > 0 and items[items.len - 1] == '\r') {
        items[items.len - 1] = '\n';
        return;
    }
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(k, &buf) catch return;
    try ed.paste.appendSlice(ed.gpa, buf[0..len]);
}

/// Insert the pasted text as it is, without automatic indentation, and
/// without running it as commands in normal mode.
fn finishPaste(ed: *Editor) !void {
    const bytes = ed.paste.items;
    mem.replaceScalar(u8, bytes, '\r', '\n');
    switch (ed.mode) {
        .insert => {
            ed.only_indent = false;
            try ed.insertBytes(bytes);
        },
        .normal => {
            ed.clearPending();
            if (bytes.len == 0) return;
            const pos = if (ed.cursor < ed.lineEnd(ed.cursor)) ed.next(ed.cursor) else ed.cursor;
            try ed.replace(pos, 0, bytes);
            ed.cursor = ed.prev(pos + bytes.len);
            ed.clampCursor();
        },
        .command, .picker => {
            var i: usize = 0;
            while (i < bytes.len) {
                const c = display.charAt(bytes[i..], 0);
                i += c.len;
                const k = c.cp orelse continue;
                if (k < 0x20) continue;
                if (ed.picker) |*picker| {
                    if (picker.insert) _ = try picker.feed(k);
                } else try ed.commandKey(k);
            }
        },
    }
}

fn normalKey(ed: *Editor, k: Key) !void {
    if (ed.prefix == 0 and ((k >= '1' and k <= '9') or (k == '0' and ed.count > 0))) {
        ed.count = @min(ed.count * 10 + (k - '0'), max_count);
        return;
    }
    const given = ed.count > 0 or ed.op_count > 0;
    const n = @min(@max(ed.count, 1) * @max(ed.op_count, 1), max_count);

    switch (ed.prefix) {
        0 => {},
        'r' => {
            ed.clearPending();
            return ed.replaceChars(k, n);
        },
        ' ' => {
            ed.clearPending();
            if (k == 'f') return ed.pickFile();
            if (k == 's') return ed.pickSymbol();
            if (k == 'd') return ed.pickProblem();
            if (k == 'b') return ed.pickBuffer();
            // Not a mapping: space moves right, then the key acts by itself.
            try ed.applyMotion((try ed.motion(' ', n, given)).?);
            ed.goal_col = ed.column(ed.cursor);
            if (!ed.replaying) {
                ed.recording.clearRetainingCapacity();
                try ed.recording.append(ed.gpa, k);
            }
            return ed.normalKey(k);
        },
        'g' => if ((k == 'd' or k == 'r' or k == 'i') and ed.op == 0) {
            ed.clearPending();
            ed.lookup_wanted = switch (k) {
                'd' => .definition,
                'r' => .references,
                else => .implementation,
            };
            return;
        } else {
            if (k == 'g' and ed.op == 0) try ed.pushJump();
            return ed.applyMotion(if (k == 'g')
                (try ed.motion('G', n, true)).?
            else
                .{ .pos = null });
        },
        else => |how| return ed.applyMotion(ed.findChar(how, k, n)),
    }

    switch (k) {
        'g', 'f', 'F', 't', 'T' => {
            ed.prefix = k;
            return;
        },
        'G', 'n', 'N', '*' => if (ed.op == 0) try ed.pushJump(),
        // Space is the leader key, except after an operator.
        ' ' => if (ed.op == 0) {
            ed.prefix = k;
            return;
        },
        else => {},
    }
    if (try ed.motion(k, n, given)) |m| return ed.applyMotion(m);

    if (ed.op != 0) {
        const op = ed.op;
        ed.clearPending();
        if (k == op) try ed.operateLines(op, ed.cursor, ed.lastOfLines(n));
        return;
    }
    switch (k) {
        'd', 'c', 'y' => {
            ed.op = k;
            ed.op_count = ed.count;
            ed.count = 0;
            return;
        },
        'r' => {
            ed.prefix = k;
            return;
        },
        else => {},
    }

    // Everything below is a complete command.
    ed.clearPending();
    switch (k) {
        'x', input.delete => try ed.shorthand('d', 'l', n),
        'X' => try ed.shorthand('d', 'h', n),
        's' => try ed.shorthand('c', 'l', n),
        'D' => try ed.shorthand('d', '$', n),
        'C' => try ed.shorthand('c', '$', n),
        'S' => try ed.operateLines('c', ed.cursor, ed.lastOfLines(n)),
        'Y' => try ed.operateLines('y', ed.cursor, ed.lastOfLines(n)),
        'p' => try ed.put(true, n),
        'P' => try ed.put(false, n),
        'J' => try ed.joinLines(n),

        'i' => ed.mode = .insert,
        'I' => {
            ed.cursor = ed.firstNonBlank(ed.cursor);
            ed.mode = .insert;
        },
        'a' => {
            if (ed.cursor < ed.lineEnd(ed.cursor)) ed.cursor = ed.next(ed.cursor);
            ed.mode = .insert;
        },
        'A' => {
            ed.cursor = ed.lineEnd(ed.cursor);
            ed.mode = .insert;
        },
        'o' => try ed.openLine(true),
        'O' => try ed.openLine(false),

        'u' => {
            ed.repeatable = false;
            for (0..n) |_| {
                if (ed.undo_stack.items.len == 0 and n > 1) break;
                try ed.undo();
            }
            ed.clampCursor();
        },
        ctrl('r') => {
            ed.repeatable = false;
            for (0..n) |_| {
                if (ed.redo_stack.items.len == 0 and n > 1) break;
                try ed.redo();
            }
            ed.clampCursor();
        },
        '.' => {
            ed.repeatable = false;
            ed.replaying = true;
            defer ed.replaying = false;
            for (0..n) |_| for (ed.last_change.items) |key| try ed.feed(key);
        },

        ctrl('g') => try ed.pickWord(),
        'L' => try ed.pickSearch(null),
        ctrl('o') => try ed.travel(true),
        '\t' => try ed.travel(false), // the same key as Ctrl-I
        ctrl('d') => ed.scroll(@max(ed.height / 2, 1), true),
        ctrl('u') => ed.scroll(@max(ed.height / 2, 1), false),
        ctrl('f'), input.page_down => ed.scroll(ed.height, true),
        ctrl('b'), input.page_up => ed.scroll(ed.height, false),

        ':', '/' => {
            ed.prompt = @intCast(k);
            ed.cmd.clearRetainingCapacity();
            ed.mode = .command;
        },
        else => {},
    }
}

/// Start a line below or above, indented to fit the current one.
fn openLine(ed: *Editor, below: bool) !void {
    const start = ed.lineStart(ed.cursor);
    const end = ed.lineEnd(start);
    const first = ed.firstNonBlank(start);
    const deeper = if (below)
        try ed.endsWithOpener(start, end)
    else
        ed.isZig() and first < end and isCloser(ed.text.items[first]);
    const indent = try ed.indentation(start, first, deeper);
    defer ed.gpa.free(indent);

    // The cursor moves after the edit, so that undo restores it.
    const pos = if (below) end else start;
    try ed.replace(pos, 0, "\n");
    ed.cursor = if (below) pos + 1 else pos;
    try ed.insertBytes(indent);
    ed.mode = .insert;
    ed.only_indent = true;
}

/// Enter in insert mode. `was_indent` says the line has only automatic
/// indentation, which moves to the new line.
fn breakLine(ed: *Editor, was_indent: bool) !void {
    const start = ed.lineStart(ed.cursor);
    const end = ed.lineEnd(start);
    const first = ed.firstNonBlank(start);
    if (ed.cursor <= first and first < end) {
        // Before the text: move the line down as it is.
        try ed.replace(start, 0, "\n");
        ed.cursor += 1;
        return;
    }
    // Blanks at the break are replaced by the indentation.
    var rest = ed.cursor;
    while (rest < end and (ed.text.items[rest] == ' ' or ed.text.items[rest] == '\t')) rest += 1;

    const closing = if (ed.isZig() and rest < end and isCloser(ed.text.items[rest]))
        try ed.openerIndentation(ed.cursor)
    else
        null;
    const indent = closing orelse
        try ed.indentation(start, @min(first, ed.cursor), try ed.endsWithOpener(start, ed.cursor));
    defer ed.gpa.free(indent);

    const from = if (was_indent) start else ed.cursor;
    try ed.replace(from, rest - from, "");
    ed.cursor = from;
    try ed.insertBytes("\n");
    try ed.insertBytes(indent);
    ed.only_indent = rest == end;
}

/// Before typing a closing bracket: if it comes first on its line, indent it
/// like the line of the opening one.
fn alignCloser(ed: *Editor) !void {
    const start = ed.lineStart(ed.cursor);
    if (!ed.isZig() or ed.cursor > ed.firstNonBlank(start)) return;
    const indent = try ed.openerIndentation(start) orelse return;
    defer ed.gpa.free(indent);
    if (mem.eql(u8, indent, ed.text.items[start..ed.cursor])) return;
    try ed.replace(start, ed.cursor - start, "");
    ed.cursor = start;
    try ed.insertBytes(indent);
}

fn isZig(ed: *const Editor) bool {
    return syntax.Language.of(ed.path orelse "") == .zig;
}

fn isOpener(c: u8) bool {
    return c == '{' or c == '(' or c == '[';
}

fn isCloser(c: u8) bool {
    return c == '}' or c == ')' or c == ']';
}

/// Copy of the blanks at start..end, plus one level if `deeper`.
fn indentation(ed: *Editor, start: usize, end: usize, deeper: bool) ![]u8 {
    const text = ed.text.items;
    const blanks = text[start..end];
    const tabs = if (blanks.len > 0)
        blanks[blanks.len - 1] == '\t'
    else
        mem.find(u8, text, "\n\t") != null;
    const level: []const u8 = if (!deeper) "" else if (tabs) "\t" else "    ";
    return mem.concat(ed.gpa, u8, &.{ blanks, level });
}

/// Whether Zig code in start..end, part of one line, ends with an opening
/// bracket. A comment after it does not matter.
fn endsWithOpener(ed: *Editor, start: usize, end: usize) !bool {
    if (!ed.isZig()) return false;
    var highlighter: syntax.Highlighter = .{ .language = .zig };
    defer highlighter.deinit(ed.gpa);
    const line = ed.text.items[start..end];
    const styles = try highlighter.run(ed.gpa, line);
    var i = styles.len;
    while (i > 0) {
        i -= 1;
        if (styles[i] == .comment or std.ascii.isWhitespace(line[i])) continue;
        return styles[i] == .punctuation and isOpener(line[i]);
    }
    return false;
}

/// Copy of the indentation of the line with the innermost bracket that is
/// still open at `pos`. Null if there is none.
fn openerIndentation(ed: *Editor, pos: usize) !?[]u8 {
    var highlighter: syntax.Highlighter = .{ .language = .zig };
    defer highlighter.deinit(ed.gpa);
    var depth: usize = 0;
    var end = pos;
    while (true) {
        const start = ed.lineStart(end);
        const line = ed.text.items[start..end];
        // Looking at styles skips brackets in strings and comments.
        const styles = try highlighter.run(ed.gpa, line);
        var i = styles.len;
        while (i > 0) {
            i -= 1;
            if (styles[i] != .punctuation) continue;
            if (isCloser(line[i])) depth += 1;
            if (!isOpener(line[i])) continue;
            if (depth == 0) return try ed.gpa.dupe(u8, ed.text.items[start..ed.firstNonBlank(start)]);
            depth -= 1;
        }
        if (start == 0) return null;
        end = start - 1;
    }
}

fn shorthand(ed: *Editor, op: Key, k: Key, n: usize) !void {
    ed.op = op;
    try ed.applyMotion((try ed.motion(k, n, true)).?);
}

/// A position in the last of `n` lines, counting from the cursor's line.
fn lastOfLines(ed: *const Editor, n: usize) usize {
    return ed.linesAway(ed.cursor, n - 1, .down) orelse ed.cursor;
}

fn scroll(ed: *Editor, lines: usize, down: bool) void {
    ed.keep_goal = true;
    const start = ed.linesAway(ed.cursor, lines, if (down) .down else .up) orelse return;
    // Move the window along with the cursor; render() fixes any overshoot.
    ed.top = if (down) ed.top + lines else ed.top -| lines;
    ed.top = @min(ed.top, mem.countScalar(u8, ed.text.items[0..start], '\n'));
    ed.cursor = ed.atColumn(start, ed.goal_col);
    ed.clampCursor();
}

// ---------------------------------------------------------------- diagnostics

pub fn clearDiagnostics(ed: *Editor) void {
    if (ed.diagnostics) |*d| d.deinit();
    if (ed.new_diagnostics) |*d| d.deinit();
    ed.diagnostics = null;
    ed.new_diagnostics = null;
}

/// Takes ownership.
pub fn setDiagnostics(ed: *Editor, diagnostics: Diagnostics) void {
    if (ed.new_diagnostics) |*d| d.deinit();
    ed.new_diagnostics = diagnostics;
    ed.showDiagnostics();
}

fn showDiagnostics(ed: *Editor) void {
    if (ed.mode == .insert or ed.new_diagnostics == null) return;
    if (ed.diagnostics) |*d| d.deinit();
    ed.diagnostics = ed.new_diagnostics;
    ed.new_diagnostics = null;
}

// ---------------------------------------------------------------- completion

fn closeCompletion(ed: *Editor) void {
    if (ed.completion) |*c| c.deinit();
    ed.completion = null;
    ed.completion_wanted = false;
    ed.completion_word = null;
}

fn isWordChar(c: u8) bool {
    return c == '_' or c >= 0x80 or std.ascii.isAlphanumeric(c);
}

/// Start of the word that ends at `pos`, or `pos` if there is none.
pub fn wordStart(ed: *const Editor, pos: usize) usize {
    var i = pos;
    while (i > 0 and isWordChar(ed.text.items[i - 1])) i -= 1;
    return i;
}

/// Offer completions, unless what they were asked for is history. Takes
/// ownership.
pub fn showCompletion(ed: *Editor, completion: Completion) !void {
    var c = completion;
    if (ed.mode != .insert or ed.completion_word != ed.wordStart(ed.cursor)) return c.deinit();
    ed.closeCompletion();
    errdefer c.deinit();
    try c.filter(ed.text.items, ed.cursor);
    if (c.matches.items.len > 0) ed.completion = c else c.deinit();
}

/// Keys that control the menu. Returns whether `k` was one of them.
fn completionKey(ed: *Editor, k: Key) !bool {
    if (ed.completion) |*c| switch (k) {
        input.down, ctrl('n') => c.move(true),
        input.up, ctrl('p') => c.move(false),
        ctrl('e') => ed.closeCompletion(),
        input.enter, '\t', ctrl('y') => {
            try ed.acceptCompletion();
            return true;
        },
        else => return false,
    } else switch (k) {
        ctrl('n'), ctrl('p') => ed.wantCompletion(),
        else => return false,
    }
    // Repeating the change does not need these.
    if (!ed.replaying) _ = ed.recording.pop();
    return true;
}

fn wantCompletion(ed: *Editor) void {
    ed.completion_word = ed.wordStart(ed.cursor);
    ed.completion_wanted = true;
}

fn acceptCompletion(ed: *Editor) !void {
    const item = ed.completion.?.selectedItem();
    const typed = ed.text.items[item.start..ed.cursor];
    const after = ed.text.items[ed.cursor..][0..item.after];

    // There is no menu when the change is repeated, so record keys that do
    // the same without one.
    _ = ed.recording.pop();
    for (typed) |byte| if (byte & 0xc0 != 0x80) try ed.recording.append(ed.gpa, input.backspace);
    for (after) |byte| if (byte & 0xc0 != 0x80) try ed.recording.append(ed.gpa, input.delete);
    try ed.recording.append(ed.gpa, input.paste_start);
    var it: std.unicode.Utf8Iterator = .{ .bytes = item.insert, .i = 0 };
    while (it.nextCodepoint()) |cp| try ed.recording.append(ed.gpa, cp);
    try ed.recording.append(ed.gpa, input.paste_end);

    try ed.replace(item.start, typed.len + after.len, item.insert);
    ed.cursor = item.start + item.insert.len;
    ed.only_indent = false;
    ed.closeCompletion();
}

/// After a key in insert mode: narrow the menu down, close it, or ask for one.
fn updateCompletion(ed: *Editor, k: Key) !void {
    if (ed.mode != .insert or ed.replaying) return ed.closeCompletion();
    const word = ed.wordStart(ed.cursor);
    const typed = k >= 0x20 and k <= 0x10ffff and k != input.backspace;
    const in_word = typed and word < ed.cursor;

    const same_word = word < ed.cursor and (in_word or k == input.backspace);
    if (!same_word) ed.closeCompletion();
    if (ed.completion_word != null and ed.completion_word != word) ed.closeCompletion();
    if (ed.completion) |*c| {
        if (c.word_start == word) try c.filter(ed.text.items, ed.cursor);
        if (c.word_start != word or c.matches.items.len == 0) ed.closeCompletion();
    }

    if (in_word) {
        const missing = if (ed.completion) |c| c.incomplete else ed.completion_word == null;
        // As in nvim-cmp with keyword_length = 2.
        const long_enough = ed.next(word) < ed.cursor and !std.ascii.isDigit(ed.text.items[word]);
        if (missing and long_enough) ed.wantCompletion();
    } else if (typed and k < 0x80) {
        if (mem.findScalar(u8, ed.completion_triggers, @intCast(k)) != null) ed.wantCompletion();
    }
}

fn insertKey(ed: *Editor, k: Key) !void {
    if (try ed.completionKey(k)) return;
    try ed.typeKey(k);
    try ed.updateCompletion(k);
}

fn typeKey(ed: *Editor, k: Key) !void {
    const was_indent = ed.only_indent;
    ed.only_indent = false;
    if (was_indent and (k == input.esc or k == ctrl('c'))) {
        // Nothing was typed on the new line: don't leave trailing blanks.
        const start = ed.lineStart(ed.cursor);
        try ed.replace(start, ed.cursor - start, "");
        ed.cursor = start;
    }
    switch (k) {
        input.esc, ctrl('c') => {
            if (ed.cursor > ed.lineStart(ed.cursor)) ed.cursor = ed.prev(ed.cursor);
            ed.mode = .normal;
        },
        input.backspace => if (ed.cursor > 0) {
            const start = ed.prev(ed.cursor);
            try ed.replace(start, ed.cursor - start, "");
            ed.cursor = start;
        },
        input.delete => try ed.replace(ed.cursor, ed.next(ed.cursor) - ed.cursor, ""),
        input.left, input.right, input.up, input.down, input.home, input.end => {
            ed.group_open = false;
            if ((try ed.motion(k, 1, false)).?.pos) |pos| ed.cursor = pos;
        },
        input.enter, '\n' => try ed.breakLine(was_indent),
        '\t' => try ed.insertBytes("\t"),
        else => {
            if (k < 0x20 or k > 0x10ffff) return;
            if (k == '}' or k == ')' or k == ']') try ed.alignCloser();
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(k, &buf) catch return;
            try ed.insertBytes(buf[0..len]);
        },
    }
}

fn insertBytes(ed: *Editor, bytes: []const u8) !void {
    try ed.replace(ed.cursor, 0, bytes);
    ed.cursor += bytes.len;
}

fn commandKey(ed: *Editor, k: Key) !void {
    switch (k) {
        input.esc, ctrl('c') => ed.mode = .normal,
        input.backspace => {
            if (ed.cmd.items.len == 0) {
                ed.mode = .normal;
                return;
            }
            var i = ed.cmd.items.len - 1;
            while (i > 0 and ed.cmd.items[i] & 0xc0 == 0x80) i -= 1;
            ed.cmd.shrinkRetainingCapacity(i);
        },
        input.enter, '\n' => {
            ed.mode = .normal;
            if (ed.prompt == ':') return ed.execute(mem.trim(u8, ed.cmd.items, " "));
            if (ed.cmd.items.len > 0) {
                mem.swap(std.ArrayList(u8), &ed.cmd, &ed.search);
                ed.search_word = false;
            }
            if (try ed.find(ed.cursor, true)) |pos| {
                try ed.pushJump();
                ed.cursor = pos;
            }
            ed.clampCursor();
        },
        else => {
            if ((k < 0x20 and k != '\t') or k > 0x10ffff) return;
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(k, &buf) catch return;
            try ed.cmd.appendSlice(ed.gpa, buf[0..len]);
        },
    }
}

/// Run a ':' command.
fn execute(ed: *Editor, line: []const u8) !void {
    if (line.len == 0) return;
    if (std.fmt.parseInt(usize, line, 10)) |number| {
        try ed.pushJump();
        ed.cursor = (try ed.motion('G', @max(number, 1), true)).?.pos.?;
        return ed.clampCursor();
    } else |_| {}
    if (mem.eql(u8, line, "$")) {
        ed.cursor = (try ed.motion('G', 1, false)).?.pos.?;
        return ed.clampCursor();
    }

    const word_end = mem.findScalar(u8, line, ' ') orelse line.len;
    const arg = mem.trim(u8, line[word_end..], " ");
    var name = line[0..word_end];
    const force = mem.endsWith(u8, name, "!");
    if (force) name = name[0 .. name.len - 1];

    const Command = enum { w, write, q, quit, wq, x };
    switch (std.meta.stringToEnum(Command, name) orelse
        return ed.say("Not a command: {s}", .{line})) {
        .w, .write => _ = try ed.save(arg, force),
        .q, .quit => if (ed.modified() and !force)
            try ed.say("Unsaved changes (add ! to discard them)", .{})
        else {
            ed.quit = true;
        },
        .wq => ed.quit = try ed.save(arg, force),
        .x => ed.quit = (arg.len == 0 and !ed.modified()) or try ed.save(arg, force),
    }
}

// ---------------------------------------------------------------- tests

/// Type `keys` into `text`, then compare. '|' marks the cursor in `expected`.
/// In `keys`, "\x1b" is escape and "\r" is enter.
fn expectKeys(text: []const u8, keys: []const u8, expected: []const u8) !void {
    return expectFileKeys("x.txt", text, keys, expected);
}

/// In `keys`, "\x01" and "\x02" are the start and end of a paste.
fn expectFileKeys(path: []const u8, text: []const u8, keys: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    ed.path = try gpa.dupe(u8, path);
    try ed.text.appendSlice(gpa, text);
    var it = (try std.unicode.Utf8View.init(keys)).iterator();
    while (it.nextCodepoint()) |cp| try ed.feed(switch (cp) {
        1 => input.paste_start,
        2 => input.paste_end,
        else => cp,
    });

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    try actual.appendSlice(gpa, ed.text.items);
    try actual.insert(gpa, ed.cursor, '|');
    std.testing.expectEqualStrings(expected, actual.items) catch |err| {
        std.debug.print("text: {s}\nkeys: {s}\n", .{ text, keys });
        return err;
    };
}

test "motions" {
    try expectKeys("abc", "lllll", "ab|c");
    try expectKeys("abc\nd\nefg", "$jj", "abc\nd\nef|g");
    try expectKeys("abc\nd\nefg", "ljj", "abc\nd\ne|fg");
    try expectKeys("foo bar.baz", "www", "foo bar.|baz");
    try expectKeys("foo bar.baz qux", "WW", "foo bar.baz |qux");
    try expectKeys("a\n\nb", "w", "a\n|\nb");
    try expectKeys("a\n\nb", "ww", "a\n\n|b");
    try expectKeys("a\n\nb", "Gb", "a\n|\nb");
    try expectKeys("foo bar", "ee", "foo ba|r");
    try expectKeys("foo bar", "$bb", "|foo bar");
    try expectKeys("a\nb\n  c", "G", "a\nb\n  |c");
    try expectKeys("a\nb\nc", "2G", "a\n|b\nc");
    try expectKeys("a\nb\nc", "Ggg", "|a\nb\nc");
    try expectKeys("a,b,c", "2f,", "a,b|,c");
    try expectKeys("a,b,c", "$F,", "a,b|,c");
    try expectKeys("né日x", "lll", "né日|x");
    try expectKeys("né日x", "$hh", "n|é日x");
    try expectKeys("", "jkhlwbe$0Gggx", "|");
    try expectKeys("a\n", "jwwbbeeee", "a\n|");
}

test "operators" {
    try expectKeys("foo bar", "dw", "|bar");
    try expectKeys("foo\n  bar", "dw", "|\n  bar");
    try expectKeys("a b c d", "d2w", "|c d");
    try expectKeys("a b c d", "2dw", "|c d");
    try expectKeys("foo bar", "cwx\x1b", "|x bar");
    try expectKeys("a bar", "cwx\x1b", "|x bar");
    try expectKeys("foo bar", "de", "| bar");
    try expectKeys("foo bar", "$db", "foo |r");
    try expectKeys("foo bar", "wD", "foo| ");
    try expectKeys("a\nb\nc", "dd", "|b\nc");
    try expectKeys("a\nb\nc", "Gdd", "a\n|b");
    try expectKeys("a\nb\nc", "2dd", "|c");
    try expectKeys("a\nb\nc", "9dd", "|");
    try expectKeys("a\nb\nc", "jdk", "|c");
    try expectKeys("a\nb\nc", "dG", "|");
    try expectKeys("a\nb\nc", "Gdgg", "|");
    try expectKeys("a\nb\nc", "jccx\x1b", "a\n|x\nc");
    try expectKeys("a(b)", "dt)", "|)");
    try expectKeys("a(b)", "df)", "|");
    try expectKeys("abc", "dzx", "|bc");
    try expectKeys("abc", "3rx", "xx|x");
    try expectKeys("abc", "4rx", "|abc");
    try expectKeys("abcd", "2x", "|cd");
    try expectKeys("abcd", "$X", "ab|d");
    try expectKeys("a\n  b\nc", "J", "a| b\nc");
    try expectKeys("a\nb\nc", "3J", "a b| c");
}

test "put" {
    try expectKeys("a\nb", "yyp", "a\n|a\nb");
    try expectKeys("a\nb", "ddp", "b\n|a");
    try expectKeys("a\nb", "jyykP", "|b\na\nb");
    try expectKeys("ab", "xp", "b|a");
    try expectKeys("ab", "x3p", "baa|a");
    try expectKeys("foo ", "yw$p", "foo foo| ");
}

test "insert" {
    try expectKeys("b", "ia\x1b", "|ab");
    try expectKeys("b", "aé\r\tc\x1b", "bé\n\t|c");
    try expectKeys("a\nb", "ox\x1b", "a\n|x\nb");
    try expectKeys("a\nb", "jOx\x1b", "a\n|x\nb");
    try expectKeys("a\nb", "ji\x7f\x1b", "|ab");
    try expectKeys("  a", "Ab\x1bIc\x1b", "  |cab");
}

test "open line keeps the indentation" {
    try expectKeys("\ta\nb", "ox\x1b", "\ta\n\t|x\nb");
    try expectKeys("a\n    b", "jOx\x1b", "a\n    |x\n    b");
    try expectKeys("  a", "$ox\x1b.", "  a\n  x\n  |x");
    try expectKeys("  a", "o\x1b", "  a\n|");
    try expectKeys("  a", "O\x1b", "|\n  a");
    try expectKeys("  a", "o\rx\x1b", "  a\n\n  |x");
    try expectKeys("  a", "ox\x1bu", "|  a");
}

test "enter keeps the indentation" {
    try expectKeys("  a", "A\rb\x1b", "  a\n  |b");
    try expectKeys("  a b", "$i\rx\x1b", "  a \n  |xb");
    try expectKeys("  a b", "$hi\r\x1b", "  a\n | b");
    try expectKeys("  a", "A\r\r\x1b", "  a\n\n|");
    try expectKeys("  a", "0i\r\x1b", "\n|  a");
    try expectKeys("  a {", "A\rb\x1b", "  a {\n  |b");
    try expectKeys("  a", "A\rb\x1bu", "  |a");
}

test "indentation in Zig" {
    const expect = struct {
        fn expect(text: []const u8, keys: []const u8, expected: []const u8) !void {
            return expectFileKeys("x.zig", text, keys, expected);
        }
    }.expect;
    try expect("fn f() void {", "oa;\r}\x1b", "fn f() void {\n    a;\n|}");
    try expect("fn f() void {", "o}\x1b", "fn f() void {\n|}");
    try expect("\tif (a) { // why", "ob\x1b", "\tif (a) { // why\n\t\t|b");
    try expect("a(\n\tb,\n);\nc(", "Gox\x1b", "a(\n\tb,\n);\nc(\n\t|x");
    try expect("a = \"{\";", "ob\x1b", "a = \"{\";\n|b");
    try expect("  f({})", "$i\r\x1b", "  f({}\n | )");
    try expect("  a {}", "$i\r\x1bOb\x1b", "  a {\n      |b\n  }");
    try expect("a {\n    b {\n        \"}\";", "Go}\r}\x1b", "a {\n    b {\n        \"}\";\n    }\n|}");
    try expect("a {\n    b", "Go    \x7f\x7f\x7f\x7f}\x1b", "a {\n    b\n|}");
    try expect("a", "o}\x1b", "a\n|}");
}

test "paste" {
    try expectKeys("  a", "A\x01\r  b\r    c\x02d\x1b", "  a\n  b\n    c|d");
    try expectKeys("ab", "\x01dd\r\nx\x02", "add\n|xb");
    try expectKeys("ab", "\x01xy\x02u", "|ab");
    try expectKeys("ab", "\x01x\x02.", "ax|xb");
    try expectKeys("a foo", "/\x01foo\r\x02\r", "a |foo");
    try expectFileKeys("x.zig", "a {", "A\x01\r}\x02\x1b", "a {\n|}");
}

test "completion menu" {
    const gpa = std.testing.allocator;
    const labels: []const []const u8 = &.{ "print", "panic", "parse" };
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    ed.completion_triggers = ".";

    try ed.feed('i');
    try ed.feed('p');
    try std.testing.expect(!ed.completion_wanted);
    try ed.feed('a');
    try std.testing.expect(ed.completion_wanted);
    try ed.showCompletion(try .initTest(labels, 0));
    try std.testing.expectEqual(2, ed.completion.?.matches.items.len);
    try ed.feed(input.down);
    try ed.feed(input.enter);
    try std.testing.expectEqualStrings("parse", ed.text.items);
    try std.testing.expect(ed.completion == null);

    // A trigger character opens it at once, and narrowing works.
    try ed.feed('.');
    try std.testing.expect(ed.completion_wanted);
    try ed.showCompletion(try .initTest(labels, 6));
    try std.testing.expectEqual(3, ed.completion.?.matches.items.len);
    for ("pr") |k| try ed.feed(k);
    try std.testing.expectEqualStrings("print", ed.completion.?.selectedItem().label);
    try ed.feed(ctrl('y'));
    try std.testing.expectEqualStrings("parse.print", ed.text.items);

    // Repeating and undoing treat it as typed text.
    try ed.feed(input.esc);
    try ed.feed('o');
    try ed.feed(input.esc);
    try ed.feed('k');
    for ("A;") |k| try ed.feed(k);
    try ed.feed(input.esc);
    try ed.feed('u');
    try ed.feed('u');
    try ed.feed('u');
    try std.testing.expectEqualStrings("", ed.text.items);
    for ("ipr") |k| try ed.feed(k);
    try ed.showCompletion(try .initTest(labels, 0));
    try ed.feed(input.enter);
    for (" \x1b.") |k| try ed.feed(k);
    try std.testing.expectEqualStrings("printprint  ", ed.text.items);

    // Tab accepts too, but is a plain tab without a menu.
    for ("opr") |k| try ed.feed(k);
    try ed.showCompletion(try .initTest(labels, ed.wordStart(ed.cursor)));
    for ("\t\t") |k| try ed.feed(k);
    try std.testing.expect(mem.endsWith(u8, ed.text.items, "\nprint\t"));
    for ("\x1bu") |k| try ed.feed(k);

    // Late and unwanted answers are dropped, and other keys close the menu.
    try ed.showCompletion(try .initTest(labels, 0));
    try std.testing.expect(ed.completion == null);
    for ("opa") |k| try ed.feed(k);
    try ed.feed(input.enter);
    try ed.showCompletion(try .initTest(labels, 0));
    try std.testing.expect(ed.completion == null);
    try ed.feed(ctrl('n'));
    try std.testing.expect(ed.completion_wanted);
    try ed.showCompletion(try .initTest(labels, ed.cursor));
    try std.testing.expect(ed.completion != null);
    try ed.feed(input.esc);
    try std.testing.expect(ed.completion == null);
}

test "undo, redo and repeat" {
    try expectKeys("abc", "xxu", "|bc");
    try expectKeys("abc", "xxuu", "|abc");
    try expectKeys("abc", "xxuu\x12\x12", "|c");
    try expectKeys("a", "Abcd\x7fe\x1bu", "|a");
    try expectKeys("a", "Abcd\x7fe\x1bu\x12", "a|bce");
    try expectKeys("a\nb\nc", "2ddu", "|a\nb\nc");
    try expectKeys("a b c", "dw.", "|c");
    try expectKeys("a\nb", "Ax\x1bj.", "ax\nb|x");
    try expectKeys("abcd", "xu.", "|bcd");
    try expectKeys("abcde", "x3.", "|e");
}

test "search" {
    try expectKeys("a foo b foo", "/foo\r", "a |foo b foo");
    try expectKeys("a foo b foo", "/foo\rn", "a foo b |foo");
    try expectKeys("a foo b foo", "/foo\rnn", "a |foo b foo");
    try expectKeys("a foo b foo", "/foo\rN", "a foo b |foo");
    try expectKeys("a foo b foo", "/nope\r", "|a foo b foo");
    try expectKeys("a\nb\nc", ":3\r", "a\nb\n|c");

    try expectKeys("foo bar foo", "*", "foo bar |foo");
    try expectKeys("foo bar foo", "**", "|foo bar foo");
    try expectKeys("foo bar foo", "l*", "foo bar |foo");
    try expectKeys("  foo bar foo", "*", "  foo bar |foo");
    try expectKeys("  foo bar", "*", "  |foo bar");
    try expectKeys("foo foobar afoo foo", "*", "foo foobar afoo |foo");
    try expectKeys("foo foobar afoo foo", "*n", "|foo foobar afoo foo");
    try expectKeys("foo foobar afoo foo", "*nN", "foo foobar afoo |foo");
    try expectKeys("foo foobar foo", "*/\r", "|foo foobar foo");
    try expectKeys("foo foobar foo", "*/foo\rn", "foo |foobar foo");
    try expectKeys("foo bar foo baz foo", "2*", "foo bar foo baz |foo");
    try expectKeys("foo bar foo", "d*", "|foo");
    try expectKeys("+- \n+-", "*", "+- \n|+-");
    try expectKeys("\nfoo", "/foo\rgg*n", "\n|foo");
    try expectKeys("café cafébar café", "*", "café cafébar |café");
    try expectKeys("foo bar foo", "l*\x0f", "f|oo bar foo");
}

test "space without a mapping moves right" {
    try expectKeys("abcd", " x", "a|cd");
    try expectKeys("abcd", " x.", "a|d");
    try expectKeys("abcd", "2 x", "ab|d");
    try expectKeys("abcd", "d ", "|bcd");
    try expectKeys("abcd\nefgh", " j", "abcd\ne|fgh");
}

test "jump to a symbol" {
    var ed: Editor = .init(std.testing.allocator, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(ed.gpa, "const a = 1;\nfn b() void {}\nfn c() void {}");
    for (" s") |k| try ed.feed(k); // not a Zig file
    try std.testing.expectEqual(.normal, ed.mode);
    ed.path = try ed.gpa.dupe(u8, "x.zig");
    for (" sfunc\x7f\x7f\x7f\x7fb\r") |k| try ed.feed(k);
    try std.testing.expectEqual(.normal, ed.mode);
    try std.testing.expectEqual(16, ed.cursor);
    try std.testing.expect(!ed.modified());
}

test "jumping back and forth" {
    var ed: Editor = .init(std.testing.allocator, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(ed.gpa, "a\nbé\nc foo\nd");
    const expect = struct {
        fn at(e: *Editor, k: Key, cursor: usize) !void {
            try e.feed(k);
            try std.testing.expectEqual(cursor, e.cursor);
        }
    };
    for ("jl") |k| try ed.feed(k); // on the é, at 3
    try expect.at(&ed, 'G', 12);
    for ("/foo\r") |k| try ed.feed(k);
    try expect.at(&ed, ctrl('o'), 12);
    try expect.at(&ed, ctrl('o'), 3);
    try expect.at(&ed, ctrl('o'), 3);
    try expect.at(&ed, '\t', 12);
    try expect.at(&ed, '\t', 8);
    try expect.at(&ed, '\t', 8);
    // A new jump forgets the newer places.
    try expect.at(&ed, ctrl('o'), 12);
    for ("gg") |k| try ed.feed(k);
    try expect.at(&ed, '\t', 0);
    try expect.at(&ed, ctrl('o'), 12);
    // Lines may be gone.
    for (":2\rdG") |k| try ed.feed(k);
    try expect.at(&ed, ctrl('o'), 0);
    for (0..150) |_| try ed.feed('G');
    try std.testing.expect(ed.jumps.items.len <= 100);
}

test "modified tracks undo" {
    var ed: Editor = .init(std.testing.allocator, std.testing.io);
    defer ed.deinit();
    for ("ia\x1b") |k| try ed.feed(k);
    try std.testing.expect(ed.modified());
    for (":q\r") |k| try ed.feed(k);
    try std.testing.expect(!ed.quit);
    try ed.feed('u');
    try std.testing.expect(!ed.modified());
    for (":q\r") |k| try ed.feed(k);
    try std.testing.expect(ed.quit);
}

test "random keys keep the cursor valid and undo restores the text" {
    const gpa = std.testing.allocator;
    const original = "foo bar.baz\n\n  é日本 x\n\tlast (line)";
    const keys = "hjklwbeWBE0^$Gg123dcyxXsDCSYpPJrfFtTiaIAoOnN*/.u: \x1b\x1b\x1b\x1b\x1b\r\x7f\x12\x04\x15é日(){}[]";
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var codepoints: [keys.len + 2]Key = undefined;
    codepoints[0..2].* = .{ input.paste_start, input.paste_end };
    var total: usize = 2;
    var it = (try std.unicode.Utf8View.init(keys)).iterator();
    while (it.nextCodepoint()) |cp| : (total += 1) codepoints[total] = cp;

    for (0..300) |round| {
        var ed: Editor = .init(gpa, std.testing.io);
        defer ed.deinit();
        try ed.text.appendSlice(gpa, original);
        // Zig files have more automatic indentation, but also symbols.
        if (round % 2 == 0) ed.path = try gpa.dupe(u8, "x.zon");
        for (0..150) |_| {
            if (ed.text.items.len > 20_000) break; // counted puts grow fast
            // Numbers under 100 keep repeat counts affordable.
            if (ed.count > 9) ed.count = 9;
            const k = codepoints[random.uintLessThan(usize, total)];
            if (ed.prefix == ' ' and k == 'f') continue; // would run git
            try ed.feed(k);
            // Play the language server.
            if (ed.completion_wanted) {
                const labels: []const []const u8 = &.{ "foo", "é日本", "bar" };
                try ed.showCompletion(try .initTest(labels, ed.wordStart(ed.cursor)));
            }
            try std.testing.expect(ed.cursor <= ed.text.items.len);
            try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text.items[0..ed.cursor]));
            if (ed.mode == .normal and ed.cursor == ed.lineEnd(ed.cursor))
                try std.testing.expectEqual(ed.lineStart(ed.cursor), ed.cursor);
        }
        if (ed.pasting) try ed.feed(input.paste_end);
        try ed.feed(input.esc);
        try ed.feed(input.esc);
        while (ed.undo_stack.items.len > 0) try ed.feed('u');
        try std.testing.expectEqualStrings(original, ed.text.items);
    }
}

test "files round-trip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fmt.allocPrint(gpa, "{s}/f", .{dir});
    defer gpa.free(path);

    for ([_][]const u8{ "", "\n", "a", "a\n", "a\r\nb\n\n", "\xff\x00\n" }) |content| {
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = content });
        var ed: Editor = .init(gpa, io);
        defer ed.deinit();
        try ed.open(path);
        for ("xu:wq\r") |k| try ed.feed(k);
        try std.testing.expect(ed.quit);
        const actual = try tmp.dir.readFileAlloc(io, "f", gpa, .unlimited);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(content, actual);
    }
}

test "buffers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "1\n2\n3 x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two", .data = "hello\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const one = try std.fs.path.join(gpa, &.{ dir, "one" });
    defer gpa.free(one);
    const two = try std.fs.path.join(gpa, &.{ dir, "two" });
    defer gpa.free(two);

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    for (" b") |k| try ed.feed(k);
    try std.testing.expectEqualStrings("No buffers found", ed.message.items);

    try ed.open(one);
    for ("Gl") |k| try ed.feed(k);
    try ed.open(two);
    try ed.feed('x');
    for (" b") |k| try ed.feed(k);
    const items = ed.picker.?.items.items;
    try std.testing.expectEqual(2, items.len);
    try std.testing.expect(mem.startsWith(u8, items[0], "1 #  "));
    try std.testing.expect(mem.endsWith(u8, items[0], "one:3"));
    try std.testing.expect(mem.startsWith(u8, items[1], "2 %+ "));
    try std.testing.expectEqualStrings("ello", (try previewOf(&ed, "two")).text);

    // Unsaved changes stay.
    for ("\x17one\r") |k| try ed.feed(k);
    try std.testing.expect(mem.endsWith(u8, ed.path.?, "two"));
    try ed.feed('u');
    for (" bone\r") |k| try ed.feed(k);
    try std.testing.expect(mem.endsWith(u8, ed.path.?, "one"));
    try std.testing.expectEqual(5, ed.cursor);

    // Opening a file again does not list it twice.
    for (" b") |k| try ed.feed(k);
    try std.testing.expectEqual(2, ed.picker.?.items.items.len);
    try std.testing.expect(mem.startsWith(u8, ed.picker.?.items.items[1], "2 #  "));
}

fn previewOf(ed: *Editor, query: []const u8) !Picker.Preview {
    for (query) |k| try ed.feed(k);
    return ed.picker.?.preview();
}

test "word at cursor" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(gpa, "a_1  (foo.bar) +- *\n\n");
    for ([_]struct { usize, ?[]const u8 }{
        .{ 1, "a_1" },
        .{ 3, "foo" },
        .{ 8, "foo" },
        .{ 9, "bar" },
        .{ 14, "+-" },
        .{ 18, "*" },
        .{ 19, null },
        .{ 20, null },
    }) |case| {
        ed.cursor = case[0];
        const word = ed.wordAtCursor();
        if (case[1]) |expected| {
            try std.testing.expectEqualStrings(expected, word.?);
        } else try std.testing.expectEqual(null, word);
    }
}

test "saving formats" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(gpa, &.{ dir, "a.zig" });
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a=1;\nfn f() void {\na( b );\n}" });

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    try ed.open(path);
    for ("xujj0fb:w\r") |k| try ed.feed(k);
    const formatted = "const a = 1;\nfn f() void {\n    a(b);\n}\n";
    try expectFile(tmp.dir, "a.zig", formatted);
    try std.testing.expect(!ed.modified());
    try std.testing.expectEqual('b', ed.text.items[ed.cursor]);

    // It is one change, and not one that `.` repeats.
    try ed.feed('u');
    try std.testing.expect(mem.startsWith(u8, ed.text.items, "const a=1;"));
    try ed.feed(ctrl('r'));
    try std.testing.expect(!ed.modified());
    try ed.feed('.');
    try std.testing.expect(ed.modified());
    try ed.feed('u');

    // Broken code is saved anyway.
    for ("ggdwx:w\r") |k| try ed.feed(k);
    try expectFile(tmp.dir, "a.zig", " = 1;\nfn f() void {\n    a(b);\n}\n");
    try std.testing.expect(mem.find(u8, ed.message.items, "written, not formatted: 1:") != null);
    try std.testing.expect(!ed.modified());
}

fn expectFile(dir: Io.Dir, name: []const u8, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}
