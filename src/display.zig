//! How text maps to terminal cells, and drawing a frame.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Completion = @import("Completion.zig");
const Diagnostics = @import("Diagnostics.zig");
const Editor = @import("Editor.zig");
const Picker = @import("Picker.zig");
const fzy = @import("fzy.zig");
const symbols = @import("symbols.zig");
const syntax = @import("syntax.zig");

const tab_width = 8;
/// Width of the name column when picking symbols.
const symbol_width = 50;

/// One character of text: `len` bytes drawn as `width` cells. Bytes that are
/// not valid UTF-8 count as one character each.
pub const Char = struct { len: usize, width: usize, cp: ?u21 };

/// `text` must not be empty. `col` is the column it will be drawn at.
pub fn charAt(text: []const u8, col: usize) Char {
    const bad: Char = .{ .len = 1, .width = 1, .cp = null };
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return bad;
    if (text.len < len) return bad;
    const cp = std.unicode.utf8Decode(text[0..len]) catch return bad;
    const width: usize = switch (cp) {
        '\t' => tab_width - col % tab_width,
        0...8, 10...0x1f, 0x7f => 2, // drawn as ^X
        0x80...0x9f => return .{ .len = len, .width = 1, .cp = null },
        0x300...0x36f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2069 => 0,
        0x20d0...0x20ff, 0xfe00...0xfe0f, 0xfeff => 0,
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3 => 2,
        0xf900...0xfaff, 0xfe30...0xfe6f, 0xff00...0xff60, 0xffe0...0xffe6 => 2,
        0x1f300...0x1f64f, 0x1f680...0x1f6ff, 0x1f900...0x1f9ff => 2,
        0x20000...0x3fffd => 2,
        else => 1,
    };
    return .{ .len = len, .width = width, .cp = cp };
}

pub fn textWidth(text: []const u8) usize {
    var i: usize = 0;
    var col: usize = 0;
    while (i < text.len) {
        const c = charAt(text[i..], col);
        i += c.len;
        col += c.width;
    }
    return col;
}

/// Append the part of `text` that is visible in columns left..left+cols.
fn drawText(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8, left: usize, cols: usize) !void {
    return drawStyled(out, gpa, text, &.{}, &.{}, left, cols);
}

/// Part of a line, in bytes.
const Range = struct { start: usize, end: usize };

/// Like drawText, with a style for each byte, and some parts underlined.
/// `styles` may also be empty.
fn drawStyled(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    text: []const u8,
    styles: []const syntax.Style,
    underlined: []const Range,
    left: usize,
    cols: usize,
) !void {
    var current: syntax.Style = .none;
    var is_underlined = false;
    const right = left + cols;
    var i: usize = 0;
    var col: usize = 0;
    while (i < text.len and col < right) {
        const c = charAt(text[i..], col);
        const next = col + c.width;
        if (c.cp == '\t' or (c.width > 0 and (col < left or next > right))) {
            // Tabs, and characters cut by the screen edge, become blanks.
            const visible = @min(next, right) -| @max(col, left);
            try out.appendNTimes(gpa, ' ', visible);
        } else if (col >= left) {
            const style = if (styles.len > 0) styles[i] else .none;
            const underline = for (underlined) |range| {
                if (i >= range.start and i < range.end) break true;
            } else false;
            if (style != current or underline != is_underlined) {
                current = style;
                is_underlined = underline;
                try out.appendSlice(gpa, style.code());
                if (underline) try out.appendSlice(gpa, "\x1b[4m");
            }
            if (c.cp) |cp| switch (cp) {
                0...0x1f, 0x7f => try out.appendSlice(gpa, &.{ '^', @as(u8, @intCast(cp)) ^ 0x40 }),
                // Invisible direction controls could reorder the whole screen.
                0x200e, 0x200f, 0x202a...0x202e, 0x2060...0x2069 => {},
                else => try out.appendSlice(gpa, text[i..][0..c.len]),
            } else try out.append(gpa, '?');
        }
        i += c.len;
        col = next;
    }
    if (current != .none or is_underlined) try out.appendSlice(gpa, syntax.Style.none.code());
}

/// Width of the line number column, including the space after it. Zero when
/// the window is too narrow to spare the room.
fn gutterWidth(line_count: usize, cols: usize) usize {
    const width = @max(std.fmt.count("{d}", .{line_count}), 3) + 1;
    return if (cols >= width + 10) @intCast(width) else 0;
}

/// Scroll so the cursor is visible, then draw the whole screen into `out`.
pub fn render(ed: *Editor, out: *std.ArrayList(u8), gpa: Allocator, rows: usize, cols: usize) !void {
    const text = ed.text.items;
    // Signs for errors go left of the line numbers.
    const diagnostics: Diagnostics = ed.diagnostics orelse .{ .arena = undefined, .items = &.{} };
    const signs: usize = if (diagnostics.items.len > 0 and cols > 20) 2 else 0;
    const numbers = gutterWidth(mem.countScalar(u8, text, '\n') + 1, cols - signs);
    const gutter = signs + numbers;
    const text_cols = cols - gutter;
    const height = @max(rows, 3) - 2;
    ed.height = height;

    const line_start = ed.lineStart(ed.cursor);
    const line = mem.countScalar(u8, text[0..line_start], '\n');
    const col = ed.column(ed.cursor);
    if (line < ed.top) ed.top = line;
    if (line >= ed.top + height) ed.top = line - height + 1;
    if (col < ed.left) ed.left = col;
    if (col >= ed.left + text_cols) ed.left = col - text_cols + 1;

    try out.appendSlice(gpa, "\x1b[?25l\x1b[H");

    var highlighter: syntax.Highlighter = .{ .language = .of(ed.path orelse "") };
    defer highlighter.deinit(gpa);

    // The message for the cursor line, if there was no room for it there.
    var hidden_message = false;

    var start: ?usize = line_start;
    for (ed.top..line) |_| start = ed.lineStart(start.? - 1);
    if (start.? > 0) try highlighter.skip(gpa, text[0 .. start.? - 1]);
    for (ed.top..ed.top + height) |row| {
        if (start) |s| {
            const end = ed.lineEnd(s);
            const in_line = diagnostics.inLine(s, end);
            const worst = Diagnostics.worst(in_line);
            if (signs > 0) {
                if (worst) |item|
                    try out.print(gpa, "{s}{c} \x1b[m", .{ item.severity.code(), item.severity.sign() })
                else
                    try out.appendSlice(gpa, "  ");
            }
            if (numbers > 0) {
                // Distance from the cursor, or the real number on its own line.
                const number = if (row == line) line + 1 else @max(row, line) - @min(row, line);
                if (row != line) try out.appendSlice(gpa, "\x1b[2m");
                try out.print(gpa, "{d: >[1]} ", .{ number, numbers - 1 });
                if (row != line) try out.appendSlice(gpa, "\x1b[m");
            }
            const styles = try highlighter.run(gpa, text[s..end]);
            var buf: [16]Range = undefined;
            const underlined = underlines(diagnostics, text, s, end, &buf);
            try drawStyled(out, gpa, text[s..end], styles, underlined, ed.left, text_cols);
            if (row == line) if (worst) |item| {
                hidden_message = !try drawMessage(out, gpa, in_line.len, item, textWidth(text[s..end]) -| ed.left, text_cols);
            };
            start = if (end < text.len) end + 1 else null;
        } else try out.append(gpa, '~');
        try out.appendSlice(gpa, "\x1b[K\r\n");
    }

    // Status bar.
    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(gpa);
    try status.print(gpa, " {s}{s}  {d}:{d}", .{
        ed.path orelse "[No Name]",
        if (ed.modified()) " [+]" else "",
        line + 1,
        col + 1,
    });
    try out.appendSlice(gpa, "\x1b[7m");
    try drawText(out, gpa, status.items, 0, cols);
    try out.appendNTimes(gpa, ' ', cols -| textWidth(status.items));
    try out.appendSlice(gpa, "\x1b[m\r\n");

    // Message or command line.
    var cur_row = line - ed.top + 1;
    var cur_col = gutter + col - ed.left + 1;
    switch (ed.mode) {
        .command => {
            const width = 1 + textWidth(ed.cmd.items);
            const scroll = (width + 1) -| cols;
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            try buf.append(gpa, ed.prompt);
            try buf.appendSlice(gpa, ed.cmd.items);
            try drawText(out, gpa, buf.items, scroll, cols);
            cur_row = height + 2;
            cur_col = width - scroll + 1;
        },
        .insert => {
            // The details of a completion, which can be long, go here.
            var hint: []const u8 = "-- INSERT --";
            if (ed.completion) |c| {
                const detail = c.selectedItem().detail;
                if (detail.len > 0) hint = firstLine(detail);
            } else if (ed.message.items.len > 0) hint = ed.message.items;
            try drawText(out, gpa, hint, 0, cols);
        },
        .normal => if (hidden_message and ed.message.items.len == 0) {
            const item = Diagnostics.worst(diagnostics.inLine(line_start, ed.lineEnd(line_start))).?;
            try out.appendSlice(gpa, item.severity.code());
            try drawText(out, gpa, firstLine(item.message), 0, cols);
            try out.appendSlice(gpa, "\x1b[m");
        } else try drawText(out, gpa, ed.message.items, 0, cols),
        .picker => {},
    }
    try out.appendSlice(gpa, "\x1b[K");

    if (ed.completion) |*c| {
        const word_col = gutter + ed.column(c.word_start) -| ed.left + 1;
        const typed = text[c.word_start..ed.cursor];
        try renderCompletion(c, out, gpa, typed, cur_row, word_col, height, cols);
    }
    var bar = ed.mode == .insert;
    if (ed.picker) |*picker| {
        cur_row, cur_col = try renderPicker(picker, out, gpa, rows, cols);
        bar = picker.insert;
    }
    // Place the cursor and pick its shape, bar or block.
    try out.print(gpa, "\x1b[{d};{d}H\x1b[{d} q\x1b[?25h", .{
        cur_row, cur_col, @as(u8, if (bar) 6 else 2),
    });
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. mem.findScalar(u8, text, '\n') orelse text.len];
}

/// The parts of the line at start..end that have an error or warning. More
/// than fit in `buf` are left out.
fn underlines(diagnostics: Diagnostics, text: []const u8, start: usize, end: usize, buf: []Range) []const Range {
    var len: usize = 0;
    for (diagnostics.items) |item| {
        if (item.start > end) break;
        if (len == buf.len) break;
        // At least one character, so that there is something to see.
        const item_end = if (item.end > item.start or item.start >= text.len)
            item.end
        else
            item.start + charAt(text[item.start..], 0).len;
        if (item_end <= start or item.start == end) continue;
        buf[len] = .{ .start = item.start -| start, .end = @min(item_end, end) - start };
        len += 1;
    }
    return buf[0..len];
}

/// Draw the message of `item` after its line, which ends at `col`. There is
/// one block for each of the `count` problems in the line. Returns whether
/// the message fit.
fn drawMessage(out: *std.ArrayList(u8), gpa: Allocator, count: usize, item: Diagnostics.Item, col: usize, cols: usize) !bool {
    if (col >= cols) return false;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.appendSlice(gpa, "    ");
    for (0..@min(count, 10)) |_| try line.appendSlice(gpa, " ■");
    try line.print(gpa, " {s}", .{firstLine(item.message)});
    try out.appendSlice(gpa, item.severity.code());
    try drawText(out, gpa, line.items, 0, cols - col);
    try out.appendSlice(gpa, "\x1b[m");
    return textWidth(line.items) <= cols - col;
}

/// Screen area, 1-based, including the border.
const Box = struct { row: usize, col: usize, height: usize, width: usize };

/// Draw the picker over the frame, laid out like Telescope: results above the
/// prompt, and a preview on the right if the window is wide enough. Returns
/// the cursor position.
fn renderPicker(p: *Picker, out: *std.ArrayList(u8), gpa: Allocator, rows: usize, cols: usize) !struct { usize, usize } {
    const width = @min(@max(cols * 8 / 10, 20), cols);
    const height = @min(@max(rows * 9 / 10, 6), rows);
    const row = (rows - height) / 2 + 1;
    const col = (cols - width) / 2 + 1;
    const preview_width: usize = if (cols < 120)
        0
    else if (width < 150)
        width * 4 / 10 + 2
    else if (width < 200) 82 else 122;
    const list: Box = .{ .row = row, .col = col, .height = height -| 3, .width = width - preview_width };
    const prompt: Box = .{ .row = row + list.height, .col = col, .height = 3, .width = list.width };
    const inner = list.width -| 2;

    p.height = @max(list.height -| 2, 1);
    if (p.selected < p.scroll) p.scroll = p.selected;
    if (p.selected >= p.scroll + p.height) p.scroll = p.selected - p.height + 1;

    try drawBox(out, gpa, list, "Results");
    for (0..list.height -| 2) |line| {
        try moveTo(out, gpa, list.row + 1 + line, list.col + 1);
        // The best match is at the bottom.
        const index = p.scroll + (p.height - 1 - line);
        if (index >= p.matches.items.len) {
            try out.appendNTimes(gpa, ' ', inner);
            continue;
        }
        const item = p.matches.items[index].item;
        const is_selected = index == p.selected;
        if (is_selected) try out.appendSlice(gpa, "\x1b[7m");
        try drawPadded(out, gpa, if (is_selected) "> " else "  ", @min(inner, 2));
        try drawItem(out, gpa, p, item, is_selected, inner -| 2);
        if (is_selected) try out.appendSlice(gpa, "\x1b[m");
    }

    try drawBox(out, gpa, prompt, switch (p.source) {
        .files => "Git Files",
        .symbols => "LSP Document Symbols",
        .problems => "Document Diagnostics",
        .locations => |l| l.title,
        .grep => |g| g.title,
    });
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.print(gpa, "> {s}", .{p.query.items});
    const used = textWidth(line.items);
    const left = (used + 1) -| @max(inner, 1);
    try moveTo(out, gpa, prompt.row + 1, prompt.col + 1);
    try drawText(out, gpa, line.items, left, inner);
    try out.appendNTimes(gpa, ' ', inner -| (used - left));
    line.clearRetainingCapacity();
    const more = p.source == .grep and p.source.grep.truncated;
    try line.print(gpa, "{d} / {d}{s}", .{ p.matches.items.len, p.items.items.len, if (more) "+" else "" });
    if (used + 1 + line.items.len <= inner) {
        try moveTo(out, gpa, prompt.row + 1, prompt.col + 1 + inner - line.items.len);
        try out.print(gpa, "\x1b[2m{s}\x1b[m", .{line.items});
    }

    if (preview_width > 0) {
        const box: Box = .{ .row = row, .col = col + list.width, .height = height, .width = preview_width };
        try drawBox(out, gpa, box, "Grep Preview");
        p.preview_height = height -| 2;
        const preview = try p.preview();
        var lines = mem.splitScalar(u8, preview.text, '\n');
        var highlighter: syntax.Highlighter = .{ .language = preview.language };
        defer highlighter.deinit(gpa);
        for (0..p.preview_top) |_| try highlighter.skip(gpa, lines.next() orelse break);
        for (0..height -| 2) |i| {
            try moveTo(out, gpa, row + 1 + i, box.col + 1);
            const text = lines.next() orelse "";
            const styles = try highlighter.run(gpa, text);
            if (preview.line == p.preview_top + i) {
                try out.appendSlice(gpa, "\x1b[7m");
                try drawPadded(out, gpa, text, preview_width - 2);
                try out.appendSlice(gpa, "\x1b[m");
                continue;
            }
            try drawStyled(out, gpa, text, styles, &.{}, 0, preview_width - 2);
            try out.appendNTimes(gpa, ' ', (preview_width - 2) -| textWidth(text));
        }
    }
    return .{ prompt.row + 1, prompt.col + 1 + used - left };
}

/// Draw the completion menu next to the cursor line `row`, with the labels
/// lined up with the word at `col`. `height` is that of the text area.
fn renderCompletion(
    c: *Completion,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    typed: []const u8,
    row: usize,
    col: usize,
    height: usize,
    cols: usize,
) !void {
    const below = height - row;
    const above = row - 1;
    const wanted = @min(c.matches.items.len, 10) + 2;
    const under = below >= wanted or below >= above;
    const box_height = @min(wanted, if (under) below else above);
    if (box_height < 3 or cols < 12) return;
    const visible = box_height - 2;
    if (c.selected < c.scroll) c.scroll = c.selected;
    if (c.selected >= c.scroll + visible) c.scroll = c.selected - visible + 1;
    const shown = c.matches.items[c.scroll..@min(c.scroll + visible, c.matches.items.len)];

    var label_width: usize = 0;
    var kind_width: usize = 0;
    for (shown) |match| {
        const item = c.items[match.item];
        label_width = @max(label_width, @min(textWidth(item.label), 50));
        kind_width = @max(kind_width, item.kind.len);
    }
    const inner = @min(label_width + 1 + kind_width, cols - 2);
    const box: Box = .{
        .row = if (under) row + 1 else row - box_height,
        .col = @min(@max(col, 2) - 1, cols - inner - 1),
        .height = box_height,
        .width = inner + 2,
    };
    try drawBox(out, gpa, box, "");
    for (0..visible) |i| {
        try moveTo(out, gpa, box.row + 1 + i, box.col + 1);
        if (i >= shown.len) {
            try out.appendNTimes(gpa, ' ', inner);
            continue;
        }
        const item = c.items[shown[i].item];
        const is_selected = c.scroll + i == c.selected;
        if (is_selected) try out.appendSlice(gpa, "\x1b[7m");
        var buf: [64]usize = undefined;
        const positions = buf[0..if (typed.len <= buf.len) typed.len else 0];
        if (positions.len > 0) _ = try fzy.score(gpa, &c.scratch, typed, item.label, positions);
        const width = @min(label_width, inner);
        try drawMatch(out, gpa, item.label, positions, width);
        if (width < inner) {
            try out.append(gpa, ' ');
            if (!is_selected) try out.appendSlice(gpa, kindStyle(item.kind).code());
            try drawPadded(out, gpa, item.kind, inner - width - 1);
        }
        try out.appendSlice(gpa, "\x1b[m");
    }
}

fn kindStyle(kind: []const u8) syntax.Style {
    const styles: std.StaticStringMap(syntax.Style) = .initComptime(.{
        .{ "Function", .function },  .{ "Method", .function },
        .{ "Field", .member },       .{ "Property", .member },
        .{ "Constant", .constant },  .{ "EnumMember", .constant },
        .{ "Struct", .type },        .{ "Class", .type },
        .{ "Enum", .type },          .{ "Interface", .type },
        .{ "TypeParameter", .type }, .{ "Keyword", .keyword },
        .{ "Module", .import },      .{ "Value", .number },
    });
    return styles.get(kind) orelse .none;
}

fn moveTo(out: *std.ArrayList(u8), gpa: Allocator, row: usize, col: usize) !void {
    try out.print(gpa, "\x1b[{d};{d}H", .{ row, col });
}

/// Draw `text` cut or padded to exactly `width` cells.
fn drawPadded(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8, width: usize) !void {
    try drawText(out, gpa, text, 0, width);
    try out.appendNTimes(gpa, ' ', width -| textWidth(text));
}

/// Draw one line of the results, with the matched characters highlighted.
fn drawItem(out: *std.ArrayList(u8), gpa: Allocator, p: *Picker, index: usize, is_selected: bool, width: usize) !void {
    const item = p.items.items[index];
    var buf: [256]usize = undefined;
    const positions = try p.positions(item, &buf);
    switch (p.source) {
        .files, .locations, .grep => return drawMatch(out, gpa, item, positions, width),
        .problems => |s| {
            // The sign and position, then the message.
            const problem = s.list[index];
            var place: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&place, "{c} {d: >4}:{d: >2}", .{
                problem.severity.sign(), problem.line + 1, problem.column + 1,
            });
            const place_width = @min(@max(text.len, 10), width);
            // A color would end the inverse video of the selected line.
            if (!is_selected) try out.appendSlice(gpa, problem.severity.code());
            try drawPadded(out, gpa, text, place_width);
            if (!is_selected) try out.appendSlice(gpa, "\x1b[m");
            if (place_width == width) return;
            try out.appendSlice(gpa, "▏");
            return drawMatch(out, gpa, item, positions, width - place_width - 1);
        },
        .symbols => {},
    }

    // Two columns: the name and, in lower case, the kind.
    const name, const kind = Picker.splitSymbol(item);
    const name_width = @min(symbol_width, width);
    try drawMatch(out, gpa, name, positions, name_width);
    if (name_width == width) return;
    try out.append(gpa, ' ');
    const style: syntax.Style = switch (std.meta.stringToEnum(symbols.Kind, kind).?) {
        .Constant => .constant,
        .Field => .member,
        .Function, .Method => .function,
        .Variable, .EnumMember => .none,
    };
    var lower: [16]u8 = undefined;
    // A color would end the inverse video of the selected line.
    if (!is_selected) try out.appendSlice(gpa, style.code());
    try drawPadded(out, gpa, std.ascii.lowerString(&lower, kind), width - name_width - 1);
    if (!is_selected) try out.appendSlice(gpa, syntax.Style.none.code());
}

/// Like drawPadded, but highlights the bytes at `positions`.
fn drawMatch(out: *std.ArrayList(u8), gpa: Allocator, file: []const u8, positions: []const usize, width: usize) !void {
    var i: usize = 0;
    var col: usize = 0;
    while (i < file.len) {
        const c = charAt(file[i..], 0);
        if (col + c.width > width) break;
        const hit = mem.findScalar(usize, positions, i) != null;
        if (hit) try out.appendSlice(gpa, "\x1b[1;34m");
        try drawText(out, gpa, file[i..][0..c.len], 0, c.width);
        if (hit) try out.appendSlice(gpa, "\x1b[22;39m");
        i += c.len;
        col += c.width;
    }
    try out.appendNTimes(gpa, ' ', width - col);
}

fn drawBox(out: *std.ArrayList(u8), gpa: Allocator, box: Box, title: []const u8) !void {
    const inner = box.width -| 2;
    for (0..box.height) |i| {
        const top = i == 0;
        try moveTo(out, gpa, box.row + i, box.col);
        if (!top and i != box.height - 1) {
            try out.print(gpa, "│\x1b[{d}G│", .{box.col + box.width - 1});
            continue;
        }
        try out.appendSlice(gpa, if (top) "╭" else "╰");
        for (0..inner) |_| try out.appendSlice(gpa, "─");
        try out.appendSlice(gpa, if (top) "╮" else "╯");
    }
    if (title.len == 0 or inner < title.len + 2) return;
    try moveTo(out, gpa, box.row, box.col + 1 + (inner - title.len - 2) / 2);
    try out.print(gpa, " {s} ", .{title});
}

test "picker fits any window size" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    ed.picker = try Picker.initTest("src/main.zig\x00日本語.txt\x00a\tb\x1b\x00");
    ed.mode = .picker;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (1..30) |rows| for ([_]usize{ 1, 2, 5, 19, 20, 21, 80, 119, 120, 200, 260 }) |cols| {
        out.clearRetainingCapacity();
        try render(&ed, &out, gpa, rows, cols);
    };
    for ("a日") |k| try ed.feed(k);
    try render(&ed, &out, gpa, 24, 80);

    ed.picker.?.deinit();
    ed.picker = try .initSymbols(gpa, std.testing.io, "const a = 1;\nfn b() void {}\ntest \"日本\" {}");
    for (1..30) |rows| for ([_]usize{ 1, 2, 20, 55, 65, 70, 119, 120, 260 }) |cols| {
        out.clearRetainingCapacity();
        try render(&ed, &out, gpa, rows, cols);
    };
}

test "completion menu fits any window size" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(gpa, "a\na\na\na\na\na\na\na\na\na\na\na\n");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (0..13) |line| {
        try ed.feed('G');
        for (0..line) |_| try ed.feed('k');
        for ("A foo") |k| try ed.feed(k);
        const start = ed.wordStart(ed.cursor);
        try ed.showCompletion(try .initTest(&.{ "food", "foo日本", "fo\to", "foolish" }, start));
        try std.testing.expect(ed.completion != null);
        for (1..20) |rows| for ([_]usize{ 1, 2, 11, 12, 13, 20, 80 }) |cols| {
            out.clearRetainingCapacity();
            try render(&ed, &out, gpa, rows, cols);
        };
        try ed.feed('\x1b');
    }
}

test "diagnostics are shown" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(gpa, "ab cd\nef\n\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const items = try arena.allocator().dupe(Diagnostics.Item, &.{
        .{ .start = 3, .end = 5, .severity = .@"error", .message = "bad\nmore" },
        .{ .start = 7, .end = 7, .severity = .warning, .message = "hm" },
        .{ .start = 9, .end = 9, .severity = .hint, .message = "" },
        .{ .start = 10, .end = 10, .severity = .information, .message = "end" },
    });
    ed.setDiagnostics(.init(arena, items));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try render(&ed, &out, gpa, 8, 40);
    const red = comptime Diagnostics.Severity.code(.@"error");
    const yellow = comptime Diagnostics.Severity.code(.warning);
    try std.testing.expect(mem.find(u8, out.items, red ++ "E \x1b[m  1 ab \x1b[m\x1b[4mcd\x1b[m" ++
        red ++ "     ■ bad\x1b[m\x1b[K") != null);
    // Only the cursor line has its message.
    try std.testing.expect(mem.find(u8, out.items, yellow ++ "W \x1b[m\x1b[2m  1 \x1b[me\x1b[m\x1b[4mf\x1b[m\x1b[K") != null);
    try std.testing.expect(mem.find(u8, out.items, "hm") == null);

    for (0..5) |_| {
        for (1..9) |rows| for (1..45) |cols| {
            out.clearRetainingCapacity();
            try render(&ed, &out, gpa, rows, cols);
        };
        try ed.feed('j');
    }
}

test "problems are listed" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    for (" d") |k| try ed.feed(k);
    try std.testing.expectEqualStrings("No diagnostics found", ed.message.items);
    try ed.text.appendSlice(gpa, "ab cd\nef");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const items = try arena.allocator().dupe(Diagnostics.Item, &.{
        .{ .start = 3, .end = 5, .severity = .warning, .message = "odd" },
        .{ .start = 7, .end = 8, .severity = .@"error", .message = "bad" },
    });
    ed.setDiagnostics(.init(arena, items));
    for (" d") |k| try ed.feed(k);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (1..12) |rows| for (1..150) |cols| {
        out.clearRetainingCapacity();
        try render(&ed, &out, gpa, rows, cols);
    };
    try std.testing.expect(mem.find(u8, out.items, "\x1b[7m> E    2: 2 ▏bad") != null);
    const yellow = comptime Diagnostics.Severity.code(.warning);
    try std.testing.expect(mem.find(u8, out.items, "  " ++ yellow ++ "W    1: 4 \x1b[m▏odd") != null);

    // The server may send news while the picker is open.
    ed.setDiagnostics(.init(.init(gpa), &.{}));
    try ed.feed('\r');
    try std.testing.expectEqual(7, ed.cursor);
    try ed.feed(0x0f); // Ctrl-O
    try std.testing.expectEqual(0, ed.cursor);
}

test drawText {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, usize, usize, []const u8 }{
        .{ "hello", 0, 3, "hel" },
        .{ "hello", 2, 10, "llo" },
        .{ "a\tb", 0, 80, "a       b" },
        .{ "a\tb", 4, 80, "    b" },
        .{ "\x1b[31m\xff", 0, 80, "^[[31m?" },
        .{ "日本", 1, 3, " 本" },
        .{ "日本", 0, 3, "日 " },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try drawText(&out, gpa, case[0], case[1], case[2]);
        try std.testing.expectEqualStrings(case[3], out.items);
    }
}

test "relative line numbers" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text.appendSlice(gpa, "a\nb\nc\nd");
    for ("jj") |k| try ed.feed(k);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try render(&ed, &out, gpa, 7, 20);
    try std.testing.expect(mem.startsWith(u8, out.items, "\x1b[?25l\x1b[H" ++
        "\x1b[2m  2 \x1b[ma\x1b[K\r\n" ++
        "\x1b[2m  1 \x1b[mb\x1b[K\r\n" ++
        "  3 c\x1b[K\r\n" ++
        "\x1b[2m  1 \x1b[md\x1b[K\r\n" ++
        "~\x1b[K\r\n"));
    try std.testing.expect(mem.find(u8, out.items, "\x1b[3;5H") != null);

    // Too narrow for numbers.
    out.clearRetainingCapacity();
    try render(&ed, &out, gpa, 7, 8);
    try std.testing.expect(mem.startsWith(u8, out.items, "\x1b[?25l\x1b[Ha\x1b[K\r\n"));
    try std.testing.expect(mem.find(u8, out.items, "\x1b[3;1H") != null);
}
