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
/// daemon is ready.
const empty_window = "[No Name]";

test "a split opens a Rex pane beside its window, and closing the window closes the pane" {
    const cases = [_]struct {
        name: []const u8,
        /// What the first pane shows before the split is typed.
        typed_after: []const u8,
    }{
        .{ .name = "typed once the window is drawn", .typed_after = empty_window },
        // The daemon has taken the terminal, but hasn't set Neovim up yet.
        .{ .name = "typed as soon as neorex takes the terminal", .typed_after = modes.editor_on },
    };
    try requireNvim();
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var server: Server = try .init(testing.allocator, testing.io, testing.environ);
        defer server.deinit();
        errdefer printDiagnostics(&server);

        const first = try server.openWindow(neorex_argv);
        try server.waitForOutput(first, c.typed_after);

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
        try server.waitForHangup(second);
        // The daemon put the terminal back as it found it before it hung up.
        try testing.expect(server.blocks.items[second].wrote(modes.editor_off));
        try testing.expect(!server.blocks.items[first].exited);
    }
}

test "vim.g.neorex_panes has the block of a new split" {
    try requireNvim();
    var server: Server = try .init(testing.allocator, testing.io, testing.environ);
    defer server.deinit();
    errdefer printDiagnostics(&server);

    const first = try server.openWindow(neorex_argv);
    try server.waitForOutput(first, empty_window);
    try server.typeInto(first, ":vsplit\r");
    _ = try server.waitForRequest("session.new_split");
    const second = server.blocks.items.len - 1;
    try server.waitForOutput(second, empty_window);

    // The pane can draw before the daemon has published its link.
    try server.typeInto(second, ":call wait(5000, \"len(filter(copy(g:neorex_panes), 'v:val.win == win_getid()'))\")\r");
    // Write the block listed for the current window into its buffer, where
    // the pane shows it.
    try server.typeInto(second, ":call setline(1, filter(copy(g:neorex_panes), 'v:val.win == win_getid()')[0].block)\r");
    try server.waitForOutput(second, &server.blocks.items[second].id);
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
        try server.waitForHangup(first);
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

test "the pane and the tab are named after the file, the tab only while neorex has focus, and both put back on exit" {
    const cases = [_]struct {
        name: []const u8,
        /// The launching pane's label before neorex starts. Empty is Rex's
        /// default.
        pane_label: []const u8,
        /// The tab's label before neorex starts. Empty is Rex's default.
        tab_label: []const u8,
    }{
        .{ .name = "Rex's default labels", .pane_label = "", .tab_label = "" },
        // A tab the user named keeps its name.
        .{ .name = "labels the user gave", .pane_label = "server", .tab_label = "work" },
    };
    try requireNvim();
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var server: Server = try .init(testing.allocator, testing.io, testing.environ);
        defer server.deinit();
        errdefer printDiagnostics(&server);

        const first = try server.openWindow(neorex_argv);
        try server.setBlockLabel(first, c.pane_label);
        try server.setWindowLabel(c.tab_label);
        try server.waitForOutput(first, empty_window);

        // The pane takes the file's name. So does the tab, unless the user
        // named it.
        try server.typeInto(first, ":edit notes.txt\r");
        try waitForLabels(&server, first, "notes.txt", if (c.tab_label.len > 0) c.tab_label else "notes.txt");

        // While another pane in the tab has focus, the tab gets Rex's
        // default label back, so Rex shows that pane's title. The pane's
        // terminal reports losing focus with ESC [ O and gaining it with
        // ESC [ I.
        try server.typeInto(first, "\x1b[O");
        try waitForLabels(&server, first, "notes.txt", c.tab_label);
        try server.typeInto(first, "\x1b[I");
        try waitForLabels(&server, first, "notes.txt", if (c.tab_label.len > 0) c.tab_label else "notes.txt");

        try server.typeInto(first, ":qa!\r");
        try waitForLabels(&server, first, c.pane_label, c.tab_label);
    }
}

test "when Neovim exits at once, neorex shows what it printed and leaves the shell a clean terminal" {
    const cases = [_]struct {
        name: []const u8,
        /// The arguments neorex passes on to Neovim.
        args: []const []const u8,
        /// Keys to type into the pane as soon as neorex takes its terminal.
        typed: ?[]const u8 = null,
        /// Part of what neorex should print, which is what `nvim` prints
        /// with the same arguments. Empty if nothing in particular.
        prints: []const u8 = "",
        /// The status neorex should exit with, which is `nvim`'s status.
        status: u8,
    }{
        .{ .name = "Neovim rejects an argument", .args = &.{"--invalid"}, .prints = "nvim: Unknown option argument: \"--invalid\"", .status = 1 },
        .{ .name = "Neovim prints its version", .args = &.{"--version"}, .prints = "NVIM v", .status = 0 },
        .{ .name = "Neovim quits as soon as it starts", .args = &.{ "--clean", "-n" }, .typed = ":qa!\r", .status = 0 },
    };
    // neorex runs in a shell, as it does in a Rex pane. When neorex exits,
    // the shell reads a line. Anything neorex left unread in the terminal's
    // input, such as a late answer to a query, shows up in that line.
    const script =
        \\"$@"; echo "neorex exited with $?"
        \\IFS= read -r line; printf 'shell read: [%s]\nend of test\n' "$line"
    ;
    try requireNvim();
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var server: Server = try .init(testing.allocator, testing.io, testing.environ);
        defer server.deinit();
        errdefer printDiagnostics(&server);
        // The terminal answers queries slowly, like one on a slow
        // connection. The answers then arrive after neorex has exited,
        // unless neorex waits for them.
        server.answer_delay_ms = 300;

        const argv = try std.mem.concat(testing.allocator, []const u8, &.{ &.{ "/bin/sh", "-c", script, "sh", test_options.neorex_exe }, c.args });
        defer testing.allocator.free(argv);
        const first = try server.openWindow(argv);
        if (c.typed) |keys| {
            try server.waitForOutput(first, modes.editor_on);
            try server.typeInto(first, keys);
        }
        // Type the shell's next line only once every answer has been sent,
        // so a leftover answer would come before it.
        try server.waitForOutput(first, "neorex exited with ");
        try server.waitForAnswers(first);
        try server.typeInto(first, "ls\r");
        try server.waitForOutput(first, "end of test");

        const out = server.blocks.items[first].output.items;
        try expectContains(out, c.prints);
        var exited_buf: [32]u8 = undefined;
        try expectContains(out, try std.fmt.bufPrint(&exited_buf, "neorex exited with {d}\r\n", .{c.status}));
        try expectContains(out, "shell read: [ls]");
        // neorex showed the log, so it deleted it.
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
    }
}

/// Waits until block `i` has the label `pane` and the window has the label
/// `tab`. Empty is Rex's default.
fn waitForLabels(s: *Server, i: usize, pane: []const u8, tab: []const u8) !void {
    const Wanted = struct { i: usize, pane: []const u8, tab: []const u8 };
    try s.waitUntil(Wanted{ .i = i, .pane = pane, .tab = tab }, struct {
        fn done(w: Wanted, server: *const Server) bool {
            return std.mem.eql(u8, server.blocks.items[w.i].label orelse "", w.pane) and
                std.mem.eql(u8, server.window_label orelse "", w.tab);
        }
    }.done);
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
