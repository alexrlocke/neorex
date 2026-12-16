//! `neorex daemon BASE [nvim args]`: the background half of `neorex`. Takes
//! the launching pane's terminal, runs Neovim with `--listen`, and shows
//! each of its windows in a Rex pane (see `Daemon`). Exits when Neovim does
//! or the last pane goes away.

const std = @import("std");
const net = std.Io.net;
const Loop = @import("loop.zig").Loop;
const Daemon = @import("Daemon.zig");
const Surface = @import("Surface.zig");
const host = @import("handoff").host;

const rex = @import("rex");
const nvim = @import("nvim");

/// Longest path a Unix socket takes on macOS, less one for the terminator.
pub const max_path = 103;

/// `$TMPDIR/neorex-PID`, which every daemon file is named from.
pub fn basePath(buf: []u8) ![]const u8 {
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    const dir = std.mem.trimEnd(u8, tmp, "/");
    const base = try std.fmt.bufPrint(buf, "{s}/neorex-{d}", .{ dir, std.c.getpid() });
    // room for the longest suffix
    if (base.len + ".nvim.sock".len > max_path) return error.NameTooLong;
    return base;
}

/// `base` plus `suffix`, such as `.sock`.
pub fn path(buf: []u8, base: []const u8, suffix: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix });
}

/// Runs the daemon until Neovim quits or the last pane closes, and returns
/// the status to exit with.
///
/// The status is 0, unless Neovim exits before the daemon is ready, as it
/// does for a bad argument or `--version`. Then the daemon never signals
/// that it's ready and returns Neovim's own status. Everything Neovim
/// printed is in the log, which the launcher shows.
pub fn run(gpa: std.mem.Allocator, io: std.Io, base: []const u8, nvim_args: []const []const u8) !u8 {
    // out of the pane's session, so closing the pane doesn't signal us
    _ = std.c.setsid();

    var sock_buf: [max_path + 1]u8 = undefined;
    var nvim_sock_buf: [max_path + 1]u8 = undefined;
    var log_buf: [max_path + 1]u8 = undefined;
    const sock = try path(&sock_buf, base, ".sock");
    const nvim_sock = try path(&nvim_sock_buf, base, ".nvim.sock");
    const log = try path(&log_buf, base, ".log");
    // before the ready byte, so the launcher reports a missing server
    const rex_url = rex.server.url(gpa, io) catch |err| {
        std.debug.print("neorex daemon: no Rex server: REX_SERVER is unset and `rex server status` gave no endpoint\n", .{});
        return err;
    };
    defer gpa.free(rex_url);
    const session_id = rex.server.sessionId(gpa, io) catch |err| {
        std.debug.print("neorex daemon: no Rex session: `rex whoami` gave no session for REX_BLOCK\n", .{});
        return err;
    };
    defer gpa.free(session_id);
    var exe_buf: [1024]u8 = undefined;
    const exe = exe_buf[0..try std.process.executablePath(io, &exe_buf)];

    const addr = try net.UnixAddress.init(sock);
    std.Io.Dir.cwd().deleteFile(io, sock) catch {};
    // open until we exit: every new pane's helper connects here
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    defer std.Io.Dir.cwd().deleteFile(io, sock) catch {};

    // Neovim starts before the daemon says it's ready. If Neovim exits at
    // once, the launcher can then show why instead of opening a pane.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var cmd_buf: [nvim.runtime.cmd_len]u8 = undefined;
    try argv.appendSlice(gpa, &.{ "nvim", "--headless", "--listen", nvim_sock, "--cmd", try nvim.runtime.cmd(io, &cmd_buf) });
    try argv.appendSlice(gpa, nvim_args);
    // Neovim inherits our stderr, which is the log. Its stdout goes there
    // too, since that's where `--version` prints.
    const log_file: std.Io.File = .{ .handle = std.posix.STDERR_FILENO, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .{ .file = log_file } });
    var nvim_running = true;
    // after the terminals are restored: SIGHUP makes Neovim save swap files and exit
    defer if (nvim_running) {
        _ = std.c.kill(child.id.?, .HUP);
        _ = child.wait(io) catch {};
    };

    var nvim_buf: [16 * 1024]u8 = undefined;
    // Neovim makes its socket a moment after it starts. Keep trying for up
    // to 2 s, but stop as soon as Neovim exits.
    var nvim_client = for (0..200) |_| {
        if (nvim.Client.connect(io, nvim_sock, &nvim_buf)) |client| break client else |_| {}
        var wait_status: c_int = 0;
        if (std.c.waitpid(child.id.?, &wait_status, std.c.W.NOHANG) > 0) {
            nvim_running = false;
            const status: u32 = @bitCast(wait_status);
            return if (std.c.W.IFEXITED(status)) std.c.W.EXITSTATUS(status) else 1;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    defer nvim_client.deinit(gpa);

    // One byte on stdout tells the launcher we're ready, with Neovim running
    // and the socket listening. After that, stdout goes nowhere.
    if (std.c.write(std.posix.STDOUT_FILENO, "r", 1) != 1) return error.LauncherGone;
    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
    if (devnull >= 0) {
        _ = std.c.dup2(devnull, std.posix.STDOUT_FILENO);
        _ = std.c.close(devnull);
    }

    const rex_block: ?rex.ids.Block = if (env("REX_BLOCK")) |b| rex.ids.block(b) catch blk: {
        std.debug.print("neorex daemon: REX_BLOCK isn't a block id: {s}\n", .{b});
        break :blk null;
    } else null;
    const launch_surface = try takePane(gpa, io, &server);
    var launch_owned = true;
    defer if (launch_owned) launch_surface.destroy(gpa, io, true);

    var rex_buf: [16 * 1024]u8 = undefined;
    var rex_client: rex.Client = try .connect(gpa, io, rex_url, .{ .name = "neorex" }, &rex_buf);
    defer rex_client.deinit(gpa);

    var loop: Loop = try .init();
    defer loop.deinit();
    for ([_]std.c.SIG{ .TERM, .INT, .HUP }) |sig| try loop.addSignal(sig, @backingInt(Daemon.Token.signal));
    try loop.addRead(nvim_client.readFd(), @backingInt(Daemon.Token.nvim_socket));
    try loop.addRead(server.socket.handle, @backingInt(Daemon.Token.helper_listener));
    try loop.addRead(rex_client.fd(), @backingInt(Daemon.Token.rex_socket));

    var d: Daemon = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
        .nvim_client = &nvim_client,
        .rex_session = .{ .gpa = gpa, .client = &rex_client, .session_id = session_id },
        .exe = exe,
        .sock = sock,
    };
    // first: terminals restored and panes hung up before anything else ends
    defer d.deinit();
    launch_owned = false;
    try d.start(rex_block, launch_surface);

    const stop_reason = try d.run(&server);
    std.debug.print("neorex daemon: {t}\n", .{stop_reason});
    // a clean end needs no log
    std.Io.Dir.cwd().deleteFile(io, log) catch {};
    return 0;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |v| std.mem.span(v) else null;
}

/// Waits up to 5 s for the launcher's helper and takes its terminal.
fn takePane(gpa: std.mem.Allocator, io: std.Io, server: *net.Server) !*Surface {
    var fds = [_]std.c.pollfd{.{ .fd = server.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 5000) catch 0) == 0) return error.NoPane;
    const hello = try host.accept(server, io);
    errdefer hello.close(io);
    return Surface.create(gpa, hello.stream, hello.tty);
}

test "base path fits a socket" {
    var buf: [256]u8 = undefined;
    const base = try basePath(&buf);
    try std.testing.expect(std.mem.indexOf(u8, base, "/neorex-") != null);
    var sock: [max_path + 1]u8 = undefined;
    try std.testing.expect((try path(&sock, base, ".nvim.sock")).len <= max_path);
}
