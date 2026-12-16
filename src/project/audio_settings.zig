//! Saved audio bus names and starting gains, independent of the mixer backend.
const std = @import("std");

pub const max_buses: usize = 8;
pub const max_name_bytes: usize = 15;
pub const builtin_names = [_][]const u8{ "sfx", "music", "ui", "voice" };
pub const Error = error{InvalidAudioSettings};

/// Built-in buses cannot be removed; deleting their override restores gain 1.
pub fn isBuiltin(name: []const u8) bool {
    if (std.mem.eql(u8, name, "master")) return true;
    for (builtin_names) |builtin| if (std.mem.eql(u8, name, builtin)) return true;
    return false;
}

pub const Settings = struct {
    buses: std.json.ArrayHashMap(f32) = .{},

    /// Validate every name and effective gain before any file or mixer changes.
    pub fn validate(self: Settings) Error!void {
        var count: usize = builtin_names.len;
        const master = self.buses.map.get("master") orelse 1;
        var entries = self.buses.map.iterator();
        while (entries.next()) |entry| {
            const name = entry.key_ptr.*;
            const gain = entry.value_ptr.*;
            if (name.len == 0 or name.len > max_name_bytes or !std.unicode.utf8ValidateSlice(name) or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidAudioSettings;
            if (!std.mem.eql(u8, name, std.mem.trim(u8, name, " \t\r\n"))) return error.InvalidAudioSettings;
            if (!std.math.isFinite(gain) or gain < 0) return error.InvalidAudioSettings;
            if (!std.mem.eql(u8, name, "master") and !std.math.isFinite(gain * master)) return error.InvalidAudioSettings;
            if (!isBuiltin(name)) count += 1;
        }
        if (count > max_buses) return error.InvalidAudioSettings;
    }
};

/// Reject unknown patch keys; the candidate manifest validates names and gains.
pub fn manifestPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidAudioSettings,
    };
    if (value != .object) return error.InvalidAudioSettings;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "buses")) return error.InvalidAudioSettings;
        if (entry.value_ptr.* != .object and entry.value_ptr.* != .null) return error.InvalidAudioSettings;
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "audio", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

test {
    _ = @import("audio_settings_tests.zig");
}
