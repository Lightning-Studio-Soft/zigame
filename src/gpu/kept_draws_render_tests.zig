//! **A frame drawn from the kept draws is the frame drawn without them**
//! (docs/RENDERING.md → "Kept draws"). Two renderers draw one world: one keeps
//! its draws, the other (`keep_draws` false) collects every one every frame.
//! After every change a kept draw can be made from, one at a time, over a
//! flight, and over random edits, the two pictures are the same bytes, the two
//! lists of draws the same draws, and `frameStats` the same numbers; and a frame
//! before which nothing changed makes nothing again.
const std = @import("std");
const headless = @import("headless.zig");
const gpu_errors = @import("gpu_errors.zig");
const compare = @import("../image/compare.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const detail_choice = @import("detail_choice.zig");
const kept_gather = @import("kept_gather.zig");
const kept_hide = @import("kept_hide.zig");
const world_hiding = @import("world_hiding.zig");
const forward = @import("forward_pipeline.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const fixtures = @import("../assets/fixtures.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const shown_shapes = @import("../animation/shown_shapes.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const dense_models = @import("../harness/dense_models.zig");
const moved_panes = @import("moved_panes.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const EntityCamera = world_renderer.EntityCamera;
const WorldRenderer = world_renderer.WorldRenderer;

pub const width: u32 = 160;
pub const height: u32 = 120;

const clear = [4]u8{ 0, 0, 0, 0 };
const red = [4]u8{ 220, 30, 30, 255 };
const white = [4]u8{ 240, 240, 240, 255 };
const blue = [4]u8{ 30, 40, 220, 255 };

/// How the renderer that keeps its draws lays them out.
pub const Way = enum {
    /// On the CPU.
    here,
    /// On the GPU, however few there are.
    gpu,
    /// On the GPU, and what others hide is left out (docs/RENDERING.md → "What
    /// hides what").
    hiding,
    /// Both keep their draws and their shadow maps; one draws the maps only
    /// where something changed, the other whole every frame (docs/RENDERING.md
    /// → "Kept shadow maps").
    shadows,

    pub const all = [_]Way{ .here, .gpu, .hiding, .shadows };
    /// Those that lay the draws out differently: whose motion is asked for, say.
    pub const layouts = [_]Way{ .here, .gpu, .hiding };

    /// Have `renderer` lay its draws out so.
    pub fn take(self: Way, renderer: *WorldRenderer) void {
        if (self != .here) renderer.kept.gather_from = 1;
        renderer.hiding.mode = if (self == .hiding) .always else .never;
    }
};

/// One world, and a renderer for each of the two ways to draw it: keeping, and
/// collecting everything anew.
pub const Pair = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    device: *headless.HeadlessDevice,
    world: World,
    /// `[0]` keeps its draws.
    renderers: [2]WorldRenderer,
    targets: [2]world_renderer.ColorTarget,
    view: EntityCamera = .lookingAt(.{ 0, 5, 14, 1 }, .{ 0, 1, 0, 1 }),
    time: f32 = 0,
    /// What the project asks of both: with a `resolution` the picture is drawn
    /// smaller, or rebuilt over time from what moved by itself.
    settings: rendering_settings.Settings = .{},
    /// The last frame's picture.
    last: []u8,
    way: Way,
    /// A GPU error comes before each renderer's next frames, and drops the
    /// first thing they submit (`gpu_errors.zig`).
    fails: bool = false,
    /// The large pictures have levels that come and go (`stream`). Every frame
    /// is one of a film then, which waits for the levels it shows.
    streams: bool = false,
    /// The next frame is a window's: it draws what its disk brought by now, and
    /// only what each asks for is held to the other.
    hasty: bool = false,
    /// The next frame is a picture somebody asks for, of its moment alone.
    asked: bool = false,
    /// Its pictures have reflections in screen space: a software renderer comes to a few pixels of them a level apart when the draws are
    /// laid out another way. A graphics card does not.
    mirrors: bool = false,

    pub fn create(way: Way) !*Pair {
        const device = try headless.sharedDevice();
        const pair = try allocator.create(Pair);
        errdefer allocator.destroy(pair);
        pair.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .device = device,
            .world = World.init(allocator),
            .renderers = undefined,
            .targets = undefined,
            .last = try allocator.alloc(u8, 0),
            .way = way,
        };
        pair.root_len = try pair.tmp.dir.realPath(std.testing.io, &pair.root_buffer);
        for ([_][]const u8{ "assets/materials", "assets/shaders", "other/assets" }) |path| try pair.tmp.dir.createDirPath(std.testing.io, path);
        for (&pair.renderers, &pair.targets) |*renderer, *target| {
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            renderer.setInstance(device.instance);
            renderer.setAssetRoot(pair.root());
            // Detail levels, all of them made before the first frame.
            renderer.setAssetUse(.measured);
            target.* = try .create(device.device, width, height);
        }
        const by_shadow = way == .shadows;
        pair.renderers[1].keep_draws = by_shadow;
        pair.renderers[1].shadow_maps.whole = true;
        for (&pair.renderers) |*renderer| renderer.keep_shadow_maps = by_shadow;
        // Some maps have a second picture of what stands still, some don't.
        pair.renderers[0].shadow_maps.worth_a_back = 20;
        way.take(&pair.renderers[0]);
        return pair;
    }

    pub fn destroy(self: *Pair) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        for (&self.targets) |*target| target.deinit();
        self.world.deinit();
        self.tmp.cleanup();
        allocator.free(self.last);
        allocator.destroy(self);
    }

    /// Large pictures have the levels they show from now on, within `megabytes`.
    pub fn stream(self: *Pair, megabytes: u32) void {
        self.streams = true;
        for (&self.renderers) |*renderer| {
            renderer.assets.clear();
            renderer.assets.setTextures(.cook);
        }
        self.settings.textures = .{ .budget_mb = megabytes };
    }

    fn root(self: *const Pair) []const u8 {
        return self.root_buffer[0..self.root_len];
    }

    pub fn write(self: *Pair, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    pub fn checker(self: *Pair, path: []const u8, first: [4]u8, second: [4]u8) !void {
        const bytes = try fixtures.checkerPng(allocator, 4, 8, first, second);
        defer allocator.free(bytes);
        try self.write(path, bytes);
    }

    /// A file changed on disk, as the project watcher tells it.
    pub fn edited(self: *Pair, path: []const u8) void {
        for (&self.renderers) |*renderer| renderer.invalidateAsset(path);
    }

    pub fn kept(self: *Pair) *WorldRenderer {
        return &self.renderers[0];
    }

    /// What the last frame hid.
    pub fn hidden(self: *Pair) kept_hide.Hidden {
        world_hiding.hearHidden(self.kept(), true);
        return self.kept().hiding.hidden;
    }

    /// Draw the world both ways and hold one to the other. Whether the picture
    /// is another than the last.
    pub fn frame(self: *Pair, what: []const u8) !bool {
        var pictures: [2][]u8 = undefined;
        for (&self.renderers, &self.targets, &pictures) |*renderer, *target, *picture| {
            if (self.fails) gpu_errors.report("validation", "one a test makes");
            // The light has to be the same for both, not right: a few rounds do, and one where a software card
            // follows their rays for minutes.
            renderer.bounced.rounds = if (self.device.software) 1 else 3;
            if (self.streams) {
                renderer.readback = !self.hasty;
                renderer.film = !self.asked;
            }
            try renderer.renderWithSettings(&self.world, self.view.camera(), target, self.time, self.settings);
            picture.* = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
        }
        defer allocator.free(pictures[1]);
        const changed = !std.mem.eql(u8, pictures[0], self.last);
        allocator.free(self.last);
        self.last = pictures[0];
        errdefer std.debug.print("\n[kept draws] {s}\n", .{what});
        // A program's own keeps nothing of a world it has not drawn twice.
        try expect(self.renderers[0].kept.ready or self.renderers[0].kept.patient);
        try expect(self.way == .shadows or !self.renderers[1].kept.ready);
        try expectSameDraws(&self.renderers[0], &self.renderers[1]);
        try expectSameMarks(&self.renderers[0], &self.renderers[1]);
        try expectSameMotion(&self.renderers[0], &self.renderers[1]);
        var counted = self.renderers[0].frameStats();
        // All but what the GPU left out of it.
        counted.hidden = .{};
        if (self.streams) {
            // And how far ahead of what is shown the disk got.
            counted.texture_bytes = self.renderers[1].frameStats().texture_bytes;
            counted.textures = self.renderers[1].frameStats().textures;
            try self.expectAsked();
            if (self.hasty or self.isShort()) return changed;
        }
        try std.testing.expectEqualDeep(self.renderers[1].frameStats(), counted);
        const redraw = compare.compareRedraw(pictures[0], pictures[1]);
        if (self.mirrors and self.device.software and redraw.worst <= 1 and redraw.differing <= 8) return changed;
        try reference_picture.expectExact(self.device.repeats, pictures[0], pictures[1]);
        return changed;
    }

    /// Where there is no room for all that is shown, which of it goes without
    /// hangs on what was there before.
    fn isShort(self: *const Pair) bool {
        for (&self.renderers) |*renderer| if (renderer.assets.stream) |levels| if (levels.numbers().short > 0) return true;
        return false;
    }

    /// Of no picture that is shown the stream has less from the kept draws than
    /// all of them would ask for, but for what they are late
    /// (`world_textures.askInTurn`). What one asked for as the eye came nearer
    /// need not be asked again in the next frame: the stream goes by it for a
    /// while (`texture_stream.patience`).
    fn expectAsked(self: *Pair) !void {
        const every = self.renderers[1].assets.stream orelse return;
        const kept_ones = self.renderers[0].assets.stream orelse return error.NothingStreamed;
        if (!every.asking or !kept_ones.asking) return;
        // By what it is read as: one file can be a colour here and a height there.
        for (self.renderers[1].assets.textureMaps(), self.renderers[0].assets.textureMaps()) |all, held| {
            var entries = all.iterator();
            while (entries.next()) |entry| {
                const record = (entry.value_ptr.* orelse continue).stream orelse continue;
                const wanted = record.needed();
                if (wanted.cover == 0) continue;
                const same = (held.get(entry.key_ptr.*) orelse return error.NotLoaded) orelse return error.NotLoaded;
                const heard = same.stream orelse return error.NotStreamed;
                const asked = heard.needed();
                const goes_by = kept_ones.items.items[heard.index].need;
                if (asked.cover > 0 and @min(asked.level, @as(f32, @floatFromInt(goes_by))) <= wanted.level + 0.45) continue;
                std.debug.print("\n[kept draws] of {s} kept draws ask for level {d:.3} with {d:.4} of the picture, and the stream goes by {d}; all of them ask for {d:.3} with {d:.4}\n", .{ record.key, asked.level, asked.cover, goes_by, wanted.level, wanted.cover });
                return error.AsksForLess;
            }
        }
    }

    /// Two frames nothing changes between: the second makes and moves nothing.
    pub fn settle(self: *Pair) !void {
        _ = try self.frame("settling");
        const made = self.kept().kept.made;
        const moved = self.kept().kept.moved;
        _ = try self.frame("a still frame");
        try expectEqual(made, self.kept().kept.made);
        try expectEqual(moved, self.kept().kept.moved);
    }

    pub fn mesh(self: *Pair, name: []const u8, material: []const u8, transform: Transform) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, transform);
        var renderer = components.MeshRenderer{};
        renderer.setMesh(name);
        renderer.setMaterial(material);
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    pub fn wear(self: *Pair, entity: Entity, material: components.MaterialComponent) !void {
        try self.world.setComponent(entity, components.MaterialComponent, material);
    }

    pub fn renderer_of(self: *Pair, entity: Entity) *components.MeshRenderer {
        return self.world.getComponentMut(entity, components.MeshRenderer).?;
    }

    pub fn at(self: *Pair, entity: Entity) *Transform {
        return self.world.getComponentMut(entity, Transform).?;
    }
};

/// The same draws in the same order, whatever their buffers are called; and
/// where the CPU laid both out, the same instances.
fn expectSameDraws(kept: *const WorldRenderer, plain: *const WorldRenderer) !void {
    errdefer for ([_]*const WorldRenderer{ plain, kept }, [_][]const u8{ "collected anew", "kept" }) |renderer, name| {
        std.debug.print("\n[kept draws] {s}:\n", .{name});
        for (renderer.draws.items) |draw| std.debug.print("  {d} vertices {d} indices x {d}{s}{s}{s}{s}{s}{s}\n", .{
            draw.vertex_count,
            draw.index_count,
            draw.instance_count,
            if (draw.translucent) " blended" else "",
            if (draw.shadow_only) " shadow alone" else if (draw.cast_shadows) "" else " no shadow",
            if (draw.toon) " toon" else "",
            if (draw.holes) " holes" else "",
            if (draw.scene_bind_group != null) " probe" else "",
            if (draw.skin_vertex_buffer != null) " skinned" else "",
        });
    };
    // What is drawn for its shadow alone, kept shadow maps take from the table.
    const of_picture = kept.shadow_maps.choosing;
    var lists: [2]std.ArrayList(forward.DrawCommand) = @splat(.empty);
    defer for (&lists) |*list| list.deinit(allocator);
    for (&lists, [_]*const WorldRenderer{ plain, kept }) |*list, renderer| for (renderer.draws.items) |draw| {
        if (!of_picture or !draw.shadow_only) try list.append(allocator, draw);
    };
    try expectEqual(lists[0].items.len, lists[1].items.len);
    if (!of_picture) try expectEqual(plain.opaque_count, kept.opaque_count);
    for (lists[0].items, lists[1].items) |left, right| {
        inline for (.{ "vertex_count", "index_count", "instance_count", "cast_shadows", "shadow_only", "translucent", "double_sided", "toon", "holes", "alpha_cutoff", "occlusion_map", "roughness_map", "joint_offset" }) |field| {
            try expectEqual(@field(left, field), @field(right, field));
        }
        try expect(left.layers.eql(right.layers));
        inline for (.{ "custom", "skin_vertex_buffer", "uv_pair_buffer", "scene_bind_group", "layer_textures", "ground" }) |field| {
            try expectEqual(@field(left, field) == null, @field(right, field) == null);
        }
        if (right.instance_buffer != kept.instance_buffer or left.indirect != null) continue;
        const wanted = plain.instances.items[left.instance_offset..][0..left.instance_count];
        const found = kept.instances.items[right.instance_offset..][0..right.instance_count];
        for (wanted, found) |one, other| {
            var same = other;
            // Which entry of the frame's own table: the pictures say whether it is the right one.
            if (one.flags[3] > 0 and other.flags[3] > 0) same.flags[3] = one.flags[3];
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&one), std.mem.asBytes(&same));
        }
    }
}

/// The decals of both have to know the same meshes, each where it is and whose.
fn expectSameMarks(kept: *const WorldRenderer, plain: *const WorldRenderer) !void {
    var sums = [2]u64{ 0, 0 };
    for ([_]*const WorldRenderer{ kept, plain }, &sums) |renderer, *sum| for (renderer.decal_marks.list.items) |mark| {
        var hash = std.hash.Wyhash.init(mark.receiver);
        hash.update(std.mem.asBytes(&renderer.decal_marks.instanceOf(&renderer.kept.table, mark).modelMatrix()));
        sum.* +%= hash.final();
    };
    try expectEqual(plain.decal_marks.list.items.len, kept.decal_marks.list.items.len);
    try expectEqual(sums[1], sums[0]);
}

/// The same things moved by themselves, from the same places to the same places,
/// in the order they are drawn in. In 1.0's motion vectors every instance is
/// drawn, and the pictures alone say where each came from.
fn expectSameMotion(kept: *const WorldRenderer, plain: *const WorldRenderer) !void {
    try expectEqual(plain.velocity_frame, kept.velocity_frame);
    if (!plain.velocity_frame) return;
    // Those one sees through have no motion vectors, and are told apart. No order
    // among them says anything.
    try expectEqual(plain.moved_panes.items.len, kept.moved_panes.items.len);
    for (plain.moved_panes.items) |pane| {
        try expectEqual(timesIn(plain.moved_panes.items, pane), timesIn(kept.moved_panes.items, pane));
    }
    if (!plain.follows_all) return;
    const wanted = plain.velocity.?.moved.items;
    const found = kept.velocity.?.moved.items;
    errdefer for ([_]@TypeOf(wanted){ wanted, found }, [_][]const u8{ "collected anew", "kept" }) |all, name| {
        std.debug.print("\n[kept draws] {s}, what moved:\n", .{name});
        for (all) |*one| std.debug.print("  {any} from {any}\n", .{ one.model[12..15].*, one.before[12..15].* });
    };
    try expectEqual(wanted.len, found.len);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(wanted), std.mem.sliceAsBytes(found));
}

fn timesIn(panes: []const moved_panes.Pane, wanted: moved_panes.Pane) usize {
    var times: usize = 0;
    for (panes) |pane| times += @intFromBool(std.meta.eql(pane, wanted));
    return times;
}

/// A file of each kind a draw is made from.
pub fn writeFiles(pair: *Pair) !void {
    try pair.checker("assets/tiles.png", red, white);
    try pair.checker("assets/leaf.png", clear, .{ 40, 200, 60, 255 });
    try pair.write("assets/materials/clay.json", "{\"base_color\":[0.8,0.35,0.2,1],\"roughness\":0.8}");
    try pair.write("assets/shaders/stripes.wgsl", toon_fixtures.stripes_wgsl);
    inline for (.{ .{ "assets/two.gltf", fixtures.twoNodeGltf }, .{ "assets/walker.glb", anim_fixtures.walkerGlb }, .{ "assets/morph.glb", anim_fixtures.morphGlb } }) |file| {
        const bytes = try file[1](allocator);
        defer allocator.free(bytes);
        try pair.write(file[0], bytes);
    }
    // Shapes past the 64th, enough to move for the card to do it.
    const face = try face_fixture.glb(allocator, .{ .skinned = false });
    defer allocator.free(face);
    try pair.write("assets/face.glb", face);
    const looks = try material_fixture.glb(allocator, .{
        .materials = "{\"pbrMetallicRoughness\":{\"baseColorFactor\":[1,0.2,0.1,1]}},{\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.1,0.3,1,1]}}",
        .head = "\"extensions\":{\"KHR_materials_variants\":{\"variants\":[{\"name\":\"Day\"},{\"name\":\"Night\"}]}},",
        .primitive = ",\"extensions\":{\"KHR_materials_variants\":{\"mappings\":[{\"material\":1,\"variants\":[1]}]}}",
    });
    defer allocator.free(looks);
    try pair.write("assets/looks.glb", looks);
    // With detail levels.
    for (dense_models.models) |entry| if (entry.family == .statue) {
        const bytes = try dense_models.glb(allocator, entry, 16);
        defer allocator.free(bytes);
        return pair.write("assets/statue.glb", bytes);
    };
}

/// Something of everything a draw can be, close enough together to be seen.
pub const Stage = struct {
    sun: Entity,
    floor: Entity,
    crate: Entity,
    arm: Entity,
    hand: Entity,
    tiled: Entity,
    filed: Entity,
    pane: Entity,
    leaf: Entity,
    toon: Entity,
    coated: Entity,
    shader: Entity,
    pair: Entity,
    statue: Entity,
    walker: Entity,
    quad: Entity,
    face: Entity,
    looks: Entity,
    stepped: Entity,
    wall: Entity,
    behind: Entity,

    pub fn build(pair: *Pair) !Stage {
        try writeFiles(pair);
        const world = &pair.world;
        var stage: Stage = undefined;
        stage.sun = try world.createNamedEntity("Sun");
        try world.setComponent(stage.sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
        try world.setComponent(stage.sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
        const lamp = try world.createNamedEntity("Lamp");
        try world.setComponent(lamp, Transform, Transform.ident.translate(.{ 3, 4, 3, 0 }));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 20, .range = 14 });
        stage.floor = try pair.mesh("plane", "ground", Transform.ident.withScale(3));
        // Three colours turn about, in front of the camera, beside it and behind.
        for (0..24) |index| {
            const column: f32 = @floatFromInt(index % 8);
            const line: f32 = @floatFromInt(index / 8);
            _ = try pair.mesh(if (index % 5 == 0) "sphere" else "cube", ([_][]const u8{ "blue", "orange", "green" })[index % 3], Transform.ident.withScale(0.6).translate(.{ column * 3 - 10.5, 0.4, line * 9 - 6, 0 }));
        }
        stage.crate = try pair.mesh("cube", "#c08040", Transform.ident.translate(.{ -3, 0.6, 4, 0 }));
        stage.arm = try world.createEntity();
        try world.setComponent(stage.arm, Transform, Transform.ident.translate(.{ 3, 1, 4, 0 }));
        stage.hand = try pair.mesh("cone", "gold", Transform.ident.withScale(0.7).translate(.{ 0.8, 0.4, 0, 0 }));
        try world.setParent(stage.hand, stage.arm);
        stage.tiled = try pair.mesh("cube", "assets/tiles.png", Transform.ident.translate(.{ -1, 0.6, 3, 0 }));
        stage.filed = try pair.mesh("sphere", "assets/materials/clay.json", Transform.ident.translate(.{ 1, 0.6, 3, 0 }));
        stage.pane = try pair.mesh("cube", "blue", Transform.ident.withScale(0.9).translate(.{ 0, 1, 6, 0 }));
        try pair.wear(stage.pane, .{ .alpha = 0.4 });
        stage.leaf = try pair.mesh("plane", "", Transform.ident.withScale(0.1).withRotation(math.vec3_right, math.toRadians(90)).translate(.{ -5, 1.2, 4, 0 }));
        var cut = components.MaterialComponent{ .alpha_mode = .cutout, .double_sided = true };
        cut.setBaseColorTexture("assets/leaf.png");
        try pair.wear(stage.leaf, cut);
        stage.toon = try pair.mesh("sphere", "red", Transform.ident.translate(.{ 5, 0.7, 4, 0 }));
        try pair.wear(stage.toon, .{ .model = .toon, .rim_width = 0.4 });
        stage.coated = try pair.mesh("sphere", "red", Transform.ident.translate(.{ -5, 0.7, 1, 0 }));
        try pair.wear(stage.coated, .{ .clearcoat = 1, .clearcoat_roughness = 0.2, .roughness = 0.9 });
        stage.shader = try pair.mesh("cube", "", Transform.ident.translate(.{ 5, 0.7, 1, 0 }));
        var custom = components.MaterialComponent{};
        custom.setShader("assets/shaders/stripes.wgsl");
        try pair.wear(stage.shader, custom);
        stage.pair = try pair.mesh("assets/two.gltf", "", Transform.ident.translate(.{ 2, 0.5, 7, 0 }));
        stage.statue = try pair.mesh("assets/statue.glb", "", Transform.ident.withScale(0.8).translate(.{ -2, 0, 7, 0 }));
        stage.walker = try pair.mesh("assets/walker.glb", "", Transform.ident.translate(.{ 0, 0, 8, 0 }));
        stage.quad = try pair.mesh("assets/morph.glb", "", Transform.ident.translate(.{ 3, 0, 7, 0 }));
        stage.face = try pair.mesh("assets/face.glb", "", Transform.ident.translate(.{ 1.2, 0.2, 9, 0 }));
        stage.looks = try pair.mesh("assets/looks.glb", "", Transform.ident.translate(.{ 4.5, 1, 7, 0 }));
        stage.stepped = try pair.mesh("sphere", "white", Transform.ident.translate(.{ -4, 0.7, 7, 0 }));
        var steps = components.Lod{ .distance1 = 12, .cull_distance = 30 };
        steps.setMesh1("cube");
        try world.setComponent(stage.stepped, components.Lod, steps);
        stage.wall = try pair.mesh("cube", "white", .{ .position = .{ 0, 2, -9, 0 }, .scale = .{ 8, 4, 0.4, 0 } });
        try world.setComponent(stage.wall, components.Occluder, .{});
        stage.behind = try pair.mesh("cube", "red", Transform.ident.translate(.{ 0, 1, -11, 0 }));
        return stage;
    }
};

/// One thing a kept draw is made from, changed.
pub const Change = struct {
    name: []const u8,
    make: *const fn (pair: *Pair, stage: *Stage) anyerror!void,
    /// False for what a picture does not show at once.
    shows: bool = true,
};

pub fn expectEach(changes: []const Change, way: Way) !void {
    const pair = try Pair.create(way);
    defer pair.destroy();
    var stage = try Stage.build(pair);
    try pair.settle();
    try expectEqual(way != .here, pair.kept().kept.gather != null);
    for (changes) |change| {
        change.make(pair, &stage) catch |err| {
            std.debug.print("\n[kept draws] {s} did not happen: {s}\n", .{ change.name, @errorName(err) });
            return err;
        };
        const shown = try pair.frame(change.name);
        if (shown != change.shows and change.shows) {
            std.debug.print("\n[kept draws] {s} shows nothing: it proves nothing\n", .{change.name});
            return error.ShowsNothing;
        }
        // And the frame after it, when only the camera's history is new. What
        // is made and moved does not hang on the way: one of them looks.
        if (way == .here) try pair.settle() else _ = try pair.frame("the frame after it");
    }
    if (way == .hiding) try expect(pair.hidden().tested > 0);
}

const world_changes = [_]Change{
    .{ .name = "a transform", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).position[1] = 1.5;
        }
    }.make },
    .{ .name = "a transform turned and stretched", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).* = Transform.ident.withRotation(math.vec3_up, 0.7).withScale(1.4).translate(.{ -3, 1, 4, 0 });
        }
    }.make },
    .{ .name = "an ancestor's transform", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.arm).position[1] = 2;
        }
    }.make },
    .{ .name = "a parent taken away", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.clearParent(stage.hand);
        }
    }.make },
    .{ .name = "another parent", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setParent(stage.hand, stage.crate);
        }
    }.make },
    .{ .name = "a mesh of a model with two nodes moved", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.pair).position[0] = 1;
        }
    }.make },
    .{ .name = "another mesh", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).setMesh("cylinder");
        }
    }.make },
    .{ .name = "a model where a cube was, of more parts", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).setMesh("assets/two.gltf");
        }
    }.make },
    .{ .name = "one part of the model", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).setMesh("cube");
            pair.renderer_of(stage.crate).setMaterial("orange");
        }
    }.make },
    .{ .name = "another of the looks its file has", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.looks).setVariant("Night");
        }
    }.make },
    .{ .name = "every triangle, however far", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const levels = pair.kept().frameStats().triangles;
            pair.renderer_of(stage.statue).detail_levels = false;
            _ = try pair.frame("a statue of every triangle");
            try expect(pair.kept().frameStats().triangles > levels);
        }
    }.make },
    .{ .name = "hidden", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).visible = false;
        }
    }.make },
    .{ .name = "shown again, throwing no shadow", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).visible = true;
            pair.renderer_of(stage.crate).cast_shadows = false;
        }
    }.make },
    .{ .name = "a floor no shadow falls on", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.floor).receive_shadows = false;
        }
    }.make },
    .{ .name = "a material", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.wear(stage.crate, .{ .base_color = .{ 0.2, 0.9, 0.9, 1 }, .metallic = 0.4 });
        }
    }.make },
    .{ .name = "a material that lets light through", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.MaterialComponent).?.alpha = 0.5;
        }
    }.make },
    .{ .name = "a material taken off", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.crate, components.MaterialComponent);
        }
    }.make },
    .{ .name = "another toon look", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.toon, components.MaterialComponent).?.shadow_tint = .{ 0.9, 0.2, 0.2, 1 };
        }
    }.make },
    .{ .name = "a coat of varnish made thinner", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.coated, components.MaterialComponent).?.clearcoat = 0.3;
        }
    }.make },
    .{ .name = "glass, and larger", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.wear(stage.coated, .{ .transmission = 1, .roughness = 0.1, .thickness = 0.5, .attenuation_distance = 0.5, .attenuation_color = .{ 0.2, 0.8, 0.3, 1 } });
            pair.at(stage.coated).scale = .{ 1.5, 1.5, 1.5, 0 };
        }
    }.make },
    .{ .name = "glass that only grew, its depth with it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.coated).scale = .{ 2, 2, 2, 0 };
        }
    }.make },
    .{ .name = "an entity gone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.crate);
        }
    }.make },
    .{ .name = "its id another's", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const born = try pair.mesh("sphere", "gold", Transform.ident.translate(.{ -3, 1, 5, 0 }));
            try expectEqual(stage.crate, born);
        }
    }.make },
    .{ .name = "a MeshRenderer taken off", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.crate, components.MeshRenderer);
        }
    }.make },
    .{ .name = "a Lod's own distance", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.stepped, components.Lod).?.distance1 = 4;
        }
    }.make },
    .{ .name = "a Lod seen from nearer, then hiding its mesh", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.stepped, components.Lod).?.distance1 = 6;
            _ = try pair.frame("a Lod's distance back");
            pair.view = .lookingAt(.{ -4, 2, 11, 1 }, .{ -4, 1, 0, 1 });
            _ = try pair.frame("a Lod from nearer");
            pair.view = .lookingAt(.{ -4, 5, 40, 1 }, .{ -4, 1, 0, 1 });
            _ = try pair.frame("a Lod out of range");
            try expectEqual(1, pair.kept().frameStats().culled.distance);
            pair.view = .lookingAt(.{ 0, 5, 14, 1 }, .{ 0, 1, 0, 1 });
        }
    }.make },
    .{ .name = "a mesh moved out of its Lod's step", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.stepped).position[2] = 10;
        }
    }.make },
    .{ .name = "a Lod taken off", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.stepped).position[2] = 5;
            _ = try pair.frame("a Lod's cube");
            pair.world.removeComponent(stage.stepped, components.Lod);
        }
    }.make },
    .{ .name = "the world as it was, from a snapshot", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var snapshot = try WorldSnapshot.capture(allocator, &pair.world);
            defer snapshot.deinit(allocator);
            pair.at(stage.tiled).position[1] = 3;
            pair.world.destroyEntity(stage.filed);
            _ = try pair.frame("before the snapshot is put back");
            try snapshot.restore(&pair.world);
        }
    }.make },
};

test "kept draws: whatever is done to the world, the picture is the one collected anew" {
    try expectEach(&world_changes, .here);
}

test "kept draws: and so it is when the GPU lays the draws out" {
    try expectEach(&world_changes, .gpu);
}

test "kept draws: and so it is when what others hide is left out" {
    try expectEach(&world_changes, .hiding);
}

const surface_changes = [_]Change{
    .{ .name = "snow on a crate", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.SurfaceWear, .{ .snow = 1 });
        }
    }.make },
    .{ .name = "less of it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.SurfaceWear).?.snow = 0.4;
        }
    }.make },
    .{ .name = "dirt that goes with it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.SurfaceWear, .{ .dirt = 0.6, .patch_size = 0.4, .moves = true });
        }
    }.make },
    .{ .name = "the crate moved, its dirt with it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).* = Transform.ident.withRotation(math.vec3_up, 0.7).translate(.{ -3, 1, 4.5, 0 });
        }
    }.make },
    .{ .name = "clean again", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.crate, components.SurfaceWear);
        }
    }.make },
    .{ .name = "what wears its parent, which has no mesh", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.arm, components.SurfaceWear, .{ .snow = 1, .patch_size = 0.3 });
        }
    }.make },
    .{ .name = "another parent, where the first is", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const other = try pair.world.createEntity();
            try pair.world.setComponent(other, Transform, pair.at(stage.arm).*);
            try pair.world.setParent(stage.hand, other);
        }
    }.make },
    .{ .name = "the first parent again", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setParent(stage.hand, stage.arm);
        }
    }.make },
    .{ .name = "a parent that gets a mesh, and wears it alone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var renderer = components.MeshRenderer{};
            renderer.setMesh("cube");
            renderer.setMaterial("blue");
            try pair.world.setComponent(stage.arm, components.MeshRenderer, renderer);
        }
    }.make },
    .{ .name = "that mesh taken off", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.arm, components.MeshRenderer);
        }
    }.make },
    .{ .name = "wear of its own over its parent's", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.hand, components.SurfaceWear, .{ .moss = 1, .patch_size = 0.3 });
        }
    }.make },
    .{ .name = "its own gone, its parent's there", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.hand, components.SurfaceWear);
        }
    }.make },
    .{
        .name = "a parent that is no more",
        .make = struct {
            fn make(pair: *Pair, stage: *Stage) !void {
                // It is a root then, and stays where it was.
                const place = pair.at(stage.arm).position;
                pair.world.destroyEntity(stage.arm);
                pair.at(stage.hand).position += place * math.Vec{ 1, 1, 1, 0 };
            }
        }.make,
    },
    .{ .name = "a surface with depth", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var deep = components.MaterialComponent{ .base_color = .{ 0.7, 0.6, 0.5, 1 }, .depth = 0.15, .uv_scale = .{ 2, 2, 0, 0 } };
            deep.setHeightTexture("assets/tiles.png");
            try pair.wear(stage.crate, deep);
        }
    }.make },
    .{ .name = "not as deep", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.MaterialComponent).?.depth = 0.05;
        }
    }.make },
    .{ .name = "cut out by its maps", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const deep = pair.world.getComponentMut(stage.crate, components.MaterialComponent).?;
            deep.depth = 0.3;
            deep.depth_cut = true;
        }
    }.make },
    .{ .name = "dust in its joints", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.SurfaceWear, .{ .dust = 0.8, .wetness = 0.3 });
        }
    }.make },
    .{ .name = "maps laid out in the world", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var laid = components.MaterialComponent{ .mapping = .world, .uv_scale = .{ 0.9, 0.9, 0, 0 } };
            laid.setBaseColorTexture("assets/tiles.png");
            try pair.wear(stage.crate, laid);
        }
    }.make },
    .{ .name = "and then on the thing", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.MaterialComponent).?.mapping = .object;
        }
    }.make },
    .{ .name = "which goes, its maps with it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).position[0] += 0.35;
        }
    }.make },
    .{
        .name = "the world's origin elsewhere",
        .make = struct {
            fn make(pair: *Pair, stage: *Stage) !void {
                const crate = pair.world.getComponentMut(stage.crate, components.MaterialComponent).?;
                crate.mapping = .world;
                crate.uv_scale = .{ 0.71, 0.71, 0, 0 };
                _ = try pair.frame("maps laid out in the world again");
                // Nothing moved for it: what is laid out by it does all the same.
                const origin = try pair.world.createEntity();
                try pair.world.setComponent(origin, components.FloatingOrigin, .{ .focus = stage.crate, .cell = 1, .origin_x = 3, .origin_y = 1, .origin_z = 2 });
            }
        }.make,
    },
    .{ .name = "nothing about it but what it is made of", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.crate, components.SurfaceWear);
            pair.world.removeComponent(stage.crate, components.MaterialComponent);
        }
    }.make },
};

test "kept draws: what lies on a surface and what it is laid out by are heard of, whoever has them" {
    try expectEach(&surface_changes, .here);
}

test "kept draws: and so when the draws of such surfaces are laid out by the GPU" {
    try expectEach(&surface_changes, .gpu);
}

test "kept draws: and so when what such surfaces hide is left out" {
    try expectEach(&surface_changes, .hiding);
}

const look_changes = [_]Change{
    .{ .name = "an outline", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.Outline, .{ .width = 6 });
        }
    }.make },
    .{ .name = "an outline turned off", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.Outline).?.enabled = false;
        }
    }.make },
    .{ .name = "a face shaded by its map", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.checker("assets/face.png", .{ 200, 200, 200, 255 }, .{ 40, 40, 40, 255 });
            var face = components.FaceShading{};
            face.setTexture("assets/face.png");
            try pair.world.setComponent(stage.toon, components.FaceShading, face);
        }
    }.make },
    .{ .name = "the face's head turned", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.toon).* = Transform.ident.withRotation(math.vec3_up, 1.2).translate(.{ 5, 0.7, 4, 0 });
        }
    }.make },
    .{ .name = "no face any more", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.toon, components.FaceShading);
        }
    }.make },
    .{ .name = "a flash", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.HitFlash, .{ .strength = 1 });
        }
    }.make },
    .{ .name = "a flash half gone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.HitFlash).?.tick(0.08);
        }
    }.make },
    .{ .name = "a flash over", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.HitFlash).?.tick(10);
        }
    }.make },
    .{ .name = "a lamp by day", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.crate, components.MaterialComponent, .{ .emissive = .{ 1, 0.8, 0.2, 1 } });
            try pair.world.setComponent(stage.crate, components.NightLight, .{});
        }
    }.make },
    .{ .name = "the sun gone, and nothing of the lamp written", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.LightComponent).?.intensity = 0.4;
        }
    }.make },
    .{ .name = "the sun back", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.LightComponent).?.intensity = 2.5;
        }
    }.make },
    .{ .name = "a glow that is no lamp's", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.crate, components.NightLight);
        }
    }.make },
    .{ .name = "a clip that plays", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var animator = components.Animator{ .time = 0.4 };
            animator.setClip("Walk");
            try pair.world.setComponent(stage.walker, components.Animator, animator);
        }
    }.make },
    .{ .name = "the clip a moment later", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.walker, components.Animator).?.time = 0.8;
        }
    }.make },
    .{ .name = "no clip any more", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.walker, components.Animator);
        }
    }.make },
    .{ .name = "a layer over the rest pose", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var layers = components.AnimationLayers{};
            const layer = layers.add("Leg", "Walk").?;
            layer.time = 0.5;
            layer.weight = 1;
            try pair.world.setComponent(stage.walker, components.AnimationLayers, layers);
        }
    }.make },
    .{ .name = "no layer any more", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.walker, components.AnimationLayers);
        }
    }.make },
    .{ .name = "a body lifted by its limbs' solve", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.walker, limb_ik.Solve, .{ .body = 0, .offset = .{ 0, 0.6, 0, 0 } });
        }
    }.make },
    .{ .name = "no solve any more", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.walker, limb_ik.Solve);
        }
    }.make },
    .{ .name = "a shape blended in", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.quad, components.Morph, .{ .weights = .{ 1, 0, 0, 0 } });
        }
    }.make },
    .{ .name = "and out again", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.quad, components.Morph).?.weights = .{ 0, 0, 0, 0 };
        }
    }.make },
    .{ .name = "a shape past the 64th worn", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var worn = components.BlendShapes{};
            try worn.set("Shape105", 1);
            try worn.set("Shape020", 1);
            try pair.world.setComponent(stage.face, components.BlendShapes, worn);
        }
    }.make },
    .{ .name = "more of it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.getComponentMut(stage.face, components.BlendShapes).?.set("Shape105", 1.8);
        }
    }.make },
    .{ .name = "one for the picture alone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var shown = shown_shapes.ShownShapes{};
            try shown.worn.set("Shape098", 1.5);
            try pair.world.setComponent(stage.face, shown_shapes.ShownShapes, shown);
        }
    }.make },
    .{ .name = "less of that one", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.getComponentMut(stage.face, shown_shapes.ShownShapes).?.worn.set("Shape098", 0.5);
        }
    }.make },
    .{ .name = "none of either", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.face, shown_shapes.ShownShapes);
            pair.world.removeComponent(stage.face, components.BlendShapes);
        }
    }.make },
    .{ .name = "more toon looks than the style buffer had room for", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            for (0..90) |index| {
                const across: f32 = @floatFromInt(index % 15);
                const up: f32 = @floatFromInt(index / 15);
                const ball = try pair.mesh("sphere", "white", Transform.ident.withScale(0.5).translate(.{ across - 7, up * 0.7 + 0.5, 2, 0 }));
                try pair.wear(ball, .{ .model = .toon, .shadow_tint = .{ across / 15, up / 6, 0.5, 1 } });
            }
        }
    }.make },
};

test "kept draws: what changes by itself is collected every frame, and kept again when it stops" {
    try expectEach(&look_changes, .here);
}

test "kept draws: and so it is beside draws the GPU lays out" {
    try expectEach(&look_changes, .gpu);
}

test "kept draws: and beside what is hidden" {
    try expectEach(&look_changes, .hiding);
}

const asset_changes = [_]Change{
    .{ .name = "another picture in the same file", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try pair.checker("assets/tiles.png", blue, white);
            pair.edited("assets/tiles.png");
        }
    }.make },
    .{ .name = "a material file edited", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try pair.write("assets/materials/clay.json", "{\"base_color\":[0.1,0.7,0.3,1],\"roughness\":0.3}");
            pair.edited("assets/materials/clay.json");
        }
    }.make },
    .{ .name = "a model file edited", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            const bytes = try fixtures.triangleGltf(allocator);
            defer allocator.free(bytes);
            try pair.write("assets/two.gltf", bytes);
            pair.edited("assets/two.gltf");
        }
    }.make },
    .{ .name = "a shader file edited", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try pair.write("assets/shaders/stripes.wgsl", "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(0.1, 0.8, 0.9, 1.0); }\n");
            pair.edited("assets/shaders/stripes.wgsl");
        }
    }.make },
    .{ .name = "a picture that was not there", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).setMaterial("assets/late.png");
            _ = try pair.frame("before the picture is there");
            try pair.checker("assets/late.png", red, blue);
            pair.edited("assets/late.png");
        }
    }.make },
    .{ .name = "every triangle, for a picture to keep", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            for (&pair.renderers) |*renderer| renderer.setAssetUse(.still);
        }
    }.make },
    .{ .name = "detail levels again, from afar", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            for (&pair.renderers) |*renderer| renderer.setAssetUse(.measured);
            pair.view = .lookingAt(.{ 0, 9, 45, 1 }, .{ 0, 1, 0, 1 });
        }
    }.make },
    .{ .name = "another project's files", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try pair.checker("other/assets/tiles.png", .{ 10, 200, 10, 255 }, white);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const other = try std.fmt.bufPrint(&buffer, "{s}/other", .{pair.root()});
            for (&pair.renderers) |*renderer| renderer.setAssetRoot(other);
            pair.view = .lookingAt(.{ 0, 5, 14, 1 }, .{ 0, 1, 0, 1 });
        }
    }.make },
};

test "kept draws: whatever becomes of the files, the picture is the one collected anew" {
    for (Way.all) |way| try expectEach(&asset_changes, way);
}

const view_changes = [_]Change{
    .{ .name = "a reflection probe", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).setMaterial("metal");
            pair.renderer_of(stage.tiled).setMaterial("gold");
            _ = try pair.frame("two metal boxes");
            const probe = try pair.world.createNamedEntity("Probe");
            try pair.world.setComponent(probe, Transform, Transform.ident.translate(.{ -3, 1, 4, 0 }));
            try pair.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 3, 4, 3, 0 }, .resolution = 16 });
            stage.behind = probe;
        }
    }.make },
    .{ .name = "a mesh moved into the probe's box", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.tiled).position = .{ -2.2, 0.6, 5, 0 };
        }
    }.make },
    .{ .name = "the probe moved off them", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.behind).position = .{ 5, 1, 4, 0 };
        }
    }.make },
    .{ .name = "a larger probe around them all, and the small one inside it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.behind).position = .{ -3, 1, 4, 0 };
            const probe = try pair.world.createNamedEntity("Hall");
            try pair.world.setComponent(probe, Transform, Transform.ident.translate(.{ 0, 3, 0, 0 }));
            try pair.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 30, 12, 30, 0 }, .resolution = 16 });
        }
    }.make },
    .{ .name = "the small probe gone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.behind);
        }
    }.make },
    .{ .name = "nothing culled", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            for (&pair.renderers) |*renderer| renderer.culling_enabled = false;
        }
    }.make },
    .{ .name = "culled again, the camera turned", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            for (&pair.renderers) |*renderer| renderer.culling_enabled = true;
            pair.view = .lookingAt(.{ 0, 4, 2, 1 }, .{ 6, 1, 12, 1 });
        }
    }.make },
    .{ .name = "the occluder turned off, seen from in front of it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.view = .lookingAt(.{ 0, 2, -2, 1 }, .{ 0, 2, -9, 1 });
            _ = try pair.frame("behind an occluder");
            try expect(pair.kept().frameStats().culled.occluded > 0);
            pair.world.getComponentMut(stage.wall, components.Occluder).?.enabled = false;
            pair.renderer_of(stage.wall).visible = false;
        }
    }.make },
};

const shadow_changes = [_]Change{
    .{ .name = "a lamp, and an Environment", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            const lamp = try pair.world.createEntity();
            try pair.world.setComponent(lamp, Transform, .{ .position = .{ -2, 4, 4, 1 } });
            try pair.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 20, .range = 12, .cast_shadows = true });
            try pair.world.setComponent(try pair.world.createEntity(), components.Environment, .{});
        }
    }.make },
    // What these two do to the picture, their own tests say: without kept maps
    // the first does nothing, and the second is small.
    .{ .name = "more lights with shadows", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            environmentOf(pair).shadow_lights = 16;
        }
    }.make },
    .{ .name = "a transform under them", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).position[1] += 0.7;
        }
    }.make },
    .{ .name = "contact shadows", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            environmentOf(pair).contact_shadows = 0.4;
        }
    }.make },
    .{ .name = "eight of each again, and no contact shadows", .shows = false, .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            environmentOf(pair).shadow_lights = 0;
            environmentOf(pair).contact_shadows = 0;
        }
    }.make },
};

fn environmentOf(pair: *Pair) *components.Environment {
    return pair.world.getComponentMut(pair.world.entitiesWith(components.Environment)[0], components.Environment).?;
}

test "kept draws: more lights with shadows, and contact shadows, are the same kept or not" {
    for (Way.all) |way| try expectEach(&shadow_changes, way);
}

test "kept draws: probes, culling and occluders say where a draw goes, kept or not" {
    for (Way.all) |way| try expectEach(&view_changes, way);
}

/// Rain and snow are on every surface, by its own share of them, which is in
/// what a kept draw keeps; and a project's shader is another program with them.
const weather_changes = [_]Change{
    .{ .name = "a sky", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.sun, components.Environment, .{});
        }
    }.make },
    .{ .name = "wet ground after rain", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.sun, components.Weather, .{ .begun = true, .wetness = 1 });
        }
    }.make },
    .{ .name = "a mesh moved in the wet", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).position = .{ -2, 0.6, 7, 0 };
        }
    }.make },
    .{ .name = "snow", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.Weather).?.snow_depth = 0.15;
        }
    }.make },
    .{ .name = "a material that turns the weather away", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.wear(stage.crate, .{ .weather = 0 });
        }
    }.make },
    .{ .name = "one that takes half of it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.crate, components.MaterialComponent).?.weather = 0.5;
        }
    }.make },
    .{ .name = "no weather any more", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.sun, components.Weather);
        }
    }.make },
};

test "kept draws: a weather wets them and snows on them, each by its own share" {
    for (Way.all) |way| try expectEach(&weather_changes, way);
}

/// Fog and the full sky are looked up by every surface as it is drawn, through
/// the group they are bound in, and a kept draw knows only its own.
const air_changes = [_]Change{
    .{ .name = "fog in the air", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.world.setComponent(stage.sun, components.Environment, .{ .air = true, .air_density = 0.12, .air_ambient = 0.5 });
        }
    }.make },
    .{ .name = "a mesh moved in the fog", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.crate).position = .{ -2, 0.6, 7, 0 };
        }
    }.make },
    .{ .name = "fog on glass, and glass gone solid", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try pair.wear(stage.pane, .{ .alpha = 1 });
        }
    }.make },
    .{ .name = "a cloud of it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const cloud = try pair.world.createNamedEntity("Cloud");
            try pair.world.setComponent(cloud, Transform, Transform.ident.translate(.{ 0, 1, 4, 0 }));
            try pair.world.setComponent(cloud, components.FogVolume, .{ .size = .{ 6, 4, 6, 0 }, .density = 0.6 });
            stage.hand = cloud;
        }
    }.make },
    .{ .name = "the cloud moved", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.at(stage.hand).position = .{ 4, 1, 2, 0 };
        }
    }.make },
    .{ .name = "a lamp that joins the grid", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const lamp = try pair.world.createNamedEntity("Second lamp");
            try pair.world.setComponent(lamp, Transform, Transform.ident.translate(.{ -4, 2, 5, 0 }));
            try pair.world.setComponent(lamp, components.LightComponent, .{ .kind = .spot, .intensity = 60, .range = 12 });
            stage.arm = lamp;
        }
    }.make },
    .{ .name = "the lamp out", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.arm);
        }
    }.make },
    .{ .name = "a probe in the fog", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const probe = try pair.world.createNamedEntity("Probe");
            try pair.world.setComponent(probe, Transform, Transform.ident.translate(.{ 0, 2, 4, 0 }));
            try pair.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 14, 8, 14, 0 }, .resolution = 16 });
            stage.arm = probe;
        }
    }.make },
    .{ .name = "the full sky over it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const sky = pair.world.getComponentMut(stage.sun, components.Environment).?;
            sky.sky = .atmosphere;
            sky.atmosphere_model = .full;
            sky.time_of_day = 9;
        }
    }.make },
    .{ .name = "an hour later", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.Environment).?.time_of_day = 10;
        }
    }.make },
    .{ .name = "night", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.Environment).?.time_of_day = 23;
        }
    }.make },
    .{ .name = "the fog gone, the sky still full", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.Environment).?.air = false;
        }
    }.make },
    .{ .name = "the simple sky", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.getComponentMut(stage.sun, components.Environment).?.atmosphere_model = .simple;
        }
    }.make },
    .{ .name = "the full sky and the fog at once", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const sky = pair.world.getComponentMut(stage.sun, components.Environment).?;
            sky.atmosphere_model = .full;
            sky.time_of_day = 17;
            sky.air = true;
        }
    }.make },
    .{ .name = "the probe gone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.arm);
        }
    }.make },
    .{ .name = "the cloud gone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.hand);
        }
    }.make },
    .{ .name = "neither sky nor fog", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.removeComponent(stage.sun, components.Environment);
        }
    }.make },
};

const light_changes = [_]Change{
    .{ .name = "an environment, and a box whose own shader asks what light there is", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try turnLight(pair, .off);
            try pair.write("assets/shaders/lit.wgsl", "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), 1.0); }\n");
            var lit = components.MaterialComponent{};
            lit.setShader("assets/shaders/lit.wgsl");
            try pair.wear(stage.crate, lit);
        }
    }.make },
    .{ .name = "the light that bounces turned on", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try turnLight(pair, .low);
        }
    }.make },
    .{ .name = "a box repainted in it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.tiled).setMaterial("gold");
        }
    }.make },
    .{ .name = "fog, the full sky and contact shadows in it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            const environment = environmentOf(pair);
            environment.air = true;
            environment.air_density = 0.12;
            environment.sky = .atmosphere;
            environment.atmosphere_model = .full;
            environment.time_of_day = 9;
            environment.contact_shadows = 0.4;
        }
    }.make },
    .{ .name = "and turned off again", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            _ = stage;
            try turnLight(pair, .off);
        }
    }.make },
};

test "kept draws: fog and the full sky come and go, and the picture is the one collected anew" {
    try expectEach(&air_changes, .here);
}

test "kept draws: and so they do over draws the GPU lays out" {
    try expectEach(&air_changes, .gpu);
}

test "kept draws: and over what others hide" {
    try expectEach(&air_changes, .hiding);
}

test "kept draws: a frame that is measured is the same picture, and keeps as much" {
    for (Way.all) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const stage = try Stage.build(pair);
        try pair.world.setComponent(stage.sun, components.Environment, .{ .sky = .atmosphere, .atmosphere_model = .full, .time_of_day = 9, .air = true, .air_density = 0.1 });
        try pair.settle();
        const kept = pair.kept();
        const made = kept.kept.made;
        const moved = kept.kept.moved;
        // The other one is not measured, and `frame` holds the two together.
        for (0..4) |_| {
            kept.frame_clock.begin(allocator, pair.device.device, pair.device.queue);
            kept.work = .{ .clock = .{ .real = std.testing.io } };
            _ = try pair.frame("a measured frame");
            kept.frame_clock.end();
            kept.frame_clock.finish();
            if (kept.frame_clock.timers != null) try expect(kept.work.times.get(.air) > 0);
            kept.work = .{};
        }
        try expectEqual(made, kept.kept.made);
        try expectEqual(moved, kept.kept.moved);
        try pair.settle();
    }
}

/// `Environment.bounced_light`. While it is on, each picture is taken as a
/// screenshot is: what the light has learned hangs on no clock.
fn turnLight(pair: *Pair, wanted: components.EnvironmentBouncedLight) !void {
    const world = &pair.world;
    if (world.entitiesWith(components.Environment).len == 0) try world.setComponent(try world.createNamedEntity("Sky"), components.Environment, .{});
    world.getComponentMut(world.entitiesWith(components.Environment)[0], components.Environment).?.bounced_light = wanted;
    for (&pair.renderers) |*renderer| renderer.readback = wanted != .off;
}

test "kept draws: a shader of a person's own is built for the light the frame has" {
    if (!try @import("trace_test_support.zig").tracesFast()) return error.SkipZigTest;
    for (Way.all) |way| try expectEach(&light_changes, way);
}

/// Every part that reads what another one leaves behind: the air and the full
/// sky, sixteen lamps and more in one atlas, contact shadows, effects that read
/// the depth and the motion, and a scene drawn smaller than the picture.
fn allParts(way: Way, scale: f32) !void {
    const pair = try Pair.create(way);
    defer pair.destroy();
    pair.settings.resolution = .{ .scale = scale };
    pair.mirrors = true;
    // Every lamp gets what it needs at once, so both ways draw the same ones.
    for (&pair.renderers) |*renderer| renderer.shadow_maps.budget = std.math.maxInt(u64);
    var stage = try Stage.build(pair);
    const eye = try pair.world.createNamedEntity("Camera");
    try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try pair.world.setComponent(eye, components.PostProcess, .{ .bloom = 0.4, .ssao = 0.6, .ssr = 1, .motion_blur = 0.4, .edges = 0.4, .god_rays = 0.4 });
    for (0..16) |index| {
        const angle = @as(f32, @floatFromInt(index)) * 0.8;
        const lamp = try pair.world.createEntity();
        try pair.world.setComponent(lamp, Transform, Transform.ident.withRotation(math.vec3(1, 0, 0), -std.math.pi / 2.0).translate(.{ @sin(angle) * 7, 3, @cos(angle) * 7 + 2, 0 }));
        try pair.world.setComponent(lamp, components.LightComponent, .{ .kind = if (index % 3 == 0) .spot else .point, .intensity = 6, .range = 7 });
    }
    for (air_changes) |change| {
        try change.make(pair, &stage);
        for (pair.world.entitiesWith(components.Environment)) |entity| {
            const weather = pair.world.getComponentMut(entity, components.Environment).?;
            weather.shadow_lights = 40;
            weather.contact_shadows = 0.4;
        }
        for (0..2) |_| {
            pair.time += 1.0 / 60.0;
            pair.at(stage.tiled).position[0] += 0.03;
            _ = try pair.frame(change.name);
        }
    }
    // A picture that is lost takes every part's past with it.
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    try pair.world.setComponent(stage.sun, components.Environment, .{ .air = true, .air_density = 0.05, .shadow_lights = 40, .contact_shadows = 0.4 });
    for (0..6) |round| {
        pair.time += 1.0 / 60.0;
        pair.at(stage.crate).position += .{ 0.2, 0.1, 0.1, 0 };
        pair.fails = round == 3;
        _ = try pair.frame(if (pair.fails) "a picture that is lost" else "one that is not");
    }
}

test "kept draws: every_part_at_once is the picture collected anew" {
    for ([_]f32{ 0.6, 1 }) |scale| try allParts(.here, scale);
}

test "kept draws: every_part_at_once over draws the GPU lays out, and over what others hide" {
    for ([_]Way{ .gpu, .hiding }) |way| try allParts(way, 0.6);
}

test "kept draws: a shape that morphs out from behind a wall is not hidden by it" {
    const pair = try Pair.create(.hiding);
    defer pair.destroy();
    try writeFiles(pair);
    pair.view = .lookingAt(.{ 0, 0.6, 6, 1 }, .{ 0, 0.6, 0, 1 });
    _ = try pair.mesh("cube", "white", .{ .scale = .{ 6, 2.1, 0.2, 0 } });
    const quad = try pair.mesh("assets/morph.glb", "", Transform.ident.translate(.{ 0, 0, -2, 0 }));
    _ = try pair.frame("behind the wall");
    try expectEqual(1, pair.hidden().instances);
    try pair.world.setComponent(quad, components.Morph, .{ .weights = .{ 1, 0, 0, 0 } });
    try expect(try pair.frame("grown over it"));
    try expectEqual(0, pair.hidden().instances);
}

test "kept draws: another world through the same renderer, and the first again" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    _ = try Stage.build(pair);
    try pair.settle();
    // As another project's screenshot is taken: with its own ids for its own things.
    var other = World.init(allocator);
    defer other.deinit();
    for (0..5) |index| {
        const cube = try other.createEntity();
        try other.setComponent(cube, Transform, Transform.ident.translate(.{ @as(f32, @floatFromInt(index)) * 2 - 4, 1, 0, 0 }));
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial("gold");
        try other.setComponent(cube, components.MeshRenderer, mesh);
    }
    std.mem.swap(World, &pair.world, &other);
    _ = try pair.frame("another world");
    std.mem.swap(World, &pair.world, &other);
    _ = try pair.frame("the first world again");
    try pair.settle();
}

test "kept draws: a world drawn once, or restored every frame, is collected as it always was" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    _ = try Stage.build(pair);
    const renderer = pair.kept();
    renderer.kept.patient = true;
    const Draw = struct {
        fn draw(rig: *Pair) !void {
            try rig.renderers[0].render(&rig.world, rig.view.camera(), &rig.targets[0], 0);
        }
    };
    // Drawn once: nothing is kept of it. Drawn again: it is.
    try Draw.draw(pair);
    try expect(!renderer.kept.ready);
    try expectEqual(0, renderer.kept.made);
    try Draw.draw(pair);
    try expect(renderer.kept.ready);
    const made = renderer.kept.made;
    try expect(made > 0);
    // Put back from a snapshot before every frame, as a rollback does: nobody
    // can say what changed, and nothing is made for one frame's use.
    var snapshot = try WorldSnapshot.capture(allocator, &pair.world);
    defer snapshot.deinit(allocator);
    for (0..4) |_| {
        try snapshot.restore(&pair.world);
        try Draw.draw(pair);
        try expect(!renderer.kept.ready);
    }
    try expectEqual(made, renderer.kept.made);
    try Draw.draw(pair);
    try expect(renderer.kept.ready);
    // Another world in between leaves the kept draws where they are.
    const again = renderer.kept.made;
    var other = World.init(allocator);
    defer other.deinit();
    try renderer.render(&other, pair.view.camera(), &pair.targets[0], 0);
    try expect(!renderer.kept.ready);
    try Draw.draw(pair);
    try expect(renderer.kept.ready);
    try expectEqual(again, renderer.kept.made);
}

test "kept draws: only what changed is made or moved" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    try pair.settle();
    const kept = &pair.kept().kept;
    const made = kept.made;
    const moved = kept.moved;
    pair.at(stage.arm).position[1] = 1.4;
    _ = try pair.frame("an arm raised");
    // The hand alone: the arm draws nothing.
    try expectEqual(moved + 1, kept.moved);
    try expectEqual(made, kept.made);
    pair.renderer_of(stage.crate).setMaterial("gold");
    _ = try pair.frame("a crate repainted");
    try expectEqual(made + 1, kept.made);
}

test "kept draws: a surface with depth, wear or a layout of its own is kept like any other" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    // Snow where it lies in the world, dirt that goes with what is under it, a
    // height map, and maps laid out in the world and on the thing.
    try pair.world.setComponent(stage.crate, components.SurfaceWear, .{ .snow = 1 });
    try pair.world.setComponent(stage.arm, components.SurfaceWear, .{ .dirt = 0.7, .moves = true });
    var deep = components.MaterialComponent{ .depth = 0.1 };
    deep.setHeightTexture("assets/tiles.png");
    try pair.wear(stage.tiled, deep);
    var laid = components.MaterialComponent{ .mapping = .world };
    laid.setBaseColorTexture("assets/tiles.png");
    try pair.wear(stage.filed, laid);
    laid.mapping = .object;
    try pair.wear(stage.stepped, laid);
    try pair.settle();
    const kept = &pair.kept().kept;
    for ([_]Entity{ stage.crate, stage.hand, stage.tiled, stage.filed, stage.stepped }) |entity| try expectEqual(.kept, kept.table.stateOf(entity).kind);
    // Where it stands is not in the numbers of the first, the third and the
    // fourth: they are only moved.
    var made = kept.made;
    const moved = kept.moved;
    for ([_]Entity{ stage.crate, stage.tiled, stage.filed }) |entity| pair.at(entity).position[1] += 0.3;
    try expect(try pair.frame("what is laid out in the world moved"));
    try expectEqual(made, kept.made);
    try expectEqual(moved + 3, kept.moved);
    // It is in those of the others.
    for ([_]Entity{ stage.arm, stage.stepped }) |entity| {
        pair.at(entity).position[1] += 0.3;
        try expect(try pair.frame("what its maps go with moved"));
        made += 1;
        try expectEqual(made, kept.made);
    }
}

// ─── Flights ────────────────────────────────────────────────────────────────

/// A camera's way through the stage and what lies around it.
fn alongTheWay(step: usize, steps: usize) EntityCamera {
    const along = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
    const turn = along * std.math.tau;
    const eye = math.vec4(@sin(turn) * 16, 3 + @sin(turn * 2) * 2, @cos(turn) * 16, 1);
    return .lookingAt(eye, .{ @sin(turn * 3) * 5, 1, @cos(turn * 2) * 5, 1 });
}

/// Some hundreds more meshes than the stage has, in a wide field.
fn sow(pair: *Pair, count: usize, random: std.Random, out: *std.ArrayList(Entity)) !void {
    const meshes = [_][]const u8{ "cube", "sphere", "cone", "cylinder", "assets/two.gltf", "assets/statue.glb" };
    const materials = [_][]const u8{ "blue", "orange", "green", "metal", "#804020", "assets/tiles.png", "" };
    for (0..count) |_| {
        const entity = try pair.mesh(meshes[random.uintLessThan(usize, meshes.len)], materials[random.uintLessThan(usize, materials.len)], Transform.ident.withScale(0.3 + random.float(f32) * 0.8).translate(.{ random.float(f32) * 60 - 30, random.float(f32) * 2, random.float(f32) * 60 - 30, 0 }));
        try out.append(allocator, entity);
    }
}

/// `frames` frames with something else happening before each, one of `random`'s
/// choosing.
fn fly(way: Way, post: ?components.PostProcess, resolution: ?rendering_settings.Resolution, frames: usize, seed: u64) !void {
    const pair = try Pair.create(way);
    defer pair.destroy();
    pair.settings.resolution = resolution;
    const stage = try Stage.build(pair);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var sown: std.ArrayList(Entity) = .empty;
    defer sown.deinit(allocator);
    try sow(pair, 260, random, &sown);
    const eye = try pair.world.createNamedEntity("Camera");
    try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    if (post) |settings| try pair.world.setComponent(eye, components.PostProcess, settings);
    var most_hidden: u64 = 0;
    var turned: usize = 0;
    for (0..frames) |step| {
        pair.view = alongTheWay(step, frames);
        pair.time += 1.0 / 60.0;
        for (0..6) |_| {
            const place = random.uintLessThan(usize, sown.items.len);
            const entity = sown.items[place];
            switch (random.uintLessThan(u8, 12)) {
                0...4 => pair.at(entity).position += .{ random.float(f32) - 0.5, 0.1, random.float(f32) - 0.5, 0 },
                5 => pair.renderer_of(entity).setMaterial("gold"),
                6 => pair.renderer_of(entity).visible = !pair.renderer_of(entity).visible,
                7 => try pair.wear(entity, .{ .alpha = 0.6, .roughness = random.float(f32) }),
                8 => pair.world.removeComponent(entity, components.MaterialComponent),
                9 => {
                    pair.world.destroyEntity(entity);
                    _ = sown.swapRemove(place);
                    try sow(pair, 1, random, &sown);
                },
                // An arm holds so many and no more.
                10 => pair.world.setParent(entity, stage.arm) catch |err| if (err != error.TooManyChildren) return err,
                11 => try pair.world.setComponent(entity, components.HitFlash, .{ .strength = 0.3 }),
                else => unreachable,
            }
        }
        // On a software card the rays of that light would take hours.
        if (random.uintLessThan(u8, 8) == 0 and !pair.device.software) {
            try turnLight(pair, if (turned % 2 == 0) .low else .off);
            turned += 1;
        }
        pair.at(stage.arm).* = Transform.ident.withRotation(math.vec3_up, pair.time * 2).translate(.{ 3, 1, 4, 0 });
        for (pair.world.entitiesWith(components.HitFlash)) |entity| pair.world.getComponentMut(entity, components.HitFlash).?.tick(1.0 / 60.0);
        var name: [32]u8 = undefined;
        _ = try pair.frame(try std.fmt.bufPrint(&name, "frame {d} of a flight", .{step}));
        if (way == .hiding) most_hidden = @max(most_hidden, pair.hidden().instances);
    }
    // It was kept, not made again but for another light: far fewer than every
    // entity every frame.
    try expect((turned > 0) != pair.device.software and turned < frames / 2);
    try expect(pair.kept().kept.made < pair.world.entitiesWith(components.MeshRenderer).len * (3 + turned));
    if (way != .here) try expect(pair.kept().kept.gather != null);
    if (way == .hiding) try expect(most_hidden > 0);
}

test "kept draws: a flight over a field that changes is the same film" {
    try fly(.here, null, null, 40, 0x5ce1e);
}

test "kept draws: the same flight with the draws laid out by the GPU" {
    try fly(.gpu, null, null, 40, 0x5ce1e);
}

test "kept draws: the same flight with what is hidden left out" {
    try fly(.hiding, null, null, 40, 0x5ce1e);
}

test "kept draws: the same flight with the shadow maps drawn only where something changed" {
    try fly(.shadows, null, null, 40, 0x5ce1e);
    try fly(.shadows, .{ .motion_blur = 1, .taa = true, .ssr = 1 }, null, 24, 0xb1a7);
}

test "kept draws: and with those shadow maps in a picture rebuilt from fewer pixels" {
    try fly(.shadows, null, .{ .scale = 0.5 }, 24, 0x5ca1e);
}

test "kept draws: motion vectors, reflections and the eye's history over a flight" {
    // Reflections ask how glossy each draw is, and the motion vectors where each
    // instance was: both read what only the GPU has.
    try fly(.here, .{ .motion_blur = 1, .taa = true, .ssr = 1 }, null, 24, 0xb1a7);
}

test "kept draws: and so when the GPU lays the draws out" {
    try fly(.gpu, .{ .motion_blur = 1, .taa = true, .ssr = 1 }, null, 24, 0xb1a7);
}

test "kept draws: and so when what is hidden is left out" {
    try fly(.hiding, .{ .motion_blur = 1, .taa = true, .ssr = 1 }, null, 24, 0xb1a7);
}

test "kept draws: a picture rebuilt over time from fewer pixels, over a flight" {
    // Every frame goes into the next, so one wrong motion vector stays to be seen.
    try fly(.here, null, .{ .scale = 0.5 }, 24, 0x5ca1e);
}

test "kept draws: and rebuilt from what the GPU laid out" {
    try fly(.gpu, .{ .motion_blur = 1, .ssr = 1 }, .{ .scale = 0.8 }, 24, 0x5ca1e);
}

test "kept draws: and rebuilt with what is hidden left out" {
    try fly(.hiding, null, .{ .scale = 0.5 }, 24, 0x5ca1e);
}

test "kept draws: and enlarged from one frame alone" {
    try fly(.hiding, .{ .taa = true }, .{ .scale = 0.67, .upscaler = .spatial }, 24, 0x5ca1e);
}

test "kept draws: motion vectors asked for where only the camera moves" {
    for ([_]Way{ .gpu, .hiding }) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        _ = try pair.mesh("plane", "ground", Transform.ident.withScale(3));
        for (0..12) |index| _ = try pair.mesh("cube", "red", Transform.ident.translate(.{ @as(f32, @floatFromInt(index)) - 6, 0.6, 0, 0 }));
        try pair.settle();
        try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1, .taa = true });
        for (0..4) |step| {
            pair.time += 1.0 / 60.0;
            const along = @as(f32, @floatFromInt(step)) * 0.15;
            pair.view = .lookingAt(.{ along * 6, 5, 14, 1 }, .{ along, 1, 0, 1 });
            _ = try pair.frame("the camera on its way");
        }
    }
}

test "kept draws: a rough floor mirrors once it is wet, though only the GPU has its numbers" {
    for (std.enums.values(Way)) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try pair.world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
        const floor = try pair.mesh("plane", "", Transform.ident.withScale(3));
        const box = try pair.mesh("cube", "", Transform.ident.translate(.{ 0, 0.5, 4, 0 }));
        for ([_]Entity{ floor, box }) |entity| try pair.wear(entity, .{ .base_color = .{ 0.8, 0.2, 0.2, 1 }, .roughness = 1 });
        try pair.settle();
        try expect(pair.kept().reflections == null);
        try pair.world.setComponent(floor, components.SurfaceWear, .{ .wetness = 1 });
        try expect(try pair.frame("rain on it"));
        try expect(pair.kept().kept.ready);
        try expect(pair.kept().reflections != null);
    }
}

test "kept draws: a picture a GPU error drops is dropped whole, and what is kept is right in the next" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    for (Way.all) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const stage = try Stage.build(pair);
        try pair.settle();
        for (0..3) |round| {
            // It moves once, in the picture that is lost.
            pair.at(stage.crate).position += .{ 0.3, 0.2, 0.1, 0 };
            pair.renderer_of(stage.tiled).setMaterial(if (round % 2 == 0) "gold" else "blue");
            pair.fails = true;
            _ = try pair.frame("a picture that is lost");
            pair.fails = false;
            try expect(try pair.frame("the one after"));
        }
    }
}

test "kept draws: what moved by itself since the last frame and where it was, not what stood still or came to rest" {
    for (Way.all) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        // Without it every instance is drawn, as in 1.0.
        pair.settings.resolution = .{};
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        const walker = try pair.mesh("cube", "red", Transform.ident.translate(.{ -3, 1, 0, 0 }));
        const resting = try pair.mesh("sphere", "blue", Transform.ident.translate(.{ 0, 1, 0, 0 }));
        const painted = try pair.mesh("cube", "white", Transform.ident.translate(.{ 3, 1, 0, 0 }));
        const arm = try pair.world.createEntity();
        try pair.world.setComponent(arm, Transform, Transform.ident.translate(.{ 0, 3, 0, 0 }));
        const hand = try pair.mesh("cone", "green", Transform.ident.translate(.{ 2, 0, 0, 0 }));
        try pair.world.setParent(hand, arm);
        const behind = try pair.mesh("cube", "red", Transform.ident.translate(.{ 0, 1, 60, 0 }));
        const glass = try pair.mesh("cube", "white", Transform.ident.translate(.{ -5, 1, 0, 0 }));
        try pair.wear(glass, .{ .alpha = 0.5 });
        _ = try pair.mesh("plane", "green", Transform.ident);
        var before: [3]math.Mat = undefined;
        for (0..6) |step| {
            const along = @as(f32, @floatFromInt(step)) * 0.1;
            pair.at(walker).position[0] = -3 + along;
            pair.at(behind).position[0] = along;
            pair.at(glass).position[1] = 1 + along;
            pair.at(arm).rotation = math.quatFromNormAxisAngle(math.vec3_up, along);
            // On one frame of the six; it rests on the next.
            if (step == 3) pair.at(resting).position[1] = 2;
            // Written, and where it was.
            pair.at(painted).position[0] = 3;
            try pair.wear(painted, .{ .metallic = along });
            pair.time += 1.0 / 60.0;
            // The camera's own motion is nobody's.
            pair.view = .lookingAt(.{ along * 3, 5, 14, 1 }, .{ 0, 1, 0, 1 });
            _ = try pair.frame("what moved by itself");
            const matrices = &pair.kept().world_matrices;
            defer before = .{ matrices.worldOf(walker), matrices.worldOf(hand), matrices.worldOf(glass) };
            const moved = pair.kept().velocity.?.moved.items;
            // Nothing is known of the frame before the first.
            if (step == 0) {
                try expectEqual(0, moved.len);
                continue;
            }
            try expectEqual(@as(usize, if (step == 3) 3 else 2), moved.len);
            for ([_]Entity{ walker, hand, resting }, [_]math.Mat{ before[0], before[1], Transform.ident.translate(.{ 0, 1, 0, 0 }).toMat4() }) |entity, was| {
                if (entity == resting and step != 3) continue;
                const now = math.matToColMajor(matrices.worldOf(entity));
                const mover = for (moved) |*mover| {
                    if (std.mem.eql(f32, &mover.model, &now)) break mover;
                } else return error.NotThere;
                try expectEqual(math.matToColMajor(was), mover.before);
            }
            // The glass writes none, and says where it was all the same.
            const panes = pair.kept().moved_panes.items;
            try expectEqual(1, panes.len);
            try expectEqual(matrices.worldOf(glass), panes[0].now);
            try expectEqual(before[2], panes[0].before);
            // Each is one draw of its own mesh.
            for (pair.kept().velocity.?.items.items) |*item| {
                try expectEqual(1, item.count);
                try expect(item.draw.vertex_count > 0);
            }
        }
    }
}

test "kept draws: where a see-through thing was is told where the vectors follow everything, and 1.0's pay for no list" {
    for (Way.all) |way| for ([_]bool{ false, true }) |follows| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        if (follows) pair.settings.resolution = .{};
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        const glass = try pair.mesh("cube", "white", Transform.ident.translate(.{ 0, 1, 0, 0 }));
        try pair.wear(glass, .{ .alpha = 0.5 });
        for (0..3) |step| {
            pair.at(glass).position[0] = @as(f32, @floatFromInt(step)) * 0.2;
            pair.time += 1.0 / 60.0;
            _ = try pair.frame("glass that moves");
            // The one that keeps its draws, and the one that collects them anew.
            for (&pair.renderers) |*renderer| {
                try expect(renderer.velocity_frame);
                try expectEqual(@as(usize, @intFromBool(follows and step > 0)), renderer.moved_panes.items.len);
            }
        }
    };
}

test "kept draws: which shadow casters changed since a mark, and where" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const sun = try pair.world.createNamedEntity("Sun");
    try pair.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3(1, 0.3, 0), -1.0));
    try pair.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .cast_shadows = true });
    const ball = try pair.mesh("sphere", "blue", Transform.ident.translate(.{ 0, 1, 0, 0 }));
    const box = try pair.mesh("cube", "red", Transform.ident.translate(.{ -3, 1, 0, 0 }));
    const floor = try pair.mesh("plane", "green", Transform.ident);
    pair.renderer_of(floor).cast_shadows = false;
    _ = try pair.frame("the first");
    const renderer = pair.kept();
    var mark = renderer.casterMark();
    _ = try pair.frame("a still frame");
    try expect(renderer.castersChangedSince(mark).none());

    // It moved: where it was, and where it is.
    pair.at(box).position = .{ -3, 1, 2, 0 };
    _ = try pair.frame("a box moved");
    try expectBoxes(renderer, mark, &.{ .{ -3, 1, 0 }, .{ -3, 1, 2 } });
    // A later mark hears of what came after it alone, an earlier one of it all.
    const later = renderer.casterMark();
    try expect(renderer.castersChangedSince(later).none());

    // What throws no shadow is nobody's business, nor what a caster wears.
    pair.at(floor).position[1] = -0.5;
    try pair.wear(ball, .{ .roughness = 0.2, .base_color = .{ 1, 0.4, 0.4, 1 } });
    _ = try pair.frame("a floor sank, a ball was painted");
    try expect(renderer.castersChangedSince(later).none());

    // Another mesh in the same place, one that is new, one that is gone, and
    // one that stops throwing a shadow.
    pair.renderer_of(ball).setMesh("cube");
    _ = try pair.frame("another mesh");
    try expectBoxes(renderer, later, &.{ .{ 0, 1, 0 }, .{ 0, 1, 0 } });
    mark = renderer.casterMark();
    const cone = try pair.mesh("cube", "white", Transform.ident.translate(.{ 4, 1, 0, 0 }));
    _ = try pair.frame("one that is new");
    try expectBoxes(renderer, mark, &.{.{ 4, 1, 0 }});
    mark = renderer.casterMark();
    pair.world.destroyEntity(cone);
    _ = try pair.frame("one that is gone");
    try expectBoxes(renderer, mark, &.{.{ 4, 1, 0 }});
    mark = renderer.casterMark();
    pair.renderer_of(ball).cast_shadows = false;
    _ = try pair.frame("no shadow any more");
    try expectBoxes(renderer, mark, &.{.{ 0, 1, 0 }});
    try expectEqual(5, renderer.castersChangedSince(later).count());

    // Everything made again: nobody knows.
    mark = renderer.casterMark();
    pair.edited("assets/any.png");
    _ = try pair.frame("a file changed");
    try expect(renderer.castersChangedSince(mark).all);
    try expect(renderer.castersChangedSince(renderer.casterMark()).none());
    // Nor does a renderer that keeps nothing.
    try expect(pair.renderers[1].castersChangedSince(0).all);
}

/// The boxes heard of since `mark` stand around these points, in this order.
fn expectBoxes(renderer: *const WorldRenderer, mark: u64, middles: []const [3]f32) !void {
    const changes = renderer.castersChangedSince(mark);
    try expect(!changes.all);
    try expectEqual(middles.len, changes.count());
    var index: usize = 0;
    for (changes.boxes) |part| for (part) |box| {
        for (box.min, box.max, middles[index]) |low, high, middle| {
            try std.testing.expectApproxEqAbs(middle, (low + high) / 2, 1e-5);
            try std.testing.expectApproxEqAbs(1, high - low, 0.02);
        }
        index += 1;
    };
}

test "kept draws: a caster that fades is heard of when it begins and when it ends" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    try writeFiles(pair);
    const renderer = pair.kept();
    // The camera goes by a box that stands between it and what it follows.
    const hero = try pair.mesh("cube", "blue", Transform.ident.translate(.{ 0, 1, 0, 0 }));
    _ = try pair.mesh("cube", "red", Transform.ident.translate(.{ 0, 1, 4, 0 }));
    const eye = try pair.world.createNamedEntity("Camera");
    try pair.world.setComponent(eye, Transform, Transform.ident);
    try pair.world.setComponent(eye, components.CameraComponent, .{ .fov = 55 });
    try pair.world.setComponent(eye, components.FollowCamera, .{ .target = hero });
    var heard: usize = 0;
    var faded = false;
    for (0..60) |step| {
        pair.at(eye).position = .{ @as(f32, @floatFromInt(step)) * 0.2 - 6, 1, 9, 0 };
        pair.view = world_renderer.gameCamera(&pair.world);
        pair.time += 1.0 / 30.0;
        const mark = renderer.casterMark();
        _ = try pair.frame("the camera on its way");
        const fades = renderer.frameStats().faded > 0;
        if (step > 0) try expectBoxes(renderer, mark, if (fades != faded) &.{.{ 0, 1, 4 }} else &.{});
        heard += @intFromBool(fades != faded);
        faded = fades;
    }
    try expectEqual(2, heard);

    // One detail level gives way to the next as the camera backs off.
    pair.world.clear();
    _ = try pair.mesh("assets/statue.glb", "", Transform.ident);
    var fading = false;
    heard = 0;
    for (0..90) |step| {
        const away = 4 + @as(f32, @floatFromInt(step)) * 0.25;
        pair.view = .lookingAt(.{ 0, 1, away, 1 }, .{ 0, 1, 0, 1 });
        const mark = renderer.casterMark();
        _ = try pair.frame("the camera backs off");
        const fades = renderer.draws.items.len > 1;
        if (step > 0) try expectEqual(fades != fading, !renderer.castersChangedSince(mark).none());
        heard += @intFromBool(fades != fading);
        fading = fades;
    }
    try expect(heard >= 2);
}

test "kept draws: a file that lands leaves a detail level on its way to the next alone" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    try writeFiles(pair);
    _ = try pair.mesh("assets/statue.glb", "", Transform.ident);
    pair.kept().kept.patient = true;
    var away: f32 = 4;
    while (pair.renderers[1].draws.items.len < 2) : (away += 0.25) {
        pair.view = .lookingAt(.{ 0, 1, away, 1 }, .{ 0, 1, 0, 1 });
        _ = try pair.frame("the camera backs off");
        try expect(away < 60);
    }
    for (0..detail_choice.fade_frames) |step| {
        // Nothing in the picture wears it.
        if (step == 2) pair.edited("assets/leaf.png");
        _ = try pair.frame("half of one level and half of the next");
    }
    try expectEqual(1, pair.renderers[1].draws.items.len);
}

test "kept draws: a follow camera's fade draws through what is kept" {
    for (Way.all) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const stage = try Stage.build(pair);
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, Transform, Transform.ident);
        try pair.world.setComponent(eye, components.CameraComponent, .{ .fov = 55 });
        try pair.world.setComponent(eye, components.FollowCamera, .{ .target = stage.tiled });
        // Between the camera and the box it follows, one mesh after another.
        for (0..12) |step| {
            const across = @as(f32, @floatFromInt(step)) * 0.5 - 3;
            pair.at(eye).* = .{ .position = .{ across, 1.5, 12, 0 } };
            pair.view = world_renderer.gameCamera(&pair.world);
            pair.time += 1.0 / 30.0;
            _ = try pair.frame("a fading mesh");
        }
        try expect(pair.kept().frameStats().faded > 0);
    }
}

test "kept draws: a frame between two steps shows what moves between them" {
    for (Way.all) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const stage = try Stage.build(pair);
        var motion = smooth_motion.Motion.init(allocator);
        defer motion.deinit();
        for (0..4) |_| {
            motion.beginStep(&pair.world);
            pair.at(stage.arm).position[0] -= 0.2;
            pair.at(stage.crate).position[1] += 0.2;
            motion.endStep(&pair.world);
            for ([_]f32{ 0.25, 0.75 }) |alpha| {
                for (&pair.renderers) |*renderer| renderer.presentation = motion.presentation(alpha);
                try expect(try pair.frame("between two steps"));
            }
        }
        for (&pair.renderers) |*renderer| renderer.presentation = null;
        _ = try pair.frame("as the world stands");
    }
}

test "kept draws: a model still loading is a box, and itself once it landed" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    // Only the kept renderer: when a load lands is the disk's to say, so two
    // renderers would not draw the same frames.
    const renderer = pair.kept();
    renderer.setAssetLoading(.background);
    var frames: usize = 0;
    while (frames < 2000) : (frames += 1) {
        try renderer.render(&pair.world, pair.view.camera(), &pair.targets[0], 0);
        if (frames == 0) try expect(renderer.kept.table.stateOf(stage.statue).kind == .loose);
        if (renderer.kept.table.stateOf(stage.statue).kind == .kept and renderer.kept.table.stateOf(stage.pair).kind == .kept) break;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(frames < 2000);
    renderer.setAssetLoading(.synchronous);
    // The other one's first frame builds the custom shader, which widens what
    // the frames after it draw into the shadow maps.
    try pair.renderers[1].renderWithSettings(&pair.world, pair.view.camera(), &pair.targets[1], pair.time, .{});
    try pair.settle();
    pair.at(stage.statue).position[0] = -1;
    _ = try pair.frame("the landed model moved");
}

/// A few frames on `renderer`'s own device in which every pipeline that lays
/// kept draws out, tests them or draws what hides them is built and runs: with
/// what is hidden left out and without, with motion vectors and without, and
/// with a row to write again. `d3d12_fxc_pipelines_tests.zig` draws them through
/// a compiler that refuses more than the others do.
pub fn drawThroughEveryPipeline(renderer: *WorldRenderer) !void {
    var world = World.init(allocator);
    defer world.deinit();
    var target: world_renderer.ColorTarget = try .create(renderer.device, width, height);
    defer target.deinit();
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    // A wall, a leaf that has two sides, and balls behind them.
    var ball: Entity = undefined;
    for (0..10) |index| {
        const across = @as(f32, @floatFromInt(index)) - 5;
        ball = try world.createEntity();
        try world.setComponent(ball, Transform, switch (index) {
            0 => Transform.ident.withScale(8).translate(.{ 0, 0, -6, 0 }),
            1 => Transform.ident.withRotation(math.vec3_right, math.toRadians(90)).translate(.{ 2, 1, 3, 0 }),
            else => Transform.ident.translate(.{ across, 1, -14, 0 }),
        });
        var shape = components.MeshRenderer{};
        shape.setMesh(([_][]const u8{ "cube", "plane", "sphere" })[@min(index, 2)]);
        shape.setMaterial("white");
        try world.setComponent(ball, components.MeshRenderer, shape);
        if (index == 1) try world.setComponent(ball, components.MaterialComponent, .{ .double_sided = true });
    }
    const view = EntityCamera.lookingAt(.{ 0, 1, 14, 1 }, .{ 0, 1, 0, 1 });
    renderer.kept.gather_from = 1;
    for ([_]bool{ false, true }) |moving| {
        if (moving) try world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1, .taa = true });
        for ([_]world_hiding.Mode{ .never, .always }) |mode| {
            renderer.hiding.mode = mode;
            // Nothing here waits for the GPU, which may be frames behind, and
            // only so many answers can be on their way. With those of earlier
            // frames in, each of the next three can send for its own.
            world_hiding.hearHidden(renderer, true);
            for (0..3) |step| {
                world.getComponentMut(ball, Transform).?.position[0] += 0.2;
                try renderer.renderWithSettings(&world, view.camera(), &target, @as(f32, @floatFromInt(step)) / 60.0, .{});
            }
            // There is room for three answers on their way, and a slow card may
            // still owe those of frames long gone: then no later one is asked for.
            world_hiding.hearHidden(renderer, true);
        }
    }
    try expect(renderer.hiding.hidden.instances >= 7);
    const gather = &renderer.kept.gather.?;
    for (gather.gathers) |pair| for (pair) |pipeline| try expect(pipeline != null);
    try expect(gather.hider != null);
    try expect(renderer.hiding.pyramid.both_group != null);
}

test "kept draws: a few frames build and run every pipeline of theirs" {
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setInstance(device.instance);
    try drawThroughEveryPipeline(&renderer);
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

/// Snow where the picture at `mask` is green.
fn snowWhere(mask: []const u8) components.SurfaceWear {
    var snow = components.SurfaceWear{ .snow = 1 };
    snow.setMaskTexture(mask);
    return snow;
}

test "kept draws: a kept draw wears its mask as it is now, however many levels that has" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const world = &pair.world;
    try addSun(world);
    const bytes = try fixtures.checkerPng(allocator, 8, 64, .{ 0, 255, 0, 0 }, .{ 0, 0, 0, 0 });
    defer allocator.free(bytes);
    try pair.write("assets/mask.png", bytes);
    try pair.write("assets/mask.png.import.json", "{\"compress\": false}");
    pair.stream(64);
    const slab = try pair.mesh("cube", "#604020", Transform.ident.withScale(2));
    try world.setComponent(slab, components.SurfaceWear, snowWhere("assets/mask.png"));
    pair.view = .lookingAt(.{ 0, 4, 2, 1 }, .{ 0, 0, 0, 1 });
    for (0..3) |_| _ = try pair.frame("with room");
    const whole = try allocator.dupe(u8, pair.last);
    defer allocator.free(whole);
    // It takes 1.4 MB.
    for (0..4) |round| {
        pair.settings.textures = .{ .budget_mb = if (round % 2 == 0) 1 else 64 };
        for (0..24) |_| _ = try pair.frame("with other levels");
    }
    const stream = pair.kept().assets.stream orelse return error.NothingStreamed;
    try expectEqual(1, stream.records.items.len);
    try expect(stream.records.items[0].changed >= 3);
    try expect(!pair.isShort());
    try reference_picture.expectExact(pair.device.repeats, whole, pair.last);
}

test "kept draws: numbers no editor writes draw a picture, and leave nothing behind" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    const world = &pair.world;
    const things = [_]Entity{ stage.tiled, stage.statue, stage.walker };
    var marks: [3]Entity = undefined;
    for (&marks) |*mark| mark.* = try world.createEntity();
    for (0..2) |_| _ = try pair.frame("the stage");
    const before = try allocator.dupe(u8, pair.last);
    defer allocator.free(before);
    const odd = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -1, 0, 1e30, -1e30, 1e-30 };
    var seen: usize = 0;
    for (odd) |value| for (0..6) |part| {
        errdefer std.debug.print("\n[kept draws] {d} in part {d}\n", .{ value, part });
        switch (part) {
            // What wears a surface.
            0, 1 => for (things) |entity| {
                var wear = components.SurfaceWear{ .dirt = 1, .dust = 1, .moss = 1, .snow = 1, .wetness = 1, .edge_wear = 1 };
                if (part == 0) {
                    inline for (.{ "dirt", "dust", "moss", "snow", "wetness", "edge_wear" }) |name| @field(wear, name) = value;
                    inline for (.{ "dirt_color", "dust_color", "moss_color", "snow_color", "edge_color" }) |name| @field(wear, name) = @splat(value);
                } else {
                    wear.patch_size = value;
                    wear.edge_metallic = value;
                    wear.moves = true;
                }
                try world.setComponent(entity, components.SurfaceWear, wear);
            },
            // Its depth, and how its maps lie.
            2, 3 => for (things) |entity| {
                var material = components.MaterialComponent{ .depth = 0.1, .far_scale = 2 };
                material.setBaseColorTexture("assets/tiles.png");
                material.setHeightTexture("assets/tiles.png");
                material.setDetailNormalTexture("assets/tiles.png");
                if (part == 2) {
                    inline for (.{ "depth", "depth_shadow", "detail_scale", "detail_strength", "far_scale", "normal_scale" }) |name| @field(material, name) = value;
                } else {
                    material.uv_scale = .{ value, value, 0, 0 };
                    material.uv_offset = .{ value, value, 0, 0 };
                    material.depth_cut = true;
                    material.mapping = .world;
                    material.tiling = .scattered;
                }
                try world.setComponent(entity, components.MaterialComponent, material);
            },
            // Lit decals.
            else => for (marks, 0..) |mark, index| {
                const along: f32 = @floatFromInt(index);
                var decal = components.Decal{ .lit = true, .size = .{ 4, 3, 4, 0 }, .order = if (index == 0) std.math.maxInt(i32) else std.math.minInt(i32) };
                decal.setTexture("assets/leaf.png");
                var place = Transform.ident.translate(.{ along * 2 - 2, 0.5, 4, 0 });
                if (part == 4) {
                    if (index != 1) decal.size[0] = value;
                    if (index != 2) decal.size[1] = value;
                    decal.normal_fade = value;
                    decal.fade_distance = value;
                } else {
                    decal.color = @splat(value);
                    place.scale = @splat(value);
                }
                try world.setComponent(mark, Transform, place);
                try world.setComponent(mark, components.Decal, decal);
            },
        }
        seen += @intFromBool(try pair.frame("odd numbers"));
        for (things) |entity| {
            world.removeComponent(entity, components.SurfaceWear);
            world.removeComponent(entity, components.MaterialComponent);
        }
        for (marks) |mark| world.removeComponent(mark, components.Decal);
        _ = try pair.frame("without them");
        try reference_picture.expectExact(pair.device.repeats, before, pair.last);
    };
    try expect(seen > 12);
}
