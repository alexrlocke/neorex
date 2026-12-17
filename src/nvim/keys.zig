//! Writes keys in Neovim's key notation, the form that `nvim_input` expects.

const std = @import("std");
const input = @import("term").input;

/// Writes `event` in Neovim's key notation. A plain character is written as
/// it is. Named keys, keys with modifiers, and `<` itself go inside angle
/// brackets: `a`, `<lt>`, `<CR>`, `<C-Right>`, `<M-x>`, `<C-Space>`. A
/// codepoint that can't be encoded, such as a lone surrogate, is written as
/// U+FFFD.
pub fn write(event: input.KeyEvent, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // Keys that need a name inside <...>.
    const name: ?[]const u8 = switch (event.key) {
        .named => |n| namedKey(n),
        .codepoint => |cp| switch (cp) {
            '<' => "lt", // a bare < would start a key name
            ' ' => if (event.mods.isEmpty()) null else "Space",
            else => null,
        },
    };
    const bracket = name != null or !event.mods.isEmpty();
    if (bracket) try w.writeByte('<');
    if (event.mods.ctrl) try w.writeAll("C-");
    if (event.mods.alt) try w.writeAll("M-");
    if (event.mods.shift) try w.writeAll("S-");
    if (event.mods.super) try w.writeAll("D-");
    if (name) |n| try w.writeAll(n) else try w.printUnicodeCodepoint(event.key.codepoint);
    if (bracket) try w.writeByte('>');
}

fn namedKey(n: input.Named) []const u8 {
    return switch (n) {
        .enter => "CR",
        .tab => "Tab",
        .backspace => "BS",
        .escape => "Esc",
        .up => "Up",
        .down => "Down",
        .left => "Left",
        .right => "Right",
        .home => "Home",
        .end => "End",
        .insert => "Insert",
        .delete => "Del",
        .page_up => "PageUp",
        .page_down => "PageDown",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
    };
}

test "neovim notation" {
    const cases = [_]struct { input.KeyEvent, []const u8 }{
        .{ .{ .key = .{ .codepoint = 'a' } }, "a" },
        .{ .{ .key = .{ .codepoint = '<' } }, "<lt>" },
        .{ .{ .key = .{ .codepoint = ' ' } }, " " },
        .{ .{ .key = .{ .codepoint = ' ' }, .mods = .{ .ctrl = true } }, "<C-Space>" },
        .{ .{ .key = .{ .codepoint = 'x' }, .mods = .{ .alt = true } }, "<M-x>" },
        .{ .{ .key = .{ .codepoint = 'é' } }, "é" },
        .{ .{ .key = .{ .named = .enter } }, "<CR>" },
        .{ .{ .key = .{ .named = .right }, .mods = .{ .ctrl = true } }, "<C-Right>" },
        .{ .{ .key = .{ .named = .f5 }, .mods = .{ .shift = true } }, "<S-F5>" },
        .{ .{ .key = .{ .codepoint = 'i' }, .mods = .{ .ctrl = true } }, "<C-i>" },
        .{ .{ .key = .{ .codepoint = 'a' }, .mods = .{ .ctrl = true, .shift = true } }, "<C-S-a>" },
        .{ .{ .key = .{ .codepoint = '!' }, .mods = .{ .alt = true } }, "<M-!>" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try write(c[0], &w);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}
