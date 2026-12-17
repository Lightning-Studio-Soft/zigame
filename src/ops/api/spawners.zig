//! The `Spawner` ops' request and result types (`ops/spawner_ops.zig`),
//! re-exported from `api.zig`.
const Entity = @import("../../ecs/sparse_set.zig").Entity;

/// What `unpack_spawner` did: the burst's copies made as ordinary entities,
/// or why not.
pub const UnpackedSpawner = struct {
    /// Why nothing changed ("" when it worked): a static sentence.
    refused: []const u8 = "",
    /// How many ordinary entities it made.
    copies: u32 = 0,
    /// The first of them (the rest follow it in id order).
    first: Entity = 0,
};
