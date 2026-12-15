//! Editor-wide drawing state that every grid shares: highlights, default
//! colors and how the cursor looks.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Style = @This();

/// Highlight attributes by id. Id 0 is the default.
attrs: std.ArrayList(Attr) = .empty,
/// The link targets highlights point at (`Attr.url`), each kept once.
urls: std.ArrayList([]u8) = .empty,
/// Defaults for colors an `Attr` leaves null.
default_fg: ?u24 = null,
default_bg: ?u24 = null,
default_sp: ?u24 = null,
/// Cursor looks by mode, from `mode_info_set`.
cursor_modes: std.ArrayList(CursorMode) = .empty,
/// False when 'guicursor' is empty: leave the terminal's cursor alone.
cursor_style_enabled: bool = false,
mode_idx: u32 = 0,
/// Between busy_start and busy_stop, the cursor is hidden.
busy: bool = false,
/// Highlights made by blending a float over what's under it, with ids
/// from `blend_base`. Good for one frame: cleared by `clearBlends`.
blended: [max_blended]Blended = undefined,
blended_len: u16 = 0,

/// Ids from here are blended highlights, never Neovim's.
pub const blend_base: u32 = 1 << 31;
const max_blended = 512;

const Blended = struct { front: u32, back: u32, through: bool, attr: Attr };

pub const CursorMode = struct {
    shape: Shape = .block,
    blink: bool = false,

    pub const Shape = enum { block, horizontal, vertical };
};

/// How to draw text with a highlight. A null color means the matching
/// default color in `Style`.
pub const Attr = struct {
    fg: ?u24 = null,
    bg: ?u24 = null,
    sp: ?u24 = null,
    /// Colors from the terminal's own palette, by index. The renderer uses
    /// one only when the matching RGB color is null, so the text follows
    /// the terminal's theme.
    fg_idx: ?u8 = null,
    bg_idx: ?u8 = null,
    bold: bool = false,
    italic: bool = false,
    reverse: bool = false,
    strikethrough: bool = false,
    dim: bool = false,
    blink: bool = false,
    conceal: bool = false,
    overline: bool = false,
    altfont: bool = false,
    underline: Underline = .none,
    /// 0 to 100.
    blend: u8 = 0,
    /// Index of the link target in `Style.urls`: the text is a hyperlink.
    url: ?u32 = null,

    pub const Underline = enum { none, single, curl, double, dotted, dashed };
};

pub fn deinit(self: *Style, gpa: Allocator) void {
    self.attrs.deinit(gpa);
    for (self.urls.items) |u| gpa.free(u);
    self.urls.deinit(gpa);
    self.cursor_modes.deinit(gpa);
    self.* = undefined;
}

/// Highlight `hl`, or the default for an id never defined.
pub fn attr(self: *const Style, hl: u32) Attr {
    if (hl >= blend_base) {
        const i = hl - blend_base;
        return if (i < self.blended_len) self.blended[i].attr else .{};
    }
    return if (hl < self.attrs.items.len) self.attrs.items[hl] else .{};
}

/// Sets highlight `id` to `value`, replacing any earlier definition. Lower
/// ids that were never defined get the default highlight.
pub fn define(self: *Style, gpa: Allocator, id: u32, value: Attr) Allocator.Error!void {
    if (id >= self.attrs.items.len) try self.attrs.appendNTimes(gpa, .{}, id + 1 - self.attrs.items.len);
    self.attrs.items[id] = value;
}

/// The link target of a highlight's text, if it is a hyperlink.
pub fn url(self: *const Style, a: Attr) ?[]const u8 {
    return self.urls.items[a.url orelse return null];
}

/// Forgets the blended highlights; call at the start of each frame.
pub fn clearBlends(self: *Style) void {
    self.blended_len = 0;
}

/// Float highlight `front` over `back`, as Neovim's compositor blends them
/// by `front`'s blend. `through`: the float's cell is blank and `back`'s
/// text shows. Just `front` when it doesn't blend or colors are unknown.
pub fn blendOver(self: *Style, front: u32, back: u32, through: bool) u32 {
    const f = self.attr(front);
    if (f.blend == 0) return front;
    for (self.blended[0..self.blended_len], 0..) |b, i| {
        if (b.front == front and b.back == back and b.through == through) return blend_base + @as(u32, @intCast(i));
    }
    if (self.blended_len == max_blended) return front;
    const b = self.attr(back);
    const fbg = f.bg orelse self.default_bg orelse return front;
    // null on a transparent background: it stays transparent
    const bbg = b.bg orelse self.default_bg;
    var a = f;
    if (through) {
        a = b;
        a.fg = mix(f.blend, b.fg orelse self.default_fg orelse return front, fbg);
        if (b.sp) |sp| a.sp = mix(f.blend, sp, fbg);
    }
    a.bg = if (bbg) |bg| mix(f.blend, bg, fbg) else null;
    a.blend = 0;
    self.blended[self.blended_len] = .{ .front = front, .back = back, .through = through, .attr = a };
    self.blended_len += 1;
    return blend_base + self.blended_len - 1;
}

/// `ratio` percent of `back`, the rest `front`, per channel.
fn mix(ratio: u8, back: u24, front: u24) u24 {
    const r: u32 = @min(ratio, 100);
    var out: u24 = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const cb: u32 = (back >> shift) & 0xff;
        const cf: u32 = (front >> shift) & 0xff;
        out |= @as(u24, @intCast((r * cb + (100 - r) * cf) / 100)) << shift;
    }
    return out;
}

/// How the cursor should look now; null to leave it alone.
pub fn cursorMode(self: *const Style) ?CursorMode {
    if (!self.cursor_style_enabled or self.mode_idx >= self.cursor_modes.items.len) return null;
    return self.cursor_modes.items[self.mode_idx];
}

/// Stores the link target `target` once and returns its index in `urls`,
/// the value that `Attr.url` holds. Storing the same target again returns
/// the same index.
///
/// Returns null if `target` contains a control character. The renderer
/// sends links inside an escape sequence, and a control character would
/// end that sequence early.
pub fn intern(self: *Style, gpa: Allocator, target: []const u8) Allocator.Error!?u32 {
    for (target) |c| if (c < 0x20 or c == 0x7f) return null;
    for (self.urls.items, 0..) |u, i| {
        if (std.mem.eql(u8, u, target)) return @intCast(i);
    }
    const owned = try gpa.dupe(u8, target);
    errdefer gpa.free(owned);
    try self.urls.append(gpa, owned);
    return @intCast(self.urls.items.len - 1);
}

test "a float blends over what's under it" {
    var style: Style = .{ .default_fg = 0xffffff, .default_bg = 0x000000 };
    defer style.deinit(std.testing.allocator);
    try style.attrs.appendSlice(std.testing.allocator, &.{
        .{},
        .{ .bg = 0x000000, .blend = 60 },
        .{ .fg = 0x6464c8, .bg = 0xc86464 },
        .{ .bg = 0x0000ff },
        .{ .fg = 0xaaaaaa },
    });
    // no blend: unchanged
    try std.testing.expectEqual(@as(u32, 3), style.blendOver(3, 2, false));

    const through = style.blendOver(1, 2, true);
    try std.testing.expect(through >= blend_base);
    const t = style.attr(through);
    try std.testing.expectEqual(@as(?u24, 0x3c3c78), t.fg);
    try std.testing.expectEqual(@as(?u24, 0x783c3c), t.bg);
    try std.testing.expectEqual(@as(u8, 0), t.blend);
    // the same pair again: the same id
    try std.testing.expectEqual(through, style.blendOver(1, 2, true));

    const solid = style.attr(style.blendOver(1, 2, false));
    try std.testing.expectEqual(@as(?u24, null), solid.fg);
    try std.testing.expectEqual(@as(?u24, 0x783c3c), solid.bg);

    style.clearBlends();
    try std.testing.expectEqual(@as(u16, 0), style.blended_len);

    // a transparent background: text still dims, the background stays clear
    style.default_bg = null;
    const clear = style.attr(style.blendOver(1, 4, true));
    try std.testing.expectEqual(@as(?u24, 0x666666), clear.fg);
    try std.testing.expectEqual(@as(?u24, null), clear.bg);
}

test "link targets are kept once, and never with control characters" {
    var style: Style = .{};
    defer style.deinit(std.testing.allocator);
    const a = try style.intern(std.testing.allocator, "file:///a.html");
    try std.testing.expectEqual(a, try style.intern(std.testing.allocator, "file:///a.html"));
    try std.testing.expect(!std.meta.eql(a, try style.intern(std.testing.allocator, "file:///b.html")));
    try std.testing.expectEqual(@as(?u32, null), try style.intern(std.testing.allocator, "x\x1b\\y"));
    try std.testing.expectEqual(@as(usize, 2), style.urls.items.len);
}
