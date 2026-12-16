/// Perspective camera — standard 3D projection with field-of-view.
const math = @import("../../math/vec.zig");
const zm = @import("zmath");
const Camera = @import("camera.zig").Camera;

const Vec = math.Vec;
const Mat = math.Mat;

pub const PerspectiveCamera = struct {
    pos: Vec = math.vec3(0, 2, 5),
    target: Vec = math.vec3_zero,
    up: Vec = math.vec3_up,
    fov_y: f32 = math.toRadians(60.0),
    near: f32 = 0.1,
    far: f32 = 100.0,

    /// Get a type-erased Camera interface.
    pub fn camera(self: *const PerspectiveCamera) Camera {
        return Camera.init(self, &vtable);
    }

    pub fn viewMatrix(self: *const PerspectiveCamera) Mat {
        return math.lookAtRh(self.pos, self.target, self.up);
    }

    pub fn projectionMatrix(self: *const PerspectiveCamera, aspect: f32) Mat {
        return math.perspectiveFovRh(self.fov_y, aspect, self.near, self.far);
    }

    pub fn viewProjection(self: *const PerspectiveCamera, aspect: f32) Mat {
        return zm.mul(self.viewMatrix(), self.projectionMatrix(aspect));
    }

    pub fn position(self: *const PerspectiveCamera) Vec {
        return self.pos;
    }

    pub const vtable = Camera.vtableFor(PerspectiveCamera);
};

test {
    _ = @import("perspective_tests.zig");
}
