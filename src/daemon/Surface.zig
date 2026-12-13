//! One pane's terminal. Always heap-allocated and used through *Surface,
//! since `terminal.writer` points into `out_buf`.

const std = @import("std");
const net = std.Io.net;

const Forwarder = @import("nvim").Forwarder;
const PaneView = @import("screen").PaneView;

const term = @import("term");

const Surface = @This();

/// Closing it makes the helper exit, and Rex close the pane.
helper_socket: net.Stream,
terminal: term.Terminal,
view: PaneView = .init(0, 0),
forwarder: Forwarder = .{
    .ctrl_q_quits = false,
    .send_focus = false,
},

out_buf: [32 * 1024]u8 = undefined,

pub fn create(gpa: std.mem.Allocator, helper_socket: net.Stream, tty: std.posix.fd_t) !*Surface {
    const self = try gpa.create(Surface);
    errdefer gpa.destroy(self);
    self.* = .{
        .helper_socket = helper_socket,
        .terminal = try term.Terminal.init(tty, &self.out_buf),
    };
    errdefer self.terminal.deinit();

    try self.terminal.writer.writeAll(term.modes.editor_on);
    const ws = try self.terminal.size();
    self.view = .init(ws.col, ws.row);
    return self;
}

/// `restore` is false when the terminal is already gone.
pub fn destroy(self: *Surface, gpa: std.mem.Allocator, io: std.Io, restore: bool) void {
    if (restore) {
        self.terminal.writer.writeAll(term.modes.editor_off) catch {};
        // `editor_on` asked for the theme, and the answer may still be on
        // its way. Read it here, or the shell gets it as typed input.
        self.terminal.drainAnswers(io, 1000);
        self.terminal.deinit();
    }
    _ = std.c.close(self.terminal.fd);
    self.helper_socket.close(io);
    gpa.destroy(self);
}
