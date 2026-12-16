//! A connection to Neovim speaking msgpack-RPC: an embedded child's stdin
//! and stdout, or a socket to a Neovim started with `--listen`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Framer = @import("Framer.zig");
const rpc = @import("rpc.zig");

const msgpack = @import("msgpack");

const Client = @This();

/// Null when connected to a socket.
child: ?std.process.Child,
io: Io,
/// Neovim's stdout, or the socket.
read_fd: std.posix.fd_t,
/// Buffered writes to Neovim's stdin or the socket. Send with `flush`.
out: Io.File.Writer,
/// Splits Neovim's stdout into messages.
framer: Framer = .{},
next_id: u32 = 1,

/// Starts `argv`, which must include `--embed`. Requests buffer in `buffer`.
/// Neovim's stderr is inherited.
pub fn spawn(io: Io, argv: []const []const u8, buffer: []u8) !Client {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe });
    errdefer child.kill(io);
    return .{
        .child = child,
        .io = io,
        .read_fd = child.stdout.?.handle,
        .out = child.stdin.?.writerStreaming(io, buffer),
    };
}

/// Connects to the socket of a Neovim started with `--listen`.
pub fn connect(io: Io, path: []const u8, buffer: []u8) !Client {
    const addr = try std.Io.net.UnixAddress.init(path);
    const stream = try addr.connect(io);
    const file: Io.File = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } };
    return .{
        .child = null,
        .io = io,
        .read_fd = stream.socket.handle,
        .out = file.writerStreaming(io, buffer),
    };
}

/// Embedded: closes Neovim's stdin, which makes it exit, then waits for it.
/// Socket: closes the socket; Neovim keeps running.
pub fn deinit(self: *Client, gpa: Allocator) void {
    self.out.interface.flush() catch {};
    if (self.child) |*child| {
        // close stdin ourselves; wait closes the rest
        child.stdin.?.close(self.io);
        child.stdin = null;
        _ = child.wait(self.io) catch {};
    } else {
        _ = std.c.close(self.read_fd);
    }
    self.framer.deinit(gpa);
    self.* = undefined;
}

/// Writes a request's header and returns its id. Write `param_count` params
/// to `writer()` after it, then `flush`.
pub fn request(self: *Client, method: []const u8, param_count: u32) !u32 {
    const id = self.next_id;
    self.next_id +%= 1;
    try rpc.writeRequestHeader(self.writer(), id, method, param_count);
    return id;
}

pub fn writer(self: *Client) *Io.Writer {
    return &self.out.interface;
}

/// Sends everything written so far. Fails with `error.NvimExited` if
/// Neovim has exited, which it can do right after sending a message,
/// before reading our answer.
pub fn flush(self: *Client) !void {
    self.out.interface.flush() catch |err| {
        if (self.out.err) |e| if (e == error.BrokenPipe) return error.NvimExited;
        return err;
    };
}

/// Answers request `id` with an error, so Neovim stops waiting, and flushes.
pub fn respondError(self: *Client, id: u32, message: []const u8) !void {
    const w = self.writer();
    try msgpack.writeArrayHeader(w, 4);
    try msgpack.writeInt(w, 1);
    try msgpack.writeInt(w, id);
    try msgpack.writeStr(w, message);
    try msgpack.writeNil(w);
    try self.flush();
}

/// Options for `uiAttach`. ext_linegrid and rgb are always on.
pub const UiOptions = struct {
    /// Unset default colors arrive as -1, so the terminal's own are used.
    ext_termcolors: bool = false,
    /// A grid per window; see `Grids`.
    ext_multigrid: bool = false,
    /// Says a terminal is behind the UI, so what Lua writes to it with
    /// `nvim_ui_send`, such as the OSC 52 clipboard's copies, arrives as
    /// `ui_send` events.
    stdout_tty: bool = false,
    /// Says the user types into that terminal, so plugins that check for
    /// piped input, such as dashboards, don't take it for a pipe.
    stdin_tty: bool = false,
};

/// Attaches as a UI of `cols` x `rows` and flushes.
pub fn uiAttach(self: *Client, cols: u32, rows: u32, options: UiOptions) !void {
    const w = self.writer();
    _ = try self.request("nvim_ui_attach", 3);
    try msgpack.writeInt(w, cols);
    try msgpack.writeInt(w, rows);
    try msgpack.writeMapHeader(w, 6);
    try msgpack.writeStr(w, "ext_linegrid");
    try msgpack.writeBool(w, true);
    try msgpack.writeStr(w, "rgb");
    try msgpack.writeBool(w, true);
    try msgpack.writeStr(w, "ext_termcolors");
    try msgpack.writeBool(w, options.ext_termcolors);
    try msgpack.writeStr(w, "ext_multigrid");
    try msgpack.writeBool(w, options.ext_multigrid);
    try msgpack.writeStr(w, "stdout_tty");
    try msgpack.writeBool(w, options.stdout_tty);
    try msgpack.writeStr(w, "stdin_tty");
    try msgpack.writeBool(w, options.stdin_tty);
    try self.flush();
}

/// Asks to resize the UI and flushes. Neovim answers with grid_resize.
/// Every resize redraws every grid, so avoid asking for the size
/// the UI already is.
pub fn uiTryResize(self: *Client, cols: u32, rows: u32) !void {
    _ = try self.request("nvim_ui_try_resize", 2);
    try msgpack.writeInt(self.writer(), cols);
    try msgpack.writeInt(self.writer(), rows);
    try self.flush();
}

/// Asks for grid `grid` (a window's) to be `cols` x `rows`. Doesn't flush.
pub fn uiTryResizeGrid(self: *Client, grid: u32, cols: u32, rows: u32) !void {
    _ = try self.request("nvim_ui_try_resize_grid", 3);
    try msgpack.writeInt(self.writer(), grid);
    try msgpack.writeInt(self.writer(), @max(cols, 1));
    try msgpack.writeInt(self.writer(), @max(rows, 1));
}

/// Starts `nvim_exec_lua(code, args)` and returns its id. Write `arg_count`
/// args to `writer()` after it, then `flush`.
pub fn execLua(self: *Client, code: []const u8, arg_count: u32) !u32 {
    const id = try self.request("nvim_exec_lua", 2);
    try msgpack.writeStr(self.writer(), code);
    try msgpack.writeArrayHeader(self.writer(), arg_count);
    return id;
}

/// Neovim's stdout. Poll it; readable when `read` won't block.
pub fn readFd(self: *const Client) std.posix.fd_t {
    return self.read_fd;
}

/// Reads what Neovim has sent, blocking until something arrives. False once
/// Neovim has exited. Invalidates messages from `next`.
pub fn read(self: *Client, gpa: Allocator) !bool {
    var buf: [64 * 1024]u8 = undefined;
    const n = std.posix.read(self.readFd(), &buf) catch |err| switch (err) {
        // Neovim closed its socket with our last writes still unread, as
        // it can when it quits.
        error.ConnectionResetByPeer => return false,
        else => return err,
    };
    if (n == 0) return false;
    try self.framer.feed(gpa, buf[0..n]);
    return true;
}

/// The next whole message, or null until `read` gets more. Valid until `read`.
pub fn next(self: *Client) !?rpc.Message {
    const bytes = try self.framer.next() orelse return null;
    return try rpc.parse(bytes);
}

/// `connect`, retrying for up to 2 s: Neovim makes its socket a moment after starting.
pub fn connectRetry(io: Io, path: []const u8, buffer: []u8) !Client {
    for (0..200) |_| {
        return connect(io, path, buffer) catch {
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
    }
    return error.Timeout;
}
