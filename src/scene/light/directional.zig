/// Directional light — infinite distance, parallel rays (e.g., sunlight).
const math = @import("../../math/vec.zig");
const light_mod = @import("light.zig");
const Light = light_mod.Light;
const GpuLight = light_mod.GpuLight;
const LightKind = light_mod.LightKind;

const Vec = math.Vec;

pub const DirectionalLight = struct {
    direction: Vec = math.vec3(-0.5, -1.0, -0.3),
    color: Vec = math.vec3_one,
    intensity: f32 = 1.0,
    /// Whether this light renders a shadow map (`GpuLight.param_z`).
    cast_shadows: bool = true,

    /// Get a type-erased Light interface.
    pub fn light(self: *const DirectionalLight) Light {
        return Light.init(self, &vtable);
    }

    pub fn toGpu(self: *const DirectionalLight) GpuLight {
        const dir = math.normalize3(self.direction);
        return .{
            .dir_x = dir[0],
            .dir_y = dir[1],
            .dir_z = dir[2],
            .dir_w = @floatFromInt(@backingInt(LightKind.directional)),
            .col_r = self.color[0],
            .col_g = self.color[1],
            .col_b = self.color[2],
            .col_w = self.intensity,
            .param_z = if (self.cast_shadows) 1.0 else 0.0,
        };
    }

    pub const vtable = Light.vtableFor(DirectionalLight);
};

test {
    _ = @import("directional_tests.zig");
}
