//! Fuzz targets: the decoders a packed glTF goes through on import, and the
//! whole rewrite (`assets/compressed/`, docs/ASSETS.md → "Compressed models").
//! Each runs on a small allowance: a hundred bytes may honestly say "eight
//! thousand by eight thousand, all one colour".
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const gltf_target = @import("gltf.zig");
const Budget = @import("../../assets/compressed/budget.zig").Budget;
const convert = @import("../../assets/compressed/convert.zig");
const draco_mod = @import("../../assets/compressed/draco.zig");
const ktx2_mod = @import("../../assets/compressed/ktx2.zig");
const meshopt_mod = @import("../../assets/compressed/meshopt.zig");
const webp_mod = @import("../../assets/compressed/webp.zig");
const gltf = @import("../../assets/gltf.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// What one input may hold and do (a decoder's own limits are
/// `budget.max_bytes` and `max_work`).
const held_bytes = 16 << 20;
const steps = 8_000_000;
/// The allowance, and the harness's own room on top.
const allowance = fuzz.Budget{ .base = held_bytes + (16 << 20), .per_input_byte = 64 };

const Run = struct {
    budget: Budget,
    arena: std.heap.ArenaAllocator,

    fn start(self: *Run, allocator: Allocator) void {
        self.budget = Budget.init(allocator);
        self.budget.bytes_left = held_bytes;
        self.budget.work_left = steps;
        self.arena = std.heap.ArenaAllocator.init(self.budget.allocator());
    }

    /// Running into the allowance is a refusal like any other.
    fn refused(self: *const Run, err: anyerror) anyerror {
        return if (err == error.OutOfMemory and self.budget.hitLimit()) error.TooComplex else err;
    }
};

/// A mesh packed by Draco (`assets/compressed/draco.zig`).
pub const draco = Target{
    .name = "draco",
    .format = .binary,
    .run = runDraco,
    .dictionary = &.{ "DRACO\x02\x02\x01\x01\x00\x00", "DRACO\x02\x02\x01\x00\x00\x00", "\xff\xff\xff\xff\x0f", "\x00\x02\x01", "\x01\x06\x00" },
    .budget = allowance,
};

fn runDraco(allocator: Allocator, input: []const u8) anyerror!void {
    var run: Run = undefined;
    run.start(allocator);
    defer run.arena.deinit();
    const mesh = draco_mod.decode(run.arena.allocator(), &run.budget, input) catch |err| return run.refused(err);
    for (mesh.triangles) |corners| for (corners) |corner| {
        if (corner >= mesh.point_count) return common.oracle("draco: a triangle names a vertex that is not there", input, "");
    };
    for (mesh.attributes) |*attribute| {
        if (attribute.value_of_point.len != mesh.point_count) return common.oracle("draco: an attribute leaves vertices out", input, "");
        for (attribute.value_of_point) |value| {
            if ((@as(usize, value) + 1) * attribute.stride() > attribute.bytes.len) return common.oracle("draco: a vertex names a value that is not there", input, "");
        }
    }
}

/// A buffer packed by meshoptimizer (`assets/compressed/meshopt.zig`). Five
/// bytes say what glTF's JSON would: the kind, the size of an item, the filter
/// and how many there are.
pub const meshopt = Target{
    .name = "meshopt",
    .format = .binary,
    .run = runMeshopt,
    .dictionary = &.{ "\xa0", "\xa1", "\xe0", "\xe1", "\xd0", "\xd1", "\xff\xff", "\x00\x10\x00" },
    .budget = allowance,
};

fn runMeshopt(allocator: Allocator, input: []const u8) anyerror!void {
    if (input.len < 5) return error.Truncated;
    const size: usize = input[1];
    const count: usize = std.mem.readInt(u16, input[3..5], .little);
    const bytes = input[5..];
    if (input[0] % 3 == 0) {
        if (size == 0) return error.BadData;
        const out = try allocator.alloc(u8, size * count);
        defer allocator.free(out);
        try meshopt_mod.decodeVertices(out, size, bytes);
        const filters = std.enums.values(meshopt_mod.Filter);
        if (input[2] > 0 and input[2] <= filters.len) try meshopt_mod.unfilter(filters[input[2] - 1], out, size);
        return;
    }
    const out = try allocator.alloc(u32, count);
    defer allocator.free(out);
    if (input[0] % 3 == 1) return meshopt_mod.decodeTriangles(out, bytes);
    return meshopt_mod.decodeSequence(out, bytes);
}

/// A KTX2 texture, ETC1S or UASTC (`assets/compressed/ktx2.zig`).
pub const ktx2 = Target{
    .name = "ktx2",
    .format = .binary,
    .run = runKtx2,
    .dictionary = &.{ &ktx2_mod.signature, "\x01\x00\x00\x00", "\x02\x00\x00\x00", "\xa3\x01", "\xa6\x01", "\x28\xb5\x2f\xfd", "\xff\xff\xff\xff" },
    .budget = allowance,
};

fn runKtx2(allocator: Allocator, input: []const u8) anyerror!void {
    var run: Run = undefined;
    run.start(allocator);
    defer run.arena.deinit();
    const picture = ktx2_mod.decode(run.arena.allocator(), &run.budget, input) catch |err| return run.refused(err);
    try expectWhole(picture.width, picture.height, picture.pixels.len, input);
}

/// A WebP texture, lossy, lossless or with alpha (`assets/compressed/webp.zig`).
pub const webp = Target{
    .name = "webp",
    .format = .binary,
    .run = runWebp,
    .dictionary = &.{ "RIFF", "WEBPVP8 ", "WEBPVP8L", "WEBPVP8X", "ALPH", "\x9d\x01\x2a", "\x2f", "\xff\x3f" },
    .budget = allowance,
};

fn runWebp(allocator: Allocator, input: []const u8) anyerror!void {
    var run: Run = undefined;
    run.start(allocator);
    defer run.arena.deinit();
    const picture = webp_mod.decode(run.arena.allocator(), &run.budget, input) catch |err| return run.refused(err);
    try expectWhole(picture.width, picture.height, picture.pixels.len, input);
    // The box around a picture may say its size too.
    if (input.len < 30 or !std.mem.eql(u8, input[12..16], "VP8X")) return;
    const width = @as(u32, std.mem.readInt(u24, input[24..27], .little)) + 1;
    const height = @as(u32, std.mem.readInt(u24, input[27..30], .little)) + 1;
    if (width != picture.width or height != picture.height) return common.oracleRefused("webp: the picture is not the size its canvas says", input, error.WrongSize);
}

fn expectWhole(width: u32, height: u32, pixels: usize, input: []const u8) error{FuzzOracle}!void {
    if (width == 0 or height == 0 or @as(u64, width) * height != pixels) return common.oracle("a picture without all of its pixels", input, "");
}

/// A whole packed model, rewritten as a plain `.glb`
/// (`assets/compressed/convert.zig`).
pub const packed_model = Target{
    .name = "packed_model",
    .format = .binary,
    .run = runPackedModel,
    .mutate = gltf_target.mutateGlb,
    .dictionary = &.{ "KHR_draco_mesh_compression", "EXT_meshopt_compression", "KHR_texture_basisu", "EXT_texture_webp", "EXT_mesh_gpu_instancing", "\"mode\":5", "\"mode\":6", "JOINTS_1", "WEIGHTS_1", "\"fallback\":true", "-1", "65536" },
    .budget = allowance,
};

fn runPackedModel(allocator: Allocator, input: []const u8) anyerror!void {
    var run: Run = undefined;
    run.start(allocator);
    defer run.arena.deinit();
    var diag = gltf.Diag{};
    const made = convert.convert(run.arena.allocator(), &run.budget, input, null, &diag) catch |err| {
        if (err != error.OutOfMemory and diag.message().len == 0) return common.oracle("packed_model: refused without a word", input, "");
        return run.refused(err);
    } orelse return;
    const left = convert.look(allocator, made.glb) catch |err| return run.refused(err);
    if (left.any()) return common.oracle("packed_model: the plain copy is still packed", input, made.glb);
    var model = gltf.parse(allocator, made.glb, null, null) catch |err| return run.refused(err);
    model.deinit();
}
