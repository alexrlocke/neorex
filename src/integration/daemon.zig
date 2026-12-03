//! The daemon as a user runs it. Each test starts the built `neorex` in a
//! block of a fake Rex server, with a real Neovim. It then types into panes
//! and closes them, and checks what the daemon asked Rex for and what it
//! wrote to each pane's terminal.

const std = @import("std");
const testing = std.testing;
const rex = @import("rex");
const modes = @import("term").modes;
const test_options = @import("test_options");
const testing_nvim = @import("../testing/nvim.zig");

const Server = rex.testing.Server;

/// How `neorex` is started in every test. `--clean` keeps the user's
/// config out, and `-n` keeps Neovim from writing swap files.
const neorex_argv: []const []const u8 = &.{ test_options.neorex_exe, "--clean", "-n" };

/// What an empty window's statusline shows. A pane draws its window only
/// once the daemon has set Neovim up, so seeing this in a pane means the
/// daemon is ready for keys. Keys typed earlier can reach a window before
/// the daemon has matched it to its pane.
const empty_window = "[No Name]";

test "a split opens a Rex pane beside its window, and closing the window closes the pane" {
    try requireNvim();
    var server: Server = try .init(testing.allocator, testing.io, testing.environ);
    defer server.deinit();
    errdefer printDiagnostics(&server);

    const first = try server.openWindow(neorex_argv);
    try server.waitForOutput(first, empty_window);

    try server.typeInto(first, ":vsplit\r");
    const split = try server.waitForRequest("session.new_split");
    try expectContains(split.payload, &server.blocks.items[first].id);
    try expectContains(split.payload, "\"direction\":\"horizontal\"");
    // The server started the new pane's command when it made the block,
    // and the daemon draws the new window there.
    const second = server.blocks.items.len - 1;
    try server.waitForOutput(second, empty_window);

    try server.typeInto(second, ":close\r");
    const close = try server.waitForRequest("block.close");
    try expectContains(close.payload, &server.blocks.items[second].id);
    try server.waitForExit(second);
    // The daemon put the terminal back as it found it before it hung up.
    try testing.expect(server.blocks.items[second].wrote(modes.editor_off));
    try testing.expect(!server.blocks.items[first].exited);
}

test "the daemon ends cleanly and leaves no files behind" {
    const cases = [_]struct {
        name: []const u8,
        end: enum { quit_neovim, close_pane_in_rex },
        /// The pane stays open, so the daemon clears the title it gave the
        /// terminal and puts the terminal back as it found it, ready for
        /// the shell.
        restores_terminal: bool,
    }{
        .{ .name = "Neovim quits", .end = .quit_neovim, .restores_terminal = true },
        .{ .name = "Rex closes the last pane", .end = .close_pane_in_rex, .restores_terminal = false },
    };
    try requireNvim();
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var server: Server = try .init(testing.allocator, testing.io, testing.environ);
        defer server.deinit();
        errdefer printDiagnostics(&server);

        const first = try server.openWindow(neorex_argv);
        try server.waitForOutput(first, empty_window);
        // The daemon titles the terminal after its window's file, which
        // has no name yet.
        try server.waitForOutput(first, title(empty_window));

        switch (c.end) {
            .quit_neovim => try server.typeInto(first, ":qa!\r"),
            .close_pane_in_rex => try server.closeBlock(first),
        }
        try server.waitForExit(first);
        // The server's directory is the daemon's `TMPDIR`. When the daemon
        // ends cleanly, it removes its sockets and its log, and Neovim
        // removes its own socket.
        try server.waitUntil({}, struct {
            fn done(_: void, s: *const Server) bool {
                var dir = std.Io.Dir.openDirAbsolute(s.io, s.dir, .{ .iterate = true }) catch return false;
                defer dir.close(s.io);
                var it = dir.iterate();
                while (it.next(s.io) catch return false) |entry| {
                    if (std.mem.startsWith(u8, entry.name, "neorex-")) return false;
                }
                return true;
            }
        }.done);
        if (c.restores_terminal) {
            // The daemon clears the title before it puts the terminal back,
            // so the title is gone when the shell takes over.
            const out = server.blocks.items[first].output.items;
            const cleared = std.mem.lastIndexOf(u8, out, title("")) orelse return error.TitleNotCleared;
            const restored = std.mem.lastIndexOf(u8, out, modes.editor_off) orelse return error.TerminalNotRestored;
            try testing.expect(cleared < restored);
        }
    }
}

/// The escape sequence (OSC 2) that sets a terminal's title to `name`.
fn title(comptime name: []const u8) []const u8 {
    return "\x1b]2;" ++ name ++ "\x1b\\";
}

/// Skips the test when `nvim`, which the daemon runs, isn't installed. With
/// `-Dnvim-required`, fails it instead.
fn requireNvim() !void {
    const result = std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "nvim", "--version" } }) catch |err| switch (err) {
        error.FileNotFound => return testing_nvim.notInstalled(),
        else => return err,
    };
    testing.allocator.free(result.stdout);
    testing.allocator.free(result.stderr);
}

/// Prints every request the daemon sent Rex, and the daemon's log, to
/// explain a failed test. The daemon writes its errors to the log, which
/// is still there unless the daemon ended cleanly.
fn printDiagnostics(s: *const Server) void {
    std.debug.print("requests to Rex:\n", .{});
    for (s.requests.items) |r| std.debug.print("  {s} {s}\n", .{ r.method, r.payload });
    var dir = std.Io.Dir.openDirAbsolute(s.io, s.dir, .{ .iterate = true }) catch return;
    defer dir.close(s.io);
    var it = dir.iterate();
    while (it.next(s.io) catch return) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".log")) continue;
        const log = dir.readFileAlloc(s.io, entry.name, testing.allocator, .limited(1 << 20)) catch continue;
        defer testing.allocator.free(log);
        std.debug.print("{s}:\n{s}\n", .{ entry.name, log });
    }
}

/// Fails the test unless `needle` is somewhere in `haystack`, and prints
/// both if it isn't.
fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected to find: {s}\nin: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}
