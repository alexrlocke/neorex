//! Neovim, from neorex's side: the connection, its messages, the Lua that
//! keeps windows as panes, options, input and the runtime path.

pub const Client = @import("Client.zig");
pub const rpc = @import("rpc.zig");
pub const windows = @import("windows.zig");
pub const Options = @import("Options.zig");
pub const Forwarder = @import("Forwarder.zig");
pub const keys = @import("keys.zig");
pub const runtime = @import("runtime.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("Framer.zig"); // internal: Client's, not exported, but has tests
}
