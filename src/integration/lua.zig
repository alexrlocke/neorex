//! The Lua tests (test/lua/*_spec.lua) for runtime/lua/neorex, in a headless
//! Neovim: one spec per module, each in a Neovim of its own.

const runSpec = @import("../testing/lua.zig").runSpec;

test "runtime/lua/neorex: prompt.lua" {
    try runSpec("test/lua/prompt_spec.lua");
}

test "runtime/lua/neorex: ui.lua" {
    try runSpec("test/lua/ui_spec.lua");
}

test "runtime/lua/neorex: pick.lua" {
    try runSpec("test/lua/pick_spec.lua");
}

test "runtime/lua/neorex: install and health" {
    try runSpec("test/lua/setup_spec.lua");
}
