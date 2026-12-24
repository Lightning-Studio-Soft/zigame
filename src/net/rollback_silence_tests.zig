//! **A sound that played before a wrong guess** (docs/NETWORKING.md →
//! "Rollback"): player 2 holds a key and lets go one tick before a script would
//! do something to a sound. The other machine takes the key for held, does it, and
//! goes back; then its player must hear what the one who knew hears. So must they
//! when the key has nothing to do with it.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const audio = @import("../audio/audio.zig");
const InputFrame = @import("input_frame.zig").InputFrame;
const Session = @import("../ops/ops.zig").Session;
const Driver = @import("driver.zig").Driver;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The script counts how long player 2 has held `jump`. They let go of it after
/// one tick less than it waits for.
const waits_for = 30;
const pressed = 30;
const let_go = pressed + waits_for - 1;
/// Everybody knows by this tick, and the note is over soon after.
const known = 75;

const Case = struct {
    name: []const u8,
    start: []const u8,
    act: []const u8,
    /// It goes on where it was caught, so it is over a few ticks later.
    late: bool = false,
};

const play = "self.state.sound = zigame.audio.play(\"note.wav\")";
const hum = "zigame.world.spawn(\"Hum\"):add(\"AudioSource\", { clip = \"note.wav\", play_on_start = true })";
const music = "zigame.world.spawn(\"Hum\"):add(\"Music\", { track = \"note.wav\", looping = false, fade_in = 0, fade_out = 0 })";

const cases = [_]Case{
    .{ .name = "stop", .start = play, .act = "zigame.audio.stop(self.state.sound)" },
    .{ .name = "stop_all", .start = play, .act = "zigame.audio.stop_all()" },
    .{ .name = "set_paused", .start = play, .act = "zigame.audio.set_paused(self.state.sound, true)" },
    .{ .name = "set_volume", .start = play, .act = "zigame.audio.set_volume(self.state.sound, 0.1)" },
    .{ .name = "set_bus_volume", .start = play, .act = "zigame.audio.set_bus_volume(\"sfx\", 0.1)" },
    .{ .name = "set_bus_paused", .start = play, .act = "zigame.audio.set_bus_paused(\"sfx\", true)", .late = true },
    .{ .name = "the entity goes", .start = hum, .act = "zigame.world.destroy(zigame.world.find(\"Hum\"))" },
    .{ .name = "the switch", .start = hum, .act = "zigame.world.find(\"Hum\"):set(\"AudioSource\", { play_on_start = false })" },
    .{ .name = "another clip", .start = hum, .act = "zigame.world.find(\"Hum\"):set(\"AudioSource\", { clip = \"other.wav\" })" },
    .{ .name = "the music stops", .start = music, .act = "zigame.world.find(\"Hum\"):set(\"Music\", { playing = false })" },
};

/// What each machine (slot - 1) played from `known` on.
const Ears = struct {
    frames: [2]usize = @splat(0),
    level: [2]f32 = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        if (slot != 2 or tick < pressed or tick >= let_go) return .{};
        return .{ .buttons = @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{}) };
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Ears = @ptrCast(@alignCast(ctx));
        var mix: [1600]f32 = undefined;
        const read = session.audio.?.readFrames(&mix);
        if (tick < known) return;
        var peak: f32 = 0;
        for (mix[0 .. read * 2]) |sample| peak = @max(peak, @abs(sample));
        self.frames[slot - 1] += @intFromBool(peak > 0.001);
        self.level[slot - 1] += peak;
    }
};

test "a sound that a wrong guess stopped, paused, turned down or replaced is heard as on the machine that knew" {
    var project = try test_project.create();
    defer project.deinit();
    for ([_][]const u8{ "note.wav", "other.wav" }, [_]f32{ 1.5, 3 }, [_]f32{ 437.3, 291.7 }) |name, seconds, tone| {
        const file = try std.fs.path.join(allocator, &.{ project.root, name });
        defer allocator.free(file);
        try audio.wav.writeBlip(allocator, file, .{ .sample_rate = 48_000, .channels = 1 }, seconds, tone);
    }
    var bad: usize = 0;
    for (cases) |case| {
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self)
            \\  self.state.slot = self:get("PlayerSlot").slot
            \\  self.state.tick, self.state.held = 0, 0
            \\end
            \\function on_update(self)
            \\  local state = self.state
            \\  if state.slot ~= 1 then return end
            \\  state.tick = state.tick + 1
            \\  if state.tick == 5 then {s} end
            \\  state.held = zigame.input.player(2).action("jump") and state.held + 1 or 0
            \\  if state.held == {d} then {s} end
            \\end
        , .{ case.start, waits_for, case.act });
        defer allocator.free(script);
        try test_project.writeFile(project.root, "scripts/player.lua", script);
        var ears: Ears = .{};
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .ticks = 180,
            .digest_interval = 10,
            .input_delay = 2,
            .conditions = .{ .latency_ms = 80 },
            .drive = .{ .ctx = &ears, .call = Ears.drive },
            .watch = .{ .ctx = &ears, .call = Ears.watch },
        });
        defer report.deinit(allocator);
        const later = @as(isize, @intCast(ears.frames[0])) - @as(isize, @intCast(ears.frames[1]));
        const alike = if (case.late) later >= 0 and later <= 8 else @abs(later) <= 2 and @abs(ears.level[0] / ears.level[1] - 1) < 0.1;
        if (alike and report.in_sync and report.peers[0].rollbacks > 0 and ears.level[1] > 0.15) continue;
        bad += 1;
        std.debug.print("\nWRONG {s}: heard in {any} frames at {any}, {d} rollbacks, in sync {}\n", .{
            case.name, ears.frames, ears.level, report.peers[0].rollbacks, report.in_sync,
        });
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}

/// The tick of a script in which every sound ends and another begins. The script
/// counts from 1, and what is pressed counts two ticks later: `key` is for the one
/// before.
const ends = 30;
const key = ends - 4;

/// How many of the frames from `heard_from` on each machine (slot - 1) heard something in.
const After = struct {
    const heard_from = 45;
    const heard_until = 100;
    frames: [2]usize = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        if (slot != 2 or tick != key) return .{};
        return .{ .buttons = @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{}) };
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *After = @ptrCast(@alignCast(ctx));
        var mix: [1600]f32 = undefined;
        const read = session.audio.?.readFrames(&mix);
        if (tick < heard_from or tick >= heard_until) return;
        for (mix[0 .. read * 2]) |sample| if (@abs(sample) > 0.001) {
            self.frames[slot - 1] += 1;
            return;
        };
    }
};

const next_level = "{\"zigame_scene\":1,\"entities\":[" ++
    "{\"id\":0,\"name\":\"One\",\"parent\":null,\"components\":{\"Transform\":{},\"PlayerSlot\":{\"slot\":1}}}," ++
    "{\"id\":1,\"name\":\"Two\",\"parent\":null,\"components\":{\"Transform\":{},\"PlayerSlot\":{\"slot\":2}}}," ++
    "{\"id\":2,\"name\":\"Bell\",\"parent\":null,\"components\":{\"Transform\":{},\"Script\":{\"path\":\"scripts/next.lua\"}}}]}";

test "a sound that begins after every other was stopped, or in the next level, stays when the match goes back over it" {
    const jingle = "zigame.audio.play(\"note.wav\")";
    var bad: usize = 0;
    for ([_]struct { name: []const u8, act: []const u8, later: []const u8 = "" }{
        .{ .name = "stop_all and a jingle", .act = "zigame.audio.stop_all() " ++ jingle },
        .{ .name = "stop_all, and a jingle two ticks later", .act = "zigame.audio.stop_all()", .later = jingle },
        .{ .name = "the next level plays one as it starts", .act = "zigame.scene.load(\"scenes/next.json\")" },
    }) |case| {
        var project = try test_project.create();
        defer project.deinit();
        const file = try std.fs.path.join(allocator, &.{ project.root, "note.wav" });
        defer allocator.free(file);
        try audio.wav.writeBlip(allocator, file, .{ .sample_rate = 48_000, .channels = 1 }, 3, 437.3);
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self) self.state.slot, self.state.tick = self:get("PlayerSlot").slot, 0 end
            \\function on_update(self)
            \\  if self.state.slot ~= 1 then return end
            \\  self.state.tick = self.state.tick + 1
            \\  if self.state.tick == {d} then {s} end
            \\  if self.state.tick == {d} then {s} end
            \\end
        , .{ ends, case.act, ends + 2, case.later });
        defer allocator.free(script);
        try test_project.writeFile(project.root, "scripts/player.lua", script);
        try test_project.writeFile(project.root, "scripts/next.lua", "function on_start(self) " ++ jingle ++ " end");
        try test_project.writeFile(project.root, "scenes/next.json", next_level);
        var after: After = .{};
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .ticks = 140,
            .digest_interval = 10,
            .input_delay = 2,
            .conditions = .{ .latency_ms = 120 },
            .drive = .{ .ctx = &after, .call = After.drive },
            .watch = .{ .ctx = &after, .call = After.watch },
        });
        defer report.deinit(allocator);
        const all = After.heard_until - After.heard_from;
        if (report.in_sync and report.peers[0].rollbacks > 0 and after.frames[0] == all and after.frames[1] == all) continue;
        bad += 1;
        std.debug.print("\nWRONG {s}: heard in {any} of {d} frames, {d} rollbacks, in sync {}\n", .{ case.name, after.frames, all, report.peers[0].rollbacks, report.in_sync });
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}
