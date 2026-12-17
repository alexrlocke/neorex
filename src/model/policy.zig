//! The daemon's decisions about what to do next, made from the model alone.
//!
//! Each function here reads the panes and what Neovim last drew, updates
//! the model, and returns what should happen. It never does it. Daemon
//! (src/daemon/Daemon.zig) carries it out by talking to Neovim, Rex and the
//! panes' terminals. Keeping the deciding apart from the doing means the
//! decisions are tested here with no Neovim or Rex running.
//!
//! When one subject grows big enough, it moves to its own file in this
//! module, as sizes did to sizing.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Pane = @import("Pane.zig");
const Panes = @import("Panes.zig");
const WindowChanges = @import("WindowChanges.zig");
const Editor = @import("Editor.zig");
const nvim_ui = @import("nvim_ui");

/// What matching panes to Neovim's windows calls for, after a flush.
pub const Reconcile = struct {
    /// Windows gone from Neovim that had panes: forget their titles.
    gone: std.ArrayList(i64) = .empty,
    /// Panes whose windows closed, highest index first, so each can be
    /// removed in turn: close their Rex blocks and hang them up.
    closed: std.ArrayList(usize) = .empty,
    /// No pane is left: the daemon ends. Nothing below is set.
    stop: bool = false,
    /// Ordinary windows to make external, each asked once.
    adopt: std.ArrayList(i64) = .empty,
    /// External windows with no pane: ask Rex for one each.
    new_pane: std.ArrayList(i64) = .empty,

    pub fn deinit(self: *Reconcile, gpa: Allocator) void {
        self.gone.deinit(gpa);
        self.closed.deinit(gpa);
        self.adopt.deinit(gpa);
        self.new_pane.deinit(gpa);
        self.* = undefined;
    }
};

/// Matches panes to windows: panes whose windows closed hang up, unless the
/// window is reopening, when the pane waits for its replacement; ordinary
/// windows are made external, and external ones get a pane. Marks closed
/// panes `.window_closed` and gives a waiting pane its window.
pub fn reconcile(gpa: Allocator, panes: *Panes, grids: *const nvim_ui.Grids, changes: *WindowChanges) !Reconcile {
    var out: Reconcile = .{};
    errdefer out.deinit(gpa);

    var i = panes.list.items.len;
    while (i > 0) {
        i -= 1;
        const p = &panes.list.items[i];
        const win = p.neovim_window_handle orelse continue;
        if (grids.gridOf(win) != null) continue;
        try out.gone.append(gpa, win);
        if (changes.takeReopening(win)) {
            p.neovim_window_handle = null;
            continue;
        }
        p.closing = .window_closed;
        try out.closed.append(gpa, i);
    }
    if (out.closed.items.len == panes.list.items.len) {
        out.stop = true;
        return out;
    }
    changes.forgetGone(grids);

    for (grids.wins.values()) |w| switch (w.kind) {
        .ordinary => if (try changes.shouldAdopt(gpa, w.win)) try out.adopt.append(gpa, w.win),
        .external => {
            changes.becameExternal(w.win);
            if (panes.byWin(w.win) != null or changes.isClosing(w.win)) continue;
            if (waitingPane(panes)) |p| {
                p.neovim_window_handle = w.win;
            } else try out.new_pane.append(gpa, w.win);
        },
        .float, .hidden => {},
    };
    return out;
}

/// A pane kept for a reopened window. Closed panes keep their windows, so
/// they never count.
fn waitingPane(panes: *const Panes) ?*Pane {
    for (panes.list.items) |*p| if (p.layer == null and p.neovim_window_handle == null and p.connected()) return p;
    return null;
}

/// The float the cursor is in, if it's focusable and nobody said it was
/// entered. A plugin that opens its window with autocommands off, as
/// fzf-lua opens its picker, fires no WinEnter, so windows.lua never says;
/// but Neovim draws the cursor in the current window regardless, so it
/// counts as entered. Floats that only show the cursor, as noice's command
/// line does, aren't focusable, and the popup menu (window -1) never holds it.
pub fn enteredWithoutWinEnter(grids: *const nvim_ui.Grids, entered: []const i64) ?i64 {
    const w = grids.winOn(grids.cursor_grid) orelse return null;
    if (w.kind != .float or !w.float.focusable or w.win < 0) return null;
    if (std.mem.indexOfScalar(i64, entered, w.win) != null) return null;
    return w.win;
}

/// What to tell Neovim about focus.
pub const Focus = union(enum) {
    /// Nothing new, or no pane has said.
    none,
    /// Every pane lost focus: wait a moment before saying, as focus moving
    /// between panes arrives as an out, then an in.
    wait,
    /// Whether some pane has focus.
    tell: bool,
};

/// Whether some pane's terminal has focus, against `told`, what Neovim was
/// last told; `waited` once the wait for a loss is over.
pub fn focus(panes: *const Panes, told: bool, waited: bool) Focus {
    var known = false;
    var any = false;
    for (panes.list.items) |p| if (p.terminal_focused) |f| {
        known = true;
        any = any or f;
    };
    if (!known or any == told) return .none;
    if (!any and !waited) return .wait;
    return .{ .tell = any };
}

/// What the user focusing one of our panes in Rex calls for in Neovim.
pub const RexFocus = union(enum) {
    /// A floating pane: make this float current, the one in it that takes
    /// focus.
    float: i64,
    /// A tiled pane: make its window current.
    pane: *Pane,
};

/// The user focused Rex block `block`: the Neovim window to make current,
/// or null if the block isn't ours or its window is current already.
pub fn rexFocus(panes: *const Panes, grids: *const nvim_ui.Grids, editor: *const Editor, block: []const u8) ?RexFocus {
    const p = panes.byBlock(block) orelse return null;
    if (p.layer) |*l| {
        // clicked into a floating pane: into one of its floats, if not there
        if (editor.current_float != 0 and panes.byFloat(grids, editor.current_float) == p) return null;
        return .{ .float = nvim_ui.FloatGroups.focusableWin(grids, &l.group) orelse return null };
    }
    const win = p.neovim_window_handle orelse return null;
    // back from a float to the window under it counts as a move
    if (win == editor.current_win and editor.current_float == 0) return null;
    return .{ .pane = p };
}

const testing = std.testing;

/// A pane in a test: its window (0 for none), whether its terminal is
/// connected, and its terminal's focus.
const TestPane = struct {
    win: i64 = 0,
    connected: bool = true,
    focused: ?bool = null,
};

/// Builds the panes for a test, one for each spec, with ids counting up
/// from 0. Free them with `Panes.deinit`.
fn testPanes(specs: []const TestPane) !Panes {
    var panes: Panes = .{};
    errdefer panes.deinit(testing.allocator);
    for (specs, 0..) |spec, i| _ = try panes.add(testing.allocator, .{
        .id = @intCast(i),
        .neovim_window_handle = if (spec.win != 0) spec.win else null,
        .terminal_size = if (spec.connected) .{ 80, 24 } else null,
        .terminal_focused = spec.focused,
    });
    return panes;
}

/// Neovim's windows as a flush left them, one grid each.
fn testGrids(wins: []const nvim_ui.Grids.Win) !nvim_ui.Grids {
    var grids: nvim_ui.Grids = .{};
    errdefer grids.deinit(testing.allocator);
    for (wins, 2..) |w, grid| try grids.wins.put(testing.allocator, @intCast(grid), w);
    return grids;
}

fn ext(win: i64) nvim_ui.Grids.Win {
    return .{ .win = win, .kind = .external };
}

test reconcile {
    const cases = [_]struct {
        name: []const u8,
        panes: []const TestPane,
        wins: []const nvim_ui.Grids.Win,
        reopening: []const i64 = &.{},
        closing: []const i64 = &.{},
        want_gone: []const i64 = &.{},
        want_closed: []const usize = &.{},
        want_stop: bool = false,
        want_adopt: []const i64 = &.{},
        want_new_pane: []const i64 = &.{},
        /// Each pane's window afterwards; null to skip the check.
        want_wins: ?[]const ?i64 = null,
    }{
        .{
            .name = "every window has its pane: nothing to do",
            .panes = &.{ .{ .win = 1000 }, .{ .win = 1001 } },
            .wins = &.{ ext(1000), ext(1001) },
        },
        .{
            .name = "a pane whose window closed hangs up",
            .panes = &.{ .{ .win = 1000 }, .{ .win = 1001 } },
            .wins = &.{ext(1000)},
            .want_gone = &.{1001},
            .want_closed = &.{1},
        },
        .{
            .name = "closed panes come highest first, to remove in turn",
            .panes = &.{ .{ .win = 1000 }, .{ .win = 1001 }, .{ .win = 1002 }, .{ .win = 1003 } },
            .wins = &.{ext(1002)},
            .want_gone = &.{ 1003, 1001, 1000 },
            .want_closed = &.{ 3, 1, 0 },
        },
        .{
            .name = "the last window closing ends the daemon",
            .panes = &.{ .{ .win = 1000 }, .{ .win = 1001 } },
            .wins = &.{.{ .win = 1004, .kind = .ordinary }},
            .want_gone = &.{ 1001, 1000 },
            .want_closed = &.{ 1, 0 },
            .want_stop = true,
        },
        .{
            .name = "a reopening window's pane waits, and takes its replacement",
            .panes = &.{ .{ .win = 1000 }, .{ .win = 1001 } },
            .wins = &.{ ext(1000), ext(1002) },
            .reopening = &.{1001},
            .want_gone = &.{1001},
            .want_wins = &.{ 1000, 1002 },
        },
        .{
            .name = "a waiting pane with no terminal yet takes nothing",
            .panes = &.{ .{ .win = 1000 }, .{ .connected = false } },
            .wins = &.{ ext(1000), ext(1002) },
            .want_new_pane = &.{1002},
            .want_wins = &.{ 1000, null },
        },
        .{
            .name = "one waiting pane: the first new window takes it, the next gets a new pane",
            .panes = &.{ .{ .win = 1000 }, .{} },
            .wins = &.{ ext(1000), ext(1002), ext(1003) },
            .want_new_pane = &.{1003},
            .want_wins = &.{ 1000, 1002 },
        },
        .{
            .name = "new ordinary windows are made external; new external ones get panes",
            .panes = &.{.{ .win = 1000 }},
            .wins = &.{ ext(1000), .{ .win = 1002, .kind = .ordinary }, ext(1003) },
            .want_adopt = &.{1002},
            .want_new_pane = &.{1003},
        },
        .{
            .name = "a window we're closing gets no pane",
            .panes = &.{.{ .win = 1000 }},
            .wins = &.{ ext(1000), ext(1002) },
            .closing = &.{1002},
        },
        .{
            .name = "floats and windows on other tabs get nothing",
            .panes = &.{.{ .win = 1000 }},
            .wins = &.{ ext(1000), .{ .win = 1002, .kind = .float }, .{ .win = 1003, .kind = .hidden } },
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const gpa = testing.allocator;
        var panes = try testPanes(c.panes);
        defer panes.deinit(gpa);
        var grids = try testGrids(c.wins);
        defer grids.deinit(gpa);
        var changes: WindowChanges = .{};
        defer changes.deinit(gpa);
        for (c.reopening) |w| try changes.markReopening(gpa, w);
        for (c.closing) |w| try changes.markClosing(gpa, w);

        var r = try reconcile(gpa, &panes, &grids, &changes);
        defer r.deinit(gpa);

        try testing.expectEqualSlices(i64, c.want_gone, r.gone.items);
        try testing.expectEqualSlices(usize, c.want_closed, r.closed.items);
        try testing.expectEqual(c.want_stop, r.stop);
        try testing.expectEqualSlices(i64, c.want_adopt, r.adopt.items);
        try testing.expectEqualSlices(i64, c.want_new_pane, r.new_pane.items);
        for (c.want_closed) |i| try testing.expectEqual(Pane.Close.window_closed, panes.list.items[i].closing.?);
        if (c.want_wins) |want| for (want, 0..) |w, i| try testing.expectEqual(w, panes.list.items[i].neovim_window_handle);
    }
}

test "reconcile: an ordinary window is asked to become external once" {
    const gpa = testing.allocator;
    var panes = try testPanes(&.{.{ .win = 1000 }});
    defer panes.deinit(gpa);
    var grids = try testGrids(&.{ ext(1000), .{ .win = 1002, .kind = .ordinary } });
    defer grids.deinit(gpa);
    var changes: WindowChanges = .{};
    defer changes.deinit(gpa);

    var first = try reconcile(gpa, &panes, &grids, &changes);
    defer first.deinit(gpa);
    try testing.expectEqualSlices(i64, &.{1002}, first.adopt.items);

    // the next flush, before Neovim has done it
    var again = try reconcile(gpa, &panes, &grids, &changes);
    defer again.deinit(gpa);
    try testing.expectEqualSlices(i64, &.{}, again.adopt.items);
}

test focus {
    const cases = [_]struct {
        name: []const u8,
        focused: []const ?bool,
        told: bool,
        waited: bool = false,
        want: Focus,
    }{
        .{ .name = "no pane has said", .focused = &.{ null, null }, .told = true, .want = .none },
        .{ .name = "as Neovim was told", .focused = &.{ true, false }, .told = true, .want = .none },
        .{ .name = "a pane gained focus", .focused = &.{ false, true }, .told = false, .want = .{ .tell = true } },
        .{ .name = "every pane lost it: wait", .focused = &.{ false, null }, .told = true, .want = .wait },
        .{ .name = "every pane lost it, and the wait is over", .focused = &.{ false, false }, .told = true, .waited = true, .want = .{ .tell = false } },
        .{ .name = "another pane gained it during the wait", .focused = &.{ false, true }, .told = true, .waited = true, .want = .none },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var specs: [8]TestPane = undefined;
        for (c.focused, 0..) |f, i| specs[i] = .{ .win = 1000 + @as(i64, @intCast(i)), .focused = f };
        var panes = try testPanes(specs[0..c.focused.len]);
        defer panes.deinit(testing.allocator);
        try testing.expectEqual(c.want, focus(&panes, c.told, c.waited));
    }
}

test enteredWithoutWinEnter {
    const float: nvim_ui.Grids.Win = .{ .win = 1003, .kind = .float };
    const cases = [_]struct {
        name: []const u8,
        /// The window the cursor's grid shows; null for grid 1.
        cursor: ?nvim_ui.Grids.Win,
        entered: []const i64 = &.{},
        want: ?i64,
    }{
        .{ .name = "in a float opened with autocommands off", .cursor = float, .want = 1003 },
        .{ .name = "in a float WinEnter told us of", .cursor = float, .entered = &.{ 1001, 1003 }, .want = null },
        .{ .name = "in a float that can't take focus, as noice's command line", .cursor = .{ .win = 1003, .kind = .float, .float = .{ .focusable = false } }, .want = null },
        .{ .name = "in the popup menu", .cursor = .{ .win = -1, .kind = .float }, .want = null },
        .{ .name = "in a window with a pane", .cursor = ext(1000), .want = null },
        .{ .name = "on grid 1, as on the command line", .cursor = null, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var grids = try testGrids(if (c.cursor) |w| &.{ ext(1000), w } else &.{ext(1000)});
        defer grids.deinit(testing.allocator);
        grids.cursor_grid = if (c.cursor != null) 3 else 1;
        try testing.expectEqual(c.want, enteredWithoutWinEnter(&grids, c.entered));
    }
}

test "rexFocus: a tiled pane" {
    const block = "block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1";
    const cases = [_]struct {
        name: []const u8,
        /// The block focused. Window 1001's pane is in `block`.
        block: []const u8 = block,
        editor: Editor,
        /// The window whose pane to make current, or null for nothing.
        want: ?i64,
    }{
        .{ .name = "another window is current: make this one current", .editor = .{ .current_win = 1000 }, .want = 1001 },
        .{ .name = "its window is current already", .editor = .{ .current_win = 1001 }, .want = null },
        .{ .name = "back from a float over its window counts as a move", .editor = .{ .current_win = 1001, .current_float = 1005 }, .want = 1001 },
        .{ .name = "not one of our blocks", .block = "block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e2", .editor = .{ .current_win = 1000 }, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var panes = try testPanes(&.{ .{ .win = 1000 }, .{ .win = 1001 } });
        defer panes.deinit(testing.allocator);
        panes.list.items[1].rex_block = block.*;
        const grids: nvim_ui.Grids = .{};
        const got = rexFocus(&panes, &grids, &c.editor, c.block);
        try testing.expectEqual(c.want, if (got) |g| g.pane.neovim_window_handle.? else null);
    }
}

test "rexFocus: a floating pane" {
    const block = "block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1";
    const cases = [_]struct {
        name: []const u8,
        editor: Editor,
        /// The float to make current, or null for nothing.
        want: ?i64,
    }{
        .{ .name = "from outside: into its float that takes focus", .editor = .{ .current_win = 1000 }, .want = 1004 },
        .{ .name = "already in its box", .editor = .{ .current_win = 1000, .current_float = 1002 }, .want = null },
        .{ .name = "already in its input", .editor = .{ .current_win = 1000, .current_float = 1004 }, .want = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const gpa = testing.allocator;
        // a picker: an unfocusable box, and its input on it
        var grids: nvim_ui.Grids = .{};
        defer grids.deinit(gpa);
        for ([_]struct { u32, i64, nvim_ui.Grids.Float }{
            .{ 3, 1002, .{ .focusable = false, .editor_pos = .{ 4, 10 } } },
            .{ 4, 1004, .{ .anchor_grid = 3, .row = 1, .col = 1 } },
        }) |f| {
            try grids.grids.put(gpa, f[0], .{});
            try grids.grids.getPtr(f[0]).?.resize(gpa, 20, 5);
            try grids.wins.put(gpa, f[0], .{ .win = f[1], .kind = .float, .float = f[2] });
        }
        var buf: [nvim_ui.FloatGroups.max_groups]nvim_ui.FloatGroups.Group = undefined;
        const groups = nvim_ui.FloatGroups.find(&grids, &.{1004}, &buf);
        var panes: Panes = .{};
        defer panes.deinit(gpa);
        (try panes.addForGroup(gpa, groups[0])).rex_block = block.*;

        const got = rexFocus(&panes, &grids, &c.editor, block);
        try testing.expectEqual(c.want, if (got) |g| g.float else null);
    }
}
