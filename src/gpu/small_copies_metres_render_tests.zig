//! Surfaces laid in the world, from three sides, on a ball.
//! What they are held to: `small_copies_render_tests.zig`.
const small_copies = @import("small_copies_render_tests.zig");

test "small copies: near by, a surface laid in the world is the same with and without them" {
    try small_copies.expectSameNearBy(&small_copies.in_metres);
}
