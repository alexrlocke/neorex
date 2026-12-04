//! The messages `windows.lua` sends the daemon, and how to read them.
//!
//! `windows.lua` runs inside Neovim and keeps each window in a pane of its
//! own. It tells the daemon about changes to Neovim's windows as
//! notifications, which `parseNote` reads. It answers the daemon's setup
//! request with the first window and the hidden anchor, which `parseSetup`
//! reads. `parseChannel` reads the channel id Neovim gives the daemon, which
//! the daemon passes to the Lua at setup.
//!
//! The daemon reads these messages, and the `model` module keeps what they
//! say. The calls that install the Lua and write to it are in `nvim.windows`.
//! This module is plain data and msgpack decoding, with no connection.

const std = @import("std");

const msgpack = @import("msgpack");

/// What the Lua tells the daemon.
pub const Note = union(enum) {
    /// The current window is now this one.
    current: i64,
    /// This window is closing and reopening; keep its pane for the new one.
    reopen: i64,
    /// A new window, and where Neovim put it.
    split: Split,
    /// A new window has a fixed size ('winfixwidth' or 'winfixheight'), as
    /// a sidebar or the quickfix list does; sent as it's adopted.
    fixed: Fixed,
    /// Neovim resized a window; it was put back, and wants its pane resized.
    resize: Resize,
    /// The current window is now this float.
    float: i64,
    /// This float was just entered; sent before the redraw that shows it.
    entered: i64,
    /// The file name a window shows, for its pane's label.
    title: Title,
    /// 'cmdheight': the rows each pane keeps for the command line.
    cmdheight: u32,
};

pub const Title = struct {
    win: i64,
    /// Points into the message: valid until the next read.
    name: []const u8,
};

/// Where a new window sits in Neovim's layout.
pub const Split = struct {
    win: i64,
    /// Side by side (`:vsplit`), else one above the other.
    side_by_side: bool,
    /// Left of or above the window beside it.
    before: bool,
    /// The window it was split from, or 0.
    from: i64,
    /// A fixed-size window's size across the split, in cells; 0 for an
    /// ordinary window, or until `fixed` says.
    fixed_cells: u32 = 0,
};

/// A fixed-size window: it keeps its size, and opens at the edge of our
/// panes like Neovim's :topleft.
pub const Fixed = struct {
    win: i64,
    /// Columns beside, or rows above or below, statusline included.
    cells: u32,
};

/// How much Neovim wanted a window to grow: columns and rows, negative to
/// shrink.
pub const Resize = struct {
    win: i64,
    cols: i32,
    rows: i32,
};

/// A notification from the Lua, or null for any other.
pub fn parseNote(method: []const u8, params: *msgpack.Decoder) !?Note {
    const tag: std.meta.Tag(Note) = if (std.mem.eql(u8, method, "neorex_win"))
        .current
    else if (std.mem.eql(u8, method, "neorex_reopen"))
        .reopen
    else if (std.mem.eql(u8, method, "neorex_split"))
        .split
    else if (std.mem.eql(u8, method, "neorex_fixed"))
        .fixed
    else if (std.mem.eql(u8, method, "neorex_resize"))
        .resize
    else if (std.mem.eql(u8, method, "neorex_float"))
        .float
    else if (std.mem.eql(u8, method, "neorex_entered"))
        .entered
    else if (std.mem.eql(u8, method, "neorex_title"))
        .title
    else if (std.mem.eql(u8, method, "neorex_cmdheight"))
        .cmdheight
    else
        return null;
    const want: u32 = switch (tag) {
        .split => 4,
        .resize => 3,
        .title, .fixed => 2,
        else => 1,
    };
    if (try msgpack.expectArray(params) < want) return error.BadMessage;
    // the one note that isn't about a window
    if (tag == .cmdheight) return .{ .cmdheight = std.math.cast(u32, try msgpack.expectInt(params)) orelse return error.BadMessage };
    const win = try msgpack.expectHandle(params);
    return switch (tag) {
        .current => .{ .current = win },
        .reopen => .{ .reopen = win },
        .float => .{ .float = win },
        .entered => .{ .entered = win },
        .title => .{ .title = .{ .win = win, .name = try msgpack.expectStr(params) } },
        .fixed => .{ .fixed = .{ .win = win, .cells = std.math.cast(u32, try msgpack.expectInt(params)) orelse return error.BadMessage } },
        .resize => .{ .resize = .{
            .win = win,
            .cols = std.math.cast(i32, try msgpack.expectInt(params)) orelse return error.BadMessage,
            .rows = std.math.cast(i32, try msgpack.expectInt(params)) orelse return error.BadMessage,
        } },
        .cmdheight => unreachable,
        .split => .{ .split = .{
            .win = win,
            .side_by_side = try msgpack.expectBool(params),
            .before = try msgpack.expectBool(params),
            .from = try msgpack.expectHandle(params),
        } },
    };
}

/// `[first, anchor]` from `setup`'s response.
pub fn parseSetup(result: *msgpack.Decoder) ![2]i64 {
    if (try msgpack.expectArray(result) < 2) return error.BadMessage;
    return .{ try msgpack.expectHandle(result), try msgpack.expectHandle(result) };
}

/// Our channel id from `askChannel`'s response.
pub fn parseChannel(result: *msgpack.Decoder) !i64 {
    if (try msgpack.expectArray(result) < 1) return error.BadMessage;
    return msgpack.expectInt(result);
}

test {
    std.testing.refAllDecls(@This());
}
