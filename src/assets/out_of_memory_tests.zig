//! **Every allocation `src/assets/` makes, failed one at a time.**
//!
//! `std.testing.checkAllAllocationFailures` runs each case once to count its
//! allocations, then again with each one failing, and asks two things of every
//! run: that the failure comes back as `error.OutOfMemory` (a function whose
//! error set says it can run out of memory must not swallow that and answer
//! something wrong), and that every byte it took is given back. The GPU-side
//! cache answers `null` rather than an error by design, so it has its own sweep
//! in `cache_tests.zig`; this file covers the core tier.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const import = @import("import.zig");
const import_settings = @import("import_settings.zig");
const material_file = @import("material_file.zig");
const tilemap = @import("tilemap.zig");
const usage = @import("usage.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const rigged_simple_bytes = @embedFile("fixtures/RiggedSimple.glb");

/// `testing.allocator` with every in-place resize refused.
///
/// An `ArenaAllocator` (what a glTF `Model` lives in) grows by resizing its
/// current buffer when the backing allocator lets it, and the debug allocator
/// lets it or not depending on what happens to sit next to the buffer — so
/// the same parse made 3 allocations and 26 resizes on one run and 4 and 12
/// on the next, and `checkAllAllocationFailures` (which needs the count to be
/// the same every run) answered `NondeterministicMemoryUsage`. Refusing every
/// resize makes the arena take a fresh buffer each time it grows: the same
/// allocations, in the same order, on every run.
const NoResize = struct {
    fn allocator() Allocator {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

fn parseAndImport(allocator: Allocator, bytes: []const u8, options: gltf.ImportOptions) !void {
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try model.applyImport(options);
}

test "a glTF parse and its import settings give back every byte when memory runs out" {
    const cube = try fixtures.cubeGlb(testing.allocator);
    defer testing.allocator.free(cube);
    const two = try fixtures.twoNodeGltf(testing.allocator);
    defer testing.allocator.free(two);
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseAndImport, .{ cube, gltf.ImportOptions{ .scale = 0.5, .z_up = true } });
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseAndImport, .{ two, gltf.ImportOptions{ .merge = true } });
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseAndImport, .{ @as([]const u8, rigged_simple_bytes), gltf.ImportOptions{ .merge = true, .scale = 2 } });
}

fn inspectBytes(allocator: Allocator, kind: import.Kind, name: []const u8, bytes: []const u8) !void {
    _ = try import.inspect(allocator, kind, name, bytes);
}

test "inspecting a model and a picture gives back every byte when memory runs out" {
    const cube = try fixtures.cubeGlb(testing.allocator);
    defer testing.allocator.free(cube);
    const checker = try fixtures.checkerPng(testing.allocator, 2, 4, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer testing.allocator.free(checker);
    try testing.checkAllAllocationFailures(NoResize.allocator(), inspectBytes, .{ import.Kind.model, @as([]const u8, "crate.glb"), @as([]const u8, cube) });
    try testing.checkAllAllocationFailures(NoResize.allocator(), inspectBytes, .{ import.Kind.texture, @as([]const u8, "checker.png"), @as([]const u8, checker) });
}

fn parseSidecar(allocator: Allocator, json: []const u8) !void {
    var diag = import_settings.Diag{};
    const settings = try import_settings.parse(allocator, json, &diag);
    const encoded = (try import_settings.encode(allocator, settings)) orelse return error.NothingEncoded;
    allocator.free(encoded);
}

fn parseMaterial(allocator: Allocator, json: []const u8) !void {
    var diag = material_file.Diag{};
    _ = try material_file.parse(allocator, json, &diag);
}

fn parseTilemap(allocator: Allocator, text: []const u8) !void {
    var diag = tilemap.Diag{};
    var grid = try tilemap.parseDiag(allocator, text, &diag);
    grid.deinit(allocator);
}

test "a sidecar, a material file and a tile map parse without leaking when memory runs out" {
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseSidecar, .{@as([]const u8,
        \\{"scale": 0.01, "up_axis": "z", "merge": true, "sprite_sheet": {"columns": 4, "rows": 2}, "loop_end": 3}
    )});
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseMaterial, .{@as([]const u8,
        \\{"base_color": [0.44, 0.28, 0.16, 1], "roughness": 0.85, "base_color_texture": "assets/wood.png"}
    )});
    try testing.checkAllAllocationFailures(NoResize.allocator(), parseTilemap, .{@as([]const u8, "0,1,2\n3,-1,5\n")});
}

/// A project on disk with a scene, a material, a script and two assets, for
/// the cases that walk folders.
const Sandbox = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,
    outside: []u8,

    fn init() !Sandbox {
        var host: Sandbox = .{ .tmp = testing.tmpDir(.{}), .buffer = undefined, .project = undefined, .outside = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(testing.io, &host.buffer);
        const root = try std.fs.path.join(testing.allocator, &.{ host.buffer[0..length], "proj" });
        defer testing.allocator.free(root);
        host.project = try project_mod.Project.createWithOptions(testing.allocator, root, "empty", "OomTest", .{ .git = false });
        errdefer host.project.deinit();
        host.outside = try std.fs.path.join(testing.allocator, &.{ host.buffer[0..length], "downloads" });
        errdefer testing.allocator.free(host.outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), host.outside);

        const cube = try fixtures.cubeGlb(testing.allocator);
        defer testing.allocator.free(cube);
        try host.project.writeFile("assets/models/crate.glb", cube);
        try host.project.writeFile("assets/materials/wood.json", "{\"base_color_texture\": \"assets/textures/wood.png\"}");
        try host.project.writeFile("assets/textures/wood.png", "stand-in");
        try host.project.writeFile("scripts/pickup.lua", "zigame.audio.play(\"assets/sounds/coin.wav\")\n");
        try host.project.writeFile("scenes/level.json",
            \\{"zigame_scene":1,"entities":[{"id":1,"name":"Crate","components":{"MeshRenderer":{"mesh":"assets/models/crate.glb","material":"assets/materials/wood.json"}}}]}
        );
        // A two-file glTF outside the project: the model and its buffer.
        const pair = try std.fs.path.join(testing.allocator, &.{ host.outside, "tri.bin" });
        defer testing.allocator.free(pair);
        var bin: [36]u8 = undefined;
        for ([9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = pair, .data = &bin });
        return host;
    }

    fn deinit(self: *Sandbox) void {
        testing.allocator.free(self.outside);
        self.project.deinit();
        self.tmp.cleanup();
    }
};

fn findUses(allocator: Allocator, project: *const project_mod.Project) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const uses = try usage.usesOf(arena.allocator(), project, &.{ "assets/models/crate.glb", "assets/nobody.png", "assets/sounds/coin.wav" });
    // The answer, not just the absence of a leak: a scan that ran out of
    // memory half way must not come back as "nobody uses the crate".
    if (uses[0].times != 1 or uses[2].times != 1) return error.WrongCount;
    if (uses[1].times != 0) return error.WrongCount;
}

test "the where-used scan never answers a count it did not finish counting" {
    var host = try Sandbox.init();
    defer host.deinit();
    try testing.checkAllAllocationFailures(NoResize.allocator(), findUses, .{&host.project});
}

fn findCrate(allocator: Allocator, project: *const project_mod.Project, bytes: []const u8) !void {
    const found = (try import.findIdentical(allocator, project, bytes)) orelse return error.NotFound;
    allocator.free(found);
}

const two_file_gltf =
    \\{"asset":{"version":"2.0"},
    \\"buffers":[{"byteLength":36,"uri":"tri.bin"}],
    \\"bufferViews":[{"buffer":0,"byteLength":36}],
    \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
    \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
    \\"nodes":[{"mesh":0}]}
;

fn bringDependencies(allocator: Allocator, project: *const project_mod.Project, source: []const u8) !void {
    // Each run starts from a project without the copy, so every run makes the
    // same allocations.
    const copied = try project.resolve(testing.allocator, "assets/models/tri.bin");
    defer testing.allocator.free(copied);
    std.Io.Dir.cwd().deleteFile(blocking_io.io(), copied) catch {};
    const brought = try import.placeDependencies(allocator, project, source, "assets/models/tri.gltf", two_file_gltf);
    if (brought.copied != 1 or brought.missing != 0) return error.NotCopied;
}

test "finding a duplicate and bringing a model's files along report running out of memory" {
    var host = try Sandbox.init();
    defer host.deinit();
    const crate = try fixtures.cubeGlb(testing.allocator);
    defer testing.allocator.free(crate);
    try testing.checkAllAllocationFailures(NoResize.allocator(), findCrate, .{ &host.project, @as([]const u8, crate) });

    const source = try std.fs.path.join(testing.allocator, &.{ host.outside, "tri.gltf" });
    defer testing.allocator.free(source);
    try testing.checkAllAllocationFailures(NoResize.allocator(), bringDependencies, .{ &host.project, @as([]const u8, source) });
}
