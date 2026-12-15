//! Neovim's grids, and drawing them to a terminal.

pub const Grid = @import("Grid.zig");
pub const Grids = @import("Grids.zig");
pub const Palette = @import("Palette.zig");
pub const Cursor = @import("Cursor.zig");
/// Decodes Neovim's redraw events into a `Grid`, a `Palette` or a `Cursor`.
pub const decode = @import("decode.zig");
pub const PaneView = @import("PaneView.zig");
pub const FloatGroups = @import("FloatGroups.zig");
pub const render = @import("render.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
