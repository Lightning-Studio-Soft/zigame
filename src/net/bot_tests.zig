//! A bot's walk is the same for the same seed: the same frames, and a game
//! played on them ends in the same state.
const std = @import("std");
const bot = @import("bot.zig");
const input_frame = @import("input_frame.zig");
const sync_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const InputFrame = input_frame.InputFrame;
const allocator = std.testing.allocator;

const Walked = struct { frames: u64, state: u64, changes: u32 };

/// `ticks` of the bot pressing for slot 2 of the state-sync test project:
/// a digest of its frames, and the world's at the end.
fn walk(root: []const u8, seed: u64, ticks: u32) !Walked {
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    var hands = bot.Walk.init(seed, bot.default_rate);
    var digest = std.hash.Wyhash.init(seed);
    var changes: u32 = 0;
    var last: InputFrame = .{};
    for (0..ticks) |_| {
        const pressed = hands.next(&session.input_map);
        if (!pressed.eql(last)) changes += 1;
        last = pressed;
        var wire: [input_frame.wire_len]u8 = undefined;
        pressed.encode(&wire);
        digest.update(&wire);
        session.setNetworkInputs(&.{ .{}, pressed, .{} });
        try session.ops().step(1);
    }
    return .{ .frames = digest.final(), .state = session.stateDigest(), .changes = changes };
}

test "bot_walk: the same seed walks the same frames into the same world, another seed another" {
    var project = try sync_project.create();
    defer project.deinit();
    const first = try walk(project.root, 7, 300);
    const again = try walk(project.root, 7, 300);
    const other = try walk(project.root, 8, 300);
    try std.testing.expectEqual(first.frames, again.frames);
    try std.testing.expectEqual(first.state, again.state);
    try std.testing.expect(first.frames != other.frames);
    try std.testing.expect(first.state != other.state);
    // It presses: a few changes a second, not every tick and not never.
    try std.testing.expect(first.changes >= 10 and first.changes <= 100);
}
