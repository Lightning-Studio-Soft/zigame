//! `zigame features [words]` (`features_command.zig`): everything without a word,
//! one thing with some, quoted or not, and never a project's own files.
const std = @import("std");
const args = @import("args.zig");
const features = @import("../project/features.zig");
const features_command = @import("features_command.zig");

const testing = std.testing;
const expect = testing.expect;

fn run(words: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const invocation = try args.parse(words);
    try testing.expectEqual(args.Command.features, invocation.command);
    try features_command.answer(testing.allocator, invocation.rest(), .{}, &out.writer);
    return out.toOwnedSlice();
}

test "features command: no word lists everything, and words find one thing, quoted or not" {
    const all = try run(&.{"features"});
    defer testing.allocator.free(all);
    for (features.all) |*feature| try expect(std.mem.indexOf(u8, all, feature.name) != null);

    const quoted = try run(&.{ "features", "how do I record a trailer" });
    defer testing.allocator.free(quoted);
    try expect(std.mem.startsWith(u8, quoted, features.find("record").?.name));
    const bare = try run(&.{ "features", "how", "do", "I", "record", "a", "trailer" });
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings(quoted, bare);
}

test "features command: a terminal is told of the terminal's own list, never of a file it may not have" {
    const overview = try run(&.{ "features", "what", "can", "it", "do" });
    defer testing.allocator.free(overview);
    try expect(std.mem.endsWith(u8, overview, "All of them: zigame features\n"));
    const nothing = try run(&.{ "features", "xylophone" });
    defer testing.allocator.free(nothing);
    try testing.expectEqualStrings("Nothing here is about \"xylophone\". Try another word for it, or zigame features for everything.\n", nothing);
}
