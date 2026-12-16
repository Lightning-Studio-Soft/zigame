//! `get_environment` / `set_environment` through the ops vtable — the one
//! call every door makes (the CLI, the MCP tools, the drawer's preset
//! buttons). docs/PROJECT_FORMAT.md → "Environment".
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const presets = @import("../environment/presets.zig");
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
