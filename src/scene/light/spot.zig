/// Spot light — cone-shaped light with inner/outer falloff angles.
const math = @import("../../math/vec.zig");
const light_mod = @import("light.zig");
const Light = light_mod.Light;
const GpuLight = light_mod.GpuLight;
const LightKind = light_mod.LightKind;

const Vec = math.Vec;

pub const SpotLight = struct {
    position: Vec = math.vec3_zero,
    direction: Vec = math.vec3_down,
    color: Vec = math.vec3_one,
    intensity: f32 = 1.0,
    range: f32 = 10.0,
    inner_cone: f32 = 0.9,
    outer_cone: f32 = 0.7,
    /// Whether this light renders a shadow map (`GpuLight.param_z`): one
    /// perspective map down the cone, within the frame's `MAX_SPOT_SHADOWS`
    /// budget (docs/RENDERING.md → "Spot lights").
    cast_shadows: bool = true,
    /// Which of the scene's lamps it is (gpu/lamp_numbers.zig).
    number: u8 = 1,
    /// The light's radius in metres for contact-hardening shadows
    /// (`GpuLight.param_w`); 0 = hard.
    shadow_softness: f32 = 0,

    /// Get a type-erased Light interface.
    pub fn light(self: *const SpotLight) Light {
        return Light.init(self, &vtable);
    }

    pub fn toGpu(self: *const SpotLight) GpuLight {
        const dir = math.normalize3(self.direction);
        return .{
            .dir_x = dir[0],
            .dir_y = dir[1],
            .dir_z = dir[2],
            .dir_w = @floatFromInt(@backingInt(LightKind.spot)),
            .col_r = self.color[0],
            .col_g = self.color[1],
            .col_b = self.color[2],
            .col_w = self.intensity,
            .pos_x = self.position[0],
            .pos_y = self.position[1],
            .pos_z = self.position[2],
            .pos_w = self.range,
            .param_x = self.inner_cone,
            .param_y = self.outer_cone,
            .param_z = light_mod.castsAs(self.cast_shadows, self.number),
            .param_w = self.shadow_softness,
        };
    }

    pub const vtable = Light.vtableFor(SpotLight);
};

test {
    _ = @import("spot_tests.zig");
}
