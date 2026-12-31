/// Point light — omnidirectional light from a position with falloff range.
const math = @import("../../math/vec.zig");
const light_mod = @import("light.zig");
const Light = light_mod.Light;
const GpuLight = light_mod.GpuLight;
const LightKind = light_mod.LightKind;

const Vec = math.Vec;

pub const PointLight = struct {
    position: Vec = math.vec3_zero,
    color: Vec = math.vec3_one,
    intensity: f32 = 1.0,
    range: f32 = 10.0,
    /// Whether this light renders a shadow map (`GpuLight.param_z`).
    cast_shadows: bool = true,
    /// Which of the scene's lamps it is (gpu/lamp_numbers.zig).
    number: u8 = 1,

    /// Get a type-erased Light interface.
    pub fn light(self: *const PointLight) Light {
        return Light.init(self, &vtable);
    }

    pub fn toGpu(self: *const PointLight) GpuLight {
        return .{
            .dir_w = @floatFromInt(@backingInt(LightKind.point)),
            .col_r = self.color[0],
            .col_g = self.color[1],
            .col_b = self.color[2],
            .col_w = self.intensity,
            .pos_x = self.position[0],
            .pos_y = self.position[1],
            .pos_z = self.position[2],
            .pos_w = self.range,
            .param_z = light_mod.castsAs(self.cast_shadows, self.number),
        };
    }

    pub const vtable = Light.vtableFor(PointLight);
};

test {
    _ = @import("point_tests.zig");
}
