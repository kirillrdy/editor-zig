//! Syntax highlighting. For Zig this uses the tokenizer from the standard
//! library; for Nix see nix.zig.
//! Categories follow nvim-treesitter, colors the kanagawa theme.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Tag = std.zig.Token.Tag;
const Nix = @import("nix.zig");

/// Longer lines are generated data, not worth the time on every redraw.
const max_line = 20_000;

pub const Style = enum {
    none,
    comment,
    string,
    escape,
    number,
    boolean,
    constant,
    /// null, undefined, u8, @intCast
    builtin,
    import,
    keyword,
    /// and, or, orelse
    word_operator,
    @"return",
    /// try, catch
    exception,
    function,
    type,
    member,
    operator,
    punctuation,

    /// Escape sequence that turns the style on. "\x1b[m" turns it off.
    pub fn code(style: Style) []const u8 {
        return switch (style) {
            .none => "\x1b[m",
            .comment => "\x1b[0;3;38;2;114;113;105m", // fujiGray
            .string => "\x1b[0;38;2;152;187;108m", // springGreen
            .escape => "\x1b[0;1;38;2;192;163;110m", // boatYellow2
            .number => "\x1b[0;38;2;210;126;153m", // sakuraPink
            .boolean => "\x1b[0;1;38;2;255;160;102m", // surimiOrange
            .constant => "\x1b[0;38;2;255;160;102m", // surimiOrange
            .builtin => "\x1b[0;38;2;127;180;202m", // springBlue
            .import => "\x1b[0;38;2;228;104;118m", // waveRed
            .keyword => "\x1b[0;3;38;2;149;127;184m", // oniViolet
            .word_operator => "\x1b[0;1;38;2;192;163;110m", // boatYellow2
            .@"return" => "\x1b[0;3;38;2;255;93;98m", // peachRed
            .exception => "\x1b[0;1;38;2;255;93;98m", // peachRed
            .function => "\x1b[0;38;2;126;156;216m", // crystalBlue
            .type => "\x1b[0;38;2;122;168;159m", // waveAqua2
            .member => "\x1b[0;38;2;230;195;132m", // carpYellow
            .operator => "\x1b[0;38;2;192;163;110m", // boatYellow2
            .punctuation => "\x1b[0;38;2;156;171;202m", // springViolet2
        };
    }
};

pub const Language = enum {
    none,
    zig,
    nix,

    pub fn of(path: []const u8) Language {
        if (mem.endsWith(u8, path, ".zig") or mem.endsWith(u8, path, ".zon")) return .zig;
        if (mem.endsWith(u8, path, ".nix")) return .nix;
        return .none;
    }
};

/// Highlights line by line, from the start of the text. Holds buffers that are
/// reused.
pub const Highlighter = struct {
    language: Language,
    nix: Nix = .{},
    source: std.ArrayList(u8) = .empty,
    styles: std.ArrayList(Style) = .empty,

    pub fn deinit(h: *Highlighter, gpa: Allocator) void {
        h.source.deinit(gpa);
        h.styles.deinit(gpa);
    }

    /// Pass over lines that are not shown, but matter for the ones below.
    pub fn skip(h: *Highlighter, gpa: Allocator, lines: []const u8) Allocator.Error!void {
        // No Zig token spans lines, so every line can be highlighted on its own.
        if (h.language != .nix) return;
        var it = mem.splitScalar(u8, lines, '\n');
        while (it.next()) |line| _ = try h.run(gpa, line);
    }

    /// The style of each byte of `line`, valid until the next call. Empty if
    /// the line is not highlighted.
    pub fn run(h: *Highlighter, gpa: Allocator, line: []const u8) Allocator.Error![]const Style {
        switch (h.language) {
            .none => return &.{},
            .zig => {},
            .nix => {
                try h.styles.resize(gpa, line.len);
                h.nix.highlight(line, h.styles.items);
                return if (line.len > max_line) &.{} else h.styles.items;
            },
        }
        if (line.len > max_line) return &.{};
        // The tokenizer wants a terminating zero.
        const code = mem.trimEnd(u8, line, "\r");
        h.source.clearRetainingCapacity();
        try h.source.appendSlice(gpa, code);
        try h.source.append(gpa, 0);
        try h.styles.resize(gpa, line.len);
        @memset(h.styles.items, .none);
        highlight(h.source.items[0..code.len :0], h.styles.items[0..code.len]);
        return h.styles.items;
    }
};

fn highlight(line: [:0]const u8, styles: []Style) void {
    var tokenizer: std.zig.Tokenizer = .init(line);
    var before: Tag = .invalid;
    var end: usize = 0;
    var token = tokenizer.next();
    while (true) {
        const start = @min(token.loc.start, line.len);
        // Ordinary comments are not tokens, only gaps between them.
        if (mem.find(u8, line[end..start], "//")) |i| {
            @memset(styles[end + i ..], .comment);
            return;
        }
        if (token.tag == .eof) return;
        end = @min(token.loc.end, line.len);
        const after = tokenizer.next();
        const text = line[start..end];
        const style = tokenStyle(token.tag, text, before, after.tag);
        @memset(styles[start..end], style);
        if (style == .string and token.tag != .multiline_string_literal_line)
            markEscapes(text, styles[start..end]);
        before = token.tag;
        token = after;
    }
}

fn tokenStyle(tag: Tag, text: []const u8, before: Tag, after: Tag) Style {
    return switch (tag) {
        .identifier => identifierStyle(text, before, after),
        .builtin => if (mem.eql(u8, text, "@import")) .import else .builtin,
        .string_literal, .multiline_string_literal_line, .char_literal => .string,
        .number_literal => .number,
        .doc_comment, .container_doc_comment => .comment,
        // Unfinished strings, and comments that contain tabs.
        .invalid => if (mem.startsWith(u8, text, "//"))
            .comment
        else if (mem.startsWith(u8, text, "\"") or mem.startsWith(u8, text, "'"))
            .string
        else
            .none,
        .keyword_and, .keyword_or, .keyword_orelse => .word_operator,
        .keyword_return => .@"return",
        .keyword_try, .keyword_catch => .exception,
        .keyword_export => .import,
        .keyword_unreachable, .keyword_anytype, .keyword_anyframe => .builtin,
        .l_paren, .r_paren, .l_brace, .r_brace, .l_bracket, .r_bracket => .punctuation,
        .semicolon, .period, .comma, .colon, .arrow, .equal_angle_bracket_right => .punctuation,
        else => if (std.zig.Token.keywords.has(text)) .keyword else .operator,
    };
}

fn identifierStyle(name: []const u8, before: Tag, after: Tag) Style {
    if (name[0] == '@') return .none; // @"quoted"
    if (after == .l_paren) return .function;
    if (before != .period) {
        if (mem.eql(u8, name, "true") or mem.eql(u8, name, "false")) return .boolean;
        if (std.zig.primitives.isPrimitive(name)) return .builtin; // also null, undefined
        if (mem.eql(u8, name, "_")) return .builtin;
    }
    const letters = mem.trimStart(u8, name, "_");
    if (letters.len > 0 and std.ascii.isUpper(letters[0])) {
        const has_lower = for (letters) |c| {
            if (std.ascii.isLower(c)) break true;
        } else false;
        return if (!has_lower and letters.len > 1) .constant else .type;
    }
    return if (before == .period) .member else .none;
}

fn markEscapes(text: []const u8, styles: []Style) void {
    var i: usize = 0;
    while (mem.findScalarPos(u8, text, i, '\\')) |start| {
        const kind = if (start + 1 < text.len) text[start + 1] else 0;
        const end = switch (kind) {
            'x' => start + 4,
            'u' => if (mem.findScalarPos(u8, text, start, '}')) |brace| brace + 1 else start + 2,
            else => start + 2,
        };
        i = @min(end, text.len);
        @memset(styles[start..i], .escape);
    }
}

/// `expected` has one letter per byte of `line`: the start of the style's
/// name, with capitals for the less common ones, and a space for `.none`.
fn expectStyles(line: []const u8, expected: []const u8) !void {
    var h: Highlighter = .{ .language = .zig };
    defer h.deinit(std.testing.allocator);
    try expectNextStyles(&h, line, expected);
}

fn expectNextStyles(h: *Highlighter, line: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    for (try h.run(gpa, line)) |style| try actual.append(gpa, switch (style) {
        .none => ' ',
        .comment => 'c',
        .string => 's',
        .escape => 'E',
        .number => 'n',
        .boolean => 'B',
        .constant => 'C',
        .builtin => 'b',
        .import => 'i',
        .keyword => 'k',
        .word_operator => 'O',
        .@"return" => 'R',
        .exception => 'X',
        .function => 'f',
        .type => 't',
        .member => 'm',
        .operator => 'o',
        .punctuation => 'p',
    });
    try std.testing.expectEqualStrings(expected, actual.items);
}

test "styles" {
    try expectStyles(
        "const a = @import(\"b\"); // c",
        "kkkkk   o iiiiiiipssspp cccc",
    );
    try expectStyles(
        "pub fn go(x: u8) !Foo {",
        "kkk kk ffp p bbp ottt p",
    );
    try expectStyles(
        "return try a.b(.c, 1) orelse null;",
        "RRRRRR XXX  pfppmp np OOOOOO bbbbp",
    );
    try expectStyles("x = \"a\\n\\x41//\";", "  o ssEEEEEEsssp");
    try expectStyles("\\\\ raw \\n", "sssssssss");
    try expectStyles("/// doc", "ccccccc");
    try expectStyles("//\ttab", "cccccc");
    try expectStyles("a // é\r", "  ccccc ");
    try expectStyles("\"open", "sssss");
    try expectStyles("MAX_LEN == true", "CCCCCCC oo BBBB");
    try expectStyles("", "");
}

fn expectNix(lines: []const [2][]const u8) !void {
    var h: Highlighter = .{ .language = .nix };
    defer h.deinit(std.testing.allocator);
    for (lines) |line| try expectNextStyles(&h, line[0], line[1]);
}

test "nix styles" {
    try expectNix(&.{
        .{ "{ pkgs, ... }: # c", "p     p ppp pp ccc" },
        .{ "let a.b-c = 1; in", "kkk mpmmm o np kk" },
        .{ "a == b.c or null", "  oo  pm OO bbbb" },
        .{ "map = import ./a.nix;", "mmm o iiiiii sssssssp" },
        .{ "f <nixpkgs> // ~/b", "  sssssssss oo sss" },
        .{ "a / 2 https://x.y/?z;", "  o n ssssssssssssssp" },
        .{ "./a/${b}/c", "sssspp pss" },
        .{ "x.\"y z\".w = true;", "mpssssspm o BBBBp" },
        .{ "builtins.throw", "bbbbbbbbpXXXXX" },
    });
    // Strings and comments over several lines, and code in strings.
    try expectNix(&.{
        .{ "a = ''", "m o ss" },
        .{ "  # \"x\" ${", "sssssssspp" },
        .{ "{ b = \"$${}\\n\"; }.b}s", "p m o sssssEEsp ppmps" },
        .{ "''${a} ''' ''\\n $a", "EEEssssEEEsEEEEsss" },
        .{ "'' /* c", "ss cccc" },
        .{ "", "" },
        .{ "\" */ 1", "cccc n" },
    });
}

test "skipped lines count" {
    const gpa = std.testing.allocator;
    var h: Highlighter = .{ .language = .nix };
    defer h.deinit(gpa);
    try h.skip(gpa, "a = ''\n\n");
    try expectNextStyles(&h, "in", "ss");
}

test "any bytes are safe" {
    for ([_]Language{ .none, .zig, .nix }) |language| try fuzz(language);
}

fn fuzz(language: Language) !void {
    const gpa = std.testing.allocator;
    var h: Highlighter = .{ .language = language };
    defer h.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const alphabet = "ab_AZ09 \t\r\"'\\/@.x{}u()|=$*#<>~:\x00\x01\xff\xc3";
    var line: [40]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, line.len);
        for (line[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const styles = try h.run(gpa, line[0..len]);
        try std.testing.expectEqual(if (language == .none) 0 else len, styles.len);
    }
}
