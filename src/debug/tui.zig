//! `neorex debug-tui`: runs Neovim in this terminal through neorex's own
//! grid and renderer. Ctrl+Q or :q quits.

const std = @import("std");
const Grids = @import("screen").Grids;
const render = @import("screen").render;
const nvim = @import("nvim");

const term = @import("term");

/// Runs `nvim --embed` plus `nvim_args`.
pub fn run(gpa: std.mem.Allocator, io: std.Io, nvim_args: []const []const u8) !void {
    var out_buf: [64 * 1024]u8 = undefined;
    var terminal = try term.Terminal.init(std.posix.STDIN_FILENO, &out_buf);
    defer terminal.deinit();

    var signals = try term.Signals.init(&.{.WINCH});
    defer signals.deinit();

    const out = &terminal.writer;
    try out.writeAll(term.modes.editor_on);
    defer out.writeAll(term.modes.editor_off) catch {};
    try terminal.flush();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var cmd_buf: [nvim.runtime.cmd_len]u8 = undefined;
    try argv.appendSlice(gpa, &.{ "nvim", "--embed", "--cmd", try nvim.runtime.cmd(io, &cmd_buf) });
    try argv.appendSlice(gpa, nvim_args);

    var nvim_buf: [4096]u8 = undefined;
    var nvim_client = try nvim.Nvim.spawn(io, argv.items, &nvim_buf);
    defer nvim_client.deinit(gpa);

    // without ext_multigrid everything is grid 1
    var grids: Grids = .{};
    defer grids.deinit(gpa);

    const ws = try terminal.size();
    // termcolors: unset colors stay the terminal's, so the theme shows through
    try nvim_client.uiAttach(ws.col, ws.row, .{ .ext_termcolors = true });

    var forwarder: nvim.Forwarder = .{};
    var buf: [4096]u8 = undefined;
    while (true) {
        var fds = [_]std.c.pollfd{
            .{ .fd = terminal.fd, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = signals.read_fd, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = nvim_client.readFd(), .events = std.c.POLL.IN, .revents = 0 },
        };
        const ready = std.c.poll(&fds, fds.len, -1);
        if (ready < 0) {
            if (std.c.errno(ready) == .INTR) continue;
            return error.PollFailed;
        }

        if (fds[1].revents != 0) {
            const fired = try signals.drain();
            if (fired.contains(.WINCH)) {
                const size = try terminal.size();
                try nvim_client.uiTryResize(size.col, size.row);
            }
        }

        if (fds[2].revents != 0) {
            if (!try nvim_client.read(gpa)) return;
            while (try nvim_client.next()) |msg| switch (msg) {
                .notification => |note| if (std.mem.eql(u8, note.method, "redraw")) {
                    var params = note.params;
                    if (try grids.applyRedraw(gpa, &params)) if (grids.get(1)) |grid| {
                        try render.frame(grid, &grids.palette, grids.cursor.at(grid.cursor_row, grid.cursor_col), out);
                        try terminal.flush();
                    };
                },
                // nothing here serves requests; neovim would wait forever
                .request => |r| try nvim_client.respondError(r.id, "neorex debug-tui serves no requests"),
                .response => {},
            };
        }

        if (fds[0].revents != 0) {
            const n = std.c.read(terminal.fd, &buf, buf.len);
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue;
                return error.ReadFailed;
            }
            if (n == 0) return;
            if (!try forwarder.feed(&nvim_client, buf[0..@intCast(n)])) return;
        }
    }
}
