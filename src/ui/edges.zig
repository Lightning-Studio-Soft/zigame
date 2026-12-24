//! **What of a window is not to be used** (docs/UI.md -> "Every window"): under a phone's
//! notch, past what a television shows, behind a bar the machine draws over the bottom. A
//! widget with `safe_area` keeps clear of it, and so does what comes up over a screen: a
//! menu, a list that is open, a tooltip.
//!
//! It says where a widget is pressed, so a recording has it beside the window's size.
const std = @import("std");
const Rect = @import("layout.zig").Rect;

/// In the window's pixels, from each of its sides.
pub const Edges = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    /// The most of a window that one side takes, whatever a machine says.
    const most: f32 = 0.4;

    /// As a machine says it, left, top, right and bottom, of a window of `size` pixels.
    pub fn of(given: [4]f32, size: [2]u32) Edges {
        const wide: f32 = @floatFromInt(size[0]);
        const tall: f32 = @floatFromInt(size[1]);
        return .{
            .left = share(given[0], wide),
            .top = share(given[1], tall),
            .right = share(given[2], wide),
            .bottom = share(given[3], tall),
        };
    }

    fn share(given: f32, whole: f32) f32 {
        if (!(given > 0)) return 0;
        return @min(given, whole * most);
    }

    pub fn areNone(self: Edges) bool {
        return std.meta.eql(self, .{});
    }

    /// `window` without them.
    pub fn within(self: Edges, window: Rect) Rect {
        return .{
            .x = window.x + self.left,
            .y = window.y + self.top,
            .w = @max(window.w - self.left - self.right, 0),
            .h = @max(window.h - self.top - self.bottom, 0),
        };
    }

    /// As a recording has them: `[left, top, right, bottom]`.
    pub fn write(self: Edges, out: *std.json.Stringify) std.Io.Writer.Error!void {
        try out.write([4]f32{ self.left, self.top, self.right, self.bottom });
    }

    /// Null for what is no such row.
    pub fn read(value: std.json.Value) ?Edges {
        if (value != .array or value.array.items.len != 4) return null;
        var given: [4]f32 = undefined;
        for (value.array.items, &given) |item, *side| {
            const number: f64 = switch (item) {
                .integer => |whole| @floatFromInt(whole),
                .float => |float| float,
                else => return null,
            };
            if (!(number >= 0 and number <= std.math.maxInt(u16))) return null;
            side.* = @floatCast(number);
        }
        return .{ .left = given[0], .top = given[1], .right = given[2], .bottom = given[3] };
    }
};

test {
    _ = @import("edges_tests.zig");
}
