//! **A graphics card whose times are exact**, for the frame report's tests:
//! what it takes for a picture is worked out from the world it is handed, so
//! a report over it says the same on every machine. The clock beside it
//! moves with the Lua that ran and with what the picture took, and with
//! nothing else.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");
const harness = @import("../harness/harness.zig");
const World = @import("../ecs/world.zig").World;
const frame_trial = @import("frame_trial.zig");

const Session = ops_mod.Session;
const gpu_timings = harness.gpu_timings;
const report = harness.frame_report;
const allocator = std.testing.allocator;

/// Making a picture, on the CPU.
pub const encode_ns = 500 * std.time.ns_per_us;
/// The scene with nothing in it.
pub const empty_ns = 1 * std.time.ns_per_ms;
/// A model, a picture on it, and glass.
pub const model_ns = 100 * std.time.ns_per_us;
pub const picture_ns = 6 * std.time.ns_per_ms;
pub const glass_ns = 3 * std.time.ns_per_ms;
/// A Terrain, and of it or a model the depth in its surface and what wears it.
pub const ground_ns = 1 * std.time.ns_per_ms;
pub const depth_ns = 5 * std.time.ns_per_ms;
pub const wear_ns = 4 * std.time.ns_per_ms;
/// A Decal, which fills the picture here, and one the light falls on: under
/// that each model is drawn a second time.
pub const decal_ns = 500 * std.time.ns_per_us;
pub const lit_decal_ns = 2 * std.time.ns_per_ms;
pub const again_ns = 800 * std.time.ns_per_us;
/// One picture of a shadow, for each model that casts one; six for a lamp,
/// one for the sun.
pub const shadow_ns = 200 * std.time.ns_per_us;
/// And the blocks of the map of a sun that has a size (`gpu/sun_blocks.zig`).
pub const soft_ns = 2500 * std.time.ns_per_us;
/// What each lamp adds to the scene it lights.
pub const shine_ns = 50 * std.time.ns_per_us;
/// One of `small_passes`.
const small_pass_ns = 9 * std.time.ns_per_us;
/// Painting one thing of a screen, or a Label, on the CPU.
pub const thing_ns = 80 * std.time.ns_per_us;
/// What the CPU makes for a picture beside that: a point of a Water, a
/// particle, a Sprite, and the pose of a model with an Animator.
const point_ns = 100;
const particle_ns = 10 * std.time.ns_per_us;
const sprite_ns = 40 * std.time.ns_per_us;
const pose_ns = 200 * std.time.ns_per_us;

/// What a picture takes of its memory, as large as they are here.
pub const picture_bytes = 64 * 1024 * 1024;
const picture_side = 4096;

/// Nanoseconds per Lua instruction.
const ns_per_instruction = 50;

/// The picture of `frame` takes `ns` longer: the first `times` it is drawn, for
/// something else the computer does, or `every_time`, for what the game does.
pub const Busy = struct { frame: u64, ns: u64, times: u32 = 1, every_time: bool = false };

pub const Card = struct {
    frame: gpu_timings.Frame = .{},
    /// What pictures took so far, on both sides.
    spent_ns: i96 = 0,
    /// The game being drawn: the clock reads its Lua.
    session: ?*const Session = null,
    pictures: u32 = 0,
    /// Another program on the card: what each picture takes longer, one after
    /// the other and over again, and the pass that is held up. Empty: the card
    /// is ours alone.
    others_ns: []const u64 = &.{},
    others_in: []const u8 = "main",
    /// What the first pictures it draws take longer, one each: their shaders
    /// are made, their textures are sent, and the card was asleep.
    cold_ns: []const u64 = &.{},
    /// What the first picture takes less than the ones after it: it has no
    /// frames before it to be rebuilt from.
    no_past_ns: u64 = 0,
    /// Other programs on the processor: how long making each picture stands in
    /// line for it, and how many share it with the game's Lua (that takes so
    /// many times as long). What that was so far, but for the Lua.
    held_ns: u64 = 0,
    sharing: u32 = 1,
    waited_ns: i96 = 0,
    /// One picture takes this much longer.
    busy: ?Busy = null,
    /// It saves power: every picture takes twice as long, until a model is
    /// first drawn in the plain colour a trial puts on it.
    asleep: bool = false,
    /// Every picture takes this, whatever is in it. Null: what is in it says.
    plain_ns: ?u64 = null,
    /// Light that bounces: in every picture with another number of models than
    /// it knows, it learns for this long.
    learns: ?struct { models: usize, ns: u64 } = null,
    /// So many passes more in every picture, each of next to nothing.
    small_passes: u8 = 0,
    /// What the CPU takes for each picture to bring in what comes from the
    /// disk, and how the textures stand.
    bringing_ns: u64 = 0,
    textures: ?harness.perf.TextureUse = null,
    /// What one look at the clock takes, and how many there were: with a
    /// script's lines watched it is looked at several times a line.
    look_ns: u64 = 0,
    looks: u64 = 0,
    /// How wide and high the pictures are that Materials wear, and how tall
    /// they are drawn: nearer than usual in the frames of `near`.
    side: u32 = picture_side,
    drawn_px: u32 = 0,
    near: ?struct { from: u64, until: u64, px: u32 } = null,
    /// How large it says it draws the scene.
    scene: report.Scene = .{},
    /// The Material this entity last wore in a picture, when it wore one.
    watch: ?api.Entity = null,
    watched: ?components.MaterialComponent = null,

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderFrame = renderFrame, .describeFrame = describeFrame, .describeMemory = describeMemory };

    pub fn renderer(self: *Card) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn clock(self: *Card) harness.bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = now, .waited = waited } };
    }

    /// The game stands in line for the processor.
    pub fn holdUp(self: *Card, ns: u64) void {
        self.spent_ns += ns;
        self.waited_ns += ns;
    }

    /// The game it drew is about to be gone.
    pub fn leave(self: *Card) void {
        self.session = null;
    }

    fn now(ctx: *anyopaque) i96 {
        const self: *Card = @ptrCast(@alignCast(ctx));
        self.looks += 1;
        self.spent_ns += self.look_ns;
        return self.spent_ns + luaOf(self.session) * self.sharing;
    }

    fn waited(ctx: *anyopaque) u64 {
        const self: *Card = @ptrCast(@alignCast(ctx));
        return @intCast(self.waited_ns + luaOf(self.session) * (self.sharing - 1));
    }

    /// What the Lua of the game it draws took so far.
    fn luaOf(drawn: ?*const Session) i96 {
        const session = drawn orelse return 0;
        const scripts = session.scripts orelse return 0;
        return @as(i96, @intCast(scripts.instructions_total)) * ns_per_instruction;
    }

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn renderFrame(ctx: *anyopaque, session: *Session, _: u32, _: u32) anyerror!harness.perf.RenderStats {
        const self: *Card = @ptrCast(@alignCast(ctx));
        const world = &session.world;
        // The clock never goes back: what the last game's Lua took is kept.
        self.spent_ns = now(self);
        self.waited_ns = waited(self);
        self.session = null;
        self.pictures += 1;
        self.frame = .{};
        var main_ns: u64 = empty_ns;
        var casters: u64 = 0;
        var models: usize = 0;
        for (world.entitiesWith(components.MeshRenderer)) |entity| {
            const model = world.getComponent(entity, components.MeshRenderer).?;
            if (!model.visible) continue;
            models += 1;
            if (std.mem.eql(u8, model.getMaterial(), frame_trial.plain_color)) self.asleep = false;
            main_ns += model_ns;
            if (model.cast_shadows) casters += 1;
            if (std.mem.endsWith(u8, model.getMaterial(), ".png")) main_ns += picture_ns;
            main_ns += surfaceNs(world, entity);
            const worn = world.getComponent(entity, components.MaterialComponent) orelse continue;
            if (self.watch == entity) self.watched = worn.*;
            if (worn.base_color_texture_len != 0) main_ns += picture_ns;
            if (worn.alpha < 1) main_ns += glass_ns;
        }
        for (world.entitiesWith(components.Terrain)) |entity| main_ns += ground_ns + surfaceNs(world, entity);
        const slowed: u64 = if (self.asleep) 2 else 1;
        const one_shadow_ns = casters * shadow_ns * slowed;
        var total_ns: u64 = 0;
        for (world.entitiesWith(components.LightComponent)) |entity| {
            const light = world.getComponent(entity, components.LightComponent).?;
            if (light.intensity <= 0) continue;
            main_ns += shine_ns;
            if (!light.cast_shadows) continue;
            const sun = light.kind == .directional;
            for (0..if (sun) 1 else 6) |_| {
                self.frame.add(.of(if (sun) "sun_shadow" else "point_shadow"), one_shadow_ns, 0);
                self.frame.addOwned(entity, one_shadow_ns, 0);
                total_ns += one_shadow_ns;
            }
            if (sun and light.shadow_softness > 0) {
                self.frame.add(.of("sun_blocks"), soft_ns, 0);
                total_ns += soft_ns;
            }
        }
        if (self.plain_ns) |ns| {
            self.frame = .{};
            total_ns = 0;
            main_ns = ns;
        }
        main_ns *= slowed;
        const others_ns = if (self.others_ns.len == 0) 0 else self.others_ns[self.pictures % self.others_ns.len];
        if (std.mem.eql(u8, self.others_in, "main")) main_ns += others_ns else {
            self.frame.add(.of(self.others_in), others_ns, 0);
            total_ns += others_ns;
        }
        if (self.pictures <= self.cold_ns.len) main_ns += self.cold_ns[self.pictures - 1];
        if (self.pictures == 1) main_ns -= self.no_past_ns;
        self.frame.add(.of("main"), main_ns, 0);
        total_ns += main_ns;
        if (self.learns) |light| if (light.models != models) {
            self.frame.add(.of("probe_rays"), light.ns, 0);
            total_ns += light.ns;
        };
        if (self.plain_ns == null) total_ns += self.drawDecals(world);
        for (0..self.small_passes) |index| {
            var name: [24]u8 = undefined;
            self.frame.add(.of(std.fmt.bufPrint(&name, "bloom_down{d}", .{index}) catch unreachable), small_pass_ns, 0);
            total_ns += small_pass_ns;
        }
        self.frame.span_ns = total_ns;
        const reading = session.workClock();
        const began = reading.now();
        self.holdUp(self.held_ns);
        self.spent_ns += encode_ns;
        if (self.busy) |*busy| if (session.frame == busy.frame + 1) {
            self.spent_ns += busy.ns;
            if (!busy.every_time) busy.times -= 1;
            if (busy.times == 0) self.busy = null;
        };
        var things: u64 = world.entitiesWith(components.Label).len;
        for (session.screens.shown()) |screen| things += screen.world.entityCount();
        session.screens_drawn_ns = things * thing_ns;
        self.spent_ns += session.screens_drawn_ns;
        var work = workOf(world);
        work.set(.loading, self.bringing_ns);
        for (work.values) |ns| self.spent_ns += ns;
        const encoded = reading.now() - began;
        self.spent_ns += total_ns;
        // This game's Lua is read from here on, and what it took before is not
        // this picture's.
        self.spent_ns -= luaOf(session) * self.sharing;
        self.waited_ns -= luaOf(session) * (self.sharing - 1);
        self.session = session;
        return .{ .encode_ns = @intCast(encoded), .gpu = &self.frame, .work = work, .draw_calls = @intCast(world.entitiesWith(components.MeshRenderer).len), .textures = self.textures };
    }

    fn surfaceNs(world: *const World, entity: api.Entity) u64 {
        var ns: u64 = 0;
        if (isDeep(world, entity)) ns += depth_ns;
        if (isWorn(world, entity)) ns += wear_ns;
        return ns;
    }

    fn isDeep(world: *const World, entity: api.Entity) bool {
        const material = world.getComponent(entity, components.MaterialComponent) orelse return false;
        return material.depth > 0;
    }

    /// By a `SurfaceWear` of its own, or else its parent's.
    fn isWorn(world: *const World, entity: api.Entity) bool {
        if (world.getComponent(entity, components.SurfaceWear)) |own| return own.any();
        const over = world.getComponent(world.getParent(entity) orelse return false, components.SurfaceWear) orelse return false;
        return over.any();
    }

    /// Their passes, and what those take. A model that is hidden is not drawn a
    /// second time, and nothing lies on it.
    fn drawDecals(self: *Card, world: *const World) u64 {
        const models = world.entitiesWith(components.MeshRenderer);
        var seen: u64 = 0;
        for (models) |entity| seen += @intFromBool(world.getComponent(entity, components.MeshRenderer).?.visible);
        if (seen == 0 and models.len != 0) return 0;
        var decals_ns: u64 = 0;
        var known_ns: u64 = 0;
        for (world.entitiesWith(components.Decal)) |entity| {
            const lit = world.getComponent(entity, components.Decal).?.lit;
            decals_ns += if (lit) lit_decal_ns else decal_ns;
            if (lit) known_ns = seen * again_ns;
        }
        if (known_ns != 0) self.frame.add(.of("decal_surface"), known_ns, 0);
        if (decals_ns != 0) self.frame.add(.of("decals"), decals_ns, 0);
        return decals_ns + known_ns;
    }

    fn workOf(world: *const World) harness.picture_work.Times {
        var work: harness.picture_work.Times = .initFill(0);
        for (world.entitiesWith(components.Water)) |entity| {
            const side: u64 = world.getComponent(entity, components.Water).?.resolution;
            work.getPtr(.waves).* += side * side * point_ns;
        }
        for (world.entitiesWith(components.ParticleEmitter)) |entity| {
            work.getPtr(.drawn_particles).* += particles.system.aliveCount(world, entity) * particle_ns;
        }
        work.set(.sprites, world.entitiesWith(components.Sprite).len * sprite_ns);
        for (world.entitiesWith(components.Animator)) |entity| {
            if (world.getComponent(entity, components.MeshRenderer) != null) work.getPtr(.poses).* += pose_ns;
        }
        return work;
    }

    /// Every model, light, ground and Decal by itself. The models fill the
    /// picture, and each of the others does.
    fn describeFrame(ctx: *anyopaque, arena: std.mem.Allocator, session: *Session, width: u32, height: u32) anyerror!report.Picture {
        const self: *Card = @ptrCast(@alignCast(ctx));
        const world = &session.world;
        const models = world.entitiesWith(components.MeshRenderer);
        const grounds = world.entitiesWith(components.Terrain);
        const drawn = try arena.alloc(report.Drawn, models.len + grounds.len);
        for (models, drawn[0..models.len]) |entity, *row| {
            const model = world.getComponent(entity, components.MeshRenderer).?;
            const worn = world.getComponent(entity, components.MaterialComponent);
            const texture = if (worn) |material| material.getBaseColorTexture() else if (std.mem.endsWith(u8, model.getMaterial(), ".png")) model.getMaterial() else "";
            row.* = .{
                .who = .{ .entity = entity, .name = try arena.dupe(u8, world.getName(entity) orelse "one without a name") },
                .members = try arena.dupe(u32, &.{entity}),
                .mesh = try arena.dupe(u8, model.getMesh()),
                .material = try arena.dupe(u8, model.getMaterial()),
                .texture = try arena.dupe(u8, texture),
                .deep = isDeep(world, entity),
                .worn = isWorn(world, entity),
                .triangles = 12,
                .pixels = @as(u64, width) * height / models.len,
                .ms = 0,
            };
        }
        for (grounds, drawn[models.len..]) |entity, *row| {
            const deep = isDeep(world, entity);
            const worn = isWorn(world, entity);
            row.* = .{
                .who = .{ .entity = entity, .name = try arena.dupe(u8, world.getName(entity) orelse "one without a name") },
                .sort = .terrain,
                .members = if (deep or worn) try arena.dupe(u32, &.{entity}) else &.{},
                .deep = deep,
                .worn = worn,
                .triangles = 9000,
                .pixels = @as(u64, width) * height,
                .ms = 0,
            };
        }
        const lying = world.entitiesWith(components.Decal);
        const decals = try arena.alloc(report.Decals, lying.len);
        var lit = false;
        for (lying, decals) |entity, *row| {
            const decal = world.getComponent(entity, components.Decal).?;
            lit = lit or decal.lit;
            row.* = .{
                .who = .{ .entity = entity, .name = try arena.dupe(u8, world.getName(entity) orelse "one without a name") },
                .lit = @intFromBool(decal.lit),
                .only_parent = @intFromBool(decal.only_parent),
                .pixels = @as(u64, width) * height,
            };
        }
        const shining = world.entitiesWith(components.LightComponent);
        const lights = try arena.alloc(report.Light, shining.len);
        for (shining, lights) |entity, *row| row.* = .{
            .who = .{ .entity = entity, .name = try arena.dupe(u8, world.getName(entity) orelse "one without a name") },
            .members = try arena.dupe(u32, &.{entity}),
            .kind = if (world.getComponent(entity, components.LightComponent).?.kind == .directional) .sun else .point,
            .ms = 0,
            .range = 10,
        };
        return .{ .scene = self.scene, .drawn = drawn, .lights = lights, .decals = decals, .under_decals = if (lit) 12 * models.len else 0, .casting_triangles = 12 * models.len };
    }

    /// Each picture a Material wears, once.
    fn describeMemory(ctx: *anyopaque, arena: std.mem.Allocator, session: *Session, _: u32, _: u32) anyerror![]const harness.memory_report.Held {
        const self: *Card = @ptrCast(@alignCast(ctx));
        const bytes = @as(u64, picture_bytes / picture_side / picture_side) * self.side * self.side;
        const is_near = if (self.near) |near| session.frame >= near.from and session.frame < near.until else false;
        const drawn_px = if (is_near) self.near.?.px else self.drawn_px;
        var pictures: std.StringArrayHashMapUnmanaged(harness.memory_report.Held) = .empty;
        for (session.world.entitiesWith(components.MaterialComponent)) |entity| {
            const file = session.world.getComponent(entity, components.MaterialComponent).?.getBaseColorTexture();
            if (file.len == 0) continue;
            const name = try arena.dupe(u8, file);
            try pictures.put(arena, name, .{ .kind = .textures, .name = name, .room = .{ .card = bytes }, .about = .{ .texture = .{ .width = self.side, .height = self.side, .drawn_px = drawn_px } } });
        }
        return pictures.values();
    }
};

/// An empty project, played on the exact card.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    card: *Card,

    pub fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "perf", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const card = try allocator.create(Card);
        card.* = .{};
        session.setPerfClock(card.clock());
        session.setRenderer(card.renderer());
        return .{ .tmp = tmp, .root = root, .session = session, .card = card };
    }

    pub fn deinit(self: *Fixture) void {
        self.session.setPerfClock(null);
        self.session.deinit();
        allocator.destroy(self.card);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn write(self: *Fixture, relative: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
    }

    pub fn spawn(self: *Fixture, name: []const u8, components_json: []const u8) !api.Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    /// What a run plays is the scene's file.
    pub fn save(self: *Fixture) !void {
        try self.session.ops().saveScene(self.session.scene_path.?);
    }

    /// Ask for a report. Its run is over after it, and so is the clock's
    /// reading of that run's Lua.
    pub fn ask(self: *Fixture, request: api.PerfReportRequest) !api.PerfReport {
        defer self.card.leave();
        return self.session.ops().perfReport(allocator, request);
    }
};
