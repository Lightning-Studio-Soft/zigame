//! Lod — level of detail for the `MeshRenderer` next to it: a simpler mesh
//! as the camera moves away, and nothing at all past a distance
//! (docs/RENDERING.md → "Level of detail").
//!
//! Authored settings only. The renderer measures the distance from the camera
//! it is drawing with to the entity's world position every frame and picks
//! the mesh; nothing is stored between frames, so there is no hysteresis —
//! an entity standing exactly on a boundary switches with the camera's
//! smallest step. The chosen mesh is drawn with the `MeshRenderer`'s own
//! material, shadows and `Material` component, and the shadow passes draw
//! the same level the picture does.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Lod = struct {
    /// Drawn instead of `MeshRenderer.mesh` from `distance1` metres on: a
    /// primitive or `assets/x.glb` (`#Node` for one node) — the same names
    /// `MeshRenderer.mesh` takes. Empty keeps the nearer mesh.
    mesh1: [128]u8 = @splat(0),
    mesh1_len: u8 = 0,
    /// Metres from the camera where `mesh1` takes over.
    distance1: f32 = 20,
    /// Drawn from `distance2` metres on; empty keeps the nearer mesh.
    mesh2: [128]u8 = @splat(0),
    mesh2_len: u8 = 0,
    /// Metres from the camera where `mesh2` takes over.
    distance2: f32 = 50,
    /// Past this many metres the entity is not drawn at all (nor its
    /// shadow); 0 never hides it.
    cull_distance: f32 = 0,

    /// Set `mesh1` (truncated at 127 bytes).
    pub fn setMesh1(self: *Lod, name: []const u8) void {
        setName(&self.mesh1, &self.mesh1_len, name);
    }

    /// `mesh1`, without the NUL.
    pub fn getMesh1(self: *const Lod) []const u8 {
        return self.mesh1[0..self.mesh1_len];
    }

    /// Set `mesh2` (truncated at 127 bytes).
    pub fn setMesh2(self: *Lod, name: []const u8) void {
        setName(&self.mesh2, &self.mesh2_len, name);
    }

    /// `mesh2`, without the NUL.
    pub fn getMesh2(self: *const Lod) []const u8 {
        return self.mesh2[0..self.mesh2_len];
    }

    /// What to draw at `distance` metres from the camera: `base` (the
    /// `MeshRenderer`'s mesh), one of the two levels, or null — hidden.
    /// A NaN distance draws `base`: a broken camera shows the full mesh.
    pub fn choose(self: *const Lod, base: []const u8, distance: f32) ?[]const u8 {
        return switch (self.steps().at(distance)) {
            .base => base,
            .mesh1 => self.getMesh1(),
            .mesh2 => self.getMesh2(),
            .hidden => null,
        };
    }

    /// What the choice is made from, without the names.
    pub fn steps(self: *const Lod) Steps {
        return .{
            .distance1 = if (self.mesh1_len > 0) self.distance1 else null,
            .distance2 = if (self.mesh2_len > 0) self.distance2 else null,
            .cull_distance = if (self.cull_distance > 0) self.cull_distance else null,
        };
    }

    fn setName(buffer: *[128]u8, len: *u8, name: []const u8) void {
        const copy_len = @min(name.len, buffer.len - 1);
        @memcpy(buffer[0..copy_len], name[0..copy_len]);
        buffer[copy_len] = 0;
        len.* = @intCast(copy_len);
    }
};

/// Which of its meshes a `Lod` draws.
pub const Level = enum { base, mesh1, mesh2, hidden };

/// Where each of a `Lod`'s levels begins; null for one it does not have.
pub const Steps = struct {
    distance1: ?f32,
    distance2: ?f32,
    cull_distance: ?f32,

    pub fn at(self: Steps, distance: f32) Level {
        if (self.cull_distance) |from| if (distance >= from) return .hidden;
        if (self.distance2) |from| if (distance >= from) return .mesh2;
        if (self.distance1) |from| if (distance >= from) return .mesh1;
        return .base;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "mesh1", .display_name = "Mesh 1", .field_type = .string, .len_field = "mesh1_len", .tooltip = "Drawn instead of the MeshRenderer's mesh from Distance 1 on: a primitive or assets/x.glb (#Node). Empty keeps the nearer mesh." },
    .{ .name = "distance1", .display_name = "Distance 1", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "Metres from the camera where Mesh 1 takes over." },
    .{ .name = "mesh2", .display_name = "Mesh 2", .field_type = .string, .len_field = "mesh2_len", .tooltip = "Drawn from Distance 2 on. Empty keeps the nearer mesh." },
    .{ .name = "distance2", .display_name = "Distance 2", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "Metres from the camera where Mesh 2 takes over." },
    .{ .name = "cull_distance", .display_name = "Cull Distance", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "Past this many metres nothing is drawn, shadow included; 0 never hides it." },
};

pub const meta = component_meta.describe(Lod, .{
    .name = "Lod",
    .category = "Rendering",
    .description = "Simpler meshes for the MeshRenderer beside it as the camera moves away, and nothing past a distance.",
    .also = "level of detail distance fast",
}, &fields);
