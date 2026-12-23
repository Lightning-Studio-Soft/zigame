//! **What changes a shadow without moving its caster** (docs/RENDERING.md → "Kept
//! shadow maps"). Each test draws one world twice: once as a game does, and once in
//! a way that can hold nothing old (`keep_shadow_maps` off, or every map drawn
//! whole). Where the two pictures differ it says in which frame and by how much, and
//! leaves both in `.zig-cache/ui-review/shadows/`.
const std = @import("std");
const compare = @import("../image/compare.zig");
const png = @import("../image/png.zig");
const headless = @import("headless.zig");
const shadow_casters = @import("shadow_casters.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rotationToward = @import("../environment/presets.zig").rotationToward;

const allocator = std.testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const EntityCamera = world_renderer.EntityCamera;

/// How many worlds the random tests make.
pub const seeds: u64 = 1;
/// Print what was measured of what is right as well.
pub const talks = false;

pub fn say(comptime words: []const u8, values: anytype) void {
    if (talks) std.debug.print("\n[shadows] " ++ words ++ "\n", values);
}

/// Frames after which whatever stands still is in the kept maps.
pub const at_rest = shadow_casters.rest_frames + 10;

/// How far two pictures are from each other.
pub const Off = struct {
    /// Pixels with a colour that is far off.
    pixels: usize = 0,
    /// Those whose eight neighbours are far off too: a shadow that is missing or was
    /// left behind, and not the edge of one that lies half a texel elsewhere.
    blots: usize = 0,
};

pub fn farOff(one: []const u8, other: []const u8, width: usize, by: u8) !Off {
    const far = try allocator.alloc(bool, one.len / 4);
    defer allocator.free(far);
    var result = Off{};
    for (far, 0..) |*is, pixel| {
        is.* = false;
        for (one[pixel * 4 ..][0..3], other[pixel * 4 ..][0..3]) |left, right| {
            if (@max(left, right) - @min(left, right) > by) is.* = true;
        }
        result.pixels += @intFromBool(is.*);
    }
    const height = far.len / width;
    for (1..height - 1) |row| for (1..width - 1) |column| {
        const all = for (0..9) |number| {
            if (!far[(row + number / 3 - 1) * width + column + number % 3 - 1]) break false;
        } else true;
        result.blots += @intFromBool(all);
    };
    return result;
}

const folder = ".zig-cache/ui-review/shadows";

fn writePicture(name: []const u8, pixels: []const u8, width: u32, height: u32) !void {
    const solid = try allocator.dupe(u8, pixels);
    defer allocator.free(solid);
    for (0..solid.len / 4) |pixel| solid[pixel * 4 + 3] = 255;
    const bytes = try png.encodeRgba(allocator, width, height, solid);
    defer allocator.free(bytes);
    var buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, folder ++ "/{s}.png", .{name});
    for (path) |*letter| if (letter.* == ' ' or letter.* == ',') {
        letter.* = '-';
    };
    try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

pub const Options = struct {
    /// What the second renderer does.
    against: enum {
        /// Draws every map anew, eight lamps and eight spots at most: as 1.0.0 did.
        anew,
        /// The same maps as the first, each drawn whole every frame.
        whole,
        /// All that the first does.
        fresh,
    } = .anew,
    width: u32 = 240,
    height: u32 = 180,
};

pub const How = enum {
    /// Nothing the two do differs: the same picture.
    same,
    /// The maps are fitted to the camera in two ways: edges may lie a texel elsewhere.
    close,
    /// Drawn, not looked at.
    any,
};

pub const Stage = struct {
    device: *headless.HeadlessDevice,
    name: []const u8,
    width: u32,
    height: u32,
    worlds: [2]World,
    here: usize = 0,
    /// `[0]` is the one in question.
    renderers: [2]WorldRenderer,
    target: world_renderer.ColorTarget,
    view: EntityCamera = .lookingAt(.{ 0, 6, 9, 1 }, .{ 0, 0, 0, 1 }),
    against: @FieldType(Options, "against"),
    time: f32 = 0,
    frames: usize = 0,
    wrong: usize = 0,
    worst: Off = .{},

    pub fn create(name: []const u8, options: Options) !*Stage {
        const device = try headless.sharedDevice();
        const stage = try allocator.create(Stage);
        errdefer allocator.destroy(stage);
        stage.* = .{
            .device = device,
            .name = name,
            .width = options.width,
            .height = options.height,
            .worlds = .{ World.init(allocator), World.init(allocator) },
            .renderers = undefined,
            .against = options.against,
            .target = try .create(device.device, options.width, options.height),
        };
        for (&stage.renderers) |*renderer| renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
        switch (options.against) {
            .anew => stage.renderers[1].keep_shadow_maps = false,
            .whole => stage.renderers[1].shadow_maps.whole = true,
            .fresh => {},
        }
        return stage;
    }

    pub fn destroy(self: *Stage) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        self.target.deinit();
        for (&self.worlds) |*each| each.deinit();
        allocator.destroy(self);
    }

    pub fn current(self: *Stage) *World {
        return &self.worlds[self.here];
    }

    // ─── What stands there ──────────────────────────────────────────────

    pub fn thing(self: *Stage, shape: []const u8, position: [3]f32, scale: [3]f32) !Entity {
        const world = self.current();
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{
            .position = math.vec3(position[0], position[1], position[2]),
            .scale = math.vec3(scale[0], scale[1], scale[2]),
        });
        var renderer = components.MeshRenderer{};
        renderer.setMesh(shape);
        renderer.setMaterial("white");
        try world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    pub fn sunlight(self: *Stage, direction: [3]f32, cascades: u32) !Entity {
        const world = self.current();
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, Transform{ .rotation = rotationToward(math.vec3(direction[0], direction[1], direction[2])) });
        try world.setComponent(entity, components.LightComponent, .{ .kind = .directional, .intensity = 2, .shadow_cascades = cascades });
        return entity;
    }

    /// A spot shines down.
    pub fn lamp(self: *Stage, kind: components.LightKind, position: [3]f32, intensity: f32, range: f32) !Entity {
        const world = self.current();
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, Transform{
            .position = math.vec3(position[0], position[1], position[2]),
            .rotation = rotationToward(math.vec3(0, -1, 0)),
        });
        try world.setComponent(entity, components.LightComponent, .{ .kind = kind, .intensity = intensity, .range = range });
        return entity;
    }

    pub fn environment(self: *Stage, made: components.Environment) !Entity {
        const world = self.current();
        const entity = try world.createEntity();
        try world.setComponent(entity, components.Environment, made);
        return entity;
    }

    pub fn place(self: *Stage, entity: Entity) *Transform {
        return self.current().getComponentMut(entity, Transform).?;
    }

    pub fn drawn(self: *Stage, entity: Entity) *components.MeshRenderer {
        return self.current().getComponentMut(entity, components.MeshRenderer).?;
    }

    pub fn light(self: *Stage, entity: Entity) *components.LightComponent {
        return self.current().getComponentMut(entity, components.LightComponent).?;
    }

    pub fn settings(self: *Stage, entity: Entity) *components.Environment {
        return self.current().getComponentMut(entity, components.Environment).?;
    }

    pub fn look(self: *Stage, from: [3]f32, at: [3]f32) void {
        self.view = .lookingAt(.{ from[0], from[1], from[2], 1 }, .{ at[0], at[1], at[2], 1 });
    }

    // ─── Drawing it ─────────────────────────────────────────────────────

    pub fn drawOnly(self: *Stage, which: usize) !void {
        try self.renderers[which].renderWithSettings(self.current(), self.view.camera(), &self.target, self.time, .{});
    }

    pub fn picture(self: *Stage, which: usize) ![]u8 {
        try self.drawOnly(which);
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    pub fn passes(self: *const Stage) u64 {
        return self.renderers[0].shadow_maps.drawnPasses();
    }

    /// Frames in which nothing happens. The second renderer only draws them where it has
    /// something to go on from, such as maps that change size.
    pub fn rest(self: *Stage, count: usize) !void {
        for (0..count) |_| {
            self.time += 1.0 / 60.0;
            try self.drawOnly(0);
            if (self.against == .whole) try self.drawOnly(1);
        }
    }

    pub fn save(self: *const Stage, what: []const u8, pixels: []const u8) !void {
        var buffer: [128]u8 = undefined;
        try writePicture(try std.fmt.bufPrint(&buffer, "{s}-{s}", .{ self.name, what }), pixels, self.width, self.height);
    }

    pub fn frame(self: *Stage, what: []const u8, how: How) !void {
        self.time += 1.0 / 60.0;
        self.frames += 1;
        const one = try self.picture(0);
        defer allocator.free(one);
        const other = try self.picture(1);
        defer allocator.free(other);
        _ = try self.hold(what, how, one, other);
    }

    /// Hold `one` to `other`. Whether they are what `how` asks for.
    pub fn hold(self: *Stage, what: []const u8, how: How, one: []const u8, other: []const u8) !bool {
        if (how == .any) return true;
        const redraw = compare.compareRedraw(one, other);
        const far = try farOff(one, other, self.width, 30);
        self.worst = .{ .pixels = @max(self.worst.pixels, far.pixels), .blots = @max(self.worst.blots, far.blots) };
        const right = if (how == .same) redraw.same() else far.blots <= 2;
        if (right) return true;
        self.wrong += 1;
        if (self.wrong <= 3) {
            std.debug.print("\n[shadows] WRONG {s}, frame {d}, {s}: {f}; {d} far off, {d} of them in blots\n", .{ self.name, self.frames, what, redraw, far.pixels, far.blots });
            if (self.wrong == 1) {
                try self.save("is", one);
                try self.save("should be", other);
            }
        }
        return false;
    }

    /// Say how it went. False when a frame was wrong.
    pub fn told(self: *const Stage) bool {
        const words = "\n[shadows] {s} {s}: {d} of {d} frames wrong; at worst {d} pixels far off, {d} in blots\n";
        if (talks or self.wrong > 0) std.debug.print(words, .{ if (self.wrong == 0) "right" else "WRONG", self.name, self.wrong, self.frames, self.worst.pixels, self.worst.blots });
        return self.wrong == 0;
    }
};

/// A test looks at every case before it fails.
pub fn held(all: bool) !void {
    if (!all) return error.ShadowsAreOld;
}

// ─── The kept maps ──────────────────────────────────────────────────────────

test "a thing that stands still and is given a larger mesh has all of its shadow" {
    var right = true;
    for ([_][]const u8{ "larger mesh under one cascade", "larger mesh under three", "larger mesh under a lamp" }, [_]u32{ 1, 3, 0 }) |name, cascades| {
        const stage = try Stage.create(name, .{});
        defer stage.destroy();
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 16, 0.5, 16 });
        const post = try stage.thing("cube", .{ 0, 2.8, 0 }, .{ 0.3, 0.3, 0.3 });
        _ = try stage.thing("sphere", .{ 3, 0.5, 1 }, .{ 1, 1, 1 });
        _ = if (cascades > 0) try stage.sunlight(.{ 0.4, -1, -0.3 }, cascades) else try stage.lamp(.point, .{ 0.4, 5.4, 0.3 }, 40, 16);
        for (0..3) |_| try stage.frame("before", .same);
        const before = try stage.picture(1);
        defer allocator.free(before);
        // Three metres across, where it was a hand's breadth.
        stage.drawn(post).setMesh("plane");
        try stage.frame("the frame it is larger in", .same);
        const after = try stage.picture(1);
        defer allocator.free(after);
        try std.testing.expect((try farOff(before, after, stage.width, 30)).blots > 100);
        for (0..at_rest) |_| try stage.frame("later", .same);
        // And back: the large one's shadow goes.
        stage.drawn(post).setMesh("cube");
        for (0..3) |_| try stage.frame("small again", .same);
        right = stage.told() and right;
    }
    try held(right);
}

test "a thing replaced within a frame by another at its place has the shadow of the new one" {
    var right = true;
    for ([_][]const u8{ "replaced at rest", "replaced on the move", "replaced at rest under a lamp" }, 0..) |name, kind| {
        const stage = try Stage.create(name, .{});
        defer stage.destroy();
        _ = try stage.thing("plane", .{ 0, 0, 0 }, .{ 1.6, 1, 1.6 });
        const post = try stage.thing("cube", .{ 0, 1.2, 0 }, .{ 0.5, 2.4, 0.5 });
        for (0..5) |index| _ = try stage.thing("sphere", .{ @as(f32, @floatFromInt(index)) * 1.4 - 3, 0.5, 2 }, .{ 0.8, 0.8, 0.8 });
        _ = if (kind < 2) try stage.sunlight(.{ 0.6, -1, -0.3 }, 1) else try stage.lamp(.point, .{ -1.5, 4, 0.7 }, 30, 14);
        for (0..3) |_| try stage.frame("before", .same);
        if (kind == 1) {
            stage.place(post).position[0] += 0.4;
            try stage.frame("it moves", .same);
        }
        // "Break" in a script: the pieces come, and then it goes.
        const where = stage.place(post).*;
        const other = try stage.thing("torus", .{ 0, 0, 0 }, .{ 1, 1, 1 });
        stage.place(other).* = where;
        stage.current().destroyEntity(post);
        try stage.frame("the frame of the change", .same);
        for (0..at_rest) |_| try stage.frame("later", .same);
        right = stage.told() and right;
    }
    try held(right);
}

test "a sun that is switched off and on, or gets other cascades, has all its shadows" {
    var right = true;
    for ([_][]const u8{ "sun off and on", "four cascades to one and back", "a finer sun map and back" }, 0..) |name, kind| {
        const stage = try Stage.create(name, .{});
        defer stage.destroy();
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 40, 0.5, 40 });
        for (0..20) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 5)) * 2.4 - 5, 0.6, @as(f32, @floatFromInt(index / 5)) * -4 + 4 }, .{ 0.8, 1.2, 0.8 });
        const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, 4);
        const sky = try stage.environment(.{ .shadow_quality = .medium });
        try stage.frame("the first", .close);
        var again: [2]usize = .{ 0, 0 };
        const pipeline = &stage.renderers[0].pipeline;
        for (0..10) |_| {
            const first = pipeline.csm_texture;
            switch (kind) {
                0 => stage.light(sun).cast_shadows = false,
                1 => stage.light(sun).shadow_cascades = 1,
                else => stage.settings(sky).shadow_quality = .low,
            }
            try stage.frame("the other way", .close);
            const between = pipeline.csm_texture;
            switch (kind) {
                0 => stage.light(sun).cast_shadows = true,
                1 => stage.light(sun).shadow_cascades = 4,
                else => stage.settings(sky).shadow_quality = .medium,
            }
            try stage.frame("as it was", .close);
            again[0] += @intFromBool(between == first);
            again[1] += @intFromBool(pipeline.csm_texture == between);
        }
        say("{s}: of ten new textures each way, {d} and {d} had the handle of the one just let go", .{ name, again[0], again[1] });
        right = stage.told() and right;
    }
    try held(right);
}

/// A project's folder with one shader of the game's own.
const Shaders = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init(source: []const u8) !Shaders {
        var made = Shaders{ .tmp = std.testing.tmpDir(.{}) };
        errdefer made.tmp.cleanup();
        made.len = try made.tmp.dir.realPath(std.testing.io, &made.buffer);
        try made.tmp.dir.createDirPath(std.testing.io, "assets/shaders");
        try made.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/own.wgsl", .data = source });
        return made;
    }

    fn root(self: *const Shaders) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Shaders) void {
        self.tmp.cleanup();
    }
};

test "a game's own look into the sun's map finds the shadows once the camera has moved" {
    // Every name in it was in scope in 1.0.0 (docs/RENDERING.md → "Custom materials").
    var shaders = try Shaders.init(
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    let clip = shadow_data.cascade_view_proj[0] * vec4<f32>(in.world_position, 1.0);
        \\    let at = vec2<f32>(clip.x * 0.5 + 0.5, 0.5 - clip.y * 0.5);
        \\    let lit = textureSampleCompareLevel(sun_shadow_map, shadow_sampler, at, 0, clip.z - 0.002);
        \\    return vec4<f32>(vec3<f32>(0.1 + 0.8 * lit), 1.0);
        \\}
        \\
    );
    defer shaders.deinit();
    const stage = try Stage.create("a shader of its own", .{});
    defer stage.destroy();
    for (&stage.renderers) |*renderer| renderer.setAssetRoot(shaders.root());
    const floor = try stage.thing("plane", .{ 0, 0, 0 }, .{ 6, 1, 6 });
    var own = components.MaterialComponent{};
    own.setShader("assets/shaders/own.wgsl");
    try stage.current().setComponent(floor, components.MaterialComponent, own);
    for (0..25) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 5)) * 4 - 8, 0.7, @as(f32, @floatFromInt(index / 5)) * 4 - 8 }, .{ 0.8, 1.4, 0.8 });
    _ = try stage.sunlight(.{ 0.4, -1, -0.3 }, 1);
    try stage.frame("where it starts", .close);
    for (0..12) |step| {
        const along = @as(f32, @floatFromInt(step + 1)) * 0.8;
        stage.look(.{ along, 6, 9 - along * 0.5 }, .{ along, 0, -along * 0.5 });
        try stage.frame("the camera walks", .close);
    }
    try held(stage.told());
}

test "a sun that turns, slowly or fast, has its shadows where they belong" {
    var right = true;
    for ([_]u32{ 1, 4 }) |cascades| for ([_]f32{ 0.002, 0.02, 0.2, 2 }) |degrees| {
        var buffer: [64]u8 = undefined;
        const stage = try Stage.create(try std.fmt.bufPrint(&buffer, "a sun that turns {d} degrees a frame, {d} cascades", .{ degrees, cascades }), .{});
        defer stage.destroy();
        _ = try stage.environment(.{ .shadow_quality = .medium });
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
        for (0..30) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 6)) * 2.5 - 6, 1, @as(f32, @floatFromInt(index / 6)) * -5 + 4 }, .{ 0.6, 2, 0.6 });
        const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, cascades);
        for (0..30) |step| {
            const angle = math.toRadians(@as(f32, @floatFromInt(step)) * degrees);
            stage.place(sun).rotation = rotationToward(math.vec3(0.4 * @cos(angle) + 0.3 * @sin(angle), -1, 0.4 * @sin(angle) - 0.3 * @cos(angle)));
            if (step >= 15) stage.look(.{ @as(f32, @floatFromInt(step - 14)) * 0.1, 6, 9 }, .{ 0, 0, 0 });
            try stage.frame("it turns", .close);
        }
        right = stage.told() and right;
    };
    try held(right);
}

test "a sun that gets softer, or reaches farther, while the camera walks" {
    var right = true;
    for ([_]u32{ 1, 4 }) |cascades| {
        var buffer: [64]u8 = undefined;
        const stage = try Stage.create(try std.fmt.bufPrint(&buffer, "a soft sun, {d} cascades", .{cascades}), .{});
        defer stage.destroy();
        _ = try stage.environment(.{ .shadow_quality = .medium });
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 80, 0.5, 80 });
        for (0..42) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 7)) * 2.5 - 3, 1, @as(f32, @floatFromInt(index / 7)) * -5 + 4 }, .{ 0.6, 2, 0.6 });
        const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, cascades);
        var along: f32 = 0;
        // Its softness, how far its shadows reach, and how wide one cascade goes over into the next.
        for ([_][3]f32{ .{ 0, 40, 0.1 }, .{ 2, 40, 0.1 }, .{ 6, 25, 0 }, .{ 0.5, 60, 0.4 }, .{ 0, 40, 0.1 } }) |kind| {
            stage.light(sun).shadow_softness = kind[0];
            stage.light(sun).shadow_distance = kind[1];
            stage.light(sun).cascade_blend = kind[2];
            for (0..6) |_| {
                along += 0.45;
                stage.look(.{ along, 6, 9 - along * 0.3 }, .{ along, 0, along * -0.3 });
                try stage.frame("the camera walks", .close);
            }
        }
        right = stage.told() and right;
    }
    try held(right);
}

test "a sun from any side, near and far cascades" {
    var right = true;
    const directions = [_][3]f32{ .{ 0, -1, 0 }, .{ 0.001, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 }, .{ 0.3, 0.5, 0 }, .{ 0, 1, 0 }, .{ 0.5, -0.02, 0.5 } };
    for (directions, 0..) |direction, number| for ([_]f32{ 40, 1, 2000 }) |distance| {
        if (distance != 40 and number > 1) continue;
        for ([_]u32{ 1, 4 }) |cascades| {
            var buffer: [96]u8 = undefined;
            const stage = try Stage.create(try std.fmt.bufPrint(&buffer, "a sun along {d} {d} {d}, {d} m, {d} cascades", .{ direction[0], direction[1], direction[2], distance, cascades }), .{});
            defer stage.destroy();
            _ = try stage.environment(.{ .shadow_quality = .medium });
            _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 30, 0.5, 30 });
            for (0..9) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 3)) * 2.5 - 2.5, 0.6, @as(f32, @floatFromInt(index / 3)) * 2.5 - 2.5 }, .{ 0.8, 1.2, 0.8 });
            const sun = try stage.sunlight(direction, cascades);
            stage.light(sun).shadow_distance = distance;
            for (0..10) |step| {
                const along = @as(f32, @floatFromInt(step)) * 0.7;
                stage.look(.{ along, 6, 9 - along }, .{ along, 0, -along });
                try stage.frame("the camera walks", .close);
            }
            // A jump, and back again.
            stage.look(.{ 400, 6, 409 }, .{ 400, 0, 400 });
            try stage.frame("far away", .close);
            stage.look(.{ 0, 6, 9 }, .{ 0, 0, 0 });
            try stage.frame("back", .close);
            right = stage.told() and right;
        }
    };
    try held(right);
}

test "things of no size, turned inside out or nowhere" {
    const stage = try Stage.create("odd things", .{});
    defer stage.destroy();
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 16, 0.5, 16 });
    var things: [6]Entity = undefined;
    for (&things, 0..) |*one, index| one.* = try stage.thing(if (index % 2 == 0) "cube" else "sphere", .{ @as(f32, @floatFromInt(index)) * 1.6 - 4, 0.8, 0 }, .{ 0.8, 1.2, 0.8 });
    _ = try stage.sunlight(.{ 0.4, -1, -0.3 }, 1);
    _ = try stage.lamp(.point, .{ 0.4, 4, 2 }, 20, 12);
    try stage.frame("before", .same);
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    stage.place(things[0]).scale = math.vec3(0, 1, 1);
    stage.place(things[1]).scale = math.vec3(-1, 1, 1);
    try stage.frame("one flat, one mirrored", .same);
    stage.place(things[2]).position = math.vec3(nan, 0, 0);
    try stage.frame("one is nowhere", .same);
    stage.place(things[3]).position = math.vec3(inf, 0, 0);
    stage.place(things[4]).scale = math.vec3(nan, 1, 1);
    try stage.frame("one without end", .same);
    for (0..at_rest) |_| try stage.frame("they rest", .same);
    for (things, 0..) |one, index| stage.place(one).* = .{ .position = math.vec3(@as(f32, @floatFromInt(index)) * 1.6 - 4, 1.2, 0.5) };
    try stage.frame("all is well again", .same);
    for (0..at_rest) |_| try stage.frame("and stays so", .same);
    try held(stage.told());
}

test "thousands of things that change in one frame have their shadows" {
    const stage = try Stage.create("thousands at once", .{});
    defer stage.destroy();
    // More than the list of changes holds, in some twenty groups of casters.
    const things = try allocator.alloc(Entity, 5000);
    defer allocator.free(things);
    const floor = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
    for (things, 0..) |*one, index| one.* = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 100)) * 0.18 - 9, 0.15, @as(f32, @floatFromInt(index / 100)) * 0.3 - 9 }, .{ 0.08, 0.3, 0.08 });
    _ = try stage.sunlight(.{ 0.6, -1, -0.3 }, 1);
    const lamp = try stage.lamp(.point, .{ 1, 3, 1 }, 10, 9);
    for (0..2) |_| try stage.frame("before", .same);
    for (things) |one| stage.drawn(one).setMesh("torus");
    for (0..2) |_| try stage.frame("all have another mesh", .same);
    for (things, 0..) |one, index| if (index % 2 == 0) stage.current().destroyEntity(one);
    for (0..2) |_| try stage.frame("half of them go", .same);
    for (things, 0..) |*one, index| if (index % 2 == 0) {
        one.* = try stage.thing("cone", .{ @as(f32, @floatFromInt(index % 100)) * 0.18 - 9, 0.15, @as(f32, @floatFromInt(index / 100)) * 0.3 - 9 }, .{ 0.1, 0.4, 0.1 });
    };
    for (0..2) |_| try stage.frame("as many come", .same);
    try stage.rest(at_rest);
    // As a game does that keeps its player near the origin.
    for ([_]f32{ 1000, -1000 }) |by| {
        for (things) |one| stage.place(one).position[0] += by;
        for ([_]Entity{ floor, lamp }) |one| stage.place(one).position[0] += by;
        const at: f32 = if (by > 0) by else 0;
        stage.look(.{ at, 6, 9 }, .{ at, 0, 0 });
        for (0..2) |_| try stage.frame("the whole world is moved", .close);
        try stage.rest(at_rest);
        try stage.frame("and rests", .close);
    }
    try held(stage.told());
}

test "two cameras take turns" {
    const stage = try Stage.create("two cameras", .{});
    defer stage.destroy();
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
    for (0..25) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 5)) * 3 - 6, 0.6, @as(f32, @floatFromInt(index / 5)) * 3 - 6 }, .{ 0.8, 1.2, 0.8 });
    _ = try stage.sunlight(.{ 0.4, -1, -0.3 }, 2);
    _ = try stage.lamp(.point, .{ 1, 3, 1 }, 20, 12);
    for (0..8) |turn| {
        const side: f32 = if (turn % 2 == 0) 1 else -1;
        stage.look(.{ side * 25, 6, side * 9 }, .{ side * 8, 0, 0 });
        const before = stage.passes();
        try stage.frame("a turn", .close);
        say("two cameras, turn {d}: {d} passes", .{ turn, stage.passes() - before });
    }
    try held(stage.told());
}

test "whatever is done to things that stand still, their shadows are what they should be" {
    var right = true;
    for (0..seeds) |seed| right = try anything(seed, .anew, asItIs) and right;
    try held(right);
}

const Edit = enum { mesh, mesh_twice, replace, replace_later, move, stretch, hide, show, casts, material, holes, glass, unlit, own_shader, solid, parent, unparent, remove, add, lamp_range, lamp_colour, lamp_off, lamp_on, lamp_other, lamp_new, cone, soft, sun_turn, sun_off, sun_on, cascades, quality, memory, lod, unlod, probe, unprobe };

const shapes = [_][]const u8{ "cube", "sphere", "cylinder", "cone", "torus" };

fn asItIs(_: *Stage, _: *components.Environment) void {}

/// Seventy rounds of one to three things done to a small world, each looked at in the frame it
/// is done, in the one after, and mostly at rest. `prepare` may change what the world asks for.
pub fn anything(seed: u64, against: @FieldType(Options, "against"), comptime prepare: fn (*Stage, *components.Environment) void) !bool {
    var generator = std.Random.DefaultPrng.init(0x5eed0 + seed);
    const random = generator.random();
    var buffer: [64]u8 = undefined;
    const stage = try Stage.create(try std.fmt.bufPrint(&buffer, "anything {t} {d}", .{ against, seed }), .{ .against = against, .width = 160, .height = 120 });
    defer stage.destroy();
    // A picture with holes, for a cut-off.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shaders/own.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(0.6, 0.5, 0.2, 1.0);\n}\n" });
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |pixel| pixels[pixel * 4 ..][0..4].* = .{ 250, 250, 250, if ((pixel % 16 / 4 + pixel / 64) % 2 == 0) 255 else 90 };
    const holed = try png.encodeRgba(allocator, 16, 16, &pixels);
    defer allocator.free(holed);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/holes.png", .data = holed });
    for (&stage.renderers) |*renderer| {
        renderer.setInstance(stage.device.instance);
        renderer.setAssetRoot(root);
        // Some maps have a second picture of what stands still.
        renderer.shadow_maps.worth_a_back = 200;
    }
    // Every other world changes how the sun's maps are laid out as well: then edges lie elsewhere.
    const fitted = seed % 2 == 1;
    const sky = try stage.environment(.{ .shadow_quality = .low });
    prepare(stage, stage.settings(sky));
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 14, 0.5, 14 });
    const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, if (fitted) 3 else 1);
    var lamps: std.ArrayList(Entity) = .empty;
    defer lamps.deinit(allocator);
    try lamps.append(allocator, try stage.lamp(.point, .{ -2.5, 3, 0.5 }, 14, 9));
    try lamps.append(allocator, try stage.lamp(.spot, .{ 2.5, 4, 0.5 }, 30, 10));
    var things: std.ArrayList(Entity) = .empty;
    defer things.deinit(allocator);
    for (0..16) |index| try things.append(allocator, try stage.thing(shapes[index % 5 / 2], .{ @as(f32, @floatFromInt(index % 4)) * 2 - 3, 0.7, @as(f32, @floatFromInt(index / 4)) * 1.8 - 3 }, .{ 0.7, 0.9, 0.7 }));
    try stage.frame("the first", .same);
    var words: std.Io.Writer.Allocating = .init(allocator);
    defer words.deinit();
    for (0..70) |round| {
        words.clearRetainingCapacity();
        var laid_out = false;
        for (0..1 + random.uintLessThan(usize, 3)) |_| {
            const world = stage.current();
            const edit = random.enumValue(Edit);
            const at = random.uintLessThan(usize, things.items.len);
            const one = things.items[at];
            const bulb = lamps.items[random.uintLessThan(usize, lamps.items.len)];
            const shape = shapes[random.uintLessThan(usize, shapes.len)];
            try words.writer.print(" {t}", .{edit});
            switch (edit) {
                .mesh => stage.drawn(one).setMesh(shape),
                .mesh_twice => for (0..2) |_| stage.drawn(things.items[random.uintLessThan(usize, things.items.len)]).setMesh(shapes[random.uintLessThan(usize, 2)]),
                .replace => {
                    const where = stage.place(one).*;
                    const other = try stage.thing(shape, .{ 0, 0, 0 }, .{ 1, 1, 1 });
                    stage.place(other).* = where;
                    world.destroyEntity(one);
                    things.items[at] = other;
                },
                .replace_later => {
                    const where = stage.place(one).*;
                    world.destroyEntity(one);
                    const other = try stage.thing(shape, .{ 0, 0, 0 }, .{ 1, 1, 1 });
                    stage.place(other).* = where;
                    things.items[at] = other;
                },
                .move => stage.place(one).position = math.vec3(random.float(f32) * 7 - 3.5, 0.3 + random.float(f32) * 2, random.float(f32) * 7 - 3.5),
                .stretch => stage.place(one).scale = math.vec3(0.3 + random.float(f32), 0.3 + random.float(f32), 0.3 + random.float(f32)),
                .hide => stage.drawn(one).visible = false,
                .show => for (things.items) |each| {
                    stage.drawn(each).visible = true;
                    stage.drawn(each).cast_shadows = true;
                },
                .casts => stage.drawn(one).cast_shadows = !stage.drawn(one).cast_shadows,
                .material => stage.drawn(one).setMaterial(([_][]const u8{ "white", "blue", "metal" })[random.uintLessThan(usize, 3)]),
                .holes => {
                    var cut = components.MaterialComponent{ .alpha_mode = .cutout, .double_sided = random.boolean(), .alpha_cutoff = if (random.boolean()) 0.5 else 0.2 };
                    cut.setBaseColorTexture("assets/holes.png");
                    try world.setComponent(one, components.MaterialComponent, cut);
                },
                .glass => try world.setComponent(one, components.MaterialComponent, .{ .alpha = 0.5 }),
                .unlit => try world.setComponent(one, components.MaterialComponent, .{ .unlit = true }),
                .own_shader => {
                    var own = components.MaterialComponent{};
                    own.setShader("assets/shaders/own.wgsl");
                    try world.setComponent(one, components.MaterialComponent, own);
                },
                .solid => world.removeComponent(one, components.MaterialComponent),
                .parent => {
                    const other = things.items[random.uintLessThan(usize, things.items.len)];
                    // Not under its own child.
                    if (other != one and world.getParent(other) == null and world.getChildren(one) == null) world.setParent(one, other) catch {};
                },
                .unparent => world.clearParent(one),
                .remove => if (things.items.len > 8 and world.getChildren(one) == null) {
                    world.destroyEntity(one);
                    _ = things.swapRemove(at);
                },
                .add => if (things.items.len < 24) try things.append(allocator, try stage.thing(shape, .{ random.float(f32) * 7 - 3.5, 0.6, random.float(f32) * 7 - 3.5 }, .{ 0.8, 1, 0.8 })),
                .lamp_range => stage.light(bulb).range = 5 + random.float(f32) * 6,
                .lamp_colour => {
                    stage.light(bulb).color = .{ random.float(f32), random.float(f32), 1, 1 };
                    stage.light(bulb).intensity = 8 + random.float(f32) * 20;
                },
                .lamp_off => stage.light(bulb).cast_shadows = false,
                .lamp_on => for (lamps.items) |each| {
                    stage.light(each).cast_shadows = true;
                },
                .lamp_other => stage.light(bulb).kind = if (stage.light(bulb).kind == .point) .spot else .point,
                .lamp_new => {
                    // One goes and another comes within the frame, at its place.
                    const where = stage.place(bulb).position;
                    const other = try stage.lamp(if (random.boolean()) .point else .spot, .{ where[0], where[1], where[2] }, 16, 6 + random.float(f32) * 4);
                    world.destroyEntity(bulb);
                    for (lamps.items) |*each| if (each.* == bulb) {
                        each.* = other;
                    };
                },
                .cone => stage.light(bulb).outer_cone = 20 + random.float(f32) * 50,
                .soft => stage.light(bulb).shadow_softness = if (random.boolean()) 0.2 else 0,
                .sun_turn => {
                    stage.place(sun).rotation = rotationToward(math.vec3(random.float(f32) - 0.5, -1, random.float(f32) - 0.5));
                    laid_out = true;
                },
                .sun_off => stage.light(sun).cast_shadows = false,
                .sun_on => stage.light(sun).cast_shadows = true,
                .cascades => if (fitted) {
                    stage.light(sun).shadow_cascades = 1 + random.uintLessThan(u32, 4);
                    laid_out = true;
                },
                .quality => if (fitted) {
                    stage.settings(sky).shadow_quality = if (random.boolean()) .low else .medium;
                    laid_out = true;
                },
                .memory => stage.settings(sky).shadow_memory = if (random.boolean()) 0 else 128,
                .lod => {
                    var steps = components.Lod{ .distance1 = 7 + random.float(f32) * 5 };
                    steps.setMesh1(shape);
                    try world.setComponent(one, components.Lod, steps);
                },
                .unlod => world.removeComponent(one, components.Lod),
                .probe => try world.setComponent(one, components.ReflectionProbe, .{ .size = @splat(2 + random.float(f32) * 5), .resolution = 16 }),
                .unprobe => world.removeComponent(one, components.ReflectionProbe),
            }
        }
        if (fitted and random.uintLessThan(u32, 5) == 0) {
            const along = random.float(f32) * 8 - 4;
            stage.look(.{ along, 6, 9 }, .{ along * 0.6, 0, 0 });
        }
        const how: How = if (fitted) .close else .same;
        const before = stage.wrong;
        try stage.frame(words.written(), how);
        try stage.frame("the frame after", how);
        // Four times of five it all comes to rest before the next.
        if (random.uintLessThan(u32, 5) > 0) {
            try stage.rest(at_rest);
            try stage.frame("at rest", how);
        }
        if (stage.wrong > before and stage.wrong <= 3) std.debug.print("[shadows] that was round {d} of seed {d}, after{s}{s}\n", .{ round, seed, words.written(), if (laid_out) " (laid out anew)" else "" });
        // What is wrong once is wrong until it is drawn again: one is enough.
        if (stage.wrong > 6) break;
    }
    return stage.told();
}
