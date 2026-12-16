//! A table of highlights, looked up by id, and the default colors they fall
//! back on. Every grid that shares a palette draws its cells with it.
//!
//! A palette can also blend one highlight over another, as when a
//! see-through float covers text. Each blended highlight gets an id of its
//! own, from `blend_base` up, and lasts for one frame.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Palette = @This();

/// Highlights by id. Id 0 is the default highlight.
attrs: std.ArrayList(Attr) = .empty,
/// The link targets that highlights point to through `Attr.url`. Each
/// target is stored once.
urls: std.ArrayList([]u8) = .empty,
/// The colors to use where an `Attr` leaves a color null. When these are
/// null too, the terminal's own default colors show.
default_fg: ?u24 = null,
default_bg: ?u24 = null,
default_underline_color: ?u24 = null,
/// The highlights `blendOver` made this frame. `clearBlends` empties it.
blended: [max_blended]Blended = undefined,
blended_len: u16 = 0,

/// The first id given to a blended highlight. Ids passed to `define` must
/// be lower.
pub const blend_base: u32 = 1 << 31;
const max_blended = 512;

const Blended = struct { front: u32, back: u32, through: bool, attr: Attr };

/// How to draw text with a highlight: its colors and its text attributes.
/// A null color uses the palette's matching default.
pub const Attr = struct {
    /// The text, background and underline colors, as 0xRRGGBB.
    fg: ?u24 = null,
    bg: ?u24 = null,
    underline_color: ?u24 = null,
    /// Colors from the terminal's own palette, by index. The renderer uses
    /// one only when the matching RGB color is null, so the text follows
    /// the terminal's theme.
    fg_index: ?u8 = null,
    bg_index: ?u8 = null,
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
    /// How see-through the highlight is when `blendOver` puts it over
    /// another, from 0 (solid) to 100 (fully see-through).
    blend: u8 = 0,
    /// When the text is a hyperlink, the index of its target in
    /// `Palette.urls`.
    url: ?u32 = null,

    pub const Underline = enum { none, single, curl, double, dotted, dashed };
};

/// Frees the palette's memory, including its link targets.
pub fn deinit(self: *Palette, gpa: Allocator) void {
    self.attrs.deinit(gpa);
    for (self.urls.items) |u| gpa.free(u);
    self.urls.deinit(gpa);
    self.* = undefined;
}

/// The highlight with id `id`. An id that was never defined gives the
/// default highlight.
pub fn attr(self: *const Palette, id: u32) Attr {
    if (id >= blend_base) {
        const i = id - blend_base;
        return if (i < self.blended_len) self.blended[i].attr else .{};
    }
    return if (id < self.attrs.items.len) self.attrs.items[id] else .{};
}

/// Sets highlight `id` to `value`, replacing any earlier one. Ids below
/// `id` that were never defined get the default highlight.
pub fn define(self: *Palette, gpa: Allocator, id: u32, value: Attr) Allocator.Error!void {
    if (id >= self.attrs.items.len) try self.attrs.appendNTimes(gpa, .{}, id + 1 - self.attrs.items.len);
    self.attrs.items[id] = value;
}

/// The link target of text drawn with `a`, or null if the text is not a
/// link.
pub fn url(self: *const Palette, a: Attr) ?[]const u8 {
    return self.urls.items[a.url orelse return null];
}

/// Forgets every blended highlight. Call it at the start of each frame,
/// because a blended id is only good for the frame that made it.
pub fn clearBlends(self: *Palette) void {
    self.blended_len = 0;
}

/// Blends highlight `front` over highlight `back`, the way Neovim blends a
/// float over what's under it, and returns the id of the result.
///
/// When `through` is true, the float's cell is blank, so the text of `back`
/// shows through, faded toward the float's background. Otherwise the
/// float's own text is kept and only the backgrounds are mixed.
///
/// Returns `front` itself when it has no blend, when a color needed for
/// the mix is unknown, or when this frame has no room for another blended
/// highlight. Blending the same pair again returns the same id.
pub fn blendOver(self: *Palette, front: u32, back: u32, through: bool) u32 {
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
        if (b.underline_color) |c| a.underline_color = mix(f.blend, c, fbg);
    }
    a.bg = if (bbg) |bg| mix(f.blend, bg, fbg) else null;
    a.blend = 0;
    self.blended[self.blended_len] = .{ .front = front, .back = back, .through = through, .attr = a };
    self.blended_len += 1;
    return blend_base + self.blended_len - 1;
}

/// Mixes two colors one channel at a time: `ratio` percent of `back` and
/// the rest from `front`.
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

/// Stores the link target `target` once and returns its index in `urls`,
/// the value that `Attr.url` holds. Storing the same target again returns
/// the same index.
///
/// Returns null if `target` contains a control character. The renderer
/// sends links inside an escape sequence, and a control character would
/// end that sequence early.
pub fn intern(self: *Palette, gpa: Allocator, target: []const u8) Allocator.Error!?u32 {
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
    var palette: Palette = .{ .default_fg = 0xffffff, .default_bg = 0x000000 };
    defer palette.deinit(std.testing.allocator);
    try palette.attrs.appendSlice(std.testing.allocator, &.{
        .{},
        .{ .bg = 0x000000, .blend = 60 },
        .{ .fg = 0x6464c8, .bg = 0xc86464 },
        .{ .bg = 0x0000ff },
        .{ .fg = 0xaaaaaa },
    });
    // no blend: unchanged
    try std.testing.expectEqual(@as(u32, 3), palette.blendOver(3, 2, false));

    const through = palette.blendOver(1, 2, true);
    try std.testing.expect(through >= blend_base);
    const t = palette.attr(through);
    try std.testing.expectEqual(@as(?u24, 0x3c3c78), t.fg);
    try std.testing.expectEqual(@as(?u24, 0x783c3c), t.bg);
    try std.testing.expectEqual(@as(u8, 0), t.blend);
    // the same pair again: the same id
    try std.testing.expectEqual(through, palette.blendOver(1, 2, true));

    const solid = palette.attr(palette.blendOver(1, 2, false));
    try std.testing.expectEqual(@as(?u24, null), solid.fg);
    try std.testing.expectEqual(@as(?u24, 0x783c3c), solid.bg);

    palette.clearBlends();
    try std.testing.expectEqual(@as(u16, 0), palette.blended_len);

    // a transparent background: text still dims, the background stays clear
    palette.default_bg = null;
    const clear = palette.attr(palette.blendOver(1, 4, true));
    try std.testing.expectEqual(@as(?u24, 0x666666), clear.fg);
    try std.testing.expectEqual(@as(?u24, null), clear.bg);
}

test "link targets are kept once, and never with control characters" {
    var palette: Palette = .{};
    defer palette.deinit(std.testing.allocator);
    const a = try palette.intern(std.testing.allocator, "file:///a.html");
    try std.testing.expectEqual(a, try palette.intern(std.testing.allocator, "file:///a.html"));
    try std.testing.expect(!std.meta.eql(a, try palette.intern(std.testing.allocator, "file:///b.html")));
    try std.testing.expectEqual(@as(?u32, null), try palette.intern(std.testing.allocator, "x\x1b\\y"));
    try std.testing.expectEqual(@as(usize, 2), palette.urls.items.len);
}
