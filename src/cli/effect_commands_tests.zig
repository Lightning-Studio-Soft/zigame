//! What `zigame effect` prints, and what it ends with.
const std = @import("std");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const effect_commands = @import("effect_commands.zig");
const effect_tools = @import("../mcp/effect_tools.zig");

const testing = std.testing;

fn report(rows: []const api.EffectRow, findings: []const api.Diagnostic) api.EffectsReport {
    return .{ .arena = undefined, .rows = rows, .findings = findings };
}

const two: []const api.EffectRow = &.{ .{ .name = "torch", .file = "effects/torch.effect.json" }, .{ .name = "fire" } };
const torn: api.Diagnostic = .{ .severity = .err, .path = "effects/torch.effect.json", .line = 5, .message = "not valid JSON at line 5, column 18: a comma or a colon is missing before it" };
const wide: api.Diagnostic = .{ .severity = .warn, .path = "effects/torch.effect.json", .message = "flames: sprite \"assets/wide.png\" is 4096 x 4096 pixels" };

test "effects: the check of the command prints what `zigame check` prints, and fails on an error alone" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const Case = struct { findings: []const api.Diagnostic, ends: u8, says: []const u8 };
    for ([_]Case{
        .{ .findings = &.{}, .ends = commands.exit_ok, .says = "2 effect(s), nothing wrong\n" },
        .{ .findings = &.{wide}, .ends = commands.exit_ok, .says = "effects/torch.effect.json: warning: flames: sprite \"assets/wide.png\" is 4096 x 4096 pixels\nok: 0 errors, 1 warnings\n" },
        .{ .findings = &.{ torn, wide }, .ends = commands.exit_failure, .says = "effects/torch.effect.json:5: error: not valid JSON at line 5, column 18: a comma or a colon is missing before it\neffects/torch.effect.json: warning: flames: sprite \"assets/wide.png\" is 4096 x 4096 pixels\nfailed: 1 errors, 1 warnings\n" },
    }) |case| {
        out.clearRetainingCapacity();
        try testing.expectEqual(case.ends, try effect_commands.checked(&out.writer, &report(two, case.findings), false));
        try testing.expectEqualStrings(case.says, out.written());
    }
    out.clearRetainingCapacity();
    try testing.expectEqual(commands.exit_failure, try effect_commands.checked(&out.writer, &report(two, &.{torn}), true));
    try testing.expectEqualStrings("{\"ok\":false,\"effects\":2,\"findings\":[{\"severity\":\"err\",\"message\":\"not valid JSON at line 5, column 18: a comma or a colon is missing before it\",\"path\":\"effects/torch.effect.json\",\"line\":5}]}\n", out.written());
}

test "effects: the list says how long one is seen, and of one that goes on how long a turn is" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try effect_commands.writeRow(&out.writer, &.{ .name = "dust", .about = "A puff.", .seconds = 1.4, .particles = 12, .settings = "size=1" });
    try effect_commands.writeRow(&out.writer, &.{ .name = "torch", .about = "A flame.", .file = "effects/torch.effect.json", .seconds = 2, .loops = true, .particles = 90 });
    try testing.expectEqualStrings(
        \\  dust           is seen for 1.4 s, 12 particles; size=1
        \\    A puff.
        \\  torch          goes on, one turn is 2 s, 90 particles; size, speed (own file)
        \\    A flame.
        \\
    , out.written());
}

test "effects: what was made says which ready effect it stands in front of, and what is left to do" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try effect_tools.madeText(&out.writer, &.{ .arena = undefined, .name = "fire", .path = "effects/fire.effect.json", .like = "fire", .changes = &.{"size 2"}, .unused = "on the hill, purple rabbits", .instead_of_ready = true, .notes = &.{"it is faint"} });
    try testing.expectEqualStrings(
        \\Made effects/fire.effect.json, from `fire`: size 2.
        \\Wherever this project plays `fire` it plays this file now, not the ready one. Another name keeps both.
        \\Not used: on the hill, purple rabbits. Where and when it plays is for the game to say; anything else is still to do in the file.
        \\- it is faint
        \\
    , out.written());
}
