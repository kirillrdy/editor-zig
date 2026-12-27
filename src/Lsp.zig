//! Language server client: runs the server for the current file, asks it for
//! completions, definitions, references and implementations, and passes on the
//! errors it finds. Never blocks: main.zig polls the pipes, and calls `receive`
//! and `update`.
const Lsp = @This();

const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const Io = std.Io;
const Allocator = mem.Allocator;
const Value = std.json.Value;
const Editor = @import("Editor.zig");
const Picker = @import("Picker.zig");
const Completion = @import("Completion.zig");
const Diagnostics = @import("Diagnostics.zig");

const max_message = 256 * 1024 * 1024;

gpa: Allocator,
io: Io,
/// Servers that could not be started, or died.
failed: [servers.len]bool = @splat(false),

server: ?usize = null,
child: std.process.Child = undefined,
/// The server answered `initialize`.
ready: bool = false,
/// Whether characters within a line count in bytes, or in UTF-16 units.
utf8: bool = false,
/// Whether the server can look up implementations. Many cannot, zls for one.
implementations: bool = false,
/// Whether the server wants to know about saves. Others may quit if told, like
/// nil.
saves: bool = false,
/// Characters that ask for completions without waiting for a word.
triggers: std.ArrayList(u8) = .empty,
incoming: std.ArrayList(u8) = .empty,
outgoing: std.ArrayList(u8) = .empty,
next_id: i64 = 1,

document: ?Document = null,
completion_request: ?Request = null,
lookup_request: ?Request = null,

const Server = struct {
    argv: []const []const u8,
    /// Files that mark the top directory of a project.
    markers: []const []const u8,
};

const servers = [_]Server{
    .{ .argv = &.{"zls"}, .markers = &.{ "zls.json", "build.zig", ".git" } },
    .{ .argv = &.{"nil"}, .markers = &.{ "flake.nix", ".git" } },
    .{ .argv = &.{"gopls"}, .markers = &.{ "go.work", "go.mod", ".git" } },
    .{ .argv = &.{"lua-language-server"}, .markers = &.{ ".luarc.json", ".git" } },
    .{
        .argv = &.{ "typescript-language-server", "--stdio" },
        .markers = &.{ "tsconfig.json", "package.json", ".git" },
    },
};

const Language = struct { extension: []const u8, id: []const u8, server: usize };

const languages = [_]Language{
    .{ .extension = ".zig", .id = "zig", .server = 0 },
    .{ .extension = ".zon", .id = "zig", .server = 0 },
    .{ .extension = ".nix", .id = "nix", .server = 1 },
    .{ .extension = ".go", .id = "go", .server = 2 },
    .{ .extension = ".lua", .id = "lua", .server = 3 },
    .{ .extension = ".ts", .id = "typescript", .server = 4 },
    .{ .extension = ".tsx", .id = "typescriptreact", .server = 4 },
    .{ .extension = ".js", .id = "javascript", .server = 4 },
    .{ .extension = ".jsx", .id = "javascriptreact", .server = 4 },
};

const Document = struct {
    /// As in the editor, to notice when it opens another file.
    path: []u8,
    /// Null if no server handles the file.
    language: ?Language = null,
    uri: []u8 = &.{},
    opened: bool = false,
    version: i64 = 1,
    /// The editor's edit count when the server last got the text.
    synced: usize = 0,
    /// The editor's save count when the server was last told of one.
    saved: usize = 0,
};

/// A request that has not been answered yet.
const Request = struct {
    id: i64,
    line: usize,
    /// In units of the negotiated encoding.
    character: usize,
};

pub fn init(gpa: Allocator, io: Io) Lsp {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(lsp: *Lsp) void {
    lsp.stop();
    lsp.freeDocument();
    lsp.triggers.deinit(lsp.gpa);
    lsp.incoming.deinit(lsp.gpa);
    lsp.outgoing.deinit(lsp.gpa);
}

fn freeDocument(lsp: *Lsp) void {
    const doc = lsp.document orelse return;
    lsp.gpa.free(doc.path);
    lsp.gpa.free(doc.uri);
    lsp.document = null;
}

// ---------------------------------------------------------------- following the editor

/// Bring the server up to date with the editor. Call after handling keys, and
/// after `receive`.
pub fn update(lsp: *Lsp, ed: *Editor) !void {
    try lsp.follow(ed);
    // Always, because polling reports a pipe that has room until this is done.
    try lsp.flush(ed);
}

fn follow(lsp: *Lsp, ed: *Editor) !void {
    const path = ed.path orelse "";
    if (lsp.document == null or !mem.eql(u8, lsp.document.?.path, path)) try lsp.switchTo(ed, path);

    const doc = &lsp.document.?;
    const language = doc.language orelse {
        ed.completion_wanted = false;
        if (ed.lookup_wanted != null) try ed.say("No language server for this file", .{});
        ed.lookup_wanted = null;
        return;
    };
    if (ed.lookup_wanted) |lookup| try ed.say("Looking for the {t}...", .{lookup});
    if (!lsp.ready) return; // requests wait
    if (!doc.opened) {
        const text = try lsp.documentText(ed);
        defer lsp.gpa.free(text);
        try lsp.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = doc.uri,
            .languageId = language.id,
            .version = doc.version,
            .text = text,
        } });
        doc.opened = true;
        doc.synced = ed.edit_count;
        doc.saved = ed.save_count;
        ed.completion_triggers = lsp.triggers.items;
    }
    // While typing, only completions need the server to keep up.
    if (ed.mode != .insert) try lsp.syncText(ed);
    if (doc.saved != ed.save_count) {
        doc.saved = ed.save_count;
        if (lsp.saves) try lsp.notify("textDocument/didSave", .{ .textDocument = .{ .uri = doc.uri } });
    }
    if (ed.completion_wanted) {
        ed.completion_wanted = false;
        lsp.completion_request = try lsp.ask(ed, "textDocument/completion", null);
    }
    if (ed.lookup_wanted == .implementation and !lsp.implementations) {
        ed.lookup_wanted = null;
        try ed.say("{s} cannot find implementations", .{servers[lsp.server.?].argv[0]});
    }
    if (ed.lookup_wanted) |lookup| {
        // Stays wanted until the answer; any key takes it back.
        if (lsp.lookup_request == null) lsp.lookup_request = switch (lookup) {
            .definition => try lsp.ask(ed, "textDocument/definition", null),
            .references => try lsp.ask(ed, "textDocument/references", .{ .includeDeclaration = true }),
            .implementation => try lsp.ask(ed, "textDocument/implementation", null),
        };
    } else lsp.lookup_request = null;
}

fn switchTo(lsp: *Lsp, ed: *Editor, path: []const u8) !void {
    const gpa = lsp.gpa;
    ed.completion_triggers = "";
    lsp.completion_request = null;
    lsp.lookup_request = null;
    if (lsp.document) |doc| if (doc.opened)
        try lsp.notify("textDocument/didClose", .{ .textDocument = .{ .uri = doc.uri } });
    lsp.freeDocument();
    lsp.document = .{ .path = try gpa.dupe(u8, path) };

    const language = for (languages) |l| {
        if (mem.endsWith(u8, path, l.extension)) break l;
    } else return lsp.stop();
    if (lsp.failed[language.server]) return lsp.stop();

    const cwd = std.process.currentPathAlloc(lsp.io, gpa) catch return lsp.stop();
    defer gpa.free(cwd);
    const full = try std.fs.path.resolve(gpa, &.{ cwd, path });
    defer gpa.free(full);
    lsp.document.?.uri = try fileUri(gpa, full);

    if (lsp.server != language.server) {
        lsp.stop();
        lsp.launch(language.server, lsp.findRoot(language.server, full)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            lsp.failed[language.server] = true;
            try ed.say("No completion: cannot run {s}", .{servers[language.server].argv[0]});
            return;
        };
    }
    lsp.document.?.language = language;
}

/// Nearest directory above `path` with one of the server's markers. Without
/// any, the directory of the file.
fn findRoot(lsp: *Lsp, server: usize, path: []const u8) []const u8 {
    const parent = std.fs.path.dirname(path) orelse "/";
    var dir = parent;
    while (true) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for (servers[server].markers) |marker| {
            const file = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, marker }) catch continue;
            Io.Dir.cwd().access(lsp.io, file, .{}) catch continue;
            return dir;
        }
        dir = std.fs.path.dirname(dir) orelse return parent;
    }
}

/// The text as it would be saved. Bytes that are not valid UTF-8 cannot be
/// sent, so they are replaced, one for one to keep the positions right.
fn documentText(lsp: *Lsp, ed: *const Editor) ![]u8 {
    const text = try mem.concat(lsp.gpa, u8, &.{ ed.text.items, if (ed.final_newline) "\n" else "" });
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len > 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..len])) {
            i += len;
        } else {
            text[i] = '?';
            i += 1;
        }
    }
    return text;
}

/// Send the text if it changed.
fn syncText(lsp: *Lsp, ed: *Editor) !void {
    const doc = &lsp.document.?;
    if (doc.synced == ed.edit_count) return;
    doc.version += 1;
    doc.synced = ed.edit_count;
    const text = try lsp.documentText(ed);
    defer lsp.gpa.free(text);
    try lsp.notify("textDocument/didChange", .{
        .textDocument = .{ .uri = doc.uri, .version = doc.version },
        .contentChanges = .{.{ .text = text }},
    });
}

const ReferenceContext = struct { includeDeclaration: bool };

/// Send a request about the text at the cursor. `context` is for references.
fn ask(lsp: *Lsp, ed: *Editor, method: []const u8, context: ?ReferenceContext) !Request {
    try lsp.syncText(ed);
    const doc = &lsp.document.?;
    const start = ed.lineStart(ed.cursor);
    const request: Request = .{
        .id = lsp.next_id,
        .line = mem.countScalar(u8, ed.text.items[0..start], '\n'),
        .character = lsp.units(ed.text.items[start..ed.cursor]),
    };
    lsp.next_id += 1;
    try lsp.send(.{
        .jsonrpc = "2.0",
        .id = request.id,
        .method = method,
        .params = .{
            .textDocument = .{ .uri = doc.uri },
            .position = .{ .line = request.line, .character = request.character },
            .context = context,
        },
    });
    return request;
}

// ---------------------------------------------------------------- the process

fn launch(lsp: *Lsp, server: usize, root: []const u8) !void {
    const gpa = lsp.gpa;
    lsp.child = try std.process.spawn(lsp.io, .{
        .argv = servers[server].argv,
        .cwd = .{ .path = root },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    lsp.server = server;
    errdefer lsp.stop();
    try setNonBlocking(lsp.child.stdin.?.handle);
    try setNonBlocking(lsp.child.stdout.?.handle);

    const uri = try fileUri(gpa, root);
    defer gpa.free(uri);
    // The answer has id 0.
    try lsp.send(.{
        .jsonrpc = "2.0",
        .id = 0,
        .method = "initialize",
        .params = .{
            .processId = null,
            .clientInfo = .{ .name = "editor" },
            .rootUri = uri,
            .workspaceFolders = .{.{ .uri = uri, .name = std.fs.path.basename(root) }},
            .capabilities = .{
                .general = .{ .positionEncodings = .{ "utf-8", "utf-16" } },
                .textDocument = .{
                    .synchronization = .{ .didSave = true },
                    .publishDiagnostics = .{ .versionSupport = true },
                    .completion = .{
                        .completionItem = .{ .snippetSupport = false },
                        .contextSupport = false,
                    },
                },
            },
        },
    });
}

fn stop(lsp: *Lsp) void {
    if (lsp.server == null) return;
    lsp.child.kill(lsp.io);
    lsp.server = null;
    lsp.ready = false;
    lsp.completion_request = null;
    lsp.lookup_request = null;
    lsp.incoming.clearRetainingCapacity();
    lsp.outgoing.clearRetainingCapacity();
    lsp.triggers.clearRetainingCapacity();
}

/// The server died or talks nonsense: go on without it.
fn fail(lsp: *Lsp, ed: *Editor) !void {
    const server = lsp.server orelse return;
    lsp.failed[server] = true;
    lsp.stop();
    if (lsp.document) |*doc| doc.language = null;
    ed.completion_triggers = "";
    ed.clearDiagnostics();
    try ed.say("{s} stopped: no more completion", .{servers[server].argv[0]});
}

pub fn setNonBlocking(fd: posix.fd_t) !void {
    const flags = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(flags) != .SUCCESS) return error.Unexpected;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    const rc = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(flags)) | nonblock);
    if (posix.errno(rc) != .SUCCESS) return error.Unexpected;
}

/// What to poll for. Entries with a negative descriptor are ignored by poll.
pub fn pollFds(lsp: *const Lsp) [2]posix.pollfd {
    const running = lsp.server != null;
    return .{
        .{
            .fd = if (running) lsp.child.stdout.?.handle else -1,
            .events = posix.POLL.IN,
            .revents = 0,
        },
        .{
            .fd = if (running and lsp.outgoing.items.len > 0) lsp.child.stdin.?.handle else -1,
            .events = posix.POLL.OUT,
            .revents = 0,
        },
    };
}

fn notify(lsp: *Lsp, method: []const u8, params: anytype) !void {
    try lsp.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
}

/// Queue a message; `flush` writes it.
fn send(lsp: *Lsp, message: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(lsp.gpa, message, .{ .emit_null_optional_fields = false });
    defer lsp.gpa.free(body);
    try lsp.outgoing.print(lsp.gpa, "Content-Length: {d}\r\n\r\n", .{body.len});
    try lsp.outgoing.appendSlice(lsp.gpa, body);
}

/// Write as much as the pipe takes.
fn flush(lsp: *Lsp, ed: *Editor) !void {
    var done: usize = 0;
    while (lsp.server != null and done < lsp.outgoing.items.len) {
        const rest = lsp.outgoing.items[done..];
        const rc = posix.system.write(lsp.child.stdin.?.handle, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => done += @intCast(rc),
            .INTR => {},
            .AGAIN => break,
            else => return lsp.fail(ed),
        }
    }
    try lsp.outgoing.replaceRange(lsp.gpa, 0, done, "");
}

/// Read what the server sent, and act on every complete message.
pub fn receive(lsp: *Lsp, ed: *Editor) !void {
    while (lsp.server != null) {
        const space = try lsp.incoming.addManyAsSlice(lsp.gpa, 64 * 1024);
        const result = posix.read(lsp.child.stdout.?.handle, space);
        const n = result catch 0;
        lsp.incoming.shrinkRetainingCapacity(lsp.incoming.items.len - space.len + n);
        if (result) |_| {
            if (n == 0) return lsp.fail(ed);
        } else |err| {
            if (err != error.WouldBlock) return lsp.fail(ed);
            break;
        }
    }

    var used: usize = 0;
    while (lsp.server != null) {
        const next = nextMessage(lsp.incoming.items[used..]) catch return lsp.fail(ed);
        const message = next orelse break;
        try lsp.handle(ed, message.body);
        used += message.len;
    }
    if (lsp.server != null) try lsp.incoming.replaceRange(lsp.gpa, 0, used, "");
}

const Message = struct { body: []const u8, len: usize };

/// The first message in `data`, or null if it is not complete yet.
fn nextMessage(data: []const u8) !?Message {
    const end = mem.find(u8, data, "\r\n\r\n") orelse
        return if (data.len > 4096) error.InvalidHeader else null;
    var length: ?usize = null;
    var it = mem.splitSequence(u8, data[0..end], "\r\n");
    while (it.next()) |line| {
        const name, const value = mem.cutScalar(u8, line, ':') orelse return error.InvalidHeader;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length"))
            length = try std.fmt.parseInt(usize, mem.trim(u8, value, " "), 10);
    }
    const len = length orelse return error.InvalidHeader;
    if (len > max_message) return error.InvalidHeader;
    const start_of_body = end + 4;
    if (data.len - start_of_body < len) return null;
    return .{ .body = data[start_of_body..][0..len], .len = start_of_body + len };
}

// ---------------------------------------------------------------- messages

fn handle(lsp: *Lsp, ed: *Editor, body: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(lsp.gpa);
    var keep_arena = false;
    defer if (!keep_arena) arena.deinit();
    const message = std.json.parseFromSliceLeaky(Value, arena.allocator(), body, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // skip what we cannot read
    };

    const id = get(message, "id") orelse {
        // Of the notifications, only this one matters to us.
        const method = string(message, "method") orelse return;
        if (!mem.eql(u8, method, "textDocument/publishDiagnostics")) return;
        const diagnostics = try lsp.parseDiagnostics(ed, get(message, "params") orelse return, &arena);
        if (diagnostics) |d| {
            keep_arena = true;
            ed.setDiagnostics(d);
        }
        return;
    };
    if (string(message, "method")) |method| return lsp.answer(id, method, message);
    if (id != .integer) return;
    const result = get(message, "result") orelse .null;

    if (id.integer == 0) return lsp.initialized(result);
    if (lsp.lookup_request) |request| if (request.id == id.integer) {
        lsp.lookup_request = null;
        const lookup = ed.lookup_wanted orelse return;
        ed.lookup_wanted = null;
        ed.message.clearRetainingCapacity();
        keep_arena = try lsp.finishLookup(ed, lookup, result, &arena);
        return;
    };
    const request = lsp.completion_request orelse return;
    if (request.id != id.integer) return; // superseded by a newer request
    lsp.completion_request = null;
    const completion = try lsp.parseCompletion(ed, request, result, &arena);
    keep_arena = true;
    try ed.showCompletion(completion);
}

/// The result refers to `arena` and takes it over. Null if this is about
/// another file or an older version of the text.
fn parseDiagnostics(lsp: *Lsp, ed: *Editor, params: Value, arena: *std.heap.ArenaAllocator) !?Diagnostics {
    const doc = lsp.document orelse return null;
    // Positions would be off. An answer to the newer text will follow.
    if (!doc.opened or doc.synced != ed.edit_count) return null;
    if (get(params, "version")) |version| {
        if (version == .integer and version.integer != doc.version) return null;
    }
    // Compare paths, since servers may encode characters differently.
    const theirs = try uriPath(arena.allocator(), string(params, "uri") orelse return null) orelse return null;
    const ours = (try uriPath(arena.allocator(), doc.uri)).?;
    if (!mem.eql(u8, theirs, ours)) return null;

    const text = ed.text.items;
    const source = array(get(params, "diagnostics"));
    const starts = try lineStarts(arena.allocator(), text);
    var items: std.ArrayList(Diagnostics.Item) = try .initCapacity(arena.allocator(), source.len);
    for (source) |value| {
        const range = get(value, "range") orelse continue;
        const start = lsp.offset(text, starts, position(get(range, "start")) orelse continue);
        const end = lsp.offset(text, starts, position(get(range, "end")) orelse continue);
        const severity: Diagnostics.Severity = switch (get(value, "severity") orelse .null) {
            .integer => |n| switch (n) {
                2 => .warning,
                3 => .information,
                4 => .hint,
                else => .@"error",
            },
            else => .@"error",
        };
        items.appendAssumeCapacity(.{
            .start = start,
            .end = @max(start, end),
            .severity = severity,
            .message = string(value, "message") orelse "",
        });
    }
    return .init(arena.*, items.items);
}

/// Jump to the place that was found, or let the user pick if there are more.
/// `result` is a location, a list of them, or null. Returns whether `arena`
/// was taken over.
fn finishLookup(
    lsp: *Lsp,
    ed: *Editor,
    lookup: Editor.Lookup,
    result: Value,
    arena: *std.heap.ArenaAllocator,
) !bool {
    const a = arena.allocator();
    const title = switch (lookup) {
        .definition => "LSP Definitions",
        .references => "LSP References",
        .implementation => "LSP Implementations",
    };
    const doc = lsp.document orelse return false;
    const current_path = try uriPath(a, doc.uri) orelse return false;
    const current_line = mem.countScalar(u8, ed.text.items[0..ed.cursor], '\n');

    var files: std.StringHashMapUnmanaged(File) = .empty;
    try files.put(a, current_path, .{
        .text = ed.text.items,
        .starts = try lineStarts(a, ed.text.items),
    });
    var locations: std.ArrayList(Picker.Location) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    const list = if (result == .array) result.array.items else (&result)[0..1];
    for (list) |value| {
        // Some servers send the newer LocationLink.
        const uri = string(value, "uri") orelse string(value, "targetUri") orelse continue;
        const range = get(value, "range") orelse get(value, "targetSelectionRange") orelse continue;
        const at = position(get(range, "start")) orelse continue;
        const path = try uriPath(a, uri) orelse continue;
        // Like Telescope, leave out the reference we are looking at.
        if (lookup == .references and at.line == current_line and mem.eql(u8, path, current_path)) continue;

        const entry = try files.getOrPut(a, path);
        if (!entry.found_existing) entry.value_ptr.* = try lsp.readFile(a, path);
        const file = entry.value_ptr.*;
        var location: Picker.Location = .{ .path = path, .line = at.line, .offset = 0 };
        var text: []const u8 = "";
        if (at.line < file.starts.len) {
            const start = file.starts[at.line];
            location.offset = lsp.offset(file.text, file.starts, at) - start;
            text = file.text[start .. mem.findScalarPos(u8, file.text, start, '\n') orelse file.text.len];
        }
        try locations.append(a, location);
        try labels.append(a, try std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{
            ed.relativePath(path), location.line + 1, location.offset + 1, mem.trim(u8, text, " \t\r"),
        }));
    }

    switch (locations.items.len) {
        0 => try ed.say("No {s} found", .{title}),
        1 => try ed.goTo(locations.items[0]),
        else => {
            try ed.pickLocation(.{
                .arena = arena.*,
                .title = title,
                .list = locations.items,
                .current_path = current_path,
                .current_text = ed.text.items,
            }, labels.items);
            return true;
        },
    }
    return false;
}

const File = struct { text: []const u8, starts: []const usize };

/// Empty if the file cannot be read.
fn readFile(lsp: *Lsp, arena: Allocator, path: []const u8) !File {
    const text = Io.Dir.cwd().readFileAlloc(lsp.io, path, arena, .limited(max_message)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
    return .{ .text = text, .starts = try lineStarts(arena, text) };
}

/// Servers may wait for an answer to their requests, even if it says nothing.
fn answer(lsp: *Lsp, id: Value, method: []const u8, message: Value) !void {
    if (mem.eql(u8, method, "workspace/configuration")) {
        // One setting per item asked for.
        const params = get(message, "params") orelse .null;
        const count = array(get(params, "items")).len;
        const settings = try lsp.gpa.alloc(?bool, count);
        defer lsp.gpa.free(settings);
        @memset(settings, null);
        return lsp.send(.{ .jsonrpc = "2.0", .id = id, .result = settings });
    }
    try lsp.send(.{ .jsonrpc = "2.0", .id = id, .result = null });
}

fn initialized(lsp: *Lsp, result: Value) !void {
    const capabilities = get(result, "capabilities") orelse .null;
    const encoding = string(capabilities, "positionEncoding") orelse "utf-16";
    lsp.utf8 = mem.eql(u8, encoding, "utf-8");
    // Either a boolean or options.
    lsp.implementations = switch (get(capabilities, "implementationProvider") orelse .null) {
        .bool => |b| b,
        .object => true,
        else => false,
    };
    lsp.saves = wantsSaves(capabilities);
    const provider = get(capabilities, "completionProvider") orelse .null;
    lsp.triggers.clearRetainingCapacity();
    for (array(get(provider, "triggerCharacters"))) |trigger| {
        // Blanks as triggers would open the menu all the time.
        if (trigger == .string and trigger.string.len == 1 and trigger.string[0] > ' ')
            try lsp.triggers.append(lsp.gpa, trigger.string[0]);
    }
    try lsp.notify("initialized", struct {}{});
    lsp.ready = true;
}

fn wantsSaves(capabilities: Value) bool {
    const sync = get(capabilities, "textDocumentSync") orelse return false;
    // Just a number is the old way to ask for everything, except for 0.
    if (sync == .integer) return sync.integer != 0;
    // Either a boolean or options.
    return switch (get(sync, "save") orelse .null) {
        .bool => |b| b,
        .object => true,
        else => false,
    };
}

/// The completions refer to `arena`, which the result takes over.
fn parseCompletion(
    lsp: *Lsp,
    ed: *Editor,
    request: Request,
    result: Value,
    arena: *std.heap.ArenaAllocator,
) !Completion {
    const text = ed.text.items;
    const word_start = ed.wordStart(ed.cursor);
    const line_start = ed.lineStart(ed.cursor);

    // Either a list of items, or an object that has one.
    const source = array(if (result == .array) result else get(result, "items"));
    var items: std.ArrayList(Completion.Item) = try .initCapacity(arena.allocator(), source.len);
    for (source) |value| {
        const label = string(value, "label") orelse continue;
        var item: Completion.Item = .{
            .label = mem.trim(u8, label, " "),
            .kind = "",
            .detail = string(value, "detail") orelse "",
            .filter = string(value, "filterText") orelse label,
            .sort = string(value, "sortText") orelse label,
            .insert = string(value, "insertText") orelse label,
            .start = word_start,
            .after = 0,
        };
        if (get(value, "kind")) |kind| if (kind == .integer) {
            const names = @typeInfo(Kind).@"enum".field_names;
            if (kind.integer >= 1 and kind.integer <= names.len) item.kind = names[@intCast(kind.integer - 1)];
        };
        if (get(value, "textEdit")) |edit| {
            const range = get(edit, "range") orelse continue;
            const from = position(get(range, "start")) orelse continue;
            const to = position(get(range, "end")) orelse continue;
            if (from.line != request.line or to.line != request.line) continue;
            item.insert = string(edit, "newText") orelse continue;
            // Since the request only the word at the cursor can have changed.
            item.start = line_start + lsp.bytes(text[line_start..ed.cursor], from.character);
            item.after = lsp.bytes(text[ed.cursor..ed.lineEnd(ed.cursor)], to.character -| request.character);
        }
        items.appendAssumeCapacity(item);
    }
    const incomplete = get(result, "isIncomplete") orelse .null;
    return .{
        .arena = arena.*,
        .items = items.items,
        .incomplete = incomplete == .bool and incomplete.bool,
        .word_start = word_start,
    };
}

/// CompletionItemKind, which counts from 1.
const Kind = enum {
    Text,
    Method,
    Function,
    Constructor,
    Field,
    Variable,
    Class,
    Interface,
    Module,
    Property,
    Unit,
    Value,
    Enum,
    Keyword,
    Snippet,
    Color,
    File,
    Reference,
    Folder,
    EnumMember,
    Constant,
    Struct,
    Event,
    Operator,
    TypeParameter,
};

// ---------------------------------------------------------------- helpers

fn get(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: Value, key: []const u8) ?[]const u8 {
    const v = get(value, key) orelse return null;
    return if (v == .string) v.string else null;
}

fn array(value: ?Value) []const Value {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

const Position = struct { line: usize, character: usize };

fn position(value: ?Value) ?Position {
    const line = get(value orelse return null, "line") orelse return null;
    const character = get(value.?, "character") orelse return null;
    if (line != .integer or character != .integer) return null;
    return .{
        .line = std.math.cast(usize, line.integer) orelse return null,
        .character = std.math.cast(usize, character.integer) orelse return null,
    };
}

/// UTF-16 units of the character that starts with `byte`, counting none for
/// the bytes that continue it.
fn utf16Units(byte: u8) usize {
    return switch (byte) {
        0x80...0xbf => 0,
        0xf0...0xff => 2,
        else => 1,
    };
}

/// Length of `text` in the units of the negotiated encoding.
fn units(lsp: *const Lsp, text: []const u8) usize {
    if (lsp.utf8) return text.len;
    var count: usize = 0;
    for (text) |byte| count += utf16Units(byte);
    return count;
}

/// How many bytes of `text` the first `count` units take.
fn bytes(lsp: *const Lsp, text: []const u8, count: usize) usize {
    if (lsp.utf8) return @min(count, text.len);
    var seen: usize = 0;
    for (text, 0..) |byte, i| {
        if (seen >= count and utf16Units(byte) > 0) return i;
        seen += utf16Units(byte);
    }
    return text.len;
}

fn lineStarts(gpa: Allocator, text: []const u8) ![]const usize {
    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(gpa);
    try starts.append(gpa, 0);
    for (text, 0..) |byte, i| if (byte == '\n') try starts.append(gpa, i + 1);
    return starts.toOwnedSlice(gpa);
}

fn offset(lsp: *const Lsp, text: []const u8, starts: []const usize, at: Position) usize {
    if (at.line >= starts.len) return text.len;
    const start = starts[at.line];
    const end = if (at.line + 1 < starts.len) starts[at.line + 1] - 1 else text.len;
    return start + lsp.bytes(text[start..end], at.character);
}

fn fileUri(gpa: Allocator, path: []const u8) ![]u8 {
    var uri: std.ArrayList(u8) = .empty;
    errdefer uri.deinit(gpa);
    try uri.appendSlice(gpa, "file://");
    for (path) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '-', '_', '.', '~' => try uri.append(gpa, c),
        else => try uri.print(gpa, "%{X:0>2}", .{c}),
    };
    return uri.toOwnedSlice(gpa);
}

/// The path in a file URI, or null for any other.
fn uriPath(gpa: Allocator, uri: []const u8) !?[]u8 {
    const encoded = mem.cutPrefix(u8, uri, "file://") orelse return null;
    if (encoded.len == 0 or encoded[0] != '/') return null;
    const path = try gpa.dupe(u8, encoded);
    defer gpa.free(path);
    return try gpa.dupe(u8, std.Uri.percentDecodeInPlace(path));
}

// ---------------------------------------------------------------- tests

test nextMessage {
    const bytes_in = "Content-Length: 2\r\nContent-Type: x\r\n\r\n{}Content-Length: 5\r\n\r\n{";
    const first = (try nextMessage(bytes_in)).?;
    try std.testing.expectEqualStrings("{}", first.body);
    try std.testing.expectEqual(null, try nextMessage(bytes_in[first.len..]));
    try std.testing.expectEqual(null, try nextMessage("Content-Le"));
    try std.testing.expectError(error.InvalidHeader, nextMessage("hello\r\n\r\n"));
}

test wantsSaves {
    const gpa = std.testing.allocator;
    for ([_]struct { []const u8, bool }{
        .{ "{}", false },
        .{ "{\"textDocumentSync\":{\"change\":2,\"openClose\":true}}", false },
        .{ "{\"textDocumentSync\":{\"save\":false}}", false },
        .{ "{\"textDocumentSync\":{\"save\":true}}", true },
        .{ "{\"textDocumentSync\":{\"save\":{\"includeText\":false}}}", true },
        .{ "{\"textDocumentSync\":0}", false },
        .{ "{\"textDocumentSync\":1}", true },
    }) |case| {
        const parsed = try std.json.parseFromSlice(Value, gpa, case[0], .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case[1], wantsSaves(parsed.value));
    }
}

test "units" {
    var lsp: Lsp = .init(std.testing.allocator, std.testing.io);
    const text = "aé日😀b";
    try std.testing.expectEqual(6, lsp.units(text));
    try std.testing.expectEqual(0, lsp.bytes(text, 0));
    try std.testing.expectEqual(3, lsp.bytes(text, 2));
    try std.testing.expectEqual(10, lsp.bytes(text, 5));
    try std.testing.expectEqual(text.len, lsp.bytes(text, 99));
    lsp.utf8 = true;
    try std.testing.expectEqual(text.len, lsp.units(text));
}

test "file uri" {
    const uri = try fileUri(std.testing.allocator, "/a b/é.zig");
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqualStrings("file:///a%20b/%C3%A9.zig", uri);
    const path = (try uriPath(std.testing.allocator, uri)).?;
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/a b/é.zig", path);
    try std.testing.expectEqual(null, try uriPath(std.testing.allocator, "https://x/y"));
}

test "definition response" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = "x\n  é here\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const a = try std.fs.path.join(gpa, &.{ dir, "a" });
    defer gpa.free(a);

    var ed: Editor = .init(gpa, io);
    defer ed.deinit();
    var lsp: Lsp = .init(gpa, io);
    defer lsp.deinit();
    try ed.open(a);
    const answers = struct {
        fn give(l: *Lsp, e: *Editor, base: []const u8, file: []const u8) !void {
            const body = try std.fmt.allocPrint(l.gpa,
                \\{{"id":3,"result":[{{"uri":"file://{s}/{s}","range":{{"start":{{"line":1,"character":4}}}}}}]}}
            , .{ base, file });
            defer l.gpa.free(body);
            // As update() does when the editor switches files.
            const full = try std.fs.path.join(l.gpa, &.{ base, std.fs.path.basename(e.path.?) });
            defer l.gpa.free(full);
            l.freeDocument();
            l.document = .{
                .path = try l.gpa.dupe(u8, e.path.?),
                .uri = try fileUri(l.gpa, full),
                .opened = true,
            };
            l.lookup_request = .{ .id = 3, .line = 0, .character = 0 };
            e.lookup_wanted = .definition;
            try l.handle(e, body);
        }
    };
    try answers.give(&lsp, &ed, dir, "a"); // past the end of the line
    try std.testing.expectEqual(6, ed.cursor);
    try answers.give(&lsp, &ed, dir, "b");
    try std.testing.expect(mem.startsWith(u8, ed.text.items[ed.cursor..], "here"));

    // Unsaved changes stay.
    for ("x") |k| try ed.feed(k);
    try answers.give(&lsp, &ed, dir, "a");
    try std.testing.expect(mem.endsWith(u8, ed.path.?, "b"));
    try ed.feed('u');
    try ed.feed(0x0f); // Ctrl-O
    try std.testing.expect(mem.endsWith(u8, ed.path.?, "a"));
    try std.testing.expectEqual(6, ed.cursor);

    lsp.lookup_request = .{ .id = 4, .line = 0, .character = 0 };
    ed.lookup_wanted = .definition;
    try lsp.handle(&ed,
        \\{"id":4,"result":null}
    );
    try std.testing.expectEqualStrings("No LSP Definitions found", ed.message.items);

    // References: the one on the current line, the 2nd, is left out.
    const body = try std.fmt.allocPrint(gpa,
        \\{{"id":5,"result":[
        \\ {{"uri":"file://{0s}/a","range":{{"start":{{"line":0,"character":1}}}}}},
        \\ {{"uri":"file://{0s}/a","range":{{"start":{{"line":1,"character":0}}}}}},
        \\ {{"uri":"file://{0s}/gone","range":{{"start":{{"line":5,"character":3}}}}}},
        \\ {{"uri":"file://{0s}/b","range":{{"start":{{"line":1,"character":2}}}}}}]}}
    , .{dir});
    defer gpa.free(body);
    lsp.freeDocument();
    lsp.document = .{ .path = try gpa.dupe(u8, a), .uri = try fileUri(gpa, a), .opened = true };
    lsp.lookup_request = .{ .id = 5, .line = 1, .character = 0 };
    ed.lookup_wanted = .references;
    try lsp.handle(&ed, body);
    try std.testing.expectEqual(3, ed.picker.?.items.items.len);
    try std.testing.expect(mem.endsWith(u8, ed.picker.?.items.items[0], "/a:1:2: one"));
    try std.testing.expect(mem.endsWith(u8, ed.picker.?.items.items[2], "/b:2:3: é here"));
    for ("here\r") |k| try ed.feed(k);
    try std.testing.expect(mem.endsWith(u8, ed.path.?, "b"));
    try std.testing.expect(mem.startsWith(u8, ed.text.items[ed.cursor..], "é here"));
}

test "completion response" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    var lsp: Lsp = .init(gpa, std.testing.io);
    defer lsp.deinit();
    for ([_]u21{ 'i', 'é', '.', 'f', 'o' }) |k| try ed.feed(k);
    try std.testing.expect(ed.completion_wanted);
    lsp.completion_request = .{ .id = 7, .line = 0, .character = 4 };
    try ed.feed('o'); // typed while the server was busy
    try lsp.handle(&ed,
        \\{"id":6,"result":[{"label":"old"}]}
    );
    try std.testing.expect(ed.completion == null);
    try lsp.handle(&ed,
        \\{"id":7,"result":{"isIncomplete":false,"items":[
        \\  {"label":"bar"}, {"nonsense":1}, {"label":"foot"},
        \\  {"label":"food","kind":3,"sortText":"1","textEdit":{"newText":"food()",
        \\   "range":{"start":{"line":0,"character":2},"end":{"line":0,"character":4}}}}
        \\]}}
    );
    try std.testing.expectEqual(2, ed.completion.?.matches.items.len);
    try std.testing.expectEqualStrings("Function", ed.completion.?.selectedItem().kind);
    try ed.feed('\r');
    try std.testing.expectEqualStrings("é.food()", ed.text.items);
}

test "diagnostics" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    var lsp: Lsp = .init(gpa, std.testing.io);
    defer lsp.deinit();
    try ed.text.appendSlice(gpa, "one\né bad\nx");
    lsp.document = .{
        .path = try gpa.dupe(u8, "a b"),
        .uri = try fileUri(gpa, "/a b"),
        .opened = true,
        .synced = ed.edit_count,
    };
    const message =
        \\{"method":"textDocument/publishDiagnostics","params":{"uri":"file:///a b","diagnostics":[
        \\ {"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":5}},"message":"oh"},
        \\ {"range":{"start":{"line":9,"character":2},"end":{"line":9,"character":5}},"severity":2}, 1]}}
    ;
    try lsp.handle(&ed, message);
    const items = ed.diagnostics.?.items;
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqual(7, items[0].start);
    try std.testing.expectEqual(10, items[0].end);
    try std.testing.expectEqual(12, items[1].start);

    // They move along with the text, and undo.
    for ("ggOnew\x1b") |k| try ed.feed(k);
    try std.testing.expectEqual(11, ed.diagnostics.?.items[0].start);
    try ed.feed('u');
    try std.testing.expectEqual(7, ed.diagnostics.?.items[0].start);

    // The text is newer than what the server saw.
    const none =
        \\{"method":"textDocument/publishDiagnostics","params":{"uri":"file:///a%20b","diagnostics":[]}}
    ;
    try lsp.handle(&ed, none);
    try std.testing.expectEqual(2, ed.diagnostics.?.items.len);
    // In insert mode, they wait.
    try ed.feed('i');
    lsp.document.?.synced = ed.edit_count;
    try lsp.handle(&ed, none);
    try std.testing.expectEqual(2, ed.diagnostics.?.items.len);
    try ed.feed(0x1b);
    try std.testing.expectEqual(0, ed.diagnostics.?.items.len);
}

test "implementations need support" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    var lsp: Lsp = .init(gpa, std.testing.io);
    defer lsp.deinit();
    lsp.document = .{
        .path = try gpa.dupe(u8, ""),
        .uri = try fileUri(gpa, "/a"),
        .language = for (languages) |l| {
            if (mem.eql(u8, l.id, "go")) break l;
        } else unreachable,
        .opened = true,
        .synced = ed.edit_count,
    };
    lsp.server = 2;
    defer lsp.server = null; // there is no process to stop
    try lsp.handle(&ed,
        \\{"id":0,"result":{"capabilities":{"implementationProvider":false}}}
    );
    for ("gi") |k| try ed.feed(k);
    try lsp.follow(&ed);
    try std.testing.expectEqualStrings("gopls cannot find implementations", ed.message.items);
    try std.testing.expectEqual(null, ed.lookup_wanted);

    try lsp.handle(&ed,
        \\{"id":0,"result":{"capabilities":{"implementationProvider":{}}}}
    );
    for ("gi") |k| try ed.feed(k);
    try lsp.follow(&ed);
    try std.testing.expect(mem.find(u8, lsp.outgoing.items, "textDocument/implementation") != null);
    try std.testing.expect(lsp.lookup_request != null);
}

test "odd messages are safe" {
    const gpa = std.testing.allocator;
    var ed: Editor = .init(gpa, std.testing.io);
    defer ed.deinit();
    var lsp: Lsp = .init(gpa, std.testing.io);
    defer lsp.deinit();
    for ("iab") |k| try ed.feed(k);
    for ([_][]const u8{
        "",
        "[]",
        "{",
        "{\"id\":1}",
        "{\"id\":\"x\",\"result\":1}",
        "{\"id\":1,\"result\":null}",
        "{\"id\":1,\"error\":{\"code\":1}}",
        "{\"id\":1,\"result\":{\"items\":[1,null,{\"label\":5}]}}",
        "{\"id\":1,\"result\":[{\"label\":\"abc\",\"kind\":99,\"textEdit\":{\"range\":{\"start\":{\"line\":-1}}}}]}",
        "{\"id\":2,\"method\":\"workspace/configuration\",\"params\":{\"items\":[1,2]}}",
        "{\"id\":0,\"result\":{\"capabilities\":{\"completionProvider\":{\"triggerCharacters\":[\".\",1,\"ab\"]}}}}",
    }) |body| {
        lsp.completion_request = .{ .id = 1, .line = 0, .character = 2 };
        try lsp.handle(&ed, body);
    }
    try std.testing.expectEqualStrings(".", lsp.triggers.items);
    try std.testing.expect(mem.find(u8, lsp.outgoing.items, "\"result\":[null,null]") != null);
}
