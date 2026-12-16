//! GLB chunk bounds where `usize` is 32 bits. `zig build web-test` compiles this
//! file for wasm32-wasi and runs it under Node's WASI — the claim is the browser
//! build, so the native run of the same file (with the other glTF tests) proves
//! only that 64 bits never had the problem.
const std = @import("std");
const gltf = @import("gltf.zig");

/// A 52-byte GLB whose first chunk claims 0xFFFFFFFC bytes (the same bytes as
/// `tests/fuzz/gltf/repro-glb-chunk-length-wraps-32-bit.glb`). At 32 bits the old
/// check `at + length > total` wrapped (20 + 0xFFFFFFFC is 16), passed, and the
/// padding step wrapped `at` back to 16 — where the chunk's own KIND field,
/// read as a length, starts a second, well-formed JSON chunk. The browser build
/// accepted a file whose first chunk runs four gigabytes past its end.
const hostile = blk: {
    const json = "{\"asset\":{\"version\":\"2.0\"}} "; // 27 bytes and one of padding
    var bytes: [12 + 8 + 4 + json.len]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], gltf.glb_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], gltf.glb_version, .little);
    std.mem.writeInt(u32, bytes[8..12], bytes.len, .little);
    std.mem.writeInt(u32, bytes[12..16], 0xFFFF_FFFC, .little); // the first chunk's length
    std.mem.writeInt(u32, bytes[16..20], json.len, .little); // its kind: nothing the loader knows
    std.mem.writeInt(u32, bytes[20..24], gltf.json_chunk, .little);
    @memcpy(bytes[24..], json);
    break :blk bytes;
};

test "a GLB chunk whose length is near 4 GiB is refused, not wrapped into one that fits" {
    var diag = gltf.Diag{};
    try std.testing.expectError(error.InvalidGlb, gltf.parse(std.testing.allocator, &hostile, null, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "runs past the file") != null);
}
