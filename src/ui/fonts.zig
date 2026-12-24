//! **The faces a screen's words are measured with, by name** (docs/UI.md ->
//! "Text"): `sans`, `mono`, or a font the project brought, whose file the host
//! hands over when a widget first names it.
const std = @import("std");
const font_metrics = @import("font_metrics.zig");
const label_mod = @import("../components/label.zig");

pub const Metrics = font_metrics.Metrics;

/// Asks the host for a project font's bytes, which stay put for as long as the
/// process runs (`project/fonts.zig`); null for a name it does not have.
pub const Lookup = *const fn (name: []const u8) ?[]const u8;

/// Every project font named so far, read once.
pub const Fonts = struct {
    allocator: std.mem.Allocator,
    lookup: ?Lookup = null,
    /// By where the file's bytes are: the same bytes are the same face.
    faces: std.AutoArrayHashMapUnmanaged([*]const u8, ?*font_metrics.Face) = .empty,

    pub fn init(allocator: std.mem.Allocator, lookup: ?Lookup) Fonts {
        return .{ .allocator = allocator, .lookup = lookup };
    }

    pub fn deinit(self: *Fonts) void {
        for (self.faces.values()) |held| if (held) |face| self.allocator.destroy(face);
        self.faces.deinit(self.allocator);
        self.* = undefined;
    }

    /// The face `name` means. A project font has one weight; a name nothing
    /// answers to is the engine's own, as it is drawn.
    pub fn find(self: *Fonts, name: []const u8, bold: bool) Metrics {
        if (std.mem.eql(u8, name, label_mod.builtin_mono)) return font_metrics.builtin(true, bold);
        if (name.len == 0 or std.mem.eql(u8, name, label_mod.builtin_sans)) return font_metrics.builtin(false, bold);
        const lookup = self.lookup orelse return font_metrics.builtin(false, bold);
        const bytes = lookup(name) orelse return font_metrics.builtin(false, bold);
        const face = self.faceOf(bytes) orelse return font_metrics.builtin(false, bold);
        return .{ .file = face };
    }

    fn faceOf(self: *Fonts, bytes: []const u8) ?*const font_metrics.Face {
        if (bytes.len == 0) return null;
        if (self.faces.get(bytes.ptr)) |held| return held;
        const read = font_metrics.Face.init(bytes);
        const held: ?*font_metrics.Face = if (read) |face| blk: {
            const place = self.allocator.create(font_metrics.Face) catch return null;
            place.* = face;
            break :blk place;
        } else null;
        self.faces.put(self.allocator, bytes.ptr, held) catch {
            if (held) |face| self.allocator.destroy(face);
            return null;
        };
        return held;
    }
};

test {
    _ = @import("fonts_tests.zig");
}
