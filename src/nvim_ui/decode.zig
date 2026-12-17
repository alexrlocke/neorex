//! Decodes Neovim's redraw events into a `screen.Grid`, a `screen.Palette` or
//! a `Cursor`.
//!
//! `Grid` and `Palette` are plain data and know nothing about Neovim.
//! `Cursor` holds Neovim's own cursor state, kept apart from them so the
//! renderer never needs it. `Grids` reads the name of each redraw event and
//! passes the event's arguments to the function here that understands them.
//!
//! Every function returns `error.BadMessage` for an event that doesn't
//! match what Neovim documents in `:help ui-events`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const msgpack = @import("msgpack");
const screen = @import("screen");
const Cursor = @import("Cursor.zig");

/// Writes the cells of a `grid_line` event into `grid`, from `row`, `col`
/// rightwards, and marks the row dirty. `d` must be at the event's array
/// of cells.
///
/// Each cell is `[text, hl_id, repeat]`, and the last two are optional. A
/// cell without `hl_id` uses the one before it, and `repeat` defaults to 1.
pub fn gridLine(grid: *screen.Grid, d: *msgpack.Decoder, row: u32, col: u32) !void {
    if (row >= grid.height) return error.BadMessage;
    const dst = grid.row(row);
    var c = col;
    var hl: u32 = 0;
    const count = try msgpack.expectArray(d);
    for (0..count) |_| {
        const len = try msgpack.expectArray(d);
        if (len == 0) return error.BadMessage;
        const text = try msgpack.expectStr(d);
        if (len >= 2) hl = try expectInt(d, u32);
        const repeat: u32 = if (len >= 3) try expectInt(d, u32) else 1;
        for (3..@max(len, 3)) |_| try msgpack.skip(d);
        const cell: screen.Grid.Cell = .init(text, hl);
        for (0..repeat) |_| {
            if (c >= dst.len) return error.BadMessage;
            dst[c] = cell;
            c += 1;
        }
    }
    grid.dirty.set(row);
}

/// The redraw events that change a `Palette`. `paletteEvent` applies them.
pub const PaletteEvent = enum {
    hl_attr_define,
    default_colors_set,
};

/// Applies one call of a palette event to `palette`. `d` must be just past
/// the header of the call's argument array, and `len` is that array's
/// length.
///
/// Returns how many arguments it read. The caller skips any that are left,
/// so a newer Neovim can add arguments without breaking this.
pub fn paletteEvent(palette: *screen.Palette, gpa: Allocator, event: PaletteEvent, d: *msgpack.Decoder, len: u32) !u32 {
    switch (event) {
        .hl_attr_define => {
            if (len < 2) return error.BadMessage;
            const id = try expectInt(d, u32);
            var a = try readAttr(palette, gpa, d);
            if (len >= 3) try readCtermColors(d, &a);
            // A highlight with an RGB color belongs to an RGB colorscheme,
            // whose palette indices are only for 256-color terminals: the
            // default Visual is an RGB background with ctermfg=0 (black).
            if (a.fg != null or a.bg != null or a.underline_color != null) {
                a.fg_index = null;
                a.bg_index = null;
            }
            try palette.define(gpa, id, a);
            return if (len >= 3) 3 else 2;
        },
        .default_colors_set => {
            if (len < 3) return error.BadMessage;
            palette.default_fg = try expectColor(d);
            palette.default_bg = try expectColor(d);
            palette.default_underline_color = try expectColor(d);
            return 3;
        },
    }
}

/// The redraw events that change a `Cursor`. `cursorEvent` applies them.
pub const CursorEvent = enum {
    mode_info_set,
    mode_change,
    busy_start,
    busy_stop,
};

/// Applies one call of a cursor event to `cursor`. It takes its arguments
/// and returns how many it read, just as `paletteEvent` does.
pub fn cursorEvent(cursor: *Cursor, gpa: Allocator, event: CursorEvent, d: *msgpack.Decoder, len: u32) !u32 {
    switch (event) {
        .mode_info_set => {
            if (len < 2) return error.BadMessage;
            cursor.style_enabled = try msgpack.expectBool(d);
            const n = try msgpack.expectArray(d);
            cursor.modes.clearRetainingCapacity();
            for (0..n) |_| try cursor.modes.append(gpa, try readCursorMode(d));
            return 2;
        },
        .mode_change => {
            if (len < 2) return error.BadMessage;
            try msgpack.skip(d); // mode name
            cursor.mode_idx = try expectInt(d, u32);
            return 2;
        },
        .busy_start, .busy_stop => {
            cursor.busy = event == .busy_start;
            return 0;
        },
    }
}

/// Reads one `mode_info_set` entry. Only the cursor's shape and blink are
/// kept. Neovim's "horizontal" and "vertical" shapes become an underline
/// and a bar.
fn readCursorMode(d: *msgpack.Decoder) !Cursor.Mode {
    var m: Cursor.Mode = .{};
    var blinkon: i64 = 0;
    var blinkoff: i64 = 0;
    const n = try msgpack.expectMap(d);
    for (0..n) |_| {
        const key = try msgpack.expectStr(d);
        if (std.mem.eql(u8, key, "cursor_shape")) {
            const shape = try msgpack.expectStr(d);
            m.shape = if (std.mem.eql(u8, shape, "horizontal")) .underline else if (std.mem.eql(u8, shape, "vertical")) .bar else .block;
        } else if (std.mem.eql(u8, key, "blinkon")) {
            blinkon = try msgpack.expectInt(d);
        } else if (std.mem.eql(u8, key, "blinkoff")) {
            blinkoff = try msgpack.expectInt(d);
        } else {
            try msgpack.skip(d);
        }
    }
    // as in Neovim's own terminal UI: blink only if both times are nonzero
    m.blink = blinkon != 0 and blinkoff != 0;
    return m;
}

/// Reads an `rgb_attr` map. Unknown keys are skipped. A `url` is stored in
/// `palette`, and the highlight refers to it by index.
fn readAttr(palette: *screen.Palette, gpa: Allocator, d: *msgpack.Decoder) !screen.Palette.Attr {
    var a: screen.Palette.Attr = .{};
    const n = try msgpack.expectMap(d);
    for (0..n) |_| {
        const key = std.meta.stringToEnum(AttrKey, try msgpack.expectStr(d)) orelse {
            try msgpack.skip(d);
            continue;
        };
        switch (key) {
            .foreground => a.fg = try expectColor(d),
            .background => a.bg = try expectColor(d),
            .special => a.underline_color = try expectColor(d),
            .blend => a.blend = std.math.cast(u8, try msgpack.expectInt(d)) orelse return error.BadMessage,
            .bold => a.bold = try msgpack.expectBool(d),
            .italic => a.italic = try msgpack.expectBool(d),
            .reverse => a.reverse = try msgpack.expectBool(d),
            .strikethrough => a.strikethrough = try msgpack.expectBool(d),
            .dim => a.dim = try msgpack.expectBool(d),
            .blink => a.blink = try msgpack.expectBool(d),
            .conceal => a.conceal = try msgpack.expectBool(d),
            .overline => a.overline = try msgpack.expectBool(d),
            .altfont => a.altfont = try msgpack.expectBool(d),
            .underline => if (try msgpack.expectBool(d)) {
                a.underline = .single;
            },
            .undercurl => if (try msgpack.expectBool(d)) {
                a.underline = .curl;
            },
            .underdouble => if (try msgpack.expectBool(d)) {
                a.underline = .double;
            },
            .underdotted => if (try msgpack.expectBool(d)) {
                a.underline = .dotted;
            },
            .underdashed => if (try msgpack.expectBool(d)) {
                a.underline = .dashed;
            },
            .url => a.url = try palette.intern(gpa, try msgpack.expectStr(d)),
        }
    }
    return a;
}

/// Reads the palette colors from a `cterm_attr` map into `a`. Its other
/// keys repeat those in `rgb_attr` and are skipped.
fn readCtermColors(d: *msgpack.Decoder, a: *screen.Palette.Attr) !void {
    const n = try msgpack.expectMap(d);
    for (0..n) |_| {
        const key = try msgpack.expectStr(d);
        const idx = if (std.mem.eql(u8, key, "foreground"))
            &a.fg_index
        else if (std.mem.eql(u8, key, "background"))
            &a.bg_index
        else {
            try msgpack.skip(d);
            continue;
        };
        idx.* = std.math.cast(u8, try msgpack.expectInt(d));
    }
}

const AttrKey = enum {
    foreground,
    background,
    special,
    blend,
    bold,
    italic,
    reverse,
    strikethrough,
    dim,
    blink,
    conceal,
    overline,
    altfont,
    underline,
    undercurl,
    underdouble,
    underdotted,
    underdashed,
    url,
};

fn expectInt(d: *msgpack.Decoder, comptime T: type) !T {
    return std.math.cast(T, try msgpack.expectInt(d)) orelse error.BadMessage;
}

/// Reads an RGB color. Neovim sends -1 for an unset color, which is null.
fn expectColor(d: *msgpack.Decoder) !?u24 {
    const n = try msgpack.expectInt(d);
    if (n == -1) return null;
    return std.math.cast(u24, n) orelse error.BadMessage;
}

const testing = std.testing;
const Writer = std.Io.Writer;

/// Returns a decoder over the bytes that `f` writes into `buf`.
fn encode(buf: []u8, comptime f: fn (*Writer) anyerror!void) !msgpack.Decoder {
    var w: Writer = .fixed(buf);
    try f(&w);
    var d: msgpack.Decoder = .{};
    d.feed(w.buffered());
    return d;
}

test "grid_line: hl carries over, repeat repeats" {
    var g: screen.Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 6, 2);
    g.dirty.unsetAll();
    var buf: [256]u8 = undefined;
    var d = try encode(&buf, struct {
        // [["h", 3], ["e"], ["l", 3, 2], ["o", 4]]
        fn f(w: *Writer) !void {
            try msgpack.writeArrayHeader(w, 4);
            try msgpack.writeArrayHeader(w, 2);
            try msgpack.writeStr(w, "h");
            try msgpack.writeInt(w, 3);
            try msgpack.writeArrayHeader(w, 1);
            try msgpack.writeStr(w, "e");
            try msgpack.writeArrayHeader(w, 3);
            try msgpack.writeStr(w, "l");
            try msgpack.writeInt(w, 3);
            try msgpack.writeInt(w, 2);
            try msgpack.writeArrayHeader(w, 2);
            try msgpack.writeStr(w, "o");
            try msgpack.writeInt(w, 4);
        }
    }.f);
    try gridLine(&g, &d, 0, 0);
    var text: [64]u8 = undefined;
    try testing.expectEqualStrings("hello ", screen.Grid.rowText(&g, 0, &text));
    // "e" carries "h"'s hl, and the untouched last cell keeps 0
    const hls = [_]u32{ 3, 3, 3, 3, 4, 0 };
    for (g.row(0), hls) |c, hl| try testing.expectEqual(hl, c.highlight);
    try testing.expect(g.dirty.isSet(0) and !g.dirty.isSet(1));
}

test "grid_line: wide chars and long clusters" {
    var g: screen.Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 4, 1);
    var buf: [256]u8 = undefined;
    var d = try encode(&buf, struct {
        // [["界", 0], [""], ["xxx..."]]
        fn f(w: *Writer) !void {
            try msgpack.writeArrayHeader(w, 3);
            try msgpack.writeArrayHeader(w, 2);
            try msgpack.writeStr(w, "界");
            try msgpack.writeInt(w, 0);
            try msgpack.writeArrayHeader(w, 1);
            try msgpack.writeStr(w, "");
            try msgpack.writeArrayHeader(w, 1);
            const long: [screen.Grid.Cell.max_len + 2]u8 = @splat('x');
            try msgpack.writeStr(w, &long);
        }
    }.f);
    try gridLine(&g, &d, 0, 0);
    try testing.expectEqualStrings("界", g.row(0)[0].text());
    try testing.expectEqualStrings("", g.row(0)[1].text());
    try testing.expectEqualStrings("\u{fffd}", g.row(0)[2].text());
}

test "grid_line past the grid's edge is a bad message" {
    var g: screen.Grid = .{};
    defer g.deinit(testing.allocator);
    try g.resize(testing.allocator, 2, 1);
    var buf: [64]u8 = undefined;
    var d = try encode(&buf, struct {
        // [["x", 0, 3]]
        fn f(w: *Writer) !void {
            try msgpack.writeArrayHeader(w, 1);
            try msgpack.writeArrayHeader(w, 3);
            try msgpack.writeStr(w, "x");
            try msgpack.writeInt(w, 0);
            try msgpack.writeInt(w, 3);
        }
    }.f);
    try testing.expectError(error.BadMessage, gridLine(&g, &d, 0, 0));
    try testing.expectError(error.BadMessage, gridLine(&g, &d, 1, 0));
}

test "hl_attr_define and default colors" {
    var palette: screen.Palette = .{};
    defer palette.deinit(testing.allocator);
    var buf: [256]u8 = undefined;

    // [0xffffff, 0x000000, -1, 0, 0]
    var colors = try encode(&buf, struct {
        fn f(w: *Writer) !void {
            for ([_]i64{ 0xffffff, 0, -1, 0, 0 }) |v| try msgpack.writeInt(w, v);
        }
    }.f);
    try testing.expectEqual(@as(u32, 3), try paletteEvent(&palette, testing.allocator, .default_colors_set, &colors, 5));
    try testing.expectEqual(@as(?u24, 0xffffff), palette.default_fg);
    try testing.expectEqual(@as(?u24, null), palette.default_underline_color);

    // [5, {fg, bold, undercurl, url}, {}, []]
    var define = try encode(&buf, struct {
        fn f(w: *Writer) !void {
            try msgpack.writeInt(w, 5);
            try msgpack.writeMapHeader(w, 4);
            try msgpack.writeStr(w, "foreground");
            try msgpack.writeInt(w, 0x112233);
            try msgpack.writeStr(w, "bold");
            try msgpack.writeBool(w, true);
            try msgpack.writeStr(w, "undercurl");
            try msgpack.writeBool(w, true);
            try msgpack.writeStr(w, "url");
            try msgpack.writeStr(w, "https://neovim.io");
            try msgpack.writeMapHeader(w, 0);
        }
    }.f);
    try testing.expectEqual(@as(u32, 3), try paletteEvent(&palette, testing.allocator, .hl_attr_define, &define, 4));
    const a = palette.attr(5);
    try testing.expectEqual(@as(?u24, 0x112233), a.fg);
    try testing.expectEqual(@as(?u24, null), a.bg);
    try testing.expect(a.bold and !a.italic);
    try testing.expectEqual(screen.Palette.Attr.Underline.curl, a.underline);
    try testing.expectEqualStrings("https://neovim.io", palette.url(a).?);
    try testing.expectEqual(@as(?[]const u8, null), palette.url(palette.attr(0)));
    try testing.expectEqual(@as(usize, 6), palette.attrs.items.len);
}

test "hl_attr_define keeps palette indices only without RGB colors" {
    var palette: screen.Palette = .{};
    defer palette.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    var d = try encode(&buf, struct {
        // [id, {background?}, {foreground: 4, background: 9}]
        fn define(w: *Writer, id: i64, bg: ?i64) !void {
            try msgpack.writeInt(w, id);
            try msgpack.writeMapHeader(w, if (bg != null) 1 else 0);
            if (bg) |c| {
                try msgpack.writeStr(w, "background");
                try msgpack.writeInt(w, c);
            }
            try msgpack.writeMapHeader(w, 2);
            try msgpack.writeStr(w, "foreground");
            try msgpack.writeInt(w, 4);
            try msgpack.writeStr(w, "background");
            try msgpack.writeInt(w, 9);
        }
        fn f(w: *Writer) !void {
            try define(w, 1, null);
            try define(w, 2, 0x112233);
        }
    }.f);
    _ = try paletteEvent(&palette, testing.allocator, .hl_attr_define, &d, 3);
    _ = try paletteEvent(&palette, testing.allocator, .hl_attr_define, &d, 3);
    const only = palette.attr(1);
    try testing.expectEqual(@as(?u8, 4), only.fg_index);
    try testing.expectEqual(@as(?u8, 9), only.bg_index);
    // like the default Visual: an RGB background, and ctermfg only for
    // 256-color terminals
    const mixed = palette.attr(2);
    try testing.expectEqual(@as(?u8, null), mixed.fg_index);
    try testing.expectEqual(@as(?u8, null), mixed.bg_index);
    try testing.expectEqual(@as(?u24, 0x112233), mixed.bg);
}

test "cursor modes and busy" {
    var cursor: Cursor = .{};
    defer cursor.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    var d = try encode(&buf, struct {
        fn f(w: *Writer) !void {
            // [true, [{cursor_shape: "block"}, {cursor_shape: "vertical", blinkon: 500, blinkoff: 500, name: "insert"}]]
            try msgpack.writeBool(w, true);
            try msgpack.writeArrayHeader(w, 2);
            try msgpack.writeMapHeader(w, 1);
            try msgpack.writeStr(w, "cursor_shape");
            try msgpack.writeStr(w, "block");
            try msgpack.writeMapHeader(w, 4);
            try msgpack.writeStr(w, "cursor_shape");
            try msgpack.writeStr(w, "vertical");
            try msgpack.writeStr(w, "blinkon");
            try msgpack.writeInt(w, 500);
            try msgpack.writeStr(w, "blinkoff");
            try msgpack.writeInt(w, 500);
            try msgpack.writeStr(w, "name");
            try msgpack.writeStr(w, "insert");
            // ["insert", 1]
            try msgpack.writeStr(w, "insert");
            try msgpack.writeInt(w, 1);
        }
    }.f);
    _ = try cursorEvent(&cursor, testing.allocator, .mode_info_set, &d, 2);
    _ = try cursorEvent(&cursor, testing.allocator, .mode_change, &d, 2);
    try testing.expectEqual(@as(u32, 0), try cursorEvent(&cursor, testing.allocator, .busy_start, &d, 0));
    try testing.expectEqual(@as(?Cursor.Mode, .{ .shape = .bar, .blink = true }), cursor.mode());
    try testing.expect(cursor.busy);
    _ = try cursorEvent(&cursor, testing.allocator, .busy_stop, &d, 0);
    try testing.expect(!cursor.busy);
    cursor.mode_idx = 0;
    try testing.expectEqual(@as(?Cursor.Mode, .{}), cursor.mode());
    cursor.style_enabled = false;
    try testing.expectEqual(@as(?Cursor.Mode, null), cursor.mode());
}
