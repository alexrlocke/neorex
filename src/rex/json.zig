//! Reads values from Rex's JSON messages and views after `std.json` has
//! parsed them. Each function returns null when the value is missing or has
//! the wrong type, so lookups can be chained without checks in between.
//! Strings in the results point into the parsed JSON, so they live as long
//! as it does.

const std = @import("std");
const Value = std.json.Value;

/// The field `name` of an object, or null.
pub fn get(v: ?Value, name: []const u8) ?Value {
    const obj = v orelse return null;
    if (obj != .object) return null;
    return obj.object.get(name);
}

/// The string `v` holds, or null.
pub fn str(v: ?Value) ?[]const u8 {
    const s = v orelse return null;
    return if (s == .string) s.string else null;
}

/// The integer field `name` of an object, or null.
pub fn getInt(v: ?Value, name: []const u8) ?i64 {
    const n = get(v, name) orelse return null;
    return if (n == .integer) n.integer else null;
}

/// The string field `name` of an object, or null.
pub fn getStr(v: ?Value, name: []const u8) ?[]const u8 {
    return str(get(v, name));
}

/// The string field `name` of an object, as a value of enum `E`, or null.
pub fn getEnum(comptime E: type, v: ?Value, name: []const u8) ?E {
    return std.meta.stringToEnum(E, getStr(v, name) orelse return null);
}
