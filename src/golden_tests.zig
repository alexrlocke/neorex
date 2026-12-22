//! Golden tests: the renderer's output, fed to Ghostty's terminal emulator,
//! must produce the screen the `Grid` describes.

const std = @import("std");
const vt = @import("ghostty-vt");
const screen = @import("screen");
const Grids = @import("nvim_ui").Grids;
const nvim = @import("nvim");

const msgpack = @import("msgpack");
const lua_notes = @import("lua_notes");
const testing_nvim = @import("testing/nvim.zig");

const testing = std.testing;
const gpa = testing.allocator;

/// How a cell looks, from either side.
const Look = struct {
    fg: ?u32 = null,
    bg: ?u32 = null,
    ul_color: ?u32 = null,
    underline: u3 = 0,
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    blink: bool = false,
    reverse: bool = false,
    conceal: bool = false,
    strikethrough: bool = false,
    overline: bool = false,

    /// A blank has no glyph, so only what draws without one counts.
    fn blank(self: Look) Look {
        return .{
            .fg = if (self.reverse) self.fg else null,
            .bg = self.bg,
            .reverse = self.reverse,
            .underline = self.underline,
            .ul_color = self.ul_color,
            .strikethrough = self.strikethrough,
            .overline = self.overline,
        };
    }
};

/// A color from the terminal's palette, as a `Look` stores it: index `i`,
/// with bit 24 set so it never equals an RGB color.
fn paletteIndex(i: u8) u32 {
    return 1 << 24 | @as(u32, i);
}

/// RGB, else the palette index, else the default: as the renderer picks.
fn pick(c: ?u24, idx: ?u8, default: ?u24) ?u32 {
    if (c) |v| return v;
    if (idx) |i| return paletteIndex(i);
    return if (default) |v| v else null;
}

fn gridLook(g: *const screen.Palette, hl: u32) Look {
    const a = g.attr(hl);
    const underline: u3 = switch (a.underline) {
        .none => 0,
        .single => 1,
        .double => 2,
        .curl => 3,
        .dotted => 4,
        .dashed => 5,
    };
    return .{
        .fg = pick(a.fg, a.fg_index, g.default_fg),
        .bg = pick(a.bg, a.bg_index, g.default_bg),
        .ul_color = if (underline != 0) pick(a.underline_color, null, g.default_underline_color) else null,
        .underline = underline,
        .bold = a.bold,
        .italic = a.italic,
        .dim = a.dim,
        .blink = a.blink,
        .reverse = a.reverse,
        .conceal = a.conceal,
        .strikethrough = a.strikethrough,
        .overline = a.overline,
    };
}

fn termLook(pc: anytype) !Look {
    const s = pc.style();
    const underline: u3 = @intCast(@backingInt(s.flags.underline));
    // EL leaves blanks that carry only a background
    const bg = switch (pc.cell.content_tag) {
        .bg_color_rgb => rgb(pc.cell.content.color_rgb),
        .bg_color_palette => paletteIndex(pc.cell.content.color_palette.data),
        else => color(s.bg_color),
    };
    return .{
        .fg = color(s.fg_color),
        .bg = bg,
        .ul_color = if (underline != 0) color(s.underline_color) else null,
        .underline = underline,
        .bold = s.flags.bold,
        .italic = s.flags.italic,
        .dim = s.flags.faint,
        .blink = s.flags.blink,
        .reverse = s.flags.inverse,
        .conceal = s.flags.invisible,
        .strikethrough = s.flags.strikethrough,
        .overline = s.flags.overline,
    };
}

fn color(c: anytype) ?u32 {
    return switch (c) {
        .none => null,
        .rgb => |v| rgb(v),
        .palette => |i| paletteIndex(i),
    };
}

fn rgb(v: anytype) u24 {
    return @as(u24, v.r) << 16 | @as(u24, v.g) << 8 | v.b;
}

/// Fails if Ghostty's screen differs from the grid anywhere, or the cursor
/// isn't `cursor`.
fn expectScreen(t: *vt.Terminal, g: *const screen.Grid, palette: *const screen.Palette, cursor: screen.render.Cursor) !void {
    try expectRows(t, g, palette, 0, 0, g.height, g.width);
    try expectCursor(t, cursor);
}

/// Grid rows `first..first + n`, cut at `cols`, must show at terminal rows
/// from `top`.
fn expectRows(t: *vt.Terminal, g: *const screen.Grid, palette: *const screen.Palette, first: u32, top: u32, n: u32, cols: u32) !void {
    const active = t.screens.active;
    for (0..n) |i| for (0..@min(g.width, cols)) |c| {
        const r: u32 = @intCast(first + i);
        const cell = g.row(r)[c];
        const pc = active.pages.getCell(.{ .active = .{ .x = @intCast(c), .y = @intCast(top + i) } }) orelse return error.NoCell;
        // a wide char cut at the edge is drawn as a blank
        const cut = c + 1 == cols and c + 1 < g.width and g.row(r)[c + 1].len == 0;
        expectCell(pc, palette, if (cut) .init(" ", cell.highlight) else cell) catch |err| {
            std.debug.print("golden: grid row {d} col {d} ({s}) at terminal row {d}: {t}\n", .{ r, c, cell.text(), top + i, err });
            try dump(t, g);
            return err;
        };
    };
}

/// Fails unless the terminal's cursor matches `want`: in the same cell,
/// shown only if `want` is visible, and in its shape and blink if it has a
/// shape. A null `want` means the cursor must be hidden.
fn expectCursor(t: *vt.Terminal, want: ?screen.render.Cursor) !void {
    const active = t.screens.active;
    const c = want orelse {
        if (t.modes.get(.cursor_visible)) return error.CursorVisibility;
        return;
    };
    if (active.cursor.y != c.row or active.cursor.x != c.col) {
        std.debug.print("golden: cursor at {d},{d}, want {d},{d}\n", .{ active.cursor.y, active.cursor.x, c.row, c.col });
        return error.CursorMismatch;
    }
    if (t.modes.get(.cursor_visible) != c.visible) return error.CursorVisibility;
    if (c.shape) |s| {
        const shape: @TypeOf(active.cursor.cursor_style) = switch (s) {
            .block => .block,
            .underline => .underline,
            .bar => .bar,
        };
        if (active.cursor.cursor_style != shape) return error.CursorShape;
        if (t.modes.get(.cursor_blinking) != c.blink) return error.CursorBlink;
    }
}

fn expectCell(pc: anytype, palette: *const screen.Palette, cell: screen.Grid.Cell) !void {
    if (cell.len == 0) {
        if (pc.cell.wide != .spacer_tail) return error.WantSpacer;
        return;
    }
    if (pc.cell.wide == .spacer_tail) return error.UnwantedSpacer;

    // text: Ghostty keeps a cluster's first codepoint in the cell
    var want: [screen.Grid.Cell.max_len]u21 = undefined;
    var n: usize = 0;
    var it = (try std.unicode.Utf8View.init(cell.text())).iterator();
    while (it.nextCodepoint()) |cp| : (n += 1) want[n] = cp;
    var got: [screen.Grid.Cell.max_len]u21 = undefined;
    var m: usize = 1;
    got[0] = pc.cell.codepoint();
    if (got[0] == 0) got[0] = ' ';
    if (pc.cell.hasGrapheme()) if (pc.node.page().lookupGrapheme(pc.cell)) |rest| {
        @memcpy(got[1..][0..rest.len], rest);
        m += rest.len;
    };
    if (!std.mem.eql(u21, want[0..n], got[0..m])) return error.TextMismatch;

    var expected = gridLook(palette, cell.highlight);
    var actual = try termLook(pc);
    if (n == 1 and want[0] == ' ') {
        expected = expected.blank();
        actual = actual.blank();
    }
    if (!std.meta.eql(expected, actual)) {
        std.debug.print("want {any}\n got {any}\n", .{ expected, actual });
        return error.LookMismatch;
    }
    // a blank has nothing to click
    if (n == 1 and want[0] == ' ') return;
    const want_link = palette.url(palette.attr(cell.highlight));
    const got_link = termLink(pc);
    if (want_link == null and got_link == null) return;
    if (want_link == null or got_link == null or !std.mem.eql(u8, want_link.?, got_link.?)) {
        std.debug.print("want link {?s}\n got link {?s}\n", .{ want_link, got_link });
        return error.LinkMismatch;
    }
}

/// The URI of the hyperlink (OSC 8) the cell is part of, if any.
fn termLink(pc: anytype) ?[]const u8 {
    if (!pc.cell.hyperlink) return null;
    const page = pc.node.page();
    const id = page.lookupHyperlink(pc.cell) orelse return null;
    return page.hyperlink_set.get(page.memory, id).uri.slice(page.memory);
}

fn dump(t: *vt.Terminal, g: *const screen.Grid) !void {
    const s = try t.plainString(gpa);
    defer gpa.free(s);
    std.debug.print("ghostty:\n{s}\ngrid:\n", .{s});
    for (0..g.height) |r| {
        for (g.row(@intCast(r))) |c| std.debug.print("{s}", .{c.text()});
        std.debug.print("\n", .{});
    }
}

/// Renders a frame of `g` with `cursor` into `t`, then checks them against
/// each other.
fn check(t: *vt.Terminal, g: *screen.Grid, palette: *const screen.Palette, cursor: screen.render.Cursor) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try screen.render.frame(g, palette, cursor, &out.writer);
    feed(t, out.written());
    try expectScreen(t, g, palette, cursor);
}

fn feed(t: *vt.Terminal, bytes: []const u8) void {
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

fn testTerminal(cols: u16, rows: u16) !vt.Terminal {
    return .init(testing.io, gpa, .{ .cols = cols, .rows = rows });
}

test "styles, wide chars and blanks" {
    var t = try testTerminal(8, 3);
    defer t.deinit(gpa);
    var palette: screen.Palette = .{ .default_fg = 0xeeeeee, .default_bg = 0x111111 };
    defer palette.deinit(gpa);
    var g: screen.Grid = .{};
    defer g.deinit(gpa);
    try g.resize(gpa, 8, 3);
    try palette.attrs.appendSlice(gpa, &.{
        .{},
        .{ .bold = true, .fg = 0xff0000 },
        .{ .bg = 0x0000ff },
        .{ .reverse = true },
        .{ .underline = .curl, .underline_color = 0x00ff00, .italic = true },
        .{ .strikethrough = true, .overline = true, .dim = true },
    });
    const text = [_]struct { []const u8, u32 }{
        .{ "h", 1 }, .{ "i", 1 },
        .{ "界", 0 },
        .{ "", 0 },  .{ "u", 4 },
        .{ "s", 5 }, .{ " ", 2 },
        .{ " ", 2 },
    };
    for (text, 0..) |c, i| g.cells[i] = .init(c[0], c[1]);
    // a reverse line, as cursorline can make
    g.cells[8] = .init("x", 3);
    for (g.cells[9..16]) |*c| c.* = .init(" ", 3);
    for (g.cells[16..24]) |*c| c.* = .init(" ", 4);
    g.cursor_row = 1;
    g.cursor_col = 1;
    try check(&t, &g, &palette, .{ .row = g.cursor_row, .col = g.cursor_col });

    // a second frame redraws only what changed
    g.cells[0] = .init("H", 0);
    g.dirty.set(0);
    try check(&t, &g, &palette, .{ .row = g.cursor_row, .col = g.cursor_col });
}

test "links cover their text and nothing drawn after" {
    var t = try testTerminal(8, 2);
    defer t.deinit(gpa);
    var palette: screen.Palette = .{ .default_fg = 0xeeeeee, .default_bg = 0x111111 };
    defer palette.deinit(gpa);
    var g: screen.Grid = .{};
    defer g.deinit(gpa);
    try g.resize(gpa, 8, 2);
    try palette.urls.appendSlice(gpa, &.{ try gpa.dupe(u8, "file:///a.html"), try gpa.dupe(u8, "https://b.example") });
    try palette.attrs.appendSlice(gpa, &.{ .{}, .{ .url = 0, .underline = .single }, .{ .url = 1 } });
    // two links side by side, then plain text; the next row starts plain
    for ("ab", 0..) |c, i| g.cells[i] = .init(&.{c}, 1);
    for ("cd", 2..) |c, i| g.cells[i] = .init(&.{c}, 2);
    g.cells[4] = .init("e", 0);
    g.cells[7] = .init("f", 1);
    g.cells[8] = .init("g", 0);
    try check(&t, &g, &palette, .{ .row = g.cursor_row, .col = g.cursor_col });

    // redrawn alone, a row still opens and closes its own links
    g.cells[1] = .init("B", 0);
    g.dirty.set(0);
    try check(&t, &g, &palette, .{ .row = g.cursor_row, .col = g.cursor_col });
}

/// Steps of keys for the live test. Each runs once the last has settled.
const steps = [_][]const u8{
    ":set number cursorline<CR>",
    ":call setline(1, map(range(1, 200), '\"line \" . v:val . \" foo 界 bar\"'))<CR>",
    "<C-e>",
    "<C-e><C-e>",
    "<C-y>",
    "<C-d>",
    "<C-u>",
    "G",
    "gg",
    "30j",
    ":hi CursorLine gui=reverse<CR>",
    "<C-e>",
    ":hi Error gui=undercurl,bold guisp=red<CR>:call matchadd('Error', 'foo')<CR>",
    "vjj",
    "<Esc>",
    ":vsplit<CR>",
    "<C-e><C-e>",
    "<C-w>l<C-d>",
    ":split<CR>",
    "<C-y>",
    ":only<CR>",
    ":set nonumber<CR>",
    "ohello",
    "<Esc>",
    "dd",
    // parsed at once, so the link is marked before the step settles
    ":let g:_ts_force_sync_parsing = v:true<CR>:set filetype=markdown<CR>:lua vim.treesitter.start()<CR>",
    "o[docs](https://neovim.io) and text<Esc>",
};

test "live neovim session" {
    const cols = 40;
    const rows = 12;
    var buf: [256]u8 = undefined;
    var nvim_client = try testing_nvim.spawn(&buf);
    defer nvim_client.deinit(gpa);
    try nvim_client.uiAttach(cols, rows, .{});

    var t = try testTerminal(cols, rows);
    defer t.deinit(gpa);
    var gs: Grids = .{};
    defer gs.deinit(gpa);

    var stats: Stats = .{};
    try settle(&nvim_client, &t, &gs, &stats);
    for (steps) |keys| {
        _ = try nvim_client.request("nvim_input", 1);
        try msgpack.writeStr(nvim_client.writer(), keys);
        try nvim_client.flush();
        settle(&nvim_client, &t, &gs, &stats) catch |err| {
            std.debug.print("golden: after step {s}\n", .{keys});
            return err;
        };
    }
    try testing.expect(stats.frames > steps.len);
    try testing.expect(stats.scrolls > 0);
    try testing.expect(stats.bar_cursor > 0);
    // Neovim marked the markdown link, so a frame drew it
    try testing.expect(gs.palette.urls.items.len > 0);
}

const Stats = struct { frames: usize = 0, scrolls: usize = 0, bar_cursor: usize = 0 };

/// Applies redraws until Neovim goes quiet, checking every frame.
fn settle(nvim_client: *nvim.Client, t: *vt.Terminal, gs: *Grids, stats: *Stats) !void {
    while (true) {
        var fds = [_]std.c.pollfd{.{ .fd = nvim_client.readFd(), .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&fds, 1, 150) <= 0) return;
        if (!try nvim_client.read(gpa)) return error.NvimExited;
        while (try nvim_client.next()) |msg| switch (msg) {
            .notification => |n| if (std.mem.eql(u8, n.method, "redraw")) {
                var params = n.params;
                if (try gs.applyRedraw(gpa, &params)) {
                    const g = gs.get(1) orelse continue;
                    stats.scrolls += g.pendingScrolls().len;
                    try check(t, g, &gs.palette, gs.cursor.at(g.cursor_row, g.cursor_col));
                    stats.frames += 1;
                    if (gs.cursor.mode()) |m| stats.bar_cursor += @intFromBool(m.shape == .bar);
                }
            },
            .response => |r| if (r.err != null) return error.NvimError,
            .request => |r| try nvim_client.respondError(r.id, "golden test"),
        };
    }
}

const PaneView = @import("nvim_ui").PaneView;

/// A pane for the multigrid test: what it shows and Ghostty's screen of it.
const TestPane = struct {
    view: PaneView,
    t: vt.Terminal,
    win: i64 = 0,
};

/// Neovim with windows.lua, two panes, and the daemon's part played here.
const Multi = struct {
    nvim_client: nvim.Client,
    gs: Grids = .{},
    panes: [2]TestPane,
    current: i64 = 0,
    anchor: i64 = 0,
    chan_req: u32 = 0,
    setup_req: u32 = 0,
    stats: struct { frames: usize = 0, msg_rows: usize = 0, scrolls: usize = 0, cursors: [2]usize = .{ 0, 0 }, floats: usize = 0, float_cursor: usize = 0 } = .{},

    fn deinit(m: *Multi) void {
        for (&m.panes) |*p| p.t.deinit(gpa);
        m.gs.deinit(gpa);
        m.nvim_client.deinit(gpa);
    }

    fn input(m: *Multi, keys: []const u8) !void {
        _ = try m.nvim_client.request("nvim_input", 1);
        try msgpack.writeStr(m.nvim_client.writer(), keys);
        try m.nvim_client.flush();
    }

    /// Applies messages until Neovim goes quiet, checking every frame.
    fn settle(m: *Multi) !void {
        while (true) {
            var fds = [_]std.c.pollfd{.{ .fd = m.nvim_client.readFd(), .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&fds, 1, 200) <= 0) return;
            if (!try m.nvim_client.read(gpa)) return error.NvimExited;
            while (try m.nvim_client.next()) |msg| switch (msg) {
                .notification => |n| {
                    var params = n.params;
                    if (std.mem.eql(u8, n.method, "redraw")) {
                        if (try m.gs.applyRedraw(gpa, &params)) try m.flushed();
                    } else if (try lua_notes.parseNote(n.method, &params)) |note| switch (note) {
                        .current => |w| m.current = w,
                        .reopen, .split, .fixed, .resize, .float, .entered, .title, .cmdheight => {},
                    };
                },
                .response => |r| {
                    if (r.err) |e| {
                        std.debug.print("neovim: {s}\n", .{e});
                        return error.NvimError;
                    }
                    var result = r.result;
                    if (r.id == m.chan_req) {
                        const v = m.panes[0].view;
                        m.setup_req = try nvim.windows.setup(&m.nvim_client, try lua_notes.parseChannel(&result), v.cols, v.rows - 1);
                        try m.nvim_client.flush();
                    } else if (r.id == m.setup_req) {
                        const wins = try lua_notes.parseSetup(&result);
                        m.panes[0].win = wins[0];
                        m.anchor = wins[1];
                    }
                },
                .request => |r| try m.nvim_client.respondError(r.id, "golden test"),
            };
        }
    }

    /// The daemon's part: adopt new windows into the free pane, then draw
    /// and check both panes.
    fn flushed(m: *Multi) !void {
        if (m.anchor == 0) return;
        for (m.gs.wins.values()) |w| if (w.kind == .ordinary and w.win != m.anchor and m.panes[1].win == 0) {
            const v = m.panes[1].view;
            try nvim.windows.adopt(&m.nvim_client, w.win, v.cols, v.rows - 1);
            try m.nvim_client.flush();
            m.panes[1].win = w.win;
        };
        for (&m.panes, 0..) |*p, i| try m.check(p, i);
        if (m.gs.msg_grid) |id| m.gs.get(id).?.dirty.unsetAll();
        for (m.gs.wins.keys(), m.gs.wins.values()) |id, w| if (w.kind == .float) if (m.gs.get(id)) |f| {
            f.dirty.unsetAll();
            f.scrolls_len = 0;
        };
        m.stats.frames += 1;
    }

    fn check(m: *Multi, p: *TestPane, i: usize) !void {
        const grid = if (p.win != 0) m.gs.gridOf(p.win) else null;
        const focused = p.win != 0 and p.win == m.current;
        if (grid) |id| m.stats.scrolls += m.gs.get(id).?.pendingScrolls().len;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        _ = try p.view.frame(&m.gs, grid, .{ .focused = focused }, &out.writer);
        feed(&p.t, out.written());

        const v = &p.view;
        const palette = &m.gs.palette;
        const msg_total = if (focused) m.gs.msgRows() else 0;
        const msg_n = @min(msg_total, v.rows);
        const msg_top = v.rows - msg_n;
        var grid_rows: u32 = 0;
        var placed_buf: [Grids.max_floats]Grids.Placed = undefined;
        var placed: []Grids.Placed = placed_buf[0..0];
        if (grid) |id| {
            const g = m.gs.get(id).?;
            grid_rows = @min(g.height, msg_top);
            placed = m.gs.floatsOver(id, focused, &.{}, &placed_buf);
            m.stats.floats += placed.len;
            var shown = try overlay(&m.gs, g, placed, grid_rows, v.cols);
            defer shown.deinit(gpa);
            try expectRows(&p.t, &shown, palette, 0, 0, grid_rows, v.cols);
        }
        if (msg_n > 0) {
            try expectRows(&p.t, m.gs.get(m.gs.msg_grid.?).?, palette, msg_total - msg_n, msg_top, msg_n, v.cols);
            m.stats.msg_rows += msg_n;
        } else {
            // the message line of a pane without focus stays blank
            try expectBlank(&p.t, v.rows - 1, v.cols);
        }

        // the cursor shows on its grid only, or on the messages of the focused pane
        var want: ?screen.render.Cursor = null;
        if (grid) |id| if (m.gs.cursor_grid == id) {
            const g = m.gs.get(id).?;
            if (g.cursor_row < grid_rows) want = .{ .row = g.cursor_row, .col = g.cursor_col };
        };
        for (placed) |f| if (m.gs.cursor_grid == f.grid) {
            const fg = m.gs.get(f.grid).?;
            const row = f.row + @as(i32, @intCast(fg.cursor_row));
            const col = f.col + @as(i32, @intCast(fg.cursor_col));
            if (row >= 0 and row < grid_rows and col >= 0 and col < v.cols) {
                want = .{ .row = @intCast(row), .col = @intCast(col) };
                m.stats.float_cursor += 1;
            }
        };
        if (msg_n > 0 and m.gs.cursor_grid == m.gs.msg_grid.?) {
            const mg = m.gs.get(m.gs.msg_grid.?).?;
            want = .{ .row = msg_top + mg.cursor_row - (msg_total - msg_n), .col = mg.cursor_col };
        }
        if (want != null) m.stats.cursors[i] += 1;
        try expectCursor(&p.t, if (want) |c| m.gs.cursor.at(c.row, c.col) else null);
    }
};

/// Grid `g` with `placed` floats laid over it, cell by cell, as wide as
/// the floats reach within `cols`.
fn overlay(gs: *const Grids, g: *const screen.Grid, placed: []const Grids.Placed, rows: u32, cols: u32) !screen.Grid {
    var width = g.width;
    for (placed) |f| width = @max(width, @as(u32, @intCast(std.math.clamp(f.col + @as(i32, @intCast(gs.get(f.grid).?.width)), 0, @as(i32, @intCast(cols))))));
    var out: screen.Grid = .{};
    try out.resize(gpa, width, g.height);
    for (0..g.height) |r| @memcpy(out.cells[r * width ..][0..g.width], g.row(@intCast(r)));
    for (placed) |f| {
        const fg = gs.get(f.grid).?;
        for (0..fg.height) |fr| for (0..fg.width) |fc| {
            const r = f.row + @as(i32, @intCast(fr));
            const c = f.col + @as(i32, @intCast(fc));
            if (r < 0 or r >= rows or c < 0 or c >= width) continue;
            const line = out.cells[@as(usize, @intCast(r)) * width ..][0..width];
            const x: usize = @intCast(c);
            // half a wide char under the float's edge shows as a blank
            if (fc == 0 and x > 0 and line[x].len == 0) line[x - 1] = .{ .highlight = line[x - 1].highlight };
            line[x] = fg.row(@intCast(fr))[fc];
            if (fc == 0 and line[x].len == 0) line[x] = .{ .highlight = line[x].highlight };
            if (fc + 1 == fg.width and x + 1 < width and line[x + 1].len == 0) line[x + 1] = .{ .highlight = line[x + 1].highlight };
        };
    }
    return out;
}

fn expectBlank(t: *vt.Terminal, row: u32, cols: u32) !void {
    for (0..cols) |c| {
        const pc = t.screens.active.pages.getCell(.{ .active = .{ .x = @intCast(c), .y = row } }) orelse return error.NoCell;
        const cp = pc.cell.codepoint();
        if (cp != 0 and cp != ' ') return error.NotBlank;
    }
}

const multi_steps = [_][]const u8{
    "ihello<Esc>",
    ":split<CR>",
    "othere<Esc>",
    ":echo 'one line'<CR>",
    ":echo \"a\\nb\\nc\"<CR>",
    "<CR>",
    "<C-w>w",
    ":call setline(1, map(range(1, 60), '\"row \" . v:val'))<CR>",
    "<C-d>",
    "<C-e><C-e>",
    "<C-w>w",
    ":set number<CR>",
    "G",
    ":ec",
    "<Esc>",
    // floats: over a window, over the screen, then the popup menu
    ":lua B=vim.api.nvim_create_buf(false,true) vim.api.nvim_buf_set_lines(B,0,-1,false,{'float one','x'})<CR>",
    ":lua F1=vim.api.nvim_open_win(B,false,{relative='win',row=1,col=3,width=12,height=2,border='single'})<CR>",
    ":lua F2=vim.api.nvim_open_win(B,false,{relative='editor',anchor='SE',row=6,col=28,width=9,height=1,zindex=60})<CR>",
    "<C-e>",
    "<C-y>",
    "oapple apricot<CR>ap<C-n>",
    "<C-n>",
    "<Esc>",
    ":lua vim.api.nvim_win_set_config(F1,{relative='win',row=3,col=0})<CR>",
    ":lua vim.api.nvim_set_current_win(F1)<CR>",
    "Afloat text<Esc>",
    ":lua vim.api.nvim_win_close(F1,true) vim.api.nvim_win_close(F2,true)<CR>",
};

test "live neovim with a pane per window" {
    var buf: [1024]u8 = undefined;
    var m: Multi = .{
        .nvim_client = try testing_nvim.spawn(&buf),
        .panes = .{
            .{ .view = .init(30, 8), .t = try testTerminal(30, 8) },
            .{ .view = .init(24, 6), .t = try testTerminal(24, 6) },
        },
    };
    defer m.deinit();
    try m.nvim_client.uiAttach(30, 8, .{ .ext_multigrid = true });
    m.chan_req = try nvim.windows.askChannel(&m.nvim_client);
    try m.nvim_client.flush();
    try m.settle();
    for (multi_steps) |keys| {
        try m.input(keys);
        m.settle() catch |err| {
            std.debug.print("golden: after step {s}\n", .{keys});
            return err;
        };
    }
    try testing.expect(m.panes[1].win != 0);
    try testing.expect(m.stats.frames > multi_steps.len);
    // three message rows, so the scrolled-up message was drawn
    try testing.expect(m.stats.msg_rows > 3);
    try testing.expect(m.stats.scrolls > 0);
    try testing.expect(m.stats.cursors[0] > 0 and m.stats.cursors[1] > 0);
    try testing.expect(m.stats.floats > 0);
    try testing.expect(m.stats.float_cursor > 0);
    // all closed
    var placed_buf: [Grids.max_floats]Grids.Placed = undefined;
    for (m.panes) |p| try testing.expectEqual(0, m.gs.floatsOver(m.gs.gridOf(p.win).?, true, &.{}, &placed_buf).len);
}
