//! Pure project contract shared by physics hosts, editor and agent operations.
const std = @import("std");

pub const max_layers: usize = 16;
pub const max_name_bytes: usize = 23;
pub const default_gravity: [3]f32 = .{ 0, -9.81, 0 };
pub const Error = error{InvalidPhysicsSettings};

pub const Mode = enum {
    @"3d",
    @"2d",

    pub fn parse(name: []const u8) Error!Mode {
        return std.meta.stringToEnum(Mode, name) orelse error.InvalidPhysicsSettings;
    }
};

pub const Collision = struct {
    layers: []const []const u8 = &.{"default"},
    ignore: []const [2][]const u8 = &.{},

    pub fn contains(self: Collision, name: []const u8) bool {
        if (std.mem.eql(u8, name, "default")) return true;
        for (self.layers) |layer| if (std.mem.eql(u8, name, layer)) return true;
        return false;
    }

    /// Whether the layers of `pair` pass through each other.
    pub fn ignores(self: Collision, pair: [2][]const u8) bool {
        for (self.ignore) |one| {
            if (std.mem.eql(u8, pair[0], one[0]) and std.mem.eql(u8, pair[1], one[1])) return true;
            if (std.mem.eql(u8, pair[0], one[1]) and std.mem.eql(u8, pair[1], one[0])) return true;
        }
        return false;
    }

    /// **What two changes of the same layers come to**, its lists in `arena`: `ours`, with
    /// what `theirs` has changed since `before`. A layer or a pair that was added there is
    /// in it, and one that was taken out there is not.
    pub fn merged(arena: std.mem.Allocator, before: Collision, ours: Collision, theirs: Collision) error{OutOfMemory}!Collision {
        var layers: std.ArrayList([]const u8) = .empty;
        for (ours.layers) |name| if (!before.contains(name) or theirs.contains(name)) try layers.append(arena, name);
        for (theirs.layers) |name| if (!before.contains(name) and !ours.contains(name)) try layers.append(arena, name);
        var both: Collision = .{ .layers = layers.items };
        var pairs: std.ArrayList([2][]const u8) = .empty;
        for ([_]Collision{ ours, theirs }, [_]Collision{ theirs, ours }, 0..) |one, other, index| {
            for (one.ignore) |pair| {
                if (!both.contains(pair[0]) or !both.contains(pair[1])) continue;
                // Ours stays unless they took it out; theirs is taken when it is new.
                const goes = if (index == 0) before.ignores(pair) and !other.ignores(pair) else before.ignores(pair) or other.ignores(pair);
                if (!goes) try pairs.append(arena, pair);
            }
        }
        both.ignore = pairs.items;
        return both;
    }

    pub fn layerCount(self: Collision) usize {
        for (self.layers) |name| if (std.mem.eql(u8, name, "default")) return self.layers.len;
        return self.layers.len + 1;
    }

    pub fn validate(self: Collision) Error!void {
        if (self.layerCount() > max_layers or self.ignore.len > max_layers * (max_layers + 1) / 2) return error.InvalidPhysicsSettings;
        for (self.layers, 0..) |name, index| {
            if (name.len == 0 or name.len > max_name_bytes or std.mem.indexOfScalar(u8, name, 0) != null or !std.unicode.utf8ValidateSlice(name)) return error.InvalidPhysicsSettings;
            if (!std.mem.eql(u8, name, std.mem.trim(u8, name, " \t\r\n"))) return error.InvalidPhysicsSettings;
            for (self.layers[0..index]) |before| if (std.mem.eql(u8, name, before)) return error.InvalidPhysicsSettings;
        }
        for (self.ignore, 0..) |pair, index| {
            if (!self.contains(pair[0]) or !self.contains(pair[1])) return error.InvalidPhysicsSettings;
            for (self.ignore[0..index]) |before| {
                const forward = std.mem.eql(u8, pair[0], before[0]) and std.mem.eql(u8, pair[1], before[1]);
                const reverse = std.mem.eql(u8, pair[0], before[1]) and std.mem.eql(u8, pair[1], before[0]);
                if (forward or reverse) return error.InvalidPhysicsSettings;
            }
        }
    }
};

pub const Settings = struct {
    mode: Mode = .@"3d",
    gravity: [3]f32 = default_gravity,
    collision: Collision = .{},

    pub fn validate(self: Settings) Error!void {
        for (self.gravity) |value| if (!std.math.isFinite(value)) return error.InvalidPhysicsSettings;
        try self.collision.validate();
    }
};

/// Reject misspelled patch keys before applying JSON merge-patch semantics.
/// The complete candidate manifest validates values and cross-layer references.
pub fn validatePatch(value: std.json.Value) Error!void {
    if (value != .object) return error.InvalidPhysicsSettings;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const name = field.key_ptr.*;
        if (std.mem.eql(u8, name, "mode") or std.mem.eql(u8, name, "gravity")) continue;
        if (!std.mem.eql(u8, name, "collision")) return error.InvalidPhysicsSettings;
        const collision = field.value_ptr.*;
        if (collision == .null) continue;
        if (collision != .object) return error.InvalidPhysicsSettings;
        var keys = collision.object.iterator();
        while (keys.next()) |key| {
            if (!std.mem.eql(u8, key.key_ptr.*, "layers") and !std.mem.eql(u8, key.key_ptr.*, "ignore")) return error.InvalidPhysicsSettings;
        }
    }
}

/// The operation calls the choice `mode`; existing projects store `physics`.
/// Keep that file format and merge all supplied settings in one candidate.
pub fn manifestPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPhysicsSettings,
    };
    try validatePatch(value);
    if (value.object.get("mode")) |mode| {
        _ = value.object.orderedRemove("mode");
        try value.object.put(arena.allocator(), "physics", mode);
    }
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(value, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

test {
    _ = @import("physics_settings_tests.zig");
}
