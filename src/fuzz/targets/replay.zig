//! Fuzz target: `.replay` files (`harness/replay.zig`) — the bug-report
//! format a person attaches to a chat message. What loads is written back out
//! and read again: the same bytes. The zigame it says it was made on is read
//! on its own too, of a file no zigame can play.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const replay = @import("../../harness/replay.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `.replay` files (`harness/replay.zig`): the bug-report format a person
/// attaches to a chat message.
pub const target = Target{
    .name = "replay",
    .format = .json_lines,
    .run = runReplay,
    .dictionary = &.{ "zigame_replay", "project", "project_hash", "scene", "seed", "step", "engine", "viewport", "screens", "frame", "kind", "name", "phase", "frames", "x", "y", "value", "digest", "player", "key", "action", "mouse_move", "mouse_button", "gamepad_axis", "gamepad_button", "text", "press", "release", "hold", "actions", "action_state", "action_axis", "local_players", "player_settings", "zigame_player_settings", "players", "controls", "options", "controller", "join", "in_use", "windows", "screen", "window", "offset", "size", "locked", "edges", "language" },
};

fn runReplay(allocator: Allocator, input: []const u8) anyerror!void {
    var header = try replay.parseHeader(allocator, input);
    header.deinit();
    _ = replay.scanLastFrame(input);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const made_by = try replay.madeBy(arena_state.allocator(), input);
    var recording = try replay.parse(allocator, input);
    defer recording.deinit();
    _ = recording.lastFrame();
    if (!std.mem.eql(u8, made_by, recording.header.engine)) return common.oracle("replay: the zigame it was made on is another one when only that is read", recording.header.engine, made_by);
    var rows: [8]replay.Entry = undefined;
    _ = recording.entriesAt(0, &rows);

    // What the engine wrote it reads back.
    const first = try recording.toOwnedText(allocator);
    defer allocator.free(first);
    var again = replay.parse(allocator, first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("replay: the engine does not read the replay it wrote", first, err);
    };
    defer again.deinit();
    const second = try again.toOwnedText(allocator);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("replay: writing the re-read replay wrote different bytes", first, second);
}
