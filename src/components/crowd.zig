//! Crowd — many units as rows outside the ECS (docs/SCALE.md).
//!
//! The component is only the authored settings: how many, how fast, how wide,
//! where they walk to and what they avoid. **The units themselves are never
//! stored here.** They live in the Session's crowd side table (`crowd/system.zig`
//! → `Crowds`), keyed by this entity — a quarter of a million rows is not a
//! component's fixed buffer — and the renderer and the debug draw find them
//! through a hidden, unregistered `crowd.Handle` on the same entity, the way a
//! particle emitter's pool is found. The scene file, the schema, the inspector
//! and `set_component` see these fields and nothing else; spawning and killing
//! go through the `crowd_spawn` / `crowd_damage` ops and `zigame.crowd.*`.
//!
//! The region is a square of `region_size` metres centred on the entity, on
//! the ground plane; every static `Collider` inside it (a box, a sphere, a
//! capsule — on `avoid_layers` when given) blocks the flow field, a `Terrain`
//! gives it slopes, and every entity tagged `target_tag` is where the units
//! walk to — the cells under its collider, an area. Where the local density
//! passes `climb_density`, units climb (up to `climb_height`) and a dense swarm
//! flows over a wall a thin one stops at. With `attack_damage` set, every unit
//! within `attack_range` of an attackable (a `Health` tagged one of
//! `attack_tags`) takes that much health off it a second.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest tag, mesh or material name.
pub const max_name_len: usize = 31;
/// Longest `avoid_layers` list.
pub const max_layers_len: usize = 63;
/// Longest `model` path.
pub const max_model_len: usize = 95;
/// The most units one crowd may hold.
pub const max_capacity: u32 = 1_000_000;

pub const Crowd = struct {
    /// What each unit wears (`look`).
    pub const Look = enum(u8) {
        /// `material`, one colour for every unit.
        material,
        /// The `model`'s own materials, vertex by vertex: its colours, metal
        /// and glow (docs/SCALE.md → "Vertex animation").
        model,
    };

    /// The most units alive at once (1 … 1,000,000); sizes the rows once.
    capacity: u32 = 10_000,
    /// Units spawned when the crowd is made (at Play, and in the stopped
    /// preview), in a disc of `spawn_radius` around the entity.
    spawn_at_start: u32 = 0,
    /// Metres around the entity the starting units are spread over.
    spawn_radius: f32 = 5,
    /// Side of the square the crowd lives on, centred on the entity.
    region_size: f32 = 100,
    /// Flow-field cell in metres (0.25 … 16): finer steers closer, costs more.
    cell_size: f32 = 1,
    /// Simulation steps per second (1 … 120); the units move between frames.
    tick_rate: f32 = 30,
    /// Metres per second on flat ground.
    speed: f32 = 3,
    /// Half a unit's width; two units closer than two radii push apart.
    radius: f32 = 0.4,
    /// How hard units push apart (0 lets them overlap).
    separation: f32 = 1,
    /// Units per square metre over which units start to climb.
    climb_density: f32 = 6,
    /// The most a unit climbs, in metres; 0 never climbs.
    climb_height: f32 = 3,
    /// Metres per second a unit climbs, and comes back down.
    climb_speed: f32 = 1.5,
    /// Rise per metre from which ground is a wall to the crowd.
    max_slope: f32 = 1,
    /// A new unit's health; `crowd_damage` takes it away.
    health: f32 = 1,
    /// The units walk to every entity whose Tag is this word.
    target_tag: [max_name_len + 1]u8 = @splat(0),
    target_tag_len: u8 = 0,
    /// Collision layers whose static colliders block the crowd, comma
    /// separated; empty means every layer.
    avoid_layers: [max_layers_len + 1]u8 = @splat(0),
    avoid_layers_len: u8 = 0,
    /// The primitive each unit is drawn as (cube, sphere, cylinder, cone, …).
    mesh: [max_name_len + 1]u8 = component_meta.fixedString(max_name_len + 1, "cube"),
    mesh_len: u8 = 4,
    /// The material every unit wears: a preset name or #rrggbb.
    material: [max_name_len + 1]u8 = component_meta.fixedString(max_name_len + 1, "orange"),
    material_len: u8 = 6,
    /// How tall a unit is drawn, in metres.
    unit_height: f32 = 0.8,
    /// The spawn placement stream: another seed, another spread.
    seed: u32 = 1,
    /// Health a unit within `attack_range` of an attackable takes off it per
    /// second (`Health`); 0 never attacks.
    attack_damage: f32 = 0,
    /// Metres from an attackable's edge (its collider's footprint) a unit
    /// attacks from.
    attack_range: f32 = 0.6,
    /// What the units attack: entities with a `Health` whose Tag is one of
    /// these, comma separated; empty is `target_tag`.
    attack_tags: [max_layers_len + 1]u8 = @splat(0),
    attack_tags_len: u8 = 0,
    /// Visual-only units drawn around each simulated one (0 … 15): placed
    /// on the GPU from the unit's stable id — trailing it, out of step,
    /// bobbing — and never simulated, so they change no digest.
    followers: u32 = 0,
    /// Metres from the camera past which a unit (and its followers) is drawn
    /// as a card cut from an atlas baked from its mesh; 0 never.
    impostor_distance: f32 = 0,
    /// A skinned glTF each unit is drawn as (`assets/x.glb`) instead of
    /// `mesh`: its `walk_clip` and `idle_clip` baked to vertex animation once,
    /// each unit playing its own phase — the walk while it moves, the idle
    /// while it stands. Empty draws `mesh`.
    model: [max_model_len + 1]u8 = @splat(0),
    model_len: u8 = 0,
    /// The clip a moving unit plays, at its walk phase; empty is the file's first.
    walk_clip: [max_name_len + 1]u8 = @splat(0),
    walk_clip_len: u8 = 0,
    /// The clip a still unit plays; empty plays the walk clip.
    idle_clip: [max_name_len + 1]u8 = @splat(0),
    idle_clip_len: u8 = 0,
    /// `material` dresses every unit in `material`; `model` in the `model`'s
    /// own materials — a creature's carapace and its glowing accents — and
    /// `material` is then unused. Without a model, `material` either way.
    look: Look = .material,
    /// A lower-poly glTF with the `model`'s rig and clips (`assets/x_lod.glb`),
    /// drawn instead of it past `lod_distance`: the same frames, the same
    /// scale, fewer triangles (docs/SCALE.md → "A mid-distance mesh"). Empty:
    /// the model all the way to the cards.
    lod_model: [max_model_len + 1]u8 = @splat(0),
    lod_model_len: u8 = 0,
    /// Metres from the camera past which a unit is drawn as `lod_model`; 0
    /// never. Below `impostor_distance`, which still turns it into a card.
    lod_distance: f32 = 0,
    /// The `model`'s clip a unit plays while it attacks — while it stands in
    /// `attack_range` of something it attacks; empty never.
    attack_clip: [max_name_len + 1]u8 = @splat(0),
    attack_clip_len: u8 = 0,
    /// The `model`'s clip a unit plays while it has climbed onto the pile
    /// (more than a quarter of its height up); empty never.
    climb_clip: [max_name_len + 1]u8 = @splat(0),
    climb_clip_len: u8 = 0,

    pub fn getTargetTag(self: *const Crowd) []const u8 {
        return self.target_tag[0..self.target_tag_len];
    }

    pub fn setTargetTag(self: *Crowd, tag: []const u8) void {
        setString(&self.target_tag, &self.target_tag_len, tag);
    }

    pub fn getAvoidLayers(self: *const Crowd) []const u8 {
        return self.avoid_layers[0..self.avoid_layers_len];
    }

    pub fn setAvoidLayers(self: *Crowd, layers: []const u8) void {
        setString(&self.avoid_layers, &self.avoid_layers_len, layers);
    }

    pub fn getAttackTags(self: *const Crowd) []const u8 {
        return self.attack_tags[0..self.attack_tags_len];
    }

    pub fn setAttackTags(self: *Crowd, tags: []const u8) void {
        setString(&self.attack_tags, &self.attack_tags_len, tags);
    }

    pub fn getMesh(self: *const Crowd) []const u8 {
        return self.mesh[0..self.mesh_len];
    }

    pub fn getMaterial(self: *const Crowd) []const u8 {
        return self.material[0..self.material_len];
    }

    pub fn getModel(self: *const Crowd) []const u8 {
        return self.model[0..self.model_len];
    }

    pub fn setModel(self: *Crowd, path: []const u8) void {
        setString(&self.model, &self.model_len, path);
    }

    pub fn getWalkClip(self: *const Crowd) []const u8 {
        return self.walk_clip[0..self.walk_clip_len];
    }

    pub fn setWalkClip(self: *Crowd, name: []const u8) void {
        setString(&self.walk_clip, &self.walk_clip_len, name);
    }

    pub fn getIdleClip(self: *const Crowd) []const u8 {
        return self.idle_clip[0..self.idle_clip_len];
    }

    pub fn setIdleClip(self: *Crowd, name: []const u8) void {
        setString(&self.idle_clip, &self.idle_clip_len, name);
    }

    pub fn getLodModel(self: *const Crowd) []const u8 {
        return self.lod_model[0..self.lod_model_len];
    }

    pub fn setLodModel(self: *Crowd, path: []const u8) void {
        setString(&self.lod_model, &self.lod_model_len, path);
    }

    pub fn getAttackClip(self: *const Crowd) []const u8 {
        return self.attack_clip[0..self.attack_clip_len];
    }

    pub fn setAttackClip(self: *Crowd, name: []const u8) void {
        setString(&self.attack_clip, &self.attack_clip_len, name);
    }

    pub fn getClimbClip(self: *const Crowd) []const u8 {
        return self.climb_clip[0..self.climb_clip_len];
    }

    pub fn setClimbClip(self: *Crowd, name: []const u8) void {
        setString(&self.climb_clip, &self.climb_clip_len, name);
    }

    fn setString(buffer: []u8, length: *u8, text: []const u8) void {
        const copy_len = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..copy_len], text[0..copy_len]);
        buffer[copy_len] = 0;
        length.* = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "capacity", .display_name = "Capacity", .field_type = .int, .min = 1, .max = 1_000_000, .tooltip = "The most units alive at once (1 to 1,000,000); sizes the rows once." },
    .{ .name = "spawn_at_start", .display_name = "Spawn At Start", .field_type = .int, .min = 0, .max = 1_000_000, .tooltip = "Units spawned when the crowd is made, in a disc of Spawn Radius around the entity." },
    .{ .name = "spawn_radius", .display_name = "Spawn Radius", .field_type = .float, .min = 0, .max = 10000, .speed = 0.1, .tooltip = "Metres around the entity the starting units are spread over." },
    .{ .name = "region_size", .display_name = "Region Size", .field_type = .float, .min = 1, .max = 8192, .speed = 1, .tooltip = "Side of the square the crowd lives on, in metres, centred on the entity." },
    .{ .name = "cell_size", .display_name = "Cell Size", .field_type = .float, .min = 0.25, .max = 16, .speed = 0.05, .tooltip = "Flow-field cell in metres: finer steers closer to walls and costs more." },
    .{ .name = "tick_rate", .display_name = "Tick Rate", .field_type = .float, .min = 1, .max = 120, .speed = 1, .tooltip = "Simulation steps per second; 30 is the lockstep rate." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 100, .speed = 0.1, .tooltip = "Metres per second on flat ground." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.05, .max = 10, .speed = 0.01, .tooltip = "Half a unit's width in metres; two units closer than two radii push apart." },
    .{ .name = "separation", .display_name = "Separation", .field_type = .float, .min = 0, .max = 10, .speed = 0.05, .tooltip = "How hard units push apart; 0 lets them overlap." },
    .{ .name = "climb_density", .display_name = "Climb Density", .field_type = .float, .min = 0.1, .max = 1000, .speed = 0.1, .tooltip = "Units per square metre over which units start to climb." },
    .{ .name = "climb_height", .display_name = "Climb Height", .field_type = .float, .min = 0, .max = 100, .speed = 0.1, .tooltip = "The most a unit climbs in metres; 0 never climbs. A dense swarm crosses a wall lower than this." },
    .{ .name = "climb_speed", .display_name = "Climb Speed", .field_type = .float, .min = 0, .max = 50, .speed = 0.1, .tooltip = "Metres per second a unit climbs, and comes back down." },
    .{ .name = "max_slope", .display_name = "Max Slope", .field_type = .float, .min = 0.05, .max = 100, .speed = 0.05, .tooltip = "Rise per metre from which ground is a wall to the crowd." },
    .{ .name = "health", .display_name = "Health", .field_type = .float, .min = 0.001, .max = 1_000_000, .speed = 0.1, .tooltip = "A new unit's health; crowd_damage takes it away and a unit at 0 dies." },
    .{ .name = "target_tag", .display_name = "Target Tag", .field_type = .string, .len_field = "target_tag_len", .tooltip = "The units walk to every entity whose Tag is this word; empty stands still." },
    .{ .name = "avoid_layers", .display_name = "Avoid Layers", .field_type = .string, .len_field = "avoid_layers_len", .tooltip = "Collision layers whose static colliders block the crowd, comma separated; empty is every layer." },
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "The primitive each unit is drawn as: cube, sphere, cylinder, cone, torus." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "The material every unit wears: a preset name or #rrggbb." },
    .{ .name = "unit_height", .display_name = "Unit Height", .field_type = .float, .min = 0.05, .max = 50, .speed = 0.05, .tooltip = "How tall a unit is drawn, in metres." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .min = 0, .max = 4_294_967_295, .tooltip = "The spawn placement stream: another seed, another spread." },
    .{ .name = "attack_damage", .display_name = "Attack Damage", .field_type = .float, .min = 0, .max = 1_000_000, .speed = 0.05, .tooltip = "Health a unit in reach of an attackable takes off it per second; 0 never attacks." },
    .{ .name = "attack_range", .display_name = "Attack Range", .field_type = .float, .min = 0, .max = 100, .speed = 0.05, .tooltip = "Metres from an attackable's edge (its collider's footprint) a unit attacks from." },
    .{ .name = "attack_tags", .display_name = "Attack Tags", .field_type = .string, .len_field = "attack_tags_len", .tooltip = "What the units attack: entities with a Health whose Tag is one of these, comma separated; empty is the target tag." },
    .{ .name = "followers", .display_name = "Followers", .field_type = .int, .min = 0, .max = 15, .presentation = true, .tooltip = "Visual-only units drawn around each simulated one (0 to 15): they trail and bob, are placed on the GPU and never simulated." },
    .{ .name = "impostor_distance", .display_name = "Impostor Distance", .field_type = .float, .min = 0, .max = 100000, .speed = 1, .presentation = true, .tooltip = "Metres from the camera past which a unit is drawn as a card baked from its mesh; 0 never. Far crowds cost a fraction." },
    .{ .name = "model", .display_name = "Model", .field_type = .string, .len_field = "model_len", .presentation = true, .tooltip = "A skinned glTF each unit is drawn as (assets/x.glb), its clips baked to vertex animation; empty draws Mesh." },
    .{ .name = "walk_clip", .display_name = "Walk Clip", .field_type = .string, .len_field = "walk_clip_len", .presentation = true, .tooltip = "The Model's clip a moving unit plays at its own walk phase; empty is the file's first clip." },
    .{ .name = "idle_clip", .display_name = "Idle Clip", .field_type = .string, .len_field = "idle_clip_len", .presentation = true, .tooltip = "The Model's clip a still unit plays; empty plays the walk clip." },
    .{ .name = "look", .display_name = "Look", .field_type = .enum_field, .presentation = true, .tooltip = "What each unit wears: material (Material on every unit) or model (the Model's own colours, metal and glow, vertex by vertex)." },
    .{ .name = "lod_model", .display_name = "LOD Model", .field_type = .string, .len_field = "lod_model_len", .presentation = true, .tooltip = "A lower-poly glTF with the Model's rig and clips, drawn instead of it past LOD Distance: the same frames and scale, fewer triangles. Empty draws the Model up to the cards." },
    .{ .name = "lod_distance", .display_name = "LOD Distance", .field_type = .float, .min = 0, .max = 100000, .speed = 1, .presentation = true, .tooltip = "Metres from the camera past which a unit is drawn as the LOD Model; 0 never. Cards still start at Impostor Distance." },
    .{ .name = "attack_clip", .display_name = "Attack Clip", .field_type = .string, .len_field = "attack_clip_len", .presentation = true, .tooltip = "The Model's clip a unit plays while it stands within Attack Range of something it attacks; empty never." },
    .{ .name = "climb_clip", .display_name = "Climb Clip", .field_type = .string, .len_field = "climb_clip_len", .presentation = true, .tooltip = "The Model's clip a unit plays while it has climbed onto the pile, more than a quarter of its height up; empty never." },
};

pub const meta = component_meta.describe(Crowd, .{
    .name = "Crowd",
    .category = "Effects",
    .description = "Up to a million units outside the ECS, walking a flow field to every entity tagged target_tag.",
}, &fields);

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("crowd_tests.zig");
}
