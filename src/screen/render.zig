//! Draws a `Grid`'s dirty rows to a terminal as escape sequences.
//! Follows Neovim's own TUI (`tui_flush` in src/nvim/tui/tui.c): trailing
//! blanks are cleared with EL instead of printed, and scrolls are repeated
//! with a scroll region (DECSTBM) instead of redrawing every moved row.

const std = @import("std");
const Writer = std.Io.Writer;
const Grid = @import("Grid.zig");
const Palette = @import("Palette.zig");

/// The cursor to show at the end of a frame: where it goes and how it looks.
pub const Cursor = struct {
    /// The cell the cursor goes to, counted from 0 at the top left.
    row: u32,
    col: u32,
    /// The cursor's shape. Null leaves the terminal's own shape and blink
    /// as they are.
    shape: ?Shape = null,
    /// Whether the cursor blinks. Only used when `shape` is set.
    blink: bool = false,
    /// Whether to show the cursor. When false, the cursor still moves to
    /// `row` and `col` but stays hidden.
    visible: bool = true,

    /// A cursor shape: a whole cell, a line under the cell, or a thin bar at
    /// the cell's left edge.
    pub const Shape = enum { block, underline, bar };
};

/// Draws one frame of `grid`, which fills the terminal from its top left.
/// Writes the grid's dirty rows and then places `cursor`, all inside
/// synchronized output so the terminal shows the frame at once. Pass null
/// for `cursor` to keep the cursor hidden. Clears `grid.dirty`.
pub fn frame(grid: *Grid, palette: *const Palette, cursor: ?Cursor, w: *Writer) Writer.Error!void {
    try begin(w);
    try replayScrolls(grid, w);
    var current: ?u32 = null;
    var it = grid.dirty.iterator(.{});
    while (it.next()) |r| try drawRow(grid.row(@intCast(r)), palette, @intCast(r), grid.width, w, &current);
    grid.dirty.unsetAll();
    try end(cursor, w);
}

/// Starts a frame: synchronized output on, cursor hidden while drawing.
pub fn begin(w: *Writer) Writer.Error!void {
    try w.writeAll("\x1b[?2026h\x1b[?25l");
}

/// Repeats the grid's pending scrolls with scroll regions, then forgets them.
/// The grid must sit at the terminal's top left.
pub fn replayScrolls(grid: *Grid, w: *Writer) Writer.Error!void {
    const scrolls = grid.pendingScrolls();
    if (scrolls.len == 0) return;
    // SU and SD fill with the current background
    try w.writeAll("\x1b[0m");
    for (scrolls) |s| {
        try w.print("\x1b[{d};{d}r", .{ s.top + 1, s.bottom });
        if (s.rows > 0) {
            try w.print("\x1b[{d}S", .{s.rows});
        } else {
            try w.print("\x1b[{d}T", .{-s.rows});
        }
    }
    try w.writeAll("\x1b[r");
    grid.scrolls_len = 0;
}

/// Ends a frame started with `begin`: places `cursor`, then ends
/// synchronized output. Pass null to keep the cursor hidden.
pub fn end(cursor: ?Cursor, w: *Writer) Writer.Error!void {
    if (cursor) |c| {
        if (c.shape) |s| try writeCursorStyle(s, c.blink, w);
        try w.print("\x1b[0m\x1b[{d};{d}H", .{ c.row + 1, c.col + 1 });
        if (c.visible) try w.writeAll("\x1b[?25h");
    } else {
        try w.writeAll("\x1b[0m");
    }
    try w.writeAll("\x1b[?2026l");
}

/// Sets the cursor's shape and blink with DECSCUSR. Its codes are 1 for a
/// blinking block, 3 for a blinking underline and 5 for a blinking bar.
/// One more than each gives the same shape without blinking.
fn writeCursorStyle(shape: Cursor.Shape, blink: bool, w: *Writer) Writer.Error!void {
    const code: u8 = switch (shape) {
        .block => 1,
        .underline => 3,
        .bar => 5,
    };
    try w.print("\x1b[{d} q", .{code + @intFromBool(!blink)});
}

/// Draws `row` at terminal row `r`, cut at `cols` columns. `current` holds
/// the highlight id the terminal is drawing with, or null if unknown, so
/// repeated highlights are not sent again. It is updated as the row is
/// drawn.
pub fn drawRow(row: []const Grid.Cell, palette: *const Palette, r: u32, cols: u32, w: *Writer, current: *?u32) Writer.Error!void {
    const cells = row[0..@min(row.len, cols)];
    try w.print("\x1b[{d};1H", .{r + 1});
    if (cells.len == 0) return clearToEnd(palette, w, current);

    // trailing blanks in the last cell's highlight are cleared, not printed
    const clear_highlight = cells[cells.len - 1].highlight;
    var clear_col = cells.len;
    if (canClear(palette, clear_highlight)) {
        while (clear_col > 0 and isBlank(cells[clear_col - 1], clear_highlight)) clear_col -= 1;
    }

    // A hyperlink (OSC 8) stays open across moves and SGR resets, so each
    // one is closed before the row ends: nothing drawn later is linked.
    var link: ?u32 = null;
    for (cells[0..clear_col], 0..) |*cell, c| {
        // the right half of a wide char: the terminal already moved past it
        if (cell.len == 0) continue;
        try setHighlight(palette, cell.highlight, w, current);
        const want = palette.attr(cell.highlight).url;
        if (!std.meta.eql(want, link)) {
            try writeLink(palette.url(.{ .url = want }), w);
            link = want;
        }
        // a wide char cut in half at the edge would wrap
        const cut = c + 1 == cells.len and cells.len < row.len and row[c + 1].len == 0;
        try w.writeAll(if (cut) " " else cell.text());
    }
    if (link != null) try writeLink(null, w);
    if (clear_col < cells.len) {
        // EL fills with the current background
        try setHighlight(palette, clear_highlight, w, current);
        try w.writeAll("\x1b[K");
    } else if (cells.len < cols) {
        // past a grid narrower than the terminal
        try clearToEnd(palette, w, current);
    }
}

/// OSC 8: the text that follows links to `target`, or, for null, isn't a link.
fn writeLink(target: ?[]const u8, w: *Writer) Writer.Error!void {
    try w.print("\x1b]8;;{s}\x1b\\", .{target orelse ""});
}

/// Blanks terminal row `r` in the palette's default colors. `current` works
/// as in `drawRow`.
pub fn clearRow(palette: *const Palette, r: u32, w: *Writer, current: *?u32) Writer.Error!void {
    try w.print("\x1b[{d};1H", .{r + 1});
    try clearToEnd(palette, w, current);
}

fn clearToEnd(palette: *const Palette, w: *Writer, current: *?u32) Writer.Error!void {
    try setHighlight(palette, 0, w, current);
    try w.writeAll("\x1b[K");
}

/// EL keeps only the background, so nothing else may show on a blank.
fn canClear(palette: *const Palette, highlight: u32) bool {
    const a = palette.attr(highlight);
    return !a.reverse and !a.strikethrough and !a.overline and a.underline == .none;
}

fn isBlank(cell: Grid.Cell, highlight: u32) bool {
    return cell.highlight == highlight and std.mem.eql(u8, cell.text(), " ");
}

/// Switches the terminal to highlight `highlight`. Writes nothing when `current`
/// says the terminal already has it, and updates `current` otherwise.
pub fn setHighlight(palette: *const Palette, highlight: u32, w: *Writer, current: *?u32) Writer.Error!void {
    if (current.* == highlight) return;
    current.* = highlight;
    try writeSgr(palette.attr(highlight), palette, w);
}

/// Writes one SGR sequence that resets the text attributes, then sets
/// everything in `attr`. A color that `attr` leaves null uses its palette
/// index if it has one, then the palette's default. If that is null too,
/// the terminal's own default color shows.
pub fn writeSgr(attr: Palette.Attr, palette: *const Palette, w: *Writer) Writer.Error!void {
    try w.writeAll("\x1b[0");
    if (attr.bold) try w.writeAll(";1");
    if (attr.dim) try w.writeAll(";2");
    if (attr.italic) try w.writeAll(";3");
    if (attr.blink) try w.writeAll(";5");
    if (attr.reverse) try w.writeAll(";7");
    if (attr.conceal) try w.writeAll(";8");
    if (attr.strikethrough) try w.writeAll(";9");
    if (attr.overline) try w.writeAll(";53");
    try w.writeAll(switch (attr.underline) {
        .none => "",
        .single => ";4",
        .double => ";4:2",
        .curl => ";4:3",
        .dotted => ";4:4",
        .dashed => ";4:5",
    });
    try writeLayer(w, 30, attr.fg, attr.fg_index, palette.default_fg);
    try writeLayer(w, 40, attr.bg, attr.bg_index, palette.default_bg);
    if (attr.underline != .none) try writeColor(w, 58, attr.underline_color orelse palette.default_underline_color);
    try w.writeByte('m');
}

/// `;38;2;r;g;b` and friends; nothing for null, which the reset covers.
fn writeColor(w: *Writer, prefix: u8, color: ?u24) Writer.Error!void {
    const c = color orelse return;
    try w.print(";{d};2;{d};{d};{d}", .{ prefix, c >> 16, (c >> 8) & 0xff, c & 0xff });
}

/// Text (`base` 30) or background (40) color: RGB, else the palette index,
/// else the default.
fn writeLayer(w: *Writer, base: u8, rgb: ?u24, idx: ?u8, default: ?u24) Writer.Error!void {
    if (rgb == null) if (idx) |i| return writeIndexed(w, base, i);
    try writeColor(w, base + 8, rgb orelse default);
}

/// Palette color `i` with `base` 30 (fg) or 40 (bg): `;34`, `;94` for the
/// bright half, `;38;5;i` past 15.
fn writeIndexed(w: *Writer, base: u8, i: u8) Writer.Error!void {
    if (i < 8) return w.print(";{d}", .{base + i});
    if (i < 16) return w.print(";{d}", .{base + 60 + i - 8});
    try w.print(";{d};5;{d}", .{ base + 8, i });
}

const testing = std.testing;

/// A grid and the palette it's drawn with.
const Fixture = struct {
    g: Grid = .{},
    p: Palette = .{},

    fn init(w: u32, h: u32) !Fixture {
        var f: Fixture = .{};
        try f.g.resize(testing.allocator, w, h);
        try f.p.attrs.appendNTimes(testing.allocator, .{}, 3);
        f.p.attrs.items[1] = .{ .bold = true, .fg = 0xff0000 };
        f.p.attrs.items[2] = .{ .bg = 0x0000ff };
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.g.deinit(testing.allocator);
        f.p.deinit(testing.allocator);
    }

    fn expectFrame(f: *Fixture, expected: []const u8) !void {
        var buf: [512]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try frame(&f.g, &f.p, .{ .row = f.g.cursor_row, .col = f.g.cursor_col }, &w);
        try testing.expectEqualStrings(expected, w.buffered());
    }
};

const begin_s = "\x1b[?2026h\x1b[?25l";
const end_s = "\x1b[?25h\x1b[?2026l";

test "blank rows are just cleared" {
    var f = try Fixture.init(4, 2);
    defer f.deinit();
    try f.expectFrame(begin_s ++ "\x1b[1;1H\x1b[0m\x1b[K" ++ "\x1b[2;1H\x1b[K" ++ "\x1b[0m\x1b[1;1H" ++ end_s);
    try testing.expectEqual(@as(usize, 0), f.g.dirty.count());
}

test "only dirty rows, styles change once, cursor last" {
    var f = try Fixture.init(5, 3);
    defer f.deinit();
    const g = &f.g;
    g.dirty.unsetAll();
    const row = g.cells[5..10];
    row[0] = .init("h", 1);
    row[1] = .init("i", 1);
    row[2] = .init("!", 0);
    g.dirty.set(1);
    g.cursor_row = 1;
    g.cursor_col = 3;
    try f.expectFrame(begin_s ++
        "\x1b[2;1H" ++ "\x1b[0;1;38;2;255;0;0mhi" ++ "\x1b[0m!" ++ "\x1b[K" ++
        "\x1b[0m\x1b[2;4H" ++ end_s);
}

test "colored trailing blanks keep their background" {
    var f = try Fixture.init(4, 1);
    defer f.deinit();
    f.g.cells[0] = .init("x", 0);
    for (f.g.cells[1..]) |*c| c.* = .init(" ", 2);
    try f.expectFrame(begin_s ++
        "\x1b[1;1H\x1b[0mx" ++ "\x1b[0;48;2;0;0;255m\x1b[K" ++
        "\x1b[0m\x1b[1;1H" ++ end_s);
}

test "wide chars skip their right half" {
    var f = try Fixture.init(4, 1);
    defer f.deinit();
    f.g.cells[0] = .init("界", 0);
    f.g.cells[1] = .init("", 0);
    f.g.cells[2] = .init("a", 0);
    try f.expectFrame(begin_s ++ "\x1b[1;1H\x1b[0m界a\x1b[K" ++ "\x1b[0m\x1b[1;1H" ++ end_s);
}

test "scrolls go first, inside a scroll region" {
    var f = try Fixture.init(2, 4);
    defer f.deinit();
    const g = &f.g;
    g.dirty.unsetAll();
    g.scrolls[0] = .{ .top = 1, .bottom = 4, .rows = 2 };
    g.scrolls[1] = .{ .top = 0, .bottom = 4, .rows = -1 };
    g.scrolls_len = 2;
    try f.expectFrame(begin_s ++
        "\x1b[0m\x1b[2;4r\x1b[2S\x1b[1;4r\x1b[1T\x1b[r" ++
        "\x1b[0m\x1b[1;1H" ++ end_s);
    try testing.expectEqual(@as(usize, 0), g.pendingScrolls().len);
}

test "cursor style, and a cursor left hidden" {
    var f = try Fixture.init(2, 1);
    defer f.deinit();
    f.g.dirty.unsetAll();
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try frame(&f.g, &f.p, .{ .row = 0, .col = 0, .shape = .bar, .blink = true, .visible = false }, &w);
    try testing.expectEqualStrings(begin_s ++ "\x1b[5 q\x1b[0m\x1b[1;1H\x1b[?2026l", w.buffered());
}

test "rows are cut at the terminal's width; past a narrow grid is cleared" {
    var f = try Fixture.init(4, 1);
    defer f.deinit();
    for ("ab", 0..) |c, i| f.g.cells[i] = .init(&.{c}, 1);
    f.g.cells[2] = .init("界", 1);
    f.g.cells[3] = .init("", 1);
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var current: ?u32 = null;
    // the wide char would straddle the edge, so a blank stands in
    try drawRow(f.g.row(0), &f.p, 0, 3, &w, &current);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[0;1;38;2;255;0;0mab ", w.buffered());
    w.end = 0;
    try drawRow(f.g.row(0), &f.p, 0, 6, &w, &current);
    try testing.expectEqualStrings("\x1b[1;1Hab界\x1b[0m\x1b[K", w.buffered());
}

test "a link opens at its text and closes before the row ends" {
    var f = try Fixture.init(5, 1);
    defer f.deinit();
    try f.p.urls.append(testing.allocator, try testing.allocator.dupe(u8, "file:///a.html"));
    try f.p.attrs.append(testing.allocator, .{ .url = 0 });
    f.g.cells[0] = .init("<", 0);
    f.g.cells[1] = .init("a", 3);
    f.g.cells[2] = .init("b", 3);
    f.g.cells[3] = .init(">", 0);
    f.g.cells[4] = .init("c", 3);
    try f.expectFrame(begin_s ++ "\x1b[1;1H" ++
        "\x1b[0m<" ++ "\x1b[0m\x1b]8;;file:///a.html\x1b\\ab" ++ "\x1b[0m\x1b]8;;\x1b\\>" ++
        "\x1b[0m\x1b]8;;file:///a.html\x1b\\c" ++ "\x1b]8;;\x1b\\" ++
        "\x1b[0m\x1b[1;1H" ++ end_s);
}

test "sgr draws palette indices when RGB is null" {
    var p: Palette = .{ .default_fg = 0x010203 };
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    // RGB wins over the index; an index stands in for the default
    try writeSgr(.{ .fg = 0xff0000, .fg_index = 4, .bg_index = 12 }, &p, &w);
    try writeSgr(.{ .fg_index = 3, .bg_index = 200 }, &p, &w);
    try testing.expectEqualStrings("\x1b[0;38;2;255;0;0;104m" ++ "\x1b[0;33;48;5;200m", w.buffered());
}

test "sgr uses defaults for null colors" {
    var p: Palette = .{ .default_fg = 0x010203 };
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeSgr(.{ .italic = true, .underline = .curl, .underline_color = 0x00ff00 }, &p, &w);
    try testing.expectEqualStrings("\x1b[0;3;4:3;38;2;1;2;3;58;2;0;255;0m", w.buffered());
}
