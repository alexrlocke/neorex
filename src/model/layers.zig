//! Decisions about floating panes.
//!
//! A floating pane is a Rex floating layer that shows a group of Neovim's
//! floating windows, such as a which-key popup or an LSP hover. Each
//! function here reads a pane, updates it, and returns what Daemon should
//! ask Rex or Neovim to do. None of them do any I/O.
//!
//! A pane goes through two stages:
//!
//! 1. **It follows its floats.** When the floats move or resize themselves,
//!    the pane's layer and terminal are resized to match (`follow`). Neorex
//!    owns the layer's block during this stage, so Rex applies each
//!    terminal size straight away.
//! 2. **It belongs to the user.** Once the user moves or resizes the layer
//!    in Rex (`userMove`), its size is theirs. Neorex gives up the block, so
//!    the Rex app showing it sizes the terminal, and from then on the floats
//!    are moved to fit the pane instead (`fitBox`).

const std = @import("std");
const Rect = @import("rex").layout.Rect;
const Pane = @import("Pane.zig");
const geometry = @import("geometry.zig");

/// What to ask Rex so that a floating pane follows its floats. A field is
/// null when nothing needs to change.
pub const Follow = struct {
    /// New bounds for the layer, as fractions of the Rex window.
    bounds: ?Rect = null,
    /// A new size for the layer's terminal, in columns and rows. The pane
    /// is not drawn until the terminal reports this size, or until the wait
    /// for it runs out.
    size: ?[2]u32 = null,
};

/// Works out how floating pane `p` should follow its floats after they
/// moved or resized themselves. `grid1` is the size of Neovim's grid 1, or
/// null before Neovim has drawn it.
///
/// Records the new bounds in the pane as asked for. If the terminal needs
/// a new size, also marks the pane as waiting for it.
///
/// Returns an empty `Follow` when the pane does not follow its floats:
/// the user has moved it, Rex has not made its layer yet, or grid 1 has no
/// size yet.
pub fn follow(p: *Pane, grid1: ?[2]u32) Follow {
    const l = &p.layer.?;
    if (l.user_placed or l.id == null or p.rex_block == null) return .{};
    const bounds = geometry.layerBounds(l.group.box, grid1) orelse return .{};
    var out: Follow = .{};
    if (!geometry.sameBounds(bounds, l.bounds, grid1)) {
        l.bounds = bounds;
        l.bounds_asked += 1;
        out.bounds = bounds;
    }
    const current = p.terminal_size orelse return out;
    const size = geometry.layerSize(bounds, grid1);
    if (!std.mem.eql(u32, &current, &size)) {
        p.awaiting_layout = true;
        out.size = size;
    }
    return out;
}

/// Whether the user has moved or resized a floating pane in Rex.
pub const UserMove = enum {
    /// The pane is where neorex put it, or Rex has not yet applied a move
    /// that neorex asked for.
    none,
    /// The user moved or resized the pane for the first time. Give up its
    /// block, so the Rex app showing it sizes the terminal, then fit the
    /// floats to the pane.
    first,
    /// The user moved or resized the pane again. Fit the floats to it.
    again,
};

/// Checks whether a Rex view that shows pane `p` at `bounds` means the
/// user has moved or resized it. `grid1` is the size of Neovim's grid 1,
/// or null before Neovim has drawn it.
///
/// If they have, records the new bounds and marks the pane as placed by
/// the user. Neorex stops resizing it from then on. Tiled panes always
/// return `.none`.
pub fn userMove(p: *Pane, bounds: Rect, grid1: ?[2]u32) UserMove {
    const l = if (p.layer) |*l| l else return .none;
    if (l.bounds_asked > 0) return .none;
    if (geometry.sameBounds(bounds, l.bounds, grid1)) return .none;
    l.bounds = bounds;
    if (l.user_placed) return .again;
    l.user_placed = true;
    return .first;
}

/// Returns where to move floating pane `p`'s floats so they fill the pane,
/// as row, column, width and height on grid 1. Returns null if they should
/// stay where they are.
///
/// Only the floats of a pane that the user has moved are ever moved.
/// Otherwise the plugin that opened them decides their size and position,
/// and the pane just shows them, cropped if they don't fit. Moving them
/// would not last anyway. Plugins such as mini.files set their window
/// positions again on every change, so each move would be undone at the
/// next key press and cost an extra redraw.
pub fn fitBox(p: *const Pane, grid1: ?[2]u32) ?[4]i64 {
    const l = p.layer.?;
    if (!l.user_placed) return null;
    const terminal_size = p.terminal_size orelse return null;
    const box = geometry.floatsBox(l.bounds, terminal_size, grid1) orelse return null;
    if (std.mem.eql(i64, &l.group.box, &box)) return null;
    return box;
}

const testing = std.testing;

const test_grid1 = [2]u32{ 100, 50 };

/// A floating pane Rex has made, around floats at `box`, at the bounds and
/// size `follow` asks for them.
fn madeLayer(box: [4]i64) Pane {
    var p = Pane.fromGroup(1, .{ .box = box });
    p.rex_block = "block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1".*;
    p.layer.?.id = "layer:01a1891d-7ec1-77ef-b35e-a77e39f0e0e2".*;
    p.layer.?.bounds = geometry.layerBounds(box, test_grid1).?;
    p.terminal_size = geometry.layerSize(p.layer.?.bounds, test_grid1);
    return p;
}

test follow {
    const box = [4]i64{ 5, 20, 40, 10 };
    const cases = [_]struct {
        name: []const u8,
        pane: Pane,
        /// The floats' box after they moved.
        moved_to: [4]i64,
        grid1: ?[2]u32 = test_grid1,
        want: Follow,
        want_awaiting: bool = false,
        want_asked: u8 = 0,
    }{
        .{
            .name = "moved: the layer follows, at the same size",
            .pane = madeLayer(box),
            .moved_to = .{ 10, 30, 40, 10 },
            .want = .{ .bounds = geometry.layerBounds(.{ 10, 30, 40, 10 }, test_grid1).? },
            .want_asked = 1,
        },
        .{
            .name = "resized: the layer and its terminal follow, and the pane waits",
            .pane = madeLayer(box),
            .moved_to = .{ 5, 20, 50, 12 },
            .want = .{ .bounds = geometry.layerBounds(.{ 5, 20, 50, 12 }, test_grid1).?, .size = .{ 50, 12 } },
            .want_awaiting = true,
            .want_asked = 1,
        },
        .{
            .name = "back where they were: nothing to ask",
            .pane = madeLayer(box),
            .moved_to = box,
            .want = .{},
        },
        .{
            .name = "placed by the user: nothing to ask",
            .pane = blk: {
                var p = madeLayer(box);
                p.layer.?.user_placed = true;
                break :blk p;
            },
            .moved_to = .{ 5, 20, 50, 12 },
            .want = .{},
        },
        .{
            .name = "before Rex has made the layer: nothing to ask",
            .pane = blk: {
                var p = madeLayer(box);
                p.layer.?.id = null;
                break :blk p;
            },
            .moved_to = .{ 5, 20, 50, 12 },
            .want = .{},
        },
        .{
            .name = "before its helper connects: only the layer follows",
            .pane = blk: {
                var p = madeLayer(box);
                p.terminal_size = null;
                break :blk p;
            },
            .moved_to = .{ 5, 20, 50, 12 },
            .want = .{ .bounds = geometry.layerBounds(.{ 5, 20, 50, 12 }, test_grid1).? },
            .want_asked = 1,
        },
        .{
            .name = "before Neovim draws grid 1: nothing to ask",
            .pane = madeLayer(box),
            .moved_to = .{ 5, 20, 50, 12 },
            .grid1 = null,
            .want = .{},
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var p = c.pane;
        p.layer.?.group.box = c.moved_to;
        try testing.expectEqualDeep(c.want, follow(&p, c.grid1));
        try testing.expectEqual(c.want_awaiting, p.awaiting_layout);
        try testing.expectEqual(c.want_asked, p.layer.?.bounds_asked);
        if (c.want.bounds) |b| try testing.expectEqual(b, p.layer.?.bounds);
    }
}

test userMove {
    const box = [4]i64{ 5, 20, 40, 10 };
    const ours = geometry.layerBounds(box, test_grid1).?;
    const elsewhere = Rect{ 0.5, 0.5, 0.3, 0.3 };
    const cases = [_]struct {
        name: []const u8,
        bounds: Rect,
        user_placed: bool = false,
        bounds_asked: u8 = 0,
        want: UserMove,
        want_placed: bool,
    }{
        .{ .name = "where we put it", .bounds = ours, .want = .none, .want_placed = false },
        .{ .name = "elsewhere, before Rex did what we asked", .bounds = elsewhere, .bounds_asked = 1, .want = .none, .want_placed = false },
        .{ .name = "elsewhere for the first time: placed by the user", .bounds = elsewhere, .want = .first, .want_placed = true },
        .{ .name = "elsewhere again: moved by the user", .bounds = elsewhere, .user_placed = true, .want = .again, .want_placed = true },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var p = madeLayer(box);
        p.layer.?.user_placed = c.user_placed;
        p.layer.?.bounds_asked = c.bounds_asked;
        try testing.expectEqual(c.want, userMove(&p, c.bounds, test_grid1));
        try testing.expectEqual(c.want_placed, p.layer.?.user_placed);
        try testing.expectEqual(if (c.want == .none) ours else c.bounds, p.layer.?.bounds);
    }
}

test fitBox {
    const box = [4]i64{ 5, 20, 40, 10 };
    const placed = Rect{ 0.5, 0.5, 0.3, 0.3 };
    const cases = [_]struct {
        name: []const u8,
        bounds: Rect = placed,
        user_placed: bool = true,
        terminal_size: ?[2]u32 = .{ 27, 13 },
        want: ?[4]i64,
    }{
        .{ .name = "placed by the user: the floats fill it", .want = geometry.floatsBox(placed, .{ 27, 13 }, test_grid1).? },
        .{ .name = "not placed by the user: their plugin decides", .user_placed = false, .want = null },
        .{ .name = "already filling it", .bounds = geometry.layerBounds(box, test_grid1).?, .terminal_size = .{ 40, 10 }, .want = null },
        .{ .name = "before its helper connects", .terminal_size = null, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var p = madeLayer(box);
        p.layer.?.bounds = c.bounds;
        p.layer.?.user_placed = c.user_placed;
        p.terminal_size = c.terminal_size;
        try testing.expectEqual(c.want, fitBox(&p, test_grid1));
    }
}
