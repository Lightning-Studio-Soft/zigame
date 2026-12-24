//! Cues as a match plays them: a host and two clients over a network that
//! delays and loses, and what every machine played. Nothing here looks at a
//! message: a test asks what a person at that screen saw and heard, and when.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const actions = @import("actions.zig");
const audio = @import("../audio/audio.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const relevance = @import("relevance.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const input_frame_mod = @import("input_frame.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// 75 ms each way with bursts, and one packet in twenty never arrives.
const bad_wire = @import("sim_network.zig").Conditions{ .latency_ms = 75, .jitter_ms = 25, .loss_percent = 5 };

/// Everything `cues/` holds here. `near` carries five metres.
const files = [_][2][]const u8{
    .{ "prefabs/sparks.json", @import("../ops/cue_ops_tests.zig").sparks },
    .{ "cues/ring.cue.json", "{ \"sound\": \"blip.wav\", \"pitch_spread\": 0.2 }" },
    .{ "cues/boom.cue.json", "{ \"effect\": \"prefabs/sparks.json\", \"life\": 0.5 }" },
    .{ "cues/whisper.cue.json", "{ \"sound\": \"blip.wav\" }" },
    .{ "cues/near.cue.json", "{ \"sound\": \"blip.wav\", \"range\": 5 }" },
    .{ "cues/swing.cue.json", "{ \"sound\": \"blip.wav\" }" },
    .{ "cues/flash.cue.json", "{ \"effect\": \"prefabs/sparks.json\", \"life\": 5, \"sound\": \"blip.wav\" }" },
    .{ "scripts/player.lua", player_script },
    .{ "scripts/bell.lua", bell_script },
};

/// A tap swings (a cue of the script's own) and casts (a cue of an action; the
/// host refuses every third cast, after its flash).
const player_script =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  self.presses = 0
    \\  zigame.net.on_action("cast", function(action)
    \\    zigame.cue("flash", { entity = action.player, at = action.data.at })
    \\    if action.data.doomed and not action.predicted then return false, "the host says no" end
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  if zigame.input.player(self.slot).pressed("jump") then
    \\    self.presses = self.presses + 1
    \\    zigame.cue("swing", self)
    \\    local at = self:get("Transform").position
    \\    zigame.net.act("cast", nil, { doomed = self.presses % 3 == 0, at = { x = at.x, y = 2, z = -1 } })
    \\  end
    \\end
;

/// The host's own: a bell that swings to and fro, and things that happen
/// around it.
const bell_script =
    \\function on_update(self, dt)
    \\  self.t = (self.t or 0) + 1
    \\  self:set("Transform", { position = { x = math.sin(self.t / 40) * 3, y = 2, z = -4 } })
    \\  if self.t % 20 == 0 then zigame.cue("ring", self) end
    \\  if self.t % 35 == 0 then
    \\    zigame.cue("boom", { at = { x = self.t % 7 - 3.3, y = 0.5, z = -6 }, normal = { x = 1, y = 1, z = 0 }, scale = 2 })
    \\  end
    \\  if self.t % 50 == 0 then zigame.cue("whisper", { at = { x = 0, y = 1, z = 0 }, to = 3 }) end
    \\  if self.t % 30 == 0 then zigame.cue("near", self) end
    \\end
;

/// One cue a machine played.
const Seen = struct {
    hash: u32,
    tick: u64,
    seed: u32,
    at: [3]f32,
    /// By the host's names: who it was about.
    about: u8 = 0,
    /// A client: how far past its moment it was played, in ticks.
    after: f64 = 0,
    /// The host: which players were within `near`'s reach (a bit a slot).
    reached: u8 = 0,
    /// A client, for a cue on a thing: how far from it, as it is drawn there.
    off: f32 = 0,
};

/// What every machine played, by slot - 1.
const Log = struct {
    lists: [3]std.ArrayList(Seen) = @splat(.empty),
    counted: [3]u64 = @splat(0),
    /// Entities of a flash there at the end, and the most there ever were.
    flashes: [3]usize = @splat(0),
    most: [3]usize = @splat(0),
    failed: bool = false,

    fn deinit(self: *Log) void {
        for (&self.lists) |*list| list.deinit(allocator);
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, driver: *Driver) void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        const index = slot - 1;
        const state = &session.cues;
        var back = state.played -| self.counted[index];
        while (back > 0) {
            back -= 1;
            const one = state.last(back) orelse {
                self.failed = true;
                continue;
            };
            const at: [4]f32 = one.at;
            var seen = Seen{ .hash = one.hash, .tick = one.tick, .seed = one.seed, .at = at[0..3].* };
            if (one.entity) |entity| {
                const name = session.world.getName(entity) orelse "";
                for ([_][]const u8{ "One", "Two", "Three", "Bell" }, 1..) |wanted, number| {
                    if (std.mem.eql(u8, name, wanted)) seen.about = @intCast(number);
                }
            }
            if (driver.syncClient()) |client| {
                seen.after = client.render_tick - @as(f64, @floatFromInt(one.tick + 1));
                if (one.entity) |entity| {
                    const drawn: [4]f32 = world_matrices.positionOf(&session.world, entity);
                    if (!one.placed) seen.off = @import("state_sync_client.zig").distance(seen.at, drawn[0..3].*);
                }
            } else for (1..4) |player| {
                const anchor = relevance.anchorOf(&session.world, @intCast(player)) orelse continue;
                const off = [3]f32{ anchor[0] - seen.at[0], anchor[1] - seen.at[1], anchor[2] - seen.at[2] };
                if (off[0] * off[0] + off[1] * off[1] + off[2] * off[2] <= 25) seen.reached |= @as(u8, 1) << @intCast(player);
            }
            self.lists[index].append(allocator, seen) catch {
                self.failed = true;
            };
        }
        self.counted[index] = state.played;
        self.flashes[index] = 0;
        for (session.world.entitiesWith(cue_ops.Effect)) |entity| {
            const name = session.world.getName(entity) orelse continue;
            self.flashes[index] += @intFromBool(std.mem.eql(u8, name, "cue flash"));
        }
        self.most[index] = @max(self.most[index], self.flashes[index]);
    }

    /// How often the machine of `slot` played the cue `one`: the same name, the
    /// same moment, the same dice.
    fn count(self: *const Log, slot: usize, one: *const Seen) usize {
        var found: usize = 0;
        for (self.lists[slot - 1].items) |*other| {
            if (other.hash == one.hash and other.tick == one.tick and other.seed == one.seed and other.about == one.about) found += 1;
        }
        return found;
    }

    fn total(self: *const Log, slot: usize, name: []const u8) usize {
        var found: usize = 0;
        for (self.lists[slot - 1].items) |*one| found += @intFromBool(one.hash == actions.nameHash(name));
        return found;
    }
};

/// A press of `jump` for one single tick, now and then.
const Taps = struct {
    until: u64,
    presses: [4]usize = @splat(0),
    last: [4]u64 = @splat(std.math.maxInt(u64)),

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Taps = @ptrCast(@alignCast(ctx));
        if (slot < 2 or slot > 3 or tick < 60 or tick >= self.until) return .{};
        if ((tick + @as(u64, slot) * 5) % 23 != 0) return .{};
        const button = InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{};
        if (self.last[slot - 1] != tick) self.presses[slot - 1] += 1;
        self.last[slot - 1] = tick;
        return .{ .buttons = @as(u64, 1) << button };
    }
};

fn makeProject() !test_project.Created {
    var project = try test_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .files = &files,
        .extra = &.{.{
            .name = "Bell",
            .json = "{\"Transform\":{\"position\":[0,2,-4]},\"Script\":{\"path\":\"scripts/bell.lua\"},\"Replicated\":{}}",
        }},
    });
    errdefer project.deinit();
    try addBlip(&project);
    return project;
}

fn addBlip(project: *const test_project.Created) !void {
    const clip = try std.fs.path.join(allocator, &.{ project.root, "blip.wav" });
    defer allocator.free(clip);
    try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.1, 440);
}

/// Sparks as a game without cues shares them: a thing that is sent. Each is
/// gone before the next is made, which would else take its id.
const sent_sparks =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Sparks", "parent": null, "components": {
    \\      "Transform": { "scale": [0.5, 0.5, 0.5] },
    \\      "MeshRenderer": { "mesh": "sphere", "material": "gold" },
    \\      "ParticleEmitter": { "rate": 0, "burst": 12, "lifetime": 0.4, "spread_deg": 40, "seed": 7 },
    \\      "Lifetime": { "seconds": 0.4 }, "Replicated": {} } },
    \\  { "id": 1, "name": "Glow", "parent": 0, "components": {
    \\      "Transform": { "position": [0, 1, 0] }, "Light": { "intensity": 3 } } } ] }
;

/// What a match cost its one client, and the things it was sent.
const Cost = struct { bytes_per_second: f64, spawns: u64, despawns: u64 };

/// The cost of a match whose bell runs `line` twice a second.
fn costOf(line: []const u8) !Cost {
    var script: [512]u8 = undefined;
    var project = try test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{
            .{ "prefabs/sparks.json", @import("../ops/cue_ops_tests.zig").sparks },
            .{ "prefabs/sent.json", sent_sparks },
            .{ "cues/boom.cue.json", "{ \"effect\": \"prefabs/sparks.json\", \"life\": 0.4 }" },
            .{ "scripts/player.lua", "function on_update() end" },
            .{ "scripts/bell.lua", try std.fmt.bufPrint(&script, "function on_update(self) self.t = (self.t or 0) + 1; if self.t % 30 == 0 then {s} end end", .{line}) },
        },
        .extra = &.{.{ .name = "Bell", .json = "{\"Transform\":{\"position\":[0,2,-4]},\"Script\":{\"path\":\"scripts/bell.lua\"},\"Replicated\":{}}" }},
    });
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 1200,
        .digest_interval = 60,
        .conditions = bad_wire,
        .seed = 3,
        .input_rate = 0,
    });
    defer report.deinit(allocator);
    try expect(report.in_sync);
    const client = &report.peers[1];
    return .{ .bytes_per_second = client.bytes_received_per_second, .spawns = client.spawns, .despawns = client.despawns };
}

test "a cue costs less than the same effect as a thing that is sent, and nothing appears for it" {
    const quiet = try costOf("");
    const cues = try costOf("zigame.cue('boom', { at = { x = self.t % 7 - 3, y = 1, z = -6 } })");
    const things = try costOf("zigame.world.spawn_prefab('prefabs/sent.json', { x = self.t % 7 - 3, y = 1, z = -6 })");
    const cue = (cues.bytes_per_second - quiet.bytes_per_second) / 2;
    const thing = (things.bytes_per_second - quiet.bytes_per_second) / 2;
    std.debug.print("sparks twice a second, bytes each to one client: {d:.0} as a cue, {d:.0} as a replicated thing ({d} arrived, {d} left; the match without them: {d:.0} bytes/s)\n", .{ cue, thing, things.spawns, things.despawns, quiet.bytes_per_second });
    // Each one really was there, or the comparison says nothing.
    try expect(things.spawns >= 38 and things.despawns >= 37 and cues.spawns == 0);
    try expect(cue > 0 and cue < thing);
}

test "three hundred cues in one tick are all played on every client, each once, in whatever order they come" {
    var project = try test_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .files = &.{
            .{ "cues/ring.cue.json", "{ \"sound\": \"blip.wav\" }" },
            .{ "scripts/player.lua", "function on_update() end" },
            .{
                "scripts/bell.lua",
                \\function on_update(self)
                \\  self.t = (self.t or 0) + 1
                \\  if self.t ~= 120 then return end
                \\  for index = 0, 299 do zigame.cue("ring", { at = { x = index % 20, y = 1, z = index // 20 } }) end
                \\end
            },
        },
        .extra = &.{.{ .name = "Bell", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/bell.lua\"},\"Replicated\":{}}" }},
    });
    defer project.deinit();
    try addBlip(&project);
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = 300,
        .conditions = .{ .latency_ms = 75, .jitter_ms = 25, .loss_percent = 0 },
        .seed = 11,
        .input_rate = 0,
    });
    defer report.deinit(allocator);
    try expectEqual(@as(u64, 300), report.peers[0].cues_played);
    try expectEqual(@as(u64, 0), report.peers[0].cues_dropped);
    for (report.peers[1..]) |*client| {
        try expectEqual(@as(u64, 300), client.cues_shown);
        try expectEqual(@as(u64, 0), client.cues_late);
    }
}

test "every machine plays every cue once, when it has come to it, with the host's dice" {
    const ticks: u64 = 3600;
    var project = try makeProject();
    defer project.deinit();
    var log = Log{};
    defer log.deinit();
    // The last flash is over before the end, on every screen.
    var taps = Taps{ .until = ticks - 360 };
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = ticks,
        .digest_interval = 1,
        .conditions = bad_wire,
        .seed = 7,
        .drive = .{ .ctx = &taps, .call = Taps.drive },
        .watch = .{ .ctx = &log, .call = Log.watch },
    });
    defer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
    try expect(report.in_sync and !log.failed);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);

    // What the host's world played: on every client that should hear it, once.
    var missed: usize = 0;
    var twice: usize = 0;
    var astray: usize = 0;
    var expected: usize = 0;
    for (log.lists[0].items) |*one| {
        if (one.tick + 60 >= ticks) continue;
        for ([_]usize{ 2, 3 }) |slot| {
            const wanted = if (one.hash == actions.nameHash("whisper"))
                slot == 3
            else if (one.hash == actions.nameHash("near"))
                one.reached & (@as(u8, 1) << @intCast(slot)) != 0
            else
                true;
            const got = log.count(slot, one);
            if (!wanted) {
                astray += got;
                continue;
            }
            expected += 1;
            if (got == 0) missed += 1;
            if (got > 1) twice += 1;
        }
    }
    // When a client played them, and where: at the place the host named, or
    // on the thing, where that machine draws it then.
    var placed_off: f32 = 0;
    var thing_off: f32 = 0;
    var early: usize = 0;
    var latest: f64 = 0;
    var latest_sum: f64 = 0;
    var timed: usize = 0;
    for (log.lists[1..], 2..) |*list, slot| {
        for (list.items) |*one| {
            // Its own, and those about its own player, are of its own present.
            if (one.about == slot) continue;
            early += @intFromBool(one.after < 0);
            latest = @max(latest, one.after);
            latest_sum += one.after;
            timed += 1;
            thing_off = @max(thing_off, one.off);
            if (one.about != 0) continue;
            for (log.lists[0].items) |*host| {
                if (host.hash != one.hash or host.tick != one.tick or host.seed != one.seed) continue;
                for (host.at, one.at) |lane, other| placed_off = @max(placed_off, @abs(lane - other));
            }
        }
    }
    std.debug.print("cues: {d} expected on the clients, {d} never came, {d} came twice, {d} went astray, {d} too early; {d:.2} ticks after their moment on average, {d:.1} at most\n", .{
        expected, missed, twice, astray, early, latest_sum / @as(f64, @floatFromInt(@max(timed, 1))), latest,
    });
    std.debug.print("cues at a place: {d:.4} m off at most; on a thing: {d:.4} m from where it was drawn\n", .{ placed_off, thing_off });
    std.debug.print("taps {any}, swings {d} {d} {d}, flashes {d} {d} {d}, flash effects at once {any}, left {any}\n", .{
        taps.presses[1..3].*,  log.total(1, "swing"), log.total(2, "swing"), log.total(3, "swing"),
        log.total(1, "flash"), log.total(2, "flash"), log.total(3, "flash"), log.most,
        log.flashes,
    });
    try expect(expected > 600);
    try expectEqual(@as(usize, 0), twice);
    try expectEqual(@as(usize, 0), astray);
    try expectEqual(@as(usize, 0), early);
    // Three copies of each: one in eight thousand is lost with one packet in twenty.
    try expect(missed <= 1);
    try expect(latest < 12);
    try expect(placed_off <= 1.0 / 128.0 and thing_off == 0);

    // A player's own swing is heard once at that player, in the tick of the
    // key, and never again when the host's copy comes.
    const swings = taps.presses[1] + taps.presses[2];
    try expect(swings > 200);
    for (1..4) |slot| try expect(log.total(slot, "swing") == swings or (slot > 1 and log.total(slot, "swing") == swings - missed));
    // A refused cast flashed at the one who cast it alone, until the host's word came.
    const doomed_two = taps.presses[1] / 3;
    const doomed_three = taps.presses[2] / 3;
    try expectEqual(swings - doomed_two - doomed_three, log.total(1, "flash"));
    try expect(log.total(2, "flash") + missed >= swings - doomed_three and log.total(2, "flash") <= swings - doomed_three);
    try expect(log.total(3, "flash") + missed >= swings - doomed_two and log.total(3, "flash") <= swings - doomed_two);
    // And no effect outlives its five seconds anywhere.
    for (log.most) |most| try expect(most > 3);
    try expectEqual([3]usize{ 0, 0, 0 }, log.flashes);
}
