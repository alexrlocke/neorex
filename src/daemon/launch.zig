//! `neorex [nvim args]`: opens Neovim in this pane. Starts the daemon in the
//! background, then hands it this terminal and waits as its pane helper.
//!
//! If Neovim exits before the daemon is ready, as it does for a bad
//! argument or `--version`, no pane is opened. neorex prints what Neovim
//! printed and exits with Neovim's status, just as `nvim` would.

const std = @import("std");
const serve = @import("serve.zig");
const rex_server = @import("rex").server;
const helper = @import("handoff").helper;

pub fn run(gpa: std.mem.Allocator, io: std.Io, nvim_args: []const []const u8) !void {
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0) return error.NotATerminal;
    // each window becomes a Rex pane. REX_SERVER may be unset; the daemon
    // then finds the local server
    if (!rex_server.inRex()) {
        std.debug.print("neorex: run it in a Rex pane\n", .{});
        return error.NotInRex;
    }

    var base_buf: [serve.max_path + 1]u8 = undefined;
    var sock_buf: [serve.max_path + 1]u8 = undefined;
    var log_buf: [serve.max_path + 1]u8 = undefined;
    const base = try serve.basePath(&base_buf);
    const sock = try serve.path(&sock_buf, base, ".sock");
    const log_path = try serve.path(&log_buf, base, ".log");

    var exe_buf: [1024]u8 = undefined;
    const exe = exe_buf[0..try std.process.executablePath(io, &exe_buf)];
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ exe, "daemon", base });
    try argv.appendSlice(gpa, nvim_args);

    const log = try std.Io.Dir.cwd().createFile(io, log_path, .{});
    var daemon = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = log },
    }) catch |err| {
        log.close(io);
        return err;
    };
    log.close(io);

    // The daemon writes one byte once it's ready, and exits without writing
    // it if it can't start.
    var ready: [1]u8 = undefined;
    const n = std.posix.read(daemon.stdout.?.handle, &ready) catch 0;
    daemon.stdout.?.close(io);
    daemon.stdout = null;
    if (n != 1) {
        // Either Neovim exited at once or the daemon failed. Both wrote
        // their reason to the log, so show it and exit as the daemon did.
        const ended = try daemon.wait(io);
        var buf: [64 * 1024]u8 = undefined;
        std.debug.print("{s}", .{try std.Io.Dir.cwd().readFile(io, log_path, &buf)});
        std.Io.Dir.cwd().deleteFile(io, log_path) catch {};
        std.process.exit(if (ended == .exited) ended.exited else 1);
    }
    // the daemon outlives us; it's never waited for here
    try helper.run(io, sock, null);
}
