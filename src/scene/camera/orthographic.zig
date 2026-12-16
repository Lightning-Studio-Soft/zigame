/// Orthographic camera — parallel projection (no perspective foreshortening).
const math = @import("../../math/vec.zig");
const zm = @import("zmath");
const Camera = @import("camera.zig").Camera;

const Vec = math.Vec;
const Mat = math.Mat;

pub const OrthographicCamera = struct {
    pos: Vec = math.vec3(0, 10, 0),
    target: Vec = math.vec3_zero,
    up: Vec = math.vec3_back,
    size: f32 = 10.0,
    near: f32 = 0.1,
    far: f32 = 100.0,

    /// Get a type-erased Camera interface.
    pub fn camera(self: *const OrthographicCamera) Camera {
        return Camera.init(self, &vtable);
    }

    pub fn viewMatrix(self: *const OrthographicCamera) Mat {
        return math.lookAtRh(self.pos, self.target, self.up);
    }

    pub fn projectionMatrix(self: *const OrthographicCamera, aspect: f32) Mat {
        const half_w = self.size * aspect * 0.5;
        const half_h = self.size * 0.5;
        return math.orthographicOffCenterRh(-half_w, half_w, -half_h, half_h, self.near, self.far);
    }

    pub fn viewProjection(self: *const OrthographicCamera, aspect: f32) Mat {
        return zm.mul(self.viewMatrix(), self.projectionMatrix(aspect));
    }

    pub fn position(self: *const OrthographicCamera) Vec {
        return self.pos;
    }

    pub const vtable = Camera.vtableFor(OrthographicCamera);
};

test {
    _ = @import("orthographic_tests.zig");
}
