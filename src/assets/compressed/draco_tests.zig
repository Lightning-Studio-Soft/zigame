//! Every fixture here was encoded by Google's Draco 1.5.7 from a mesh made up
//! for it, and `dump` is the SHA-256 of what the reference decoder answered:
//! every index, and every byte of every point's value (PORTING.md has the
//! layout). Between them they hold every connectivity method, prediction,
//! coding and number type an encoder of that version can be asked for.
const std = @import("std");
const draco = @import("draco.zig");
const predict = @import("draco_predict.zig");
const entropy = @import("draco_entropy.zig");
const Budget = @import("budget.zig").Budget;

const testing = std.testing;

const Fixture = struct { name: []const u8, triangles: usize, points: usize, dump: *const [64]u8 };

const fixtures = [_]Fixture{
    .{ .name = "breaker-uv-unfolded", .triangles = 8, .points = 9, .dump = "9f63b6d0a59b6c87a1b7900aebf396e9ad955a524dea665dec9565d2dbc79915" },
    .{ .name = "listed-packed-indices", .triangles = 14, .points = 17, .dump = "cda6e834a3951e76cd593683598227294e226fdaaa79bf69e801d2ddcb5ef206" },
    .{ .name = "listed-bool-metadata", .triangles = 6, .points = 8, .dump = "0fe09e73396bb9a21577e44920404e669f19d6e4f4ba22c7ce6ee54d7aa625f3" },
    .{ .name = "breaker-creases-normals", .triangles = 8, .points = 12, .dump = "0ec36f210c055bf018887f0c25a4f39edf7b0c83e646f1e007cfaba82caa4b4c" },
    .{ .name = "breaker-creases-integers", .triangles = 44, .points = 44, .dump = "b47df1ae309a9f7e5084412820818b0620f558ac5d4868ed7ce28c4a3c54b2f8" },
    .{ .name = "listed-no-guess", .triangles = 10, .points = 14, .dump = "32d9520401481858908626ab480dbe8f141a1ff9d7464d9631f99633aef88b2f" },
    .{ .name = "breaker-i16", .triangles = 6, .points = 8, .dump = "6f2cb3107f9ba002cb8a22437ec3d755ab63613fb723180726e890f5696e1f5e" },
    .{ .name = "listed-i8", .triangles = 8, .points = 9, .dump = "84212ec43a6940062ed1ebefd7cb0e8dc9ebdbf2ddedb49d72cf3ef1028f7ac9" },
    .{ .name = "breaker-i8-metadata", .triangles = 10, .points = 9, .dump = "95fe37a9299b801ad0508ae6ebec726608767e638d5b50f51a4dd141eca6b6a5" },
    .{ .name = "listed-i16", .triangles = 12, .points = 12, .dump = "a2fe1fafd562a86aa316eb1153a9f48033696e5fd15989acd8c1ee3b2ba2cd73" },
    .{ .name = "breaker-u64", .triangles = 4, .points = 12, .dump = "5e372ec2b94626a0a106d2bf46629d3fee43d1793aa6477e61059a412cefb426" },
    .{ .name = "breaker-f64", .triangles = 8, .points = 24, .dump = "345062f560d47538cacf78141e9688c4357e33d53200a7a58470d82e5d151af1" },
    .{ .name = "breaker-i64", .triangles = 10, .points = 30, .dump = "f130a35a0b887d3b3913291d7146aaa33ec181b1a448b890dd125845b160d4d6" },
    .{ .name = "breaker-creases-i8", .triangles = 76, .points = 48, .dump = "9a5b8502588f6e94dc1bee2ac27f89f4c6c3543a0c9a2dcd65096ba5ad47b461" },
    .{ .name = "breaker-creases-i32", .triangles = 84, .points = 72, .dump = "8b32ac3e3e2989b5a422279b0f7ae02c8a3230615d6783843cc61aae3f894a79" },
    .{ .name = "breaker-creases-i16", .triangles = 38, .points = 53, .dump = "ba775154628680e82e9983a4eed6138e9c1a87ad538d743e9f8e569c22409042" },
    .{ .name = "breaker-valence", .triangles = 1177, .points = 702, .dump = "fd873756c77a03f6e09ebd4a49b6120e52ae6bf8c974c65b19548e4cd1c8e563" },
};

inline fn bytesOf(comptime name: []const u8) []const u8 {
    return comptime @embedFile("fixtures/draco/" ++ name ++ ".drc");
}

fn dump(mesh: draco.Mesh) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    const put = struct {
        fn put(into: *std.crypto.hash.sha2.Sha256, value: usize) void {
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @intCast(value), .little);
            into.update(&word);
        }
    }.put;
    put(&hash, mesh.point_count);
    put(&hash, mesh.triangles.len);
    put(&hash, mesh.attributes.len);
    for (mesh.triangles) |triangle| for (triangle) |point| put(&hash, point);
    for (mesh.attributes) |*attribute| {
        put(&hash, @backingInt(attribute.kind));
        put(&hash, @backingInt(attribute.number));
        put(&hash, attribute.components);
        put(&hash, @intFromBool(attribute.normalized));
        put(&hash, attribute.id);
        for (0..mesh.point_count) |point| hash.update(attribute.at(point));
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// Decode with everything freed after, for the tests that only want a verdict.
fn verdict(bytes: []const u8, limit: usize) draco.Error!usize {
    var budget = Budget{ .child = testing.allocator, .bytes_left = limit, .work_left = 50_000_000 };
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    const mesh = try draco.decode(arena.allocator(), &budget, bytes);
    return mesh.triangles.len;
}

test "a draco mesh decodes to the reference decoder's every index and byte" {
    inline for (fixtures) |fixture| {
        var budget = Budget.init(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        const mesh = draco.decode(arena.allocator(), &budget, bytesOf(fixture.name)) catch |err| {
            std.debug.print("{s}: {s}\n", .{ fixture.name, @errorName(err) });
            return err;
        };
        try testing.expectEqual(fixture.triangles, mesh.triangles.len);
        try testing.expectEqual(fixture.points, mesh.point_count);
        testing.expectEqualStrings(fixture.dump, &dump(mesh)) catch |err| {
            std.debug.print("{s} decodes to something else\n", .{fixture.name});
            return err;
        };
    }
}

test "a draco mesh cut short anywhere is refused" {
    inline for (fixtures) |fixture| {
        const bytes = bytesOf(fixture.name);
        var length: usize = 0;
        while (length < bytes.len) : (length += 1 + bytes.len / 200) {
            if (verdict(bytes[0..length], 16 << 20)) |_| {
                std.debug.print("{s}: {d} of {d} bytes read as a whole mesh\n", .{ fixture.name, length, bytes.len });
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }
}

test "a draco mesh with any one byte changed ends in a mesh or an error" {
    inline for (fixtures) |fixture| {
        const bytes = try testing.allocator.dupe(u8, bytesOf(fixture.name));
        defer testing.allocator.free(bytes);
        // Every byte of a small file, some of a large one: the fuzz target
        // (`draco`, docs/TESTING.md → "Fuzzing") has the time for the rest.
        var at: usize = 0;
        while (at < bytes.len) : (at += 1 + bytes.len / 200) for ([_]u8{ 0x00, 0xFF, 0x80 }) |other| {
            const kept = bytes[at];
            defer bytes[at] = kept;
            bytes[at] = other;
            _ = verdict(bytes, 16 << 20) catch {};
        };
    }
}

test "a draco file that claims a billion triangles stops at the budget" {
    // Edge-breaker, plain letters, 1,000,000,000 faces from a file of 40 bytes.
    const header = "DRACO" ++ [_]u8{ 2, 2, 1, 1, 0, 0, 0 };
    const billion = [_]u8{ 0x80, 0x94, 0xEB, 0xDC, 0x03 };
    const edge_breaker = header ++ billion ++ billion ++ [_]u8{0} ++ billion ++ @as([20]u8, @splat(0));
    try testing.expectError(error.TooComplex, verdict(edge_breaker, 16 << 20));
    const listed = "DRACO" ++ [_]u8{ 2, 2, 1, 0, 0, 0 } ++ billion ++ billion ++ @as([20]u8, @splat(0));
    try testing.expectError(error.TooComplex, verdict(listed, 16 << 20));
}

test "draco says what it cannot read" {
    try testing.expectError(error.NotDraco, verdict("glTF and then some", 1 << 20));
    try testing.expectError(error.Unsupported, verdict("DRACO" ++ [_]u8{ 1, 1, 1, 1, 0, 0 }, 1 << 20));
    // A point cloud: no triangles to draw.
    try testing.expectError(error.Unsupported, verdict("DRACO" ++ [_]u8{ 2, 2, 0, 0, 0, 0 }, 1 << 20));
}
