//! **What is heard in a rollback match** (docs/NETWORKING.md → "Rollback"): a
//! tick that runs again does not play its sounds again, a sound that did not
//! happen after all is stopped, and what a script says reaches the rows and the
//! listeners of every machine once.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const InputFrame = @import("input_frame.zig").InputFrame;
const ops_mod = @import("../ops/ops.zig");
const sync_project = @import("state_sync_test_project.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Each player's `fire` plays a sound; the count of them is the entity's
/// place, and so is the handle the script was given: every machine agrees on
/// both. A humming thing comes with one `jump` and goes with the next.
const caller =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.calls, self.state.handle, self.state.hums = 0, 0, 0
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  if input.pressed("fire") then
    \\    self.state.calls = self.state.calls + 1
    \\    self.state.handle = zigame.audio.play("blip.wav", { volume = 0.1 * self.state.slot })
    \\  end
    \\  if input.pressed("jump") then
    \\    local there = zigame.world.find("Hum " .. self.state.slot .. "-" .. self.state.hums)
    \\    if there then
    \\      zigame.world.destroy(there)
    \\    else
    \\      self.state.hums = self.state.hums + 1
    \\      local hum = zigame.world.spawn("Hum " .. self.state.slot .. "-" .. self.state.hums)
    \\      hum:add("AudioSource", { clip = "blip.wav", play_on_start = true, looping = true })
    \\    end
    \\  end
    \\  self:set("Transform", { position = { x = self.state.calls, y = self.state.handle, z = 0 } })
    \\end
;

/// What each machine heard, looked at after its every frame.
const Heard = struct {
    /// Index: the slot - 1.
    calls: [2]f32 = @splat(0),
    live: [2]usize = @splat(0),
    /// Frames in which the mixer held another number of sounds than the world
    /// had asked for.
    wrong: [2]usize = @splat(0),
    /// The sound of every hum that was there after the last frame, by the
    /// hum's name.
    hums: [2]std.StringHashMapUnmanaged(usize) = @splat(.empty),
    /// Hums made.
    hummed: [2]usize = @splat(0),
    /// Frames after which a hum that was there before had another sound: it
    /// began again in the middle.
    broken: [2]usize = @splat(0),

    fn deinit(self: *Heard) void {
        for (&self.hums) |*hums| self.forget(hums);
    }

    fn forget(_: *Heard, hums: *std.StringHashMapUnmanaged(usize)) void {
        var names = hums.keyIterator();
        while (names.next()) |name| allocator.free(name.*);
        hums.deinit(allocator);
        hums.* = .empty;
    }

    fn hear(self: *Heard, index: usize, session: *Session) !void {
        const world = &session.world;
        var now: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer self.forget(&now);
        for (world.entitiesWith(components.AudioSource)) |entity| {
            const name = world.getName(entity) orelse continue;
            const record = session.audio.?.sounds.get(entity) orelse {
                self.wrong[index] += 1;
                continue;
            };
            const sound = @intFromPtr(record.sound);
            if (self.hums[index].get(name)) |before| {
                self.broken[index] += @intFromBool(before != sound);
            } else self.hummed[index] += 1;
            try now.put(allocator, try allocator.dupe(u8, name), sound);
        }
        self.wrong[index] += @intFromBool(session.audio.?.sounds.count() != now.count());
        self.forget(&self.hums[index]);
        self.hums[index] = now;
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        const index = slot - 1;
        self.calls[index] = 0;
        for ([_][]const u8{ "One", "Two" }) |name| {
            const entity = session.findEntityByName(name) orelse return;
            self.calls[index] += (session.world.getComponent(entity, components.Transform) orelse return).position[0];
        }
        self.live[index] = session.audio.?.oneShotCount();
        if (@as(f32, @floatFromInt(self.live[index])) != self.calls[index]) self.wrong[index] += 1;
        self.hear(index, session) catch {
            self.wrong[index] += 1;
        };
    }
};

test "a tick a rollback runs again plays its sounds once, and one that did not happen stops" {
    var project = try test_project.create();
    defer project.deinit();
    const script = try std.fs.path.join(allocator, &.{ project.root, "scripts", "player.lua" });
    defer allocator.free(script);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = script, .data = caller });
    const clip = try std.fs.path.join(allocator, &.{ project.root, "blip.wav" });
    defer allocator.free(clip);
    try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
    var heard: Heard = .{};
    defer heard.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 600,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.4,
        .seed = 31,
        .watch = .{ .ctx = &heard, .call = Heard.watch },
    });
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    std.debug.print("\nsounds in rollback: {any} asked for, {any} in the mixer, {any} frames wrong, {any} hums, {any} began again, {d} ticks run again\n", .{
        heard.calls, heard.live, heard.wrong, heard.hummed, heard.broken, report.peers[0].resimulated + report.peers[1].resimulated,
    });
    try expect(report.peers[0].resimulated + report.peers[1].resimulated > 100);
    try expect(heard.calls[0] > 20 and heard.calls[0] < 64);
    try expectEqual([2]usize{ 0, 0 }, heard.wrong);
    try expect(heard.hummed[0] > 8);
    try expectEqual([2]usize{ 0, 0 }, heard.broken);
    // The handles are in the world: the machines agree on them too.
    try expect(report.in_sync);
}

/// Players 1 and 2 shout twice within a few ticks, the same words both times and
/// turn about: One by a sound, Two by a line of the script's. A shout while the
/// other one holds `jump` does not happen, which a machine that guesses the other
/// one's keys learns later. It is the first of the two, the second, or neither.
const Shouts = struct {
    const every = 40;

    const script =
        \\function on_start(self)
        \\  self.state.slot = self:get("PlayerSlot").slot
        \\  self.state.words, self.state.at, self.state.tick = 0, 0, 0
        \\end
        \\function on_update(self)
        \\  local state = self.state
        \\  state.tick = state.tick + 1
        \\  local own, other = zigame.input.player(state.slot), zigame.input.player(3 - state.slot)
        \\  if own.pressed("fire") and not other.action("jump") then
        \\    state.words, state.at = state.tick // 40 % 8, state.tick
        \\    if state.slot == 1 then zigame.audio.play("shout" .. state.words .. ".wav")
        \\    else zigame.subtitles.say("2 " .. state.words, { seconds = 0.5 }) end
        \\  end
        \\  self:set("Transform", { position = { x = state.words, y = state.at, z = state.tick } })
        \\end
    ;

    /// By machine: frames in which the words of a shout of the last twenty ticks
    /// were not up, and lines that were up of one that did not happen.
    missing: [2]usize = @splat(0),
    wrong: [2]usize = @splat(0),
    /// The own player's last shout, and how many were taken back.
    last: [2]f32 = @splat(0),
    undone: [2]usize = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        for (1..3) |player| {
            for (0..2) |shout| {
                const when = 5 + (player - 1) * every / 2 + shout * 8;
                const now = tick % every;
                if (slot == player) {
                    if (now == when) frame.buttons |= buttonOf(session, "fire");
                } else if (tick / every % 3 == shout + 1 and now + 1 >= when and now < when + 3) frame.buttons |= buttonOf(session, "jump");
            }
        }
        return frame;
    }

    fn buttonOf(session: *Session, name: []const u8) u64 {
        return @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, name) orelse return 0);
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Shouts = @ptrCast(@alignCast(ctx));
        const machine = slot - 1;
        for ([_][]const u8{ "One", "Two" }, 0..) |name, player| {
            const entity = session.findEntityByName(name) orelse return;
            const at = (session.world.getComponent(entity, components.Transform) orelse return).position;
            var up = false;
            for (session.subtitles.now.slice()) |*line| {
                const words = line.text();
                if (words[0] != '1' + @as(u8, @intCast(player))) continue;
                if (@as(f32, @floatFromInt(words[2] - '0')) == at[0]) up = true else self.wrong[machine] += 1;
            }
            self.missing[machine] += @intFromBool(at[1] > 0 and at[2] - at[1] < 20 and !up);
            if (player != machine) continue;
            self.undone[machine] += @intFromBool(at[1] < self.last[machine]);
            self.last[machine] = at[1];
        }
    }
};

test "what is said in a rollback match is on every screen, whoever said it, and as if a tick that did not happen had said nothing" {
    var project = try test_project.create();
    defer project.deinit();
    try test_project.writeFile(project.root, "scripts/player.lua", Shouts.script);
    var words: std.Io.Writer.Allocating = .init(allocator);
    defer words.deinit();
    try words.writer.writeAll("{ \"sounds\": {");
    for (0..8) |index| try words.writer.print("{s} \"shout{d}.wav\": {{ \"lines\": [ {{ \"text\": \"1 {d}\", \"seconds\": 0.5 }} ] }}", .{ if (index > 0) "," else "", index, index });
    try words.writer.writeAll(" } }");
    try test_project.writeFile(project.root, "subtitles.json", words.written());

    var shouts: Shouts = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 900,
        .digest_interval = 10,
        .input_delay = 2,
        .conditions = .{ .latency_ms = 80, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 9,
        .drive = .{ .ctx = &shouts, .call = Shouts.drive },
        .watch = .{ .ctx = &shouts, .call = Shouts.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("\nwords in rollback: {any} shouts taken back, {any} frames without the words of one that happened, {any} lines of one that did not\n", .{ shouts.undone, shouts.missing, shouts.wrong });
    try expect(shouts.last[0] > 800 and shouts.last[1] > 800);
    try expect(shouts.undone[0] > 5 and shouts.undone[1] > 5);
    try expectEqual([2]usize{ 0, 0 }, shouts.missing);
    try expectEqual([2]usize{ 0, 0 }, shouts.wrong);
    try expect(report.in_sync);
}

/// Slots 1 and 2 tap `jump` for one tick, turn about.
const Bells = struct {
    const every = 13;
    const first = 60;
    const last = 840;

    /// By slot - 1: what the row counted, and the listener.
    rows: [2]f64 = @splat(0),
    heard: [2]f64 = @splat(0),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        if (tick < first or tick >= last or (tick + @as(u64, slot) * 5) % every != 0) return .{};
        const button = InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{};
        return .{ .buttons = @as(u64, 1) << button };
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Bells = @ptrCast(@alignCast(ctx));
        self.rows[slot - 1] = components.variables_mod.getNumber(&session.world, "rows") orelse -1;
        self.heard[slot - 1] = components.variables_mod.getNumber(&session.world, "heard") orelse -1;
    }
};

test "what a script says in a rollback match reaches the rows and the listeners of every machine, once" {
    const ringer =
        \\function on_start(self) zigame.on("ding", function() zigame.vars.add("heard", 1) end) end
        \\function on_update(self)
        \\  for slot = 1, 2 do if zigame.input.player(slot).pressed("jump") then zigame.emit("ding") end end
        \\end
    ;
    var project = try sync_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = &.{
            .{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"rows\",\"number\":0},{\"name\":\"heard\",\"number\":0}]}}" },
            .{ .name = "Bell", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/ringer.lua\"},\"Trigger\":{\"reactions\":[{\"on\":\"custom\",\"event\":\"ding\",\"do\":\"add_to_variable\",\"target\":\"rows\",\"value\":\"1\"}]}}" },
        },
        .files = &.{ .{ "scripts/ringer.lua", ringer }, .{ "scripts/player.lua", "function on_start(self) end\n" } },
    });
    defer project.deinit();
    var bells: Bells = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 900,
        .digest_interval = 10,
        .input_delay = 2,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 5,
        .drive = .{ .ctx = &bells, .call = Bells.drive },
        .watch = .{ .ctx = &bells, .call = Bells.watch },
    });
    defer report.deinit(allocator);
    try expect(report.peers[0].rollbacks + report.peers[1].rollbacks > 50);
    const taps: f64 = 2 * (Bells.last - Bells.first) / Bells.every;
    try expectEqual([2]f64{ taps, taps }, bells.rows);
    try expectEqual([2]f64{ taps, taps }, bells.heard);
    try expect(report.in_sync);
}

/// Sparks with dice of their own, which are in the world and so in its digest.
const spark =
    \\{ "zigame_scene": 1, "entities": [ { "id": 0, "name": "Spark", "parent": null, "components": {
    \\  "Transform": {}, "ParticleEmitter": { "rate": 0, "burst": 4, "lifetime": 0.3, "seed": 7 } } } ] }
;

test "a rollback match that plays more cues than are remembered stays in sync: one played again rolls as it did" {
    var project = try test_project.create();
    defer project.deinit();
    const files = [_][2][]const u8{
        .{
            "scripts/player.lua",
            \\function on_start(self) self.slot = self:get("PlayerSlot").slot end
            \\function on_update(self, dt)
            \\  if zigame.input.player(self.slot).action("fire") then zigame.cue("spark", self) end
            \\end
        },
        .{ "prefabs/spark.json", spark },
        .{ "cues/spark.cue.json", "{ \"effect\": \"prefabs/spark.json\", \"life\": 0.5 }" },
    };
    for (files) |file| {
        const path = try std.fs.path.join(allocator, &.{ project.root, file[0] });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = file[1] });
    }
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 360,
        .digest_interval = 5,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.4,
        .seed = 31,
    });
    defer report.deinit(allocator);
    const mine = &report.peers[0];
    std.debug.print("a cue every tick fire is held: {d} played, {d} ticks run again, in sync {}\n", .{ mine.cues_played, mine.resimulated, report.in_sync });
    try expect(mine.cues_played > 2 * cue_ops.recent_len and mine.resimulated > 100);
    try expect(report.in_sync);
}
