//! **A character and a floor for the tests of `Ragdoll`** (docs/PHYSICS.md →
//! "A character that falls"): a scratch project with one model in it, a world,
//! the 3D simulation and the animation's library, stepped in the order
//! `Session.tickSystems` steps them, and what every test measures: where each
//! joint of the skeleton is drawn, and how far the fastest went in one step.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const climb = @import("../animation/climb_fixture.zig");
const animation_system = @import("../animation/system.zig");
const body_sample = @import("../animation/body_sample.zig");
const foot_ik = @import("../animation/foot_ik.zig");
const layers_mod = @import("../animation/layers.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const motion = @import("../animation/motion.zig");
const body_draw = @import("../debug_draw/body_draw.zig");
const on_pixels = @import("../debug_draw/on_pixels.zig");
const pen_mod = @import("../debug_draw/pen.zig");
const Batch = @import("../gpu/overlay_batch.zig").Batch;
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_plan = @import("body_plan.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");
const PhysicsWorld = @import("world.zig").PhysicsWorld;

const allocator = std.testing.allocator;
const Entity = world_mod.Entity;
const World = world_mod.World;
const Vec = math.Vec;
const Transform = components.Transform;
pub const step_seconds: f32 = 1.0 / 60.0;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");
const kai_glb = @embedFile("../templates/afterimage/assets/fighters/kai.glb");
const swarmling_glb = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb");

/// Who falls.
pub const Who = enum {
    /// A person, 1.8 m, in a T at rest.
    climber,
    /// An animal on four legs with a tail, its file in units of its own.
    fox,
    /// A person in wide clothes, with a clip of everything.
    fighter,
    /// Six legs.
    swarmling,

    pub const all = std.enums.values(Who);

    /// Its model, in the scene's project.
    pub fn file(self: Who) []const u8 {
        return switch (self) {
            .climber => "assets/climber.glb",
            .fox => "assets/fox.glb",
            .fighter => "assets/kai.glb",
            .swarmling => "assets/swarmling.glb",
        };
    }

    /// The model's own bytes, which `arena` holds when they are made here.
    pub fn glb(self: Who, arena: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .climber => try climb.climberGlb(arena),
            .fox => fox_glb,
            .fighter => kai_glb,
            .swarmling => swarmling_glb,
        };
    }

    /// Put its model in a library that has no project: a test with no files.
    pub fn put(self: Who, library: *library_mod.Library) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var model = try gltf.parse(allocator, try self.glb(arena.allocator()), null, null);
        errdefer model.deinit();
        const entry = try allocator.create(library_mod.Entry);
        errdefer allocator.destroy(entry);
        const key = try allocator.dupe(u8, self.file());
        errdefer allocator.free(key);
        try library.entries.put(allocator, key, entry);
        entry.* = .{ .model = model, .import_root = model.import_root };
    }

    /// Give `hero` its capsule, standing at `feet`, and the model as a child.
    pub fn stand(self: Who, world: *World, hero: Entity, feet: Vec) !Entity {
        const height, const radius = self.capsule();
        try world.setComponent(hero, Transform, .{ .position = feet + math.vec3(0, height / 2, 0) });
        try world.setComponent(hero, components.CharacterBody, .{ .height = height, .radius = radius });
        const model = try world.createNamedEntity("Model");
        try world.setParent(model, hero);
        try self.dress(world, model, math.vec3(0, -height / 2, 0));
        return model;
    }

    /// Give `model` the model and its clips, its feet at `feet`.
    pub fn dress(self: Who, world: *World, model: Entity, feet: Vec) !void {
        const size = self.scale();
        try world.setComponent(model, Transform, .{ .position = feet, .scale = math.vec3(size, size, size) });
        var renderer = components.MeshRenderer{};
        renderer.setMesh(self.file());
        try world.setComponent(model, components.MeshRenderer, renderer);
        var animator = components.Animator{};
        animator.setClip(self.clip());
        try world.setComponent(model, components.Animator, animator);
        try world.setComponent(model, components.Ragdoll, .{});
    }

    fn clip(self: Who) []const u8 {
        return switch (self) {
            .climber => "Idle",
            .fox => "Survey",
            .fighter => "idle",
            .swarmling => "idle",
        };
    }

    /// From the file's units to metres.
    pub fn scale(self: Who) f32 {
        return switch (self) {
            .fox => 0.01,
            else => 1,
        };
    }

    /// The capsule it walks in: its height and radius.
    fn capsule(self: Who) [2]f32 {
        return switch (self) {
            .climber => .{ 1.8, 0.3 },
            .fox => .{ 0.8, 0.25 },
            .fighter => .{ 1.8, 0.35 },
            .swarmling => .{ 0.7, 0.3 },
        };
    }
};

/// **How joints go, step by step**: what an eye sees of a movement.
pub const Going = struct {
    last: ?[body_plan.max_parts]Vec = null,
    /// How far each went in the last four steps, the newest first.
    went: [4][body_plan.max_parts]f32 = @splat(@splat(0)),
    /// The longest way one went in a step, and in which step that was.
    fastest: f32 = 0,
    fastest_at: u64 = 0,
    /// How much farther one went in a step than in any of the two before it
    /// and the two after it: a jump. Being hit, falling and landing change how
    /// fast it goes, and it goes on like that.
    jump: f32 = 0,
    jump_at: u64 = 0,
    /// Which joint did.
    jumper: usize = 0,

    /// Step `at` is over, and has left the joints at `joints`.
    pub fn step(self: *Going, at: u64, joints: []const Vec) void {
        var last: [body_plan.max_parts]Vec = @splat(math.vec3_zero);
        @memcpy(last[0..joints.len], joints);
        defer self.last = last;
        const before = self.last orelse return;
        for (joints, before[0..joints.len], 0..) |now, then, index| {
            const goes = math.length3(now - then)[0];
            if (goes > self.fastest) {
                self.fastest = goes;
                self.fastest_at = at;
            }
            const jumped = self.went[1][index] - @max(self.went[3][index], self.went[2][index], self.went[0][index], goes);
            if (jumped > self.jump) {
                self.jump = jumped;
                self.jump_at = at - 2;
                self.jumper = index;
            }
            for ([_]usize{ 3, 2, 1 }) |kept| self.went[kept][index] = self.went[kept - 1][index];
            self.went[0][index] = goes;
        }
    }
};

/// The bone part `part` of `mesh`'s body starts at.
pub fn jointNamed(library: *library_mod.Library, mesh: []const u8, part: usize) []const u8 {
    const loaded = library.get(mesh) orelse return "";
    const body = library.body(mesh, "") orelse return "";
    return loaded.model.nodes[body.plan.parts[part].bone].name;
}

/// The scene. `hero` walks in a capsule and `model`, its child, is drawn.
pub const Stage = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    who: Who,
    world: World,
    simulation: *PhysicsWorld,
    library: library_mod.Library,
    arena: std.heap.ArenaAllocator,
    hero: Entity = 0,
    model: Entity = 0,
    floor: Entity = 0,
    /// Where each joint was after the last step, for `fastest`.
    last: []Vec = &.{},
    /// Steps taken.
    steps: u32 = 0,

    pub fn init(who: Who) !*Stage {
        return initWith(who, true);
    }

    /// The same with no capsule: `hero` is the model itself.
    pub fn initBare(who: Who) !*Stage {
        return initWith(who, false);
    }

    fn initWith(who: Who, walks: bool) !*Stage {
        const self = try allocator.create(Stage);
        errdefer allocator.destroy(self);
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .who = who,
            .world = World.init(allocator),
            .simulation = undefined,
            .library = library_mod.Library.init(allocator),
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.tmp.cleanup();
        self.root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        try self.write(who.file(), try who.glb(self.arena.allocator()));
        self.library.setRoot(self.root());
        self.simulation = try PhysicsWorld.create(allocator);
        errdefer self.simulation.destroy();
        try self.build(walks);
        return self;
    }

    pub fn deinit(self: *Stage) void {
        self.simulation.destroy();
        self.world.deinit();
        self.library.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn root(self: *const Stage) []const u8 {
        return self.root_buffer[0..self.root_len];
    }

    pub fn write(self: *Stage, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    fn build(self: *Stage, walks: bool) !void {
        self.floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(self.floor, Transform, .{});
        try self.world.setComponent(self.floor, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(self.floor, components.Collider, .{ .shape = .plane });
        self.hero = try self.world.createNamedEntity("Hero");
        if (walks) {
            self.model = try self.addCharacter(self.hero, math.vec3(0, 0, 0));
        } else {
            self.model = self.hero;
            try self.who.dress(&self.world, self.hero, math.vec3(0, 0, 0));
        }
    }

    /// Give `hero` its capsule, standing at `feet`, and its model as a child.
    pub fn addCharacter(self: *Stage, hero: Entity, feet: Vec) !Entity {
        return self.who.stand(&self.world, hero, feet);
    }

    /// A box that nothing moves.
    pub fn addBlock(self: *Stage, at: Vec, half: Vec) !Entity {
        const entity = try self.world.createNamedEntity("Block");
        try self.world.setComponent(entity, Transform, .{ .position = at });
        try self.world.setComponent(entity, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(entity, components.Collider, .{ .shape = .box, .size = half });
        return entity;
    }

    /// One step of the session: the physics, then the clips.
    pub fn tick(self: *Stage) void {
        self.simulation.useModels(&self.library);
        self.simulation.sync(&self.world);
        self.simulation.step(step_seconds);
        self.simulation.writeBack(&self.world);
        self.animate();
        self.steps += 1;
    }

    pub fn animate(self: *Stage) void {
        animation_system.tickWith(&self.world, .{ .library = &self.library }, step_seconds);
    }

    pub fn run(self: *Stage, count: usize) void {
        for (0..count) |_| self.tick();
    }

    pub fn ragdoll(self: *Stage) *components.Ragdoll {
        return self.world.getComponentMut(self.model, components.Ragdoll).?;
    }

    pub fn clips(self: *Stage) *components.Animator {
        return self.world.getComponentMut(self.model, components.Animator).?;
    }

    pub fn character(self: *Stage) *components.CharacterBody {
        return self.world.getComponentMut(self.hero, components.CharacterBody).?;
    }

    pub fn jolt(self: *Stage) *jolt_world.JoltWorld {
        return self.simulation.backend.three_d;
    }

    pub fn record(self: *Stage) *jolt_skeletons.Record {
        return self.jolt().skeletons.find(self.model).?;
    }

    /// The size the model is drawn at beside its file.
    pub fn modelScale(self: *Stage) f32 {
        return self.who.scale();
    }

    pub fn heroAt(self: *Stage) Vec {
        return world_matrices.positionOf(&self.world, self.hero);
    }

    /// Every node's matrix in the world, as the renderer would draw it now.
    pub fn drawn(self: *Stage) ![]math.Mat {
        return self.drawnOf(self.model);
    }

    pub fn drawnOf(self: *Stage, entity: Entity) ![]math.Mat {
        return drawnIn(self.arena.allocator(), &self.world, &self.library, entity);
    }

    /// Where bone `name` is drawn.
    pub fn boneAt(self: *Stage, name: []const u8) !Vec {
        const loaded = self.library.get(self.who.file()).?;
        const node = limb_ik.nodeNamed(&loaded.model, name) orelse return error.NoSuchBone;
        return limb_ik.positionOf((try self.drawn())[node]);
    }

    /// How far the joint that went farthest since the last call went, metres,
    /// and which it is, of the pelvis and every joint under it. The first call
    /// answers 0.
    pub const Moved = struct { distance: f32 = 0, joint: []const u8 = "" };

    pub fn moved(self: *Stage) !Moved {
        const loaded = self.library.get(self.who.file()).?;
        const matrices = try self.drawn();
        const joints = loaded.model.skins[0].joints;
        const now = try allocator.alloc(Vec, joints.len);
        defer allocator.free(now);
        for (joints, now) |joint, *at| at.* = limb_ik.positionOf(matrices[joint]);
        var most: Moved = .{};
        if (self.last.len == now.len) {
            const body = self.library.body(self.who.file(), "").?;
            for (self.last, now, joints) |before, after, joint| {
                if (body.plan.part_of[joint] == body_plan.no_part) continue;
                const distance = math.length3(after - before)[0];
                if (distance > most.distance) most = .{ .distance = distance, .joint = loaded.model.nodes[joint].name };
            }
            @memcpy(self.last, now);
        } else {
            self.last = try self.arena.allocator().dupe(Vec, now);
        }
        return most;
    }

    /// The lowest joint of the skeleton, in the world.
    pub fn lowestJoint(self: *Stage) !f32 {
        const loaded = self.library.get(self.who.file()).?;
        const matrices = try self.drawn();
        var least: f32 = std.math.inf(f32);
        for (loaded.model.skins[0].joints) |joint| least = @min(least, limb_ik.positionOf(matrices[joint])[1]);
        return least;
    }
};

/// Every node's matrix in `world`, as the renderer would draw the skinned
/// `entity` now.
pub fn drawnIn(scratch: std.mem.Allocator, world: *const World, library: *library_mod.Library, entity: Entity) ![]math.Mat {
    const loaded = library.get(body_sample.meshOf(world, entity).?).?;
    var plan = layers_mod.planOf(scratch, world, entity, &loaded.model) orelse layers_mod.Plan{ .base = .{} };
    var pose = try layers_mod.evaluate(scratch, &loaded.model, &plan);
    if (world.getComponent(entity, foot_ik.Targets)) |targets| {
        if (targets.any()) try foot_ik.apply(scratch, &loaded.model, &pose, targets, motion.knee_pole);
    }
    const matrices = try limb_ik.worldOf(scratch, &loaded.model, &pose);
    const to_world = math.mul(loaded.import_root, world_matrices.worldOf(world, entity));
    for (matrices) |*matrix| matrix.* = math.mul(matrix.*, to_world);
    return matrices;
}

/// A strip of pictures of a body, for a person to look at: written only when
/// `ZIGAME_RAGDOLL_PNG_DIR` names a folder.
pub const Film = struct {
    /// The size of one picture.
    wide: u32 = 300,
    high: u32 = 300,
    folder: ?[*:0]const u8,
    frames: std.ArrayList([]u8) = .empty,
    /// Where the camera looks, from which side and how far.
    look: Vec = .{ 0, 0.6, 0, 0 },
    from: Vec = .{ 0.62, 0.38, 0.8, 0 },
    back: f32 = 3.4,

    pub fn init() Film {
        return .{ .folder = std.c.getenv("ZIGAME_RAGDOLL_PNG_DIR") };
    }

    pub fn deinit(self: *Film) void {
        for (self.frames.items) |frame| allocator.free(frame);
        self.frames.deinit(allocator);
    }

    pub fn take(self: *Film, stage: *Stage) !void {
        if (self.folder == null) return;
        const scratch = stage.arena.allocator();
        const loaded = stage.library.get(stage.who.file()).?;
        const entry = stage.library.body(stage.who.file(), "").?;
        const places = body_sample.placesOf(scratch, &stage.world, stage.model, loaded, entry, .shown).?;
        const eye = self.look + self.from * math.splat3(self.back);
        const wide, const high = .{ self.wide, self.high };
        const across: f32 = @floatFromInt(wide);
        const up: f32 = @floatFromInt(high);
        const view = pen_mod.View.init(math.lookAtRh(eye, self.look, math.vec3(0, 1, 0)), math.perspectiveFovRh(0.75, across / up, 0.1, 50), across, up);
        var batch = Batch.init(allocator);
        defer batch.deinit();
        var pen = pen_mod.Pen.init(&batch, view);
        for (0..9) |index| {
            const at = -2 + 0.5 * @as(f32, @floatFromInt(index));
            const middle = math.vec3(@round(self.look[0]), 0, @round(self.look[2]));
            try pen.line(middle + math.vec3(at, 0, -2), middle + math.vec3(at, 0, 2), .{ 0.35, 0.38, 0.42, 1 }, .solid);
            try pen.line(middle + math.vec3(-2, 0, at), middle + math.vec3(2, 0, at), .{ 0.35, 0.38, 0.42, 1 }, .solid);
        }
        try body_draw.draw(&pen, &entry.plan, &places, body_plan.Frame.of(world_matrices.worldOf(&stage.world, stage.model)), .{ .left = entry.left, .joints = false });
        const pixels = try allocator.alloc(u8, @as(usize, wide) * high * 4);
        for (0..@as(usize, wide) * high) |pixel| pixels[pixel * 4 ..][0..4].* = .{ 24, 27, 32, 255 };
        try on_pixels.draw(allocator, pixels, wide, high, &batch, view);
        try self.frames.append(allocator, pixels);
    }

    /// One picture drawn elsewhere, of the same size as `take`'s; it is the
    /// film's from now on.
    pub fn add(self: *Film, pixels: []u8, width: u32, height: u32) !void {
        std.debug.assert(width == self.wide and height == self.high);
        for (0..@as(usize, width) * height) |pixel| pixels[pixel * 4 + 3] = 255;
        try self.frames.append(allocator, pixels);
    }

    /// Write the strip as `<name>.png`, eight pictures a row.
    pub fn keep(self: *Film, name: []const u8) !void {
        return self.keepRows(name, 8);
    }

    /// The same with `most` pictures a row.
    pub fn keepRows(self: *Film, name: []const u8, most: usize) !void {
        const folder = self.folder orelse return;
        const count = self.frames.items.len;
        if (count == 0) return;
        const wide: usize = self.wide;
        const high: usize = self.high;
        const across: usize = @min(count, most);
        const down = (count + across - 1) / across;
        const sheet = try allocator.alloc(u8, across * wide * down * high * 4);
        defer allocator.free(sheet);
        @memset(sheet, 0);
        for (self.frames.items, 0..) |frame, index| {
            const left = (index % across) * wide;
            const top = (index / across) * high;
            for (0..high) |row| {
                const into = ((top + row) * across * wide + left) * 4;
                @memcpy(sheet[into..][0 .. wide * 4], frame[row * wide * 4 ..][0 .. wide * 4]);
            }
        }
        const encoded = try png.encodeRgba(allocator, @intCast(across * wide), @intCast(down * high), sheet);
        defer allocator.free(encoded);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}.png", .{ std.mem.span(folder), name });
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded });
    }
};
