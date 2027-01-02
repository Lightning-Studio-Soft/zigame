//! **The surface shader for Windows' software driver**, in the form it comes to the end of. Since the shader works out all that
//! a light says before it looks up its shadow, which every graphics card gains by (docs/RENDERING.md → "What a lit pixel
//! costs"), that driver stood still in one of twenty-five starts of a program, in a pixel that is never done, or crashed (→ "Traps").
//! With the order it had before it never did. `pbr_software.diff` is the way back, as `git diff` writes it: what begins with
//! `-` is the shader's, and that driver has the lines with `+` in place of it. Every other driver gets the shader as it is.
const std = @import("std");
const log = @import("../util/log.zig").scoped(.gpu);

const Allocator = std.mem.Allocator;

/// What this process's device was made on.
pub const Driver = enum(u8) { unnamed, windows_software, other };

/// As `adapter_class.madeOn` says it: what makes a text needs no wgpu and can't ask there. ⚠ Nothing that a test only says it
/// draws on changes it, for that driver may not come to the end of today's shader whoever asks.
pub var driver = std.atomic.Value(Driver).init(.unnamed);

/// Whether a renderer begun on `begun` may draw: one begun before its device's driver was named, or on another, has surfaces
/// whose shaders are not this driver's. Every frame of a test asks.
pub fn fits(begun: Driver) bool {
    return begun != .unnamed and begun == driver.load(.acquire);
}

const way_back = @embedFile("../shaders/pbr_software.diff");

/// What the way back takes out first of all: a text with it has the surface shader in it, and not yet in that driver's form.
const sign = "All that a light's own numbers say is worked out before its shadow is looked up";

pub const Error = error{
    /// The shader isn't any more what the way back begins with: a line of it was changed.
    Changed,
} || Allocator.Error;

/// `text` for the driver this process draws on, or null where that takes it as it is. The caller frees it.
pub fn ofDriver(allocator: Allocator, text: []const u8) ?[]u8 {
    if (driver.load(.acquire) != .windows_software) return null;
    return textOf(allocator, text) catch |err| {
        // The tests hold the shader and its way back together, so this is for want of memory, or whoever edits the shader sees it.
        log.warn("Windows' software driver gets a surface shader it may never come to the end of: {t}", .{err});
        return null;
    };
}

/// `text` with the surface shader as Windows' software driver has it, in as many lines and letters as before: a compiler's message
/// about what comes after it is looked up by its line (`custom_module.tell`). Null for a text without that shader, and for one that
/// has it in that form. The caller frees it.
pub fn textOf(allocator: Allocator, text: []const u8) Error!?[]u8 {
    if (std.mem.indexOf(u8, text, sign) == null) return null;
    return try turnedBack(allocator, text, way_back);
}

/// `text` with every part of `diff` in it, and after the last as much of nothing as that made shorter.
fn turnedBack(allocator: Allocator, text: []const u8, diff: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var there: std.ArrayList(u8) = .empty;
    defer there.deinit(allocator);
    var wanted: std.ArrayList(u8) = .empty;
    defer wanted.deinit(allocator);
    // The parts are in the order of the shader, after what `git` writes ahead of them.
    var copied: usize = 0;
    var lines = std.mem.splitScalar(u8, diff[std.mem.indexOf(u8, diff, "@@") orelse diff.len ..], '\n');
    while (true) {
        const line = lines.next();
        if (line == null or std.mem.startsWith(u8, line.?, "@@")) {
            if (there.items.len > 0) {
                const at = std.mem.indexOfPos(u8, text, copied, there.items) orelse return error.Changed;
                try out.appendSlice(allocator, text[copied..at]);
                try out.appendSlice(allocator, wanted.items);
                copied = at + there.items.len;
            }
            there.clearRetainingCapacity();
            wanted.clearRetainingCapacity();
            if (line == null) break;
            continue;
        }
        if (line.?.len == 0) continue;
        const sides: []const *std.ArrayList(u8) = switch (line.?[0]) {
            '-' => &.{&there},
            '+' => &.{&wanted},
            else => &.{ &there, &wanted },
        };
        for (sides) |side| {
            try side.appendSlice(allocator, line.?[1..]);
            try side.append(allocator, '\n');
        }
    }
    const before = text[0..copied];
    const fewer = std.mem.countScalar(u8, before, '\n') -| std.mem.countScalar(u8, out.items, '\n');
    try out.appendNTimes(allocator, ' ', before.len -| (out.items.len + fewer));
    try out.appendNTimes(allocator, '\n', fewer);
    try out.appendSlice(allocator, text[copied..]);
    return out.toOwnedSlice(allocator);
}

test "a diff is carried out part by part, and one that doesn't fit any more is refused" {
    const allocator = std.testing.allocator;
    const text = "one\ntwo\nthree\n\nfour\nfive\ntwo\nsix\nseven\n";
    const diff = "--- a/text\n+++ b/text\n@@ -1,3 +1,3 @@\n one\n-two\n+2\n three\n@@ -6,3 +6,1 @@ five\n-five\n-two\n+5\n six\n";
    const made = try turnedBack(allocator, text, diff);
    defer allocator.free(made);
    try std.testing.expectEqualStrings("one\n2\nthree\n\nfour\n5\nsix\n        \nseven\n", made);
    try std.testing.expectError(error.Changed, turnedBack(allocator, "one\nthree\nfive\ntwo\nsix\n", diff));
    try std.testing.expectEqual(null, try textOf(allocator, text));
}

test {
    _ = @import("software_surface_tests.zig");
}
