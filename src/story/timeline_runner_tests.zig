//! Tests for a time line playing in a world (`timeline_runner.zig`).
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const animation = @import("../animation/animation.zig");
const digest = @import("../harness/digest.zig");
const file_mod = @import("timeline_file.zig");
const runner_mod = @import("timeline_runner.zig");
const Belongs = @import("timeline_cast.zig").Belongs;
const floating_origin = @import("../procgen/floating_origin.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Timeline = components.Timeline;
const dt: f32 = 1.0 / 60.0;
const path = "timelines/t.timeline.json";

/// A world with one time line in it, stepped as the session steps it, that
/// writes down everything the time line asks for.
pub const Set = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    runner: runner_mod.Runner,
    /// The time line's entity.
    film: u32 = 0,
    guest: bool = false,
    match: bool = false,
    told: std.ArrayList(u8) = .empty,
    /// The screens that are up, by names of its own: a file read again takes its with it.
    up: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn init(self: *Set, text: []const u8) !void {
        const allocator = testing.allocator;
        self.* = .{ .world = .init(allocator), .registry = .init(allocator), .bus = .init(allocator), .runner = .init(allocator, "") };
        errdefer self.deinit();
        try components.registerBuiltins(&self.registry);
        try self.write(path, text);
        self.film = try self.world.createNamedEntity("Film");
        var starts: Timeline = .{ .state = .playing };
        starts.setFile(path);
        try self.world.setComponent(self.film, Timeline, starts);
    }

    pub fn deinit(self: *Set) void {
        self.told.deinit(testing.allocator);
        for (self.up.keys()) |name| testing.allocator.free(name);
        self.up.deinit(testing.allocator);
        self.runner.deinit();
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    pub fn write(self: *Set, file: []const u8, text: []const u8) !void {
        var diag: file_mod.Diag = .{};
        self.runner.cache.put(file, text, &diag) catch |err| {
            std.debug.print("{s}: {s}\n", .{ file, diag.message() });
            return err;
        };
    }

    pub fn line(self: *Set) *Timeline {
        return self.world.getComponentMut(self.film, Timeline).?;
    }

    pub fn put(self: *Set, name: []const u8, position: [3]f32) !u32 {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(position[0], position[1], position[2]) });
        return entity;
    }

    pub fn find(self: *Set, name: []const u8) ?u32 {
        return components.reactions.findByName(&self.world, name);
    }

    pub fn steps(self: *Set, count: usize) !void {
        for (0..count) |_| {
            self.bus.beginFrame();
            const frame: runner_mod.Frame = .{
                .runner = &self.runner,
                .world = &self.world,
                .registry = &self.registry,
                .bus = &self.bus,
                .hooks = .{ .ctx = self, .cue = cue, .spawn = spawn },
                .dt = dt,
                .guest = self.guest,
                .match = self.match,
            };
            runner_mod.advance(&frame);
            for (self.bus.queue.items) |event| try self.told.print(testing.allocator, "{s}({d}) ", .{ event.name(), event.number });
            animation.tick(&self.world, dt);
            runner_mod.film(&frame);
        }
    }

    pub fn expectTold(self: *Set, wanted: []const u8) !void {
        try testing.expectEqualStrings(wanted, std.mem.trimEnd(u8, self.told.items, " "));
        self.told.clearRetainingCapacity();
    }

    /// The same world to the last bit, or which component of whom is not.
    pub fn expectSame(self: *Set, other: *Set, when: []const u8) !void {
        if (digest.worldDigest(&self.world, &self.registry) == digest.worldDigest(&other.world, &other.registry)) return;
        std.debug.print("{s}: {d} and {d} entities\n", .{ when, self.world.entityCount(), other.world.entityCount() });
        var walk = self.world.entityIterator();
        while (walk.next()) |entity| {
            for (self.registry.allMetas()) |*meta| {
                const mine = self.world.getComponentByMeta(entity, meta);
                const theirs = if (other.world.isAlive(entity)) other.world.getComponentByMeta(entity, meta) else null;
                if (mine == null and theirs == null) continue;
                const same = mine != null and theirs != null and digest.componentDigest(meta, mine.?) == digest.componentDigest(meta, theirs.?);
                if (!same) std.debug.print("  {d} {s}: {s} ({} {})\n", .{ entity, self.world.getName(entity) orelse "", meta.name, mine != null, theirs != null });
            }
        }
        return error.TestExpectedEqual;
    }

    fn cue(ctx: *anyopaque, owner: u32, what: runner_mod.Cue) void {
        const self: *Set = @ptrCast(@alignCast(ctx));
        _ = owner;
        self.note(what) catch {};
    }

    fn note(self: *Set, what: runner_mod.Cue) !void {
        const allocator = testing.allocator;
        switch (what) {
            .sound => |sound| try self.told.print(allocator, "sound:{s} ", .{sound.file}),
            .screen => |screen| {
                if (screen.shown == self.up.contains(screen.name)) return;
                try self.told.print(allocator, "{s}:{s} ", .{ if (screen.shown) "up" else "down", screen.name });
                if (screen.shown) return self.up.put(allocator, try allocator.dupe(u8, screen.name), {});
                allocator.free(self.up.fetchOrderedRemove(screen.name).?.key);
            },
            .over => while (self.up.pop()) |last| {
                try self.told.print(allocator, "down:{s} ", .{last.key});
                allocator.free(last.key);
            },
            .cut => try self.told.print(allocator, "cut ", .{}),
            .comes_on, .silence, .line_over, .rest, .speaks => {},
        }
    }

    /// Any prefab is one entity with a camera marker in it, so a test sees it.
    fn spawn(ctx: *anyopaque, prefab: []const u8) ?u32 {
        const self: *Set = @ptrCast(@alignCast(ctx));
        if (!std.mem.startsWith(u8, prefab, "prefabs/")) return null;
        const root = self.put("Fresh", .{ 0, 0, 0 }) catch return null;
        const under = self.put("Hat", .{ 0, 1, 0 }) catch return null;
        self.world.setParent(under, root) catch return null;
        return root;
    }
};

const busy =
    \\{ "length": 3,
    \\  "keys": [
    \\    { "at": 0.5, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
    \\    { "at": 1.5, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] },
    \\    { "at": 0, "entity": "Lamp", "field": "Light.intensity", "value": 0, "ease": "linear" },
    \\    { "at": 3, "entity": "Lamp", "field": "Light.intensity", "value": 6, "ease": "linear" } ],
    \\  "clips": [ { "at": 1, "entity": "Guard", "clip": "Wave" } ],
    \\  "events": [ { "at": 0, "event": "first" }, { "at": 1.5, "event": "open", "number": 7 }, { "at": 3, "event": "last" } ],
    \\  "sounds": [ { "at": 1.5, "sound": "sounds/gate.wav" } ],
    \\  "screens": [ { "at": 1, "for": 1, "screen": "note" } ],
    \\  "actors": [ { "at": 0.5, "name": "Bird", "prefab": "prefabs/bird.json", "position": [1, 2, 3] },
    \\              { "at": 1, "name": "Crate", "prefab": "prefabs/crate.json", "keep": true } ] }
;

fn furnish(set: *Set) !void {
    _ = try set.put("Gate", .{ 0, 0, 0 });
    const lamp = try set.put("Lamp", .{ 2, 2, 0 });
    try set.world.setComponent(lamp, components.LightComponent, .{});
    const guard = try set.put("Guard", .{ 4, 0, 0 });
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("assets/guard.glb");
    try set.world.setComponent(guard, components.MeshRenderer, mesh);
    // Standing still until the time line has something for them to do: how
    // long the game had them wait is not the time line's to say.
    try set.world.setComponent(guard, components.Animator, .{ .playing = false });
}

test "a time line tells each thing once, in its order, and says when it starts and ends" {
    var set: Set = undefined;
    try set.init(busy);
    defer set.deinit();
    try furnish(&set);
    try set.steps(1);
    try set.expectTold("timeline_start(0) first(0)");
    try testing.expect(set.find("Bird") == null);
    try set.steps(59);
    try set.expectTold("up:note");
    const bird = set.find("Bird").?;
    try testing.expectEqual(@as(f32, 3), set.world.getComponent(bird, Transform).?.position[2]);
    try set.steps(120);
    try set.expectTold("sound:sounds/gate.wav open(7) down:note last(0) timeline_end(0)");
    try testing.expectEqual(components.timeline_mod.State.done, set.line().state);
    try testing.expectEqual(@as(f64, 3), set.line().time);
    try testing.expectEqual(@as(f32, 3), set.world.getComponent(set.find("Gate").?, Transform).?.position[1]);
    // Who came for the time line is gone, with everything under them; who stays is the scene's.
    try testing.expect(set.find("Bird") == null);
    const crate = set.find("Crate").?;
    try testing.expect(!set.world.hasComponent(crate, Belongs));
    var hats: usize = 0;
    var walk = set.world.entityIterator();
    while (walk.next()) |entity| hats += @intFromBool(std.mem.eql(u8, set.world.getName(entity) orelse "", "Hat"));
    try testing.expectEqual(@as(usize, 1), hats);
    // Done is done.
    try set.steps(30);
    try set.expectTold("");
}

test "the world is the same played, skipped by running, skipped by a jump, and joined at any moment" {
    var played: Set = undefined;
    try played.init(busy);
    defer played.deinit();
    try furnish(&played);
    const moments = [_]usize{ 1, 29, 30, 31, 45, 60, 61, 89, 90, 91, 120, 150, 179, 180 };
    var step: usize = 0;
    for (moments) |moment| {
        try played.steps(moment - step);
        step = moment;
        // The clock put a step before, as a save, a late player or a jump puts it.
        var joined: Set = undefined;
        try joined.init(busy);
        defer joined.deinit();
        try furnish(&joined);
        joined.line().time = @as(f64, @floatFromInt(moment - 1)) / 60;
        try joined.steps(1);
        try played.expectSame(&joined, "joined");
    }

    for ([_]components.timeline_mod.Skip{ .run, .jump }) |how| {
        var skipped: Set = undefined;
        try skipped.init(busy);
        defer skipped.deinit();
        try furnish(&skipped);
        skipped.line().skip = how;
        try skipped.steps(40);
        skipped.told.clearRetainingCapacity();
        skipped.line().skipping = true;
        try skipped.steps(if (how == .run) 140 else 1);
        // What the game is told is told all the same; nothing is heard.
        try skipped.expectTold(if (how == .run) "up:note open(7) down:note last(0) timeline_end(1)" else "open(7) last(0) timeline_end(1)");
        skipped.line().skip = .run;
        try played.expectSame(&skipped, @tagName(how));
    }
}

test "a key that is nothing its field can be leaves what the key before it says, watched and skipped" {
    const text =
        \\{ "length": 2, "keys": [
        \\  { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
        \\  { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [4, 0, 0] },
        \\  { "at": 1.5, "entity": "Gate", "field": "Transform.position", "value": 0.5 },
        \\  { "at": 0, "entity": "Gate", "field": "Transform.rotation", "value": [0, 0, 0] },
        \\  { "at": 1, "entity": "Gate", "field": "Transform.rotation", "value": [0, 90, 0] },
        \\  { "at": 1, "entity": "Gate", "field": "Transform.rotation", "value": "left" },
        \\  { "at": 0, "entity": "Lamp", "field": "Light.kind", "value": "point" },
        \\  { "at": 0.5, "entity": "Lamp", "field": "Light.kind", "value": "spot" },
        \\  { "at": 1, "entity": "Lamp", "field": "Light.kind", "value": "pointy" },
        \\  { "at": 0, "entity": "Lamp", "field": "BoneAttachment.target", "value": "Gate" },
        \\  { "at": 0.5, "entity": "Lamp", "field": "BoneAttachment.target", "value": "Guard" },
        \\  { "at": 1, "entity": "Lamp", "field": "BoneAttachment.target", "value": "Nobody" },
        \\  { "at": 0, "entity": "Lamp", "field": "Light.intensity", "value": "bright" } ] }
    ;
    const ways = [_]?components.timeline_mod.Skip{ null, .run, .jump };
    var sets: [ways.len]Set = undefined;
    var ready: usize = 0;
    defer for (sets[0..ready]) |*set| set.deinit();
    for (&sets, ways) |*set, skip| {
        try set.init(text);
        ready += 1;
        try furnish(set);
        const lamp = set.find("Lamp").?;
        try set.world.setComponent(lamp, components.BoneAttachment, .{});
        try set.steps(1);
        if (skip) |how| {
            set.line().skip = how;
            set.line().skipping = true;
        }
        try set.steps(130);
        try testing.expectEqual(components.timeline_mod.State.done, set.line().state);
        const gate = set.world.getComponent(set.find("Gate").?, Transform).?;
        try testing.expectEqual(@as(f32, 4), gate.position[0]);
        try testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)), gate.rotation[1], 1e-5);
        const light = set.world.getComponent(lamp, components.LightComponent).?;
        try testing.expectEqualStrings("spot", @tagName(light.kind));
        // No key of it says anything it can be: it is left alone.
        try testing.expectEqual((components.LightComponent{}).intensity, light.intensity);
        try testing.expectEqual(set.find("Guard").?, set.world.getComponent(lamp, components.BoneAttachment).?.target);
        set.line().skip = .run;
        try sets[0].expectSame(set, if (skip) |how| @tagName(how) else "watched");
    }
}

test "a film leaves its camera and everybody's settings the same watched, skipped, not seen at all and joined at its end" {
    const film =
        \\{ "length": 2,
        \\  "shots": [ { "at": 0, "position": [0, 2, 8], "look_at": "Gate" }, { "at": 1, "points": [[4, 2, 8], [6, 3, 2]], "look_at": "Guard" },
        \\             { "at": 1.5, "camera": "Player Camera", "blend": 0.3 } ],
        \\  "clips": [ { "at": 0.5, "entity": "Guard", "clip": "Wave" }, { "at": 1, "entity": "Guard", "clip": "Idle", "fade": 0.4 } ],
        \\  "music": [ { "at": 0.2, "music": "music/film.ogg", "volume": 0.5, "fade": 3 }, { "at": 1.5 } ] }
    ;
    const Way = struct { name: []const u8, steps: usize, skip: components.timeline_mod.Skip = .run, state: components.timeline_mod.State = .playing, time: f64 = 0 };
    var watched: Set = undefined;
    try watched.init(film);
    defer watched.deinit();
    for ([_]Way{
        .{ .name = "watched", .steps = 0 },
        .{ .name = "skipped by running", .steps = 20 },
        .{ .name = "skipped by a jump", .steps = 20, .skip = .jump },
        .{ .name = "not seen at all", .steps = 0, .skip = .jump },
        .{ .name = "joined at its end", .steps = 0, .state = .done, .time = 2 },
    }, 0..) |way, index| {
        var other: Set = undefined;
        if (index > 0) try other.init(film);
        defer if (index > 0) other.deinit();
        const set = if (index > 0) &other else &watched;
        try furnish(set);
        const player = try set.put("Player Camera", .{ 0, 3, 9 });
        try set.world.setComponent(player, components.CameraComponent, .{});
        set.line().skip = way.skip;
        set.line().state = way.state;
        set.line().time = way.time;
        try set.steps(way.steps);
        if (index > 0) set.line().skipping = way.state == .playing;
        // No step more: its people play on once it is over.
        var left: usize = 130;
        try set.steps(1);
        while (set.line().state != .done and left > 0) : (left -= 1) try set.steps(1);
        set.line().skip = .run;
        try testing.expectEqual(components.timeline_mod.State.done, set.line().state);
        // The character's own setting is not the film's to change.
        try testing.expectEqual(@as(f32, 0), set.world.getComponent(set.find("Guard").?, components.Animator).?.fade);
        // Where the last picture was, and off.
        try testing.expectEqual(@as(f32, 9), set.world.getComponent(set.film, Transform).?.position[2]);
        try testing.expect(!set.world.getComponent(set.film, components.CameraComponent).?.active);
        // Its music died away as loud as it was.
        const music = set.world.getComponent(set.film, components.Music).?;
        try testing.expect(!music.playing);
        try testing.expectEqual(@as(f32, 0.5), music.volume);
        try testing.expectEqual(@as(f32, 1), music.fade_out);
        try testing.expectEqualStrings("music/film.ogg", music.getTrack());
        if (index > 0) try watched.expectSame(set, way.name);
    }
}

test "a jump tells what it passes in its order: who left before the end was there when they were spoken of" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 3, "actors": [ { "at": 1, "for": 1, "name": "Bird", "prefab": "prefabs/bird.json" } ],
        \\  "events": [ { "at": 1.5, "event": "sings", "entity": "Bird" }, { "at": 2.5, "event": "quiet", "entity": "Bird" } ] }
    );
    defer set.deinit();
    set.match = true;
    try set.steps(1);
    set.line().skipping = true;
    try set.steps(1);
    try set.expectTold("timeline_start(0) sings(0) quiet(0) timeline_end(1)");
    try testing.expect(set.bus.queue.items[0].source != set.film);
    try testing.expectEqual(set.film, set.bus.queue.items[1].source);
}

test "a clock moved while it stands puts the world right, and tells nothing" {
    var set: Set = undefined;
    try set.init(busy);
    defer set.deinit();
    try furnish(&set);
    try set.steps(100);
    set.told.clearRetainingCapacity();
    set.line().state = .paused;
    set.line().seek(0.75);
    try set.steps(3);
    try set.expectTold("down:note");
    const gate = set.world.getComponent(set.find("Gate").?, Transform).?.position[1];
    try testing.expect(gate > 0 and gate < 3);
    try testing.expect(set.find("Bird") != null and set.find("Crate") == null);
    try testing.expectEqual(@as(f64, 0.75), set.line().time);
    // On from there: what lies ahead is told again.
    set.line().state = .playing;
    try set.steps(60);
    try set.expectTold("up:note sound:sounds/gate.wav open(7)");
}

test "the screens that are up are the ones of the clock, whatever put it back" {
    var set: Set = undefined;
    try set.init(busy);
    defer set.deinit();
    try furnish(&set);
    try set.steps(30);
    // A rollback brings the world back, clock and all; the screens are not in it.
    const before = set.line().*;
    try set.steps(50);
    try testing.expect(set.up.contains("note"));
    set.line().* = before;
    try set.steps(1);
    try testing.expect(!set.up.contains("note"));
    // Another file's screens are not this one's.
    try set.steps(40);
    try testing.expect(set.up.contains("note"));
    try set.write(path, "{ \"length\": 3 }");
    try set.steps(1);
    try testing.expect(!set.up.contains("note"));
}

test "a stop takes the camera, the actors and the emitters away, and leaves what moved where it is" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 4, "shots": [ { "at": 0, "position": [0, 2, 8], "look_point": [0, 1, 0] } ],
        \\  "keys": [ { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] }, { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0], "ease": "linear" } ],
        \\  "effects": [ { "at": 1, "entity": "Smoke" } ], "actors": [ { "at": 0, "name": "Bird", "prefab": "prefabs/bird.json" } ] }
    );
    defer set.deinit();
    const gate = try set.put("Gate", .{ 0, 0, 0 });
    const smoke = try set.put("Smoke", .{ 0, 0, 0 });
    try set.world.setComponent(smoke, components.ParticleEmitter, .{});
    try set.steps(1);
    try testing.expect(!set.world.getComponent(smoke, components.ParticleEmitter).?.playing);
    try set.steps(119);
    try testing.expect(set.world.getComponent(smoke, components.ParticleEmitter).?.playing);
    try testing.expect(set.world.getComponent(set.film, components.CameraComponent).?.active);
    try testing.expect(set.find("Bird") != null);
    set.told.clearRetainingCapacity();
    set.line().state = .stopped;
    try set.steps(2);
    try set.expectTold("timeline_stop(0) cut");
    try testing.expect(!set.world.getComponent(set.film, components.CameraComponent).?.active);
    try testing.expect(!set.world.getComponent(smoke, components.ParticleEmitter).?.playing);
    try testing.expect(set.find("Bird") == null);
    try testing.expectApproxEqAbs(@as(f32, 2), set.world.getComponent(gate, Transform).?.position[1], 1e-4);
}

test "a film that is stopped puts out its own effects, with another one beside it and after its file was saved" {
    const fire =
        \\{ "length": 4, "effects": [ { "at": 0, "for": 4, "entity": "Fire" } ] }
    ;
    const beside = "timelines/beside.timeline.json";
    var set: Set = undefined;
    try set.init(fire);
    defer set.deinit();
    const emitter = try set.put("Fire", .{ 0, 0, 0 });
    try set.world.setComponent(emitter, components.ParticleEmitter, .{ .playing = false });
    _ = try set.put("Door", .{ 0, 0, 0 });
    try set.write(beside,
        \\{ "length": 9, "keys": [ { "at": 1, "entity": "Door", "field": "Transform.position", "value": [0, 1, 0] } ] }
    );
    const other = try set.world.createNamedEntity("Beside");
    var second: Timeline = .{ .state = .playing };
    second.setFile(beside);
    try set.world.setComponent(other, Timeline, second);
    try set.steps(5);
    try testing.expect(set.world.getComponent(emitter, components.ParticleEmitter).?.playing);
    // The names looked up last are the other film's.
    set.line().state = .stopped;
    try set.steps(1);
    try testing.expect(!set.world.getComponent(emitter, components.ParticleEmitter).?.playing);

    set.line().state = .playing;
    try set.steps(5);
    try testing.expect(set.world.getComponent(emitter, components.ParticleEmitter).?.playing);
    // And after a save they are those of a reading that is gone.
    try set.write(path, fire);
    set.line().state = .stopped;
    try set.steps(1);
    try testing.expect(!set.world.getComponent(emitter, components.ParticleEmitter).?.playing);
}

test "an effect file's component is on for its row and goes off with it, and one started alone plays to its own end" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 6, "effects": [ { "at": 1, "for": 1, "entity": "Fire" }, { "at": 1, "entity": "Flash" },
        \\  { "at": 1, "for": 0, "burst": 1, "entity": "Blast" } ] }
    );
    defer set.deinit();
    const fire = try set.put("Fire", .{ 0, 0, 0 });
    const flash = try set.put("Flash", .{ 0, 0, 0 });
    const blast = try set.put("Blast", .{ 0, 0, 0 });
    for ([_]u32{ fire, flash, blast }) |entity| try set.world.setComponent(entity, components.Effect, .{});
    const plays = struct {
        fn plays(world: *World, entity: u32) bool {
            return world.getComponent(entity, components.Effect).?.playing;
        }
    }.plays;
    // Off until their moment, on at it.
    try set.steps(30);
    for ([_]u32{ fire, flash, blast }) |entity| try testing.expect(!plays(&set.world, entity));
    try set.steps(40);
    for ([_]u32{ fire, flash, blast }) |entity| try testing.expect(plays(&set.world, entity));
    try testing.expectEqual(@as(f32, 0), set.world.getComponent(flash, components.Effect).?.age);
    // One that is over turns itself off (`effects/placed.zig`), and stays off.
    set.world.getComponentMut(flash, components.Effect).?.playing = false;
    try set.steps(40);
    try testing.expect(plays(&set.world, fire) and !plays(&set.world, flash));
    try set.steps(20);
    try testing.expect(!plays(&set.world, fire));
    // A film that ends takes away what it holds, and leaves what plays by itself.
    set.world.getComponentMut(flash, components.Effect).?.restart();
    set.line().state = .stopped;
    try set.steps(2);
    try testing.expect(!plays(&set.world, flash) and plays(&set.world, blast));
}

test "who jumps into a film finds an explosion as old as it would be" {
    var set: Set = undefined;
    try set.init("{ \"length\": 6, \"effects\": [ { \"at\": 1, \"entity\": \"Blast\" } ] }");
    defer set.deinit();
    const blast = try set.put("Blast", .{ 0, 0, 0 });
    try set.world.setComponent(blast, components.Effect, .{ .playing = false });
    set.line().time = 2.5;
    try set.steps(2);
    const now = set.world.getComponent(blast, components.Effect).?;
    try testing.expect(now.playing);
    try testing.expectApproxEqAbs(@as(f32, 1.5), now.age, 0.05);
}

test "a loop goes round, a time line set to play again starts again, and one can run backwards" {
    var set: Set = undefined;
    try set.init("{ \"length\": 0.5, \"events\": [ { \"at\": 0, \"event\": \"tick\" }, { \"at\": 0.25, \"event\": \"tock\" } ] }");
    defer set.deinit();
    set.line().loop = true;
    try set.steps(70);
    try set.expectTold("timeline_start(0) tick(0) tock(0) tick(0) tock(0) tick(0)");
    set.line().loop = false;
    try set.steps(30);
    try set.expectTold("tock(0) timeline_end(0)");
    set.line().state = .playing;
    try set.steps(30);
    try set.expectTold("timeline_start(0) tick(0) tock(0) timeline_end(0)");
    set.line().speed = -2;
    set.line().restart(0.5);
    try set.steps(15);
    try set.expectTold("timeline_start(0) tock(0) tick(0) timeline_end(0)");
    try testing.expectEqual(@as(f64, 0), set.line().time);
}

test "a loop of no length plays once" {
    var set: Set = undefined;
    try set.init("{ \"length\": 0, \"events\": [ { \"at\": 0, \"event\": \"tick\" } ] }");
    defer set.deinit();
    set.line().loop = true;
    try set.steps(30);
    try set.expectTold("timeline_start(0) tick(0) timeline_end(0)");
    try testing.expectEqual(components.timeline_mod.State.done, set.line().state);
}

test "one that a scene has running backwards begins at its end" {
    var set: Set = undefined;
    try set.init("{ \"length\": 0.5, \"events\": [ { \"at\": 0.25, \"event\": \"tock\" } ] }");
    defer set.deinit();
    set.line().speed = -1;
    try set.steps(1);
    try set.expectTold("timeline_start(0)");
    try testing.expectApproxEqAbs(@as(f64, 0.5 - 1.0 / 60.0), set.line().time, 1e-3);
    try set.steps(40);
    try set.expectTold("tock(0) timeline_end(0)");
}

test "of two films the one that began last is seen, and then the first again" {
    var set: Set = undefined;
    try set.init("{ \"length\": 3, \"shots\": [ { \"at\": 0, \"position\": [0, 2, 8], \"look_point\": [0, 1, 0] } ] }");
    defer set.deinit();
    const eye = try set.put("Eye", .{ 0, 5, 10 });
    try set.world.setComponent(eye, components.CameraComponent, .{});
    const second = "timelines/second.timeline.json";
    try set.write(second, "{ \"length\": 1, \"shots\": [ { \"at\": 0, \"position\": [4, 2, 8], \"look_point\": [0, 1, 0] } ] }");
    const other = try set.world.createNamedEntity("Second");
    var starts: Timeline = .{};
    starts.setFile(second);
    try set.world.setComponent(other, Timeline, starts);
    try set.steps(60);
    try testing.expectEqual(set.film, components.camera_mod.activeEntity(&set.world).?);
    set.world.getComponentMut(other, Timeline).?.state = .playing;
    try set.steps(30);
    try testing.expectEqual(other, components.camera_mod.activeEntity(&set.world).?);
    try set.steps(40);
    try testing.expectEqual(set.film, components.camera_mod.activeEntity(&set.world).?);
    try set.steps(60);
    try testing.expectEqual(eye, components.camera_mod.activeEntity(&set.world).?);

    // Both from the start of the game: the lowest id's. One that is further on when they
    // come together (a save, a match that was on) began before the other.
    for ([_]f64{ 0, 0.5 }) |head| {
        for ([_]u32{ set.film, other }) |entity| set.world.getComponentMut(entity, Timeline).?.* = blk: {
            var fresh: Timeline = .{ .state = .playing };
            fresh.setFile(if (entity == other) second else path);
            if (entity == set.film) fresh.time = head;
            break :blk fresh;
        };
        try set.steps(2);
        try testing.expectEqual(if (head == 0) set.film else other, components.camera_mod.activeEntity(&set.world).?);
        for ([_]u32{ set.film, other }) |entity| set.world.getComponentMut(entity, Timeline).?.state = .stopped;
        try set.steps(1);
    }
    // One of a higher priority is over any other.
    set.line().priority = 1001;
    set.line().restart(3);
    try set.steps(5);
    set.world.getComponentMut(other, Timeline).?.restart(1);
    try set.steps(5);
    try testing.expectEqual(set.film, components.camera_mod.activeEntity(&set.world).?);
}

test "a shake somebody asks for is on the picture of a film as on any other" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 6, "shots": [ { "at": 0, "position": [0, 2, 8], "look_point": [0, 1, 0] },
        \\  { "at": 1, "position": [5, 2, 0], "look_point": [0, 1, 0] } ] }
    );
    defer set.deinit();
    try set.steps(30);
    set.world.getComponentMut(set.film, components.CameraComponent).?.triggerShake(1, 1);
    var shaken: usize = 0;
    for (0..90) |_| {
        const camera = set.world.getComponentMut(set.film, components.CameraComponent).?;
        camera.tickShake(dt);
        const offset = camera.shakeOffset();
        shaken += @intFromBool(offset[0] != 0 or offset[1] != 0);
        try set.steps(1);
    }
    // For its second, over the cut in the middle of it.
    try testing.expect(shaken > 50 and shaken <= 61);
}

test "the picture is the shot's while it is on, cuts are said, and the player gets it back without a jump" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 6, "shots": [
        \\  { "at": 0, "position": [0, 2, 8], "look_point": [0, 1, 0], "fov": 30 },
        \\  { "at": 1, "position": [5, 2, 0], "look_at": "Guard" },
        \\  { "at": 2, "position": [6, 3, 1], "look_at": "Guard", "blend": 1 },
        \\  { "at": 4, "camera": "game", "blend": 1 } ] }
    );
    defer set.deinit();
    _ = try set.put("Guard", .{ 0, 0, 0 });
    const eye = try set.put("Eye", .{ 0, 5, 10 });
    try set.world.setComponent(eye, components.CameraComponent, .{ .fov = 50, .far = 321 });
    try set.steps(1);
    try set.expectTold("timeline_start(0) cut");
    const camera = set.world.getComponent(set.film, components.CameraComponent).?.*;
    try testing.expectEqual(@as(f32, 30), camera.fov);
    try testing.expectEqual(@as(f32, 321), camera.far);
    try testing.expectEqual(@as(i32, 1000), camera.priority);
    try testing.expectEqual(set.film, components.camera_mod.activeEntity(&set.world).?);
    try set.steps(59);
    try set.expectTold("cut");
    try set.steps(180);
    try set.expectTold("");
    // Under the glide back the player's camera moves, and the picture lands on it.
    for (0..59) |index| {
        set.world.getComponentMut(eye, Transform).?.position[0] = @floatFromInt(index);
        try set.steps(1);
    }
    const last = set.world.getComponent(set.film, Transform).?.position;
    try testing.expectApproxEqAbs(@as(f32, 58), last[0], 0.05);
    try set.steps(2);
    try set.expectTold("");
    try testing.expectEqual(eye, components.camera_mod.activeEntity(&set.world).?);
    try testing.expect(set.line().state == .playing);
}

test "in a flat game the picture stays flat and upright, shows what the shot is about, and is given back" {
    var set: Set = undefined;
    try set.init(
        \\{ "length": 4, "shots": [
        \\  { "at": 0, "frame": ["Guard"], "size": "full" },
        \\  { "at": 1, "position": [3, 2, 0], "zoom": 2 },
        \\  { "at": 2, "camera": "game", "blend": 1 } ] }
    );
    defer set.deinit();
    const guard = try set.put("Guard", .{ 8, 1, 0 });
    try set.world.setComponent(guard, components.Sprite, .{ .size = .{ 1, 2, 0, 0 } });
    const eye = try set.put("Eye", .{ 0, 3, 10 });
    try set.world.setComponent(eye, components.CameraComponent, .{ .mode = .orthographic, .ortho_size = 5 });
    try set.steps(1);
    const camera = set.world.getComponent(set.film, components.CameraComponent).?;
    const place = set.world.getComponent(set.film, Transform).?;
    try testing.expectEqual(.orthographic, camera.mode);
    // Head to feet with some room, from as far as the player's own camera is.
    try testing.expect(camera.ortho_size > 1 and camera.ortho_size < 2.5);
    try testing.expectApproxEqAbs(@as(f32, 8), place.position[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 10), place.position[2], 1e-3);
    try testing.expectEqual(math.qidentity, place.rotation);

    try set.steps(60);
    const near = set.world.getComponent(set.film, Transform).?.position;
    try testing.expectEqual([3]f32{ 3, 2, 10 }, .{ near[0], near[1], near[2] });
    try testing.expectEqual(@as(f32, 2.5), set.world.getComponent(set.film, components.CameraComponent).?.ortho_size);

    // Back over a second, to where the player's camera is by then.
    set.world.getComponentMut(eye, Transform).?.position[0] = 6;
    try set.steps(118);
    const back = set.world.getComponent(set.film, Transform).?.position;
    try testing.expectApproxEqAbs(@as(f32, 6), back[0], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 5), set.world.getComponent(set.film, components.CameraComponent).?.ortho_size, 0.02);
    try set.steps(2);
    try testing.expectEqual(eye, components.camera_mod.activeEntity(&set.world).?);
}

test "a guest goes by the host's clock: it sees and hears all, and tells the game nothing" {
    var set: Set = undefined;
    try set.init(busy);
    defer set.deinit();
    try furnish(&set);
    try set.world.setComponent(set.film, components.Replicated, .{});
    set.guest = true;
    // The host's clock, as it comes over the network.
    for (1..101) |step| {
        set.line().time = @as(f64, @floatFromInt(step)) / 60;
        try set.steps(1);
    }
    try set.expectTold("up:note sound:sounds/gate.wav");
    try testing.expectApproxEqAbs(@as(f32, 3), set.world.getComponent(set.find("Gate").?, Transform).?.position[1], 1e-4);
    set.line().time = 3;
    set.line().state = .done;
    try set.steps(1);
    try testing.expect(set.find("Bird") == null and set.find("Crate") != null);

    // One who comes when it is over finds the world it left.
    var late: Set = undefined;
    try late.init(busy);
    defer late.deinit();
    try furnish(&late);
    try late.world.setComponent(late.film, components.Replicated, .{});
    late.guest = true;
    late.line().state = .done;
    late.line().time = 3;
    try late.steps(1);
    try late.expectTold("");
    try testing.expectEqual(@as(f32, 3), late.world.getComponent(late.find("Gate").?, Transform).?.position[1]);
    try testing.expect(late.find("Bird") == null and late.find("Crate") != null);
}

test "a world moved back near zero in the middle of a film has the camera, the keys and the actors where the file says" {
    const text =
        \\{ "length": 3,
        \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_point": [0, 1, 0] },
        \\             { "at": 1, "points": [[0, 2, 9], [4, 2, 9], [8, 3, 6]], "look_at": "Gate" },
        \\             { "at": 2, "on": "Gate", "position": [0, 1, 2], "blend": 0.5 } ],
        \\  "keys": [ { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
        \\            { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] },
        \\            { "at": 0, "entity": "Handle", "field": "Transform.position", "value": [1, 0, 0] },
        \\            { "at": 3, "entity": "Handle", "field": "Transform.position", "value": [1, 0, 2] } ],
        \\  "actors": [ { "at": 1.5, "name": "Bird", "prefab": "prefabs/bird.json", "position": [1, 2, 3] } ] }
    ;
    var sets: [2]Set = undefined;
    var made: usize = 0;
    defer for (sets[0..made]) |*set| set.deinit();
    for (&sets) |*set| {
        try set.init(text);
        made += 1;
        const gate = try set.put("Gate", .{ 0, 0, 0 });
        try set.world.setParent(try set.put("Handle", .{ 1, 0, 0 }), gate);
        const walker = try set.put("Walker", .{ 0, 0, 0 });
        const origin = try set.world.createNamedEntity("Origin");
        try set.world.setComponent(origin, components.FloatingOrigin, .{ .focus = walker });
    }
    const still = &sets[0];
    const moved = &sets[1];
    var looked: usize = 0;
    for (0..180) |index| {
        // Whoever the world is kept around walks off, twice.
        if (index == 30 or index == 130) moved.world.getComponentMut(moved.find("Walker").?, Transform).?.position[0] += 1500;
        _ = floating_origin.recentre(&moved.world);
        try still.steps(1);
        try moved.steps(1);
        const state = floating_origin.stateOf(&moved.world).?;
        for ([_][]const u8{ "Film", "Gate", "Handle", "Bird" }) |name| {
            const there = still.find(name) orelse continue;
            const wanted: [4]f32 = still.world.getComponent(there, Transform).?.position;
            const place: [4]f32 = moved.world.getComponent(moved.find(name).?, Transform).?.position;
            // Who hangs on another goes with them.
            const hangs = still.world.getParent(there) != null;
            const found = floating_origin.worldOf(if (hangs) .{ 0, 0, 0 } else state.origin, state.cell, place[0..3].*);
            errdefer std.debug.print("step {d}: {s} is at {any}, not at {any}\n", .{ index, name, found, wanted });
            for (wanted[0..3], found) |want, have| try testing.expectApproxEqAbs(@as(f64, want), have, 1e-3);
            looked += 1;
        }
    }
    try testing.expectEqual(@as(u32, 2), floating_origin.stateOf(&moved.world).?.shifts);
    // The three all the time, and the bird from its moment to the film's end.
    try testing.expect(looked > 3 * 180 + 80);
}

/// The sounds among what was told, in their order.
fn soundsIn(told: []const u8, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var words = std.mem.tokenizeScalar(u8, told, ' ');
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "sound:")) writer.print("{s} ", .{word["sound:".len..]}) catch break;
    }
    return writer.buffered();
}

test "a guest hears a film from its first moment on, and every round of a loop, though half the host's steps never come" {
    const bells =
        \\{ "length": 2, "sounds": [ { "at": 0, "sound": "bell" }, { "at": 1, "sound": "knock" }, { "at": 1.7, "sound": "tick" }, { "at": 2, "sound": "gong" } ] }
    ;
    for ([_]f32{ 1, -1, 3, -3 }) |speed| {
        var host: Set = undefined;
        try host.init(bells);
        defer host.deinit();
        var guest: Set = undefined;
        try guest.init(bells);
        defer guest.deinit();
        guest.guest = true;
        try guest.world.setComponent(guest.film, components.Replicated, .{});
        for ([_]*Set{ &host, &guest }) |set| {
            set.line().loop = true;
            set.line().speed = speed;
        }
        host.line().restart(2);
        for (0..330) |step| {
            try host.steps(1);
            // Three rounds and a half, or ten.
            if (step % 2 == 0) continue;
            guest.line().time = host.line().time;
            try guest.steps(1);
        }
        var buffers: [2][1024]u8 = undefined;
        const heard = soundsIn(host.told.items, &buffers[0]);
        try testing.expect(std.mem.count(u8, heard, "knock") >= 3);
        try testing.expectEqualStrings(heard, soundsIn(guest.told.items, &buffers[1]));
    }
}

test "a guest whose film ran a little ahead waits for the host's, and stands where that stands" {
    var set: Set = undefined;
    try set.init("{ \"length\": 9, \"sounds\": [ { \"at\": 0.2, \"sound\": \"bell\" }, { \"at\": 4.1, \"sound\": \"knock\" } ] }");
    defer set.deinit();
    set.guest = true;
    try set.world.setComponent(set.film, components.Replicated, .{});
    const at = struct {
        fn at(in: *Set, time: f64) !f64 {
            in.line().time = time;
            try in.steps(1);
            try testing.expectEqual(in.line().time, in.line().seen_time);
            return in.line().time;
        }
    }.at;
    // Come in the middle, it hears nothing of what was before.
    try testing.expectEqual(@as(f64, 4), try at(&set, 4));
    try set.expectTold("");
    try testing.expectEqual(@as(f64, 4.15), try at(&set, 4.15));
    try set.expectTold("sound:knock");
    // The host is not so far yet: nothing is told twice, and the picture stays.
    try testing.expectEqual(@as(f64, 4.15), try at(&set, 4.05));
    try testing.expectEqual(@as(f64, 4.2), try at(&set, 4.2));
    try set.expectTold("");
    // It stands there, waiting or paused: so does the guest.
    set.line().waiting = true;
    try testing.expectEqual(@as(f64, 4.12), try at(&set, 4.12));
    set.line().waiting = false;
    set.line().state = .paused;
    try testing.expectEqual(@as(f64, 4), try at(&set, 4));
    set.line().state = .playing;
    try set.expectTold("");
    // Put somewhere else, it is there; and played again, it is heard again.
    try testing.expectEqual(@as(f64, 7), try at(&set, 7));
    try testing.expectEqual(@as(f64, 2), try at(&set, 2));
    try set.expectTold("");
    try testing.expectEqual(@as(f64, 0.25), try at(&set, 0.25));
    try set.expectTold("sound:bell");
    // Taken off, it says nothing to this machine's scripts.
    set.line().state = .stopped;
    try set.steps(1);
    try set.expectTold("");
}

test "actors go when their time line does, and a file that changes puts the world right" {
    var set: Set = undefined;
    try set.init(busy);
    defer set.deinit();
    try furnish(&set);
    try set.steps(60);
    try testing.expect(set.find("Bird") != null);
    try set.write(path, "{ \"length\": 3, \"actors\": [ { \"at\": 0, \"name\": \"Cat\", \"prefab\": \"prefabs/cat.json\" } ] }");
    try set.steps(1);
    try testing.expect(set.find("Bird") == null and set.find("Cat") != null);
    set.world.destroyEntity(set.film);
    try set.steps(1);
    try testing.expect(set.find("Cat") == null);
}

test "the game's music goes quiet under a time line's, and comes back" {
    var set: Set = undefined;
    try set.init("{ \"length\": 4, \"music\": [ { \"at\": 1, \"for\": 2, \"music\": \"music/film.ogg\", \"volume\": 0.5, \"fade\": 0.25 } ] }");
    defer set.deinit();
    const player = try set.put("Radio", .{ 0, 0, 0 });
    var radio: components.Music = .{ .fade_in = 0 };
    radio.setTrack("music/game.ogg");
    try set.world.setComponent(player, components.Music, radio);
    const heard = struct {
        fn at(in: *Set, entity: u32, count: usize) !f32 {
            for (0..count) |_| {
                try in.steps(1);
                for ([_]u32{ entity, in.film }) |each| {
                    if (in.world.getComponentMut(each, components.Music)) |music| components.music_mod.step(music, dt);
                }
            }
            return in.world.getComponent(entity, components.Music).?.activeVolume();
        }
    }.at;
    try testing.expectEqual(@as(f32, 1), try heard(&set, player, 30));
    try testing.expectEqual(@as(f32, 0), try heard(&set, player, 100));
    const own = set.world.getComponent(set.film, components.Music).?;
    try testing.expectEqualStrings("music/film.ogg", own.getActive());
    try testing.expectEqual(@as(f32, 0.5), own.activeVolume());
    try testing.expectEqual(@as(f32, 1), try heard(&set, player, 120));
    try testing.expect(!set.world.getComponent(set.film, components.Music).?.playing);
}

test "a file that is not there, an empty one and names nobody has do nothing" {
    var set: Set = undefined;
    try set.init("{ \"length\": 1, \"clips\": [ { \"at\": 0, \"entity\": \"Nobody\", \"clip\": \"Wave\" } ], \"keys\": [ { \"at\": 0, \"entity\": \"Nobody\", \"field\": \"Transform.position\", \"value\": [1, 1, 1] }, { \"at\": 0, \"entity\": \"Film\", \"field\": \"Light.intensity\", \"value\": 1 } ] }");
    defer set.deinit();
    try set.write("timelines/empty.timeline.json", "{}");
    try set.steps(70);
    try set.expectTold("timeline_start(0) timeline_end(0)");
    set.line().setFile("timelines/empty.timeline.json");
    set.line().state = .playing;
    try set.steps(5);
    try testing.expectEqual(components.timeline_mod.State.done, set.line().state);
    set.told.clearRetainingCapacity();
    set.line().setFile("timelines/none.timeline.json");
    set.line().state = .playing;
    set.line().time = 0;
    try set.steps(5);
    try set.expectTold("");
}

test "all time lines together bring so many, and nobody comes past that" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{ \"length\": 5, \"actors\": [");
    for (0..250) |index| try text.print(testing.allocator, "{s} {{ \"name\": \"A{d}\", \"prefab\": \"prefabs/extra.json\", \"for\": 1 }}", .{ if (index == 0) "" else ",", index });
    try text.appendSlice(testing.allocator, " ] }");
    var set: Set = undefined;
    try set.init(text.items);
    defer set.deinit();
    for (0..4) |_| {
        const entity = try set.world.createNamedEntity("Another");
        var line: Timeline = .{ .state = .playing };
        line.setFile(path);
        try set.world.setComponent(entity, Timeline, line);
    }
    try set.steps(2);
    try testing.expectEqual(runner_mod.max_brought_by_all, set.world.entitiesWith(Belongs).len);
    try testing.expectEqual(@as(usize, 1), set.runner.warned.count());
    // A second later they are gone, and nobody is left behind.
    try set.steps(60);
    try testing.expectEqual(@as(usize, 0), set.world.entitiesWith(Belongs).len);
}
