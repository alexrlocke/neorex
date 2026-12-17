//! A rectangle of terminal cells, ready to draw.
//!
//! Each cell holds its text and a highlight id, which a `Palette` turns into
//! colors and text attributes. The grid also tracks which rows changed since
//! the last frame, where the cursor is, and any scrolls the terminal can
//! repeat instead of redrawing the rows they moved.
//!
//! A grid starts empty. Call `resize` to give it a size, write cells through
//! `row`, and draw it with `render.frame`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Grid = @This();

/// The number of columns.
width: u32 = 0,
/// The number of rows.
height: u32 = 0,
/// Every cell, one row after another: `width * height` cells in all.
cells: []Cell = &.{},
/// The rows that changed since the last frame, one bit per row. The
/// renderer draws these rows and then clears the bits.
dirty: std.DynamicBitSetUnmanaged = .{},
/// Where the cursor is, counted from 0 at the top left.
cursor_row: u32 = 0,
cursor_col: u32 = 0,
/// Full-width scrolls since the last frame, for the terminal to repeat.
/// Only the first `scrolls_len` are in use. Read them with `pendingScrolls`.
scrolls: [max_scrolls]Scroll = undefined,
scrolls_len: u8 = 0,

const max_scrolls = 8;

/// Rows `top` up to but not including `bottom` moved up by `rows`, or down
/// if `rows` is negative.
pub const Scroll = struct { top: u32, bottom: u32, rows: i32 };

/// One cell of the grid: the text it shows and the highlight to draw it with.
pub const Cell = struct {
    /// The cell's text, in its first `len` bytes. Read it with `text`.
    bytes: [max_len]u8 = " ".* ++ @as([max_len - 1]u8, @splat(0)),
    /// The number of bytes of `bytes` in use.
    len: u8 = 1,
    /// The highlight id, looked up in a `Palette`. Id 0 is the default.
    highlight: u32 = 0,

    /// The most bytes a cell's text can hold. `init` stores longer text as
    /// U+FFFD, the replacement character.
    pub const max_len = 31;

    /// The cell's text: one grapheme cluster, which is a character together
    /// with any accents or other marks that combine with it. Empty for the
    /// right half of a wide character, which the left half already covers.
    pub fn text(self: *const Cell) []const u8 {
        return self.bytes[0..self.len];
    }

    /// A cell showing `grapheme` with highlight `highlight`. A grapheme longer
    /// than `max_len` bytes becomes U+FFFD.
    pub fn init(grapheme: []const u8, highlight: u32) Cell {
        var c: Cell = .{ .highlight = highlight };
        const t = if (grapheme.len <= max_len) grapheme else "\u{fffd}";
        @memcpy(c.bytes[0..t.len], t);
        c.len = @intCast(t.len);
        return c;
    }
};

/// Frees the grid's memory. `gpa` must be the allocator given to `resize`.
pub fn deinit(self: *Grid, gpa: Allocator) void {
    gpa.free(self.cells);
    self.dirty.deinit(gpa);
    self.* = undefined;
}

/// Scrolls to repeat before drawing the dirty rows.
pub fn pendingScrolls(self: *const Grid) []const Scroll {
    return self.scrolls[0..self.scrolls_len];
}

/// The cells of row `r`. You can write to them through the returned slice.
/// After changing a row, set its bit in `dirty` so the next frame redraws it.
pub fn row(self: *const Grid, r: u32) []Cell {
    return self.cells[r * self.width ..][0..self.width];
}

/// Changes the size to `w` columns by `h` rows. Cells that still fit keep
/// their contents, and new cells are blank.
///
/// Every row is marked dirty. The terminal has to redraw the whole grid at
/// its new size, even if the caller only rewrites the rows that changed.
pub fn resize(self: *Grid, gpa: Allocator, w: u32, h: u32) !void {
    const cells = try gpa.alloc(Cell, @as(usize, w) * h);
    @memset(cells, .{});
    const keep = @min(w, self.width);
    for (0..@min(h, self.height)) |r| @memcpy(cells[r * w ..][0..keep], self.cells[r * self.width ..][0..keep]);
    gpa.free(self.cells);
    self.cells = cells;
    self.width = w;
    self.height = h;
    try self.dirty.resize(gpa, h, true);
    self.dirty.setAll();
    self.scrolls_len = 0;
    self.cursor_row = @min(self.cursor_row, h -| 1);
    self.cursor_col = @min(self.cursor_col, w -| 1);
}

/// Blanks every cell and marks every row dirty, so the next frame redraws
/// the whole grid. Pending scrolls are dropped, since the redraw covers them.
pub fn clear(self: *Grid) void {
    @memset(self.cells, .{});
    self.dirty.setAll();
    self.scrolls_len = 0;
}

/// Moves the cells in rows `top..bottom` and columns `left..right` up by
/// `rows`, or down if `rows` is negative. Each range includes its start and
/// stops before its end. The rows the move uncovers keep their old cells
/// until the caller writes new ones.
///
/// The moved rows are either recorded as a scroll for the terminal to
/// repeat, or marked dirty, so the next frame shows the move either way.
///
/// Returns `error.OutOfBounds` if the region doesn't fit in the grid.
pub fn scroll(self: *Grid, top: u32, bottom: u32, left: u32, right: u32, rows: i64) error{OutOfBounds}!void {
    if (top > bottom or bottom > self.height or left > right or right > self.width) return error.OutOfBounds;
    if (rows == 0) return;
    const n: u32 = @intCast(@min(@abs(rows), bottom - top));
    const w = right - left;
    if (rows > 0) {
        // up: copy top to bottom, so no source row is overwritten first
        var r = top;
        while (r + n < bottom) : (r += 1) self.copyRow(r + n, r, left, w);
    } else {
        // down: copy bottom to top, for the same reason
        var r = bottom;
        while (r > top + n) {
            r -= 1;
            self.copyRow(r - n, r, left, w);
        }
    }

    // The terminal can only repeat a scroll that spans the full width and
    // keeps some rows, and only `max_scrolls` of them per frame. Anything
    // else redraws the whole region.
    const full = left == 0 and right == self.width;
    if (!full or n == bottom - top or self.scrolls_len == max_scrolls) {
        for (top..bottom) |r| self.dirty.set(r);
        return;
    }
    self.scrolls[self.scrolls_len] = .{ .top = top, .bottom = bottom, .rows = if (rows > 0) @intCast(n) else -@as(i32, @intCast(n)) };
    self.scrolls_len += 1;
    // dirty bits move with their rows; only the rows left behind are new
    if (rows > 0) {
        for (top..bottom - n) |r| self.dirty.setValue(r, self.dirty.isSet(r + n));
        for (bottom - n..bottom) |r| self.dirty.set(r);
    } else {
        var r = bottom;
        while (r > top + n) {
            r -= 1;
            self.dirty.setValue(r, self.dirty.isSet(r - n));
        }
        for (top..top + n) |i| self.dirty.set(i);
    }
}

fn copyRow(self: *Grid, from: u32, to: u32, left: u32, w: u32) void {
    const src = self.cells[from * self.width + left ..][0..w];
    const dst = self.cells[to * self.width + left ..][0..w];
    @memcpy(dst, src);
}

const testing = std.testing;
const Writer = std.Io.Writer;

/// The text of row `r`, written into `buf`. The right halves of wide
/// characters add nothing, so each character appears once. Text that
/// doesn't fit in `buf` is cut off.
pub fn rowText(self: *const Grid, r: u32, buf: []u8) []const u8 {
    var w: Writer = .fixed(buf);
    for (self.row(r)) |c| w.writeAll(c.text()) catch break;
    return w.buffered();
}

test "resize keeps what still fits" {
    var g: Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 3, 2);
    for (g.cells, 0..) |*c, i| c.* = .init(&.{@intCast('a' + i)}, 0);
    g.dirty.unsetAll();
    try g.resize(testing.allocator, 2, 3);
    var buf: [8]u8 = undefined;
    for ([_][]const u8{ "ab", "de", "  " }, 0..) |want, r| try testing.expectEqualStrings(want, rowText(&g, @intCast(r), &buf));
    try testing.expectEqual(@as(usize, 3), g.dirty.count());
}

test "scroll up and down" {
    var g: Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 2, 5);
    for (0..5) |r| g.cells[r * 2] = .init(&.{@intCast('a' + r)}, 0);
    var buf: [8]u8 = undefined;

    // rows 1..4 up by 1: rows 1..3 get rows 2..4, and row 3 is left to refill
    try g.scroll(1, 4, 0, 2, 1);
    const up = [_][]const u8{ "a ", "c ", "d ", "d ", "e " };
    for (up, 0..) |want, r| try testing.expectEqualStrings(want, rowText(&g, @intCast(r), &buf));

    // rows 0..5 down by 2: rows 2..5 get rows 0..3; rows 0..2 are left
    try g.scroll(0, 5, 0, 2, -2);
    const down = [_][]const u8{ "a ", "c ", "a ", "c ", "d " };
    for (down, 0..) |want, r| try testing.expectEqualStrings(want, rowText(&g, @intCast(r), &buf));
}

test "a scroll out of range is out of bounds" {
    var g: Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 2, 3);
    try testing.expectError(error.OutOfBounds, g.scroll(0, 4, 0, 2, 1));
}

test "full-width scrolls are kept; dirty rows move with them" {
    var g: Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 2, 5);
    g.dirty.unsetAll();
    g.dirty.set(3);

    try g.scroll(0, 5, 0, 2, 2);
    try testing.expectEqualSlices(Scroll, &.{.{ .top = 0, .bottom = 5, .rows = 2 }}, g.pendingScrolls());
    // row 3 moved to 1; rows 3 and 4 were left behind
    for ([_]bool{ false, true, false, true, true }, 0..) |want, r| try testing.expectEqual(want, g.dirty.isSet(r));

    // not full width: no scroll kept, the region is redrawn
    g.dirty.unsetAll();
    try g.scroll(1, 3, 0, 1, -1);
    try testing.expectEqual(@as(usize, 1), g.pendingScrolls().len);
    for ([_]bool{ false, true, true, false, false }, 0..) |want, r| try testing.expectEqual(want, g.dirty.isSet(r));
}
