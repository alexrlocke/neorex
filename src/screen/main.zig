//! Draws grids of terminal cells into a terminal, such as a Rex pane.
//!
//! A `Grid` holds what each cell shows and remembers what changed. A
//! `Palette` says how each highlight looks. `render` writes the escape
//! sequences that bring the terminal up to date, sending only the rows that
//! changed since the last frame.
//!
//! The module uses nothing but `std`, and it doesn't care where the cells
//! come from.

pub const Grid = @import("Grid.zig");
pub const Palette = @import("Palette.zig");
pub const render = @import("render.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
