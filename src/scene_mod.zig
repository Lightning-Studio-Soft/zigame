/// zigame-scene: Camera, Light, Mesh primitives.
/// Depends on core (math, ECS) + zmath. No GPU or C deps.
pub const camera_mod = @import("scene/camera/camera.zig");
pub const perspective = @import("scene/camera/perspective.zig");
pub const orthographic = @import("scene/camera/orthographic.zig");
pub const light_mod = @import("scene/light/light.zig");
pub const directional = @import("scene/light/directional.zig");
pub const point = @import("scene/light/point.zig");
pub const spot = @import("scene/light/spot.zig");
pub const mesh_mod = @import("scene/mesh/mesh.zig");
pub const cube = @import("scene/mesh/cube.zig");
pub const plane_mesh = @import("scene/mesh/plane.zig");
pub const sphere_mesh = @import("scene/mesh/sphere.zig");
pub const cylinder_mesh = @import("scene/mesh/cylinder.zig");
pub const cone_mesh = @import("scene/mesh/cone.zig");
pub const torus_mesh = @import("scene/mesh/torus.zig");
pub const scene_builder = @import("scene/scene.zig");

pub const Camera = camera_mod.Camera;
pub const PerspectiveCamera = perspective.PerspectiveCamera;
pub const OrthographicCamera = orthographic.OrthographicCamera;
pub const Light = light_mod.Light;
pub const GpuLight = light_mod.GpuLight;
pub const LightKind = light_mod.LightKind;
pub const DirectionalLight = directional.DirectionalLight;
pub const PointLight = point.PointLight;
pub const SpotLight = spot.SpotLight;
pub const Mesh = mesh_mod.Mesh;
pub const Vertex = mesh_mod.Vertex;
pub const Scene = scene_builder.Scene;
pub const SceneData = scene_builder.SceneData;
pub const sphere = sphere_mesh.sphere;
pub const cylinder = cylinder_mesh.cylinder;
pub const cone = cone_mesh.cone;
pub const torus = torus_mesh.torus;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
