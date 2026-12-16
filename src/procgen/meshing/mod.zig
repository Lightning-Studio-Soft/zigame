/// Meshing algorithms — convert SDF volumes into renderable meshes.
///
/// Currently provides Surface Nets, a dual contouring method that
/// produces smooth meshes from signed distance fields.
///
/// Future additions: Marching Cubes, Dual Contouring with QEF.
pub const surface_nets = @import("surface_nets.zig");

pub const extractMesh = surface_nets.extractMesh;

test {
    _ = surface_nets;
}
