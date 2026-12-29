const std = @import("std");
const Keymap = @import("Keymap.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

const Event = platform.Event;
const Selection = platform.Selection;
const Cursor = platform.Cursor;

pub const Buffer = struct {
    id: u32,
    memory: []align(std.heap.page_size_min) u8,
    width: usize,
    height: usize,
    busy: bool = false,
    rows: std.ArrayList(u64) = .empty,

    pub fn pixels(b: *Buffer) []u32 {
        return @ptrCast(b.memory);
    }

    pub fn stride(b: *const Buffer) usize {
        return b.width;
    }
};

pub fn explain(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NoWaylandDisplay => "cannot connect to a Wayland compositor",
        error.UnsupportedCompositor => "the compositor lacks xdg_wm_base",
        error.WaylandDisconnected => "the compositor closed the connection",
        else => null,
    };
}

const text_types = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT" };

const Offer = struct { id: u32, text_type: ?usize = null };

const SelectionState = struct {
    manager: u32 = 0,
    device: u32 = 0,
    source: u32 = 0,
    offer: ?Offer = null,
    announced: ?Offer = null,
    copied: []const u8 = "",
};

const Display = struct {
    const Request = enum(u16) { sync, get_registry };
    const Event = enum(u16) { @"error", delete_id, _ };
};

const Registry = struct {
    const Request = enum(u16) { bind };
    const Event = enum(u16) { global, global_remove, _ };
};

const Compositor = struct {
    const Request = enum(u16) { create_surface };
};

const Shm = struct {
    const Request = enum(u16) { create_pool };
};

const ShmPool = struct {
    const Request = enum(u16) { create_buffer, destroy };
};

const WlBuffer = struct {
    const Request = enum(u16) { destroy };
};

const Surface = struct {
    const Request = enum(u16) { destroy, attach, damage, frame, set_opaque_region, set_input_region, commit, set_buffer_transform, set_buffer_scale, damage_buffer };
    const Event = enum(u16) { enter, leave, preferred_buffer_scale, _ };
};

const WmBase = struct {
    const Request = enum(u16) { destroy, create_positioner, get_xdg_surface, pong };
};

const XdgSurface = struct {
    const Request = enum(u16) { destroy, get_toplevel, get_popup, set_window_geometry, ack_configure };
};

const Toplevel = struct {
    const Request = enum(u16) { destroy, set_parent, set_title, set_app_id };
    const Event = enum(u16) { configure, close, _ };
};

const DecorationManager = struct {
    const Request = enum(u16) { destroy, get_toplevel_decoration };
};

const Decoration = struct {
    const Request = enum(u16) { destroy, set_mode };
};

const ScaleManager = struct {
    const Request = enum(u16) { destroy, get_fractional_scale };
};

const Viewporter = struct {
    const Request = enum(u16) { destroy, get_viewport };
};

const Viewport = struct {
    const Request = enum(u16) { destroy, set_source, set_destination };
};

const CursorManager = struct {
    const Request = enum(u16) { destroy, get_pointer };
};

const CursorDevice = struct {
    const Request = enum(u16) { destroy, set_shape };
};

const Seat = struct {
    const Request = enum(u16) { get_pointer, get_keyboard };
    const Event = enum(u16) { capabilities, name, _ };
};

const Pointer = struct {
    const Request = enum(u16) { set_cursor, release };
    const Event = enum(u16) { enter, leave, motion, button, axis, frame, axis_source, axis_stop, axis_discrete, axis_value120, _ };
};

const Keyboard = struct {
    const Request = enum(u16) { release };
    const Event = enum(u16) { keymap, enter, leave, key, modifiers, repeat_info, _ };
};

const SelectionManager = struct {
    const Request = enum(u16) { create_source, get_device };
};

const SelectionSource = struct {
    const Request = enum(u16) { offer, destroy };
};

const SelectionOffer = struct {
    const Event = enum(u16) { offer, _ };
};

const DataDevice = struct {
    const Request = enum(u16) { start_drag, set_selection };
    const Event = enum(u16) { data_offer, enter, leave, motion, drop, selection };
};

const DataSource = struct {
    const Event = enum(u16) { target, send, cancelled };
};

const DataOffer = struct {
    const Request = enum(u16) { accept, receive, destroy };
};

const PrimaryDevice = struct {
    const Request = enum(u16) { set_selection };
    const Event = enum(u16) { data_offer, selection };
};

const PrimarySource = struct {
    const Event = enum(u16) { send, cancelled };
};

const PrimaryOffer = struct {
    const Request = enum(u16) { receive, destroy };
};

const SelectionOpcodes = struct {
    set_selection: u16,
    receive: u16,
    destroy_offer: u16,
    data_offer: u16,
    selection: u16,
    send: u16,
    cancelled: u16,

    fn of(selection: Selection) SelectionOpcodes {
        return switch (selection) {
            .clipboard => .from(DataDevice, DataSource, DataOffer),
            .primary => .from(PrimaryDevice, PrimarySource, PrimaryOffer),
        };
    }

    fn from(Device: type, Source: type, OfferType: type) SelectionOpcodes {
        return .{
            .set_selection = @backingInt(Device.Request.set_selection),
            .receive = @backingInt(OfferType.Request.receive),
            .destroy_offer = @backingInt(OfferType.Request.destroy),
            .data_offer = @backingInt(Device.Event.data_offer),
            .selection = @backingInt(Device.Event.selection),
            .send = @backingInt(Source.Event.send),
            .cancelled = @backingInt(Source.Event.cancelled),
        };
    }
};

pub const Window = struct {
    gpa: Allocator,
    fd: posix.fd_t,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(posix.fd_t) = .empty,
    in: std.ArrayList(u8) = .empty,
    in_fds: std.ArrayList(posix.fd_t) = .empty,
    events: std.ArrayList(Event) = .empty,

    next_id: u32 = 2,
    free_ids: std.ArrayList(u32) = .empty,
    registry: u32 = 0,
    sync: u32 = 0,
    compositor: u32 = 0,
    shm: u32 = 0,
    wm_base: u32 = 0,
    seat: u32 = 0,
    seat_version: u32 = 0,
    decoration_manager: u32 = 0,
    cursor_manager: u32 = 0,
    scale_manager: u32 = 0,
    viewporter: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    fractional_scale: u32 = 0,
    viewport: u32 = 0,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    cursor_device: u32 = 0,
    enter_serial: ?u32 = null,
    cursor: ?Cursor = null,
    frame_callback: u32 = 0,

    buffers: std.ArrayList(*Buffer) = .empty,
    width: u32,
    height: u32,
    pending_width: u32 = 0,
    pending_height: u32 = 0,
    scale: u32 = 120,
    configured: bool = false,
    closed: bool = false,

    repeat_rate: u32 = 25,
    repeat_delay: u32 = 600,
    serial: u32 = 0,
    axis_pixels: f32 = 0,
    axis_clicks: f32 = 0,
    selections: [2]SelectionState = @splat(.{}),

    const display = 1;

    pub fn open(gpa: Allocator, environ: *const std.process.Environ.Map, app_id: []const u8, width: u32, height: u32) !*Window {
        const w = try gpa.create(Window);
        w.* = .{ .gpa = gpa, .fd = -1, .width = width, .height = height };
        errdefer w.close();
        w.fd = try connect(environ);

        w.registry = w.newId();
        try w.request(display, Display.Request.get_registry, .{w.registry});
        try w.roundtrip();
        if (w.compositor == 0 or w.shm == 0 or w.wm_base == 0) return error.UnsupportedCompositor;

        w.surface = try w.create(w.compositor, Compositor.Request.create_surface, .{});
        w.xdg_surface = try w.create(w.wm_base, WmBase.Request.get_xdg_surface, .{w.surface});
        w.toplevel = try w.create(w.xdg_surface, XdgSurface.Request.get_toplevel, .{});
        try w.request(w.toplevel, Toplevel.Request.set_app_id, .{app_id});
        try w.setTitle(app_id);
        if (w.decoration_manager != 0) {
            const decoration = try w.create(w.decoration_manager, DecorationManager.Request.get_toplevel_decoration, .{w.toplevel});
            try w.request(decoration, Decoration.Request.set_mode, .{@as(u32, 2)});
        }
        if (w.scale_manager != 0 and w.viewporter != 0) {
            w.fractional_scale = try w.create(w.scale_manager, ScaleManager.Request.get_fractional_scale, .{w.surface});
            w.viewport = try w.create(w.viewporter, Viewporter.Request.get_viewport, .{w.surface});
        }
        for ([_]Selection{ .clipboard, .primary }) |s| {
            const state = &w.selections[@backingInt(s)];
            if (state.manager != 0 and w.seat != 0) state.device = try w.create(state.manager, SelectionManager.Request.get_device, .{w.seat});
        }
        try w.request(w.surface, Surface.Request.commit, .{});
        while (!w.configured) try w.wait();
        return w;
    }

    fn connect(environ: *const std.process.Environ.Map) !posix.fd_t {
        if (environ.get("WAYLAND_SOCKET")) |number| return std.fmt.parseInt(posix.fd_t, number, 10) catch error.NoWaylandDisplay;
        const name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        const room = address.path[0 .. address.path.len - 1];
        _ = if (std.mem.startsWith(u8, name, "/"))
            std.fmt.bufPrint(room, "{s}", .{name}) catch return error.NoWaylandDisplay
        else
            std.fmt.bufPrint(room, "{s}/{s}", .{ environ.get("XDG_RUNTIME_DIR") orelse return error.NoWaylandDisplay, name }) catch
                return error.NoWaylandDisplay;
        const opened = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(opened) != .SUCCESS) return error.NoWaylandDisplay;
        const fd: posix.fd_t = @intCast(opened);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.connect(fd, &address, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.NoWaylandDisplay;
        return fd;
    }

    pub fn close(w: *Window) void {
        if (w.fd >= 0) _ = linux.close(w.fd);
        for (w.buffers.items) |b| w.freeBuffer(b);
        for (w.in_fds.items) |fd| _ = linux.close(fd);
        for (w.out_fds.items) |fd| _ = linux.close(fd);
        for (w.selections) |s| w.gpa.free(s.copied);
        for (w.events.items) |*event| if (event.* == .keymap) event.keymap.deinit();
        w.buffers.deinit(w.gpa);
        w.out.deinit(w.gpa);
        w.out_fds.deinit(w.gpa);
        w.in.deinit(w.gpa);
        w.in_fds.deinit(w.gpa);
        w.events.deinit(w.gpa);
        w.free_ids.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        var len: usize = @min(title.len, 512);
        while (len > 0 and len < title.len and title[len] & 0xC0 == 0x80) len -= 1;
        const text = title[0..len];
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return;
        try w.request(w.toplevel, Toplevel.Request.set_title, .{text});
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        const serial = w.enter_serial orelse return;
        if (w.cursor_device == 0 or w.cursor == cursor) return;
        try w.request(w.cursor_device, CursorDevice.Request.set_shape, .{ serial, @as(u32, @backingInt(cursor)) });
        w.cursor = cursor;
    }

    pub fn pixelSize(w: *const Window) [2]usize {
        return .{ w.toPixels(w.width), w.toPixels(w.height) };
    }

    fn toPixels(w: *const Window, v: u32) usize {
        return @max(1, (v * w.scale + 60) / 120);
    }

    pub fn acquire(w: *Window) !?*Buffer {
        if (w.frame_callback != 0) return null;
        const width, const height = w.pixelSize();
        var i: usize = 0;
        while (i < w.buffers.items.len) {
            const b = w.buffers.items[i];
            if (b.busy) {
                i += 1;
            } else if (b.width == width and b.height == height) {
                return b;
            } else {
                try w.request(b.id, WlBuffer.Request.destroy, .{});
                _ = w.buffers.swapRemove(i);
                w.freeBuffer(b);
            }
        }
        if (w.buffers.items.len >= 4) return null;
        return try w.createBuffer(width, height);
    }

    fn freeBuffer(w: *Window, b: *Buffer) void {
        posix.munmap(b.memory);
        b.rows.deinit(w.gpa);
        w.gpa.destroy(b);
    }

    fn createBuffer(w: *Window, width: usize, height: usize) !*Buffer {
        const stride = width * 4;
        const size = stride * height;
        if (size > std.math.maxInt(i32)) return error.WindowTooLarge;
        const opened = linux.memfd_create("terminal-frame", linux.MFD.CLOEXEC);
        if (linux.errno(opened) != .SUCCESS) return error.OutOfMemory;
        const fd: posix.fd_t = @intCast(opened);
        w.out_fds.append(w.gpa, fd) catch |err| {
            _ = linux.close(fd);
            return err;
        };
        if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.OutOfMemory;
        const memory = try posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer posix.munmap(memory);
        const pool = try w.create(w.shm, Shm.Request.create_pool, .{@as(u32, @intCast(size))});
        const xrgb = 1;
        const id = try w.create(pool, ShmPool.Request.create_buffer, .{ @as(u32, 0), @as(u32, @intCast(width)), @as(u32, @intCast(height)), @as(u32, @intCast(stride)), @as(u32, xrgb) });
        try w.request(pool, ShmPool.Request.destroy, .{});
        const b = try w.gpa.create(Buffer);
        errdefer w.gpa.destroy(b);
        b.* = .{ .id = id, .memory = memory, .width = width, .height = height };
        try w.buffers.append(w.gpa, b);
        return b;
    }

    pub fn present(w: *Window, b: *Buffer, top: usize, bottom: usize) !void {
        b.busy = true;
        if (w.viewport != 0) {
            try w.request(w.viewport, Viewport.Request.set_destination, .{ w.width, w.height });
        } else try w.request(w.surface, Surface.Request.set_buffer_scale, .{w.scale / 120});
        try w.request(w.surface, Surface.Request.attach, .{ b.id, @as(u32, 0), @as(u32, 0) });
        try w.request(w.surface, Surface.Request.damage_buffer, .{ @as(u32, 0), @as(u32, @intCast(top)), @as(u32, @intCast(b.width)), @as(u32, @intCast(bottom - top)) });
        w.frame_callback = try w.create(w.surface, Surface.Request.frame, .{});
        try w.request(w.surface, Surface.Request.commit, .{});
    }

    pub fn copy(w: *Window, which: Selection, text: []const u8) !void {
        const s = &w.selections[@backingInt(which)];
        if (s.device == 0) return;
        const owned = try w.gpa.dupe(u8, text);
        w.gpa.free(s.copied);
        s.copied = owned;
        const r = SelectionOpcodes.of(which);
        if (s.source != 0) try w.request(s.source, SelectionSource.Request.destroy, .{});
        s.source = try w.create(s.manager, SelectionManager.Request.create_source, .{});
        for (text_types) |t| try w.request(s.source, SelectionSource.Request.offer, .{t});
        try w.send(s.device, r.set_selection, .{ s.source, w.serial });
    }

    pub fn copied(w: *const Window, which: Selection) []const u8 {
        return w.selections[@backingInt(which)].copied;
    }

    pub fn paste(w: *Window, which: Selection) !?posix.fd_t {
        const s = &w.selections[@backingInt(which)];
        const offer = s.offer orelse return null;
        const text_type = offer.text_type orelse return null;
        var pipe: [2]posix.fd_t = undefined;
        if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return null;
        errdefer _ = linux.close(pipe[0]);
        w.out_fds.append(w.gpa, pipe[1]) catch |err| {
            _ = linux.close(pipe[1]);
            return err;
        };
        try w.send(offer.id, SelectionOpcodes.of(which).receive, .{text_types[text_type]});
        return pipe[0];
    }

    fn newId(w: *Window) u32 {
        if (w.free_ids.pop()) |id| return id;
        defer w.next_id += 1;
        return w.next_id;
    }

    fn create(w: *Window, object: u32, opcode: anytype, args: anytype) !u32 {
        const id = w.newId();
        try w.request(object, opcode, .{id} ++ args);
        return id;
    }

    fn request(w: *Window, object: u32, opcode: anytype, args: anytype) !void {
        try w.send(object, @backingInt(opcode), args);
    }

    fn send(w: *Window, object: u32, opcode: u16, args: anytype) !void {
        const start = w.out.items.len;
        errdefer w.out.shrinkRetainingCapacity(start);
        try w.word(object);
        try w.word(0);
        inline for (args) |arg| switch (@TypeOf(arg)) {
            u32 => try w.word(arg),
            []const u8 => {
                try w.word(@intCast(arg.len + 1));
                try w.out.appendSlice(w.gpa, arg);
                try w.out.appendNTimes(w.gpa, 0, 4 - arg.len % 4);
            },
            else => |T| @compileError("unsupported argument type " ++ @typeName(T)),
        };
        const size: u32 = @intCast(w.out.items.len - start);
        std.debug.assert(size <= 4096);
        std.mem.writeInt(u32, w.out.items[start + 4 ..][0..4], size << 16 | opcode, .native);
    }

    fn word(w: *Window, value: u32) !void {
        try w.out.appendSlice(w.gpa, std.mem.asBytes(&value));
    }

    const max_fds = 28;

    fn flush(w: *Window) !void {
        var sent: usize = 0;
        while (sent < w.out.items.len) {
            const fds = w.out_fds.items[0..@min(w.out_fds.items.len, max_fds)];
            var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            const header: *linux.cmsghdr = @ptrCast(&control);
            header.* = .{ .len = Io.net.cmsg.len(fds.len * 4), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * 4], std.mem.sliceAsBytes(fds));
            const rest = w.out.items[sent..];
            const iov: [1]posix.iovec_const = .{.{ .base = rest.ptr, .len = rest.len }};
            const message: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = if (fds.len > 0) &control else null,
                .controllen = if (fds.len > 0) Io.net.cmsg.space(fds.len * 4) else 0,
                .flags = 0,
            };
            const rc = linux.sendmsg(w.fd, &message, linux.MSG.NOSIGNAL);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    sent += rc;
                    for (fds) |fd| _ = linux.close(fd);
                    w.out_fds.replaceRangeAssumeCapacity(0, fds.len, &.{});
                },
                .INTR => {},
                else => return error.WaylandDisconnected,
            }
        }
        w.out.clearRetainingCapacity();
    }

    fn roundtrip(w: *Window) !void {
        w.sync = try w.create(display, Display.Request.sync, .{});
        while (w.sync != 0) try w.wait();
    }

    fn wait(w: *Window) !void {
        try w.flush();
        var poll = [_]posix.pollfd{.{ .fd = w.fd, .events = posix.POLL.IN }};
        _ = try posix.poll(&poll, -1);
        try w.receive();
    }

    pub fn waitForEvents(w: *Window, polls: []posix.pollfd, timeout_ms: i32, _: platform.Redraw) !void {
        try w.flush();
        polls[0] = .{ .fd = w.fd, .events = posix.POLL.IN, .revents = 0 };
        _ = try posix.poll(polls, timeout_ms);
        if (polls[0].revents != 0) try w.receive();
    }

    fn receive(w: *Window) !void {
        try w.in.ensureUnusedCapacity(w.gpa, 16 * 1024);
        const space = w.in.unusedCapacitySlice();
        var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov: [1]posix.iovec = .{.{ .base = space.ptr, .len = space.len }};
        var message: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const rc = linux.recvmsg(w.fd, &message, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return,
            else => return error.WaylandDisconnected,
        }
        if (rc == 0) return error.WaylandDisconnected;
        w.in.items.len += rc;
        var it: Io.net.cmsg.Iterator = .{ .control = @alignCast(control[0..message.controllen]) };
        while (it.next()) |m| {
            if (m.header.level != linux.SOL.SOCKET or m.header.type != linux.SCM.RIGHTS) continue;
            for (0..m.data.len / 4) |i| {
                try w.in_fds.append(w.gpa, std.mem.readInt(i32, m.data[i * 4 ..][0..4], .native));
            }
        }

        var pos: usize = 0;
        while (w.in.items.len - pos >= 8) {
            const head = w.in.items[pos..][0..8];
            const object = std.mem.readInt(u32, head[0..4], .native);
            const second = std.mem.readInt(u32, head[4..8], .native);
            const size = second >> 16;
            if (size < 8) return error.WaylandProtocol;
            if (w.in.items.len - pos < size) break;
            var args: Args = .{ .bytes = w.in.items[pos + 8 .. pos + size] };
            try w.dispatch(object, @truncate(second), &args);
            pos += size;
        }
        w.in.replaceRangeAssumeCapacity(0, pos, &.{});
    }

    const Args = struct {
        bytes: []const u8,

        fn uint(a: *Args) !u32 {
            if (a.bytes.len < 4) return error.WaylandProtocol;
            defer a.bytes = a.bytes[4..];
            return std.mem.readInt(u32, a.bytes[0..4], .native);
        }
        fn int(a: *Args) !i32 {
            return @bitCast(try a.uint());
        }
        fn fixed(a: *Args) !f32 {
            return @as(f32, @floatFromInt(try a.int())) / 256;
        }
        fn string(a: *Args) ![]const u8 {
            const len = try a.uint();
            const padded = std.mem.alignForward(usize, len, 4);
            if (len == 0 or padded > a.bytes.len) return error.WaylandProtocol;
            defer a.bytes = a.bytes[padded..];
            return a.bytes[0 .. len - 1];
        }
    };

    fn takeFd(w: *Window) !posix.fd_t {
        if (w.in_fds.items.len == 0) return error.WaylandProtocol;
        return w.in_fds.orderedRemove(0);
    }

    fn emit(w: *Window, event: Event) !void {
        try w.events.append(w.gpa, event);
    }

    fn dispatch(w: *Window, object: u32, opcode: u16, args: *Args) !void {
        if (object == 0) return error.WaylandProtocol;
        if (object == display) switch (@as(Display.Event, @fromBackingInt(opcode))) {
            .@"error" => {
                const id = try args.uint();
                const code = try args.uint();
                std.log.err("wayland: object {d}, code {d}: {s}", .{ id, code, try args.string() });
                return error.WaylandProtocol;
            },
            .delete_id => try w.free_ids.append(w.gpa, try args.uint()),
            else => {},
        } else if (object == w.registry) {
            if (opcode == @backingInt(Registry.Event.global)) try w.global(args);
        } else if (object == w.sync) {
            w.sync = 0;
        } else if (object == w.frame_callback) {
            w.frame_callback = 0;
            try w.emit(.frame);
        } else if (object == w.wm_base) {
            try w.request(w.wm_base, WmBase.Request.pong, .{try args.uint()});
        } else if (object == w.toplevel) switch (@as(Toplevel.Event, @fromBackingInt(opcode))) {
            .configure => {
                w.pending_width = try args.uint();
                w.pending_height = try args.uint();
            },
            .close => try w.emit(.close),
            else => {},
        } else if (object == w.xdg_surface) {
            try w.request(w.xdg_surface, XdgSurface.Request.ack_configure, .{try args.uint()});
            const width = if (w.pending_width == 0) w.width else w.pending_width;
            const height = if (w.pending_height == 0) w.height else w.pending_height;
            if (!w.configured or width != w.width or height != w.height) {
                w.width = width;
                w.height = height;
                w.configured = true;
                try w.emit(.resize);
            }
        } else if (object == w.surface) {
            if (opcode == @backingInt(Surface.Event.preferred_buffer_scale) and w.fractional_scale == 0) try w.setScale(try args.uint() *| 120);
        } else if (object == w.fractional_scale) {
            try w.setScale(try args.uint());
        } else if (object == w.seat) {
            if (opcode == @backingInt(Seat.Event.capabilities)) try w.seatCapabilities(try args.uint());
        } else if (object == w.pointer) {
            try w.pointerEvent(opcode, args);
        } else if (object == w.keyboard) {
            try w.keyboardEvent(opcode, args);
        } else if (!try w.selectionEvent(object, opcode, args)) {
            for (w.buffers.items) |b| if (b.id == object) {
                b.busy = false;
                try w.emit(.frame);
            };
        }
    }

    fn global(w: *Window, args: *Args) !void {
        const name = try args.uint();
        const interface = try args.string();
        const version = try args.uint();
        const Known = struct { []const u8, *u32, u32, u32 };
        for ([_]Known{
            .{ "wl_compositor", &w.compositor, 4, 6 },
            .{ "wl_shm", &w.shm, 1, 1 },
            .{ "xdg_wm_base", &w.wm_base, 1, 1 },
            .{ "wl_seat", &w.seat, 1, 8 },
            .{ "wl_data_device_manager", &w.selections[0].manager, 1, 1 },
            .{ "zwp_primary_selection_device_manager_v1", &w.selections[1].manager, 1, 1 },
            .{ "zxdg_decoration_manager_v1", &w.decoration_manager, 1, 1 },
            .{ "wp_cursor_shape_manager_v1", &w.cursor_manager, 1, 1 },
            .{ "wp_fractional_scale_manager_v1", &w.scale_manager, 1, 1 },
            .{ "wp_viewporter", &w.viewporter, 1, 1 },
        }) |known| {
            const wanted, const id, const min_version, const max_version = known;
            if (!std.mem.eql(u8, interface, wanted) or id.* != 0 or version < min_version) continue;
            const bound = @min(version, max_version);
            if (id == &w.seat) w.seat_version = bound;
            id.* = w.newId();
            try w.request(w.registry, Registry.Request.bind, .{ name, wanted, bound, id.* });
        }
    }

    fn setScale(w: *Window, scale: u32) !void {
        const clamped = std.math.clamp(scale, 60, 8 * 120);
        if (clamped == w.scale) return;
        w.scale = clamped;
        try w.emit(.resize);
    }

    fn seatCapabilities(w: *Window, capabilities: u32) !void {
        const has_pointer = capabilities & 1 != 0;
        const has_keyboard = capabilities & 2 != 0;
        if (has_pointer and w.pointer == 0) {
            w.pointer = try w.create(w.seat, Seat.Request.get_pointer, .{});
            if (w.cursor_manager != 0) w.cursor_device = try w.create(w.cursor_manager, CursorManager.Request.get_pointer, .{w.pointer});
        }
        if (!has_pointer and w.pointer != 0) {
            if (w.cursor_device != 0) try w.request(w.cursor_device, CursorDevice.Request.destroy, .{});
            if (w.seat_version >= 3) try w.request(w.pointer, Pointer.Request.release, .{});
            w.cursor_device = 0;
            w.enter_serial = null;
            w.pointer = 0;
        }
        if (has_keyboard and w.keyboard == 0) w.keyboard = try w.create(w.seat, Seat.Request.get_keyboard, .{});
        if (!has_keyboard and w.keyboard != 0) {
            if (w.seat_version >= 3) try w.request(w.keyboard, Keyboard.Request.release, .{});
            w.keyboard = 0;
            try w.emit(.{ .focus = false });
        }
    }

    fn pointerEvent(w: *Window, opcode: u16, args: *Args) !void {
        const event: Pointer.Event = @fromBackingInt(opcode);
        switch (event) {
            .enter => {
                w.enter_serial = try args.uint();
                w.cursor = null;
                _ = try args.uint();
                try w.emit(.{ .pointer = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            .leave => {
                w.enter_serial = null;
                try w.emit(.pointer_left);
            },
            .motion => {
                _ = try args.uint();
                try w.emit(.{ .pointer = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            .button => {
                w.serial = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                try w.emit(.{ .button = .{ .code = code, .pressed = try args.uint() == 1 } });
            },
            .axis => {
                _ = try args.uint();
                const vertical = try args.uint() == 0;
                const value = try args.fixed();
                if (vertical) w.axis_pixels += value;
                if (w.seat_version < 5) try w.scrollFrame();
            },
            .frame => try w.scrollFrame(),
            .axis_discrete, .axis_value120 => {
                const vertical = try args.uint() == 0;
                const value: f32 = @floatFromInt(try args.int());
                if (vertical) w.axis_clicks += if (event == .axis_value120) value / 120 else value;
            },
            else => {},
        }
    }

    fn scrollFrame(w: *Window) !void {
        if (w.axis_pixels != 0 or w.axis_clicks != 0) try w.emit(.{ .scroll = .{ .clicks = w.axis_clicks, .pixels = w.axis_pixels } });
        w.axis_pixels = 0;
        w.axis_clicks = 0;
    }

    fn keyboardEvent(w: *Window, opcode: u16, args: *Args) !void {
        switch (@as(Keyboard.Event, @fromBackingInt(opcode))) {
            .keymap => {
                const format = try args.uint();
                const fd = try w.takeFd();
                defer _ = linux.close(fd);
                const size = try args.uint();
                if (format != 1 or size == 0) return;
                const text = posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch return;
                defer posix.munmap(text);
                var keymap = Keymap.parse(w.gpa, std.mem.sliceTo(text, 0)) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.InvalidKeymap => return std.log.warn("cannot read the keyboard layout", .{}),
                };
                errdefer keymap.deinit();
                try w.emit(.{ .keymap = keymap });
            },
            .enter => {
                w.serial = try args.uint();
                try w.emit(.{ .focus = true });
            },
            .leave => try w.emit(.{ .focus = false }),
            .key => {
                w.serial = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                const state = try args.uint();
                if (state <= 1) try w.emit(.{ .key = .{ .code = code +| 8, .pressed = state == 1 } });
            },
            .modifiers => {
                _ = try args.uint();
                const active = try args.uint() | try args.uint() | try args.uint();
                try w.emit(.{ .modifiers = .{ .active = @bitCast(@as(u8, @truncate(active))), .layout = try args.uint() } });
            },
            .repeat_info => {
                w.repeat_rate = @intCast(@max(0, try args.int()));
                w.repeat_delay = @intCast(@max(0, try args.int()));
            },
            else => {},
        }
    }

    fn selectionEvent(w: *Window, object: u32, opcode: u16, args: *Args) !bool {
        for (&w.selections, [_]Selection{ .clipboard, .primary }) |*s, which| {
            const r = SelectionOpcodes.of(which);
            if (object == s.device) {
                if (opcode == r.data_offer) {
                    if (s.announced) |old| try w.send(old.id, r.destroy_offer, .{});
                    s.announced = .{ .id = try args.uint() };
                } else if (opcode == r.selection) {
                    const id = try args.uint();
                    if (s.offer) |old| if (old.id != id) try w.send(old.id, r.destroy_offer, .{});
                    s.offer = null;
                    if (s.announced) |a| if (a.id == id) {
                        s.offer = a;
                        s.announced = null;
                    };
                }
                return true;
            }
            if (object == s.source) {
                if (opcode == r.send) {
                    try w.emit(.{ .send = .{ .fd = try w.takeFd(), .selection = which } });
                } else if (opcode == r.cancelled) {
                    try w.request(s.source, SelectionSource.Request.destroy, .{});
                    s.source = 0;
                }
                return true;
            }
            for ([_]*?Offer{ &s.announced, &s.offer }) |slot| if (slot.*) |*offer| if (offer.id == object) {
                if (opcode != @backingInt(SelectionOffer.Event.offer)) return true;
                const mime = try args.string();
                for (text_types, 0..) |t, i| {
                    if (std.mem.eql(u8, t, mime)) offer.text_type = @min(i, offer.text_type orelse i);
                }
                return true;
            };
        }
        return false;
    }
};
