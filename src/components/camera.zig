//! Camera component — marks an entity as a camera for scene rendering.
const component_meta = @import("../ecs/component_meta.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Camera projection mode.
pub const ProjectionMode = enum(u8) {
    perspective = 0,
    orthographic = 1,
};

/// Marks an entity as a camera.
pub const CameraComponent = struct {
    /// Projection mode.
    mode: ProjectionMode = .perspective,
    /// Field of view in degrees (perspective only).
    fov: f32 = 60.0,
    /// Orthographic size (orthographic only).
    ortho_size: f32 = 10.0,
    /// Near clip plane.
    near: f32 = 0.1,
    /// Far clip plane.
    far: f32 = 1000.0,
    /// Priority (highest active camera wins).
    priority: i32 = 0,
    /// Whether this camera is active.
    active: bool = true,

    /// Runtime-only presentation state: deterministic camera shake driven by
    /// `zigame.camera.shake(intensity, duration)` (never serialized).
    shake_intensity: f32 = 0,
    shake_duration: f32 = 0,
    shake_elapsed: f32 = 0,

    /// Start or strengthen a damped presentation-only camera shake. A NaN or
    /// infinite intensity or duration is ignored like a non-positive one: a
    /// script's `zigame.camera.shake(1/0)` made the offset, and the view with
    /// it, infinite.
    pub fn triggerShake(self: *CameraComponent, intensity: f32, duration: f32) void {
        const math = @import("std").math;
        if (!(intensity > 0) or !(duration > 0)) return;
        if (!math.isFinite(intensity) or !math.isFinite(duration)) return;
        self.shake_intensity = @max(self.shake_intensity, intensity);
        self.shake_duration = @max(self.shake_duration - self.shake_elapsed, duration);
        self.shake_elapsed = 0;
    }

    /// Advance the shake timer by `dt` seconds.
    pub fn tickShake(self: *CameraComponent, dt: f32) void {
        if (!(self.shake_duration > 0)) return;
        self.shake_elapsed += dt;
        if (self.shake_elapsed >= self.shake_duration) {
            self.shake_intensity = 0;
            self.shake_duration = 0;
            self.shake_elapsed = 0;
        }
    }

    /// Deterministic local-space `(right, up, 0)` shake offset in metres.
    pub fn shakeOffset(self: CameraComponent) [3]f32 {
        if (!(self.shake_duration > 0) or !(self.shake_intensity > 0)) return .{ 0, 0, 0 };
        const t = @import("std").math.clamp(self.shake_elapsed / self.shake_duration, 0, 1);
        const decay = (1.0 - t) * (1.0 - t) * self.shake_intensity;
        const phase = self.shake_elapsed * 47.0;
        return .{
            @sin(phase) * decay,
            @cos(phase * 1.37) * decay,
            0,
        };
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "mode", .display_name = "Projection", .field_type = .enum_field, .tooltip = "perspective or orthographic." },
    .{ .name = "fov", .display_name = "FOV", .field_type = .float, .min = 1.0, .max = 179.0, .speed = 1.0, .tooltip = "Vertical field of view in degrees (perspective)." },
    .{ .name = "ortho_size", .display_name = "Ortho Size", .field_type = .float, .min = 0.1, .max = 1000.0, .tooltip = "Half-height of the view in metres (orthographic)." },
    .{ .name = "near", .display_name = "Near Clip", .field_type = .float, .min = 0.001, .max = 100.0, .tooltip = "Nothing closer than this is drawn, in metres." },
    .{ .name = "far", .display_name = "Far Clip", .field_type = .float, .min = 1.0, .max = 100000.0, .tooltip = "Nothing further than this is drawn, in metres." },
    .{ .name = "priority", .display_name = "Priority", .field_type = .int, .tooltip = "The highest active camera renders." },
    .{ .name = "active", .display_name = "Active", .field_type = .bool, .tooltip = "Off takes this camera out of the running; the next highest priority one is used." },
};

/// **The camera the game renders through**: the active `Camera` with the
/// highest priority, the lowest id on a tie, or null when the scene has none.
/// The one rule `gpu/world_renderer.gameCamera` and the debug draw's frustum
/// both use, so the frustum drawn is the view the game shows.
pub fn activeEntity(world: *const World) ?Entity {
    var best: ?Entity = null;
    var best_priority: i32 = @import("std").math.minInt(i32);
    for (world.entitiesWith(CameraComponent)) |entity| {
        const camera = world.getComponent(entity, CameraComponent) orelse continue;
        if (!camera.active) continue;
        if (best == null or camera.priority > best_priority or (camera.priority == best_priority and entity < best.?)) {
            best = entity;
            best_priority = camera.priority;
        }
    }
    return best;
}

pub const meta = component_meta.describe(CameraComponent, .{
    .name = "Camera",
    .category = "Rendering",
    .description = "Camera used for rendering the scene.",
    .also = "view eye lens zoom field of view",
}, &fields);
