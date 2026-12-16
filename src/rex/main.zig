//! A client for Rex's control API, for any program running in a Rex
//! terminal.
//!
//! `server` finds the Rex server that owns this terminal, and `Client`
//! connects to it and exchanges JSON requests, responses and events. `ids`
//! holds and checks Rex's ids, `json` reads values from its messages, and `layout`
//! reads where blocks sit in a window. `testing` has a fake Rex server for
//! tests.

pub const Client = @import("Client.zig");
pub const layout = @import("layout.zig");
pub const ids = @import("ids.zig");
pub const json = @import("json.zig");
pub const server = @import("server.zig");
pub const testing = @import("testing.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("WebSocket.zig");
    // `refAllDecls` doesn't look inside `layout` or `testing`, so their
    // files' tests only run if they're referenced here
    _ = layout.Tree;
    _ = @import("testing/Server.zig");
}
