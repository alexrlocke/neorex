//! What our UI knows about Neovim: the requests that set it up, its
//! current window, the UI's size, and what Neovim was last told about
//! focus.
//!
//! Editor is a plain value that does no I/O. Daemon holds the connection
//! to Neovim, and sends what Editor decides.

const std = @import("std");
const Pane = @import("Pane.zig");

const Editor = @This();

/// Neovim's current window, as the Lua last reported it. 0 before setup.
current_win: i64 = 0,
/// The id of our `nvim_set_current_win` request, until Neovim answers it.
/// Until then, reports of the current window are out of date.
current_win_req: ?u32 = null,
/// The id of our request for our channel id.
channel_req: u32 = 0,
/// The id of our request that sets up Neovim's windows for us.
setup_req: u32 = 0,
/// Neovim has answered setup, so its windows can be adopted and given
/// panes.
ready: bool = false,
/// Whether some pane's terminal has focus, as Neovim was last told.
ui_focused: bool = true,
/// Neovim's current window when it's a float, else 0.
current_float: i64 = 0,
/// Rows each pane keeps for the command line: Neovim's 'cmdheight'.
cmd_rows: u32 = 1,
/// The UI's size in cells, as columns and rows, as Neovim was last told.
/// The editor spans the Rex window, so this is the window's size too.
size: [2]u32 = .{ 0, 0 },
/// Floating windows that have been current, newest last. When the list is
/// full, the oldest drops off. Neovim never reuses a window handle, so
/// windows that have closed do no harm. Read it with `enteredFloats`.
entered_floats: [32]i64 = undefined,
/// How many of `entered_floats` are in use.
entered_len: u8 = 0,

/// Records that floating window `win` became current. Its group of floats
/// may then get a Rex floating pane of its own.
pub fn noteEntered(self: *Editor, win: i64) void {
    if (std.mem.indexOfScalar(i64, self.enteredFloats(), win) != null) return;
    if (self.entered_len == self.entered_floats.len) {
        std.mem.copyForwards(i64, self.entered_floats[0 .. self.entered_len - 1], self.entered_floats[1..self.entered_len]);
        self.entered_len -= 1;
    }
    self.entered_floats[self.entered_len] = win;
    self.entered_len += 1;
}

/// The floating windows that have been current, newest last.
pub fn enteredFloats(self: *const Editor) []const i64 {
    return self.entered_floats[0..self.entered_len];
}

/// The size Neovim's UI should be, judged from pane `p`, or null if it's
/// that size already. The caller resizes the UI, then sets `size`.
///
/// The UI spans the whole Rex window, not just the pane, so floats such as
/// pickers can use all of it. Its size is worked out from the pane's size
/// and the pane's share of the window. A resize to the same size is never
/// asked for, because every resize redraws the whole screen.
pub fn pendingSize(self: *const Editor, p: *const Pane) ?[2]u32 {
    const size = editorSize(p) orelse return null;
    if (std.mem.eql(u32, &size, &self.size)) return null;
    return size;
}

/// The Rex window's size in cells, judged from pane `p`'s share of it.
/// Before Rex has shown where the pane sits, it's the pane's own size.
fn editorSize(p: *const Pane) ?[2]u32 {
    const cols, const rows = p.terminal_size orelse return null;
    const r = p.rect orelse return .{ cols, rows };
    if (r[2] <= 0 or r[3] <= 0) return .{ cols, rows };
    return .{
        @max(cols, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(cols)) / r[2])))),
        @max(rows, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(rows)) / r[3])))),
    };
}

test "entered floats are kept once, and the oldest drop off" {
    var e: Editor = .{};
    e.noteEntered(1000);
    e.noteEntered(1000);
    try std.testing.expectEqualSlices(i64, &.{1000}, e.enteredFloats());
    for (0..e.entered_floats.len) |i| e.noteEntered(2000 + @as(i64, @intCast(i)));
    try std.testing.expectEqual(e.entered_floats.len, e.enteredFloats().len);
    try std.testing.expectEqual(@as(i64, 2000), e.enteredFloats()[0]);
    try std.testing.expectEqual(@as(i64, 2031), e.enteredFloats()[31]);
}
