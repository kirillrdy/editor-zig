const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const Editor = @import("Editor.zig");
const Grep = @import("Grep.zig");
const builtin = @import("builtin");
const has_gui = builtin.os.tag == .linux or builtin.os.tag == .macos;
const platform = if (has_gui) @import("gui/platform.zig") else struct {};
const Gui = if (has_gui) @import("Gui.zig") else struct {};
const Lsp = @import("Lsp.zig");
const Watch = @import("Watch.zig");
const display = @import("display.zig");
const input = @import("input.zig");

const stdin = posix.STDIN_FILENO;
const stdout = posix.STDOUT_FILENO;

var saved_termios: ?posix.termios = null;

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    restoreTerminal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var args = init.minimal.args.iterate();
    _ = args.skip();
    var use_gui = has_gui;
    var file = args.next();
    if (file) |arg| if (std.mem.eql(u8, arg, "--no-gui")) {
        use_gui = false;
        file = args.next();
    };
    if (args.skip()) {
        std.debug.print("usage: editor [--no-gui] [file or directory]\n", .{});
        return 2;
    }

    const is_tty = (Io.File.stdin().isTty(io) catch false) or (Io.File.stdout().isTty(io) catch false);
    if (use_gui and is_tty) {
        const exe = try std.process.executablePathAlloc(io, gpa);
        defer gpa.free(exe);
        _ = try std.process.spawn(io, .{
            .argv = if (file) |path| &.{ exe, path } else &.{exe},
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
        return 0;
    }

    if (builtin.os.tag == .macos and use_gui and file == null and std.c.getppid() == 1) {
        var cwd: [2]u8 = undefined;
        if (std.mem.eql(u8, cwd[0 .. std.process.currentPath(io, &cwd) catch 0], "/"))
            if (init.environ_map.get("HOME")) |home| std.process.setCurrentPath(io, home) catch {};
    }

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    ed.home = init.environ_map.get("HOME") orelse "";
    if (file) |path| if (!try ed.openDirectory(path)) try ed.open(path);

    if (use_gui) {
        if (!has_gui) return error.GuiNotSupported;
        Gui.run(init, &ed) catch |err| {
            if (platform.explain(err)) |text| std.process.fatal("{s}", .{text});
            return err;
        };
        return 0;
    }

    try enterRawMode();
    defer restoreTerminal();

    var lsp: Lsp = .init(gpa, io);
    defer lsp.deinit();

    var grep: Grep = .init(gpa, io);
    defer grep.deinit();

    var watch: Watch = .init(gpa, io);
    defer watch.deinit();

    var frame: Io.Writer.Allocating = .init(gpa);
    defer frame.deinit();
    var buf: [4096]u8 = undefined;
    var len: usize = 0;

    while (true) {
        var used: usize = 0;
        while (!ed.quit) {
            const parsed = input.parse(buf[used..len]) orelse break;
            used += parsed.len;
            if (parsed.key != input.none) try ed.feed(parsed.key);
        }
        if (ed.quit) return 0;
        _ = try watch.update(&ed);
        try lsp.update(&ed);
        try grep.update(&ed);
        std.mem.copyForwards(u8, &buf, buf[used..len]);
        len -= used;

        if (len > 0) {
            if (!(try wait(30, null, null, null)).input) {
                if (buf[0] == 0x1b) try ed.feed(input.esc);
                len -= 1;
                std.mem.copyForwards(u8, &buf, buf[1..][0..len]);
                continue;
            }
        } else {
            if (!(try wait(0, null, null, null)).input) {
                const size = windowSize();
                frame.clearRetainingCapacity();
                try display.render(&ed, &frame.writer, gpa, size.row, size.col);
                try Io.File.stdout().writeStreamingAll(io, frame.written());
                const ready = try wait(-1, &lsp, &grep, &watch);
                if (ready.server) try lsp.receive(&ed);
                if (ready.search) try grep.receive(&ed);
                if (ready.watch) _ = try watch.receive(&ed);
                if (!ready.input) continue;
            }
        }

        len += Io.File.stdin().readStreaming(io, &.{buf[len..]}) catch |err| switch (err) {
            error.EndOfStream => return 1,
            else => return err,
        };
    }
}

const slot = struct {
    const terminal = 0;
    const server = 1;
    const search = server + Lsp.poll_count;
    const watch = search + 1;
    const count = watch + 1;
};

const Ready = struct { input: bool = false, server: bool = false, search: bool = false, watch: bool = false };

fn wait(timeout_ms: i32, lsp: ?*const Lsp, grep: ?*const Grep, watch: ?*const Watch) !Ready {
    var fds: [slot.count]posix.pollfd = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
    fds[slot.terminal] = .{ .fd = stdin, .events = posix.POLL.IN, .revents = 0 };
    if (lsp) |l| fds[slot.server..][0..Lsp.poll_count].* = l.pollFds();
    if (grep) |g| fds[slot.search] = g.pollFd();
    if (watch) |w| fds[slot.watch] = w.pollFd();
    const rc = posix.system.poll(&fds, fds.len, timeout_ms);
    return switch (posix.errno(rc)) {
        .SUCCESS => .{
            .input = fds[slot.terminal].revents != 0,
            .server = fds[slot.server].revents != 0,
            .search = fds[slot.search].revents != 0,
            .watch = fds[slot.watch].revents != 0,
        },
        .INTR => .{},
        else => error.PollFailed,
    };
}

fn windowSize() struct { row: usize, col: usize } {
    var ws: posix.winsize = undefined;
    const rc = posix.system.ioctl(stdout, posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (posix.errno(rc) != .SUCCESS or ws.row == 0 or ws.col == 0) return .{ .row = 24, .col = 80 };
    return .{ .row = ws.row, .col = ws.col };
}

fn onResize(_: posix.SIG) callconv(.c) void {}

fn enterRawMode() !void {
    _ = try posix.tcgetattr(stdout);
    const original = try posix.tcgetattr(stdin);
    var raw = original;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.cflag.CSIZE = .CS8;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;

    posix.sigaction(.WINCH, &.{
        .handler = .{ .handler = onResize },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);

    try posix.tcsetattr(stdin, .FLUSH, raw);
    saved_termios = original;
    writeRaw("\x1b[?1049h\x1b[?2004h");
}

fn restoreTerminal() void {
    const original = saved_termios orelse return;
    saved_termios = null;
    writeRaw("\x1b[0 q\x1b[?25h\x1b[?2004l\x1b[?1049l");
    posix.tcsetattr(stdin, .FLUSH, original) catch {};
}

fn writeRaw(bytes: []const u8) void {
    _ = posix.system.write(stdout, bytes.ptr, bytes.len);
}

test {
    _ = Editor;
    _ = display;
    _ = input;
    if (has_gui) {
        _ = Gui;
        _ = @import("gui/Cursor.zig");
        _ = @import("gui/Grid.zig");
        _ = @import("gui/Renderer.zig");
        _ = @import("gui/Keymap.zig");
        _ = @import("gui/unicode.zig");
        _ = @import("gui/font/Library.zig");
        _ = @import("gui/font/Cff.zig");
        _ = @import("gui/font/png.zig");
        _ = @import("gui/font/sprites.zig");
    }
    _ = Grep;
    _ = Lsp;
    _ = Watch;
    _ = @import("Completion.zig");
    _ = @import("Diagnostics.zig");
    _ = @import("Picker.zig");
    _ = @import("fzy.zig");
    _ = @import("format.zig");
    _ = @import("syntax.zig");
    _ = @import("symbols.zig");
}
