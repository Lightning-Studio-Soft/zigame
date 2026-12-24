//! What the `nav_mesh` debug layer draws (docs/NAVIGATION.md → "Seeing it"):
//! which navigation, and which of its meshes.
const Navigation = @import("system.zig").Navigation;
const Lay = @import("lay.zig").Lay;

/// The hidden component the debug picture finds the walkable ground by. The
/// Session puts it on one entity of the level while the layer is on, and takes
/// it away again; it is in no file and no digest.
pub const Shown = struct {
    navigation: *const Navigation,
    /// Which of the meshes: the one most agents walk on.
    ground: u8 = 0,
    /// Where the level lies on it.
    lay: Lay = .{},
    /// Agents walk on it, and have ways to show.
    plays: bool = false,
};
