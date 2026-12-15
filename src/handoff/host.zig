//! The host's side of the hand-off: the process that takes a helper's
//! terminal.

const std = @import("std");
const net = std.Io.net;
const handoff = @import("main.zig");

/// A helper that has connected and handed over its terminal. The caller
/// owns both `stream` and `tty`, and frees them with `close`.
pub const Hello = struct {
    /// The connection to the helper. Pass it to `read` to get the helper's
    /// messages, and close it to make the helper exit.
    stream: net.Stream,
    /// The helper's terminal, open for reading and writing.
    tty: std.posix.fd_t,
    /// The token the helper sent, or null if it sent none.
    token: ?u32,

    /// Closes the terminal and the connection. The helper then exits.
    pub fn close(self: Hello, io: std.Io) void {
        _ = std.c.close(self.tty);
        self.stream.close(io);
    }
};

/// Accepts the next helper on `server` and reads its hello. Blocks until a
/// helper connects and sends it.
///
/// Returns `error.NoTerminal` if the hello came without a terminal, or
/// `error.BadHello` if it isn't a valid hello. On any error, everything
/// received is closed.
pub fn accept(server: *net.Server, io: std.Io) !Hello {
    const stream = try server.accept(io);
    errdefer stream.close(io);
    var buf: [16]u8 = undefined;
    const r = try handoff.fdpass.recv(stream, io, &buf);
    const tty = r.fd orelse return error.NoTerminal;
    errdefer _ = std.c.close(tty);
    return .{ .stream = stream, .tty = tty, .token = try parseHello(buf[0..r.len]) };
}

/// Reads the messages that a helper has sent since its hello, or since the
/// last call. `stream` is the helper's connection, from `accept`.
///
/// The messages are read into `buf`, and the returned slice points into it.
/// One call returns at most `buf.len` messages, and any others wait for the
/// next call. `buf` must not be empty. Returns null once the helper has hung
/// up, and then the caller should close the connection. A connection reset
/// counts as a hang-up. Other socket errors are returned.
///
/// Blocks until the helper sends something or hangs up, so call it when
/// `stream` is ready to read. Skip any message you don't recognize, so that
/// newer helpers keep working with your host.
///
/// Helpers send a file descriptor only with the hello. If one arrives with
/// later messages anyway, `read` closes it.
pub fn read(stream: net.Stream, io: std.Io, buf: []u8) !?[]const handoff.Message {
    const r = try handoff.fdpass.recv(stream, io, buf);
    if (r.fd) |fd| _ = std.c.close(fd);
    if (r.len == 0) return null;
    return @ptrCast(buf[0..r.len]);
}

/// Returns the token in the hello `bytes`, or null if it has none. Returns
/// `error.BadHello` if `bytes` isn't a hello.
pub fn parseHello(bytes: []const u8) !?u32 {
    if (bytes.len == 0 or bytes[0] != @backingInt(handoff.Message.hello)) return error.BadHello;
    if (bytes.len == 1) return null;
    return std.fmt.parseInt(u32, bytes[1..], 10) catch error.BadHello;
}

test "hello carries the token" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?u32, null), try parseHello(try handoff.helper.helloBytes(&buf, null)));
    try std.testing.expectEqual(@as(?u32, 42), try parseHello(try handoff.helper.helloBytes(&buf, 42)));
    try std.testing.expectError(error.BadHello, parseHello("w"));
    try std.testing.expectError(error.BadHello, parseHello("px"));
}

test "read closes a file descriptor sent after the hello, then sees the hang-up" {
    const io = std.testing.io;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    const helper_end: net.Stream = .{ .socket = .{ .handle = fds[0], .address = undefined } };
    const host_end: net.Stream = .{ .socket = .{ .handle = fds[1], .address = undefined } };
    defer host_end.close(io);
    var pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&pipe) != 0) return error.Pipe;
    defer _ = std.c.close(pipe[0]);

    var wbuf: [8]u8 = undefined;
    var w = helper_end.writer(io, &wbuf);
    try handoff.fdpass.send(&w, "w", pipe[1]);
    _ = std.c.close(pipe[1]);
    helper_end.close(io);

    var buf: [8]u8 = undefined;
    const messages = (try read(host_end, io, &buf)) orelse return error.HungUp;
    try std.testing.expectEqualSlices(handoff.Message, &.{.resized}, messages);
    // the pipe reads EOF only once read has closed the host's copy of its write end
    var out: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(pipe[0], &out, out.len));
    try std.testing.expect(try read(host_end, io, &buf) == null);
}
