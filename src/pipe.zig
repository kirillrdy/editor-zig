const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Progress = enum { data, would_block, closed };

pub fn setNonBlocking(fd: posix.fd_t) !void {
    const flags = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(flags) != .SUCCESS) return error.Unexpected;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    const rc = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(flags)) | nonblock);
    if (posix.errno(rc) != .SUCCESS) return error.Unexpected;
}

pub fn read(gpa: Allocator, io: Io, file: Io.File, list: *std.ArrayList(u8)) Allocator.Error!Progress {
    try list.ensureUnusedCapacity(gpa, 64 * 1024);
    list.items.len += file.readStreaming(io, &.{list.unusedCapacitySlice()}) catch |err| return switch (err) {
        error.WouldBlock => .would_block,
        else => .closed,
    };
    return .data;
}
