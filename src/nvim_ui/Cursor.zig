//! Neovim's cursor state, shared by every grid: how the cursor looks in each
//! mode, which mode Neovim is in, and whether Neovim is busy.
//!
//! `decode.cursorEvent` keeps it up to date from Neovim's redraw events. The
//! renderer never reads it. Call `at` to get the `render.Cursor` to draw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const render = @import("screen").render;

const Cursor = @This();

/// How the cursor looks in each mode, in the order `mode_info_set` lists
/// them.
modes: std.ArrayList(Mode) = .empty,
/// Whether Neovim sets the cursor's style. It is false when the 'guicursor'
/// option is empty, and then the terminal keeps its own style.
style_enabled: bool = false,
/// The current mode, as an index into `modes`. Set by `mode_change`.
mode_idx: u32 = 0,
/// True between `busy_start` and `busy_stop`. The cursor stays hidden while
/// Neovim is busy.
busy: bool = false,

/// How the cursor looks in one mode.
pub const Mode = struct {
    shape: render.Cursor.Shape = .block,
    blink: bool = false,
};

/// Frees the list of modes.
pub fn deinit(self: *Cursor, gpa: Allocator) void {
    self.modes.deinit(gpa);
    self.* = undefined;
}

/// How the cursor looks in the current mode. Returns null when Neovim
/// leaves the cursor's style to the terminal, or when the mode is unknown.
pub fn mode(self: *const Cursor) ?Mode {
    if (!self.style_enabled or self.mode_idx >= self.modes.items.len) return null;
    return self.modes.items[self.mode_idx];
}

/// The cursor to draw at `row` and `col`, in the current mode's shape. It
/// is hidden while Neovim is busy.
pub fn at(self: *const Cursor, row: u32, col: u32) render.Cursor {
    var c: render.Cursor = .{ .row = row, .col = col, .visible = !self.busy };
    if (self.mode()) |m| {
        c.shape = m.shape;
        c.blink = m.blink;
    }
    return c;
}

test "the cursor hides while Neovim is busy" {
    const cursor: Cursor = .{ .busy = true };
    try std.testing.expect(!cursor.at(0, 0).visible);
}
