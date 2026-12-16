//! Saved game identity. Pure validation; icon file contents are checked by the
//! project operation and `check` before using them in a host or package.
const std = @import("std");

pub const Error = error{InvalidMetadataSettings};
pub const default_version = "0.0.0";
pub const max_version_bytes = 64;
pub const max_author_bytes = 255;
pub const max_icon_bytes = 256;

pub const Settings = struct {
    version: []const u8 = default_version,
    author: []const u8 = "",
    /// Empty keeps the engine's icon. Otherwise a PNG under assets/.
    icon: []const u8 = "",

    pub fn validate(self: Settings) Error!void {
        if (!validVersion(self.version)) return error.InvalidMetadataSettings;
        if (!validText(self.author, max_author_bytes)) return error.InvalidMetadataSettings;
        if (!validIconPath(self.icon)) return error.InvalidMetadataSettings;
    }

    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }
};

fn validText(text: []const u8, maximum: usize) bool {
    if (text.len > maximum or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

/// Preserve the updater's supported dotted numeric versions, including one or
/// two parts and optional prerelease/build identifiers. Empty means default.
pub fn validVersion(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text.len > max_version_bytes) return false;
    const plus = std.mem.indexOfScalar(u8, text, '+') orelse text.len;
    if (plus < text.len and !validIdentifiers(text[plus + 1 ..])) return false;
    const without_build = text[0..plus];
    const dash = std.mem.indexOfScalar(u8, without_build, '-') orelse without_build.len;
    if (dash < without_build.len and !validIdentifiers(without_build[dash + 1 ..])) return false;
    var numbers = std.mem.splitScalar(u8, without_build[0..dash], '.');
    while (numbers.next()) |part| {
        if (part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
        _ = std.fmt.parseInt(u64, part, 10) catch return false;
    }
    return true;
}

fn validIdentifiers(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

pub fn validIconPath(text: []const u8) bool {
    if (text.len == 0) return true;
    if (!validText(text, max_icon_bytes) or !std.mem.startsWith(u8, text, "assets/")) return false;
    if (!std.ascii.endsWithIgnoreCase(text, ".png")) return false;
    if (std.mem.indexOfAny(u8, text, "\\:#") != null) return false;
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Metadata lives at the manifest's top level, alongside existing version.
/// Restrict incoming keys; recursive merging preserves unrelated future fields.
pub fn manifestPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidMetadataSettings,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMetadataSettings;
    var entries = parsed.value.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!std.mem.eql(u8, name, "version") and !std.mem.eql(u8, name, "author") and !std.mem.eql(u8, name, "icon")) return error.InvalidMetadataSettings;
    }
    return allocator.dupe(u8, json);
}
