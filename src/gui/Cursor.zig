//! Moves the cursor smoothly, like neovide does: each of its corners is on a
//! spring, and those in front are faster, which stretches it into a trail.
const Cursor = @This();

const std = @import("std");
const config = @import("config.zig");

/// Top left, top right, bottom right, bottom left.
corners: [4]Corner = @splat(.{}),
target: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
animating: bool = false,

/// In pixels.
pub const Rect = struct { x: f32, y: f32, width: f32, height: f32 };
pub const Point = [2]f32;

const Corner = struct {
    target: Point = .{ 0, 0 },
    springs: [2]Spring = @splat(.{}),
    /// Seconds until it arrives.
    time: f32 = 0,
};

/// Critically damped, so that it never goes too far.
const Spring = struct {
    /// How far it still has to go.
    distance: f32 = 0,
    velocity: f32 = 0,

    /// Returns whether it still moves.
    fn update(s: *Spring, dt: f32, time: f32) bool {
        if (time <= dt) {
            s.* = .{};
            return false;
        }
        // 2% of the way is left after `time`.
        const omega = 4 / time;
        const a = s.distance;
        const b = a * omega + s.velocity;
        const decay = @exp(-omega * dt);
        s.distance = (a + b * dt) * decay;
        s.velocity = decay * (b - (a + b * dt) * omega);
        if (@abs(s.distance) >= 0.1) return true;
        s.* = .{};
        return false;
    }
};

fn cornersOf(r: Rect) [4]Point {
    return .{
        .{ r.x, r.y },
        .{ r.x + r.width, r.y },
        .{ r.x + r.width, r.y + r.height },
        .{ r.x, r.y + r.height },
    };
}

/// Be there at once.
pub fn jump(c: *Cursor, target: Rect) void {
    c.target = target;
    c.animating = false;
    for (&c.corners, cornersOf(target)) |*corner, point| corner.* = .{ .target = point };
}

/// Start to move there. `cell` is the size of a character.
pub fn moveTo(c: *Cursor, target: Rect, cell: Point) void {
    if (std.meta.eql(target, c.target)) return;
    const dx = target.x - c.target.x;
    const dy = target.y - c.target.y;
    const is_short = @abs(dx) <= 2.01 * cell[0] and @abs(dy) < 0.01 * cell[1];
    c.target = target;
    c.animating = true;

    // How far each corner is to the front, from -1 to 1.
    var front: [4]f32 = undefined;
    var most: f32 = 0;
    for (&front, [4]Point{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |*f, side| {
        // In characters, or else the height would count for more.
        f.* = side[0] * dx / cell[0] + side[1] * dy / cell[1];
        most = @max(most, @abs(f.*));
    }
    for (&c.corners, cornersOf(target), front) |*corner, point, f| {
        const now = position(corner.*);
        corner.target = point;
        for (&corner.springs, point, now) |*spring, to, from| spring.distance = to - from;
        const lag = if (most > 0) (1 - f / most) / 2 else 1;
        corner.time = if (is_short)
            config.cursor_short_animation
        else
            config.cursor_animation * (1 - config.cursor_trail * (1 - lag));
    }
}

/// Go on for `dt` seconds.
pub fn update(c: *Cursor, dt: f32) void {
    c.animating = false;
    for (&c.corners) |*corner| for (&corner.springs) |*spring| {
        if (spring.update(dt, corner.time)) c.animating = true;
    };
}

fn position(corner: Corner) Point {
    return .{
        corner.target[0] - corner.springs[0].distance,
        corner.target[1] - corner.springs[1].distance,
    };
}

pub fn positions(c: *const Cursor) [4]Point {
    var result: [4]Point = undefined;
    for (&result, c.corners) |*point, corner| point.* = position(corner);
    return result;
}

test "a jump leaves a trail and arrives" {
    var c: Cursor = .{};
    c.jump(.{ .x = 0, .y = 0, .width = 10, .height = 20 });
    try std.testing.expect(!c.animating);
    c.moveTo(.{ .x = 500, .y = 0, .width = 10, .height = 20 }, .{ 10, 20 });
    var previous: f32 = 0;
    for (0..60) |frame| {
        c.update(1.0 / 60.0);
        const p = c.positions();
        // The front is there first; the back follows, and never overshoots.
        try std.testing.expectEqual(510, p[1][0]);
        try std.testing.expectEqual(p[0][0], p[3][0]);
        try std.testing.expect(p[0][0] >= previous and p[0][0] <= 500);
        for (p) |point| try std.testing.expect(point[1] == 0 or point[1] == 20);
        previous = p[0][0];
        if (frame == 1) try std.testing.expect(previous > 0 and previous < 400);
        if (!c.animating) {
            try std.testing.expectEqual(500, previous);
            try std.testing.expect(frame > 5 and frame < 30);
            return;
        }
    }
    return error.TestNeverArrives;
}

test "moving again on the way is smooth" {
    var c: Cursor = .{};
    c.jump(.{ .x = 0, .y = 0, .width = 10, .height = 20 });
    c.moveTo(.{ .x = 0, .y = 400, .width = 10, .height = 20 }, .{ 10, 20 });
    c.update(0.03);
    const before = c.positions();
    c.moveTo(.{ .x = 300, .y = 100, .width = 3, .height = 20 }, .{ 10, 20 });
    for (before, c.positions()) |a, b| for (a, b) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.001);
    while (c.animating) c.update(0.01);
    try std.testing.expectEqual(cornersOf(c.target), c.positions());
}
