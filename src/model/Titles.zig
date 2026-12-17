//! Names each pane, and our Rex window's tab, after the file its window
//! shows. A pane gets it as its block's label and as its terminal's title:
//! a pane run from a shell shows the running program's title in its header,
//! not the label. The tab takes the current window's file while one of our
//! panes has focus, unless the user named it. When another pane in the tab
//! has focus, the tab gets Rex's default label back, and Rex shows that
//! pane's title instead, as it would without us. What outlives us is put
//! back when we exit.
//!
//! Titles never writes to Rex or to a terminal itself. It says which label
//! each block should have (`pendingLabel`), which label the tab should have
//! (`pendingWindowLabel`), which title each terminal should show
//! (`pendingTitle`), and what to put back on exit (`toRestore`). Daemon
//! sends them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Pane = @import("Pane.zig");
const Panes = @import("Panes.zig");

const rex = @import("rex");
const lua_notes = @import("lua_notes");

const Titles = @This();

/// Each window's file name, as the Lua last said; owned.
names: std.AutoArrayHashMapUnmanaged(i64, []u8) = .empty,

/// The launching pane's label before we changed it, to put back; owned.
/// Null for Rex's default.
launch_label: ?[]u8 = null,
/// A view has shown the launching pane's label: until then it isn't
/// relabeled, so there's always one to put back.
launch_label_read: bool = false,

/// The Rex window we're naming, as last found in a view.
window: ?[43]u8 = null,
/// The label we last gave it; owned. Null if we haven't.
window_label: ?[]u8 = null,
/// It has a name that's neither Rex's default nor ours: the user named it,
/// so it keeps that name.
window_named: bool = false,

pub fn deinit(self: *Titles, gpa: Allocator) void {
    for (self.names.values()) |n| gpa.free(n);
    self.names.deinit(gpa);
    if (self.launch_label) |l| gpa.free(l);
    if (self.window_label) |l| gpa.free(l);
    self.* = undefined;
}

/// Window `t.win` shows a file named `t.name`.
pub fn set(self: *Titles, gpa: Allocator, t: lua_notes.Title) !void {
    const name = try gpa.dupe(u8, t.name);
    if (try self.names.fetchPut(gpa, t.win, name)) |old| gpa.free(old.value);
}

/// Window `win` closed.
pub fn forget(self: *Titles, gpa: Allocator, win: i64) void {
    if (self.names.fetchSwapRemove(win)) |old| gpa.free(old.value);
}

/// Reads the window that holds our panes, `w`, from a Rex view: the
/// window's label, and the launching pane's label. Set `label_landing` if
/// the view may still show the window's label from before our last change
/// to it, as the daemon's `Session.windowLabelLanding` reports. The
/// window's label is then skipped, so our own old label isn't taken for one
/// the user gave.
pub fn readWindow(self: *Titles, gpa: Allocator, panes: *const Panes, w: std.json.Value, label_landing: bool) void {
    const id = rex.json.getStr(w, "window_id") orelse return;
    if (id.len != 43) return;
    if (self.window) |*known| if (!std.mem.eql(u8, known, id)) {
        // our panes moved to another window: name that one afresh
        self.window_named = false;
        if (self.window_label) |l| gpa.free(l);
        self.window_label = null;
    };
    self.window = id[0..43].*;
    if (!label_landing) self.readWindowLabel(rex.json.getStr(w, "label") orelse "");
    if (rex.json.get(w, "layers")) |layers| if (layers == .array) for (layers.array.items) |layer| {
        self.readLaunchLabel(gpa, panes, layer);
    };
}

/// A label we didn't give the window means the user named it.
fn readWindowLabel(self: *Titles, label: []const u8) void {
    if (self.window_named) return;
    const w = if (self.window) |*w| w else return;
    if (defaultWindowLabel(w, label)) return;
    if (self.window_label) |l| if (std.mem.eql(u8, l, label)) return;
    self.window_named = true;
}

/// Keeps the launching pane's label, if `layer` holds it, before we first
/// change it.
fn readLaunchLabel(self: *Titles, gpa: Allocator, panes: *const Panes, layer: std.json.Value) void {
    if (self.launch_label_read) return;
    const launch = panes.byId(Pane.startup_id) orelse return;
    const block: []const u8 = if (launch.rex_block) |*b| b else return;
    const blocks = rex.json.get(layer, "blocks") orelse return;
    if (blocks != .array) return;
    for (blocks.array.items) |b| {
        if (!std.mem.eql(u8, rex.json.getStr(b, "block_id") orelse "", block)) continue;
        self.launch_label_read = true;
        if (rex.json.getStr(b, "label")) |l| self.launch_label = gpa.dupe(u8, l) catch null;
        return;
    }
}

/// Names each pane after the file its window shows. When a pane's name
/// changes, its label and title are marked as not sent, so `pendingLabel`
/// and `pendingTitle` give the new name.
pub fn sync(self: *const Titles, gpa: Allocator, panes: *Panes) !void {
    for (panes.list.items) |*p| {
        if (p.layer != null or p.closing != null) continue;
        const win = p.neovim_window_handle orelse continue;
        const name = self.names.get(win) orelse continue;
        if (p.label) |l| if (std.mem.eql(u8, l, name)) continue;
        const label = try gpa.dupe(u8, name);
        if (p.label) |l| gpa.free(l);
        p.label = label;
        p.labeled = false;
        p.titled = false;
    }
}

/// The label that pane `p`'s block should have but doesn't yet, or null if
/// there's none to send. `sync` picks it from the pane's window. The caller
/// sends it to the pane's block, then sets `p.labeled`.
///
/// Floating panes, closing panes and panes with no block yet get no label.
/// Neither does the launching pane until a view has shown its own label,
/// so there's always a label to put back when we exit.
pub fn pendingLabel(self: *const Titles, p: *const Pane) ?[]const u8 {
    if (p.labeled or p.layer != null or p.closing != null or p.rex_block == null) return null;
    if (p.id == Pane.startup_id and !self.launch_label_read) return null;
    return p.label;
}

/// The label the tab should have but doesn't yet, or null if there's none
/// to send. `focused` says whether one of our panes has focus. If one does,
/// the tab is named after the file in `current_win`, Neovim's current
/// window. If none does, the tab gets an empty label, which gives back
/// Rex's default, and Rex shows the focused pane's title. The caller sends
/// the label, then calls `markWindowLabeled`.
///
/// A tab the user named keeps its name. No label is sent before a view has
/// shown the tab's label, so we always know whether the user named it.
pub fn pendingWindowLabel(self: *const Titles, current_win: i64, focused: bool) ?[]const u8 {
    if (self.window_named or self.window == null) return null;
    if (!focused) return if (self.window_label != null) "" else null;
    const name = self.names.get(current_win) orelse return null;
    if (self.window_label) |l| if (std.mem.eql(u8, l, name)) return null;
    return name;
}

/// Records that the tab was given `label`, the label `pendingWindowLabel`
/// returned. An empty label gives back Rex's default, so afterwards the tab
/// has no label of ours.
pub fn markWindowLabeled(self: *Titles, gpa: Allocator, label: []const u8) !void {
    const owned: ?[]u8 = if (label.len == 0) null else try gpa.dupe(u8, label);
    if (self.window_label) |l| gpa.free(l);
    self.window_label = owned;
}

/// The title that pane `p`'s terminal should show but doesn't yet, or null
/// if there's none to write. `sync` picks it from the pane's window. The
/// caller writes it to the terminal, then sets `p.titled`. Floating panes
/// and closing panes get no title.
pub fn pendingTitle(p: *const Pane) ?[]const u8 {
    if (p.titled or p.layer != null or p.closing != null) return null;
    return p.label;
}

/// What to put back when we exit, as `toRestore` returns it. The tab and
/// the launching pane stay open after we exit. The caller puts things back
/// in the order of these fields.
pub const Restore = struct {
    /// Give the tab back its default name, by setting an empty label.
    reset_window_label: bool = false,
    /// The block of the pane `neorex` was run in, and the label it had
    /// before we changed it. An empty label gives back Rex's default.
    launch_label: ?struct { block: []const u8, label: []const u8 } = null,
    /// The launching pane's terminal still shows the title we gave it.
    /// Clear it with an empty title before putting the terminal back.
    /// The shell sets its own title again at its next prompt.
    clear_title: bool = false,
};

/// What to put back when we exit: the tab's default name, and the label
/// and title of the pane `neorex` was run in. Nothing is put back on a
/// pane that Rex already closed. The slices in the result point into
/// `self` and `panes`, so use it before freeing either.
pub fn toRestore(self: *const Titles, panes: *const Panes) Restore {
    var r: Restore = .{ .reset_window_label = self.window_label != null and !self.window_named };
    const p = panes.byId(Pane.startup_id) orelse return r;
    if (p.closing == .rex_pane_closed) return r;
    if (p.labeled) if (p.rex_block) |*b| {
        r.launch_label = .{ .block = b, .label = self.launch_label orelse "" };
    };
    r.clear_title = p.titled;
    return r;
}

/// Rex's default label for window `id`: `Window` and its last 8 characters.
fn defaultWindowLabel(id: []const u8, label: []const u8) bool {
    const prefix = "Window ";
    return id.len >= 8 and std.mem.startsWith(u8, label, prefix) and std.mem.eql(u8, label[prefix.len..], id[id.len - 8 ..]);
}

const testing = std.testing;

test "Rex's default window label" {
    const id = "window:01a1a062-8349-7616-b660-c2da991999f6";
    try testing.expect(defaultWindowLabel(id, "Window 991999f6"));
    try testing.expect(!defaultWindowLabel(id, "Window 12345678"));
    try testing.expect(!defaultWindowLabel(id, "work"));
    try testing.expect(!defaultWindowLabel(id, "Window "));
}

test "the launching pane is relabeled only once a view has shown its label" {
    const gpa = testing.allocator;
    var titles: Titles = .{};
    defer titles.deinit(gpa);
    var panes: Panes = .{};
    defer panes.deinit(gpa);
    const p = try panes.add(gpa, .startup(try rex.ids.block("block:01a17fb6-c5b4-7d9c-8e1e-9fd2a65e8a50")));
    p.neovim_window_handle = 1000;
    try titles.set(gpa, .{ .win = 1000, .name = "main.zig" });
    try titles.sync(gpa, &panes);
    try testing.expectEqual(null, titles.pendingLabel(p));

    const view = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"window_id": "window:01a1a062-8349-7616-b660-c2da991999f6", "layers": [
        \\  {"blocks": [{"block_id": "block:01a17fb6-c5b4-7d9c-8e1e-9fd2a65e8a50", "label": "server"}]}
        \\]}
    , .{});
    defer view.deinit();
    titles.readWindow(gpa, &panes, view.value, false);
    try testing.expectEqualStrings("main.zig", titles.pendingLabel(p).?);
}

test "a view still showing our last tab label, while the next one lands, isn't the user naming it" {
    const gpa = testing.allocator;
    var titles: Titles = .{};
    defer titles.deinit(gpa);
    var panes: Panes = .{};
    defer panes.deinit(gpa);
    const first = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"window_id": "window:01a1a062-8349-7616-b660-c2da991999f6", "label": "Window 991999f6"}
    , .{});
    defer first.deinit();
    titles.readWindow(gpa, &panes, first.value, false);
    try titles.markWindowLabeled(gpa, "a.zig");
    try titles.markWindowLabeled(gpa, "b.zig");

    const old = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"window_id": "window:01a1a062-8349-7616-b660-c2da991999f6", "label": "a.zig"}
    , .{});
    defer old.deinit();
    titles.readWindow(gpa, &panes, old.value, true);
    try testing.expect(!titles.window_named);
    // Once ours has landed, a label we didn't give means the user named it.
    titles.readWindow(gpa, &panes, old.value, false);
    try testing.expect(titles.window_named);
}

test "the tab is named after the current window's file only while one of our panes has focus" {
    const gpa = testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        /// The tab's label when a view first shows it.
        tab_label: []const u8,
        /// The label to send while focused, then unfocused, then focused
        /// again, or null for none.
        want: [3]?[]const u8,
    }{
        .{ .name = "Rex's default", .tab_label = "Window 991999f6", .want = .{ "main.zig", "", "main.zig" } },
        .{ .name = "a tab the user named", .tab_label = "work", .want = .{ null, null, null } },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var titles: Titles = .{};
        defer titles.deinit(gpa);
        var panes: Panes = .{};
        defer panes.deinit(gpa);
        try titles.set(gpa, .{ .win = 1000, .name = "main.zig" });
        const json = try std.fmt.allocPrint(gpa,
            \\{{"window_id": "window:01a1a062-8349-7616-b660-c2da991999f6", "label": "{s}"}}
        , .{c.tab_label});
        defer gpa.free(json);
        const view = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
        defer view.deinit();
        titles.readWindow(gpa, &panes, view.value, false);

        for (c.want, [_]bool{ true, false, true }) |want, focused| {
            // Before focus comes back, a view shows the tab as we left it.
            // A tab we gave back Rex's default isn't one the user named.
            if (focused and titles.window_label == null) titles.readWindow(gpa, &panes, view.value, false);
            const got = titles.pendingWindowLabel(1000, focused);
            if (want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(null, got);
            if (got) |l| try titles.markWindowLabeled(gpa, l);
            // Once sent, it isn't sent again on the next batch.
            try testing.expectEqual(null, titles.pendingWindowLabel(1000, focused));
        }
    }
}
