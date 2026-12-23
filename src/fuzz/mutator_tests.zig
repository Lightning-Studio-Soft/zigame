//! The mutator is deterministic (the whole point of corpus mode), stays inside
//! its length cap, and its structural JSON edits keep a document parseable.
const std = @import("std");
const mutator = @import("mutator.zig");
const json_depth = @import("../util/json_depth.zig");

const allocator = std.testing.allocator;

const scene =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"A","parent":null,"components":{"Transform":{"position":[1,2,3]}}},{"id":1,"name":"B","parent":0,"components":{}}]}
;

fn variants(seed: u64, count: usize, format: mutator.Format, out: *std.ArrayList([]u8)) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{scene}, .dictionary = &.{ "Transform", "position" } };
    for (0..count) |_| try out.append(allocator, try edits.mutate(allocator, scene, format, 4096));
}

fn freeAll(list: *std.ArrayList([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

test "the same seed makes the same variants, byte for byte" {
    var first: std.ArrayList([]u8) = .empty;
    defer freeAll(&first);
    var second: std.ArrayList([]u8) = .empty;
    defer freeAll(&second);
    try variants(0xC0FFEE, 200, .json, &first);
    try variants(0xC0FFEE, 200, .json, &second);
    for (first.items, second.items) |left, right| try std.testing.expectEqualSlices(u8, left, right);
}

test "a different seed makes different variants" {
    var first: std.ArrayList([]u8) = .empty;
    defer freeAll(&first);
    var second: std.ArrayList([]u8) = .empty;
    defer freeAll(&second);
    try variants(1, 50, .binary, &first);
    try variants(2, 50, .binary, &second);
    var differ: usize = 0;
    for (first.items, second.items) |left, right| {
        if (!std.mem.eql(u8, left, right)) differ += 1;
    }
    try std.testing.expect(differ > 40);
}

test "every variant respects the length cap" {
    var prng = std.Random.DefaultPrng.init(7);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{scene} };
    for (0..500) |_| {
        const variant = try edits.mutate(allocator, scene, .json, 64);
        defer allocator.free(variant);
        try std.testing.expect(variant.len <= 64);
    }
}

test "structural edits keep the document valid JSON, and actually change it" {
    var prng = std.Random.DefaultPrng.init(99);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{scene}, .dictionary = &.{"Transform"} };
    var changed: usize = 0;
    for (0..200) |_| {
        const variant = (try edits.mutateJson(allocator, scene)) orelse return error.TestExpectedJson;
        defer allocator.free(variant);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, variant, .{});
        parsed.deinit();
        if (!std.mem.eql(u8, variant, scene)) changed += 1;
    }
    try std.testing.expect(changed > 150);
}

test "a structural edit of something that is not JSON answers null" {
    var prng = std.Random.DefaultPrng.init(3);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{} };
    try std.testing.expect((try edits.mutateJson(allocator, "not { json")) == null);
}

test "a document that nests without end is edited as bytes, never written again as a tree" {
    // A recording in the corpus nests like this: `std.json.Stringify` panics at
    // level 257, inside the harness instead of the reader it is there to try.
    const open: [300]u8 = @splat('[');
    const close: [300]u8 = @splat(']');
    const nested = "{\"a\":" ++ open ++ close ++ "}";
    var prng = std.Random.DefaultPrng.init(5);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{} };
    try std.testing.expect((try edits.mutateJson(allocator, nested)) == null);
    for (0..50) |_| {
        for ([_]mutator.Format{ .json, .json_lines }) |format| {
            const variant = try edits.mutate(allocator, nested, format, 4096);
            allocator.free(variant);
        }
    }
}

test "a document made to nest deeper still parses, so it reaches whoever walks it" {
    var prng = std.Random.DefaultPrng.init(17);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{scene} };
    var deep: usize = 0;
    for (0..2000) |_| {
        const variant = try edits.mutateBytes(allocator, scene, .json, 1 << 16);
        defer allocator.free(variant);
        if (!json_depth.exceeds(variant, json_depth.max_depth)) continue;
        const document = std.json.parseFromSlice(std.json.Value, allocator, variant, .{}) catch continue;
        document.deinit();
        deep += 1;
    }
    errdefer std.debug.print("{d} of 2000 variants nest deep and parse\n", .{deep});
    try std.testing.expect(deep > 20);
}

test "byte edits of an empty input still produce something to try" {
    var prng = std.Random.DefaultPrng.init(11);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{} };
    var nonempty: usize = 0;
    for (0..100) |_| {
        const variant = try edits.mutate(allocator, "", .text, 1024);
        defer allocator.free(variant);
        if (variant.len > 0) nonempty += 1;
    }
    try std.testing.expect(nonempty > 10);
}

test "a duplicated object is a deep copy: editing one copy never corrupts the others" {
    // Found by the harness on its first long run: array elements were copied
    // by value, so every copy of an object shared one map's storage, and a
    // later edit of one copy (a renamed key reallocating it) left the others
    // pointing at freed keys — a segfault while writing the variant out.
    const document =
        \\{"nodes":[{"name":"a","children":[1,2],"mesh":0},{"name":"b","translation":[0,1,0]}],"meshes":[{"primitives":[{"attributes":{"POSITION":0,"NORMAL":1}}]}]}
    ;
    var prng = std.Random.DefaultPrng.init(0x2160_F022);
    var edits = mutator.Mutator{ .random = prng.random(), .seeds = &.{document}, .dictionary = &.{ "mesh", "skin", "children" } };
    for (0..3000) |_| {
        const variant = (try edits.mutateJson(allocator, document)) orelse return error.TestExpectedJson;
        defer allocator.free(variant);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, variant, .{});
        parsed.deinit();
    }
}
