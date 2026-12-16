//! Fuzz target: a TGA or BMP texture an FBX or an OBJ names
//! (`assets/fbx_textures.zig`), read on import and written again as PNG.
//! (The FBX and OBJ reader itself is C the core tests don't link: its own
//! sweeps, cut short and bytes changed, are in `assets/fbx_tests.zig`.)
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const png = @import("../../image/png.zig");
const fbx_textures = @import("../../assets/fbx_textures.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The pictures beside a model (`assets/fbx_textures.zig`).
pub const target = Target{
    .name = "model_picture",
    .format = .binary,
    .run = runModelPicture,
    .dictionary = &.{ "BM", "\x00\x00\x02", "\x00\x00\x0a", "\x01\x01\x09", "\x18\x20", "\x20\x28", "\xff\xff", "\x7f\x7f" },
    // A run of 128 pixels is two bytes: 256 bytes of pixels for each of input,
    // and as much again for the PNG's filtered rows and its deflate.
    .budget = .{ .base = 4 << 20, .per_input_byte = 4 * 256 },
};

fn runModelPicture(allocator: Allocator, input: []const u8) anyerror!void {
    const outcome = try fbx_textures.prepare(allocator, "picture.tga", input);
    const picture = switch (outcome) {
        .refused => return error.Unsupported,
        .picture => |picture| picture,
    };
    if (picture.bytes.ptr == input.ptr) return; // a PNG or a JPEG, passed through
    defer allocator.free(picture.bytes);
    if (!std.mem.eql(u8, picture.mime, "image/png")) return common.oracle("model_picture: written again as something other than PNG", input, "");
    var image = png.decode(allocator, picture.bytes) catch |err| return common.oracleRefused("model_picture: the PNG it became does not decode", picture.bytes, err);
    defer image.deinit(allocator);
    _ = try fbx_textures.hasAlpha(allocator, picture);
}
