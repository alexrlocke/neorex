const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from the binary");

    // The shared modules are for any Rex application. A package that depends
    // on neorex gets one with `b.dependency("neorex", .{}).module("screen")`.
    //
    // Each may import only the others, so that they can move to a repository
    // of their own. Zig refuses an import a module wasn't given here, and a
    // relative import outside the module's own directory, so this wiring is
    // what keeps them apart.
    const rex_mod = b.addModule("rex", .{
        .root_source_file = b.path("src/rex/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const term_mod = b.addModule("term", .{
        .root_source_file = b.path("src/term/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // a pane's process handing its terminal to another over a Unix socket
    const handoff_mod = b.addModule("handoff", .{
        .root_source_file = b.path("src/handoff/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    handoff_mod.addImport("term", term_mod);

    // what a terminal shows: grids of cells, their colors, and drawing them
    const screen_mod = b.addModule("screen", .{
        .root_source_file = b.path("src/screen/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // neorex's own modules, leaves first; each lists what it may import
    const msgpack_mod = b.createModule(.{
        .root_source_file = b.path("src/msgpack/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const nvim_ui_mod = b.createModule(.{
        .root_source_file = b.path("src/nvim_ui/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    nvim_ui_mod.addImport("msgpack", msgpack_mod);
    nvim_ui_mod.addImport("screen", screen_mod);

    // what windows.lua tells the daemon, as plain data
    const lua_notes_mod = b.createModule(.{
        .root_source_file = b.path("src/lua_notes/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    lua_notes_mod.addImport("msgpack", msgpack_mod);

    const nvim_mod = b.createModule(.{
        .root_source_file = b.path("src/nvim/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    nvim_mod.addImport("msgpack", msgpack_mod);
    nvim_mod.addImport("term", term_mod);

    // the daemon's state, and the decisions made from it, with no I/O
    const model_mod = b.createModule(.{
        .root_source_file = b.path("src/model/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    model_mod.addImport("rex", rex_mod);
    model_mod.addImport("nvim_ui", nvim_ui_mod);
    model_mod.addImport("lua_notes", lua_notes_mod);

    const exe = b.addExecutable(.{
        .name = "neorex",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            // for termios, ioctl, read, write, poll
            .link_libc = true,
        }),
    });

    exe.root_module.addImport("rex", rex_mod);
    exe.root_module.addImport("term", term_mod);
    exe.root_module.addImport("handoff", handoff_mod);
    exe.root_module.addImport("screen", screen_mod);
    exe.root_module.addImport("msgpack", msgpack_mod);
    exe.root_module.addImport("nvim_ui", nvim_ui_mod);
    exe.root_module.addImport("nvim", nvim_mod);
    exe.root_module.addImport("lua_notes", lua_notes_mod);
    exe.root_module.addImport("model", model_mod);

    b.installArtifact(exe);
    // the colorscheme and lualine theme; neorex finds them from its own path
    // (src/nvim/runtime.zig), so every install keeps this layout
    b.installDirectory(.{
        .source_dir = b.path("runtime"),
        .install_dir = .prefix,
        .install_subdir = "share/neorex/runtime",
    });

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // `test:unit` (the app and each module), `test:integration` (against a
    // real Neovim), `test:fmt`, and `test` for all of them. `-Dtest-filter`
    // picks tests by name:
    //   zig build test:unit -Dtest-filter="parse response"
    // and then `test` runs only the unit tests.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    // tests that need nvim skip without it, or fail with -Dnvim-required (CI);
    // src/testing/nvim.zig reads it
    const test_options = b.addOptions();
    const nvim_required = b.option(bool, "nvim-required", "Fail, not skip, the tests that need nvim when it isn't installed") orelse false;
    test_options.addOption(bool, "nvim_required", nvim_required);
    const steps = .{
        .@"test" = b.step("test", "Run all tests"),
        .test_unit = b.step("test:unit", "Run unit tests"),
        .test_unit_build = b.step("test:unit:build", "Build unit tests"),
        .test_integration = b.step("test:integration", "Run integration tests, against a real Neovim"),
        .test_integration_build = b.step("test:integration:build", "Build integration tests"),
        .test_fmt = b.step("test:fmt", "Check formatting"),
    };

    // unit tests: the app's files through main.zig's test block, then each
    // module's own; `test:<name>` runs one of them
    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "app", exe.root_module },
        .{ "rex", rex_mod },
        .{ "term", term_mod },
        .{ "handoff", handoff_mod },
        .{ "screen", screen_mod },
        .{ "msgpack", msgpack_mod },
        .{ "nvim_ui", nvim_ui_mod },
        .{ "lua_notes", lua_notes_mod },
        .{ "nvim", nvim_mod },
        .{ "model", model_mod },
    }) |unit| {
        const tests = b.addTest(.{
            .name = b.fmt("test-{s}", .{unit[0]}),
            .root_module = unit[1],
            .filters = test_filters,
        });
        steps.test_unit_build.dependOn(&b.addInstallArtifact(tests, .{}).step);
        const run = b.addRunArtifact(tests);
        steps.test_unit.dependOn(&run.step);
        b.step(b.fmt("test:{s}", .{unit[0]}), b.fmt("Run {s}'s unit tests", .{unit[0]})).dependOn(&run.step);
    }

    // integration tests: neorex's pieces, and the binary in a fake Rex server,
    // against a real Neovim. Each skips when nvim isn't installed. They run
    // the binary from an install of its own, since it finds its runtime
    // beside it (src/nvim/runtime.zig)
    const integration_install = b.addWriteFiles();
    const integration_exe = integration_install.addCopyFile(exe.getEmittedBin(), "bin/neorex");
    _ = integration_install.addCopyDirectory(b.path("runtime"), "share/neorex/runtime", .{});
    // test_options plus the binary's path, kept apart so the golden tests
    // don't wait for the binary
    const integration_options = b.addOptions();
    integration_options.addOption(bool, "nvim_required", nvim_required);
    integration_options.addOptionPath("neorex_exe", integration_exe);
    const integration_mod = b.createModule(.{
        .root_source_file = b.path("src/integration_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    integration_mod.addImport("msgpack", msgpack_mod);
    integration_mod.addImport("nvim_ui", nvim_ui_mod);
    integration_mod.addImport("screen", screen_mod);
    integration_mod.addImport("nvim", nvim_mod);
    integration_mod.addImport("lua_notes", lua_notes_mod);
    integration_mod.addImport("rex", rex_mod);
    integration_mod.addImport("term", term_mod);
    integration_mod.addOptions("test_options", integration_options);
    const integration_tests = b.addTest(.{
        .name = "test-integration",
        .root_module = integration_mod,
        .filters = test_filters,
    });
    steps.test_integration_build.dependOn(&b.addInstallArtifact(integration_tests, .{}).step);
    const run_integration = b.addRunArtifact(integration_tests);
    // they depend on the installed Neovim and on runtime/ and test/lua, none
    // of which the build sees: never cached
    run_integration.has_side_effects = true;
    // the Lua specs (test/lua) run from the repository's root, which is how
    // they find test/lua/helpers.lua
    run_integration.setCwd(b.path("."));
    steps.test_integration.dependOn(&run_integration.step);

    steps.test_fmt.dependOn(&b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true }).step);

    steps.@"test".dependOn(steps.test_unit);
    if (test_filters.len == 0) {
        steps.@"test".dependOn(steps.test_integration);
        steps.@"test".dependOn(steps.test_fmt);
    }

    // golden tests: renderer output through Ghostty's terminal emulator
    const golden = b.option(bool, "golden", "Run the golden tests too (downloads Ghostty)") orelse false;
    if (!golden) return;
    // asked for only here, so other builds never download it
    const dep = b.lazyDependency("ghostty", .{}) orelse return;
    const golden_mod = b.createModule(.{
        .root_source_file = b.path("src/golden_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    golden_mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    golden_mod.addImport("msgpack", msgpack_mod);
    golden_mod.addImport("nvim_ui", nvim_ui_mod);
    golden_mod.addImport("screen", screen_mod);
    golden_mod.addImport("nvim", nvim_mod);
    golden_mod.addImport("lua_notes", lua_notes_mod);
    golden_mod.addOptions("test_options", test_options);
    const golden_tests = b.addTest(.{
        .name = "test-golden",
        .root_module = golden_mod,
        .filters = test_filters,
    });
    const run_golden = b.addRunArtifact(golden_tests);
    b.step("test:golden", "Run golden tests (with -Dgolden)").dependOn(&run_golden.step);
    if (test_filters.len == 0) steps.@"test".dependOn(&run_golden.step);
}
