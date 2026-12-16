//! Every fixture was packed by meshoptimizer 1.2 from data made up for it, and
//! carries what the reference unpacked (its portable path, filters applied):
//! six little-endian `u32` — kind, count, bytes per item, filter, packed size,
//! unpacked size — then the packed bytes and the unpacked ones.
const std = @import("std");
const meshopt = @import("meshopt.zig");

const testing = std.testing;

const fixtures = [_][]const u8{
    "color-16bit",
    "color-8bit",
    "exponential",
    "exponential-later",
    "octahedral-16bit",
    "octahedral-8bit",
    "quaternion",
    "sequence-earlier",
    "sequence-later",
    "triangles-earlier",
    "triangles-later",
    "vertices-earlier",
    "vertices-later",
};

const Case = struct {
    kind: enum(u32) { vertices, triangles, sequence },
    item_size: usize,
    filter: ?meshopt.Filter,
    @"packed": []const u8,
    unpacked: []const u8,

    fn of(comptime name: []const u8) Case {
        const bytes = @embedFile("fixtures/meshopt/" ++ name ++ ".mopt");
        var head: [6]u32 = undefined;
        for (&head, 0..) |*value, index| value.* = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
        return .{
            .kind = @fromBackingInt(@intCast(head[0])),
            .item_size = head[2],
            .filter = if (head[3] == 0) null else @fromBackingInt(@intCast(head[3] - 1)),
            .@"packed" = bytes[24..][0..head[4]],
            .unpacked = bytes[24 + head[4] ..],
        };
    }

    fn decode(self: Case, bytes: []const u8, out: []align(4) u8) meshopt.Error!void {
        const words: []u32 = @ptrCast(out);
        switch (self.kind) {
            .vertices => {
                try meshopt.decodeVertices(out, self.item_size, bytes);
                if (self.filter) |filter| try meshopt.unfilter(filter, out, self.item_size);
            },
            .triangles => try meshopt.decodeTriangles(words, bytes),
            .sequence => try meshopt.decodeSequence(words, bytes),
        }
    }
};

test "a meshopt buffer unpacks to the reference decoder's every byte" {
    inline for (fixtures) |name| {
        const case = Case.of(name);
        const out = try testing.allocator.alignedAlloc(u8, .@"4", case.unpacked.len);
        defer testing.allocator.free(out);
        errdefer std.debug.print("in {s}\n", .{name});
        try case.decode(case.@"packed", out);
        try testing.expectEqualSlices(u8, case.unpacked, out);
    }
}

test "a meshopt buffer cut short anywhere is refused" {
    inline for (fixtures) |name| {
        const case = Case.of(name);
        const out = try testing.allocator.alignedAlloc(u8, .@"4", case.unpacked.len);
        defer testing.allocator.free(out);
        errdefer std.debug.print("in {s}\n", .{name});
        for (0..case.@"packed".len) |length| {
            try testing.expect(if (case.decode(case.@"packed"[0..length], out)) |_| false else |_| true);
        }
    }
}

test "a meshopt buffer with any one byte changed ends in data or an error" {
    inline for (fixtures) |name| {
        const case = Case.of(name);
        const out = try testing.allocator.alignedAlloc(u8, .@"4", case.unpacked.len);
        defer testing.allocator.free(out);
        const bytes = try testing.allocator.dupe(u8, case.@"packed");
        defer testing.allocator.free(bytes);
        for (bytes) |*byte| {
            const kept = byte.*;
            for ([_]u8{ 0x00, 0xFF, 0xFE, 0x80, kept ^ 1 }) |other| {
                byte.* = other;
                case.decode(bytes, out) catch {};
            }
            byte.* = kept;
        }
    }
}

test "a meshopt filter takes any bits at all" {
    var data: [16]u8 = undefined;
    for ([_]u8{ 0x00, 0x7F, 0x80, 0xFF }) |fill| for (std.enums.values(meshopt.Filter)) |filter| {
        @memset(&data, fill);
        try meshopt.unfilter(filter, &data, 8);
    };
    try testing.expectError(error.BadData, meshopt.unfilter(.quaternion, &data, 4));
    try testing.expectError(error.BadData, meshopt.unfilter(.octahedral, &data, 16));
}

test "a meshopt buffer that claims more than it holds is refused" {
    const case = Case.of("triangles-later");
    const out = try testing.allocator.alloc(u32, case.unpacked.len / 4 + 3);
    defer testing.allocator.free(out);
    try testing.expect(if (meshopt.decodeTriangles(out, case.@"packed")) |_| false else |_| true);
    // The other codecs' bytes, and a version that does not exist yet.
    try testing.expectError(error.Unsupported, meshopt.decodeSequence(out, case.@"packed"));
    try testing.expectError(error.Unsupported, meshopt.decodeTriangles(out[0..3], &@as([40]u8, @splat(0xE2))));
}
