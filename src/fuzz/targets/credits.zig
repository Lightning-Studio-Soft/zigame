//! Fuzz target: `credits.json`, where an asset came from and on what terms
//! (`assets/credits.zig`) — a cloned project's file. What loads is encoded,
//! read again and encoded again: the bytes must not move.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const credits_mod = @import("../../assets/credits.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `credits.json`, the project's record of sources and licences.
pub const target = Target{
    .name = "credits",
    .format = .json,
    .run = runCredits,
    .dictionary = &.{ "credits", "path", "title", "author", "source", "license", "attribution", "assets/", "../", "CC0-1.0", "CC-BY-4.0", "OFL", "custom", "own" },
};

fn runCredits(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.parse(allocator, input, &diag);
    defer credits.deinit();
    for (credits.entries.items) |entry| {
        var buffer: [512]u8 = undefined;
        if (credits_mod.normalizePath(&buffer, entry.path) == null) {
            std.debug.print("\nfuzz oracle: credits.json kept a path it should refuse: \"{s}\"\n", .{entry.path});
            return error.FuzzOracle;
        }
        _ = credits.covering(entry.path) orelse return common.oracle("credits.json: a record does not cover its own path", entry.path, "");
    }
    const markdown = try credits.renderMarkdown(allocator, "Fuzz");
    defer allocator.free(markdown);
    const first = try credits.encode(allocator);
    defer allocator.free(first);
    var again = credits_mod.parse(allocator, first, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("credits.json: the engine does not read the file it wrote", first, err);
    };
    defer again.deinit();
    const second = try again.encode(allocator);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("credits.json: re-encoding wrote different bytes", first, second);
}
