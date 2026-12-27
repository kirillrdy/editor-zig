//! Turns raw terminal bytes into keys.
const std = @import("std");

/// A key is a Unicode codepoint, or one of the constants below, which sit
/// above the Unicode range.
pub const Key = u21;

pub const none: Key = 0x110000;
pub const up: Key = 0x110001;
pub const down: Key = 0x110002;
pub const left: Key = 0x110003;
pub const right: Key = 0x110004;
pub const home: Key = 0x110005;
pub const end: Key = 0x110006;
pub const page_up: Key = 0x110007;
pub const page_down: Key = 0x110008;
pub const delete: Key = 0x110009;
/// Pasted text comes between these two.
pub const paste_start: Key = 0x11000a;
pub const paste_end: Key = 0x11000b;

pub const esc: Key = 0x1b;
pub const enter: Key = '\r';
pub const backspace: Key = 0x7f;

pub fn ctrl(comptime c: u8) Key {
    return c & 0x1f;
}

pub const Parsed = struct { key: Key, len: usize };

/// Parse one key from the front of `bytes`. Returns null if `bytes` could be
/// the start of a longer sequence, so the caller should wait for more input.
pub fn parse(bytes: []const u8) ?Parsed {
    if (bytes.len == 0) return null;
    if (bytes[0] == 0x1b) return parseEscape(bytes);

    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch
        return .{ .key = none, .len = 1 };
    if (bytes.len < len) return null;
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch
        return .{ .key = none, .len = 1 };
    return .{ .key = if (cp == 0x08) backspace else cp, .len = len };
}

fn parseEscape(bytes: []const u8) ?Parsed {
    if (bytes.len == 1) return null;
    switch (bytes[1]) {
        'O' => {
            if (bytes.len == 2) return null;
            const key = letterKey(bytes[2]);
            if (key != none) return .{ .key = key, .len = 3 };
        },
        '[' => {
            for (bytes[2..], 2..) |c, i| switch (c) {
                0x20...0x3f => {}, // parameter and intermediate bytes
                0x40...0x7e => return .{
                    .key = if (c == '~') tildeKey(bytes[2..i]) else letterKey(c),
                    .len = i + 1,
                },
                else => return .{ .key = esc, .len = 1 },
            };
            return null;
        },
        else => {},
    }
    return .{ .key = esc, .len = 1 };
}

fn letterKey(c: u8) Key {
    return switch (c) {
        'A' => up,
        'B' => down,
        'C' => right,
        'D' => left,
        'H' => home,
        'F' => end,
        else => none,
    };
}

fn tildeKey(params: []const u8) Key {
    const eql = std.mem.eql;
    if (eql(u8, params, "1") or eql(u8, params, "7")) return home;
    if (eql(u8, params, "4") or eql(u8, params, "8")) return end;
    if (eql(u8, params, "3")) return delete;
    if (eql(u8, params, "5")) return page_up;
    if (eql(u8, params, "6")) return page_down;
    if (eql(u8, params, "200")) return paste_start;
    if (eql(u8, params, "201")) return paste_end;
    return none;
}

test parse {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Parsed{ .key = 'a', .len = 1 }, parse("ab").?);
    try expectEqual(Parsed{ .key = 'é', .len = 2 }, parse("é").?);
    try expectEqual(Parsed{ .key = up, .len = 3 }, parse("\x1b[Ax").?);
    try expectEqual(Parsed{ .key = up, .len = 3 }, parse("\x1bOA").?);
    try expectEqual(Parsed{ .key = delete, .len = 4 }, parse("\x1b[3~").?);
    try expectEqual(Parsed{ .key = right, .len = 6 }, parse("\x1b[1;5C").?);
    try expectEqual(Parsed{ .key = esc, .len = 1 }, parse("\x1bj").?);
    try expectEqual(Parsed{ .key = none, .len = 1 }, parse("\xff").?);
    try expectEqual(null, parse("\x1b"));
    try expectEqual(null, parse("\x1b[1;"));
    try expectEqual(null, parse("\xc3"));
}
