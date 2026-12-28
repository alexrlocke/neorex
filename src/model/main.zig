//! The daemon's model of how Neovim's windows map onto Rex's panes.
//!
//! The model holds everything the daemon knows: each pane and the Rex block
//! and Neovim window it links, what Neovim has told us, window changes not
//! yet applied, and the names and sizes to give panes. It also makes the
//! daemon's decisions from that state.
//!
//! The model does no I/O. Daemon owns the connections to Neovim and Rex and
//! each pane's terminal. When one of them reports something, Daemon records
//! it in the model. Then it asks the model what to do, such as which panes
//! to open or close, and does it. Because of this split, every decision can
//! be tested without a running Neovim or Rex.

/// One pane, and the Rex block and Neovim window it links.
pub const Pane = @import("Pane.zig");
/// Every pane, found by id, Neovim window, Rex block or float group.
pub const Panes = @import("Panes.zig");
/// What we know of Neovim: its current window, the editor's size, how far
/// setup has got, and focus.
pub const Editor = @import("Editor.zig");
/// Window changes Neovim reported that are waiting to be applied.
pub const WindowChanges = @import("WindowChanges.zig");
/// The name of each pane and of the tab, and what to put back on exit.
pub const Titles = @import("Titles.zig");
/// The sizes of panes and their windows, where new ones open, and how Rex's
/// borders move when Neovim resizes a window.
pub const sizing = @import("sizing.zig");
/// Converting between Neovim's cells on grid 1 and Rex's fractions of its
/// window.
pub const geometry = @import("geometry.zig");
/// The decisions: each reads the model and says what Daemon should do.
pub const policy = @import("policy.zig");
/// How floating panes follow their floats, and when they are handed over
/// to the user.
pub const layers = @import("layers.zig");
/// Which Rex block shows which Neovim window, for neorex to tell plugins.
pub const PaneLinks = @import("PaneLinks.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
