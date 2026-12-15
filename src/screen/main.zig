//! Neovim's grids, and drawing them to a terminal.

pub const Grid = @import("Grid.zig");
pub const Grids = @import("Grids.zig");
pub const Style = @import("Style.zig");
/// Decodes Neovim's redraw events into a `Grid` or a `Style`.
pub const decode = @import("decode.zig");
pub const PaneView = @import("PaneView.zig");
pub const FloatGroups = @import("FloatGroups.zig");
pub const render = @import("render.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
