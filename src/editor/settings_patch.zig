//! **A page of Settings writes what was changed on it, and nothing else.** A key
//! the page only showed stays as the file has it: one that somebody wrote by hand
//! while the page was open, and one that is not in the file at all, whose default
//! may be another in a later zigame.
const std = @import("std");
const writeNumber = @import("../project/editor_settings.zig").writeNumber;

const Allocator = std.mem.Allocator;

/// Copy the fields a draft has from the page that holds it: the page as it was read.
pub fn keep(draft: anytype, page: anytype) void {
    inline for (@typeInfo(@TypeOf(draft.*)).@"struct".field_names) |name| @field(draft.*, name) = @field(page.*, name);
}

/// The fields of `now` that are not as `was` has them, as the JSON object a
/// `set_*_settings` op takes; null when there are none. Without a `was` (the file
/// could not be read) it is every field.
pub fn changed(arena: Allocator, now: anytype, was: ?@TypeOf(now)) error{OutOfMemory}!?[]const u8 {
    var patch: std.Io.Writer.Allocating = .init(arena);
    inline for (@typeInfo(@TypeOf(now)).@"struct".field_names) |name| {
        const value = try textOf(arena, @field(now, name));
        const same = if (was) |before| std.mem.eql(u8, value, try textOf(arena, @field(before, name))) else false;
        if (!same) {
            const first = patch.written().len == 0;
            patch.writer.print("{s}\"{s}\":{s}", .{ if (first) "{" else ",", name, value }) catch return error.OutOfMemory;
        }
    }
    if (patch.written().len == 0) return null;
    patch.writer.writeByte('}') catch return error.OutOfMemory;
    return patch.written();
}

fn textOf(arena: Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    var writer: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &writer.writer };
    write(&json, value) catch return error.OutOfMemory;
    return writer.written();
}

/// A number the way the page shows it.
fn write(json: *std.json.Stringify, value: anytype) std.json.Stringify.Error!void {
    if (@TypeOf(value) == f32) return writeNumber(json, value);
    if (@TypeOf(value) != [3]f32) return json.write(value);
    try json.beginArray();
    for (value) |number| try writeNumber(json, number);
    try json.endArray();
}

test {
    _ = @import("settings_patch_tests.zig");
}
