//! The editor in a window of its own, instead of a terminal. Linux only.
const Gui = @This();

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const display = @import("display.zig");
const input = @import("input.zig");
const Editor = @import("Editor.zig");
const Grep = @import("Grep.zig");
const Lsp = @import("Lsp.zig");
const config = @import("gui/config.zig");
const wayland = @import("gui/wayland.zig");
const Cursor = @import("gui/Cursor.zig");
const Grid = @import("gui/Grid.zig");
const Keymap = @import("gui/Keymap.zig");
const Library = @import("gui/font/Library.zig");
const Renderer = @import("gui/Renderer.zig");

gpa: Allocator,
ed: *Editor,
lsp: Lsp,
grep: Grep,
window: *wayland.Window,
library: *Library,
renderer: Renderer,
grid: Grid = .{},
frame: std.ArrayList(u8) = .empty,
title: std.ArrayList(u8) = .empty,
font_size: f32 = config.font_size,

cursor: Cursor = .{},
/// When the last frame was drawn, while the cursor moves.
last_frame: ?u64 = null,
/// The size changed, so the cursor should not move from where it was.
resized: bool = true,
/// The text may look different than what the window shows.
dirty: bool = true,
focused: bool = false,

keymap: ?Keymap = null,
modifiers: Keymap.Modifiers = .{},
layout: u32 = 0,
repeat: ?struct { code: u32, at: u64 } = null,
scroll_rest: f32 = 0,

/// Text on its way from another program.
pasting: ?struct { fd: posix.fd_t, text: std.ArrayList(u8) = .empty } = null,
/// Text on its way to other programs.
sending: std.ArrayList(Transfer) = .empty,
/// How often the editor had copied something when the clipboard was set.
copied: usize = 0,

const Transfer = struct { fd: posix.fd_t, text: []const u8, sent: usize = 0 };

const ns_per_ms = std.time.ns_per_ms;
const max_paste = 64 << 20;

pub fn run(init: std.process.Init, ed: *Editor) !void {
    const gpa = init.gpa;
    var library: Library = try .init(gpa, init.io, init.environ_map, null);
    defer library.deinit();
    library.setSize(pixelsFromPoints(config.font_size, 120));
    const window = try wayland.Window.open(
        gpa,
        init.environ_map,
        "editor",
        @intCast(library.metrics.width * config.columns),
        @intCast(library.metrics.height * config.rows),
    );
    defer window.close();

    var gui: Gui = .{
        .gpa = gpa,
        .ed = ed,
        .lsp = .init(gpa, init.io),
        .grep = .init(gpa, init.io),
        .window = window,
        .library = &library,
        .renderer = .{ .gpa = gpa, .library = &library },
    };
    defer gui.deinit();
    try gui.resize();
    while (!ed.quit) try gui.turn();
}

fn deinit(gui: *Gui) void {
    const gpa = gui.gpa;
    gui.grep.deinit();
    gui.lsp.deinit();
    gui.renderer.deinit();
    gui.grid.deinit(gpa);
    gui.frame.deinit(gpa);
    gui.title.deinit(gpa);
    if (gui.keymap) |*k| k.deinit();
    if (gui.pasting != null) gui.endPaste();
    for (gui.sending.items) |t| gui.endTransfer(t);
    gui.sending.deinit(gpa);
}

fn now() u64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

/// `scale` is in 120ths.
fn pixelsFromPoints(points: f32, scale: u32) f32 {
    return points * 96 / 72 * @as(f32, @floatFromInt(scale)) / 120;
}

fn resize(gui: *Gui) !void {
    gui.library.setSize(pixelsFromPoints(gui.font_size, gui.window.scale));
    const width, const height = gui.window.pixelSize();
    const m = gui.library.metrics;
    const rows = @max(1, height / m.height);
    const cols = @max(1, width / m.width);
    try gui.grid.resize(gui.gpa, rows, cols);
    try gui.renderer.reset(width, height, rows, cols);
    gui.resized = true;
    gui.dirty = true;
}

/// Wait for something to happen, and deal with it.
fn turn(gui: *Gui) !void {
    try gui.lsp.update(gui.ed);
    try gui.grep.update(gui.ed);
    try gui.shareCopied();
    try gui.draw();
    try gui.window.setCursor(.text);
    try gui.window.flush();

    var fds: [5 + 8]posix.pollfd = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
    fds[0] = .{ .fd = gui.window.fd, .events = posix.POLL.IN, .revents = 0 };
    fds[1..3].* = gui.lsp.pollFds();
    fds[3] = gui.grep.pollFd();
    if (gui.pasting) |p| fds[4] = .{ .fd = p.fd, .events = posix.POLL.IN, .revents = 0 };
    const sending = @min(gui.sending.items.len, fds.len - 5);
    for (fds[5..][0..sending], gui.sending.items[0..sending]) |*fd, t| fd.* = .{ .fd = t.fd, .events = posix.POLL.OUT, .revents = 0 };
    _ = try posix.poll(&fds, gui.timeout());

    if (fds[1].revents != 0) {
        try gui.lsp.receive(gui.ed);
        gui.dirty = true;
    }
    if (fds[3].revents != 0) {
        try gui.grep.receive(gui.ed);
        gui.dirty = true;
    }
    if (fds[4].revents != 0) try gui.continuePaste();
    var i = sending;
    while (i > 0) {
        i -= 1;
        if (fds[5 + i].revents != 0) gui.continueTransfer(i);
    }
    if (fds[0].revents != 0) try gui.window.receive();
    while (gui.window.events.items.len > 0 and !gui.ed.quit) try gui.handle(gui.window.events.orderedRemove(0));
    if (gui.ed.quit) return;
    if (gui.repeat) |*r| if (now() >= r.at) {
        r.at = @max(r.at + std.time.ns_per_s / @max(gui.window.repeat_rate, 1), now());
        try gui.key(r.code);
    };
}

/// In milliseconds. The compositor says when to draw the next frame.
fn timeout(gui: *const Gui) i32 {
    const r = gui.repeat orelse return -1;
    return @intCast(std.math.divCeil(u64, r.at -| now(), ns_per_ms) catch unreachable);
}

fn draw(gui: *Gui) !void {
    if (!gui.dirty and !gui.cursor.animating) return;
    const buffer = (try gui.window.acquire()) orelse return;
    if (gui.dirty) {
        gui.frame.clearRetainingCapacity();
        try display.render(gui.ed, &gui.frame, gui.gpa, gui.grid.rows, gui.grid.cols);
        gui.grid.draw(gui.frame.items);
        try gui.renderer.update(&gui.grid);
        try gui.updateTitle();
        gui.dirty = false;
    }

    const target = gui.cursorRect();
    const m = gui.library.metrics;
    if (gui.resized or !gui.focused or config.cursor_animation == 0) {
        gui.cursor.jump(target);
    } else gui.cursor.moveTo(target, .{ @floatFromInt(m.width), @floatFromInt(m.height) });
    gui.resized = false;
    if (gui.cursor.animating) {
        const time = now();
        // Not longer than this after a pause, or the first frame would skip most of it.
        const elapsed = if (gui.last_frame) |last| @min(time - last, 50 * ns_per_ms) else std.time.ns_per_s / 60;
        gui.cursor.update(@as(f32, @floatFromInt(elapsed)) / std.time.ns_per_s);
        gui.last_frame = if (gui.cursor.animating) time else null;
    } else gui.last_frame = null;

    const area = try gui.renderer.present(buffer, .{
        .at = &gui.cursor,
        .focused = gui.focused,
        .under = if (gui.grid.bar) null else .{ .x = gui.grid.x, .y = gui.grid.y },
    });
    if (area) |a| try gui.window.present(buffer, a[0], a[1]);
}

fn cursorRect(gui: *const Gui) Cursor.Rect {
    const g = &gui.grid;
    const m = gui.library.metrics;
    const x = @min(g.x, g.cols - 1);
    const is_wide = g.row(g.y)[x].width == .wide;
    const width: usize = if (g.bar) @max(m.width / 4, 1) else if (is_wide) 2 * m.width else m.width;
    return .{
        .x = @floatFromInt(x * m.width),
        .y = @floatFromInt(g.y * m.height),
        .width = @floatFromInt(width),
        .height = @floatFromInt(m.height),
    };
}

fn updateTitle(gui: *Gui) !void {
    var new: std.ArrayList(u8) = .empty;
    errdefer new.deinit(gui.gpa);
    try new.print(gui.gpa, "{s}{s} - editor", .{ gui.ed.path orelse "[No Name]", if (gui.ed.modified()) " [+]" else "" });
    if (std.mem.eql(u8, new.items, gui.title.items)) return new.deinit(gui.gpa);
    gui.title.deinit(gui.gpa);
    gui.title = new;
    try gui.window.setTitle(new.items);
}

fn feed(gui: *Gui, k: input.Key) !void {
    if (gui.ed.quit) return;
    try gui.ed.feed(k);
    gui.dirty = true;
}

fn handle(gui: *Gui, event: wayland.Event) !void {
    switch (event) {
        .resize => try gui.resize(),
        .frame, .pointer, .pointer_left => {},
        .close => if (gui.ed.modified()) {
            try gui.ed.say("Unsaved changes (:wq to save them, :q! to discard them)", .{});
            gui.dirty = true;
        } else {
            gui.ed.quit = true;
        },
        .focus => |focused| {
            gui.focused = focused;
            gui.dirty = true;
            gui.repeat = null;
        },
        .keymap => |new| {
            if (gui.keymap) |*old| old.deinit();
            gui.keymap = new;
        },
        .modifiers => |m| {
            gui.modifiers = m.active;
            gui.layout = m.layout;
        },
        .key => |k| if (k.pressed) {
            const pressed = gui.symbolOf(k.code) orelse return;
            if (gui.window.repeat_rate > 0 and !pressed.symbol.isModifier())
                gui.repeat = .{ .code = k.code, .at = now() + gui.window.repeat_delay * ns_per_ms };
            try gui.key(k.code);
        } else if (gui.repeat) |r| {
            if (r.code == k.code) gui.repeat = null;
        },
        .button => |b| if (b.pressed and b.code == 0x112) try gui.paste(.primary),
        .scroll => |s| try gui.scroll(s.clicks, s.pixels),
        .send => |s| {
            const nonblocking: u32 = @bitCast(linux.O{ .NONBLOCK = true });
            _ = linux.fcntl(s.fd, linux.F.SETFL, nonblocking);
            const text = try gui.gpa.dupe(u8, gui.window.selections[@backingInt(s.selection)].copied);
            try gui.sending.append(gui.gpa, .{ .fd = s.fd, .text = text });
        },
    }
}

fn symbolOf(gui: *const Gui, code: u32) ?Keymap.Pressed {
    const keymap = if (gui.keymap) |*k| k else return null;
    return keymap.press(code, gui.modifiers, gui.layout);
}

fn key(gui: *Gui, code: u32) !void {
    const symbol = (gui.symbolOf(code) orelse return).symbol;
    const latin = gui.keymap.?.latin(code);
    const m = gui.modifiers;
    if (m.control and !m.alt and !m.super) switch (latin orelse symbol.character() orelse 0) {
        '=', '+' => return gui.zoom(gui.font_size + 1),
        '-' => return gui.zoom(gui.font_size - 1),
        '0' => return gui.zoom(config.font_size),
        'v' => if (m.shift) return gui.paste(.clipboard),
        else => {},
    };
    if (m.shift and symbol == .insert) return gui.paste(.clipboard);
    if (toKey(symbol, latin, m)) |k| try gui.feed(k);
}

/// What a terminal would make of a key.
fn toKey(symbol: Keymap.Symbol, latin: ?u21, m: Keymap.Modifiers) ?input.Key {
    if (m.alt or m.super) return null;
    return switch (symbol) {
        .backspace => input.backspace,
        .tab => if (m.shift) null else '\t',
        .enter => input.enter,
        .escape => input.esc,
        .delete => input.delete,
        .home => input.home,
        .end => input.end,
        .page_up => input.page_up,
        .page_down => input.page_down,
        .up => input.up,
        .down => input.down,
        .left => input.left,
        .right => input.right,
        else => {
            const cp = symbol.character() orelse return null;
            if (!m.control) return cp;
            const c = if (cp < 0x80) cp else latin orelse return null;
            return switch (c) {
                'h', 'H' => input.backspace,
                'A'...'G', 'I'...'_', 'a'...'g', 'i'...'z' => c & 0x1f,
                else => null,
            };
        },
    };
}

fn zoom(gui: *Gui, size: f32) !void {
    gui.font_size = std.math.clamp(size, 4, 72);
    try gui.resize();
}

fn scroll(gui: *Gui, clicks: f32, pixels: f32) !void {
    const scale = @as(f32, @floatFromInt(gui.window.scale)) / 120;
    gui.scroll_rest += if (clicks != 0)
        clicks * config.lines_per_wheel_click
    else
        pixels * scale / @as(f32, @floatFromInt(gui.library.metrics.height));
    const lines: isize = @intFromFloat(std.math.clamp(@trunc(gui.scroll_rest), -1000, 1000));
    gui.scroll_rest -= @floatFromInt(lines);
    for (0..@abs(lines)) |_| try gui.feed(if (lines < 0) input.up else input.down);
}

// Copying and pasting

/// Whatever the editor copies is also for other programs.
fn shareCopied(gui: *Gui) !void {
    const ed = gui.ed;
    if (gui.copied == ed.copy_count) return;
    gui.copied = ed.copy_count;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gui.gpa);
    try text.appendSlice(gui.gpa, ed.register.items);
    if (ed.register_linewise) try text.append(gui.gpa, '\n');
    try gui.window.copy(.clipboard, text.items);
}

fn paste(gui: *Gui, which: wayland.Selection) !void {
    if (gui.pasting != null) return;
    if (try gui.window.paste(which)) |fd| gui.pasting = .{ .fd = fd };
}

fn continuePaste(gui: *Gui) !void {
    const p = &gui.pasting.?;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(p.fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return,
            else => break,
        }
        if (rc == 0 or p.text.items.len > max_paste) break;
        try p.text.appendSlice(gui.gpa, buf[0..rc]);
    }
    defer gui.endPaste();
    try gui.feed(input.paste_start);
    var i: usize = 0;
    while (i < p.text.items.len) {
        const c = display.charAt(p.text.items[i..], 0);
        i += c.len;
        if (c.cp) |cp| try gui.feed(cp);
    }
    try gui.feed(input.paste_end);
}

fn endPaste(gui: *Gui) void {
    const p = &gui.pasting.?;
    _ = linux.close(p.fd);
    p.text.deinit(gui.gpa);
    gui.pasting = null;
}

fn continueTransfer(gui: *Gui, i: usize) void {
    const t = &gui.sending.items[i];
    while (t.sent < t.text.len) {
        const rc = linux.write(t.fd, t.text[t.sent..].ptr, t.text.len - t.sent);
        switch (linux.errno(rc)) {
            .SUCCESS => t.sent += rc,
            .INTR => {},
            .AGAIN => return,
            else => break,
        }
    }
    gui.endTransfer(gui.sending.swapRemove(i));
}

fn endTransfer(gui: *Gui, t: Transfer) void {
    _ = linux.close(t.fd);
    gui.gpa.free(t.text);
}

test toKey {
    const expectEqual = std.testing.expectEqual;
    try expectEqual('a', toKey(@fromBackingInt('a'), 'a', .{}));
    try expectEqual(input.ctrl('r'), toKey(@fromBackingInt('r'), 'r', .{ .control = true }));
    try expectEqual(input.esc, toKey(@fromBackingInt('['), '[', .{ .control = true }));
    // On a Cyrillic layout.
    try expectEqual('к', toKey(@fromBackingInt('к'), 'r', .{}));
    try expectEqual(input.ctrl('r'), toKey(@fromBackingInt('к'), 'r', .{ .control = true }));
    try expectEqual(null, toKey(@fromBackingInt('a'), 'a', .{ .alt = true }));
    try expectEqual(null, toKey(.shift_left, null, .{ .shift = true }));
}
