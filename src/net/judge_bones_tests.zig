//! A character that can fall, met as a player saw it (docs/NETWORKING.md →
//! "Fair hits"): by its bones in the pose it had on their screen, by its parts
//! where it lay there, and by nothing where only its capsule would have stood.
const std = @import("std");
const components = @import("../components/mod.zig");
const lag_comp = @import("lag_comp.zig");
const math = @import("../math/vec.zig");
const no_part = @import("../physics/types.zig").no_part;
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const Body = @import("../physics/body_cache.zig").Entry;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Judge = @import("judge.zig").Judge;
const ScriptRuntime = @import("../scripting/runtime.zig").ScriptRuntime;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The player whose blows are judged, and one they are aimed at.
const shooter: u8 = 1;
const runner: u8 = 2;
/// How far back the shooter sees the others, ticks.
const back: usize = 15;
/// Where whoever is aimed at has gone since.
const aside = math.vec3(3, 0, 0);

/// One character on a floor, written down tick by tick as a host does.
const Range = struct {
    stage: *ragdoll_fixture.Stage,
    history: lag_comp.History,
    tick: u64 = 0,

    fn begin(slot: u8, fair: bool) !Range {
        var range = Range{ .stage = try .init(.climber), .history = .init(allocator) };
        errdefer range.end();
        if (fair) range.history.fair = .{ .snapshot_interval = 2 };
        range.history.setLags(&.{@intCast(back * 4)});
        const world = &range.stage.world;
        if (slot != 0) try world.setComponent(range.stage.hero, components.PlayerSlot, .{ .slot = slot });
        try world.setComponent(range.stage.hero, components.Replicated, .{});
        try world.setComponent(range.stage.hero, components.Health, .{});
        return range;
    }

    fn end(self: *Range) void {
        self.history.deinit();
        self.stage.deinit();
    }

    fn run(self: *Range, count: usize) !void {
        for (0..count) |_| {
            self.stage.tick();
            try self.history.record(&self.stage.world, &self.stage.library, self.tick);
            self.tick += 1;
        }
    }

    /// Put it elsewhere, so short a while ago that the shooter does not see it.
    fn goAside(self: *Range) !void {
        self.stage.world.getComponentMut(self.stage.hero, components.Transform).?.position += aside;
        try self.run(back / 3);
    }

    fn lieDown(self: *Range) !void {
        self.stage.ragdoll().fall();
        try self.run(240);
        try expect(self.stage.ragdoll().settled);
    }

    fn judge(self: *Range) !Judge {
        self.stage.simulation.useModels(&self.stage.library);
        self.stage.simulation.sync(&self.stage.world);
        return (try Judge.open(&self.history, &self.stage.world, self.stage.simulation, shooter)).?;
    }

    fn body(self: *Range) *const Body {
        return self.stage.library.body(self.stage.who.file(), "").?;
    }
};

fn isIn(list: []const Entity, entity: Entity) bool {
    return std.mem.indexOfScalar(Entity, list, entity) != null;
}

test "a shot meets the bone its player had in their sights, of a player and of an enemy" {
    for ([_]u8{ runner, 0 }) |slot| {
        var range = try Range.begin(slot, true);
        defer range.end();
        const hero = range.stage.hero;
        try range.run(30);
        const brow = try range.stage.boneAt("Head") + math.vec3(0, 0.08, 0);
        try range.goAside();
        var asked = try range.judge();
        const ahead = math.vec3(0, 0, -1);
        const away = math.vec3(0, 0, 4);
        for ([_]f32{ 0, 0.05 }) |radius| {
            const hit = asked.cast(brow + away, ahead, 10, radius, .{}) orelse return error.Missed;
            try expectEqual(hero, hit.entity);
            try expectEqual(range.stage.model, hit.owner);
            try expectEqual(range.body().crown, hit.part);
            // Not there any more, and not seen there yet.
            try expect(asked.cast(brow + aside + away, ahead, 10, radius, .{}) == null);
        }
        // Between its legs, and past its ear: the capsule was there, no bone was.
        try expect(asked.cast(math.vec3(0, 0.35, 4), ahead, 10, 0, .{}) == null);
        try expect(asked.cast(brow + math.vec3(0.2, 0, 4), ahead, 10, 0, .{}) == null);
        var hits: [8]@import("../physics/types.zig").RaycastHit = undefined;
        try expectEqual(@as(usize, 1), asked.castAll(brow + away, ahead, 10, .{}, &hits));
        try expectEqual(range.body().crown, hits[0].part);
        // Who is somewhere is asked of its capsule, as it is in the present.
        var out: [8]Entity = undefined;
        const beside = math.vec3(0, 0.9, 0.38);
        try expect(isIn(out[0..asked.sphere(beside, 0.1, .{}, &out)], hero));
        try expect(isIn(out[0..asked.box(beside, math.vec3(0.1, 0.1, 0.1), math.qidentity, .{}, &out)], hero));
        // What a question leaves out it leaves out here too.
        try expect(asked.cast(brow + away, ahead, 10, 0, .{ .ignore = &.{hero} }) == null);
        try expect(asked.cast(brow + away, ahead, 10, 0, .{ .include_characters = false }) == null);
    }
}

test "one that lay is met by its parts, whichever way a game asks, and not by a capsule that stands" {
    for ([_]u8{ runner, 0 }) |slot| {
        var range = try Range.begin(slot, true);
        defer range.end();
        const hero = range.stage.hero;
        try range.run(5);
        try range.lieDown();
        const pelvis = try range.stage.boneAt("Hips");
        // The end of the limb that lies farthest from it.
        var tip = pelvis;
        for ([_][]const u8{ "Head", "LeftHand", "RightHand", "LeftFoot", "RightFoot" }) |bone| {
            const at = try range.stage.boneAt(bone);
            if (math.length3(at - pelvis)[0] > math.length3(tip - pelvis)[0]) tip = at;
        }
        const thick = range.body().plan.parts[0].farthest() * range.stage.modelScale();
        std.debug.print("\n[lies] a limb ends {d:.2} m from the pelvis, which is {d:.2} m thick\n", .{ math.length3(tip - pelvis)[0], thick });
        try range.goAside();
        const small = math.vec3(0.1, 0.1, 0.1);
        const down = math.vec3(0, -1, 0);
        const over = pelvis + math.vec3(0, 1.2, 0);
        var asked = try range.judge();
        var out: [8]Entity = undefined;
        for ([_]f32{ 0, 0.05 }) |radius| {
            const hit = asked.cast(tip + math.vec3(0, 3, 0), down, 10, radius, .{}) orelse return error.Missed;
            try expectEqual(hero, hit.entity);
            try expect(hit.part != no_part);
            // A shot over the one who lies goes on.
            try expect(asked.cast(over + math.vec3(0, 0, 4), math.vec3(0, 0, -1), 10, radius, .{}) == null);
        }
        try expect(isIn(out[0..asked.sphere(tip, 0.1, .{}, &out)], hero));
        try expect(isIn(out[0..asked.box(tip, small, math.qidentity, .{}, &out)], hero));
        try expect(!isIn(out[0..asked.sphere(over, 0.1, .{}, &out)], hero));
        try expect(!isIn(out[0..asked.box(over, small, math.qidentity, .{}, &out)], hero));
        try expect(!isIn(out[0..asked.sphere(tip + aside, 0.1, .{}, &out)], hero));
        // One that lies is no `character`, then as now.
        try expect(isIn(out[0..asked.sphere(tip, 0.1, .{ .include_characters = false }, &out)], hero));
        // Whoever hides is looked for where they lie.
        const pose = lag_comp.poseIn(asked.seen, hero) orelse return error.NoPose;
        const middle: math.Vec = .{ pose.centre[0], pose.centre[1], pose.centre[2], 0 };
        try expect(math.length3(middle - pelvis)[0] < 0.05);
    }
}

test "one with no capsule is met by its bones as well" {
    const stage = try ragdoll_fixture.Stage.initBare(.fox);
    defer stage.deinit();
    try stage.world.setComponent(stage.hero, components.Replicated, .{});
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    history.fair = .{ .snapshot_interval = 2 };
    history.setLags(&.{@intCast(back * 4)});
    var tick: u64 = 0;
    while (tick < 40) : (tick += 1) {
        if (tick == 35) stage.world.getComponentMut(stage.hero, components.Transform).?.position += aside;
        stage.tick();
        try history.record(&stage.world, &stage.library, tick);
    }
    stage.simulation.sync(&stage.world);
    var asked = (try Judge.open(&history, &stage.world, stage.simulation, shooter)).?;
    const middle = history.figuresAt(20).?.older[0].middle;
    const hit = asked.cast(middle + math.vec3(0, 3, 0), math.vec3(0, -1, 0), 10, 0, .{}) orelse return error.Missed;
    try expectEqual(stage.hero, hit.entity);
    try expect(hit.part != no_part);
    try expect(asked.cast(middle + aside + math.vec3(0, 3, 0), math.vec3(0, -1, 0), 2.9, 0, .{}) == null);
}

test "nobody's bones are a wall" {
    var range = try Range.begin(0, true);
    defer range.end();
    try range.run(5);
    const brow = try range.stage.boneAt("Head") + math.vec3(0, 0.08, 4);
    const ahead = math.vec3(0, 0, -1);
    const simulation = range.stage.simulation;
    var hits: [4]@import("../physics/types.zig").RaycastHit = undefined;
    try expect(simulation.raycastFiltered(brow, ahead, 10, .{}) != null);
    try expect(simulation.raycastFiltered(brow, ahead, 10, .{ .walls_only = true }) == null);
    try expect(simulation.sphereCast(brow, 0.05, ahead, 10, .{ .walls_only = true }) == null);
    try expectEqual(@as(usize, 0), simulation.raycastAll(brow, ahead, 10, .{ .walls_only = true }, &hits));
}

/// Asks who is at three places, as the shooter saw it, and says so by where it
/// goes: 1 for somebody.
const asks =
    \\function on_start(self)
    \\  local function met(x, y, z)
    \\    return #zigame.physics.overlap_sphere({{ x = x, y = y, z = z }}, 0.1, {{ as_seen_by = 1 }})
    \\  end
    \\  self:set("Transform", {{ position = {{ x = met({d}, {d}, {d}), y = met({d}, {d}, {d}), z = met({d}, {d}, {d}) }} }})
    \\end
;

test "without fair hits a sphere finds who lay where that player saw them, and with no delay where they lie" {
    for ([_]bool{ true, false }) |delayed| {
        var range = try Range.begin(runner, false);
        defer range.end();
        const stage = range.stage;
        try range.run(5);
        try range.lieDown();
        const foot = try stage.boneAt("LeftFoot");
        const over = try stage.boneAt("Hips") + math.vec3(0, 1.2, 0);
        try range.goAside();
        const here = if (delayed) foot else foot + aside;
        const elsewhere = if (delayed) foot + aside else foot;
        const empty = if (delayed) over else over + aside;

        var registry = ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        try stage.tmp.dir.createDirPath(std.testing.io, "scripts");
        var source: [1024]u8 = undefined;
        try stage.write("scripts/asks.lua", try std.fmt.bufPrint(&source, asks, .{
            here[0], here[1], here[2], elsewhere[0], elsewhere[1], elsewhere[2], empty[0], empty[1], empty[2],
        }));
        const runtime = try ScriptRuntime.init(allocator, &stage.world, &registry, stage.root(), .{ .log_failures = false });
        defer runtime.deinit();
        runtime.physics = stage.simulation;
        runtime.animation_library = &stage.library;
        if (delayed) runtime.lag_comp = &range.history;
        const judge = try stage.world.createNamedEntity("Judge");
        try stage.world.setComponent(judge, components.Transform, .{});
        var script = components.ScriptComponent{};
        script.setPath("scripts/asks.lua");
        try stage.world.setComponent(judge, components.ScriptComponent, script);
        stage.simulation.sync(&stage.world);
        runtime.update(0);
        for (runtime.failures.items) |failure| std.debug.print("{s}\n", .{failure.message});
        try expectEqual(@as(usize, 0), runtime.failures.items.len);
        const answer = stage.world.getComponent(judge, components.Transform).?.position;
        // The floor is one of what is met beside a foot.
        try expectEqual([3]f32{ 2, 1, 0 }, .{ answer[0], answer[1], answer[2] });
    }
}
