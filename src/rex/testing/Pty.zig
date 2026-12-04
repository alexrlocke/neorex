//! A program running in its own terminal, as Rex runs each block's
//! command. The terminal is a pseudo-terminal: the program sees a real
//! terminal, and this process plays the screen and keyboard. The terminal
//! is the program's controlling terminal, so the program gets SIGWINCH when
//! the terminal is resized and SIGHUP when it's hung up.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const Pty = @This();

/// This process's end of the terminal. Reading it gives what the program
/// wrote, and writing to it types into the program.
master: std.posix.fd_t,
/// The program's process id.
pid: std.posix.pid_t,

/// The C functions for opening a pseudo-terminal, which `std.c` lacks.
const pt = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
};

// `std.c.T` lacks these on macOS. The values are from its `sys/ttycom.h`.
const TIOCSCTTY: c_int = if (builtin.os.tag.isDarwin()) 0x20007461 else c.T.IOCSCTTY;
const TIOCSWINSZ: c_int = if (builtin.os.tag.isDarwin()) @bitCast(@as(u32, 0x80087467)) else c.T.IOCSWINSZ;

/// Runs `argv` in a new terminal `cols` columns wide and `rows` rows high,
/// with the environment `envp`. `argv[0]` must be a path, since `PATH`
/// isn't searched. If the program can't be started, it exits with code 127.
pub fn spawn(
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    cols: u16,
    rows: u16,
) !Pty {
    // Everything the child needs is made before forking. After a fork, the
    // child may only make simple system calls, and can't allocate.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, argv_z) |arg, *z| z.* = try arena.dupeSentinel(u8, arg, 0);

    const master = pt.posix_openpt(@bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
    if (master < 0) return error.NoPty;
    errdefer _ = c.close(master);
    // Kept out of every program this process starts, so this process is
    // the only one holding it, and closing it hangs up the terminal.
    _ = c.fcntl(master, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    if (pt.grantpt(master) != 0 or pt.unlockpt(master) != 0) return error.NoPty;
    const name = try arena.dupeSentinel(u8, std.mem.span(pt.ptsname(master) orelse return error.NoPty), 0);
    try setSize(master, cols, rows);

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) runChild(name, argv_z, envp);
    return .{ .master = master, .pid = pid };
}

/// The child's half of `spawn`: makes the terminal at `name` its own, with
/// it as stdin, stdout and stderr, then runs the program. Never returns.
fn runChild(name: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    // A new session, which the terminal opened next becomes the
    // controlling terminal of.
    _ = c.setsid();
    const slave = c.open(name, .{ .ACCMODE = .RDWR });
    if (slave < 0) c._exit(127);
    _ = c.ioctl(slave, TIOCSCTTY, @as(c_int, 0));
    for (0..3) |fd| _ = c.dup2(slave, @intCast(fd));
    // Only the terminal is passed on. The test's sockets and the other
    // blocks' terminals stay behind.
    for (3..1024) |fd| _ = c.close(@intCast(fd));
    _ = c.execve(argv[0].?, argv, envp);
    c._exit(127);
}

/// Resizes the terminal whose end is `master`. The program gets SIGWINCH.
pub fn setSize(master: std.posix.fd_t, cols: u16, rows: u16) !void {
    const ws: std.posix.winsize = .{ .col = cols, .row = rows, .xpixel = 0, .ypixel = 0 };
    if (c.ioctl(master, TIOCSWINSZ, &ws) != 0) return error.SetSizeFailed;
}
