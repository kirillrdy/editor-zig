//! Terminal setup and the main loop.
const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const Editor = @import("Editor.zig");
const Grep = @import("Grep.zig");
const has_gui = @import("builtin").os.tag == .linux;
const Gui = if (has_gui) @import("Gui.zig") else struct {};
const Lsp = @import("Lsp.zig");
const display = @import("display.zig");
const input = @import("input.zig");

const stdin = posix.STDIN_FILENO;
const stdout = posix.STDOUT_FILENO;

/// Set while the terminal is in raw mode, so a panic can restore it.
var saved_termios: ?posix.termios = null;

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    restoreTerminal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const use_gui = args.len > 1 and std.mem.eql(u8, args[1], "--gui");
    const files = args[if (use_gui) 2 else 1..];
    if (files.len > 1) {
        std.debug.print("usage: editor [--gui] [file]\n", .{});
        return 2;
    }

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    if (files.len == 1) ed.open(files[0]) catch |err| {
        std.debug.print("editor: cannot open {s}: {t}\n", .{ files[0], err });
        return 1;
    };

    if (use_gui) {
        if (!has_gui) {
            std.debug.print("editor: --gui only works on Linux\n", .{});
            return 1;
        }
        Gui.run(init, &ed) catch |err| {
            std.debug.print("editor: {s}\n", .{switch (err) {
                error.NoWaylandDisplay => "cannot connect to a Wayland compositor",
                error.FontNotFound => "cannot find a font of fixed width",
                error.WaylandDisconnected => "the compositor closed the connection",
                else => @errorName(err),
            }});
            return 1;
        };
        return 0;
    }

    enterRawMode() catch |err| {
        std.debug.print("editor: cannot set up the terminal: {t}\n", .{err});
        return 1;
    };
    defer restoreTerminal();

    var lsp: Lsp = .init(gpa, io);
    defer lsp.deinit();

    var grep: Grep = .init(gpa, io);
    defer grep.deinit();

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;

    while (true) {
        // Handle every complete key before redrawing, so pastes stay fast.
        var used: usize = 0;
        while (!ed.quit) {
            const parsed = input.parse(buf[used..len]) orelse break;
            used += parsed.len;
            if (parsed.key != input.none) try ed.feed(parsed.key);
        }
        if (ed.quit) return 0;
        try lsp.update(&ed);
        try grep.update(&ed);
        std.mem.copyForwards(u8, &buf, buf[used..len]);
        len -= used;

        if (len > 0) {
            // An unfinished sequence: if nothing follows soon, it was the
            // escape key itself (or a stray byte).
            if (!(try wait(30, null, null)).input) {
                if (buf[0] == 0x1b) try ed.feed(input.esc);
                len -= 1;
                std.mem.copyForwards(u8, &buf, buf[1..][0..len]);
                continue;
            }
        } else {
            if (!(try wait(0, null, null)).input) {
                const size = windowSize();
                frame.clearRetainingCapacity();
                try display.render(&ed, &frame, gpa, size.row, size.col);
                try Io.File.stdout().writeStreamingAll(io, frame.items);
                // A window resize interrupts the wait; loop around to redraw.
                const ready = try wait(-1, &lsp, &grep);
                if (ready.server) try lsp.receive(&ed);
                if (ready.search) try grep.receive(&ed);
                if (!ready.input) continue;
            }
        }

        const n = try posix.read(stdin, buf[len..]);
        if (n == 0) return 1; // terminal went away
        len += n;
    }
}

const Ready = struct { input: bool = false, server: bool = false, search: bool = false };

/// Wait for keys, the language server, and a search if one runs. None is
/// ready on timeout, or when interrupted by a signal.
fn wait(timeout_ms: i32, lsp: ?*const Lsp, grep: ?*const Grep) !Ready {
    var fds: [4]posix.pollfd = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
    fds[0] = .{ .fd = stdin, .events = posix.POLL.IN, .revents = 0 };
    if (lsp) |l| fds[1..3].* = l.pollFds();
    if (grep) |g| fds[3] = g.pollFd();
    // Not posix.poll, because that hides the interruption by SIGWINCH.
    const rc = posix.system.poll(&fds, fds.len, timeout_ms);
    return switch (posix.errno(rc)) {
        .SUCCESS => .{
            .input = fds[0].revents != 0,
            // Room for more output needs no action: update() writes it.
            .server = fds[1].revents != 0,
            .search = fds[3].revents != 0,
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
    _ = try posix.tcgetattr(stdout); // fail early if output is redirected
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
    writeRaw("\x1b[?1049h\x1b[?2004h"); // alternate screen, bracketed paste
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
    _ = @import("Completion.zig");
    _ = @import("Diagnostics.zig");
    _ = @import("Picker.zig");
    _ = @import("fzy.zig");
    _ = @import("format.zig");
    _ = @import("syntax.zig");
    _ = @import("symbols.zig");
}
