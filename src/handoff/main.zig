//! Pane hand-off lets a program in a Rex pane give its terminal to another
//! process. The program in the pane is the *helper*. The process that
//! takes the terminal and draws in it is the *host*.
//!
//! The helper connects to the host over a Unix socket and sends it a copy
//! of its terminal's file descriptor. The host then reads from and writes
//! to the terminal directly, while the helper stays in the pane and waits.
//! This lets one host drive the terminals of many panes.
//!
//! ## Protocol
//!
//! The host listens on a Unix stream socket. A helper connects to it, and
//! then:
//!
//! 1. The helper sends the hello: the byte `p`, with its terminal's file
//!    descriptor attached as `SCM_RIGHTS` ancillary data. If the host gave
//!    the helper a token, the token follows the `p` in ASCII decimal, in
//!    the same write. A token is any `u32` the host chooses, such as an id
//!    for the pane, and lets the host tell its helpers apart.
//! 2. From then on, the helper sends the byte `w` each time its terminal is
//!    resized. The host needs this because only the helper receives
//!    `SIGWINCH`. The helper is in the terminal's foreground process group
//!    and the host is not.
//! 3. The host never sends anything. When the host closes the connection,
//!    the helper exits, and Rex closes the pane.
//!
//! A host should ignore any other byte, so that new messages can be added
//! later.
//!
//! ## Use
//!
//! A helper calls `helper.run`. A host listens on its socket and calls
//! `host.accept` for each helper that connects. Then, each time a helper's
//! connection is ready to read, it calls `host.read` to get that helper's
//! messages. `fdpass` holds the file descriptor
//! passing that both sides are built on, for programs that need it
//! directly.

pub const fdpass = @import("fdpass.zig");
pub const helper = @import("helper.zig");
pub const host = @import("host.zig");

/// A message from helper to host. Each one is a single byte.
pub const Message = enum(u8) {
    /// The first message, which carries the terminal. See the protocol above.
    hello = 'p',
    /// The helper's terminal was resized.
    resized = 'w',
    _,

    /// Returns the message for `byte`. A byte with no message is returned
    /// as an unnamed value, which callers should ignore.
    pub fn fromByte(byte: u8) Message {
        return @fromBackingInt(byte);
    }
};

test {
    @import("std").testing.refAllDecls(@This());
}
