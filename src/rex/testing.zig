//! Support for testing programs that talk to Rex, without running Rex.
//! Zig compiles only the code a program uses, so none of this ends up in a
//! program that doesn't use it.

/// A fake Rex server that runs real programs in its blocks, for tests to
/// drive as a user would.
pub const Server = @import("testing/Server.zig");
