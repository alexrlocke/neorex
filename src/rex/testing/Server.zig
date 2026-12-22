//! A fake Rex server, for testing programs that talk to Rex.
//!
//! It serves Rex's control protocol on a real Unix socket, so the program
//! under test connects with its usual client. It holds one session with one
//! window of tiled blocks, and runs each block's command in a real
//! terminal, as Rex does. The test acts as the user: it types into blocks,
//! closes them, and checks what the program asked Rex for.
//!
//! ```zig
//! var server: Server = try .init(gpa, io, environ);
//! defer server.deinit();
//! const first = try server.openWindow(&.{ "/usr/bin/my-program" });
//! try server.waitForOutput(first, "ready");
//! try server.typeInto(first, "split\r");
//! const split = try server.waitForRequest("session.new_split");
//! ```
//!
//! Programs started in a block get the environment Rex would give them:
//! `REX_BLOCK` for their block, `REX_SERVER` for this server, and
//! `REX_BIN_DIR` holding a `rex` command that answers `rex whoami`. `TMPDIR`
//! points into the server's own directory, so the files they make are
//! removed with it.
//!
//! Each block's terminal answers the queries a program sends it, as Rex's
//! terminals do: the theme, device attributes and status (see `queries`).
//! Set `answer_delay_ms` to make the answers arrive late, like those of a
//! terminal on a slow connection.
//!
//! The server only does work while the test waits on it, through
//! `waitUntil` and the waits built on it. Programs that write to their
//! terminal between waits are held up until the next one.
//!
//! It answers only the requests a single-window session needs. Anything
//! else, such as floating layers, gets a `method_not_found` error, and the
//! program under test sees Rex refuse it.

const std = @import("std");
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Client = @import("../Client.zig");
const json = @import("../json.zig");
const WebSocket = @import("../WebSocket.zig");
const ids = @import("../ids.zig");
const Pty = @import("Pty.zig");

const Server = @This();

/// The id of the one session the server holds.
pub const session_id = "session:00000000-0000-4000-8000-000000000001";
/// The id of the session's one window.
pub const window_id = "window:00000000-0000-4000-8000-000000000001";
const layer_id = "layer:00000000-0000-4000-8000-000000000001";
/// The label Rex gives a window until it's named: `Window` and the last 8
/// characters of its id.
const default_window_label = "Window " ++ window_id[window_id.len - 8 ..];

/// How long a wait lasts before it fails with `error.TestTimedOut`.
pub const wait_timeout_ms = 10_000;

/// The window's size in cells, as columns and rows. Each block's terminal
/// gets its share of it.
pub const window_size = [2]u16{ 160, 48 };

/// A block in the window, and the program running in it.
pub const Block = struct {
    id: ids.Block,
    pty: Pty,
    /// The terminal's width in cells.
    cols: u16,
    /// The terminal's height in cells.
    rows: u16,
    /// Everything the program has written to its terminal, in order.
    output: std.ArrayList(u8) = .empty,
    /// The terminal has no more output to read, because every program
    /// holding it has exited.
    drained: bool = false,
    /// The program has exited.
    exited: bool = false,
    /// The block is closed, either because the program under test asked
    /// Rex to close it or because the test did with `closeBlock`.
    closed: bool = false,
    /// The block's node in `nodes`. Unused once the block is closed.
    node: u32,
    /// The block's label, or null for Rex's default. The server owns it.
    label: ?[]u8 = null,
    /// How many bytes of `output` have been searched for queries.
    scanned: usize = 0,
    /// Answers to the program's queries that haven't been sent yet, oldest
    /// first.
    answers: std.ArrayList(Answer) = .empty,

    /// Whether the program has written `bytes` to its terminal.
    pub fn wrote(self: *const Block, bytes: []const u8) bool {
        return std.mem.indexOf(u8, self.output.items, bytes) != null;
    }
};

/// An answer that a block's terminal will send to its program.
const Answer = struct {
    /// When to send it, in milliseconds on the awake clock.
    due_ms: i64,
    bytes: []const u8,
};

/// The queries a block's terminal answers, and its answer to each.
const queries = [_]struct { query: []const u8, answer: []const u8 }{
    // the theme, which is always dark
    .{ .query = "\x1b[?996n", .answer = "\x1b[?997;1n" },
    // primary device attributes: a VT220 with color
    .{ .query = "\x1b[c", .answer = "\x1b[?62;22c" },
    // a status report: working
    .{ .query = "\x1b[5n", .answer = "\x1b[0n" },
};

/// A request the program under test sent.
pub const Request = struct {
    /// The method, such as `session.new_split`.
    method: []const u8,
    /// The payload as JSON text. A request with no payload has `null`.
    payload: []const u8,
};

gpa: Allocator,
io: std.Io,
/// The server's own directory. It holds the socket, the `rex` command,
/// and the files programs make in `TMPDIR`, and is removed by `deinit`.
dir: []const u8,
/// The server's URL, as programs find it in `REX_SERVER`.
url: []const u8,
listener: net.Server,
/// The program under test's connection, once it has connected.
conn: ?Conn = null,
/// The environment programs in blocks start with. Each also gets its own
/// `REX_BLOCK`.
env: std.process.Environ.Map,
/// Every block ever opened, in order. Closed blocks stay, so a block's
/// index never changes. Functions that take a block take this index.
blocks: std.ArrayList(Block) = .empty,
/// Every request received, in order.
requests: std.ArrayList(Request) = .empty,
/// How the program under test introduced itself in its last `hello`
/// message, as JSON text such as `{"kind":"other","name":"my-app"}`. Null
/// until a program connects. The server owns it.
identity: ?[]u8 = null,
/// The window's layout, as a tree of splits with blocks at its leaves.
/// Nodes refer to each other by index into this list, and removed nodes
/// stay in it unused.
nodes: std.ArrayList(Node) = .empty,
/// The top of the layout, or null when the window has no blocks.
root: ?u32 = null,
/// The index of the block that has focus.
focused: ?usize = null,
/// The window's label, or null for Rex's default, `default_window_label`.
/// The server owns it.
window_label: ?[]u8 = null,
/// The session view's revision, raised on every change to it.
revision: i64 = 1,
/// The sequence number of the last message sent.
seq: i64 = 0,
/// The counter that `newId` makes ids from.
last_id: u32 = 1,
/// How long a block's terminal takes to answer a query. Rex answers at
/// once. A terminal on a slow connection can take much longer.
answer_delay_ms: u32 = 0,

/// The program under test's connection.
const Conn = struct {
    stream: net.Stream,
    /// Bytes received and not yet handled.
    in: std.ArrayList(u8) = .empty,
    /// The connection has switched from HTTP to WebSocket.
    upgraded: bool = false,

    fn deinit(conn: *Conn, gpa: Allocator, io: std.Io) void {
        conn.stream.close(io);
        conn.in.deinit(gpa);
    }
};

/// A node in the layout: a block, or a split between two nodes.
const Node = struct {
    parent: ?u32 = null,
    /// Where the node sits in the window, as x, y, width and height, each
    /// a fraction of the window's size.
    rect: [4]f64 = .{ 0, 0, 1, 1 },
    kind: union(enum) {
        /// The block's index.
        block: usize,
        split: Split,
    },
};

const Split = struct {
    id: ids.Split,
    direction: Direction,
    /// The fraction of the split's space that its `before` side takes.
    ratio: f64,
    /// The left or top side.
    before: u32,
    /// The right or bottom side.
    after: u32,
};

/// Which way a split divides its space, named as Rex names them.
/// `horizontal` puts its sides next to each other, and `vertical` puts one
/// above the other.
const Direction = enum { horizontal, vertical };

/// Starts a server listening in a new directory under `/tmp`. It's not
/// under the system's temporary directory, which can have a long path,
/// because a Unix socket's path must be short. Programs in blocks start
/// with `environ`, plus the variables Rex sets.
pub fn init(gpa: Allocator, io: std.Io, environ: std.process.Environ) !Server {
    var name: [8]u8 = undefined;
    io.random(&name);
    const dir = try std.fmt.allocPrint(gpa, "/tmp/rex-{x}", .{&name});
    errdefer gpa.free(dir);
    try std.Io.Dir.createDirAbsolute(io, dir, .default_dir);
    errdefer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const bin = try std.fmt.allocPrint(gpa, "{s}/bin", .{dir});
    defer gpa.free(bin);
    try std.Io.Dir.createDirAbsolute(io, bin, .default_dir);
    const rex_cmd = try std.fmt.allocPrint(gpa, "{s}/rex", .{bin});
    defer gpa.free(rex_cmd);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = rex_cmd,
        .data = rex_script,
        .flags = .{ .permissions = .executable_file },
    });

    const sock = try std.fmt.allocPrint(gpa, "{s}/rex.sock", .{dir});
    defer gpa.free(sock);
    const url = try std.fmt.allocPrint(gpa, "unix://{s}", .{sock});
    errdefer gpa.free(url);
    const addr = try net.UnixAddress.init(sock);
    var listener = try addr.listen(io, .{});
    errdefer listener.deinit(io);

    var env = try environ.createMap(gpa);
    errdefer env.deinit();
    try env.put("REX_SERVER", url);
    try env.put("REX_BIN_DIR", bin);
    try env.put("TMPDIR", dir);

    return .{
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .url = url,
        .listener = listener,
        .env = env,
    };
}

/// The `rex` command programs in blocks find in `REX_BIN_DIR`. It answers
/// `rex whoami` with the session and the caller's block, and fails for any
/// other command.
const rex_script =
    \\#!/bin/sh
    \\case "$1" in
    \\whoami) printf '{"session_id":"
++ session_id ++
    \\","block_id":"%s"}\n' "$REX_BLOCK" ;;
    \\*) echo "fake rex: no command $1" >&2; exit 1 ;;
    \\esac
    \\
;

/// Hangs up every block's terminal and waits for their programs to end,
/// then removes the server's directory.
pub fn deinit(s: *Server) void {
    for (s.blocks.items) |*b| {
        if (!b.exited) _ = std.c.kill(b.pty.pid, .HUP);
        _ = std.c.close(b.pty.master);
        if (!b.exited) _ = std.c.waitpid(b.pty.pid, null, 0);
        b.output.deinit(s.gpa);
        b.answers.deinit(s.gpa);
        if (b.label) |l| s.gpa.free(l);
    }
    if (s.window_label) |l| s.gpa.free(l);
    s.blocks.deinit(s.gpa);
    for (s.requests.items) |r| {
        s.gpa.free(r.method);
        s.gpa.free(r.payload);
    }
    s.requests.deinit(s.gpa);
    if (s.identity) |identity| s.gpa.free(identity);
    s.nodes.deinit(s.gpa);
    if (s.conn) |*conn| conn.deinit(s.gpa, s.io);
    s.listener.deinit(s.io);
    s.env.deinit();
    std.Io.Dir.cwd().deleteTree(s.io, s.dir) catch {};
    s.gpa.free(s.url);
    s.gpa.free(s.dir);
    s.* = undefined;
}

// Acting as the user

/// Opens the window's first block and runs `argv` in it, as a user does
/// by starting a program in a new Rex window. `argv[0]` must be a path.
/// Returns the new block's index.
pub fn openWindow(s: *Server, argv: []const []const u8) !usize {
    std.debug.assert(s.root == null);
    const i = s.blocks.items.len;
    // A new node's place is the whole window.
    const leaf = try s.addNode(.{ .kind = .{ .block = i } });
    s.root = leaf;
    try s.spawnBlock(argv, leaf);
    s.focused = i;
    return i;
}

/// Types `bytes` into block `i`'s terminal. Use `\r` for the Enter key.
pub fn typeInto(s: *Server, i: usize, bytes: []const u8) !void {
    try writeAll(s.blocks.items[i].pty.master, bytes);
}

/// Closes block `i`, as a user does by closing its pane in Rex. The block
/// leaves the layout, and its program gets SIGHUP. The server keeps reading
/// the terminal until it's drained, so all the program wrote stays in
/// `output`. Closing a closed block does nothing.
pub fn closeBlock(s: *Server, i: usize) !void {
    const b = &s.blocks.items[i];
    if (b.closed) return;
    b.closed = true;
    s.removeNode(b.node);
    if (!b.exited) _ = std.c.kill(b.pty.pid, .HUP);
    if (s.focused == i) s.focused = for (s.blocks.items, 0..) |other, j| {
        if (!other.closed) break j;
    } else null;
    try s.changed();
}

/// Gives block `i` the label `label`, as a user does by renaming its pane
/// in Rex. An empty label gives back Rex's default.
pub fn setBlockLabel(s: *Server, i: usize, label: []const u8) !void {
    try s.setLabel(&s.blocks.items[i].label, label);
}

/// Gives the window the label `label`, as a user does by renaming its tab
/// in Rex. An empty label gives back Rex's default.
pub fn setWindowLabel(s: *Server, label: []const u8) !void {
    try s.setLabel(&s.window_label, label);
}

/// Puts a copy of `label` in `slot`, or null if it's empty, then tells the
/// client the view changed.
fn setLabel(s: *Server, slot: *?[]u8, label: []const u8) !void {
    const new: ?[]u8 = if (label.len > 0) try s.gpa.dupe(u8, label) else null;
    if (slot.*) |old| s.gpa.free(old);
    slot.* = new;
    try s.changed();
}

// Waiting

/// Serves the program under test until `done(context, s)` returns true.
/// `context` carries whatever `done` needs to check. Fails with
/// `error.TestTimedOut` after `wait_timeout_ms`.
///
/// ```zig
/// try server.waitUntil(i, struct {
///     fn done(index: usize, s: *const Server) bool {
///         return s.blocks.items[index].closed;
///     }
/// }.done);
/// ```
pub fn waitUntil(s: *Server, context: anytype, comptime done: fn (@TypeOf(context), *const Server) bool) !void {
    const deadline = std.Io.Clock.awake.now(s.io).toMilliseconds() + wait_timeout_ms;
    while (!done(context, s)) {
        if (std.Io.Clock.awake.now(s.io).toMilliseconds() > deadline) return error.TestTimedOut;
        try s.serve(50);
    }
}

/// Waits until block `i`'s program has written `bytes` to its terminal,
/// at any time since it started.
pub fn waitForOutput(s: *Server, i: usize, bytes: []const u8) !void {
    const Wanted = struct { i: usize, bytes: []const u8 };
    try s.waitUntil(Wanted{ .i = i, .bytes = bytes }, struct {
        fn done(w: Wanted, server: *const Server) bool {
            return server.blocks.items[w.i].wrote(w.bytes);
        }
    }.done);
}

/// Waits until block `i`'s program has exited.
pub fn waitForExit(s: *Server, i: usize) !void {
    try s.waitUntil(i, struct {
        fn done(index: usize, server: *const Server) bool {
            return server.blocks.items[index].exited;
        }
    }.done);
}

/// Waits until block `i`'s program has exited and every process holding its
/// terminal has closed it, so `output` holds all that was written. Use it,
/// not `waitForExit`, before checking what was written last: a process that
/// was handed the terminal, as a pane helper hands it to the daemon, can
/// still write after the program exits.
pub fn waitForHangup(s: *Server, i: usize) !void {
    try s.waitUntil(i, struct {
        fn done(index: usize, server: *const Server) bool {
            const b = server.blocks.items[index];
            return b.exited and b.drained;
        }
    }.done);
}

/// Waits until block `i`'s terminal has answered every query its program
/// has sent so far. With `answer_delay_ms` set, this is how a test knows
/// the last answer has been sent.
pub fn waitForAnswers(s: *Server, i: usize) !void {
    try s.waitUntil(i, struct {
        fn done(index: usize, server: *const Server) bool {
            return server.blocks.items[index].answers.items.len == 0;
        }
    }.done);
}

/// Waits until the program under test has sent a request for `method`,
/// and returns the latest one. A request sent before the wait counts too.
pub fn waitForRequest(s: *Server, method: []const u8) !Request {
    try s.waitUntil(method, struct {
        fn done(m: []const u8, server: *const Server) bool {
            return server.lastRequest(m) != null;
        }
    }.done);
    return s.lastRequest(method).?;
}

/// The latest request for `method`, or null if none has come.
pub fn lastRequest(s: *const Server, method: []const u8) ?Request {
    var i = s.requests.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, s.requests.items[i].method, method)) return s.requests.items[i];
    }
    return null;
}

/// Waits up to `timeout_ms` for something to happen, and handles it: a
/// connection, a message, a block's output, or a block's program exiting.
/// Fails with `error.TooManyBlocks` past 63 blocks that are still being
/// read.
fn serve(s: *Server, timeout_ms: i32) !void {
    const Source = union(enum) { listener, conn, block: usize };
    var fds: [64]std.c.pollfd = undefined;
    var sources: [64]Source = undefined;
    var n: usize = 0;
    const watched: std.posix.fd_t = if (s.conn) |conn| conn.stream.socket.handle else s.listener.socket.handle;
    fds[n] = .{ .fd = watched, .events = std.c.POLL.IN, .revents = 0 };
    sources[n] = if (s.conn != null) .conn else .listener;
    n += 1;
    for (s.blocks.items, 0..) |b, i| {
        if (b.drained) continue;
        if (n == fds.len) return error.TooManyBlocks;
        fds[n] = .{ .fd = b.pty.master, .events = std.c.POLL.IN, .revents = 0 };
        sources[n] = .{ .block = i };
        n += 1;
    }

    // Wake in time to send the next answer.
    var wait_ms = timeout_ms;
    const now = s.nowMs();
    for (s.blocks.items) |b| {
        if (b.answers.items.len > 0) wait_ms = @intCast(std.math.clamp(b.answers.items[0].due_ms - now, 0, wait_ms));
    }

    _ = try std.posix.poll(fds[0..n], wait_ms);
    for (fds[0..n], sources[0..n]) |fd, source| {
        if (fd.revents == 0) continue;
        switch (source) {
            .listener => s.conn = .{ .stream = try s.listener.accept(s.io) },
            .conn => try s.onConnReadable(),
            .block => |i| try s.onBlockReadable(i),
        }
    }
    s.sendDueAnswers();
    for (s.blocks.items) |*b| {
        if (!b.exited and std.c.waitpid(b.pty.pid, null, std.c.W.NOHANG) > 0) b.exited = true;
    }
}

/// The time on the awake clock, in milliseconds.
fn nowMs(s: *const Server) i64 {
    return std.Io.Clock.awake.now(s.io).toMilliseconds();
}

/// Sends each block's program the answers that are due, by typing them
/// into its terminal. If the program has already exited, the answers go
/// to whatever reads the terminal next, as they would in Rex.
fn sendDueAnswers(s: *Server) void {
    const now = s.nowMs();
    for (s.blocks.items) |*b| {
        var sent: usize = 0;
        for (b.answers.items) |a| {
            if (a.due_ms > now) break;
            writeAll(b.pty.master, a.bytes) catch {};
            sent += 1;
        }
        b.answers.replaceRangeAssumeCapacity(0, sent, &.{});
    }
}

/// Searches block `i`'s new output for queries, and queues an answer to
/// each, due after `answer_delay_ms`. A query split across two reads is
/// answered once the rest of it arrives.
fn answerQueries(s: *Server, i: usize) !void {
    const b = &s.blocks.items[i];
    const out = b.output.items;
    const due = s.nowMs() + s.answer_delay_ms;
    var at = b.scanned;
    scan: while (at < out.len) {
        const rest = out[at..];
        for (queries) |q| {
            if (std.mem.startsWith(u8, rest, q.query)) {
                try b.answers.append(s.gpa, .{ .due_ms = due, .bytes = q.answer });
                at += q.query.len;
                continue :scan;
            }
            // The output ends partway through a query. Wait for the rest.
            if (rest.len < q.query.len and std.mem.startsWith(u8, q.query, rest)) break :scan;
        }
        at += 1;
    }
    b.scanned = at;
}

fn onBlockReadable(s: *Server, i: usize) !void {
    const b = &s.blocks.items[i];
    var buf: [16 * 1024]u8 = undefined;
    // Linux fails the read, instead of returning 0, once the program and
    // its children have all closed the terminal. Both mean it's drained.
    const n = std.posix.read(b.pty.master, &buf) catch 0;
    if (n == 0) {
        b.drained = true;
        return;
    }
    try b.output.appendSlice(s.gpa, buf[0..n]);
    try s.answerQueries(i);
}

// The protocol

fn onConnReadable(s: *Server) !void {
    const conn = &s.conn.?;
    var buf: [16 * 1024]u8 = undefined;
    const n = std.posix.read(conn.stream.socket.handle, &buf) catch 0;
    if (n == 0) {
        conn.deinit(s.gpa, s.io);
        s.conn = null;
        return;
    }
    try conn.in.appendSlice(s.gpa, buf[0..n]);

    if (!conn.upgraded) {
        const end = WebSocket.headEnd(conn.in.items) orelse return;
        try s.upgrade(conn.in.items[0..end]);
        conn.in.replaceRangeAssumeCapacity(0, end, &.{});
        conn.upgraded = true;
    }
    while (try takeFrame(s.gpa, &s.conn.?.in)) |frame| {
        defer s.gpa.free(frame.payload);
        switch (frame.opcode) {
            .text => try s.onMessage(frame.payload),
            .ping => try s.writeFrame(.pong, frame.payload),
            .close => {
                // Sent back, as the WebSocket standard (RFC 6455) asks.
                // A client may close its socket without waiting for it,
                // as `rex.Client` does, so a failed write is fine.
                s.writeFrame(.close, frame.payload) catch {};
                s.conn.?.deinit(s.gpa, s.io);
                s.conn = null;
                return;
            },
            else => {},
        }
    }
}

/// Answers `head`, the client's HTTP request to switch to WebSocket.
fn upgrade(s: *Server, head: []const u8) !void {
    var key: ?WebSocket.Key = null;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "sec-websocket-key")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (value.len == @sizeOf(WebSocket.Key)) key = value[0..@sizeOf(WebSocket.Key)].*;
    }
    const accept = WebSocket.acceptFor(&(key orelse return error.NoWebSocketKey));
    var buf: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: {s}\r\n" ++
        "Sec-WebSocket-Protocol: {s}\r\n" ++
        "\r\n", .{ &accept, Client.protocol });
    try writeAll(s.conn.?.stream.socket.handle, response);
}

/// A frame from the client, unmasked.
const Frame = struct {
    opcode: WebSocket.Opcode,
    /// Owned by the caller, who frees it with the allocator given to `takeFrame`.
    payload: []u8,
};

/// Takes the next whole frame off the front of `in`, or returns null until
/// more arrives. Clients must mask every frame. A message split across
/// several frames fails with `error.FragmentedMessage`, since `rex.Client`
/// never splits one.
fn takeFrame(gpa: Allocator, in: *std.ArrayList(u8)) !?Frame {
    const bytes = in.items;
    if (bytes.len < 2) return null;
    if (bytes[0] & 0x80 == 0) return error.FragmentedMessage;
    if (bytes[1] & 0x80 == 0) return error.UnmaskedFrame;
    const len7: u7 = @truncate(bytes[1]);
    const len_size: usize = switch (len7) {
        126 => 2,
        127 => 8,
        else => 0,
    };
    const header = 2 + len_size + 4;
    if (bytes.len < header) return null;
    const len: usize = switch (len7) {
        126 => std.mem.readInt(u16, bytes[2..4], .big),
        127 => @intCast(std.mem.readInt(u64, bytes[2..10], .big)),
        else => len7,
    };
    if (bytes.len < header + len) return null;

    const mask = bytes[header - 4 ..][0..4];
    const payload = try gpa.dupe(u8, bytes[header..][0..len]);
    for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    const opcode: WebSocket.Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
    in.replaceRangeAssumeCapacity(0, header + len, &.{});
    return .{ .opcode = opcode, .payload = payload };
}

/// Handles one JSON message from the client.
fn onMessage(s: *Server, text: []const u8) !void {
    const parsed = try std.json.parseFromSlice(Value, s.gpa, text, .{});
    defer parsed.deinit();
    const root = parsed.value;
    const kind = json.getStr(root, "type") orelse return error.BadMessage;
    if (std.mem.eql(u8, kind, "hello")) {
        const identity = try std.json.Stringify.valueAlloc(s.gpa, json.get(root, "client") orelse .null, .{});
        if (s.identity) |old| s.gpa.free(old);
        s.identity = identity;
        return s.send(.{
            .type = "welcome",
            .protocol = Client.protocol,
            .api_revision = Client.api_revision,
            .limits = .{ .max_message_bytes = 1 << 20 },
        });
    }
    if (!std.mem.eql(u8, kind, "request")) return;

    const id = json.getStr(root, "id") orelse return error.BadMessage;
    const method = json.getStr(root, "method") orelse return error.BadMessage;
    const payload = json.get(root, "payload") orelse .null;
    try s.record(method, payload);
    try s.answer(id, method, payload);
}

/// Keeps a copy of a request in `requests`.
fn record(s: *Server, method: []const u8, payload: Value) !void {
    const m = try s.gpa.dupe(u8, method);
    errdefer s.gpa.free(m);
    const p = try std.json.Stringify.valueAlloc(s.gpa, payload, .{});
    errdefer s.gpa.free(p);
    try s.requests.append(s.gpa, .{ .method = m, .payload = p });
}

/// The methods the server answers.
const Method = enum {
    @"session.attach",
    @"session.view",
    @"session.new_split",
    @"session.focus_block",
    @"block.close",
    @"session.set_block_label",
    @"session.set_window_label",
    // These succeed and change nothing.
    @"session.disown_block",
    @"session.resize_pane",
    @"com.superlogical.terminal.resize",
};

/// Carries out request `id` and sends the response. A request the server
/// can't carry out gets an error response, as Rex would send.
fn answer(s: *Server, id: []const u8, method_name: []const u8, payload: Value) !void {
    const method = std.meta.stringToEnum(Method, method_name) orelse
        return s.sendError(id, "method_not_found", "the fake Rex server doesn't serve this method", 404);
    switch (method) {
        .@"session.attach" => try s.sendResult(id, .{}),
        .@"session.view" => try s.sendResult(id, .{
            .revision = s.revision,
            .active_window_id = window_id,
            .windows = .{.{
                .window_id = window_id,
                .label = @as([]const u8, s.window_label orelse default_window_label),
                .focused_block_id = if (s.focused) |i| @as(?[]const u8, &s.blocks.items[i].id) else null,
                .zoomed_block_id = null,
                .layers = .{.{
                    .layer_id = layer_id,
                    .kind = "tiled",
                    .bounds = [4]f64{ 0, 0, 1, 1 },
                    .layout = Layout{ .server = s, .node = s.root },
                    .blocks = LayerBlocks{ .server = s },
                }},
            }},
        }),
        .@"session.new_split" => {
            const i = s.newSplit(payload) catch |err| return s.sendError(id, "bad_request", @errorName(err), 400);
            try s.sendResult(id, .{ .block_ids = &[_][]const u8{&s.blocks.items[i].id}, .revision = s.revision });
        },
        .@"session.focus_block" => {
            s.focused = s.blockById(json.getStr(payload, "block_id")) orelse
                return s.sendError(id, "not_found", "no such block", 404);
            try s.changed();
            try s.sendResult(id, .{ .revision = s.revision });
        },
        .@"block.close" => {
            const i = s.blockById(json.getStr(payload, "block_id")) orelse
                return s.sendError(id, "not_found", "no such block", 404);
            try s.closeBlock(i);
            try s.sendResult(id, .{ .revision = s.revision });
        },
        .@"session.set_block_label" => {
            const i = s.blockById(json.getStr(payload, "block_id")) orelse
                return s.sendError(id, "not_found", "no such block", 404);
            try s.setBlockLabel(i, json.getStr(payload, "label") orelse "");
            try s.sendResult(id, .{ .revision = s.revision });
        },
        .@"session.set_window_label" => {
            try s.setWindowLabel(json.getStr(payload, "label") orelse "");
            try s.sendResult(id, .{ .revision = s.revision });
        },
        .@"session.disown_block",
        .@"session.resize_pane",
        .@"com.superlogical.terminal.resize",
        => try s.sendResult(id, .{ .revision = s.revision }),
    }
}

/// Carries out a `session.new_split` request: splits the block or split the
/// payload names as its anchor, and runs the payload's command in the new
/// block. Returns the new block's index.
fn newSplit(s: *Server, payload: Value) !usize {
    const anchor = s.findNode(s.root, json.getStr(payload, "anchor_id") orelse "") orelse return error.NoAnchor;
    const direction = json.getEnum(Direction, payload, "direction") orelse return error.NoDirection;
    const before = std.mem.eql(u8, json.getStr(payload, "side") orelse "after", "before");
    const ratio = switch (json.get(payload, "ratio") orelse .null) {
        .float => |f| f,
        else => return error.BadRatio,
    };
    const options = json.get(json.get(json.get(payload, "layout"), "block"), "options");
    const command = json.get(options, "command") orelse return error.NoCommand;
    if (command != .array or command.array.items.len == 0) return error.NoCommand;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(s.gpa);
    for (command.array.items) |arg| try argv.append(s.gpa, json.str(arg) orelse return error.NoCommand);

    // The split takes the anchor's place, with the anchor on one side and
    // the new block on the other.
    const i = s.blocks.items.len;
    const leaf = try s.addNode(.{ .kind = .{ .block = i } });
    const split = try s.addNode(.{
        .parent = s.nodes.items[anchor].parent,
        .kind = .{ .split = .{
            .id = s.newId("split"),
            .direction = direction,
            .ratio = ratio,
            .before = if (before) leaf else anchor,
            .after = if (before) anchor else leaf,
        } },
    });
    s.replaceChild(s.nodes.items[anchor].parent, anchor, split);
    s.nodes.items[anchor].parent = split;
    s.nodes.items[leaf].parent = split;
    s.relayout();
    s.spawnBlock(argv.items, leaf) catch |err| {
        s.removeNode(leaf);
        s.relayout();
        return err;
    };
    try s.changed();
    return i;
}

/// Runs `argv` in a new block at node `leaf`, in a terminal the size of
/// the node's place in the window.
fn spawnBlock(s: *Server, argv: []const []const u8, leaf: u32) !void {
    const id = s.newId("block");
    try s.env.put("REX_BLOCK", &id);
    const envp = try s.env.createPosixBlock(s.gpa, .{});
    defer envp.deinit(s.gpa);
    const size = sizeInCells(s.nodes.items[leaf].rect);
    const pty = try Pty.spawn(s.gpa, argv, envp.slice.ptr, size[0], size[1]);
    try s.blocks.append(s.gpa, .{ .id = id, .pty = pty, .cols = size[0], .rows = size[1], .node = leaf });
}

/// Called after every change to the view. Resizes each block's terminal to
/// its new place, raises the revision, and tells the client the view
/// changed.
fn changed(s: *Server) !void {
    s.relayout();
    for (s.blocks.items) |*b| {
        if (b.closed) continue;
        const size = sizeInCells(s.nodes.items[b.node].rect);
        if (size[0] == b.cols and size[1] == b.rows) continue;
        b.cols, b.rows = size;
        try Pty.setSize(b.pty.master, b.cols, b.rows);
    }
    s.revision += 1;
    if (s.conn == null) return;
    try s.send(.{
        .type = "event",
        .seq = s.nextSeq(),
        .payload = .{ .type = "session_event", .payload = .{
            .session_id = session_id,
            .event = .{ .type = "session_view_changed", .payload = .{ .revision = s.revision } },
        } },
    });
}

/// The index of the open block with `id`, or null if there's none.
fn blockById(s: *const Server, id: ?[]const u8) ?usize {
    const want = id orelse return null;
    for (s.blocks.items, 0..) |b, i| if (!b.closed and std.mem.eql(u8, &b.id, want)) return i;
    return null;
}

/// A new id of `kind`, such as `block`. Ids are numbered in order, so
/// they're the same from one run to the next.
fn newId(s: *Server, comptime kind: []const u8) [kind.len + 37]u8 {
    s.last_id += 1;
    var id: [kind.len + 37]u8 = undefined;
    _ = std.fmt.bufPrint(&id, kind ++ ":00000000-0000-4000-8000-{d:0>12}", .{s.last_id}) catch unreachable;
    return id;
}

fn nextSeq(s: *Server) i64 {
    s.seq += 1;
    return s.seq;
}

// The layout

fn addNode(s: *Server, node: Node) !u32 {
    try s.nodes.append(s.gpa, node);
    return @intCast(s.nodes.items.len - 1);
}

/// The node at or under `at` for the block or split with `id`.
fn findNode(s: *const Server, at: ?u32, id: []const u8) ?u32 {
    const i = at orelse return null;
    switch (s.nodes.items[i].kind) {
        .block => |b| return if (std.mem.eql(u8, &s.blocks.items[b].id, id)) i else null,
        .split => |sp| {
            if (std.mem.eql(u8, &sp.id, id)) return i;
            return s.findNode(sp.before, id) orelse s.findNode(sp.after, id);
        },
    }
}

/// Puts node `new` in `old`'s place under `parent`, or at the top of the
/// layout when there's no parent.
fn replaceChild(s: *Server, parent: ?u32, old: u32, new: u32) void {
    const p = parent orelse {
        s.root = new;
        return;
    };
    const sp = &s.nodes.items[p].kind.split;
    if (sp.before == old) sp.before = new else sp.after = new;
}

/// Takes block node `leaf` out of the layout. The other side of its split
/// takes the split's place.
fn removeNode(s: *Server, leaf: u32) void {
    const parent = s.nodes.items[leaf].parent orelse {
        s.root = null;
        return;
    };
    const sp = s.nodes.items[parent].kind.split;
    const sibling = if (sp.before == leaf) sp.after else sp.before;
    const grandparent = s.nodes.items[parent].parent;
    s.nodes.items[sibling].parent = grandparent;
    s.replaceChild(grandparent, parent, sibling);
}

/// Works out every node's place in the window.
fn relayout(s: *Server) void {
    if (s.root) |r| s.place(r, .{ 0, 0, 1, 1 });
}

/// Puts node `i` at `rect`, and shares that space between its sides.
fn place(s: *Server, i: u32, rect: [4]f64) void {
    s.nodes.items[i].rect = rect;
    const sp = switch (s.nodes.items[i].kind) {
        .block => return,
        .split => |sp| sp,
    };
    const x, const y, const w, const h = rect;
    switch (sp.direction) {
        .horizontal => {
            s.place(sp.before, .{ x, y, w * sp.ratio, h });
            s.place(sp.after, .{ x + w * sp.ratio, y, w * (1 - sp.ratio), h });
        },
        .vertical => {
            s.place(sp.before, .{ x, y, w, h * sp.ratio });
            s.place(sp.after, .{ x, y + h * sp.ratio, w, h * (1 - sp.ratio) });
        },
    }
}

/// The size of a place in the window, as columns and rows. Never less
/// than one of each.
fn sizeInCells(rect: [4]f64) [2]u16 {
    return .{
        @max(1, @as(u16, @intFromFloat(@round(rect[2] * @as(f64, @floatFromInt(window_size[0])))))),
        @max(1, @as(u16, @intFromFloat(@round(rect[3] * @as(f64, @floatFromInt(window_size[1])))))),
    };
}

/// The layout from `node` down, written as JSON the way `session.view`
/// gives it. Each node has its place and either its block or its split.
/// With no node, it's written as `null`.
const Layout = struct {
    server: *const Server,
    node: ?u32,

    pub fn jsonStringify(self: Layout, jw: anytype) !void {
        const s = self.server;
        const node = s.nodes.items[self.node orelse return jw.write(null)];
        switch (node.kind) {
            .block => |b| try jw.write(.{ .rect = node.rect, .block_id = &s.blocks.items[b].id }),
            .split => |sp| try jw.write(.{ .rect = node.rect, .split = .{
                .split_id = &sp.id,
                .direction = @tagName(sp.direction),
                .ratio = sp.ratio,
                .before = Layout{ .server = s, .node = sp.before },
                .after = Layout{ .server = s, .node = sp.after },
            } }),
        }
    }
};

/// The open blocks of the window's one layer, written as JSON the way
/// `session.view` gives them: each with its id and its label, which is
/// `null` for Rex's default.
const LayerBlocks = struct {
    server: *const Server,

    pub fn jsonStringify(self: LayerBlocks, jw: anytype) !void {
        try jw.beginArray();
        for (self.server.blocks.items) |*b| {
            if (b.closed) continue;
            try jw.write(.{ .block_id = &b.id, .label = b.label });
        }
        try jw.endArray();
    }
};

// Sending

/// Answers request `id` with `payload`.
fn sendResult(s: *Server, id: []const u8, payload: anytype) !void {
    try s.send(.{ .type = "response", .id = id, .seq = s.nextSeq(), .payload = payload });
}

/// Refuses request `id`. `status` is the matching HTTP status, as Rex
/// sends one with every error.
fn sendError(s: *Server, id: []const u8, code: []const u8, message: []const u8, status: u16) !void {
    try s.send(.{
        .type = "response",
        .id = id,
        .seq = s.nextSeq(),
        .@"error" = .{ .code = code, .message = message, .status = status },
    });
}

/// Sends `message` as JSON in a text frame. A program can hang up right
/// after its last requests, as one does when it exits, so a failed write
/// is ignored. The server still carries out the requests it has, and
/// finds the connection closed at its next read.
fn send(s: *Server, message: anytype) !void {
    const text = try std.json.Stringify.valueAlloc(s.gpa, message, .{});
    defer s.gpa.free(text);
    s.writeFrame(.text, text) catch {};
}

/// Sends `payload` as one whole frame. Servers don't mask their frames.
fn writeFrame(s: *Server, opcode: WebSocket.Opcode, payload: []const u8) !void {
    var header: [10]u8 = undefined;
    header[0] = 0x80 | @as(u8, @backingInt(opcode));
    const header_len: usize = if (payload.len < 126) blk: {
        header[1] = @intCast(payload.len);
        break :blk 2;
    } else if (payload.len <= std.math.maxInt(u16)) blk: {
        header[1] = 126;
        std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
        break :blk 4;
    } else blk: {
        header[1] = 127;
        std.mem.writeInt(u64, header[2..10], payload.len, .big);
        break :blk 10;
    };
    const fd = s.conn.?.stream.socket.handle;
    try writeAll(fd, header[0..header_len]);
    try writeAll(fd, payload);
}

/// Writes all of `bytes` to `fd`, which may take several writes.
fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n < 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

const testing = std.testing;

/// What `runClient` saw, for the test to check once it's done.
const ClientRun = struct {
    /// The id of the block the split made.
    split_block: ?[42]u8 = null,
    /// The view after the split, as JSON text. Owned by `testing.allocator`.
    view: ?[]u8 = null,
    /// Why the client stopped early, if it did.
    err: ?anyerror = null,
    /// Set by the client's thread when it's finished, whether it failed or
    /// not.
    done: std.atomic.Value(bool) = .init(false),

    fn deinit(r: *ClientRun) void {
        if (r.view) |v| testing.allocator.free(v);
    }
};

/// Talks to the server with the real `Client`, as a program under test
/// would: attaches, splits `anchor` to run a command, and reads the view.
/// It runs on its own thread, since the server only answers while the
/// test's thread waits.
fn runClient(url: []const u8, anchor: []const u8, out: *ClientRun) void {
    defer out.done.store(true, .release);
    runClientOrFail(url, anchor, out) catch |err| {
        out.err = err;
    };
}

fn runClientOrFail(url: []const u8, anchor: []const u8, out: *ClientRun) !void {
    const gpa = testing.allocator;
    var buf: [4096]u8 = undefined;
    var c: Client = try .connect(gpa, testing.io, url, .{ .name = "fake-server-test" }, &buf);
    defer c.deinit(gpa);

    _ = try answerTo(&c, try c.request(gpa, "session.attach", .{ .session_id = session_id }));
    const split = try answerTo(&c, try c.request(gpa, "session.new_split", .{
        .session_id = session_id,
        .anchor_id = anchor,
        .direction = "horizontal",
        .side = "after",
        .ratio = 0.5,
        .layout = .{ .block = .{ .options = .{ .command = &[_][]const u8{ "/bin/sh", "-c", "printf split; read line" } } } },
    }));
    const block = json.str(json.get(split, "block_ids").?.array.items[0]).?;
    out.split_block = block[0..42].*;
    const view = try answerTo(&c, try c.request(gpa, "session.view", .{ .session_id = session_id }));
    out.view = try std.json.Stringify.valueAlloc(gpa, view, .{});
}

/// Reads until the response to request `id` arrives, and returns its
/// payload. The payload is valid until the next read.
fn answerTo(c: *Client, id: u64) !Value {
    while (true) {
        while (try c.next(testing.allocator)) |m| switch (m) {
            .response => |r| if (r.id == id) switch (r.result) {
                .ok => |v| return v,
                .err => return error.Refused,
            },
            .event => {},
            .closed => return error.ConnectionClosed,
        };
        if (!try c.read(testing.allocator)) return error.ConnectionClosed;
    }
}

test "the real client attaches, splits a block to run a command, and reads the view" {
    var server: Server = try .init(testing.allocator, testing.io, testing.environ);
    defer server.deinit();
    const first = try server.openWindow(&.{ "/bin/sh", "-c", "read line" });

    var run: ClientRun = .{};
    defer run.deinit();
    const thread = try std.Thread.spawn(.{}, runClient, .{ server.url, @as([]const u8, &server.blocks.items[first].id), &run });
    server.waitUntil(&run, struct {
        fn done(r: *ClientRun, _: *const Server) bool {
            return r.done.load(.acquire);
        }
    }.done) catch |err| {
        // The client is stuck waiting for an answer. Hang up so that it
        // fails, and its thread ends.
        if (server.conn) |*conn| conn.stream.shutdown(testing.io, .both) catch {};
        thread.join();
        return err;
    };
    thread.join();
    if (run.err) |err| return err;

    // The server heard the name the client gave, with the default kind.
    try testing.expectEqualStrings("{\"kind\":\"other\",\"name\":\"fake-server-test\"}", server.identity.?);

    const second = server.blocks.items.len - 1;
    try testing.expectEqualStrings(&server.blocks.items[second].id, &run.split_block.?);
    try server.waitForOutput(second, "split");
    // The two blocks are side by side, with half the window each.
    try testing.expectEqual([2]u16{ 80, 48 }, [2]u16{ server.blocks.items[first].cols, server.blocks.items[first].rows });
    try testing.expectEqual([2]u16{ 80, 48 }, [2]u16{ server.blocks.items[second].cols, server.blocks.items[second].rows });
    // The view has both blocks, with the new one after the first.
    const view = run.view.?;
    const at_first = std.mem.indexOf(u8, view, &server.blocks.items[first].id).?;
    const at_second = std.mem.indexOf(u8, view, &server.blocks.items[second].id).?;
    try testing.expect(at_first < at_second);
}
