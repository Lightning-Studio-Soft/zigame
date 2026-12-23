//! **A rollback match that goes through levels full of bodies**
//! (docs/NETWORKING.md → "The next level"): two players walk among crates, a
//! seesaw and a rope, take each other to another level, begin one again and
//! add a third on top, over a line that delays and loses. It ends where the
//! same match ends on a perfect one, bit for bit.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;

const Project = ops_mod.Project;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Walks, and counts what touches it: where its board stands is in the digest.
const walker =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  self.touched = 0
    \\  local me = self.id
    \\  zigame.on("collision", function(event)
    \\    if event.began and (event.a == me or event.b == me) then self.touched = self.touched + 1 end
    \\  end)
    \\end
    \\function on_update(self)
    \\  local keys = zigame.input.player(self.slot)
    \\  local x = (keys.action("right") and 1 or 0) - (keys.action("left") and 1 or 0)
    \\  zigame.physics.move(self.id, { x = x * 5, y = 0, z = 0 })
    \\  zigame.world.find("Score " .. self.slot):set("Transform", { position = { x = self.touched, y = 0, z = 50 } })
    \\end
;
/// Fire held for eight ticks goes on, jump begins again, left adds a scene or
/// takes it out.
const chooser =
    \\local held, tick = { 0, 0 }, 0
    \\function on_update(self)
    \\  tick = tick + 1
    \\  self:set("Transform", { position = { x = #zigame.scene.loaded() + #zigame.scene.loaded()[1], y = tick, z = 90 } })
    \\  for slot = 1, 2 do
    \\    local keys = zigame.input.player(slot)
    \\    held[slot] = keys.action("fire") and held[slot] + 1 or 0
    \\    if held[slot] == 8 then zigame.scene.load(OTHER) end
    \\    if keys.pressed("jump") then zigame.scene.load(zigame.scene.loaded()[1]) end
    \\    if keys.pressed("left") then
    \\      if #zigame.scene.loaded() == 1 then zigame.scene.load("scenes/more.json", "additive") else zigame.scene.unload("scenes/more.json") end
    \\    end
    \\  end
    \\end
;

fn thing(comptime id: []const u8, comptime name: []const u8, comptime place: []const u8, comptime parts: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"name\":\"" ++ name ++ "\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[" ++ place ++ "]}" ++ parts ++ "}}";
}

fn hero(comptime slot: []const u8) []const u8 {
    return ",\"CharacterBody\":{},\"PlayerSlot\":{\"slot\":" ++ slot ++ "},\"Script\":{\"path\":\"scripts/walker.lua\"}";
}

const crate = ",\"RigidBody\":{\"mass\":4},\"Collider\":{\"shape\":\"box\",\"size\":[0.45,0.45,0.45]}";
const barrel = ",\"RigidBody\":{\"mass\":2,\"restitution\":0.6},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.5}";
const ground = ",\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[14,0.5,6]}";
const lift = ",\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"shape\":\"box\",\"size\":[1,0.1,1]},\"Mover\":{\"speed\":2,\"points\":[{\"position\":[0,0,0]},{\"position\":[0,2,0]}]}";
const seesaw = ",\"RigidBody\":{\"mass\":6},\"Collider\":{\"shape\":\"box\",\"size\":[1.6,0.1,0.6]},\"Joint\":{\"kind\":\"hinge\",\"axis\":[0,0,1],\"limited\":true,\"limit_min\":-25,\"limit_max\":25}";

const without_rope = "{\"zigame_scene\":1,\"entities\":[" ++
    thing("0", "Floor", "0,-0.5,0", ground) ++ "," ++
    thing("1", "Chooser", "0,0,90", ",\"Script\":{\"path\":\"scripts/first.lua\"}") ++ "," ++
    thing("2", "Walker 1", "-3,1,0", hero("1")) ++ "," ++
    thing("3", "Walker 2", "3,1,0", hero("2")) ++ "," ++
    thing("4", "Score 1", "0,0,50", "") ++ "," ++
    thing("5", "Score 2", "0,0,50", "") ++ "," ++
    thing("6", "Crate 1", "-1,0.45,0", crate) ++ "," ++
    thing("7", "Crate 2", "0,0.45,0", crate) ++ "," ++
    thing("8", "Crate 3", "-0.5,1.36,0", crate) ++ "," ++
    thing("9", "Seesaw", "-7,1.2,0", seesaw) ++ "," ++
    thing("10", "Load", "3.4,2.2,0", ",\"RigidBody\":{\"mass\":8},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.5}");
const rope = "," ++ thing("11", "Crane", "3.4,6,0", ",\"Rope\":{\"target\":10,\"length\":3.2,\"segments\":6}");
/// Other things under the same ids.
const next = "{\"zigame_scene\":1,\"entities\":[" ++
    thing("0", "Chooser", "0,0,90", ",\"Script\":{\"path\":\"scripts/next.lua\"}") ++ "," ++
    thing("1", "Walker 2", "2,2,0", hero("2")) ++ "," ++
    thing("2", "Walker 1", "-2,2,0", hero("1")) ++ "," ++
    thing("3", "Floor", "0,0.5,0", ground) ++ "," ++
    thing("4", "Barrel 1", "0,3,0", barrel) ++ "," ++
    thing("5", "Barrel 2", "0.4,4.5,0", barrel) ++ "," ++
    thing("6", "Score 2", "0,0,50", "") ++ "," ++
    thing("7", "Score 1", "0,0,50", "") ++ "," ++
    thing("8", "Lift", "5,1.2,0", lift) ++ "]}";
const more = "{\"zigame_scene\":1,\"entities\":[" ++
    thing("0", "Bridge", "0,3,0", ",\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[1.5,0.1,2]}") ++ "," ++
    thing("1", "Boulder", "0.2,5,0", barrel) ++ "," ++
    thing("2", "Gate", "-4,2,0", ",\"RigidBody\":{\"mass\":3},\"Collider\":{\"shape\":\"box\",\"size\":[0.1,1,0.5]},\"Joint\":{\"kind\":\"hinge\",\"axis\":[0,0,1]}") ++ "]}";

/// Both players' keys, a new choice every few ticks.
const Keys = struct {
    /// Scenes begun, added and taken out on the first player's machine.
    changes: usize = 0,
    last: u64 = 0,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        for ([_][]const u8{ "left", "right", "jump", "fire" }, [_]u64{ 23, 17, 97, 131 }, [_]u64{ 21, 15, 4, 12 }, 0..) |name, lasts, down, index| {
            var generator = std.Random.DefaultPrng.init(77 ^ (@as(u64, slot) << 32) ^ (index << 40) ^ (tick / lasts));
            if (generator.random().float(f32) >= 0.45 or tick % lasts >= down) continue;
            const button = InputFrame.buttonIndex(&session.input_map, name) orelse continue;
            frame.buttons |= @as(u64, 1) << button;
        }
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Keys = @ptrCast(@alignCast(ctx));
        if (slot != 1) return;
        var hash = std.hash.Wyhash.init(session.scene_set.count);
        for (session.scene_set.slice()) |*loaded| hash.update(loaded.getPath());
        const now = hash.final();
        self.changes += @intFromBool(now != self.last);
        self.last = now;
    }
};

/// The digest the match ends with on both machines.
fn play(root: []const u8, conditions: sim_network.Conditions) !u64 {
    var keys = Keys{};
    var report = try sim_harness.run(allocator, std.testing.io, root, .{
        .model = .rollback,
        .scene = "scenes/first.json",
        .ticks = 900,
        .digest_interval = 10,
        .input_delay = 2,
        .conditions = conditions,
        .seed = 5,
        .drive = .{ .ctx = &keys, .call = Keys.drive },
        .watch = .{ .ctx = &keys, .call = Keys.watch },
    });
    defer report.deinit(allocator);
    try expect(report.refusal == null and report.desync == null and report.in_sync);
    try expect(keys.changes >= 4);
    if (conditions.latency_ms > 0) try expect(report.peers[0].resimulated > 100 and report.peers[1].resimulated > 100);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    return report.peers[0].final_digest;
}

fn tour(comptime first: []const u8, comptime two_d: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "tour" });
    defer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "tour", .{ .git = false });
        defer project.deinit();
        if (two_d) try project.setManifestKey(allocator, "physics", "\"2d\"");
    }
    try tmp.dir.createDirPath(std.testing.io, "tour/scripts");
    try tmp.dir.createDirPath(std.testing.io, "tour/scenes");
    for ([_][2][]const u8{
        .{ "tour/scripts/walker.lua", walker },
        .{ "tour/scripts/first.lua", "local OTHER = \"scenes/next.json\"\n" ++ chooser },
        .{ "tour/scripts/next.lua", "local OTHER = \"scenes/first.json\"\n" ++ chooser },
        .{ "tour/scenes/first.json", first },
        .{ "tour/scenes/next.json", next },
        .{ "tour/scenes/more.json", more },
    }) |file| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    const perfect = try play(root, .{});
    try expectEqual(perfect, try play(root, .{ .latency_ms = 90, .jitter_ms = 40, .loss_percent = 10 }));
}

test "a rollback match through levels full of bodies ends on a bad wire where it ends on a perfect one" {
    try tour(without_rope ++ "]}", false);
}

test "a 2D one does too" {
    try tour(without_rope ++ "]}", true);
}

test "and so does one with a rope in a level" {
    try tour(without_rope ++ rope ++ "]}", false);
}
