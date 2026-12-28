const Watch = @This();

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const posix = std.posix;
const Io = std.Io;
const Allocator = mem.Allocator;
const Editor = @import("Editor.zig");

const is_linux = builtin.os.tag == .linux;
const linux = if (is_linux) std.os.linux else struct {};

gpa: Allocator,
io: Io,
fd: ?posix.fd_t = null,
watched_path: ?[]u8 = null,
target: ?Entry = null,
link: ?Entry = null,
need_rewatch: bool = false,
pending: bool = false,

const Entry = struct {
    wd: posix.fd_t,
    name: []u8,

    fn matches(entry: Entry, wd: posix.fd_t, name: []const u8) bool {
        return entry.wd == wd and mem.eql(u8, entry.name, name);
    }
};

pub fn init(gpa: Allocator, io: Io) Watch {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(watch: *Watch) void {
    watch.clearWatches();
    if (is_linux) if (watch.fd) |fd| {
        _ = linux.close(fd);
    };
    watch.fd = null;
}

pub fn pollFd(watch: *const Watch) posix.pollfd {
    return .{
        .fd = watch.fd orelse -1,
        .events = posix.POLL.IN,
        .revents = 0,
    };
}

pub fn update(watch: *Watch, ed: *Editor) !bool {
    var changed = false;
    if (watch.pending and ed.picker == null and !ed.pasting) {
        watch.pending = false;
        changed = try ed.reloadIfChanged(true);
    }
    if (!is_linux) return changed;

    const path = ed.path orelse {
        watch.clearWatches();
        watch.need_rewatch = false;
        watch.pending = false;
        return changed;
    };
    const same = !watch.need_rewatch and
        watch.watched_path != null and
        mem.eql(u8, watch.watched_path.?, path);
    if (same) return changed;

    try watch.rewatch(path);
    if (try ed.reloadIfChanged(false)) changed = true;
    return changed;
}

pub fn receive(watch: *Watch, ed: *Editor) !bool {
    if (!is_linux) return false;
    const fd = watch.fd orelse return false;

    var should_check = false;
    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => break,
        }
        if (rc == 0) break;

        var offset: usize = 0;
        while (offset + @sizeOf(linux.inotify_event) <= rc) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
            const step = @sizeOf(linux.inotify_event) + event.len;
            if (offset + step > rc) break;
            offset += step;

            if (event.mask & linux.IN.Q_OVERFLOW != 0) {
                should_check = true;
                continue;
            }
            if (event.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED) != 0) {
                if (!watch.holds(event.wd)) continue;
                watch.need_rewatch = true;
                should_check = true;
                continue;
            }
            const name = event.getName() orelse continue;
            if (watch.target) |target| if (target.matches(event.wd, name)) {
                should_check = true;
            };
            if (watch.link) |link| if (link.matches(event.wd, name)) {
                should_check = true;
                watch.need_rewatch = true;
            };
        }
    }

    if (!should_check) return false;
    if (ed.picker != null or ed.pasting) {
        watch.pending = true;
        return false;
    }
    watch.pending = false;
    return ed.reloadIfChanged(true);
}

fn holds(watch: *const Watch, wd: posix.fd_t) bool {
    for ([_]?Entry{ watch.target, watch.link }) |slot| {
        if (slot) |entry| if (entry.wd == wd) return true;
    }
    return false;
}

fn rewatch(watch: *Watch, path: []const u8) !void {
    watch.clearWatches();
    watch.need_rewatch = false;
    watch.watched_path = try watch.gpa.dupe(u8, path);

    if (watch.fd == null) {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        watch.fd = @intCast(rc);
    }

    const cwd = Io.Dir.cwd();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(watch.io, &cwd_buf) catch return;
    const abs = try std.fs.path.resolve(watch.gpa, &.{ cwd_buf[0..cwd_len], path });
    defer watch.gpa.free(abs);

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = if (cwd.realPathFile(watch.io, path, &real_buf)) |n| real_buf[0..n] else |_| abs;

    watch.target = try watch.addWatch(target);
    if (!mem.eql(u8, target, abs)) watch.link = try watch.addWatch(abs);
}

fn addWatch(watch: *Watch, path: []const u8) !?Entry {
    const name = std.fs.path.basename(path);
    if (name.len == 0) return null;
    const dir = try watch.gpa.dupeSentinel(u8, std.fs.path.dirname(path) orelse "/", 0);
    defer watch.gpa.free(dir);
    const owned = try watch.gpa.dupe(u8, name);
    const mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;
    const rc = linux.inotify_add_watch(watch.fd.?, dir.ptr, mask);
    if (linux.errno(rc) != .SUCCESS) {
        watch.gpa.free(owned);
        return null;
    }
    return .{ .wd = @intCast(rc), .name = owned };
}

fn clearWatches(watch: *Watch) void {
    for ([_]*?Entry{ &watch.target, &watch.link }) |slot| {
        const entry = slot.* orelse continue;
        if (is_linux) _ = linux.inotify_rm_watch(watch.fd.?, entry.wd);
        watch.gpa.free(entry.name);
        slot.* = null;
    }
    if (watch.watched_path) |p| watch.gpa.free(p);
    watch.watched_path = null;
}

test "watches external writes and atomic renames" {
    if (!is_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(gpa, &.{ dir, "a.txt" });
    defer gpa.free(path);
    const other = try std.fs.path.join(gpa, &.{ dir, "b.txt" });
    defer gpa.free(other);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first\nsecond\n" });

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    var watch: Watch = .init(gpa, io);
    defer watch.deinit();

    try ed.open(path);
    try ed.feed('j');
    try std.testing.expect(!try watch.update(&ed));
    try std.testing.expect(watch.pollFd().fd >= 0);

    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "ignored\n" });
    try std.testing.expect(!try watch.receive(&ed));
    try std.testing.expectEqualStrings("first\nsecond", ed.text.items);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "first\nupdated\n" });
    try std.testing.expect(try watch.receive(&ed));
    try std.testing.expectEqualStrings("first\nupdated", ed.text.items);
    try std.testing.expect(!ed.modified());
    try std.testing.expectEqual(6, ed.cursor);

    var atomic = try tmp.dir.createFileAtomic(io, "a.txt", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, "atomic\nversion\n");
    try atomic.replace(io);
    try std.testing.expect(try watch.receive(&ed));
    try std.testing.expectEqualStrings("atomic\nversion", ed.text.items);

    for (":w\r") |k| try ed.feed(k);
    try std.testing.expect(!try watch.receive(&ed));
    try std.testing.expect(mem.endsWith(u8, ed.message.items, "lines written"));

    for (" b") |k| try ed.feed(k);
    try std.testing.expect(ed.picker != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "while picking\n" });
    try std.testing.expect(!try watch.receive(&ed));
    try std.testing.expect(watch.pending);
    try std.testing.expectEqualStrings("atomic\nversion", ed.text.items);
    ed.closePicker();
    try std.testing.expect(try watch.update(&ed));
    try std.testing.expectEqualStrings("while picking", ed.text.items);

    const new_path = try std.fs.path.join(gpa, &.{ dir, "new.txt" });
    defer gpa.free(new_path);
    try ed.open(new_path);
    try std.testing.expect(!try watch.update(&ed));
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "created\n" });
    try std.testing.expect(try watch.receive(&ed));
    try std.testing.expectEqualStrings("created", ed.text.items);
}

test "settles after switching files" {
    if (!is_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    var watch: Watch = .init(gpa, io);
    defer watch.deinit();
    for ([_][]const u8{ "a", "b" }) |name| {
        const path = try std.fs.path.join(gpa, &.{ dir, name });
        defer gpa.free(path);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x\n" });
        try ed.open(path);
        _ = try watch.update(&ed);
    }
    _ = try watch.receive(&ed);
    try std.testing.expect(!watch.need_rewatch);
}
