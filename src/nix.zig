//! Finds the parts of Nix source for syntax highlighting. Strings and comments
//! can span lines, and strings can contain code, so unlike for Zig the lines
//! must be read in order.
const Nix = @This();

const std = @import("std");
const mem = std.mem;
const Style = @import("syntax.zig").Style;

/// What we are inside of, innermost last. Deeper nesting than fits is ignored,
/// which only makes the colors wrong.
stack: [32]Context = undefined,
depth: usize = 0,
in_comment: bool = false,

const Context = union(enum) {
    /// "..."
    string,
    /// ''...''
    indented,
    /// ${...}, with the number of braces that are open in it.
    code: usize,
};

const Token = struct { end: usize, style: Style };

/// Go on to the next line, which comes without its newline. `styles` is as
/// long as `line`.
pub fn highlight(nix: *Nix, line: []const u8, styles: []Style) void {
    var i: usize = 0;
    while (i < line.len) {
        const token = nix.next(line, i);
        @memset(styles[i..token.end], token.style);
        i = token.end;
    }
}

fn next(nix: *Nix, line: []const u8, i: usize) Token {
    if (nix.in_comment) {
        const end = mem.findPos(u8, line, i, "*/") orelse return .{ .end = line.len, .style = .comment };
        nix.in_comment = false;
        return .{ .end = end + 2, .style = .comment };
    }
    if (nix.depth > 0) switch (nix.stack[nix.depth - 1]) {
        .string => return nix.inString(line, i, false),
        .indented => return nix.inString(line, i, true),
        .code => {},
    };
    return nix.inCode(line, i);
}

fn push(nix: *Nix, context: Context) void {
    if (nix.depth == nix.stack.len) return;
    nix.stack[nix.depth] = context;
    nix.depth += 1;
}

fn inString(nix: *Nix, line: []const u8, i: usize, indented: bool) Token {
    const rest = line[i..];
    if (mem.startsWith(u8, rest, "${")) {
        nix.push(.{ .code = 0 });
        return .{ .end = i + 2, .style = .punctuation };
    }
    // The second one does not start an interpolation.
    if (mem.startsWith(u8, rest, "$$")) return .{ .end = i + 2, .style = .string };
    if (indented and mem.startsWith(u8, rest, "''")) {
        const escape: usize = switch (if (rest.len > 2) rest[2] else 0) {
            '\'', '$' => 3,
            '\\' => 4,
            else => 0,
        };
        if (escape > 0) return .{ .end = @min(i + escape, line.len), .style = .escape };
        nix.depth -= 1;
        return .{ .end = i + 2, .style = .string };
    }
    if (!indented and rest[0] == '"') {
        nix.depth -= 1;
        return .{ .end = i + 1, .style = .string };
    }
    if (!indented and rest[0] == '\\') return .{ .end = @min(i + 2, line.len), .style = .escape };
    const special = if (indented) "$'" else "$\"\\";
    return .{ .end = mem.findAnyPos(u8, line, i + 1, special) orelse line.len, .style = .string };
}

fn inCode(nix: *Nix, line: []const u8, i: usize) Token {
    const rest = line[i..];
    if (rest[0] == '#') return .{ .end = line.len, .style = .comment };
    if (mem.startsWith(u8, rest, "/*")) {
        nix.in_comment = true;
        return .{ .end = i + 2, .style = .comment };
    }
    if (rest[0] == '"') {
        nix.push(.string);
        return .{ .end = i + 1, .style = .string };
    }
    if (mem.startsWith(u8, rest, "''")) {
        nix.push(.indented);
        return .{ .end = i + 2, .style = .string };
    }
    if (mem.startsWith(u8, rest, "${")) {
        nix.push(.{ .code = 0 });
        return .{ .end = i + 2, .style = .punctuation };
    }
    const path = @max(pathLength(rest), searchPathLength(rest), urlLength(rest));
    if (path > 0) return .{ .end = i + path, .style = .string };

    switch (rest[0]) {
        'a'...'z', 'A'...'Z', '_' => {
            const end = i + nameLength(rest);
            const is_member = i > 0 and line[i - 1] == '.' and !mem.endsWith(u8, line[0..i], "...");
            return .{ .end = end, .style = if (is_member) memberStyle(line[i..end]) else nameStyle(line, i, end) };
        },
        '0'...'9' => {
            var end = i + 1;
            while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.')) end += 1;
            return .{ .end = end, .style = .number };
        },
        '{' => {
            if (nix.depth > 0) nix.stack[nix.depth - 1].code += 1;
            return .{ .end = i + 1, .style = .punctuation };
        },
        '}' => {
            if (nix.depth > 0) {
                const braces = &nix.stack[nix.depth - 1].code;
                if (braces.* == 0) nix.depth -= 1 else braces.* -= 1;
            }
            return .{ .end = i + 1, .style = .punctuation };
        },
        '(', ')', '[', ']', ';', ':', ',', '.' => return .{ .end = i + 1, .style = .punctuation },
        '=', '+', '-', '*', '/', '<', '>', '!', '?', '@', '&', '|' => return .{ .end = i + 1, .style = .operator },
        else => return .{ .end = i + 1, .style = .none },
    }
}

fn memberStyle(name: []const u8) Style {
    // As in `builtins.throw`.
    return switch (names.get(name) orelse .member) {
        .exception => .exception,
        else => .member,
    };
}

fn nameStyle(line: []const u8, start: usize, end: usize) Style {
    const style = names.get(line[start..end]) orelse .none;
    if (style == .keyword) return style;
    return if (isAssigned(line[start..])) .member else style;
}

const names: std.StaticStringMap(Style) = .initComptime(.{
    .{ "let", .keyword },
    .{ "in", .keyword },
    .{ "with", .keyword },
    .{ "rec", .keyword },
    .{ "inherit", .keyword },
    .{ "assert", .keyword },
    .{ "if", .keyword },
    .{ "then", .keyword },
    .{ "else", .keyword },
    .{ "or", .word_operator },
    .{ "true", .boolean },
    .{ "false", .boolean },
    .{ "import", .import },
    .{ "throw", .exception },
    .{ "abort", .exception },
    .{ "null", .builtin },
    .{ "builtins", .builtin },
    .{ "baseNameOf", .builtin },
    .{ "derivation", .builtin },
    .{ "dirOf", .builtin },
    .{ "fetchGit", .builtin },
    .{ "fetchTarball", .builtin },
    .{ "fetchTree", .builtin },
    .{ "fromTOML", .builtin },
    .{ "isNull", .builtin },
    .{ "map", .builtin },
    .{ "placeholder", .builtin },
    .{ "removeAttrs", .builtin },
    .{ "scopedImport", .builtin },
    .{ "toString", .builtin },
});

fn nameLength(text: []const u8) usize {
    for (text, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '\'' => {},
        else => return i,
    };
    return text.len;
}

/// Whether `text` starts with the left side of a binding, like `a.b."c" =`.
fn isAssigned(text: []const u8) bool {
    var i: usize = 0;
    while (true) {
        if (i < text.len and text[i] == '"') {
            i = (mem.findScalarPos(u8, text, i + 1, '"') orelse return false) + 1;
        } else if (mem.startsWith(u8, text[i..], "${")) {
            i = (mem.findScalarPos(u8, text, i, '}') orelse return false) + 1;
        } else i += nameLength(text[i..]);
        if (i == text.len or text[i] != '.') break;
        i += 1;
    }
    const rest = mem.trimStart(u8, text[i..], " \t");
    return mem.startsWith(u8, rest, "=") and !mem.startsWith(u8, rest, "==");
}

fn isPathChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '+' => true,
        else => false,
    };
}

/// Length of a path like ./a, ../a, /a, ~/a or a/b, or 0. Stops at an
/// interpolation.
fn pathLength(text: []const u8) usize {
    var i: usize = 0;
    if (text[0] == '~') i = 1 else while (i < text.len and isPathChar(text[i])) i += 1;
    var length: usize = 0;
    while (i < text.len and text[i] == '/') {
        i += 1;
        const start = i;
        while (i < text.len and isPathChar(text[i])) i += 1;
        // A slash without a name is division, or the // operator.
        if (i == start and !mem.startsWith(u8, text[i..], "${")) break;
        length = i;
    }
    return length;
}

/// Length of a path like <nixpkgs/lib>, or 0.
fn searchPathLength(text: []const u8) usize {
    if (text[0] != '<') return 0;
    var i: usize = 1;
    while (i < text.len and (isPathChar(text[i]) or text[i] == '/')) i += 1;
    return if (i > 1 and i < text.len and text[i] == '>') i + 1 else 0;
}

/// Length of a URL without quotes, or 0.
fn urlLength(text: []const u8) usize {
    if (!std.ascii.isAlphabetic(text[0])) return 0;
    var i: usize = 0;
    while (i < text.len and isPathChar(text[i])) i += 1;
    if (!mem.startsWith(u8, text[i..], "://")) return 0;
    return mem.findAnyPos(u8, text, i, " \t\r;()[]{}\"") orelse text.len;
}
