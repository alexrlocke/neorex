pub const Client = @import("Client.zig");
pub const layout = @import("layout.zig");
pub const LayoutTree = @import("LayoutTree.zig");
pub const ids = @import("ids.zig");
pub const json = @import("json.zig");
pub const server = @import("server.zig");
pub const testing = @import("testing.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("WebSocket.zig");
    // `refAllDecls` doesn't look inside `testing`, so the fake server's tests
    // only run if it's imported here
    _ = @import("testing/Server.zig");
}
