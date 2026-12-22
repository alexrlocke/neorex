//! The daemon's panes, found by id, Neovim window, Rex block or float group. Pointers
//! into it are only good until a pane is added or removed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Pane = @import("Pane.zig");
const nvim_ui = @import("nvim_ui");

const Panes = @This();

list: std.ArrayList(Pane) = .empty,
/// Never reused, so a stale token can't reach a newer pane.
next_id: u32 = Pane.startup_id + 1,

/// Frees every pane. Their terminals are Daemon's to hang up.
pub fn deinit(self: *Panes, gpa: Allocator) void {
    for (self.list.items) |*p| p.deinit(gpa);
    self.list.deinit(gpa);
    self.* = undefined;
}

/// Adds a pane that already has its id, such as the startup pane.
pub fn add(self: *Panes, gpa: Allocator, pane: Pane) !*Pane {
    try self.list.append(gpa, pane);
    return &self.list.items[self.list.items.len - 1];
}

/// Adds a pane for `win`, with the next id.
pub fn addForWindow(self: *Panes, gpa: Allocator, win: Pane.NeovimWindowHandle) !*Pane {
    const p = try self.add(gpa, Pane.fromNeovimWindow(self.next_id, win));
    self.next_id += 1;
    return p;
}

/// Adds a floating pane for group `g`, with the next id.
pub fn addForGroup(self: *Panes, gpa: Allocator, g: nvim_ui.FloatGroups.Group) !*Pane {
    const p = try self.add(gpa, Pane.fromGroup(self.next_id, g));
    self.next_id += 1;
    return p;
}

/// Removes pane `i` and frees it. Its terminal is Daemon's to hang up.
pub fn remove(self: *Panes, gpa: Allocator, i: usize) void {
    var p = self.list.orderedRemove(i);
    p.deinit(gpa);
}

pub fn indexOf(self: *const Panes, id: u32) ?usize {
    for (self.list.items, 0..) |p, i| if (p.id == id) return i;
    return null;
}

pub fn byId(self: *const Panes, id: u32) ?*Pane {
    for (self.list.items) |*p| if (p.id == id) return p;
    return null;
}

pub fn byWin(self: *const Panes, win: i64) ?*Pane {
    if (win == 0) return null;
    for (self.list.items) |*p| if (p.neovim_window_handle == win) return p;
    return null;
}

pub fn byBlock(self: *const Panes, block: []const u8) ?*Pane {
    for (self.list.items) |*p| if (p.rex_block) |*b| if (std.mem.eql(u8, b, block)) return p;
    return null;
}

pub fn byLayerKey(self: *const Panes, key: i64) ?*Pane {
    for (self.list.items) |*p| if (p.layer) |l| if (l.group.key == key) return p;
    return null;
}

/// The floating pane showing float `win`, if one does.
pub fn byFloat(self: *const Panes, grids: *const nvim_ui.Grids, win: i64) ?*Pane {
    const top = grids.topOf(win) orelse return null;
    for (self.list.items) |*p| if (p.layer) |*l| if (l.group.hasTop(top)) return p;
    return null;
}

/// The pane showing Neovim's current window, `current_win`. Before setup,
/// when it's 0, the pane `neorex` was run in.
pub fn focused(self: *const Panes, current_win: i64) ?*Pane {
    if (current_win == 0) return self.byId(Pane.startup_id);
    return self.byWin(current_win);
}

/// Whether a pane other than `id` shows an ordinary window, or will once
/// Rex makes it.
pub fn hasTiledBesides(self: *const Panes, id: u32) bool {
    for (self.list.items) |q| {
        if (q.id != id and q.closing != .request_failed and q.layer == null) return true;
    }
    return false;
}

const testing = std.testing;

test "ids are never reused" {
    var panes: Panes = .{};
    defer panes.deinit(testing.allocator);
    const a = (try panes.addForWindow(testing.allocator, 1000)).id;
    panes.remove(testing.allocator, panes.indexOf(a).?);
    const b = (try panes.addForWindow(testing.allocator, 1001)).id;
    try testing.expect(b != a);
    try testing.expectEqual(null, panes.byId(a));
}

test "finds a pane by id, window or block" {
    var panes: Panes = .{};
    defer panes.deinit(testing.allocator);
    const block = try @import("rex").ids.block("block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1");
    const p = try panes.addForWindow(testing.allocator, 1000);
    p.rex_block = block;
    const id = p.id;
    try testing.expectEqual(id, panes.byId(id).?.id);
    try testing.expectEqual(id, panes.byWin(1000).?.id);
    try testing.expectEqual(id, panes.byBlock(&block).?.id);
    try testing.expectEqual(null, panes.byWin(0));
    try testing.expectEqual(null, panes.byWin(1001));
}
