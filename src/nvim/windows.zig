//! Windows as panes, Neovim's side: `windows.lua` keeps every window except
//! a hidden anchor external and reports the current window. These calls
//! write requests; the caller flushes. What the Lua reports, and how to read
//! it, is in the `lua_notes` module.

const rpc = @import("rpc.zig");
const Client = @import("Client.zig");

const msgpack = @import("msgpack");

const lua = @embedFile("windows.lua");

/// Installs the Lua on our channel `chan` and makes the current window
/// external at `cols` x `rows`. Its response is `[first window, anchor]`.
pub fn setup(nvim: *Client, chan: i64, cols: u32, rows: u32) !u32 {
    const id = try nvim.execLua(lua, 3);
    try msgpack.writeInt(nvim.writer(), chan);
    try msgpack.writeInt(nvim.writer(), cols);
    try msgpack.writeInt(nvim.writer(), rows);
    return id;
}

/// Makes ordinary window `win` external at `cols` x `rows`; anchors stay.
pub fn adopt(nvim: *Client, win: i64, cols: u32, rows: u32) !void {
    _ = try nvim.execLua("neorex.adopt(...)", 3);
    try msgpack.writeInt(nvim.writer(), win);
    try msgpack.writeInt(nvim.writer(), @max(cols, 1));
    try msgpack.writeInt(nvim.writer(), @max(rows, 1));
}

/// Sizes external window `win` to fill `cols` x `rows`, its statusline included.
pub fn size(nvim: *Client, win: i64, cols: u32, rows: u32) !void {
    _ = try nvim.execLua("neorex.size(...)", 3);
    try msgpack.writeInt(nvim.writer(), win);
    try msgpack.writeInt(nvim.writer(), @max(cols, 1));
    try msgpack.writeInt(nvim.writer(), @max(rows, 1));
}

/// Fits the floats hanging from editor floats `tops` to `w` x `h` at `row`,
/// `col`. Returns the request's id: its answer comes after their redraw.
pub fn placeGroup(nvim: *Client, tops: []const i64, row: i32, col: i32, w: u32, h: u32) !u32 {
    const id = try nvim.execLua("neorex.place_group(...)", 5);
    const wr = nvim.writer();
    try msgpack.writeArrayHeader(wr, @intCast(tops.len));
    for (tops) |t| try msgpack.writeInt(wr, t);
    try msgpack.writeInt(wr, row);
    try msgpack.writeInt(wr, col);
    try msgpack.writeInt(wr, @max(w, 1));
    try msgpack.writeInt(wr, @max(h, 1));
    return id;
}

/// Closes `win`, keeping unsaved changes in its buffer.
pub fn close(nvim: *Client, win: i64) !void {
    _ = try nvim.execLua("neorex.close(...)", 1);
    try msgpack.writeInt(nvim.writer(), win);
}

/// Tells plugins which Rex block shows which window: sets
/// `vim.g.neorex_panes` and triggers `User NeorexPanesChanged`.
///
/// `links` is a slice of structs with two fields: `block`, a byte array with
/// the block's id, and `win`, an integer window handle. The daemon passes
/// `model.PaneLinks.Link`, which this module doesn't import.
pub fn publishPanes(nvim: *Client, links: anytype) !void {
    _ = try nvim.execLua("neorex.publish_panes(...)", 1);
    const w = nvim.writer();
    try msgpack.writeArrayHeader(w, @intCast(links.len));
    for (links) |link| {
        try msgpack.writeArrayHeader(w, 2);
        try msgpack.writeStr(w, &link.block);
        try msgpack.writeInt(w, link.win);
    }
}

/// Returns the request's id.
pub fn setCurrent(nvim: *Client, win: i64) !u32 {
    const id = try nvim.request("nvim_set_current_win", 1);
    try msgpack.writeInt(nvim.writer(), win);
    return id;
}

/// Asks for our channel id: the response to the returned id starts with it.
pub fn askChannel(nvim: *Client) !u32 {
    return nvim.request("nvim_get_api_info", 0);
}
