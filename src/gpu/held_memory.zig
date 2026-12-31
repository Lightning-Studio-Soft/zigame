//! **What the graphics card holds, and for what** (docs/TESTING.md → "What
//! holds the memory?"): every texture and model by its file, the ground by the
//! entity it is made for, and what the renderer draws into and from by its use.
//!
//! A walk over the renderer's own textures and buffers, made when somebody
//! asks: a game nobody asks about pays nothing for it. The sizes are what each
//! handle says of itself. Every part that keeps one is named here by hand:
//! `held_memory_names_tests.zig` finds a field of the renderer's that isn't, and
//! `held_memory_tests.zig` counts them against what the device says is alive.
const std = @import("std");
const wgpu = @import("wgpu");
const dvui = @import("dvui");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const texture_mod = @import("../assets/texture.zig");
const asset_cache = @import("../assets/cache.zig");
const frame_report = @import("../harness/frame_report.zig");
const report = @import("../harness/memory_report.zig");
const forward = @import("forward_pipeline.zig");
const kept_gather = @import("kept_gather.zig");
const light_picture = @import("light_picture.zig");
const path_tracer = @import("path_tracer.zig");
const reflection_probes = @import("reflection_probes.zig");
const passes = @import("passes.zig");
const screen_pass = @import("screen_pass.zig");
const trace_scene = @import("trace_scene.zig");
const HudOverlay = @import("hud_dvui.zig").HudOverlay;
const ModelViews = @import("model_views.zig").ModelViews;
const PostEffects = @import("post_effects.zig").PostEffects;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Allocator = std.mem.Allocator;
const Error = error{OutOfMemory};
const Held = report.Held;
const Texture = texture_mod.Texture;

/// What a renderer holds, being written down. Everything in it is `arena`'s.
pub const List = struct {
    arena: Allocator,
    held: std.ArrayList(Held) = .empty,
    /// What was counted: a texture or a buffer that two parts share belongs
    /// to the first that is asked for it.
    seen: std.AutoHashMapUnmanaged(usize, void) = .empty,
    textures: usize = 0,
    buffers: usize = 0,
    /// Textures of a format `blockOf` doesn't know. They count for four bytes a pixel, which
    /// may be wrong.
    unknown: usize = 0,

    pub fn init(arena: Allocator) List {
        return .{ .arena = arena };
    }

    /// A part of the picture by its use, and the textures and buffers it
    /// keeps. Nothing when it keeps none.
    pub fn use(self: *List, name: []const u8, handles: anytype) Error!void {
        try self.usedBy(name, try self.bytesOf(handles));
    }

    fn usedBy(self: *List, name: []const u8, bytes: u64) Error!void {
        if (bytes != 0) try self.held.append(self.arena, .{ .kind = .picture, .name = name, .is_file = false, .room = .{ .card = bytes } });
    }

    /// `use`, for one that is a single texture: its size is told too.
    fn useTexture(self: *List, name: []const u8, handle: wgpu.WGPUTexture) Error!void {
        const before = self.held.items.len;
        try self.use(name, handle);
        if (self.held.items.len == before) return;
        self.held.items[before].about = .{ .texture = .{
            .width = wgpu.wgpuTextureGetWidth(handle),
            .height = wgpu.wgpuTextureGetHeight(handle),
            .pictures = wgpu.wgpuTextureGetDepthOrArrayLayers(handle),
        } };
    }

    /// The bytes of what `part` keeps on the card: a texture, a buffer, a
    /// mesh, a struct with a `texture`, and optionals, pointers, arrays,
    /// slices and tuples of them. What was counted before is 0.
    fn bytesOf(self: *List, part: anytype) Error!u64 {
        const Part = @TypeOf(part);
        if (Part == wgpu.WGPUTexture) return if (try self.isNew(part)) self.textureBytes(part.?) else 0;
        if (Part == wgpu.WGPUBuffer) return if (try self.isNew(part)) wgpu.wgpuBufferGetSize(part) else 0;
        var total: u64 = 0;
        switch (@typeInfo(Part)) {
            .optional => if (part) |there| {
                total = try self.bytesOf(there);
            },
            .pointer => |pointer| {
                if (pointer.size == .one) return self.bytesOf(part.*);
                for (part) |*one| total += try self.bytesOf(one);
            },
            .array => for (&part) |*one| {
                total += try self.bytesOf(one);
            },
            .@"struct" => |shape| {
                if (Part == forward.MeshBuffer) {
                    // Only the levels actually made were written.
                    for (part.allLevels()) |*level| total += try self.bytesOf(level.index_buffer);
                    return total + try self.bytesOf(.{ part.vertex_buffer, part.index_buffer, part.skin_vertex_buffer, part.color_buffer, part.uv_pair_buffer, part.outline_normal_buffer }) + if (part.shapes) |*moves| try self.bytesOf(.{ moves.first, moves.shapes, moves.moves }) else 0;
                }
                if (!shape.is_tuple) return self.bytesOf(part.texture);
                inline for (part) |one| total += try self.bytesOf(one);
            },
            else => @compileError("no texture and no buffer in a " ++ @typeName(Part)),
        }
        return total;
    }

    fn isNew(self: *List, handle: anytype) Error!bool {
        const there = handle orelse return false;
        if ((try self.seen.getOrPut(self.arena, @intFromPtr(there))).found_existing) return false;
        if (@TypeOf(handle) == wgpu.WGPUTexture) self.textures += 1 else self.buffers += 1;
        return true;
    }

    /// Every level of every layer, as the card keeps them.
    fn textureBytes(self: *List, texture: *wgpu.struct_WGPUTextureImpl) u64 {
        const block: Block = blockOf(wgpu.wgpuTextureGetFormat(texture)) orelse unknown: {
            self.unknown += 1;
            break :unknown .{ .side = 1, .bytes = 4 };
        };
        var width = wgpu.wgpuTextureGetWidth(texture);
        var height = wgpu.wgpuTextureGetHeight(texture);
        var level: u64 = 0;
        for (0..wgpu.wgpuTextureGetMipLevelCount(texture)) |_| {
            level += @as(u64, (width + block.side - 1) / block.side) * ((height + block.side - 1) / block.side) * block.bytes;
            width = @max(width / 2, 1);
            height = @max(height / 2, 1);
        }
        return level * wgpu.wgpuTextureGetDepthOrArrayLayers(texture) * wgpu.wgpuTextureGetSampleCount(texture);
    }
};

/// A square of pixels a format keeps together, and the bytes of it.
const Block = struct { side: u32, bytes: u32 };

/// Null for a format the engine doesn't draw with yet: add it here with its first texture.
fn blockOf(format: wgpu.WGPUTextureFormat) ?Block {
    return switch (format) {
        wgpu.WGPUTextureFormat_R8Unorm => .{ .side = 1, .bytes = 1 },
        wgpu.WGPUTextureFormat_R16Float, wgpu.WGPUTextureFormat_Depth16Unorm => .{ .side = 1, .bytes = 2 },
        wgpu.WGPUTextureFormat_RGBA16Float, wgpu.WGPUTextureFormat_RG32Uint => .{ .side = 1, .bytes = 8 },
        wgpu.WGPUTextureFormat_RGBA32Float, wgpu.WGPUTextureFormat_RGBA32Uint => .{ .side = 1, .bytes = 16 },
        wgpu.WGPUTextureFormat_BC4RUnorm => .{ .side = 4, .bytes = 8 },
        wgpu.WGPUTextureFormat_BC7RGBAUnorm, wgpu.WGPUTextureFormat_BC7RGBAUnormSrgb, wgpu.WGPUTextureFormat_BC5RGUnorm => .{ .side = 4, .bytes = 16 },
        wgpu.WGPUTextureFormat_RGBA8Unorm,
        wgpu.WGPUTextureFormat_RGBA8UnormSrgb,
        wgpu.WGPUTextureFormat_BGRA8Unorm,
        wgpu.WGPUTextureFormat_BGRA8UnormSrgb,
        wgpu.WGPUTextureFormat_RGB10A2Unorm,
        wgpu.WGPUTextureFormat_RG16Float,
        wgpu.WGPUTextureFormat_R32Float,
        wgpu.WGPUTextureFormat_R32Uint,
        wgpu.WGPUTextureFormat_Depth32Float,
        => .{ .side = 1, .bytes = 4 },
        else => null,
    };
}

/// Everything `renderer` keeps. `drawn` is what the last picture was made of
/// (`frame_costs.zig`): how large each texture was in it.
pub fn collect(list: *List, renderer: *WorldRenderer, world: *const World, drawn: []const frame_report.Texture) Error!void {
    try textureFiles(list, renderer, drawn);
    try modelFiles(list, renderer);
    try grounds(list, renderer, world);
    try parts(list, renderer);
}

// ─── By file ───────────────────────────────────────────────────────────────

fn textureFiles(list: *List, renderer: *WorldRenderer, drawn: []const frame_report.Texture) Error!void {
    const assets = &renderer.assets;
    // A picture can be there more than once: as it is, and as a material
    // wears it.
    var rows: std.StringArrayHashMapUnmanaged(Held) = .empty;
    for (assets.textureMaps()) |map| {
        var entries = map.iterator();
        while (entries.next()) |entry| {
            const texture = entry.value_ptr.* orelse continue;
            const slot = try rows.getOrPut(list.arena, entry.key_ptr.*);
            if (!slot.found_existing) {
                const name = try list.arena.dupe(u8, entry.key_ptr.*);
                slot.key_ptr.* = name;
                slot.value_ptr.* = .{ .kind = .textures, .name = name, .room = .{}, .about = .{ .texture = .{
                    .pictures = 1,
                    .compress_off = if (assets.settings.get(name)) |settings| !settings.compress else false,
                    .drawn_px = for (drawn) |*shown| {
                        if (std.mem.eql(u8, shown.path, name)) break shown.drawn_px;
                    } else 0,
                } } };
            }
            slot.value_ptr.room.card += try list.bytesOf(texture.texture);
            if (texture.stream) |streamed| slot.value_ptr.room.card += try list.bytesOf(streamed.arriving());
            look(&slot.value_ptr.about.texture, texture);
        }
    }
    if (renderer.lut) |*lut| if (lut.texture) |*texture| try list.held.append(list.arena, .{
        .kind = .textures,
        .name = try list.arena.dupe(u8, lut.path),
        .room = .{ .card = try list.bytesOf(texture.texture) },
    });
    try list.held.appendSlice(list.arena, rows.values());
}

/// The largest of the pictures speaks for them, and of two as large the one
/// that has more of it here.
fn look(about: *report.Texture, texture: *const Texture) void {
    var seen: report.Texture = .{ .width = texture.width, .height = texture.height };
    if (texture.top > 0) seen.part = .{
        .width = wgpu.wgpuTextureGetWidth(texture.texture),
        .height = wgpu.wgpuTextureGetHeight(texture.texture),
        // What leaves levels out and is no stream's was too large for the card.
        .why = if (texture.stream) |streamed| streamed.lack() orelse .card else .card,
    };
    const whole = std.math.order(pixelsOf(.{ seen.width, seen.height }), pixelsOf(.{ about.width, about.height }));
    if (whole == .lt or (whole == .eq and pixelsOf(seen.here()) <= pixelsOf(about.here()))) return;
    about.width = seen.width;
    about.height = seen.height;
    about.part = seen.part;
    about.compressed = texture.coding != .rgba8;
}

fn pixelsOf(size: [2]u32) u64 {
    return @as(u64, size[0]) * size[1];
}

/// A model file twice: the pictures inside it, and its triangles.
fn modelFiles(list: *List, renderer: *WorldRenderer) Error!void {
    var entries = renderer.assets.meshes.iterator();
    while (entries.next()) |entry| {
        const asset: *asset_cache.MeshAsset = entry.value_ptr.* orelse continue;
        const name = try list.arena.dupe(u8, entry.key_ptr.*);
        var pictures: report.Texture = .{ .pictures = 0 };
        var bytes: u64 = 0;
        for (asset.textures) |*slot| if (slot.*) |*texture| {
            pictures.pictures += 1;
            bytes += try list.bytesOf(texture.texture);
            if (texture.stream) |streamed| bytes += try list.bytesOf(streamed.arriving());
            look(&pictures, texture);
        };
        for (asset.layers) |*slot| if (slot.*) |*layers| {
            for ([_]*const ?Texture{ &layers.colors, &layers.numbers }) |maps| if (maps.*) |*texture| {
                pictures.pictures += texture.layers;
                bytes += try list.bytesOf(texture.texture);
                look(&pictures, texture);
            };
        };
        if (bytes != 0) try list.held.append(list.arena, .{ .kind = .textures, .name = name, .room = .{ .card = bytes }, .about = .{ .texture = pictures } });
        try list.held.append(list.arena, .{
            .kind = .models,
            .name = name,
            .room = .{ .card = try list.bytesOf(asset.buffers), .beside = asset.model.arena.queryCapacity() },
            .about = .{ .model = .{ .triangles = trianglesOf(asset.buffers) } },
        });
    }
}

fn trianglesOf(buffers: []const forward.MeshBuffer) u64 {
    var total: u64 = 0;
    for (buffers) |*mesh| total += (if (mesh.index_buffer != null) mesh.index_count else mesh.vertex_count) / 3;
    return total;
}

// ─── What the engine made for an entity ────────────────────────────────────

fn grounds(list: *List, renderer: *WorldRenderer, world: *const World) Error!void {
    const Made = struct {
        list: *List,
        world: *const World,
        rows: std.AutoArrayHashMapUnmanaged(Entity, Held) = .empty,

        fn add(self: *@This(), entity: Entity, handles: anytype) Error!void {
            const slot = try self.rows.getOrPut(self.list.arena, entity);
            if (!slot.found_existing) slot.value_ptr.* = .{ .kind = .models, .name = "", .is_file = false, .room = .{} };
            slot.value_ptr.room.card += try self.list.bytesOf(handles);
        }

        /// Its rows, each with the entity's name and the setting that makes
        /// it as large as it is.
        fn finish(self: *@This(), comptime what: []const u8, setting: []const u8) Error!void {
            for (self.rows.keys(), self.rows.values()) |entity, *held| {
                held.about = .{ .setting = setting };
                held.name = if (self.world.getName(entity)) |name| try std.fmt.allocPrint(self.list.arena, what ++ " of {s}", .{name}) else what;
                if (held.room.total() != 0) try self.list.held.append(self.list.arena, held.*);
            }
            self.rows.clearRetainingCapacity();
        }
    };
    var made: Made = .{ .list = list, .world = world };
    var terrains = renderer.terrain_meshes.iterator();
    while (terrains.next()) |entry| try made.add(entry.key_ptr.*, &entry.value_ptr.buffer);
    for (renderer.height_terrains.tiles.items) |*tile| try made.add(tile.owner.entity, .{ tile.vertices, tile.input });
    var cuts = renderer.height_terrains.cuts.iterator();
    while (cuts.next()) |entry| try made.add(entry.key_ptr.tile.entity, entry.value_ptr.indices);
    var painted = renderer.grounds.iterator();
    while (painted.next()) |entry| {
        const ground = entry.value_ptr.*;
        try made.add(entry.key_ptr.*, .{ ground.params, ground.colors, ground.normals, ground.masks });
    }
    try made.finish("the ground", "the `resolution` of its Terrain");
    var chunks = renderer.chunk_buffers.iterator();
    while (chunks.next()) |entry| try made.add(entry.key_ptr.entity, &entry.value_ptr.buffer);
    try made.finish("the chunks", "the `detail` or the `resolution` of its Planet");
    inline for (.{ renderer, &renderer.past_aside }) |line| {
        var waters = line.water_meshes.iterator();
        while (waters.next()) |entry| {
            const numbers: wgpu.WGPUBuffer = if (entry.value_ptr.look) |deep| deep.numbers else null;
            const rings: ?screen_pass.Surface = if (entry.value_ptr.look) |deep| deep.ripples else null;
            try made.add(entry.key_ptr.*, .{ &entry.value_ptr.buffer, numbers, rings });
        }
    }
    try made.finish("the water", "the `resolution` of its Water");
    inline for (.{ renderer, &renderer.past_aside }) |line| {
        var cloths = line.cloth_meshes.iterator();
        while (cloths.next()) |entry| try made.add(entry.key_ptr.*, &entry.value_ptr.buffer);
    }
    try made.finish("the cloth", "the `cols` and `rows` of its Cloth");
    var emitters = renderer.gpu_particles.states.iterator();
    while (emitters.next()) |entry| try made.add(entry.key_ptr.*, .{ entry.value_ptr.particles, entry.value_ptr.params });
    try made.finish("the particles", "the `max_particles` of its ParticleEmitter");
    var crowds = renderer.crowd_draw.states.iterator();
    while (crowds.next()) |entry| {
        const state = entry.value_ptr.*;
        try made.add(entry.key_ptr.*, .{ state.rows, state.placed, state.params, state.lists, state.args, state.readbacks[0].buffer, state.readbacks[1].buffer });
        for (&state.motion) |*slot| if (slot.*) |*places| try made.add(entry.key_ptr.*, .{ places.history, places.before });
        if (state.atlas) |*atlas| try made.add(entry.key_ptr.*, .{ atlas.texture, atlas.albedo_texture, atlas.glow_texture });
    }
    try made.finish("the crowd", "the `capacity` of its Crowd");
}

// ─── What the picture is drawn into and from ───────────────────────────────

fn parts(list: *List, renderer: *WorldRenderer) Error!void {
    const pipeline = &renderer.pipeline;
    const post = &renderer.post;
    try list.useTexture("the sun's shadows", pipeline.csm_texture);
    try list.use("the sun's shadows on fur", .{ pipeline.things_texture, pipeline.coats_texture });
    const fur = &renderer.fur_cache;
    var coats = fur.coats.valueIterator();
    while (coats.next()) |coat| if (coat.maps) |*maps| try list.use("the coats of fur", .{ maps.shape, maps.color, maps.state });
    var edges = fur.edges.valueIterator();
    while (edges.next()) |edge| try list.use("the coats of fur", .{edge.handle});
    for (fur.undercoats.values()) |*undercoat| try list.use("the coats of fur", .{undercoat.heights.handle});
    try list.use("the lamps' shadows", .{ pipeline.point_shadow_texture, pipeline.spot_shadow_texture });
    try list.use("the shadows of what stands still, a second time", &renderer.shadow_maps.backs);
    if (renderer.shadow_maps.drawer) |*drawer| try list.use("what the kept shadows are drawn from", .{
        drawer.casters.handle, drawer.runs.handle, drawer.listed.handle, drawer.arguments.handle, drawer.views.handle, drawer.lights.handle,
    });
    if (renderer.contact_pass) |*made| try list.use("the numbers of the contact shadows", .{made.buffer});
    if (renderer.contact_pass) |*made| try list.use("the picture before its contact shadows", .{made.picture});
    try list.use("the picture before the game's own shader", .{ &renderer.screen_shaders.scratch, renderer.screen_shaders.buffer });
    var photos: u64 = 0;
    for (&renderer.assets.photos) |*slot| if (slot.*) |*photo| {
        photos += try list.bytesOf(photo.material);
    };
    try list.usedBy("the photos the player took", photos);
    if (renderer.light_picture) |*made| try lightPicture(list, made);
    // A light that is still being made has the numbers of its picture already.
    if (renderer.bounced.behind.coming) |coming| try lightPicture(list, &coming.picture);
    const screen: ?screen_pass.Surface = if (renderer.upscaler) |*made| made.screen else null;
    if (renderer.frame_size.resized()) try list.use("the scene at its own resolution", .{ post.hdr, pipeline.depth_texture, screen });
    // What was not counted above.
    try list.use("the picture before its effects", .{ post.hdr, post.ldr, pipeline.depth_texture, screen });
    if (pipeline.water.made) |*made| try list.use("what is seen through water", .{ made.light, made.depth, made.calm, made.no_chops, pipeline.water.passes.buffers(), renderer.looks.fade.before });
    if (pipeline.water.chops) |*chops| try list.use("the small waves of water", .{ chops.squares, chops.numbers });
    try effects(list, renderer);
    try effectFiles(list, renderer);
    try sky(list, renderer);
    try bouncedLight(list, renderer);
    try crowdParts(list, renderer);
    try list.use("the built-in shapes", &renderer.meshes);
    try list.use("where each thing stands", .{ renderer.instance_buffer, renderer.sprite_instance_buffer, renderer.particle_instance_buffer, renderer.strip_buffer, renderer.decal_pipeline.instance_buffer });
    var bodies: u64 = try list.bytesOf(.{ pipeline.joint_buffer, renderer.morphs.weights.handle });
    inline for (.{ renderer, &renderer.past_aside }) |line| {
        var morphs = line.morph_buffers.valueIterator();
        while (morphs.next()) |morph| bodies += try list.bytesOf(.{ morph.buffer, morph.rest });
    }
    try list.usedBy("poses and faces", bodies);
    // The effects time their own passes where no host does.
    var timing: u64 = 0;
    for ([_]*const passes.FrameClock{ &renderer.frame_clock, &renderer.effect_draw.meter.clock }) |clock| timing += try timedBy(list, clock);
    try list.usedBy("the timing of the passes", timing);
    try small(list, renderer);
}

/// What one line of frames is made with and measured from, by its use
/// (`frame_past.zig`). `rebuilt` to `before` are what a `rendering.resolution`
/// keeps (docs/RENDERING.md → "Render scale").
const Line = struct {
    rebuilt: u64 = 0,
    changes: u64 = 0,
    motion: u64 = 0,
    before: u64 = 0,
    effects: u64 = 0,
    effect_numbers: u64 = 0,
    reflections: u64 = 0,
    reflection_numbers: u64 = 0,

    /// `line` is a `FramePast`, or the renderer for the line it draws.
    fn of(list: *List, line: anytype) Error!Line {
        var self: Line = .{};
        if (line.temporal) |*made| {
            self.rebuilt = try list.bytesOf(made.follow);
            for (&made.pasts) |*past| self.rebuilt += try list.bytesOf(.{ past.picture, past.kept, past.unrest });
            self.effect_numbers += try list.bytesOf(.{ made.none, made.uniforms });
        }
        if (line.layer_change) |*made| self.changes = try list.bytesOf(.{ &made.lumas.values, &made.layers, made.placeholder, made.uniforms });
        if (line.velocity) |*made| {
            self.motion = try list.bytesOf(.{ made.texture, made.uniform_buffer });
            self.before = try list.bytesOf(.{ made.moved_buffer, made.sprites.before, made.crowd_motion.frame_buffer });
        }
        if (line.motion.joints_before) |*joints| self.before += try list.bytesOf(joints.buffer);
        var shapes = line.motion.shapes.valueIterator();
        while (shapes.next()) |shape| self.before += try list.bytesOf(shape.buffer);
        for ([_]*?PostEffects{ &line.effects, &line.shown_effects }) |slot| if (slot.*) |*made| {
            self.effects += try list.bytesOf(.{ &made.scratch, &made.paint, made.distances, made.ao, &made.half, &made.streaks, &made.history });
            self.effect_numbers += try list.bytesOf(.{ made.uniform_buffer, made.placeholder });
        };
        if (line.reflections) |*made| {
            if (made.sized) |*sized| self.reflections = try list.bytesOf(.{ &sized.surface, sized.nearest, sized.picture });
            for (&made.rays) |*slot| if (slot.*) |*rays| {
                self.reflections += try list.bytesOf(.{ rays.trace, rays.reach, rays.held });
            };
            self.reflection_numbers = try list.bytesOf(.{ made.uniform_buffer, made.placeholder });
            if (made.settling) |*settling| self.reflection_numbers += try list.bytesOf(settling.uniforms);
        }
        return self;
    }

    fn total(self: *const Line) u64 {
        var sum: u64 = 0;
        inline for (@typeInfo(Line).@"struct".field_names) |name| sum += @field(self, name);
        return sum;
    }
};

fn effects(list: *List, renderer: *WorldRenderer) Error!void {
    var line: Line = try .of(list, renderer);
    // What only one line has: 1.0's own motion pass.
    if (renderer.mesh_velocity) |*made| {
        line.motion += try list.bytesOf(.{ made.velocity_texture, made.depth_texture, made.uniform_buffer });
        line.before += try list.bytesOf(made.previous);
    }
    try list.usedBy("the frames a picture is rebuilt from", line.rebuilt);
    // The finished picture is every line's.
    if (renderer.upscaler) |*made| {
        try list.use("the picture at its full size", made.whole);
        line.effect_numbers += try list.bytesOf(made.uniforms);
    }
    try list.usedBy("where glass and particles changed the picture", line.changes);
    try list.usedBy("how fast each pixel moves", line.motion);
    try list.usedBy("where everything was a frame ago", line.before);
    try list.use("glow", &renderer.post.bloom_mips);
    try list.usedBy("screen effects", line.effects);
    try list.usedBy("the numbers of the effects", line.effect_numbers);
    try list.usedBy("reflections on wet and shiny things", line.reflections);
    try list.usedBy("the numbers of the reflections", line.reflection_numbers);
    // After a picture somebody asked for, the window's own frames wait beside
    // it; when the window goes on, a few numbers are left of the picture's.
    const other: Line = try .of(list, &renderer.past_aside);
    try list.usedBy(if (renderer.past_of_readbacks) "what the window goes on from" else "what the last picture asked for left", other.total());
    if (renderer.pipeline.layered.made) |*made| try list.use("what is behind glass", .{ made.behind, made.screen });
    if (renderer.decal_surface) |*under| try list.use("the surfaces under lit decals", .{ under.texture, under.instances });
    if (renderer.views.made) |*made| {
        if (made.sized) |*sized| try list.use("the view of what a picture costs", .{ sized.numbers, sized.depth });
        try list.use("the numbers of the view", .{ made.uniforms, made.box_buffer });
    }
    const overlay = &renderer.overlay;
    try list.use("lines over the picture", .{ overlay.uniform_buffer, overlay.vertex_buffer, overlay.surface.multisampled, overlay.surface.resolved });
}

/// What the effect files play with (docs/EFFECTS.md). How much of it there is
/// goes by the picture that had the most.
fn effectFiles(list: *List, renderer: *WorldRenderer) Error!void {
    const made = &renderer.effect_draw;
    const moved = &made.simulation;
    const drawn = &made.drawing;
    const sheets = &made.pictures;
    const half = &made.half;
    try list.use("the particles of the effects", .{
        moved.particles.handle,   moved.emitters.handle,     moved.steps.handle,       moved.blocks.handle,       moved.tables.handle,
        moved.points.handle,      moved.view.handle,         moved.runs.handle,        moved.no_depth,            drawn.shows.handle,
        drawn.blocks.handle,      drawn.drawn.handle,        drawn.entries.handle,     drawn.entries_back.handle, drawn.counts.handle,
        drawn.sums.handle,        drawn.arguments.handle,    drawn.rounds.handle,      drawn.look.handle,         drawn.clouds.list.handle,
        made.strips.lines.handle, made.strips.pieces.handle, made.strips.smoke.handle,
    });
    try list.use("the pictures of the effects", .{ &sheets.small, &sheets.large, &sheets.marks });
    try list.use("what the effects draw into", .{
        &made.screen.behind,        &made.screen.offsets, made.screen.veils.handle, &made.facing.sheet,
        &half.picture,              &half.depth,          &half.facing,             half.look.handle,
        made.small.uniforms.handle,
    });
    var air: u64 = 0;
    for (made.airs.kept) |slot| if (slot) |box| {
        const cells = &box.air;
        air += try list.bytesOf(.{
            &cells.air,                &cells.stuff,    cells.pressure.handle, cells.crowding.handle, cells.params.handle,
            cells.level_params.handle, box.data.handle, box.heat.handle,
        });
    };
    try list.usedBy("the live smoke and fire of the effects", air);
}

/// The rows of `gpu/air.zig`: a picture of the scene, a screenshot and a
/// probe's capture each have their own air.
pub const air_row = "the air that light shines through";
pub const full_sky_row = "the full sky";
/// The row of `gpu/clouds.zig`: their shapes, and a picture of them for each view.
pub const cloud_row = "the clouds";
/// The row of `gpu/downfall.zig`: the drops, and a map from above for each view.
pub const downfall_row = "rain, snow and sand";

fn sky(list: *List, renderer: *WorldRenderer) Error!void {
    const maps = &renderer.environment_maps;
    try list.use("the sky and its light", .{ maps.specular, maps.background, maps.brdf_lut, &maps.retired });
    if (renderer.air) |*state| {
        const air = state.air.held();
        const before = list.held.items.len;
        try list.use(air_row, .{ &air.fog, &air.numbers, air.blocks, air.block_tiles });
        if (list.held.items.len != before) list.held.items[before].about = .{ .setting = "`air_quality` in the project's rendering settings" };
        try list.use(full_sky_row, &air.sky);
    }
    if (renderer.clouds) |*state| {
        const clouds = state.clouds.held();
        const before = list.held.items.len;
        try list.use(cloud_row, .{ clouds.shapes, &clouds.pictures, &clouds.numbers });
        if (list.held.items.len != before) list.held.items[before].about = .{ .setting = "`cloud_quality` in the project's rendering settings" };
    }
    if (renderer.downfall) |*state| {
        const falling = state.downfall.held();
        const before = list.held.items.len;
        try list.use(downfall_row, .{ &falling.maps, &falling.numbers, &falling.buffers });
        if (list.held.items.len != before) list.held.items[before].about = .{ .setting = "`weather_quality` in the project's rendering settings" };
    }
    var bytes: u64 = 0;
    for ([_]*const reflection_probes.Captures{ &renderer.probes, &renderer.still_probes }) |shown| {
        var captures = shown.valueIterator();
        while (captures.next()) |capture| bytes += try list.bytesOf(.{ capture.cube, capture.panorama, if (capture.before) |before| before.panorama else null, capture.rotation_buffer, capture.env_buffer });
    }
    try list.usedBy("reflection probes", bytes);
}

/// The textures and numbers of a picture that light bounces in.
fn lightPicture(list: *List, made: *light_picture.LightPicture) Error!void {
    try list.use("the picture of the light that has bounced", .{ made.drawer.camera, made.camera, made.far_part, made.far_nothing, made.keep_view });
    for (&made.held) |*held| try list.use("the picture of the light that has bounced", .{ held.depth, held.faces, held.coarse, held.parts, held.parts_before, held.had, held.gathered, held.air, held.toon, held.few, held.few_groups, held.asks, held.asks_groups });
    for (&made.held) |*held| try list.use("the light of what is far away", .{ held.far, held.far_groups, held.far_sums });
    for (&made.known) |*known| {
        for (&known.kept) |*kept| if (kept.*) |*held| try list.use("the light of what is far away", .{ held.known, held.lit, held.tests, held.made });
        try list.use("the light of what is far away", .{ known.view, known.view_again });
    }
}

/// What an Environment's `bounced_light` keeps (`bounced_light.zig`): the light
/// the probes know, in a window and in what is drawn beside it, and all that
/// rays can meet. And what a path-traced picture was made in.
fn bouncedLight(list: *List, renderer: *WorldRenderer) Error!void {
    const light = &renderer.bounced;
    var bytes: u64 = 0;
    for (light.fields()) |kept| if (kept) |field| {
        const probes = &field.probes;
        bytes += try list.bytesOf(.{ probes.texture, probes.known.texture, probes.known.has, probes.known.due, probes.frame, probes.work, probes.rays, probes.memory, probes.places, probes.guides });
        bytes += try metByRays(list, &field.collector.scene);
    };
    if (bytes != 0) try list.held.append(list.arena, .{
        .kind = .picture,
        .name = "the light that bounces",
        .is_file = false,
        .room = .{ .card = bytes },
        .about = .{ .setting = "the `bounced_light` of the Environment" },
    });
    var traced: u64 = 0;
    if (light.paths) |*tracer| traced += try tracedInto(list, tracer);
    if (light.job) |job| {
        traced += try tracedInto(list, &job.tracer);
        traced += try list.bytesOf(.{ job.scene, job.environment });
        traced += try metByRays(list, &job.collector.scene);
    }
    try list.usedBy("a path-traced picture", traced);
}

fn metByRays(list: *List, scene: *const trace_scene.TraceScene) Error!u64 {
    return list.bytesOf(.{ scene.pool.buffer, scene.world_buffer, scene.frame_buffer, scene.tiles.texture });
}

fn tracedInto(list: *List, tracer: *const path_tracer.PathTracer) Error!u64 {
    return try list.bytesOf(.{ tracer.frame, tracer.shown, tracer.sums, tracer.seen }) + try timedBy(list, &tracer.clock);
}

fn timedBy(list: *List, clock: *const passes.FrameClock) Error!u64 {
    const timers = clock.timers orelse return 0;
    var bytes = try list.bytesOf(timers.resolve);
    for (timers.readbacks) |*readback| bytes += try list.bytesOf(readback.buffer);
    return bytes;
}

fn crowdParts(list: *List, renderer: *WorldRenderer) Error!void {
    const crowd = &renderer.crowd_draw;
    var bytes: u64 = 0;
    for (crowd.vats.items) |baked| {
        if (!baked.has_mesh) continue;
        bytes += try list.bytesOf(&baked.mesh);
        if (!baked.failed) bytes += try list.bytesOf(baked.gpu.frames);
    }
    try list.usedBy("the crowds' baked animation", bytes);
    const hidden = &renderer.hiding.pyramid;
    try list.use("what hides other things", .{ hidden.occluder_uniform, hidden.places, hidden.level_uniform, hidden.params_buffer, hidden.pyramid, hidden.dummy_pyramid, hidden.dummy_params });
    if (renderer.kept.gather) |*gather| try gatherParts(list, "things that stand still", gather);
    if (renderer.height_scatter.growth.gather) |*gather| try gatherParts(list, "what grows on the ground", gather);
}

/// What a kept draw is drawn from (`kept_gather.zig`), and what it is tested with.
fn gatherParts(list: *List, name: []const u8, gather: *kept_gather.Gather) Error!void {
    var bytes = try list.bytesOf(.{
        gather.rows.handle,     gather.changed.handle,         gather.places.handle, gather.picks.handle,
        gather.gathered.handle, gather.gathered_before.handle, gather.scatter_sizes, gather.gather_sizes,
        gather.models.handle,
    });
    if (gather.hider) |*hider| {
        bytes += try list.bytesOf(.{ hider.runs.handle, hider.work.handle, hider.arguments.handle });
        for (hider.slots) |*slot| bytes += try list.bytesOf(slot.buffer.handle);
    }
    try list.usedBy(name, bytes);
}

/// The tables every picture is drawn with, and the stand-ins for what a thing
/// does not have.
fn small(list: *List, renderer: *WorldRenderer) Error!void {
    const pipeline = &renderer.pipeline;
    const post = &renderer.post;
    const crowd = &renderer.crowd_draw;
    var bytes = try list.bytesOf(.{
        pipeline.style_buffer,                          pipeline.env_uniform_buffer,            pipeline.uniform_buffer,
        pipeline.light_buffer,                          pipeline.cluster_indices_buffer,        pipeline.cluster_offsets_buffer,
        pipeline.shadow_data_buffer,                    pipeline.shadow_pass_uniform_buffer,    pipeline.env_placeholder,
        pipeline.shadow_atlas_buffer,                   pipeline.white_texture,                 pipeline.flat_normal_texture,
        renderer.particle_pipeline.default_dot_texture, renderer.sprite_pipeline.lights_buffer, renderer.decal_pipeline.frame_buffer,
        post.fxaa_uniform_buffer,                       post.blur_uniform_buffer,               post.composite_uniform_buffer,
        post.identity_lut,                              renderer.probe_prefilter.level_buffer,  renderer.probe_prefilter.nothing,
        crowd.dummy_vat,                                renderer.height_terrains.frames,        &renderer.height_terrains.indices,
        renderer.decal_pipeline.no_surfaces,
    });
    if (crowd.dummy_atlas) |*atlas| bytes += try list.bytesOf(.{ atlas.texture, atlas.albedo_texture, atlas.glow_texture });
    if (pipeline.layered.made) |*made| bytes += try list.bytesOf(.{ made.blank.colors, made.blank.numbers, made.blank_behind, made.params });
    if (pipeline.ground.made) |*made| bytes += try list.bytesOf(.{ made.blank_colors, made.blank_normals, made.blank_masks });
    if (pipeline.surfaced.made) |*made| bytes += try list.bytesOf(.{ made.params, made.wears, &made.blank, made.blank_color });
    if (renderer.small_particles) |*made| bytes += try list.bytesOf(made.uniforms);
    for (&pipeline.sun_blocks.made) |*slot| if (slot.*) |*made| {
        bytes += try list.bytesOf(made.steps);
    };
    // They lie in the clusters' buffer.
    const blocks = @min(pipeline.sun_blocks.bytes(), bytes);
    try list.usedBy("the sun's shadows in blocks", blocks);
    try list.usedBy("lights, materials and settings", bytes - blocks);
}

// ─── The game's screens ────────────────────────────────────────────────────

/// The pictures on the screens by their file, and the letters drawn on them.
pub fn screens(list: *List, overlay: *HudOverlay) Error!void {
    var images = overlay.images.iterator();
    while (images.next()) |entry| {
        const name = relative(overlay.asset_root, entry.key_ptr.*);
        const source = entry.value_ptr.source(name) orelse continue;
        // Not `get`: it would keep a picture no screen shows any more.
        const texture: ?dvui.Texture = if (overlay.win.texture_cache.cache.map.get(source.hash())) |kept| kept.inner else null;
        var held: Held = .{ .kind = .textures, .name = try list.arena.dupe(u8, name), .room = .{ .beside = entry.value_ptr.heldBytes() } };
        if (texture) |shown| {
            held.room.card = try list.bytesOf(@as(wgpu.WGPUTexture, @ptrCast(shown.ptr)));
            held.about = .{ .texture = .{ .width = shown.width, .height = shown.height } };
        }
        try list.held.append(list.arena, held);
    }
    const drawer = &overlay.renderer;
    var rest = try list.bytesOf(.{ drawer.white_texture, drawer.uniform_buffer, drawer.vertex_buffer, drawer.index_buffer, drawer.sdf_instance_buffer });
    var kept = drawer.textures.keyIterator();
    while (kept.next()) |address| {
        if (drawer.wrapped.contains(address.*)) continue;
        rest += try list.bytesOf(@as(wgpu.WGPUTexture, @ptrFromInt(address.*)));
    }
    try list.usedBy("letters and shapes on the screens", rest);
    if (overlay.colors) |*pass| try list.use("the picture in the player's own colours", .{ pass.uniforms, &pass.changed });
    try models(list, &overlay.models);
}

/// The 3D models on the screens: a picture for each, and the renderer that
/// draws them. That is one like the game's, and all of its own is one row.
fn models(list: *List, views: *ModelViews) Error!void {
    var pictures: u64 = 0;
    for (views.slots) |slot| {
        const picture = slot orelse continue;
        if (picture.target) |*target| pictures += try list.bytesOf(target);
    }
    try list.usedBy("the 3D models on the screens", pictures);
    const small_renderer = views.small orelse return;
    const before = list.held.items.len;
    try parts(list, small_renderer);
    var own: u64 = 0;
    for (list.held.items[before..]) |*held| own += held.room.card;
    list.held.shrinkRetainingCapacity(before);
    try list.usedBy("what draws the 3D models on the screens", own);
}

/// A file of the project as the project names it.
fn relative(root: []const u8, path: []const u8) []const u8 {
    if (root.len == 0 or !std.mem.startsWith(u8, path, root)) return path;
    return std.mem.trimStart(u8, path[root.len..], "/\\");
}

test {
    _ = @import("held_memory_names_tests.zig");
    _ = @import("held_memory_tests.zig");
}
