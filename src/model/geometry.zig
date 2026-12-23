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

/// An estimate of how many cells the frame of a Rex floating pane takes,
/// as columns and rows. Rex places layers in fractions of the window and
/// draws their frames itself, and it has no way yet to size a layer in
/// cells.
// TODO: Floating panes can be padded, cropped or slightly misplaced when
// the real frame differs from this estimate. The same happens when a
// layer's font size differs from the tiled pane's, because Rex sets the font
// size per block, so a cell of grid 1 is not a cell of the layer. Replace
// this with a Rex API that sizes a layer in cells or fits it to its
// terminal.
const layer_frame = [2]i32{ 3, 2 };

/// Returns the bounds for a floating pane around a group of floats, as
/// fractions of the Rex window. `box` is the floats' row, column, width and
/// height on grid 1. Returns null until grid 1 has a size.
///
/// The bounds cover the floats plus the frame Rex draws around them, so
/// the pane's terminal is exactly the size of the floats and shows them as
/// their plugin laid them out.
///
/// The pane always stays inside the window. Near an edge of the window the
/// frame moves inside it, which shifts the pane a cell away from the
/// floats. Floats too big to fit with a frame get a terminal smaller than
/// they are, and are shown cropped (see `layerOrigin`).
pub fn layerBounds(box: [4]i64, grid1: ?[2]u32) ?Rect {
    const width, const height = grid1 orelse return null;
    if (width == 0 or height == 0) return null;
    const sw: f64 = @floatFromInt(width);
    const sh: f64 = @floatFromInt(height);
    const cells_w = @max(box[2], 1) + layer_frame[0];
    const cells_h = @max(box[3], 1) + layer_frame[1];
    const w = @min(@as(f64, @floatFromInt(cells_w)) / sw, 1);
    const h = @min(@as(f64, @floatFromInt(cells_h)) / sh, 1);
    const col = box[1] - @divFloor(layer_frame[0], 2);
    const row = box[0] - @divFloor(layer_frame[1], 2);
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

/// Returns the cell of grid 1 that a floating pane's terminal starts at,
/// as row and column. `box` is the floats' row, column, width and height on
/// grid 1, and `terminal_size` is the terminal's columns and rows.
///
/// When the floats fit in the terminal, this is their top left corner.
/// When they are bigger, they are cropped evenly on both sides. That way
/// they lose their outer edges, which are often just a border, rather than
/// everything past one side.
pub fn layerOrigin(box: [4]i64, terminal_size: [2]u32) [2]i32 {
    const extra_rows = @max(box[3] - terminal_size[1], 0);
    const extra_cols = @max(box[2] - terminal_size[0], 0);
    return .{ @intCast(box[0] + @divFloor(extra_rows, 2)), @intCast(box[1] + @divFloor(extra_cols, 2)) };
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
        .{ .name = "the floats' cells with the frame around them", .box = .{ 5, 20, 40, 10 }, .want = .{ 0.19, 0.08, 0.43, 0.24 } },
        .{ .name = "in the window's top left corner, the frame moves inside", .box = .{ 0, 0, 52, 22 }, .want = .{ 0, 0, 0.55, 0.48 } },
        .{ .name = "past the bottom right, kept inside the window", .box = .{ 45, 90, 37, 8 }, .want = .{ 0.6, 0.8, 0.4, 0.2 } },
        .{ .name = "too big for a frame, the whole window", .box = .{ 0, 0, 100, 50 }, .want = .{ 0, 0, 1, 1 } },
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
        .{ .name = "around floats that fit, exactly their size", .bounds = layerBounds(.{ 5, 20, 40, 10 }, .{ 100, 50 }).?, .want = .{ 40, 10 } },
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

test layerOrigin {
    const cases = [_]struct {
        name: []const u8,
        box: [4]i64,
        terminal_size: [2]u32,
        want: [2]i32,
    }{
        .{ .name = "floats that fit start at their top left", .box = .{ 5, 20, 40, 10 }, .terminal_size = .{ 60, 30 }, .want = .{ 5, 20 } },
        .{ .name = "floats 3 columns and 2 rows too big lose a column and a row each side", .box = .{ 0, 0, 100, 50 }, .terminal_size = .{ 97, 48 }, .want = .{ 1, 1 } },
        .{ .name = "floats a row too tall, as mini.files on a long list, lose their last row", .box = .{ 0, 0, 52, 51 }, .terminal_size = .{ 52, 50 }, .want = .{ 0, 0 } },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try testing.expectEqual(c.want, layerOrigin(c.box, c.terminal_size));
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
