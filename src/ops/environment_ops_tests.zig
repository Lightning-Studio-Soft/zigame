//! `get_environment` / `set_environment` through the ops vtable — the one
//! call every door makes (the CLI, the MCP tools, the drawer's preset
//! buttons). docs/PROJECT_FORMAT.md → "Environment".
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const presets = @import("../environment/presets.zig");
const lightning = @import("../environment/lightning.zig");
const clouds = @import("../environment/clouds.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// `get_environment`, parsed.
    fn read(self: *Fixture) !std.json.Parsed(std.json.Value) {
        const json = try self.ops().getEnvironment(allocator);
        defer allocator.free(json);
        return std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    }

    fn environment(self: *Fixture) ?*const components.Environment {
        return components.environment_mod.active(&self.session.world);
    }
};

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => std.math.nan(f64),
    };
}

test "get_environment on a scene without one: null, and the sun it would turn" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    var answer = try fixture.read();
    defer answer.deinit();
    const object = answer.value.object;
    try expect(object.get("entity").? == .null);
    try expect(object.get("environment").? == .null);
    try expectEqual(@as(i64, 0), object.get("count").?.integer);
    try expect(object.get("sun").? == .object);
    try expectEqual(@as(usize, 3), object.get("presets").?.array.items.len);
}

test "a preset makes the Environment, turns the existing sun and reads back in get_environment" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const sun = presets.firstDirectional(&fixture.session.world).?;
    try fixture.ops().setEnvironment("{\"preset\":\"sunset\"}");
    // One Environment, and the template's own Sun was turned, not a new one made.
    try expectEqual(@as(usize, 1), components.environment_mod.count(&fixture.session.world));
    try expectEqual(sun, presets.firstDirectional(&fixture.session.world).?);

    var answer = try fixture.read();
    defer answer.deinit();
    const object = answer.value.object;
    try expectEqual(@as(i64, @intCast(components.environment_mod.owner(&fixture.session.world).?)), object.get("entity").?.integer);
    try std.testing.expectEqualStrings("gradient", object.get("environment").?.object.get("sky").?.string);
    const chosen = presets.values(.sunset);
    const want: [4]f32 = presets.sunDirection(chosen.sun_elevation, chosen.sun_azimuth);
    const direction = object.get("sun").?.object.get("direction").?.array.items;
    for (0..3) |lane| try std.testing.expectApproxEqAbs(@as(f64, want[lane]), number(direction[lane]), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, chosen.sun_intensity), number(object.get("sun").?.object.get("intensity").?), 1e-6);
}

test "fields patch only what they name, creating the Environment when it is missing" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setEnvironment("{\"environment\":{\"fog\":\"linear\",\"fog_start\":5,\"fog_end\":40}}");
    const first = fixture.environment().?;
    try expectEqual(components.EnvironmentFog.linear, first.fog);
    try expectEqual(@as(f32, 40), first.fog_end);
    // A second patch leaves the first one's fields alone.
    try fixture.ops().setEnvironment("{\"environment\":{\"shadow_quality\":\"low\"}}");
    const second = fixture.environment().?;
    try expectEqual(components.EnvironmentShadowQuality.low, second.shadow_quality);
    try expectEqual(@as(f32, 40), second.fog_end);
    // A preset and fields together: the preset first, the fields on top.
    try fixture.ops().setEnvironment("{\"preset\":\"night\",\"environment\":{\"sky_intensity\":2}}");
    const third = fixture.environment().?;
    try expectEqual(presets.values(.night).zenith, third.zenith_color);
    try expectEqual(@as(f32, 2), third.sky_intensity);
    try expectEqual(components.EnvironmentFog.linear, third.fog);
}

test "a bad request changes nothing, preset included" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const sun = presets.firstDirectional(&fixture.session.world).?;
    const before = fixture.session.world.getComponent(sun, Transform).?.*;

    try expectError(error.InvalidField, fixture.ops().setEnvironment("{\"preset\":\"dawn\"}"));
    try expectError(error.InvalidField, fixture.ops().setEnvironment("{\"preset\":\"noon\",\"environment\":{\"fog_density\":-1}}"));
    try expectError(error.InvalidField, fixture.ops().setEnvironment("{\"preset\":\"noon\",\"environment\":{\"no_such_field\":1}}"));
    try expectError(error.InvalidField, fixture.ops().setEnvironment("{\"weather\":\"rain\"}"));
    try expectError(error.InvalidField, fixture.ops().setEnvironment("{}"));
    try expectError(error.InvalidJson, fixture.ops().setEnvironment("not json"));
    try expectError(error.InvalidJson, fixture.ops().setEnvironment("[1]"));

    try expectEqual(@as(usize, 0), components.environment_mod.count(&fixture.session.world));
    const after = fixture.session.world.getComponent(sun, Transform).?.*;
    try expect(std.meta.eql(before, after));
}

test "saved, reloaded and checked: the file says what the preset did, and check reads it back clean" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setEnvironment("{\"preset\":\"noon\",\"environment\":{\"fog\":\"exponential\",\"fog_density\":0.03}}");
    const scene = fixture.session.project.defaultScenePath();
    try fixture.ops().saveScene(scene);
    const bytes = try fixture.session.project.readFile(allocator, scene, 1 << 20);
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "\"Environment\"") != null);
    try expect(std.mem.indexOf(u8, bytes, "\"fog\": \"exponential\"") != null);
    // No hidden mode: nothing in the file names the preset.
    try expect(std.mem.indexOf(u8, bytes, "noon") == null);

    try fixture.ops().loadScene(scene);
    const environment = fixture.environment().?;
    try expectEqual(@as(f32, 0.03), environment.fog_density);
    try expectEqual(presets.values(.noon).horizon, environment.horizon_color);

    const result = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    for (result.diagnostics) |diagnostic| std.debug.print("check: {s}\n", .{diagnostic.message});
    try expect(result.ok);
}

test "the weather moves while the game plays, waits while it does not, and Stop gives back the scene's" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    const sky = try session.world.createNamedEntity("Weather");
    try session.world.setComponent(sky, components.Weather, .{ .blend_seconds = 2 });
    _ = session.advance(0.25);
    try expect(!components.weather_mod.active(&session.world).?.begun);

    try fixture.ops().setPlayState(.playing);
    for (0..4) |_| _ = session.advance(0.25);
    const entity = components.weather_mod.owner(&session.world).?;
    session.world.getComponentMut(entity, components.Weather).?.kind = .rain;
    for (0..8) |_| _ = session.advance(0.25);
    const playing = components.weather_mod.active(&session.world).?;
    try expect(playing.now_fall[0] > 0.5 and playing.wetness > 0 and playing.age >= 170);
    const age = playing.age;
    try fixture.ops().setPlayState(.paused);
    _ = session.advance(0.25);
    try expectEqual(age, components.weather_mod.active(&session.world).?.age);

    try fixture.ops().setPlayState(.stopped);
    const after = components.weather_mod.active(&session.world).?;
    try expect(after.kind == .clear and !after.begun and after.age == 0);
}

test "a weather is made, changed and refused through set_environment, and get_environment tells it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const world = &fixture.session.world;
    const skies = components.environment_mod.count(world);
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"rain\",\"blend_seconds\":5}}");
    const entity = components.weather_mod.owner(world).?;
    try std.testing.expectEqualStrings("Weather", world.getName(entity).?);
    // The weather alone makes no sky.
    try expectEqual(skies, components.environment_mod.count(world));
    // A second call changes the same one, and only what it names.
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"storm\"},\"environment\":{\"air\":true}}");
    try expectEqual(@as(usize, 1), components.weather_mod.count(world));
    try expectEqual(@as(f32, 5), components.weather_mod.active(world).?.blend_seconds);
    try expect(fixture.environment().?.air);

    const read = try fixture.read();
    defer read.deinit();
    const told = read.value.object.get("weather").?.object;
    try expectEqual(@as(i64, entity), told.get("entity").?.integer);
    try std.testing.expectEqualStrings("storm", told.get("weather").?.object.get("kind").?.string);

    // Refused whole: the sky with it.
    for ([_][]const u8{
        "{\"environment\":{\"air\":false},\"weather\":{\"kind\":\"hail\"}}",
        "{\"environment\":{\"air\":false},\"weather\":{\"now_wind\":[1,0,0,0]}}",
        "{\"environment\":{\"air\":false},\"weather\":\"rain\"}",
    }) |bad| {
        try expectError(error.InvalidField, fixture.ops().setEnvironment(bad));
        try expect(fixture.environment().?.air);
        try expectEqual(components.weather_mod.Kind.storm, components.weather_mod.active(world).?.kind);
    }
}

test "dusk is heard by a reaction on the sky, once, and not in a game made before there was a dusk" {
    for ([_]bool{ true, false }) |now| {
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        const session = fixture.session;
        _ = try fixture.ops().spawn(.{ .name = "Day", .components_json =
            \\{"Environment":{"sky":"atmosphere","time_of_day":17.9,"day_length":240},
            \\ "Variables":{"vars":[{"name":"dusks","number":0},{"name":"dawns","number":0}]},
            \\ "Timer":{"duration":3600,"reactions":[
            \\   {"on":"custom","event":"dusk","do":"add_to_variable","target":"dusks","value":"1"},
            \\   {"on":"custom","event":"dawn","do":"add_to_variable","target":"dawns","value":"1"}]}}
        });
        if (!now) try session.project.setManifestKey(allocator, "behaviour", "{\"as\":\"1.0.0\"}");
        try fixture.ops().setPlayState(.playing);
        // Ten seconds an hour: dusk after one second.
        for (0..30) |_| session.tick(Session.fixed_dt);
        try expectEqual(@as(f64, 0), components.variables_mod.getNumber(&session.world, "dusks").?);
        for (0..90) |_| session.tick(Session.fixed_dt);
        try expectEqual(@as(f64, if (now) 1 else 0), components.variables_mod.getNumber(&session.world, "dusks").?);
        try expectEqual(@as(f64, 0), components.variables_mod.getNumber(&session.world, "dawns").?);
    }
}

/// The most times the sky brightens in any second of a player's, over a minute
/// of a storm that is played `scale` times as fast.
fn mostFlashes(scale: f32) !usize {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"storm\",\"seed\":4}}");
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setTimeControls(.{ .scale = scale });
    var rises: [3600]bool = undefined;
    var before: f32 = 0;
    for (&rises) |*rise| {
        _ = session.advance(1.0 / 60.0);
        const light: f32 = if (lightning.shown(&session.world, .{ 0, 2, 0 }, .{})) |shown| shown.light else 0;
        rise.* = light > before + 0.05;
        before = light;
    }
    var most: usize = 0;
    for (0..rises.len - 60) |first| {
        var flashes: usize = 0;
        for (rises[first..][0..60]) |rise| flashes += @intFromBool(rise);
        most = @max(most, flashes);
    }
    return most;
}

test "a storm in a game that is played fast has no more flashes in a second of the player's" {
    try expect(try mostFlashes(1) >= 1);
    var most: usize = 0;
    for ([_]f32{ 1, 2, 4, 8 }) |scale| {
        most = try mostFlashes(scale);
        errdefer std.debug.print("a storm at {d} times its speed: {d} flashes in a second\n", .{ scale, most });
        try expect(most <= lightning.most_strokes);
    }
}

test "a game that is loaded hears no dawn and no dusk the sun did not make" {
    var told: f64 = 0;
    // The hour it is saved at, and the hour it is when that save is loaded.
    for ([_][2]f32{ .{ 12, 20 }, .{ 20, 12 } }) |hours| {
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        const session = fixture.session;
        const day = try fixture.ops().spawn(.{ .name = "Day", .components_json =
            \\{"Environment":{"sky":"atmosphere","time_of_day":12},"Persist":{},
            \\ "Variables":{"vars":[{"name":"told","number":0}]},
            \\ "Timer":{"duration":3600,"reactions":[
            \\   {"on":"custom","event":"dusk","do":"add_to_variable","target":"told","value":"1"},
            \\   {"on":"custom","event":"dawn","do":"add_to_variable","target":"told","value":"1"}]}}
        });
        session.world.getComponentMut(day, components.Environment).?.time_of_day = hours[0];
        try fixture.ops().setPlayState(.playing);
        for (0..5) |_| session.tick(Session.fixed_dt);
        try fixture.ops().saveGame(.{ .slot = "day" });
        // Whoever moves the clock is heard.
        session.world.getComponentMut(day, components.Environment).?.time_of_day = hours[1];
        for (0..5) |_| session.tick(Session.fixed_dt);
        try expectEqual(@as(f64, 1), components.variables_mod.getNumber(&session.world, "told").?);
        try fixture.ops().loadGame("day");
        try expectEqual(hours[0], session.world.getComponent(day, components.Environment).?.time_of_day);
        try expectEqual(@as(f64, 0), components.variables_mod.getNumber(&session.world, "told").?);
        for (0..5) |_| session.tick(Session.fixed_dt);
        const times = components.variables_mod.getNumber(&session.world, "told").?;
        errdefer std.debug.print("saved at {d} and loaded at {d}: told {d} times\n", .{ hours[0], hours[1], times });
        told += times;
    }
    try expectEqual(@as(f64, 0), told);
}

test "a weather that is made while the game plays comes over the seconds it was given" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    _ = session.advance(0.25);
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"rain\",\"blend_seconds\":10}}");
    for (0..4) |_| _ = session.advance(0.25);
    const early = components.weather_mod.active(&session.world).?.*;
    for (0..44) |_| _ = session.advance(0.25);
    const late = components.weather_mod.active(&session.world).?.*;
    errdefer std.debug.print("a rain of ten seconds, after one: {d:.2} of rain, {d:.2} wet; after twelve: {d:.2} and {d:.2}\n", .{ early.now_fall[0], early.wetness, late.now_fall[0], late.wetness });
    try expect(late.now_fall[0] > 0.5 and late.change == 1);
    try expect(early.now_fall[0] < 0.25 * late.now_fall[0] and early.wetness < 0.25);
}

test "clouds that stand in the sky go on from there when a first weather comes over them" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    _ = try fixture.ops().spawn(.{ .name = "Sky", .components_json = "{\"Clouds\":{\"coverage\":0.5,\"wind\":[30,0,-20]}}" });
    try fixture.ops().setPlayState(.playing);
    for (0..80) |_| _ = session.advance(0.25);
    const before = clouds.of(&session.world, session.elapsed).?;
    try expect(before.moved[0] > 500);
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"rain\",\"blend_seconds\":10}}");
    const after = clouds.of(&session.world, session.elapsed).?;
    for (before.moved, after.moved) |was, is| try std.testing.expectApproxEqAbs(was, is, 0.01);
    try std.testing.expectApproxEqAbs(before.coverage, after.coverage, 0.01);
}

test "a game saved in the middle of a change goes on from there, where its weather is saved" {
    for ([_]bool{ true, false }) |kept| {
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        const session = fixture.session;
        const sky = try session.world.createNamedEntity("Weather");
        try session.world.setComponent(sky, components.Weather, .{ .blend_seconds = 8, .seed = 3, .changes_minutes = 0.5 });
        if (kept) try session.world.setComponent(sky, components.Persist, .{});
        try fixture.ops().setPlayState(.playing);
        for (0..60) |_| session.tick(Session.fixed_dt);
        session.world.getComponentMut(sky, components.Weather).?.kind = .storm;
        for (0..240) |_| session.tick(Session.fixed_dt);
        const saved = session.world.getComponent(sky, components.Weather).?.*;
        try expect(saved.change > 0.3 and saved.change < 0.7);
        try fixture.ops().saveGame(.{ .slot = "storm" });
        for (0..2400) |_| session.tick(Session.fixed_dt);
        const first = session.world.getComponent(sky, components.Weather).?.*;
        try fixture.ops().loadGame("storm");
        const loaded = session.world.getComponent(sky, components.Weather).?.*;
        errdefer std.debug.print("a weather {s} Persist: age {d} when saved, {d} before the load, {d} after it\n", .{ if (kept) "with" else "without", saved.age, first.age, loaded.age });
        if (!kept) {
            try std.testing.expectEqualDeep(first, loaded);
            continue;
        }
        try std.testing.expectEqualDeep(saved, loaded);
        for (0..2400) |_| session.tick(Session.fixed_dt);
        try std.testing.expectEqualDeep(first, session.world.getComponent(sky, components.Weather).?.*);
    }
}

/// How loud the next second of `sound` is.
fn loudness(session: *Session, sound: anytype) !f32 {
    var sum: f32 = 0;
    for (0..60) |_| {
        session.tick(Session.fixed_dt);
        var block: [800 * 2]f32 = undefined;
        if (sound.readFrames(&block) != 800) return error.ShortRead;
        for (block) |sample| sum += sample * sample;
    }
    return @sqrt(sum / (60 * 800 * 2));
}

test "Stop, and a scene without a weather, leave nothing of a storm to be heard" {
    for ([_]bool{ false, true }) |another| {
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        const session = fixture.session;
        try fixture.ops().saveScene("scenes/calm.json");
        try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"storm\",\"seed\":4}}");
        try fixture.ops().setPlayState(.playing);
        const sound = session.audio orelse return error.SkipZigTest;
        const thunders = for (0..40) |_| {
            const loud = try loudness(session, sound);
            const node = sound.weather.node orelse continue;
            try expect(loud > 0);
            const rolls = for (node.sound.claps) |clap| {
                if (clap != null) break true;
            } else false;
            if (rolls) break true;
        } else false;
        try expect(thunders);
        if (another) try fixture.ops().loadScene("scenes/calm.json") else try fixture.ops().setPlayState(.stopped);
        const fading = try loudness(session, sound);
        const after = try loudness(session, sound);
        errdefer std.debug.print("after {s}: {d:.6}, then {d:.6}\n", .{ if (another) "another scene" else "Stop", fading, after });
        try expect(after < 1e-5);
        try expectEqual(@as(usize, 0), sound.weather.len);
        for (sound.weather.node.?.sound.claps) |clap| try expect(clap == null);
    }
}

test "the thunder of one scene does not roll on into another that has a storm of its own" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"storm\",\"seed\":9}}");
    try fixture.ops().saveScene("scenes/other.json");
    try fixture.ops().setEnvironment("{\"weather\":{\"kind\":\"storm\",\"seed\":4}}");
    try fixture.ops().setPlayState(.playing);
    const sound = session.audio orelse return error.SkipZigTest;
    const thunders = for (0..40) |_| {
        _ = try loudness(session, sound);
        const node = sound.weather.node orelse continue;
        const rolls = for (node.sound.claps) |clap| {
            if (clap != null) break true;
        } else false;
        if (rolls) break true;
    } else false;
    try expect(thunders);
    try fixture.ops().loadScene("scenes/other.json");
    session.tick(Session.fixed_dt);
    var block: [800 * 2]f32 = undefined;
    try expectEqual(@as(usize, 800), sound.readFrames(&block));
    for (sound.weather.node.?.sound.claps) |clap| try expect(clap == null);
}

test "what the agent sets of the sky and the weather while the game plays, the scene Stop gives back has too" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    session.tick(Session.fixed_dt);
    try session.agentOps().setEnvironment("{\"environment\":{\"fog\":\"linear\"},\"weather\":{\"kind\":\"rain\"}}");
    for (0..60) |_| session.tick(Session.fixed_dt);
    try fixture.ops().setPlayState(.stopped);
    const weather = components.weather_mod.active(&session.world);
    errdefer std.debug.print("set by the agent in play, after Stop: {s}\n", .{if (weather) |one| @tagName(one.kind) else "no weather"});
    try expectEqual(components.weather_mod.Kind.rain, (weather orelse return error.TheRainIsGone).kind);
    // As a maker sets it: nothing of the running game's.
    try expect(!weather.?.begun and weather.?.age == 0);
    try expect(fixture.environment().?.fog == .linear);
}
