//! A terminal in raw mode, with buffered output.

const std = @import("std");
const builtin = @import("builtin");
const input = @import("input.zig");

const Terminal = @This();

/// The terminal's file descriptor. Not necessarily stdin: a program can
/// also drive a terminal it was handed, such as one passed over a Unix socket.
fd: std.posix.fd_t,
/// Settings before raw mode, restored on deinit.
original: std.posix.termios,
/// Buffered output. Write a frame, then flush.
writer: std.Io.Writer,

extern "c" fn cfmakeraw(t: *std.posix.termios) void;

const vtable: std.Io.Writer.VTable = .{ .drain = drain };

/// Switches `fd` to raw mode. Fails if it isn't a terminal.
pub fn init(fd: std.posix.fd_t, buffer: []u8) !Terminal {
    const original = try getattr(fd);

    var raw = original;
    cfmakeraw(&raw);
    try setattr(fd, raw);

    return .{
        .fd = fd,
        .original = original,
        .writer = .{ .vtable = &vtable, .buffer = buffer },
    };
}

/// Flushes, then restores the original settings. Errors are ignored.
pub fn deinit(self: *Terminal) void {
    self.flush() catch {};
    setattr(self.fd, self.original) catch {};
}

// On Linux, std.posix.termios is the kernel's struct (NCCS 19, 44 bytes), but
// with libc linked std.posix.tcgetattr calls glibc's, whose struct is larger
// (NCCS 32, 60 bytes) and overflows ours. Use the ioctls directly there.
// cfmakeraw only touches the flags and c_cc[VMIN/VTIME], which both layouts share.

fn getattr(fd: std.posix.fd_t) !std.posix.termios {
    if (builtin.os.tag != .linux) return std.posix.tcgetattr(fd);
    const linux = std.os.linux;
    var t: std.posix.termios = undefined;
    while (true) switch (linux.errno(linux.tcgetattr(fd, &t))) {
        .SUCCESS => return t,
        .INTR => continue,
        .NOTTY => return error.NotATerminal,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

fn setattr(fd: std.posix.fd_t, t: std.posix.termios) !void {
    if (builtin.os.tag != .linux) return std.posix.tcsetattr(fd, .FLUSH, t);
    const linux = std.os.linux;
    while (true) switch (linux.errno(linux.tcsetattr(fd, .FLUSH, &t))) {
        .SUCCESS => return,
        .INTR => continue,
        .NOTTY => return error.NotATerminal,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

test "raw mode round trip on a pty" {
    const pt = struct {
        extern "c" fn posix_openpt(flags: c_int) c_int;
        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    };
    const master = pt.posix_openpt(@bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
    if (master < 0) return error.SkipZigTest;
    defer _ = std.c.close(master);
    if (pt.grantpt(master) != 0 or pt.unlockpt(master) != 0) return error.SkipZigTest;
    const name = pt.ptsname(master) orelse return error.SkipZigTest;
    const slave = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    if (slave < 0) return error.SkipZigTest;
    defer _ = std.c.close(slave);

    var buf: [64]u8 = undefined;
    var term = try Terminal.init(slave, &buf);
    const now = try getattr(slave);
    try std.testing.expect(!now.lflag.ICANON);
    try std.testing.expect(!now.lflag.ECHO);
    term.deinit();
    const back = try getattr(slave);
    try std.testing.expect(back.lflag.ICANON);
}

test "drainAnswers reads the answers the terminal has sent" {
    const cases = [_]struct {
        name: []const u8,
        /// What the terminal has answered by the time `drainAnswers` runs.
        answered: []const u8,
        timeout_ms: u32,
        /// Whether `drainAnswers` waits out its timeout, because the status
        /// report never comes.
        times_out: bool,
    }{
        .{ .name = "a theme answer, then a status report", .answered = "\x1b[?997;1n\x1b[0n", .timeout_ms = 5000, .times_out = false },
        .{ .name = "nothing", .answered = "", .timeout_ms = 50, .times_out = true },
    };
    const pt = struct {
        extern "c" fn posix_openpt(flags: c_int) c_int;
        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    };
    const io = std.testing.io;
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const master = pt.posix_openpt(@bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
        if (master < 0) return error.SkipZigTest;
        defer _ = std.c.close(master);
        if (pt.grantpt(master) != 0 or pt.unlockpt(master) != 0) return error.SkipZigTest;
        const name = pt.ptsname(master) orelse return error.SkipZigTest;
        const slave = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (slave < 0) return error.SkipZigTest;
        defer _ = std.c.close(slave);

        var buf: [64]u8 = undefined;
        var term = try Terminal.init(slave, &buf);
        try writeAll(master, c.answered);
        const start = std.Io.Clock.awake.now(io).toMilliseconds();
        term.drainAnswers(io, c.timeout_ms);
        const took = std.Io.Clock.awake.now(io).toMilliseconds() - start;
        try std.testing.expectEqual(c.times_out, took >= c.timeout_ms);

        // It asked for a status report.
        var out: [64]u8 = undefined;
        const sent_len = try std.posix.read(master, &out);
        try std.testing.expectEqualStrings(input.status_query, out[0..sent_len]);
        // It read every answer, so the next read gets only what's typed next.
        try writeAll(master, "ls");
        const read_len = try std.posix.read(slave, &out);
        try std.testing.expectEqualStrings("ls", out[0..read_len]);
        term.deinit();
    }
}

/// Reads the answers to every query sent so far, and throws them away.
///
/// A terminal answers a query, such as `input.theme_query`, by typing the
/// answer as input. If the program exits before the answer arrives, the
/// answer goes to whatever reads the terminal next, such as the shell,
/// which shows it as text like `^[[?997;1n`. Call this before `deinit` to
/// prevent that.
///
/// It sends what's buffered, then `input.status_query`, and reads until the
/// status report arrives. Terminals answer in order, so every earlier answer
/// has been read by then. It gives up after `timeout_ms`, or if the terminal
/// closes. Anything typed meanwhile is thrown away as well, just as `deinit`
/// throws away unread input.
pub fn drainAnswers(self: *Terminal, io: std.Io, timeout_ms: u32) void {
    self.writer.writeAll(input.status_query) catch return;
    self.flush() catch return;
    var parser: input.Parser = .{};
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    while (true) {
        const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (left <= 0) return;
        var fds = [_]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&fds, @intCast(left)) catch return) == 0) return;
        var buf: [256]u8 = undefined;
        const n = std.posix.read(self.fd, &buf) catch return;
        if (n == 0) return;
        parser.feed(buf[0..n]);
        while (parser.next()) |event| if (event == .status_report) return;
    }
}

/// Current size in cells.
pub fn size(self: *const Terminal) !std.posix.winsize {
    var ws: std.posix.winsize = undefined;
    if (std.c.ioctl(self.fd, std.c.T.IOCGWINSZ, &ws) != 0) return error.NoTerminalSize;
    return ws;
}

/// Sends the buffered frame.
pub fn flush(self: *Terminal) !void {
    try self.writer.flush();
}

/// Sends the buffer, then `data` with the last slice repeated `splat` times.
/// Returns bytes of `data` consumed, not counting the buffer.
fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *Terminal = @fieldParentPtr("writer", w);

    writeAll(self.fd, w.buffer[0..w.end]) catch return error.WriteFailed;
    w.end = 0;

    var written: usize = 0;
    for (data[0 .. data.len - 1]) |chunk| {
        writeAll(self.fd, chunk) catch return error.WriteFailed;
        written += chunk.len;
    }

    const last = data[data.len - 1];
    for (0..splat) |_| {
        writeAll(self.fd, last) catch return error.WriteFailed;
        written += last.len;
    }

    return written;
}

/// Writes all of `bytes`, looping over short writes and EINTR.
fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const remaining = bytes[offset..];
        const n = std.c.write(fd, remaining.ptr, remaining.len);
        switch (std.c.errno(n)) {
            .SUCCESS => offset += @intCast(n),
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}
