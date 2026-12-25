//! Surfaces as they lie: plain, cut out, coated, scattered, with a second normal map.
//! What they are held to: `small_copies_render_tests.zig`.
const small_copies = @import("small_copies_render_tests.zig");

test "small copies: near by, a plain, cut out, coated, scattered or detailed surface is the same with and without them" {
    try small_copies.expectSameNearBy(&small_copies.flat);
}
