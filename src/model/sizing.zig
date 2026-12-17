//! Sizes for panes and their windows: where a new split opens and a guess
//! at its size until its terminal says, and how Rex's borders move when
//! Neovim resizes a window.

const std = @import("std");
const Tree = @import("rex").layout.Tree;
const lua_notes = @import("lua_notes");
const Pane = @import("Pane.zig");
const Panes = @import("Panes.zig");
const Editor = @import("Editor.zig");

/// A new Rex terminal's size, cols x rows, until the app lays it out.
pub const rex_default_size = [2]u32{ 80, 24 };

/// A guess at a new split's terminal size, cols x rows: half of `from`,
/// the pane it splits, across if `side_by_side`, else down.
fn newPaneSize(from: ?*const Pane, side_by_side: bool) [2]u32 {
    const p = from orelse return rex_default_size;
    const size = p.terminal_size orelse return rex_default_size;
    const cols = @max(size[0], 1);
    const rows = @max(size[1], 2);
    if (side_by_side) return .{ @max(cols / 2, 1), rows };
    return .{ cols, @max(rows / 2, 2) };
}

/// Where a fixed-size window (a sidebar, the quickfix list) opens: the part
/// of the Rex window it opens beside, in cells, and the share of it the
/// window takes across the split.
const Fixed = struct {
    /// The space it opens beside, cols x rows.
    space: [2]u32,
    share: f64,
};

/// A fixed-size window `cells` across its split (columns if `side_by_side`, else rows
/// with its statusline) opening beside the part of the window at `rect`,
/// fractions of a `window` cells big. A pane keeps `cmd_rows` for the command
/// line under its window, so one below needs those too. Kept clear of
/// the edges so neither side vanishes.
fn fixed(window: [2]u32, rect: [4]f64, cells: u32, side_by_side: bool, cmd_rows: u32) Fixed {
    const space = [2]u32{ @max(scaled(window[0], rect[2]), 1), @max(scaled(window[1], rect[3]), 1) };
    const want = if (side_by_side) cells else cells + cmd_rows;
    const across = if (side_by_side) space[0] else space[1];
    const share = @as(f64, @floatFromInt(want)) / @as(f64, @floatFromInt(across));
    return .{ .space = space, .share = std.math.clamp(share, 0.05, 0.95) };
}

/// A guess at a fixed-size window's terminal size, cols x rows: its share of the space
/// across the split, all of it along.
fn fixedPaneSize(fx: Fixed, side_by_side: bool) [2]u32 {
    if (side_by_side) return .{ @max(scaled(fx.space[0], fx.share), 1), @max(fx.space[1], 2) };
    return .{ @max(fx.space[0], 1), @max(scaled(fx.space[1], fx.share), 2) };
}

/// Rex's `ratio` for a new split whose new pane takes `share`: the part
/// before the border, which is the new pane only if it goes `before`.
fn splitRatio(share: f64, before: bool) f64 {
    return if (before) share else 1 - share;
}

/// A split's new ratio when the border beside a pane moves so the pane grows
/// by `delta` cells, or shrinks if it's negative. `across` is the split's size
/// in cells that way, and `before` is whether the pane is on its before side.
/// Kept clear of the edges, as `fixed` is; null if the border wouldn't move.
fn movedRatio(ratio: f64, delta: i32, across: u32, before: bool) ?f64 {
    if (delta == 0 or across == 0) return null;
    const step = @as(f64, @floatFromInt(delta)) / @as(f64, @floatFromInt(across));
    const moved = std.math.clamp(if (before) ratio + step else ratio - step, 0.05, 0.95);
    return if (moved == ratio) null else moved;
}

fn scaled(n: u32, f: f64) u32 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(n)) * f));
}

/// Where the pane for a new window opens in Rex, and a guess at its size.
pub const NewSplit = struct {
    /// The block or split it opens beside: for a fixed-size window, the edge
    /// of our tiled panes; else the pane it was split from, else any tiled
    /// pane Rex has made. Null before Rex has made one.
    anchor: ?[42]u8,
    /// Rex's ratio for the split: half, unless the window has a fixed size.
    ratio: f64,
    /// The pane's terminal size, cols x rows, until the terminal says.
    pane_size: [2]u32,
    /// The window's size in it: the pane's, less the command line's rows.
    window_size: [2]u32,
};

/// Where Neovim's new window `sp` opens in Rex, as `tree` lays out our
/// panes, and how big it starts.
pub fn newSplit(panes: *const Panes, tree: *const Tree, sp: lua_notes.Split, editor: *const Editor) NewSplit {
    const fixed_place = fixedPlace(panes, tree, sp, editor);
    const from = splitFrom(panes, sp, editor.current_win);
    const pane_size = if (fixed_place) |fp| fixedPaneSize(fp.fit, sp.side_by_side) else newPaneSize(from, sp.side_by_side);
    return .{
        .anchor = if (fixed_place) |fp| fp.anchor else anchorBeside(panes, from),
        .ratio = splitRatio(if (fixed_place) |fp| fp.fit.share else 0.5, sp.before),
        .pane_size = pane_size,
        .window_size = .{ pane_size[0], @max(pane_size[1] -| editor.cmd_rows, 1) },
    };
}

/// Where fixed-size window `sp` opens: beside the smallest part of Rex's
/// layout that holds all our tiled panes, as Neovim's :topleft opens at the
/// editor's edge. Null for an ordinary window, or before Rex has shown us a
/// layout.
fn fixedPlace(panes: *const Panes, tree: *const Tree, sp: lua_notes.Split, editor: *const Editor) ?struct { anchor: [42]u8, fit: Fixed } {
    if (sp.fixed_cells == 0) return null;
    const edge = tree.edgeAround(OurTiledBlocks{ .panes = panes }) orelse return null;
    const id = tree.idOf(edge) orelse return null;
    if (id.len != 42) return null;
    return .{
        .anchor = id[0..42].*,
        // the editor spans the Rex window, so its size is the window's
        .fit = fixed(editor.size, tree.node(edge).rect, sp.fixed_cells, sp.side_by_side, editor.cmd_rows),
    };
}

/// Claims the blocks of our tiled panes, for `Tree.edgeAround`.
const OurTiledBlocks = struct {
    panes: *const Panes,
    pub fn isOurs(self: OurTiledBlocks, block: []const u8) bool {
        const p = self.panes.byBlock(block) orelse return false;
        return p.layer == null;
    }
};

/// The pane a new window splits: the one it was split from, else the
/// focused one.
fn splitFrom(panes: *const Panes, sp: lua_notes.Split, current_win: i64) ?*const Pane {
    if (sp.from != 0) if (panes.byWin(sp.from)) |p| return p;
    return panes.focused(current_win);
}

/// The block an ordinary new window opens beside: `from`'s, else any tiled
/// pane's.
fn anchorBeside(panes: *const Panes, from: ?*const Pane) ?[42]u8 {
    if (from) |f| if (f.rex_block) |b| return b;
    for (panes.list.items) |q| if (q.layer == null) if (q.rex_block) |b| return b;
    return null;
}

/// A border to move in Rex, as `resize_pane` takes it.
pub const MovedBorder = struct {
    direction: Tree.Direction,
    border: Tree.Border,
    ratio: f64,
};

/// Neovim resized window `rz.win` and put it back: the borders of its pane
/// to move in Rex instead, at most one each way. None for a floating pane,
/// or while a block is zoomed, since it then fills the window whatever its
/// borders say. `editor_size` is the editor's size, which is the Rex
/// window's too.
pub fn movedBorders(panes: *const Panes, tree: *const Tree, rz: lua_notes.Resize, editor_size: [2]u32, out: *[2]MovedBorder) []MovedBorder {
    const p = panes.byWin(rz.win) orelse return out[0..0];
    if (p.layer != null or tree.zoomed_block != null) return out[0..0];
    const block = p.rex_block orelse return out[0..0];
    var n: usize = 0;
    for ([_]Tree.Direction{ .horizontal, .vertical }, [_]i32{ rz.cols, rz.rows }, 0..) |direction, delta, axis| {
        const b = tree.border(&block, direction) orelse continue;
        const split = tree.node(b.split);
        const across = scaled(editor_size[axis], split.rect[2 + axis]);
        const ratio = movedRatio(split.kind.split.ratio, delta, across, b.side == .before) orelse continue;
        out[n] = .{ .direction = direction, .border = b, .ratio = ratio };
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

/// A pane whose terminal is `cols` columns by `rows` rows.
fn sized(cols: u32, rows: u32) Pane {
    return .{ .id = 1, .terminal_size = .{ cols, rows } };
}

test "a new split is half the pane it splits" {
    const from = sized(80, 24);
    try testing.expectEqual([2]u32{ 40, 24 }, newPaneSize(&from, true));
    try testing.expectEqual([2]u32{ 80, 12 }, newPaneSize(&from, false));
}

test "without a pane to split, or its terminal, a new split is Rex's default" {
    const no_terminal: Pane = .{ .id = 1 };
    try testing.expectEqual(rex_default_size, newPaneSize(null, true));
    try testing.expectEqual(rex_default_size, newPaneSize(&no_terminal, false));
}

test "a split of a tiny pane keeps a column and two rows" {
    const from = sized(1, 1);
    try testing.expectEqual([2]u32{ 1, 2 }, newPaneSize(&from, true));
    try testing.expectEqual([2]u32{ 1, 2 }, newPaneSize(&from, false));
}

const block1 = "block:01a1a8ac-0000-7000-8000-000000000001";
const block2 = "block:01a1a8ac-0000-7000-8000-000000000002";

/// A Rex window split side by side, block 1 on the left and block 2 on the
/// right, as a view gives it.
const side_by_side_view =
    \\{"window_id": "window:01a1a8ac-0000-7000-8000-0000000000ff", "layers": [{"kind": "tiled", "layout":
    \\  {"rect": [0, 0, 1, 1], "split": {"split_id": "split:01a1a8ac-0000-7000-8000-0000000000aa",
    \\    "direction": "horizontal", "ratio": 0.5,
    \\    "before": {"rect": [0, 0, 0.5, 1], "block_id": "block:01a1a8ac-0000-7000-8000-000000000001"},
    \\    "after": {"rect": [0.5, 0, 0.5, 1], "block_id": "block:01a1a8ac-0000-7000-8000-000000000002"}}}}]}
;

/// `side_by_side_view` as a tree, and our pane for window 1000 in block 1,
/// its terminal 80x24. Block 2 isn't ours.
const Fixture = struct {
    parsed: std.json.Parsed(std.json.Value),
    tree: Tree = .{},
    panes: Panes = .{},

    fn init() !Fixture {
        var f: Fixture = .{ .parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, side_by_side_view, .{}) };
        errdefer f.deinit();
        try f.tree.read(testing.allocator, f.parsed.value);
        const p = try f.panes.addForWindow(testing.allocator, 1000);
        p.rex_block = block1.*;
        p.terminal_size = .{ 80, 24 };
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.panes.deinit(testing.allocator);
        f.tree.deinit(testing.allocator);
        f.parsed.deinit();
    }
};

test newSplit {
    const cases = [_]struct {
        name: []const u8,
        split: lua_notes.Split,
        /// Neovim's current window is 1000, and the editor is 160x24.
        editor: Editor = .{ .current_win = 1000, .size = .{ 160, 24 } },
        /// Rex has shown us our pane in block 1, as `Fixture` sets up.
        rex_layout: bool = true,
        want: NewSplit,
    }{
        .{
            .name = "beside the window it came from, at half its size, less the command line's row",
            .split = .{ .win = 1001, .side_by_side = true, .before = false, .from = 1000 },
            .want = .{ .anchor = block1.*, .ratio = 0.5, .pane_size = .{ 40, 24 }, .window_size = .{ 40, 23 } },
        },
        .{
            .name = "from no window: beside the current one",
            .split = .{ .win = 1001, .side_by_side = true, .before = false, .from = 0 },
            .want = .{ .anchor = block1.*, .ratio = 0.5, .pane_size = .{ 40, 24 }, .window_size = .{ 40, 23 } },
        },
        .{
            .name = "below, with a tall command line: the window keeps a row",
            .split = .{ .win = 1001, .side_by_side = false, .before = false, .from = 1000 },
            .editor = .{ .current_win = 1000, .size = .{ 160, 24 }, .cmd_rows = 20 },
            .want = .{ .anchor = block1.*, .ratio = 0.5, .pane_size = .{ 80, 12 }, .window_size = .{ 80, 1 } },
        },
        .{
            // 30 columns, left of our panes, which take half of the 160
            .name = "a fixed-size window: at the edge of our panes, at its own size",
            .split = .{ .win = 1001, .side_by_side = true, .before = true, .from = 1000, .fixed_cells = 30 },
            .want = .{ .anchor = block1.*, .ratio = 0.375, .pane_size = .{ 30, 24 }, .window_size = .{ 30, 23 } },
        },
        .{
            .name = "before Rex has made a pane: nowhere to open, at Rex's default size",
            .split = .{ .win = 1001, .side_by_side = true, .before = false, .from = 0 },
            .editor = .{},
            .rex_layout = false,
            .want = .{ .anchor = null, .ratio = 0.5, .pane_size = rex_default_size, .window_size = .{ 80, 23 } },
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var f: Fixture = try .init();
        defer f.deinit();
        var no_panes: Panes = .{};
        const no_tree: Tree = .{};
        const panes = if (c.rex_layout) &f.panes else &no_panes;
        const tree = if (c.rex_layout) &f.tree else &no_tree;
        try testing.expectEqual(c.want, newSplit(panes, tree, c.split, &c.editor));
    }
}

test movedBorders {
    const cases = [_]struct {
        name: []const u8,
        /// Window 1000 is in block 1, left of the border, and window 1001
        /// in block 2, right of it. The editor is 160 columns across.
        resize: lua_notes.Resize,
        zoomed: bool = false,
        /// The border between blocks 1 and 2 moves to this ratio, or stays.
        want: ?f64,
    }{
        .{ .name = "a pane before the border grows: it moves right", .resize = .{ .win = 1000, .cols = 16, .rows = 0 }, .want = 0.6 },
        .{ .name = "a pane after it grows: it moves left", .resize = .{ .win = 1001, .cols = 16, .rows = 0 }, .want = 0.4 },
        .{ .name = "no split runs the other way, so rows move nothing", .resize = .{ .win = 1000, .cols = 0, .rows = 3 }, .want = null },
        .{ .name = "a window with no pane", .resize = .{ .win = 9999, .cols = 16, .rows = 0 }, .want = null },
        .{ .name = "while a block is zoomed, it fills the window", .resize = .{ .win = 1000, .cols = 16, .rows = 0 }, .zoomed = true, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var f: Fixture = try .init();
        defer f.deinit();
        (try f.panes.addForWindow(testing.allocator, 1001)).rex_block = block2.*;
        if (c.zoomed) f.tree.zoomed_block = block1.*;

        var out: [2]MovedBorder = undefined;
        const moved = movedBorders(&f.panes, &f.tree, c.resize, .{ 160, 24 }, &out);
        const want = c.want orelse {
            try testing.expectEqual(0, moved.len);
            continue;
        };
        try testing.expectEqual(1, moved.len);
        try testing.expectEqual(Tree.Direction.horizontal, moved[0].direction);
        try testing.expectEqual(want, moved[0].ratio);
        try testing.expectEqualStrings(block1, &moved[0].border.before_block);
        try testing.expectEqualStrings(block2, &moved[0].border.after_block);
    }
}

test "a fixed-size window takes its cells of the space it opens beside" {
    // 40 columns at the edge of a 200-column window
    const whole = fixed(.{ 200, 50 }, .{ 0, 0, 1, 1 }, 40, true, 1);
    try testing.expectEqual([2]u32{ 200, 50 }, whole.space);
    try testing.expectEqual(@as(f64, 0.2), whole.share);
    try testing.expectEqual([2]u32{ 40, 50 }, fixedPaneSize(whole, true));
    // beside our panes, which take 0.6 of it: 40 of 120 columns
    const part = fixed(.{ 200, 50 }, .{ 0.4, 0, 0.6, 1 }, 40, true, 1);
    try testing.expectEqual([2]u32{ 120, 50 }, part.space);
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 3.0), part.share, 1e-9);
    try testing.expectEqual([2]u32{ 40, 50 }, fixedPaneSize(part, true));
}

test "a fixed-size window below keeps the command line's rows" {
    // 9 rows with its statusline, and 1 for the command line, of 50
    const below = fixed(.{ 200, 50 }, .{ 0, 0, 1, 1 }, 9, false, 1);
    try testing.expectEqual(@as(f64, 0.2), below.share);
    try testing.expectEqual([2]u32{ 200, 10 }, fixedPaneSize(below, false));
    try testing.expectEqual(@as(f64, 0.18), fixed(.{ 200, 50 }, .{ 0, 0, 1, 1 }, 9, false, 0).share);
}

test "a fixed-size window's share stays clear of the edges" {
    try testing.expectEqual(@as(f64, 0.05), fixed(.{ 200, 50 }, .{ 0, 0, 1, 1 }, 1, true, 0).share);
    try testing.expectEqual(@as(f64, 0.95), fixed(.{ 200, 50 }, .{ 0, 0, 1, 1 }, 500, true, 0).share);
    // an empty rect still has a cell
    try testing.expectEqual([2]u32{ 1, 1 }, fixed(.{ 200, 50 }, .{ 0, 0, 0, 0 }, 40, true, 0).space);
}

test "Rex's ratio is the part before the border" {
    try testing.expectEqual(@as(f64, 0.2), splitRatio(0.2, true));
    try testing.expectEqual(@as(f64, 0.8), splitRatio(0.2, false));
}

test "a border moves by the cells a pane grows" {
    // a pane before the border grows: the before part takes more
    try testing.expectEqual(@as(?f64, 0.6), movedRatio(0.5, 20, 200, true));
    // after it: the before part gives the cells up
    try testing.expectEqual(@as(?f64, 0.4), movedRatio(0.5, 20, 200, false));
    try testing.expectEqual(@as(?f64, 0.4), movedRatio(0.5, -20, 200, true));
    // never to an edge, and no move is no request
    try testing.expectEqual(@as(?f64, 0.95), movedRatio(0.5, 500, 200, true));
    try testing.expectEqual(@as(?f64, null), movedRatio(0.95, 10, 200, true));
    try testing.expectEqual(@as(?f64, null), movedRatio(0.5, 0, 200, true));
    try testing.expectEqual(@as(?f64, null), movedRatio(0.5, 10, 0, true));
}
