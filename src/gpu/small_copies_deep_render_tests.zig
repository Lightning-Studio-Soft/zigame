//! Surfaces with depth or wear, and pictures laid on the floor.
//! What they are held to: `small_copies_render_tests.zig`.
const small_copies = @import("small_copies_render_tests.zig");

test "small copies: near by, a deep or worn surface, or a decal is the same with and without them" {
    try small_copies.expectSameNearBy(&small_copies.deep);
}
