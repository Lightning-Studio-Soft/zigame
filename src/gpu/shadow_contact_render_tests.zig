//! Contact shadows (docs/RENDERING.md → "Contact shadows"): darker where a thing
//! stands, the same everywhere else, and nothing at all while a scene has none.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const shadow_contact = @import("shadow_contact.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const width = 160;
const height = 120;

const Table = struct {
    device: *headless.HeadlessDevice,
    world: World,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    camera: Entity,
    view: world_renderer.EntityCamera,
    /// Where the table's middle stands along x and z; all else is counted from it.
    middle: [2]f32,

    fn create() !*Table {
        return createAt(.{ 0, 0 });
    }

    fn createAt(middle: [2]f32) !*Table {
        const device = try headless.sharedDevice();
        const table = try allocator.create(Table);
        errdefer allocator.destroy(table);
        table.* = .{
            .device = device,
            .world = .init(allocator),
            .renderer = .init(allocator, device.device, device.queue),
            .target = try .create(device.device, width, height),
            .camera = undefined,
            .view = .lookingAt(.{ 0, 0.35, 0.45, 1 }, .{ 0, 0, 0, 1 }),
            .middle = middle,
        };
        _ = try table.mesh(.{ 0, -0.5, 0 }, .{ 20, 1, 20 });
        table.camera = try table.world.createEntity();
        return table;
    }

    fn destroy(self: *Table) void {
        self.renderer.deinit();
        self.target.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    fn mesh(self: *Table, position: [3]f32, scale: [3]f32) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(self.middle[0] + position[0], position[1], self.middle[1] + position[2]), .scale = math.vec3(scale[0], scale[1], scale[2]) });
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial("white");
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    fn light(self: *Table, kind: components.LightKind, casts: bool) !Entity {
        const entity = try self.world.createEntity();
        // From the left, and up: a shadow to the right.
        const place = Transform{ .position = math.vec3(self.middle[0] - 1.5, 1.1, self.middle[1]), .rotation = euler.quatFromDegrees(.{ -35, -90, 0 }) };
        try self.world.setComponent(entity, Transform, place);
        try self.world.setComponent(entity, components.LightComponent, .{ .kind = kind, .intensity = if (kind == .directional) 2 else 5, .range = 9, .cast_shadows = casts });
        return entity;
    }

    fn picture(self: *Table, reach: f32) ![]u8 {
        return self.pictureIn(.{ .sky = .color, .contact_shadows = reach });
    }

    fn pictureIn(self: *Table, described: components.Environment) ![]u8 {
        try self.world.setComponent(self.camera, components.Environment, described);
        var view = self.view;
        view.pos += math.vec3(self.middle[0], 0, self.middle[1]);
        try self.renderer.renderWithSettings(&self.world, view.camera(), &self.target, 0, .{});
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }
};

/// How many pixels are darker by more than `by` in `after`, and how many brighter.
fn changed(before: []const u8, after: []const u8, by: i32) [2]usize {
    var darker: usize = 0;
    var brighter: usize = 0;
    for (0..width * height) |pixel| {
        const was: i32 = before[pixel * 4 + 1];
        const is: i32 = after[pixel * 4 + 1];
        darker += @intFromBool(was - is > by);
        brighter += @intFromBool(is - was > by);
    }
    return .{ darker, brighter };
}

test "picture quality: contact rays read whole groups and keep scalar tap positions" {
    const shader = @embedFile("../shaders/shadow_contact.wgsl");
    // A partial last group would sample beyond the light's reach. Computing
    // positions as a vector instead changed pixels in close views.
    const prefix = "const CONTACT_STEPS: u32 = ";
    const start = (std.mem.indexOf(u8, shader, prefix) orelse return error.MissingStepCount) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, shader, start, 'u') orelse return error.MissingStepCount;
    const steps = try std.fmt.parseInt(u32, shader[start..end], 10);
    try expect(steps > 0 and steps % 4 == 0);
    try expect(std.mem.indexOf(u8, shader, "i < CONTACT_STEPS; i = i + 4u") != null);
    try expect(std.mem.indexOf(u8, shader, "contact_along(i + 3u)") != null);
}

test "contact shadows: something too thin for a shadow map darkens the floor beside it" {
    for ([_]components.LightKind{ .directional, .point }) |kind| {
        const table = try Table.create();
        defer table.destroy();
        const lamp = try table.light(kind, true);
        const bare = try table.picture(0.3);
        defer allocator.free(bare);
        const without = try table.picture(0);
        defer allocator.free(without);
        // An empty floor has nothing on it that could throw one.
        errdefer std.debug.print("\n[contact shadows] {t}\n", .{kind});
        try expectEqual([2]usize{ 0, 0 }, changed(without, bare, 3));

        // A strip two centimetres high.
        _ = try table.mesh(.{ 0, 0.01, 0 }, .{ 0.01, 0.02, 0.8 });
        const plain = try table.picture(0);
        defer allocator.free(plain);
        const contact = try table.picture(0.3);
        defer allocator.free(contact);
        const found = changed(plain, contact, 12);
        errdefer std.debug.print("\n[contact shadows] {t}: {d} darker, {d} brighter\n", .{ kind, found[0], found[1] });
        try expect(found[0] > 20 and found[0] < 1500);
        try expectEqual(0, found[1]);

        // A light that throws no shadow throws none of these.
        table.world.getComponentMut(lamp, components.LightComponent).?.cast_shadows = false;
        const open = try table.picture(0);
        defer allocator.free(open);
        const still = try table.picture(0.3);
        defer allocator.free(still);
        try reference_picture.expectSame(open, still);
    }
}

test "contact shadows: five kilometres from zero they are what they are at zero" {
    for ([_]components.ProjectionMode{ .perspective, .orthographic }) |mode| for ([_]components.LightKind{ .directional, .point }) |kind| {
        errdefer std.debug.print("\n[contact shadows] {t}, {t}\n", .{ mode, kind });
        var darker: [2]usize = undefined;
        for (&darker, [_][2]f32{ .{ 0, 0 }, .{ 5120, -5120 } }) |*found, middle| {
            const table = try Table.createAt(middle);
            defer table.destroy();
            _ = try table.light(kind, true);
            // From eight metres through a long lens. Along x and z in 1024ths, so
            // that nothing but the shadows' own numbers is rounded out there.
            table.view.pos = math.vec3(0, 4.921875, 6.3125);
            table.view.forward = math.vec3(0, -630.0 / 1024.0, -808.0 / 1024.0);
            table.view.fov_y = math.toRadians(20.0);
            table.view.mode = mode;
            table.view.ortho_size = 1.5;
            const bare = try table.picture(1);
            defer allocator.free(bare);
            const without = try table.picture(0);
            defer allocator.free(without);
            errdefer std.debug.print("\n[contact shadows] {d} m from zero, a bare floor: {any}\n", .{ middle[0], changed(without, bare, 3) });
            try expectEqual([2]usize{ 0, 0 }, changed(without, bare, 3));

            const strip = try table.mesh(.{ 0, 0.0625, 0 }, .{ 0.0625, 0.125, 1.5 });
            // Dark beside it is the contact shadow's doing alone.
            table.world.getComponentMut(strip, components.MeshRenderer).?.cast_shadows = false;
            const plain = try table.picture(0);
            defer allocator.free(plain);
            const contact = try table.picture(1);
            defer allocator.free(contact);
            const both = changed(plain, contact, 12);
            try expectEqual(0, both[1]);
            found.* = both[0];
        }
        std.debug.print("contact shadows, {t}, {t}: {d} pixels at zero, {d} five kilometres out\n", .{ mode, kind, darker[0], darker[1] });
        try expect(darker[0] > 50);
        try expect(@max(darker[0], darker[1]) - @min(darker[0], darker[1]) < darker[0] / 7);
    };
}

/// The largest part of a pixel's brightness, as the picture shows it, that is
/// gone in `after`. Less than what is gone of the light: the tone curve is between.
fn mostTaken(before: []const u8, after: []const u8) f32 {
    var most: f32 = 0;
    for (0..width * height) |pixel| {
        const was: f32 = @floatFromInt(before[pixel * 4 + 1]);
        const is: f32 = @floatFromInt(after[pixel * 4 + 1]);
        if (was > 40) most = @max(most, 1 - std.math.pow(f32, is / was, 2.2));
    }
    return most;
}

test "contact shadows: the air lies over them as over everything" {
    const table = try Table.create();
    defer table.destroy();
    _ = try table.light(.point, true);
    _ = try table.mesh(.{ 0, 0.01, 0 }, .{ 0.01, 0.02, 0.8 });
    // At the nearest corner of the floor a third of its light comes through.
    var taken: [2]f32 = undefined;
    for (&taken, [_]f32{ 0, 3 }) |*most, density| {
        var described = components.Environment{ .sky = .color, .air = density > 0, .air_density = density, .air_distance = 1 };
        var pictures: [2][]u8 = undefined;
        for (&pictures, [_]f32{ 0, 0.3 }) |*picture, reach| {
            described.contact_shadows = reach;
            picture.* = try table.pictureIn(described);
        }
        defer for (pictures) |picture| allocator.free(picture);
        most.* = mostTaken(pictures[0], pictures[1]);
    }
    std.debug.print("contact shadows take {d:.2} of the light, and {d:.2} of what is seen through thick air\n", .{ taken[0], taken[1] });
    try expect(taken[0] > 0.1);
    try expect(taken[1] > taken[0] * 0.03 and taken[1] < taken[0] * 0.5);
}

test "contact shadows: as dark in a picture that is tone mapped as it is drawn as in one with light in it still" {
    for ([_]components.LightKind{ .directional, .point }) |kind| {
        const table = try Table.create();
        defer table.destroy();
        _ = try table.light(kind, true);
        _ = try table.mesh(.{ 0, 0.01, 0 }, .{ 0.01, 0.02, 0.8 });
        const plain = try table.picture(0);
        defer allocator.free(plain);
        const shown = try table.picture(0.3);
        defer allocator.free(shown);
        try expect(table.renderer.contact_pass.?.picture != null);
        // The same picture by way of a `PostProcess` that changes nothing: there
        // the light itself is lessened, as by the shadow of a map.
        try table.world.setComponent(table.camera, components.CameraComponent, .{ .active = true });
        try table.world.setComponent(table.camera, components.PostProcess, .{});
        const light = try table.picture(0.3);
        defer allocator.free(light);
        // What the other way needs is let go.
        try expect(table.renderer.contact_pass.?.picture == null);
        const found = changed(plain, shown, 12);
        const apart = changed(light, shown, 6);
        errdefer std.debug.print("\n[contact shadows] {t}: {d} darker; {d} darker and {d} brighter than with light in it\n", .{ kind, found[0], apart[0], apart[1] });
        try expect(found[0] > 20);
        try expectEqual([2]usize{ 0, 0 }, apart);
    }
}

test "contact shadows: a scene without them makes nothing for them, and its picture is what it was" {
    const table = try Table.create();
    defer table.destroy();
    _ = try table.light(.directional, true);
    _ = try table.mesh(.{ 0, 0.1, 0 }, .{ 0.2, 0.2, 0.2 });
    const before = try table.picture(0);
    defer allocator.free(before);
    try expect(table.renderer.contact_pass == null);
    const with = try table.picture(0.3);
    defer allocator.free(with);
    try expect(table.renderer.contact_pass != null);
    const after = try table.picture(0);
    defer allocator.free(after);
    try reference_picture.expectSame(before, after);
    // Whatever a file says.
    for ([_]f32{ std.math.nan(f32), -1, 0 }) |asked| try expectEqual(0, shadow_contact.reachOf(asked));
    try expectEqual(shadow_contact.longest, shadow_contact.reachOf(std.math.inf(f32)));
}
