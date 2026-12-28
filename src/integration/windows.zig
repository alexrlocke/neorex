//! windows.lua in a real Neovim: what it tells the daemon, and what the
//! grids show.

const std = @import("std");
const testing = std.testing;
const Grids = @import("nvim_ui").Grids;
const Grid = @import("screen").Grid;
const nvim = @import("nvim");

const msgpack = @import("msgpack");
const lua_notes = @import("lua_notes");

const Harness = @import("../testing/NvimHarness.zig");
const testing_nvim = @import("../testing/nvim.zig");

test "windows become external; the anchor stays hidden" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();

    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.lastCurrent() == x.wins[0] and x.kind(x.wins[0]) == .external;
        }
    }.f));
    const first, const anchor = h.wins;
    try testing.expectEqual(Grids.Win.Kind.ordinary, h.kind(anchor).?);

    // a split is ordinary until the daemon adopts it
    h.notes.clearRetainingCapacity();
    try h.input(":split<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            const cur = x.lastCurrent();
            return cur != 0 and x.kind(cur) == .ordinary;
        }
    }.f));
    const split = h.lastCurrent();
    try testing.expect(split != first and split != anchor);
    try testing.expectEqual(lua_notes.Note{ .split = .{ .win = split, .side_by_side = false, .before = true, .from = first } }, h.splitNote(split).?);
    try nvim.windows.adopt(&h.nvim_client, split, 20, 9);
    // the anchor never becomes external
    try nvim.windows.adopt(&h.nvim_client, anchor, 20, 9);
    try h.nvim_client.flush();
    h.want = split;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.kind(x.want) == .external;
        }
    }.f));

    // <C-w>w wraps through the anchor to the first window, <C-w>W back
    h.notes.clearRetainingCapacity();
    try h.input("<C-w>w");
    h.want = first;
    try testing.expect(try h.until(Harness.isCurrent));
    h.notes.clearRetainingCapacity();
    try h.input("<C-w>W");
    h.want = split;
    try testing.expect(try h.until(Harness.isCurrent));
    try testing.expectEqual(Grids.Win.Kind.ordinary, h.kind(anchor).?);

    // :vsplit with splitright: beside, after
    h.notes.clearRetainingCapacity();
    try h.input(":set splitright | vsplit<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            const cur = x.lastCurrent();
            return cur != 0 and x.kind(cur) == .ordinary;
        }
    }.f));
    const vsplit = h.lastCurrent();
    try testing.expectEqual(lua_notes.Note{ .split = .{ .win = vsplit, .side_by_side = true, .before = false, .from = split } }, h.splitNote(vsplit).?);
    try nvim.windows.close(&h.nvim_client, vsplit);
    try h.nvim_client.flush();
    h.gone = vsplit;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.kind(x.gone) == null;
        }
    }.f));
    // back to `split`, wherever Neovim went
    h.notes.clearRetainingCapacity();
    _ = try nvim.windows.setCurrent(&h.nvim_client, first);
    _ = try nvim.windows.setCurrent(&h.nvim_client, split);
    try h.nvim_client.flush();
    h.want = split;
    try testing.expect(try h.until(Harness.isCurrent));

    // its pane went away
    h.notes.clearRetainingCapacity();
    try nvim.windows.close(&h.nvim_client, split);
    try h.nvim_client.flush();
    h.want = first;
    h.gone = split;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.isCurrent() and x.kind(x.gone) == null;
        }
    }.f));

    // :close on the last window reopens it
    h.notes.clearRetainingCapacity();
    try h.input(":close<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            const cur = x.lastCurrent();
            return cur != 0 and cur != x.want and x.kind(cur) == .external and x.kind(x.want) == null;
        }
    }.f));
    try testing.expectEqual(lua_notes.Note{ .reopen = first }, h.notes.items[0]);

    // :q on the last window quits
    try h.input(":q<CR>");
    try testing.expect(!try h.until(struct {
        fn f(_: *Harness) bool {
            return false;
        }
    }.f));
}

/// Grid row `r` of window `win` starts with `want`.
fn rowStarts(h: *const Harness, win: i64, r: u32, want: []const u8) bool {
    const g = h.grids.get(h.grids.gridOf(win) orelse return false) orelse return false;
    if (r >= g.height) return false;
    var buf: [256]u8 = undefined;
    return std.mem.startsWith(u8, Grid.rowText(g, r, &buf), want);
}

fn gridHeight(h: *const Harness, win: i64) u32 {
    const g = h.grids.get(h.grids.gridOf(win) orelse return 0) orelse return 0;
    return g.height;
}

fn gridWidth(h: *const Harness, win: i64) u32 {
    const g = h.grids.get(h.grids.gridOf(win) orelse return 0) orelse return 0;
    return g.width;
}

/// Runs Lua `code` in Neovim, then waits until a note sent `ms` later arrives:
/// by then anything the Lua scheduled has run and been drawn.
fn luaThenSettle(h: *Harness, comptime code: []const u8, comptime ms: []const u8) !void {
    try h.input(":lua " ++ code ++ "<CR>");
    // 'cmdheight' notes are the harness's to read; 99 marks this one
    try h.input(":lua vim.defer_fn(function() vim.rpcnotify(0, 'neorex_cmdheight', 99) end, " ++ ms ++ ")<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return lastCmdheight(x) == 99;
        }
    }.f));
    h.notes.clearRetainingCapacity();
}

test "a window Neovim resizes itself snaps back to its pane's size" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.kind(x.wins[0]) == .external;
        }
    }.f));
    const win = h.wins[0];
    const cols = gridWidth(&h, win);
    const rows = gridHeight(&h, win);
    try testing.expect(cols > 20 and rows > 3);

    // as a plugin widening or shrinking its window would
    try luaThenSettle(&h, "vim.api.nvim_win_set_width(0, 20)", "200");
    try testing.expectEqual(cols, gridWidth(&h, win));
    try luaThenSettle(&h, "vim.api.nvim_win_set_height(0, 3)", "200");
    try testing.expectEqual(rows, gridHeight(&h, win));
    // as :vertical resize does
    try luaThenSettle(&h, "vim.cmd('vertical resize 30')", "200");
    try testing.expectEqual(cols, gridWidth(&h, win));
}

fn resizeOf(h: *const Harness, win: i64) ?lua_notes.Resize {
    for (h.notes.items) |n| if (n == .resize and n.resize.win == win) return n.resize;
    return null;
}

test "a window Neovim resizes asks for its pane to be resized" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.kind(x.wins[0]) == .external;
        }
    }.f));
    const win = h.wins[0];
    const cols: i32 = @intCast(gridWidth(&h, win));
    const rows: i32 = @intCast(gridHeight(&h, win));

    // narrower, as :vertical resize does: the pane is asked to shrink by the
    // difference, and the window snaps back meanwhile
    h.notes.clearRetainingCapacity();
    try h.input(":vertical resize 30<CR>");
    h.want = win;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return resizeOf(x, x.want) != null;
        }
    }.f));
    try testing.expectEqual(lua_notes.Resize{ .win = win, .cols = 30 - cols, .rows = 0 }, resizeOf(&h, win).?);
    try testing.expectEqual(@as(u32, @intCast(cols)), gridWidth(&h, win));

    // shorter, as a plugin setting its height would
    h.notes.clearRetainingCapacity();
    try h.input(":lua vim.api.nvim_win_set_height(0, 3)<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return resizeOf(x, x.want) != null;
        }
    }.f));
    // the grid has the statusline too; the text had a row less
    try testing.expectEqual(lua_notes.Resize{ .win = win, .cols = 0, .rows = 3 - (rows - 1) }, resizeOf(&h, win).?);

    // our own resize, and <C-w>_ / <C-w>| (Rex zooms instead), ask for nothing
    try luaThenSettle(&h, "", "200");
    try h.input(":lua neorex.size(vim.api.nvim_get_current_win(), 20, 5)<CR>");
    try h.input("<C-w>_<C-w>|");
    try h.input(":lua vim.defer_fn(function() vim.rpcnotify(0, 'neorex_cmdheight', 99) end, 200)<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return lastCmdheight(x) == 99;
        }
    }.f));
    try testing.expectEqual(@as(?lua_notes.Resize, null), resizeOf(&h, win));
    try testing.expectEqual(@as(u32, 20), gridWidth(&h, win));
}

fn fixedOf(h: *const Harness, win: i64) ?u32 {
    for (h.notes.items) |n| if (n == .fixed and n.fixed.win == win) return n.fixed.cells;
    return null;
}

fn newOrdinary(x: *Harness) bool {
    const cur = x.lastCurrent();
    return cur != 0 and x.kind(cur) == .ordinary;
}

fn wantExternal(x: *Harness) bool {
    return x.kind(x.want) == .external;
}

/// Opens a window with `cmd`, adopts it, and returns it and what it
/// reported as its fixed size. The note comes before the redraw that shows it
/// external, so once it's external there's none to wait for.
fn openAdopted(h: *Harness, cmd: []const u8) !struct { i64, ?u32 } {
    h.notes.clearRetainingCapacity();
    try h.input(cmd);
    try testing.expect(try h.until(newOrdinary));
    const win = h.lastCurrent();
    try nvim.windows.adopt(&h.nvim_client, win, 20, 9);
    try h.nvim_client.flush();
    h.want = win;
    try testing.expect(try h.until(wantExternal));
    return .{ win, fixedOf(h, win) };
}

fn closeAndWait(h: *Harness, win: i64) !void {
    try nvim.windows.close(&h.nvim_client, win);
    try h.nvim_client.flush();
    h.gone = win;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.kind(x.gone) == null;
        }
    }.f));
}

test "fixed-size windows report their size" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.kind(x.wins[0]) == .external;
        }
    }.f));

    // a plain :vsplit isn't fixed
    const plain = try openAdopted(&h, ":vsplit<CR>");
    try testing.expectEqual(@as(?u32, null), plain[1]);
    try closeAndWait(&h, plain[0]);

    // nor is a sized split that isn't fixed
    const sized = try openAdopted(&h, ":vertical 10split<CR>");
    try testing.expectEqual(@as(?u32, null), sized[1]);
    try closeAndWait(&h, sized[0]);

    // like nvim-tree: at the left, 10 columns, fixed
    const tree = try openAdopted(&h, ":topleft vsplit | vertical resize 10 | setlocal winfixwidth<CR>");
    try testing.expectEqual(@as(?u32, 10), tree[1]);
    try testing.expect(h.splitNote(tree[0]).?.split.before);
    try closeAndWait(&h, tree[0]);

    // like the quickfix list: below, 3 rows and Neovim's default statusline
    const panel = try openAdopted(&h, ":botright 3split | setlocal winfixheight<CR>");
    try testing.expectEqual(@as(?u32, 4), panel[1]);
    try testing.expect(!h.splitNote(panel[0]).?.split.side_by_side);
}

fn titleIs(h: *const Harness, win: i64, want: []const u8) bool {
    return if (h.titles.get(win)) |t| std.mem.eql(u8, t, want) else false;
}

test "each window's title is its file name" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();

    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and titleIs(x, x.wins[0], "[No Name]");
        }
    }.f));
    const first, const anchor = h.wins;
    // a new buffer in the same window
    try h.input(":edit /tmp/neorex-dir/some file.txt<CR>");
    h.want = first;
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return titleIs(x, x.want, "some file.txt");
        }
    }.f));
    // a split onto another file: its own title, the first keeps its own
    h.notes.clearRetainingCapacity();
    try h.input(":split other.zig<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            const cur = x.lastCurrent();
            return cur != 0 and cur != x.want and titleIs(x, cur, "other.zig");
        }
    }.f));
    try testing.expect(titleIs(&h, first, "some file.txt"));
    // a directory goes by its own name
    try h.input(":file /tmp/neorex-dir/<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return titleIs(x, x.lastCurrent(), "neorex-dir");
        }
    }.f));
    try testing.expect(titleIs(&h, first, "some file.txt"));
    // the anchor is never named
    try testing.expect(h.titles.get(anchor) == null);
}

test "each window shows a statusline inside its pane" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();

    // setup sizes the first window to 40 x 9: 8 rows of text and the statusline
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and gridHeight(x, x.wins[0]) == 9 and rowStarts(x, x.wins[0], 8, "[No Name]");
        }
    }.f));

    // :set statusline reaches the window
    try h.input(":set statusline=GLOBAL<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 8, "GLOBAL");
        }
    }.f));

    // a buffer new to the window starts with an empty local statusline:
    // it's given back
    try h.input(":set statusline=GLOBAL\\ %f<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 8, "GLOBAL ");
        }
    }.f));
    try h.input(":edit one | edit two | put! =&l:statusline<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 0, "GLOBAL %f") and rowStarts(x, x.wins[0], 8, "GLOBAL two");
        }
    }.f));

    // no statusline: the text gets the row back
    try h.input(":set laststatus=0<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return gridHeight(x, x.wins[0]) == 9 and rowStarts(x, x.wins[0], 8, "~");
        }
    }.f));

    // the user's own statusline for a window stays
    try h.input(":set laststatus=2 | setlocal statusline=MINE | lua vim.go.statusline = 'OTHER'<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return gridHeight(x, x.wins[0]) == 9 and rowStarts(x, x.wins[0], 8, "MINE");
        }
    }.f));

    // laststatus=3 would draw no statusline in any pane: it becomes 2
    try h.input(":setlocal statusline= | set laststatus=0<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return gridHeight(x, x.wins[0]) == 9 and rowStarts(x, x.wins[0], 8, "~");
        }
    }.f));
    try h.input(":set laststatus=3<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return gridHeight(x, x.wins[0]) == 9 and rowStarts(x, x.wins[0], 8, "OTHER");
        }
    }.f));
    try h.input(":put! =&laststatus<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 0, "2 ");
        }
    }.f));
}

test "to Lua, a window a pane shows isn't a popup" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and gridHeight(x, x.wins[0]) == 9;
        }
    }.f));

    // the external window, by no argument, window ID and window number; a
    // float stays a popup
    try h.input(":lua local f = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, " ++
        "{ relative = 'editor', row = 0, col = 0, width = 5, height = 1 }) " ++
        "local t = vim.fn.win_gettype " ++
        "vim.api.nvim_buf_set_lines(0, 0, 0, false, { '[' .. t() .. '|' .. t(vim.api.nvim_get_current_win()) .. " ++
        "'|' .. t(vim.fn.winnr()) .. '|' .. t(f) .. ']' })<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 0, "[|||popup]");
        }
    }.f));
}

fn lastCmdheight(h: *const Harness) ?u32 {
    var i = h.notes.items.len;
    while (i > 0) {
        i -= 1;
        if (h.notes.items[i] == .cmdheight) return h.notes.items[i].cmdheight;
    }
    return null;
}

test "'cmdheight' is reported at setup and when it changes" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();

    // the default, sent during setup
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and lastCmdheight(x) == 1;
        }
    }.f));

    try h.input(":set cmdheight=0<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return lastCmdheight(x) == 0;
        }
    }.f));

    try h.input(":set cmdheight=2<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return lastCmdheight(x) == 2;
        }
    }.f));
}

/// A Neovim run with `extra` args, its Lua set up.
fn optionsHarness(buf: []u8, comptime extra: []const []const u8) !Harness {
    return uiHarness(buf, extra, .{ .ext_multigrid = true });
}

/// A Neovim run with `extra` args, attached with `ui`, its Lua set up.
fn uiHarness(buf: []u8, comptime extra: []const []const u8, ui: nvim.Client.UiOptions) !Harness {
    var h: Harness = .{ .nvim_client = nvim.Client.spawn(testing.io, &[_][]const u8{ "nvim", "--clean", "--embed", "-n" } ++ extra, buf) catch |err| switch (err) {
        error.FileNotFound => return testing_nvim.notInstalled(),
        else => return err,
    } };
    errdefer h.deinit();
    try h.nvim_client.uiAttach(60, 10, ui);
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    // a test may end on the first options sent. Closing Neovim's stdin while
    // the Lua still has notes to send leaves it at a "more" prompt over
    // their errors, so wait for the first window
    _ = try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.lastCurrent() == x.wins[0];
        }
    }.f);
    return h;
}

test "options: set before startup, then changed while running" {
    var buf: [1024]u8 = undefined;
    var h = try optionsHarness(&buf, &.{ "--cmd", "lua vim.g.neorex_config = { cmdline = 'rex', ui = { select = 'rex' } }" });
    defer h.deinit();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.options.cmdline == .rex;
        }
    }.f));
    try testing.expectEqual(nvim.Options{ .cmdline = .rex, .ui = .{ .select = .rex } }, h.options);
    try testing.expectEqualStrings("", h.problems);

    // configure replaces the whole table
    try h.input(":lua neorex.configure({ palette = true })<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.options.palette;
        }
    }.f));
    try testing.expectEqual(nvim.Options{ .palette = true }, h.options);

    try h.input(":lua neorex.configure(nil)<CR>");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return !x.options.palette;
        }
    }.f));
    try testing.expectEqual(nvim.Options.default, h.options);
    try testing.expectEqualStrings("", h.problems);
}

test "options: set by init, after windows.lua may have run" {
    var buf: [1024]u8 = undefined;
    // -c runs just before VimEnter
    var h = try optionsHarness(&buf, &.{ "-c", "lua vim.g.neorex_config = { confirm = 'rex' }" });
    defer h.deinit();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.options.confirm == .rex;
        }
    }.f));
    try testing.expectEqual(nvim.Options{ .confirm = .rex }, h.options);
}

test "options: what's wrong reaches the daemon" {
    var buf: [1024]u8 = undefined;
    var h = try optionsHarness(&buf, &.{ "--cmd", "lua vim.g.neorex_config = { cmdline = 'tui', palette = true }" });
    defer h.deinit();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.options.palette;
        }
    }.f));
    try testing.expectEqualStrings("neorex_config.cmdline: expected \"neovim\" or \"rex\", got \"tui\"\n", h.problems);
}

fn reopened(x: *Harness) bool {
    const cur = x.lastCurrent();
    return cur != 0 and cur != x.want and x.kind(cur) == .external and x.kind(x.want) == null;
}

test "'winborder' leaves panes borderless" {
    var buf: [1024]u8 = undefined;
    var h: Harness = .{ .nvim_client = try testing_nvim.spawn(&buf) };
    defer h.deinit();
    try h.nvim_client.uiAttach(40, 10, .{ .ext_multigrid = true });
    h.chan_id = try nvim.windows.askChannel(&h.nvim_client);
    try h.nvim_client.flush();
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return x.wins[0] != 0 and x.kind(x.wins[0]) == .external;
        }
    }.f));
    const first = h.wins[0];
    try luaThenSettle(&h, "vim.o.winborder = 'rounded'", "50");

    // an adopted split fills its pane exactly: a border would add a cell on
    // each side and push the statusline out of the pane
    const split = try openAdopted(&h, ":split<CR>");
    try testing.expectEqual(@as(u32, 20), gridWidth(&h, split[0]));
    try testing.expectEqual(@as(u32, 9), gridHeight(&h, split[0]));
    try closeAndWait(&h, split[0]);

    // the window reopened after :close on the last one has no border either
    const cols = gridWidth(&h, first);
    h.notes.clearRetainingCapacity();
    h.want = first;
    try h.input(":close<CR>");
    try testing.expect(try h.until(reopened));
    try testing.expectEqual(cols, gridWidth(&h, h.lastCurrent()));
}

fn sentToTerminal(x: *Harness, comptime want: []const u8) bool {
    return std.mem.indexOf(u8, x.terminal_out.items, want) != null;
}

test "clipboard: with no tool, a copy goes to the terminal as OSC 52" {
    // Neovim always uses pbcopy on macOS, without looking for it
    if (@import("builtin").os.tag == .macos) return error.SkipZigTest;
    var buf: [1024]u8 = undefined;
    // a PATH with nothing on it: no wl-copy or xclip to find
    var h = try uiHarness(&buf, &.{ "--cmd", "let $PATH = '/nonexistent'" }, .{ .ext_multigrid = true, .stdout_tty = true });
    defer h.deinit();
    try h.input("ihello<Esc>\"+yy");
    // "hello\n" in base64: yy copies the line
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return sentToTerminal(x, "\x1b]52;c;aGVsbG8K\x1b\\");
        }
    }.f));
    // pasting gives back the copy, without asking the terminal
    h.terminal_out.clearRetainingCapacity();
    try h.input("\"+p");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return rowStarts(x, x.wins[0], 1, "hello");
        }
    }.f));
    try testing.expect(!sentToTerminal(&h, "\x1b]52;c;?"));
}

test "clipboard: the user's g:clipboard wins" {
    var buf: [1024]u8 = undefined;
    var h = try uiHarness(&buf, &.{ "--cmd", "let $PATH = '/nonexistent' | let g:clipboard = 'osc52'" }, .{ .ext_multigrid = true, .stdout_tty = true });
    defer h.deinit();
    // Neovim's own OSC 52 provider asks the terminal for the clipboard,
    // where neorex's gives back its last copy
    try h.input("\"+p");
    try testing.expect(try h.until(struct {
        fn f(x: *Harness) bool {
            return sentToTerminal(x, "\x1b]52;c;?");
        }
    }.f));
}

test "panes: a plugin is told each time the list changes" {
    var buf: [1024]u8 = undefined;
    // This plugin loads before windows.lua runs. On each event it reports
    // 100 times the number of events so far, plus the window listed for
    // 'blockb', if any. It borrows the 'cmdheight' note to do so.
    var h = try optionsHarness(&buf, &.{
        "--cmd",
        \\lua local events = 0
        \\vim.api.nvim_create_autocmd('User', { pattern = 'NeorexPanesChanged', callback = function()
        \\  events = events + 1
        \\  local win = 0
        \\  for _, p in ipairs(vim.g.neorex_panes) do if p.block == 'blockb' then win = p.win end end
        \\  vim.rpcnotify(0, 'neorex_cmdheight', events * 100 + win)
        \\end })
    });
    defer h.deinit();
    const Link = struct { block: [6]u8, win: i64 };
    const steps = [_]struct { name: []const u8, links: []const Link, want: i64 }{
        .{ .name = "one pane", .links = &.{.{ .block = "blocka".*, .win = 5 }}, .want = 100 },
        .{ .name = "a second pane", .links = &.{ .{ .block = "blocka".*, .win = 5 }, .{ .block = "blockb".*, .win = 7 } }, .want = 207 },
        .{ .name = "no panes left", .links = &.{}, .want = 300 },
    };
    for (steps) |s| {
        errdefer std.debug.print("step: {s}\n", .{s.name});
        h.want = s.want;
        try nvim.windows.publishPanes(&h.nvim_client, s.links);
        try h.nvim_client.flush();
        try testing.expect(try h.until(struct {
            fn f(x: *Harness) bool {
                return lastCmdheight(x) orelse 0 == x.want;
            }
        }.f));
    }
}
