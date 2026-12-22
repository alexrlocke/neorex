//! What one pane's terminal shows: a window's grid from the top left, the
//! floats over it and, in the focused pane, the editor floats and the
//! message grid over the bottom rows. Remembers what it drew so each frame
//! sends only what changed.
//!
//! Floats are drawn into their window's pane, except groups shown in Rex
//! floating panes, which `frameFloats` draws on their own.

const std = @import("std");
const Writer = std.Io.Writer;
const screen = @import("screen");
const Grids = @import("Grids.zig");

const PaneView = @This();

/// The terminal's size.
cols: u32,
rows: u32,
/// Draw everything on the next frame.
full: bool = true,
/// The grid drawn last, and its size.
drawn_grid: u32 = 0,
drawn_size: [2]u32 = .{ 0, 0 },
/// Message rows drawn over the bottom last frame.
drawn_msg: u32 = 0,
/// The cursor drawn last frame, along with its style. A mode change alone,
/// such as pressing `i` with nothing else on screen changing, must still
/// reach the terminal, so the style is compared too. Only the pane with the
/// cursor needs this.
drawn_cursor: ?screen.render.Cursor = null,
/// The floats drawn last frame.
drawn_floats: [Grids.max_floats]Rect = undefined,
drawn_floats_len: u8 = 0,

/// How a pane draws the editor floats and messages.
pub const Opts = struct {
    /// Draws the messages and the editor floats.
    focused: bool = false,
    /// The pane's top left on grid 1, which spans the Rex window: editor
    /// floats move by it, then into the pane.
    origin: [2]i32 = .{ 0, 0 },
    /// Editor floats shown elsewhere, with every float hanging from them.
    skip: []const u32 = &.{},
};

/// A float as drawn, in terminal cells.
pub const Rect = struct {
    grid: u32,
    row: i32,
    col: i32,
    width: u32,
    height: u32,
    on_editor: bool = false,
    on_msg: bool = false,
    /// The editor float it hangs from, itself included; 0 if none.
    top: u32 = 0,
    /// The float at the bottom of its stack, itself included; 0 if none.
    base: u32 = 0,

    fn rows(r: Rect, limit: u32) struct { u32, u32 } {
        const top: u32 = @intCast(std.math.clamp(r.row, 0, @as(i64, limit)));
        const bottom: u32 = @intCast(std.math.clamp(@as(i64, r.row) + r.height, 0, @as(i64, limit)));
        return .{ top, bottom };
    }
};

/// Widest row floats are drawn into.
const max_cols = 1024;
/// Tallest terminal a floating pane draws into.
const max_rows = 512;

pub fn init(cols: u32, rows: u32) PaneView {
    return .{ .cols = cols, .rows = rows };
}

/// The terminal changed size; its old contents can't be trusted.
pub fn resize(self: *PaneView, cols: u32, rows: u32) void {
    if (cols == self.cols and rows == self.rows) return;
    self.cols = cols;
    self.rows = rows;
    self.full = true;
}

/// Draws a frame if anything changed: grid `grid_id` (null for none yet)
/// and, if `focused`, the messages. Clears the grid's dirty rows but not
/// the message grid's, which the caller clears once every pane is drawn.
/// True if it wrote anything.
pub fn frame(self: *PaneView, grids: *Grids, grid_id: ?u32, opts: Opts, w: *Writer) Writer.Error!bool {
    const focused = opts.focused;
    const palette = &grids.palette;
    palette.clearBlends();
    const id = grid_id orelse 0;
    const g: ?*screen.Grid = if (grid_id) |i| grids.get(i) else null;
    const size: [2]u32 = if (g) |gr| .{ gr.width, gr.height } else .{ 0, 0 };
    if (id != self.drawn_grid or !std.mem.eql(u32, &size, &self.drawn_size)) self.full = true;

    // the message grid's rows that show, from the bottom
    const msg_total = if (focused) grids.msgRows() else 0;
    const msg_n = @min(msg_total, self.rows);
    const msg: ?*screen.Grid = if (msg_n > 0) grids.get(grids.msg_grid.?) else null;
    const msg_top = self.rows - msg_n;
    const grid_rows = @min(size[1], msg_top);

    var placed_buf: [Grids.max_floats]Grids.Placed = undefined;
    var rects_buf: [Grids.max_floats]Rect = undefined;
    const rects = if (g != null) self.fitFloats(floatRects(grids, grids.floatsOver(id, focused, opts.skip, &placed_buf), &rects_buf), opts.origin, grid1Rows(grids)) else rects_buf[0..0];
    const floats_moved = !sameRects(rects, self.drawn_floats[0..self.drawn_floats_len]);
    var floats_changed = floats_moved;
    for (rects) |r| {
        const f = grids.get(r.grid).?;
        if (f.dirty.count() > 0 or f.scrolls_len > 0) floats_changed = true;
    }

    const cur = styledCursor(grids, self.cursorAt(grids, g, id, grid_rows, msg, msg_total, msg_n, rects));
    const grid_changed = floats_changed or if (g) |gr| gr.dirty.count() > 0 or gr.scrolls_len > 0 else false;
    const msg_changed = if (msg) |m| m.dirty.count() > 0 or msg_n != self.drawn_msg else msg_n != self.drawn_msg;
    if (!self.full and !grid_changed and !msg_changed and sameCursor(cur, self.drawn_cursor)) return false;

    try screen.render.begin(w);
    var current: ?u32 = null;
    if (self.full) {
        // ED fills with the current background
        try screen.render.setHighlight(palette, 0, w, &current);
        try w.writeAll("\x1b[2J");
        if (g) |gr| {
            gr.dirty.setAll();
            gr.scrolls_len = 0;
        }
    } else if (g) |gr| {
        try self.scrolls(gr, grid_rows, rects, w);
        // rows under floats that moved, changed or went
        if (floats_moved) for (self.drawn_floats[0..self.drawn_floats_len]) |r| markRows(gr, r, grid_rows);
        for (rects) |r| {
            const f = grids.get(r.grid).?;
            if (floats_moved or f.scrolls_len > 0) {
                markRows(gr, r, grid_rows);
                continue;
            }
            var it = f.dirty.iterator(.{});
            while (it.next()) |fr| {
                const tr = @as(i64, r.row) + @as(i64, @intCast(fr));
                if (tr >= 0 and tr < grid_rows) gr.dirty.set(@intCast(tr));
            }
        }
        // rows the messages covered last frame and no longer do
        const old_top = self.rows - @min(self.drawn_msg, self.rows);
        for (@min(old_top, msg_top)..msg_top) |r| {
            if (r < grid_rows) gr.dirty.set(r) else try screen.render.clearRow(palette, @intCast(r), w, &current);
        }
    } else {
        const old_top = self.rows - @min(self.drawn_msg, self.rows);
        for (@min(old_top, msg_top)..msg_top) |r| try screen.render.clearRow(palette, @intCast(r), w, &current);
    }
    if (g) |gr| {
        var it = gr.dirty.iterator(.{});
        while (it.next()) |r| {
            if (r >= grid_rows) break;
            const row = gr.row(@intCast(r));
            var line: [max_cols]screen.Grid.Cell = undefined;
            const shown = compose(grids, row, rects, @intCast(r), @min(self.cols, max_cols), &line);
            try screen.render.drawRow(shown, palette, @intCast(r), self.cols, w, &current);
        }
        gr.dirty.unsetAll();
    }
    if (msg) |m| if (self.full or msg_changed) {
        for (0..msg_n) |i| {
            const src: u32 = @intCast(msg_total - msg_n + i);
            try screen.render.drawRow(m.row(src), palette, @intCast(msg_top + i), self.cols, w, &current);
        }
    };
    try screen.render.end(cur, w);

    self.full = false;
    self.drawn_grid = id;
    self.drawn_size = size;
    self.drawn_msg = msg_n;
    self.drawn_cursor = cur;
    @memcpy(self.drawn_floats[0..rects.len], rects);
    self.drawn_floats_len = @intCast(rects.len);
    return true;
}

fn grid1Rows(grids: *const Grids) u32 {
    return if (grids.get(1)) |g| g.height else 0;
}

/// Floats kept inside the pane where they fit, as Neovim keeps them inside
/// its screen. Editor floats first move from grid 1 into the pane at
/// `origin`; floats over the window are in its cells already. Neovim's
/// screen spans the Rex window, so a float at the cursor, such as LSP
/// hover, opens toward the next pane when it fits there, and is moved back
/// across. Never up or down: Neovim fits hover to the window's height
/// itself, and a completion menu moved up would cover the line being typed.
/// Floats that go together move by the same amount, so they stay lined
/// up: a float and those hanging from it, such as a border or a
/// scrollbar, and editor floats that touch, such as a command line and the
/// completion menu under it. Too big to fit, their top left shows, where
/// the text starts. Message floats keep to the bottom, as the messages do.
fn fitFloats(self: *const PaneView, rects: []Rect, origin: [2]i32, grid1_rows: u32) []Rect {
    std.debug.assert(rects.len <= Grids.max_floats);
    for (rects) |*r| if (r.on_editor) {
        if (r.on_msg) {
            const up = @as(i32, @intCast(grid1_rows)) - @as(i32, @intCast(self.rows));
            r.row = fitInto(r.row - up, r.height, self.rows);
            r.col = fitInto(r.col, r.width, self.cols);
            continue;
        }
        r.row -= origin[0];
        r.col -= origin[1];
    };
    // the floats that go together, each named by one of them
    var set: [Grids.max_floats]u8 = undefined;
    for (0..rects.len) |i| set[i] = @intCast(i);
    var joined = true;
    while (joined) {
        joined = false;
        for (rects, 0..) |a, i| for (rects[i + 1 ..], i + 1..) |b, j| {
            if (set[i] == set[j] or !movable(a) or !movable(b) or !together(a, b)) continue;
            const from = set[j];
            for (set[0..rects.len]) |*x| if (x.* == from) {
                x.* = set[i];
            };
            joined = true;
        };
    }
    for (rects, 0..) |r, i| {
        if (!movable(r) or set[i] != i) continue;
        // the box around this set
        var top: i64 = r.row;
        var left: i64 = r.col;
        var bottom: i64 = @as(i64, r.row) + r.height;
        var right: i64 = @as(i64, r.col) + r.width;
        for (rects, 0..) |m, k| if (set[k] == i) {
            top = @min(top, m.row);
            left = @min(left, m.col);
            bottom = @max(bottom, @as(i64, m.row) + m.height);
            right = @max(right, @as(i64, m.col) + m.width);
        };
        // a set is all on the editor or all over the window, as `together` joins them
        const down = if (r.on_editor) fitStart(top, bottom - top, self.rows) - top else 0;
        const across = fitStart(left, right - left, self.cols) - left;
        for (rects, 0..) |*m, k| if (set[k] == i) {
            m.row = @intCast(m.row + down);
            m.col = @intCast(m.col + across);
        };
    }
    return rects;
}

/// A float `fitFloats` may move with others.
fn movable(r: Rect) bool {
    return !r.on_msg;
}

/// In one stack, as a menu and its scrollbar, or editor floats that
/// overlap or touch. Floats over a window that only touch stay apart: a
/// hover moved in leaves the floats a plugin keeps down the window's edge,
/// as a scrollbar, where they are.
fn together(a: Rect, b: Rect) bool {
    if (a.top != 0 and a.top == b.top) return true;
    if (a.base != 0 and a.base == b.base) return true;
    if (!a.on_editor or !b.on_editor) return false;
    return a.row <= @as(i64, b.row) + b.height and b.row <= @as(i64, a.row) + a.height and
        a.col <= @as(i64, b.col) + b.width and b.col <= @as(i64, a.col) + a.width;
}

/// `pos` moved back inside `0..limit` if `len` fits there, else to 0.
fn fitStart(pos: i64, len: i64, limit: u32) i64 {
    if (len > limit) return 0;
    return std.math.clamp(pos, 0, limit - len);
}

/// `pos` moved back inside `0..limit` if `len` fits there.
fn fitInto(pos: i32, len: u32, limit: u32) i32 {
    if (len > limit) return @max(@min(pos, 0), @as(i32, @intCast(limit)) - @as(i32, @intCast(len)));
    return std.math.clamp(pos, 0, @as(i32, @intCast(limit - len)));
}

/// The floats drawn last frame, lowest first.
pub fn drawnFloats(self: *const PaneView) []const Rect {
    return self.drawn_floats[0..self.drawn_floats_len];
}

/// Draws just floats `placed`, moved up and left by `origin`, over a blank
/// terminal: a group shown in a Rex floating pane. True if it wrote anything.
pub fn frameFloats(self: *PaneView, grids: *Grids, placed: []const Grids.Placed, origin: [2]i32, w: *Writer) Writer.Error!bool {
    const palette = &grids.palette;
    palette.clearBlends();
    var rects_buf: [Grids.max_floats]Rect = undefined;
    const rects = floatRects(grids, placed, &rects_buf);
    for (rects) |*r| {
        r.row -= origin[0];
        r.col -= origin[1];
    }
    if (!sameRects(rects, self.drawnFloats())) self.full = true;

    var dirty: std.StaticBitSet(max_rows) = .empty;
    const rows = @min(self.rows, max_rows);
    for (rects) |r| {
        const f = grids.get(r.grid).?;
        const top, const bottom = r.rows(rows);
        if (f.scrolls_len > 0) {
            for (top..bottom) |i| dirty.set(i);
            continue;
        }
        var it = f.dirty.iterator(.{});
        while (it.next()) |fr| {
            const tr = @as(i64, r.row) + @as(i64, @intCast(fr));
            if (tr >= 0 and tr < rows) dirty.set(@intCast(tr));
        }
    }
    const cur = styledCursor(grids, floatCursor(grids, rects, rows, self.cols));
    if (!self.full and dirty.count() == 0 and sameCursor(cur, self.drawn_cursor)) return false;

    try screen.render.begin(w);
    var current: ?u32 = null;
    if (self.full) {
        try screen.render.setHighlight(palette, 0, w, &current);
        try w.writeAll("\x1b[2J");
        dirty = .empty;
        for (rects) |r| {
            const top, const bottom = r.rows(rows);
            for (top..bottom) |i| dirty.set(i);
        }
    }
    var it = dirty.iterator(.{});
    while (it.next()) |r| {
        var line: [max_cols]screen.Grid.Cell = undefined;
        const shown = compose(grids, &.{}, rects, @intCast(r), @min(self.cols, max_cols), &line);
        try screen.render.drawRow(shown, palette, @intCast(r), self.cols, w, &current);
    }
    try screen.render.end(cur, w);

    self.full = false;
    self.drawn_grid = 0;
    self.drawn_size = .{ 0, 0 };
    self.drawn_cursor = cur;
    @memcpy(self.drawn_floats[0..rects.len], rects);
    self.drawn_floats_len = @intCast(rects.len);
    return true;
}

/// The cursor at `pos` in the style Neovim wants now, or null if `pos` is
/// null.
fn styledCursor(grids: *const Grids, pos: ?screen.render.Cursor) ?screen.render.Cursor {
    const p = pos orelse return null;
    return grids.cursor.at(p.row, p.col);
}

/// Whether `a` and `b` draw the same cursor. Visibility is not compared:
/// when Neovim only starts or stops being busy, the pane isn't redrawn, and
/// the cursor shows or hides with the next frame that is.
fn sameCursor(a: ?screen.render.Cursor, b: ?screen.render.Cursor) bool {
    var x = a orelse return b == null;
    var y = b orelse return false;
    x.visible = true;
    y.visible = true;
    return std.meta.eql(x, y);
}

/// The cursor, if it's on one of the floats and inside the terminal.
fn floatCursor(grids: *const Grids, rects: []const Rect, rows: u32, cols: u32) ?screen.render.Cursor {
    for (rects) |r| if (grids.cursor_grid == r.grid) {
        const f = grids.get(r.grid).?;
        const row = @as(i64, r.row) + f.cursor_row;
        const col = @as(i64, r.col) + f.cursor_col;
        if (row < 0 or row >= rows or col < 0 or col >= cols) return null;
        return .{ .row = @intCast(row), .col = @intCast(col) };
    };
    return null;
}

/// Repeats the grid's scrolls if they stay clear of the messages and
/// floats; else redraws the rows they moved.
fn scrolls(self: *const PaneView, g: *screen.Grid, grid_rows: u32, rects: []const Rect, w: *Writer) Writer.Error!void {
    const pending = g.pendingScrolls();
    for (pending) |s| if (s.bottom > grid_rows or underFloat(s, rects, grid_rows)) {
        // one can't be repeated, so none are: the terminal must match each in turn
        for (pending) |p| for (p.top..p.bottom) |r| g.dirty.set(r);
        g.scrolls_len = 0;
        return;
    };
    _ = self;
    try screen.render.replayScrolls(g, w);
}

fn sameRects(a: []const Rect, b: []const Rect) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

fn underFloat(s: screen.Grid.Scroll, rects: []const Rect, grid_rows: u32) bool {
    for (rects) |r| {
        const top, const bottom = r.rows(grid_rows);
        if (top < s.bottom and s.top < bottom) return true;
    }
    return false;
}

fn markRows(g: *screen.Grid, r: Rect, grid_rows: u32) void {
    const top, const bottom = r.rows(grid_rows);
    for (top..bottom) |i| g.dirty.set(i);
}

/// The floats' rects, lowest first, leaving out empty ones.
fn floatRects(grids: *const Grids, placed: []const Grids.Placed, out: *[Grids.max_floats]Rect) []Rect {
    var n: usize = 0;
    for (placed) |p| {
        const f = grids.get(p.grid) orelse continue;
        if (f.width == 0 or f.height == 0) continue;
        out[n] = .{ .grid = p.grid, .row = p.row, .col = p.col, .width = f.width, .height = f.height, .on_editor = p.on_editor, .on_msg = p.on_msg, .top = p.top, .base = p.base };
        n += 1;
    }
    return out[0..n];
}

/// Base row `row` at terminal row `r` with the floats over it, in `line`.
/// Just `row` if no float covers it.
fn compose(grids: *Grids, row: []const screen.Grid.Cell, rects: []const Rect, r: u32, cols: u32, line: *[max_cols]screen.Grid.Cell) []const screen.Grid.Cell {
    var width: usize = row.len;
    var covered = false;
    for (rects) |f| {
        if (r < f.row or r >= @as(i64, f.row) + f.height) continue;
        covered = true;
        width = @max(width, @as(usize, @intCast(std.math.clamp(@as(i64, f.col) + f.width, 0, @as(i64, cols)))));
    }
    if (!covered) return row;
    width = @min(width, cols);
    const base = row[0..@min(row.len, width)];
    @memcpy(line[0..base.len], base);
    @memset(line[base.len..width], .{});
    for (rects) |f| {
        if (r < f.row or r >= @as(i64, f.row) + f.height) continue;
        const src = grids.get(f.grid).?.row(@intCast(@as(i64, r) - f.row));
        const left: usize = @intCast(@max(f.col, 0));
        const skip: usize = @intCast(@max(-f.col, 0));
        if (left >= width or skip >= src.len) continue;
        const n = @min(src.len - skip, width - left);
        // a wide char cut by the float's edges leaves a blank
        if (left > 0 and line[left].len == 0) line[left - 1] = .{ .highlight = line[left - 1].highlight };
        if (left + n < width and line[left + n].len == 0) line[left + n] = .{ .highlight = line[left + n].highlight };
        for (src[skip..][0..n], left..) |cell, i| line[i] = blendCell(&grids.palette, cell, line[0..width], i);
        if (line[left].len == 0) line[left] = .{ .highlight = line[left].highlight };
    }
    return line[0..width];
}

/// Float cell `cell` over `line[i]`. A blended blank lets the text under
/// it show, unless that's half a wide char.
fn blendCell(palette: *screen.Palette, cell: screen.Grid.Cell, line: []const screen.Grid.Cell, i: usize) screen.Grid.Cell {
    if (palette.attr(cell.highlight).blend == 0) return cell;
    const under = line[i];
    const wide = under.len == 0 or (i + 1 < line.len and line[i + 1].len == 0);
    if (cell.len == 1 and cell.bytes[0] == ' ' and !wide) {
        var c = under;
        c.highlight = palette.blendOver(cell.highlight, under.highlight, true);
        return c;
    }
    var c = cell;
    c.highlight = palette.blendOver(cell.highlight, under.highlight, false);
    return c;
}

/// Where the cursor shows in this pane, if it does.
fn cursorAt(self: *const PaneView, grids: *const Grids, g: ?*screen.Grid, id: u32, grid_rows: u32, msg: ?*screen.Grid, msg_total: u32, msg_n: u32, rects: []const Rect) ?screen.render.Cursor {
    for (rects) |r| if (grids.cursor_grid == r.grid) {
        const f = grids.get(r.grid).?;
        const row = @as(i64, r.row) + f.cursor_row;
        const col = @as(i64, r.col) + f.cursor_col;
        if (row < 0 or row >= grid_rows or col < 0 or col >= self.cols) return null;
        return .{ .row = @intCast(row), .col = @intCast(col) };
    };
    if (g) |gr| if (grids.cursor_grid == id) {
        if (gr.cursor_row < grid_rows and gr.cursor_col < self.cols) return .{ .row = gr.cursor_row, .col = gr.cursor_col };
        return null;
    };
    const m = msg orelse return null;
    if (grids.cursor_grid != grids.msg_grid.?) return null;
    const first = msg_total - msg_n;
    if (m.cursor_row < first or m.cursor_row >= msg_total or m.cursor_col >= self.cols) return null;
    return .{ .row = self.rows - msg_n + (m.cursor_row - first), .col = m.cursor_col };
}

const testing = std.testing;

test "editor floats move into the pane and stay inside it" {
    const view: PaneView = .init(20, 10);
    var rects = [_]Rect{
        // over the pane at 0, 30 of a wider grid 1
        .{ .grid = 3, .row = 2, .col = 35, .width = 4, .height = 2, .on_editor = true },
        // past its right edge: moved back in
        .{ .grid = 4, .row = 0, .col = 70, .width = 8, .height = 1, .on_editor = true },
        // over a window, inside the pane: left alone
        .{ .grid = 5, .row = 1, .col = 1, .width = 2, .height = 1 },
        // on the messages: kept to the bottom
        .{ .grid = 6, .row = 25, .col = 2, .width = 5, .height = 3, .on_editor = true, .on_msg = true },
    };
    _ = view.fitFloats(&rects, .{ 0, 30 }, 30);
    try testing.expectEqual(@as(i32, 2), rects[0].row);
    try testing.expectEqual(@as(i32, 5), rects[0].col);
    try testing.expectEqual(@as(i32, 12), rects[1].col);
    try testing.expectEqual(@as(i32, 1), rects[2].col);
    try testing.expectEqual(@as(i32, 5), rects[3].row);
    try testing.expectEqual(@as(i32, 2), rects[3].col);
}

test "a command line and its menu move into a narrow pane together" {
    // a pane 40 wide at column 40 of an 80 wide grid 1
    const view: PaneView = .init(40, 20);
    var rects = [_]Rect{
        // noice's box, wider than the pane, and its text inside the border
        .{ .grid = 3, .row = 2, .col = 8, .width = 64, .height = 3, .on_editor = true, .top = 3 },
        .{ .grid = 4, .row = 3, .col = 10, .width = 60, .height = 1, .on_editor = true, .top = 3 },
        // blink's menu over the box's bottom border, and its scrollbar
        .{ .grid = 5, .row = 4, .col = 8, .width = 39, .height = 10, .on_editor = true, .top = 5 },
        .{ .grid = 6, .row = 4, .col = 47, .width = 1, .height = 10, .on_editor = true, .top = 5 },
        // a notification far off: on its own
        .{ .grid = 7, .row = 18, .col = 75, .width = 4, .height = 1, .on_editor = true, .top = 7 },
    };
    _ = view.fitFloats(&rects, .{ 0, 40 }, 24);
    // too wide: the left edge shows, everything moved alike
    try testing.expectEqual(@as(i32, 0), rects[0].col);
    try testing.expectEqual(@as(i32, 2), rects[1].col);
    try testing.expectEqual(@as(i32, 0), rects[2].col);
    try testing.expectEqual(@as(i32, 39), rects[3].col);
    for (rects[0..4], [_]i32{ 2, 3, 4, 4 }) |r, row| try testing.expectEqual(row, r.row);
    // kept inside on its own: 75 - 40, then left to fit
    try testing.expectEqual(@as(i32, 35), rects[4].col);
    try testing.expectEqual(@as(i32, 18), rects[4].row);
}

test "a scrollbar stays on its menu when the menu is moved in" {
    const view: PaneView = .init(30, 10);
    var rects = [_]Rect{
        // past the right edge
        .{ .grid = 3, .row = 1, .col = 25, .width = 10, .height = 4, .on_editor = true, .top = 3 },
        .{ .grid = 4, .row = 1, .col = 35, .width = 1, .height = 4, .on_editor = true, .top = 3 },
    };
    _ = view.fitFloats(&rects, .{ 0, 0 }, 10);
    try testing.expectEqual(@as(i32, 19), rects[0].col);
    try testing.expectEqual(@as(i32, 29), rects[1].col);
}

test "a hover at the cursor that runs into the next pane moves back inside its own" {
    // a pane 56 wide, with another to its right
    const view: PaneView = .init(56, 40);
    var rects = [_]Rect{
        // LSP hover under the cursor at column 26, no wider than the window,
        // opened rightwards as Neovim's screen has room there
        .{ .grid = 4, .row = 13, .col = 26, .width = 54, .height = 18, .base = 4 },
        // and the scrollbar hanging from its right edge
        .{ .grid = 5, .row = 14, .col = 79, .width = 1, .height = 16, .base = 4 },
        // a plugin's scrollbar down the window's edge, which the hover covers
        .{ .grid = 6, .row = 0, .col = 55, .width = 1, .height = 40, .base = 6 },
        // a completion menu under a line near the bottom, running past it
        .{ .grid = 7, .row = 37, .col = 10, .width = 20, .height = 8, .base = 7 },
    };
    // over the window, so where the pane sits on the screen doesn't move them
    _ = view.fitFloats(&rects, .{ 2, 60 }, 44);
    try testing.expectEqual(@as(i32, 2), rects[0].col);
    try testing.expectEqual(@as(i32, 55), rects[1].col);
    // still under the cursor
    try testing.expectEqual(@as(i32, 13), rects[0].row);
    try testing.expectEqual(@as(i32, 14), rects[1].row);
    // not moved along with it
    try testing.expectEqual(@as(i32, 55), rects[2].col);
    try testing.expectEqual(@as(i32, 0), rects[2].row);
    // not moved up over the line being typed
    try testing.expectEqual(@as(i32, 37), rects[3].row);
    try testing.expectEqual(@as(i32, 10), rects[3].col);
}

test "frameFloats draws a group on its own and the cursor in it" {
    var gs: Grids = .{};
    defer gs.deinit(testing.allocator);
    try gs.grids.put(testing.allocator, 3, .{});
    try gs.grids.getPtr(3).?.resize(testing.allocator, 6, 2);
    try gs.grids.put(testing.allocator, 4, .{});
    try gs.grids.getPtr(4).?.resize(testing.allocator, 3, 1);
    gs.grids.getPtr(3).?.cells[0] = .init("a", 0);
    gs.grids.getPtr(4).?.cells[0] = .init("b", 0);
    gs.cursor_grid = 4;
    gs.grids.getPtr(4).?.cursor_col = 1;
    const placed = [_]Grids.Placed{
        .{ .grid = 3, .row = 10, .col = 20, .zindex = 50, .compindex = 0 },
        .{ .grid = 4, .row = 11, .col = 21, .zindex = 51, .compindex = 1 },
    };
    var view: PaneView = .init(8, 4);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try view.frameFloats(&gs, &placed, .{ 10, 20 }, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "a") != null);
    try testing.expectEqual(screen.render.Cursor{ .row = 1, .col = 2 }, view.drawn_cursor.?);
    try testing.expectEqual(@as(usize, 2), view.drawnFloats().len);
    // nothing changed: nothing drawn
    gs.grids.getPtr(3).?.dirty.unsetAll();
    gs.grids.getPtr(4).?.dirty.unsetAll();
    try testing.expect(!try view.frameFloats(&gs, &placed, .{ 10, 20 }, &out.writer));
}

test "a mode change alone redraws the cursor's shape" {
    var gs: Grids = .{};
    defer gs.deinit(testing.allocator);
    try gs.grids.put(testing.allocator, 2, .{});
    try gs.grids.getPtr(2).?.resize(testing.allocator, 6, 2);
    gs.cursor_grid = 2;
    gs.cursor.style_enabled = true;
    try gs.cursor.modes.append(testing.allocator, .{ .shape = .block });
    try gs.cursor.modes.append(testing.allocator, .{ .shape = .bar });
    var view: PaneView = .init(6, 2);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try view.frame(&gs, 2, .{}, &out.writer));
    try testing.expect(!try view.frame(&gs, 2, .{}, &out.writer));

    // insert mode with nothing else changing, as with no statusline or
    // 'showmode': still a bar
    out.clearRetainingCapacity();
    gs.cursor.mode_idx = 1;
    try testing.expect(try view.frame(&gs, 2, .{}, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[6 q") != null);
    try testing.expect(!try view.frame(&gs, 2, .{}, &out.writer));

    // busy alone waits for the next frame that draws, as it always has
    gs.cursor.busy = true;
    try testing.expect(!try view.frame(&gs, 2, .{}, &out.writer));
    gs.cursor.busy = false;

    // a pane without the cursor has nothing to show for it
    gs.cursor_grid = 3;
    try testing.expect(try view.frame(&gs, 2, .{}, &out.writer));
    gs.cursor.mode_idx = 0;
    try testing.expect(!try view.frame(&gs, 2, .{}, &out.writer));
}
