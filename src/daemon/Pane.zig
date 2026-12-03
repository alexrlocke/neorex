//! Links a Rex pane to a Neovim window. The three parts arrive in any
//! order. A plain value that does no I/O. Daemon keeps each pane's
//! terminal, and keeps `terminal_size` and `terminal_focused` up to date.

const std = @import("std");
const ids = @import("rex").ids;
const FloatGroups = @import("screen").FloatGroups;

const Pane = @This();

/// Matches a helper's hello. 0 is the startup pane.
id: u32,
rex_block: ?RexBlock = null,
/// Null while a replacement window opens.
neovim_window_handle: ?NeovimWindowHandle = null,
/// The terminal's size in cells, as columns and rows. Null until the
/// pane's helper connects.
terminal_size: ?[2]u32 = null,
/// Whether the terminal has focus, from its latest focus report. Null
/// until it sends one.
terminal_focused: ?bool = null,
closing: ?Close = null,
/// Set for a Rex floating pane showing a group of floats, not a window.
layer: ?Layer = null,
/// Where Rex put the pane in its window, as fractions: x, y, w, h.
rect: ?[4]f64 = null,
/// Waiting on its terminal's size. A new split's starts at Rex's default,
/// so it keeps its guessed window size until the app's first resize; a
/// floating pane we asked Rex to resize isn't drawn until the size comes.
awaiting_layout: bool = false,
last_asked_win_size: struct { grid: u32 = 0, cols: u32 = 0, rows: u32 = 0 } = .{},
/// What it's named: its window's file name; owned.
label: ?[]u8 = null,
/// Its Rex block has `label` as its label.
labeled: bool = false,
/// Its terminal has `label` as its title. A pane run from a shell shows the
/// running program's title in its header, not the block's label.
titled: bool = false,

/// Never 0: Neovim's API reads 0 as the current window.
pub const NeovimWindowHandle = i64;

pub const RexBlock = ids.Block;
pub const rexBlock = ids.block;
pub const RexLayer = ids.Layer;
pub const rexLayer = ids.layer;

pub const Layer = struct {
    group: FloatGroups.Group,
    /// Rex's id for it, once made.
    id: ?RexLayer = null,
    /// The refit request its floats wait on: not drawn until Neovim answers,
    /// by when it has redrawn them, so a size they don't fit never shows.
    fit: ?u32 = null,
    /// Where it sits in the window, as fractions: x, y, w, h. What we asked
    /// for, until the user moves it.
    bounds: [4]f64 = .{ 0, 0, 0, 0 },
    /// The group's box when it was last refitted or asked to be. Its floats
    /// are fitted again only when they move off it on their own, as
    /// which-key's do on every key: so a refit that lands short, or floats
    /// that can't be refitted, as Telescope's, are never asked again and again.
    settled: [4]i64 = .{ 0, 0, 0, 0 },
    /// The user moved or resized it in Rex: its size is theirs, and its
    /// floats asking for another are refused, fitted back to it instead.
    user_placed: bool = false,
    /// Moves or resizes we asked Rex for, its making included, not answered
    /// yet: views until then may show its bounds from before, which aren't
    /// the user's doing.
    bounds_asked: u8 = 0,
};

pub const Close = enum {
    /// The terminal is already gone, so it isn't restored.
    rex_pane_closed,
    window_closed,
    request_failed,
};

/// e.g. `<C-w>v`.
pub fn fromNeovimWindow(id: u32, window_handle: NeovimWindowHandle) Pane {
    std.debug.assert(window_handle != 0);
    return .{ .id = id, .neovim_window_handle = window_handle };
}

/// A Rex floating pane for a group of floats.
pub fn fromGroup(id: u32, group: FloatGroups.Group) Pane {
    return .{ .id = id, .layer = .{ .group = group } };
}

/// e.g. Cmd+D. Not used yet.
pub fn fromRexPane(id: u32, block: RexBlock) Pane {
    return .{ .id = id, .rex_block = block };
}

/// The pane `neorex` was run in. `block` is null without REX_BLOCK.
pub fn startup(block: ?RexBlock) Pane {
    return .{ .id = 0, .rex_block = block };
}

/// Whether the pane's helper has connected, so the pane has a terminal.
pub fn connected(self: Pane) bool {
    return self.terminal_size != null;
}

/// The size of the Neovim window that fills the pane, as columns and rows.
/// It is the terminal's size less `cmd_rows`, the rows Neovim keeps for its
/// command line ('cmdheight'), and is never smaller than one cell. Before
/// the terminal connects, it is 1x1, the smallest window Neovim allows.
pub fn windowSize(self: Pane, cmd_rows: u32) [2]u32 {
    const size = self.terminal_size orelse return .{ 1, 1 };
    return .{ @max(size[0], 1), @max(size[1] -| cmd_rows, 1) };
}

/// Needs no Rex block: drawing only uses the terminal.
pub fn drawable(self: Pane) bool {
    return self.neovim_window_handle != null and
        self.connected() and
        self.closing == null;
}

/// A floating pane ready to draw its floats.
pub fn layerShown(self: Pane) bool {
    const l = self.layer orelse return false;
    return self.connected() and self.closing == null and l.fit == null and !self.awaiting_layout;
}

/// A floating pane shown or on its way: its floats stay out of other panes.
pub fn layerHides(self: Pane) bool {
    return self.layer != null and self.closing == null;
}

pub const Part = enum { rex_block, terminal, neovim_window };

pub fn missing(self: Pane) std.EnumSet(Part) {
    return .init(.{
        .rex_block = self.rex_block == null,
        .terminal = !self.connected(),
        .neovim_window = self.neovim_window_handle == null,
    });
}

/// Frees the pane's label.
pub fn deinit(self: *Pane, gpa: std.mem.Allocator) void {
    if (self.label) |l| gpa.free(l);
    self.* = undefined;
}

const testing = std.testing;
const test_id = "block:01a17fb6-c5b4-7d9c-8e1e-9fd2a65e8a50";
const test_block: RexBlock = test_id[0..42].*;

test "missing and drawable, for every mix of parts" {
    for (0..8) |bits| {
        const has_block = (bits & 1) != 0;
        const has_terminal = (bits & 2) != 0;
        const has_window = (bits & 4) != 0;
        const pane: Pane = .{
            .id = 1,
            .rex_block = if (has_block) test_block else null,
            .terminal_size = if (has_terminal) .{ 80, 24 } else null,
            .neovim_window_handle = if (has_window) 1000 else null,
        };

        var want: std.EnumSet(Part) = .empty;
        if (!has_block) want.insert(.rex_block);
        if (!has_terminal) want.insert(.terminal);
        if (!has_window) want.insert(.neovim_window);
        try testing.expect(pane.missing().eql(want));

        // the block doesn't matter
        try testing.expectEqual(has_terminal and has_window, pane.drawable());
    }
}

test "a pane's window is its terminal less the command line, and never empty" {
    var p: Pane = .{ .id = 1, .terminal_size = .{ 80, 24 } };
    try testing.expectEqual([2]u32{ 80, 23 }, p.windowSize(1));
    // 'cmdheight' 0: the window fills the pane
    try testing.expectEqual([2]u32{ 80, 24 }, p.windowSize(0));
    p.terminal_size = .{ 0, 0 };
    try testing.expectEqual([2]u32{ 1, 1 }, p.windowSize(1));
    // no terminal yet
    p.terminal_size = null;
    try testing.expectEqual([2]u32{ 1, 1 }, p.windowSize(1));
}

test "a closing pane isn't drawable, whatever the reason" {
    for (std.enums.values(Close)) |reason| {
        const pane: Pane = .{
            .id = 1,
            .rex_block = test_block,
            .terminal_size = .{ 80, 24 },
            .neovim_window_handle = 1000,
            .closing = reason,
        };
        try testing.expect(!pane.drawable());
    }
}

test "rexBlock takes 42-byte ids only" {
    const block = try rexBlock(test_id);
    try testing.expectEqualStrings(test_id, &block);
    try testing.expectError(error.BadRexBlock, rexBlock(test_id[0..41]));
    try testing.expectError(error.BadRexBlock, rexBlock(test_id ++ "0"));
    try testing.expectError(error.BadRexBlock, rexBlock(""));
}
