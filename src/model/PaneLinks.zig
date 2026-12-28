//! Tracks which Rex block shows which Neovim window, so that neorex can
//! publish it to plugins as `vim.g.neorex_panes`.
//!
//! This is a plain value that does no I/O. Daemon calls `update` after each
//! batch of events and publishes the links it returns.

const std = @import("std");
const ids = @import("rex").ids;
const Pane = @import("Pane.zig");
const Panes = @import("Panes.zig");

const PaneLinks = @This();

/// A pane's block and the Neovim window it shows.
pub const Link = struct {
    block: ids.Block,
    win: Pane.NeovimWindowHandle,
};

/// The most links kept. Any panes after that are left out. Rex allows 64
/// panes in a window by default.
pub const max_links = 64;

/// The links `update` last returned. Only the first `published_len` are set.
published: [max_links]Link = undefined,
published_len: usize = 0,

/// Returns the links for `panes` if they changed since the last call, or
/// null if they didn't. The first call returns null if there are no links.
/// The slice is valid until the next call.
///
/// A pane has a link once it has both a block and a window. Floating panes
/// and panes that are closing have none.
pub fn update(self: *PaneLinks, panes: *const Panes) ?[]const Link {
    var links: [max_links]Link = undefined;
    var len: usize = 0;
    for (panes.list.items) |p| {
        if (len == max_links) break;
        if (p.layer != null or p.closing != null) continue;
        const block = p.rex_block orelse continue;
        const win = p.neovim_window_handle orelse continue;
        links[len] = .{ .block = block, .win = win };
        len += 1;
    }
    if (eql(links[0..len], self.published[0..self.published_len])) return null;
    self.published = links;
    self.published_len = len;
    return self.published[0..len];
}

fn eql(a: []const Link, b: []const Link) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.win != y.win or !ids.sameBlock(x.block, y.block)) return false;
    return true;
}

const testing = std.testing;

test update {
    const b1 = try ids.block("block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1");
    const b2 = try ids.block("block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e2");
    const group: @import("nvim_ui").FloatGroups.Group = .{ .key = 7 };
    const cases = [_]struct {
        name: []const u8,
        /// The panes at this step. The steps share one `PaneLinks`, so each
        /// is compared with the one before.
        panes: []const Pane,
        /// The windows of the links returned, in order.
        want: ?[]const Pane.NeovimWindowHandle,
    }{
        .{ .name = "no pane has a window yet", .panes = &.{.startup(b1)}, .want = null },
        .{ .name = "the launch pane gets its window", .panes = &.{.{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 }}, .want = &.{1000} },
        .{ .name = "nothing changed", .panes = &.{.{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 }}, .want = null },
        .{ .name = "a split has no block until Rex makes its pane", .panes = &.{
            .{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 },
            .fromNeovimWindow(1, 1001),
        }, .want = null },
        .{ .name = "the split gets its block", .panes = &.{
            .{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 },
            .{ .id = 1, .rex_block = b2, .neovim_window_handle = 1001 },
        }, .want = &.{ 1000, 1001 } },
        .{ .name = "a floating pane has no link", .panes = &.{
            .{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 },
            .{ .id = 1, .rex_block = b2, .neovim_window_handle = 1001 },
            .{ .id = 2, .rex_block = b2, .layer = .{ .group = group } },
        }, .want = null },
        .{ .name = "a pane shows another window", .panes = &.{
            .{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 },
            .{ .id = 1, .rex_block = b2, .neovim_window_handle = 1005 },
        }, .want = &.{ 1000, 1005 } },
        .{ .name = "a closing pane has no link", .panes = &.{
            .{ .id = 0, .rex_block = b1, .neovim_window_handle = 1000 },
            .{ .id = 1, .rex_block = b2, .neovim_window_handle = 1005, .closing = .window_closed },
        }, .want = &.{1000} },
        .{ .name = "the last pane closes", .panes = &.{}, .want = &.{} },
    };
    var links: PaneLinks = .{};
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var panes: Panes = .{};
        defer panes.list.deinit(testing.allocator);
        try panes.list.appendSlice(testing.allocator, c.panes);
        const got = links.update(&panes);
        if (c.want) |want| {
            try testing.expect(got != null);
            try testing.expectEqual(want.len, got.?.len);
            for (want, got.?) |w, g| try testing.expectEqual(w, g.win);
        } else try testing.expectEqual(null, got);
    }
}

test "panes after max_links are left out" {
    const b = try ids.block("block:01a1891d-7ec1-77ef-b35e-a77e39f0e0e1");
    var panes: Panes = .{};
    defer panes.list.deinit(testing.allocator);
    for (0..max_links + 3) |i| try panes.list.append(testing.allocator, .{ .id = @intCast(i), .rex_block = b, .neovim_window_handle = @intCast(1000 + i) });
    var links: PaneLinks = .{};
    try testing.expectEqual(max_links, links.update(&panes).?.len);
}
