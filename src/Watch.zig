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
fd: posix.fd_t = -1,
wd: posix.fd_t = -1,
link_wd: posix.fd_t = -1,
watched_path: ?[]u8 = null,
target_name: ?[]u8 = null,
link_name: ?[]u8 = null,
need_rewatch: bool = false,
pending: bool = false,

pub fn init(gpa: Allocator, io: Io) Watch {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(watch: *Watch) void {
    watch.clearWatches();
    if (is_linux and watch.fd >= 0) _ = linux.close(watch.fd);
    watch.fd = -1;
}

pub fn pollFd(watch: *const Watch) posix.pollfd {
    return .{
        .fd = watch.fd,
        .events = if (watch.fd >= 0) posix.POLL.IN else 0,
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
    if (!is_linux or watch.fd < 0) return false;

    var should_check = false;
    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const rc = linux.read(watch.fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => break,
            else => break,
        }
        if (rc == 0) break;

        var offset: usize = 0;
        while (offset + @sizeOf(linux.inotify_event) <= rc) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
            const step = @sizeOf(linux.inotify_event) + event.len;
            if (offset + step > rc) break;
            offset += step;

            if ((event.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED)) != 0) {
                if (event.wd == watch.wd) watch.wd = -1;
                if (event.wd == watch.link_wd) watch.link_wd = -1;
                watch.need_rewatch = true;
                should_check = true;
                continue;
            }
            if ((event.mask & linux.IN.Q_OVERFLOW) != 0) {
                should_check = true;
                continue;
            }
            if (event.getName()) |name| {
                if (event.wd == watch.wd) {
                    if (watch.target_name) |t| if (mem.eql(u8, name, t)) {
                        should_check = true;
                    };
                }
                if (event.wd == watch.link_wd) {
                    if (watch.link_name) |l| if (mem.eql(u8, name, l)) {
                        should_check = true;
                        watch.need_rewatch = true;
                    };
                }
            }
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

fn rewatch(watch: *Watch, path: []const u8) !void {
    watch.clearWatches();
    watch.need_rewatch = false;
    watch.watched_path = try watch.gpa.dupe(u8, path);

    if (watch.fd < 0) {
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

    const target_dir = std.fs.path.dirname(target) orelse "/";
    const target_base = std.fs.path.basename(target);
    if (target_base.len > 0) {
        watch.wd = try watch.addWatch(target_dir);
        if (watch.wd >= 0) watch.target_name = try watch.gpa.dupe(u8, target_base);
    }

    if (!mem.eql(u8, target, abs)) {
        const link_dir = std.fs.path.dirname(abs) orelse "/";
        const link_base = std.fs.path.basename(abs);
        if (link_base.len > 0) {
            if (mem.eql(u8, link_dir, target_dir)) {
                watch.link_wd = watch.wd;
                watch.link_name = try watch.gpa.dupe(u8, link_base);
            } else {
                watch.link_wd = try watch.addWatch(link_dir);
                if (watch.link_wd >= 0) watch.link_name = try watch.gpa.dupe(u8, link_base);
            }
        }
    }
}

fn addWatch(watch: *Watch, dir: []const u8) !posix.fd_t {
    const dir_z = try mem.concatWithSentinel(watch.gpa, u8, &.{dir}, 0);
    defer watch.gpa.free(dir_z);
    const mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;
    const rc = linux.inotify_add_watch(watch.fd, dir_z.ptr, mask);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

fn clearWatches(watch: *Watch) void {
    if (is_linux and watch.fd >= 0) {
        if (watch.link_wd >= 0 and watch.link_wd != watch.wd) {
            _ = linux.inotify_rm_watch(watch.fd, watch.link_wd);
        }
        if (watch.wd >= 0) {
            _ = linux.inotify_rm_watch(watch.fd, watch.wd);
        }
    }
    watch.wd = -1;
    watch.link_wd = -1;
    if (watch.watched_path) |p| watch.gpa.free(p);
    watch.watched_path = null;
    if (watch.target_name) |n| watch.gpa.free(n);
    watch.target_name = null;
    if (watch.link_name) |n| watch.gpa.free(n);
    watch.link_name = null;
}

test "watches external writes and atomic renames" {
    if (!is_linux) return;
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
