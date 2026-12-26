//! The fzy fuzzy matching algorithm (https://github.com/jhawthorn/fzy), with
//! the constants Telescope uses, so results rank the same as they do there.
const std = @import("std");
const Allocator = std.mem.Allocator;
const toLower = std.ascii.toLower;

const gap_leading = -0.005;
const gap_trailing = -0.005;
const gap_inner = -0.01;
const consecutive = 1.0;
const max_len = 1024;

pub const min = -std.math.inf(f64);
pub const max = std.math.inf(f64);

/// Score tables, kept between calls to avoid reallocating.
pub const Scratch = struct {
    /// Best score with the last needle character matched exactly here.
    d: std.ArrayList(f64) = .empty,
    /// Best score up to here.
    m: std.ArrayList(f64) = .empty,

    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        s.d.deinit(gpa);
        s.m.deinit(gpa);
    }
};

/// Whether all of `needle` appears in `haystack` in order, ignoring case.
pub fn hasMatch(needle: []const u8, haystack: []const u8) bool {
    var i: usize = 0;
    for (haystack) |c| {
        if (i == needle.len) break;
        if (toLower(c) == toLower(needle[i])) i += 1;
    }
    return i == needle.len;
}

/// Higher is better. Only meaningful if `hasMatch`. If `positions` is given
/// it has one slot per needle byte, and receives the matched offsets.
pub fn score(
    gpa: Allocator,
    s: *Scratch,
    needle: []const u8,
    haystack: []const u8,
    positions: ?[]usize,
) Allocator.Error!f64 {
    const n = needle.len;
    const w = haystack.len;
    if (positions) |p| @memset(p, std.math.maxInt(usize));
    if (n == 0 or w == 0 or w > max_len or n > w) return min;
    if (n == w) {
        if (positions) |p| for (p, 0..) |*pos, i| {
            pos.* = i;
        };
        return max;
    }
    try s.d.resize(gpa, n * w);
    try s.m.resize(gpa, n * w);
    const d = s.d.items;
    const m = s.m.items;

    for (needle, 0..) |nc, i| {
        const gap: f64 = if (i == n - 1) gap_trailing else gap_inner;
        var best = min;
        for (haystack, 0..) |hc, j| {
            var here = min;
            if (toLower(nc) == toLower(hc)) {
                const extra = bonus(if (j == 0) '/' else haystack[j - 1], hc);
                if (i == 0) {
                    here = @as(f64, @floatFromInt(j)) * gap_leading + extra;
                } else if (j > 0) {
                    const diagonal = (i - 1) * w + j - 1;
                    here = @max(m[diagonal] + extra, d[diagonal] + consecutive);
                }
            }
            best = @max(here, best + gap);
            d[i * w + j] = here;
            m[i * w + j] = best;
        }
    }

    if (positions) |p| {
        var required = false;
        var j = w;
        var i = n;
        while (i > 0) {
            i -= 1;
            while (j > 0) {
                j -= 1;
                const at = i * w + j;
                if (d[at] != min and (required or d[at] == m[at])) {
                    required = i > 0 and j > 0 and m[at] == d[at - w - 1] + consecutive;
                    p[i] = j;
                    break;
                }
            }
        }
    }
    return m[n * w - 1];
}

fn bonus(before: u8, c: u8) f64 {
    return switch (before) {
        '/' => 0.9,
        '-', '_', ' ' => 0.8,
        '.' => 0.6,
        'a'...'z' => if (std.ascii.isUpper(c)) 0.7 else 0,
        else => 0,
    };
}

test score {
    const gpa = std.testing.allocator;
    var s: Scratch = .{};
    defer s.deinit(gpa);

    try std.testing.expect(hasMatch("EZ", "src/editor.zig"));
    try std.testing.expect(!hasMatch("ze", "src/editor.zig"));
    try std.testing.expect(!hasMatch("aa", "a"));

    var p: [3]usize = undefined;
    // Start of a path component beats a match in the middle of one.
    const good = try score(gpa, &s, "main", "src/main.zig", null);
    const bad = try score(gpa, &s, "main", "src/domain.zig", null);
    try std.testing.expect(good > bad);
    try std.testing.expectApproxEqAbs(4 * -0.005 + 0.9 + 3 + 4 * -0.005, good, 1e-9);
    _ = try score(gpa, &s, "edz", "src/editor.zig", &p);
    try std.testing.expectEqualSlices(usize, &.{ 4, 5, 11 }, &p);
    try std.testing.expectEqual(max, try score(gpa, &s, "abc", "abc", &p));
    try std.testing.expectEqual(min, try score(gpa, &s, "", "abc", null));
}
