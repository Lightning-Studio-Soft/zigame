//! Fuzz target: `.gemini/config.json`, in which a repository names a folder
//! that Antigravity CLI runs hooks from (`project/loose_json.zig`). Whatever
//! text a strict reader finds behind the key, the loose one finds too, and
//! what it gives is whole letters.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const loose_json = @import("../../project/loose_json.zig");

const key = "personal_customization_dir";

pub const target = fuzz.Target{
    .name = "loose_json",
    .format = .json,
    .run = runLooseJson,
    .dictionary = &.{ key, "Personal_Customization_DIR", "people/{user}", "//", "/*", "*/", "\\\"", "\\u005f", "\\u017f", "\\ud83d", "\\ude00" },
};

fn runLooseJson(allocator: std.mem.Allocator, input: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wanted = try strictly(arena, input);
    var is_found = wanted == null;
    var texts: loose_json.Texts = .{ .json = input, .name = key };
    while (texts.next()) |text| {
        const whole = try loose_json.plain(arena, text);
        if (!std.unicode.utf8ValidateSlice(whole)) return common.oracle("loose_json: a text is not whole letters", text, whole);
        if (wanted) |said| is_found = is_found or std.mem.eql(u8, said, whole);
    }
    if (!is_found) return common.oracle("loose_json: a text that a strict reader finds is not there", wanted.?, input);
}

/// What a strict reader finds behind the key; null for no text there, and for
/// what is not JSON.
fn strictly(arena: std.mem.Allocator, input: []const u8) error{OutOfMemory}!?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const behind = value.object.get(key) orelse return null;
    return if (behind == .string) behind.string else null;
}
