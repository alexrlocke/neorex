//! The running daemon: Neovim, its grids, the Rex connection, a pane per
//! window and a floating pane per group of editor floats that took focus or
//! can't (see FloatGroups). After each Neovim flush, `reconcile` gives new
//! windows and float groups panes and hangs up panes whose windows closed.
//! Then every pane is drawn.
//!
//! Daemon does the I/O, and the `model` module (src/model/) does the
//! deciding. The model holds the daemon's state and does no I/O, so it is
//! tested on its own. Daemon records what Neovim, Rex and the panes'
//! terminals report in the model, asks it what to do, and does it. Most of
//! the decisions are in src/model/policy.zig.
// TODO: Needs a pretty major rewrite

const std = @import("std");
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const Loop = @import("loop.zig").Loop;
const Surface = @import("Surface.zig");
const Session = @import("Session.zig");
const handoff = @import("handoff");

const rex = @import("rex");
const input = @import("term").input;
const msgpack = @import("msgpack");
const nvim_ui = @import("nvim_ui");
const nvim = @import("nvim");
const model = @import("model");
const lua_notes = @import("lua_notes");

const Daemon = @This();

gpa: Allocator,
io: std.Io,
loop: *Loop,
/// Our executable and the helpers' socket, for new panes' command.
exe: []const u8,
sock: []const u8,
grids: nvim_ui.Grids = .{},
panes: model.Panes = .{},
/// The terminal of each pane whose helper has connected, found by pane id.
/// Daemon owns them. `connectPane` adds a pane's terminal, and
/// `removePane` or `deinit` hangs it up.
surfaces: std.AutoHashMapUnmanaged(u32, *Surface) = .empty,
rex_session: Session,
/// The connection to Neovim. Only Daemon writes to it.
nvim_client: *nvim.Client,
/// What we know about Neovim, such as its current window and the UI's size.
editor: model.Editor = .{},
/// What was typed into the launching pane before Neovim was set up. It's
/// held back until then, since keys such as `:vsplit` would change
/// Neovim's windows before the daemon has matched them to panes.
early_input: std.ArrayList(u8) = .empty,
changes: model.WindowChanges = .{},
titles: model.Titles = .{},
/// Rex's tiled layout of the window holding our panes, as its last view had it.
rex_layout: rex.layout.Tree = .{},
/// What `vim.g.neorex_config` last chose, as applied.
options: nvim.Options = .default,
/// Set by `stop`; `run` returns it.
stopped: ?StopReason = null,

pub const StopReason = enum { nvim_exited, pane_gone, signal };

/// What a loop event's token names; pane tokens fall in `_`.
pub const Token = enum(usize) { signal, nvim_socket, helper_listener, rex_socket, focus_timer, layout_timer, _ };

/// The first pane token. Every fixed token is below it, so the two never
/// clash.
const pane_token_base = 8;

comptime {
    // the fixed tokens must stay below the pane tokens
    for (@typeInfo(Token).@"enum".field_values) |v| std.debug.assert(v < pane_token_base);
}

/// Which of a pane's two file descriptors a loop event came from.
const PaneFd = enum(u1) { helper_socket, terminal };

/// The loop token for file descriptor `source_fd` of pane `id`. It holds the
/// pane's id rather than a pointer, so an event that arrives after the pane
/// is removed can't reach freed memory.
fn paneToken(id: u32, source_fd: PaneFd) usize {
    return pane_token_base + 2 * @as(usize, id) + @backingInt(source_fd);
}

/// The pane id and file descriptor that `paneToken` made `token` from. The
/// pane may have been removed since, so look it up by id.
fn decodePaneToken(token: usize) struct { id: u32, source_fd: PaneFd } {
    return .{
        .id = @intCast((token - pane_token_base) / 2),
        .source_fd = @fromBackingInt(@intCast((token - pane_token_base) % 2)),
    };
}

/// How long losing focus waits before Neovim hears of it: focus moving
/// from one pane to another, such as into a floating pane, arrives as an
/// out then an in, and shouldn't fire FocusLost and FocusGained.
const focus_out_delay_ms = 80;

/// How long a new split waits for the app to size it before trusting its terminal's size.
const layout_wait_ms = 1000;

/// About how many cells a Rex floating pane's frame takes, across and down.
/// Only a first guess: once made, its floats fit whatever size it is.
const layer_frame = [2]i32{ 3, 2 };

pub fn deinit(self: *Daemon) void {
    // The tab and the launching pane stay open after we exit. Give the tab
    // back its default name and the pane its old label, and clear the title
    // we gave the pane's terminal before the terminal is put back below.
    // Errors are ignored: we're exiting either way.
    const restore = self.titles.toRestore(&self.panes);
    if (restore.reset_window_label) self.rex_session.setWindowLabel("") catch {};
    if (restore.launch_label) |l| self.rex_session.setBlockLabel(l.block, l.label) catch {};
    if (restore.clear_title) if (self.surfaces.get(model.Pane.startup_id)) |s| writeTitle(&s.terminal.writer, "") catch {};
    self.titles.deinit(self.gpa);
    // Hang up every pane still open. Unlike `removePane`, this leaves their
    // file descriptors in the loop. The loop is closed straight after, which
    // drops them all.
    for (self.panes.list.items) |p| if (self.surfaces.get(p.id)) |s| {
        s.destroy(self.gpa, self.io, p.closing != .rex_pane_closed);
    };
    self.surfaces.deinit(self.gpa);
    self.panes.deinit(self.gpa);
    self.early_input.deinit(self.gpa);
    self.grids.deinit(self.gpa);
    self.changes.deinit(self.gpa);
    self.rex_layout.deinit(self.gpa);
    self.rex_session.deinit();
    self.* = undefined;
}

/// Adds the pane `neorex` was run in, then starts talking to Neovim and
/// Rex. `block` is the pane's Rex block, or null without REX_BLOCK.
/// `surface` is its terminal, which Daemon owns from then on.
pub fn start(self: *Daemon, block: ?rex.ids.Block, surface: *Surface) !void {
    // only ever called on startup
    std.debug.assert(self.panes.list.items.len == 0);

    const pane = try self.panes.add(self.gpa, .startup(block));
    try self.connectPane(pane, surface);
    // Attach as Neovim's UI, at the launching pane's size, and ask for our
    // channel.
    const cols, const rows = pane.terminal_size.?;
    try self.nvim_client.uiAttach(cols, rows, .{ .ext_termcolors = true, .ext_multigrid = true, .stdout_tty = true, .stdin_tty = true });
    self.editor.size = .{ cols, rows };
    self.editor.channel_req = try nvim.windows.askChannel(self.nvim_client);
    try self.nvim_client.flush();
    try self.rex_session.attach();
}

/// Runs the loop until something calls `stop`, returns why.
pub fn run(self: *Daemon, server: *net.Server) !StopReason {
    var events: [16]Loop.Event = undefined;
    while (self.stopped == null) {
        var helper_waiting = false;
        for (try self.loop.wait(&events)) |e| {
            if (tokenOf(e) == .helper_listener) helper_waiting = true;
            self.handle(e) catch |err| switch (err) {
                // Neovim can exit before reading our answers to its last
                // messages, as it does on `:qa`. That's the same as
                // reading that it exited.
                error.NvimExited => self.stop(.nvim_exited),
                else => return err,
            };
            if (self.stopped != null) break;
        }
        // between batches, so no stale event reaches a new pane
        if (helper_waiting and self.stopped == null) {
            self.accept(server) catch |err| {
                std.debug.print("neorex daemon: a pane failed: {t}\n", .{err});
            };
        }
        if (self.stopped == null) self.afterBatch() catch |err| switch (err) {
            error.NvimExited => self.stop(.nvim_exited),
            else => return err,
        };
    }
    return self.stopped.?;
}

/// Ends `run` once the current event is handled.
fn stop(self: *Daemon, reason: StopReason) void {
    self.stopped = reason;
}

fn tokenOf(e: Loop.Event) Token {
    return @fromBackingInt(@intCast(e.token));
}

/// Starts, or restarts, one of our timers.
fn addTimer(self: *Daemon, t: Token, ms: u32) !void {
    try self.loop.addTimer(@backingInt(t), ms, @backingInt(t));
}

/// Handles one loop event.
fn handle(self: *Daemon, e: Loop.Event) !void {
    switch (tokenOf(e)) {
        .signal => self.stop(.signal),
        .nvim_socket => try self.onNvim(),
        .rex_socket => try self.onRex(),
        .focus_timer => try self.sendFocus(true),
        .layout_timer => try self.layoutWaitOver(),
        .helper_listener => {},
        _ => try self.onPane(e.token),
    }
}

/// After each batch of events: tells Neovim whether any pane has focus,
/// and names panes and the tab after their files. Losing focus waits a
/// moment, in case another pane gains it.
fn afterBatch(self: *Daemon) !void {
    try self.sendFocus(false);
    try self.titles.sync(self.gpa, &self.panes);
    for (self.panes.list.items) |*p| {
        if (self.titles.pendingLabel(p)) |label| {
            try self.rex_session.setBlockLabel(&p.rex_block.?, label);
            p.labeled = true;
        }
        if (model.Titles.pendingTitle(p)) |title| if (self.surfaces.get(p.id)) |s| {
            // Errors are ignored: if the terminal is gone, the next draw
            // finds out and closes the pane.
            writeTitle(&s.terminal.writer, title) catch {};
            s.terminal.flush() catch {};
            p.titled = true;
        };
    }
    // Without Rex the label can't be sent, so it isn't marked as sent.
    if (self.rex_session.conn != .closed) if (self.titles.pendingWindowLabel(self.editor.current_win, self.editor.ui_focused)) |label| {
        try self.rex_session.setWindowLabel(label);
        try self.titles.markWindowLabeled(self.gpa, label);
    };
}

/// Writes the escape sequence (OSC 2) that sets a terminal's title to
/// `title`. An empty title clears it. `title` must have no control
/// characters. windows.lua strips them from file names before sending them.
fn writeTitle(w: *std.Io.Writer, title: []const u8) !void {
    try w.print("\x1b]2;{s}\x1b\\", .{title});
}

fn sendFocus(self: *Daemon, waited: bool) !void {
    const any = switch (model.policy.focus(&self.panes, self.editor.ui_focused, waited)) {
        .none => return,
        .wait => return self.addTimer(.focus_timer, focus_out_delay_ms),
        .tell => |f| f,
    };
    self.editor.ui_focused = any;
    _ = try self.nvim_client.request("nvim_ui_set_focus", 1);
    try msgpack.writeBool(self.nvim_client.writer(), any);
    try self.nvim_client.flush();
}

// panes

/// A new helper connected: match its hello to a pane waiting for it. The
/// hello's token is the id of the window the pane was made for, which is
/// the `ID` in `neorex pane SOCKET ID`. The launcher's helper sends no
/// token.
fn accept(self: *Daemon, server: *net.Server) !void {
    const hello = try handoff.host.accept(server, self.io);
    // its window may have closed before it connected
    const pane = (if (hello.token) |id| self.panes.byId(id) else null) orelse {
        std.debug.print("neorex daemon: a helper for a pane that's gone\n", .{});
        return hello.close(self.io);
    };
    try self.connectPane(pane, Surface.create(self.gpa, hello.stream, hello.tty) catch |err| {
        hello.close(self.io);
        return err;
    });
    if (pane.awaiting_layout) {
        if (!std.mem.eql(u32, &pane.terminal_size.?, &model.sizing.rex_default_size)) {
            pane.awaiting_layout = false;
        } else try self.addTimer(.layout_timer, layout_wait_ms);
    }
    noteLayerSize(pane);
    try self.sizeWindow(pane);
    if (pane.layer != null) try self.refit(pane);
    try self.nvim_client.flush();
    try self.draw();
}

/// Gives pane `p` its terminal, `surface`, once the pane's helper has
/// connected, and starts watching the terminal and the helper's socket for
/// events. Daemon owns `surface` from then on.
fn connectPane(self: *Daemon, p: *model.Pane, surface: *Surface) !void {
    try self.surfaces.put(self.gpa, p.id, surface);
    p.terminal_size = .{ surface.view.cols, surface.view.rows };
    try self.loop.addRead(surface.helper_socket.socket.handle, paneToken(p.id, .helper_socket));
    try self.loop.addRead(surface.terminal.fd, paneToken(p.id, .terminal));
}

/// Hangs up pane `i` and forgets it. Its file descriptors leave the loop
/// before they're closed. Its terminal is put back as we found it, unless
/// Rex already closed the pane, so set the pane's `closing` first.
fn removePane(self: *Daemon, i: usize) void {
    const p = &self.panes.list.items[i];
    if (self.surfaces.fetchRemove(p.id)) |kv| {
        const s = kv.value;
        // Removing a file descriptor fails only if it was never added, as
        // when `connectPane` failed partway, so failures are ignored.
        self.loop.remove(s.helper_socket.socket.handle) catch {};
        self.loop.remove(s.terminal.fd) catch {};
        s.destroy(self.gpa, self.io, p.closing != .rex_pane_closed);
    }
    self.panes.remove(self.gpa, i);
}

/// The app never resized a new split, or Rex a floating pane we asked it
/// to: its terminal's size is the real one.
fn layoutWaitOver(self: *Daemon) !void {
    var any = false;
    for (self.panes.list.items) |*p| if (p.awaiting_layout and p.connected()) {
        p.awaiting_layout = false;
        any = true;
        if (p.layer) |*l| {
            l.size_refused = true;
            try self.refit(p);
        } else try self.sizeWindow(p);
    };
    if (!any) return;
    try self.nvim_client.flush();
    try self.draw();
}

// Decode pane info from token, get the pane object, forward to
// terminal or helper_socket handler depending on which fd the event came from
fn onPane(self: *Daemon, pane_token: usize) !void {
    const decoded = decodePaneToken(pane_token);
    // pane might be gone
    const pane = self.panes.byId(decoded.id) orelse return;
    switch (decoded.source_fd) {
        .helper_socket => try self.onHelper(pane),
        .terminal => try self.onInput(pane),
    }
}

fn onHelper(self: *Daemon, pane: *model.Pane) !void {
    var buf: [64]u8 = undefined;
    const surface = self.surfaces.get(pane.id).?;
    // a failed read means the pane is gone, just as a hang-up does
    const messages = (handoff.host.read(surface.helper_socket, self.io, &buf) catch null) orelse
        return self.paneGone(pane);

    for (messages) |message| switch (message) {
        .resized => return self.handleResize(pane),
        .hello => {},
        _ => {},
    };
}

fn handleResize(self: *Daemon, pane: *model.Pane) !void {
    const surface = self.surfaces.get(pane.id).?;
    const window_size = surface.terminal.size() catch return self.paneGone(pane);
    pane.awaiting_layout = false;
    surface.view.resize(window_size.col, window_size.row);
    pane.terminal_size = .{ window_size.col, window_size.row };
    noteLayerSize(pane);
    try self.sizeWindow(pane);
    // whatever Rex gave, asked for or not: the floats fit it
    if (pane.layer != null) try self.refit(pane);
    if (pane == self.focusedPane()) try self.fitUiTo(pane);
    try self.nvim_client.flush();
    try self.draw();
}

fn onInput(self: *Daemon, pane: *model.Pane) !void {
    var buf: [4096]u8 = undefined;
    const surface = self.surfaces.get(pane.id).?;
    const n = std.posix.read(surface.terminal.fd, &buf) catch 0;
    if (n == 0) return self.paneGone(pane);

    const bytes = buf[0..n];
    if (!self.editor.ready) return self.early_input.appendSlice(self.gpa, bytes);
    try self.feed(pane, bytes);
}

/// Sends `bytes`, typed into `pane`, to Neovim.
fn feed(self: *Daemon, pane: *model.Pane, bytes: []const u8) !void {
    const surface = self.surfaces.get(pane.id).?;
    if (self.typedIntoUnfocusedPane(pane, bytes)) {
        try self.makeCurrent(pane);
        try self.rex_session.focus(pane.rex_block);
    }

    // a floating pane's default grid is set as it draws
    if (pane.layer == null) surface.forwarder.grid = self.gridOfPane(pane) orelse 0;
    // The input may hold a focus report. Keep it on the pane for `sendFocus`
    // to pass on to Neovim, even if feeding the rest fails.
    defer pane.terminal_focused = surface.forwarder.focused;
    _ = try surface.forwarder.feed(self.nvim_client, bytes);
}

/// Typed into a pane Rex hasn't focused, as `rex send` can. Focus reports
/// don't count: Rex sends them as it moves focus away.
fn typedIntoUnfocusedPane(self: *const Daemon, pane: *const model.Pane, bytes: []const u8) bool {
    const win = pane.neovim_window_handle orelse return false;
    return win != self.editor.current_win and
        !self.rex_session.hasFocused(pane.rex_block) and
        !input.onlyFocusReports(bytes);
}

fn newPane(self: *Daemon, win: i64) !void {
    if (self.rex_session.conn == .closed) return; // no Rex: the window stays in Neovim
    const sp = self.changes.splitOf(win);
    const fixed = self.fixedPlace(sp);
    // a fixed-size window at the edge of our panes; else beside the window it came
    // from, else any pane Rex knows
    // a copy: appending below can move every pane
    const anchor: [42]u8 = blk: {
        if (fixed) |fx| break :blk fx.anchor;
        if (self.splitFrom(sp)) |f| if (f.rex_block) |b| break :blk b;
        for (self.panes.list.items) |q| if (q.layer == null) if (q.rex_block) |b| break :blk b;
        return; // no anchor yet: next flush
    };
    // starts at the guess, not Rex's default
    const size = if (fixed) |fx| model.sizing.fixedPaneSize(fx.fit, sp.side_by_side) else model.sizing.newPaneSize(self.splitFrom(sp), sp.side_by_side);
    // half, unless it has a fixed size
    const ratio = model.sizing.splitRatio(if (fixed) |fx| fx.fit.share else 0.5, sp.before);
    const pane = try self.panes.addForWindow(self.gpa, win);
    pane.awaiting_layout = true;
    const pane_id = pane.id;
    self.changes.forgetSplit(win);

    var id_buf: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buf, "{d}", .{pane_id});
    try self.rex_session.request(.{ .new_split = pane_id }, "session.new_split", .{
        .session_id = self.rex_session.session_id,
        .anchor_id = @as([]const u8, &anchor),
        .direction = if (sp.side_by_side) "horizontal" else "vertical",
        .side = if (sp.before) "before" else "after",
        .ratio = ratio,
        .layout = .{ .block = .{
            .flavor = "com.superlogical.terminal.shell",
            .label = "neorex",
            .options = .{
                .shell = "none",
                .command = &[_][]const u8{ self.exe, "pane", self.sock, id },
                .size = .{ .columns = size[0], .rows = size[1] },
            },
        } },
    });
}

/// The helper or terminal went away: Rex closed the pane. Close its
/// window, or end if it was the last pane.
fn paneGone(self: *Daemon, p: *model.Pane) !void {
    p.closing = .rex_pane_closed;
    const i = self.panes.indexOf(p.id).?;
    if (p.layer) |l| {
        // closed in Rex: close its floats, which the plugin notices
        self.removePane(i);
        for (l.group.topGrids()) |top| if (self.grids.winOn(top)) |w| try nvim.windows.close(self.nvim_client, w.win);
        try self.nvim_client.flush();
        return;
    }
    if (!self.otherTiledPanes(p.id)) {
        self.stop(.pane_gone);
        return;
    }
    const maybe_win = p.neovim_window_handle;
    self.removePane(i);
    const win = maybe_win orelse return;
    try self.changes.markClosing(self.gpa, win);
    try nvim.windows.close(self.nvim_client, win);
    try self.nvim_client.flush();
}

/// Another pane than `id` shows, or will show, an ordinary window.
fn otherTiledPanes(self: *const Daemon, id: u32) bool {
    for (self.panes.list.items) |q| {
        if (q.id != id and q.closing != .request_failed and q.layer == null) return true;
    }
    return false;
}

// Neovim

fn onNvim(self: *Daemon) !void {
    if (!try self.nvim_client.read(self.gpa)) return self.stop(.nvim_exited);
    while (try self.nvim_client.next()) |msg| switch (msg) {
        .notification => |n| {
            var params = n.params;
            if (std.mem.eql(u8, n.method, "redraw")) {
                const flushed = try self.grids.applyRedraw(self.gpa, &params);
                try self.sendToTerminal(self.grids.terminalOutput());
                if (flushed) {
                    self.noteEnteredWithoutWinEnter();
                    try self.reconcile();
                    try self.draw();
                }
            } else if (std.mem.eql(u8, n.method, nvim.Options.method)) {
                try self.onOptions(&params);
            } else if (try lua_notes.parseNote(n.method, &params)) |note| switch (note) {
                .current => |win| try self.onCurrent(win),
                .float => |win| try self.onCurrentFloat(win),
                .entered => |win| try self.onEnteredFloat(win),
                .reopen => |win| if (self.panes.byWin(win) != null) try self.changes.markReopening(self.gpa, win),
                .split => |sp| if (self.panes.byWin(sp.win) == null) try self.changes.noteSplit(self.gpa, sp),
                .fixed => |fx| self.changes.noteFixed(fx),
                .resize => |rz| try self.onResize(rz),
                .title => |t| try self.titles.set(self.gpa, t),
                .cmdheight => |rows| try self.onCmdheight(rows),
            };
        },
        .request => |r| try self.nvim_client.respondError(r.id, "neorex serves no requests"),
        .response => |r| {
            var result = r.result;
            if (r.id == self.editor.current_win_req) self.editor.current_win_req = null;
            var show_now = false;
            for (self.panes.list.items) |*p| if (p.layer) |*l| if (l.fit == r.id) {
                // the refit redraws before it answers (`place_group`), so
                // the floats are where it left them: settled, and shown
                l.fit = null;
                l.settled = l.group.box;
                show_now = true;
            };
            if (show_now) try self.draw();
            if (r.err) |e| {
                std.debug.print("neovim error: {s}\n", .{e});
            } else if (r.id == self.editor.channel_req) {
                const size = self.panes.byId(model.Pane.startup_id).?.windowSize(self.editor.cmd_rows);
                self.editor.setup_req = try nvim.windows.setup(self.nvim_client, try lua_notes.parseChannel(&result), size[0], size[1]);
                try self.nvim_client.flush();
            } else if (r.id == self.editor.setup_req) {
                const wins = try lua_notes.parseSetup(&result);
                if (self.panes.byId(model.Pane.startup_id)) |launch| launch.neovim_window_handle = wins[0];
                self.editor.ready = true;
                try self.reconcile();
                try self.draw();
                // Only the launching pane existed before setup.
                if (self.early_input.items.len > 0) if (self.panes.byId(model.Pane.startup_id)) |launch| {
                    try self.feed(launch, self.early_input.items);
                };
                self.early_input.clearAndFree(self.gpa);
            }
        },
    };
}

/// Writes what Neovim sent for its terminal with `nvim_ui_send`, such as an
/// OSC 52 copy, to the focused pane's terminal, which Rex reads it from.
/// Before there's one, any pane's will do.
fn sendToTerminal(self: *Daemon, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const p = blk: {
        if (self.focusedPane()) |f| if (f.connected()) break :blk f;
        for (self.panes.list.items) |*q| if (q.connected()) break :blk q;
        return;
    };
    const s = self.surfaces.get(p.id).?;
    s.terminal.writer.writeAll(bytes) catch return self.paneGone(p);
    s.terminal.flush() catch return self.paneGone(p);
}

/// The Lua sent `vim.g.neorex_config`: say what's wrong with it, and do
/// what changed.
fn onOptions(self: *Daemon, params: *msgpack.Decoder) !void {
    var buf: [1024]u8 = undefined;
    var problems: std.Io.Writer = .fixed(&buf);
    const new = try nvim.Options.decode(params, &problems);
    if (problems.end > 0) try warn(self.nvim_client, problems.buffered());
    var effects: [nvim.Options.max_effects]nvim.Options.Effect = undefined;
    for (nvim.Options.diff(self.options, new, &effects)) |e| switch (e) {
        .vim_ui => |v| try setVimUi(self.nvim_client, @tagName(v.func), v.surface == .rex),
        // each comes with the feature it turns on
        .ui_option, .palette => {},
    };
    self.options = new;
    try self.nvim_client.flush();
}

/// Hands `vim.ui.<func>` to Rex's palette, or gives back what it replaced.
/// Without neorex's runtime on 'runtimepath' there's nothing to hand it to.
fn setVimUi(nvim_client: *nvim.Client, func: []const u8, to_rex: bool) !void {
    _ = try nvim_client.execLua(
        \\local ok, ui = pcall(require, 'neorex.ui')
        \\if ok then ui.set(...) end
    , 2);
    try msgpack.writeStr(nvim_client.writer(), func);
    try msgpack.writeBool(nvim_client.writer(), to_rex);
}

/// Shows `lines`, one problem each, as a warning in Neovim.
fn warn(nvim_client: *nvim.Client, lines: []const u8) !void {
    _ = try nvim_client.execLua(
        \\local text = ...
        \\local out = {}
        \\for line in text:gmatch('[^\n]+') do out[#out + 1] = 'neorex: ' .. line end
        \\vim.notify(table.concat(out, '\n'), vim.log.levels.WARN)
    , 1);
    try msgpack.writeStr(nvim_client.writer(), lines);
}

/// Neovim resized a window and put it back: move its pane's borders in Rex
/// instead, one `resize_pane` for each way it changed. The new size comes
/// back like any other, as Rex resizing the pane.
fn onResize(self: *Daemon, rz: lua_notes.Resize) !void {
    const p = self.panes.byWin(rz.win) orelse return;
    if (p.layer != null) return;
    const block = p.rex_block orelse return;
    // zoomed, the pane fills the window whatever its borders say
    if (self.rex_layout.zoomed_block != null) return;
    // the editor spans the Rex window, so its size is the window's
    const window = self.editor.size;
    for ([_]rex.layout.Tree.Direction{ .horizontal, .vertical }, [_]i32{ rz.cols, rz.rows }, 0..) |dir, delta, axis| {
        const b = self.rex_layout.border(&block, dir) orelse continue;
        const n = self.rex_layout.node(b.split);
        const across = model.sizing.scaled(window[axis], n.rect[2 + axis]);
        const ratio = model.sizing.movedRatio(n.kind.split.ratio, delta, across, b.side == .before) orelse continue;
        self.rex_layout.setRatio(b.split, ratio);
        try self.rex_session.request(.resize_pane, "session.resize_pane", .{
            .session_id = self.rex_session.session_id,
            .direction = @tagName(dir),
            .before_block_id = @as([]const u8, &b.before_block),
            .after_block_id = @as([]const u8, &b.after_block),
            .ratio = ratio,
        });
    }
}

/// 'cmdheight' changed: give each window the rows its pane no longer keeps
/// for the command line, or take them back.
fn onCmdheight(self: *Daemon, rows: u32) !void {
    if (rows == self.editor.cmd_rows) return;
    self.editor.cmd_rows = rows;
    for (self.panes.list.items) |*p| try self.sizeWindow(p);
    try self.nvim_client.flush();
}

/// Neovim's current window changed: focus its pane in Rex.
fn onCurrent(self: *Daemon, win: i64) !void {
    // sent before our own change ran; the report after it is coming
    if (self.editor.current_win_req != null) return;
    self.editor.current_float = 0;
    self.editor.current_win = win;
    const p = self.panes.byWin(win) orelse return;
    try self.fitUiTo(p);
    try self.draw();
    try self.rex_session.focus(p.rex_block);
}

/// A float became current: if it's in a floating pane, focus that.
fn onCurrentFloat(self: *Daemon, win: i64) !void {
    self.editor.current_float = win;
    const p = self.layerOfWin(win) orelse return;
    try self.rex_session.focus(p.rex_block);
}

/// A float took focus. Usually before it's drawn, so the next flush gives
/// its group a floating pane; if it's already showing in a pane, now.
fn onEnteredFloat(self: *Daemon, win: i64) !void {
    self.editor.noteEntered(win);
    if (!self.editor.ready or self.grids.gridOf(win) == null or self.layerOfWin(win) != null) return;
    try self.reconcileLayers();
    try self.nvim_client.flush();
    try self.draw();
}

/// The cursor is in a float entered with autocommands off, as
/// `model.policy.enteredWithoutWinEnter` decides: count it as entered, so the reconcile
/// after this flush gives its group a floating pane, focused once Rex makes it.
fn noteEnteredWithoutWinEnter(self: *Daemon) void {
    const win = model.policy.enteredWithoutWinEnter(&self.grids, self.editor.enteredFloats()) orelse return;
    self.editor.noteEntered(win);
    self.editor.current_float = win;
}

/// Matches panes to windows, as `model.policy.reconcile` decides: panes whose
/// windows closed hang up, ordinary windows are made external, and new
/// external ones get panes. Then every window is sized to its pane.
fn reconcile(self: *Daemon) !void {
    if (!self.editor.ready) return;
    var todo = try model.policy.reconcile(self.gpa, &self.panes, &self.grids, &self.changes);
    defer todo.deinit(self.gpa);
    for (todo.gone.items) |win| self.titles.forget(self.gpa, win);
    for (todo.closed.items) |i| {
        // close the Rex pane ourselves: Rex can keep a pane open after its
        // helper exits (as when neo-tree opens and closes quickly), showing
        // "exited". Before Rex answers there's no block yet, and
        // onSplitMade closes it.
        if (self.panes.list.items[i].rex_block) |*b| try self.rex_session.closeBlock(b);
        self.removePane(i);
    }
    if (todo.stop) return self.stop(.pane_gone);
    for (todo.adopt.items) |win| {
        const size = if (self.panes.byWin(win)) |p| p.windowSize(self.editor.cmd_rows) else self.newWindowSize(win);
        try nvim.windows.adopt(self.nvim_client, win, size[0], size[1]);
    }
    for (todo.new_pane.items) |win| try self.newPane(win);
    for (self.panes.list.items) |*p| try self.sizeWindow(p);
    try self.reconcileLayers();
    try self.nvim_client.flush();
}

/// A guess until the new pane says its size: half the pane it splits, or a
/// fixed-size window's size.
fn newWindowSize(self: *const Daemon, win: i64) [2]u32 {
    const sp = self.changes.splitOf(win);
    if (self.fixedPlace(sp)) |fx| {
        const size = model.sizing.fixedPaneSize(fx.fit, sp.side_by_side);
        return .{ size[0], @max(size[1] -| self.editor.cmd_rows, 1) };
    }
    return model.sizing.newWindowSize(self.splitFrom(sp), sp.side_by_side, self.editor.cmd_rows);
}

/// Where fixed-size window `sp` opens: beside the smallest part of Rex's layout that
/// holds all our tiled panes, like Neovim's :topleft at the editor's edge.
/// Null for an ordinary split, or before Rex has shown us a layout.
fn fixedPlace(self: *const Daemon, sp: lua_notes.Split) ?struct { anchor: [42]u8, fit: model.sizing.Fixed } {
    if (sp.fixed_cells == 0) return null;
    const window = self.editor.size;
    const edge = self.rex_layout.edgeAround(OurTiledBlocks{ .panes = &self.panes }) orelse return null;
    const id = self.rex_layout.idOf(edge) orelse return null;
    if (id.len != 42) return null;
    return .{
        .anchor = id[0..42].*,
        // the editor spans the Rex window, so its size is the window's
        .fit = model.sizing.fixed(window, self.rex_layout.node(edge).rect, sp.fixed_cells, sp.side_by_side, self.editor.cmd_rows),
    };
}

/// Claims the blocks of our tiled panes, for `layout.Tree.edgeAround`.
const OurTiledBlocks = struct {
    panes: *const model.Panes,
    pub fn isOurs(self: OurTiledBlocks, block: []const u8) bool {
        const p = self.panes.byBlock(block) orelse return false;
        return p.layer == null;
    }
};

/// The pane a new window splits: its origin's, else the focused one.
fn splitFrom(self: *const Daemon, sp: lua_notes.Split) ?*model.Pane {
    if (sp.from != 0) if (self.panes.byWin(sp.from)) |p| return p;
    return self.focusedPane();
}

// Rex

fn onRex(self: *Daemon) !void {
    if (!try self.rex_session.read()) return self.loop.remove(self.rex_session.client.fd());
    while (try self.rex_session.next()) |update| switch (update) {
        .split_made => |made| try self.onSplitMade(made.pane, made.block),
        // a floating pane that failed leaves its floats drawn in the pane
        .split_failed, .layer_failed => |failed| if (self.panes.byId(failed.pane)) |p| {
            p.closing = .request_failed;
        },
        .layer_made => |made| try self.onLayerMade(made.pane, made.block, made.layer),
        .layer_resized => |id| if (self.panes.byId(id)) |p| if (p.layer) |*l| {
            l.bounds_asked -|= 1;
        },
        .layout => |wins| try self.onLayout(wins),
        .focus_moved => |block| try self.onRexFocus(block),
    };
}

/// Rex made the pane's split: link the block and let Rex size it.
fn onSplitMade(self: *Daemon, pane_id: u32, block: []const u8) !void {
    // its window closed while Rex made it: nothing will draw there
    const p = self.panes.byId(pane_id) orelse return self.rex_session.closeBlock(block);
    p.rex_block = rex.ids.block(block) catch blk: {
        std.debug.print("neorex daemon: not a block id: {s}\n", .{block});
        break :blk null;
    };
    try self.rex_session.disown(block);
    if (p.neovim_window_handle == self.editor.current_win) try self.rex_session.focus(p.rex_block);
}

/// Rex made the floating pane's layer: link it, and focus it if its float is current.
fn onLayerMade(self: *Daemon, pane_id: u32, block: []const u8, layer: ?[]const u8) !void {
    // its floats closed while Rex made it: nothing will draw there
    const p = self.panes.byId(pane_id) orelse {
        if (layer) |id| return self.rex_session.closeLayer(id);
        return self.rex_session.closeBlock(block);
    };
    p.rex_block = rex.ids.block(block) catch blk: {
        std.debug.print("neorex daemon: not a block id: {s}\n", .{block});
        break :blk null;
    };
    try self.rex_session.disown(block);
    const l = &p.layer.?;
    if (layer) |id| l.id = rex.ids.layer(id) catch null;
    l.bounds_asked -|= 1;
    if (self.editor.current_float != 0 and self.layerOfWin(self.editor.current_float) == p) try self.rex_session.focus(p.rex_block);
}

/// The user focused one of our panes in Rex: make its window current.
fn onRexFocus(self: *Daemon, block: []const u8) !void {
    const p = self.panes.byBlock(block) orelse return;
    if (p.layer) |*l| {
        // clicked into a floating pane: into one of its floats, if not there
        if (self.editor.current_float != 0 and self.layerOfWin(self.editor.current_float) == p) return;
        const win = self.focusableIn(&l.group) orelse return;
        self.editor.current_float = win;
        _ = try nvim.windows.setCurrent(self.nvim_client, win);
        try self.nvim_client.flush();
        return;
    }
    const win = p.neovim_window_handle orelse return;
    // back from a float to the window under it counts as a move
    if (win == self.editor.current_win and self.editor.current_float == 0) return;
    self.editor.current_float = 0;
    try self.makeCurrent(p);
    try self.nvim_client.flush();
    try self.draw();
}

/// A newer view: where our panes sit, so the editor and floats fit.
fn onLayout(self: *Daemon, wins: []const std.json.Value) !void {
    try self.readLayout(wins);
    if (self.focusedPane()) |f| try self.fitUiTo(f);
    try self.nvim_client.flush();
    try self.draw();
}

/// Remembers which Rex window holds our panes, and where each sits in it.
fn readLayout(self: *Daemon, wins: []const std.json.Value) !void {
    for (wins) |w| {
        var blocks = try rex.layout.readWindow(self.gpa, w);
        defer blocks.deinit(self.gpa);
        for (blocks.floating.items) |f| self.onLayerBounds(f.block, f.rect);
        var ours = false;
        for (blocks.tiled.items) |t| if (self.panes.byBlock(t.block)) |p| {
            p.rect = t.rect;
            ours = true;
        };
        if (!ours) continue;
        try self.rex_layout.read(self.gpa, w);
        const id = rex.json.getStr(w, "window_id") orelse continue;
        if (id.len == 43) self.rex_session.window = id[0..43].*;
        self.titles.readWindow(self.gpa, &self.panes, w, self.rex_session.windowLabelLanding());
    }
}

/// A floating layer of ours somewhere else: the user moved it, so its
/// floats follow, and from now on its size is theirs.
fn onLayerBounds(self: *Daemon, block: []const u8, bounds: rex.layout.Rect) void {
    const p = self.panes.byBlock(block) orelse return;
    const l = if (p.layer) |*l| l else return;
    // a view from before Rex did what we asked
    if (l.bounds_asked > 0) return;
    if (self.sameBounds(bounds, l.bounds)) return;
    l.bounds = bounds;
    l.user_placed = true;
    self.sizeLayer(p, self.layerSize(bounds)) catch {};
}

// floating panes

/// Matches floating panes to groups of floats: new groups get one, and
/// those whose group closed hang up. A floating pane opens at the size its
/// floats ask for, then its size is Rex's: when they ask again, Rex may
/// grant it (`onFloatsMoved`), and either way they fit what Rex gives.
fn reconcileLayers(self: *Daemon) !void {
    var buf: [nvim_ui.FloatGroups.max_groups]nvim_ui.FloatGroups.Group = undefined;
    const groups = if (self.rex_session.conn != .closed) nvim_ui.FloatGroups.find(&self.grids, self.editor.enteredFloats(), &buf) else buf[0..0];
    var i = self.panes.list.items.len;
    while (i > 0) {
        i -= 1;
        const p = &self.panes.list.items[i];
        const l = if (p.layer) |*l| l else continue;
        const g = for (groups) |*g| {
            if (g.key == l.group.key) break g;
        } else {
            // without an id Rex hasn't answered yet: the answer closes it
            if (l.id) |*id| try self.rex_session.closeLayer(id);
            if (p.closing == null) p.closing = .window_closed;
            self.removePane(i);
            continue;
        };
        l.group = g.*;
        // Floats that move or resize themselves, as which-key's do on every
        // key, ask for the pane's size again. Once per move of their own:
        // where a refit lands, even if not quite where asked, is settled,
        // so this never chases itself.
        if (l.fit == null and !std.mem.eql(i64, &l.group.box, &l.settled)) {
            l.settled = l.group.box;
            try self.onFloatsMoved(p);
        }
    }
    for (groups) |g| {
        if (self.panes.byLayerKey(g.key) == null) try self.newLayer(g);
    }
}

/// A floating pane's floats moved or resized themselves: a request for
/// another size and place, which Rex grants as far as the window allows,
/// unless the user placed the pane. Either way the floats end up fitting
/// the pane Rex gives, and nothing is drawn until then.
fn onFloatsMoved(self: *Daemon, p: *model.Pane) !void {
    const l = &p.layer.?;
    // the user's size wins; and until Rex has made it, there's nothing to ask
    if (l.user_placed or l.id == null or p.rex_block == null) return self.refit(p);
    const bounds = self.layerBounds(l.group) orelse return self.refit(p);
    if (!self.sameBounds(bounds, l.bounds)) {
        try self.rex_session.resizeLayer(p.id, &l.id.?, bounds);
        l.bounds = bounds;
        l.bounds_asked += 1;
    }
    try self.sizeLayer(p, self.layerSize(bounds));
}

/// A floating pane's terminal is a size we didn't ask for: a Rex app owns
/// it and sizes it itself, so stop waiting for the sizes we ask for.
fn noteLayerSize(p: *model.Pane) void {
    const l = if (p.layer) |*l| l else return;
    const size = p.terminal_size orelse return;
    if (!std.mem.eql(u32, &size, &l.size_asked)) l.size_refused = true;
}

/// Gives a floating pane's terminal `size` and fits its floats to it. No
/// app sizes that terminal (none owns it), so we ask Rex, and the floats fit
/// once it says its size (`handleResize`), or once the wait is over.
fn sizeLayer(self: *Daemon, p: *model.Pane, size: [2]u32) !void {
    const current = p.terminal_size orelse return;
    if (std.mem.eql(u32, &current, &size)) return self.refit(p);
    p.layer.?.size_asked = size;
    try self.rex_session.resizeTerminal(&p.rex_block.?, size[0], size[1]);
    if (p.layer.?.size_refused) return self.refit(p);
    p.awaiting_layout = true;
    try self.addTimer(.layout_timer, layout_wait_ms);
}

/// Fits a floating pane's floats to it, holding it back until they do.
fn refit(self: *Daemon, p: *model.Pane) !void {
    if (try self.followLayer(p)) |req| p.layer.?.fit = req;
}

/// Bounds for a floating pane on `g`, as fractions of the window: the cells
/// its floats asked for, with the frame Rex draws inside them, so it covers
/// nothing they kept clear of, such as the statusline under which-key. Too
/// small to hold the frame and a cell, as a one-line notification is, it
/// grows evenly around them.
fn layerBounds(self: *const Daemon, g: nvim_ui.FloatGroups.Group) ?[4]f64 {
    const grid1 = self.grids.get(1) orelse return null;
    if (grid1.width == 0 or grid1.height == 0) return null;
    const sw: f64 = @floatFromInt(grid1.width);
    const sh: f64 = @floatFromInt(grid1.height);
    const b = g.box;
    const cells_w = @max(b[2], layer_frame[0] + 1);
    const cells_h = @max(b[3], layer_frame[1] + 1);
    const w = @min(@as(f64, @floatFromInt(cells_w)) / sw, 1);
    const h = @min(@as(f64, @floatFromInt(cells_h)) / sh, 1);
    const col = b[1] - @divFloor(cells_w - b[2], 2);
    const row = b[0] - @divFloor(cells_h - b[3], 2);
    const x = std.math.clamp(@as(f64, @floatFromInt(col)) / sw, 0, 1 - w);
    const y = std.math.clamp(@as(f64, @floatFromInt(row)) / sh, 0, 1 - h);
    return .{ x, y, w, h };
}

/// The terminal size, cols x rows, inside a floating pane at `bounds`: its
/// cells on grid 1, less the frame Rex draws around it.
fn layerSize(self: *const Daemon, bounds: [4]f64) [2]u32 {
    const grid1 = self.grids.get(1) orelse return model.sizing.rex_default_size;
    const cells = [2]i64{
        @intFromFloat(@round(bounds[2] * @as(f64, @floatFromInt(grid1.width)))),
        @intFromFloat(@round(bounds[3] * @as(f64, @floatFromInt(grid1.height)))),
    };
    return .{ @intCast(@max(cells[0] - layer_frame[0], 1)), @intCast(@max(cells[1] - layer_frame[1], 1)) };
}

fn newLayer(self: *Daemon, g: nvim_ui.FloatGroups.Group) !void {
    const bounds = self.layerBounds(g) orelse return;
    const pane = try self.panes.addForGroup(self.gpa, g);
    pane.layer.?.bounds = bounds;
    // until Rex makes it, views don't show where it is
    pane.layer.?.bounds_asked = 1;
    const pane_id = pane.id;
    const size = self.layerSize(bounds);
    pane.layer.?.size_asked = size;

    var id_buf: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buf, "{d}", .{pane_id});
    try self.rex_session.newLayer(pane_id, bounds, .{
        .block = .{
            .flavor = "com.superlogical.terminal.shell",
            .label = "neorex",
            .options = .{
                .shell = "none",
                // a login session prints "Last login" before the pane draws
                .login = false,
                .command = &[_][]const u8{ self.exe, "pane", self.sock, id },
                // the size it shows at: no Rex app sizes a floating pane's
                // terminal (the block has no owner once we disown it), so
                // without this it stays 80x24, and Rex shows only the top left
                // of one bigger than the pane, as which-key's
                .size = .{ .columns = size[0], .rows = size[1] },
            },
        },
    });
}

/// Within half a cell of each other on grid 1.
fn sameBounds(self: *const Daemon, a: [4]f64, b: [4]f64) bool {
    const grid1 = self.grids.get(1) orelse return true;
    const half = [2]f64{ 0.5 / @as(f64, @floatFromInt(@max(grid1.width, 1))), 0.5 / @as(f64, @floatFromInt(@max(grid1.height, 1))) };
    for (a, b, 0..) |x, y, i| if (@abs(x - y) >= half[i % 2]) return false;
    return true;
}

/// Fits a floating pane's floats to where it is and the size Rex gave it.
/// Returns the request's id, if it sent one.
fn followLayer(self: *Daemon, p: *model.Pane) !?u32 {
    const l = if (p.layer) |*l| l else return null;
    const cols, const rows = p.terminal_size orelse return null;
    const grid1 = self.grids.get(1) orelse return null;
    if (grid1.width == 0 or grid1.height == 0) return null;
    // somewhere on grid 1, or Neovim moves the floats back onto it and
    // they never get there
    const w = @min(cols, grid1.width);
    const h = @min(rows, grid1.height);
    const at_row: i32 = @as(i32, @intFromFloat(@round(l.bounds[1] * @as(f64, @floatFromInt(grid1.height))))) + @divFloor(layer_frame[1], 2);
    const at_col: i32 = @as(i32, @intFromFloat(@round(l.bounds[0] * @as(f64, @floatFromInt(grid1.width))))) + @divFloor(layer_frame[0], 2);
    const row = std.math.clamp(at_row, 0, @as(i32, @intCast(grid1.height - h)));
    const col = std.math.clamp(at_col, 0, @as(i32, @intCast(grid1.width - w)));
    const g = l.group;
    if (std.mem.eql(i64, &g.box, &.{ row, col, w, h })) return null;
    var wins: [16]i64 = undefined;
    var n: usize = 0;
    for (g.topGrids()) |top| if (self.grids.winOn(top)) |on| {
        wins[n] = on.win;
        n += 1;
    };
    if (n == 0) return null;
    return try nvim.windows.placeGroup(self.nvim_client, wins[0..n], row, col, w, h);
}

/// The floating pane showing float `win`, if one does.
fn layerOfWin(self: *const Daemon, win: i64) ?*model.Pane {
    const grid = self.grids.gridOf(win) orelse return null;
    const top = (self.grids.place(grid) orelse return null).top;
    if (top == 0) return null;
    for (self.panes.list.items) |*p| if (p.layer) |*l| if (l.group.hasTop(top)) return p;
    return null;
}

/// A float in group `g` that takes focus: the input of a picker, which
/// stacks above its box.
fn focusableIn(self: *const Daemon, g: *const nvim_ui.FloatGroups.Group) ?i64 {
    var best: ?nvim_ui.Grids.Win = null;
    for (self.grids.wins.keys(), self.grids.wins.values()) |id, w| {
        if (w.kind != .float or !w.float.focusable) continue;
        const top = (self.grids.place(id) orelse continue).top;
        if (top == 0 or !g.hasTop(top)) continue;
        if (best == null or w.float.zindex > best.?.float.zindex) best = w;
    }
    return if (best) |w| w.win else null;
}

// shared

/// Draws every pane that changed.
fn draw(self: *Daemon) !void {
    const focused = self.focusedPane();
    // floats in floating panes stay out of the others
    var skip_buf: [nvim_ui.FloatGroups.max_groups * 16]u32 = undefined;
    var skip_n: usize = 0;
    for (self.panes.list.items) |p| if (p.layerHides()) for (p.layer.?.group.topGrids()) |t| {
        if (skip_n == skip_buf.len) break;
        skip_buf[skip_n] = t;
        skip_n += 1;
    };
    var i = self.panes.list.items.len;
    while (i > 0) {
        i -= 1;
        // backwards, so removing this pane leaves the ones still to draw in place
        const p = &self.panes.list.items[i];
        const s = self.surfaces.get(p.id) orelse continue;
        // Decisions use `terminal_size`, and drawing uses the view's size,
        // so the two must always match.
        std.debug.assert(std.mem.eql(u32, &p.terminal_size.?, &.{ s.view.cols, s.view.rows }));
        // a floating pane waiting on its refit shows nothing yet; what
        // changes meanwhile is marked drawn below, so it draws whole once shown
        if (p.layer != null and !p.layerShown()) {
            s.view.full = true;
            continue;
        }
        const drawn = if (p.layer) |*l| blk: {
            var mbuf: [nvim_ui.Grids.max_floats]nvim_ui.Grids.Placed = undefined;
            const members = nvim_ui.FloatGroups.members(&self.grids, &l.group, &mbuf);
            s.forwarder.grid = if (members.len > 0) members[0].grid else 1;
            // the terminal's top left is where its editor floats start
            const origin = [2]i32{ @intCast(l.group.box[0]), @intCast(l.group.box[1]) };
            break :blk s.view.frameFloats(&self.grids, members, origin, &s.terminal.writer) catch false;
        } else s.view.frame(&self.grids, self.gridOfPane(p), .{
            .focused = p == focused,
            .origin = self.paneOrigin(p),
            .skip = skip_buf[0..skip_n],
        }, &s.terminal.writer) catch false;
        setTargets(&s.forwarder, s.view.drawnFloats());
        if (drawn) s.terminal.flush() catch try self.paneGone(p);
    }
    // drawn into one pane at most; done with them
    if (self.grids.msg_grid) |id| if (self.grids.get(id)) |m| {
        m.dirty.unsetAll();
        m.scrolls_len = 0;
    };
    for (self.grids.wins.keys(), self.grids.wins.values()) |id, w| if (w.kind == .float) if (self.grids.get(id)) |f| {
        f.dirty.unsetAll();
        f.scrolls_len = 0;
    };
}

/// Mouse events on the floats drawn go to their grids.
fn setTargets(f: *nvim.Forwarder, rects: []const nvim_ui.PaneView.Rect) void {
    var buf: [nvim.Forwarder.max_targets]nvim.Forwarder.Target = undefined;
    const n = @min(rects.len, buf.len);
    for (rects[0..n], buf[0..n]) |r, *t| t.* = .{ .grid = r.grid, .row = r.row, .col = r.col, .width = r.width, .height = r.height };
    f.setTargets(buf[0..n]);
}

/// Where pane `p`'s top left sits on grid 1: row, col.
fn paneOrigin(self: *const Daemon, p: *const model.Pane) [2]i32 {
    const r = p.rect orelse return .{ 0, 0 };
    const grid1 = self.grids.get(1) orelse return .{ 0, 0 };
    return .{
        @intFromFloat(@round(r[1] * @as(f64, @floatFromInt(grid1.height)))),
        @intFromFloat(@round(r[0] * @as(f64, @floatFromInt(grid1.width)))),
    };
}

/// Asks Neovim for the window to fit the pane, unless it already was.
fn sizeWindow(self: *Daemon, p: *model.Pane) !void {
    if (!p.connected() or p.awaiting_layout) return;
    const win = p.neovim_window_handle orelse return;
    const grid = self.grids.gridOf(win) orelse return;
    const size = p.windowSize(self.editor.cmd_rows);
    const last = p.last_asked_win_size;
    if (last.grid == grid and last.cols == size[0] and last.rows == size[1]) return;
    p.last_asked_win_size = .{ .grid = grid, .cols = size[0], .rows = size[1] };
    try nvim.windows.size(self.nvim_client, win, size[0], size[1]);
}

/// Makes the pane's window Neovim's current one, sized to the pane.
fn makeCurrent(self: *Daemon, pane: *model.Pane) !void {
    const win = pane.neovim_window_handle.?;
    self.editor.current_win = win;
    self.editor.current_win_req = try nvim.windows.setCurrent(self.nvim_client, win);
    try self.fitUiTo(pane);
}

/// Resizes Neovim's UI to fit pane `p`, unless it fits already.
/// `model.Editor.pendingSize` decides the size. The resize is flushed.
fn fitUiTo(self: *Daemon, p: *const model.Pane) !void {
    const size = self.editor.pendingSize(p) orelse return;
    try self.nvim_client.uiTryResize(size[0], size[1]);
    self.editor.size = size;
}

/// The pane showing Neovim's current window; before setup, the launcher's.
fn focusedPane(self: *const Daemon) ?*model.Pane {
    if (self.editor.current_win == 0) return self.panes.byId(model.Pane.startup_id);
    return self.panes.byWin(self.editor.current_win);
}

/// The grid showing the pane's window, if it has one yet.
fn gridOfPane(self: *const Daemon, pane: *const model.Pane) ?u32 {
    const win = pane.neovim_window_handle orelse return null;
    return self.grids.gridOf(win);
}
