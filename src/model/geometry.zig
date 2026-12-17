//! Converting between Neovim's cells and Rex's fractions.
//!
//! Neovim places things in cells on grid 1. Rex places blocks and layers in
//! fractions of its window. Grid 1 spans the editor, and the editor spans
//! the Rex window, so a fraction of the Rex window is the same fraction of
//! grid 1. Each function takes `grid1`, grid 1's size as columns and rows,
//! or null before Neovim has drawn it.

const std = @import("std");
const Rect = @import("rex").layout.Rect;
const sizing = @import("sizing.zig");

/// About how many cells a Rex floating pane's frame takes, across and down.
/// Only a first guess: once made, its floats fit whatever size it is.
const layer_frame = [2]i32{ 3, 2 };

/// Bounds for a floating pane around a group of floats at `box` (row, col,
/// width and height on grid 1). They are the cells the floats asked for,
/// with the frame Rex draws inside them, so the pane covers nothing the
/// floats kept clear of, such as the statusline under which-key. A box too
/// small to hold the frame and a cell, as a one-line notification is, grows
/// evenly around them. Null until grid 1 has a size.
pub fn layerBounds(box: [4]i64, grid1: ?[2]u32) ?Rect {
    const width, const height = grid1 orelse return null;
    if (width == 0 or height == 0) return null;
    const sw: f64 = @floatFromInt(width);
    const sh: f64 = @floatFromInt(height);
    const cells_w = @max(box[2], layer_frame[0] + 1);
    const cells_h = @max(box[3], layer_frame[1] + 1);
    const w = @min(@as(f64, @floatFromInt(cells_w)) / sw, 1);
    const h = @min(@as(f64, @floatFromInt(cells_h)) / sh, 1);
    const col = box[1] - @divFloor(cells_w - box[2], 2);
    const row = box[0] - @divFloor(cells_h - box[3], 2);
    const x = std.math.clamp(@as(f64, @floatFromInt(col)) / sw, 0, 1 - w);
    const y = std.math.clamp(@as(f64, @floatFromInt(row)) / sh, 0, 1 - h);
    return .{ x, y, w, h };
}

/// The terminal size, columns and rows, inside a floating pane at
/// `bounds`: its cells on grid 1, less the frame Rex draws around it.
/// Rex's default size until grid 1 has one.
pub fn layerSize(bounds: Rect, grid1: ?[2]u32) [2]u32 {
    const width, const height = grid1 orelse return sizing.rex_default_size;
    const cells = [2]i64{
        @intFromFloat(@round(bounds[2] * @as(f64, @floatFromInt(width)))),
        @intFromFloat(@round(bounds[3] * @as(f64, @floatFromInt(height)))),
    };
    return .{ @intCast(@max(cells[0] - layer_frame[0], 1)), @intCast(@max(cells[1] - layer_frame[1], 1)) };
}

/// Whether bounds `a` and `b` are within half a cell of each other on
/// grid 1, so moving from one to the other would change nothing. Always
/// true until grid 1 has a size.
pub fn sameBounds(a: Rect, b: Rect, grid1: ?[2]u32) bool {
    const width, const height = grid1 orelse return true;
    const half = [2]f64{ 0.5 / @as(f64, @floatFromInt(@max(width, 1))), 0.5 / @as(f64, @floatFromInt(@max(height, 1))) };
    for (a, b, 0..) |x, y, i| if (@abs(x - y) >= half[i % 2]) return false;
    return true;
}

/// Where a pane at `rect` in the Rex window has its top left on grid 1, as
/// row and col. The top left of grid 1 when either is unknown.
pub fn paneOrigin(rect: ?Rect, grid1: ?[2]u32) [2]i32 {
    const r = rect orelse return .{ 0, 0 };
    const width, const height = grid1 orelse return .{ 0, 0 };
    return .{
        @intFromFloat(@round(r[1] * @as(f64, @floatFromInt(height)))),
        @intFromFloat(@round(r[0] * @as(f64, @floatFromInt(width)))),
    };
}

/// Where a floating pane's floats should sit so they fill it: row, col,
/// width and height on grid 1, as `FloatGroups.Group.box` holds them. The
/// pane is at `bounds` and its terminal is `terminal_size`. The floats stay
/// on grid 1, or Neovim would move them back onto it and they would never
/// get there. Null until grid 1 has a size.
pub fn floatsBox(bounds: Rect, terminal_size: [2]u32, grid1: ?[2]u32) ?[4]i64 {
    const width, const height = grid1 orelse return null;
    if (width == 0 or height == 0) return null;
    const w = @min(terminal_size[0], width);
    const h = @min(terminal_size[1], height);
    const at_row: i32 = @as(i32, @intFromFloat(@round(bounds[1] * @as(f64, @floatFromInt(height))))) + @divFloor(layer_frame[1], 2);
    const at_col: i32 = @as(i32, @intFromFloat(@round(bounds[0] * @as(f64, @floatFromInt(width))))) + @divFloor(layer_frame[0], 2);
    const row = std.math.clamp(at_row, 0, @as(i32, @intCast(height - h)));
    const col = std.math.clamp(at_col, 0, @as(i32, @intCast(width - w)));
    return .{ row, col, w, h };
}

const testing = std.testing;

test layerBounds {
    const cases = [_]struct {
        name: []const u8,
        /// Row, col, width and height on a 100x50 grid 1, unless `grid1`
        /// says otherwise.
        box: [4]i64,
        grid1: ?[2]u32 = .{ 100, 50 },
        want: ?Rect,
    }{
        .{ .name = "covers its floats' cells", .box = .{ 5, 20, 40, 10 }, .want = .{ 0.2, 0.1, 0.4, 0.2 } },
        .{ .name = "a one-line notification grows evenly to hold the frame and a cell", .box = .{ 5, 20, 2, 1 }, .want = .{ 0.19, 0.08, 0.04, 0.06 } },
        .{ .name = "kept inside the window", .box = .{ 45, 90, 40, 10 }, .want = .{ 0.6, 0.8, 0.4, 0.2 } },
        .{ .name = "before Neovim draws grid 1", .box = .{ 5, 20, 40, 10 }, .grid1 = null, .want = null },
        .{ .name = "while grid 1 is empty", .box = .{ 5, 20, 40, 10 }, .grid1 = .{ 0, 0 }, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, layerBounds(c.box, c.grid1));
    }
}

test layerSize {
    const cases = [_]struct {
        name: []const u8,
        bounds: Rect,
        grid1: ?[2]u32 = .{ 100, 50 },
        want: [2]u32,
    }{
        .{ .name = "its cells less the frame", .bounds = .{ 0.2, 0.1, 0.4, 0.2 }, .want = .{ 37, 8 } },
        .{ .name = "smaller than the frame: a cell", .bounds = .{ 0, 0, 0.01, 0.01 }, .want = .{ 1, 1 } },
        .{ .name = "before Neovim draws grid 1: Rex's default", .bounds = .{ 0.2, 0.1, 0.4, 0.2 }, .grid1 = null, .want = sizing.rex_default_size },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, layerSize(c.bounds, c.grid1));
    }
}

test sameBounds {
    // on a 100x50 grid 1, a cell is 0.01 across and 0.02 down
    const a = Rect{ 0.2, 0.1, 0.4, 0.2 };
    const cases = [_]struct {
        name: []const u8,
        b: Rect,
        grid1: ?[2]u32 = .{ 100, 50 },
        want: bool,
    }{
        .{ .name = "within half a cell both ways", .b = .{ 0.204, 0.109, 0.4, 0.2 }, .want = true },
        .{ .name = "more than half a cell across", .b = .{ 0.206, 0.1, 0.4, 0.2 }, .want = false },
        .{ .name = "more than half a cell down", .b = .{ 0.2, 0.1, 0.4, 0.22 }, .want = false },
        .{ .name = "before Neovim draws grid 1, anything", .b = .{ 0.9, 0.9, 0.1, 0.1 }, .grid1 = null, .want = true },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, sameBounds(a, c.b, c.grid1));
    }
}

test paneOrigin {
    const cases = [_]struct {
        name: []const u8,
        rect: ?Rect,
        grid1: ?[2]u32 = .{ 100, 50 },
        want: [2]i32,
    }{
        .{ .name = "its top left, as row and col", .rect = .{ 0.5, 0.5, 0.5, 0.5 }, .want = .{ 25, 50 } },
        .{ .name = "before Rex says where the pane is", .rect = null, .want = .{ 0, 0 } },
        .{ .name = "before Neovim draws grid 1", .rect = .{ 0.5, 0.5, 0.5, 0.5 }, .grid1 = null, .want = .{ 0, 0 } },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, paneOrigin(c.rect, c.grid1));
    }
}

test floatsBox {
    const cases = [_]struct {
        name: []const u8,
        bounds: Rect,
        terminal_size: [2]u32,
        grid1: ?[2]u32 = .{ 100, 50 },
        want: ?[4]i64,
    }{
        .{ .name = "inside the frame: a column in and a row down", .bounds = .{ 0.2, 0.1, 0.4, 0.2 }, .terminal_size = .{ 37, 8 }, .want = .{ 6, 21, 37, 8 } },
        .{ .name = "a pane off the bottom right: pulled back onto grid 1", .bounds = .{ 0.9, 0.9, 0.4, 0.2 }, .terminal_size = .{ 37, 8 }, .want = .{ 42, 63, 37, 8 } },
        .{ .name = "a terminal bigger than grid 1: as big as grid 1", .bounds = .{ 0, 0, 1, 1 }, .terminal_size = .{ 200, 80 }, .want = .{ 0, 0, 100, 50 } },
        .{ .name = "before Neovim draws grid 1", .bounds = .{ 0, 0, 1, 1 }, .terminal_size = .{ 37, 8 }, .grid1 = null, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, floatsBox(c.bounds, c.terminal_size, c.grid1));
    }
}
