//! **Cloth** — real-time XPBD cloth simulation for any garment or fabric
//! (tights, leggings, pants, skirts, dresses, sleeves, capes, flags, curtains,
//! and arbitrary glTF/GLB clothing meshes).
//!
//! Like `Crowd`, this component holds only the authored settings. Live particle
//! positions, constraints, spatial hashes, and render vertex buffers live in the
//! Session's cloth side table (`cloth/system.zig` → `Cloths`), keyed by entity,
//! and the renderer and debug draw find them through a hidden unregistered
//! `cloth.Handle` component.
//!
//! Zero interpenetration is enforced via substepped XPBD (default 8 substeps =
//! 480 Hz at 60 FPS), swept tapered-capsule / analytical colliders, direct
//! deformed/skinned triangle-mesh BVH collision (`body`) with angle-weighted
//! pseudonormals, edge-midpoint chordal poke-through guards, rest-space-filtered
//! self-collision, and multi-garment layer ordering (`layer: 0..7`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const garment = @import("../cloth/garment.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;
pub const Preset = garment.Preset;
pub const PinMode = garment.PinMode;

/// Longest asset mesh path stored inline (`assets/garment.glb#Primitive`).
pub const max_mesh_len: usize = 95;
/// Longest material name stored inline.
pub const max_material_len: usize = 63;

pub const Cloth = struct {
    /// Procedural garment preset (`sheet`, `tube`, `skirt`, `pants`) or `mesh` for a glTF/GLB asset.
    preset: Preset = .sheet,
    /// Garment glTF/GLB asset path (`assets/tights.glb` or `assets/outfit.glb#Skirt`) when `preset` is `mesh`.
    mesh: [max_mesh_len + 1]u8 = @splat(0),
    mesh_len: u8 = 0,
    /// Material preset name, `#rrggbb`, PNG texture, or `assets/materials/*.json`.
    material: [max_material_len + 1]u8 = component_meta.fixedString(max_material_len + 1, "white"),
    material_len: u8 = 5,
    /// Optional skinned character entity whose skeleton drives skinned glTF cloth vertices.
    skeleton: Entity = sparse_set.null_entity,
    /// Optional body entity (`MeshRenderer`, static or skinned) collided directly via triangle-mesh BVH.
    body: Entity = sparse_set.null_entity,
    /// Horizontal / circumferential subdivisions for procedural presets (`2..128`).
    cols: u32 = 24,
    /// Vertical subdivisions for procedural presets (`2..128`).
    rows: u32 = 24,
    /// Panel width in metres (`sheet` preset).
    width: f32 = 1.0,
    /// Garment vertical length in metres (`sheet`, `tube`, `skirt`, `pants`).
    height: f32 = 0.94,
    /// Top / waist radius in metres (`tube`, `skirt`, `pants`).
    top_radius: f32 = 0.165,
    /// Bottom / ankle / hem radius in metres (`tube`, `skirt`, `pants`).
    bottom_radius: f32 = 0.052,
    /// Areal fabric density in kg/m² (silk ~0.12, spandex ~0.22, denim ~0.42).
    density: f32 = 0.22,
    /// Rest-length scale (`0.95` snug compression fit, `1.0` tailored, `1.05` loose drape).
    shrink: f32 = 1.0,
    /// Fabric collision envelope thickness in metres (body clearance = `0.5 * thickness`).
    thickness: f32 = 0.008,
    /// XPBD stretch compliance (m²/N): smaller is stiffer (`1e-6` woven, `5e-5` stretchy spandex).
    stretch_compliance: f32 = 5e-6,
    /// XPBD diagonal shear compliance: resists in-plane shear while allowing natural fold buckling.
    shear_compliance: f32 = 4e-5,
    /// XPBD dihedral bending compliance (`5e-3` silk, `6e-4` knit/tights, `1e-5` stiff denim).
    bend_compliance: f32 = 6e-4,
    /// Velocity damping per second.
    damping: f32 = 0.85,
    /// Coulomb friction against body surfaces and fabric layers (`0..1`).
    friction: f32 = 0.45,
    /// XPBD substeps per frame (`1..24`; default `8` = 480 Hz at 60 FPS).
    substeps: u32 = 8,
    /// Ambient wind velocity in m/s.
    wind: math.Vec = .{ 0, 0, 0, 0 },
    /// Deterministic spatial wind gust amplitude in m/s.
    turbulence: f32 = 0.0,
    /// Aerodynamic drag / billowing coefficient.
    drag: f32 = 0.025,
    /// Automatic pinned region when no `COLOR_0` pin map is present.
    pin_mode: PinMode = .top,
    /// Max tether radius in metres for `COLOR_0` painted tethers on glTF garments (`0` = binary pins).
    max_tether: f32 = 0.0,
    /// Enable rest-space-filtered cloth self-collision (vertex-vertex, vertex-triangle, edge-edge).
    self_collision: bool = true,
    /// Collide against scene `ClothCollider`s, `CharacterBody` capsules, static `Collider`s, and `body`.
    collide_world: bool = true,
    /// Garment layer (`0..7`): higher layers stay strictly outside lower layers (e.g. `1` skirt over `0` tights).
    layer: u8 = 0,
    /// Render both sides of the fabric with flipped back-face lighting normals.
    double_sided: bool = true,
    /// Cast dynamic shadows onto the body and scene.
    cast_shadows: bool = true,
    /// Receive shadows from the scene and body.
    receive_shadows: bool = true,
    /// Off suspends simulation and hiding without removing the component.
    enabled: bool = true,
    /// The share of the scene's `Weather` wind that blows it; 0 where a roof is.
    weather_wind: f32 = 1,

    /// Asset mesh path as a slice.
    pub fn getMesh(self: *const Cloth) []const u8 {
        return self.mesh[0..self.mesh_len];
    }

    /// Set the asset mesh path (truncated to 95 bytes, NUL-terminated).
    pub fn setMesh(self: *Cloth, path: []const u8) void {
        setString(&self.mesh, &self.mesh_len, path);
    }

    /// Material name as a slice.
    pub fn getMaterial(self: *const Cloth) []const u8 {
        return if (self.material_len == 0) "white" else self.material[0..self.material_len];
    }

    /// Set the material name (truncated to 63 bytes, NUL-terminated).
    pub fn setMaterial(self: *Cloth, name: []const u8) void {
        setString(&self.material, &self.material_len, name);
    }

    /// What its garment is built from (`garment.buildPreset`, `garment.fromGltfPrimitive`).
    pub fn garmentSpec(self: *const Cloth) garment.PresetSpec {
        return .{
            .preset = self.preset,
            .cols = self.cols,
            .rows = self.rows,
            .width = self.width,
            .height = self.height,
            .top_radius = self.top_radius,
            .bottom_radius = self.bottom_radius,
            .pin_mode = self.pin_mode,
            .density = self.density,
            .max_tether = self.max_tether,
        };
    }

    fn setString(buffer: []u8, length: *u8, text: []const u8) void {
        const copy_len = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..copy_len], text[0..copy_len]);
        @memset(buffer[copy_len..], 0);
        length.* = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "preset", .display_name = "Preset", .field_type = .enum_field, .tooltip = "Procedural garment shape (sheet, tube, skirt, pants) or mesh for an arbitrary glTF/GLB garment." },
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "glTF/GLB garment asset path (assets/x.glb or assets/x.glb#Name) when Preset is mesh." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .presentation = true, .tooltip = "Material preset, #rrggbb, PNG, or material JSON file." },
    .{ .name = "skeleton", .display_name = "Skeleton", .field_type = .entity, .tooltip = "Optional skinned character entity whose Animator drives skinned glTF cloth vertices." },
    .{ .name = "body", .display_name = "Body", .field_type = .entity, .tooltip = "Optional body MeshRenderer entity collided directly via triangle-mesh BVH with angle-weighted pseudonormals." },
    .{ .name = "cols", .display_name = "Cols", .field_type = .int, .min = 2, .max = 128, .tooltip = "Horizontal or circumferential subdivisions for procedural presets." },
    .{ .name = "rows", .display_name = "Rows", .field_type = .int, .min = 2, .max = 128, .tooltip = "Vertical subdivisions for procedural presets." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 0.02, .max = 50, .speed = 0.02, .tooltip = "Panel width in metres (sheet preset)." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.02, .max = 50, .speed = 0.02, .tooltip = "Garment vertical length in metres." },
    .{ .name = "top_radius", .display_name = "Top Radius", .field_type = .float, .min = 0.01, .max = 10, .speed = 0.005, .tooltip = "Top / waist radius in metres (tube, skirt, pants)." },
    .{ .name = "bottom_radius", .display_name = "Bottom Radius", .field_type = .float, .min = 0.01, .max = 10, .speed = 0.005, .tooltip = "Bottom / ankle / hem radius in metres (tube, skirt, pants)." },
    .{ .name = "density", .display_name = "Density", .field_type = .float, .min = 0.01, .max = 10, .speed = 0.01, .tooltip = "Fabric areal mass in kg/m² (silk ~0.12, spandex ~0.22, denim ~0.42)." },
    .{ .name = "shrink", .display_name = "Shrink", .field_type = .float, .min = 0.65, .max = 1.35, .speed = 0.005, .tooltip = "Rest-length multiplier: below 1 gives snug compression tights; above 1 relaxes drape." },
    .{ .name = "thickness", .display_name = "Thickness", .field_type = .float, .min = 0.001, .max = 0.1, .speed = 0.001, .tooltip = "Fabric collision thickness in metres (body clearance is half this)." },
    .{ .name = "stretch_compliance", .display_name = "Stretch Compliance", .field_type = .float, .min = 0, .max = 1, .speed = 0.0001, .tooltip = "XPBD stretch compliance (0 inextensible woven, 5e-5 stretchy spandex)." },
    .{ .name = "shear_compliance", .display_name = "Shear Compliance", .field_type = .float, .min = 0, .max = 1, .speed = 0.0001, .tooltip = "XPBD diagonal shear compliance." },
    .{ .name = "bend_compliance", .display_name = "Bend Compliance", .field_type = .float, .min = 0, .max = 1, .speed = 0.0005, .tooltip = "XPBD dihedral bending compliance (5e-3 silk, 6e-4 knit/tights, 1e-5 denim)." },
    .{ .name = "damping", .display_name = "Damping", .field_type = .float, .min = 0, .max = 20, .speed = 0.05, .tooltip = "Velocity damping per second." },
    .{ .name = "friction", .display_name = "Friction", .field_type = .float, .min = 0, .max = 1, .speed = 0.02, .tooltip = "Coulomb friction against body colliders and fabric layers (0 to 1)." },
    .{ .name = "substeps", .display_name = "Substeps", .field_type = .int, .min = 1, .max = 24, .tooltip = "XPBD substeps per frame (default 8 = 480 Hz at 60 FPS)." },
    .{ .name = "wind", .display_name = "Wind", .field_type = .vec3, .speed = 0.1, .tooltip = "Ambient wind velocity in metres per second." },
    .{ .name = "turbulence", .display_name = "Turbulence", .field_type = .float, .min = 0, .max = 50, .speed = 0.1, .tooltip = "Deterministic spatial wind gust amplitude in metres per second." },
    .{ .name = "drag", .display_name = "Drag", .field_type = .float, .min = 0, .max = 2, .speed = 0.005, .tooltip = "Aerodynamic drag / billowing coefficient." },
    .{ .name = "pin_mode", .display_name = "Pin Mode", .field_type = .enum_field, .tooltip = "Automatic pinned region when no vertex-colour pin map is supplied." },
    .{ .name = "max_tether", .display_name = "Max Tether", .field_type = .float, .min = 0, .max = 5, .speed = 0.01, .tooltip = "Maximum tether distance in metres for COLOR_0 red-channel tethers on glTF garments." },
    .{ .name = "self_collision", .display_name = "Self Collision", .field_type = .bool, .tooltip = "Prevent fabric folds from intersecting themselves." },
    .{ .name = "collide_world", .display_name = "Collide World", .field_type = .bool, .tooltip = "Collide against ClothCollider shapes, CharacterBody capsules, static Colliders, and Body mesh." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .int, .min = 0, .max = 7, .tooltip = "Garment stacking layer (0 to 7): higher layers stay strictly outside lower layers." },
    .{ .name = "double_sided", .display_name = "Double Sided", .field_type = .bool, .presentation = true, .tooltip = "Draw both front and back faces of the cloth with flipped interior normals." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .presentation = true, .tooltip = "Cast shadows onto the body and scene." },
    .{ .name = "receive_shadows", .display_name = "Receive Shadows", .field_type = .bool, .presentation = true, .tooltip = "Receive shadows from lights and the body." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Suspend cloth simulation without removing the component." },
    .{ .name = "weather_wind", .display_name = "Weather Wind", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .omit_default = true, .since = "1.1.0", .tooltip = "How much of the scene's Weather wind blows it, on top of Wind. 0 is indoors." },
};

pub const meta = component_meta.describe(Cloth, .{
    .name = "Cloth",
    .category = "Physics",
    .description = "Real-time XPBD cloth simulation for any clothing (tights, pants, skirts, capes, or custom glTF garments) with zero-interpenetration body and self collision.",
}, &fields);

test "Cloth sets and reads paths cleanly" {
    var cloth = Cloth{};
    cloth.setMesh("assets/tights.glb#Main");
    cloth.setMaterial("#262b38");
    try std.testing.expectEqualStrings("assets/tights.glb#Main", cloth.getMesh());
    try std.testing.expectEqualStrings("#262b38", cloth.getMaterial());
}
