const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Keymap = @import("Keymap.zig");

pub const is_macos = builtin.os.tag == .macos;

const native = if (is_macos) @import("cocoa.zig") else @import("wayland.zig");

pub const Window = native.Window;
pub const Buffer = native.Buffer;
pub const explain = native.explain;

pub const Event = union(enum) {
    resize,
    frame,
    close,
    focus: bool,
    keymap: Keymap,
    modifiers: struct { active: Keymap.Modifiers, layout: u32 },
    key: struct { code: u32, pressed: bool },
    pointer: struct { x: f32, y: f32 },
    pointer_left,
    button: struct { code: u32, pressed: bool },
    scroll: struct { clicks: f32, pixels: f32 },
    open: []const u8,
    send: struct { fd: posix.fd_t, selection: Selection },
};

pub const Selection = enum(u1) { clipboard, primary };

pub const Cursor = enum(u32) { pointer = 4, text = 9 };

pub const Redraw = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) anyerror!void,
};
