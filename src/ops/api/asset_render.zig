//! The ops contract's types for `render_asset` (docs/ASSETS.md → "The engine's own views"): one
//! model file under `assets/` drawn by zigame's own renderer from named views, as PNGs and a
//! contact sheet, with the file's numbers.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// `render_asset`'s request.
pub const RenderAssetRequest = struct {
    /// `assets/x.glb` or `assets/x.gltf`, optionally `#Node` for the
    /// primitives that node places (what a `MeshRenderer` names).
    file: []const u8,
    /// `front`, `back`, `left`, `right`, `top`, `three_quarter`, or
    /// `turntable` (`turntable_frames` pictures round the model). Empty:
    /// the six named views and a turntable.
    views: []const []const u8 = &.{},
    turntable_frames: u32 = 8,
    width: u32 = 512,
    height: u32 = 512,
    /// Where the PNGs go, project-relative under `.zigame/` ("" is
    /// `.zigame/captures/views/<name>/`).
    out_dir: []const u8 = "",
};

/// One material of the file, as the renderer reads it.
pub const AssetMaterial = struct {
    name: []const u8 = "",
    /// Linear RGBA base-colour factor.
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    /// A base-colour texture is named.
    textured: bool = false,
    /// Linear RGB the surface emits (black glows not at all).
    emissive: [3]f32 = .{ 0, 0, 0 },
    /// `alphaMode: MASK`'s cut-off; 0 is no test (OPAQUE or BLEND).
    alpha_cutoff: f32 = 0,
    double_sided: bool = false,
    /// `KHR_materials_unlit`: flat colour, no light on it.
    unlit: bool = false,
};

/// One skin of the file.
pub const AssetSkin = struct {
    name: []const u8 = "",
    joints: u32 = 0,
};

/// One primitive's morph targets.
pub const AssetMorph = struct {
    /// The primitive (its node's name).
    primitive: []const u8 = "",
    targets: u32 = 0,
    /// The targets' names (`extras.targetNames`), empty when the file names none.
    names: []const []const u8 = &.{},
    /// The mesh's default weights, one per target: what the engine draws
    /// with no `Morph` component and no clip. A weight that is not 0 shows.
    default_weights: []const f32 = &.{},
};

/// `render_asset`'s answer. A refusal (no such file, a file the engine does
/// not read, a bad view, no renderer) is an ANSWER with `ok = false` and the
/// reason in `refused`, never an error. The numbers are filled whenever the
/// file was read, even when there is no renderer to draw it.
pub const RenderAssetResult = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    /// The file as asked (`assets/x.glb#Node`).
    file: []const u8 = "",
    /// Project-relative folder of the pictures.
    out_dir: []const u8 = "",
    /// The PNGs, project-relative, in the order asked (a turntable's frames
    /// as `turntable_00.png` …).
    paths: []const []const u8 = &.{},
    /// Each picture's name, parallel to `paths` (`front`, `turntable_03`).
    views: []const []const u8 = &.{},
    /// Every picture on one PNG, labelled, in the same order (left to right,
    /// top to bottom); "" when nothing was drawn.
    sheet: []const u8 = "",
    sheet_columns: u32 = 0,
    /// The box round what is drawn, in metres, the file's import settings
    /// applied (a skinned mesh at its bind pose).
    bounds_min: [3]f32 = .{ 0, 0, 0 },
    bounds_max: [3]f32 = .{ 0, 0, 0 },
    size: [3]f32 = .{ 0, 0, 0 },
    primitives: u32 = 0,
    triangles: u64 = 0,
    /// Vertices as the engine holds them (a primitive without normals is
    /// unwelded per face).
    vertices: u64 = 0,
    materials: []const AssetMaterial = &.{},
    skins: []const AssetSkin = &.{},
    morphs: []const AssetMorph = &.{},
    /// Unique non-empty primitive names in file order (`assets/x.glb#Node`).
    nodes: []const []const u8 = &.{},
    /// The clips the file carries (none of them plays here).
    animations: []const []const u8 = &.{},
    /// The looks the file offers (`MeshRenderer.variant`).
    variants: []const []const u8 = &.{},
    /// The file's import settings (scale, up axis, merge) changed what is drawn.
    import_applied: bool = false,
    milliseconds: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *RenderAssetResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn renderAssetUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: RenderAssetRequest) api.Error!RenderAssetResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
