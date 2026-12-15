//! The helper's side of the hand-off: the program that runs in a pane and
//! gives its terminal to the host.

const std = @import("std");
const net = std.Io.net;
const Signals = @import("term").Signals;
const handoff = @import("main.zig");

/// Gives this process's terminal (its standard input) to the host listening
/// at `socket_path`, sending `token` with it if there is one. Then waits,
/// telling the host each time the terminal is resized, and returns once
/// the host closes the connection.
///
/// Returns `error.NotATerminal` if standard input is not a terminal, or
/// an error if the host can't be reached.
pub fn run(io: std.Io, socket_path: []const u8, token: ?u32) !void {
    const tty = std.posix.STDIN_FILENO;
    if (std.c.isatty(tty) == 0) return error.NotATerminal;

    // before the hello, so a resize in between isn't missed
    var signals = try Signals.init(&.{.WINCH});
    defer signals.deinit();

    const addr = try net.UnixAddress.init(socket_path);
    const stream = try addr.connect(io);
    defer stream.close(io);
    var buf: [16]u8 = undefined;
    var w = stream.writer(io, &buf);
    var hello_buf: [16]u8 = undefined;
    try handoff.fdpass.send(&w, try helloBytes(&hello_buf, token), tty);

    while (true) {
        var fds = [_]std.c.pollfd{
            .{ .fd = stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = signals.read_fd, .events = std.c.POLL.IN, .revents = 0 },
        };
        _ = try std.posix.poll(&fds, -1);
        if (fds[1].revents != 0 and (try signals.drain()).contains(.WINCH)) {
            try w.interface.writeByte(@backingInt(handoff.Message.resized));
            try w.interface.flush();
        }
        if (fds[0].revents != 0) {
            var in: [64]u8 = undefined;
            // the host sends nothing, so only a hang-up matters here
            if ((std.posix.read(stream.socket.handle, &in) catch 0) == 0) return;
        }
    }
}

/// Writes the hello into `buf` and returns the part used: `p`, followed by
/// `token` in decimal if there is one. 11 bytes is always enough.
pub fn helloBytes(buf: []u8, token: ?u32) ![]const u8 {
    if (token) |n| return std.fmt.bufPrint(buf, "{c}{d}", .{ @backingInt(handoff.Message.hello), n });
    buf[0] = @backingInt(handoff.Message.hello);
    return buf[0..1];
}
