//! Neovim's UI as neorex sees it: every grid Neovim draws, built from its
//! redraw events, and drawing them into Rex panes. The grids themselves and
//! the renderer come from `screen`.

pub const Grids = @import("Grids.zig");
pub const Cursor = @import("Cursor.zig");
/// Decodes Neovim's redraw events into a `screen.Grid`, a `screen.Palette` or
/// a `Cursor`.
pub const decode = @import("decode.zig");
pub const PaneView = @import("PaneView.zig");
pub const FloatGroups = @import("FloatGroups.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
