//! The host's side of the hand-off: the process that takes a helper's
//! terminal.

const std = @import("std");
const net = std.Io.net;
const handoff = @import("main.zig");

/// A helper that has connected and handed over its terminal. The caller
/// owns both `stream` and `tty`, and frees them with `close`.
pub const Hello = struct {
    /// The connection to the helper. Read `Message` bytes from it, and
    /// close it to make the helper exit.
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
