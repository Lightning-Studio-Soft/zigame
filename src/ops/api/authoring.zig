//! The ops contract's types for the authoring doors run 6 lacked (docs/GAME_QUALITY.md): `place` (a table of entities and prefab instances into a scene, through the
//! scene and prefab passes, with one checkpoint), `aim` (turn an entity to look at a point
//! or another entity) and `make_texture` (a small PNG for particles and decals).
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;
const freeArena = api.freeArena;

/// `aim`: turn `entity` so its forward (local −Z, the engine's forward for a
/// camera, a light and a character alike) looks at `at` (a world point) or at
/// `target`'s world position. `flat` turns it about Y only, so it stays level.
pub const AimRequest = struct {
    entity: Entity,
    at: ?[3]f32 = null,
    target: ?Entity = null,
    flat: bool = false,
};

/// What `aim` wrote: the local rotation (the `Transform`'s quaternion) and the
/// world yaw and pitch it makes, in degrees.
pub const Aimed = struct {
    rotation: [4]f32,
    yaw: f32,
    pitch: f32,
};

/// `place`: many entities and prefab instances into one scene in one call.
pub const PlaceRequest = struct {
    /// The scene file (`scenes/level2.json`, `ui/title.json`); "" is the
    /// active scene. A file that is not loaded is read and written through
    /// the prefab passes without loading it; a missing one is made.
    scene: []const u8 = "",
    /// Name the rows `<group> 1`, `<group> 2`, …; placing the group again
    /// first removes every root named `<group> <number>` in that scene, so a
    /// re-run replaces its own entities and never the hand-placed ones.
    group: []const u8 = "",
    /// Remove every entity of the scene first: the file is these rows alone
    /// (a screen, a level made wholly from a table).
    clear: bool = false,
    /// The rows: a JSON array of `{name, prefab, position, rotation, scale,
    /// look_at, standing, components, children}` (docs/PROJECT_FORMAT.md →
    /// "Placing many at once").
    entities_json: []const u8,
    /// One `edit:` checkpoint after the write (the CLI and the tests turn it off).
    checkpoint: bool = true,
};

/// What `place` did. Free with `deinit`.
pub const Placed = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was placed, naming the row ("" when it ran). Nothing is
    /// written or removed when a row is refused.
    refused: []const u8 = "",
    /// The scene file written.
    scene: []const u8 = "",
    /// Whether it was the live world (a loaded scene) or the file alone.
    live: bool = false,
    /// Rows placed (their children not counted) and entities placed in all.
    rows: usize = 0,
    entities: usize = 0,
    /// Entities removed first (the group's last run, or everything with `clear`).
    removed: usize = 0,
    /// Each row's root: a live id, or the id in the file when not loaded.
    roots: []const Entity = &.{},
    /// The checkpoint's commit ("" when none was made).
    commit: []const u8 = "",

    pub fn deinit(self: Placed) void {
        freeArena(self.arena);
    }
};

/// `make_texture`: a small PNG made from a shape, for a particle or a decal.
pub const MakeTextureRequest = struct {
    /// `dot`, `star`, `ring`, `gradient` or `puff` (`texture_ops.shapes`).
    shape: []const u8,
    /// Width and height in pixels (8–512).
    size: u32 = 64,
    /// 0–1 RGBA as the PNG stores it (sRGB); the shape is its alpha.
    color: [4]f32 = .{ 1, 1, 1, 1 },
    /// How soft the edge is: 0 hard, 1 a fade from the centre.
    softness: f32 = 0.5,
    /// A star's points (2–12).
    points: u32 = 4,
    /// A puff's noise.
    seed: u32 = 1,
    /// Where it goes; "" is `assets/textures/<shape>.png`.
    path: []const u8 = "",
    checkpoint: bool = true,
};

/// What `make_texture` wrote. Free with `deinit`.
pub const MadeTexture = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was made ("" when it ran).
    refused: []const u8 = "",
    path: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    bytes: u64 = 0,
    /// The fraction of pixels with any alpha: how much of the square the shape fills.
    coverage: f32 = 0,
    /// True when it replaced a file `make_texture` made before.
    remade: bool = false,
    /// True when `credits.json` now records it.
    credited: bool = false,

    pub fn deinit(self: MadeTexture) void {
        freeArena(self.arena);
    }
};
