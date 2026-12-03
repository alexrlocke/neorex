//! Links a Rex pane to a Neovim window. The three parts arrive in any
//! order. A plain value: only the Surface needs a stable address.

const std = @import("std");
const ids = @import("rex").ids;
const Surface = @import("Surface.zig");
const Loop = @import("loop.zig").Loop;
const FloatGroups = @import("screen").FloatGroups;

const Pane = @This();

/// Matches a helper's hello. 0 is the startup pane.
id: u32,
rex_block: ?RexBlock = null,
/// Null while a replacement window opens.
neovim_window_handle: ?NeovimWindowHandle = null,
/// The pane's terminal, which the pane owns. Only Daemon uses it, to read
/// from and write to the terminal. Everything else reads `terminal_size`
/// and `terminal_focused`, which Daemon keeps up to date.
terminal_surface: ?*Surface = null,
/// The terminal's size in cells, as columns and rows. Null until the
/// pane's helper connects.
terminal_size: ?[2]u32 = null,
/// Whether the terminal has focus, from its latest focus report. Null
/// until it sends one.
terminal_focused: ?bool = null,
closing: ?Close = null,
/// Set for a Rex floating pane showing a group of floats, not a window.
layer: ?Layer = null,
/// Where Rex put the pane in its window, as fractions: x, y, w, h.
rect: ?[4]f64 = null,
/// Waiting on its terminal's size. A new split's starts at Rex's default,
/// so it keeps its guessed window size until the app's first resize; a
/// floating pane we asked Rex to resize isn't drawn until the size comes.
awaiting_layout: bool = false,
last_asked_win_size: struct { grid: u32 = 0, cols: u32 = 0, rows: u32 = 0 } = .{},
/// What it's named: its window's file name; owned.
label: ?[]u8 = null,
/// Its Rex block has `label` as its label.
labeled: bool = false,
/// Its terminal has `label` as its title. A pane run from a shell shows the
/// running program's title in its header, not the block's label.
titled: bool = false,

/// Never 0: Neovim's API reads 0 as the current window.
pub const NeovimWindowHandle = i64;

pub const RexBlock = ids.Block;
pub const rexBlock = ids.block;
pub const RexLayer = ids.Layer;
pub const rexLayer = ids.layer;

pub const Layer = struct {
    group: FloatGroups.Group,
    /// Rex's id for it, once made.
    id: ?RexLayer = null,
    /// The refit request its floats wait on: not drawn until Neovim answers,
    /// by when it has redrawn them, so a size they don't fit never shows.
    fit: ?u32 = null,
    /// Where it sits in the window, as fractions: x, y, w, h. What we asked
    /// for, until the user moves it.
    bounds: [4]f64 = .{ 0, 0, 0, 0 },
    /// The group's box when it was last refitted or asked to be. Its floats
    /// are fitted again only when they move off it on their own, as
    /// which-key's do on every key: so a refit that lands short, or floats
    /// that can't be refitted, as Telescope's, are never asked again and again.
    settled: [4]i64 = .{ 0, 0, 0, 0 },
    /// The user moved or resized it in Rex: its size is theirs, and its
    /// floats asking for another are refused, fitted back to it instead.
    user_placed: bool = false,
    /// Moves or resizes we asked Rex for, its making included, not answered
    /// yet: views until then may show its bounds from before, which aren't
    /// the user's doing.
    bounds_asked: u8 = 0,
};

pub const Close = enum {
    /// The terminal is already gone, so it isn't restored.
    rex_pane_closed,
    window_closed,
    request_failed,
    shutdown,
};

/// e.g. `<C-w>v`.
pub fn fromNeovimWindow(id: u32, window_handle: NeovimWindowHandle) Pane {
    std.debug.assert(window_handle != 0);
    return .{ .id = id, .neovim_window_handle = window_handle };
}

/// A Rex floating pane for a group of floats.
pub fn fromGroup(id: u32, group: FloatGroups.Group) Pane {
    return .{ .id = id, .layer = .{ .group = group } };
}

/// e.g. Cmd+D. Not used yet.
pub fn fromRexPane(id: u32, block: RexBlock, surface: *Surface) Pane {
    var p: Pane = .{ .id = id, .rex_block = block };
    p.connect(surface);
    return p;
}

/// The pane `neorex` was run in. `block` is null without REX_BLOCK.
pub fn startup(block: ?RexBlock, surface: *Surface) Pane {
    var p: Pane = .{ .id = 0, .rex_block = block };
    p.connect(surface);
    return p;
}

/// Gives the pane its terminal, once the pane's helper connects. The pane
/// owns `surface` from then on, and frees it in `deinit`.
pub fn connect(self: *Pane, surface: *Surface) void {
    self.terminal_surface = surface;
    self.terminal_size = .{ surface.view.cols, surface.view.rows };
}

/// Whether the pane's helper has connected, so the pane has a terminal.
pub fn connected(self: Pane) bool {
    return self.terminal_size != null;
}

/// The size of the Neovim window that fills the pane, as columns and rows.
/// It is the terminal's size less `cmd_rows`, the rows Neovim keeps for its
/// command line ('cmdheight'), and is never smaller than one cell. Before
/// the terminal connects, it is 1x1, the smallest window Neovim allows.
pub fn windowSize(self: Pane, cmd_rows: u32) [2]u32 {
    const size = self.terminal_size orelse return .{ 1, 1 };
    return .{ @max(size[0], 1), @max(size[1] -| cmd_rows, 1) };
}

/// Needs no Rex block: drawing only uses the terminal.
pub fn drawable(self: Pane) bool {
    return self.neovim_window_handle != null and
        self.connected() and
        self.closing == null;
}

/// A floating pane ready to draw its floats.
pub fn layerShown(self: Pane) bool {
    const l = self.layer orelse return false;
    return self.connected() and self.closing == null and l.fit == null and !self.awaiting_layout;
}

/// A floating pane shown or on its way: its floats stay out of other panes.
pub fn layerHides(self: Pane) bool {
    return self.layer != null and self.closing == null;
}

pub const Part = enum { rex_block, terminal, neovim_window };

pub fn missing(self: Pane) std.EnumSet(Part) {
    return .init(.{
        .rex_block = self.rex_block == null,
        .terminal = !self.connected(),
        .neovim_window = self.neovim_window_handle == null,
    });
}

/// Above Daemon's fixed tokens, so they never clash.
pub const token_base = 8;

pub const PaneFd = enum(u1) { helper_socket, terminal };

/// Holds the pane id, not a pointer, so a stale event can't reach a freed pane.
pub fn token(self: *const Pane, source_fd: PaneFd) usize {
    return token_base + 2 * @as(usize, self.id) + @backingInt(source_fd);
}

/// The pane may be gone; look it up by id.
pub fn decodeToken(t: usize) struct { id: u32, source_fd: PaneFd } {
    return .{
        .id = @intCast((t - token_base) / 2),
        .source_fd = @fromBackingInt(@intCast((t - token_base) % 2)),
    };
}

/// Hanging up makes the helper exit, and Rex closes the pane.
pub fn deinit(self: *Pane, gpa: std.mem.Allocator, io: std.Io) void {
    if (self.terminal_surface) |surface| {
        surface.destroy(gpa, io, self.closing != .rex_pane_closed);
    }
    if (self.label) |l| gpa.free(l);
    self.* = undefined;
}

/// Give helper and terminal fds to the loop
pub fn registerWith(self: *Pane, loop: *Loop) !void {
    const surface = self.terminal_surface.?;
    try loop.addRead(surface.helper_socket.socket.handle, self.token(.helper_socket));
    try loop.addRead(surface.terminal.fd, self.token(.terminal));
}

/// Takes the helper and terminal fds back from the loop: the reverse of
/// registerWith. Call before deinit closes them. A remove that fails means
/// that fd was never added (registerWith failed partway), so it's ignored.
pub fn unregisterFrom(self: *const Pane, loop: *const Loop) void {
    const surface = self.terminal_surface orelse return;
    loop.remove(surface.helper_socket.socket.handle) catch {};
    loop.remove(surface.terminal.fd) catch {};
}

const testing = std.testing;
const test_id = "block:01a17fb6-c5b4-7d9c-8e1e-9fd2a65e8a50";
const test_block: RexBlock = test_id[0..42].*;

test "each constructor starts with the parts it was given" {
    // The constructors only read the surface's size. These panes are never
    // freed, so the rest of it can stay undefined.
    var surface: Surface = .{ .helper_socket = undefined, .terminal = undefined, .view = .init(80, 24) };

    const from_window = fromNeovimWindow(3, 1000);
    try testing.expectEqual(@as(u32, 3), from_window.id);
    try testing.expectEqual(@as(i64, 1000), from_window.neovim_window_handle.?);
    try testing.expect(from_window.missing().eql(.initMany(&.{ .rex_block, .terminal })));

    const from_rex = fromRexPane(4, test_block, &surface);
    try testing.expectEqual(@as(u32, 4), from_rex.id);
    try testing.expect(from_rex.missing().eql(.initOne(.neovim_window)));

    const at_startup = startup(test_block, &surface);
    try testing.expectEqual(@as(u32, 0), at_startup.id);
    try testing.expectEqual([2]u32{ 80, 24 }, at_startup.terminal_size.?);
    try testing.expect(at_startup.missing().eql(.initOne(.neovim_window)));

    const without_block = startup(null, &surface);
    try testing.expect(without_block.missing().eql(.initMany(&.{ .rex_block, .neovim_window })));
}

test "missing and drawable, for every mix of parts" {
    for (0..8) |bits| {
        const has_block = (bits & 1) != 0;
        const has_terminal = (bits & 2) != 0;
        const has_window = (bits & 4) != 0;
        const pane: Pane = .{
            .id = 1,
            .rex_block = if (has_block) test_block else null,
            .terminal_size = if (has_terminal) .{ 80, 24 } else null,
            .neovim_window_handle = if (has_window) 1000 else null,
        };

        var want: std.EnumSet(Part) = .empty;
        if (!has_block) want.insert(.rex_block);
        if (!has_terminal) want.insert(.terminal);
        if (!has_window) want.insert(.neovim_window);
        try testing.expect(pane.missing().eql(want));

        // the block doesn't matter
        try testing.expectEqual(has_terminal and has_window, pane.drawable());
    }
}

test "a pane's window is its terminal less the command line, and never empty" {
    var p: Pane = .{ .id = 1, .terminal_size = .{ 80, 24 } };
    try testing.expectEqual([2]u32{ 80, 23 }, p.windowSize(1));
    // 'cmdheight' 0: the window fills the pane
    try testing.expectEqual([2]u32{ 80, 24 }, p.windowSize(0));
    p.terminal_size = .{ 0, 0 };
    try testing.expectEqual([2]u32{ 1, 1 }, p.windowSize(1));
    // no terminal yet
    p.terminal_size = null;
    try testing.expectEqual([2]u32{ 1, 1 }, p.windowSize(1));
}

test "a closing pane isn't drawable, whatever the reason" {
    for (std.enums.values(Close)) |reason| {
        const pane: Pane = .{
            .id = 1,
            .rex_block = test_block,
            .terminal_size = .{ 80, 24 },
            .neovim_window_handle = 1000,
            .closing = reason,
        };
        try testing.expect(!pane.drawable());
    }
}

test "rexBlock takes 42-byte ids only" {
    const block = try rexBlock(test_id);
    try testing.expectEqualStrings(test_id, &block);
    try testing.expectError(error.BadRexBlock, rexBlock(test_id[0..41]));
    try testing.expectError(error.BadRexBlock, rexBlock(test_id ++ "0"));
    try testing.expectError(error.BadRexBlock, rexBlock(""));
}

test "tokens round-trip and never collide" {
    for ([_]u32{ 0, 1, 7, 100_000 }) |id| {
        const pane: Pane = .{ .id = id };
        for (std.enums.values(PaneFd)) |fd| {
            const t = pane.token(fd);
            try testing.expect(t >= token_base);
            const back = decodeToken(t);
            try testing.expectEqual(id, back.id);
            try testing.expectEqual(fd, back.source_fd);
        }
        try testing.expect(pane.token(.helper_socket) != pane.token(.terminal));
        // the next pane's tokens start after this one's
        const next: Pane = .{ .id = id + 1 };
        try testing.expect(next.token(.helper_socket) > pane.token(.terminal));
    }
}
