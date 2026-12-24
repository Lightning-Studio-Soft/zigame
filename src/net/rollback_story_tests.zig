//! **What is heard and seen of a film and of a conversation in a rollback match**:
//! the sound with its words, the voice, the screen, on the machine that started them
//! and on the one that hears of it later. A script starts a sound and a screen of its
//! own beside them.
const std = @import("std");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const InputFrame = @import("input_frame.zig").InputFrame;
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const files = [_][2][]const u8{
    .{
        "timelines/bell.timeline.json",
        \\{ "length": 3,
        \\  "sounds": [ { "at": 0, "sound": "bell.wav" } ],
        \\  "screens": [ { "at": 0, "screen": "card" } ] }
    },
    .{
        "talks/guard.talk.json",
        \\{ "aside": true, "speakers": [ { "id": "guard" } ],
        \\  "lines": [ { "who": "guard", "say": "Halt!", "voice": "halt.wav", "for": 3 } ] }
    },
    .{
        "subtitles.json",
        \\{ "sounds": { "bell.wav": { "lines": [ { "text": "ding", "seconds": 3 } ] } } }
    },
    .{ "ui/card.json", screenFile("card") },
    .{ "ui/own.json", screenFile("own") },
    // Player 1's `fire` starts all of it. The number of the script's own sound is
    // where the player stands, so machines that number sounds apart have two worlds.
    .{
        "scripts/player.lua",
        \\function on_start(self)
        \\  self.state.slot = self:get("PlayerSlot").slot
        \\  self.state.calls, self.state.handle = 0, 0
        \\end
        \\function on_update(self, dt)
        \\  if self.state.slot == 1 and zigame.input.player(1).pressed("fire") then
        \\    self.state.calls = self.state.calls + 1
        \\    zigame.timeline.play("bell")
        \\    zigame.talk.start("guard")
        \\    zigame.ui.show("own")
        \\    self.state.handle = zigame.audio.play("own.wav")
        \\  end
        \\  self:set("Transform", { position = { x = self.state.calls, y = self.state.handle, z = 0 } })
        \\end
    },
};

fn screenFile(comptime name: []const u8) []const u8 {
    return "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Screen\", \"components\": { \"Screen\": { \"name\": \"" ++ name ++
        "\", \"pauses_world\": false, \"captures_input\": false } } }, { \"id\": 1, \"name\": \"Words" ++ name ++
        "\", \"parent\": 0, \"components\": { \"Text\": { \"text\": \"" ++ name ++ "\", \"size\": [400, 40] } } } ] }";
}

const none = [2]usize{ 0, 0 };

/// A match of 16 seconds on a line that makes it go back several times a second, and
/// what each machine had in the middle of its films.
const Match = struct {
    /// The other player presses nothing: only the machine that hears of the film late
    /// goes back.
    quiet: bool = false,
    /// Frames in the middle of a film, by machine.
    frames: [2]usize = none,
    /// Of those: a sound is missing or there twice, the sound's words are, the film's
    /// screen is, the script's own is.
    silent: [2]usize = none,
    wordless: [2]usize = none,
    bare: [2]usize = none,
    own_bare: [2]usize = none,
    /// Ticks both ran again, and whether the two worlds are one at the end.
    again: u64 = 0,
    in_sync: bool = false,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Match = @ptrCast(@alignCast(ctx));
        var frame: InputFrame = .{};
        if (slot == 1) {
            if (tick % 240 >= 60 and tick % 240 < 64) frame.buttons |= buttonOf(session, "fire");
        } else if (!self.quiet and tick / 5 % 2 == 1) frame.buttons |= buttonOf(session, "jump");
        return frame;
    }

    fn buttonOf(session: *Session, name: []const u8) u64 {
        return @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, name) orelse return 0);
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Match = @ptrCast(@alignCast(ctx));
        const machine = slot - 1;
        const line = session.world.getComponent(session.findEntityByName("Film") orelse return, components.Timeline) orelse return;
        if (line.state != .playing or line.time < 0.4 or line.time > 2.6) return;
        const player = session.world.getComponent(session.findEntityByName("One") orelse return, components.Transform) orelse return;
        self.frames[machine] += 1;
        // Nothing pulls the mix, so the script's sounds all stay; and one film's, one voice.
        const own: usize = @intFromFloat(player.position[0]);
        self.silent[machine] += @intFromBool(session.audio.?.oneShotCount() != own + 2);
        const has_words = for (session.subtitles.now.slice()) |*words| {
            if (std.mem.eql(u8, words.text(), "ding")) break true;
        } else false;
        self.wordless[machine] += @intFromBool(!has_words);
        self.bare[machine] += @intFromBool(!session.screens.isShown("card"));
        self.own_bare[machine] += @intFromBool(!session.screens.isShown("own"));
    }

    fn play(self: *Match, model: sim_harness.Model) !void {
        var project = try test_project.create();
        defer project.deinit();
        for (files) |file| try test_project.writeFile(project.root, file[0], file[1]);
        for ([_][]const u8{ "bell.wav", "halt.wav", "own.wav" }) |name| {
            const clip = try std.fs.path.join(allocator, &.{ project.root, name });
            defer allocator.free(clip);
            try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
        }
        {
            const session = try Session.open(allocator, std.testing.io, project.root);
            defer session.deinit();
            try session.loadDefaultScene();
            const ops = session.ops();
            _ = try ops.spawn(.{ .name = "Film", .components_json = "{\"Transform\":{},\"Timeline\":{\"file\":\"timelines/bell.timeline.json\"}}" });
            _ = try ops.spawn(.{ .name = "Guard", .components_json = "{\"Transform\":{},\"Talk\":{\"file\":\"talks/guard.talk.json\"}}" });
            _ = try ops.spawn(.{ .name = "Screens", .components_json = "{\"Screens\":{\"screens\":[{\"name\":\"card\",\"path\":\"ui/card.json\"},{\"name\":\"own\",\"path\":\"ui/own.json\"}]}}" });
            try ops.saveScene(session.project.defaultScenePath());
        }
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = model,
            .ticks = 960,
            .digest_interval = 30,
            .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
            .seed = 31,
            .drive = .{ .ctx = self, .call = drive },
            .watch = .{ .ctx = self, .call = watch },
        });
        defer report.deinit(allocator);
        try expect(report.refusal == null);
        self.again = report.peers[0].resimulated + report.peers[1].resimulated;
        self.in_sync = report.in_sync;
        errdefer std.debug.print("{any}\n", .{self});
        try expect(self.frames[0] > 300 and self.frames[1] > 300);
    }
};

test "a film, its sound, words and screen, and a voice beside it are there on both machines of a lockstep match" {
    var match: Match = .{};
    try match.play(.lockstep);
    errdefer std.debug.print("{any}\n", .{match});
    for ([_][2]usize{ match.silent, match.wordless, match.bare, match.own_bare }) |missing| try expectEqual(none, missing);
    try expect(match.in_sync);
}

test "a film's sound, its words and a voice go on through every rollback, once, on both machines" {
    var match: Match = .{};
    try match.play(.rollback);
    errdefer std.debug.print("{any}\n", .{match});
    try expect(match.again > 200);
    try expectEqual(none, match.silent);
    try expectEqual(none, match.wordless);
    try expect(match.in_sync);
}

test "machines that hear of a film at different times number the sounds after it alike" {
    var match: Match = .{ .quiet = true };
    try match.play(.rollback);
    errdefer std.debug.print("{any}\n", .{match});
    try expect(match.again > 0);
    try expectEqual(none, match.silent);
    try expect(match.in_sync);
}

test "a film's screen stays up through every rollback as a script's own does" {
    var match: Match = .{};
    try match.play(.rollback);
    errdefer std.debug.print("{any}\n", .{match});
    try expect(match.again > 200);
    try expectEqual(none, match.own_bare);
    try expectEqual(none, match.bare);
}

/// A film that player 2 starts by holding `jump` for six ticks. They always let go after
/// five, but the other machine hears that late and takes them to hold on, so it has begun
/// the film by then. Its sound had the number the script's own gets in truth.
const Guess = struct {
    const project_files = [_][2][]const u8{
        .{ "timelines/bell.timeline.json", "{ \"length\": 3, \"sounds\": [ { \"at\": 0, \"sound\": \"bell.wav\" } ] }" },
        .{
            "scripts/player.lua",
            \\function on_start(self)
            \\  self.state.slot = self:get("PlayerSlot").slot
            \\  self.state.held, self.state.calls, self.state.since = 0, 0, 1000
            \\end
            \\function on_update(self, dt)
            \\  if self.state.slot ~= 2 then return end
            \\  self.state.since = self.state.since + 1
            \\  if zigame.input.player(2).action("jump") then
            \\    self.state.held = self.state.held + 1
            \\    if self.state.held == 6 then zigame.timeline.play("bell") end
            \\  elseif self.state.held > 0 then
            \\    self.state.held, self.state.since = 0, 0
            \\    self.state.calls = self.state.calls + 1
            \\    zigame.audio.play("own.wav")
            \\  end
            \\  if self.state.since == 30 then zigame.timeline.play("bell") end
            \\  if self.state.since == 45 then zigame.timeline.stop("bell") end
            \\  self:set("Transform", { position = { x = self.state.calls, y = 0, z = 0 } })
            \\end
        },
    };
    const round = 160;

    /// Frames in which a machine had begun the film though nobody held on.
    guessed: [2]usize = none,
    /// Frames after the real film was stopped, and those without all of the script's sounds.
    frames: [2]usize = none,
    cut: [2]usize = none,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame: InputFrame = .{};
        if (slot == 2 and tick > round and tick % round < 5) frame.buttons |= Match.buttonOf(session, "jump");
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Guess = @ptrCast(@alignCast(ctx));
        const machine = slot - 1;
        const line = session.world.getComponent(session.findEntityByName("Film") orelse return, components.Timeline) orelse return;
        const player = session.world.getComponent(session.findEntityByName("Two") orelse return, components.Transform) orelse return;
        const along = tick % round;
        if (along < 25) self.guessed[machine] += @intFromBool(line.state == .playing);
        if (along < 80 or player.position[0] == 0) return;
        self.frames[machine] += 1;
        // Nothing pulls the mix: what was not stopped is there.
        const own: usize = @intFromFloat(player.position[0]);
        self.cut[machine] += @intFromBool(session.audio.?.oneShotCount() != own);
    }
};

test "a film begun on a wrong guess leaves nothing that stops the sound of somebody else" {
    var project = try test_project.create();
    defer project.deinit();
    for (Guess.project_files) |file| try test_project.writeFile(project.root, file[0], file[1]);
    for ([_][]const u8{ "bell.wav", "own.wav" }) |name| {
        const clip = try std.fs.path.join(allocator, &.{ project.root, name });
        defer allocator.free(clip);
        try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
    }
    {
        const session = try Session.open(allocator, std.testing.io, project.root);
        defer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Film", .components_json = "{\"Transform\":{},\"Timeline\":{\"file\":\"timelines/bell.timeline.json\"}}" });
        try session.ops().saveScene(session.project.defaultScenePath());
    }
    var guess: Guess = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 1280,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 31,
        .drive = .{ .ctx = &guess, .call = Guess.drive },
        .watch = .{ .ctx = &guess, .call = Guess.watch },
    });
    defer report.deinit(allocator);
    errdefer std.debug.print("{any}\n", .{guess});
    try expect(report.refusal == null and report.in_sync);
    try expect(guess.guessed[0] > 0);
    try expect(guess.frames[0] > 300 and guess.frames[1] > 300);
    try expectEqual(none, guess.cut);
}

/// A film plays from the start. Player 2 holds `jump` for five ticks of the six after
/// which it would stop, or stand still for a moment; the other machine takes them to
/// hold on. The film's sound is over long before the match is.
const Kept = struct {
    /// Frames with the film's sound playing, and those after its end in which any was.
    heard: [2]usize = none,
    late: [2]usize = none,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame: InputFrame = .{};
        if (slot == 2 and tick >= 60 and tick < 65) frame.buttons |= Match.buttonOf(session, "jump");
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Kept = @ptrCast(@alignCast(ctx));
        if (tick < 80) return;
        const playing = session.audio.?.oneShotCount() > 0;
        if (tick < 180) self.heard[slot - 1] += @intFromBool(playing) else self.late[slot - 1] += @intFromBool(playing);
    }
};

test "a film that stopped on a wrong guess sounds on, and its sound ends with it" {
    for ([_][]const u8{ "zigame.timeline.stop(\"bell\")", "zigame.timeline.pause(\"bell\")" }) |act| {
        var project = try test_project.create();
        defer project.deinit();
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self) self.state.slot, self.state.tick, self.state.held = self:get("PlayerSlot").slot, 0, 0 end
            \\function on_update(self, dt)
            \\  if self.state.slot ~= 2 then return end
            \\  self.state.tick = self.state.tick + 1
            \\  if self.state.tick == 5 then zigame.timeline.play("bell") end
            \\  if self.state.tick == 185 then zigame.timeline.stop("bell") end
            \\  self.state.held = zigame.input.player(2).action("jump") and self.state.held + 1 or 0
            \\  if self.state.held == 6 then {s} end
            \\end
        , .{act});
        defer allocator.free(script);
        try test_project.writeFile(project.root, "scripts/player.lua", script);
        try test_project.writeFile(project.root, "timelines/bell.timeline.json", "{ \"length\": 30, \"sounds\": [ { \"at\": 0, \"sound\": \"bell.wav\" } ] }");
        const clip = try std.fs.path.join(allocator, &.{ project.root, "bell.wav" });
        defer allocator.free(clip);
        try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
        {
            const session = try Session.open(allocator, std.testing.io, project.root);
            defer session.deinit();
            try session.loadDefaultScene();
            _ = try session.ops().spawn(.{ .name = "Film", .components_json = "{\"Transform\":{},\"Timeline\":{\"file\":\"timelines/bell.timeline.json\"}}" });
            try session.ops().saveScene(session.project.defaultScenePath());
        }
        var seen: Kept = .{};
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .ticks = 260,
            .digest_interval = 10,
            .input_delay = 2,
            .conditions = .{ .latency_ms = 80 },
            .drive = .{ .ctx = &seen, .call = Kept.drive },
            .watch = .{ .ctx = &seen, .call = Kept.watch },
        });
        defer report.deinit(allocator);
        std.debug.print("\na film that a guess ends with {s}: its sound is there in {any} frames, {any} after its end, {d} rollbacks, in sync {}\n", .{ act, seen.heard, seen.late, report.peers[0].rollbacks, report.in_sync });
        try expect(report.in_sync and report.peers[0].rollbacks > 0);
        try expect(seen.heard[1] >= 100 and seen.heard[0] >= 100);
        // Stopped in tick 185, and known everywhere a few later.
        try expect(seen.late[0] < 20 and seen.late[1] < 20);
    }
}
